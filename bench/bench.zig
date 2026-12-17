//! bench/bench.zig — 可复现微基准（ReleaseFast）：显式分离纯 CPU / fsync 等待、逻辑字节 / Arena 保留容量，并报告 p50 / p95 / p99。

const std = @import("std");
const zbit = @import("zbit");
const mem_mod = zbit.modules.mem;
const store = zbit.modules.store;
const net = zbit.modules.net;
const tools = zbit.modules.tools;
const ext_mod = zbit.modules.ext;
const agent = zbit.modules.agent;
const serve = zbit.modules.serve;
const tui_mod = zbit.modules.tui;

const Percentiles = struct {
    min_ns: u64,
    p50_ns: u64,
    p95_ns: u64,
    p99_ns: u64,
    max_ns: u64,
    mean_ns: u64,
};

fn computePercentiles(samples: []u64) Percentiles {
    if (samples.len == 0) return .{ .min_ns = 0, .p50_ns = 0, .p95_ns = 0, .p99_ns = 0, .max_ns = 0, .mean_ns = 0 };
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    var sum: u128 = 0;
    for (samples) |v| sum += v;
    const n = samples.len;
    return .{
        .min_ns = samples[0],
        .p50_ns = samples[@min(n - 1, (n * 50) / 100)],
        .p95_ns = samples[@min(n - 1, (n * 95) / 100)],
        .p99_ns = samples[@min(n - 1, (n * 99) / 100)],
        .max_ns = samples[n - 1],
        .mean_ns = @intCast(sum / n),
    };
}

fn nsDelta(start: std.Io.Timestamp, end: std.Io.Timestamp) u64 {
    const diff = end.nanoseconds - start.nanoseconds;
    return if (diff > 0) @intCast(diff) else 0;
}

fn nsToUs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1000.0;
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

const SessionListBenchMetrics = struct {
    total_wal_files: usize = 0,
    visible_sessions: usize = 0,
    active_sessions: usize = 0,
    rewound_zero_turn_sessions: usize = 0,
    empty_wal_files: usize = 0,
    total_wal_bytes: usize = 0,
    cold_samples: usize = 0,
    warm_samples: usize = 0,
    modified_one_samples: usize = 0,
    cold_wall: Percentiles = undefined,
    cold_cpu: Percentiles = undefined,
    warm_wall: Percentiles = undefined,
    warm_cpu: Percentiles = undefined,
    modified_one_wall: Percentiles = undefined,
    modified_one_cpu: Percentiles = undefined,
};

const WalReplayBenchMetrics = struct {
    wal_bytes: usize = 0,
    record_count: usize = 0,
    hydrated_messages: usize = 0,
    unknown_calls: usize = 0,
    samples: usize = 0,
    resume_wall: Percentiles = undefined,
    resume_cpu: Percentiles = undefined,
    switch_wall: Percentiles = undefined,
    switch_cpu: Percentiles = undefined,
};

const RpcFrameCaseMetrics = struct {
    frame_bytes: usize = 0,
    chunk_bytes: usize = 16 * 1024,
    samples: usize = 0,
    wall: Percentiles = undefined,
    cpu: Percentiles = undefined,
    mb_per_sec: f64 = 0,
};

const RpcFrameBenchMetrics = struct {
    frame_1mb: RpcFrameCaseMetrics = .{},
    frame_4mb: RpcFrameCaseMetrics = .{},
};

const TuiStreamingMetrics = struct {
    history_turns: usize = 500,
    history_lines: usize = 0,
    delta_samples: usize = 0,
    delta_committed_bumps: usize = 0,
    delta_wall: Percentiles = undefined,
    delta_cpu: Percentiles = undefined,
    newline_samples: usize = 0,
    newline_prefix_bumps: usize = 0,
    newline_wall: Percentiles = undefined,
    newline_cpu: Percentiles = undefined,
    tool_lookup_samples: usize = 0,
    tool_lookup_cpu: Percentiles = undefined,
    unclosed_bracket_bytes: usize = 0,
    unclosed_bracket_cpu: Percentiles = undefined,
};

const BenchReport = struct {
    tui_only: bool = false,
    tui_layout: tui_mod.TuiBenchLayout = .legacy,

    // 1. 1MB (~256K tokens) SegmentStore append + fillIovecs (pure CPU, 0 fsync)
    seg_logical_bytes: usize = 0,
    seg_segments: usize = 0,
    seg_samples: usize = 0,
    seg_wall: Percentiles = undefined,
    seg_cpu: Percentiles = undefined,

    // 2. SseScanner throughput + 0 heap allocations
    sse_payload_bytes: usize = 0,
    sse_frames_per_scan: usize = 0,
    sse_samples: usize = 0,
    sse_heap_allocs: usize = 0,
    sse_wall: Percentiles = undefined,
    sse_cpu: Percentiles = undefined,
    sse_mb_per_sec: f64 = 0,
    sse_frames_per_sec: f64 = 0,

    // 3. 1000-turn ArenaAllocator retain_with_limit stability
    arena_turns: usize = 1000,
    arena_retain_limit_bytes: usize = 4 * 1024 * 1024,
    arena_normal_logical_bytes: usize = 4096,
    arena_spike_logical_bytes: usize = 6 * 1024 * 1024,
    arena_peak_backing_bytes: usize = 0,
    arena_retained_capacity_bytes: usize = 0,
    arena_post_stabilize_allocs: usize = 0,
    arena_turn_cpu: Percentiles = undefined,

    // 4. In-process grep literal scan throughput on src/
    grep_files_scanned: usize = 0,
    grep_total_bytes: usize = 0,
    grep_matches: usize = 0,
    grep_samples: usize = 0,
    grep_wall: Percentiles = undefined,
    grep_cpu: Percentiles = undefined,
    grep_mb_per_sec: f64 = 0,

    // 5. WalWriter.appendFsync latency with explicit CPU vs fsync separation
    wal_samples: usize = 0,
    wal_record_bytes: usize = 0,
    wal_serialize_cpu: Percentiles = undefined,
    wal_append_fsync_wall: Percentiles = undefined,
    wal_append_fsync_cpu: Percentiles = undefined,
    wal_fsync_wait_p50_ns: u64 = 0,
    wal_fsync_wait_p95_ns: u64 = 0,
    wal_fsync_wait_p99_ns: u64 = 0,

    // 6. TUI 80x24 renderFrame scaling (100 & 1000 turns x default & expanded details)
    tui_100_inherit: tui_mod.TuiBenchMetrics = undefined,
    tui_100_expanded: tui_mod.TuiBenchMetrics = undefined,
    tui_1000_inherit: tui_mod.TuiBenchMetrics = undefined,
    tui_1000_expanded: tui_mod.TuiBenchMetrics = undefined,

    // 7. TUI streaming-delta / newline incremental rebuild & inline O(L) guard
    tui_streaming: TuiStreamingMetrics = .{},

    // 8. Workspace session listing baseline (100 WALs: cold / warm / 1-modified)
    session_list_bench: SessionListBenchMetrics = .{},

    // 9. ~1 MiB realistic WAL replay baseline (resumeFromLog + switchToWal)
    wal_replay_bench: WalReplayBenchMetrics = .{},

    // 10. serve.Client JSON-RPC line framing baseline (1 MiB & 4 MiB in 16 KiB chunks)
    rpc_frame_bench: RpcFrameBenchMetrics = .{},
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len >= 2 and std.mem.eql(u8, args[1], "--internal-sandbox")) {
        const code = tools.runInternalSandboxLauncher(io, gpa, args[2..], init.environ_map);
        std.process.exit(code);
    }

    var json_mode = false;
    var tui_only = false;
    var tools_bench = false;
    var tui_layout: tui_mod.TuiBenchLayout = .legacy;
    var tui_metrics = false;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--tui-metrics")) tui_metrics = true;
        if (std.mem.eql(u8, a, "--json")) json_mode = true;
        if (std.mem.eql(u8, a, "--tui-only")) tui_only = true;
        if (std.mem.eql(u8, a, "--tools-bench")) tools_bench = true;
        if (std.mem.eql(u8, a, "--tui-focus")) tui_layout = .focus;
        if (std.mem.eql(u8, a, "--tui-settings")) tui_layout = .settings;
    }

    if (tools_bench) {
        var out_buf: [8192]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(io, &out_buf);
        try runToolsBench(io, gpa, &stdout.interface);
        try stdout.interface.flush();
        return;
    }

    if (tui_metrics) {
        var mbuf: [8192]u8 = undefined;
        var mout = std.Io.File.stdout().writer(io, &mbuf);
        try runTuiMetrics(io, gpa, &mout.interface, json_mode);
        try mout.interface.flush();
        return;
    }
    if (tui_layout != .legacy) tui_only = true;
    var report: BenchReport = .{ .tui_only = tui_only, .tui_layout = tui_layout };
    if (!tui_only) {
        try benchSegmentStore1MB(io, gpa, &report);
        try benchSseScannerZeroAlloc(io, gpa, &report);
        try benchArena1000Turns(io, gpa, &report);
        try benchInProcessGrep(io, gpa, &report);
        try benchWalAppendFsync(io, gpa, &report);
        try benchSessionList(io, gpa, &report);
        try benchWalReplay(io, gpa, &report);
        try benchRpcFraming(io, gpa, &report);
    }
    try benchTuiRenderFrames(io, gpa, &report);
    try benchTuiStreamingDeltas(io, gpa, &report);

    var out_buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    if (json_mode) {
        try printJsonReport(&stdout.interface, &report);
    } else {
        try printHumanReport(&stdout.interface, &report);
    }
    try stdout.interface.flush();
}

fn benchSegmentStore1MB(io: std.Io, gpa: std.mem.Allocator, report: *BenchReport) !void {
    // Explicit methodology:
    // 256K tokens ~= 1,048,576 bytes (256 messages x 4,096B pure text, 0 attachments, fsync=excluded).
    const base_msgs: usize = 256;
    const msg_len: usize = 4096;
    const warmup_iters: usize = 10;
    const sample_iters: usize = 200;

    const msg_hdr = ",{\"role\":\"user\",\"content\":\"msg_";
    var msg_buf: [msg_len]u8 = undefined;
    @memset(&msg_buf, 'a');
    @memcpy(msg_buf[0..msg_hdr.len], msg_hdr);
    @memcpy(msg_buf[msg_len - 2 ..], "\"}");

    var seg_store = mem_mod.SegmentStore.init();
    defer seg_store.deinit(gpa);

    for (0..base_msgs) |_| {
        _ = try seg_store.append(gpa, &msg_buf);
    }

    var wall_samples: [sample_iters]u64 = undefined;
    var cpu_samples: [sample_iters]u64 = undefined;
    var iovecs: [32]std.posix.iovec_const = undefined;
    var sink_len: usize = 0;

    for (0..warmup_iters + sample_iters) |iter| {
        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);

        _ = try seg_store.append(gpa, &msg_buf);
        const n = seg_store.fillIovecs(&iovecs);
        var total: usize = 0;
        for (iovecs[0..n]) |v| total += v.len;
        std.mem.doNotOptimizeAway(total);
        sink_len = total;

        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);

        if (iter >= warmup_iters) {
            const idx = iter - warmup_iters;
            wall_samples[idx] = nsDelta(w0, w1);
            cpu_samples[idx] = nsDelta(c0, c1);
        }
    }

    report.seg_logical_bytes = sink_len;
    report.seg_segments = seg_store.segs.items.len;
    report.seg_samples = sample_iters;
    report.seg_wall = computePercentiles(&wall_samples);
    report.seg_cpu = computePercentiles(&cpu_samples);
}

fn benchSseScannerZeroAlloc(io: std.Io, gpa: std.mem.Allocator, report: *BenchReport) !void {
    const sample_chunk =
        ": keepalive\r\n\r\n" ++
        "data: {\"id\":\"chatcmpl-bench\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"checking\",\"content\":\"hello world \"}}]}\r\n\r\n" ++
        "data: {\"id\":\"chatcmpl-bench\",\"choices\":[{\"index\":0,\"delta\":\n" ++
        "data: {\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"path\\\":\\\"src/mem.zig\\\"}\"}}]}}]}\n\n";

    // Build ~1 MiB SSE payload outside timed/counting loop
    const target_bytes: usize = 1024 * 1024;
    var payload_w: std.Io.Writer.Allocating = .init(gpa);
    defer payload_w.deinit();
    while (payload_w.written().len + sample_chunk.len <= target_bytes) {
        try payload_w.writer.writeAll(sample_chunk);
    }
    try payload_w.writer.writeAll("data: [DONE]\n\n");
    const payload = payload_w.written();

    var counting = mem_mod.CountingAllocator.init(gpa);
    _ = counting.allocator();
    counting.resetCounts();

    const warmup_iters: usize = 5;
    const sample_iters: usize = 50;
    var wall_samples: [sample_iters]u64 = undefined;
    var cpu_samples: [sample_iters]u64 = undefined;

    const scanner: net.SseScanner = .{};
    var data_buf: [8192]u8 = undefined;
    var frames_per_scan: usize = 0;

    for (0..warmup_iters + sample_iters) |iter| {
        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);

        var pos: usize = 0;
        var frames: usize = 0;
        var data_bytes: usize = 0;
        while (pos < payload.len) {
            switch (scanner.nextFrame(payload[pos..])) {
                .frame => |f| {
                    const extracted = try net.SseScanner.extractDataInto(f.data, &data_buf);
                    data_bytes += extracted.len;
                    frames += 1;
                    pos += f.consumed;
                },
                .need_more, .eof, .too_large, .protocol_err => break,
            }
        }
        std.mem.doNotOptimizeAway(data_bytes);

        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);

        frames_per_scan = frames;
        if (iter >= warmup_iters) {
            const idx = iter - warmup_iters;
            wall_samples[idx] = nsDelta(w0, w1);
            cpu_samples[idx] = nsDelta(c0, c1);
        }
    }

    const total_heap_ops = counting.alloc_calls + counting.resize_calls + counting.remap_calls;
    if (total_heap_ops != 0) return error.SseHotLoopAllocated;

    const wall_p = computePercentiles(&wall_samples);
    const p50_sec = @max(1e-9, @as(f64, @floatFromInt(wall_p.p50_ns)) / 1e9);

    report.sse_payload_bytes = payload.len;
    report.sse_frames_per_scan = frames_per_scan;
    report.sse_samples = sample_iters;
    report.sse_heap_allocs = total_heap_ops;
    report.sse_wall = wall_p;
    report.sse_cpu = computePercentiles(&cpu_samples);
    report.sse_mb_per_sec = (@as(f64, @floatFromInt(payload.len)) / (1024.0 * 1024.0)) / p50_sec;
    report.sse_frames_per_sec = @as(f64, @floatFromInt(frames_per_scan)) / p50_sec;
}

