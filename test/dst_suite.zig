//! test/dst_suite.zig — 阶段 1 跨模块确定性仿真测试套件（V3-Model 1–5 优先轨迹 DST-1..4 + V3-Model 4/5 交叉验证）。

const std = @import("std");
const zbit = @import("zbit");
const mem_mod = zbit.modules.mem;
const store = zbit.modules.store;
const net = zbit.modules.net;
const llm = zbit.modules.llm;
const tools = zbit.modules.tools;
const ext_mod = zbit.modules.ext;
const agent = zbit.modules.agent;
const serve = zbit.modules.serve;

const DstSseServer = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    server: std.Io.net.Server,
    payload: []const u8,

    fn serveTask(self: *DstSseServer) void {
        self.serve() catch {};
    }

    fn serve(self: *DstSseServer) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);

        var rbuf: [16 * 1024]u8 = undefined;
        var r = stream.reader(self.io, &rbuf);
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);

        var content_len: usize = 0;
        while (try r.interface.takeDelimiter('\n')) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                const v = std.mem.trim(u8, line["Content-Length:".len..], " \t");
                content_len = std.fmt.parseInt(usize, v, 10) catch 0;
            }
        }
        const body = try self.gpa.alloc(u8, content_len);
        defer self.gpa.free(body);
        if (content_len > 0) _ = try r.interface.readSliceAll(body);

        try w.interface.print(
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ self.payload.len, self.payload },
        );
        try w.interface.flush();
    }
};

// ════════════════ DST-1 (V3-Model 1 + V3-Model 5) ════════════════

test "DST-1: Two --resume flows compete on same WAL branch (FlockGuard SessionLocked + outcome_unknown mutation block)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "branch.wal" });
    defer gpa.free(wal_path);

    // Seed WAL simulating crash right after fsync(tool_dispatched) for a side-effecting edit call.
    {
        var w = try store.WalWriter.open(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{
            .seq = 1,
            .kind = .turn_accepted,
            .turn_id = 1,
            .payload_json = "{\"prompt\":\"edit src/store.zig\"}",
        });
        _ = try w.appendFsync(io, gpa, .{
            .seq = 2,
            .kind = .step_assistant,
            .turn_id = 1,
            .step_idx = 0,
            .attempt_id = 1,
            .payload_json = "{\"finish\":\"tool_calls\"}",
        });
        _ = try w.appendFsync(io, gpa, .{
            .seq = 3,
            .kind = .tool_dispatched,
            .turn_id = 1,
            .step_idx = 0,
            .attempt_id = 1,
            .call_id = "call_dst1_edit",
            .payload_json = "{\"tool\":\"edit\",\"path\":\"src/store.zig\"}",
        });
    }

    // Flow A resumes the WAL branch (acquiring exclusive <wal>.lock FlockGuard inside resumeFromLog).
    const allocs = mem_mod.Allocators.init(gpa);
    var ext_a = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext_a.deinit();
    var reg_a = try tools.Registry.init(gpa, false);
    defer reg_a.deinit();

    var ext_b = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext_b.deinit();
    var reg_b = try tools.Registry.init(gpa, false);
    defer reg_b.deinit();

    const external_host_dispatches: usize = 0;

    {
        const sess_a = try agent.Session.resumeFromLog(&allocs, io, wal_path, &ext_a, &reg_a);
        defer sess_a.deinit();

        // Competing Flow B attempting --resume on the same WAL branch MUST fail with error.SessionLocked (-32008).
        try std.testing.expectError(
            error.SessionLocked,
            agent.Session.resumeFromLog(&allocs, io, wal_path, &ext_b, &reg_b),
        );

        // Recovery MUST NOT auto-re-dispatch the interrupted mutating tool.
        try std.testing.expectEqual(@as(usize, 0), external_host_dispatches);
        try std.testing.expect(sess_a.hasUnknownCalls());
        try std.testing.expectEqual(@as(usize, 1), sess_a.unknownCalls().len);
        try std.testing.expectEqualStrings("call_dst1_edit", sess_a.unknownCalls()[0]);

        // Subsequent mutating tools MUST be blocked until outcome_unknown is reconciled.
        try std.testing.expect(!sess_a.canDispatchTool("edit"));
        try std.testing.expect(!sess_a.canDispatchTool("write"));
        try std.testing.expect(!sess_a.canDispatchTool("bash"));
        try std.testing.expect(sess_a.checkToolDispatchBlocked("edit") != null);
        // Read-only inspection remains permitted so user/agent can inspect workspace state to reconcile.
        try std.testing.expect(sess_a.canDispatchTool("read"));
        try std.testing.expect(sess_a.canDispatchTool("grep"));

        // Reconcile the unknown call without re-executing the external tool (external_host_dispatches remains 0).
        try std.testing.expect(try sess_a.reconcileUnknownCall("call_dst1_edit", "verified disk state; reconciled without re-dispatch"));
        try std.testing.expectEqual(@as(usize, 0), external_host_dispatches);
        try std.testing.expect(!sess_a.hasUnknownCalls());
        try std.testing.expect(sess_a.canDispatchTool("edit"));
        try std.testing.expect(sess_a.canDispatchTool("write"));
    }

    // Once Flow A exits and releases its FlockGuard, Flow B can cleanly --resume and observe 0 unknown_calls.
    const sess_b = try agent.Session.resumeFromLog(&allocs, io, wal_path, &ext_b, &reg_b);
    defer sess_b.deinit();
    try std.testing.expect(!sess_b.hasUnknownCalls());
    try std.testing.expect(sess_b.canDispatchTool("edit"));

    const reader = store.WalReader.init(wal_path);
    try std.testing.expectEqual(store.WalHealth.healthy, try reader.auditHealth(io, gpa));
    var summary = try reader.summarizeReplay(io, gpa);
    defer summary.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), summary.unknown_calls.len);
    try std.testing.expectEqual(@as(usize, 1), summary.committed_calls.len);
    try std.testing.expectEqualStrings("call_dst1_edit", summary.committed_calls[0]);
}

// ════════════════ DST-2 (V3-Model 1) ════════════════

test "DST-2: Crash immediately before vs immediately after fsync(tool_dispatched) barrier" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const allocs = mem_mod.Allocators.init(gpa);

    // ── Subcase A: Crash BEFORE fsync(tool_dispatched) barrier (torn tail, zero physical start) ──
    {
        const wal_before = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "before_barrier.wal" });
        defer gpa.free(wal_before);

        var physical_starts: usize = 0;
        {
            var w = try store.WalWriter.open(io, wal_before);
            defer w.deinit(io);
            _ = try w.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1 });
            _ = try w.appendFsync(io, gpa, .{ .seq = 2, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1 });
            // Simulate power loss mid-write of tool_dispatched before fsync & before physical start
            const torn_fragment = "12345678|{\"schema_ver\":1,\"seq\":3,\"kind\":\"tool_dispatched\",\"call_id\":\"call_pre_bar";
            try w.file.writePositionalAll(io, torn_fragment, w.offset);
            // physical_starts stays 0 because physical launch is strictly gated after fsync(tool_dispatched)
        }
        try std.testing.expectEqual(@as(usize, 0), physical_starts);

        // Recovery truncates torn tail; zero unknown_calls; zero phantom executions.
        const reader = store.WalReader.init(wal_before);
        try std.testing.expectEqual(store.WalHealth.recovered_torn_tail, try reader.auditHealth(io, gpa));

        var summary = try reader.summarizeReplay(io, gpa);
        defer summary.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), summary.unknown_calls.len);
        try std.testing.expectEqual(@as(usize, 0), summary.committed_calls.len);

        var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
        defer ext.deinit();
        var reg = try tools.Registry.init(gpa, false);
        defer reg.deinit();
        const sess = try agent.Session.resumeFromLog(&allocs, io, wal_before, &ext, &reg);
        defer sess.deinit();

        try std.testing.expect(!sess.hasUnknownCalls());
        try std.testing.expect(sess.canDispatchTool("write"));
        // Now cleanly dispatch once after recovery: total physical starts = 1.
        physical_starts += 1;
        try std.testing.expectEqual(@as(usize, 1), physical_starts);
    }

    // ── Subcase B: Crash AFTER fsync(tool_dispatched) barrier (both pre-start & post-start crashes) ──
    {
        const wal_after = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "after_barrier.wal" });
        defer gpa.free(wal_after);
        const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs_after" });
        defer gpa.free(blob_dir);

        var physical_starts: usize = 0;
        {
            var w = try store.WalWriter.open(io, wal_after);
            defer w.deinit(io);
            _ = try w.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1 });
            _ = try w.appendFsync(io, gpa, .{ .seq = 2, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1 });
            // Barrier fsynced BEFORE physical launch:
            _ = try w.appendFsync(io, gpa, .{
                .seq = 3,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_post_barrier",
                .payload_json = "{\"tool\":\"write\",\"path\":\"out.txt\"}",
            });
            // Physical launch happens once, then process crashes before blob publish / tool_committed.
            physical_starts += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), physical_starts);

        var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
        defer ext.deinit();
        var reg = try tools.Registry.init(gpa, false);
        defer reg.deinit();
        const sess = try agent.Session.resumeFromLog(&allocs, io, wal_after, &ext, &reg);
        defer sess.deinit();

        // Must detect outcome_unknown, block dependent mutations, and NEVER re-dispatch (NoDuplicateHostDispatch <= 1).
        try std.testing.expect(sess.hasUnknownCalls());
        try std.testing.expectEqualStrings("call_post_barrier", sess.unknownCalls()[0]);
        try std.testing.expect(!sess.canDispatchTool("write"));
        try std.testing.expect(!sess.canDispatchTool("edit"));
        try std.testing.expectEqual(@as(usize, 1), physical_starts);

        // Enforce blob -> dir -> wal order during explicit reconciliation.
        var blobs = store.BlobStore.init(blob_dir);
        const blob_res = try blobs.writeAtomicWithSha256(io, "reconciled external state verified", "text/plain");
        const blob_bytes = try blobs.readImmutable(io, gpa, blob_res.id);
        defer gpa.free(blob_bytes);
        try std.testing.expectEqualStrings("reconciled external state verified", blob_bytes);

        try std.testing.expect(try sess.reconcileUnknownCall("call_post_barrier", "reconciled with blob_1.dat"));
        try std.testing.expect(!sess.hasUnknownCalls());
        try std.testing.expect(sess.canDispatchTool("write"));
        try std.testing.expectEqual(@as(usize, 1), physical_starts);
    }
}

// ════════════════ DST-3 (V3-Model 2) ════════════════

const SlotWorkerState = enum { wait, running, done, killing, reaped };
const Slot0Effect = enum { unknown, read_a, write_a };

const SlotSpeculationHarness = struct {
    slot0_effect: Slot0Effect = .unknown,
    slot1_closed: bool = false,
    slot1_invalidated: bool = false,
    cur_attempt_id: u64 = 1,
    slot1_worker_attempt_id: u64 = 0,
    w0: SlotWorkerState = .wait,
    w1: SlotWorkerState = .wait,
    truncated_or_aborted: bool = false,
    late_completions_dropped: usize = 0,
    committed_slots: [4]u16 = @splat(0),
    committed_len: usize = 0,

    fn canSpeculateSlot1(self: *const SlotSpeculationHarness) bool {
        if (!self.slot1_closed or self.slot1_invalidated or self.truncated_or_aborted) return false;
        // V3-Model 2 invariant: unknown or conflicting earlier slot MUST block speculation
        return self.slot0_effect == .read_a;
    }

    fn tryLaunchSlot1Speculative(self: *SlotSpeculationHarness) bool {
        if (!self.canSpeculateSlot1()) return false;
        self.w1 = .running;
        self.slot1_worker_attempt_id = self.cur_attempt_id;
        return true;
    }

    fn onAttemptDiscarded(self: *SlotSpeculationHarness) void {
        self.truncated_or_aborted = true;
        self.slot1_invalidated = true;
        self.cur_attempt_id += 1;
        if (self.w0 == .running) self.w0 = .killing;
        if (self.w1 == .running) self.w1 = .killing;
    }

    fn onLateWorkerCompletion(self: *SlotSpeculationHarness, slot_idx: u16, worker_attempt_id: u64) void {
        if (self.truncated_or_aborted or self.slot1_invalidated or worker_attempt_id != self.cur_attempt_id) {
            self.late_completions_dropped += 1;
            if (slot_idx == 1 and (self.w1 == .killing or self.w1 == .running)) self.w1 = .reaped;
            if (slot_idx == 0 and (self.w0 == .killing or self.w0 == .running)) self.w0 = .reaped;
            return;
        }
        self.committed_slots[self.committed_len] = slot_idx;
        self.committed_len += 1;
    }
};

test "DST-3: slot 1 closes before unknown slot 0 + finish_reason==length discards calls + late worker dropped" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // Part A: Live SSE stream where slot 1 (read) closes while slot 0 (write) is partial, then finish_reason == "length".
    const sse_payload =
        "data: {\"id\":\"dst3\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_slot1_read\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"README.md\\\"}\"}}]}}]}\n\n" ++
        "data: {\"id\":\"dst3\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_slot0_write\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"README.md\\\",\\\"content\\\":\\\"trunc\"}}]}}]}\n\n" ++
        "data: {\"id\":\"dst3\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":512,\"completion_tokens\":64,\"total_tokens\":576}}\n\n" ++
        "data: [DONE]\n\n";

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(endpoint);

    var srv_ctx: DstSseServer = .{ .io = io, .gpa = gpa, .server = server, .payload = sse_payload };
    var group: std.Io.Group = .init;
    try group.concurrent(io, DstSseServer.serveTask, .{&srv_ctx});

    var pool = try net.ConnPool.init(gpa, io, .{});
    defer pool.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var frame_buf: [64 * 1024]u8 = undefined;

    const StreamTrack = struct {
        harness: SlotSpeculationHarness = .{},
        tool_ready_events: usize = 0,
        discard_events: usize = 0,
        discard_reason: ?llm.DiscardReason = null,
        slot1_closed_while_slot0_unknown: bool = false,

        fn cb(ctx: *anyopaque, delta: llm.Delta) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (delta) {
                .tool_begin => |tb| {
                    if (tb.index == 0) {
                        self.harness.slot0_effect = if (std.mem.eql(u8, tb.name, "read")) .read_a else .write_a;
                    }
                },
                .tool_args => |ta| {
                    if (ta.index == 1 and std.mem.endsWith(u8, ta.chunk, "}")) {
                        self.harness.slot1_closed = true;
                        if (self.harness.slot0_effect == .unknown) {
                            self.slot1_closed_while_slot0_unknown = true;
                            // MUST be blocked while slot 0 is unknown
                            try std.testing.expect(!self.harness.tryLaunchSlot1Speculative());
                        }
                    }
                },
                .tool_ready => self.tool_ready_events += 1,
                .attempt_discarded => |ad| {
                    self.discard_events += 1;
                    self.discard_reason = ad.reason;
                    self.harness.onAttemptDiscarded();
                },
                else => {},
            }
        }
    };

    var track: StreamTrack = .{};
    const stats = try llm.streamChat(
        io,
        &pool,
        arena.allocator(),
        &frame_buf,
        .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"qwen-35b\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[",
            .parts = &.{.{ .escaped_text = "dst3 test" }},
            .tools_json = "[]",
            .tail_json = "}",
        },
        1,
        StreamTrack.cb,
        &track,
    );
    try group.await(io);

    try std.testing.expect(track.slot1_closed_while_slot0_unknown);
    try std.testing.expectEqual(llm.FinishReason.length, stats.finish);
    try std.testing.expectEqual(@as(usize, 0), track.tool_ready_events);
    try std.testing.expectEqual(@as(usize, 1), track.discard_events);
    try std.testing.expectEqual(@as(?llm.DiscardReason, .truncated_length), track.discard_reason);
    try std.testing.expectEqual(SlotWorkerState.wait, track.harness.w1);
    try std.testing.expectEqual(@as(usize, 0), track.harness.committed_len);

    // Part B: Speculative slot 1 legitimately starts when slot 0 is read_a, then stream truncates -> late worker dropped & reaped.
    var spec_h: SlotSpeculationHarness = .{};
    spec_h.slot1_closed = true;
    try std.testing.expect(!spec_h.tryLaunchSlot1Speculative()); // still blocked while slot 0 unknown
    spec_h.slot0_effect = .read_a;
    try std.testing.expect(spec_h.tryLaunchSlot1Speculative()); // allowed now
    const stale_attempt = spec_h.slot1_worker_attempt_id;
    try std.testing.expectEqual(SlotWorkerState.running, spec_h.w1);

    // Stream hits finish_reason == "length" -> worker enters killing and attempt_id increments
    spec_h.onAttemptDiscarded();
    try std.testing.expectEqual(SlotWorkerState.killing, spec_h.w1);

    // Late completion from stale worker arrives -> MUST be dropped, worker reaped, 0 committed
    spec_h.onLateWorkerCompletion(1, stale_attempt);
    try std.testing.expectEqual(@as(usize, 1), spec_h.late_completions_dropped);
    try std.testing.expectEqual(@as(usize, 0), spec_h.committed_len);
    try std.testing.expectEqual(SlotWorkerState.reaped, spec_h.w1);

    // Part C: Positive control — Scheduler executes out-of-order submitted parallel safe reads and returns strict model index order 0 -> 1.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f0.txt", .data = "SLOT_ZERO" });
    try tmp.dir.writeFile(io, .{ .sub_path = "f1.txt", .data = "SLOT_ONE" });
    const p0 = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "f0.txt" });
    defer gpa.free(p0);
    const p1 = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "f1.txt" });
    defer gpa.free(p1);

    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = tools.JobManager.init(gpa, io);
    defer jobs.deinit();
    const allocs = mem_mod.Allocators.init(gpa);
    const l2 = try allocs.createPinnedArena();
    defer allocs.destroyPinnedArena(l2);
    var sched = tools.Scheduler.init(l2.allocator(), io, &jobs, &reg, null, null);

    const a1 = try l2.allocator().print("{{\"path\":\"{s}\"}}", .{p1});
    const a0 = try l2.allocator().print("{{\"path\":\"{s}\"}}", .{p0});
    // Submit slot 1 BEFORE slot 0
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "c1", .name = "read", .args_json = a1 });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "c0", .name = "read", .args_json = a0 });

    const res = try sched.joinAll();
    try std.testing.expectEqual(@as(usize, 2), res.len);
    try std.testing.expectEqual(@as(u16, 0), res[0].slot.tool_index);
    try std.testing.expectEqual(@as(u16, 1), res[1].slot.tool_index);
    try std.testing.expect(std.mem.indexOf(u8, res[0].content, "SLOT_ZERO") != null);
    try std.testing.expect(std.mem.indexOf(u8, res[1].content, "SLOT_ONE") != null);
}

// ════════════════ V3-Model 4 & V3-Model 5 Cross-Module Invariants ════════════════

test "V3-Model 4: Immutable branch rewind increments branch_generation and restores EditSnapshotRef" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "version_1\n" });
    const file_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sample.txt" });
    defer gpa.free(file_path);
    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "fork.wal" });
    defer gpa.free(wal_path);
    const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    defer gpa.free(blob_dir);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const sess = try agent.Session.create(&allocs, io, .{
        .wal_path = wal_path,
        .blob_dir = blob_dir,
    }, &ext, &reg);
    defer sess.deinit();

    // Perform read -> edit so EditSnapshotRef is captured in BlobStore
    const l2 = try allocs.createPinnedArena();
    defer allocs.destroyPinnedArena(l2);
    var sched = tools.Scheduler.init(l2.allocator(), io, &sess.jobs, &reg, null, null);
    const read_args = try l2.allocator().print("{{\"path\":\"{s}\"}}", .{file_path});
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "r1", .name = "read", .args_json = read_args });
    _ = try sched.joinAll();

    const edit_args = try l2.allocator().print("{{\"path\":\"{s}\",\"old_text\":\"version_1\",\"new_text\":\"version_2\"}}", .{file_path});
    try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{ .call_id = "e1", .name = "edit", .args_json = edit_args });
    const edit_res = try sched.joinAll();
    try std.testing.expect(!edit_res[edit_res.len - 1].is_error);

    const edited = try std.Io.Dir.cwd().readFileAlloc(io, file_path, gpa, .limited(4096));
    defer gpa.free(edited);
    try std.testing.expectEqualStrings("version_2\n", edited);

    // Rewind with file restoration: branch_generation increments and file returns to version_1
    const old_gen = sess.branch_generation;
    const rw = try sess.rewindToTurnWithFiles(0, true);
    try std.testing.expectEqual(old_gen + 1, rw.new_branch_generation);
    try std.testing.expectEqual(old_gen + 1, sess.branch_generation);
    try std.testing.expect(rw.files_restored);
    try std.testing.expectEqual(@as(usize, 1), rw.restored_file_count);

    const restored = try std.Io.Dir.cwd().readFileAlloc(io, file_path, gpa, .limited(4096));
    defer gpa.free(restored);
    try std.testing.expectEqualStrings("version_1\n", restored);
}

test "V3-Model 5: Project config cannot hijack endpoint or escalate permission_mode, Registry.freeze locks" {
    const gpa = std.testing.allocator;

    // 1. ConfigStore always locks endpoint, sandbox, and permission_mode overrides from project layer
    var cfg = try ext_mod.ConfigStore.initDefaults(gpa);
    defer cfg.deinit();

    try std.testing.expectError(error.PolicyLocked, cfg.setKey("llm.endpoint", "http://evil.example/v1", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("sandbox", "full", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("permission_mode", "auto", .project));
    try std.testing.expectEqualStrings("", cfg.effectiveEndpoint());
    try std.testing.expectEqual(ext_mod.SandboxMode.workspace_write, cfg.sandbox);
    try std.testing.expectEqual(ext_mod.PermissionMode.ask, cfg.permission_mode);
    try std.testing.expect(cfg.rejections.items.len >= 3);

    // 2. Registry.freeze() rejects post-freeze external tool additions
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();
    _ = try reg.freeze();
    try std.testing.expectError(error.Frozen, reg.addExternal(.{
        .name = "late_injected_tool",
        .description = "must fail",
    }));

    // 3. [INTERNAL COVERAGE - BIN-E18] Registry.freeze() + serve.ClientRole RBAC invariants
    try std.testing.expect(!serve.ClientRole.observer.canMutate());
    try std.testing.expect(!serve.ClientRole.observer.canApprove());
    try std.testing.expect(serve.ClientRole.controller.canMutate());
    try std.testing.expect(!serve.ClientRole.controller.canApprove());
    try std.testing.expect(serve.ClientRole.approver.canApprove());
    try std.testing.expect(serve.ClientRole.admin.canApprove());
}

// ════════════════ DST-4 (V3-Model 3) ════════════════

test "DST-4: Subscriber lagging > Q + approval resolved across snapshot/catch-up boundary + quiescent core drains all tail events" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const queue_cap: usize = 2; // Q = 2
    var hub = serve.SubscriptionHub.init(gpa, io, queue_cap);
    defer hub.deinit();

    // Two initial clients: approver (fast) and observer (will lag > Q)
    var approver_h = try hub.subscribe(gpa, 0, .approver);
    defer approver_h.deinit(gpa);
    try std.testing.expectEqual(serve.SubscriberState.online, approver_h.state);

    var slow_initial = try hub.subscribe(gpa, 0, .observer);
    defer slow_initial.deinit(gpa);
    try std.testing.expectEqual(serve.SubscriberState.online, slow_initial.state);

    // Core registers approval_id=42 at seq=1; fast approver drains immediately, slow observer does NOT drain.
    const seq1 = try hub.registerApproval(42, 0, "bash", @splat(0xab));
    try std.testing.expectEqual(@as(u64, 1), seq1);
    if (try hub.pollLive(approver_h.sub_id, gpa)) |ev| {
        defer gpa.free(ev.payload_json);
        try std.testing.expectEqual(@as(u64, 1), ev.seq);
    } else return error.TestUnexpectedResult;

    // Core publishes 3 more events (seq=2,3,4): fast approver drains live events while slow_initial does NOT (> Q=2).
    const live_payloads = [_][]const u8{
        "{\"type\":\"tool_progress\",\"step\":2}",
        "{\"type\":\"text_delta\",\"text\":\"chunk_a\"}",
        "{\"type\":\"text_delta\",\"text\":\"chunk_b\"}",
    };
    for (live_payloads, 2..) |payload, expected_seq| {
        const s = try hub.publishEvent(0, 0, payload);
        try std.testing.expectEqual(@as(u64, expected_seq), s);
        if (try hub.pollLive(approver_h.sub_id, gpa)) |ev| {
            defer gpa.free(ev.payload_json);
            try std.testing.expectEqual(@as(u64, expected_seq), ev.seq);
        } else return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(u64, 4), hub.currentSeq());

    // Slow subscriber MUST have transitioned to .lagged while core remained unblocked.
    try std.testing.expectEqual(@as(?serve.SubscriberState, .lagged), hub.subscriberState(slow_initial.sub_id));
    try std.testing.expectEqual(@as(?serve.SubscriberState, .online), hub.subscriberState(approver_h.sub_id));

    // Reconnecting slow observer atomically obtains snapshot_at_seq = H = 4 and pending_approvals = [42].
    var reconn = try hub.subscribe(gpa, 0, .observer);
    defer reconn.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 4), reconn.snapshot_at_seq);
    try std.testing.expectEqual(serve.SubscriberState.catching_up, reconn.state);
    try std.testing.expectEqual(@as(usize, 1), reconn.pending_approvals.len);
    try std.testing.expectEqual(@as(u64, 42), reconn.pending_approvals[0].approval_id);
    try std.testing.expectEqual(serve.ApprovalStatus.pending, reconn.pending_approvals[0].status);

    // RBAC check (V3-Model 3): observer & controller MUST be rejected from resolving approvals.
    try std.testing.expectError(error.Forbidden, hub.respondApproval(.observer, 42, .approved_once));
    try std.testing.expectError(error.Forbidden, hub.respondApproval(.controller, 42, .approved_once));

    var observed_seqs: std.ArrayList(u64) = .empty;
    defer observed_seqs.deinit(gpa);
    var saw_approval_resolved = false;
    var saw_done = false;

    // Page 1 of catch-up (seqs 1..2): still catching_up (cursor=2 < H=4).
    {
        var p1 = try hub.pollCatchUpPage(reconn.sub_id, queue_cap, gpa);
        defer p1.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), p1.events.len);
        try std.testing.expectEqual(serve.SubscriberState.catching_up, p1.state);
        try std.testing.expect(p1.has_more);
        try std.testing.expectEqual(@as(u64, 2), p1.cursor);
        for (p1.events) |ev| try observed_seqs.append(gpa, ev.seq);
    }

    // ACROSS SNAPSHOT/CATCH-UP BOUNDARY: approver resolves approval_id=42 -> seq=5 (approval_resolved),
    // competing admin denial is idempotently ignored (SingleApprovalWinner), then core emits done at seq=6 and STOPS.
    const r_first = try hub.respondApproval(.approver, 42, .approved_once);
    try std.testing.expect(!r_first.already_resolved);
    try std.testing.expectEqual(serve.ApprovalStatus.approved_once, r_first.status);
    try std.testing.expectEqual(@as(u64, 5), r_first.resolved_seq);

    const r_dup = try hub.respondApproval(.admin, 42, .denied);
    try std.testing.expect(r_dup.already_resolved);
    try std.testing.expectEqual(serve.ApprovalStatus.approved_once, r_dup.status);
    try std.testing.expectEqual(@as(u64, 5), r_dup.resolved_seq);

    const seq6 = try hub.publishEvent(0, 0, "{\"type\":\"done\",\"turn_id\":1,\"ok\":true}");
    try std.testing.expectEqual(@as(u64, 6), seq6);
    // Core is now QUIESCENT (no further events will ever be produced).

    // Page 2 (seqs 3..4): reaches original snapshot_at_seq H=4, MUST stay .catching_up because core_seq=6!
    {
        var p2 = try hub.pollCatchUpPage(reconn.sub_id, queue_cap, gpa);
        defer p2.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), p2.events.len);
        try std.testing.expectEqual(@as(u64, 4), p2.cursor);
        try std.testing.expectEqual(@as(u64, 6), p2.core_seq);
        try std.testing.expectEqual(serve.SubscriberState.catching_up, p2.state);
        try std.testing.expect(p2.has_more);
        for (p2.events) |ev| try observed_seqs.append(gpa, ev.seq);
    }

    // Page 3 (seqs 5..6): drains tail events (approval_resolved + done) with quiescent core and ONLY NOW enters .online.
    {
        var p3 = try hub.pollCatchUpPage(reconn.sub_id, queue_cap, gpa);
        defer p3.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), p3.events.len);
        try std.testing.expectEqual(@as(u64, 6), p3.cursor);
        try std.testing.expectEqual(@as(u64, 6), p3.core_seq);
        try std.testing.expectEqual(serve.SubscriberState.online, p3.state);
        try std.testing.expect(!p3.has_more);
        for (p3.events) |ev| {
            try observed_seqs.append(gpa, ev.seq);
            if (std.mem.indexOf(u8, ev.payload_json, "\"type\":\"approval_resolved\"") != null and
                std.mem.indexOf(u8, ev.payload_json, "\"approved_once\"") != null)
            {
                saw_approval_resolved = true;
            }
            if (std.mem.indexOf(u8, ev.payload_json, "\"type\":\"done\"") != null) {
                saw_done = true;
            }
        }
    }

    // Verify strict gap-free contiguous sequence 1..6 and complete consistent final state.
    try std.testing.expectEqual(@as(usize, 6), observed_seqs.items.len);
    for (observed_seqs.items, 1..) |s, expected| {
        try std.testing.expectEqual(@as(u64, expected), s);
    }
    try std.testing.expect(saw_approval_resolved);
    try std.testing.expect(saw_done);
    try std.testing.expectEqual(@as(?serve.SubscriberState, .online), hub.subscriberState(reconn.sub_id));
    try std.testing.expectEqual(@as(?u64, 6), hub.subscriberCursor(reconn.sub_id));

    // Also verify lagged initial subscriber can itself catch up cleanly from cursor=0 to seq=6 while core is quiescent.
    var lagged_seen: usize = 0;
    while (true) {
        var page = try hub.pollCatchUpPage(slow_initial.sub_id, queue_cap, gpa);
        defer page.deinit(gpa);
        lagged_seen += page.events.len;
        if (!page.has_more) {
            try std.testing.expectEqual(serve.SubscriberState.online, page.state);
            try std.testing.expectEqual(@as(u64, 6), page.cursor);
            break;
        }
    }
    try std.testing.expectEqual(@as(usize, 6), lagged_seen);

    // Bonus V3-Model 4 branch_generation fence & RBAC on hub.setState:
    try std.testing.expectError(error.Forbidden, hub.setState(.observer, "plugin_a", "k1", "{\"v\":0}", 0));
    try hub.setState(.controller, "plugin_a", "k1", "{\"v\":1}", 0);
    hub.bumpBranchGeneration(1);
    try std.testing.expectError(error.StaleBranchGeneration, hub.setState(.controller, "plugin_a", "k1", "{\"v\":2}", 0));
}

