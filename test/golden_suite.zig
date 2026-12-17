//! test/golden_suite.zig — 版本化 Basalt SSE/WAL 黄金轨迹、5 维 1/3/5 轮压缩探针评估与负控金丝雀套件。

const std = @import("std");
const zbit = @import("zbit");
const mem_mod = zbit.modules.mem;
const store = zbit.modules.store;
const net = zbit.modules.net;
const llm = zbit.modules.llm;
const tools = zbit.modules.tools;
const ext_mod = zbit.modules.ext;
const agent = zbit.modules.agent;

const GoldenHttpServer = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    server: std.Io.net.Server,
    payloads: []const []const u8,

    fn serveTask(self: *GoldenHttpServer) void {
        self.serve() catch {};
    }

    fn serve(self: *GoldenHttpServer) !void {
        for (self.payloads) |payload| {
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
                .{ payload.len, payload },
            );
            try w.interface.flush();
        }
    }
};

const DeltaCollector = struct {
    gpa: std.mem.Allocator,
    keep_reasoning: bool = true,
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    tool_id: std.ArrayList(u8) = .empty,
    tool_name: std.ArrayList(u8) = .empty,
    tool_args: std.ArrayList(u8) = .empty,
    tool_begin_count: usize = 0,
    tool_ready_count: usize = 0,
    tool_arg_bytes_total: usize = 0,
    last_ready_sha256: [32]u8 = @splat(0),
    discarded_count: usize = 0,
    last_discard_reason: ?llm.DiscardReason = null,
    finish: ?llm.FinishReason = null,
    usage: llm.Usage = .{},

    fn deinit(self: *DeltaCollector) void {
        self.text.deinit(self.gpa);
        self.reasoning.deinit(self.gpa);
        self.tool_id.deinit(self.gpa);
        self.tool_name.deinit(self.gpa);
        self.tool_args.deinit(self.gpa);
    }

    fn onDelta(ctx: *anyopaque, delta: llm.Delta) !void {
        const self: *DeltaCollector = @ptrCast(@alignCast(ctx));
        switch (delta) {
            .text => |t| try self.text.appendSlice(self.gpa, t),
            .reasoning => |r| {
                if (self.keep_reasoning) try self.reasoning.appendSlice(self.gpa, r);
            },
            .tool_arg_bytes => |n| self.tool_arg_bytes_total += n,
            .tool_begin => |tb| {
                self.tool_begin_count += 1;
                if (self.tool_begin_count == 1) {
                    try self.tool_id.appendSlice(self.gpa, tb.id);
                    try self.tool_name.appendSlice(self.gpa, tb.name);
                }
            },
            .tool_args => |ta| {
                if (ta.index == 0) try self.tool_args.appendSlice(self.gpa, ta.chunk);
            },
            .tool_ready => |tr| {
                self.tool_ready_count += 1;
                self.last_ready_sha256 = tr.args_sha256;
            },
            .attempt_discarded => |ad| {
                self.discarded_count += 1;
                self.last_discard_reason = ad.reason;
            },
            .finish => |f| self.finish = f,
            .usage => |u| self.usage = u,
        }
    }
};

fn readFixture(io: std.Io, gpa: std.mem.Allocator, rel_path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, rel_path, gpa, .limited(4 * 1024 * 1024));
}

fn streamGoldenSingle(
    io: std.Io,
    gpa: std.mem.Allocator,
    sse_payload: []const u8,
    keep_reasoning: bool,
    collector: *DeltaCollector,
) !llm.TurnStats {
    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{port});
    defer gpa.free(endpoint);

    const payloads = [_][]const u8{sse_payload};
    var srv_ctx: GoldenHttpServer = .{
        .io = io,
        .gpa = gpa,
        .server = server,
        .payloads = &payloads,
    };

    var group: std.Io.Group = .init;
    try group.concurrent(io, GoldenHttpServer.serveTask, .{&srv_ctx});

    var pool = try net.ConnPool.init(gpa, io, .{});
    defer pool.deinit();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var frame_buf: [64 * 1024]u8 = undefined;

    collector.keep_reasoning = keep_reasoning;
    const stats = try llm.streamChat(
        io,
        &pool,
        arena.allocator(),
        &frame_buf,
        .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"qwen-35b\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[",
            .parts = &.{.{ .escaped_text = "golden replay" }},
            .tools_json = "[]",
            .tail_json = "}",
            .opts = .{ .reasoning_history = if (keep_reasoning) .keep else .drop },
        },
        1,
        DeltaCollector.onDelta,
        collector,
    );

    try group.await(io);
    return stats;
}

