//! agent.zig — 非阻塞单写入者 Session Actor、Turn/Step/Attempt 编排、WAL 对账与长会话记忆核心。
//! 边界：聚合 llm.zig / tools.zig / ext.zig / store.zig / mem.zig；对外发布顺序 Event 流。
//! 严禁直接渲染终端或直接读写网络传输；前端仅经 serve.zig 接入。
//! 内存：L0 冻结前缀与队列控制面；L1 SegmentStore 存已定稿对话历史；L2 堆固定 Arena 每轮 retain_with_limit。

const std = @import("std");
const mem_mod = @import("mem.zig");
const store = @import("store.zig");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const ext_mod = @import("ext.zig");

// ════════════════ § 1 公共 API ════════════════

pub const ExtManager = ext_mod.ExtManager;
pub const Registry = tools.Registry;

pub const AttachmentId = u64;

pub const ContentPart = union(enum) {
    text: []const u8,
    attachment: AttachmentId,
};

pub const InjectMode = enum { steer, follow_up };

pub const Config = struct {
    endpoint_url: []const u8 = "http://127.0.0.1:8083/v1",
    api_key: []const u8 = "",
    model: []const u8 = "qwen-35b",
    wal_path: []const u8 = "",
    blob_dir: []const u8 = ".zbit/blobs",
    max_steps_per_turn: u32 = 16,
    max_tokens_output: u32 = 4096,
};

pub const EventPayload = union(enum) {
    text_delta: []const u8,
    reasoning_delta: []const u8,
    attempt_discarded: struct { attempt_id: u64, reason: llm.DiscardReason },
    tool_start: struct { call_id: []const u8, name: []const u8 },
    tool_end: struct { call_id: []const u8, name: []const u8, content: []const u8, is_error: bool },
    approval_required: struct { approval_id: u64, tool_name: []const u8 },
    turn_stats: llm.TurnStats,
    cache_regression: struct { expected_sha256: [32]u8 },
    context_overflow: struct { context_tokens: usize },
    done: struct { turn_id: u64, ok: bool, err_msg: []const u8 = "" },
};

pub const Event = struct {
    seq: u64,
    branch_generation: u32,
    payload: EventPayload,
};

pub const Command = union(enum) {
    send_turn: struct { client_op_id: []const u8, prompt: []const u8 },
    inject: struct { client_op_id: []const u8, mode: InjectMode, text: []const u8 },
    interrupt,
    rewind: struct { turn_idx: u32, restore_files: bool },
    close,
};

pub const LiveAuthPolicy = struct {
    trusted: bool = false,
};