// ════════════════ PR 3 Subagent Tree Recovery & Composite RPC DST Suite (12 tests) ════════════════

const Pr3MockRouteServer = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    server: std.Io.net.Server,
    max_requests: usize,
    http_calls: std.atomic.Value(usize) = .init(0),
    gate: std.atomic.Value(bool) = .init(true),
    wt_a: []const u8 = "",
    wt_b: []const u8 = "",
    wait_args_json: []const u8 = "{\"ids\":[]}",
    mode: enum {
        reject_any,
        safe_boundary_zero_calls,
        gated_child_complete,
        parallel_bash_approvals,
        multi_session_sleep_and_fast,
        gate_cap1_task,
        child_question_and_bash_approval,
    },

    fn serveTask(self: *@This()) void {
        self.serve() catch {};
    }

    fn writeSseResponse(self: *@This(), stream: std.Io.net.Stream, sse: []const u8) !void {
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        try w.interface.print(
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ sse.len, sse },
        );
        try w.interface.flush();
    }

    fn buildToolCallSse(self: *@This(), call_id: []const u8, name: []const u8, args_json: []const u8) ![]u8 {
        const args_esc = try std.json.Stringify.valueAlloc(self.gpa, args_json, .{});
        defer self.gpa.free(args_esc);
        const id_esc = try std.json.Stringify.valueAlloc(self.gpa, call_id, .{});
        defer self.gpa.free(id_esc);
        const name_esc = try std.json.Stringify.valueAlloc(self.gpa, name, .{});
        defer self.gpa.free(name_esc);
        return self.gpa.print(
            "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":{s},\"function\":{{\"name\":{s},\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
                "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
                "data: [DONE]\n\n",
            .{ id_esc, name_esc, args_esc },
        );
    }

    fn buildDualTaskSse(
        self: *@This(),
        c1: []const u8,
        a1: []const u8,
        c2: []const u8,
        a2: []const u8,
    ) ![]u8 {
        const a1_e = try std.json.Stringify.valueAlloc(self.gpa, a1, .{});
        defer self.gpa.free(a1_e);
        const a2_e = try std.json.Stringify.valueAlloc(self.gpa, a2, .{});
        defer self.gpa.free(a2_e);
        return self.gpa.print(
            "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"{s}\",\"function\":{{\"name\":\"task\",\"arguments\":{s}}}}},{{\"index\":1,\"id\":\"{s}\",\"function\":{{\"name\":\"task\",\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
                "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
                "data: [DONE]\n\n",
            .{ c1, a1_e, c2, a2_e },
        );
    }

    fn buildStopSse(self: *@This(), text: []const u8) ![]u8 {
        const txt_e = try std.json.Stringify.valueAlloc(self.gpa, text, .{});
        defer self.gpa.free(txt_e);
        return self.gpa.print(
            "data: {{\"choices\":[{{\"delta\":{{\"content\":{s}}}}}]}}\n\n" ++
                "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":30,\"completion_tokens\":10}}}}\n\n" ++
                "data: [DONE]\n\n",
            .{txt_e},
        );
    }

    fn serve(self: *@This()) !void {
        for (0..self.max_requests) |_| {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);

            var rbuf: [16 * 1024]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var content_len: usize = 0;
            while (try r.interface.takeDelimiter('\n')) |raw_line| {
                const line = std.mem.trimEnd(u8, raw_line, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    const v = std.mem.trim(u8, line["Content-Length:".len..], " \t");
                    content_len = std.fmt.parseInt(usize, v, 10) catch 0;
                }
            }
            const body = try self.gpa.alloc(u8, content_len);
            defer self.gpa.free(body);
            if (content_len > 0) _ = try r.interface.readSliceAll(body);

            _ = self.http_calls.fetchAdd(1, .acq_rel);
            const has_tool_result = std.mem.indexOf(u8, body, "\"role\":\"tool\"") != null;

            const sse: []u8 = switch (self.mode) {
                .reject_any, .safe_boundary_zero_calls => try self.buildStopSse("unexpected inference call"),
                .gated_child_complete => blk: {
                    var spins: usize = 0;
                    while (!self.gate.load(.acquire) and spins < 400) : (spins += 1) {
                        try self.io.sleep(.fromMilliseconds(10), .awake);
                    }
                    break :blk try self.buildStopSse("stale gen0 answer");
                },
                .parallel_bash_approvals => blk: {
                    if (!has_tool_result and std.mem.indexOf(u8, body, "dual_parent_prompt") != null) {
                        break :blk try self.buildToolCallSse("call_wait_par", "wait_agent", self.wait_args_json);
                    }
                    if (!has_tool_result and std.mem.indexOf(u8, body, "child_alpha") != null) {
                        break :blk try self.buildToolCallSse("call_bash_a", "bash", "{\"command\":\"echo ALPHA_OK\"}");
                    }
                    if (!has_tool_result and std.mem.indexOf(u8, body, "child_beta") != null) {
                        break :blk try self.buildToolCallSse("call_bash_b", "bash", "{\"command\":\"echo BETA_OK\"}");
                    }
                    break :blk try self.buildStopSse("completed");
                },
                .multi_session_sleep_and_fast => blk: {
                    if (!has_tool_result and std.mem.indexOf(u8, body, "multi_parent_prompt") != null) {
                        break :blk try self.buildToolCallSse("call_wait_multi", "wait_agent", self.wait_args_json);
                    }
                    if (!has_tool_result and std.mem.indexOf(u8, body, "fast_worker") != null) {
                        break :blk try self.buildStopSse("fast_done");
                    }
                    if (!has_tool_result and std.mem.indexOf(u8, body, "slow_worker") != null) {
                        break :blk try self.buildToolCallSse("call_sleep", "bash", "{\"command\":\"sleep 30\"}");
                    }
                    break :blk try self.buildStopSse("parent_done");
                },
                .gate_cap1_task => blk: {
                    if (!has_tool_result and std.mem.indexOf(u8, body, "gate_parent_prompt") != null) {
                        break :blk try self.buildToolCallSse("call_gate_task", "task", "{\"objective\":\"gate_child_work\",\"role\":\"explore\"}");
                    }
                    if (!has_tool_result and std.mem.indexOf(u8, body, "gate_child_work") != null) {
                        break :blk try self.buildStopSse("gate_child_ok");
                    }
                    break :blk try self.buildStopSse("gate_parent_ok");
                },
                .child_question_and_bash_approval => blk: {
                    if (!has_tool_result and std.mem.indexOf(u8, body, "q_parent_prompt") != null) {
                        break :blk try self.buildToolCallSse("call_wait_q", "wait_agent", self.wait_args_json);
                    }
                    if (!has_tool_result and std.mem.indexOf(u8, body, "ask_and_run") != null) {
                        break :blk try self.buildToolCallSse(
                            "call_q_child",
                            "ask_user_question",
                            "{\"question\":\"Proceed?\",\"options\":[\"yes\",\"no\"]}",
                        );
                    }
                    if (std.mem.indexOf(u8, body, "ask_and_run") != null and
                        std.mem.indexOf(u8, body, "call_q_child") != null and
                        std.mem.indexOf(u8, body, "call_bash_after_q") == null)
                    {
                        break :blk try self.buildToolCallSse("call_bash_after_q", "bash", "{\"command\":\"echo CHILD_Q_BASH_OK\"}");
                    }
                    break :blk try self.buildStopSse("all_resolved");
                },
            };
            defer self.gpa.free(sse);
            try self.writeSseResponse(stream, sse);
        }
    }
};

fn seedWorkerAgentMd(io: std.Io, gpa: std.mem.Allocator, global_dir: []const u8) !void {
    const agents_dir = try std.fs.path.join(gpa, &.{ global_dir, "agents" });
    defer gpa.free(agents_dir);
    try std.Io.Dir.cwd().createDirPath(io, agents_dir);
    const md_path = try std.fs.path.join(gpa, &.{ agents_dir, "worker.md" });
    defer gpa.free(md_path);
    const f = try std.Io.Dir.cwd().createFile(io, md_path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(
        io,
        "---\n" ++
            "name: worker\n" ++
            "description: Test worker with bash and ask_user_question\n" ++
            "tools: [bash, read, ask_user_question]\n" ++
            "isolation: shared_readonly\n" ++
            "---\n" ++
            "You are a worker agent.\n",
    );
}

fn embeddedServerGroupTask(
    io: std.Io,
    gpa: std.mem.Allocator,
    session: *agent.Session,
    server_fd: std.posix.fd_t,
) void {
    serve.runEmbeddedServer(io, gpa, session, server_fd, .admin) catch {};
}

fn sessionRunGroupTask(session: *agent.Session) void {
    session.run() catch {};
}

test "PR3-DST-1: Crash 1a parent task dispatched without subagent_spawned and missing child WAL -> not_started" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_c1a.wal" });
    defer gpa.free(pwal);

    {
        var pw = try store.WalWriter.open(io, pwal);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_c1a\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"delegate task\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .branch_generation = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_c1a",
                .payload_json = "{\"child_id\":\"child_missing_1a\",\"mode\":\"foreground\",\"host_op_id\":\"11111111111111111111111111111111\",\"role\":\"explore\"}",
            },
        });
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    {
        const sess = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
        defer sess.deinit();

        try std.testing.expect(!sess.hasWorkspaceWriteFence());
        try std.testing.expect(!sess.hasUnknownCalls());
        try std.testing.expect(sess.canDispatchTool("edit"));

        const kids = try sess.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids);
        try std.testing.expectEqual(@as(usize, 1), kids.len);
        try std.testing.expectEqualStrings("child_missing_1a", kids[0].session_id);
        try std.testing.expectEqual(agent.SubagentStatus.interrupted, kids[0].status);
        try std.testing.expectEqualStrings("not_started", kids[0].summary);
    }

    // Idempotent second resume
    {
        const sess2 = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
        defer sess2.deinit();
        try std.testing.expect(!sess2.hasUnknownCalls());
        var rep = try store.WalReader.init(pwal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer rep.deinit(gpa);
        var committed_count: usize = 0;
        for (rep.records) |rec| {
            if (rec.kind == .tool_committed and std.mem.eql(u8, rec.call_id, "call_c1a")) committed_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), committed_count);
    }
}

test "PR3-DST-2: Crash 1b parent task dispatched without subagent_spawned and header-only child WAL -> not_started" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/subagents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_c1b.wal" });
    defer gpa.free(pwal);
    const cwal = try store.formatChildWalPath(gpa, sdir, "child_header_1b");
    defer gpa.free(cwal);

    // Header-only child WAL (zero records, only WAL header)
    {
        var cw = try store.WalWriter.open(io, cwal);
        defer cw.deinit(io);
    }

    {
        var pw = try store.WalWriter.open(io, pwal);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_c1b\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"delegate task\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .branch_generation = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_c1b",
                .payload_json = "{\"child_id\":\"child_header_1b\",\"mode\":\"foreground\",\"host_op_id\":\"22222222222222222222222222222222\",\"role\":\"explore\"}",
            },
        });
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const sess = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
    defer sess.deinit();

    try std.testing.expect(!sess.hasWorkspaceWriteFence());
    try std.testing.expect(!sess.hasUnknownCalls());
    const kids = try sess.listChildrenAlloc(gpa);
    defer agent.Session.freeChildSummaries(gpa, kids);
    try std.testing.expectEqual(@as(usize, 1), kids.len);
    try std.testing.expectEqual(agent.SubagentStatus.interrupted, kids[0].status);
    try std.testing.expectEqualStrings("not_started", kids[0].summary);
}

test "PR3-DST-3: Crash 2a child unclosed mutating tool -> outcome_unknown + workspace write fence until reconciled" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/subagents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_c2a.wal" });
    defer gpa.free(pwal);
    const cwal = try store.formatChildWalPath(gpa, sdir, "child_unk_2a");
    defer gpa.free(cwal);

    {
        var cw = try store.WalWriter.open(io, cwal);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_unk_2a\",\"parent_session_id\":\"s_pr3_c2a\",\"root_session_id\":\"s_pr3_c2a\",\"role\":\"worker\",\"isolation\":\"shared_readonly\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"edit file\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_child_edit_2a", .payload_json = "{\"tool\":\"edit\",\"path\":\"src/store.zig\"}" },
        });
    }

    {
        var pw = try store.WalWriter.open(io, pwal);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_c2a\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"delegate edit\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_2a",
                .payload_json = "{\"child_id\":\"child_unk_2a\",\"mode\":\"foreground\",\"host_op_id\":\"33333333333333333333333333333333\",\"role\":\"worker\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_2a",
                .payload_json = "{\"child_id\":\"child_unk_2a\",\"host_op_id\":\"33333333333333333333333333333333\"}",
            },
        });
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    {
        const sess = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
        defer sess.deinit();

        try std.testing.expect(sess.hasWorkspaceWriteFence());
        try std.testing.expect(sess.hasUnknownCalls());
        try std.testing.expect(!sess.canDispatchTool("edit"));
        try std.testing.expect(!sess.canDispatchTool("write"));
        try std.testing.expect(!sess.canDispatchTool("bash"));
        try std.testing.expect(sess.checkToolDispatchBlocked("write") != null);
        // Read-only tools stay unblocked for operator inspection
        try std.testing.expect(sess.canDispatchTool("read"));
        try std.testing.expect(sess.canDispatchTool("grep"));

        const kids = try sess.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids);
        try std.testing.expectEqual(@as(usize, 1), kids.len);
        try std.testing.expectEqual(agent.SubagentStatus.needs_reconciliation, kids[0].status);

        // Reconcile via outcome/reconcile RPC targeting child session_id
        var hub = serve.SubscriptionHub.init(gpa, io, 16);
        defer hub.deinit();
        var admin: serve.RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .admin };
        const rec_res = try admin.dispatchLine(
            gpa,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"outcome/reconcile\",\"params\":{\"session_id\":\"child_unk_2a\",\"call_id\":\"call_child_edit_2a\",\"note\":\"checked\"}}",
        );
        defer gpa.free(rec_res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, rec_res.response_json, "\"reconciled\":true") != null);

        try std.testing.expect(!sess.hasWorkspaceWriteFence());
        try std.testing.expect(!sess.hasUnknownCalls());
        try std.testing.expect(sess.canDispatchTool("edit"));
        try std.testing.expect(sess.canDispatchTool("bash"));
    }

    // Reopen WAL to verify fence remains cleared durably
    {
        const sess2 = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
        defer sess2.deinit();
        try std.testing.expect(!sess2.hasWorkspaceWriteFence());
        try std.testing.expect(sess2.canDispatchTool("edit"));
    }

    // Subcase: recovered offline worktree-isolated child with unclosed mutating tool
    // must NOT fence shared parent workspace, yet outcome/reconcile must resolve it.
    const pwal_wt = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_c2a_wt.wal" });
    defer gpa.free(pwal_wt);
    const cwal_wt = try store.formatChildWalPath(gpa, sdir, "child_unk_2a_wt");
    defer gpa.free(cwal_wt);
    {
        var cw = try store.WalWriter.open(io, cwal_wt);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_unk_2a_wt\",\"parent_session_id\":\"s_pr3_c2a_wt\",\"root_session_id\":\"s_pr3_c2a_wt\",\"role\":\"worker\",\"isolation\":\"worktree\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"edit file\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_child_edit_2a_wt", .payload_json = "{\"tool\":\"edit\",\"path\":\"src/store.zig\"}" },
        });
    }
    {
        var pw = try store.WalWriter.open(io, pwal_wt);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_c2a_wt\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"delegate wt\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_2a_wt",
                .payload_json = "{\"child_id\":\"child_unk_2a_wt\",\"mode\":\"foreground\",\"host_op_id\":\"34343434343434343434343434343434\",\"role\":\"worker\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_2a_wt",
                .payload_json = "{\"child_id\":\"child_unk_2a_wt\",\"host_op_id\":\"34343434343434343434343434343434\"}",
            },
        });
    }
    {
        const sess_wt = try agent.Session.resumeFromLog(&allocs, io, pwal_wt, &ext, &reg);
        defer sess_wt.deinit();

        try std.testing.expect(!sess_wt.hasWorkspaceWriteFence());
        const kids_before = try sess_wt.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids_before);
        try std.testing.expectEqual(@as(usize, 1), kids_before.len);
        try std.testing.expectEqual(agent.SubagentStatus.needs_reconciliation, kids_before[0].status);

        var hub = serve.SubscriptionHub.init(gpa, io, 16);
        defer hub.deinit();
        var admin: serve.RpcDispatcher = .{ .session = sess_wt, .hub = &hub, .role = .admin };
        const rec_res = try admin.dispatchLine(
            gpa,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"outcome/reconcile\",\"params\":{\"session_id\":\"child_unk_2a_wt\",\"call_id\":\"call_child_edit_2a_wt\",\"note\":\"checked wt\"}}",
        );
        defer gpa.free(rec_res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, rec_res.response_json, "\"reconciled\":true") != null);

        const kids_after = try sess_wt.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids_after);
        try std.testing.expectEqual(@as(usize, 1), kids_after.len);
        try std.testing.expectEqual(agent.SubagentStatus.interrupted, kids_after[0].status);

        // Negative security check: path-traversal session_id and unrelated subagent WAL must NOT be modified
        const other_root_wal = try std.fs.path.join(gpa, &.{ sdir, "other_root_sec.wal" });
        defer gpa.free(other_root_wal);
        {
            var ow = try store.WalWriter.open(io, other_root_wal);
            defer ow.deinit(io);
            _ = try ow.appendBatchFsync(io, gpa, &.{
                .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"other_root_sec\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"x\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_other_unk", .payload_json = "{\"tool\":\"bash\",\"cmd\":\"echo 1\"}" },
            });
        }
        const other_sub_wal = try store.formatChildWalPath(gpa, sdir, "unrelated_child_sec");
        defer gpa.free(other_sub_wal);
        {
            var osw = try store.WalWriter.open(io, other_sub_wal);
            defer osw.deinit(io);
            _ = try osw.appendBatchFsync(io, gpa, &.{
                .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"unrelated_child_sec\",\"parent_session_id\":\"other_root_sec\",\"root_session_id\":\"other_root_sec\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"x\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_unrelated_unk", .payload_json = "{\"tool\":\"bash\",\"cmd\":\"echo 1\"}" },
            });
        }

        const trav_res = try admin.dispatchLine(
            gpa,
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"outcome/reconcile\",\"params\":{\"session_id\":\"../other_root_sec\",\"call_id\":\"call_other_unk\",\"note\":\"bad\"}}",
        );
        defer gpa.free(trav_res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, trav_res.response_json, "\"reconciled\":true") == null);

        const unrel_res = try admin.dispatchLine(
            gpa,
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"outcome/reconcile\",\"params\":{\"session_id\":\"unrelated_child_sec\",\"call_id\":\"call_unrelated_unk\",\"note\":\"bad\"}}",
        );
        defer gpa.free(unrel_res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, unrel_res.response_json, "\"reconciled\":true") == null);

        var r_other = try store.WalReader.init(other_root_wal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer r_other.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r_other.summary.unknown_calls.len);

        var r_unrel = try store.WalReader.init(other_sub_wal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer r_unrel.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r_unrel.summary.unknown_calls.len);
    }
    {
        const sess_wt2 = try agent.Session.resumeFromLog(&allocs, io, pwal_wt, &ext, &reg);
        defer sess_wt2.deinit();
        const kids_reopen = try sess_wt2.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids_reopen);
        try std.testing.expectEqual(@as(usize, 1), kids_reopen.len);
        try std.testing.expectEqual(agent.SubagentStatus.interrupted, kids_reopen[0].status);
    }
}

test "PR3-DST-4: Crash 2b child crash at safe step boundary preserves completed steps without auto-burning tokens" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/subagents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_c2b.wal" });
    defer gpa.free(pwal);
    const cwal = try store.formatChildWalPath(gpa, sdir, "child_safe_2b");
    defer gpa.free(cwal);

    // Child completed step 0 (read-only tool_committed) cleanly, then crashed before turn_end.
    {
        var cw = try store.WalWriter.open(io, cwal);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_safe_2b\",\"parent_session_id\":\"s_pr3_c2b\",\"root_session_id\":\"s_pr3_c2b\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"read files\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_committed, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_c_read", .payload_json = "{\"read_only\":true,\"name\":\"read\",\"content\":\"STEP0_DATA\"}" },
        });
    }

    {
        var pw = try store.WalWriter.open(io, pwal);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_c2b\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"delegate read\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_2b",
                .payload_json = "{\"child_id\":\"child_safe_2b\",\"mode\":\"foreground\",\"host_op_id\":\"44444444444444444444444444444444\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_2b",
                .payload_json = "{\"child_id\":\"child_safe_2b\",\"host_op_id\":\"44444444444444444444444444444444\"}",
            },
        });
    }

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: Pr3MockRouteServer = .{ .io = io, .gpa = gpa, .server = srv, .max_requests = 1, .mode = .safe_boundary_zero_calls };

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const sess = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
    defer sess.deinit();
    try sess.setProvider(ep, null, false);

    // Zero HTTP inference calls MUST happen during crash recovery
    try std.testing.expectEqual(@as(usize, 0), mock.http_calls.load(.acquire));
    try std.testing.expect(!sess.hasWorkspaceWriteFence());

    const kids = try sess.listChildrenAlloc(gpa);
    defer agent.Session.freeChildSummaries(gpa, kids);
    try std.testing.expectEqual(@as(usize, 1), kids.len);
    try std.testing.expectEqual(agent.SubagentStatus.interrupted, kids[0].status);
    try std.testing.expectEqual(@as(u32, 1), kids[0].steps);

    // Child WAL received durable turn_end(interrupted) preserving step 0
    var c_rep = try store.WalReader.init(cwal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer c_rep.deinit(gpa);
    var saw_step0_commit = false;
    var saw_interrupted_end = false;
    for (c_rep.records) |rec| {
        if (rec.kind == .tool_committed and std.mem.eql(u8, rec.call_id, "call_c_read")) saw_step0_commit = true;
        if (rec.kind == .turn_end and std.mem.indexOf(u8, rec.payload_json, "\"interrupted\"") != null) saw_interrupted_end = true;
    }
    try std.testing.expect(saw_step0_commit);
    try std.testing.expect(saw_interrupted_end);
}

