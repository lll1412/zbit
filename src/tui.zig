//! tui.zig — 终端交互界面统一门面（基于 libvaxis 0.6.0，内部按职责拆分为 src/tui/*.zig 无环子模块）。
//! 边界：严禁直接引用 agent.zig / tools.zig / ext.zig / store.zig / net.zig / llm.zig；仅消费 serve.Client。
//! 内存：L0 长生命周期状态与每帧 Frame Arena 双级分离，禁止渲染热路径直撞全局分配器。

const std = @import("std");
const mem_mod = @import("mem.zig");
const serve = @import("serve.zig");
const vaxis = @import("vaxis");

const theme = @import("tui/theme.zig");
const md_mod = @import("tui/markdown.zig");
const comp = @import("tui/composer.zig");
const state_mod = @import("tui/state.zig");
const chrome_data = @import("tui/chrome_data.zig");
const chrome = @import("tui/chrome.zig");
const rpc = @import("tui/rpc.zig");
const input = @import("tui/input.zig");
const render = @import("tui/render.zig");

// ════════════════ § 1 公共 API ════════════════

pub const ThemeMode = theme.ThemeMode;
pub const ViewMode = theme.ViewMode;
pub const ThemeTokens = theme.ThemeTokens;
pub const resolveTheme = theme.resolveTheme;
pub const themeTokens = theme.themeTokens;
pub const ListViewport = theme.ListViewport;
pub const sanitizeTerminalText = theme.sanitizeTerminalText;
pub const codepointDisplayWidth = theme.codepointDisplayWidth;
pub const utf8DisplayWidth = theme.utf8DisplayWidth;
pub const wrapTextToWidth = theme.wrapTextToWidth;
pub const prevUtf8Boundary = theme.prevUtf8Boundary;
pub const nextUtf8Boundary = theme.nextUtf8Boundary;

pub const LineKind = md_mod.LineKind;
pub const InlineSpanKind = md_mod.InlineSpanKind;
pub const InlineStyleFlags = md_mod.InlineStyleFlags;
pub const InlineSpan = md_mod.InlineSpan;
pub const parseInlineMarkdown = md_mod.parseInlineMarkdown;
pub const freeWrappedSpanRows = md_mod.freeWrappedSpanRows;
pub const wrapSpansToWidth = md_mod.wrapSpansToWidth;
pub const ThinkingSegment = md_mod.ThinkingSegment;
pub const RenderedLine = md_mod.RenderedLine;
pub const CodeTokenKind = md_mod.CodeTokenKind;
pub const CodeToken = md_mod.CodeToken;
pub const MarkdownStreamState = md_mod.MarkdownStreamState;
pub const tokenizeCodeLine = md_mod.tokenizeCodeLine;

pub const SlashDomain = comp.SlashDomain;
pub const SlashCommandId = comp.SlashCommandId;
pub const SlashCommandSpec = comp.SlashCommandSpec;
pub const BUILTIN_SLASH_COMMANDS = comp.BUILTIN_SLASH_COMMANDS;
pub const ParsedSlashCommand = comp.ParsedSlashCommand;
pub const resolveSlashCommand = comp.resolveSlashCommand;
pub const filterSlashCommands = comp.filterSlashCommands;
pub const TokenSpan = comp.TokenSpan;
pub const DeleteDir = comp.DeleteDir;
pub const findAtomicAtTokenSpan = comp.findAtomicAtTokenSpan;
pub const deleteComposerAtCursor = comp.deleteComposerAtCursor;
pub const AtCandidateKind = comp.AtCandidateKind;
pub const AtCandidate = comp.AtCandidate;
pub const ActiveAtQuery = comp.ActiveAtQuery;
pub const findActiveAtQuery = comp.findActiveAtQuery;
pub const filterAtCandidates = comp.filterAtCandidates;
pub const applyAtCandidate = comp.applyAtCandidate;
pub const QueueItemMode = comp.QueueItemMode;
pub const QueueItem = comp.QueueItem;
pub const QueueActionResult = comp.QueueActionResult;
pub const RunningQueue = comp.RunningQueue;
pub const DataPanelTab = comp.DataPanelTab;
pub const ConfigEditOutcome = comp.ConfigEditOutcome;
pub const ConfigGroup = comp.ConfigGroup;
pub const ConfigFieldId = comp.ConfigFieldId;
pub const ConfigField = comp.ConfigField;
pub const DataPanelState = comp.DataPanelState;
pub const ExitSummary = chrome.ExitSummary;
pub const formatExitSummary = chrome.formatExitSummary;

pub const RunTuiOptions = rpc.StartupOptions;

pub fn run(l0: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map, client: *serve.Client) !ExitSummary {
    return runWithOptions(l0, io, env_map, client, .{});
}

pub fn runWithPrompt(
    l0: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    client: *serve.Client,
    initial_prompt: ?[]const u8,
) !ExitSummary {
    return runWithOptions(l0, io, env_map, client, .{ .initial_prompt = initial_prompt });
}

pub fn runWithOptions(
    l0: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    client: *serve.Client,
    opts: RunTuiOptions,
) !ExitSummary {
    const no_color = opts.no_color or env_map.get("NO_COLOR") != null;

    var tty_buf: [8192]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buf);
    defer tty.deinit();

    // 退出时无条件恢复终端默认光标形状（DECSCUSR 0）
    defer {
        tty.writer().writeAll("\x1b[0 q") catch {};
        tty.writer().flush() catch {};
    }

    var vx = try vaxis.init(io, l0, env_map, .{
        .kitty_keyboard_flags = .{
            .disambiguate = true,
            .report_events = false,
            .report_alternate_keys = false,
            .report_all_as_ctl_seqs = false,
            .report_text = false,
        },
    });
    vx.setPasteAllocator(l0);
    // Clear TUI telemetry after vx.deinit and state.deinit release all tracked TUI memory.
    defer clearTuiMemoryTelemetry();
    defer vx.deinit(l0, tty.writer());
    defer resetMousePointer(&vx, tty.writer());

    var loop: vaxis.Loop(AppEvent) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    vx.setBracketedPaste(tty.writer(), true) catch {};
    // Request colors in the same round trip as terminal identification.
    if (!no_color) {
        vx.queryColor(tty.writer(), .cursor) catch {};
        vx.queryColor(tty.writer(), .bg) catch {};
    }
    try queryTerminal(&vx, tty.writer());
    // Keep both RGB and indexed SGR in the semicolon form.
    vx.sgr = .legacy;
    try setTerminalMouse(&vx, tty.writer(), true);
    defer {
        tty.writer().writeAll("\x1b[?1004l") catch {};
        tty.writer().flush() catch {};
    }
    if (!no_color and vx.caps.color_scheme_updates) vx.subscribeToColorSchemeUpdates(tty.writer()) catch {};
    if (tty.getWinsize()) |ws| {
        resizeScreen(l0, &vx, ws) catch {};
    } else |_| {}
    try tty.writer().flush();

    var state = TuiAppState.init(no_color);
    // Terminal.app versions without RGB support can interpret channel
    // values as independent SGR commands. Detect the client, not the host OS.
    const color_term = env_map.get("COLORTERM") orelse "";
    state.indexed_colors = !no_color and std.mem.eql(u8, env_map.get("TERM_PROGRAM") orelse "", "Apple_Terminal") and
        !vx.caps.rgb and !std.ascii.eqlIgnoreCase(color_term, "truecolor") and !std.ascii.eqlIgnoreCase(color_term, "24bit");
    // The workbench uses a 14-row dock. Keep the previous layout available for existing profiles.
    state.focus_layout = !std.mem.eql(u8, env_map.get("ZBIT_FOCUS") orelse "", "0");
    if (state.focus_layout) state.panel.fixed_height = theme.Layout.focus_panel_height;
    state.chrome.sidebar_hidden = state.focus_layout;
    state.io_opt = io;
    state.md.io_opt = io;
    state.session_start_ms = theme.nowTuiMs(io);
    state.stream_pacing_enabled = true;
    loadLocalTimezone(l0, io, env_map, &state);
    state.initPersistentPrefs(l0, io, env_map);
    {
        var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().realPath(io, &ws_buf)) |rp_n| {
            const abs_ws = ws_buf[0..rp_n];
            state.setWorkspaceName(std.fs.path.basename(abs_ws));
            state.setWorkspaceAbs(abs_ws);
            if (state.focus_layout) state.loadWorkspaceBranch(io, std.Io.Dir.cwd());
        } else |_| {}
    }
    defer state.deinit(l0);
    defer render.restoreCursorColor(&vx, tty.writer(), &state) catch {};
    defer if (state.native_image) |img| vx.freeImage(tty.writer(), img.imageId());

    try rpc.sendStartupRpcs(l0, client, &state, opts);

    var reader_stop: std.atomic.Value(bool) = .init(false);
    var ticker_stop: std.atomic.Value(bool) = .init(false);
    var group: std.Io.Group = .init;
    try group.concurrent(io, rpcReaderTask, .{ io, client, &loop, &reader_stop });
    defer {
        ticker_stop.store(true, .release);
        reader_stop.store(true, .release);
        state.wakeTicker();
        _ = client.request("session/close", "{}") catch {};
        loop.stop();
        while (loop.tryEvent() catch null) |pending_ev| {
            switch (pending_ev) {
                .rpc_msg => |msg| client.freeMessage(msg),
                .paste => |txt| l0.free(txt),
                else => {},
            }
        }
        group.await(io) catch {};
        while (loop.tryEvent() catch null) |pending_ev| {
            switch (pending_ev) {
                .rpc_msg => |msg| client.freeMessage(msg),
                .paste => |txt| l0.free(txt),
                else => {},
            }
        }
    }
    // Drain startup events before publishing the first frame. Arm the normal
    // ticker once so a missing color report or slow replay cannot stall it.
    var last_render_ns: i96 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    // A system-themed transcript also needs the remote terminal's background
    // for its message blocks. The first ready batch bypasses this limit.
    const budget_ms: i96 = if (state.req_session_resume != null and state.usesTerminalBackground()) 200 else 100;
    const first_deadline = last_render_ns + budget_ms * std.time.ns_per_ms;
    var first_frame = true;
    state.frame_deadline_ns.store(@intCast(first_deadline), .release);
    state.ticker_active.store(true, .release);
    try group.concurrent(io, frameTickerTask, .{ io, &loop, &ticker_stop, &state.ticker_active, &state.frame_deadline_ns, &state.tick_pending, &state.ticker_wake });

    var ui_trace: UiTelemetryTracker = .{};
    var last_mem_pub_ns: i96 = 0;
    publishTuiMemoryTelemetry(io, &state, &last_mem_pub_ns, last_render_ns);
    var deferred_mouse: ?vaxis.Mouse = null;
    while (!state.should_quit) {
        var ev: AppEvent = if (deferred_mouse) |mouse| .{ .mouse = mouse } else loop.nextEvent() catch break;
        const batch_start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
        deferred_mouse = null;
        state.immediate_render_needed = false;
        state.break_event_batch = false;
        var drained: usize = 0;
        while (true) : (drained += 1) {
            // Hit regions belong to the last painted frame. Publish the new layout
            // before dispatching a click or wheel event in its coordinates.
            if (state.pending_resize != null and ev == .mouse and ev.mouse.type != .motion) {
                deferred_mouse = ev.mouse;
                state.immediate_render_needed = true;
                break;
            }
            ui_trace.snapshotStep(&state, batch_start_ns);
            try dispatchAppEvent(l0, &vx, tty.writer(), client, &state, ev);
            ui_trace.observeStep(&state);
            if (state.should_quit or state.break_event_batch or drained >= Layout.batch_drain_max_events) break;
            ev = (loop.tryEvent() catch null) orelse break;
        }
        state.break_event_batch = false;
        if (state.editor_requested) {
            state.editor_requested = false;
            runExternalEditor(l0, io, env_map, &vx, &tty, &loop, &state);
            last_render_ns = 0;
        }
        if (state.mouse_enabled != state.applied_mouse_enabled) {
            state.clearMousePress();
            try setTerminalMouse(&vx, tty.writer(), state.mouse_enabled);
            state.applied_mouse_enabled = state.mouse_enabled;
            state.immediate_render_needed = true;
        }
        flushPendingNotify(tty.writer(), &state);
        if (state.needs_full_refresh) {
            vx.queueRefresh();
            state.needs_full_refresh = false;
            state.immediate_render_needed = true;
        }
        const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (first_frame) {
            if (deferred_mouse == null and !state.should_quit and now_ns < first_deadline and waitingForFirstFrame(&state)) {
                // Transcript hydration stops the streaming ticker. The first
                // frame still needs its deadline if the terminal stays silent.
                if (!state.ticker_active.swap(true, .acq_rel)) state.wakeTicker();
                continue;
            }
            first_frame = false;
            state.immediate_render_needed = true;
        }
        const paced = needsPacedFrame(&state);
        const frame_due = paced and (now_ns - last_render_ns) >= state.frame_pacing.interval();
        const fade_due = state.pacer.glow.next_ns != 0 and now_ns >= state.pacer.glow.next_ns;
        if (state.immediate_render_needed or frame_due or fade_due) {
            // Only one drain per eligible frame, never one per RPC or timer wake.
            // An early keyboard paint must not postpone a pending stream forever.
            if (frame_due) _ = try state.pacer.stepDrain(l0, &state.md, state.frame_pacing.slow);
            if (try applyPendingResizeCore(l0, &vx, &state)) |ws| {
                ui_trace.recordResize(ws.cols, ws.rows);
            }
            const render_start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
            try renderFrame(l0, &vx, tty.writer(), &state);
            const render_end_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
            if (frame_due) state.frame_pacing.observe(render_end_ns - now_ns);
            // A color-only paint must not push back delivery of the next delta.
            if (frame_due or (!paced and !fade_due)) last_render_ns = now_ns;
            state.immediate_render_needed = false;
            state.paced_dirty = false;
            ui_trace.flushAfterRender(io, render_start_ns, render_end_ns);
        } else if (state.should_quit) {
            const quit_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
            ui_trace.flushPendingOnly(io, quit_ns);
        }
        if (last_mem_pub_ns == 0 or (now_ns - last_mem_pub_ns) >= 2 * std.time.ns_per_s) {
            publishTuiMemoryTelemetry(io, &state, &last_mem_pub_ns, now_ns);
        }
        updateFrameTicker(&state, last_render_ns);
    }
    publishTuiMemoryTelemetry(io, &state, &last_mem_pub_ns, std.Io.Timestamp.now(io, .awake).nanoseconds);

    var summary: ExitSummary = .{
        .enabled = state.exit_summary_enabled,
        .focus_layout = state.focus_layout,
        .language = state.language(),
        .no_color = no_color,
        .indexed_colors = state.indexed_colors,
        .cols = vx.window().width,
        // The summary is printed on the shell's canvas after leaving the TUI.
        .tokens = state.tokensFor(.system),
        .total_prompt_tokens = state.session_total_prompt_tokens,
        .total_cached_tokens = state.session_total_cached_tokens,
        .total_completion_tokens = state.session_total_completion_tokens,
        .ctx_pct = @intCast(@min(@as(u32, 100), state.ctx_pct)),
    };
    summary.setVersion(state.chrome.version());
    if (state.workspace_name_len > 0) summary.setWorkspace(state.workspaceName());
    summary.setProvider(state.activeProvider());
    summary.setModel(state.activeModel());

    const end_ms = theme.nowTuiMs(io);
    if (state.session_start_ms > 0 and end_ms >= state.session_start_ms) {
        summary.duration_ms = @intCast(end_ms - state.session_start_ms);
    }
    summary.cache_known = state.session_cache_inputs > 0;
    if (state.session_cache_inputs > 0) {
        summary.kv_hit_pct = @intCast(@min(@as(u64, 100), (summary.total_cached_tokens * 100) / state.session_cache_inputs));
    } else {
        summary.kv_hit_pct = @intCast(@min(@as(u32, 100), state.kv_pct));
    }
    summary.modified_files_count = state.chrome.modified_files.items.len;
    for (state.chrome.modified_files.items) |mf| {
        summary.modified_added +|= mf.added;
        summary.modified_removed +|= mf.removed;
    }
    return summary;
}