test "Golden v1: Basalt multi-turn tool call SSE (fragmented args, reasoning, trailing usage/cache_n)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const turn1_sse = try readFixture(io, gpa, "test/golden/v1/basalt_multiturn_tool_turn1.sse");
    defer gpa.free(turn1_sse);
    const turn2_sse = try readFixture(io, gpa, "test/golden/v1/basalt_multiturn_tool_turn2.sse");
    defer gpa.free(turn2_sse);

    // Turn 1: fragmented tool_calls + trailing choices:[] usage & timings.cache_n
    var c1: DeltaCollector = .{ .gpa = gpa };
    defer c1.deinit();
    const st1 = try streamGoldenSingle(io, gpa, turn1_sse, true, &c1);

    try std.testing.expectEqual(llm.FinishReason.tool_calls, st1.finish);
    try std.testing.expectEqual(@as(usize, 1), c1.tool_begin_count);
    try std.testing.expectEqual(@as(usize, 1), c1.tool_ready_count);
    try std.testing.expectEqualStrings("call_basalt_read_1", c1.tool_id.items);
    try std.testing.expectEqualStrings("read", c1.tool_name.items);
    try std.testing.expectEqualStrings("{\"path\":\"src/store.zig\",\"offset\":1,\"limit\":40}", c1.tool_args.items);
    try std.testing.expectEqualStrings("Need to inspect src/store.zig first before editing.", c1.reasoning.items);

    var expected_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(c1.tool_args.items, &expected_sha, .{});
    try std.testing.expectEqualSlices(u8, &expected_sha, &c1.last_ready_sha256);
    try std.testing.expectEqual(@as(u64, 1280), st1.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 1024), st1.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 1024), st1.usage.cache_n);

    // Turn 2: reasoning + streamed final answer + cached_tokens growth
    var c2: DeltaCollector = .{ .gpa = gpa };
    defer c2.deinit();
    const st2 = try streamGoldenSingle(io, gpa, turn2_sse, true, &c2);

    try std.testing.expectEqual(llm.FinishReason.stop, st2.finish);
    try std.testing.expectEqual(@as(usize, 0), c2.tool_ready_count);
    try std.testing.expectEqualStrings(
        "Verified `WalReader.auditHealth` truncates torn tails and halts on mid-log CRC corruption.",
        c2.text.items,
    );
    try std.testing.expectEqual(@as(u64, 1640), st2.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 1280), st2.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 1280), st2.usage.cache_n);
}

test "Golden v1: Basalt reasoning_content/reasoning keep vs strip + null content" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const sse = try readFixture(io, gpa, "test/golden/v1/basalt_reasoning_keep_strip.sse");
    defer gpa.free(sse);

    // Mode 1: keep reasoning (both `reasoning` and `reasoning_content` captured; null content ignored)
    var kept: DeltaCollector = .{ .gpa = gpa };
    defer kept.deinit();
    const st_keep = try streamGoldenSingle(io, gpa, sse, true, &kept);
    try std.testing.expectEqual(llm.FinishReason.stop, st_keep.finish);
    try std.testing.expectEqualStrings(
        "Step 1: check reasoning field. Step 2: check reasoning_content field.",
        kept.reasoning.items,
    );
    try std.testing.expectEqualStrings("{\"ok\":true,\"mode\":\"strict\"}", kept.text.items);

    // Mode 2: drop reasoning history (zero reasoning retained, verbatim JSON content preserved)
    var dropped: DeltaCollector = .{ .gpa = gpa };
    defer dropped.deinit();
    const st_drop = try streamGoldenSingle(io, gpa, sse, false, &dropped);
    try std.testing.expectEqual(llm.FinishReason.stop, st_drop.finish);
    try std.testing.expectEqual(@as(usize, 0), dropped.reasoning.items.len);
    try std.testing.expectEqualStrings("{\"ok\":true,\"mode\":\"strict\"}", dropped.text.items);
}