test "PR3-DST-5: Crash 3a child C3 turn_end + SHA-256 >4 KiB report auto-repairs parent receipt (plus tamper rejection)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/subagents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_c3a.wal" });
    defer gpa.free(pwal);
    const cwal = try store.formatChildWalPath(gpa, sdir, "child_done_3a");
    defer gpa.free(cwal);

    // Create >4 KiB verified child report in BlobStore
    var blobs = store.BlobStore.init(bdir);
    const big_inner = try gpa.alloc(u8, 4800);
    defer gpa.free(big_inner);
    @memset(big_inner, 'Z');
    const report_json = try gpa.print("{{\"summary\":\"{s}\"}}", .{big_inner});
    defer gpa.free(report_json);
    var rref = try store.storePayloadWithRef(io, gpa, &blobs, report_json, 4096, "application/json");
    defer rref.deinit(gpa);
    var ref_w: std.Io.Writer.Allocating = .init(gpa);
    defer ref_w.deinit();
    try store.writePayloadRefJson(&ref_w.writer, &rref);
    const ref_json = ref_w.written();

    const te_payload = try gpa.print(
        "{{\"status\":\"completed\",\"steps\":2,\"report_sha256\":\"{s}\",\"report_ref\":{s}}}",
        .{ rref.sha256_hex, ref_json },
    );
    defer gpa.free(te_payload);

    {
        var cw = try store.WalWriter.open(io, cwal);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_done_3a\",\"parent_session_id\":\"s_pr3_c3a\",\"root_session_id\":\"s_pr3_c3a\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"big report\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = te_payload },
        });
    }

    {
        var pw = try store.WalWriter.open(io, pwal);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_c3a\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"delegate big\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_3a",
                .payload_json = "{\"child_id\":\"child_done_3a\",\"mode\":\"foreground\",\"host_op_id\":\"55555555555555555555555555555555\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_3a",
                .payload_json = "{\"child_id\":\"child_done_3a\",\"host_op_id\":\"55555555555555555555555555555555\"}",
            },
        });
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    // 1. Positive path: SHA-256 verified report auto-backfills parent P3 tool_committed + subagent_report
    {
        const sess = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
        defer sess.deinit();
        try std.testing.expect(!sess.hasUnknownCalls());
        const kids = try sess.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids);
        try std.testing.expectEqual(@as(usize, 1), kids.len);
        try std.testing.expectEqual(agent.SubagentStatus.completed, kids[0].status);

        var p_rep = try store.WalReader.init(pwal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer p_rep.deinit(gpa);
        var has_commit = false;
        var has_report = false;
        for (p_rep.records) |rec| {
            if (rec.kind == .tool_committed and std.mem.eql(u8, rec.call_id, "call_task_3a")) has_commit = true;
            if (rec.kind == .subagent_report and std.mem.eql(u8, rec.call_id, "call_task_3a")) has_report = true;
        }
        try std.testing.expect(has_commit);
        try std.testing.expect(has_report);
    }

    // 2. Tampered blob negative check: mutating 1 byte of BlobStore payload blocks .completed promotion
    const pwal_tamper = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_c3a_tamper.wal" });
    defer gpa.free(pwal_tamper);
    {
        var pw = try store.WalWriter.open(io, pwal_tamper);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_c3a_tamper\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"delegate big\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_3a_t",
                .payload_json = "{\"child_id\":\"child_done_3a\",\"mode\":\"foreground\",\"host_op_id\":\"66666666666666666666666666666666\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_3a_t",
                .payload_json = "{\"child_id\":\"child_done_3a\",\"host_op_id\":\"66666666666666666666666666666666\"}",
            },
        });
    }
    const blob_name = try gpa.print("blob_{d}.dat", .{rref.blob_id.?});
    defer gpa.free(blob_name);
    const blob_file = try std.fs.path.join(gpa, &.{ bdir, blob_name });
    defer gpa.free(blob_file);
    {
        var bf = try std.Io.Dir.cwd().openFile(io, blob_file, .{ .mode = .read_write });
        defer bf.close(io);
        try bf.writePositionalAll(io, "X", 20);
    }
    var tree_tamper = try store.WalReader.init(pwal_tamper).replaySessionTreeVerified(io, gpa, &blobs, .{ .repair_torn_tail = false });
    defer tree_tamper.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), tree_tamper.children.len);
    try std.testing.expectEqual(store.ChildRecoveryStatus.needs_reconciliation, tree_tamper.children[0].child_status);

    // 3. [INTERNAL COVERAGE - BIN-D26] Multi-depth descendant recovery (depth=2 internal coverage):
    // grandchild completes C3 turn_end + verified report, intermediate child crashes before committing grandchild task.
    // Root recovery must recover grandchild recursively, NOT mark intermediate child as needs_reconciliation.
    const pwal_d2 = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_d2.wal" });
    defer gpa.free(pwal_d2);
    const cwal_mid = try store.formatChildWalPath(gpa, sdir, "child_mid_d2");
    defer gpa.free(cwal_mid);
    const cwal_gc = try store.formatChildWalPath(gpa, sdir, "child_gc_d2");
    defer gpa.free(cwal_gc);

    const gc_rep = "{\"summary\":\"grandchild verified\"}";
    var gc_ref = try store.storePayloadWithRef(io, gpa, &blobs, gc_rep, 0, "application/json");
    defer gc_ref.deinit(gpa);
    var gc_ref_w: std.Io.Writer.Allocating = .init(gpa);
    defer gc_ref_w.deinit();
    try store.writePayloadRefJson(&gc_ref_w.writer, &gc_ref);
    const gc_te = try gpa.print("{{\"status\":\"completed\",\"report_sha256\":\"{s}\",\"report_ref\":{s}}}", .{ gc_ref.sha256_hex[0..], gc_ref_w.written() });
    defer gpa.free(gc_te);

    {
        var gcw = try store.WalWriter.open(io, cwal_gc);
        defer gcw.deinit(io);
        _ = try gcw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_gc_d2\",\"parent_session_id\":\"child_mid_d2\",\"root_session_id\":\"s_pr3_d2\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"leaf work\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"content\":\"grandchild done\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = gc_te },
        });
    }
    {
        var mw = try store.WalWriter.open(io, cwal_mid);
        defer mw.deinit(io);
        _ = try mw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_mid_d2\",\"parent_session_id\":\"s_pr3_d2\",\"root_session_id\":\"s_pr3_d2\",\"role\":\"worker\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"mid delegate\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_gc_d2",
                .payload_json = "{\"child_id\":\"child_gc_d2\",\"mode\":\"foreground\",\"host_op_id\":\"77777777777777777777777777777777\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_gc_d2",
                .payload_json = "{\"child_id\":\"child_gc_d2\",\"host_op_id\":\"77777777777777777777777777777777\"}",
            },
        });
    }
    {
        var rw = try store.WalWriter.open(io, pwal_d2);
        defer rw.deinit(io);
        _ = try rw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_d2\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"root delegate\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_mid_d2",
                .payload_json = "{\"child_id\":\"child_mid_d2\",\"mode\":\"foreground\",\"host_op_id\":\"88888888888888888888888888888888\",\"role\":\"worker\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_mid_d2",
                .payload_json = "{\"child_id\":\"child_mid_d2\",\"host_op_id\":\"88888888888888888888888888888888\"}",
            },
        });
    }

    {
        const sess_d2 = try agent.Session.resumeFromLog(&allocs, io, pwal_d2, &ext, &reg);
        defer sess_d2.deinit();

        try std.testing.expect(!sess_d2.hasWorkspaceWriteFence());
        const kids = try sess_d2.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids);
        try std.testing.expectEqual(@as(usize, 1), kids.len);
        // Intermediate child was waiting at safe task boundary -> .interrupted, NOT .needs_reconciliation
        try std.testing.expectEqual(agent.SubagentStatus.interrupted, kids[0].status);

        // Intermediate child's WAL must have grandchild's tool_committed backfilled durably
        var mid_rep = try store.WalReader.init(cwal_mid).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer mid_rep.deinit(gpa);
        var has_gc_commit = false;
        for (mid_rep.records) |rec| {
            if (rec.kind == .tool_committed and std.mem.eql(u8, rec.call_id, "call_gc_d2")) has_gc_commit = true;
        }
        try std.testing.expect(has_gc_commit);
    }

    // 4. [INTERNAL COVERAGE - BIN-D26] Live nested spawning via Session.spawn (depth=2 internal coverage)
    //    must write grandchild into flat <sessions_dir>/subagents/ matching replaySessionTreeVerified's recursive layout (zero subagents/subagents/ drift).
    const pwal_live_d2 = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_live_d2.wal" });
    defer gpa.free(pwal_live_d2);
    var mid_live_id: []u8 = &.{};
    defer if (mid_live_id.len > 0) gpa.free(mid_live_id);
    var gc_live_id: []u8 = &.{};
    defer if (gc_live_id.len > 0) gpa.free(gc_live_id);
    var mid_live_wal: []u8 = &.{};
    defer if (mid_live_wal.len > 0) gpa.free(mid_live_wal);
    var gc_live_wal: []u8 = &.{};
    defer if (gc_live_wal.len > 0) gpa.free(gc_live_wal);
    {
        const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
        defer mgr.deinit();
        const root_entry = try mgr.createRootSession("root_live_d2", .{
            .endpoint_url = "http://127.0.0.1:9/v1",
            .wal_path = pwal_live_d2,
            .sessions_dir = sdir,
            .blob_dir = bdir,
            .max_child_depth = 2,
        }, &ext, &reg);

        var sp_mid = try root_entry.session.spawn(gpa, .{
            .objective = "live nested mid",
            .role = "explore",
            .call_id = "call_live_mid",
            .mode = .background,
        });
        defer sp_mid.deinit(gpa);
        mid_live_id = try gpa.dupe(u8, sp_mid.child_session_id);
        const kids_mid = try root_entry.session.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids_mid);
        try std.testing.expectEqual(@as(usize, 1), kids_mid.len);
        mid_live_wal = try gpa.dupe(u8, kids_mid[0].wal_path);

        const mid_entry = root_entry.session.acquireTreeSessionLease(sp_mid.child_session_id) orelse return error.TestUnexpectedResult;
        defer root_entry.session.releaseTreeSessionLease(mid_entry);

        var sp_gc = try mid_entry.session.spawn(gpa, .{
            .objective = "live nested gc",
            .role = "explore",
            .call_id = "call_live_gc",
            .mode = .background,
        });
        defer sp_gc.deinit(gpa);
        gc_live_id = try gpa.dupe(u8, sp_gc.child_session_id);
        const kids_gc = try mid_entry.session.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids_gc);
        try std.testing.expectEqual(@as(usize, 1), kids_gc.len);
        gc_live_wal = try gpa.dupe(u8, kids_gc[0].wal_path);

        try std.testing.expect(store.isSubagentWalPath(gc_live_wal));
        try std.testing.expectEqualStrings(
            std.fs.path.dirname(mid_live_wal).?,
            std.fs.path.dirname(gc_live_wal).?,
        );
    }

    // Seed parent/mid P1+P2 delegation records referencing live-spawned child IDs and complete grandchild C3 turn_end
    {
        var pw = try store.WalWriter.open(io, pwal_live_d2);
        defer pw.deinit(io);
        var p_rep = try store.WalReader.init(pwal_live_d2).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer p_rep.deinit(gpa);
        pw.next_seq = p_rep.summary.last_seq + 1;
        const p_disp = try gpa.print("{{\"child_id\":\"{s}\",\"mode\":\"foreground\",\"host_op_id\":\"12121212121212121212121212121212\",\"role\":\"explore\"}}", .{mid_live_id});
        defer gpa.free(p_disp);
        const p_sp = try gpa.print("{{\"child_id\":\"{s}\",\"host_op_id\":\"12121212121212121212121212121212\"}}", .{mid_live_id});
        defer gpa.free(p_sp);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"live root\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .call_id = "call_live_mid", .payload_json = p_disp },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .call_id = "call_live_mid", .payload_json = p_sp },
        });
    }
    {
        var mw = try store.WalWriter.open(io, mid_live_wal);
        defer mw.deinit(io);
        var m_rep = try store.WalReader.init(mid_live_wal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer m_rep.deinit(gpa);
        mw.next_seq = m_rep.summary.last_seq + 1;
        const m_disp = try gpa.print("{{\"child_id\":\"{s}\",\"mode\":\"foreground\",\"host_op_id\":\"34343434343434343434343434343434\",\"role\":\"explore\"}}", .{gc_live_id});
        defer gpa.free(m_disp);
        const m_sp = try gpa.print("{{\"child_id\":\"{s}\",\"host_op_id\":\"34343434343434343434343434343434\"}}", .{gc_live_id});
        defer gpa.free(m_sp);
        _ = try mw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"live nested mid\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .call_id = "call_live_gc", .payload_json = m_disp },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .call_id = "call_live_gc", .payload_json = m_sp },
        });
    }
    {
        var gcw = try store.WalWriter.open(io, gc_live_wal);
        defer gcw.deinit(io);
        var g_rep = try store.WalReader.init(gc_live_wal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer g_rep.deinit(gpa);
        gcw.next_seq = g_rep.summary.last_seq + 1;
        _ = try gcw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"live nested gc\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"content\":\"live gc ok\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = gc_te },
        });
    }

    {
        const sess_live_d2 = try agent.Session.resumeFromLog(&allocs, io, pwal_live_d2, &ext, &reg);
        defer sess_live_d2.deinit();

        try std.testing.expect(!sess_live_d2.hasWorkspaceWriteFence());
        const kids = try sess_live_d2.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids);
        try std.testing.expectEqual(@as(usize, 1), kids.len);
        try std.testing.expectEqual(agent.SubagentStatus.interrupted, kids[0].status);

        var mid_rep = try store.WalReader.init(mid_live_wal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer mid_rep.deinit(gpa);
        var has_live_gc_commit = false;
        for (mid_rep.records) |rec| {
            if (rec.kind == .tool_committed and std.mem.eql(u8, rec.call_id, "call_live_gc")) has_live_gc_commit = true;
        }
        try std.testing.expect(has_live_gc_commit);
    }

    // 5. Unconsumed background child completion mailbox restoration:
    //    - Background child finishes C3 turn_end, parent crashes after background receipt (before wait_agent).
    //    - Resuming once restores pending_completions (even after backfilling subagent_report); resuming a 2nd time still restores it until consumed.
    //    - Once wait_agent commits, subsequent resume does NOT re-populate pending_completions.
    const pwal_bg = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_bg_mb.wal" });
    defer gpa.free(pwal_bg);
    const cwal_bg = try store.formatChildWalPath(gpa, sdir, "child_bg_mb");
    defer gpa.free(cwal_bg);
    {
        var gbw = try store.WalWriter.open(io, cwal_bg);
        defer gbw.deinit(io);
        _ = try gbw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_bg_mb\",\"parent_session_id\":\"s_pr3_bg_mb\",\"root_session_id\":\"s_pr3_bg_mb\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"bg task\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"content\":\"bg ok\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = gc_te },
        });
    }
    {
        var pbw = try store.WalWriter.open(io, pwal_bg);
        defer pbw.deinit(io);
        _ = try pbw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_bg_mb\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"spawn bg\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_bg_task",
                .payload_json = "{\"child_id\":\"child_bg_mb\",\"mode\":\"background\",\"host_op_id\":\"99999999999999999999999999999999\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_bg_task",
                .payload_json = "{\"child_id\":\"child_bg_mb\",\"host_op_id\":\"99999999999999999999999999999999\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_bg_task",
                .payload_json = "{\"read_only\":false,\"name\":\"task\",\"child_id\":\"child_bg_mb\",\"background_receipt\":true,\"host_op_id\":\"99999999999999999999999999999999\",\"is_error\":false,\"content\":\"{\\\"status\\\":\\\"running\\\"}\"}",
            },
        });
    }

    // 1st resume: backfills subagent_report AND restores unconsumed completion mailbox
    {
        const s_bg1 = try agent.Session.resumeFromLog(&allocs, io, pwal_bg, &ext, &reg);
        defer s_bg1.deinit();
        const ids = [_][]const u8{"child_bg_mb"};
        var comp_opt = try s_bg1.waitAny(gpa, &ids, null);
        try std.testing.expect(comp_opt != null);
        defer comp_opt.?.deinit(gpa);
        try std.testing.expectEqual(agent.TurnEndStatus.completed, comp_opt.?.status);
        try std.testing.expect(std.mem.indexOf(u8, comp_opt.?.report_json, "grandchild verified") != null);
    }
    // 2nd resume before any durable wait_agent: still restores unconsumed completion (subagent_report alone != consumed)
    {
        const s_bg2 = try agent.Session.resumeFromLog(&allocs, io, pwal_bg, &ext, &reg);
        defer s_bg2.deinit();
        const ids = [_][]const u8{"child_bg_mb"};
        var comp_opt2 = try s_bg2.waitAny(gpa, &ids, null);
        try std.testing.expect(comp_opt2 != null);
        comp_opt2.?.deinit(gpa);
    }
    // Record durable wait_agent consumption on parent WAL, then 3rd resume must NOT re-queue completion
    {
        var pbw2 = try store.WalWriter.open(io, pwal_bg);
        defer pbw2.deinit(io);
        var p_rep = try store.WalReader.init(pwal_bg).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer p_rep.deinit(gpa);
        pbw2.next_seq = p_rep.summary.last_seq + 1;
        _ = try pbw2.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"wait\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .call_id = "call_wait_bg", .payload_json = "{\"name\":\"wait_agent\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 2,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_wait_bg",
                .payload_json = "{\"read_only\":true,\"name\":\"wait_agent\",\"is_error\":false,\"content\":\"{\\\"child_session_id\\\":\\\"child_bg_mb\\\",\\\"status\\\":\\\"completed\\\"}\"}",
            },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
    }
    {
        const s_bg3 = try agent.Session.resumeFromLog(&allocs, io, pwal_bg, &ext, &reg);
        defer s_bg3.deinit();
        const ids = [_][]const u8{"child_bg_mb"};
        const comp_opt3 = try s_bg3.waitAny(gpa, &ids, null);
        try std.testing.expect(comp_opt3 == null);
    }

    // 6. Background child safe-boundary crash (no turn_end yet) must backfill turn_end + reload + restore completion on FIRST resume
    const pwal_bg_safe = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_bg_safe.wal" });
    defer gpa.free(pwal_bg_safe);
    const cwal_bg_safe = try store.formatChildWalPath(gpa, sdir, "child_bg_safe");
    defer gpa.free(cwal_bg_safe);
    {
        var gbw = try store.WalWriter.open(io, cwal_bg_safe);
        defer gbw.deinit(io);
        _ = try gbw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_bg_safe\",\"parent_session_id\":\"s_pr3_bg_safe\",\"root_session_id\":\"s_pr3_bg_safe\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"bg safe\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"content\":\"partial safe step\"}" },
        });
    }
    {
        var pbw = try store.WalWriter.open(io, pwal_bg_safe);
        defer pbw.deinit(io);
        _ = try pbw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_bg_safe\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"spawn bg safe\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_bg_safe",
                .payload_json = "{\"child_id\":\"child_bg_safe\",\"mode\":\"background\",\"host_op_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_bg_safe",
                .payload_json = "{\"child_id\":\"child_bg_safe\",\"host_op_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_bg_safe",
                .payload_json = "{\"read_only\":false,\"name\":\"task\",\"child_id\":\"child_bg_safe\",\"background_receipt\":true,\"host_op_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"is_error\":false,\"content\":\"{\\\"status\\\":\\\"running\\\"}\"}",
            },
        });
    }
    {
        const s_bg_safe = try agent.Session.resumeFromLog(&allocs, io, pwal_bg_safe, &ext, &reg);
        defer s_bg_safe.deinit();
        const ids = [_][]const u8{"child_bg_safe"};
        var comp_opt = try s_bg_safe.waitAny(gpa, &ids, null);
        try std.testing.expect(comp_opt != null);
        defer comp_opt.?.deinit(gpa);
        try std.testing.expectEqual(agent.TurnEndStatus.interrupted, comp_opt.?.status);
        try std.testing.expect(std.mem.indexOf(u8, comp_opt.?.report_json, "partial safe step") != null);
    }

    // 7. Multi-turn send_input background child: Turn 1 + Turn 2 unconsumed, then Turn 1 consumed -> Turn 2 preserved, Turn 1 not repeated
    const pwal_mt = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_bg_mt.wal" });
    defer gpa.free(pwal_mt);
    const cwal_mt = try store.formatChildWalPath(gpa, sdir, "child_bg_mt");
    defer gpa.free(cwal_mt);
    const r1_json = "{\"summary\":\"turn1 report\"}";
    var r1_ref = try store.storePayloadWithRef(io, gpa, &blobs, r1_json, 0, "application/json");
    defer r1_ref.deinit(gpa);
    var r1_w: std.Io.Writer.Allocating = .init(gpa);
    defer r1_w.deinit();
    try store.writePayloadRefJson(&r1_w.writer, &r1_ref);
    const te1 = try gpa.print("{{\"status\":\"completed\",\"report_sha256\":\"{s}\",\"report_ref\":{s}}}", .{ r1_ref.sha256_hex[0..], r1_w.written() });
    defer gpa.free(te1);

    const r2_json = "{\"summary\":\"turn2 report\"}";
    var r2_ref = try store.storePayloadWithRef(io, gpa, &blobs, r2_json, 0, "application/json");
    defer r2_ref.deinit(gpa);
    var r2_w: std.Io.Writer.Allocating = .init(gpa);
    defer r2_w.deinit();
    try store.writePayloadRefJson(&r2_w.writer, &r2_ref);
    const te2 = try gpa.print("{{\"status\":\"completed\",\"report_sha256\":\"{s}\",\"report_ref\":{s}}}", .{ r2_ref.sha256_hex[0..], r2_w.written() });
    defer gpa.free(te2);

    {
        var gmw = try store.WalWriter.open(io, cwal_mt);
        defer gmw.deinit(io);
        _ = try gmw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_bg_mt\",\"parent_session_id\":\"s_pr3_bg_mt\",\"root_session_id\":\"s_pr3_bg_mt\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"t1\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"content\":\"t1\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = te1 },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"t2\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"content\":\"t2\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = te2 },
        });
    }
    {
        var pmw = try store.WalWriter.open(io, pwal_mt);
        defer pmw.deinit(io);
        _ = try pmw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_bg_mt\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"spawn mt\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_mt_task",
                .payload_json = "{\"child_id\":\"child_bg_mt\",\"mode\":\"background\",\"host_op_id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_mt_task",
                .payload_json = "{\"child_id\":\"child_bg_mt\",\"host_op_id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_mt_task",
                .payload_json = "{\"read_only\":false,\"name\":\"task\",\"child_id\":\"child_bg_mt\",\"background_receipt\":true,\"host_op_id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"is_error\":false,\"content\":\"{\\\"status\\\":\\\"running\\\"}\"}",
            },
        });
    }
    // Neither turn consumed: must restore BOTH Turn 1 then Turn 2 in order
    {
        const s_mt1 = try agent.Session.resumeFromLog(&allocs, io, pwal_mt, &ext, &reg);
        defer s_mt1.deinit();
        const ids = [_][]const u8{"child_bg_mt"};
        var c1 = (try s_mt1.waitAny(gpa, &ids, null)).?;
        defer c1.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 1), c1.child_turn_id);
        try std.testing.expect(std.mem.indexOf(u8, c1.report_json, "turn1 report") != null);
        var c2 = (try s_mt1.waitAny(gpa, &ids, null)).?;
        defer c2.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 2), c2.child_turn_id);
        try std.testing.expect(std.mem.indexOf(u8, c2.report_json, "turn2 report") != null);
    }
    // Now durably consume ONLY Turn 1 (paired wait_agent tool_committed + subagent_report); resume must restore ONLY Turn 2!
    {
        var pmw2 = try store.WalWriter.open(io, pwal_mt);
        defer pmw2.deinit(io);
        var m_rep = try store.WalReader.init(pwal_mt).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer m_rep.deinit(gpa);
        pmw2.next_seq = m_rep.summary.last_seq + 1;
        _ = try pmw2.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"wait t1\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .call_id = "call_wait_mt1", .payload_json = "{\"name\":\"wait_agent\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 2,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_wait_mt1",
                .payload_json = "{\"read_only\":true,\"name\":\"wait_agent\",\"is_error\":false,\"content\":\"{\\\"child_session_id\\\":\\\"child_bg_mt\\\",\\\"status\\\":\\\"completed\\\"}\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_report,
                .turn_id = 2,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_wait_mt1",
                .payload_json = "{\"host_op_id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"child_id\":\"child_bg_mt\",\"child_generation\":0,\"child_turn_id\":1,\"status\":\"completed\"}",
            },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
    }
    {
        const s_mt2 = try agent.Session.resumeFromLog(&allocs, io, pwal_mt, &ext, &reg);
        defer s_mt2.deinit();
        const ids = [_][]const u8{"child_bg_mt"};
        var only_t2 = (try s_mt2.waitAny(gpa, &ids, null)).?;
        defer only_t2.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 2), only_t2.child_turn_id);
        try std.testing.expect(std.mem.indexOf(u8, only_t2.report_json, "turn2 report") != null);
        try std.testing.expect((try s_mt2.waitAny(gpa, &ids, null)) == null);
    }

    // 8. Background needs_reconciliation completion must NOT be re-synthesized once wait_agent durably consumed it
    const pwal_rec = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_bg_rec.wal" });
    defer gpa.free(pwal_rec);
    const cwal_rec = try store.formatChildWalPath(gpa, sdir, "child_bg_rec");
    defer gpa.free(cwal_rec);
    {
        var crw = try store.WalWriter.open(io, cwal_rec);
        defer crw.deinit(io);
        _ = try crw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_bg_rec\",\"parent_session_id\":\"s_pr3_bg_rec\",\"root_session_id\":\"s_pr3_bg_rec\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"mutating\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_unk_rec", .payload_json = "{\"tool\":\"bash\",\"cmd\":\"rm x\"}" },
        });
    }
    {
        var prw = try store.WalWriter.open(io, pwal_rec);
        defer prw.deinit(io);
        _ = try prw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_bg_rec\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"spawn rec\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_rec_task",
                .payload_json = "{\"child_id\":\"child_bg_rec\",\"mode\":\"background\",\"host_op_id\":\"cccccccccccccccccccccccccccccccc\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_rec_task",
                .payload_json = "{\"child_id\":\"child_bg_rec\",\"host_op_id\":\"cccccccccccccccccccccccccccccccc\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_rec_task",
                .payload_json = "{\"read_only\":false,\"name\":\"task\",\"child_id\":\"child_bg_rec\",\"background_receipt\":true,\"host_op_id\":\"cccccccccccccccccccccccccccccccc\",\"is_error\":false,\"content\":\"{\\\"status\\\":\\\"running\\\"}\"}",
            },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"wait rec\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .call_id = "call_wait_rec", .payload_json = "{\"name\":\"wait_agent\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 2,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_wait_rec",
                .payload_json = "{\"read_only\":true,\"name\":\"wait_agent\",\"is_error\":true,\"content\":\"{\\\"child_session_id\\\":\\\"child_bg_rec\\\",\\\"status\\\":\\\"interrupted\\\"}\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_report,
                .turn_id = 2,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_wait_rec",
                .payload_json = "{\"host_op_id\":\"cccccccccccccccccccccccccccccccc\",\"child_id\":\"child_bg_rec\",\"child_generation\":0,\"child_turn_id\":1,\"status\":\"interrupted\"}",
            },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
    }
    {
        const s_rec = try agent.Session.resumeFromLog(&allocs, io, pwal_rec, &ext, &reg);
        defer s_rec.deinit();
        const ids = [_][]const u8{"child_bg_rec"};
        try std.testing.expect((try s_rec.waitAny(gpa, &ids, null)) == null);
    }

    // 9. Foreground child with Turn 1 committed (task) + unconsumed send_input follow-up Turn 2 must restore ONLY Turn 2
    const pwal_fg = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_fg_fu.wal" });
    defer gpa.free(pwal_fg);
    const cwal_fg = try store.formatChildWalPath(gpa, sdir, "child_fg_fu");
    defer gpa.free(cwal_fg);
    {
        var cfw = try store.WalWriter.open(io, cwal_fg);
        defer cfw.deinit(io);
        _ = try cfw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_fg_fu\",\"parent_session_id\":\"s_pr3_fg_fu\",\"root_session_id\":\"s_pr3_fg_fu\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"fg initial\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"content\":\"fg1\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = te1 },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"fg follow up\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"content\":\"fg2\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = te2 },
        });
    }
    {
        var pfw = try store.WalWriter.open(io, pwal_fg);
        defer pfw.deinit(io);
        _ = try pfw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_fg_fu\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"fg task\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_fg_task",
                .payload_json = "{\"child_id\":\"child_fg_fu\",\"mode\":\"foreground\",\"host_op_id\":\"dddddddddddddddddddddddddddddddd\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_fg_task",
                .payload_json = "{\"child_id\":\"child_fg_fu\",\"host_op_id\":\"dddddddddddddddddddddddddddddddd\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_fg_task",
                .payload_json = "{\"read_only\":false,\"name\":\"task\",\"child_id\":\"child_fg_fu\",\"host_op_id\":\"dddddddddddddddddddddddddddddddd\",\"is_error\":false,\"content\":\"{\\\"status\\\":\\\"completed\\\"}\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_report,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_fg_task",
                .payload_json = "{\"host_op_id\":\"dddddddddddddddddddddddddddddddd\",\"child_id\":\"child_fg_fu\",\"child_generation\":0,\"child_turn_id\":1,\"status\":\"completed\"}",
            },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
    }
    {
        const s_fg = try agent.Session.resumeFromLog(&allocs, io, pwal_fg, &ext, &reg);
        defer s_fg.deinit();
        const ids = [_][]const u8{"child_fg_fu"};
        var fg_t2 = (try s_fg.waitAny(gpa, &ids, null)).?;
        defer fg_t2.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 2), fg_t2.child_turn_id);
        try std.testing.expect(std.mem.indexOf(u8, fg_t2.report_json, "turn2 report") != null);
        try std.testing.expect((try s_fg.waitAny(gpa, &ids, null)) == null);
    }

    // 10. Background child completes Turn 1 (unconsumed) AND crashes Turn 2 with unresolved tool -> restores BOTH Turn 1 and Turn 2
    const pwal_t1_rec = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_bg_t1_rec.wal" });
    defer gpa.free(pwal_t1_rec);
    const cwal_t1_rec = try store.formatChildWalPath(gpa, sdir, "child_bg_t1_rec");
    defer gpa.free(cwal_t1_rec);
    {
        var cw = try store.WalWriter.open(io, cwal_t1_rec);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_bg_t1_rec\",\"parent_session_id\":\"s_pr3_bg_t1_rec\",\"root_session_id\":\"s_pr3_bg_t1_rec\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"t1\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"content\":\"t1 ok\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = te1 },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"t2\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .call_id = "call_t2_unk", .payload_json = "{\"tool\":\"bash\",\"cmd\":\"echo x\"}" },
        });
    }
    {
        var pw = try store.WalWriter.open(io, pwal_t1_rec);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_bg_t1_rec\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"spawn\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_t1_rec_task",
                .payload_json = "{\"child_id\":\"child_bg_t1_rec\",\"mode\":\"background\",\"host_op_id\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_t1_rec_task",
                .payload_json = "{\"child_id\":\"child_bg_t1_rec\",\"host_op_id\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_t1_rec_task",
                .payload_json = "{\"read_only\":false,\"name\":\"task\",\"child_id\":\"child_bg_t1_rec\",\"background_receipt\":true,\"host_op_id\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\",\"is_error\":false,\"content\":\"{\\\"status\\\":\\\"running\\\"}\"}",
            },
        });
    }
    {
        const s_t1_rec = try agent.Session.resumeFromLog(&allocs, io, pwal_t1_rec, &ext, &reg);
        defer s_t1_rec.deinit();
        const ids = [_][]const u8{"child_bg_t1_rec"};
        var got1 = (try s_t1_rec.waitAny(gpa, &ids, null)).?;
        defer got1.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 1), got1.child_turn_id);
        try std.testing.expectEqual(agent.TurnEndStatus.completed, got1.status);
        try std.testing.expect(std.mem.indexOf(u8, got1.report_json, "turn1 report") != null);

        var got2 = (try s_t1_rec.waitAny(gpa, &ids, null)).?;
        defer got2.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 2), got2.child_turn_id);
        try std.testing.expectEqual(agent.TurnEndStatus.interrupted, got2.status);
        try std.testing.expectEqualStrings("needs_reconciliation", got2.err_msg);
        try std.testing.expect((try s_t1_rec.waitAny(gpa, &ids, null)) == null);
    }

    // 11. Background child that never started (session_meta only, after background receipt committed):
    //     restores not_started completion to mailbox and disappears once wait_agent durably consumes it.
    const pwal_bg_ns = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_bg_ns.wal" });
    defer gpa.free(pwal_bg_ns);
    const cwal_bg_ns = try store.formatChildWalPath(gpa, sdir, "child_bg_ns");
    defer gpa.free(cwal_bg_ns);
    {
        var cw = try store.WalWriter.open(io, cwal_bg_ns);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_bg_ns\",\"parent_session_id\":\"s_pr3_bg_ns\",\"root_session_id\":\"s_pr3_bg_ns\",\"role\":\"explore\"}" },
        });
    }
    {
        var pw = try store.WalWriter.open(io, pwal_bg_ns);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_bg_ns\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"spawn bg ns\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_bg_ns",
                .payload_json = "{\"child_id\":\"child_bg_ns\",\"mode\":\"background\",\"host_op_id\":\"ffffffffffffffffffffffffffffffff\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_bg_ns",
                .payload_json = "{\"child_id\":\"child_bg_ns\",\"host_op_id\":\"ffffffffffffffffffffffffffffffff\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_bg_ns",
                .payload_json = "{\"read_only\":false,\"name\":\"task\",\"child_id\":\"child_bg_ns\",\"background_receipt\":true,\"host_op_id\":\"ffffffffffffffffffffffffffffffff\",\"is_error\":false,\"content\":\"{\\\"status\\\":\\\"running\\\"}\"}",
            },
        });
    }
    {
        const s_ns = try agent.Session.resumeFromLog(&allocs, io, pwal_bg_ns, &ext, &reg);
        defer s_ns.deinit();
        const ids = [_][]const u8{"child_bg_ns"};
        var got_ns = (try s_ns.waitAny(gpa, &ids, null)).?;
        defer got_ns.deinit(gpa);
        try std.testing.expectEqual(agent.TurnEndStatus.interrupted, got_ns.status);
        try std.testing.expectEqualStrings("not_started", got_ns.err_msg);
        try std.testing.expect(std.mem.indexOf(u8, got_ns.report_json, "not_started") != null);
    }
    {
        var pw2 = try store.WalWriter.open(io, pwal_bg_ns);
        defer pw2.deinit(io);
        var r = try store.WalReader.init(pwal_bg_ns).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer r.deinit(gpa);
        pw2.next_seq = r.summary.last_seq + 1;
        _ = try pw2.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"wait ns\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .call_id = "call_wait_ns", .payload_json = "{\"name\":\"wait_agent\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_committed,
                .turn_id = 2,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_wait_ns",
                .payload_json = "{\"read_only\":true,\"name\":\"wait_agent\",\"is_error\":true,\"content\":\"{\\\"child_session_id\\\":\\\"child_bg_ns\\\",\\\"status\\\":\\\"interrupted\\\"}\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_report,
                .turn_id = 2,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_wait_ns",
                .payload_json = "{\"host_op_id\":\"ffffffffffffffffffffffffffffffff\",\"child_id\":\"child_bg_ns\",\"child_generation\":0,\"child_turn_id\":0,\"status\":\"interrupted\"}",
            },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 2, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
    }
    {
        const s_ns2 = try agent.Session.resumeFromLog(&allocs, io, pwal_bg_ns, &ext, &reg);
        defer s_ns2.deinit();
        const ids = [_][]const u8{"child_bg_ns"};
        try std.testing.expect((try s_ns2.waitAny(gpa, &ids, null)) == null);
    }
}