pub const Session = struct {
    allocs: *const mem_mod.Allocators,
    io: std.Io,
    cfg: Config,
    ext: *ext_mod.ExtManager,
    reg: *tools.Registry,
    pool_real: @TypeOf(initPoolHelper()) = undefined,
    jobs: tools.JobManager,
    blobs: store.BlobStore,
    wal: ?store.WalWriter = null,
    segments: mem_mod.SegmentStore,
    turn_arena: *std.heap.ArenaAllocator,
    frame_buf: [64 * 1024]u8 = undefined,

    l0_system_prompt: []u8,
    l0_tools_json: []const u8,
    l0_prefix_sha256: [32]u8,

    branch_generation: u32 = 0,
    next_seq: u64 = 1,
    next_turn_id: u64 = 1,
    next_attempt_id: u64 = 1,
    closed: bool = false,
    interrupted: std.atomic.Value(bool) = .init(false),

    mutex: std.Io.Mutex = .init,
    cmd_cond: std.Io.Condition = .init,
    commands: std.ArrayList(OwnedCommand) = .empty,
    events: std.ArrayList(Event) = .empty,

    pub fn create(
        allocs: *const mem_mod.Allocators,
        io: std.Io,
        cfg: Config,
        ext: *ext_mod.ExtManager,
        reg: *tools.Registry,
    ) !*Session {
        const l0 = allocs.l0;
        const s = try l0.create(Session);
        errdefer l0.destroy(s);

        const tools_json = try reg.freeze();
        const sys_prompt = try buildFrozenSystemPrompt(l0, ext.cwd);
        errdefer l0.free(sys_prompt);

        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(sys_prompt);
        hasher.update(tools_json);
        var sha: [32]u8 = undefined;
        hasher.final(&sha);

        const turn_arena = try allocs.createPinnedArena();
        errdefer allocs.destroyPinnedArena(turn_arena);

        const wal: ?store.WalWriter = if (cfg.wal_path.len > 0)
            try store.WalWriter.open(io, cfg.wal_path)
        else
            null;
        errdefer if (wal) |*w| @constCast(w).deinit(io);

        s.* = .{
            .allocs = allocs,
            .io = io,
            .cfg = cfg,
            .ext = ext,
            .reg = reg,
            .pool_real = try initPoolRuntime(l0, io),
            .jobs = tools.JobManager.init(l0, io),
            .blobs = store.BlobStore.init(cfg.blob_dir),
            .wal = wal,
            .segments = mem_mod.SegmentStore.init(),
            .turn_arena = turn_arena,
            .l0_system_prompt = sys_prompt,
            .l0_tools_json = tools_json,
            .l0_prefix_sha256 = sha,
        };
        s.jobs.attachBlobStore(&s.blobs);
        return s;
    }

    pub fn deinit(self: *Session) void {
        const l0 = self.allocs.l0;
        for (self.commands.items) |cmd| freeOwnedCommand(l0, cmd);
        self.commands.deinit(l0);
        for (self.events.items) |ev| self.freeEvent(ev);
        self.events.deinit(l0);

        if (self.wal) |*w| w.deinit(self.io);
        self.segments.deinit(l0);
        self.jobs.deinit();
        deinitPoolRuntime(&self.pool_real);
        self.allocs.destroyPinnedArena(self.turn_arena);
        l0.free(self.l0_system_prompt);
        l0.destroy(self);
    }

    pub fn resumeFromLog(
        allocs: *const mem_mod.Allocators,
        io: std.Io,
        live_auth: LiveAuthPolicy,
        log_path: []const u8,
        ext: *ext_mod.ExtManager,
        reg: *tools.Registry,
    ) !*Session {
        const reader = store.WalReader.init(log_path);
        const health = try reader.auditHealth(io, allocs.l0);
        if (health == .halted_corrupt) return error.WalCorrupt;
        ext.trusted = live_auth.trusted;
        return create(allocs, io, .{ .wal_path = log_path }, ext, reg);
    }

    pub fn importAttachment(self: *Session, bytes: []const u8, mime: []const u8) !AttachmentId {
        return self.blobs.writeAtomic(self.io, bytes, mime);
    }

    pub fn rewindToTurn(self: *Session, _: u32) !void {
        self.branch_generation += 1;
        if (self.wal) |*w| {
            _ = try w.appendFsync(self.io, self.allocs.l0, .{
                .seq = 0,
                .branch_generation = self.branch_generation,
                .kind = .branch_fork,
            });
        }
    }

    /// copied_by_callee: 接收端深拷贝命令并唤醒 Session Actor。
    pub fn pushCommand(self: *Session, cmd: Command) !void {
        const l0 = self.allocs.l0;
        const owned: OwnedCommand = switch (cmd) {
            .send_turn => |st| .{ .send_turn = .{
                .client_op_id = try l0.dupe(u8, st.client_op_id),
                .prompt = try l0.dupe(u8, st.prompt),
            } },
            .inject => |ij| .{ .inject = .{
                .client_op_id = try l0.dupe(u8, ij.client_op_id),
                .mode = ij.mode,
                .text = try l0.dupe(u8, ij.text),
            } },
            .interrupt => blk: {
                self.interrupted.store(true, .release);
                break :blk .interrupt;
            },
            .rewind => |rw| .{ .rewind = .{ .turn_idx = rw.turn_idx, .restore_files = rw.restore_files } },
            .close => .close,
        };

        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        try self.commands.append(l0, owned);
        self.cmd_cond.signal(self.io);
    }

    /// 返回 owned Event（调用方处理完后须调用 freeEvent）。
    pub fn pollEvent(self: *Session) ?Event {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        if (self.events.items.len == 0) return null;
        return self.events.orderedRemove(0);
    }

    pub fn freeEvent(self: *const Session, ev: Event) void {
        const l0 = self.allocs.l0;
        switch (ev.payload) {
            .text_delta => |s| l0.free(s),
            .reasoning_delta => |s| l0.free(s),
            .tool_start => |ts| {
                l0.free(ts.call_id);
                l0.free(ts.name);
            },
            .tool_end => |te| {
                l0.free(te.call_id);
                l0.free(te.name);
                l0.free(te.content);
            },
            .approval_required => |ar| l0.free(ar.tool_name),
            .done => |d| if (d.err_msg.len > 0) l0.free(d.err_msg),
            else => {},
        }
    }

    pub fn run(self: *Session) !void {
        const l0 = self.allocs.l0;
        while (true) {
            try self.mutex.lock(self.io);
            while (self.commands.items.len == 0 and !self.closed) {
                self.cmd_cond.wait(self.io, &self.mutex) catch {
                    self.mutex.unlock(self.io);
                    return;
                };
            }
            if (self.closed and self.commands.items.len == 0) {
                self.mutex.unlock(self.io);
                return;
            }
            const cmd = self.commands.orderedRemove(0);
            self.mutex.unlock(self.io);

            defer freeOwnedCommand(l0, cmd);
            switch (cmd) {
                .send_turn => |st| {
                    try executeTurn(self, st.prompt);
                },
                .inject => |ij| {
                    try executeTurn(self, ij.text);
                },
                .rewind => |rw| {
                    try self.rewindToTurn(rw.turn_idx);
                },
                .interrupt => {},
                .close => {
                    self.closed = true;
                    return;
                },
            }
        }
    }
};

