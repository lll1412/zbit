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
pub const TurnFoldMode = theme.TurnFoldMode;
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
        .system_clipboard_allocator = l0,
    });
    defer vx.deinit(l0, tty.writer());
    defer resetMousePointer(&vx, tty.writer());

    var loop: vaxis.Loop(AppEvent) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    vx.setBracketedPaste(tty.writer(), true) catch {};
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    // 统一使用分号 SGR truecolor (\x1b[38;2;R;G;Bm)，消除不同终端对冒号分隔解析差异导致的背景错乱
    vx.sgr = .legacy;
    // Force standard SGR cell-coordinate mouse mode (?1006h) instead of SGR pixel mode (?1016h).
    // Terminals/multiplexers (tmux, SSH, Rex, VS Code) often report x_pixel/y_pixel == 0 via TIOCGWINSZ,
    // causing vaxis.translateMouse() to pass raw pixel coordinates that miss cell-based hit testing.
    vx.caps.sgr_pixels = false;
    vx.setMouseMode(tty.writer(), true) catch {};
    // Focus reporting (CSI ?1004) drives unfocused-only notifications; restored on exit.
    tty.writer().writeAll("\x1b[?1004h") catch {};
    defer {
        tty.writer().writeAll("\x1b[?1004l") catch {};
        tty.writer().flush() catch {};
    }
    // Query the user's cursor before the first themed frame can change it.
    if (!no_color) {
        vx.queryColor(tty.writer(), .cursor) catch {};
        if (vx.caps.color_scheme_updates) vx.subscribeToColorSchemeUpdates(tty.writer()) catch {};
        vx.queryColor(tty.writer(), .bg) catch {};
    }
    if (tty.getWinsize()) |ws| {
        resizeScreen(l0, &vx, ws) catch {};
    } else |_| {}
    try tty.writer().flush();

    var state = TuiAppState.init(no_color);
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
    try group.concurrent(io, frameTickerTask, .{ io, &loop, &ticker_stop, &state.ticker_active, &state.frame_deadline_ns, &state.tick_pending, &state.ticker_wake });

    try renderFrame(l0, &vx, tty.writer(), &state);
    var last_render_ns: i96 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    updateFrameTicker(&state, last_render_ns);

    var deferred_mouse: ?vaxis.Mouse = null;
    while (!state.should_quit) {
        var ev: AppEvent = if (deferred_mouse) |mouse| .{ .mouse = mouse } else loop.nextEvent() catch break;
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
            try dispatchAppEvent(l0, &vx, tty.writer(), client, &state, ev);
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
            vx.setMouseMode(tty.writer(), state.mouse_enabled) catch {};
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
        const paced = needsPacedFrame(&state);
        const frame_due = paced and (now_ns - last_render_ns) >= state.frame_pacing.interval();
        if (state.immediate_render_needed or frame_due) {
            // Only one drain per eligible frame, never one per RPC or timer wake.
            // An early keyboard paint must not postpone a pending stream forever.
            if (frame_due) _ = try state.pacer.stepDrain(l0, &state.md, state.frame_pacing.slow);
            try applyPendingResize(l0, &vx, &state);
            try renderFrame(l0, &vx, tty.writer(), &state);
            if (frame_due) state.frame_pacing.observe(std.Io.Timestamp.now(io, .awake).nanoseconds - now_ns);
            if (frame_due or !paced) last_render_ns = now_ns;
            state.immediate_render_needed = false;
            state.paced_dirty = false;
        }
        updateFrameTicker(&state, last_render_ns);
    }

    var summary: ExitSummary = .{
        .enabled = state.exit_summary_enabled,
        .focus_layout = state.focus_layout,
        .language = state.language(),
        .no_color = no_color,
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
    fold_mode: TurnFoldMode,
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
    fold_mode: TurnFoldMode,
    sample_iters: usize,
) !TuiBenchMetrics {
    return benchmarkRenderScenario(io, gpa, turns, fold_mode, sample_iters, .legacy);
}