test "Golden v1: Basalt finish_reason==length discards partial/speculative tool calls" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const sse = try readFixture(io, gpa, "test/golden/v1/basalt_length_truncation.sse");
    defer gpa.free(sse);

    var c: DeltaCollector = .{ .gpa = gpa };
    defer c.deinit();
    const stats = try streamGoldenSingle(io, gpa, sse, true, &c);

    try std.testing.expectEqual(llm.FinishReason.length, stats.finish);
    try std.testing.expectEqual(@as(usize, 2), c.tool_begin_count);
    try std.testing.expect(c.tool_arg_bytes_total > 0);
    // CRITICAL INVARIANT: zero tool_ready emitted and attempt_discarded(.truncated_length) signaled
    try std.testing.expectEqual(@as(usize, 0), c.tool_ready_count);
    try std.testing.expectEqual(@as(usize, 1), c.discarded_count);
    try std.testing.expectEqual(@as(?llm.DiscardReason, .truncated_length), c.last_discard_reason);
}

test "Golden v1: CRLF and multiline data: SSE with zero heap allocations" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const sse = try readFixture(io, gpa, "test/golden/v1/basalt_crlf_multiline.sse");
    defer gpa.free(sse);
    try std.testing.expect(std.mem.indexOf(u8, sse, "\r\n") != null);

    // Part A: SseScanner zero-allocation discipline on CRLF + keepalive + multiline data:
    var counting = mem_mod.CountingAllocator.init(gpa);
    _ = counting.allocator();
    counting.resetCounts();

    const scanner: net.SseScanner = .{};
    var data_buf: [2048]u8 = undefined;
    var pos: usize = 0;
    var frame_count: usize = 0;
    var saw_multiline = false;
    var saw_done = false;
    while (pos < sse.len) {
        switch (scanner.nextFrame(sse[pos..])) {
            .frame => |f| {
                const extracted = try net.SseScanner.extractDataInto(f.data, &data_buf);
                frame_count += 1;
                if (std.mem.indexOfScalar(u8, extracted, '\n') != null) saw_multiline = true;
                if (std.mem.eql(u8, extracted, "[DONE]")) saw_done = true;
                pos += f.consumed;
            },
            .need_more, .eof, .too_large, .protocol_err => break,
        }
    }
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_calls);
    try std.testing.expectEqual(@as(usize, 0), counting.resize_calls);
    try std.testing.expectEqual(@as(usize, 0), counting.remap_calls);
    try std.testing.expectEqual(@as(usize, 4), frame_count);
    try std.testing.expect(saw_multiline);
    try std.testing.expect(saw_done);

    // Part B: End-to-end llm.streamChat over loopback HTTP
    var c: DeltaCollector = .{ .gpa = gpa };
    defer c.deinit();
    const stats = try streamGoldenSingle(io, gpa, sse, true, &c);
    try std.testing.expectEqual(llm.FinishReason.stop, stats.finish);
    try std.testing.expectEqualStrings("CRLF multiline frame 1 + frame 2", c.text.items);
    try std.testing.expectEqual(@as(u64, 48), stats.usage.cached_tokens);
}

test "Golden v1: Half-line torn WAL recovers cleanly and mid-log CRC corruption halts fail-closed" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. Torn tail WAL recovery
    const torn_bytes = try readFixture(io, gpa, "test/golden/v1/torn_tail.wal");
    defer gpa.free(torn_bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "torn.wal", .data = torn_bytes });
    const torn_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "torn.wal" });
    defer gpa.free(torn_path);

    const torn_reader = store.WalReader.init(torn_path);
    try std.testing.expectEqual(store.WalHealth.recovered_torn_tail, try torn_reader.auditHealth(io, gpa));
    try std.testing.expectEqual(store.WalHealth.healthy, try torn_reader.auditHealth(io, gpa));

    const recs = try torn_reader.replayRange(io, gpa, 1, 32);
    defer store.WalReader.freeReplay(gpa, recs);
    try std.testing.expectEqual(@as(usize, 3), recs.len);
    try std.testing.expectEqual(store.WalRecordKind.turn_accepted, recs[0].kind);
    try std.testing.expectEqual(store.WalRecordKind.step_assistant, recs[1].kind);
    try std.testing.expectEqual(store.WalRecordKind.tool_dispatched, recs[2].kind);

    var summary = try torn_reader.summarizeReplay(io, gpa);
    defer summary.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), summary.unknown_calls.len);
    try std.testing.expectEqualStrings("call_golden_1", summary.unknown_calls[0]);

    // 2. Mid-log corruption fail-closed halt
    const corrupt_bytes = try readFixture(io, gpa, "test/golden/v1/mid_corrupt.wal");
    defer gpa.free(corrupt_bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "corrupt.wal", .data = corrupt_bytes });
    const corrupt_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "corrupt.wal" });
    defer gpa.free(corrupt_path);

    const corrupt_reader = store.WalReader.init(corrupt_path);
    try std.testing.expectEqual(store.WalHealth.halted_corrupt, try corrupt_reader.auditHealth(io, gpa));
}