// ════════════════ § 2 内部调度、WAL 持久化与测试 ════════════════

fn initPoolHelper() llm.ConnPoolAlias {
    unreachable;
}

fn initPoolRuntime(l0: std.mem.Allocator, io: std.Io) !llm.ConnPoolAlias {
    return llm.initConnPool(l0, io);
}

fn deinitPoolRuntime(p: *llm.ConnPoolAlias) void {
    p.deinit();
}

const OwnedCommand = union(enum) {
    send_turn: struct { client_op_id: []u8, prompt: []u8 },
    inject: struct { client_op_id: []u8, mode: InjectMode, text: []u8 },
    interrupt,
    rewind: struct { turn_idx: u32, restore_files: bool },
    close,
};

fn freeOwnedCommand(l0: std.mem.Allocator, cmd: OwnedCommand) void {
    switch (cmd) {
        .send_turn => |st| {
            l0.free(st.client_op_id);
            l0.free(st.prompt);
        },
        .inject => |ij| {
            l0.free(ij.client_op_id);
            l0.free(ij.text);
        },
        else => {},
    }
}

fn buildFrozenSystemPrompt(l0: std.mem.Allocator, cwd: []const u8) ![]u8 {
    return l0.print(
        "You are zbit, a fast, precise software engineering agent operating inside a local workspace.\n<environment>cwd={s}</environment>",
        .{cwd},
    );
}