pub fn benchmarkRenderScenario(
    io: std.Io,
    gpa: std.mem.Allocator,
    turns: usize,
    fold_mode: TurnFoldMode,
    sample_iters: usize,
    scenario: TuiBenchLayout,
) !TuiBenchMetrics {
    const samples = @max(@as(usize, 1), sample_iters);
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    state.view_mode = .compact;
    state.turn_fold_override = fold_mode;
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

    for (0..turns) |ti| {
        var ubuf: [48]u8 = undefined;
        const umsg = try std.fmt.bufPrint(&ubuf, "Inspect module #{d} implementation details", .{ti + 1});
        try state.md.appendUserMessage(gpa, umsg);
        try state.md.feedThinking(gpa, "checking dependencies and memory lifetimes\n");
        try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"c1\",\"name\":\"bash\"}}");
        try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"c1\",\"name\":\"bash\",\"is_error\":false,\"content\":\"L1\\nL2\\nL3\\nL4\\n\"}}");
        try state.md.feedText(
            gpa,
            "## Summary\nParagraph with **bold** and `inline` spans.\n```zig\nconst x = 42;\n```\n| K | V |\n| - | - |\n| a | b |\n",
        );
        if (scenario != .legacy) state.md.currentMetrics().?.record(1280, 131072, false, 1024, 320, false, 222);
    }
    try state.md.flushPending(gpa);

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
        .fold_mode = fold_mode,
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

// ════════════════ § 2 内部事件循环装配与单元测试入口 ════════════════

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
    paste_start,
    paste_end,
    paste: []const u8,
    rpc_msg: serve.RpcMessage,
    rpc_eof,
    shimmer_tick,
    focus_in,
    focus_out,
    color_report: vaxis.Color.Report,
    color_scheme: vaxis.Color.Scheme,
};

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

fn applyPendingResize(l0: std.mem.Allocator, vx: *vaxis.Vaxis, state: *TuiAppState) !void {
    const ws = state.pending_resize orelse return;
    try resizeScreen(l0, vx, ws);
    state.pending_resize = null;
    // Never turn a press on the old layout into a click on a different target.
    state.mouse_press_col = null;
    state.mouse_press_row = null;
    if (mem_mod.isTraceEnabled()) {
        if (state.io_opt) |io| {
            var buf: [160]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"resize\",\"cols\":{d},\"rows\":{d}}}", .{
                mem_mod.traceNowMs(io),
                ws.cols,
                ws.rows,
            })) |line| mem_mod.writeTraceJsonLine(io, line) else |_| {}
        }
    }
}