fn benchArena1000Turns(io: std.Io, gpa: std.mem.Allocator, report: *BenchReport) !void {
    const total_turns: usize = 1000;
    const retain_limit: usize = 4 * 1024 * 1024;
    const normal_logical: usize = 4096;
    const spike_logical: usize = 6 * 1024 * 1024;

    var counting = mem_mod.CountingAllocator.init(gpa);
    const allocs = mem_mod.Allocators.init(counting.allocator());
    const arena = try allocs.createPinnedArena();
    defer allocs.destroyPinnedArena(arena);

    const l2 = arena.allocator();
    var turn_cpu_samples: [total_turns]u64 = undefined;
    var peak_backing: usize = 0;

    for (0..total_turns) |turn| {
        const c0 = std.Io.Clock.cpu_thread.now(io);
        const buf = try l2.alloc(u8, normal_logical);
        buf[0] = @truncate(turn);
        buf[normal_logical - 1] = @truncate(turn ^ 0x5a);
        if (turn == 500) {
            const spike = try l2.alloc(u8, spike_logical);
            spike[0] = 1;
            spike[spike.len - 1] = 2;
        }
        if (counting.live_bytes > peak_backing) peak_backing = counting.live_bytes;
        _ = arena.reset(.{ .retain_with_limit = retain_limit });
        const c1 = std.Io.Clock.cpu_thread.now(io);
        turn_cpu_samples[turn] = nsDelta(c0, c1);

        if (turn == 501) counting.resetCounts();
    }

    const post_allocs = counting.alloc_calls;
    if (post_allocs != 0) return error.ArenaUnstableAfterStabilization;

    report.arena_turns = total_turns;
    report.arena_retain_limit_bytes = retain_limit;
    report.arena_normal_logical_bytes = normal_logical;
    report.arena_spike_logical_bytes = spike_logical;
    report.arena_peak_backing_bytes = peak_backing;
    report.arena_retained_capacity_bytes = counting.live_bytes;
    report.arena_post_stabilize_allocs = post_allocs;
    report.arena_turn_cpu = computePercentiles(&turn_cpu_samples);
}

fn benchInProcessGrep(io: std.Io, gpa: std.mem.Allocator, report: *BenchReport) !void {
    // Compute exact total bytes recursively in src/ for MB/s reporting
    var src_files: usize = 0;
    var src_bytes: usize = 0;
    {
        var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind == .file) {
                src_files += 1;
                const st = try entry.dir.statFile(io, entry.basename, .{});
                src_bytes += @intCast(st.size);
            }
        }
    }

    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = tools.JobManager.init(gpa, io);
    defer jobs.deinit();

    const allocs = mem_mod.Allocators.init(gpa);
    const l2_arena = try allocs.createPinnedArena();
    defer allocs.destroyPinnedArena(l2_arena);

    const warmup_iters: usize = 5;
    const sample_iters: usize = 30;
    var wall_samples: [sample_iters]u64 = undefined;
    var cpu_samples: [sample_iters]u64 = undefined;
    var match_lines: usize = 0;

    for (0..warmup_iters + sample_iters) |iter| {
        _ = l2_arena.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });
        var sched = tools.Scheduler.init(l2_arena.allocator(), io, &jobs, &reg, null, null);

        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);

        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "bench_grep",
            .name = "grep",
            .args_json = "{\"pattern\":\"pub const\",\"path\":\"src\",\"max_results\":1000}",
        });
        const results = try sched.joinAll();

        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);

        if (results.len != 1 or results[0].is_error) return error.GrepBenchFailed;
        var count: usize = 0;
        for (results[0].content) |ch| {
            if (ch == '\n') count += 1;
        }
        match_lines = count;

        if (iter >= warmup_iters) {
            const idx = iter - warmup_iters;
            wall_samples[idx] = nsDelta(w0, w1);
            cpu_samples[idx] = nsDelta(c0, c1);
        }
    }

    const wall_p = computePercentiles(&wall_samples);
    const p50_sec = @max(1e-9, @as(f64, @floatFromInt(wall_p.p50_ns)) / 1e9);

    report.grep_files_scanned = src_files;
    report.grep_total_bytes = src_bytes;
    report.grep_matches = match_lines;
    report.grep_samples = sample_iters;
    report.grep_wall = wall_p;
    report.grep_cpu = computePercentiles(&cpu_samples);
    report.grep_mb_per_sec = (@as(f64, @floatFromInt(src_bytes)) / (1024.0 * 1024.0)) / p50_sec;
}

fn benchWalAppendFsync(io: std.Io, gpa: std.mem.Allocator, report: *BenchReport) !void {
    const tmp_dir = ".zig-cache/bench-wal-tmp";
    const wal_path = ".zig-cache/bench-wal-tmp/bench.wal";
    std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    const sample_iters: usize = 40;
    const warmup_iters: usize = 5;

    // Part A: Pure serialize + CRC32 CPU baseline (no file write, no fsync)
    var ser_cpu_samples: [sample_iters]u64 = undefined;
    var record_bytes: usize = 0;
    const payload_json = "{\"tool\":\"edit\",\"path\":\"src/store.zig\",\"bytes\":4096}";
    for (0..warmup_iters + sample_iters) |iter| {
        const c0 = std.Io.Clock.cpu_thread.now(io);
        var body_w: std.Io.Writer.Allocating = .init(gpa);
        defer body_w.deinit();
        try body_w.writer.print(
            "{{\"schema_ver\":1,\"seq\":{d},\"branch_generation\":0,\"kind\":\"tool_dispatched\",\"turn_id\":1,\"step_idx\":0,\"attempt_id\":1,\"call_id\":\"call_bench_{d}\",\"payload\":{s}}}",
            .{ iter + 1, iter + 1, payload_json },
        );
        const body = body_w.written();
        const crc = std.hash.Crc32.hash(body);
        var line_w: std.Io.Writer.Allocating = .init(gpa);
        defer line_w.deinit();
        try line_w.writer.print("{x:0>8}|{s}\n", .{ crc, body });
        record_bytes = line_w.written().len;
        std.mem.doNotOptimizeAway(crc);
        const c1 = std.Io.Clock.cpu_thread.now(io);

        if (iter >= warmup_iters) {
            ser_cpu_samples[iter - warmup_iters] = nsDelta(c0, c1);
        }
    }

    // Part B: Full WalWriter.appendFsync (serialize + write + real fsync)
    var writer = try store.WalWriter.open(io, wal_path);
    defer writer.deinit(io);

    var wall_samples: [sample_iters]u64 = undefined;
    var cpu_samples: [sample_iters]u64 = undefined;
    for (0..warmup_iters + sample_iters) |iter| {
        var cid_buf: [32]u8 = undefined;
        const cid = try std.fmt.bufPrint(&cid_buf, "call_bench_{d}", .{iter + 1});

        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        _ = try writer.appendFsync(io, gpa, .{
            .seq = 0,
            .kind = .tool_dispatched,
            .turn_id = 1,
            .step_idx = 0,
            .attempt_id = 1,
            .call_id = cid,
            .payload_json = payload_json,
        });
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);

        if (iter >= warmup_iters) {
            const idx = iter - warmup_iters;
            wall_samples[idx] = nsDelta(w0, w1);
            cpu_samples[idx] = nsDelta(c0, c1);
        }
    }

    const wall_p = computePercentiles(&wall_samples);
    const cpu_p = computePercentiles(&cpu_samples);

    report.wal_samples = sample_iters;
    report.wal_record_bytes = record_bytes;
    report.wal_serialize_cpu = computePercentiles(&ser_cpu_samples);
    report.wal_append_fsync_wall = wall_p;
    report.wal_append_fsync_cpu = cpu_p;
    report.wal_fsync_wait_p50_ns = wall_p.p50_ns -| cpu_p.p50_ns;
    report.wal_fsync_wait_p95_ns = wall_p.p95_ns -| cpu_p.p95_ns;
    report.wal_fsync_wait_p99_ns = wall_p.p99_ns -| cpu_p.p99_ns;
}

fn appendBenchWalLine(
    gpa: std.mem.Allocator,
    out: *std.Io.Writer.Allocating,
    seq: u64,
    branch_gen: u32,
    kind: []const u8,
    turn_id: u64,
    step_idx: u32,
    call_id: []const u8,
    payload_json: []const u8,
) !void {
    var body_w: std.Io.Writer.Allocating = .init(gpa);
    defer body_w.deinit();
    try body_w.writer.print(
        "{{\"schema_ver\":1,\"seq\":{d},\"branch_generation\":{d},\"kind\":\"{s}\",\"turn_id\":{d},\"step_idx\":{d},\"attempt_id\":1,\"call_id\":\"{s}\",\"payload\":{s}}}",
        .{ seq, branch_gen, kind, turn_id, step_idx, call_id, payload_json },
    );
    const body = body_w.written();
    const crc = std.hash.Crc32.hash(body);
    try out.writer.print("{x:0>8}|{s}\n", .{ crc, body });
}