pub const TuiBenchMetrics = struct {
    turns: usize,
    details: state_mod.GlobalDetailFold,
    samples: usize,
    visual_rows: usize,
    wall_p50_ns: u64,
    wall_p95_ns: u64,
    wall_p99_ns: u64,
    cpu_p50_ns: u64,
    cpu_p95_ns: u64,
    cpu_p99_ns: u64,
    peak_frame_bytes: usize,
    frame_allocs: usize,
    peak_cache_bytes: usize = 0,
    cold_wall_ns: u64 = 0,
    hot_hit_p50_ns: u64 = 0,
    cache_hits: usize = 0,
    cache_misses: usize = 0,
};

pub const TuiBenchLayout = enum { legacy, focus, settings };

pub fn benchmarkRenderFrames(
    io: std.Io,
    gpa: std.mem.Allocator,
    turns: usize,
    details: state_mod.GlobalDetailFold,
    sample_iters: usize,
) !TuiBenchMetrics {
    return benchmarkRenderScenario(io, gpa, turns, details, sample_iters, .legacy);
}

pub fn benchmarkRenderScenario(
    io: std.Io,
    gpa: std.mem.Allocator,
    turns: usize,
    details: state_mod.GlobalDetailFold,
    sample_iters: usize,
    scenario: TuiBenchLayout,
) !TuiBenchMetrics {
    const samples = @max(@as(usize, 1), sample_iters);
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    state.view_mode = .compact;
    state.setGlobalDetailFold(details);
    if (scenario != .legacy) {
        state.focus_layout = true;
        state.chrome.sidebar_hidden = true;
        state.timeline_prefs = TuiAppState.focus_defaults;
        state.panel.fixed_height = theme.Layout.focus_panel_height;
        if (scenario == .settings) {
            state.panel.openTab(.config);
            state.panel.selectConfig(.model);
        }
    }
    var client = serve.Client.connectFd(gpa, io, -1);
    try populateBenchSession(gpa, &state, &client, turns, scenario != .legacy);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    vx.sgr = .legacy;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    defer vx.deinit(gpa, &out.writer);
    try vx.resize(gpa, &out.writer, .{ .rows = if (scenario == .legacy) 24 else 32, .cols = if (scenario == .legacy) 80 else 120, .x_pixel = 0, .y_pixel = 0 });

    const wall_samples = try gpa.alloc(u64, samples);
    defer gpa.free(wall_samples);
    const cpu_samples = try gpa.alloc(u64, samples);
    defer gpa.free(cpu_samples);

    const warmup: usize = 3;
    var peak_frame_bytes: usize = 0;
    var frame_allocs: usize = 0;
    var cold_wall_ns: u64 = 0;

    for (0..warmup + samples) |iter| {
        if (scenario == .settings) state.panel.moveSetting(false, true);
        out.clearRetainingCapacity();
        var frame_arena: std.heap.ArenaAllocator = .init(gpa);
        defer frame_arena.deinit();
        var fa_counter = mem_mod.CountingAllocator.init(frame_arena.allocator());

        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        try renderFrameWithArena(gpa, fa_counter.allocator(), &vx, &out.writer, &state);
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);

        if (iter == 0) {
            const wd0 = w1.nanoseconds - w0.nanoseconds;
            cold_wall_ns = if (wd0 > 0) @intCast(wd0) else 0;
        }
        if (iter >= warmup) {
            const idx = iter - warmup;
            const wd = w1.nanoseconds - w0.nanoseconds;
            const cd = c1.nanoseconds - c0.nanoseconds;
            wall_samples[idx] = if (wd > 0) @intCast(wd) else 0;
            cpu_samples[idx] = if (cd > 0) @intCast(cd) else 0;
            peak_frame_bytes = @max(peak_frame_bytes, fa_counter.bytes_allocated);
            frame_allocs = @max(frame_allocs, fa_counter.alloc_calls);
        }
    }

    std.mem.sort(u64, wall_samples, {}, std.sort.asc(u64));
    std.mem.sort(u64, cpu_samples, {}, std.sort.asc(u64));
    const wall_p50 = wall_samples[@min(samples - 1, (samples * 50) / 100)];

    return .{
        .turns = turns,
        .details = details,
        .samples = samples,
        .visual_rows = state.timeline_vp.total_items,
        .wall_p50_ns = wall_p50,
        .wall_p95_ns = wall_samples[@min(samples - 1, (samples * 95) / 100)],
        .wall_p99_ns = wall_samples[@min(samples - 1, (samples * 99) / 100)],
        .cpu_p50_ns = cpu_samples[@min(samples - 1, (samples * 50) / 100)],
        .cpu_p95_ns = cpu_samples[@min(samples - 1, (samples * 95) / 100)],
        .cpu_p99_ns = cpu_samples[@min(samples - 1, (samples * 99) / 100)],
        .peak_frame_bytes = peak_frame_bytes,
        .frame_allocs = frame_allocs,
        .peak_cache_bytes = state.row_cache.last_build_bytes,
        .cold_wall_ns = cold_wall_ns,
        .hot_hit_p50_ns = wall_p50,
        .cache_hits = state.row_cache.hits,
        .cache_misses = state.row_cache.misses,
    };
}

/// Event pattern driven between two painted frames by `benchmarkFrameScenario`.
pub const FrameScenario = enum { idle, typing, scroll, stream, resize, stream_big_turn };

pub const Pctl = struct { p50: u64 = 0, p95: u64 = 0, p99: u64 = 0, max: u64 = 0 };

/// Per-frame cost of the real event→paint pipeline (focus workbench layout, default settings).
/// All counters are measured per frame; `l0_*` is the heap allocator, `arena_*` the frame arena.
pub const FrameBenchMetrics = struct {
    scenario: FrameScenario,
    turns: usize,
    cols: u16,
    rows: u16,
    frames: usize,
    visual_rows: usize,
    cold_wall_ns: u64,
    cold_cpu_ns: u64,
    cold_term_bytes: usize,
    cold_arena_allocs: usize,
    cold_l0_allocs: usize,
    cold_l0_bytes: usize,
    wall: Pctl,
    cpu: Pctl,
    event_cpu: Pctl,
    arena_allocs: Pctl,
    arena_bytes: Pctl,
    l0_allocs: Pctl,
    l0_bytes: Pctl,
    event_l0_allocs: Pctl,
    event_l0_bytes: Pctl,
    term_bytes: Pctl,
    term_bytes_mean: u64,
    cache_hits: usize,
    cache_misses: usize,
};