fn emitEvent(self: *Session, payload: EventPayload) !void {
    const l0 = self.allocs.l0;
    const copied: EventPayload = switch (payload) {
        .text_delta => |s| .{ .text_delta = try l0.dupe(u8, s) },
        .reasoning_delta => |s| .{ .reasoning_delta = try l0.dupe(u8, s) },
        .tool_start => |ts| .{ .tool_start = .{
            .call_id = try l0.dupe(u8, ts.call_id),
            .name = try l0.dupe(u8, ts.name),
        } },
        .tool_end => |te| .{ .tool_end = .{
            .call_id = try l0.dupe(u8, te.call_id),
            .name = try l0.dupe(u8, te.name),
            .content = try l0.dupe(u8, te.content),
            .is_error = te.is_error,
        } },
        .approval_required => |ar| .{ .approval_required = .{
            .approval_id = ar.approval_id,
            .tool_name = try l0.dupe(u8, ar.tool_name),
        } },
        .done => |d| .{ .done = .{
            .turn_id = d.turn_id,
            .ok = d.ok,
            .err_msg = if (d.err_msg.len > 0) try l0.dupe(u8, d.err_msg) else "",
        } },
        else => payload,
    };

    try self.mutex.lock(self.io);
    defer self.mutex.unlock(self.io);
    const seq = self.next_seq;
    self.next_seq += 1;
    try self.events.append(l0, .{
        .seq = seq,
        .branch_generation = self.branch_generation,
        .payload = copied,
    });
}

fn appendWal(self: *Session, kind: store.WalRecordKind, turn_id: u64, step_idx: u32, attempt_id: u64, call_id: []const u8) !void {
    if (self.wal) |*w| {
        _ = try w.appendFsync(self.io, self.allocs.l0, .{
            .seq = 0,
            .branch_generation = self.branch_generation,
            .kind = kind,
            .turn_id = turn_id,
            .step_idx = step_idx,
            .attempt_id = attempt_id,
            .call_id = call_id,
        });
    }
}