fn benchSessionList(io: std.Io, gpa: std.mem.Allocator, report: *BenchReport) !void {
    const tmp_dir = ".zig-cache/bench-session-list-tmp";
    std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);

    var dir = try std.Io.Dir.cwd().openDir(io, tmp_dir, .{ .iterate = true });
    defer dir.close(io);

    const active_count: usize = 80;
    const rewound_count: usize = 10;
    const empty_count: usize = 10;
    const total_files: usize = active_count + rewound_count + empty_count;
    const expected_visible: usize = active_count + rewound_count;

    // Reusable ~1.2 KiB realistic tool output snippet so each multi-turn WAL is ~14-18 KiB.
    var snippet_buf: [1024]u8 = undefined;
    @memset(&snippet_buf, 'x');
    const tool_payload = try gpa.print(
        "{{\"name\":\"read\",\"args_summary\":\"src/store.zig:1-80\",\"content\":\"{s}\",\"is_error\":false}}",
        .{&snippet_buf},
    );
    defer gpa.free(tool_payload);
    const assistant_payload = "{\"content\":\"Inspected WAL records and verified CRC framing integrity across turns.\"}";

    var total_wal_bytes: usize = 0;
    var first_wal_next_seq: u64 = 1;
    var first_wal_next_turn: u64 = 1;

    var buf_w: std.Io.Writer.Allocating = .init(gpa);
    defer buf_w.deinit();

    // 1. 80 active multi-turn sessions (~15 KiB each)
    for (0..active_count) |idx| {
        buf_w.clearRetainingCapacity();
        const turns: usize = 8 + (idx % 4);
        var seq: u64 = 1;
        for (1..turns + 1) |t| {
            var pbuf: [128]u8 = undefined;
            const prompt_payload = try std.fmt.bufPrint(&pbuf, "{{\"prompt\":\"Bench session {d} turn {d}: audit WAL replay and index\"}}", .{ idx, t });
            try appendBenchWalLine(gpa, &buf_w, seq, 0, "turn_accepted", t, 0, "", prompt_payload);
            seq += 1;
            var cid_buf: [32]u8 = undefined;
            const cid = try std.fmt.bufPrint(&cid_buf, "c_{d}_{d}", .{ idx, t });
            try appendBenchWalLine(gpa, &buf_w, seq, 0, "tool_dispatched", t, 0, cid, "{\"name\":\"read\"}");
            seq += 1;
            try appendBenchWalLine(gpa, &buf_w, seq, 0, "tool_committed", t, 0, cid, tool_payload);
            seq += 1;
            try appendBenchWalLine(gpa, &buf_w, seq, 0, "step_assistant", t, 1, "", assistant_payload);
            seq += 1;
            try appendBenchWalLine(gpa, &buf_w, seq, 0, "turn_end", t, 1, "", "{}");
            seq += 1;
        }
        var fname_buf: [64]u8 = undefined;
        const fname = try std.fmt.bufPrint(&fname_buf, "s_{d}_{d:0>3}.wal", .{ 1700000000 + idx, idx });
        try dir.writeFile(io, .{ .sub_path = fname, .data = buf_w.written() });
        total_wal_bytes += buf_w.written().len;
        if (idx == 0) {
            first_wal_next_seq = seq;
            first_wal_next_turn = turns + 1;
        }
    }

    // 2. 10 zero-turn rewound sessions (~14 KiB each, visible with turns=0)
    for (0..rewound_count) |ridx| {
        buf_w.clearRetainingCapacity();
        const idx = active_count + ridx;
        var seq: u64 = 1;
        for (1..9) |t| {
            var pbuf: [128]u8 = undefined;
            const prompt_payload = try std.fmt.bufPrint(&pbuf, "{{\"prompt\":\"Rewound session {d} turn {d}: branch fork baseline\"}}", .{ idx, t });
            try appendBenchWalLine(gpa, &buf_w, seq, 0, "turn_accepted", t, 0, "", prompt_payload);
            seq += 1;
            var cid_buf: [32]u8 = undefined;
            const cid = try std.fmt.bufPrint(&cid_buf, "r_{d}_{d}", .{ idx, t });
            try appendBenchWalLine(gpa, &buf_w, seq, 0, "tool_committed", t, 0, cid, tool_payload);
            seq += 1;
            try appendBenchWalLine(gpa, &buf_w, seq, 0, "turn_end", t, 0, "", "{}");
            seq += 1;
        }
        try appendBenchWalLine(gpa, &buf_w, seq, 1, "branch_fork", 0, 0, "", "{\"from_turn\":0}");
        var fname_buf: [64]u8 = undefined;
        const fname = try std.fmt.bufPrint(&fname_buf, "s_{d}_{d:0>3}.wal", .{ 1700000000 + idx, idx });
        try dir.writeFile(io, .{ .sub_path = fname, .data = buf_w.written() });
        total_wal_bytes += buf_w.written().len;
    }

    // 3. 10 empty WALs (0 bytes, skipped by listSessionsInDir)
    for (0..empty_count) |eidx| {
        const idx = active_count + rewound_count + eidx;
        var fname_buf: [64]u8 = undefined;
        const fname = try std.fmt.bufPrint(&fname_buf, "s_{d}_{d:0>3}.wal", .{ 1700000000 + idx, idx });
        try dir.writeFile(io, .{ .sub_path = fname, .data = "" });
    }

    // Cold listing: clear any advisory index before each sample.
    const cold_samples: usize = 5;
    var cold_wall: [cold_samples]u64 = undefined;
    var cold_cpu: [cold_samples]u64 = undefined;
    for (0..cold_samples) |i| {
        dir.deleteFile(io, "sessions_index.json") catch {};
        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        const found = try store.listSessionsInDir(io, gpa, tmp_dir);
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);
        defer store.freeSessionSummaries(gpa, found);
        if (found.len != expected_visible) return error.SessionListBenchCountMismatch;
        cold_wall[i] = nsDelta(w0, w1);
        cold_cpu[i] = nsDelta(c0, c1);
    }

    // Warm repeated listing (index preserved if present).
    {
        const warm_init = try store.listSessionsInDir(io, gpa, tmp_dir);
        store.freeSessionSummaries(gpa, warm_init);
    }
    const warm_samples: usize = 10;
    var warm_wall: [warm_samples]u64 = undefined;
    var warm_cpu: [warm_samples]u64 = undefined;
    for (0..warm_samples) |i| {
        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        const found = try store.listSessionsInDir(io, gpa, tmp_dir);
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);
        defer store.freeSessionSummaries(gpa, found);
        if (found.len != expected_visible) return error.SessionListBenchCountMismatch;
        warm_wall[i] = nsDelta(w0, w1);
        warm_cpu[i] = nsDelta(c0, c1);
    }

    // 1-modified-WAL listing: append one valid turn record to s_1700000000_000.wal before each sample.
    const mod_samples: usize = 5;
    var mod_wall: [mod_samples]u64 = undefined;
    var mod_cpu: [mod_samples]u64 = undefined;
    for (0..mod_samples) |i| {
        buf_w.clearRetainingCapacity();
        var pbuf: [96]u8 = undefined;
        const prompt_payload = try std.fmt.bufPrint(&pbuf, "{{\"prompt\":\"Incremental WAL update {d}\"}}", .{i + 1});
        try appendBenchWalLine(gpa, &buf_w, first_wal_next_seq, 0, "turn_accepted", first_wal_next_turn, 0, "", prompt_payload);
        first_wal_next_seq += 1;
        first_wal_next_turn += 1;

        var f = try dir.openFile(io, "s_1700000000_000.wal", .{ .mode = .read_write });
        defer f.close(io);
        const end_off = try f.length(io);
        try f.writePositionalAll(io, buf_w.written(), end_off);

        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        const found = try store.listSessionsInDir(io, gpa, tmp_dir);
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);
        defer store.freeSessionSummaries(gpa, found);
        if (found.len != expected_visible) return error.SessionListBenchCountMismatch;
        mod_wall[i] = nsDelta(w0, w1);
        mod_cpu[i] = nsDelta(c0, c1);
    }

    report.session_list_bench = .{
        .total_wal_files = total_files,
        .visible_sessions = expected_visible,
        .active_sessions = active_count,
        .rewound_zero_turn_sessions = rewound_count,
        .empty_wal_files = empty_count,
        .total_wal_bytes = total_wal_bytes,
        .cold_samples = cold_samples,
        .warm_samples = warm_samples,
        .modified_one_samples = mod_samples,
        .cold_wall = computePercentiles(&cold_wall),
        .cold_cpu = computePercentiles(&cold_cpu),
        .warm_wall = computePercentiles(&warm_wall),
        .warm_cpu = computePercentiles(&warm_cpu),
        .modified_one_wall = computePercentiles(&mod_wall),
        .modified_one_cpu = computePercentiles(&mod_cpu),
    };
}

fn benchWalReplay(io: std.Io, gpa: std.mem.Allocator, report: *BenchReport) !void {
    const tmp_dir = ".zig-cache/bench-wal-replay-tmp";
    const wal_path = ".zig-cache/bench-wal-replay-tmp/replay_1mb.wal";
    const dummy_wal_path = ".zig-cache/bench-wal-replay-tmp/dummy.wal";
    std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);

    // Build a realistic ~1 MiB WAL with turns, tool dispatches/commits, branch fork + restore, and an unresolved unknown_call.
    var content_buf: [3584]u8 = undefined;
    @memset(&content_buf, 'm');
    const tool_commit_payload = try gpa.print(
        "{{\"name\":\"read\",\"args_summary\":\"src/agent.zig:1-120\",\"content\":\"{s}\",\"is_error\":false}}",
        .{&content_buf},
    );
    defer gpa.free(tool_commit_payload);

    var wal_w: std.Io.Writer.Allocating = .init(gpa);
    defer wal_w.deinit();

    var seq: u64 = 1;
    var branch_gen: u32 = 0;
    var turn_id: u64 = 1;
    var restore_target_seq: u64 = 0;
    var forked = false;
    var restored = false;

    const target_bytes: usize = 1024 * 1024;
    while (wal_w.written().len < target_bytes) {
        var pbuf: [128]u8 = undefined;
        const prompt_payload = try std.fmt.bufPrint(&pbuf, "{{\"prompt\":\"Turn {d}: inspect storage pipeline and replay state\"}}", .{turn_id});
        try appendBenchWalLine(gpa, &wal_w, seq, branch_gen, "turn_accepted", turn_id, 0, "", prompt_payload);
        seq += 1;

        var cid_buf: [32]u8 = undefined;
        const cid = try std.fmt.bufPrint(&cid_buf, "call_replay_{d}", .{seq});
        var tc_buf: [256]u8 = undefined;
        const step_payload = try std.fmt.bufPrint(
            &tc_buf,
            "{{\"content\":\"Checking file chunk for turn {d}.\",\"tool_calls_json\":\"[{{\\\"id\\\":\\\"{s}\\\",\\\"name\\\":\\\"read\\\",\\\"arguments\\\":\\\"{{\\\\\\\"path\\\\\\\":\\\\\\\"src/agent.zig\\\\\\\"}}\\\"}}]\"}}",
            .{ turn_id, cid },
        );
        try appendBenchWalLine(gpa, &wal_w, seq, branch_gen, "step_assistant", turn_id, 0, "", step_payload);
        seq += 1;

        try appendBenchWalLine(gpa, &wal_w, seq, branch_gen, "tool_dispatched", turn_id, 0, cid, "{\"name\":\"read\"}");
        seq += 1;

        try appendBenchWalLine(gpa, &wal_w, seq, branch_gen, "tool_committed", turn_id, 0, cid, tool_commit_payload);
        seq += 1;

        try appendBenchWalLine(gpa, &wal_w, seq, branch_gen, "step_assistant", turn_id, 1, "", "{\"content\":\"Verified chunk and summarized delta.\"}");
        seq += 1;

        try appendBenchWalLine(gpa, &wal_w, seq, branch_gen, "turn_end", turn_id, 1, "", "{}");
        const turn_end_seq = seq;
        seq += 1;

        if (!forked and turn_id == 40) {
            restore_target_seq = turn_end_seq;
            branch_gen = 1;
            try appendBenchWalLine(gpa, &wal_w, seq, branch_gen, "branch_fork", 35, 0, "", "{\"from_turn\":35}");
            seq += 1;
            forked = true;
            turn_id = 36;
            continue;
        }
        if (forked and !restored and turn_id == 40) {
            branch_gen = 2;
            var rb_buf: [64]u8 = undefined;
            const rb_payload = try std.fmt.bufPrint(&rb_buf, "{{\"target_seq\":{d}}}", .{restore_target_seq});
            try appendBenchWalLine(gpa, &wal_w, seq, branch_gen, "branch_restore", 40, 0, "", rb_payload);
            seq += 1;
            restored = true;
        }

        turn_id += 1;
    }

    // Append one unresolved tool_dispatched at tail so unknown_calls path is exercised.
    try appendBenchWalLine(gpa, &wal_w, seq, branch_gen, "turn_accepted", turn_id, 0, "", "{\"prompt\":\"Pending tool call before crash\"}");
    seq += 1;
    try appendBenchWalLine(gpa, &wal_w, seq, branch_gen, "tool_dispatched", turn_id, 0, "call_unresolved_bench", "{\"name\":\"bash\",\"args_summary\":\"echo ok\"}");
    const total_records: usize = @intCast(seq);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wal_path, .data = wal_w.written() });

    // Create a minimal non-empty anchor WAL for switchToWal iterations.
    var dummy_w: std.Io.Writer.Allocating = .init(gpa);
    defer dummy_w.deinit();
    try appendBenchWalLine(gpa, &dummy_w, 1, 0, "turn_accepted", 1, 0, "", "{\"prompt\":\"dummy anchor\"}");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dummy_wal_path, .data = dummy_w.written() });

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, tmp_dir, .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const warmup_iters: usize = 1;
    const sample_iters: usize = 8;

    // Part A: Session.resumeFromLog
    var resume_wall: [sample_iters]u64 = undefined;
    var resume_cpu: [sample_iters]u64 = undefined;
    var hydrated_messages: usize = 0;
    var unknown_calls: usize = 0;

    for (0..warmup_iters + sample_iters) |iter| {
        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        const sess = try agent.Session.resumeFromLog(&allocs, io, wal_path, &ext, &reg);
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);

        hydrated_messages = sess.history.items.len;
        unknown_calls = sess.unknown_calls.items.len;
        sess.deinit();

        if (hydrated_messages == 0 or unknown_calls != 1) return error.WalReplayBenchInvalidState;
        if (iter >= warmup_iters) {
            const idx = iter - warmup_iters;
            resume_wall[idx] = nsDelta(w0, w1);
            resume_cpu[idx] = nsDelta(c0, c1);
        }
    }

    // Part B: Session.switchToWal
    var switch_wall: [sample_iters]u64 = undefined;
    var switch_cpu: [sample_iters]u64 = undefined;
    const sw_sess = try agent.Session.resumeFromLog(&allocs, io, dummy_wal_path, &ext, &reg);
    defer sw_sess.deinit();

    for (0..warmup_iters + sample_iters) |iter| {
        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        try sw_sess.switchToWal(wal_path);
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);

        if (sw_sess.history.items.len != hydrated_messages or sw_sess.unknown_calls.items.len != 1) {
            return error.WalReplayBenchInvalidState;
        }
        try sw_sess.switchToWal(dummy_wal_path);

        if (iter >= warmup_iters) {
            const idx = iter - warmup_iters;
            switch_wall[idx] = nsDelta(w0, w1);
            switch_cpu[idx] = nsDelta(c0, c1);
        }
    }

    report.wal_replay_bench = .{
        .wal_bytes = wal_w.written().len,
        .record_count = total_records,
        .hydrated_messages = hydrated_messages,
        .unknown_calls = unknown_calls,
        .samples = sample_iters,
        .resume_wall = computePercentiles(&resume_wall),
        .resume_cpu = computePercentiles(&resume_cpu),
        .switch_wall = computePercentiles(&switch_wall),
        .switch_cpu = computePercentiles(&switch_cpu),
    };
}

fn buildRpcTranscriptFrame(gpa: std.mem.Allocator, total_bytes: usize) ![]u8 {
    const prefix = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"messages\":[{\"role\":\"assistant\",\"content\":\"";
    const suffix = "\"}]}}\n";
    if (total_bytes <= prefix.len + suffix.len) return error.InvalidFrameSize;
    const buf = try gpa.alloc(u8, total_bytes);
    @memcpy(buf[0..prefix.len], prefix);
    @memset(buf[prefix.len .. total_bytes - suffix.len], 'a');
    @memcpy(buf[total_bytes - suffix.len ..], suffix);
    return buf;
}

fn runRpcFrameCase(io: std.Io, gpa: std.mem.Allocator, frame_bytes: usize, sample_iters: usize) !RpcFrameCaseMetrics {
    const chunk_bytes: usize = 16 * 1024;
    const frame = try buildRpcTranscriptFrame(gpa, frame_bytes);
    defer gpa.free(frame);

    const WriterCtx = struct {
        io: std.Io,
        file: std.Io.File,
        data: []const u8,
        chunk_bytes: usize,
        err: ?anyerror = null,

        fn run(ctx: *@This()) void {
            defer ctx.file.close(ctx.io);
            var off: usize = 0;
            while (off < ctx.data.len) {
                const end = @min(ctx.data.len, off + ctx.chunk_bytes);
                ctx.file.writeStreamingAll(ctx.io, ctx.data[off..end]) catch |e| {
                    ctx.err = e;
                    return;
                };
                off = end;
            }
        }
    };

    const warmup_iters: usize = 1;
    const wall_samples = try gpa.alloc(u64, sample_iters);
    defer gpa.free(wall_samples);
    const cpu_samples = try gpa.alloc(u64, sample_iters);
    defer gpa.free(cpu_samples);

    for (0..warmup_iters + sample_iters) |iter| {
        const pair = try net.UnixSocketPair.create();
        var client = serve.Client.connectFd(gpa, io, pair.client_fd);
        defer client.deinit();

        var writer_ctx: WriterCtx = .{
            .io = io,
            .file = pair.serverFile(),
            .data = frame,
            .chunk_bytes = chunk_bytes,
        };
        var group: std.Io.Group = .init;
        try group.concurrent(io, WriterCtx.run, .{&writer_ctx});

        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        const msg = (try client.pollMessage()) orelse return error.RpcBenchUnexpectedEof;
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);
        defer client.freeMessage(msg);

        try group.await(io);
        if (writer_ctx.err) |we| return we;
        if (msg.raw_json.len != frame.len - 1) return error.RpcBenchLengthMismatch;

        if (iter >= warmup_iters) {
            const idx = iter - warmup_iters;
            wall_samples[idx] = nsDelta(w0, w1);
            cpu_samples[idx] = nsDelta(c0, c1);
        }
    }

    const wall_p = computePercentiles(wall_samples);
    const p50_sec = @max(1e-9, @as(f64, @floatFromInt(wall_p.p50_ns)) / 1e9);
    return .{
        .frame_bytes = frame_bytes,
        .chunk_bytes = chunk_bytes,
        .samples = sample_iters,
        .wall = wall_p,
        .cpu = computePercentiles(cpu_samples),
        .mb_per_sec = (@as(f64, @floatFromInt(frame_bytes)) / (1024.0 * 1024.0)) / p50_sec,
    };
}