/// Builds a `turns`-turn session, paints one cold frame, then measures `frames` frames of `scenario`
/// (event dispatch + optional stream drain + `renderFrameWithArena`). Mirrors the main loop's batching.
pub fn benchmarkFrameScenario(
    io: std.Io,
    gpa: std.mem.Allocator,
    turns: usize,
    cols: u16,
    rows: u16,
    scenario: FrameScenario,
    frames: usize,
) !FrameBenchMetrics {
    const n = @max(@as(usize, 1), frames);
    var counting = mem_mod.CountingAllocator.init(gpa);
    const l0 = counting.allocator();
    var state = TuiAppState.init(false);
    defer state.deinit(l0);
    state.view_mode = .compact;
    state.focus_layout = true;
    state.chrome.sidebar_hidden = true;
    state.timeline_prefs = TuiAppState.focus_defaults;
    state.panel.fixed_height = theme.Layout.focus_panel_height;
    state.io_opt = io;
    state.md.io_opt = io;
    state.stream_pacing_enabled = true;
    var client = serve.Client.connectFd(gpa, io, -1);
    try populateBenchSession(l0, &state, &client, turns, true);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    vx.sgr = .legacy;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    defer vx.deinit(gpa, &out.writer);
    try vx.enterAltScreen(&out.writer);
    try resizeScreen(l0, &vx, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();
    var fa_counter = mem_mod.CountingAllocator.init(frame_arena.allocator());

    var probe: FrameProbe = .{ .io = io, .counting = &counting, .fa = &fa_counter, .arena = &frame_arena, .vx = &vx, .out = &out, .state = &state };
    out.clearRetainingCapacity();
    const cold = try probe.render(l0);

    if (scenario == .stream or scenario == .stream_big_turn) {
        try state.md.appendUserMessage(l0, "Stream a long answer");
        state.is_running = true;
    }
    if (scenario == .stream_big_turn) {
        // One very long assistant answer is already on screen when the live stream continues.
        var blk: usize = 0;
        var fed: usize = 0;
        while (fed < 256 * 1024) : (blk += 1) {
            const piece = bench_md_blocks[blk % bench_md_blocks.len];
            try state.md.feedText(l0, piece);
            try state.md.feedText(l0, "\n\n");
            fed += piece.len + 2;
        }
        _ = try probe.render(l0);
    }
    const warmup: usize = 8;
    const wall = try gpa.alloc(u64, n * 12);
    defer gpa.free(wall);
    const cpu = wall[n .. 2 * n];
    const evt_cpu = wall[2 * n .. 3 * n];
    const arena_allocs = wall[3 * n .. 4 * n];
    const arena_bytes = wall[4 * n .. 5 * n];
    const l0_allocs = wall[5 * n .. 6 * n];
    const l0_bytes = wall[6 * n .. 7 * n];
    const ev_allocs = wall[7 * n .. 8 * n];
    const ev_bytes = wall[8 * n .. 9 * n];
    const term = wall[9 * n .. 10 * n];
    var term_sum: u64 = 0;

    for (0..warmup + n) |iter| {
        counting.resetCounts();
        out.clearRetainingCapacity();
        const e0 = std.Io.Clock.cpu_thread.now(io);
        try driveBenchEvent(scenario, iter, l0, &vx, &out.writer, &client, &state, cols, rows);
        const e1 = std.Io.Clock.cpu_thread.now(io);
        const ev_a = counting.alloc_calls;
        const ev_b = counting.bytes_allocated;
        const s = try probe.render(l0);
        if (iter < warmup) continue;
        const i = iter - warmup;
        wall[i] = s.wall_ns;
        cpu[i] = s.cpu_ns;
        evt_cpu[i] = nsSince(e0, e1);
        arena_allocs[i] = s.arena_allocs;
        arena_bytes[i] = s.arena_bytes;
        l0_allocs[i] = s.l0_allocs;
        l0_bytes[i] = s.l0_bytes;
        ev_allocs[i] = ev_a;
        ev_bytes[i] = ev_b;
        term[i] = s.term_bytes;
        term_sum += s.term_bytes;
    }
    const term_mean = term_sum / n;

    return .{
        .scenario = scenario,
        .turns = turns,
        .cols = cols,
        .rows = rows,
        .frames = n,
        .visual_rows = state.timeline_vp.total_items,
        .cold_wall_ns = cold.wall_ns,
        .cold_cpu_ns = cold.cpu_ns,
        .cold_term_bytes = cold.term_bytes,
        .cold_arena_allocs = cold.arena_allocs,
        .cold_l0_allocs = cold.l0_allocs,
        .cold_l0_bytes = cold.l0_bytes,
        .wall = pctl(wall[0..n]),
        .cpu = pctl(cpu),
        .event_cpu = pctl(evt_cpu),
        .arena_allocs = pctl(arena_allocs),
        .arena_bytes = pctl(arena_bytes),
        .l0_allocs = pctl(l0_allocs),
        .l0_bytes = pctl(l0_bytes),
        .event_l0_allocs = pctl(ev_allocs),
        .event_l0_bytes = pctl(ev_bytes),
        .term_bytes = pctl(term),
        .term_bytes_mean = term_mean,
        .cache_hits = state.row_cache.hits,
        .cache_misses = state.row_cache.misses,
    };
}

pub const HugeBenchMetrics = struct {
    kind: enum { markdown, diff_unified, diff_split },
    input_bytes: usize,
    input_lines: usize,
    cols: u16,
    /// markdown: MarkdownStreamState ingest. diff: layoutRows.
    build_wall_ns: u64,
    build_cpu_ns: u64,
    build_allocs: usize,
    build_bytes: usize,
    /// markdown only: first (cache-building) frame / steady frame afterwards.
    cold_frame_wall_ns: u64 = 0,
    cold_frame_cpu_ns: u64 = 0,
    cold_frame_l0_allocs: usize = 0,
    hot_frame_wall_ns: u64 = 0,
    rows: usize = 0,
};

/// Ingests ~`bytes` of mixed markdown as one assistant message, then paints cold and hot frames.
pub fn benchmarkHugeMarkdown(io: std.Io, gpa: std.mem.Allocator, bytes: usize, cols: u16, rows: u16) !HugeBenchMetrics {
    var counting = mem_mod.CountingAllocator.init(gpa);
    const l0 = counting.allocator();
    var state = TuiAppState.init(false);
    defer state.deinit(l0);
    state.view_mode = .compact;
    state.focus_layout = true;
    state.chrome.sidebar_hidden = true;
    state.timeline_prefs = TuiAppState.focus_defaults;
    state.timeline_prefs.fold_long_messages = false;
    state.panel.fixed_height = theme.Layout.focus_panel_height;
    state.io_opt = io;
    state.md.io_opt = io;

    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(gpa);
    var lines: usize = 0;
    var blk: usize = 0;
    while (doc.items.len < bytes) : (blk += 1) {
        const piece = bench_md_blocks[blk % bench_md_blocks.len];
        try doc.appendSlice(gpa, piece);
        try doc.print(gpa, "\n(block {d})\n\n", .{blk});
        lines += std.mem.count(u8, piece, "\n") + 3;
    }

    try state.md.appendUserMessage(l0, "Summarize the whole repository");
    counting.resetCounts();
    const f0 = std.Io.Clock.awake.now(io);
    const fc0 = std.Io.Clock.cpu_thread.now(io);
    var off: usize = 0;
    while (off < doc.items.len) {
        const end = @min(doc.items.len, off + 8192);
        try state.md.feedText(l0, doc.items[off..end]);
        off = end;
    }
    try state.md.flushPending(l0);
    const fc1 = std.Io.Clock.cpu_thread.now(io);
    const f1 = std.Io.Clock.awake.now(io);
    const build_allocs = counting.alloc_calls;
    const build_bytes = counting.bytes_allocated;

    var client = serve.Client.connectFd(gpa, io, -1);
    _ = &client;
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    vx.sgr = .legacy;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    defer vx.deinit(gpa, &out.writer);
    try vx.enterAltScreen(&out.writer);
    try resizeScreen(l0, &vx, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();
    var fa_counter = mem_mod.CountingAllocator.init(frame_arena.allocator());
    var probe: FrameProbe = .{ .io = io, .counting = &counting, .fa = &fa_counter, .arena = &frame_arena, .vx = &vx, .out = &out, .state = &state };
    out.clearRetainingCapacity();
    const cold = try probe.render(l0);
    var hot_min: u64 = std.math.maxInt(u64);
    for (0..5) |_| hot_min = @min(hot_min, (try probe.render(l0)).wall_ns);
    return .{
        .kind = .markdown,
        .input_bytes = doc.items.len,
        .input_lines = lines,
        .cols = cols,
        .build_wall_ns = nsSince(f0, f1),
        .build_cpu_ns = nsSince(fc0, fc1),
        .build_allocs = build_allocs,
        .build_bytes = build_bytes,
        .cold_frame_wall_ns = cold.wall_ns,
        .cold_frame_cpu_ns = cold.cpu_ns,
        .cold_frame_l0_allocs = cold.l0_allocs,
        .hot_frame_wall_ns = hot_min,
        .rows = state.timeline_vp.total_items,
    };
}

/// Lays out a synthetic diff of about `diff_lines` changed lines (`split` selects side-by-side rows).
pub fn benchmarkHugeDiff(io: std.Io, gpa: std.mem.Allocator, diff_lines: usize, split: bool) !HugeBenchMetrics {
    var data: std.heap.ArenaAllocator = .init(gpa);
    defer data.deinit();
    const da = data.allocator();
    const per_side: usize = 10;
    const hunk_count = @max(@as(usize, 1), diff_lines / (per_side * 2));
    const hunks = try da.alloc(diff_mod.Hunk, hunk_count);
    var bytes: usize = 0;
    var total_lines: usize = 0;
    for (hunks, 0..) |*h, hi| {
        const ls = try da.alloc(diff_mod.Line, 6 + per_side * 2);
        var k: usize = 0;
        for (0..3) |c| {
            ls[k] = .{ .op = .ctx, .text = try da.print("    // context {d}.{d} unchanged line of source text", .{ hi, c }) };
            k += 1;
        }
        for (0..per_side) |d| {
            ls[k] = .{ .op = .del, .text = try da.print("    const value_{d}_{d} = computeThing(alpha, beta, {d}) + offset;", .{ hi, d, d }) };
            k += 1;
        }
        for (0..per_side) |d| {
            ls[k] = .{ .op = .add, .text = try da.print("    const value_{d}_{d} = computeThing(alpha, gamma, {d}) * scale;", .{ hi, d, d + 1 }) };
            k += 1;
        }
        for (0..3) |c| {
            ls[k] = .{ .op = .ctx, .text = try da.print("    // trailing {d}.{d} unchanged line of source text", .{ hi, c }) };
            k += 1;
        }
        for (ls) |l| bytes += l.text.len + 1;
        total_lines += ls.len;
        h.* = .{ .old_start = @intCast(hi * 40 + 1), .old_lines = @intCast(ls.len), .new_start = @intCast(hi * 40 + 1), .new_lines = @intCast(ls.len), .lines = ls };
    }
    const d: diff_mod.Diff = .{ .path = "src/huge.zig", .added = @intCast(hunk_count * per_side), .removed = @intCast(hunk_count * per_side), .hunks = hunks };

    var best_wall: u64 = std.math.maxInt(u64);
    var best_cpu: u64 = 0;
    var allocs: usize = 0;
    var abytes: usize = 0;
    var nrows: usize = 0;
    for (0..5) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var counting = mem_mod.CountingAllocator.init(arena.allocator());
        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        const lay = try diff_mod.layoutRows(counting.allocator(), &d, .{ .split = split, .include_file_header = true });
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);
        if (nsSince(w0, w1) < best_wall) {
            best_wall = nsSince(w0, w1);
            best_cpu = nsSince(c0, c1);
        }
        allocs = counting.alloc_calls;
        abytes = counting.bytes_allocated;
        nrows = lay.rows.len;
    }
    return .{
        .kind = if (split) .diff_split else .diff_unified,
        .input_bytes = bytes,
        .input_lines = total_lines,
        .cols = 0,
        .build_wall_ns = best_wall,
        .build_cpu_ns = best_cpu,
        .build_allocs = allocs,
        .build_bytes = abytes,
        .rows = nrows,
    };
}