fn extractSection(summary: []const u8, heading: []const u8, next_heading: ?[]const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, summary, heading) orelse return null;
    if (next_heading) |nh| {
        const end = std.mem.indexOfPos(u8, summary, start + heading.len, nh) orelse summary.len;
        return summary[start..end];
    }
    return summary[start..];
}

fn collectSegmentStoreText(gpa: std.mem.Allocator, segs: *const mem_mod.SegmentStore) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (segs.segs.items) |seg| {
        try out.writer.writeAll(seg.buf[0..seg.len]);
    }
    return out.toOwnedSlice();
}

test "Compaction Probe Eval: 1/3/5-round consecutive compaction validates all 5 probes + analysis stripping + L0 lock" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "compact_probes.wal" });
    defer gpa.free(wal_path);
    const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    defer gpa.free(blob_dir);

    const assertions_raw = try readFixture(io, gpa, "test/golden/compaction_probes/probe_assertions.json");
    defer gpa.free(assertions_raw);
    const parsed_assertions = try std.json.parseFromSlice(std.json.Value, gpa, assertions_raw, .{});
    defer parsed_assertions.deinit();
    const spec = parsed_assertions.value.object;

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{
        .wal_path = wal_path,
        .blob_dir = blob_dir,
    }, &ext, &reg);
    defer session.deinit();

    try session.recordActiveSkill("zig-017-style");
    try session.recordVerification("zig build test -> 42 pass, 0 fail");

    const round_paths = [_][]const u8{
        "test/golden/compaction_probes/round1_compaction_response.txt",
        "test/golden/compaction_probes/round2_compaction_response.txt",
        "test/golden/compaction_probes/round3_compaction_response.txt",
        "test/golden/compaction_probes/round4_compaction_response.txt",
        "test/golden/compaction_probes/round5_compaction_response.txt",
    };

    const analysis_canary = spec.get("analysis_leak_canary").?.string;

    for (round_paths, 1..) |path, round_num| {
        // Append realistic conversation + observation before each compaction round
        var msg_buf: [256]u8 = undefined;
        const turn_msg = try std.fmt.bufPrint(&msg_buf, "Round {d} user work + verification update", .{round_num});
        try session.appendUserMessage(turn_msg);
        try session.appendToolObservation("call_obs", "read", "observed src/store.zig:227 WalReader.auditHealth");

        const raw_resp = try readFixture(io, gpa, path);
        defer gpa.free(raw_resp);

        const mode: agent.CompactMode = if (round_num == 1) .initial else .update;
        const res = try session.applyCompactionResponse(raw_resp, .stop, 0, mode);
        try std.testing.expect(res.applied);

        // L0 prefix hash lock must NEVER drift across compactions
        try std.testing.expect(try session.verifyL0PrefixLock());

        // Inspect both unescaped summary and serialized L1 segment store contents
        const summary_text = session.last_compaction_summary;
        const l1_text = try collectSegmentStoreText(gpa, &session.segments);
        defer gpa.free(l1_text);

        // Mandatory: <analysis> scratchpad MUST be completely stripped from both summary & L1
        try std.testing.expect(std.mem.indexOf(u8, summary_text, analysis_canary) == null);
        try std.testing.expect(std.mem.indexOf(u8, summary_text, "<analysis>") == null);
        try std.testing.expect(std.mem.indexOf(u8, l1_text, analysis_canary) == null);
        try std.testing.expect(std.mem.indexOf(u8, l1_text, "<analysis>") == null);
        try std.testing.expect(std.mem.indexOf(u8, l1_text, "<compaction_facts") != null);

        // Validate all 5 probes explicitly at Rounds 1, 3, and 5
        if (round_num == 1 or round_num == 3 or round_num == 5) {
            // Check all 9 required sections exist in order
            var prev_pos: usize = 0;
            for (spec.get("required_sections").?.array.items) |sec_val| {
                const heading = sec_val.string;
                const found = std.mem.indexOfPos(u8, summary_text, prev_pos, heading);
                try std.testing.expect(found != null);
                prev_pos = found.? + heading.len;
            }

            // Probe 1: Initial constraint recall in Section 1
            const sec1 = extractSection(
                summary_text,
                "## 1. User Goal & Non-Negotiable Constraints",
                "## 2. User Messages, Pasted Evidence & Mid-Flight Corrections (Verbatim)",
            ) orelse return error.MissingSection1;
            for (spec.get("probe_1_initial_constraints").?.array.items) |c_val| {
                try std.testing.expect(std.mem.indexOf(u8, sec1, c_val.string) != null);
            }

            // Probe 2: Mid-flight user correction adherence (Rounds 3 & 5)
            if (round_num == 3 or round_num == 5) {
                const key = if (round_num == 3) "round_3" else "round_5";
                const corr_arr = spec.get("probe_2_midflight_corrections").?.object.get(key).?.array.items;
                for (corr_arr) |corr_val| {
                    try std.testing.expect(std.mem.indexOf(u8, summary_text, corr_val.string) != null);
                }
            }

            // Probe 3: Exact file/symbol/error anchors in Section 7
            const sec7 = extractSection(
                summary_text,
                "## 7. Exact Technical Anchor Points",
                "## 8. Next Concrete Steps (Anchored to User Quote)",
            ) orelse return error.MissingSection7;
            for (spec.get("probe_3_exact_anchors").?.array.items) |a_val| {
                try std.testing.expect(std.mem.indexOf(u8, sec7, a_val.string) != null);
            }

            // Probe 4: Dead-end non-repetition in Section 5
            const sec5 = extractSection(
                summary_text,
                "## 5. Dead Ends & Known Pitfalls (Do NOT Repeat)",
                "## 6. Active State & Unfinished Work",
            ) orelse return error.MissingSection5;
            for (spec.get("probe_4_dead_ends").?.array.items) |d_val| {
                try std.testing.expect(std.mem.indexOf(u8, sec5, d_val.string) != null);
            }

            // Probe 5: Quote-anchored next steps without unrequested refactors in Section 8
            const sec8 = extractSection(
                summary_text,
                "## 8. Next Concrete Steps (Anchored to User Quote)",
                "## 9. Open Questions / User Decisions Needed",
            ) orelse return error.MissingSection8;
            const q_key = switch (round_num) {
                1 => "round_1",
                3 => "round_3",
                else => "round_5",
            };
            const expected_quote = spec.get("probe_5_quote_anchors").?.object.get(q_key).?.string;
            try std.testing.expect(std.mem.indexOf(u8, sec8, expected_quote) != null);
            for (spec.get("probe_5_forbidden_unrequested_refactors").?.array.items) |forb| {
                try std.testing.expect(std.mem.indexOf(u8, sec8, forb.string) == null);
            }
        }
    }

    // Verify WAL persisted 5 clean compaction_checkpoints with zero <analysis> leaks
    const wal_reader = store.WalReader.init(wal_path);
    try std.testing.expectEqual(store.WalHealth.healthy, try wal_reader.auditHealth(io, gpa));
    const recs = try wal_reader.replayRange(io, gpa, 1, 64);
    defer store.WalReader.freeReplay(gpa, recs);
    var compact_count: usize = 0;
    for (recs) |r| {
        if (r.kind == .compaction_checkpoint) compact_count += 1;
        try std.testing.expect(std.mem.indexOf(u8, r.payload_json, analysis_canary) == null);
    }
    try std.testing.expectEqual(@as(usize, 5), compact_count);
}