fn benchRpcFraming(io: std.Io, gpa: std.mem.Allocator, report: *BenchReport) !void {
    report.rpc_frame_bench = .{
        .frame_1mb = try runRpcFrameCase(io, gpa, 1 * 1024 * 1024, 10),
        .frame_4mb = try runRpcFrameCase(io, gpa, 4 * 1024 * 1024, 6),
    };
}

fn benchTuiRenderFrames(io: std.Io, gpa: std.mem.Allocator, report: *BenchReport) !void {
    const mode = report.tui_layout;
    const short: usize = if (mode == .legacy) 25 else 151;
    const long: usize = if (mode == .legacy) 15 else 151;
    report.tui_100_inherit = try tui_mod.benchmarkRenderScenario(io, gpa, 100, .inherit, short, mode);
    report.tui_100_expanded = try tui_mod.benchmarkRenderScenario(io, gpa, 100, .expanded, short, mode);
    report.tui_1000_inherit = try tui_mod.benchmarkRenderScenario(io, gpa, 1000, .inherit, long, mode);
    report.tui_1000_expanded = try tui_mod.benchmarkRenderScenario(io, gpa, 1000, .expanded, long, mode);
}

fn benchTuiStreamingDeltas(io: std.Io, gpa: std.mem.Allocator, report: *BenchReport) !void {
    const history_turns: usize = 500;
    const delta_iters: usize = 200;
    const newline_iters: usize = 200;
    const tool_iters: usize = 100;
    const bracket_bytes: usize = 16 * 1024;

    var md = tui_mod.MarkdownStreamState.init();
    defer md.deinit(gpa);

    for (0..history_turns) |ti| {
        var ubuf: [48]u8 = undefined;
        const umsg = try std.fmt.bufPrint(&ubuf, "Turn {d}: verify streaming incremental state", .{ti + 1});
        try md.appendUserMessage(gpa, umsg);
        try md.feedThinking(gpa, "analyzing incremental turn index\n");
        try md.feedText(gpa, "## Notes\n```zig\nconst v = 1;\n```\n");
    }
    try md.flushPending(gpa);
    try md.appendUserMessage(gpa, "Active streaming turn");

    const history_lines = md.lines.items.len;

    // A. Intra-line reasoning/text delta ingestion (must not bump committed_generation)
    var delta_wall: [delta_iters]u64 = undefined;
    var delta_cpu: [delta_iters]u64 = undefined;
    const committed_before = md.committed_generation;
    for (0..delta_iters) |i| {
        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        if (i < delta_iters / 2) {
            try md.feedThinking(gpa, "token ");
        } else {
            if (i == delta_iters / 2) try md.feedText(gpa, "\n");
            try md.feedText(gpa, "delta ");
        }
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);
        delta_wall[i] = nsDelta(w0, w1);
        delta_cpu[i] = nsDelta(c0, c1);
    }
    const delta_committed_bumps = @as(usize, @intCast(md.committed_generation -% committed_before)) -| 2;

    // B. Newline-terminated incremental commits inside active turn (must not bump prefix_generation)
    try md.feedText(gpa, "\n```zig\n");
    var nl_wall: [newline_iters]u64 = undefined;
    var nl_cpu: [newline_iters]u64 = undefined;
    const prefix_before = md.prefix_generation;
    for (0..newline_iters) |i| {
        const line_txt = if (i % 4 == 0) "const alpha = 42;\n" else "    sum += alpha;\n";
        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        try md.feedText(gpa, line_txt);
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);
        nl_wall[i] = nsDelta(w0, w1);
        nl_cpu[i] = nsDelta(c0, c1);
    }
    try md.feedText(gpa, "```\n");
    const nl_prefix_bumps = @as(usize, @intCast(md.prefix_generation -% prefix_before));

    // C. O(1) active-tool map lookup over large history
    var tool_cpu: [tool_iters]u64 = undefined;
    for (0..tool_iters) |i| {
        var cid_buf: [32]u8 = undefined;
        const cid = try std.fmt.bufPrint(&cid_buf, "bench_call_{d}", .{i});
        const c0 = std.Io.Clock.cpu_thread.now(io);
        try md.appendToolStartWithId(gpa, cid, "read");
        try md.appendToolEndWithId(gpa, cid, "read", false, "ok");
        const c1 = std.Io.Clock.cpu_thread.now(io);
        tool_cpu[i] = nsDelta(c0, c1);
    }

    // D. Unclosed '[' inline parse linear-time check (P1-21)
    const brackets = try gpa.alloc(u8, bracket_bytes);
    defer gpa.free(brackets);
    @memset(brackets, '[');
    const bracket_samples: usize = 20;
    var br_cpu: [bracket_samples]u64 = undefined;
    for (0..bracket_samples) |i| {
        const c0 = std.Io.Clock.cpu_thread.now(io);
        const spans = try tui_mod.parseInlineMarkdown(gpa, brackets);
        const c1 = std.Io.Clock.cpu_thread.now(io);
        std.mem.doNotOptimizeAway(spans.len);
        gpa.free(spans);
        br_cpu[i] = nsDelta(c0, c1);
    }

    report.tui_streaming = .{
        .history_turns = history_turns,
        .history_lines = history_lines,
        .delta_samples = delta_iters,
        .delta_committed_bumps = delta_committed_bumps,
        .delta_wall = computePercentiles(&delta_wall),
        .delta_cpu = computePercentiles(&delta_cpu),
        .newline_samples = newline_iters,
        .newline_prefix_bumps = nl_prefix_bumps,
        .newline_wall = computePercentiles(&nl_wall),
        .newline_cpu = computePercentiles(&nl_cpu),
        .tool_lookup_samples = tool_iters,
        .tool_lookup_cpu = computePercentiles(&tool_cpu),
        .unclosed_bracket_bytes = bracket_bytes,
        .unclosed_bracket_cpu = computePercentiles(&br_cpu),
    };
}

fn printHumanReport(w: *std.Io.Writer, r: *const BenchReport) !void {
    try w.writeAll("=== zbit Reproducible Microbenchmarks (explicit CPU vs fsync & logical vs retained bytes) ===\n");
    if (!r.tui_only) {
        try w.writeAll("Context spec: 256K tokens ~= 1,048,576 bytes (256 x 4096B pure-text messages, 0 attachments)\n\n");

        try w.print(
            "[1] SegmentStore (1MB+ context, append 4KB + fillIovecs, fsync=excluded, n={d})\n" ++
                "    logical_bytes={d}  segments={d}\n" ++
                "    wall_us : p50={d:.2}  p95={d:.2}  p99={d:.2}\n" ++
                "    cpu_us  : p50={d:.2}  p95={d:.2}  p99={d:.2}  (target < 1000.00 us)\n\n",
            .{
                r.seg_samples,
                r.seg_logical_bytes,
                r.seg_segments,
                nsToUs(r.seg_wall.p50_ns),
                nsToUs(r.seg_wall.p95_ns),
                nsToUs(r.seg_wall.p99_ns),
                nsToUs(r.seg_cpu.p50_ns),
                nsToUs(r.seg_cpu.p95_ns),
                nsToUs(r.seg_cpu.p99_ns),
            },
        );

        try w.print(
            "[2] SseScanner throughput + 0 heap allocs (CountingAllocator, n={d})\n" ++
                "    payload_bytes={d}  frames_per_scan={d}  heap_allocs={d} (target=0)\n" ++
                "    wall_us : p50={d:.2}  p95={d:.2}  p99={d:.2}\n" ++
                "    cpu_us  : p50={d:.2}  p95={d:.2}  p99={d:.2}\n" ++
                "    throughput: {d:.1} MB/s  ({d:.0} frames/s at p50)\n\n",
            .{
                r.sse_samples,
                r.sse_payload_bytes,
                r.sse_frames_per_scan,
                r.sse_heap_allocs,
                nsToUs(r.sse_wall.p50_ns),
                nsToUs(r.sse_wall.p95_ns),
                nsToUs(r.sse_wall.p99_ns),
                nsToUs(r.sse_cpu.p50_ns),
                nsToUs(r.sse_cpu.p95_ns),
                nsToUs(r.sse_cpu.p99_ns),
                r.sse_mb_per_sec,
                r.sse_frames_per_sec,
            },
        );

        try w.print(
            "[3] ArenaAllocator retain_with_limit stability ({d} turns, spike@500={d}B, limit={d}B)\n" ++
                "    normal_logical_bytes={d}  peak_backing_bytes={d}  retained_capacity_bytes={d}\n" ++
                "    post_stabilize_backing_allocs={d} (turns 502..999, target=0)\n" ++
                "    per_turn_cpu_us: p50={d:.2}  p95={d:.2}  p99={d:.2}\n\n",
            .{
                r.arena_turns,
                r.arena_spike_logical_bytes,
                r.arena_retain_limit_bytes,
                r.arena_normal_logical_bytes,
                r.arena_peak_backing_bytes,
                r.arena_retained_capacity_bytes,
                r.arena_post_stabilize_allocs,
                nsToUs(r.arena_turn_cpu.p50_ns),
                nsToUs(r.arena_turn_cpu.p95_ns),
                nsToUs(r.arena_turn_cpu.p99_ns),
            },
        );

        try w.print(
            "[4] In-process grep literal scan on src/ (n={d})\n" ++
                "    files_scanned={d}  total_bytes={d}  matches={d}\n" ++
                "    wall_us : p50={d:.2}  p95={d:.2}  p99={d:.2}  ({d:.1} MB/s at p50)\n" ++
                "    cpu_us  : p50={d:.2}  p95={d:.2}  p99={d:.2}\n\n",
            .{
                r.grep_samples,
                r.grep_files_scanned,
                r.grep_total_bytes,
                r.grep_matches,
                nsToUs(r.grep_wall.p50_ns),
                nsToUs(r.grep_wall.p95_ns),
                nsToUs(r.grep_wall.p99_ns),
                r.grep_mb_per_sec,
                nsToUs(r.grep_cpu.p50_ns),
                nsToUs(r.grep_cpu.p95_ns),
                nsToUs(r.grep_cpu.p99_ns),
            },
        );

        try w.print(
            "[5] WalWriter.appendFsync latency (fsync=included, separated from pure serialize+CRC32 CPU, n={d})\n" ++
                "    record_bytes={d}\n" ++
                "    serialize_crc32_cpu_us : p50={d:.2}  p95={d:.2}  p99={d:.2}  (fsync=excluded)\n" ++
                "    append_fsync_cpu_us    : p50={d:.2}  p95={d:.2}  p99={d:.2}\n" ++
                "    append_fsync_wall_us   : p50={d:.2}  p95={d:.2}  p99={d:.2}  (fsync=included)\n" ++
                "    derived_fsync_wait_us  : p50={d:.2}  p95={d:.2}  p99={d:.2}\n",
            .{
                r.wal_samples,
                r.wal_record_bytes,
                nsToUs(r.wal_serialize_cpu.p50_ns),
                nsToUs(r.wal_serialize_cpu.p95_ns),
                nsToUs(r.wal_serialize_cpu.p99_ns),
                nsToUs(r.wal_append_fsync_cpu.p50_ns),
                nsToUs(r.wal_append_fsync_cpu.p95_ns),
                nsToUs(r.wal_append_fsync_cpu.p99_ns),
                nsToUs(r.wal_append_fsync_wall.p50_ns),
                nsToUs(r.wal_append_fsync_wall.p95_ns),
                nsToUs(r.wal_append_fsync_wall.p99_ns),
                nsToUs(r.wal_fsync_wait_p50_ns),
                nsToUs(r.wal_fsync_wait_p95_ns),
                nsToUs(r.wal_fsync_wait_p99_ns),
            },
        );
    }

    const tui_cases = [_]tui_mod.TuiBenchMetrics{
        r.tui_100_inherit,
        r.tui_100_expanded,
        r.tui_1000_inherit,
        r.tui_1000_expanded,
    };
    const grid = if (r.tui_layout == .legacy) "80x24" else "120x32";
    try w.print("\n[6] TUI {s} {s} Vaxis renderFrame (dual-arena cache + per-frame wall/cpu)\n", .{ grid, @tagName(r.tui_layout) });
    for (tui_cases) |tc| {
        try w.print(
            "    turns={d:<4} details={s:<8} n={d:<2} vrows={d:<5} allocs={d:<5} frame_B={d:<7} cache_B={d:<8} cold_us={d:<7.1} hot_p50_us={d:.2} p95={d:.2} p99={d:.2} hits={d} misses={d} | cpu_us={d:.2}\n",
            .{
                tc.turns,
                @tagName(tc.details),
                tc.samples,
                tc.visual_rows,
                tc.frame_allocs,
                tc.peak_frame_bytes,
                tc.peak_cache_bytes,
                nsToUs(tc.cold_wall_ns),
                nsToUs(tc.wall_p50_ns),
                nsToUs(tc.wall_p95_ns),
                nsToUs(tc.wall_p99_ns),
                tc.cache_hits,
                tc.cache_misses,
                nsToUs(tc.cpu_p50_ns),
            },
        );
    }

    const ts = r.tui_streaming;
    try w.print(
        "\n[7] TUI streaming-delta / newline incremental rebuild (history={d} turns / {d} lines)\n" ++
            "    intra_line_delta (n={d}, committed_bumps={d}) : wall_p50={d:.2}us p95={d:.2}us p99={d:.2}us | cpu_p50={d:.2}us\n" ++
            "    newline_commit   (n={d}, prefix_bumps={d})    : wall_p50={d:.2}us p95={d:.2}us p99={d:.2}us | cpu_p50={d:.2}us\n" ++
            "    active_tool_map  (n={d})                     : cpu_p50={d:.2}us p95={d:.2}us p99={d:.2}us\n" ++
            "    unclosed_bracket ({d}B)                      : cpu_p50={d:.2}us p95={d:.2}us p99={d:.2}us\n",
        .{
            ts.history_turns,
            ts.history_lines,
            ts.delta_samples,
            ts.delta_committed_bumps,
            nsToUs(ts.delta_wall.p50_ns),
            nsToUs(ts.delta_wall.p95_ns),
            nsToUs(ts.delta_wall.p99_ns),
            nsToUs(ts.delta_cpu.p50_ns),
            ts.newline_samples,
            ts.newline_prefix_bumps,
            nsToUs(ts.newline_wall.p50_ns),
            nsToUs(ts.newline_wall.p95_ns),
            nsToUs(ts.newline_wall.p99_ns),
            nsToUs(ts.newline_cpu.p50_ns),
            ts.tool_lookup_samples,
            nsToUs(ts.tool_lookup_cpu.p50_ns),
            nsToUs(ts.tool_lookup_cpu.p95_ns),
            nsToUs(ts.tool_lookup_cpu.p99_ns),
            ts.unclosed_bracket_bytes,
            nsToUs(ts.unclosed_bracket_cpu.p50_ns),
            nsToUs(ts.unclosed_bracket_cpu.p95_ns),
            nsToUs(ts.unclosed_bracket_cpu.p99_ns),
        },
    );

    if (!r.tui_only) {
        const sl = r.session_list_bench;
        try w.print(
            "\n[8] Workspace Session Listing (files={d}, visible={d}, active={d}, rewound_0turn={d}, empty={d}, total_bytes={d})\n" ++
                "    cold        (n={d}) : wall_p50={d:.2}ms p95={d:.2}ms | cpu_p50={d:.2}ms\n" ++
                "    warm        (n={d}) : wall_p50={d:.2}ms p95={d:.2}ms | cpu_p50={d:.2}ms\n" ++
                "    modified_1  (n={d}) : wall_p50={d:.2}ms p95={d:.2}ms | cpu_p50={d:.2}ms\n",
            .{
                sl.total_wal_files,
                sl.visible_sessions,
                sl.active_sessions,
                sl.rewound_zero_turn_sessions,
                sl.empty_wal_files,
                sl.total_wal_bytes,
                sl.cold_samples,
                nsToMs(sl.cold_wall.p50_ns),
                nsToMs(sl.cold_wall.p95_ns),
                nsToMs(sl.cold_cpu.p50_ns),
                sl.warm_samples,
                nsToMs(sl.warm_wall.p50_ns),
                nsToMs(sl.warm_wall.p95_ns),
                nsToMs(sl.warm_cpu.p50_ns),
                sl.modified_one_samples,
                nsToMs(sl.modified_one_wall.p50_ns),
                nsToMs(sl.modified_one_wall.p95_ns),
                nsToMs(sl.modified_one_cpu.p50_ns),
            },
        );

        const wr = r.wal_replay_bench;
        try w.print(
            "\n[9] WAL Replay ~1 MiB (bytes={d}, records={d}, messages={d}, unknown_calls={d}, n={d})\n" ++
                "    resumeFromLog : wall_p50={d:.2}ms p95={d:.2}ms | cpu_p50={d:.2}ms\n" ++
                "    switchToWal   : wall_p50={d:.2}ms p95={d:.2}ms | cpu_p50={d:.2}ms\n",
            .{
                wr.wal_bytes,
                wr.record_count,
                wr.hydrated_messages,
                wr.unknown_calls,
                wr.samples,
                nsToMs(wr.resume_wall.p50_ns),
                nsToMs(wr.resume_wall.p95_ns),
                nsToMs(wr.resume_cpu.p50_ns),
                nsToMs(wr.switch_wall.p50_ns),
                nsToMs(wr.switch_wall.p95_ns),
                nsToMs(wr.switch_cpu.p50_ns),
            },
        );

        const rf1 = r.rpc_frame_bench.frame_1mb;
        const rf4 = r.rpc_frame_bench.frame_4mb;
        try w.print(
            "\n[10] serve.Client JSON-RPC Line Framing (socketpair, 16 KiB chunks)\n" ++
                "    1 MiB ({d}B, n={d}) : wall_p50={d:.2}ms p95={d:.2}ms | cpu_p50={d:.2}ms | {d:.1} MB/s\n" ++
                "    4 MiB ({d}B, n={d}) : wall_p50={d:.2}ms p95={d:.2}ms | cpu_p50={d:.2}ms | {d:.1} MB/s\n",
            .{
                rf1.frame_bytes,
                rf1.samples,
                nsToMs(rf1.wall.p50_ns),
                nsToMs(rf1.wall.p95_ns),
                nsToMs(rf1.cpu.p50_ns),
                rf1.mb_per_sec,
                rf4.frame_bytes,
                rf4.samples,
                nsToMs(rf4.wall.p50_ns),
                nsToMs(rf4.wall.p95_ns),
                nsToMs(rf4.cpu.p50_ns),
                rf4.mb_per_sec,
            },
        );
    }
}