// ════════════════ § 2 内部事件循环装配与单元测试入口 ════════════════

const layout_mod = @import("tui/layout.zig");
const diff_mod = layout_mod.diff_mod;

const bench_md_blocks = [_][]const u8{
    "# Architecture overview\nThe harness is split into **ten** modules with a strictly acyclic import graph; see `docs/DESIGN.md` for details and [the guide](https://example.com/guide).\n",
    "A long paragraph of prose that has to be wrapped across several visual rows because it contains many words and some `inline code spans` together with *emphasis* and **strong emphasis** so the inline parser has real work to do on every line of the layout pass.\n",
    "- first bullet with `code`\n- second bullet with **bold** text and a link https://example.com/path/to/file.zig:42\n  - nested bullet item\n- third bullet\n",
    "1. step one\n2. step two with a longer explanation that wraps around the terminal width\n3. step three\n",
    "```zig\nconst std = @import(\"std\");\n\npub fn main() !void {\n    var i: usize = 0;\n    while (i < 10) : (i += 1) {\n        std.debug.print(\"{d}\\n\", .{i});\n    }\n}\n```\n",
    "| Name | Kind | Size |\n| --- | :---: | ---: |\n| alpha | module | 1024 |\n| beta | **file** | 2048 |\n| gamma | `dir` | 4096 |\n",
    "> A quoted remark that spans a full line and continues onto the next one for good measure.\n",
    "## 中文段落\n这是一个包含中文、English 和 emoji 🚀 的段落，用于测试宽字符换行与对齐。\n",
};

const FrameSample = struct {
    wall_ns: u64,
    cpu_ns: u64,
    term_bytes: usize,
    arena_allocs: usize,
    arena_bytes: usize,
    l0_allocs: usize,
    l0_bytes: usize,
};

const FrameProbe = struct {
    io: std.Io,
    counting: *mem_mod.CountingAllocator,
    fa: *mem_mod.CountingAllocator,
    arena: *std.heap.ArenaAllocator,
    vx: *vaxis.Vaxis,
    out: *std.Io.Writer.Allocating,
    state: *TuiAppState,

    /// Paints one frame and reports its cost. `out` is only cleared by the caller so event-phase
    /// terminal bytes (queries, cursor color) are counted with the frame they belong to.
    fn render(self: *FrameProbe, l0: std.mem.Allocator) !FrameSample {
        self.counting.resetCounts();
        self.fa.resetCounts();
        const w0 = std.Io.Clock.awake.now(self.io);
        const c0 = std.Io.Clock.cpu_thread.now(self.io);
        try renderFrameWithArena(l0, self.fa.allocator(), self.vx, &self.out.writer, self.state);
        const c1 = std.Io.Clock.cpu_thread.now(self.io);
        const w1 = std.Io.Clock.awake.now(self.io);
        _ = self.arena.reset(.{ .retain_with_limit = 512 * 1024 });
        return .{
            .wall_ns = nsSince(w0, w1),
            .cpu_ns = nsSince(c0, c1),
            .term_bytes = self.out.written().len,
            .arena_allocs = self.fa.alloc_calls,
            .arena_bytes = self.fa.bytes_allocated,
            .l0_allocs = self.counting.alloc_calls,
            .l0_bytes = self.counting.bytes_allocated,
        };
    }
};

fn nsSince(a: std.Io.Timestamp, b: std.Io.Timestamp) u64 {
    const d = b.nanoseconds - a.nanoseconds;
    return if (d > 0) @intCast(d) else 0;
}

fn clearTuiMemoryTelemetry() void {
    const tel = mem_mod.activeTelemetry() orelse return;
    tel.clearTuiSnapshot();
}

fn publishTuiMemoryTelemetry(io: std.Io, state: *const TuiAppState, last_pub_ns: *i96, now_ns: i96) void {
    const tel = mem_mod.activeTelemetry() orelse return;
    if (tel.tui_counter == null) return;
    const stats = state.memoryStats();
    tel.publishTuiSnapshot(io, .{
        .row_cache_capacity_bytes = stats.row_cache_capacity_bytes,
        .frame_arena_capacity_bytes = stats.frame_arena_capacity_bytes,
        .markdown_owned_bytes = stats.markdown_owned_bytes,
        .pending_stream_bytes = stats.pending_stream_bytes,
    });
    last_pub_ns.* = now_ns;
}

fn pctl(samples: []u64) Pctl {
    if (samples.len == 0) return .{};
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const len = samples.len;
    return .{
        .p50 = samples[@min(len - 1, len * 50 / 100)],
        .p95 = samples[@min(len - 1, len * 95 / 100)],
        .p99 = samples[@min(len - 1, len * 99 / 100)],
        .max = samples[len - 1],
    };
}

fn populateBenchSession(gpa: std.mem.Allocator, state: *TuiAppState, client: *serve.Client, turns: usize, with_metrics: bool) !void {
    for (0..turns) |ti| {
        var ubuf: [48]u8 = undefined;
        const umsg = try std.fmt.bufPrint(&ubuf, "Inspect module #{d} implementation details", .{ti + 1});
        try state.md.appendUserMessage(gpa, umsg);
        try state.md.feedThinking(gpa, "checking dependencies and memory lifetimes\n");
        try handleRpcEvent(gpa, state, client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"c1\",\"name\":\"bash\"}}");
        try handleRpcEvent(gpa, state, client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"c1\",\"name\":\"bash\",\"is_error\":false,\"content\":\"L1\\nL2\\nL3\\nL4\\n\"}}");
        try state.md.feedText(
            gpa,
            "## Summary\nParagraph with **bold** and `inline` spans.\n```zig\nconst x = 42;\n```\n| K | V |\n| - | - |\n| a | b |\n",
        );
        if (with_metrics) state.md.currentMetrics().?.record(1280, 131072, false, 1024, 320, false, 222);
    }
    try state.md.flushPending(gpa);
}

const bench_stream_doc =
    "## Streaming answer\nThe quick brown fox jumps over the lazy dog while **bold text** and `inline code` flow in token by token.\n" ++
    "- bullet one with some words\n- bullet two with `code`\n\n```zig\nconst answer = 42;\nfn f(x: u32) u32 { return x + answer; }\n```\n" ++
    "| Col A | Col B |\n| --- | --- |\n| 1 | two |\n\nA closing paragraph that ends the block with a few more words to wrap.\n\n";

fn driveBenchEvent(
    scenario: FrameScenario,
    iter: usize,
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    out_w: *std.Io.Writer,
    client: *serve.Client,
    state: *TuiAppState,
    cols: u16,
    rows: u16,
) !void {
    switch (scenario) {
        .idle => {},
        .typing => {
            const phase = iter % 80;
            const letters = "abcdefghijklmnopqrstuvwxyz";
            const key: vaxis.Key = if (phase < 40)
                .{ .codepoint = letters[phase % 26], .text = letters[phase % 26 ..][0..1] }
            else
                .{ .codepoint = vaxis.Key.backspace };
            try dispatchAppEvent(l0, vx, out_w, client, state, .{ .key_press = key });
        },
        .scroll => {
            const up = (iter / 24) % 2 == 0;
            try dispatchAppEvent(l0, vx, out_w, client, state, .{ .mouse = .{
                .col = @intCast(cols / 2),
                .row = @intCast(rows / 2),
                .button = if (up) .wheel_up else .wheel_down,
                .mods = .{},
                .type = .press,
            } });
        },
        .stream, .stream_big_turn => {
            const step: usize = 24;
            const off = (iter * step) % bench_stream_doc.len;
            const end = @min(bench_stream_doc.len, off + step);
            var jbuf: [512]u8 = undefined;
            var jw: std.Io.Writer = .fixed(&jbuf);
            try std.json.Stringify.value(.{ .jsonrpc = "2.0", .method = "event", .params = .{ .type = "text_delta", .text = bench_stream_doc[off..end] } }, .{}, &jw);
            try handleRpcEvent(l0, state, client, jw.buffered());
            _ = try state.pacer.stepDrain(l0, &state.md, state.frame_pacing.slow);
            state.shimmer_phase +%= 1;
        },
        .resize => {
            const small = iter % 2 == 1;
            const ws: vaxis.Winsize = .{
                .cols = if (small) cols -| 6 else cols,
                .rows = if (small) rows -| 2 else rows,
                .x_pixel = 0,
                .y_pixel = 0,
            };
            queueResize(vx, state, ws);
            try applyPendingResize(l0, vx, state);
        },
    }
}

const Layout = theme.Layout;
const TuiAppState = state_mod.TuiAppState;
const loadLocalTimezone = state_mod.loadLocalTimezone;
const sendPromptRpc = rpc.sendPromptRpc;
const handleRpcEvent = rpc.handleRpcEvent;
const handleMouseEvent = input.handleMouseEvent;
const handleKeyPress = input.handleKeyPress;
const insertSanitizedText = state_mod.insertSanitizedText;
const renderFrame = render.renderFrame;
const renderFrameWithArena = render.renderFrameWithArena;

const AppEvent = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste: []const u8,
    rpc_msg: serve.RpcMessage,
    rpc_eof,
    shimmer_tick,
    focus_in,
    focus_out,
    color_report: vaxis.Color.Report,
    color_scheme: vaxis.Color.Scheme,
};

fn waitingForFirstFrame(state: *const TuiAppState) bool {
    return state.req_session_resume != null or state.req_config_get != null or
        (state.usesTerminalBackground() and state.chrome.system_bg == null);
}

fn queryTerminal(vx: *vaxis.Vaxis, tty: *std.Io.Writer) !void {
    // Some terminals print the payload of an unsupported graphics APC at
    // (0,0). Conceal the probes and clear their cells in the same write,
    // before vaxis waits for replies. Keep the actual graphics negotiation.
    const Probe = struct {
        writer: std.Io.Writer,
        tty: *std.Io.Writer,

        fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
            const self: *@This() = @fieldParentPtr("writer", w);
            const ctl = vaxis.ctlseqs;
            const bytes = w.buffered();
            if (std.mem.indexOf(u8, bytes, ctl.kitty_graphics_query) != null) {
                try self.tty.writeAll(ctl.sync_set ++ ctl.hide_cursor ++ "\x1b[8m");
                try self.tty.writeAll(bytes);
                try self.tty.writeAll(ctl.sgr_reset ++ ctl.home ++ ctl.erase_below_cursor ++ ctl.sync_reset);
            } else try self.tty.writeAll(bytes);
            w.end = 0;
            try self.tty.flush();
        }
    };
    var buf: [1024]u8 = undefined;
    var probe: Probe = .{
        .writer = .{ .buffer = &buf, .vtable = &.{ .drain = std.Io.Writer.fixedDrain, .flush = Probe.flush } },
        .tty = tty,
    };
    try vx.queryTerminal(&probe.writer, .fromSeconds(1));
}