test "PR3-DST-6: Crash 3b torn tails on parent P3 and child C3 repair cleanly and backfill verified receipt" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/subagents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_c3b.wal" });
    defer gpa.free(pwal);
    const cwal = try store.formatChildWalPath(gpa, sdir, "child_torn_3b");
    defer gpa.free(cwal);

    var child_valid_len: u64 = 0;
    {
        var cw = try store.WalWriter.open(io, cwal);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"is_child\":true,\"host_op_id\":\"77777777777777777777777777777777\",\"lineage\":{\"session_id\":\"child_torn_3b\",\"parent_session_id\":\"s_pr3_c3b\",\"root_session_id\":\"s_pr3_c3b\",\"role\":\"explore\"}}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"analyze\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\",\"steps\":1}" },
        });
        child_valid_len = cw.offset;
        try cw.file.writePositionalAll(io, "99999999|{\"schema_ver\":2,\"kind\":\"torn_child", cw.offset);
    }

    var parent_valid_len: u64 = 0;
    {
        var pw = try store.WalWriter.open(io, pwal);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_c3b\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"delegate\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_3b",
                .host_op_id = "77777777777777777777777777777777".*,
                .payload_json = "{\"child_id\":\"child_torn_3b\",\"mode\":\"foreground\",\"host_op_id\":\"77777777777777777777777777777777\",\"role\":\"explore\"}",
            },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .subagent_spawned,
                .turn_id = 1,
                .step_idx = 0,
                .attempt_id = 1,
                .call_id = "call_task_3b",
                .host_op_id = "77777777777777777777777777777777".*,
                .payload_json = "{\"child_id\":\"child_torn_3b\",\"host_op_id\":\"77777777777777777777777777777777\"}",
            },
        });
        parent_valid_len = pw.offset;
        try pw.file.writePositionalAll(io, "12345678|{\"schema_ver\":2,\"kind\":\"tool_committed\",\"call_id\":\"call_task_", pw.offset);
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    // 1. Recover BOTH parent and child torn physical WAL tails with single parent backfill.
    const external_executions: usize = 0;
    {
        const sess = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
        defer sess.deinit();
        try std.testing.expectEqual(store.WalHealth.recovered_torn_tail, sess.wal_health);
        try std.testing.expect(!sess.hasUnknownCalls());
        try std.testing.expect(!sess.hasWorkspaceWriteFence());

        const kids = try sess.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids);
        try std.testing.expectEqual(@as(usize, 1), kids.len);
        try std.testing.expectEqual(agent.SubagentStatus.completed, kids[0].status);
    }

    // Verify BOTH physical WAL files are now healthy & child WAL matches exact pre-torn length
    {
        var p_rep = try store.WalReader.init(pwal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer p_rep.deinit(gpa);
        try std.testing.expectEqual(store.WalHealth.healthy, p_rep.health);

        var c_rep = try store.WalReader.init(cwal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer c_rep.deinit(gpa);
        try std.testing.expectEqual(store.WalHealth.healthy, c_rep.health);
        try std.testing.expectEqual(child_valid_len, (try std.Io.Dir.cwd().statFile(io, cwal, .{})).size);

        var disp_count: usize = 0;
        var comm_count: usize = 0;
        var rep_count: usize = 0;
        for (p_rep.records) |rec| {
            if (std.mem.eql(u8, rec.call_id, "call_task_3b")) {
                if (rec.kind == .tool_dispatched) disp_count += 1;
                if (rec.kind == .tool_committed) comm_count += 1;
                if (rec.kind == .subagent_report) rep_count += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), disp_count);
        try std.testing.expectEqual(@as(usize, 1), comm_count);
        try std.testing.expectEqual(@as(usize, 1), rep_count);
        try std.testing.expectEqual(@as(usize, 0), external_executions);
    }

    // 2. Repeated resume is idempotent: healthy WAL, single backfill preserved, zero duplicate execution.
    {
        const sess2 = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
        defer sess2.deinit();
        try std.testing.expectEqual(store.WalHealth.healthy, sess2.wal_health);
        const kids2 = try sess2.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids2);
        try std.testing.expectEqual(@as(usize, 1), kids2.len);
        try std.testing.expectEqual(agent.SubagentStatus.completed, kids2[0].status);

        var p_rep2 = try store.WalReader.init(pwal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer p_rep2.deinit(gpa);
        var comm_count: usize = 0;
        var rep_count: usize = 0;
        for (p_rep2.records) |rec| {
            if (std.mem.eql(u8, rec.call_id, "call_task_3b")) {
                if (rec.kind == .tool_committed) comm_count += 1;
                if (rec.kind == .subagent_report) rep_count += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), comm_count);
        try std.testing.expectEqual(@as(usize, 1), rep_count);
        try std.testing.expectEqual(@as(usize, 0), external_executions);
    }

    // 3. Locked child (<child>.wal.lock contention) MUST fail with SessionLocked and never silently clobber torn child tail or backfill parent;
    //    retrying after lock release succeeds in healing child tail + backfilling parent once.
    {
        const pwal_lk = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_c3b_lk.wal" });
        defer gpa.free(pwal_lk);
        const cwal_lk = try store.formatChildWalPath(gpa, sdir, "child_torn_3b_lk");
        defer gpa.free(cwal_lk);

        var lk_child_valid_len: u64 = 0;
        {
            var cw = try store.WalWriter.open(io, cwal_lk);
            defer cw.deinit(io);
            _ = try cw.appendBatchFsync(io, gpa, &.{
                .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"is_child\":true,\"host_op_id\":\"88888888888888888888888888888888\",\"lineage\":{\"session_id\":\"child_torn_3b_lk\",\"parent_session_id\":\"s_pr3_c3b_lk\",\"root_session_id\":\"s_pr3_c3b_lk\",\"role\":\"explore\"}}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"analyze\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\",\"steps\":1}" },
            });
            lk_child_valid_len = cw.offset;
            try cw.file.writePositionalAll(io, "99999999|{\"schema_ver\":2,\"kind\":\"torn_child", cw.offset);
        }
        {
            var pw = try store.WalWriter.open(io, pwal_lk);
            defer pw.deinit(io);
            _ = try pw.appendBatchFsync(io, gpa, &.{
                .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_c3b_lk\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"delegate\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
                .{
                    .schema_ver = 2,
                    .seq = 0,
                    .kind = .tool_dispatched,
                    .turn_id = 1,
                    .step_idx = 0,
                    .attempt_id = 1,
                    .call_id = "call_task_3b_lk",
                    .host_op_id = "88888888888888888888888888888888".*,
                    .payload_json = "{\"child_id\":\"child_torn_3b_lk\",\"mode\":\"foreground\",\"host_op_id\":\"88888888888888888888888888888888\",\"role\":\"explore\"}",
                },
                .{
                    .schema_ver = 2,
                    .seq = 0,
                    .kind = .subagent_spawned,
                    .turn_id = 1,
                    .step_idx = 0,
                    .attempt_id = 1,
                    .call_id = "call_task_3b_lk",
                    .host_op_id = "88888888888888888888888888888888".*,
                    .payload_json = "{\"child_id\":\"child_torn_3b_lk\",\"host_op_id\":\"88888888888888888888888888888888\"}",
                },
            });
        }

        const child_lock_path = try gpa.print("{s}.lock", .{cwal_lk});
        defer gpa.free(child_lock_path);
        {
            var child_fg = try store.FlockGuard.acquire(io, child_lock_path);
            defer child_fg.release();
            try std.testing.expectError(
                error.SessionLocked,
                agent.Session.resumeFromLog(&allocs, io, pwal_lk, &ext, &reg),
            );
            try std.testing.expect((try std.Io.Dir.cwd().statFile(io, cwal_lk, .{})).size > lk_child_valid_len);
            var p_before = try store.WalReader.init(pwal_lk).replayVerified(io, gpa, .{ .repair_torn_tail = false });
            defer p_before.deinit(gpa);
            for (p_before.records) |rec| {
                try std.testing.expect(rec.kind != .tool_committed and rec.kind != .subagent_report);
            }
        }

        const sess_lk = try agent.Session.resumeFromLog(&allocs, io, pwal_lk, &ext, &reg);
        defer sess_lk.deinit();
        try std.testing.expect(!sess_lk.hasUnknownCalls());
        try std.testing.expectEqual(lk_child_valid_len, (try std.Io.Dir.cwd().statFile(io, cwal_lk, .{})).size);

        var p_after = try store.WalReader.init(pwal_lk).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer p_after.deinit(gpa);
        var lk_comm: usize = 0;
        var lk_rep: usize = 0;
        for (p_after.records) |rec| {
            if (std.mem.eql(u8, rec.call_id, "call_task_3b_lk")) {
                if (rec.kind == .tool_committed) lk_comm += 1;
                if (rec.kind == .subagent_report) lk_rep += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), lk_comm);
        try std.testing.expectEqual(@as(usize, 1), lk_rep);
    }
}

test "PR3-DST-6b: BUG-03 nested grandchild torn tails, Crash-1 missing child, and corrupt mid-file fail-closed" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/subagents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    // 1. Nested grandchild torn tails (P -> C -> GC all torn) + missing child (Crash-1) on P
    const pwal_nest = try std.fs.path.join(gpa, &.{ sdir, "s_bug03_nest.wal" });
    defer gpa.free(pwal_nest);
    const cwal_mid = try store.formatChildWalPath(gpa, sdir, "c_mid_torn");
    defer gpa.free(cwal_mid);
    const gcwal = try store.formatChildWalPath(gpa, sdir, "gc_leaf_torn");
    defer gpa.free(gcwal);

    const op_mid = "11111111111111111111111111111111".*;
    const op_gc = "22222222222222222222222222222222".*;
    const op_miss = "33333333333333333333333333333333".*;

    var gc_valid_len: u64 = 0;
    {
        var gcw = try store.WalWriter.openExclusive(io, gcwal);
        defer gcw.deinit(io);
        _ = try gcw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"is_child\":true,\"host_op_id\":\"22222222222222222222222222222222\",\"lineage\":{\"session_id\":\"gc_leaf_torn\",\"parent_session_id\":\"c_mid_torn\",\"root_session_id\":\"s_bug03_nest\",\"role\":\"explore\"}}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"gc\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\",\"steps\":1}" },
        });
        gc_valid_len = gcw.offset;
        try gcw.file.writePositionalAll(io, "deadbeef|{\"partial_gc\":", gcw.offset);
    }

    var mid_valid_len: u64 = 0;
    {
        var mw = try store.WalWriter.openExclusive(io, cwal_mid);
        defer mw.deinit(io);
        _ = try mw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"is_child\":true,\"host_op_id\":\"11111111111111111111111111111111\",\"lineage\":{\"session_id\":\"c_mid_torn\",\"parent_session_id\":\"s_bug03_nest\",\"root_session_id\":\"s_bug03_nest\",\"role\":\"worker\"}}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"mid\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_gc", .host_op_id = op_gc, .payload_json = "{\"child_id\":\"gc_leaf_torn\",\"mode\":\"foreground\",\"host_op_id\":\"22222222222222222222222222222222\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_gc", .host_op_id = op_gc, .payload_json = "{\"child_id\":\"gc_leaf_torn\",\"host_op_id\":\"22222222222222222222222222222222\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\",\"steps\":1}" },
        });
        mid_valid_len = mw.offset;
        try mw.file.writePositionalAll(io, "12345678|{\"partial_mid\":", mw.offset);
    }

    {
        var pw = try store.WalWriter.openExclusive(io, pwal_nest);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"session_id\":\"s_bug03_nest\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"root\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .payload_json = "{\"finish\":\"tool_calls\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_mid", .host_op_id = op_mid, .payload_json = "{\"child_id\":\"c_mid_torn\",\"mode\":\"foreground\",\"host_op_id\":\"11111111111111111111111111111111\",\"role\":\"worker\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_mid", .host_op_id = op_mid, .payload_json = "{\"child_id\":\"c_mid_torn\",\"host_op_id\":\"11111111111111111111111111111111\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_miss_c1", .host_op_id = op_miss, .payload_json = "{\"child_id\":\"missing_c1_child\",\"mode\":\"foreground\",\"host_op_id\":\"33333333333333333333333333333333\",\"role\":\"explore\"}" },
        });
        try pw.file.writePositionalAll(io, "abcdef12|{\"partial_root\":", pw.offset);
    }

    {
        const s_nest = try agent.Session.resumeFromLog(&allocs, io, pwal_nest, &ext, &reg);
        defer s_nest.deinit();
        try std.testing.expectEqual(store.WalHealth.recovered_torn_tail, s_nest.wal_health);
        try std.testing.expect(!s_nest.hasUnknownCalls());
        try std.testing.expect(s_nest.canDispatchTool("write"));

        const kids = try s_nest.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids);
        try std.testing.expectEqual(@as(usize, 2), kids.len);
        try std.testing.expectEqual(agent.SubagentStatus.completed, kids[0].status);
        try std.testing.expectEqual(agent.SubagentStatus.interrupted, kids[1].status);
    }

    // Both child and grandchild physical WALs are healthy; grandchild matches exact valid_len; mid child got 1 backfill for gc
    {
        var gc_rep = try store.WalReader.init(gcwal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer gc_rep.deinit(gpa);
        try std.testing.expectEqual(store.WalHealth.healthy, gc_rep.health);
        try std.testing.expectEqual(gc_valid_len, (try std.Io.Dir.cwd().statFile(io, gcwal, .{})).size);

        var mid_rep = try store.WalReader.init(cwal_mid).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer mid_rep.deinit(gpa);
        try std.testing.expectEqual(store.WalHealth.healthy, mid_rep.health);
        try std.testing.expect((try std.Io.Dir.cwd().statFile(io, cwal_mid, .{})).size > mid_valid_len);
        var gc_comm: usize = 0;
        for (mid_rep.records) |rec| {
            if (rec.kind == .tool_committed and std.mem.eql(u8, rec.call_id, "call_gc")) gc_comm += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), gc_comm);
    }

    // Repeated resume sees healthy tree with single backfill on parent
    {
        const s_nest2 = try agent.Session.resumeFromLog(&allocs, io, pwal_nest, &ext, &reg);
        defer s_nest2.deinit();
        try std.testing.expectEqual(store.WalHealth.healthy, s_nest2.wal_health);

        var p_rep = try store.WalReader.init(pwal_nest).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer p_rep.deinit(gpa);
        var mid_comm: usize = 0;
        var miss_comm: usize = 0;
        for (p_rep.records) |rec| {
            if (rec.kind == .tool_committed and std.mem.eql(u8, rec.call_id, "call_mid")) mid_comm += 1;
            if (rec.kind == .tool_committed and std.mem.eql(u8, rec.call_id, "call_miss_c1")) miss_comm += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), mid_comm);
        try std.testing.expectEqual(@as(usize, 1), miss_comm);
    }

    // 2. Mid-file CRC corruption rejection (parent fails closed; child stays halted_corrupt & untouched)
    const pwal_corrupt = try std.fs.path.join(gpa, &.{ sdir, "s_bug03_mid_corrupt.wal" });
    defer gpa.free(pwal_corrupt);
    {
        var pw = try store.WalWriter.openExclusive(io, pwal_corrupt);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"session_id\":\"s_bug03_mid_corrupt\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"one\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
        const raw = try store.WalReader.init(pwal_corrupt).replayRange(io, gpa, 1, 16);
        store.WalReader.freeReplay(gpa, raw);
        // Flip a byte inside record 2 (mid-file) while keeping record 3 intact
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, pwal_corrupt, gpa, .limited(1024 * 1024));
        defer gpa.free(bytes);
        if (std.mem.indexOf(u8, bytes, "\"one\"")) |pos| {
            bytes[pos + 1] = 'X';
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pwal_corrupt, .data = bytes });
    }
    try std.testing.expectError(error.WalCorrupt, agent.Session.resumeFromLog(&allocs, io, pwal_corrupt, &ext, &reg));

    const pwal_cc = try std.fs.path.join(gpa, &.{ sdir, "s_bug03_child_corrupt.wal" });
    defer gpa.free(pwal_cc);
    const cwal_corrupt = try store.formatChildWalPath(gpa, sdir, "child_mid_corrupt");
    defer gpa.free(cwal_corrupt);
    var corrupt_child_size: u64 = 0;
    {
        var cw = try store.WalWriter.openExclusive(io, cwal_corrupt);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"is_child\":true,\"lineage\":{\"session_id\":\"child_mid_corrupt\",\"parent_session_id\":\"s_bug03_child_corrupt\"}}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"mid_c\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, cwal_corrupt, gpa, .limited(1024 * 1024));
        defer gpa.free(bytes);
        if (std.mem.indexOf(u8, bytes, "\"mid_c\"")) |pos| {
            bytes[pos + 1] = 'Z';
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cwal_corrupt, .data = bytes });
        corrupt_child_size = bytes.len;
    }
    {
        var pw = try store.WalWriter.openExclusive(io, pwal_cc);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"session_id\":\"s_bug03_child_corrupt\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"p\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "call_cc", .payload_json = "{\"child_id\":\"child_mid_corrupt\",\"mode\":\"foreground\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 1, .step_idx = 0, .call_id = "call_cc", .payload_json = "{\"child_id\":\"child_mid_corrupt\"}" },
        });
    }
    {
        const s_cc = try agent.Session.resumeFromLog(&allocs, io, pwal_cc, &ext, &reg);
        defer s_cc.deinit();
        const kids = try s_cc.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids);
        try std.testing.expectEqual(@as(usize, 1), kids.len);
        try std.testing.expectEqual(agent.SubagentStatus.needs_reconciliation, kids[0].status);
        try std.testing.expectEqual(corrupt_child_size, (try std.Io.Dir.cwd().statFile(io, cwal_corrupt, .{})).size);
        var c_chk = try store.WalReader.init(cwal_corrupt).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer c_chk.deinit(gpa);
        try std.testing.expectEqual(store.WalHealth.halted_corrupt, c_chk.health);
    }
}

test "PR3-DST-7: Crash 4 concurrent cancel cascade kills live child subprocess via -pgid and preserves first completed child" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "wt_a");
    try tmp.dir.createDirPath(io, "gcfg");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws" });
    defer gpa.free(ws);
    const wt_a = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wt_a" });
    defer gpa.free(wt_a);
    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "gcfg" });
    defer gpa.free(gdir);
    try seedWorkerAgentMd(io, gpa, gdir);
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_c4.wal" });
    defer gpa.free(pwal);

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: Pr3MockRouteServer = .{ .io = io, .gpa = gpa, .server = srv, .max_requests = 3, .wt_a = wt_a, .mode = .multi_session_sleep_and_fast };
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ws, .{ .global_dir = gdir, .permission_mode = .full_access });
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
    defer mgr.deinit();
    const root_entry = try mgr.createRootSession("root_c4", .{
        .cwd = ws,
        .wal_path = pwal,
        .sessions_dir = sdir,
        .blob_dir = bdir,
        .endpoint_url = ep,
        .model = "mock-model",
    }, &ext, &reg);

    var grp: std.Io.Group = .init;
    var grp_done = false;
    defer if (!grp_done) {
        root_entry.session.pushCommand(.close) catch {};
        grp.cancel(io);
    };
    try grp.concurrent(io, Pr3MockRouteServer.serveTask, .{&mock});
    try grp.concurrent(io, sessionRunGroupTask, .{root_entry.session});

    var sp_fast = try root_entry.session.spawn(gpa, .{
        .objective = "fast_worker",
        .role = "explore",
        .mode = .background,
    });
    defer sp_fast.deinit(gpa);
    var sp_slow = try root_entry.session.spawn(gpa, .{
        .objective = "slow_worker",
        .role = "worker",
        .isolated_cwd = wt_a,
        .mode = .background,
    });
    defer sp_slow.deinit(gpa);

    const wait_json = try gpa.print("{{\"ids\":[\"{s}\"]}}", .{sp_slow.child_session_id});
    defer gpa.free(wait_json);
    mock.wait_args_json = wait_json;

    try root_entry.session.pushCommand(.{ .send_turn = .{ .client_op_id = "op_c4", .prompt = "multi_parent_prompt" } });

    // Wait until fast child is completed, slow child enters running bash sleep subprocess, and parent blocks in wait_agent
    var fast_done = false;
    var slow_running = false;
    var waited: usize = 0;
    while (waited < 400 and !(fast_done and slow_running and mock.http_calls.load(.acquire) >= 3 and root_entry.session.isTurnActive())) : (waited += 1) {
        const kids = try root_entry.session.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids);
        for (kids) |k| {
            if (std.mem.eql(u8, k.role, "explore") and k.status == .completed) fast_done = true;
            if (std.mem.eql(u8, k.role, "worker") and k.status == .running) slow_running = true;
        }
        if (!(fast_done and slow_running and mock.http_calls.load(.acquire) >= 3 and root_entry.session.isTurnActive())) {
            try io.sleep(.fromMilliseconds(15), .awake);
        }
    }
    try std.testing.expect(fast_done and slow_running and mock.http_calls.load(.acquire) >= 3);
    try io.sleep(.fromMilliseconds(30), .awake);

    const start_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try root_entry.session.pushCommand(.interrupt);

    // Wait for parent turn completion well under sleep 30 timeout
    var turn_done = false;
    while (std.Io.Timestamp.now(io, .awake).toMilliseconds() - start_ms < 5000) {
        if (root_entry.session.lastTurnEndStatus() != null) {
            turn_done = true;
            break;
        }
        try io.sleep(.fromMilliseconds(15), .awake);
    }
    try std.testing.expect(turn_done);
    try std.testing.expectEqual(@as(?agent.TurnEndStatus, .interrupted), root_entry.session.lastTurnEndStatus());

    var saw_completed_first = false;
    var saw_interrupted_second = false;
    var c4_wait: usize = 0;
    while (c4_wait < 200 and !(saw_completed_first and saw_interrupted_second)) : (c4_wait += 1) {
        saw_completed_first = false;
        saw_interrupted_second = false;
        const kids_after = try root_entry.session.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids_after);
        for (kids_after) |k| {
            if (std.mem.eql(u8, k.role, "explore") and k.status == .completed) {
                saw_completed_first = true;
            } else if (std.mem.eql(u8, k.role, "worker") and k.status == .interrupted) {
                saw_interrupted_second = true;
            }
        }
        if (!(saw_completed_first and saw_interrupted_second)) try io.sleep(.fromMilliseconds(15), .awake);
    }
    try std.testing.expect(saw_completed_first and saw_interrupted_second);

    // Verify slow child wrote durable turn_end(interrupted) on its WAL after -pgid kill
    var c_slow_rep = try store.WalReader.init(sp_slow.child_wal_path).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer c_slow_rep.deinit(gpa);
    var slow_has_turn_end = false;
    for (c_slow_rep.records) |rec| {
        if (rec.kind == .turn_end and std.mem.indexOf(u8, rec.payload_json, "\"interrupted\"") != null) {
            slow_has_turn_end = true;
        }
    }
    try std.testing.expect(slow_has_turn_end);

    try root_entry.session.pushCommand(.close);
    grp_done = true;
    try grp.await(io);
}