fn printJsonReport(w: *std.Io.Writer, r: *const BenchReport) !void {
    if (r.tui_only) {
        try w.writeAll("{\"schema_ver\":1,\"tui_only\":true,");
    } else {
        try w.print(
            "{{\"schema_ver\":1,\"segment_store_1mb\":{{\"logical_bytes\":{d},\"segments\":{d},\"samples\":{d},\"fsync\":false,\"wall_p50_ns\":{d},\"wall_p95_ns\":{d},\"wall_p99_ns\":{d},\"cpu_p50_ns\":{d},\"cpu_p95_ns\":{d},\"cpu_p99_ns\":{d}}},",
            .{
                r.seg_logical_bytes,
                r.seg_segments,
                r.seg_samples,
                r.seg_wall.p50_ns,
                r.seg_wall.p95_ns,
                r.seg_wall.p99_ns,
                r.seg_cpu.p50_ns,
                r.seg_cpu.p95_ns,
                r.seg_cpu.p99_ns,
            },
        );
        try w.print(
            "\"sse_scanner\":{{\"payload_bytes\":{d},\"frames_per_scan\":{d},\"samples\":{d},\"heap_allocs\":{d},\"wall_p50_ns\":{d},\"wall_p95_ns\":{d},\"wall_p99_ns\":{d},\"cpu_p50_ns\":{d},\"mb_per_sec\":{d:.2},\"frames_per_sec\":{d:.0}}},",
            .{
                r.sse_payload_bytes,
                r.sse_frames_per_scan,
                r.sse_samples,
                r.sse_heap_allocs,
                r.sse_wall.p50_ns,
                r.sse_wall.p95_ns,
                r.sse_wall.p99_ns,
                r.sse_cpu.p50_ns,
                r.sse_mb_per_sec,
                r.sse_frames_per_sec,
            },
        );
        try w.print(
            "\"arena_1000_turns\":{{\"turns\":{d},\"retain_limit_bytes\":{d},\"normal_logical_bytes\":{d},\"spike_logical_bytes\":{d},\"peak_backing_bytes\":{d},\"retained_capacity_bytes\":{d},\"post_stabilize_allocs\":{d},\"cpu_p50_ns\":{d},\"cpu_p95_ns\":{d},\"cpu_p99_ns\":{d}}},",
            .{
                r.arena_turns,
                r.arena_retain_limit_bytes,
                r.arena_normal_logical_bytes,
                r.arena_spike_logical_bytes,
                r.arena_peak_backing_bytes,
                r.arena_retained_capacity_bytes,
                r.arena_post_stabilize_allocs,
                r.arena_turn_cpu.p50_ns,
                r.arena_turn_cpu.p95_ns,
                r.arena_turn_cpu.p99_ns,
            },
        );
        try w.print(
            "\"grep_src_literal\":{{\"files_scanned\":{d},\"total_bytes\":{d},\"matches\":{d},\"samples\":{d},\"wall_p50_ns\":{d},\"wall_p95_ns\":{d},\"wall_p99_ns\":{d},\"cpu_p50_ns\":{d},\"mb_per_sec\":{d:.2}}},",
            .{
                r.grep_files_scanned,
                r.grep_total_bytes,
                r.grep_matches,
                r.grep_samples,
                r.grep_wall.p50_ns,
                r.grep_wall.p95_ns,
                r.grep_wall.p99_ns,
                r.grep_cpu.p50_ns,
                r.grep_mb_per_sec,
            },
        );
        try w.print(
            "\"wal_append_fsync\":{{\"samples\":{d},\"record_bytes\":{d},\"serialize_cpu_p50_ns\":{d},\"serialize_cpu_p95_ns\":{d},\"serialize_cpu_p99_ns\":{d},\"append_fsync_wall_p50_ns\":{d},\"append_fsync_wall_p95_ns\":{d},\"append_fsync_wall_p99_ns\":{d},\"append_fsync_cpu_p50_ns\":{d},\"derived_fsync_wait_p50_ns\":{d},\"derived_fsync_wait_p95_ns\":{d},\"derived_fsync_wait_p99_ns\":{d}}},",
            .{
                r.wal_samples,
                r.wal_record_bytes,
                r.wal_serialize_cpu.p50_ns,
                r.wal_serialize_cpu.p95_ns,
                r.wal_serialize_cpu.p99_ns,
                r.wal_append_fsync_wall.p50_ns,
                r.wal_append_fsync_wall.p95_ns,
                r.wal_append_fsync_wall.p99_ns,
                r.wal_append_fsync_cpu.p50_ns,
                r.wal_fsync_wait_p50_ns,
                r.wal_fsync_wait_p95_ns,
                r.wal_fsync_wait_p99_ns,
            },
        );
        const sl = r.session_list_bench;
        try w.print(
            "\"session_list_bench\":{{\"total_wal_files\":{d},\"visible_sessions\":{d},\"active_sessions\":{d},\"rewound_zero_turn_sessions\":{d},\"empty_wal_files\":{d},\"total_wal_bytes\":{d},\"cold_samples\":{d},\"cold_p50_ns\":{d},\"cold_p95_ns\":{d},\"cold_p50_ms\":{d:.3},\"cold_p95_ms\":{d:.3},\"cold_cpu_p50_ns\":{d},\"warm_samples\":{d},\"warm_p50_ns\":{d},\"warm_p95_ns\":{d},\"warm_p50_ms\":{d:.3},\"warm_p95_ms\":{d:.3},\"warm_cpu_p50_ns\":{d},\"modified_one_samples\":{d},\"modified_one_p50_ns\":{d},\"modified_one_p95_ns\":{d},\"modified_one_p50_ms\":{d:.3},\"modified_one_p95_ms\":{d:.3},\"modified_one_cpu_p50_ns\":{d}}},",
            .{
                sl.total_wal_files,
                sl.visible_sessions,
                sl.active_sessions,
                sl.rewound_zero_turn_sessions,
                sl.empty_wal_files,
                sl.total_wal_bytes,
                sl.cold_samples,
                sl.cold_wall.p50_ns,
                sl.cold_wall.p95_ns,
                nsToMs(sl.cold_wall.p50_ns),
                nsToMs(sl.cold_wall.p95_ns),
                sl.cold_cpu.p50_ns,
                sl.warm_samples,
                sl.warm_wall.p50_ns,
                sl.warm_wall.p95_ns,
                nsToMs(sl.warm_wall.p50_ns),
                nsToMs(sl.warm_wall.p95_ns),
                sl.warm_cpu.p50_ns,
                sl.modified_one_samples,
                sl.modified_one_wall.p50_ns,
                sl.modified_one_wall.p95_ns,
                nsToMs(sl.modified_one_wall.p50_ns),
                nsToMs(sl.modified_one_wall.p95_ns),
                sl.modified_one_cpu.p50_ns,
            },
        );
        const wr = r.wal_replay_bench;
        try w.print(
            "\"wal_replay_bench\":{{\"wal_bytes\":{d},\"record_count\":{d},\"hydrated_messages\":{d},\"unknown_calls\":{d},\"samples\":{d},\"resume_wall_p50_ns\":{d},\"resume_wall_p95_ns\":{d},\"resume_wall_p50_ms\":{d:.3},\"resume_wall_p95_ms\":{d:.3},\"resume_cpu_p50_ns\":{d},\"switch_wall_p50_ns\":{d},\"switch_wall_p95_ns\":{d},\"switch_wall_p50_ms\":{d:.3},\"switch_wall_p95_ms\":{d:.3},\"switch_cpu_p50_ns\":{d}}},",
            .{
                wr.wal_bytes,
                wr.record_count,
                wr.hydrated_messages,
                wr.unknown_calls,
                wr.samples,
                wr.resume_wall.p50_ns,
                wr.resume_wall.p95_ns,
                nsToMs(wr.resume_wall.p50_ns),
                nsToMs(wr.resume_wall.p95_ns),
                wr.resume_cpu.p50_ns,
                wr.switch_wall.p50_ns,
                wr.switch_wall.p95_ns,
                nsToMs(wr.switch_wall.p50_ns),
                nsToMs(wr.switch_wall.p95_ns),
                wr.switch_cpu.p50_ns,
            },
        );
        const rf1 = r.rpc_frame_bench.frame_1mb;
        const rf4 = r.rpc_frame_bench.frame_4mb;
        try w.print(
            "\"rpc_frame_bench\":{{\"frame_1mb\":{{\"frame_bytes\":{d},\"chunk_bytes\":{d},\"samples\":{d},\"wall_p50_ns\":{d},\"wall_p95_ns\":{d},\"wall_p50_ms\":{d:.3},\"wall_p95_ms\":{d:.3},\"cpu_p50_ns\":{d},\"mb_per_sec\":{d:.2}}},\"frame_4mb\":{{\"frame_bytes\":{d},\"chunk_bytes\":{d},\"samples\":{d},\"wall_p50_ns\":{d},\"wall_p95_ns\":{d},\"wall_p50_ms\":{d:.3},\"wall_p95_ms\":{d:.3},\"cpu_p50_ns\":{d},\"mb_per_sec\":{d:.2}}}}},",
            .{
                rf1.frame_bytes,
                rf1.chunk_bytes,
                rf1.samples,
                rf1.wall.p50_ns,
                rf1.wall.p95_ns,
                nsToMs(rf1.wall.p50_ns),
                nsToMs(rf1.wall.p95_ns),
                rf1.cpu.p50_ns,
                rf1.mb_per_sec,
                rf4.frame_bytes,
                rf4.chunk_bytes,
                rf4.samples,
                rf4.wall.p50_ns,
                rf4.wall.p95_ns,
                nsToMs(rf4.wall.p50_ns),
                nsToMs(rf4.wall.p95_ns),
                rf4.cpu.p50_ns,
                rf4.mb_per_sec,
            },
        );
    }
    const tui_cases = [_]tui_mod.TuiBenchMetrics{
        r.tui_100_inherit,
        r.tui_100_expanded,
        r.tui_1000_inherit,
        r.tui_1000_expanded,
    };
    if (r.tui_layout != .legacy) try w.print("\"tui_layout\":\"{s}\",", .{@tagName(r.tui_layout)});
    try w.writeAll("\"tui_render\":[");
    for (tui_cases, 0..) |tc, i| {
        if (i > 0) try w.writeByte(',');
        try w.print(
            "{{\"turns\":{d},\"details\":\"{s}\",\"samples\":{d},\"visual_rows\":{d},\"frame_allocs\":{d},\"peak_frame_bytes\":{d},\"peak_cache_bytes\":{d},\"cold_wall_ns\":{d},\"hot_hit_p50_ns\":{d},\"cache_hits\":{d},\"cache_misses\":{d},\"wall_p50_ns\":{d},\"wall_p95_ns\":{d},\"wall_p99_ns\":{d},\"cpu_p50_ns\":{d},\"cpu_p95_ns\":{d},\"cpu_p99_ns\":{d}}}",
            .{
                tc.turns,
                @tagName(tc.details),
                tc.samples,
                tc.visual_rows,
                tc.frame_allocs,
                tc.peak_frame_bytes,
                tc.peak_cache_bytes,
                tc.cold_wall_ns,
                tc.hot_hit_p50_ns,
                tc.cache_hits,
                tc.cache_misses,
                tc.wall_p50_ns,
                tc.wall_p95_ns,
                tc.wall_p99_ns,
                tc.cpu_p50_ns,
                tc.cpu_p95_ns,
                tc.cpu_p99_ns,
            },
        );
    }
    const ts = r.tui_streaming;
    try w.print(
        "],\"tui_streaming\":{{\"history_turns\":{d},\"history_lines\":{d},\"delta_samples\":{d},\"delta_committed_bumps\":{d},\"delta_wall_p50_ns\":{d},\"delta_wall_p95_ns\":{d},\"delta_wall_p99_ns\":{d},\"delta_cpu_p50_ns\":{d},\"newline_samples\":{d},\"newline_prefix_bumps\":{d},\"newline_wall_p50_ns\":{d},\"newline_wall_p95_ns\":{d},\"newline_wall_p99_ns\":{d},\"newline_cpu_p50_ns\":{d},\"tool_lookup_samples\":{d},\"tool_lookup_cpu_p50_ns\":{d},\"tool_lookup_cpu_p95_ns\":{d},\"tool_lookup_cpu_p99_ns\":{d},\"unclosed_bracket_bytes\":{d},\"unclosed_bracket_cpu_p50_ns\":{d},\"unclosed_bracket_cpu_p95_ns\":{d},\"unclosed_bracket_cpu_p99_ns\":{d}}}}}",
        .{
            ts.history_turns,
            ts.history_lines,
            ts.delta_samples,
            ts.delta_committed_bumps,
            ts.delta_wall.p50_ns,
            ts.delta_wall.p95_ns,
            ts.delta_wall.p99_ns,
            ts.delta_cpu.p50_ns,
            ts.newline_samples,
            ts.newline_prefix_bumps,
            ts.newline_wall.p50_ns,
            ts.newline_wall.p95_ns,
            ts.newline_wall.p99_ns,
            ts.newline_cpu.p50_ns,
            ts.tool_lookup_samples,
            ts.tool_lookup_cpu.p50_ns,
            ts.tool_lookup_cpu.p95_ns,
            ts.tool_lookup_cpu.p99_ns,
            ts.unclosed_bracket_bytes,
            ts.unclosed_bracket_cpu.p50_ns,
            ts.unclosed_bracket_cpu.p95_ns,
            ts.unclosed_bracket_cpu.p99_ns,
        },
    );
    try w.writeByte('\n');
}