/// Writes a queued OSC 9 / BEL notification (only ever queued while the terminal is unfocused).
fn flushPendingNotify(tty_w: *std.Io.Writer, state: *TuiAppState) void {
    const kind = state.chrome.pending_notify orelse return;
    state.chrome.pending_notify = null;
    if (state.chrome.focused) return;
    chrome_data.writeNotify(tty_w, state.chrome.notify_mode, kind) catch {};
    tty_w.flush() catch {};
}

/// OSC 11 and OSC 12 replies may arrive in either order.
fn applyColorReport(state: *TuiAppState, report: vaxis.Color.Report) void {
    switch (report.kind) {
        .cursor => {
            state.original_cursor_color = report.value;
        },
        .bg => {
            if (std.meta.eql(state.chrome.system_bg, report.value)) return;
            state.chrome.system_bg = report.value;
            state.chrome.system_light = theme.isLightBackground(report.value);
            state.refreshSystemTokensCache();
            if (state.usesTerminalBackground()) {
                state.needs_full_refresh = true;
                state.immediate_render_needed = true;
            }
        },
        else => return,
    }
    const bg = state.chrome.system_bg orelse return;
    const cursor = state.original_cursor_color orelse return;
    const needs_contrast = theme.contrastRatio(cursor, bg) < 3.0;
    if (state.system_cursor_needs_contrast != needs_contrast and state.usesTerminalBackground())
        state.immediate_render_needed = true;
    state.system_cursor_needs_contrast = needs_contrast;
}

fn sameGrid(vx: *const vaxis.Vaxis, ws: vaxis.Winsize) bool {
    return vx.screen.width == ws.cols and vx.screen.height == ws.rows;
}

fn queueResize(vx: *vaxis.Vaxis, state: *TuiAppState, ws: vaxis.Winsize) void {
    if (ws.cols == 0 or ws.rows == 0) return;
    if (state.pending_resize == null and sameGrid(vx, ws)) {
        if (vx.screen.width_pix == ws.x_pixel and vx.screen.height_pix == ws.y_pixel) return;
        // Only native image placement depends on pixels. Mouse events use cells.
        if (state.native_image == null) {
            vx.screen.width_pix = ws.x_pixel;
            vx.screen.height_pix = ws.y_pixel;
            return;
        }
    }
    // Keep a refresh even if a transient shrink returns to the original grid:
    // the terminal may already have discarded cells at the right/bottom edges.
    state.pending_resize = ws;
}

fn resizeScreen(l0: std.mem.Allocator, vx: *vaxis.Vaxis, ws: vaxis.Winsize) !void {
    if (sameGrid(vx, ws)) {
        vx.screen.width_pix = ws.x_pixel;
        vx.screen.height_pix = ws.y_pixel;
    } else {
        // Vaxis.resize flushes an erase before render starts synchronized output.
        // In the alternate screen, render can overwrite every cell (including
        // spaces) in one synchronized frame instead. Keep both terminal shapes.
        std.debug.assert(vx.state.alt_screen);
        const pointer = vx.screen_last.mouse_shape;
        const cursor = vx.screen_last.cursor_shape;
        var buf: [64]u8 = undefined;
        var discard: std.Io.Writer.Discarding = .init(&buf);
        try vx.resize(l0, &discard.writer, ws);
        vx.screen_last.mouse_shape = pointer;
        vx.screen_last.cursor_shape = cursor;
    }
    vx.queueRefresh();
}

fn applyPendingResizeCore(l0: std.mem.Allocator, vx: *vaxis.Vaxis, state: *TuiAppState) !?vaxis.Winsize {
    const ws = state.pending_resize orelse return null;
    try resizeScreen(l0, vx, ws);
    state.pending_resize = null;
    // A reflow changes the transcript coordinates of the tinted cells.
    state.pacer.glow = .{};
    // Never turn a press on the old layout into a click on a different target.
    state.clearMousePress();
    return ws;
}

fn applyPendingResize(l0: std.mem.Allocator, vx: *vaxis.Vaxis, state: *TuiAppState) !void {
    const ws = (try applyPendingResizeCore(l0, vx, state)) orelse return;
    if (mem_mod.isTraceEnabled()) {
        if (state.io_opt) |io| {
            var buf: [160]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"resize\",\"cols\":{d},\"rows\":{d},\"input_to_render_us\":0}}", .{
                mem_mod.traceNowMs(io),
                ws.cols,
                ws.rows,
            })) |line| mem_mod.tryEmitTraceJsonLine(io, .ui, line) else |_| {}
        }
    }
}

const UiTelemetryTracker = struct {
    const slow_frame_threshold_ns: i96 = 16 * std.time.ns_per_ms;
    const slow_frame_cooldown_ns: i96 = 1_000 * std.time.ns_per_ms;

    // Pre-batch snapshot
    prev_panel_open: bool = false,
    prev_panel_tab: DataPanelTab = .config,
    prev_rewind_open: bool = false,
    prev_agents_open: bool = false,
    prev_view_mode: ViewMode = .compact,
    prev_req_turn_send: ?u64 = null,
    prev_req_turn_inject: ?u64 = null,
    prev_interrupt: bool = false,
    prev_child_interrupt: ?u64 = null,
    batch_start_ns: i96 = 0,

    // Pending semantic transitions accumulated until next render (or quit)
    pending_start_ns: i96 = 0,
    pending_panel_open: ?[]const u8 = null,
    pending_panel_close: ?[]const u8 = null,
    pending_view_switch: ?[]const u8 = null,
    pending_prompt_submit: bool = false,
    pending_interrupt: bool = false,
    pending_resize_cols: u16 = 0,
    pending_resize_rows: u16 = 0,
    pending_resize: bool = false,

    // Slow frame throttling/coalescing
    last_slow_emit_ns: i96 = 0,
    slow_coalesced: u32 = 0,

    fn snapshotStep(self: *UiTelemetryTracker, state: *const TuiAppState, start_ns: i96) void {
        self.prev_panel_open = state.panel.open;
        self.prev_panel_tab = state.panel.tab;
        self.prev_rewind_open = state.rewind_panel_open;
        self.prev_agents_open = state.agents_modal_open;
        self.prev_view_mode = state.view_mode;
        self.prev_req_turn_send = state.req_turn_send;
        self.prev_req_turn_inject = state.req_turn_inject;
        self.prev_interrupt = state.turn_interrupt_requested;
        self.prev_child_interrupt = state.req_child_interrupt;
        self.batch_start_ns = start_ns;
    }

    fn notePendingStart(self: *UiTelemetryTracker) void {
        if (self.pending_start_ns == 0) {
            self.pending_start_ns = self.batch_start_ns;
        }
    }

    fn observeStep(self: *UiTelemetryTracker, state: *const TuiAppState) void {
        if (!self.prev_panel_open and state.panel.open) {
            self.notePendingStart();
            self.pending_panel_open = @tagName(state.panel.tab);
        } else if (self.prev_panel_open and state.panel.open and self.prev_panel_tab != state.panel.tab) {
            self.notePendingStart();
            self.pending_panel_open = @tagName(state.panel.tab);
        } else if (self.prev_panel_open and !state.panel.open) {
            self.notePendingStart();
            self.pending_panel_close = @tagName(self.prev_panel_tab);
        }

        if (!self.prev_rewind_open and state.rewind_panel_open) {
            self.notePendingStart();
            self.pending_panel_open = "rewind";
        } else if (self.prev_rewind_open and !state.rewind_panel_open) {
            self.notePendingStart();
            self.pending_panel_close = "rewind";
        }

        if (!self.prev_agents_open and state.agents_modal_open) {
            self.notePendingStart();
            self.pending_panel_open = "agents";
        } else if (self.prev_agents_open and !state.agents_modal_open) {
            self.notePendingStart();
            self.pending_panel_close = "agents";
        }

        if (state.view_mode != self.prev_view_mode) {
            self.notePendingStart();
            self.pending_view_switch = @tagName(state.view_mode);
        }

        if ((state.req_turn_send != self.prev_req_turn_send and state.req_turn_send != null) or
            (state.req_turn_inject != self.prev_req_turn_inject and state.req_turn_inject != null))
        {
            self.notePendingStart();
            self.pending_prompt_submit = true;
        }

        if ((!self.prev_interrupt and state.turn_interrupt_requested) or
            (state.req_child_interrupt != self.prev_child_interrupt and state.req_child_interrupt != null))
        {
            self.notePendingStart();
            self.pending_interrupt = true;
        }
    }

    fn recordResize(self: *UiTelemetryTracker, cols: u16, rows: u16) void {
        self.notePendingStart();
        self.pending_resize = true;
        self.pending_resize_cols = cols;
        self.pending_resize_rows = rows;
    }

    fn flushPendingOnly(self: *UiTelemetryTracker, io: std.Io, end_ns: i96) void {
        if (!mem_mod.isTraceEnabled()) {
            self.clearPending();
            return;
        }
        const ts_ms = mem_mod.traceNowMs(io);
        const input_to_render_us: u64 = if (self.pending_start_ns > 0 and end_ns > self.pending_start_ns)
            @intCast(@divTrunc(end_ns - self.pending_start_ns, 1000))
        else
            0;

        var buf: [256]u8 = undefined;
        if (self.pending_panel_open) |panel_name| {
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"panel_open\",\"panel\":\"{s}\",\"input_to_render_us\":{d}}}", .{
                ts_ms, panel_name, input_to_render_us,
            })) |line| mem_mod.tryEmitTraceJsonLine(io, .ui, line) else |_| {}
        }
        if (self.pending_panel_close) |panel_name| {
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"panel_close\",\"panel\":\"{s}\",\"input_to_render_us\":{d}}}", .{
                ts_ms, panel_name, input_to_render_us,
            })) |line| mem_mod.tryEmitTraceJsonLine(io, .ui, line) else |_| {}
        }
        if (self.pending_view_switch) |view_name| {
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"view_switch\",\"view\":\"{s}\",\"input_to_render_us\":{d}}}", .{
                ts_ms, view_name, input_to_render_us,
            })) |line| mem_mod.tryEmitTraceJsonLine(io, .ui, line) else |_| {}
        }
        if (self.pending_prompt_submit) {
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"prompt_submit\",\"input_to_render_us\":{d}}}", .{
                ts_ms, input_to_render_us,
            })) |line| mem_mod.tryEmitTraceJsonLine(io, .ui, line) else |_| {}
        }
        if (self.pending_interrupt) {
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"interrupt\",\"input_to_render_us\":{d}}}", .{
                ts_ms, input_to_render_us,
            })) |line| mem_mod.tryEmitTraceJsonLine(io, .ui, line) else |_| {}
        }
        if (self.pending_resize) {
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"resize\",\"cols\":{d},\"rows\":{d},\"input_to_render_us\":{d}}}", .{
                ts_ms, self.pending_resize_cols, self.pending_resize_rows, input_to_render_us,
            })) |line| mem_mod.tryEmitTraceJsonLine(io, .ui, line) else |_| {}
        }
        self.clearPending();
    }

    fn flushAfterRender(self: *UiTelemetryTracker, io: std.Io, render_start_ns: i96, render_end_ns: i96) void {
        self.flushPendingOnly(io, render_end_ns);
        if (!mem_mod.isTraceEnabled()) return;

        const render_ns = render_end_ns - render_start_ns;
        if (render_ns > slow_frame_threshold_ns) {
            if (self.last_slow_emit_ns == 0 or (render_end_ns - self.last_slow_emit_ns) >= slow_frame_cooldown_ns) {
                const render_us: u64 = @intCast(@divTrunc(render_ns, 1000));
                const i2r_us: u64 = if (self.batch_start_ns > 0 and render_end_ns > self.batch_start_ns)
                    @intCast(@divTrunc(render_end_ns - self.batch_start_ns, 1000))
                else
                    render_us;
                var buf: [256]u8 = undefined;
                if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"slow_frame\",\"render_us\":{d},\"input_to_render_us\":{d},\"coalesced\":{d}}}", .{
                    mem_mod.traceNowMs(io),
                    render_us,
                    i2r_us,
                    self.slow_coalesced,
                })) |line| mem_mod.tryEmitTraceJsonLine(io, .ui, line) else |_| {}
                self.last_slow_emit_ns = render_end_ns;
                self.slow_coalesced = 0;
            } else {
                self.slow_coalesced +|= 1;
            }
        }
    }

    fn clearPending(self: *UiTelemetryTracker) void {
        self.pending_start_ns = 0;
        self.pending_panel_open = null;
        self.pending_panel_close = null;
        self.pending_view_switch = null;
        self.pending_prompt_submit = false;
        self.pending_interrupt = false;
        self.pending_resize = false;
        self.pending_resize_cols = 0;
        self.pending_resize_rows = 0;
    }
};