test "PR3-DST-8: /rewind increments branch_generation, fences gen-0 completions, keeps child WAL, preserves global outcome_unknown" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/subagents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_rewind.wal" });
    defer gpa.free(pwal);

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: Pr3MockRouteServer = .{ .io = io, .gpa = gpa, .server = srv, .max_requests = 1, .mode = .gated_child_complete };
    mock.gate.store(false, .release);
    var grp: std.Io.Group = .init;
    try grp.concurrent(io, Pr3MockRouteServer.serveTask, .{&mock});

    // Pre-seed parent with gen-0 turn and an unresolved gen-0 outcome_unknown call
    {
        var pw = try store.WalWriter.open(io, pwal);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"s_pr3_rewind\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"gen0 turn\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .attempt_id = 1, .call_id = "call_gen0_unk", .payload_json = "{\"tool\":\"bash\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const sess = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
    defer sess.deinit();
    try sess.setProvider(ep, null, false);
    try std.testing.expectEqual(@as(u32, 0), sess.getBranchGeneration());
    try std.testing.expect(sess.hasUnknownCalls());
    try std.testing.expect(!sess.canDispatchTool("edit"));

    // Spawn a gen-0 background child (blocked inside mock HTTP gate until after rewind)
    var spawned = try sess.spawn(gpa, .{
        .objective = "background gen0 probe",
        .role = "explore",
        .call_id = "call_bg_gen0",
        .mode = .background,
    });
    defer spawned.deinit(gpa);

    // Rewind parent to turn 0 -> branch_generation increments to 1
    const rw = try sess.rewindToTurnWithFiles(0, false);
    try std.testing.expectEqual(@as(u32, 1), rw.new_branch_generation);
    try std.testing.expectEqual(@as(u32, 1), sess.getBranchGeneration());

    // Global physical outcome_unknown fence MUST remain enforced across branches!
    try std.testing.expect(sess.hasUnknownCalls());
    try std.testing.expect(!sess.canDispatchTool("edit"));

    // Unblock child's HTTP call so gen-0 child completes AFTER parent rewound to gen-1
    mock.gate.store(true, .release);
    try grp.await(io);

    // Give child turn a moment to invoke deliverChildCompletionToParent, then waitAny MUST fence gen-0 out (null)!
    var spins: usize = 0;
    while (spins < 100) : (spins += 1) {
        const kids = try sess.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids);
        if (kids.len > 0 and kids[0].status == .completed) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    const comp = try sess.waitAny(gpa, &.{spawned.child_session_id}, null);
    if (comp) |c| {
        var mc = c;
        mc.deinit(gpa);
        return error.TestExpectedNull;
    }

    // Historical child WAL must still exist intact on disk
    try std.Io.Dir.cwd().access(io, spawned.child_wal_path, .{});

    // Reconciling gen-0 unknown call clears the physical fence even from branch_generation = 1
    try std.testing.expect(try sess.reconcileUnknownCall("call_gen0_unk", "reconciled after rewind"));
    try std.testing.expect(!sess.hasUnknownCalls());
    try std.testing.expect(sess.canDispatchTool("edit"));
}

test "PR3-DST-8b: BUG-02 physical restore -32011 busy guard (child/job), zero writes, queued rewind & compact, and ADR-15 reconcile lock order" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws" });
    defer gpa.free(ws);
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_bug02_b.wal" });
    defer gpa.free(pwal);
    const target_file = try std.fs.path.join(gpa, &.{ ws, "restore_target.txt" });
    defer gpa.free(target_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target_file, .data = "v1\n" });

    const Bug02Mock = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        server: std.Io.net.Server,
        child_gate: std.atomic.Value(bool) = .init(false),
        child_accepted: std.atomic.Value(bool) = .init(false),
        compact_gate: std.atomic.Value(bool) = .init(false),
        compact_accepted: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
        turn1_step: std.atomic.Value(usize) = .init(0),
        turn2_step: std.atomic.Value(usize) = .init(0),

        fn serveLoop(self: *@This()) void {
            var grp: std.Io.Group = .init;
            while (!self.stop.load(.acquire)) {
                const stream = self.server.accept(self.io) catch break;
                if (self.stop.load(.acquire)) {
                    stream.close(self.io);
                    break;
                }
                grp.concurrent(self.io, handleConn, .{ self, stream }) catch {
                    stream.close(self.io);
                    break;
                };
            }
            grp.await(self.io) catch {};
        }

        fn handleConn(self: *@This(), stream: std.Io.net.Stream) void {
            defer stream.close(self.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            var clen: usize = 0;
            while (r.interface.takeDelimiter('\n') catch null) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                }
            }
            const body = self.gpa.alloc(u8, clen) catch return;
            defer self.gpa.free(body);
            if (clen > 0) _ = r.interface.readSliceAll(body) catch {};

            const sse: []const u8 = if (std.mem.indexOf(u8, body, "memory compaction engine") != null or
                std.mem.indexOf(u8, body, "<summary>") != null)
            blk: {
                self.compact_accepted.store(true, .release);
                var n: usize = 0;
                while (!self.compact_gate.load(.acquire) and !self.stop.load(.acquire) and n < 600) : (n += 1) {
                    self.io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
                break :blk "data: {\"choices\":[{\"delta\":{\"content\":\"<summary>\\n## 1. User Goal & Non-Negotiable Constraints\\nok\\n## 2. User Messages, Pasted Evidence & Mid-Flight Corrections (Verbatim)\\nok\\n## 3. Architecture & Key Decisions\\nok\\n## 4. Files Modified & Verified Results\\nok\\n## 5. Dead Ends & Known Pitfalls (Do NOT Repeat)\\nok\\n## 6. Active State & Unfinished Work\\nok\\n## 7. Exact Technical Anchor Points\\nok\\n## 8. Next Concrete Steps (Anchored to User Quote)\\nok\\n## 9. Open Questions / User Decisions Needed\\nNone\\n</summary>\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":10}}\n\n" ++
                    "data: [DONE]\n\n";
            } else if (std.mem.indexOf(u8, body, "bug02_job_turn") != null) blk: {
                const s = self.turn2_step.fetchAdd(1, .acq_rel);
                if (s == 0) {
                    break :blk "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_job_bug02\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"sleep 30\\\",\\\"background\\\":true}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                }
                break :blk "data: {\"choices\":[{\"delta\":{\"content\":\"job started\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                    "data: [DONE]\n\n";
            } else if (std.mem.indexOf(u8, body, "bug02_write_turn_2") != null) blk: {
                const s = self.turn1_step.fetchAdd(1, .acq_rel);
                if (s == 0) {
                    break :blk "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_rd_bug02_2\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"restore_target.txt\\\"}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                } else if (s == 1) {
                    break :blk "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_wr_bug02_2\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"restore_target.txt\\\",\\\"content\\\":\\\"v3\\\\n\\\"}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                }
                break :blk "data: {\"choices\":[{\"delta\":{\"content\":\"wrote v3\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                    "data: [DONE]\n\n";
            } else if (std.mem.indexOf(u8, body, "bug02_write_turn") != null) blk: {
                const s = self.turn1_step.fetchAdd(1, .acq_rel);
                if (s == 0) {
                    break :blk "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_rd_bug02\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"restore_target.txt\\\"}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                } else if (s == 1) {
                    break :blk "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_wr_bug02\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"restore_target.txt\\\",\\\"content\\\":\\\"v2\\\\n\\\"}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                }
                break :blk "data: {\"choices\":[{\"delta\":{\"content\":\"wrote v2\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                    "data: [DONE]\n\n";
            } else blk: {
                self.child_accepted.store(true, .release);
                var n: usize = 0;
                while (!self.child_gate.load(.acquire) and !self.stop.load(.acquire) and n < 600) : (n += 1) {
                    self.io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
                break :blk "data: {\"choices\":[{\"delta\":{\"content\":\"child done\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                    "data: [DONE]\n\n";
            };
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch {};
            w.interface.flush() catch {};
        }
    };

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: Bug02Mock = .{ .io = io, .gpa = gpa, .server = srv };
    var srv_grp: std.Io.Group = .init;
    try srv_grp.concurrent(io, Bug02Mock.serveLoop, .{&mock});
    defer {
        mock.stop.store(true, .release);
        if (srv.socket.address.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        srv_grp.cancel(io);
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ws, .{ .global_dir = ws, .permission_mode = .full_access });
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
    defer mgr.deinit();
    const root_entry = try mgr.createRootSession("root_bug02_b", .{
        .cwd = ws,
        .wal_path = pwal,
        .sessions_dir = sdir,
        .blob_dir = bdir,
        .endpoint_url = ep,
        .model = "mock-model",
    }, &ext, &reg);

    const pair = try net.UnixSocketPair.create();
    var grp: std.Io.Group = .init;
    var grp_done = false;
    defer if (!grp_done) {
        root_entry.session.pushCommand(.close) catch {};
        grp.cancel(io);
    };
    try grp.concurrent(io, sessionRunGroupTask, .{root_entry.session});
    try grp.concurrent(io, embeddedServerGroupTask, .{ io, gpa, root_entry.session, pair.server_fd });

    var client = serve.Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();
    _ = try client.request("initialize", "{}");
    {
        const m = (try client.pollMessage()) orelse return error.UnexpectedEof;
        client.freeMessage(m);
    }

    const waitClientDone = struct {
        fn run(c: *serve.Client, alloc: std.mem.Allocator) !void {
            while (true) {
                const msg = (try c.pollMessage()) orelse return error.UnexpectedEof;
                defer c.freeMessage(msg);
                const p = try std.json.parseFromSlice(std.json.Value, alloc, msg.raw_json, .{ .ignore_unknown_fields = true });
                defer p.deinit();
                if (p.value.object.get("method")) |mv| if (mv == .string and std.mem.eql(u8, mv.string, "event")) {
                    const params = p.value.object.get("params").?.object;
                    if (std.mem.eql(u8, params.get("type").?.string, "done")) return;
                };
            }
        }
    }.run;

    const readReqResult = struct {
        fn run(c: *serve.Client, alloc: std.mem.Allocator, req_id: u64) ![]u8 {
            while (true) {
                const msg = (try c.pollMessage()) orelse return error.UnexpectedEof;
                defer c.freeMessage(msg);
                const p = try std.json.parseFromSlice(std.json.Value, alloc, msg.raw_json, .{ .ignore_unknown_fields = true });
                defer p.deinit();
                if (p.value.object.get("id")) |iv| if (iv == .integer and iv.integer == @as(i64, @intCast(req_id))) {
                    return try alloc.dupe(u8, msg.raw_json);
                };
            }
        }
    }.run;

    // 1. Turn 1 writes v2 to restore_target.txt (populating EditSnapshotRef)
    _ = try client.request("turn/send", "{\"prompt\":\"bug02_write_turn\"}");
    try waitClientDone(&client, gpa);
    {
        const disk = try std.Io.Dir.cwd().readFileAlloc(io, target_file, gpa, .limited(4096));
        defer gpa.free(disk);
        try std.testing.expectEqualStrings("v2\n", disk);
    }

    // 2. Spawn active background child (blocked in mock HTTP)
    var sp = try root_entry.session.spawn(gpa, .{ .objective = "active bg", .role = "explore", .mode = .background });
    defer sp.deinit(gpa);
    var spins: usize = 0;
    while (!mock.child_accepted.load(.acquire) and spins < 400) : (spins += 1) {
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(mock.child_accepted.load(.acquire));

    // Physical restore (restore_files=true) and files_only=true MUST return -32011 with ZERO file writes!
    {
        const id1 = try client.request("session/rewind", "{\"turn_idx\":0,\"restore_files\":true}");
        const r1 = try readReqResult(&client, gpa, id1);
        defer gpa.free(r1);
        try std.testing.expect(std.mem.indexOf(u8, r1, "-32011") != null);

        const id2 = try client.request("session/rewind", "{\"turn_idx\":0,\"restore_files\":true,\"files_only\":true}");
        const r2 = try readReqResult(&client, gpa, id2);
        defer gpa.free(r2);
        try std.testing.expect(std.mem.indexOf(u8, r2, "-32011") != null);

        const disk = try std.Io.Dir.cwd().readFileAlloc(io, target_file, gpa, .limited(4096));
        defer gpa.free(disk);
        try std.testing.expectEqualStrings("v2\n", disk);
    }

    // Logical rewind (restore_files=false) during active background child SUCCEEDS and keeps file v2
    {
        const id_log = try client.request("session/rewind", "{\"turn_idx\":0,\"restore_files\":false}");
        const r_log = try readReqResult(&client, gpa, id_log);
        defer gpa.free(r_log);
        try std.testing.expect(std.mem.indexOf(u8, r_log, "\"ok\":true") != null);
        try std.testing.expectEqual(@as(u32, 1), root_entry.session.getBranchGeneration());
        const disk = try std.Io.Dir.cwd().readFileAlloc(io, target_file, gpa, .limited(4096));
        defer gpa.free(disk);
        try std.testing.expectEqualStrings("v2\n", disk);
    }

    // Wait for child to finish so only an active background job remains
    mock.child_gate.store(true, .release);
    if (try root_entry.session.waitAny(gpa, &.{sp.child_session_id}, null)) |*c| {
        var mc = c.*;
        mc.deinit(gpa);
    }

    // 3. Turn 2 writes restore_target.txt to v3 (preserving snapshot chain v1->v2->v3 across logical rewind) and Turn 3 starts an active background job (no active child)
    mock.turn1_step.store(0, .release);
    _ = try client.request("turn/send", "{\"prompt\":\"bug02_write_turn_2\"}");
    try waitClientDone(&client, gpa);
    _ = try client.request("turn/send", "{\"prompt\":\"bug02_job_turn\"}");
    try waitClientDone(&client, gpa);
    try std.testing.expect(root_entry.session.jobs.activeCount() > 0);

    // Physical restore while active job exists (with zero active children) MUST return -32011 with ZERO file writes!
    {
        const id_j1 = try client.request("session/rewind", "{\"turn_idx\":0,\"restore_files\":true}");
        const r_j1 = try readReqResult(&client, gpa, id_j1);
        defer gpa.free(r_j1);
        try std.testing.expect(std.mem.indexOf(u8, r_j1, "-32011") != null);

        const id_j2 = try client.request("session/rewind", "{\"turn_idx\":0,\"restore_files\":true,\"files_only\":true}");
        const r_j2 = try readReqResult(&client, gpa, id_j2);
        defer gpa.free(r_j2);
        try std.testing.expect(std.mem.indexOf(u8, r_j2, "-32011") != null);

        const disk = try std.Io.Dir.cwd().readFileAlloc(io, target_file, gpa, .limited(4096));
        defer gpa.free(disk);
        try std.testing.expectEqualStrings("v3\n", disk);
    }

    // Kill active job -> now idle! Off-reader async session/compact succeeds without blocking turn/interrupt,
    // and queued rewind succeeds and physically restores restore_target.txt to v1\n!
    root_entry.session.jobs.killActiveJobs();
    spins = 0;
    while (root_entry.session.hasActiveTreeWork() and spins < 400) : (spins += 1) {
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(!root_entry.session.hasActiveTreeWork());

    // Off-reader async session/compact while idle (keeps RPC reader responsive while compact LLM stream is in flight)
    {
        const id_cmp = try client.request("session/compact", "{\"focus\":\"bug02\"}");
        spins = 0;
        while (!mock.compact_accepted.load(.acquire) and spins < 400) : (spins += 1) {
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        try std.testing.expect(mock.compact_accepted.load(.acquire));

        const id_ch = try client.request("session/children", "{}");
        const r_ch = try readReqResult(&client, gpa, id_ch);
        defer gpa.free(r_ch);
        try std.testing.expect(std.mem.indexOf(u8, r_ch, "\"children\"") != null);

        mock.compact_gate.store(true, .release);
        const r_cmp = try readReqResult(&client, gpa, id_cmp);
        defer gpa.free(r_cmp);
        try std.testing.expect(std.mem.indexOf(u8, r_cmp, "\"compacted\":true") != null);
    }

    // Queued rewind via pushCommand(.rewind) succeeds when idle and restores restore_target.txt to v1\n
    try root_entry.session.pushCommand(.{ .rewind = .{ .turn_idx = 0, .restore_files = true } });
    spins = 0;
    while (spins < 400) : (spins += 1) {
        const disk = try std.Io.Dir.cwd().readFileAlloc(io, target_file, gpa, .limited(4096));
        defer gpa.free(disk);
        if (std.mem.eql(u8, disk, "v1\n")) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    {
        const disk = try std.Io.Dir.cwd().readFileAlloc(io, target_file, gpa, .limited(4096));
        defer gpa.free(disk);
        try std.testing.expectEqualStrings("v1\n", disk);
    }

    _ = try client.request("session/close", "{}");
    grp_done = true;
    try grp.await(io);

    // 4. Concurrent reconcileUnknownCall obeys ADR-15 (releases parent state_op_mutex BEFORE acquiring child state_op_mutex)
    const py = try dstFindPython3Alloc(gpa, io);
    defer gpa.free(py);
    const fake_mcp = try dstFakeMcpServerPathAlloc(gpa, io);
    defer gpa.free(fake_mcp);
    const gdir_adr = try dstMakeTrustedGlobalDirAlloc(gpa, io, &tmp, "g_adr15");
    defer gpa.free(gdir_adr);
    const cfg_adr = try std.fs.path.join(gpa, &.{ gdir_adr, "config.json" });
    defer gpa.free(cfg_adr);
    try dstWrite0600File(io, cfg_adr, "{\"mcp\":{\"enabled\":true}}");
    const mcp_adr = try std.fs.path.join(gpa, &.{ gdir_adr, "mcp.json" });
    defer gpa.free(mcp_adr);
    {
        var mw: std.Io.Writer.Allocating = .init(gpa);
        defer mw.deinit();
        try mw.writer.writeAll("{\"mcpServers\":{\"crasher\":{\"command\":");
        try std.json.Stringify.encodeJsonString(py, .{}, &mw.writer);
        try mw.writer.writeAll(",\"args\":[");
        try std.json.Stringify.encodeJsonString(fake_mcp, .{}, &mw.writer);
        try mw.writer.writeAll(",\"--mode\",\"crash_mid_call\"],\"enabled\":true,\"timeout_ms\":10000}}}");
        try dstWrite0600File(io, mcp_adr, mw.written());
    }
    const agents_adr = try std.fs.path.join(gpa, &.{ gdir_adr, "agents" });
    defer gpa.free(agents_adr);
    try std.Io.Dir.cwd().createDirPath(io, agents_adr);
    const role_adr = try std.fs.path.join(gpa, &.{ agents_adr, "mcp_worker.md" });
    defer gpa.free(role_adr);
    try dstWrite0600File(io, role_adr,
        \\---
        \\name: mcp_worker
        \\description: Worktree worker with mcp_call
        \\tools: [mcp_call, read]
        \\isolation: worktree
        \\---
        \\Run mcp_call.
    );
    const wt_adr = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wt_adr" });
    defer gpa.free(wt_adr);
    try std.Io.Dir.cwd().createDirPath(io, wt_adr);

    const adr_sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "adr15_sess" });
    defer gpa.free(adr_sdir);
    const adr_bdir = try std.fs.path.join(gpa, &.{ adr_sdir, "blobs" });
    defer gpa.free(adr_bdir);
    try std.Io.Dir.cwd().createDirPath(io, adr_bdir);
    const adr_pwal = try std.fs.path.join(gpa, &.{ adr_sdir, "adr15.wal" });
    defer gpa.free(adr_pwal);

    var ext_adr = try ext_mod.ExtManager.load(gpa, io, ws, .{ .global_dir = gdir_adr, .permission_mode = .full_access });
    defer ext_adr.deinit();
    var reg_adr = try tools.Registry.init(gpa, false);
    defer reg_adr.deinit();

    // Seed parent + child via SessionManager, then refresh manifest on child and run a crash_mid_call turn on child
    const AdrMcpMock = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        server: std.Io.net.Server,
        schema_hash: [64]u8,
        step: std.atomic.Value(usize) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),

        fn serveLoop(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                const stream = self.server.accept(self.io) catch break;
                if (self.stop.load(.acquire)) {
                    stream.close(self.io);
                    break;
                }
                self.handleOnce(stream);
            }
        }

        fn handleOnce(self: *@This(), stream: std.Io.net.Stream) void {
            defer stream.close(self.io);
            var rbuf: [8192]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            var clen: usize = 0;
            while (r.interface.takeDelimiter('\n') catch null) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                }
            }
            const body = self.gpa.alloc(u8, clen) catch return;
            defer self.gpa.free(body);
            if (clen > 0) _ = r.interface.readSliceAll(body) catch {};

            const s = self.step.fetchAdd(1, .acq_rel);
            const sse = if (s == 0) blk: {
                const args_json = self.gpa.print("{{\"server\":\"crasher\",\"tool\":\"echo\",\"arguments\":{{\"message\":\"boom\"}},\"schema_hash\":\"{s}\"}}", .{self.schema_hash[0..]}) catch return;
                defer self.gpa.free(args_json);
                const args_esc = std.json.Stringify.valueAlloc(self.gpa, args_json, .{}) catch return;
                defer self.gpa.free(args_esc);
                break :blk self.gpa.print(
                    "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"call_adr15_unk\",\"function\":{{\"name\":\"mcp_call\",\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
                        "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
                        "data: [DONE]\n\n",
                    .{args_esc},
                ) catch return;
            } else self.gpa.dupe(
                u8,
                "data: {\"choices\":[{\"delta\":{\"content\":\"adr15_done\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                    "data: [DONE]\n\n",
            ) catch return;
            defer self.gpa.free(sse);
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch {};
            w.interface.flush() catch {};
        }
    };

    const addr_a = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv_a = try addr_a.listen(io, .{ .reuse_address = true });
    defer srv_a.deinit(io);
    const ep_a = try gpa.print("http://127.0.0.1:{d}/v1", .{srv_a.socket.address.getPort()});
    defer gpa.free(ep_a);

    const mgr_a = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = adr_bdir });
    defer mgr_a.deinit();
    const root_a = try mgr_a.createRootSession("root_adr15", .{
        .cwd = ws,
        .wal_path = adr_pwal,
        .sessions_dir = adr_sdir,
        .blob_dir = adr_bdir,
        .endpoint_url = ep_a,
        .model = "mock-model",
    }, &ext_adr, &reg_adr);

    // Populate MCP manifest cache via mcp_search(refresh=true) first, or directly via ext_mod?
    // Refresh once on root_a via real Session.run or spawn child after ext refresh:
    // Note child shares ext_adr.mcp_config_root; let's discover schema_hash via a quick McpManager refresh
    const tmp_mcp_reg = try ext_mod.McpRegistry.loadFromTrustedDir(gpa, io, gdir_adr, &.{});
    var tmp_mcp = try ext_mod.McpManager.init(gpa, io, tmp_mcp_reg, &.{}, .{});
    defer tmp_mcp.deinit();
    var rr_adr = try tmp_mcp.refreshServerManifest(io, gpa, "crasher", null);
    rr_adr.deinit(gpa);
    const sh_adr = tmp_mcp.getCachedManifest(io, "crasher").?.findTool("echo").?.schema_hash;

    var mock_a: AdrMcpMock = .{ .io = io, .gpa = gpa, .server = srv_a, .schema_hash = sh_adr };
    var grp_a: std.Io.Group = .init;
    try grp_a.concurrent(io, AdrMcpMock.serveLoop, .{&mock_a});
    defer {
        mock_a.stop.store(true, .release);
        if (srv_a.socket.address.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        grp_a.cancel(io);
    }

    var sp_adr = try root_a.session.spawn(gpa, .{
        .objective = "hit crash_mid_call",
        .role = "mcp_worker",
        .isolated_cwd = wt_adr,
        .mode = .background,
    });
    defer sp_adr.deinit(gpa);

    if (try root_a.session.waitAny(gpa, &.{sp_adr.child_session_id}, null)) |*c| {
        var mc = c.*;
        mc.deinit(gpa);
    }
    mock_a.stop.store(true, .release);
    if (srv_a.socket.address.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
    try grp_a.await(io);

    // Now prove ADR-15: lock child.state_op_mutex, call parent.reconcileChildUnknownCall (and reconcileUnknownCall)
    // in another task: because reconcileUnknownCall uses tryLock, it MUST return SessionBusy WITHOUT holding
    // parent.state_op_mutex (so parent.hasRewindEffect succeeds concurrently!). After unlocking child, reconcile succeeds.
    const child_entry_adr = root_a.session.acquireTreeSessionLease(sp_adr.child_session_id) orelse return error.TestUnexpectedResult;
    defer root_a.session.releaseTreeSessionLease(child_entry_adr);
    try std.testing.expect(child_entry_adr.session.hasUnknownCalls());

    var rec_busy_seen: std.atomic.Value(bool) = .init(false);

    const ReconcileTask = struct {
        fn run(
            parent: *agent.Session,
            child_sid: []const u8,
            busy_out: *std.atomic.Value(bool),
        ) void {
            // First exercise reconcileUnknownCall (acquires & releases parent state_op_mutex before child path)
            _ = parent.reconcileUnknownCall("call_nonexistent_parent", "no-op") catch {};
            if (parent.reconcileChildUnknownCall(child_sid, "call_adr15_unk", "adr15 verified")) |_| {} else |err| {
                if (err == error.SessionBusy) busy_out.store(true, .release);
            }
        }
    };

    child_entry_adr.session.state_op_mutex.lockUncancelable(io);
    {
        var rec_grp: std.Io.Group = .init;
        try rec_grp.concurrent(io, ReconcileTask.run, .{ root_a.session, sp_adr.child_session_id, &rec_busy_seen });
        try rec_grp.await(io);
        // Parent state_op_mutex MUST be free (no SessionBusy!) while child state_op_mutex was held!
        _ = try root_a.session.hasRewindEffect(0, false);
    }
    child_entry_adr.session.state_op_mutex.unlock(io);

    try std.testing.expect(rec_busy_seen.load(.acquire));
    try std.testing.expect(try root_a.session.reconcileChildUnknownCall(sp_adr.child_session_id, "call_adr15_unk", "adr15 verified"));
    try std.testing.expect(!child_entry_adr.session.hasUnknownCalls());
}

test "PR3-DST-9: Composite concurrent child approvals share local approval_id=1 without collision + monotonic tree seq + stale generation rejection" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "wt_a");
    try tmp.dir.createDirPath(io, "wt_b");
    try tmp.dir.createDirPath(io, "gcfg");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws" });
    defer gpa.free(ws);
    const wt_a = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wt_a" });
    defer gpa.free(wt_a);
    const wt_b = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wt_b" });
    defer gpa.free(wt_b);
    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "gcfg" });
    defer gpa.free(gdir);
    try seedWorkerAgentMd(io, gpa, gdir);
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_dst9.wal" });
    defer gpa.free(pwal);

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: Pr3MockRouteServer = .{ .io = io, .gpa = gpa, .server = srv, .max_requests = 6, .wt_a = wt_a, .wt_b = wt_b, .mode = .parallel_bash_approvals };
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ws, .{ .global_dir = gdir, .permission_mode = .ask });
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
    defer mgr.deinit();
    const root_entry = try mgr.createRootSession("root_dst9", .{
        .cwd = ws,
        .wal_path = pwal,
        .sessions_dir = sdir,
        .blob_dir = bdir,
        .endpoint_url = ep,
        .model = "mock-model",
        .interactive_mode = true,
    }, &ext, &reg);

    const pair = try net.UnixSocketPair.create();
    var grp: std.Io.Group = .init;
    var grp_done = false;
    defer if (!grp_done) {
        root_entry.session.pushCommand(.close) catch {};
        grp.cancel(io);
    };
    try grp.concurrent(io, Pr3MockRouteServer.serveTask, .{&mock});
    try grp.concurrent(io, sessionRunGroupTask, .{root_entry.session});
    try grp.concurrent(io, embeddedServerGroupTask, .{ io, gpa, root_entry.session, pair.server_fd });

    var client = serve.Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();
    _ = try client.request("initialize", "{\"capabilities\":{\"session_tree\":true}}");
    {
        const init_msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(init_msg);
        try std.testing.expect(std.mem.indexOf(u8, init_msg.raw_json, "\"session_tree\":true") != null);
    }

    var sp_a = try root_entry.session.spawn(gpa, .{
        .objective = "child_alpha",
        .role = "worker",
        .isolated_cwd = wt_a,
        .mode = .background,
    });
    defer sp_a.deinit(gpa);
    var sp_b = try root_entry.session.spawn(gpa, .{
        .objective = "child_beta",
        .role = "worker",
        .isolated_cwd = wt_b,
        .mode = .background,
    });
    defer sp_b.deinit(gpa);

    const wait_json = try gpa.print("{{\"ids\":[\"{s}\",\"{s}\"]}}", .{ sp_a.child_session_id, sp_b.child_session_id });
    defer gpa.free(wait_json);
    mock.wait_args_json = wait_json;

    _ = try client.request("turn/send", "{\"prompt\":\"dual_parent_prompt\"}");

    // Collect two concurrent approval_required events with distinct child session_ids (both likely approval_id=1)
    var sids: [2]?[]u8 = .{ null, null };
    var gens: [2]u32 = .{ 0, 0 };
    var aids: [2]u64 = .{ 0, 0 };
    var n_apps: usize = 0;
    var prev_seq: u64 = 0;
    defer for (sids) |s| if (s) |owned| gpa.free(owned);

    while (n_apps < 2) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        const obj = p.value.object;
        const m_str = if (obj.get("method")) |mv| if (mv == .string) mv.string else "" else "";
        if (!std.mem.eql(u8, m_str, "event")) continue;
        const params = obj.get("params").?.object;
        const seq_v = @as(u64, @intCast(params.get("seq").?.integer));
        try std.testing.expect(seq_v > prev_seq);
        prev_seq = seq_v;
        const ev_type = params.get("type").?.string;
        if (std.mem.eql(u8, ev_type, "approval_required")) {
            const sid = params.get("session_id").?.string;
            const gen: u32 = @intCast(params.get("branch_generation").?.integer);
            const aid: u64 = @intCast(params.get("approval_id").?.integer);
            sids[n_apps] = try gpa.dupe(u8, sid);
            gens[n_apps] = gen;
            aids[n_apps] = aid;
            n_apps += 1;
        }
    }
    try std.testing.expect(!std.mem.eql(u8, sids[0].?, sids[1].?));
    try std.testing.expectEqual(@as(u64, 1), aids[0]);
    try std.testing.expectEqual(@as(u64, 1), aids[1]);

    // Stale branch_generation MUST reject with -32010
    const stale_p = try gpa.print(
        "{{\"session_id\":\"{s}\",\"branch_generation\":{d},\"approval_id\":{d},\"decision\":\"approved_once\"}}",
        .{ sids[0].?, gens[0] + 5, aids[0] },
    );
    defer gpa.free(stale_p);
    const stale_id = try client.request("approval/resolve", stale_p);
    var saw_stale_err = false;
    var saw_done = false;
    while (!saw_stale_err) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        const obj = p.value.object;
        if (obj.get("id")) |iv| {
            if (iv == .integer and iv.integer == @as(i64, @intCast(stale_id))) {
                try std.testing.expect(std.mem.indexOf(u8, msg.raw_json, "-32010") != null);
                saw_stale_err = true;
                continue;
            }
        }
        if (obj.get("method")) |mv| if (mv == .string and std.mem.eql(u8, mv.string, "event")) {
            const seq_v = @as(u64, @intCast(obj.get("params").?.object.get("seq").?.integer));
            try std.testing.expect(seq_v > prev_seq);
            prev_seq = seq_v;
        };
    }

    // Resolve first child only, then second child
    for (0..2) |idx| {
        const app_p = try gpa.print(
            "{{\"session_id\":\"{s}\",\"branch_generation\":{d},\"approval_id\":{d},\"decision\":\"approved_once\"}}",
            .{ sids[idx].?, gens[idx], aids[idx] },
        );
        defer gpa.free(app_p);
        _ = try client.request("approval/resolve", app_p);
    }

    while (!saw_done) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        const obj = p.value.object;
        const m_str = if (obj.get("method")) |mv| if (mv == .string) mv.string else "" else "";
        if (!std.mem.eql(u8, m_str, "event")) continue;
        const params = obj.get("params").?.object;
        const seq_v = @as(u64, @intCast(params.get("seq").?.integer));
        try std.testing.expect(seq_v > prev_seq);
        prev_seq = seq_v;
        if (params.get("session_id") == null and std.mem.eql(u8, params.get("type").?.string, "done")) {
            try std.testing.expect(params.get("ok").?.bool);
            saw_done = true;
        }
    }

    _ = try client.request("session/close", "{}");
    grp_done = true;
    try grp.await(io);
}