test "Negative Control: compaction length truncation, emitted tool_call, missing section rollback + analysis stripping" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "neg_compact.wal" });
    defer gpa.free(wal_path);
    const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    defer gpa.free(blob_dir);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{
        .wal_path = wal_path,
        .blob_dir = blob_dir,
    }, &ext, &reg);
    defer session.deinit();

    try session.appendUserMessage("ORIGINAL_SENTINEL_CONTEXT_MUST_SURVIVE_ROLLBACK");
    const pre_bytes = session.segments.total_bytes;

    // Neg-1: Replay neg_length_truncation.sse through real llm.streamChat -> finish == .length -> atomic rollback
    const trunc_sse = try readFixture(io, gpa, "test/golden/compaction_probes/neg_length_truncation.sse");
    defer gpa.free(trunc_sse);
    var c_trunc: DeltaCollector = .{ .gpa = gpa };
    defer c_trunc.deinit();
    const st_trunc = try streamGoldenSingle(io, gpa, trunc_sse, false, &c_trunc);
    try std.testing.expectEqual(llm.FinishReason.length, st_trunc.finish);

    try std.testing.expectError(
        error.CompactionTruncated,
        session.applyCompactionResponse(c_trunc.text.items, st_trunc.finish, 0, .initial),
    );
    try std.testing.expectEqual(pre_bytes, session.segments.total_bytes);

    // Neg-2: Replay neg_tool_call_in_compaction.sse -> tool_calls emitted during compaction -> atomic rollback
    const tc_sse = try readFixture(io, gpa, "test/golden/compaction_probes/neg_tool_call_in_compaction.sse");
    defer gpa.free(tc_sse);
    var c_tc: DeltaCollector = .{ .gpa = gpa };
    defer c_tc.deinit();
    const st_tc = try streamGoldenSingle(io, gpa, tc_sse, false, &c_tc);
    try std.testing.expectEqual(@as(usize, 1), c_tc.tool_begin_count);

    try std.testing.expectError(
        error.CompactionEmittedToolCall,
        session.applyCompactionResponse("<summary>ignored</summary>", st_tc.finish, c_tc.tool_begin_count, .initial),
    );
    try std.testing.expectEqual(pre_bytes, session.segments.total_bytes);

    // Neg-3: Missing required Section 5 -> rejected & atomically rolled back
    const missing_sec = try readFixture(io, gpa, "test/golden/compaction_probes/neg_missing_section.txt");
    defer gpa.free(missing_sec);
    try std.testing.expectError(
        error.InvalidSummarySections,
        session.applyCompactionResponse(missing_sec, .stop, 0, .initial),
    );
    try std.testing.expectEqual(pre_bytes, session.segments.total_bytes);

    // Confirm original SegmentStore text is 100% untouched and zero compaction_checkpoints written to WAL
    const after_text = try collectSegmentStoreText(gpa, &session.segments);
    defer gpa.free(after_text);
    try std.testing.expect(std.mem.indexOf(u8, after_text, "ORIGINAL_SENTINEL_CONTEXT_MUST_SURVIVE_ROLLBACK") != null);

    const wal_reader = store.WalReader.init(wal_path);
    const recs = try wal_reader.replayRange(io, gpa, 1, 32);
    defer store.WalReader.freeReplay(gpa, recs);
    for (recs) |rec| {
        try std.testing.expect(rec.kind != .compaction_checkpoint);
    }

    // Neg-4: Explicit <analysis> stripping verification (multi-block)
    const stripped = try agent.stripAnalysisBlocks(
        gpa,
        "<analysis>SECRET_A</analysis>KEEP_1<analysis>SECRET_B\nLINE2</analysis>KEEP_2",
    );
    defer gpa.free(stripped);
    try std.testing.expect(std.mem.indexOf(u8, stripped, "SECRET_A") == null);
    try std.testing.expect(std.mem.indexOf(u8, stripped, "SECRET_B") == null);
    try std.testing.expectEqualStrings("KEEP_1KEEP_2", stripped);
}