fn dispatchAppEvent(
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    tty_w: *std.Io.Writer,
    client: *serve.Client,
    state: *TuiAppState,
    ev: AppEvent,
) !void {
    switch (ev) {
        .winsize => |ws| {
            queueResize(vx, state, ws);
            if (state.pending_resize != null and state.mouse_enabled) state.applied_mouse_enabled = null;
        },
        .mouse => |mouse| {
            const followed = state.usesTerminalBackground();
            const already_immediate = state.immediate_render_needed;
            try input.handleMouseEventWithClient(l0, vx, client, state, mouse);
            if ((mouse.button == .wheel_up or mouse.button == .wheel_down) and !already_immediate and state.immediate_render_needed) {
                state.immediate_render_needed = false;
                state.paced_dirty = true;
            }
            if (!followed and state.usesTerminalBackground()) vx.queryColor(tty_w, .bg) catch {};
        },
        .paste => |txt| {
            // libvaxis now owns framing and delivers one owned payload.
            defer l0.free(txt);
            if (txt.len == 0) return;
            if (mem_mod.isTraceEnabled()) {
                if (state.io_opt) |io| {
                    var buf: [160]u8 = undefined;
                    if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"paste\",\"bytes\":{d}}}", .{
                        mem_mod.traceNowMs(io),
                        txt.len,
                    })) |line| mem_mod.tryEmitTraceJsonLine(io, .ui, line) else |_| {}
                }
            }
            try input.handlePastedText(l0, client, state, txt);
            state.immediate_render_needed = true;
        },
        .rpc_msg => |msg| {
            defer client.freeMessage(msg);
            state.native_graphics = vx.caps.kitty_graphics;
            try handleRpcEvent(l0, state, client, msg.raw_json);
            if (state.pending_png) |png| {
                defer l0.free(png);
                state.pending_png = null;
                if (state.native_image) |old| vx.freeImage(tty_w, old.imageId());
                state.native_image = vx.loadImage(l0, tty_w, .{ .mem = png }) catch blk: {
                    state.preview = null;
                    state.setNotice(state.language().text("Unable to display this PNG", "无法预览这张 PNG 图片"));
                    break :blk null;
                };
            }
        },
        .rpc_eof => try state_mod.applyDisconnect(l0, state),
        .shimmer_tick => {
            state.tick_pending.store(false, .release);
            var changed = false;
            if (state.is_running or state.md.hasActiveActivity()) {
                if (state.io_opt) |io| {
                    const now_ms = theme.nowTuiMs(io);
                    if (state.last_elapsed_tick_ms == 0 or (now_ms - state.last_elapsed_tick_ms) >= 150) {
                        state.last_elapsed_tick_ms = now_ms;
                        changed = true;
                    }
                } else {
                    changed = true;
                }
            }
            if (state.shimmer_enabled and state.pending_question == null and state.pending_approval == null and (state.is_running or state.md.hasActiveActivity() or state.pendingAction() != null)) {
                const anim_period_ms = Layout.activity_tick_ms;
                var due = false;
                if (state.io_opt) |io| {
                    const now_ms = theme.nowTuiMs(io);
                    if (state.last_shimmer_ms == 0 or (now_ms - state.last_shimmer_ms) >= anim_period_ms - 4) {
                        state.last_shimmer_ms = now_ms;
                        due = true;
                    }
                } else {
                    state.shimmer_tick_div +%= 1;
                    if (state.shimmer_tick_div >= Layout.shimmer_tick_divisor) {
                        state.shimmer_tick_div = 0;
                        due = true;
                    }
                }
                if (due) {
                    state.shimmer_phase +%= 1;
                    changed = true;
                }
            }
            if (changed and !needsPacedFrame(state)) state.immediate_render_needed = true;
        },
        .focus_in => {
            // A pane switch or terminal reset can lose tracking without a
            // config change. Ignore repeated focus reports from mode setup.
            if (!state.chrome.focused and state.mouse_enabled) state.applied_mouse_enabled = null;
            state.chrome.focused = true;
            if (state.usesTerminalBackground()) vx.queryColor(tty_w, .bg) catch {};
        },
        .focus_out => {
            state.chrome.focused = false;
            state.clearMousePress();
        },
        .color_report => |report| applyColorReport(state, report),
        .color_scheme => {
            // A terminal appearance change signals when to resample the actual
            // palette. Never mistake our own OSC 12 override for the user's.
            if (state.applied_cursor_color == null) vx.queryColor(tty_w, .cursor) catch {};
            vx.queryColor(tty_w, .bg) catch {};
        },
        .key_press => |key| {
            try handleKeyPress(l0, vx, tty_w, client, state, key);
            state.immediate_render_needed = true;
        },
    }
}

// Reapply the entire mode after a focus or grid change, never on an idle tick.
// The UI hit map uses cells even if a late capability report advertises pixels.
// libvaxis also resets focus reporting when disabling mouse tracking.
fn setTerminalMouse(vx: *vaxis.Vaxis, writer: *std.Io.Writer, enabled: bool) !void {
    if (enabled) {
        vx.caps.sgr_pixels = false;
        try writer.writeAll("\x1b[?1016l");
    }
    try vx.setMouseMode(writer, enabled);
    if (!enabled) {
        try writer.writeAll("\x1b[?1004h");
        try writer.flush();
    }
}

fn resetMousePointer(vx: *vaxis.Vaxis, writer: *std.Io.Writer) void {
    if (vx.screen_last.mouse_shape == .default) return;
    writer.print(vaxis.ctlseqs.osc22_mouse_shape, .{"default"}) catch {};
    vx.screen_last.mouse_shape = .default;
}

/// A6 (Ctrl+G): 把草稿写入临时文件，挂起 TUI（停输入线程、退出 alt screen、恢复 cooked 模式），
/// 在 $VISUAL / $EDITOR（缺省 vi）中编辑，再恢复终端并把结果放回输入框。任一步失败都保留原草稿。
fn runExternalEditor(
    l0: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    loop: *vaxis.Loop(AppEvent),
    state: *TuiAppState,
) void {
    const editor_raw = env_map.get("VISUAL") orelse env_map.get("EDITOR") orelse "vi";
    const editor = if (std.mem.trim(u8, editor_raw, " \t").len == 0) "vi" else editor_raw;

    const draft = state.expandedComposer(l0) catch {
        state.setNotice("editor: out of memory");
        return;
    };
    defer l0.free(draft);

    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const tmp_dir = env_map.get("TMPDIR") orelse "/tmp";
    const path = l0.print("{s}/zbit-edit-{x}.md", .{ std.mem.trimEnd(u8, tmp_dir, "/"), rnd }) catch {
        state.setNotice("editor: out of memory");
        return;
    };
    defer l0.free(path);
    std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = draft,
        .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) },
    }) catch {
        state.setNotice("editor: cannot create temp file");
        return;
    };
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const cmd = l0.print("{s} \"$@\"", .{editor}) catch {
        state.setNotice("editor: out of memory");
        return;
    };
    defer l0.free(cmd);

    // 挂起：先停止输入线程，再让出终端。
    tty_suspended.store(true, .release);
    loop.stop();
    resetMousePointer(vx, tty.writer());
    render.restoreCursorColor(vx, tty.writer(), state) catch {};
    vx.resetState(tty.writer()) catch {};
    tty.writer().flush() catch {};
    if (comptime @import("builtin").os.tag == .linux) {
        _ = std.os.linux.tcsetattr(tty.fd.handle, .FLUSH, &tty.termios);
    } else {
        std.posix.tcsetattr(tty.fd.handle, .FLUSH, tty.termios) catch {};
    }

    var ok = false;
    spawn: {
        var child = std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", cmd, "zbit-editor", path },
        }) catch break :spawn;
        const term = child.wait(io) catch break :spawn;
        ok = term.success();
    }

    // 恢复：raw 模式、alt screen、bracketed paste、鼠标与 kitty 键盘，然后重启输入线程。
    _ = vaxis.Tty.makeRaw(tty.fd.handle) catch {};
    vx.enterAltScreen(tty.writer()) catch {};
    vx.setBracketedPaste(tty.writer(), true) catch {};
    vx.enableDetectedFeatures(tty.writer()) catch {};
    vx.sgr = .legacy;
    state.clearMousePress();
    state.applied_mouse_enabled = null;
    vx.screen_last.cursor_shape = .default;
    tty.writer().flush() catch {};
    state.chrome.focused = true;
    state.pending_resize = null;
    if (tty.getWinsize()) |ws| {
        resizeScreen(l0, vx, ws) catch {};
    } else |_| {}
    vx.queueRefresh();
    loop.start() catch {};
    if (!state.no_color) {
        if (vx.caps.color_scheme_updates) vx.subscribeToColorSchemeUpdates(tty.writer()) catch {};
        vx.queryColor(tty.writer(), .cursor) catch {};
        vx.queryColor(tty.writer(), .bg) catch {};
    }
    tty_suspended.store(false, .release);
    state.immediate_render_needed = true;

    if (!ok) {
        state.setNotice("editor failed or exited non-zero · draft kept");
        return;
    }
    const edited = std.Io.Dir.cwd().readFileAlloc(io, path, l0, .limited(4 * 1024 * 1024)) catch {
        state.setNotice("editor: cannot read result · draft kept");
        return;
    };
    defer l0.free(edited);
    const clean = std.mem.trimEnd(u8, edited, "\r\n");
    state.clearComposerDraft(l0);
    state.composer.appendSlice(l0, clean) catch {
        state.setNotice("editor: out of memory");
        return;
    };
    state.cursor = state.composer.items.len;
    state.history_idx = null;
    state.slash_popup_dismissed = false;
    state.setNotice("draft updated from editor");
}

/// A6: 编辑器挂起期间输入队列被关闭；后台任务据此等待重开而不是退出。
var tty_suspended: std.atomic.Value(bool) = .init(false);

fn rpcReaderTask(io: std.Io, client: *serve.Client, loop: *vaxis.Loop(AppEvent), stop_flag: *std.atomic.Value(bool)) void {
    while (!stop_flag.load(.acquire)) {
        const maybe = client.pollMessage() catch {
            loop.postEvent(.rpc_eof) catch {};
            return;
        };
        if (maybe) |msg| {
            if (stop_flag.load(.acquire)) {
                client.freeMessage(msg);
                return;
            }
            while (true) {
                loop.postEvent(.{ .rpc_msg = msg }) catch {
                    if (tty_suspended.load(.acquire) and !stop_flag.load(.acquire)) {
                        io.sleep(.fromMilliseconds(20), .awake) catch {};
                        continue;
                    }
                    client.freeMessage(msg);
                    return;
                };
                break;
            }
        } else {
            loop.postEvent(.rpc_eof) catch {};
            return;
        }
    }
}

