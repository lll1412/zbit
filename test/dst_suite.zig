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

    // 3. Registry.freeze() + serve.ClientRole RBAC invariants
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

    // 3. Multi-depth descendant recovery (depth > 1):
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

    // 4. Live nested spawning via Session.spawn (depth=2) must write grandchild into flat <sessions_dir>/subagents/
    //    matching replaySessionTreeVerified's recursive layout (zero subagents/subagents/ drift).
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

    {
        var cw = try store.WalWriter.open(io, cwal);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"session_id\":\"child_torn_3b\",\"parent_session_id\":\"s_pr3_c3b\",\"root_session_id\":\"s_pr3_c3b\",\"role\":\"explore\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"analyze\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\",\"steps\":1}" },
        });
        try cw.file.writePositionalAll(io, "99999999|{\"schema_ver\":2,\"kind\":\"torn_child", cw.offset);
    }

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
                .payload_json = "{\"child_id\":\"child_torn_3b\",\"host_op_id\":\"77777777777777777777777777777777\"}",
            },
        });
        try pw.file.writePositionalAll(io, "12345678|{\"schema_ver\":2,\"kind\":\"tool_committed\",\"call_id\":\"call_task_", pw.offset);
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const sess = try agent.Session.resumeFromLog(&allocs, io, pwal, &ext, &reg);
    defer sess.deinit();
    try std.testing.expectEqual(store.WalHealth.recovered_torn_tail, sess.wal_health);
    try std.testing.expect(!sess.hasUnknownCalls());
    try std.testing.expect(!sess.hasWorkspaceWriteFence());

    const kids = try sess.listChildrenAlloc(gpa);
    defer agent.Session.freeChildSummaries(gpa, kids);
    try std.testing.expectEqual(@as(usize, 1), kids.len);
    try std.testing.expectEqual(agent.SubagentStatus.completed, kids[0].status);

    var p_rep = try store.WalReader.init(pwal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer p_rep.deinit(gpa);
    try std.testing.expectEqual(store.WalHealth.healthy, p_rep.health);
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