fn dispatchAppEvent(
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    tty_w: *std.Io.Writer,
    client: *serve.Client,
    state: *TuiAppState,
    ev: AppEvent,
) !void {
    switch (ev) {
        .winsize => |ws| queueResize(vx, state, ws),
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
        .paste_start => {
            state.in_paste = true;
            state.paste_buf.clearRetainingCapacity();
        },
        .paste_end => {
            state.in_paste = false;
            defer state.paste_buf.clearRetainingCapacity();
            if (state.paste_buf.items.len > 0) {
                if (mem_mod.isTraceEnabled()) {
                    if (state.io_opt) |io| {
                        var buf: [160]u8 = undefined;
                        if (std.fmt.bufPrint(&buf, "{{\"type\":\"ui_action\",\"ts_ms\":{d},\"action\":\"paste\",\"bytes\":{d}}}", .{
                            mem_mod.traceNowMs(io),
                            state.paste_buf.items.len,
                        })) |line| mem_mod.writeTraceJsonLine(io, line) else |_| {}
                    }
                }
                try input.handlePastedText(l0, client, state, state.paste_buf.items);
                state.immediate_render_needed = true;
            }
        },
        .paste => |txt| {
            defer l0.free(txt);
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
        .rpc_eof => {
            state.is_running = false;
            state.active_turn_epoch = null;
            state.req_turn_send = null;
            state.req_turn_inject = null;
            state.clearPendingTurnPrompt(l0);
            state.clearPendingSteerPrompt(l0);
            state.pending_approval = null;
            state.presented_approval_id = null;
            state.approval_preview.clear();
            if (state.pending_question) |*pq| {
                pq.deinit(l0);
                state.pending_question = null;
            }
            state.shimmer_active.store(false, .release);
            try state_mod.flushStreamPacer(l0, state);
            try state.md.finalizeIncompleteTurn(l0, .failed);
            state.setNotice("disconnected");
            try state.md.feedText(l0, "\n[error] backend connection closed\n");
            try state.md.flushPending(l0);
            state.immediate_render_needed = true;
        },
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
            if (state.motion() and (state.is_running or state.md.hasActiveActivity() or state.pendingAction() != null)) {
                const anim_period_ms: i64 = Layout.frame_tick_ms * @as(i64, Layout.shimmer_tick_divisor);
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
            state.chrome.focused = true;
            if (state.usesTerminalBackground()) vx.queryColor(tty_w, .bg) catch {};
        },
        .focus_out => state.chrome.focused = false,
        .color_report => |report| applyColorReport(state, report),
        .color_scheme => {
            // A terminal appearance change signals when to resample the actual
            // palette. Never mistake our own OSC 12 override for the user's.
            if (state.applied_cursor_color == null) vx.queryColor(tty_w, .cursor) catch {};
            vx.queryColor(tty_w, .bg) catch {};
        },
        .key_press => |key| if (state.in_paste)
            try state_mod.accumulatePasteKey(l0, state, key)
        else {
            try handleKeyPress(l0, vx, tty_w, client, state, key);
            state.immediate_render_needed = true;
        },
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
    vx.setMouseMode(tty.writer(), state.mouse_enabled) catch {};
    vx.screen_last.cursor_shape = .default;
    tty.writer().writeAll("\x1b[?1004h") catch {};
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
    return state.pending_resize != null or state.pacer.hasPending() or state.paced_dirty;
}

// Publish pacing once per event batch. A renderer or delta must not set
// the active flag before this check and swallow the idle-to-active wakeup.
fn updateFrameTicker(state: *TuiAppState, last_render_ns: i96) void {
    // New stream fragments and resize reports share the next deadline.
    const deadline: i64 = if (needsPacedFrame(state)) @intCast(last_render_ns + state.frame_pacing.interval()) else 0;
    const need_anim = state.motion() and (state.shimmer_active.load(.acquire) or state.is_running or state.pendingAction() != null);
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
    const anim_tick_ms: i64 = Layout.frame_tick_ms * @as(i64, Layout.shimmer_tick_divisor);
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
        const m = try benchmarkRenderScenario(std.testing.io, std.testing.allocator, 6, .auto, 8, scenario);
        try std.testing.expect(m.visual_rows > 0);
        try std.testing.expectEqual(1, m.cache_misses);
        try std.testing.expectEqual(10, m.cache_hits);
    }
}

test "benchmarkRenderFrames measures 80x24 TUI frames cleanly with zero leaks" {
    const m = try benchmarkRenderFrames(std.testing.io, std.testing.allocator, 6, .auto, 3);
    try std.testing.expectEqual(@as(usize, 6), m.turns);
    try std.testing.expect(m.visual_rows > 0);
    try std.testing.expect(m.peak_frame_bytes > 0);
    try std.testing.expect(m.peak_cache_bytes > 0);
    try std.testing.expect(m.frame_allocs > 0);
    try std.testing.expectEqual(@as(usize, 1), m.cache_misses);
    try std.testing.expect(m.cache_hits >= 5);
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
    try applyPendingResize(gpa, &vx, &state);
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

    // P1-04 & P1-05 & P2-11: rpc_eof flushes pacer, finalizes running tool, and clears modal/preview
    try state.md.appendToolStartWithTarget(gpa, "t1", "bash", "sleep 5");
    try state.pacer.enqueueText(gpa, "partial tail");
    try dispatchAppEvent(gpa, &vx, &null_w, &client, &state, .rpc_eof);
    try std.testing.expect(!state.is_running);
    try std.testing.expect(state.pending_approval == null);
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

test {
    _ = @import("tui/state.zig");
    _ = @import("tui/rpc.zig");
    _ = @import("tui/input.zig");
    _ = @import("tui/tests.zig");
    _ = @import("tui/chrome.zig");
    _ = @import("tui/chrome_data.zig");
    _ = @import("tui/chrome_tests.zig");
}