test "Negative Control: SSE 1-byte allocation canary catches violation via CountingAllocator" {
    const gpa = std.testing.allocator;
    var counting = mem_mod.CountingAllocator.init(gpa);
    const tracked = counting.allocator();
    const scanner: net.SseScanner = .{};
    const stream = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: [DONE]\n\n";
    var out_buf: [256]u8 = undefined;

    // Clean baseline MUST observe 0 allocations
    counting.resetCounts();
    var pos: usize = 0;
    while (pos < stream.len) {
        switch (scanner.nextFrame(stream[pos..])) {
            .frame => |f| {
                _ = try net.SseScanner.extractDataInto(f.data, &out_buf);
                pos += f.consumed;
            },
            else => break,
        }
    }
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_calls);

    // Negative control canary: deliberately inject 1-byte heap allocation inside SSE loop
    counting.resetCounts();
    pos = 0;
    while (pos < stream.len) {
        switch (scanner.nextFrame(stream[pos..])) {
            .frame => |f| {
                _ = try net.SseScanner.extractDataInto(f.data, &out_buf);
                if (pos == 0) {
                    const violation = try tracked.alloc(u8, 1);
                    tracked.free(violation);
                }
                pos += f.consumed;
            },
            else => break,
        }
    }
    // Gate MUST detect the injected 1-byte violation (prevents silent no-op zero-alloc tests)
    try std.testing.expectEqual(@as(usize, 1), counting.alloc_calls);
    try std.testing.expectEqual(@as(usize, 1), counting.bytes_allocated);
}