fn needsPacedFrame(state: *const TuiAppState) bool {
    return state.pending_resize != null or state.pacer.hasPending() or state.paced_dirty or state.fold_motion != null;
}

// Publish pacing once per event batch. A renderer or delta must not set
// the active flag before this check and swallow the idle-to-active wakeup.
fn updateFrameTicker(state: *TuiAppState, last_render_ns: i96) void {
    // New stream fragments and resize reports share the next deadline.
    const deadline: i64 = if (needsPacedFrame(state)) @intCast(last_render_ns + state.frame_pacing.interval()) else state.pacer.glow.next_ns;
    const need_anim = state.shimmer_enabled and (state.shimmer_active.load(.acquire) or state.is_running or state.pendingAction() != null);
    const need_elapsed = state.is_running or state.md.hasActiveActivity();
    const next_active = deadline != 0 or need_anim or need_elapsed;
    const prev_deadline = state.frame_deadline_ns.swap(deadline, .acq_rel);
    const prev_active = state.ticker_active.swap(next_active, .acq_rel);
    if ((!prev_active and next_active) or (deadline != 0 and deadline != prev_deadline)) {
        state.wakeTicker();
    }
}

fn frameTickerTask(
    io: std.Io,
    loop: *vaxis.Loop(AppEvent),
    stop_flag: *std.atomic.Value(bool),
    active_flag: *std.atomic.Value(bool),
    frame_deadline: *std.atomic.Value(i64),
    tick_pending: *std.atomic.Value(bool),
    ticker_wake: *std.Io.Event,
) void {
    const anim_tick_ms = Layout.activity_tick_ms;
    var handled_deadline: i64 = 0;
    while (true) {
        if (stop_flag.load(.acquire)) return;
        if (!active_flag.load(.acquire)) {
            ticker_wake.wait(io) catch return;
        } else {
            const deadline = frame_deadline.load(.acquire);
            const sleep_ms = if (deadline != 0) Layout.frame_tick_ms else anim_tick_ms;
            const timeout: std.Io.Timeout = if (deadline != 0 and deadline != handled_deadline)
                .{ .deadline = .{ .raw = .fromNanoseconds(deadline), .clock = .awake } }
            else
                .{ .duration = .{ .raw = .fromMilliseconds(sleep_ms), .clock = .awake } };
            ticker_wake.waitTimeout(io, timeout) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return,
            };
        }
        ticker_wake.reset();
        if (stop_flag.load(.acquire)) return;
        if (!active_flag.load(.acquire)) continue;
        // Waking to arm a frame timer is not itself a request to draw.
        const due = frame_deadline.load(.acquire);
        if (due != 0 and std.Io.Timestamp.now(io, .awake).nanoseconds < due) continue;
        // Do not spin on an expired deadline while a frame is being drawn or
        // the event queue is full. The regular tick remains a fallback.
        handled_deadline = due;
        if (tick_pending.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
            const posted = loop.tryPostEvent(.shimmer_tick) catch {
                tick_pending.store(false, .release);
                if (tty_suspended.load(.acquire)) continue;
                return;
            };
            if (!posted) tick_pending.store(false, .release);
        }
    }
}

test "workbench benchmark includes per-turn metrics, settings navigation and a stable row cache" {
    for ([_]TuiBenchLayout{ .focus, .settings }) |scenario| {
        const m = try benchmarkRenderScenario(std.testing.io, std.testing.allocator, 6, .inherit, 8, scenario);
        try std.testing.expect(m.visual_rows > 0);
        try std.testing.expectEqual(1, m.cache_misses);
        try std.testing.expectEqual(10, m.cache_hits);
    }
}

test "benchmarkRenderFrames measures 80x24 TUI frames cleanly with zero leaks" {
    const m = try benchmarkRenderFrames(std.testing.io, std.testing.allocator, 6, .inherit, 3);
    try std.testing.expectEqual(@as(usize, 6), m.turns);
    try std.testing.expect(m.visual_rows > 0);
    try std.testing.expect(m.peak_frame_bytes > 0);
    try std.testing.expect(m.peak_cache_bytes > 0);
    try std.testing.expect(m.frame_allocs > 0);
    try std.testing.expectEqual(@as(usize, 1), m.cache_misses);
    try std.testing.expect(m.cache_hits >= 5);
}

test "frame scenario benchmark runs every scenario leak-free and reports sane counters" {
    for ([_]FrameScenario{ .idle, .typing, .scroll, .stream, .resize, .stream_big_turn }) |sc| {
        const m = try benchmarkFrameScenario(std.testing.io, std.testing.allocator, 4, 80, 24, sc, 12);
        try std.testing.expectEqual(@as(usize, 12), m.frames);
        try std.testing.expect(m.visual_rows > 0);
        try std.testing.expect(m.cold_term_bytes > 0);
        try std.testing.expect(m.arena_bytes.p50 > 0);
        if (sc == .typing) try std.testing.expect(m.term_bytes.p50 > 0 and m.term_bytes.p50 < 2000);
        if (sc == .idle) try std.testing.expectEqual(@as(u64, 0), m.term_bytes.max);
    }
}

test "huge markdown and diff benchmarks produce rows and are leak-free" {
    const md = try benchmarkHugeMarkdown(std.testing.io, std.testing.allocator, 16 * 1024, 80, 24);
    try std.testing.expect(md.rows > 100 and md.input_lines > 100);
    for ([_]bool{ false, true }) |split| {
        const d = try benchmarkHugeDiff(std.testing.io, std.testing.allocator, 200, split);
        try std.testing.expect(d.rows >= 200 / 2);
    }
}

test "terminal cursor contrast follows OSC 11 and 12 in either order" {
    const bg: vaxis.Color.Report = .{ .kind = .bg, .value = .{ 0, 0, 0 } };
    const ink: vaxis.Color.Report = .{ .kind = .cursor, .value = .{ 16, 16, 16 } };
    for ([_]bool{ true, false }) |bg_first| {
        var st = TuiAppState.init(false);
        defer st.deinit(std.testing.allocator);
        applyColorReport(&st, if (bg_first) bg else ink);
        applyColorReport(&st, if (bg_first) ink else bg);
        try std.testing.expect(st.system_cursor_needs_contrast);
        try std.testing.expectEqualDeep(ink.value, st.original_cursor_color.?);
        applyColorReport(&st, .{ .kind = .bg, .value = .{ 255, 255, 255 } });
        try std.testing.expect(!st.system_cursor_needs_contrast);
    }
}

test "mouse recovery: clear an unfinished press on blur and respect disabled tracking" {
    const gpa = std.testing.allocator;
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var vx = try vaxis.init(std.testing.io, gpa, &env_map, .{});
    defer vx.deinit(gpa, &out.writer);
    var state = TuiAppState.init(true);
    defer state.deinit(gpa);
    var client = serve.Client.connectFd(gpa, std.testing.io, -1);
    for ([_]bool{ false, true }) |enabled| {
        state.applied_mouse_enabled = enabled;
        state.mouse_enabled = enabled;
        state.mouse_press_col = 7;
        state.mouse_press_row = 4;
        state.mouse_drag_moved = true;
        try dispatchAppEvent(gpa, &vx, &out.writer, &client, &state, .focus_out);
        try std.testing.expect(state.mouse_press_col == null and state.mouse_press_row == null and !state.mouse_drag_moved);
        try dispatchAppEvent(gpa, &vx, &out.writer, &client, &state, .focus_in);
        try std.testing.expectEqual(enabled, state.applied_mouse_enabled == null);
        state.applied_mouse_enabled = enabled;
        try dispatchAppEvent(gpa, &vx, &out.writer, &client, &state, .focus_in);
        try std.testing.expect(state.applied_mouse_enabled == enabled);
        try dispatchAppEvent(gpa, &vx, &out.writer, &client, &state, .{ .key_press = .{ .codepoint = 'l', .mods = .{ .ctrl = true } } });
        try std.testing.expectEqual(enabled, state.applied_mouse_enabled == null);
    }
}

test "resize: coalesce cells, preserve terminal shapes and remain idle on duplicate or pixel-only reports" {
    const gpa = std.testing.allocator;
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var vx = try vaxis.init(std.testing.io, gpa, &env_map, .{});
    defer vx.deinit(gpa, &out.writer);
    var state = TuiAppState.init(true);
    defer state.deinit(gpa);
    try vx.enterAltScreen(&out.writer);
    const home: vaxis.Winsize = .{ .cols = 120, .rows = 32, .x_pixel = 960, .y_pixel = 640 };
    const small: vaxis.Winsize = .{ .cols = 40, .rows = 12, .x_pixel = 320, .y_pixel = 240 };
    try resizeScreen(gpa, &vx, home);
    try renderFrame(gpa, &vx, &out.writer, &state);
    const cells = vx.screen.buf.ptr;
    const before = out.written().len;
    state.immediate_render_needed = false;
    var pixels = home;
    pixels.x_pixel += 1;
    for ([_]vaxis.Winsize{ home, pixels, pixels }) |ws| queueResize(&vx, &state, ws);
    updateFrameTicker(&state, 0);
    try std.testing.expect(!state.ticker_active.load(.acquire));
    try std.testing.expect(state.pending_resize == null and !state.immediate_render_needed);
    try std.testing.expectEqual(pixels.x_pixel, vx.screen.width_pix);
    try std.testing.expect(vx.screen.buf.ptr == cells and !vx.refresh);

    state.mouse_press_col = 12;
    state.mouse_press_row = 7;
    queueResize(&vx, &state, small);
    updateFrameTicker(&state, 10);
    const deadline = state.frame_deadline_ns.load(.acquire);
    try std.testing.expectEqual(10 + Layout.frame_interval_ns, deadline);
    queueResize(&vx, &state, home);
    updateFrameTicker(&state, 10);
    try std.testing.expectEqual(deadline, state.frame_deadline_ns.load(.acquire));
    try std.testing.expect(state.ticker_active.load(.acquire));
    try applyPendingResize(gpa, &vx, &state);
    try std.testing.expect(vx.screen.buf.ptr == cells and vx.refresh);
    try std.testing.expect(state.mouse_press_col == null and state.mouse_press_row == null);
    try std.testing.expectEqual(before, out.written().len);
    try renderFrame(gpa, &vx, &out.writer, &state);
    const frame = out.written()[before..];
    try std.testing.expect(std.mem.startsWith(u8, frame, vaxis.ctlseqs.sync_set));
    try std.testing.expect(std.mem.endsWith(u8, frame, vaxis.ctlseqs.sync_reset));
    try std.testing.expect(std.mem.indexOf(u8, frame, vaxis.ctlseqs.erase_below_cursor) == null);

    vx.screen_last.mouse_shape = .text;
    vx.screen_last.cursor_shape = .beam_blink;
    var final = small;
    final.cols += 5;
    queueResize(&vx, &state, small);
    queueResize(&vx, &state, final);
    try std.testing.expect(sameGrid(&vx, home));
    state.pacer.glow.next_ns = 100;
    try applyPendingResize(gpa, &vx, &state);
    try std.testing.expectEqual(@as(i64, 0), state.pacer.glow.next_ns);
    try std.testing.expect(sameGrid(&vx, final) and vx.refresh);
    try std.testing.expect(vx.screen_last.mouse_shape == .text and vx.screen_last.cursor_shape == .beam_blink);
    updateFrameTicker(&state, 0);
    try std.testing.expect(!state.ticker_active.load(.acquire));

    state.native_image = .init(7, 128, 64);
    var zoom = final;
    zoom.y_pixel *= 2;
    queueResize(&vx, &state, zoom);
    try std.testing.expectEqual(zoom, state.pending_resize.?);
    try applyPendingResize(gpa, &vx, &state);
    try std.testing.expectEqual(zoom.y_pixel, vx.screen.height_pix);
}