const ToolBenchMetrics = struct {
    name: []const u8,
    tool: []const u8,
    samples: usize,
    bytes_processed: usize,
    files_processed: usize,
    wall: Percentiles,
    cpu: Percentiles,
    mb_per_sec: f64,
    files_per_sec: f64,
    l2_peak_bytes: usize,
    l2_retained_bytes: usize,
    l0_peak_bytes: usize,
    l0_delta_bytes: isize,
    l0_max_retained_delta_bytes: isize,
};

fn runToolsBench(io: std.Io, gpa: std.mem.Allocator, out: *std.Io.Writer) !void {
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var tmp_root_buf: ?[]u8 = null;
    var root_attempt: usize = 0;
    while (root_attempt < 8) : (root_attempt += 1) {
        var rnd_bytes: [6]u8 = undefined;
        io.random(&rnd_bytes);
        const rnd_hex = std.fmt.bytesToHex(rnd_bytes, .lower);
        const cand = try gpa.print(".zig-cache/bench-tools-{s}", .{&rnd_hex});
        std.Io.Dir.cwd().createDir(io, cand, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                gpa.free(cand);
                continue;
            },
            else => {
                gpa.free(cand);
                return err;
            },
        };
        tmp_root_buf = cand;
        break;
    }
    const tmp_root = tmp_root_buf orelse return error.BenchTempDirCreateFailed;
    defer gpa.free(tmp_root);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    const ws_sub = try gpa.print("{s}/ws", .{tmp_root});
    defer gpa.free(ws_sub);
    const dir500_sub = try gpa.print("{s}/ws/dir_500", .{tmp_root});
    defer gpa.free(dir500_sub);
    const ignored_sub = try gpa.print("{s}/ws/tree_5k/ignored", .{tmp_root});
    defer gpa.free(ignored_sub);
    const blobs_sub = try gpa.print("{s}/blobs", .{tmp_root});
    defer gpa.free(blobs_sub);
    try std.Io.Dir.cwd().createDirPath(io, dir500_sub);
    try std.Io.Dir.cwd().createDirPath(io, ignored_sub);
    try std.Io.Dir.cwd().createDirPath(io, blobs_sub);

    const ws_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, ws_sub, gpa);
    defer gpa.free(ws_abs);
    const blob_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, blobs_sub, gpa);
    defer gpa.free(blob_abs);

    var tree5k_bytes: usize = 0;
    var edit_4k_bytes: usize = 0;
    // Populate fixtures outside measured sections
    {
        var tmp_dir = try std.Io.Dir.cwd().openDir(io, tmp_root, .{});
        defer tmp_dir.close(io);

        var f4k: [4096]u8 = undefined;
        @memset(&f4k, 'x');
        try tmp_dir.writeFile(io, .{ .sub_path = "ws/read_4k.txt", .data = &f4k });

        var e4k_w: std.Io.Writer.Allocating = .init(gpa);
        defer e4k_w.deinit();
        for (0..64) |i| {
            try e4k_w.writer.print("line_{d:0>3}_0123456789abcdef0123456789abcdef0123456789abcdef0123456\n", .{i});
        }
        try e4k_w.writer.writeAll("MARKER_VAL_A\n");
        edit_4k_bytes = e4k_w.written().len;
        try tmp_dir.writeFile(io, .{ .sub_path = "ws/edit_4k.txt", .data = e4k_w.written() });

        // 8 MiB file
        const buf_8m = try gpa.alloc(u8, 8 * 1024 * 1024);
        defer gpa.free(buf_8m);
        @memset(buf_8m, 'a');
        var pos: usize = 127;
        while (pos < buf_8m.len) : (pos += 128) buf_8m[pos] = '\n';
        try tmp_dir.writeFile(io, .{ .sub_path = "ws/read_8m.txt", .data = buf_8m });

        // 4 MiB edit file
        const buf_4m = try gpa.alloc(u8, 4 * 1024 * 1024);
        defer gpa.free(buf_4m);
        @memset(buf_4m, 'b');
        pos = 127;
        while (pos < buf_4m.len) : (pos += 128) buf_4m[pos] = '\n';
        @memcpy(buf_4m[buf_4m.len - 13 .. buf_4m.len - 1], "MARKER_VAL_A");
        try tmp_dir.writeFile(io, .{ .sub_path = "ws/edit_4m.txt", .data = buf_4m });

        // 500-entry directory
        for (0..500) |i| {
            var nb: [48]u8 = undefined;
            const p = try std.fmt.bufPrint(&nb, "ws/dir_500/entry_{d:0>3}.txt", .{i});
            try tmp_dir.writeFile(io, .{ .sub_path = p, .data = "x\n" });
        }

        // 5,000-file workspace with .gitignore
        const gi_data = "ignored/\n*.tmp\n";
        const skip_data = "pub const skip = 1;\n";
        try tmp_dir.writeFile(io, .{ .sub_path = "ws/tree_5k/.gitignore", .data = gi_data });
        try tmp_dir.writeFile(io, .{ .sub_path = "ws/tree_5k/ignored/skip.zig", .data = skip_data });
        tree5k_bytes += gi_data.len;
    }

    const file_payload_5k = "alpha\nbeta\ngamma\ndelta\nepsilon\n";
    {
        var tmp_dir = try std.Io.Dir.cwd().openDir(io, tmp_root, .{});
        defer tmp_dir.close(io);
        for (0..50) |d| {
            var db: [48]u8 = undefined;
            const dp = try std.fmt.bufPrint(&db, "ws/tree_5k/d_{d:0>2}", .{d});
            try tmp_dir.createDirPath(io, dp);
            for (0..100) |f| {
                var fb: [64]u8 = undefined;
                const ext = if (f % 10 == 0) "zig" else "txt";
                const fp = try std.fmt.bufPrint(&fb, "ws/tree_5k/d_{d:0>2}/f_{d:0>3}.{s}", .{ d, f, ext });
                try tmp_dir.writeFile(io, .{ .sub_path = fp, .data = file_payload_5k });
                tree5k_bytes += file_payload_5k.len;
            }
        }
    }

    // Measure repo src/ size for grep_src_* cases
    var src_files: usize = 0;
    var src_bytes: usize = 0;
    {
        var sdir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
        defer sdir.close(io);
        var walker = try sdir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind == .file) {
                src_files += 1;
                const st = try entry.dir.statFile(io, entry.basename, .{});
                src_bytes += @intCast(st.size);
            }
        }
    }
    const repo_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(repo_abs);

    var l0_count = mem_mod.CountingAllocator.init(gpa);
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();
    var blobs = store.BlobStore.init(blob_abs);
    var jobs = tools.JobManager.init(l0_count.allocator(), io);
    defer jobs.deinit();
    jobs.attachBlobStore(&blobs);
    try jobs.setWorkspaceRoot(ws_abs);

    var l2_arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena_inst.deinit();
    const l2_arena = &l2_arena_inst;

    const Runner = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        reg: *tools.Registry,
        jobs: *tools.JobManager,
        l0_count: *mem_mod.CountingAllocator,
        ws_abs: []const u8,

        fn getProcessAndChildrenCpuNs() u64 {
            if (@import("builtin").os.tag == .windows) return 0;
            const ru_self = std.posix.getrusage(0);
            const ru_child = std.posix.getrusage(-1);
            const sec_sum: u64 = @intCast(@max(@as(i64, 0), @as(i64, ru_self.utime.sec) + @as(i64, ru_self.stime.sec) + @as(i64, ru_child.utime.sec) + @as(i64, ru_child.stime.sec)));
            const usec_sum: u64 = @intCast(@max(@as(i64, 0), @as(i64, ru_self.utime.usec) + @as(i64, ru_self.stime.usec) + @as(i64, ru_child.utime.usec) + @as(i64, ru_child.stime.usec)));
            return sec_sum * 1_000_000_000 + usec_sum * 1_000;
        }

        fn runCase(
            self: *@This(),
            name: []const u8,
            tool: []const u8,
            warmup: usize,
            samples: usize,
            bytes_per_op: usize,
            files_per_op: usize,
            policy_opt: ?tools.SandboxPolicy,
            ctx: anytype,
            comptime argsFn: fn (c: @TypeOf(ctx), alloc: std.mem.Allocator, iter: usize) anyerror![]const u8,
            comptime prepFn: ?fn (c: @TypeOf(ctx), iter: usize) anyerror!void,
        ) !ToolBenchMetrics {
            const wall_s = try self.gpa.alloc(u64, samples);
            defer self.gpa.free(wall_s);
            const cpu_s = try self.gpa.alloc(u64, samples);
            defer self.gpa.free(cpu_s);

            var case_l2_count = mem_mod.CountingAllocator.init(self.gpa);
            const case_l2_allocs = mem_mod.Allocators.init(case_l2_count.allocator());
            const case_l2_arena = try case_l2_allocs.createPinnedArena();
            defer case_l2_allocs.destroyPinnedArena(case_l2_arena);

            var l2_peak: usize = 0;
            var l2_ret: usize = 0;
            var l0_peak: usize = 0;
            var l0_delta: isize = 0;
            var l0_max_ret_delta: isize = std.math.minInt(isize);

            for (0..warmup + samples) |iter| {
                if (prepFn) |pf| try pf(ctx, iter);
                _ = case_l2_arena.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });
                var arg_arena = std.heap.ArenaAllocator.init(self.gpa);
                defer arg_arena.deinit();
                const args_json = try argsFn(ctx, arg_arena.allocator(), iter);

                case_l2_count.resetPeak();
                self.l0_count.resetPeak();
                const l0_before = self.l0_count.live_bytes;
                const w0 = std.Io.Clock.awake.now(self.io);
                const c0 = getProcessAndChildrenCpuNs();

                var sched = tools.Scheduler.init(case_l2_arena.allocator(), self.io, self.jobs, self.reg, null, null);
                try sched.submitAtSlot(.{ .step_idx = @intCast(iter), .tool_index = 0 }, .{
                    .call_id = "tbench",
                    .name = tool,
                    .args_json = args_json,
                    .sandbox_policy = policy_opt,
                });
                const res = try sched.joinAll();

                const c1 = getProcessAndChildrenCpuNs();
                const w1 = std.Io.Clock.awake.now(self.io);
                const l0_after = self.l0_count.live_bytes;
                if (res.len != 1 or res[0].is_error) return error.ToolsBenchCallFailed;
                if (std.mem.eql(u8, name, "read_4k")) {
                    if (res[0].content.len != 4096) return error.ToolsBenchVerificationFailed;
                } else if (std.mem.eql(u8, name, "read_8m")) {
                    if (!res[0].output_truncated or std.mem.count(u8, res[0].content, "\n") < 100) return error.ToolsBenchVerificationFailed;
                } else if (std.mem.eql(u8, name, "find_5k_zig")) {
                    if (std.mem.count(u8, res[0].content, ".zig\n") != 500 or std.mem.indexOf(u8, res[0].content, "skip.zig") != null) {
                        return error.ToolsBenchVerificationFailed;
                    }
                    const p0 = std.mem.indexOf(u8, res[0].content, "d_00/f_000.zig") orelse return error.ToolsBenchVerificationFailed;
                    const p1 = std.mem.indexOf(u8, res[0].content, "d_49/f_090.zig") orelse return error.ToolsBenchVerificationFailed;
                    if (p0 >= p1) return error.ToolsBenchVerificationFailed;
                } else if (std.mem.eql(u8, name, "read_dir_500")) {
                    if (std.mem.count(u8, res[0].content, ".txt\n") != 500) {
                        return error.ToolsBenchVerificationFailed;
                    }
                } else if (std.mem.eql(u8, name, "edit_4k_single") or std.mem.eql(u8, name, "edit_4k_fuzzy") or std.mem.eql(u8, name, "edit_4m")) {
                    if (!std.mem.startsWith(u8, res[0].content, "edited ")) return error.ToolsBenchVerificationFailed;
                } else if (std.mem.eql(u8, name, "write_64k_new") or std.mem.eql(u8, name, "write_1m_overwrite")) {
                    if (!std.mem.startsWith(u8, res[0].content, "wrote ")) return error.ToolsBenchVerificationFailed;
                } else if (std.mem.eql(u8, name, "grep_src_literal") or std.mem.eql(u8, name, "grep_src_regex")) {
                    if (res[0].content.len == 0 or std.mem.indexOf(u8, res[0].content, "(no matches)") != null) return error.ToolsBenchVerificationFailed;
                } else if (std.mem.eql(u8, name, "grep_5k_ctx3_nomatch")) {
                    if (std.mem.indexOf(u8, res[0].content, "(no matches)") == null) {
                        return error.ToolsBenchVerificationFailed;
                    }
                } else if (std.mem.eql(u8, name, "bash_echo_ok")) {
                    if (!std.mem.eql(u8, std.mem.trim(u8, res[0].content, " \t\r\n"), "ok")) {
                        return error.ToolsBenchVerificationFailed;
                    }
                } else if (std.mem.eql(u8, name, "bash_spill_15k")) {
                    if (!res[0].output_truncated or std.mem.indexOf(u8, res[0].content, "zbit-host-spill-") == null) {
                        return error.ToolsBenchVerificationFailed;
                    }
                } else if (std.mem.eql(u8, name, "todo_20_items")) {
                    if (std.mem.indexOf(u8, res[0].content, "20") == null) return error.ToolsBenchVerificationFailed;
                }

                const call_peak = case_l2_count.peak_live_bytes;
                const call_l0_peak = self.l0_count.peak_live_bytes -| l0_before;
                _ = case_l2_arena.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });
                const call_ret = case_l2_count.live_bytes;

                if (iter >= warmup) {
                    const idx = iter - warmup;
                    wall_s[idx] = nsDelta(w0, w1);
                    cpu_s[idx] = c1 -| c0;
                    if (call_peak > l2_peak) l2_peak = call_peak;
                    if (call_ret > l2_ret) l2_ret = call_ret;
                    if (call_l0_peak > l0_peak) l0_peak = call_l0_peak;
                    const iter_delta = @as(isize, @intCast(l0_after)) - @as(isize, @intCast(l0_before));
                    l0_delta += iter_delta;
                    if (iter_delta > l0_max_ret_delta) l0_max_ret_delta = iter_delta;
                }
            }
            const wall_p = computePercentiles(wall_s);
            const p50_sec = @max(1e-9, @as(f64, @floatFromInt(wall_p.p50_ns)) / 1e9);
            return .{
                .name = name,
                .tool = tool,
                .samples = samples,
                .bytes_processed = bytes_per_op,
                .files_processed = files_per_op,
                .wall = wall_p,
                .cpu = computePercentiles(cpu_s),
                .mb_per_sec = if (bytes_per_op > 0) (@as(f64, @floatFromInt(bytes_per_op)) / (1024.0 * 1024.0)) / p50_sec else 0,
                .files_per_sec = if (files_per_op > 0) @as(f64, @floatFromInt(files_per_op)) / p50_sec else 0,
                .l2_peak_bytes = l2_peak,
                .l2_retained_bytes = l2_ret,
                .l0_peak_bytes = l0_peak,
                .l0_delta_bytes = l0_delta,
                .l0_max_retained_delta_bytes = if (l0_max_ret_delta == std.math.minInt(isize)) 0 else l0_max_ret_delta,
            };
        }
    };

    var r: Runner = .{
        .io = io,
        .gpa = gpa,
        .reg = &reg,
        .jobs = &jobs,
        .l0_count = &l0_count,
        .ws_abs = ws_abs,
    };

    // Prime reads for edit_4k_single and edit_4m
    {
        var sched = tools.Scheduler.init(l2_arena.allocator(), io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "p1", .name = "read", .args_json = "{\"path\":\"edit_4k.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "p2", .name = "read", .args_json = "{\"path\":\"edit_4m.txt\"}" });
        const pr = try sched.joinAll();
        if (pr[0].is_error or pr[1].is_error) return error.ToolsBenchPrimeFailed;
    }

    const StaticArgs = struct {
        args: []const u8,
        fn get(c: @This(), _: std.mem.Allocator, _: usize) ![]const u8 {
            return c.args;
        }
    };
    const AltEditArgs = struct {
        path: []const u8,
        fn get(c: @This(), alloc: std.mem.Allocator, iter: usize) ![]const u8 {
            const old_t = if (iter % 2 == 0) "MARKER_VAL_A" else "MARKER_VAL_B";
            const new_t = if (iter % 2 == 0) "MARKER_VAL_B" else "MARKER_VAL_A";
            return std.json.Stringify.valueAlloc(alloc, .{ .path = c.path, .old_text = old_t, .new_text = new_t }, .{});
        }
    };
    const fuzzy_bench_data = "header = \xE2\x80\x9Ckeep\xE2\x80\x9D;  \nval = \xE2\x80\x9Ctarget\xE2\x80\x9D;\n";
    const FuzzyCtx = struct {
        io: std.Io,
        ws_abs: []const u8,
        jobs: *tools.JobManager,
        reg: *tools.Registry,
        l2_arena: *std.heap.ArenaAllocator,
        args: []const u8,
        data: []const u8,
        fn prep(c: @This(), _: usize) !void {
            var ws_dir = try std.Io.Dir.openDirAbsolute(c.io, c.ws_abs, .{});
            defer ws_dir.close(c.io);
            try ws_dir.writeFile(c.io, .{ .sub_path = "edit_fuzzy.txt", .data = c.data });
            _ = c.l2_arena.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });
            var sched = tools.Scheduler.init(c.l2_arena.allocator(), c.io, c.jobs, c.reg, null, null);
            try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "pf", .name = "read", .args_json = "{\"path\":\"edit_fuzzy.txt\"}" });
            const res = try sched.joinAll();
            if (res[0].is_error) return error.ToolsBenchPrimeFailed;
        }
        fn get(c: @This(), _: std.mem.Allocator, _: usize) ![]const u8 {
            return c.args;
        }
    };
    const WriteNewArgs = struct {
        payload: []const u8,
        fn get(c: @This(), alloc: std.mem.Allocator, iter: usize) ![]const u8 {
            const p = try alloc.print("new_64k_{d}.txt", .{iter});
            return std.json.Stringify.valueAlloc(alloc, .{ .path = p, .content = c.payload }, .{});
        }
    };
    const Write1mArgs = struct {
        payload: []const u8,
        fn get(c: @This(), alloc: std.mem.Allocator, _: usize) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{ .path = "over_1m.bin", .content = c.payload }, .{});
        }
    };

    const w64k = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(w64k);
    @memset(w64k, 'W');
    const w1m = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(w1m);
    @memset(w1m, 'M');
    {
        var ws_dir = try std.Io.Dir.openDirAbsolute(io, ws_abs, .{});
        defer ws_dir.close(io);
        try ws_dir.writeFile(io, .{ .sub_path = "over_1m.bin", .data = w1m });
    }
    // Prime-read over_1m.bin so write overwrite passes H1 prior-read check cleanly
    {
        var sched = tools.Scheduler.init(l2_arena.allocator(), io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "p_over", .name = "read", .args_json = "{\"path\":\"over_1m.bin\"}" });
        const pr = try sched.joinAll();
        if (pr[0].is_error) return error.ToolsBenchPrimeFailed;
    }

    const todo_args =
        "{\"items\":[" ++
        "{\"id\":\"1\",\"title\":\"t1\",\"status\":\"completed\"},{\"id\":\"2\",\"title\":\"t2\",\"status\":\"completed\"}," ++
        "{\"id\":\"3\",\"title\":\"t3\",\"status\":\"completed\"},{\"id\":\"4\",\"title\":\"t4\",\"status\":\"completed\"}," ++
        "{\"id\":\"5\",\"title\":\"t5\",\"status\":\"in_progress\"},{\"id\":\"6\",\"title\":\"t6\",\"status\":\"pending\"}," ++
        "{\"id\":\"7\",\"title\":\"t7\",\"status\":\"pending\"},{\"id\":\"8\",\"title\":\"t8\",\"status\":\"pending\"}," ++
        "{\"id\":\"9\",\"title\":\"t9\",\"status\":\"pending\"},{\"id\":\"10\",\"title\":\"t10\",\"status\":\"pending\"}," ++
        "{\"id\":\"11\",\"title\":\"t11\",\"status\":\"pending\"},{\"id\":\"12\",\"title\":\"t12\",\"status\":\"pending\"}," ++
        "{\"id\":\"13\",\"title\":\"t13\",\"status\":\"pending\"},{\"id\":\"14\",\"title\":\"t14\",\"status\":\"pending\"}," ++
        "{\"id\":\"15\",\"title\":\"t15\",\"status\":\"pending\"},{\"id\":\"16\",\"title\":\"t16\",\"status\":\"pending\"}," ++
        "{\"id\":\"17\",\"title\":\"t17\",\"status\":\"pending\"},{\"id\":\"18\",\"title\":\"t18\",\"status\":\"pending\"}," ++
        "{\"id\":\"19\",\"title\":\"t19\",\"status\":\"pending\"},{\"id\":\"20\",\"title\":\"t20\",\"status\":\"pending\"}]}";

    const sb_cap = tools.probeSandboxCapability(io);
    const sb_policy: tools.SandboxPolicy = .{
        .scope = .workspace_write,
        .enforcement = if (sb_cap.available) .auto else .off,
        .workspace_root = ws_abs,
    };
    const fctx: FuzzyCtx = .{
        .io = io,
        .ws_abs = ws_abs,
        .jobs = &jobs,
        .reg = &reg,
        .l2_arena = l2_arena,
        .args = "{\"path\":\"edit_fuzzy.txt\",\"old_text\":\"val = \\\"target\\\";\",\"new_text\":\"val = \\\"done\\\";\"}",
        .data = fuzzy_bench_data,
    };

    var seq_15k_bytes: usize = 0;
    for (1..15001) |i| {
        var b: [16]u8 = undefined;
        seq_15k_bytes += (std.fmt.bufPrint(&b, "{d}\n", .{i}) catch unreachable).len;
    }

    if (sb_cap.available) {
        var rbytes: [8]u8 = undefined;
        io.random(&rbytes);
        const sb_probe_path = try gpa.print("/tmp/zbit-bench-sb-{d}-{x}", .{
            @as(u64, @intCast(@max(@as(i128, 0), std.Io.Timestamp.now(io, .awake).nanoseconds))),
            &rbytes,
        });
        defer gpa.free(sb_probe_path);
        defer std.Io.Dir.cwd().deleteFile(io, sb_probe_path) catch {};
        if (std.Io.Dir.cwd().statFile(io, sb_probe_path, .{})) |_| return error.ToolsBenchSandboxCheckFailed else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.ToolsBenchSandboxCheckFailed,
        }

        const cmd_deny_str = try gpa.print("touch {s} 2>/dev/null", .{sb_probe_path});
        defer gpa.free(cmd_deny_str);
        const cmd_deny = try std.json.Stringify.valueAlloc(gpa, .{
            .command = cmd_deny_str,
        }, .{});
        defer gpa.free(cmd_deny);
        var sb_sched = tools.Scheduler.init(l2_arena.allocator(), io, &jobs, &reg, null, null);
        try sb_sched.submitAtSlot(.{ .step_idx = 999, .tool_index = 0 }, .{
            .call_id = "sb_verify_deny",
            .name = "bash",
            .args_json = cmd_deny,
            .sandbox_policy = .{ .scope = .workspace_write, .enforcement = .strict, .workspace_root = ws_abs },
        });
        try sb_sched.submitAtSlot(.{ .step_idx = 999, .tool_index = 1 }, .{
            .call_id = "sb_verify_allow",
            .name = "bash",
            .args_json = "{\"command\":\"echo BENCH_OK > bench_sb_ok.txt && cat bench_sb_ok.txt\"}",
            .sandbox_policy = .{ .scope = .workspace_write, .enforcement = .strict, .workspace_root = ws_abs },
        });
        const sbr = try sb_sched.joinAll();
        if (sbr.len != 2 or !sbr[0].is_error or sbr[1].is_error) return error.ToolsBenchSandboxCheckFailed;
        if (std.mem.indexOf(u8, sbr[1].content, "BENCH_OK") == null) return error.ToolsBenchSandboxCheckFailed;
        if (std.Io.Dir.cwd().statFile(io, sb_probe_path, .{})) |_| return error.ToolsBenchSandboxCheckFailed else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.ToolsBenchSandboxCheckFailed,
        }
    }

    var metrics: [15]ToolBenchMetrics = undefined;
    metrics[0] = try r.runCase("read_4k", "read", 3, 30, 4096, 1, null, StaticArgs{ .args = "{\"path\":\"read_4k.txt\"}" }, StaticArgs.get, null);
    metrics[1] = try r.runCase("read_8m", "read", 1, 8, 8 * 1024 * 1024, 1, null, StaticArgs{ .args = "{\"path\":\"read_8m.txt\",\"offset\":1,\"limit\":100}" }, StaticArgs.get, null);
    metrics[2] = try r.runCase("read_dir_500", "read", 2, 20, 0, 500, null, StaticArgs{ .args = "{\"path\":\"dir_500\"}" }, StaticArgs.get, null);
    metrics[3] = try r.runCase("edit_4k_single", "edit", 2, 20, edit_4k_bytes, 1, null, AltEditArgs{ .path = "edit_4k.txt" }, AltEditArgs.get, null);
    metrics[4] = try r.runCase("edit_4k_fuzzy", "edit", 2, 15, fuzzy_bench_data.len, 1, null, fctx, FuzzyCtx.get, FuzzyCtx.prep);
    metrics[5] = try r.runCase("edit_4m", "edit", 1, 6, 4 * 1024 * 1024, 1, null, AltEditArgs{ .path = "edit_4m.txt" }, AltEditArgs.get, null);
    metrics[6] = try r.runCase("write_64k_new", "write", 2, 20, 64 * 1024, 1, null, WriteNewArgs{ .payload = w64k }, WriteNewArgs.get, null);
    metrics[7] = try r.runCase("write_1m_overwrite", "write", 1, 10, 1024 * 1024, 1, null, Write1mArgs{ .payload = w1m }, Write1mArgs.get, null);
    metrics[8] = try r.runCase("find_5k_zig", "find", 1, 10, 0, 5001, null, StaticArgs{ .args = "{\"pattern\":\"*.zig\",\"path\":\"tree_5k\"}" }, StaticArgs.get, null);

    // Run src/ greps against repo_abs
    try jobs.setWorkspaceRoot(repo_abs);
    metrics[9] = try r.runCase("grep_src_literal", "grep", 3, 20, src_bytes, src_files, null, StaticArgs{ .args = "{\"pattern\":\"pub const\",\"path\":\"src\",\"max_results\":1000}" }, StaticArgs.get, null);
    metrics[10] = try r.runCase("grep_src_regex", "grep", 3, 20, src_bytes, src_files, null, StaticArgs{ .args = "{\"pattern\":\"struct {\",\"path\":\"src\",\"max_results\":1000}" }, StaticArgs.get, null);

    try jobs.setWorkspaceRoot(ws_abs);
    metrics[11] = try r.runCase("grep_5k_ctx3_nomatch", "grep", 1, 6, tree5k_bytes, 5001, null, StaticArgs{ .args = "{\"pattern\":\"NEVER_MATCHES_BENCH_XYZ\",\"path\":\"tree_5k\",\"context\":3}" }, StaticArgs.get, null);
    metrics[12] = try r.runCase("bash_echo_ok", "bash", 2, 15, 3, 0, sb_policy, StaticArgs{ .args = "{\"command\":\"echo ok\"}" }, StaticArgs.get, null);
    metrics[13] = try r.runCase("bash_spill_15k", "bash", 1, 8, seq_15k_bytes, 0, sb_policy, StaticArgs{ .args = "{\"command\":\"seq 1 15000\"}" }, StaticArgs.get, null);
    metrics[14] = try r.runCase("todo_20_items", "todo", 3, 30, todo_args.len, 0, null, StaticArgs{ .args = todo_args }, StaticArgs.get, null);

    try out.print(
        "{{\"schema_ver\":1,\"mode\":\"tools_bench\",\"sandbox_available\":{},\"sandbox_backend\":\"{s}\",\"sandbox_abi\":{d},\"sandbox_enforcement\":\"{s}\",\"cases\":[",
        .{ sb_cap.available, @tagName(sb_cap.backend), sb_cap.linux_landlock_abi, @tagName(sb_policy.enforcement) },
    );
    for (metrics, 0..) |m, idx| {
        if (idx > 0) try out.writeByte(',');
        try out.print(
            "{{\"name\":\"{s}\",\"tool\":\"{s}\",\"samples\":{d},\"bytes_processed\":{d},\"files_processed\":{d}," ++
                "\"wall_p50_ns\":{d},\"wall_p95_ns\":{d},\"cpu_p50_ns\":{d},\"cpu_p95_ns\":{d}," ++
                "\"mb_per_sec\":{d:.2},\"files_per_sec\":{d:.1}," ++
                "\"l2_peak_bytes\":{d},\"l2_retained_bytes\":{d},\"l0_peak_bytes\":{d},\"l0_delta_bytes\":{d},\"l0_max_retained_delta_bytes\":{d}}}",
            .{
                m.name,
                m.tool,
                m.samples,
                m.bytes_processed,
                m.files_processed,
                m.wall.p50_ns,
                m.wall.p95_ns,
                m.cpu.p50_ns,
                m.cpu.p95_ns,
                m.mb_per_sec,
                m.files_per_sec,
                m.l2_peak_bytes,
                m.l2_retained_bytes,
                m.l0_peak_bytes,
                m.l0_delta_bytes,
                m.l0_max_retained_delta_bytes,
            },
        );
    }
    try out.writeAll("]}\n");
}

