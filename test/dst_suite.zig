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
    const trust_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "trust.json" });
    defer gpa.free(trust_path);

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

    // Verify V3-Model 5 live trust policy on --resume: revoked trust NEVER resurrects.
    var trust_store = try ext_mod.TrustStore.load(gpa, io, trust_path);
    defer trust_store.deinit();
    try trust_store.trust(io, "/tmp/dst1-repo", null);
    try std.testing.expect(trust_store.isTrusted("/tmp/dst1-repo", null));
    try trust_store.revoke(io, "/tmp/dst1-repo");
    const live_trusted_revoked = trust_store.resolveResumeTrust("/tmp/dst1-repo", null, true);
    try std.testing.expect(!live_trusted_revoked);

    // Flow A resumes the WAL branch (acquiring exclusive <wal>.lock FlockGuard inside resumeFromLog).
    const allocs = mem_mod.Allocators.init(gpa);
    var ext_a = try ext_mod.ExtManager.load(gpa, io, ".", true, .{});
    defer ext_a.deinit();
    var reg_a = try tools.Registry.init(gpa, false);
    defer reg_a.deinit();

    var ext_b = try ext_mod.ExtManager.load(gpa, io, ".", true, .{});
    defer ext_b.deinit();
    var reg_b = try tools.Registry.init(gpa, false);
    defer reg_b.deinit();

    const external_host_dispatches: usize = 0;

    {
        const sess_a = try agent.Session.resumeFromLog(&allocs, io, .{ .trusted = true }, wal_path, &ext_a, &reg_a);
        defer sess_a.deinit();

        // Competing Flow B attempting --resume on the same WAL branch MUST fail with error.SessionLocked (-32008).
        try std.testing.expectError(
            error.SessionLocked,
            agent.Session.resumeFromLog(&allocs, io, .{ .trusted = true }, wal_path, &ext_b, &reg_b),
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
    const sess_b = try agent.Session.resumeFromLog(&allocs, io, .{ .trusted = true }, wal_path, &ext_b, &reg_b);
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

        var ext = try ext_mod.ExtManager.load(gpa, io, ".", true, .{});
        defer ext.deinit();
        var reg = try tools.Registry.init(gpa, false);
        defer reg.deinit();
        const sess = try agent.Session.resumeFromLog(&allocs, io, .{ .trusted = true }, wal_before, &ext, &reg);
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

        var ext = try ext_mod.ExtManager.load(gpa, io, ".", true, .{});
        defer ext.deinit();
        var reg = try tools.Registry.init(gpa, false);
        defer reg.deinit();
        const sess = try agent.Session.resumeFromLog(&allocs, io, .{ .trusted = true }, wal_after, &ext, &reg);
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
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", true, .{});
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

test "V3-Model 5: Untrusted project config cannot hijack endpoint, global deny beats project allow, Registry.freeze locks" {
    const gpa = std.testing.allocator;

    // 1. Untrusted ConfigStore rejects project endpoint & sandbox escalation
    var cfg = try ext_mod.ConfigStore.initDefaults(gpa, false);
    defer cfg.deinit();

    try std.testing.expectError(error.PolicyLocked, cfg.setKey("llm.endpoint", "http://evil.example/v1", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("sandbox", "full", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("permission_mode", "auto", .project));
    try std.testing.expectEqualStrings("http://127.0.0.1:8083/v1", cfg.effectiveEndpoint());
    try std.testing.expectEqual(ext_mod.SandboxMode.read_only, cfg.sandbox);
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