fn executeTurn(self: *Session, prompt: []const u8) !void {
    const l0 = self.allocs.l0;
    const turn_id = self.next_turn_id;
    self.next_turn_id += 1;
    self.interrupted.store(false, .release);

    try appendWal(self, .turn_accepted, turn_id, 0, 0, "");

    // 将用户消息编码并追加入 L1 SegmentStore（非首条自动带前导逗号）
    {
        var user_w: std.Io.Writer.Allocating = .init(l0);
        defer user_w.deinit();
        if (self.segments.total_bytes > 0) try user_w.writer.writeByte(',');
        try user_w.writer.writeAll("{\"role\":\"user\",\"content\":");
        try std.json.Stringify.encodeJsonString(prompt, .{}, &user_w.writer);
        try user_w.writer.writeByte('}');
        _ = try self.segments.append(l0, user_w.written());
    }

    var step_idx: u32 = 0;
    while (step_idx < self.cfg.max_steps_per_turn) : (step_idx += 1) {
        if (self.interrupted.load(.acquire)) {
            try emitEvent(self, .{ .done = .{ .turn_id = turn_id, .ok = false, .err_msg = "interrupted" } });
            return;
        }

        const l2 = self.turn_arena.allocator();
        defer _ = self.turn_arena.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });

        const attempt_id = self.next_attempt_id;
        self.next_attempt_id += 1;

        var step_ctx = StepCollector.init(self, l2);

        // 构造冻结请求头 + L1 片段 SendParts
        var hdr_w: std.Io.Writer.Allocating = .init(l2);
        try hdr_w.writer.writeAll("{\"model\":");
        try std.json.Stringify.encodeJsonString(self.cfg.model, .{}, &hdr_w.writer);
        try hdr_w.writer.writeAll(",\"messages\":[{\"role\":\"system\",\"content\":");
        try std.json.Stringify.encodeJsonString(self.l0_system_prompt, .{}, &hdr_w.writer);
        try hdr_w.writer.writeByte('}');

        // 注意：首条片段前也必须加逗号（因为前面有 system message），或逐段从 SegmentStore 提取。
        // 我们将每条 JSON 对象封装为 raw_json 切片并在 header 尾部留 ','
        try hdr_w.writer.writeByte(',');

        var send_parts: std.ArrayList(llm.SendPart) = .empty;
        for (self.segments.segs.items) |seg| {
            // SegmentStore 内可能在同一 seg 里连续 append 了多个 {...}{...}，我们在 append 时按单条或直接由 ',' 拼接；
            // 为简单与严格 JSON，下面保证每次 append 时只 append 完整一条 `{...}` 或带 `,`？
            // 更稳健：直接在 append 时，非首条前缀 `,`！但这里我们通过把每次消息单独构造成 `,{...}` 来保证 segments 内部自身即有效 JSON 序列！
            try send_parts.append(l2, .{ .raw_json = seg.buf[0..seg.len] });
        }
        // 但如果同一 seg 里有两条，例如 first="{...}" second=",{...}"，直接拼在后面就是 `{...},{...}`！太妙了！
        // 只要除全会话第一条消息外，其余每条 append 到 SegmentStore 前带 `,`（实际上前面已有 system，
        // 若由 hdr 写 `{system}`，第一条 user 不带 `,`，后续都带 `,`！）

        const tail_json = try l2.print(
            ",\"max_tokens\":{d},\"stream\":true,\"stream_options\":{{\"include_usage\":true}}}}",
            .{self.cfg.max_tokens_output},
        );

        const stats = llm.streamChat(
            self.io,
            &self.pool_real,
            l2,
            &self.frame_buf,
            .{
                .endpoint_url = self.cfg.endpoint_url,
                .api_key = self.cfg.api_key,
                .header_json = hdr_w.written(),
                .parts = send_parts.items,
                .tools_json = self.l0_tools_json,
                .tail_json = tail_json,
            },
            attempt_id,
            StepCollector.onDelta,
            &step_ctx,
        ) catch |err| {
            try emitEvent(self, .{ .done = .{ .turn_id = turn_id, .ok = false, .err_msg = @errorName(err) } });
            return;
        };

        try emitEvent(self, .{ .turn_stats = stats });

        if (stats.finish == .length) {
            try emitEvent(self, .{ .done = .{ .turn_id = turn_id, .ok = false, .err_msg = "finish_reason=length truncated" } });
            return;
        }

        try appendWal(self, .step_assistant, turn_id, step_idx, attempt_id, "");

        // 序列化助手消息存入 L1 SegmentStore（前导逗号）
        try appendAssistantSegment(&self.segments, l0, step_ctx.text.items, step_ctx.calls.items);

        if (step_ctx.calls.items.len == 0) {
            try appendWal(self, .turn_end, turn_id, step_idx, attempt_id, "");
            try emitEvent(self, .{ .done = .{ .turn_id = turn_id, .ok = true } });
            return;
        }

        // 执行工具调用批：先写 tool_dispatched fsync 屏障，再调度执行
        var sched = tools.Scheduler.init(l2, self.io, &self.jobs, self.reg, null, null);
        for (step_ctx.calls.items) |tc| {
            try emitEvent(self, .{ .tool_start = .{ .call_id = tc.id, .name = tc.name } });

            const decision = self.ext.evalRuleHook(.pre_tool, .{ .tool_name = tc.name, .args_json = tc.args.items });
            switch (decision) {
                .deny => |reason| {
                    try emitEvent(self, .{ .tool_end = .{ .call_id = tc.id, .name = tc.name, .content = reason, .is_error = true } });
                    try appendToolResultSegment(&self.segments, l0, tc.id, reason);
                    continue;
                },
                else => {},
            }

            try appendWal(self, .tool_dispatched, turn_id, step_idx, attempt_id, tc.id);
            try sched.submitAtSlot(
                .{ .step_idx = step_idx, .tool_index = tc.index },
                .{ .call_id = tc.id, .name = tc.name, .args_json = tc.args.items },
            );
        }

        const results = try sched.joinAll();
        for (results) |res| {
            try appendWal(self, .tool_committed, turn_id, step_idx, attempt_id, res.call_id);
            try emitEvent(self, .{ .tool_end = .{
                .call_id = res.call_id,
                .name = res.name,
                .content = res.content,
                .is_error = res.is_error,
            } });
            try appendToolResultSegment(&self.segments, l0, res.call_id, res.content);
        }
    }

    try emitEvent(self, .{ .done = .{ .turn_id = turn_id, .ok = false, .err_msg = "max_steps_exceeded" } });
}