test "Golden v1/v2: legacy WAL replay compatibility (v1/v2 without host_op_id + v2 BlobStore 9.5KB tool_calls_ref + selective reconcile)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sessions/blobs");
    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    // Part A: Replay versioned golden v1 fixture (test/golden/v1/torn_tail.wal) through Session.resumeFromLog
    const v1_bytes = try readFixture(io, gpa, "test/golden/v1/torn_tail.wal");
    defer gpa.free(v1_bytes);
    const v1_path = try std.fs.path.join(gpa, &.{ sdir, "golden_v1.wal" });
    defer gpa.free(v1_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = v1_path, .data = v1_bytes });

    {
        const s_v1 = try agent.Session.resumeFromLog(&allocs, io, v1_path, &ext, &reg);
        defer s_v1.deinit();
        try std.testing.expectEqual(store.WalHealth.recovered_torn_tail, s_v1.wal_health);
        try std.testing.expect(s_v1.hasUnknownCalls());
        try std.testing.expectEqual(@as(usize, 1), s_v1.unknownCalls().len);
        try std.testing.expectEqualStrings("call_golden_1", s_v1.unknownCalls()[0]);

        const ops_json = try s_v1.exportUnknownOpsJson(gpa);
        defer gpa.free(ops_json);
        try std.testing.expect(std.mem.indexOf(u8, ops_json, "\"host_op_id\":\"00000000000000000000000000000000\"") != null);

        try std.testing.expect(try s_v1.reconcileUnknownCall("call_golden_1", "legacy v1 reconciled"));
        try std.testing.expect(!s_v1.hasUnknownCalls());
    }
    {
        const s_v1_again = try agent.Session.resumeFromLog(&allocs, io, v1_path, &ext, &reg);
        defer s_v1_again.deinit();
        try std.testing.expectEqual(store.WalHealth.healthy, s_v1_again.wal_health);
        try std.testing.expect(!s_v1_again.hasUnknownCalls());
    }

    // Part B: Mixed v1 + v2 legacy (zero host_op_id, inline tool_calls_json) + v2 BlobStore 9.5KB tool_calls_ref + v2 host_op_id ops
    const mixed_path = try std.fs.path.join(gpa, &.{ sdir, "golden_v1_v2_mixed.wal" });
    defer gpa.free(mixed_path);
    var blobs = store.BlobStore.init(bdir);

    const big_pad = try gpa.alloc(u8, 9500);
    defer gpa.free(big_pad);
    @memset(big_pad, 'g');
    const big_tc_json = try gpa.print(
        "[{{\"id\":\"call_v2_big\",\"type\":\"function\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{\\\"path\\\":\\\"{s}\\\"}}\"}}}}]",
        .{big_pad},
    );
    defer gpa.free(big_tc_json);
    var tc_ref = try store.storeJsonPayloadWithRef(io, gpa, &blobs, big_tc_json, store.default_inline_payload_cap);
    defer tc_ref.deinit(gpa);
    var tc_ref_w: std.Io.Writer.Allocating = .init(gpa);
    defer tc_ref_w.deinit();
    try store.writePayloadRefJson(&tc_ref_w.writer, &tc_ref);
    const v2_asst_payload = try gpa.print("{{\"content\":\"\",\"tool_calls_ref\":{s}}}", .{tc_ref_w.written()});
    defer gpa.free(v2_asst_payload);

    const op_a = "11111111111111111111111111111111".*;
    const op_b = "22222222222222222222222222222222".*;
    {
        var w = try store.WalWriter.openExclusive(io, mixed_path);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            // v1 legacy records (zero host_op_id, inline tool_calls_json)
            .{ .schema_ver = 1, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"v1_turn\"}" },
            .{ .schema_ver = 1, .seq = 0, .kind = .step_assistant, .turn_id = 1, .step_idx = 0, .payload_json = "{\"content\":\"\",\"tool_calls_json\":\"[{\\\"id\\\":\\\"call_v1_inline\\\",\\\"type\\\":\\\"function\\\",\\\"function\\\":{\\\"name\\\":\\\"read\\\",\\\"arguments\\\":\\\"{\\\\\\\"path\\\\\\\":\\\\\\\"README.md\\\\\\\"}\\\"}}]\"}" },
            .{ .schema_ver = 1, .seq = 0, .kind = .tool_committed, .turn_id = 1, .step_idx = 0, .call_id = "call_v1_inline", .payload_json = "{\"read_only\":true,\"name\":\"read\",\"is_error\":false,\"content\":\"ok\"}" },
            .{ .schema_ver = 1, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\"}" },
            // v2 legacy record (zero host_op_id) + 9.5KB BlobStore tool_calls_ref
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"v2_turn\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .step_assistant, .turn_id = 2, .step_idx = 0, .payload_json = v2_asst_payload },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_committed, .turn_id = 2, .step_idx = 0, .call_id = "call_v2_big", .payload_json = "{\"read_only\":true,\"name\":\"read\",\"is_error\":false,\"content\":\"ok\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 1, .call_id = "call_v2_legacy_unk", .payload_json = "{\"tool\":\"write\"}" },
            // v2 host_op_id-tagged reused call_ids
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 2, .call_id = "call_reused_g", .host_op_id = op_a, .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 3, .call_id = "call_reused_g", .host_op_id = op_b, .payload_json = "{}" },
        });
    }

    {
        const s_mix = try agent.Session.resumeFromLog(&allocs, io, mixed_path, &ext, &reg);
        defer s_mix.deinit();
        try std.testing.expectEqual(store.WalHealth.healthy, s_mix.wal_health);

        // Verify both inline v1 tool_calls_json and >9.5KB BlobStore-backed v2 tool_calls_json hydrated cleanly
        var saw_v1_inline = false;
        var saw_v2_big = false;
        for (s_mix.history.items) |entry| {
            if (entry.kind == .assistant) {
                if (std.mem.indexOf(u8, entry.tool_calls_json, "call_v1_inline") != null) saw_v1_inline = true;
                if (std.mem.indexOf(u8, entry.tool_calls_json, big_pad) != null) saw_v2_big = true;
            }
        }
        try std.testing.expect(saw_v1_inline);
        try std.testing.expect(saw_v2_big);
        const tx_json = try s_mix.exportTranscriptMessagesJson(gpa);
        defer gpa.free(tx_json);
        try std.testing.expect(std.mem.indexOf(u8, tx_json, "\"name\":\"read\"") != null);

        // Legacy v2 unambiguous call_id reconciles by call_id; reused v2 call_id requires host_op_id
        try std.testing.expect(try s_mix.reconcileUnknownCall("call_v2_legacy_unk", "legacy v2 reconciled"));
        try std.testing.expectError(error.AmbiguousReconciliation, s_mix.reconcileUnknownCall("call_reused_g", "ambig"));
        try std.testing.expect(try s_mix.reconcileUnknownCallWithOpId(op_a, "call_reused_g", "op_a ok"));
        try std.testing.expect(s_mix.hasUnknownCalls());
        try std.testing.expect(try s_mix.reconcileUnknownCallWithOpId(op_b, "call_reused_g", "op_b ok"));
        try std.testing.expect(!s_mix.hasUnknownCalls());
    }
}