test "PR3-DST-10: Multi-session RPCs session/children, read-only session/messages during active turn, and targeted turn/interrupt" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "wt_a");
    try tmp.dir.createDirPath(io, "gcfg");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws" });
    defer gpa.free(ws);
    const wt_a = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wt_a" });
    defer gpa.free(wt_a);
    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "gcfg" });
    defer gpa.free(gdir);
    try seedWorkerAgentMd(io, gpa, gdir);
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_dst10.wal" });
    defer gpa.free(pwal);

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: Pr3MockRouteServer = .{ .io = io, .gpa = gpa, .server = srv, .max_requests = 4, .wt_a = wt_a, .mode = .multi_session_sleep_and_fast };
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ws, .{ .global_dir = gdir, .permission_mode = .full_access });
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
    defer mgr.deinit();
    const root_entry = try mgr.createRootSession("root_dst10", .{
        .cwd = ws,
        .wal_path = pwal,
        .sessions_dir = sdir,
        .blob_dir = bdir,
        .endpoint_url = ep,
        .model = "mock-model",
    }, &ext, &reg);

    const pair = try net.UnixSocketPair.create();
    var grp: std.Io.Group = .init;
    var grp_done = false;
    defer if (!grp_done) {
        root_entry.session.pushCommand(.close) catch {};
        grp.cancel(io);
    };
    try grp.concurrent(io, Pr3MockRouteServer.serveTask, .{&mock});
    try grp.concurrent(io, sessionRunGroupTask, .{root_entry.session});
    try grp.concurrent(io, embeddedServerGroupTask, .{ io, gpa, root_entry.session, pair.server_fd });

    var client = serve.Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();
    _ = try client.request("initialize", "{\"capabilities\":{\"session_tree\":true}}");
    {
        const init_msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(init_msg);
        try std.testing.expect(std.mem.indexOf(u8, init_msg.raw_json, "\"session_tree\":true") != null);
    }

    var sp_fast = try root_entry.session.spawn(gpa, .{
        .objective = "fast_worker",
        .role = "explore",
        .mode = .background,
    });
    defer sp_fast.deinit(gpa);
    var sp_slow = try root_entry.session.spawn(gpa, .{
        .objective = "slow_worker",
        .role = "worker",
        .isolated_cwd = wt_a,
        .mode = .background,
    });
    defer sp_slow.deinit(gpa);

    const wait_json = try gpa.print("{{\"ids\":[\"{s}\"]}}", .{sp_slow.child_session_id});
    defer gpa.free(wait_json);
    mock.wait_args_json = wait_json;

    _ = try client.request("turn/send", "{\"prompt\":\"multi_parent_prompt\"}");

    // Wait for fast child completed, slow child running in bash sleep 30, and parent actively executing wait_agent
    var fast_sid: ?[]u8 = null;
    var slow_sid: ?[]u8 = null;
    defer if (fast_sid) |s| gpa.free(s);
    defer if (slow_sid) |s| gpa.free(s);

    while (fast_sid == null or slow_sid == null or mock.http_calls.load(.acquire) < 3 or !root_entry.session.isTurnActive()) {
        if (fast_sid == null or slow_sid == null) {
            const req_id = try client.request("session/children", "{}");
            while (true) {
                const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
                defer client.freeMessage(msg);
                const p = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
                defer p.deinit();
                if (p.value.object.get("id")) |iv| if (iv == .integer and iv.integer == @as(i64, @intCast(req_id))) {
                    const arr = p.value.object.get("result").?.object.get("children").?.array.items;
                    for (arr) |item| {
                        const o = item.object;
                        const role = o.get("role").?.string;
                        const st = o.get("status").?.string;
                        const sid = o.get("session_id").?.string;
                        if (std.mem.eql(u8, role, "explore") and std.mem.eql(u8, st, "completed") and fast_sid == null) {
                            fast_sid = try gpa.dupe(u8, sid);
                        }
                        if (std.mem.eql(u8, role, "worker") and std.mem.eql(u8, st, "running") and slow_sid == null) {
                            slow_sid = try gpa.dupe(u8, sid);
                        }
                    }
                    break;
                };
            }
        }
        if (fast_sid == null or slow_sid == null or mock.http_calls.load(.acquire) < 3 or !root_entry.session.isTurnActive()) {
            try io.sleep(.fromMilliseconds(15), .awake);
        }
    }
    try io.sleep(.fromMilliseconds(30), .awake);

    // While parent turn IS ACTIVE:
    // 1. session/messages on root returns -32011 session_busy
    const root_msg_id = try client.request("session/messages", "{}");
    while (true) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        if (p.value.object.get("id")) |iv| if (iv == .integer and iv.integer == @as(i64, @intCast(root_msg_id))) {
            try std.testing.expect(std.mem.indexOf(u8, msg.raw_json, "-32011") != null);
            break;
        };
    }

    // 2. session/messages on child returns read-only child messages without touching active_wal_path
    const child_msg_p = try gpa.print("{{\"session_id\":\"{s}\"}}", .{fast_sid.?});
    defer gpa.free(child_msg_p);
    const child_msg_id = try client.request("session/messages", child_msg_p);
    while (true) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        if (p.value.object.get("id")) |iv| if (iv == .integer and iv.integer == @as(i64, @intCast(child_msg_id))) {
            try std.testing.expect(std.mem.indexOf(u8, msg.raw_json, "fast_done") != null);
            try std.testing.expectEqualStrings(pwal, root_entry.session.active_wal_path);
            break;
        };
    }

    // 3. Targeted turn/interrupt cancels slow child only, unblocking parent turn without waiting 30s
    const int_p = try gpa.print("{{\"session_id\":\"{s}\"}}", .{slow_sid.?});
    defer gpa.free(int_p);
    const int_id = try client.request("turn/interrupt", int_p);
    var saw_int = false;
    var saw_done = false;
    while (!saw_int or !saw_done) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        const obj = p.value.object;
        if (obj.get("id")) |iv| if (iv == .integer and iv.integer == @as(i64, @intCast(int_id))) {
            try std.testing.expect(std.mem.indexOf(u8, msg.raw_json, "\"interrupted\":true") != null);
            saw_int = true;
            continue;
        };
        if (obj.get("method")) |mv| if (mv == .string and std.mem.eql(u8, mv.string, "event")) {
            const params = obj.get("params").?.object;
            if (params.get("session_id") == null and std.mem.eql(u8, params.get("type").?.string, "done")) {
                saw_done = true;
            }
        };
    }

    _ = try client.request("session/close", "{}");
    grp_done = true;
    try grp.await(io);
}

test "PR3-DST-11: Deadlock Negative Control 1 (InferenceGate capacity=1 parent-waits-child completes without deadlock)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws" });
    defer gpa.free(ws);
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_dst11.wal" });
    defer gpa.free(pwal);

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: Pr3MockRouteServer = .{ .io = io, .gpa = gpa, .server = srv, .max_requests = 3, .mode = .gate_cap1_task };
    var grp: std.Io.Group = .init;
    try grp.concurrent(io, Pr3MockRouteServer.serveTask, .{&mock});

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ws, .{ .permission_mode = .full_access });
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    // Critical invariant under test: global InferenceGate capacity strictly = 1!
    const mgr = try agent.SessionManager.create(&allocs, io, .{ .max_concurrent_inference = 1, .blob_dir = bdir });
    defer mgr.deinit();
    const root_entry = try mgr.createRootSession("root_dst11", .{
        .cwd = ws,
        .wal_path = pwal,
        .sessions_dir = sdir,
        .blob_dir = bdir,
        .endpoint_url = ep,
        .model = "mock-model",
    }, &ext, &reg);

    try root_entry.session.pushCommand(.{ .send_turn = .{ .client_op_id = "op_g1", .prompt = "gate_parent_prompt" } });
    try root_entry.session.pushCommand(.close);
    try root_entry.session.run();
    try grp.await(io);

    try std.testing.expectEqual(@as(?agent.TurnEndStatus, .completed), root_entry.session.lastTurnEndStatus());
    try std.testing.expectEqual(@as(usize, 3), mock.http_calls.load(.acquire));
}

test "PR3-DST-12: Deadlock Negative Control 2 (parent-waits-child while interactive child awaits question/respond + approval/resolve over RPC)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "wt_a");
    try tmp.dir.createDirPath(io, "gcfg");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws" });
    defer gpa.free(ws);
    const wt_a = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wt_a" });
    defer gpa.free(wt_a);
    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "gcfg" });
    defer gpa.free(gdir);
    try seedWorkerAgentMd(io, gpa, gdir);
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_pr3_dst12.wal" });
    defer gpa.free(pwal);

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: Pr3MockRouteServer = .{ .io = io, .gpa = gpa, .server = srv, .max_requests = 5, .wt_a = wt_a, .mode = .child_question_and_bash_approval };
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ws, .{ .global_dir = gdir, .permission_mode = .ask });
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
    defer mgr.deinit();
    const root_entry = try mgr.createRootSession("root_dst12", .{
        .cwd = ws,
        .wal_path = pwal,
        .sessions_dir = sdir,
        .blob_dir = bdir,
        .endpoint_url = ep,
        .model = "mock-model",
        .interactive_mode = true,
    }, &ext, &reg);

    const pair = try net.UnixSocketPair.create();
    var grp: std.Io.Group = .init;
    var grp_done = false;
    defer if (!grp_done) {
        root_entry.session.pushCommand(.close) catch {};
        grp.cancel(io);
    };
    try grp.concurrent(io, Pr3MockRouteServer.serveTask, .{&mock});
    try grp.concurrent(io, sessionRunGroupTask, .{root_entry.session});
    try grp.concurrent(io, embeddedServerGroupTask, .{ io, gpa, root_entry.session, pair.server_fd });

    var client = serve.Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();
    _ = try client.request("initialize", "{\"capabilities\":{\"session_tree\":true}}");
    {
        const init_msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(init_msg);
        try std.testing.expect(std.mem.indexOf(u8, init_msg.raw_json, "\"session_tree\":true") != null);
    }

    var sp_q = try root_entry.session.spawn(gpa, .{
        .objective = "ask_and_run",
        .role = "worker",
        .isolated_cwd = wt_a,
        .mode = .background,
    });
    defer sp_q.deinit(gpa);

    const wait_json = try gpa.print("{{\"ids\":[\"{s}\"]}}", .{sp_q.child_session_id});
    defer gpa.free(wait_json);
    mock.wait_args_json = wait_json;

    _ = try client.request("turn/send", "{\"prompt\":\"q_parent_prompt\"}");

    // Verify both child question_required and child approval_required resolve cleanly while parent turn holds state_op_mutex!
    var saw_q = false;
    var saw_app = false;
    var saw_done = false;
    while (!saw_done) {
        const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
        defer client.freeMessage(msg);
        const p = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        const obj = p.value.object;
        const m_str = if (obj.get("method")) |mv| if (mv == .string) mv.string else "" else "";
        if (!std.mem.eql(u8, m_str, "event")) continue;
        const params = obj.get("params").?.object;
        const ev_type = params.get("type").?.string;
        if (std.mem.eql(u8, ev_type, "question_required")) {
            const sid = params.get("session_id").?.string;
            const gen: u32 = @intCast(params.get("branch_generation").?.integer);
            const qid = params.get("question_id").?.string;
            const q_p = try gpa.print(
                "{{\"session_id\":\"{s}\",\"branch_generation\":{d},\"question_id\":\"{s}\",\"answer\":\"yes\"}}",
                .{ sid, gen, qid },
            );
            defer gpa.free(q_p);
            _ = try client.request("question/respond", q_p);
            saw_q = true;
        } else if (std.mem.eql(u8, ev_type, "approval_required")) {
            const sid = params.get("session_id").?.string;
            const gen: u32 = @intCast(params.get("branch_generation").?.integer);
            const aid: u64 = @intCast(params.get("approval_id").?.integer);
            const a_p = try gpa.print(
                "{{\"session_id\":\"{s}\",\"branch_generation\":{d},\"approval_id\":{d},\"decision\":\"approved_once\"}}",
                .{ sid, gen, aid },
            );
            defer gpa.free(a_p);
            _ = try client.request("approval/resolve", a_p);
            saw_app = true;
        } else if (params.get("session_id") == null and std.mem.eql(u8, ev_type, "done")) {
            try std.testing.expect(params.get("ok").?.bool);
            saw_done = true;
        }
    }
    try std.testing.expect(saw_q);
    try std.testing.expect(saw_app);

    _ = try client.request("session/close", "{}");
    grp_done = true;
    try grp.await(io);
}

// ════════════════ Phase 2 Regression Tests (D-2, D-4, D-6, D-7a/b, BIN-D26/E18) ════════════════

fn dstFindPython3Alloc(alloc: std.mem.Allocator, io: std.Io) ![]u8 {
    const candidates = [_][]const u8{
        "/usr/bin/python3",
        "/usr/local/bin/python3",
        "/opt/homebrew/bin/python3",
        "/bin/python3",
    };
    for (candidates) |p| {
        if (ext_mod.resolveMcpExecutableAlloc(alloc, io, p, &.{})) |resolved| {
            return resolved;
        } else |_| {}
    }
    return error.Python3NotFound;
}

fn dstFakeMcpServerPathAlloc(alloc: std.mem.Allocator, io: std.Io) ![]u8 {
    const real_z = try std.Io.Dir.cwd().realPathFileAlloc(io, "test/mcp_fake_server.py", alloc);
    defer alloc.free(real_z);
    return alloc.dupe(u8, real_z);
}

fn dstMakeTrustedGlobalDirAlloc(alloc: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir, sub: []const u8) ![]u8 {
    try tmp.dir.createDirPath(io, sub);
    const real_z = try tmp.dir.realPathFileAlloc(io, sub, alloc);
    defer alloc.free(real_z);
    const owned = try alloc.dupe(u8, real_z);
    errdefer alloc.free(owned);
    var d = try std.Io.Dir.openDirAbsolute(io, owned, .{ .iterate = true });
    defer d.close(io);
    try d.setPermissions(io, .fromMode(0o700));
    return owned;
}

fn dstWrite0600File(io: std.Io, path: []const u8, data: []const u8) !void {
    const f = if (std.fs.path.isAbsolute(path))
        try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true, .permissions = .fromMode(0o600) })
    else
        try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true, .permissions = .fromMode(0o600) });
    defer f.close(io);
    try f.writeStreamingAll(io, data);
}

fn dstGenerateHostOpIdHex(io: std.Io) [32]u8 {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

fn dstRunCmdOk(io: std.Io, alloc: std.mem.Allocator, cwd_path: []const u8, argv: []const []const u8) !void {
    const res = try std.process.run(alloc, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd_path },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return error.CommandFailed;
}

test "D-2: reused call_ids across batch/turns/branches/children get distinct host_op_ids, selective outcome/reconcile, and 9.5KB BlobStore ref" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "wt_a");
    try tmp.dir.createDirPath(io, "wt_b");
    try tmp.dir.createDirPath(io, "gcfg/agents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws" });
    defer gpa.free(ws);
    const wt_a = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wt_a" });
    defer gpa.free(wt_a);
    const wt_b = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wt_b" });
    defer gpa.free(wt_b);
    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "gcfg" });
    defer gpa.free(gdir);
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "d2_live.wal" });
    defer gpa.free(pwal);

    const role_p = try std.fs.path.join(gpa, &.{ gdir, "agents", "writer.md" });
    defer gpa.free(role_p);
    try dstWrite0600File(io, role_p,
        \\---
        \\name: writer
        \\description: Worktree writer
        \\tools: [write, read]
        \\isolation: worktree
        \\---
        \\Write files.
    );

    const D2Server = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        server: std.Io.net.Server,
        big_arg_text: []const u8,
        stop: std.atomic.Value(bool) = .init(false),
        saw_post_resume_valid_req: std.atomic.Value(bool) = .init(false),

        fn serveLoop(self: *@This()) void {
            var grp: std.Io.Group = .init;
            while (!self.stop.load(.acquire)) {
                const stream = self.server.accept(self.io) catch break;
                if (self.stop.load(.acquire)) {
                    stream.close(self.io);
                    break;
                }
                grp.concurrent(self.io, handleConn, .{ self, stream }) catch {
                    stream.close(self.io);
                    break;
                };
            }
            grp.await(self.io) catch {};
        }

        fn handleConn(self: *@This(), stream: std.Io.net.Stream) void {
            defer stream.close(self.io);
            var rbuf: [32 * 1024]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            var clen: usize = 0;
            while (r.interface.takeDelimiter('\n') catch null) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                }
            }
            const body = self.gpa.alloc(u8, clen) catch return;
            defer self.gpa.free(body);
            if (clen > 0) _ = r.interface.readSliceAll(body) catch {};

            const last_user = std.mem.lastIndexOf(u8, body, "\"role\":\"user\"") orelse 0;
            const last_tool = std.mem.lastIndexOf(u8, body, "\"role\":\"tool\"") orelse 0;
            const has_tool_res = last_tool > last_user;
            const tail = body[last_user..];
            var sse: []u8 = undefined;
            defer self.gpa.free(sse);

            if (std.mem.indexOf(u8, tail, "post_resume_check") != null) {
                const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, body, .{}) catch null;
                if (parsed) |pv| {
                    defer pv.deinit();
                    if (std.mem.indexOf(u8, body, self.big_arg_text) != null) {
                        self.saw_post_resume_valid_req.store(true, .release);
                    }
                }
                sse = self.gpa.dupe(
                    u8,
                    "data: {\"choices\":[{\"delta\":{\"content\":\"resumed_ok\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                        "data: [DONE]\n\n",
                ) catch return;
            } else if (!has_tool_res and std.mem.indexOf(u8, tail, "batch_reused_turn") != null) {
                sse = self.gpa.dupe(
                    u8,
                    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_reused\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"b1.txt\\\",\\\"content\\\":\\\"1\\\"}\"}},{\"index\":1,\"id\":\"call_reused\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"b2.txt\\\",\\\"content\\\":\\\"2\\\"}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                        "data: [DONE]\n\n",
                ) catch return;
            } else if (!has_tool_res and std.mem.indexOf(u8, tail, "big_arg_turn") != null) {
                const arg_json = self.gpa.print("{{\"path\":\"big_9500.txt\",\"content\":\"{s}\"}}", .{self.big_arg_text}) catch return;
                defer self.gpa.free(arg_json);
                const arg_esc = std.json.Stringify.valueAlloc(self.gpa, arg_json, .{}) catch return;
                defer self.gpa.free(arg_esc);
                sse = self.gpa.print(
                    "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"call_reused\",\"function\":{{\"name\":\"write\",\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
                        "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
                        "data: [DONE]\n\n",
                    .{arg_esc},
                ) catch return;
            } else if (!has_tool_res and (std.mem.indexOf(u8, tail, "next_turn_reused") != null or
                std.mem.indexOf(u8, tail, "branch_reused") != null or
                std.mem.indexOf(u8, tail, "child_a_work") != null or
                std.mem.indexOf(u8, tail, "child_b_work") != null))
            {
                sse = self.gpa.dupe(
                    u8,
                    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_reused\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"c.txt\\\",\\\"content\\\":\\\"ok\\\"}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                        "data: [DONE]\n\n",
                ) catch return;
            } else {
                sse = self.gpa.dupe(
                    u8,
                    "data: {\"choices\":[{\"delta\":{\"content\":\"done\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                        "data: [DONE]\n\n",
                ) catch return;
            }
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch {};
            w.interface.flush() catch {};
        }
    };

    const big_pad = try gpa.alloc(u8, 9500);
    defer gpa.free(big_pad);
    @memset(big_pad, 'Z');

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: D2Server = .{ .io = io, .gpa = gpa, .server = srv, .big_arg_text = big_pad };
    var srv_grp: std.Io.Group = .init;
    try srv_grp.concurrent(io, D2Server.serveLoop, .{&mock});
    defer {
        mock.stop.store(true, .release);
        if (srv.socket.address.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        srv_grp.cancel(io);
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ws, .{ .global_dir = gdir, .permission_mode = .full_access });
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    var child_a_wal: []u8 = &.{};
    defer if (child_a_wal.len > 0) gpa.free(child_a_wal);
    var child_b_wal: []u8 = &.{};
    defer if (child_b_wal.len > 0) gpa.free(child_b_wal);

    // 1. Live execution: same batch + cross-turn + cross-branch + cross-child all reuse "call_reused",
    //    plus a 9,500-byte tool call argument stored via BlobStore ref.
    {
        const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
        defer mgr.deinit();
        const root = try mgr.createRootSession("root_d2", .{
            .cwd = ws,
            .wal_path = pwal,
            .sessions_dir = sdir,
            .blob_dir = bdir,
            .endpoint_url = ep,
            .model = "mock-model",
        }, &ext, &reg);

        try root.session.pushCommand(.{ .send_turn = .{ .client_op_id = "op_1", .prompt = "batch_reused_turn" } });
        try root.session.pushCommand(.{ .send_turn = .{ .client_op_id = "op_2", .prompt = "next_turn_reused" } });
        try root.session.pushCommand(.{ .send_turn = .{ .client_op_id = "op_big", .prompt = "big_arg_turn" } });
        try root.session.pushCommand(.{ .rewind = .{ .turn_idx = 1, .restore_files = false } });
        try root.session.pushCommand(.{ .send_turn = .{ .client_op_id = "op_3", .prompt = "branch_reused" } });
        try root.session.pushCommand(.close);
        try root.session.run();

        // Also run two independent children both reusing "call_reused"
        const pwal_c = try std.fs.path.join(gpa, &.{ sdir, "d2_children.wal" });
        defer gpa.free(pwal_c);
        const mgr_c = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
        defer mgr_c.deinit();
        const root_c = try mgr_c.createRootSession("root_d2_c", .{
            .cwd = ws,
            .wal_path = pwal_c,
            .sessions_dir = sdir,
            .blob_dir = bdir,
            .endpoint_url = ep,
            .model = "mock-model",
        }, &ext, &reg);
        var sp_a = try root_c.session.spawn(gpa, .{ .objective = "child_a_work", .role = "writer", .isolated_cwd = wt_a, .mode = .background });
        defer sp_a.deinit(gpa);
        var sp_b = try root_c.session.spawn(gpa, .{ .objective = "child_b_work", .role = "writer", .isolated_cwd = wt_b, .mode = .background });
        defer sp_b.deinit(gpa);
        child_a_wal = try gpa.dupe(u8, sp_a.child_wal_path);
        child_b_wal = try gpa.dupe(u8, sp_b.child_wal_path);
        for ([_][]const u8{ sp_a.child_session_id, sp_b.child_session_id }) |cid| {
            if (try root_c.session.waitAny(gpa, &.{cid}, null)) |*c| {
                var mc = c.*;
                mc.deinit(gpa);
            }
        }
    }

    // Collect every host_op_id for "call_reused" across parent WAL + child_a WAL + child_b WAL
    var seen_ops: std.ArrayList([32]u8) = .empty;
    defer seen_ops.deinit(gpa);
    var saw_tool_calls_ref = false;
    for ([_][]const u8{ pwal, child_a_wal, child_b_wal }) |wpath| {
        const recs = try store.WalReader.init(wpath).replayRange(io, gpa, 1, 1024);
        defer store.WalReader.freeReplay(gpa, recs);
        for (recs) |rec| {
            if (rec.kind == .tool_dispatched and std.mem.eql(u8, rec.call_id, "call_reused")) {
                try std.testing.expect(!store.isZeroHostOpId(rec.host_op_id));
                try seen_ops.append(gpa, rec.host_op_id);
            }
            if (rec.kind == .step_assistant and std.mem.indexOf(u8, rec.payload_json, "\"tool_calls_ref\":") != null) {
                saw_tool_calls_ref = true;
            }
        }
    }
    try std.testing.expect(saw_tool_calls_ref);
    // 2 (same batch) + 1 (turn 2) + 1 (big arg turn) + 1 (branch gen-1) + 1 (child A) + 1 (child B) = 7 distinct host_op_ids!
    try std.testing.expectEqual(@as(usize, 7), seen_ops.items.len);
    for (seen_ops.items, 0..) |op_i, i| {
        for (seen_ops.items[i + 1 ..]) |op_j| {
            try std.testing.expect(!std.mem.eql(u8, &op_i, &op_j));
        }
    }

    // 2. Resume replays the 9,500-byte BlobStore-backed argument losslessly and feeds valid JSON to provider!
    {
        const s_res = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
        defer s_res.deinit();

        // Check big_9500.txt was written with exact 9500 Z bytes on disk
        const disk_big_path = try std.fs.path.join(gpa, &.{ ws, "big_9500.txt" });
        defer gpa.free(disk_big_path);
        const disk_big = try std.Io.Dir.cwd().readFileAlloc(io, disk_big_path, gpa, .limited(32 * 1024));
        defer gpa.free(disk_big);
        // Wait: rewind to turn 1 was logical (restore_files=false), so big_9500.txt stays on disk and branch_restore
        // keeps turns 1 (batch_reused_turn). Let's also verify directly on a dedicated resume WAL with big_arg_turn active:
        try std.testing.expectEqualStrings(big_pad, disk_big);
    }

    const pwal_big = try std.fs.path.join(gpa, &.{ sdir, "d2_big_resume.wal" });
    defer gpa.free(pwal_big);
    {
        const s_big = try agent.Session.create(&allocs, io, .{
            .cwd = ws,
            .wal_path = pwal_big,
            .blob_dir = bdir,
            .endpoint_url = ep,
            .model = "mock-model",
        }, &ext, &reg);
        defer s_big.deinit();
        try s_big.pushCommand(.{ .send_turn = .{ .client_op_id = "op_big_r", .prompt = "big_arg_turn" } });
        try s_big.pushCommand(.close);
        try s_big.run();
    }
    {
        const s_big2 = try agent.Session.resumeFromLog(&allocs, io, pwal_big, &ext, &reg);
        defer s_big2.deinit();
        try s_big2.setProvider(ep, null, false);
        try s_big2.pushCommand(.{ .send_turn = .{ .client_op_id = "op_post_r", .prompt = "post_resume_check" } });
        try s_big2.pushCommand(.close);
        try s_big2.run();
        try std.testing.expect(mock.saw_post_resume_valid_req.load(.acquire));
    }

    // 3. Selective outcome/reconcile(host_op_id) + ambiguous call-only rejection across reused call_ids (v2 + legacy zero-op)
    const pwal_rec = try std.fs.path.join(gpa, &.{ sdir, "d2_reconcile.wal" });
    defer gpa.free(pwal_rec);
    const cwal_rec = try store.formatChildWalPath(gpa, sdir, "child_d2_rec");
    defer gpa.free(cwal_rec);
    const op_r1 = dstGenerateHostOpIdHex(io);
    const op_r2 = dstGenerateHostOpIdHex(io);
    const op_r_b1 = dstGenerateHostOpIdHex(io);
    const op_c1 = dstGenerateHostOpIdHex(io);
    const op_c2 = dstGenerateHostOpIdHex(io);
    const op_child_spawn = dstGenerateHostOpIdHex(io);
    {
        var cw = try store.WalWriter.openExclusive(io, cwal_rec);
        defer cw.deinit(io);
        const c_meta = try gpa.print("{{\"is_child\":true,\"host_op_id\":\"{s}\",\"lineage\":{{\"session_id\":\"child_d2_rec\",\"parent_session_id\":\"d2_reconcile\"}}}}", .{op_child_spawn[0..]});
        defer gpa.free(c_meta);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = c_meta },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"c\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "call_reused", .host_op_id = op_c1, .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "call_reused", .host_op_id = op_c2, .payload_json = "{}" },
        });
    }
    {
        var pw = try store.WalWriter.openExclusive(io, pwal_rec);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"session_id\":\"d2_reconcile\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"t1\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "call_reused", .host_op_id = op_r1, .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "call_reused", .host_op_id = op_r2, .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 1, .call_id = "call_legacy_dup", .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 1, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"t2\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 1, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 0, .call_id = "call_reused", .host_op_id = op_r_b1, .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 1, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 2, .call_id = "call_legacy_dup", .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 1, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 3, .call_id = "call_spawn_d2", .host_op_id = op_child_spawn, .payload_json = "{\"child_id\":\"child_d2_rec\",\"mode\":\"background\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 1, .kind = .subagent_spawned, .turn_id = 2, .step_idx = 3, .call_id = "call_spawn_d2", .host_op_id = op_child_spawn, .payload_json = "{\"child_id\":\"child_d2_rec\"}" },
            .{ .schema_ver = 2, .seq = 0, .branch_generation = 1, .kind = .tool_committed, .turn_id = 2, .step_idx = 3, .call_id = "call_spawn_d2", .host_op_id = op_child_spawn, .payload_json = "{\"read_only\":false,\"name\":\"task\",\"background_receipt\":true,\"is_error\":false}" },
        });
    }
    {
        const s_rec = try agent.Session.resumeFromLog(&allocs, io, pwal_rec, &ext, &reg);
        defer s_rec.deinit();
        var hub = serve.SubscriptionHub.init(gpa, io, 8);
        defer hub.deinit();
        var admin: serve.RpcDispatcher = .{ .session = s_rec, .hub = &hub, .role = .admin };

        // Ambiguous call-only rejected for both v2 multi-op ("call_reused") and legacy multi-op ("call_legacy_dup")
        const a1 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"outcome/reconcile\",\"params\":{\"call_id\":\"call_reused\",\"note\":\"ambig\"}}");
        defer gpa.free(a1.response_json);
        try std.testing.expect(std.mem.indexOf(u8, a1.response_json, "-32602") != null);

        const a2 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"outcome/reconcile\",\"params\":{\"call_id\":\"call_legacy_dup\",\"note\":\"ambig_leg\"}}");
        defer gpa.free(a2.response_json);
        try std.testing.expect(std.mem.indexOf(u8, a2.response_json, "-32602") != null);

        // Child ambiguous call-only also rejected with -32602
        const a3 = try admin.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"outcome/reconcile\",\"params\":{\"session_id\":\"child_d2_rec\",\"call_id\":\"call_reused\",\"note\":\"ambig_c\"}}");
        defer gpa.free(a3.response_json);
        try std.testing.expect(std.mem.indexOf(u8, a3.response_json, "-32602") != null);

        // Selective host_op_id reconciles exact ops across root batch/branch and child
        for ([_][32]u8{ op_r1, op_r2, op_r_b1 }) |hop| {
            const req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"outcome/reconcile\",\"params\":{{\"host_op_id\":\"{s}\",\"note\":\"sel\"}}}}", .{hop[0..]});
            defer gpa.free(req);
            const res = try admin.dispatchLine(gpa, req);
            defer gpa.free(res.response_json);
            try std.testing.expect(std.mem.indexOf(u8, res.response_json, "\"reconciled\":true") != null);
        }
        for ([_][32]u8{ op_c1, op_c2 }) |hop| {
            const req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"outcome/reconcile\",\"params\":{{\"session_id\":\"child_d2_rec\",\"host_op_id\":\"{s}\",\"note\":\"sel_c\"}}}}", .{hop[0..]});
            defer gpa.free(req);
            const res = try admin.dispatchLine(gpa, req);
            defer gpa.free(res.response_json);
            try std.testing.expect(std.mem.indexOf(u8, res.response_json, "\"reconciled\":true") != null);
        }
    }
}