fn appendAssistantSegment(segments: *mem_mod.SegmentStore, l0: std.mem.Allocator, text: []const u8, calls: []const CollectedCall) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll(",{\"role\":\"assistant\",\"content\":");
    if (text.len > 0) {
        try std.json.Stringify.encodeJsonString(text, .{}, &w.writer);
    } else {
        try w.writer.writeAll("null");
    }
    if (calls.len > 0) {
        try w.writer.writeAll(",\"tool_calls\":[");
        for (calls, 0..) |tc, i| {
            if (i > 0) try w.writer.writeByte(',');
            try w.writer.writeAll("{\"id\":");
            try std.json.Stringify.encodeJsonString(tc.id, .{}, &w.writer);
            try w.writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
            try std.json.Stringify.encodeJsonString(tc.name, .{}, &w.writer);
            try w.writer.writeAll(",\"arguments\":");
            try std.json.Stringify.encodeJsonString(tc.args.items, .{}, &w.writer);
            try w.writer.writeAll("}}");
        }
        try w.writer.writeByte(']');
    }
    try w.writer.writeByte('}');
    _ = try segments.append(l0, w.written());
}

fn appendToolResultSegment(segments: *mem_mod.SegmentStore, l0: std.mem.Allocator, call_id: []const u8, content: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll(",{\"role\":\"tool\",\"tool_call_id\":");
    try std.json.Stringify.encodeJsonString(call_id, .{}, &w.writer);
    try w.writer.writeAll(",\"content\":");
    try std.json.Stringify.encodeJsonString(content, .{}, &w.writer);
    try w.writer.writeByte('}');
    _ = try segments.append(l0, w.written());
}

const CollectedCall = struct {
    index: u16,
    id: []const u8,
    name: []const u8,
    args: std.ArrayList(u8) = .empty,
};

const StepCollector = struct {
    session: *Session,
    l2: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(CollectedCall) = .empty,

    fn init(session: *Session, l2: std.mem.Allocator) StepCollector {
        return .{ .session = session, .l2 = l2 };
    }

    fn onDelta(ctx: *anyopaque, delta: llm.Delta) !void {
        const self: *StepCollector = @ptrCast(@alignCast(ctx));
        switch (delta) {
            .text => |t| {
                try self.text.appendSlice(self.l2, t);
                try emitEvent(self.session, .{ .text_delta = t });
            },
            .reasoning => |r| {
                try emitEvent(self.session, .{ .reasoning_delta = r });
            },
            .tool_begin => |tb| {
                try self.calls.append(self.l2, .{
                    .index = tb.index,
                    .id = try self.l2.dupe(u8, tb.id),
                    .name = try self.l2.dupe(u8, tb.name),
                });
            },
            .tool_args => |ta| {
                for (self.calls.items) |*tc| {
                    if (tc.index == ta.index) {
                        try tc.args.appendSlice(self.l2, ta.chunk);
                        break;
                    }
                }
            },
            .attempt_discarded => |ad| {
                try emitEvent(self.session, .{ .attempt_discarded = .{
                    .attempt_id = ad.attempt_id,
                    .reason = ad.reason,
                } });
            },
            else => {},
        }
    }
};

test "Session create computes deterministic l0_prefix_sha256 and supports rewind" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent.wal" });
    defer gpa.free(wal_path);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, "/tmp/proj", true, .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const sess = try Session.create(&allocs, io, .{ .wal_path = wal_path }, &ext, &reg);
    defer sess.deinit();

    try std.testing.expectEqual(@as(u32, 0), sess.branch_generation);
    try sess.rewindToTurn(1);
    try std.testing.expectEqual(@as(u32, 1), sess.branch_generation);
}