// ── --tui-metrics: per-frame cost of the event→paint pipeline, huge layout, bytes to terminal ──

fn writePctlJson(w: *std.Io.Writer, name: []const u8, p: tui_mod.Pctl) !void {
    try w.print("\"{s}\":{{\"p50\":{d},\"p95\":{d},\"p99\":{d},\"max\":{d}}},", .{ name, p.p50, p.p95, p.p99, p.max });
}

fn writeFrameJson(w: *std.Io.Writer, m: tui_mod.FrameBenchMetrics) !void {
    try w.print("{{\"scenario\":\"{s}\",\"turns\":{d},\"cols\":{d},\"rows\":{d},\"frames\":{d},\"visual_rows\":{d},", .{ @tagName(m.scenario), m.turns, m.cols, m.rows, m.frames, m.visual_rows });
    try w.print("\"cold_wall_ns\":{d},\"cold_cpu_ns\":{d},\"cold_term_bytes\":{d},\"cold_arena_allocs\":{d},\"cold_l0_allocs\":{d},\"cold_l0_bytes\":{d},", .{ m.cold_wall_ns, m.cold_cpu_ns, m.cold_term_bytes, m.cold_arena_allocs, m.cold_l0_allocs, m.cold_l0_bytes });
    try writePctlJson(w, "wall_ns", m.wall);
    try writePctlJson(w, "cpu_ns", m.cpu);
    try writePctlJson(w, "event_cpu_ns", m.event_cpu);
    try writePctlJson(w, "arena_allocs", m.arena_allocs);
    try writePctlJson(w, "arena_bytes", m.arena_bytes);
    try writePctlJson(w, "l0_allocs", m.l0_allocs);
    try writePctlJson(w, "l0_bytes", m.l0_bytes);
    try writePctlJson(w, "event_l0_allocs", m.event_l0_allocs);
    try writePctlJson(w, "event_l0_bytes", m.event_l0_bytes);
    try writePctlJson(w, "term_bytes", m.term_bytes);
    try w.print("\"term_bytes_mean\":{d},\"cache_hits\":{d},\"cache_misses\":{d}}}", .{ m.term_bytes_mean, m.cache_hits, m.cache_misses });
}