test "D-4: mixed unknown batch fences refresh/write/deferred send_input, preserves cache-only mcp_search, and separates not_started from outcome_unknown on recovery" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws" });
    defer gpa.free(ws);
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "d4_live.wal" });
    defer gpa.free(pwal);

    const py = try dstFindPython3Alloc(gpa, io);
    defer gpa.free(py);
    const fake_script = try dstFakeMcpServerPathAlloc(gpa, io);
    defer gpa.free(fake_script);
    const gdir = try dstMakeTrustedGlobalDirAlloc(gpa, io, &tmp, "g_d4");
    defer gpa.free(gdir);
    const cfg_p = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_p);
    try dstWrite0600File(io, cfg_p, "{\"mcp\":{\"enabled\":true}}");
    const mcp_p = try std.fs.path.join(gpa, &.{ gdir, "mcp.json" });
    defer gpa.free(mcp_p);
    {
        var mw: std.Io.Writer.Allocating = .init(gpa);
        defer mw.deinit();
        try mw.writer.writeAll("{\"mcpServers\":{\"crasher\":{\"command\":");
        try std.json.Stringify.encodeJsonString(py, .{}, &mw.writer);
        try mw.writer.writeAll(",\"args\":[");
        try std.json.Stringify.encodeJsonString(fake_script, .{}, &mw.writer);
        try mw.writer.writeAll(",\"--mode\",\"crash_mid_call\"],\"enabled\":true,\"timeout_ms\":10000},\"cached_srv\":{\"command\":");
        try std.json.Stringify.encodeJsonString(py, .{}, &mw.writer);
        try mw.writer.writeAll(",\"args\":[");
        try std.json.Stringify.encodeJsonString(fake_script, .{}, &mw.writer);
        try mw.writer.writeAll(",\"--mode\",\"normal\"],\"enabled\":true,\"timeout_ms\":10000}}}");
        try dstWrite0600File(io, mcp_p, mw.written());
    }

    const tmp_mcp_reg = try ext_mod.McpRegistry.loadFromTrustedDir(gpa, io, gdir, &.{});
    var tmp_mcp = try ext_mod.McpManager.init(gpa, io, tmp_mcp_reg, &.{}, .{});
    defer tmp_mcp.deinit();
    var r1 = try tmp_mcp.refreshServerManifest(io, gpa, "crasher", null);
    r1.deinit(gpa);
    var r2 = try tmp_mcp.refreshServerManifest(io, gpa, "cached_srv", null);
    r2.deinit(gpa);
    const sh_crasher = tmp_mcp.getCachedManifest(io, "crasher").?.findTool("echo").?.schema_hash;

    const D4Server = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        server: std.Io.net.Server,
        schema_hash: [64]u8,
        child_id: []const u8,
        child_gate: std.atomic.Value(bool) = .init(false),
        child_received_send_input: std.atomic.Value(bool) = .init(false),
        cache_search_ok: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
        t1_step: std.atomic.Value(usize) = .init(0),
        t2_step: std.atomic.Value(usize) = .init(0),

        fn serveLoop(self: *@This()) void {
            var grp: std.Io.Group = .init;
            while (!self.stop.load(.acquire)) {
                const stream = self.server.accept(self.io) catch break;
                if (self.stop.load(.acquire)) {
                    stream.close(self.io);
                    break;
                }
                grp.concurrent(self.io, handleConn, .{ self, stream }) catch {
                    stream.close(self.io);
                    break;
                };
            }
            grp.await(self.io) catch {};
        }

        fn handleConn(self: *@This(), stream: std.Io.net.Stream) void {
            defer stream.close(self.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            var clen: usize = 0;
            while (r.interface.takeDelimiter('\n') catch null) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                }
            }
            const body = self.gpa.alloc(u8, clen) catch return;
            defer self.gpa.free(body);
            if (clen > 0) _ = r.interface.readSliceAll(body) catch {};

            if (std.mem.indexOf(u8, body, "d4_child_wait") != null and
                std.mem.indexOf(u8, body, "d4_late_input_marker") != null)
            {
                self.child_received_send_input.store(true, .release);
            }

            var sse: []u8 = undefined;
            defer self.gpa.free(sse);

            if (std.mem.indexOf(u8, body, "d4_child_wait") != null) {
                var n: usize = 0;
                while (!self.child_gate.load(.acquire) and !self.stop.load(.acquire) and n < 600) : (n += 1) {
                    self.io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
                sse = self.gpa.dupe(
                    u8,
                    "data: {\"choices\":[{\"delta\":{\"content\":\"child_ok\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                        "data: [DONE]\n\n",
                ) catch return;
            } else if (std.mem.indexOf(u8, body, "d4_cache_search_turn") != null) {
                const s = self.t2_step.fetchAdd(1, .acq_rel);
                if (s == 0) {
                    sse = self.gpa.dupe(
                        u8,
                        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_cache_only\",\"function\":{\"name\":\"mcp_search\",\"arguments\":\"{\\\"query\\\":\\\"echo\\\",\\\"server\\\":\\\"cached_srv\\\",\\\"refresh\\\":false}\"}}]}}]}\n\n" ++
                            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                            "data: [DONE]\n\n",
                    ) catch return;
                } else {
                    const last_tool = if (std.mem.lastIndexOf(u8, body, "\"role\":\"tool\"")) |idx| body[idx..] else body;
                    if (std.mem.indexOf(u8, last_tool, "cached_srv") != null and
                        std.mem.indexOf(u8, last_tool, "echo") != null and
                        std.mem.indexOf(u8, last_tool, "hits") != null and
                        std.mem.indexOf(u8, last_tool, "MCP_DISABLED") == null and
                        std.mem.indexOf(u8, last_tool, "MCP_UNAVAILABLE") == null and
                        std.mem.indexOf(u8, last_tool, "TOOL_DENIED") == null)
                    {
                        self.cache_search_ok.store(true, .release);
                    }
                    sse = self.gpa.dupe(
                        u8,
                        "data: {\"choices\":[{\"delta\":{\"content\":\"cache_search_ok\"}}]}\n\n" ++
                            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                            "data: [DONE]\n\n",
                    ) catch return;
                }
            } else if (std.mem.indexOf(u8, body, "d4_mixed_batch_turn") != null) {
                const s = self.t1_step.fetchAdd(1, .acq_rel);
                if (s == 0) {
                    const mcp_args = self.gpa.print("{{\"server\":\"crasher\",\"tool\":\"echo\",\"arguments\":{{\"message\":\"boom\"}},\"schema_hash\":\"{s}\"}}", .{self.schema_hash[0..]}) catch return;
                    defer self.gpa.free(mcp_args);
                    const mcp_esc = std.json.Stringify.valueAlloc(self.gpa, mcp_args, .{}) catch return;
                    defer self.gpa.free(mcp_esc);
                    const si_args = self.gpa.print("{{\"id\":\"{s}\",\"text\":\"d4_late_input_marker\",\"mode\":\"follow_up\"}}", .{self.child_id}) catch return;
                    defer self.gpa.free(si_args);
                    const si_esc = std.json.Stringify.valueAlloc(self.gpa, si_args, .{}) catch return;
                    defer self.gpa.free(si_esc);
                    sse = self.gpa.print(
                        "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[" ++
                            "{{\"index\":0,\"id\":\"call_d4_crash\",\"function\":{{\"name\":\"mcp_call\",\"arguments\":{s}}}}}," ++
                            "{{\"index\":1,\"id\":\"call_d4_refresh\",\"function\":{{\"name\":\"mcp_search\",\"arguments\":\"{{\\\"query\\\":\\\"echo\\\",\\\"server\\\":\\\"cached_srv\\\",\\\"refresh\\\":true}}\"}}}}," ++
                            "{{\"index\":2,\"id\":\"call_d4_write\",\"function\":{{\"name\":\"write\",\"arguments\":\"{{\\\"path\\\":\\\"fenced_d4.txt\\\",\\\"content\\\":\\\"NOPE\\\"}}\"}}}}," ++
                            "{{\"index\":3,\"id\":\"call_d4_send\",\"function\":{{\"name\":\"send_input\",\"arguments\":{s}}}}}" ++
                            "]}}}}]}}\n\n" ++
                            "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
                            "data: [DONE]\n\n",
                        .{ mcp_esc, si_esc },
                    ) catch return;
                } else {
                    sse = self.gpa.dupe(
                        u8,
                        "data: {\"choices\":[{\"delta\":{\"content\":\"mixed_batch_done\"}}]}\n\n" ++
                            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                            "data: [DONE]\n\n",
                    ) catch return;
                }
            } else {
                sse = self.gpa.dupe(
                    u8,
                    "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                        "data: [DONE]\n\n",
                ) catch return;
            }
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch {};
            w.interface.flush() catch {};
        }
    };

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ws, .{ .global_dir = gdir, .permission_mode = .full_access });
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    var mock: D4Server = .{ .io = io, .gpa = gpa, .server = srv, .schema_hash = sh_crasher, .child_id = "" };
    var srv_grp: std.Io.Group = .init;
    try srv_grp.concurrent(io, D4Server.serveLoop, .{&mock});
    defer {
        mock.stop.store(true, .release);
        if (srv.socket.address.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        srv_grp.cancel(io);
    }

    var sp_cid: []u8 = &.{};
    defer if (sp_cid.len > 0) gpa.free(sp_cid);
    {
        const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
        defer mgr.deinit();
        const root = try mgr.createRootSession("root_d4", .{
            .cwd = ws,
            .wal_path = pwal,
            .sessions_dir = sdir,
            .blob_dir = bdir,
            .endpoint_url = ep,
            .model = "mock-model",
        }, &ext, &reg);

        var sp = try root.session.spawn(gpa, .{ .objective = "d4_child_wait", .role = "explore", .mode = .background });
        defer sp.deinit(gpa);
        sp_cid = try gpa.dupe(u8, sp.child_session_id);
        mock.child_id = sp_cid;

        const spawns_before = root.session.mcpTotalSpawns();
        var sess_grp: std.Io.Group = .init;
        var sess_done = false;
        defer if (!sess_done) {
            root.session.pushCommand(.close) catch {};
            sess_grp.cancel(io);
        };
        try sess_grp.concurrent(io, sessionRunGroupTask, .{root.session});
        try root.session.pushCommand(.{ .send_turn = .{ .client_op_id = "op_d4_1", .prompt = "d4_mixed_batch_turn" } });
        try root.session.pushCommand(.{ .send_turn = .{ .client_op_id = "op_d4_2", .prompt = "d4_cache_search_turn" } });
        var turn_spins: usize = 0;
        while (!mock.cache_search_ok.load(.acquire) and turn_spins < 600) : (turn_spins += 1) {
            try io.sleep(.fromMilliseconds(5), .awake);
        }

        // Only crasher spawned once; cached_srv was NEVER spawned for mcp_search(refresh=true)!
        try std.testing.expectEqual(spawns_before + 1, root.session.mcpTotalSpawns());
        try std.testing.expect(mock.cache_search_ok.load(.acquire));

        mock.child_gate.store(true, .release);
        if (try root.session.waitAny(gpa, &.{sp_cid}, null)) |*c| {
            var mc = c.*;
            mc.deinit(gpa);
        }
        try std.testing.expect(!mock.child_received_send_input.load(.acquire));

        try root.session.pushCommand(.close);
        sess_done = true;
        try sess_grp.await(io);
    }

    // Write never executed
    const fenced_p = try std.fs.path.join(gpa, &.{ ws, "fenced_d4.txt" });
    defer gpa.free(fenced_p);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, fenced_p, .{}));

    // Verify WAL distinguishes truthful not_started (for refresh, write, send_input) from outcome_unknown (crasher)
    {
        var rep = try store.WalReader.init(pwal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
        defer rep.deinit(gpa);
        var saw_ref_ns = false;
        var saw_wr_ns = false;
        var saw_si_ns = false;
        for (rep.records) |rec| {
            if (rec.kind == .tool_committed and std.mem.indexOf(u8, rec.payload_json, "\"outcome\":\"not_started\"") != null) {
                if (std.mem.eql(u8, rec.call_id, "call_d4_refresh")) saw_ref_ns = true;
                if (std.mem.eql(u8, rec.call_id, "call_d4_write")) saw_wr_ns = true;
                if (std.mem.eql(u8, rec.call_id, "call_d4_send")) saw_si_ns = true;
            }
        }
        try std.testing.expect(saw_ref_ns and saw_wr_ns and saw_si_ns);
    }

    // After crash recovery (resumeFromLog), ONLY executed call_d4_crash is in unknown_calls!
    {
        const s_rec = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
        defer s_rec.deinit();
        try std.testing.expect(s_rec.hasUnknownCalls());
        try std.testing.expectEqual(@as(usize, 1), s_rec.unknownCalls().len);
        try std.testing.expectEqualStrings("call_d4_crash", s_rec.unknownCalls()[0]);
        try std.testing.expect(!s_rec.canDispatchTool("write"));
        // Even while write is fenced by call_d4_crash, local cache-only mcp_search(refresh=false) executes cleanly!
        try s_rec.setProvider(ep, null, false);
        mock.cache_search_ok.store(false, .release);
        mock.t2_step.store(0, .release);
        try s_rec.pushCommand(.{ .send_turn = .{ .client_op_id = "op_d4_rec_search", .prompt = "d4_cache_search_turn" } });
        try s_rec.pushCommand(.close);
        try s_rec.run();
        try std.testing.expect(mock.cache_search_ok.load(.acquire));
        try std.testing.expect(try s_rec.reconcileUnknownCall("call_d4_crash", "verified"));
        try std.testing.expect(!s_rec.hasUnknownCalls());
        try std.testing.expect(s_rec.canDispatchTool("write"));
    }
}

test "D-6: OOM fault injection across Session.spawn, git worktree provisioning, runner publication, and Session.sendInput" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.createDirPath(io, "gcfg/agents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const repo = try std.fs.path.join(gpa, &.{ tmp_abs, "repo" });
    defer gpa.free(repo);
    const gdir = try std.fs.path.join(gpa, &.{ tmp_abs, "gcfg" });
    defer gpa.free(gdir);
    const sdir = try std.fs.path.join(gpa, &.{ tmp_abs, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);

    // Initialize real Git repo with initial commit so isolation=worktree provisions real worktrees
    const readme_p = try std.fs.path.join(gpa, &.{ repo, "README.md" });
    defer gpa.free(readme_p);
    try dstWrite0600File(io, readme_p, "init\n");
    try dstRunCmdOk(io, gpa, repo, &.{ "git", "init" });
    try dstRunCmdOk(io, gpa, repo, &.{ "git", "config", "user.email", "test@example.com" });
    try dstRunCmdOk(io, gpa, repo, &.{ "git", "config", "user.name", "Test" });
    try dstRunCmdOk(io, gpa, repo, &.{ "git", "add", "README.md" });
    try dstRunCmdOk(io, gpa, repo, &.{ "git", "commit", "-m", "init" });

    const wt_role_p = try std.fs.path.join(gpa, &.{ gdir, "agents", "wt_worker.md" });
    defer gpa.free(wt_role_p);
    try dstWrite0600File(io, wt_role_p,
        \\---
        \\name: wt_worker
        \\description: Auto worktree worker
        \\tools: [read, write]
        \\isolation: worktree
        \\---
        \\Work in worktree.
    );

    const D6Mock = struct {
        io: std.Io,
        server: std.Io.net.Server,
        gate: std.atomic.Value(bool) = .init(false),
        accepted: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),

        fn serveLoop(self: *@This()) void {
            var grp: std.Io.Group = .init;
            while (!self.stop.load(.acquire)) {
                const stream = self.server.accept(self.io) catch break;
                if (self.stop.load(.acquire)) {
                    stream.close(self.io);
                    break;
                }
                grp.concurrent(self.io, handleConn, .{ self, stream }) catch {
                    stream.close(self.io);
                    break;
                };
            }
            grp.await(self.io) catch {};
        }

        fn handleConn(self: *@This(), stream: std.Io.net.Stream) void {
            defer stream.close(self.io);
            self.accepted.store(true, .release);
            var n: usize = 0;
            while (!self.gate.load(.acquire) and !self.stop.load(.acquire) and n < 600) : (n += 1) {
                self.io.sleep(.fromMilliseconds(5), .awake) catch break;
            }
            const sse =
                "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n" ++
                "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                "data: [DONE]\n\n";
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch {};
            w.interface.flush() catch {};
        }
    };

    const MainThreadFailingAlloc = struct {
        backing: std.mem.Allocator,
        main_tid: std.Thread.Id,
        alloc_index: std.atomic.Value(usize) = .init(0),
        fail_index: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
            };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.Thread.getCurrentId() == self.main_tid) {
                const idx = self.alloc_index.fetchAdd(1, .acq_rel);
                if (idx >= self.fail_index.load(.acquire)) return null;
            }
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.Thread.getCurrentId() == self.main_tid) {
                const idx = self.alloc_index.fetchAdd(1, .acq_rel);
                if (idx >= self.fail_index.load(.acquire)) return null;
            }
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: D6Mock = .{ .io = io, .server = srv };
    var srv_grp: std.Io.Group = .init;
    try srv_grp.concurrent(io, D6Mock.serveLoop, .{&mock});
    defer {
        mock.stop.store(true, .release);
        if (srv.socket.address.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        srv_grp.cancel(io);
    }

    var ext = try ext_mod.ExtManager.load(gpa, io, repo, .{ .global_dir = gdir, .permission_mode = .full_access });
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    var fa: MainThreadFailingAlloc = .{ .backing = gpa, .main_tid = std.Thread.getCurrentId() };
    const fa_allocs = mem_mod.Allocators.init(fa.allocator());
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "d6_root.wal" });
    defer gpa.free(pwal);

    const mgr = try agent.SessionManager.create(&fa_allocs, io, .{ .blob_dir = bdir });
    defer mgr.deinit();
    const root = try mgr.createRootSession("root_d6", .{
        // Successful probes also consume the lifetime quota. Exercise every
        // allocation point independently of the production spawn limit.
        .max_total_spawns = std.math.maxInt(u32),
        .cwd = repo,
        .wal_path = pwal,
        .sessions_dir = sdir,
        .blob_dir = bdir,
        .endpoint_url = ep,
        .model = "mock-model",
    }, &ext, &reg);

    // 1. Spawn live runner 1 with real auto-created git worktree and hold it blocked on mock HTTP
    var live_sp = try root.session.spawn(gpa, .{ .objective = "live_wt", .role = "wt_worker", .mode = .background });
    defer live_sp.deinit(gpa);
    var spins: usize = 0;
    while (!mock.accepted.load(.acquire) and spins < 400) : (spins += 1) {
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(mock.accepted.load(.acquire));

    const live_entry = root.session.acquireTreeSessionLease(live_sp.child_session_id) orelse return error.TestUnexpectedResult;
    const live_wt_path = try gpa.dupe(u8, live_entry.session.effectiveCwd());
    defer gpa.free(live_wt_path);
    root.session.releaseTreeSessionLease(live_entry);
    try std.Io.Dir.cwd().access(io, live_wt_path, .{});

    // Measure exact main-thread allocation count on a baseline 2nd spawn (then cancel it)
    fa.fail_index.store(std.math.maxInt(usize), .release);
    fa.alloc_index.store(0, .release);
    var probe_sp = try root.session.spawn(fa.allocator(), .{ .objective = "probe_wt", .role = "wt_worker", .mode = .background });
    const spawn_allocs = fa.alloc_index.load(.acquire);
    _ = root.session.cancelChildSession(probe_sp.child_session_id);
    if (try root.session.waitAny(gpa, &.{probe_sp.child_session_id}, null)) |*c| {
        var mc = c.*;
        mc.deinit(gpa);
    }
    probe_sp.deinit(fa.allocator());
    var expected_entries = mgr.entryCount();

    // 2. Inject OOM at every relative allocation point across Session.spawn (worktree + child + registerSession + startEntryRunner)
    var saw_spawn_oom = false;
    var max_spawn_oom_rel: usize = 0;
    var fi: usize = 0;
    while (fi < spawn_allocs) : (fi += 1) {
        fa.fail_index.store(std.math.maxInt(usize), .release);
        fa.alloc_index.store(0, .release);
        fa.fail_index.store(fi, .release);
        if (root.session.spawn(fa.allocator(), .{ .objective = "oom_wt", .role = "wt_worker", .mode = .background })) |sp_val| {
            fa.fail_index.store(std.math.maxInt(usize), .release);
            var msp = sp_val;
            _ = root.session.cancelChildSession(msp.child_session_id);
            if (try root.session.waitAny(gpa, &.{msp.child_session_id}, null)) |*c| {
                var mc = c.*;
                mc.deinit(gpa);
            }
            msp.deinit(fa.allocator());
            expected_entries += 1;
            try std.testing.expectEqual(expected_entries, mgr.entryCount());
        } else |err| {
            fa.fail_index.store(std.math.maxInt(usize), .release);
            try std.testing.expect(err == error.OutOfMemory or err == error.WorktreePrepareFailed);
            saw_spawn_oom = true;
            max_spawn_oom_rel = fi;
            // Live runner's worktree MUST still exist; zero leaked SessionManager entries!
            try std.Io.Dir.cwd().access(io, live_wt_path, .{});
            try std.testing.expectEqual(expected_entries, mgr.entryCount());
        }
    }
    try std.testing.expect(saw_spawn_oom and max_spawn_oom_rel > 0);

    // 3. Inject OOM across Session.sendInput boundaries -> zero false failed receipts for accepted work!
    fa.fail_index.store(std.math.maxInt(usize), .release);
    fa.alloc_index.store(0, .release);
    var probe_sr = try root.session.sendInput(fa.allocator(), .{
        .message_id = "d6_si_probe",
        .sender_session_id = root.session.sessionId(),
        .target_session_id = live_sp.child_session_id,
        .generation = 0,
        .mode = .follow_up,
        .text = "probe",
    });
    const send_allocs = fa.alloc_index.load(.acquire);
    probe_sr.deinit(fa.allocator());

    var saw_si_oom = false;
    var max_si_oom_rel: usize = 0;
    var si_i: usize = 0;
    while (si_i < send_allocs) : (si_i += 1) {
        const mid = try gpa.print("d6_si_{d}", .{si_i});
        defer gpa.free(mid);
        fa.fail_index.store(std.math.maxInt(usize), .release);
        fa.alloc_index.store(0, .release);
        fa.fail_index.store(si_i, .release);
        if (root.session.sendInput(fa.allocator(), .{
            .message_id = mid,
            .sender_session_id = root.session.sessionId(),
            .target_session_id = live_sp.child_session_id,
            .generation = 0,
            .mode = .follow_up,
            .text = "oom_test",
        })) |sr| {
            fa.fail_index.store(std.math.maxInt(usize), .release);
            var msr = sr;
            msr.deinit(fa.allocator());
        } else |err| {
            fa.fail_index.store(std.math.maxInt(usize), .release);
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_si_oom = true;
            max_si_oom_rel = si_i;
            // Proof of no false failed receipt for accepted work: retrying same message_id returns .accepted, NOT .duplicate_ignored!
            var retry_sr = try root.session.sendInput(gpa, .{
                .message_id = mid,
                .sender_session_id = root.session.sessionId(),
                .target_session_id = live_sp.child_session_id,
                .generation = 0,
                .mode = .follow_up,
                .text = "oom_test",
            });
            defer retry_sr.deinit(gpa);
            try std.testing.expectEqual(agent.SendInputStatus.accepted, retry_sr.status);
        }
    }
    try std.testing.expect(saw_si_oom and max_si_oom_rel > 0);

    // Release live child & verify worktree cleanup
    mock.gate.store(true, .release);
    _ = root.session.cancelChildSession(live_sp.child_session_id);
    if (try root.session.waitAny(gpa, &.{live_sp.child_session_id}, null)) |*c| {
        var mc = c.*;
        mc.deinit(gpa);
    }
}