test "perf: duplicate OSC 11 color report skips full refresh and reuses cached system palette" {
    var st = TuiAppState.init(false);
    defer st.deinit(std.testing.allocator);
    st.theme_mode = .system;

    const bg_report: vaxis.Color.Report = .{ .kind = .bg, .value = .{ 0x10, 0x14, 0x18 } };
    applyColorReport(&st, bg_report);
    try std.testing.expect(st.needs_full_refresh);
    try std.testing.expect(st.immediate_render_needed);
    try std.testing.expectEqualDeep(theme.systemTokens(st.chrome.system_light, st.chrome.system_bg), st.systemPalette());

    st.needs_full_refresh = false;
    st.immediate_render_needed = false;
    applyColorReport(&st, bg_report);
    try std.testing.expect(!st.needs_full_refresh);
    try std.testing.expect(!st.immediate_render_needed);
}

test "Wave 2a tui: approval_required sets batch barrier, rpc_eof finalizes, non-color elapsed tick, and frameTickerTask wakes immediately" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    var state = TuiAppState.init(true);
    defer state.deinit(gpa);
    state.io_opt = io;
    var client = serve.Client.connectFd(gpa, io, -1);

    const raw = try gpa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":88,\"tool_name\":\"bash\"}}");
    try dispatchAppEvent(gpa, &vx, &null_w, &client, &state, .{ .rpc_msg = .{ .raw_json = raw } });
    try std.testing.expect(state.break_event_batch);
    try std.testing.expectEqual(@as(?u64, null), state.presented_approval_id);

    // P1-06: shimmer disabled / NO_COLOR still triggers elapsed redraw on shimmer_tick
    state.shimmer_enabled = false;
    state.is_running = true;
    state.last_elapsed_tick_ms = 0;
    state.immediate_render_needed = false;
    try dispatchAppEvent(gpa, &vx, &null_w, &client, &state, .shimmer_tick);
    try std.testing.expect(state.immediate_render_needed);

    // P1-04 & P1-05 & P2-11: rpc_eof routes through applyDisconnect (flushes pacer, finalizes running tool,
    // clears active + queued interactions, and resets in-flight model switching).
    state.switching_model = true;
    state.req_model_select = 42;
    const raw_q = try gpa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"question_required\",\"question_id\":\"q-eof\",\"question\":\"queued?\",\"options\":[\"a\",\"b\"]}}");
    try dispatchAppEvent(gpa, &vx, &null_w, &client, &state, .{ .rpc_msg = .{ .raw_json = raw_q } });
    try std.testing.expectEqual(@as(usize, 1), state.interaction_queue.items.len);
    try state.md.appendToolStartWithTarget(gpa, "t1", "bash", "sleep 5");
    try state.pacer.enqueueText(gpa, "partial tail");
    try dispatchAppEvent(gpa, &vx, &null_w, &client, &state, .rpc_eof);
    try std.testing.expect(!state.is_running);
    try std.testing.expect(!state.switching_model);
    try std.testing.expectEqual(@as(?u64, null), state.req_model_select);
    try std.testing.expect(state.pending_approval == null);
    try std.testing.expect(state.pending_question == null);
    try std.testing.expectEqual(@as(usize, 0), state.interaction_queue.items.len);
    try std.testing.expectEqual(@as(?u64, null), state.presented_approval_id);
    for (state.md.lines.items) |ln| {
        try std.testing.expect(ln.kind != .tool_running);
    }

    // Wake a parked ticker even with animations disabled, then stop it while idle.
    var dummy_tty: vaxis.Tty = undefined;
    var loop: vaxis.Loop(AppEvent) = .init(io, &dummy_tty, &vx);
    var stop_flag: std.atomic.Value(bool) = .init(false);
    state.ticker_active.store(false, .release);
    var group: std.Io.Group = .init;
    try group.concurrent(io, frameTickerTask, .{ io, &loop, &stop_flag, &state.ticker_active, &state.frame_deadline_ns, &state.tick_pending, &state.ticker_wake });
    state.is_running = true;
    updateFrameTicker(&state, 0);
    const t_ev = try loop.nextEvent();
    try std.testing.expect(t_ev == .shimmer_tick);
    state.is_running = false;
    updateFrameTicker(&state, 0);
    try std.testing.expect(!state.ticker_active.load(.acquire));
    stop_flag.store(true, .release);
    state.wakeTicker();
    loop.stop();
    group.await(io) catch {};
}

test "UiTelemetryTracker emits sanitized semantic ui_action events and coalesces slow_frame" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const trace_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/ui_trace.jsonl", .{tmp.sub_path});

    try std.testing.expect(mem_mod.initTraceFile(io, trace_path, .fromMode(0o600)));
    defer mem_mod.deinitTrace(io);

    var state = TuiAppState.init(true);
    defer state.deinit(gpa);
    try state.composer.appendSlice(gpa, "SECRET_USER_PROMPT_DO_NOT_LEAK");

    var tracker: UiTelemetryTracker = .{};

    // 1. panel_open + view_switch + prompt_submit + interrupt (even when fast RPC clears req_turn_send in same batch)
    tracker.snapshotStep(&state, 1_000_000);
    state.panel.openTab(.context);
    state.view_mode = .verbose;
    state.req_turn_send = 42;
    state.turn_interrupt_requested = true;
    tracker.observeStep(&state);

    tracker.snapshotStep(&state, 1_000_000);
    state.req_turn_send = null;
    tracker.observeStep(&state);
    tracker.flushAfterRender(io, 1_200_000, 1_500_000);

    // 2. panel_close + slow_frame coalescing
    tracker.snapshotStep(&state, 2_000_000);
    state.panel.open = false;
    tracker.observeStep(&state);
    // First slow frame (20ms) emits immediately
    tracker.flushAfterRender(io, 10_000_000, 30_000_000);
    // Second slow frame 100ms later is coalesced
    tracker.snapshotStep(&state, 130_000_000);
    tracker.observeStep(&state);
    tracker.flushAfterRender(io, 130_000_000, 150_000_000);
    // Third slow frame >1000ms later emits with coalesced=1
    tracker.snapshotStep(&state, 1_130_000_000);
    tracker.observeStep(&state);
    tracker.flushAfterRender(io, 1_130_000_000, 1_150_000_000);

    mem_mod.deinitTrace(io);

    const raw = try std.Io.Dir.cwd().readFileAlloc(io, trace_path, gpa, .limited(64 * 1024));
    defer gpa.free(raw);

    try std.testing.expect(std.mem.indexOf(u8, raw, "SECRET_USER_PROMPT_DO_NOT_LEAK") == null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"action\":\"panel_open\",\"panel\":\"context\",\"input_to_render_us\":500") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"action\":\"view_switch\",\"view\":\"verbose\",\"input_to_render_us\":500") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"action\":\"prompt_submit\",\"input_to_render_us\":500") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"action\":\"interrupt\",\"input_to_render_us\":500") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"action\":\"panel_close\",\"panel\":\"context\",\"input_to_render_us\":28000") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"action\":\"slow_frame\",\"render_us\":20000,\"input_to_render_us\":28000,\"coalesced\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"action\":\"slow_frame\",\"render_us\":20000,\"input_to_render_us\":20000,\"coalesced\":1") != null);
}

test "TUI resize, paste, child transcript, telemetry publication, and shutdown preserve allocator ownership" {
    const io = std.testing.io;
    var root_tracker = mem_mod.TrackingAllocator.init(std.testing.allocator);
    var tui_tracker = mem_mod.TrackingAllocator.init(root_tracker.allocator());
    const tui_alloc = tui_tracker.allocator();

    var tel = mem_mod.MemoryTelemetry.init(io, .other, &root_tracker, null, &tui_tracker);
    mem_mod.setActiveTelemetry(&tel);
    defer mem_mod.setActiveTelemetry(null);

    {
        var env_map: std.process.Environ.Map = .init(tui_alloc);
        defer env_map.deinit();

        defer clearTuiMemoryTelemetry();
        var vx = try vaxis.init(io, tui_alloc, &env_map, .{});
        var out: std.Io.Writer.Allocating = .init(tui_alloc);
        defer out.deinit();
        defer vx.deinit(tui_alloc, &out.writer);

        try vx.resize(tui_alloc, &out.writer, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
        try vx.resize(tui_alloc, &out.writer, .{ .rows = 36, .cols = 120, .x_pixel = 0, .y_pixel = 0 });

        var state = TuiAppState.init(false);
        defer state.deinit(tui_alloc);

        try state_mod.insertPastedText(tui_alloc, &state, "line1\nline2\nline3\nline4\nline5");
        try state.md.appendUserMessage(tui_alloc, "Render TUI telemetry test");
        try state.md.feedText(tui_alloc, "## Answer\nDetails with **bold**.\n");
        try state.md.flushPending(tui_alloc);

        try state.child_view.md.feedText(tui_alloc, "### Child Transcript\n- item 1\n");
        try state.child_view.md.flushPending(tui_alloc);
        try state.child_view.recordPendingStreamEvent(tui_alloc, "{\"type\":\"text_delta\",\"delta\":\"chunk\"}");

        try renderFrame(tui_alloc, &vx, &out.writer, &state);

        var last_pub: i96 = 0;
        publishTuiMemoryTelemetry(io, &state, &last_pub, 1234);
        try std.testing.expectEqual(@as(i96, 1234), last_pub);

        const view = tel.captureSnapshot(mem_mod.traceNowMs(io));
        try std.testing.expectEqual(tui_tracker.liveBytes(), view.tui_bytes);
        try std.testing.expect(view.tui_bytes > 0);
        try std.testing.expect(view.tui_bytes <= view.zig_live_bytes.?);
        try std.testing.expect(view.tui_detail_valid);
        try std.testing.expect(view.tui_markdown_owned_bytes > 0);
        try std.testing.expect(view.tui_pending_stream_bytes > 0);
        try std.testing.expect(view.tui_frame_arena_capacity_bytes > 0);
        const tui_sub = view.tui_row_cache_capacity_bytes +
            view.tui_frame_arena_capacity_bytes +
            view.tui_markdown_owned_bytes +
            view.tui_pending_stream_bytes;
        try std.testing.expect(tui_sub <= view.tui_bytes);
    }

    try std.testing.expectEqual(@as(usize, 0), tui_tracker.liveBytes());
    try std.testing.expectEqual(@as(usize, 0), root_tracker.liveBytes());
    const after_view = tel.captureSnapshot(mem_mod.traceNowMs(io));
    try std.testing.expectEqual(@as(usize, 0), after_view.tui_bytes);
    try std.testing.expect(!after_view.tui_detail_valid);
}

test {
    _ = @import("tui/layout.zig");
    _ = @import("tui/state.zig");
    _ = @import("tui/rpc.zig");
    _ = @import("tui/input.zig");
    _ = @import("tui/tests.zig");
    _ = @import("tui/chrome.zig");
    _ = @import("tui/chrome_data.zig");
    _ = @import("tui/chrome_tests.zig");
}