fn writeHugeJson(w: *std.Io.Writer, m: tui_mod.HugeBenchMetrics) !void {
    try w.print(
        "{{\"kind\":\"{s}\",\"input_bytes\":{d},\"input_lines\":{d},\"cols\":{d},\"build_wall_ns\":{d},\"build_cpu_ns\":{d},\"build_allocs\":{d},\"build_bytes\":{d},\"cold_frame_wall_ns\":{d},\"cold_frame_cpu_ns\":{d},\"cold_frame_l0_allocs\":{d},\"hot_frame_wall_ns\":{d},\"rows\":{d}}}",
        .{ @tagName(m.kind), m.input_bytes, m.input_lines, m.cols, m.build_wall_ns, m.build_cpu_ns, m.build_allocs, m.build_bytes, m.cold_frame_wall_ns, m.cold_frame_cpu_ns, m.cold_frame_l0_allocs, m.hot_frame_wall_ns, m.rows },
    );
}

fn runTuiMetrics(io: std.Io, gpa: std.mem.Allocator, w: *std.Io.Writer, json: bool) !void {
    const turn_set = [_]usize{ 10, 100, 1000 };
    const sizes = [_][2]u16{ .{ 80, 24 }, .{ 120, 40 } };
    const scenarios = [_]tui_mod.FrameScenario{ .idle, .typing, .scroll, .stream, .resize, .stream_big_turn };
    if (json) try w.writeAll("{\"schema\":\"zbit-tui-metrics/1\",\"frames\":[") else try w.writeAll("=== zbit TUI per-frame metrics (focus layout, ReleaseFast expected) ===\n" ++
        "scenario turns  size    rows  | cold_ms cpu_ms  | wall_us p50  p95  p99 | cpu_us p50 | evt_cpu_us p50 | arena allocs/B | l0 allocs/B | term_B p50 p95 max\n");
    var first = true;
    for (turn_set) |turns| for (sizes) |sz| for (scenarios) |sc| {
        const frames: usize = if (sc == .resize) 100 else 300;
        const m = try tui_mod.benchmarkFrameScenario(io, gpa, turns, sz[0], sz[1], sc, frames);
        if (json) {
            if (!first) try w.writeAll(",");
            first = false;
            try writeFrameJson(w, m);
        } else {
            try w.print("{s:<8} {d:>5} {d:>3}x{d:<3} {d:>6} | {d:>7.3} {d:>6.3} | {d:>9.1} {d:>5.1} {d:>5.1} | {d:>8.1} | {d:>10.1} | {d:>5}/{d:<7} | {d:>4}/{d:<6} | {d} {d} {d}\n", .{
                @tagName(sc),           m.turns,                 m.cols,             m.rows,             m.visual_rows,
                nsToMs(m.cold_wall_ns), nsToMs(m.cold_cpu_ns),   nsToUs(m.wall.p50), nsToUs(m.wall.p95), nsToUs(m.wall.p99),
                nsToUs(m.cpu.p50),      nsToUs(m.event_cpu.p50), m.arena_allocs.p50, m.arena_bytes.p50,  m.l0_allocs.p50,
                m.l0_bytes.p50,         m.term_bytes.p50,        m.term_bytes.p95,   m.term_bytes.max,
            });
        }
        try w.flush();
    };
    if (json) try w.writeAll("],\"huge\":[");
    first = true;
    const huge_md_cols = [_]u16{ 80, 200 };
    const huge_md_bytes = [_]usize{ 256 * 1024, 1024 * 1024 };
    for (huge_md_bytes) |b| for (huge_md_cols) |c| {
        const m = try tui_mod.benchmarkHugeMarkdown(io, gpa, b, c, 40);
        if (json) {
            if (!first) try w.writeAll(",");
            first = false;
            try writeHugeJson(w, m);
        } else try w.print("[huge md  ] bytes={d} lines={d} cols={d} rows={d} ingest_ms={d:.2} (cpu {d:.2}, allocs {d}) cold_frame_ms={d:.2} hot_frame_us={d:.1}\n", .{ m.input_bytes, m.input_lines, m.cols, m.rows, nsToMs(m.build_wall_ns), nsToMs(m.build_cpu_ns), m.build_allocs, nsToMs(m.cold_frame_wall_ns), nsToUs(m.hot_frame_wall_ns) });
        try w.flush();
    };
    for ([_]bool{ false, true }) |split| {
        const m = try tui_mod.benchmarkHugeDiff(io, gpa, 20000, split);
        if (json) {
            if (!first) try w.writeAll(",");
            first = false;
            try writeHugeJson(w, m);
        } else try w.print("[huge diff] {s} lines={d} rows={d} layout_ms={d:.2} (cpu {d:.2}, allocs {d}, bytes {d})\n", .{ @tagName(m.kind), m.input_lines, m.rows, nsToMs(m.build_wall_ns), nsToMs(m.build_cpu_ns), m.build_allocs, m.build_bytes });
    }
    if (json) try w.writeAll("]}\n");
}