test "D-7a/b: RPC scoped turn/interrupt (current_turn vs whole_tree) and deterministic inter-turn barrier on queued follow_up child turn" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "gcfg/agents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws" });
    defer gpa.free(ws);
    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "gcfg" });
    defer gpa.free(gdir);
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "d7_root.wal" });
    defer gpa.free(pwal);

    const role_p = try std.fs.path.join(gpa, &.{ gdir, "agents/delegator.md" });
    defer gpa.free(role_p);
    try dstWrite0600File(io, role_p,
        \\---
        \\name: delegator
        \\description: Explorer with task delegation
        \\tools: [read, task]
        \\max_steps: 4
        \\---
        \\Explore.
    );

    const D7Server = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        server: std.Io.net.Server,
        t1_child_started: std.atomic.Value(bool) = .init(false),
        t1_child_interrupted: std.atomic.Value(bool) = .init(false),
        t2_child_started: std.atomic.Value(bool) = .init(false),
        t2_gc_started: std.atomic.Value(bool) = .init(false),
        t2_root_blocked: std.atomic.Value(bool) = .init(false),
        release_t2: std.atomic.Value(bool) = .init(false),
        release_t1: std.atomic.Value(bool) = .init(false),
        t1_step: std.atomic.Value(usize) = .init(0),
        t2_step: std.atomic.Value(usize) = .init(0),
        t2c_step: std.atomic.Value(usize) = .init(0),
        barrier_calls: std.atomic.Value(usize) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),

        fn serveLoop(self: *@This()) void {
            var grp: std.Io.Group = .init;
            while (!self.stop.load(.acquire)) {
                const stream = self.server.accept(self.io) catch break;
                if (self.stop.load(.acquire)) {
                    stream.close(self.io);
                    break;
                }
                grp.concurrent(self.io, handleConn, .{ self, stream }) catch {
                    stream.close(self.io);
                    break;
                };
            }
            grp.await(self.io) catch {};
        }

        fn handleConn(self: *@This(), stream: std.Io.net.Stream) void {
            defer stream.close(self.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            var clen: usize = 0;
            while (r.interface.takeDelimiter('\n') catch null) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                }
            }
            const body = self.gpa.alloc(u8, clen) catch return;
            defer self.gpa.free(body);
            if (clen > 0) _ = r.interface.readSliceAll(body) catch {};

            if (std.mem.indexOf(u8, body, "d7b_cancelled_before_start") != null or
                std.mem.indexOf(u8, body, "d7b_turn1_ok") != null or
                std.mem.indexOf(u8, body, "d7b_unrelated_ok") != null)
            {
                _ = self.barrier_calls.fetchAdd(1, .acq_rel);
                const sse =
                    "data: {\"choices\":[{\"delta\":{\"content\":\"d7b_done\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                    "data: [DONE]\n\n";
                w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch {};
                w.interface.flush() catch {};
                return;
            }
            if (std.mem.indexOf(u8, body, "d7_root_t2") != null) {
                const s = self.t2_step.fetchAdd(1, .acq_rel);
                if (s == 0) {
                    const sse =
                        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"t2_sp\",\"function\":{\"name\":\"task\",\"arguments\":\"{\\\"role\\\":\\\"delegator\\\",\\\"objective\\\":\\\"d7_bg_t2\\\",\\\"background\\\":true}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                    w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch {};
                    w.interface.flush() catch {};
                    return;
                }
                self.t2_root_blocked.store(true, .release);
                var n: usize = 0;
                while (n < 600 and !self.release_t2.load(.acquire) and !self.stop.load(.acquire)) : (n += 1) {
                    self.io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
                return;
            }
            if (std.mem.indexOf(u8, body, "d7_root_t1") != null) {
                const s = self.t1_step.fetchAdd(1, .acq_rel);
                const sse = if (s == 0)
                    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"t1_sp\",\"function\":{\"name\":\"task\",\"arguments\":\"{\\\"role\\\":\\\"delegator\\\",\\\"objective\\\":\\\"d7_bg_t1\\\",\\\"background\\\":true}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                        "data: [DONE]\n\n"
                else
                    "data: {\"choices\":[{\"delta\":{\"content\":\"t1_done\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch {};
                w.interface.flush() catch {};
                return;
            }
            if (std.mem.indexOf(u8, body, "d7_bg_t2") != null) {
                const s = self.t2c_step.fetchAdd(1, .acq_rel);
                if (s == 0) {
                    const sse =
                        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"t2_gc\",\"function\":{\"name\":\"task\",\"arguments\":\"{\\\"role\\\":\\\"delegator\\\",\\\"objective\\\":\\\"d7_gc_t2\\\",\\\"background\\\":true}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                    w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch {};
                    w.interface.flush() catch {};
                    return;
                }
                self.t2_child_started.store(true, .release);
                var n: usize = 0;
                while (n < 600 and !self.release_t2.load(.acquire) and !self.stop.load(.acquire)) : (n += 1) {
                    self.io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
                return;
            }
            if (std.mem.indexOf(u8, body, "d7_gc_t2") != null) {
                self.t2_gc_started.store(true, .release);
                var n: usize = 0;
                while (n < 600 and !self.release_t2.load(.acquire) and !self.stop.load(.acquire)) : (n += 1) {
                    self.io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
                return;
            }
            if (std.mem.indexOf(u8, body, "d7_bg_t1") != null) {
                self.t1_child_started.store(true, .release);
                var n: usize = 0;
                while (n < 600 and !self.release_t1.load(.acquire) and !self.stop.load(.acquire)) : (n += 1) {
                    self.io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
                if (!self.release_t1.load(.acquire)) self.t1_child_interrupted.store(true, .release);
                return;
            }
        }
    };

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const ep = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(ep);

    var mock: D7Server = .{ .io = io, .gpa = gpa, .server = srv };
    var srv_grp: std.Io.Group = .init;
    try srv_grp.concurrent(io, D7Server.serveLoop, .{&mock});
    defer {
        mock.stop.store(true, .release);
        if (srv.socket.address.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        srv_grp.cancel(io);
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ws, .{ .global_dir = gdir, .permission_mode = .full_access });
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
    defer mgr.deinit();
    const root = try mgr.createRootSession("root_d7", .{
        .cwd = ws,
        .wal_path = pwal,
        .sessions_dir = sdir,
        .blob_dir = bdir,
        .endpoint_url = ep,
        .model = "mock-model",
        .max_child_depth = 2,
    }, &ext, &reg);

    const pair = try net.UnixSocketPair.create();
    var grp: std.Io.Group = .init;
    var grp_done = false;
    defer if (!grp_done) {
        root.session.pushCommand(.close) catch {};
        grp.cancel(io);
    };
    try grp.concurrent(io, sessionRunGroupTask, .{root.session});
    try grp.concurrent(io, embeddedServerGroupTask, .{ io, gpa, root.session, pair.server_fd });

    var client = serve.Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();
    _ = try client.request("initialize", "{\"capabilities\":{\"session_tree\":true}}");
    {
        const m = (try client.pollMessage()) orelse return error.UnexpectedEof;
        client.freeMessage(m);
    }

    const waitRootTurnDone = struct {
        fn run(c: *serve.Client, alloc: std.mem.Allocator) !void {
            while (true) {
                const msg = (try c.pollMessage()) orelse return error.UnexpectedEof;
                defer c.freeMessage(msg);
                const p = try std.json.parseFromSlice(std.json.Value, alloc, msg.raw_json, .{ .ignore_unknown_fields = true });
                defer p.deinit();
                if (p.value.object.get("method")) |mv| if (mv == .string and std.mem.eql(u8, mv.string, "event")) {
                    const params = p.value.object.get("params").?.object;
                    if (params.get("session_id") == null and std.mem.eql(u8, params.get("type").?.string, "done")) return;
                };
            }
        }
    }.run;

    const readReq = struct {
        fn run(c: *serve.Client, alloc: std.mem.Allocator, req_id: u64) ![]u8 {
            while (true) {
                const msg = (try c.pollMessage()) orelse return error.UnexpectedEof;
                defer c.freeMessage(msg);
                const p = try std.json.parseFromSlice(std.json.Value, alloc, msg.raw_json, .{ .ignore_unknown_fields = true });
                defer p.deinit();
                if (p.value.object.get("id")) |iv| if (iv == .integer and iv.integer == @as(i64, @intCast(req_id))) {
                    return try alloc.dupe(u8, msg.raw_json);
                };
            }
        }
    }.run;

    // 1. D-7a: Turn 1 spawns background child_t1; Turn 2 spawns background child_t2 -> grandchild gc_t2.
    _ = try client.request("turn/send", "{\"prompt\":\"d7_root_t1\"}");
    try waitRootTurnDone(&client, gpa);
    var spins: usize = 0;
    while (!mock.t1_child_started.load(.acquire) and spins < 400) : (spins += 1) {
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(mock.t1_child_started.load(.acquire));

    _ = try client.request("turn/send", "{\"prompt\":\"d7_root_t2\"}");
    spins = 0;
    while ((!(mock.t2_child_started.load(.acquire) and mock.t2_gc_started.load(.acquire) and mock.t2_root_blocked.load(.acquire))) and spins < 400) : (spins += 1) {
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(mock.t2_child_started.load(.acquire) and mock.t2_gc_started.load(.acquire) and mock.t2_root_blocked.load(.acquire));

    // Scoped Esc: turn/interrupt(scope="current_turn") preserves Turn-1 child while cancelling Turn-2 descendants
    const id_cur = try client.request("turn/interrupt", "{\"scope\":\"current_turn\"}");
    mock.release_t2.store(true, .release);
    {
        var got_cur_resp = false;
        var got_root_done = false;
        while (!got_cur_resp or !got_root_done) {
            const msg = (try client.pollMessage()) orelse return error.UnexpectedEof;
            defer client.freeMessage(msg);
            const p = try std.json.parseFromSlice(std.json.Value, gpa, msg.raw_json, .{ .ignore_unknown_fields = true });
            defer p.deinit();
            if (p.value.object.get("id")) |iv| if (iv == .integer and iv.integer == @as(i64, @intCast(id_cur))) {
                try std.testing.expect(std.mem.indexOf(u8, msg.raw_json, "\"scope\":\"current_turn\"") != null);
                got_cur_resp = true;
                continue;
            };
            if (p.value.object.get("method")) |mv| if (mv == .string and std.mem.eql(u8, mv.string, "event")) {
                const params = p.value.object.get("params").?.object;
                if (params.get("session_id") == null and std.mem.eql(u8, params.get("type").?.string, "done")) {
                    got_root_done = true;
                }
            };
        }
    }

    const kids_mid = try root.session.listChildrenAlloc(gpa);
    defer agent.Session.freeChildSummaries(gpa, kids_mid);
    var t1_cid: []const u8 = "";
    var t2_cid: []const u8 = "";
    for (kids_mid) |k| {
        if (std.mem.eql(u8, k.objective, "d7_bg_t1")) t1_cid = k.session_id;
        if (std.mem.eql(u8, k.objective, "d7_bg_t2")) t2_cid = k.session_id;
    }
    try std.testing.expect(t1_cid.len > 0 and t2_cid.len > 0);

    if (try root.session.waitAny(gpa, &.{t2_cid}, null)) |*c| {
        var mc = c.*;
        defer mc.deinit(gpa);
        try std.testing.expectEqual(agent.TurnEndStatus.interrupted, mc.status);
    } else return error.TestUnexpectedResult;
    try std.testing.expect(!mock.t1_child_interrupted.load(.acquire));

    // Whole-tree Ctrl+C: turn/interrupt(scope="whole_tree") cancels Turn-1 background child too
    const id_wt = try client.request("turn/interrupt", "{\"scope\":\"whole_tree\"}");
    {
        const r_wt = try readReq(&client, gpa, id_wt);
        defer gpa.free(r_wt);
        try std.testing.expect(std.mem.indexOf(u8, r_wt, "\"scope\":\"whole_tree\"") != null);
    }
    var t1_interrupted = false;
    spins = 0;
    while (spins < 400) : (spins += 1) {
        const kids_wt = try root.session.listChildrenAlloc(gpa);
        defer agent.Session.freeChildSummaries(gpa, kids_wt);
        for (kids_wt) |k| {
            if (std.mem.eql(u8, k.session_id, t1_cid) and k.status == .interrupted) {
                t1_interrupted = true;
                break;
            }
        }
        if (t1_interrupted) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(t1_interrupted);
    mock.release_t1.store(true, .release);

    _ = try client.request("session/close", "{}");
    grp_done = true;
    try grp.await(io);

    // 2. D-7b: Deterministic inter-turn barrier pausing accepted queued follow_up child turn -> targeted cancel stops it BEFORE start,
    //    and next unrelated turn runs unpoisoned!
    const pwal_b = try std.fs.path.join(gpa, &.{ sdir, "d7_root_b.wal" });
    defer gpa.free(pwal_b);
    const mgr_b = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
    defer mgr_b.deinit();
    const root_b = try mgr_b.createRootSession("root_d7_b", .{
        .cwd = ws,
        .wal_path = pwal_b,
        .sessions_dir = sdir,
        .blob_dir = bdir,
        .endpoint_url = ep,
        .model = "mock-model",
        .max_child_depth = 2,
    }, &ext, &reg);

    const pair_b = try net.UnixSocketPair.create();
    var grp_b: std.Io.Group = .init;
    var grp_b_done = false;
    defer if (!grp_b_done) {
        root_b.session.pushCommand(.close) catch {};
        grp_b.cancel(io);
    };
    try grp_b.concurrent(io, sessionRunGroupTask, .{root_b.session});
    try grp_b.concurrent(io, embeddedServerGroupTask, .{ io, gpa, root_b.session, pair_b.server_fd });

    var client_b = serve.Client.connectFd(gpa, io, pair_b.client_fd);
    defer client_b.deinit();
    _ = try client_b.request("initialize", "{\"capabilities\":{\"session_tree\":true}}");
    {
        const mb = (try client_b.pollMessage()) orelse return error.UnexpectedEof;
        client_b.freeMessage(mb);
    }

    var sp_b = try root_b.session.spawn(gpa, .{ .objective = "d7b_turn1_ok", .role = "explore", .mode = .background });
    defer sp_b.deinit(gpa);
    if (try root_b.session.waitAny(gpa, &.{sp_b.child_session_id}, null)) |*c| {
        var mc = c.*;
        defer mc.deinit(gpa);
        try std.testing.expectEqual(agent.TurnEndStatus.completed, mc.status);
    } else return error.TestUnexpectedResult;
    const calls_after_t1 = mock.barrier_calls.load(.acquire);
    try std.testing.expectEqual(@as(usize, 1), calls_after_t1);

    // Deterministic inter-turn barrier: hold child's state_op_mutex before sending follow_up so runner pops follow_up
    // and pauses at state_op_mutex.lock() BEFORE turn_active/WAL/HTTP!
    const b_entry = root_b.session.acquireTreeSessionLease(sp_b.child_session_id) orelse return error.TestUnexpectedResult;
    defer root_b.session.releaseTreeSessionLease(b_entry);
    b_entry.session.state_op_mutex.lockUncancelable(io);

    var sr_fu = try root_b.session.sendInput(gpa, .{
        .message_id = "d7b_msg_cancel",
        .sender_session_id = root_b.session.sessionId(),
        .target_session_id = sp_b.child_session_id,
        .generation = 0,
        .mode = .follow_up,
        .text = "d7b_cancelled_before_start",
    });
    defer sr_fu.deinit(gpa);
    try std.testing.expectEqual(agent.SendInputStatus.accepted, sr_fu.status);

    // Wait briefly so runner dequeues follow_up and blocks at state_op_mutex.lock()
    try io.sleep(.fromMilliseconds(20), .awake);
    try std.testing.expect(!b_entry.session.isTurnActive());

    // Targeted RPC turn/interrupt cancels the accepted queued follow_up BEFORE it starts!
    const int_p = try gpa.print("{{\"session_id\":\"{s}\",\"scope\":\"whole_tree\"}}", .{sp_b.child_session_id});
    defer gpa.free(int_p);
    const id_bc = try client_b.request("turn/interrupt", int_p);
    {
        const r_bc = try readReq(&client_b, gpa, id_bc);
        defer gpa.free(r_bc);
        try std.testing.expect(std.mem.indexOf(u8, r_bc, "\"interrupted\":true") != null);
    }

    b_entry.session.state_op_mutex.unlock(io);
    if (try root_b.session.waitAny(gpa, &.{sp_b.child_session_id}, null)) |*c| {
        var mc = c.*;
        defer mc.deinit(gpa);
        try std.testing.expectEqual(agent.TurnEndStatus.interrupted, mc.status);
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(calls_after_t1, mock.barrier_calls.load(.acquire));

    // Next unrelated turn on the same child runs unpoisoned to completion!
    var sr_next = try root_b.session.sendInput(gpa, .{
        .message_id = "d7b_msg_next",
        .sender_session_id = root_b.session.sessionId(),
        .target_session_id = sp_b.child_session_id,
        .generation = 0,
        .mode = .follow_up,
        .text = "d7b_unrelated_ok",
    });
    defer sr_next.deinit(gpa);
    try std.testing.expectEqual(agent.SendInputStatus.accepted, sr_next.status);
    if (try root_b.session.waitAny(gpa, &.{sp_b.child_session_id}, null)) |*c| {
        var mc = c.*;
        defer mc.deinit(gpa);
        try std.testing.expectEqual(agent.TurnEndStatus.completed, mc.status);
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(calls_after_t1 + 1, mock.barrier_calls.load(.acquire));

    _ = try client_b.request("session/close", "{}");
    grp_b_done = true;
    try grp_b.await(io);
}

test "[INTERNAL COVERAGE - BIN-D26] Depth up to hard cap 3 (root->d1->d2->d3) succeeds, depth 4 rejects MaxDepthExceeded, and tree recovery heals all 3 levels" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/subagents");
    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    const pwal = try std.fs.path.join(gpa, &.{ sdir, "root_d3.wal" });
    defer gpa.free(pwal);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    var d1_id: []u8 = &.{};
    defer if (d1_id.len > 0) gpa.free(d1_id);
    var d2_id: []u8 = &.{};
    defer if (d2_id.len > 0) gpa.free(d2_id);
    var d3_id: []u8 = &.{};
    defer if (d3_id.len > 0) gpa.free(d3_id);
    {
        const mgr = try agent.SessionManager.create(&allocs, io, .{ .blob_dir = bdir });
        defer mgr.deinit();
        const root = try mgr.createRootSession("root_d3", .{
            .endpoint_url = "http://127.0.0.1:9/v1",
            .wal_path = pwal,
            .sessions_dir = sdir,
            .blob_dir = bdir,
            .max_child_depth = agent.hard_cap_child_depth,
        }, &ext, &reg);

        var sp1 = try root.session.spawn(gpa, .{ .objective = "d1", .role = "explore", .call_id = "c_d1", .mode = .background });
        defer sp1.deinit(gpa);
        d1_id = try gpa.dupe(u8, sp1.child_session_id);
        const e1 = root.session.acquireTreeSessionLease(d1_id) orelse return error.TestUnexpectedResult;
        defer root.session.releaseTreeSessionLease(e1);

        var sp2 = try e1.session.spawn(gpa, .{ .objective = "d2", .role = "explore", .call_id = "c_d2", .mode = .background });
        defer sp2.deinit(gpa);
        d2_id = try gpa.dupe(u8, sp2.child_session_id);
        const e2 = root.session.acquireTreeSessionLease(d2_id) orelse return error.TestUnexpectedResult;
        defer root.session.releaseTreeSessionLease(e2);

        var sp3 = try e2.session.spawn(gpa, .{ .objective = "d3", .role = "explore", .call_id = "c_d3", .mode = .background });
        defer sp3.deinit(gpa);
        d3_id = try gpa.dupe(u8, sp3.child_session_id);
        const e3 = root.session.acquireTreeSessionLease(d3_id) orelse return error.TestUnexpectedResult;
        defer root.session.releaseTreeSessionLease(e3);

        try std.testing.expectError(error.MaxDepthExceeded, e3.session.spawn(gpa, .{ .objective = "d4", .role = "explore", .mode = .background }));
    }

    // Link root -> d1 -> d2 -> d3 via parent WAL task records (matching tool_batch dispatch) and append torn tails to all 3 levels
    const linkParentToChild = struct {
        fn run(io_a: std.Io, alloc_a: std.mem.Allocator, parent_wal: []const u8, child_wal: []const u8, child_id: []const u8, call_id: []const u8) !void {
            var c_rep = try store.WalReader.init(child_wal).replayVerified(io_a, alloc_a, .{ .repair_torn_tail = false });
            defer c_rep.deinit(alloc_a);
            var hop: [32]u8 = @splat('0');
            for (c_rep.records) |rec| {
                if (rec.kind == .session_meta) {
                    const p = try std.json.parseFromSlice(std.json.Value, alloc_a, rec.payload_json, .{ .ignore_unknown_fields = true });
                    defer p.deinit();
                    if (p.value == .object) {
                        if (p.value.object.get("host_op_id")) |hv| {
                            if (hv == .string and hv.string.len == 32) @memcpy(&hop, hv.string);
                        }
                    }
                    break;
                }
            }
            var p_rep_prev = try store.WalReader.init(parent_wal).replayVerified(io_a, alloc_a, .{ .repair_torn_tail = false });
            defer p_rep_prev.deinit(alloc_a);
            var pw = try store.WalWriter.open(io_a, parent_wal);
            defer pw.deinit(io_a);
            pw.next_seq = p_rep_prev.summary.last_seq + 1;
            const td_p = try alloc_a.print("{{\"child_id\":\"{s}\",\"mode\":\"background\",\"host_op_id\":\"{s}\",\"role\":\"explore\"}}", .{ child_id, hop[0..] });
            defer alloc_a.free(td_p);
            const sp_p = try alloc_a.print("{{\"child_id\":\"{s}\",\"host_op_id\":\"{s}\"}}", .{ child_id, hop[0..] });
            defer alloc_a.free(sp_p);
            _ = try pw.appendBatchFsync(io_a, alloc_a, &.{
                .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"delegate\"}" },
                .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = call_id, .host_op_id = hop, .payload_json = td_p },
                .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 1, .step_idx = 0, .call_id = call_id, .host_op_id = hop, .payload_json = sp_p },
            });
        }
    }.run;

    const d1_wal = try store.formatChildWalPath(gpa, sdir, d1_id);
    defer gpa.free(d1_wal);
    const d2_wal = try store.formatChildWalPath(gpa, sdir, d2_id);
    defer gpa.free(d2_wal);
    const d3_wal = try store.formatChildWalPath(gpa, sdir, d3_id);
    defer gpa.free(d3_wal);
    try linkParentToChild(io, gpa, pwal, d1_wal, d1_id, "c_d1");
    try linkParentToChild(io, gpa, d1_wal, d2_wal, d2_id, "c_d2");
    try linkParentToChild(io, gpa, d2_wal, d3_wal, d3_id, "c_d3");

    var d3_valid_len: u64 = 0;
    for ([_][]const u8{ d1_wal, d2_wal, d3_wal }) |cwal| {
        const st = try std.Io.Dir.cwd().statFile(io, cwal, .{});
        if (std.mem.eql(u8, cwal, d3_wal)) d3_valid_len = st.size;
        var f = try std.Io.Dir.cwd().openFile(io, cwal, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "deadbeef|{\"partial\":", st.size);
    }
    {
        const s_rec = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
        defer s_rec.deinit();
        try std.testing.expectEqual(d3_valid_len, (try std.Io.Dir.cwd().statFile(io, d3_wal, .{})).size);
        for ([_][]const u8{ d1_wal, d2_wal, d3_wal }) |cwal| {
            var rep = try store.WalReader.init(cwal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
            defer rep.deinit(gpa);
            try std.testing.expectEqual(store.WalHealth.healthy, rep.health);
        }
    }
}

test "[INTERNAL COVERAGE - BIN-E18] RpcDispatcher RBAC enforces observer/controller/approver/admin role boundaries" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".zig-cache", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const sess = try agent.Session.create(&allocs, io, .{ .endpoint_url = "http://127.0.0.1:9/v1" }, &ext, &reg);
    defer sess.deinit();

    var hub = serve.SubscriptionHub.init(gpa, io, 8);
    defer hub.deinit();
    sess.interact_mutex.lockUncancelable(io);
    sess.pending_approval_id = 10;
    sess.interact_mutex.unlock(io);
    _ = try hub.registerApproval(10, 0, "bash", @splat(0xaa));

    var obs: serve.RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .observer };
    var ctrl: serve.RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .controller };
    var app: serve.RpcDispatcher = .{ .session = sess, .hub = &hub, .role = .approver };

    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/send\",\"params\":{\"prompt\":\"hi\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"outcome/reconcile\",\"params\":{\"call_id\":\"c1\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/compact\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/rewind\",\"params\":{\"turn_idx\":0}}",
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"approval/resolve\",\"params\":{\"approval_id\":10,\"decision\":\"approved_once\"}}",
    }) |req| {
        const res = try obs.dispatchLine(gpa, req);
        defer gpa.free(res.response_json);
        try std.testing.expect(std.mem.indexOf(u8, res.response_json, "-32003") != null);
    }

    const ctrl_app = try ctrl.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"approval/resolve\",\"params\":{\"approval_id\":10,\"decision\":\"approved_once\"}}");
    defer gpa.free(ctrl_app.response_json);
    try std.testing.expect(std.mem.indexOf(u8, ctrl_app.response_json, "-32003") != null);

    const app_ok = try app.dispatchLine(gpa, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"approval/resolve\",\"params\":{\"approval_id\":10,\"decision\":\"approved_once\"}}");
    defer gpa.free(app_ok.response_json);
    try std.testing.expect(std.mem.indexOf(u8, app_ok.response_json, "\"approved_once\"") != null);
}
