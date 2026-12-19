//! tui/render.zig — Vaxis frame rendering, theme styling, sticky headers, popups, and bottom-docked overlays.

const std = @import("std");
const vaxis = @import("vaxis");
const theme = @import("theme.zig");
const md_mod = @import("markdown.zig");
const comp = @import("composer.zig");
const state_mod = @import("state.zig");
const layout = @import("layout.zig");
const chrome = @import("chrome.zig");
const sidebar = @import("sidebar.zig");
const diff_mod = @import("diff.zig");

const ThemeTokens = theme.ThemeTokens;
const ListViewport = theme.ListViewport;
const Layout = theme.Layout;
const Glyph = theme.Glyph;
const Telemetry = theme.Telemetry;
const DefaultStrings = theme.DefaultStrings;
const formatCompactTokens = theme.formatCompactTokens;
const formatDurationCompact = theme.formatDurationCompact;
const formatProgressBar = theme.formatProgressBar;
const utf8DisplayWidth = theme.utf8DisplayWidth;
const wrapTextToWidth = theme.wrapTextToWidth;
const truncateUtf8ToWidth = theme.truncateUtf8ToWidth;
const nowTuiMs = theme.nowTuiMs;
const CodeTokenKind = md_mod.CodeTokenKind;
const InlineSpan = md_mod.InlineSpan;
const InlineSpanKind = md_mod.InlineSpanKind;
const tokenizeCodeLine = md_mod.tokenizeCodeLine;
const BUILTIN_SLASH_COMMANDS = comp.BUILTIN_SLASH_COMMANDS;
const findActiveAtQuery = comp.findActiveAtQuery;
const filterAtCandidates = comp.filterAtCandidates;
const DataPanelTab = comp.DataPanelTab;
const ConfigGroup = comp.ConfigGroup;
const ConfigFieldId = comp.ConfigFieldId;
const DataPanelState = comp.DataPanelState;
const SlashArgOption = comp.SlashArgOption;
const findActiveSlashArgContext = comp.findActiveSlashArgContext;
const DetectedLink = state_mod.DetectedLink;
const VisibleRowHit = state_mod.VisibleRowHit;
const PendingApproval = state_mod.PendingApproval;
const PendingQuestion = state_mod.PendingQuestion;
const VisualRow = state_mod.VisualRow;
const VisualRowCacheKey = state_mod.VisualRowCacheKey;
const TuiAppState = state_mod.TuiAppState;
const isSlashPopupOpen = state_mod.isSlashPopupOpen;
const isSlashArgPopupOpen = state_mod.isSlashArgPopupOpen;
const isAtPopupOpen = state_mod.isAtPopupOpen;
const collectSlashArgOptions = state_mod.collectSlashArgOptions;
const rebuildVisualRowCache = layout.rebuildVisualRowCache;
const rebuildTailRows = layout.rebuildTailRows;
const visualRowAt = layout.visualRowAt;

pub fn renderShimmerText(
    win: vaxis.Window,
    text: []const u8,
    base_style: vaxis.Style,
    tokens: ThemeTokens,
    shimmer_enabled: bool,
    phase: u32,
    row_off: u16,
    col_off: u16,
) void {
    if (!shimmer_enabled or tokens.mode == .no_color or text.len == 0) {
        _ = win.printSegment(.{ .text = text, .style = base_style }, .{ .row_offset = row_off, .col_offset = col_off });
        return;
    }
    var total_cp: usize = 0;
    var ci: usize = 0;
    while (ci < text.len) {
        const slen = std.unicode.utf8ByteSequenceLength(text[ci]) catch 1;
        ci = @min(text.len, ci + slen);
        total_cp += 1;
    }
    const period: usize = @max(@as(usize, 14), total_cp + 10);
    const center: usize = phase % period;
    var col: u16 = col_off;
    var idx: usize = 0;
    var i: usize = 0;
    while (i < text.len and col < win.width) : (idx += 1) {
        const slen = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const next_i = @min(text.len, i + slen);
        const ch = text[i..next_i];
        const dist = if (idx >= center) idx - center else center - idx;
        var st = base_style;
        st.fg = tokens.shimmerColor(dist);
        _ = win.printSegment(.{ .text = ch, .style = st }, .{ .row_offset = row_off, .col_offset = col });
        col +|= win.gwidth(ch);
        i = next_i;
    }
}

/// Borrowed state and terminal. Hand back the cursor before the shell or editor
/// takes over, even if a live preview never reached the configuration file.
pub fn restoreCursorColor(vx: *vaxis.Vaxis, tty_w: *std.Io.Writer, state: *TuiAppState) !void {
    if (state.applied_cursor_color == null) return;
    if (state.original_cursor_color) |rgb| {
        try vx.setTerminalCursorColor(tty_w, rgb);
    } else {
        try tty_w.writeAll(vaxis.ctlseqs.osc12_reset);
        try tty_w.flush();
    }
    // A later resetState must not overwrite a restored custom cursor with OSC 112.
    vx.state.changed_cursor_color = false;
    state.applied_cursor_color = null;
}

fn syncCursorColor(vx: *vaxis.Vaxis, tty_w: *std.Io.Writer, state: *TuiAppState, tokens: ThemeTokens) !void {
    // Use the palette's primary ink on the draft, search fields and selected
    // settings row. Blinking remains native and never triggers a redraw.
    if (tokens.fg_primary != .rgb or (tokens.mode == .system and !state.system_cursor_needs_contrast)) {
        return restoreCursorColor(vx, tty_w, state);
    }
    const rgb = tokens.fg_primary.rgb;
    if (state.applied_cursor_color) |last| {
        if (std.mem.eql(u8, &last, &rgb)) return;
    }
    try vx.setTerminalCursorColor(tty_w, rgb);
    state.applied_cursor_color = rgb;
}

// Resolve to terminal colors only after composing the whole frame. Theme
// blending, contrast and modal layout need RGB. The diff cache needs the
// same colors that the terminal actually received.
fn presentFrame(vx: *vaxis.Vaxis, tty_w: *std.Io.Writer, indexed: bool) !void {
    if (indexed) {
        for (vx.screen.buf) |*cell| {
            cell.style.fg = theme.indexedColor(cell.style.fg);
            cell.style.bg = theme.indexedColor(cell.style.bg);
        }
    }
    try vx.render(tty_w);
}

pub fn renderFrame(l0: std.mem.Allocator, vx: *vaxis.Vaxis, tty_w: *std.Io.Writer, state: *TuiAppState) !void {
    // 全部每帧临时切片在 frame_arena 上分配，保证借用至 vx.render() 完结（消除 UAF）
    if (state.frame_arena == null) {
        state.frame_arena = std.heap.ArenaAllocator.init(l0);
    }
    defer _ = state.frame_arena.?.reset(.{ .retain_with_limit = 512 * 1024 });
    try renderFrameWithArena(l0, state.frame_arena.?.allocator(), vx, tty_w, state);
}

/// Block-focus highlight: selection background across the card width plus a left marker.
/// `body` is a borrowed window; cells are rewritten in place.
fn paintFocusedRow(body: vaxis.Window, row: u16, card_x: u16, card_w: u16, tokens: anytype, workbench: bool, progress: bool) void {
    var c: u16 = 0;
    while (c < card_w) : (c += 1) {
        const col = card_x + c;
        var cell = body.readCell(col, row) orelse continue;
        cell.style.bg = tokens.selection_bg;
        body.writeCell(col, row, cell);
    }
    // The workbench reserves the first cell for a marker. Reuse it in
    // inspection mode, so selection is also visible without background colors.
    if (card_w > 0 and (workbench or card_x > 0)) {
        // Keep the disclosure caret or spinner in the adjacent spacer.
        // The label and both margins stay put even without footer hints.
        if (progress and workbench and card_w >= 2) {
            if (body.readCell(card_x, row)) |glyph| body.writeCell(card_x + 1, row, glyph);
        }
        body.writeCell(if (workbench) card_x else card_x - 1, row, .{
            .char = .{ .grapheme = "▌", .width = 1 },
            .style = .{ .fg = tokens.accent, .bg = tokens.selection_bg, .bold = true },
        });
    }
}

// Only touch the live answer's last two rows. Reading the already painted
// cells keeps wrapping, terminal grapheme widths, links and hit areas intact.
fn paintStreamGlow(
    body: vaxis.Window,
    tokens: ThemeTokens,
    state: *TuiAppState,
    fresh: bool,
    scroll: usize,
    banner: u16,
    marker_x: u16,
    card_x: u16,
    card_w: u16,
) void {
    const glow = &state.pacer.glow;
    if (!fresh and glow.len == 0) return;
    const cache = &state.row_cache;
    const end = layout.cacheTotalRows(cache) -| cache.footer_rows.len;
    const now = state.md.clock_override_ms orelse nowTuiMs(state.io_opt orelse return);
    if (fresh) {
        // A soft wrap can finish the previous row and start the next in
        // the same paint. Never replay the rest of a catch-up batch.
        const wrapped = glow.edge != null and glow.edge.?.row == end -| 2;
        var idx = @max(scroll, if (wrapped) end -| 2 else end -| 1);
        while (idx < end) : (idx += 1) {
            const vr = layout.cacheVisualRowAt(cache, idx);
            const left = switch (vr.vkind) {
                .paragraph => card_x,
                .heading => card_x +| body.gwidth(vr.prefix),
                .list_item => marker_x +| body.gwidth(vr.prefix),
                .code_line => card_x +| layout.codeStartCol(vr.code_gutter_w),
                else => continue,
            };
            const y: u16 = @intCast(idx - scroll + banner);
            var right = card_x +| (if (vr.vkind == .code_line) card_w -| 2 else @min(card_w, layout.prose_max_cols));
            while (right > left) : (right -= 1) {
                const cell = body.readCell(right - 1, y) orelse break;
                if (!std.mem.eql(u8, cell.char.grapheme, " ") and cell.char.grapheme.len != 0) break;
            }
            glow.add(idx, left, right, now);
        }
    }

    var live: usize = 0;
    for (glow.bands[0..glow.len]) |b| {
        const age = now - b.at_ms;
        if (age < 0 or age >= 120 or b.row < @max(scroll, end -| 2) or b.row >= end) continue;
        switch (layout.cacheVisualRowAt(cache, b.row).vkind) {
            .paragraph, .heading, .list_item, .code_line => {},
            else => continue,
        }
        const y: u16 = @intCast(b.row - scroll + banner);
        var tinted = false;
        var x = b.left;
        while (x < b.right) : (x += 1) {
            var cell = body.readCell(x, y) orelse continue;
            if (cell.link.uri.len != 0 or !cell.style.fg.eql(tokens.fg_primary) or
                cell.char.grapheme.len == 0 or std.mem.eql(u8, cell.char.grapheme, " ")) continue;
            const ink = tokens.streamInk(@intCast(age), b.right - 1 - x);
            if (ink.eql(cell.style.fg)) continue;
            cell.style.fg = ink;
            body.writeCell(x, y, cell);
            tinted = true;
        }
        if (tinted) {
            glow.bands[live] = b;
            live += 1;
        }
    }
    glow.len = live;
    // Let regular token paints carry the effect. Between deltas, schedule
    // only the short fade, without introducing another timer or thread.
    if (live != 0) glow.next_ns = (now + 20) * std.time.ns_per_ms;
}

/// A decode speed needs at least a quarter second of streaming behind it; a ten-token
/// tool-call reply that took a millisecond would read "~10000 tok/s". `tokens / speed` is the
/// sample length in seconds, so `tokens * 4 < speed` means it was shorter than 0.25 s.
fn rateSampleTooShort(tokens: u64, speed: u32) bool {
    return speed > 0 and tokens > 0 and tokens *| 4 < speed;
}

fn turnRate(m: md_mod.TurnMetrics) u32 {
    const speed = m.rate();
    if (m.live_rate == 0 and rateSampleTooShort(m.timed_tokens, speed)) return 0;
    return speed;
}

fn rateLabel(fa: std.mem.Allocator, speed: u32, estimated: bool) ![]const u8 {
    if (speed == 0) return "—";
    return fa.print("{s}{d}", .{ if (estimated) "~" else "", speed });
}

fn sentMessageStyle(tokens: ThemeTokens, focus: bool) vaxis.Style {
    var style = tokens.cardStyle();
    if (focus) style.bg = tokens.bg_input;
    return style;
}

fn renderTimelineUserBubble(
    lang: theme.Language,
    fa: std.mem.Allocator,
    body: vaxis.Window,
    tokens: ThemeTokens,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
    hit_opt: ?*VisibleRowHit,
    focus: bool,
) !void {
    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
    const sent = sentMessageStyle(tokens, focus);
    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = sent });
    if (!focus) {
        const marker: vaxis.Style = .{ .fg = tokens.accent, .bg = sent.bg, .bold = true };
        _ = row_win.printSegment(.{ .text = "┃", .style = marker }, .{ .col_offset = 0 });
        _ = row_win.printSegment(.{ .text = vr.prefix, .style = marker }, .{ .col_offset = 1 });
    }

    var text_limit: u16 = card_w;
    if (!focus and std.mem.eql(u8, vr.prefix, "> ") and vr.turn_num > 0 and card_w >= 28) {
        const shown_turn: u64 = if (vr.turn_id > 0) vr.turn_id else @as(u64, @intCast(vr.turn_num));
        const badge = if (lang == .zh) try fa.print(" 第 {d} 轮 ", .{shown_turn}) else try fa.print(" Turn #{d} ", .{shown_turn});
        const badge_w = row_win.gwidth(badge);
        if (card_w > badge_w + 5) {
            text_limit = card_w -| badge_w -| 1;
            _ = row_win.printSegment(.{
                .text = badge,
                .style = .{ .fg = tokens.accent, .bg = sent.bg, .bold = true },
            }, .{ .col_offset = card_w -| badge_w });
        }
    }
    renderTextWithDetectedLinks(
        row_win,
        vr.text,
        vr.links,
        .{ .fg = tokens.fg_primary, .bg = sent.bg, .bold = true },
        if (focus) tokens.fg_primary else tokens.link,
        0,
        if (focus) Layout.timeline_col_offset else 3,
        text_limit,
        @intCast(@max(@as(i17, 0), row_win.x_off)),
        hit_opt,
    );
}

fn paintFoldBandBackground(
    body: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
) struct { row_win: vaxis.Window, bg: vaxis.Color, rail_fg: vaxis.Color } {
    const has_tonal = (tokens.mode != .no_color and !std.meta.eql(tokens.bg_surface, tokens.bg_canvas));
    const use_elevated_hdr = (!vr.in_group and (vr.vkind == .thinking_header or vr.vkind == .activity_summary) and vr.fold_rail == .top and tokens.mode != .no_color and tokens.bg_card != .default);
    const row_bg = if (use_elevated_hdr)
        tokens.bg_card
    else if (has_tonal and tokens.bg_surface != .default)
        tokens.bg_surface
    else
        tokens.bg_canvas;
    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_secondary, .bg = row_bg } });
    const rail_fg: vaxis.Color = if (vr.in_group)
        tokens.border_focus
    else if (vr.vkind == .thinking_header)
        (if (vr.is_active and state.shimmer_enabled and tokens.mode != .no_color)
            tokens.pulse(.thinking, state.shimmer_phase)
        else
            tokens.accent_alt)
    else if (vr.is_active and state.shimmer_enabled and tokens.mode != .no_color)
        tokens.pulse(.tool, state.shimmer_phase)
    else if (vr.level == 2)
        tokens.err
    else
        tokens.border_focus;
    if (card_w > 0) {
        if (vr.in_group) {
            const outer_glyph: []const u8 = if (vr.outer_rail == .bottom) "╰" else "│";
            _ = row_win.printSegment(.{
                .text = outer_glyph,
                .style = .{ .fg = rail_fg, .bg = row_bg },
            }, .{ .row_offset = 0, .col_offset = 0 });
            if (vr.fold_rail == .top and card_w > 4) {
                _ = row_win.printSegment(.{
                    .text = "╭",
                    .style = .{ .fg = tokens.accent_alt, .bg = row_bg },
                }, .{ .row_offset = 0, .col_offset = 4 });
            }
        } else if (vr.fold_rail == .top) {
            _ = row_win.printSegment(.{
                .text = "╭",
                .style = .{ .fg = rail_fg, .bg = row_bg },
            }, .{ .row_offset = 0, .col_offset = 0 });
        }
    }
    return .{ .row_win = row_win, .bg = row_bg, .rail_fg = rail_fg };
}

// A single rail spans the whole expanded group. Every row gets its own
// character cell, including nested tool output, diffs and continuation rows.
fn paintFoldTree(body: vaxis.Window, tokens: ThemeTokens, vr: VisualRow, row: u16, x: u16, width: u16) void {
    const rail = if (vr.in_group) vr.outer_rail else vr.fold_rail;
    // The header owns the marker cell even when details are open.
    if (width == 0 or rail == .top or (!vr.in_group and rail == .none)) return;
    const branch = vr.in_group and (vr.vkind == .tool_header or vr.vkind == .thinking_header);
    const glyph: []const u8 = switch (rail) {
        .bottom, .footer => "╰",
        else => if (branch) "├" else "│",
    };
    const style: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_canvas };
    body.writeCell(x, row, .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = style });
}

const LiveStep = struct {
    label: []const u8,
    short_label: []const u8 = "",
    detail: []const u8 = "",
    kind: enum { thought, tool, command, summary } = .tool,
    tool_count: u32 = 0,
    symbol: ?[]const u8 = null,
    failed: bool = false,
};

fn oneLine(fa: std.mem.Allocator, text: []const u8) ![]const u8 {
    const clean = try theme.sanitizeTerminalText(fa, text);
    std.mem.replaceScalar(u8, clean, '\n', ' ');
    std.mem.replaceScalar(u8, clean, '\t', ' ');
    return std.mem.trim(u8, clean, " ");
}

fn toolStep(fa: std.mem.Allocator, lang: theme.Language, step: *const md_mod.RenderedLine) !LiveStep {
    const shell = md_mod.isShellToolName(step.text);
    const target = if (std.mem.eql(u8, step.text, "todo") and std.mem.startsWith(u8, step.tool_target, "{")) "" else step.tool_target;
    const clean = try oneLine(fa, target);
    const failed = step.kind == .tool_err;
    const action = md_mod.toolAction(lang, step.text);
    const label = if (step.kind == .tool_running) action else if (step.cancelled)
        lang.text("Cancelled", "已取消")
    else if (failed)
        (if (shell) lang.text("Command failed", "命令失败") else try lang.print(fa, "{s} failed", "{s}失败", .{action}))
    else if (shell)
        lang.text("Command finished", "命令完成")
    else if (std.mem.eql(u8, step.text, "read"))
        lang.text("Read", "已读取")
    else
        try lang.print(fa, "{s} finished", "{s}完成", .{action});
    const detail = if (failed and step.exit_code != null)
        try lang.print(fa, "{s} · exit {d}", "{s} · 退出码 {d}", .{ clean, step.exit_code.? })
    else
        clean;
    return .{ .label = label, .detail = detail, .kind = if (shell) .command else .tool, .failed = failed };
}

fn turnDuration(fa: std.mem.Allocator, buf: *[32]u8, ms: u64) ![]const u8 {
    return if (ms < 100) try fa.print("{d}ms", .{ms}) else formatDurationCompact(buf, ms);
}

fn turnSummary(fa: std.mem.Allocator, lang: theme.Language, m: *const md_mod.TurnMetrics) !LiveStep {
    const count = m.tool_count;
    const calls = if (count == 0) "" else if (count == 1)
        lang.text("1 tool call", "1 次工具调用")
    else
        try lang.print(fa, "{d} tool calls", "{d} 次工具调用", .{count});
    var buf: [32]u8 = undefined;
    const outcome = m.outcome.?;
    const duration = if (m.elapsed_ms) |ms| try turnDuration(fa, &buf, ms) else "";
    const label = switch (outcome) {
        .completed => if (duration.len > 0)
            try lang.print(fa, "Took {s}", "用时 {s}", .{duration})
        else if (calls.len > 0) calls else lang.text("Time not recorded", "未记录用时"),
        .failed => lang.text("Turn failed", "本轮出错"),
        .interrupted => lang.text("Stopped", "已停止"),
    };
    return .{
        .kind = .summary,
        .tool_count = count,
        .symbol = switch (outcome) {
            .completed => Glyph.done,
            .failed => Glyph.failed,
            .interrupted => "■",
        },
        .failed = outcome == .failed,
        .label = label,
        .short_label = switch (outcome) {
            .completed => label[label.len - duration.len ..],
            .failed => lang.text("Failed", "出错"),
            .interrupted => label,
        },
        .detail = if (count > 0 and (outcome != .completed or m.elapsed_ms != null)) try fa.print("· {s}", .{calls}) else "",
    };
}

// One row per turn. Read the current operation from the transcript at paint
// time: changing a spinner or appending a delta never invalidates history.
fn turnStep(fa: std.mem.Allocator, state: *const TuiAppState, md: *const md_mod.MarkdownStreamState, number: usize) !LiveStep {
    const lang = state.language();
    const m = md.metricsFor(number) orelse return .{ .label = "" };
    // A steer creates another prompt inside the same server turn. Only
    // the most recent prompt can own the live marker and any pending input.
    if (m.outcome == null and number != md.turn_starts.items.len)
        return .{ .symbol = "↳", .label = lang.text("Continued below", "已在下方继续") };
    const working: LiveStep = .{ .label = lang.text("Working", "处理中") };
    switch (state.turnPhase(m)) {
        .stopping => return .{ .label = lang.text("Stopping", "正在停止") },
        .ended => return try turnSummary(fa, lang, m),
        .waiting => {
            if (state.pending_approval) |*pa| {
                const action = md_mod.toolAction(lang, pa.toolName());
                const target = try oneLine(fa, try approvalSummary(fa, lang, pa));
                return .{ .symbol = Glyph.question, .label = lang.text("Approval", "等待确认"), .detail = if (target.len == 0 or target[0] == '{') action else try fa.print("{s} {s}", .{ action, target }) };
            }
            if (state.pending_question) |*pq| return .{ .symbol = Glyph.question, .label = lang.text("Question", "等待回答"), .detail = try oneLine(fa, pq.question_buf[0..pq.question_len]) };
        },
        .running => {},
    }
    if (md.active_tools.getLastOrNull()) |tool| {
        if (tool.line_idx < md.lines.items.len and md.lines.items[tool.line_idx].stable_id == tool.stable_id)
            return toolStep(fa, lang, &md.lines.items[tool.line_idx]);
    }
    const lines = md.lines.items[md.last_turn_start_li..];
    switch (m.action) {
        .processing => {},
        .replying => return .{ .label = lang.text("Replying", "正在回复") },
        .tool => if (m.last_tool) |offset| {
            const i = @as(isize, @intCast(md.last_turn_start_li)) + offset;
            if (i >= 0 and i < md.lines.items.len) {
                const line = &md.lines.items[@intCast(i)];
                const visible = state.timeline_prefs.detail.category(layout.toolCategory(line.text)).placement != .hidden;
                if (line.kind == .tool_err or (line.kind == .tool_ok and visible))
                    return toolStep(fa, lang, line);
            }
        },
        .thinking => {
            const visible = state.timeline_prefs.detail.thinking.placement != .hidden;
            var text: []const u8 = if (visible and md.in_thinking) std.mem.trim(u8, md.line_buf.items, " \t\r\n") else "";
            if (visible and text.len == 0) {
                if (m.last_thought) |i| {
                    if (i < lines.len and lines[i].kind == .thinking) text = std.mem.trim(u8, lines[i].text, " \t\r\n");
                }
            }
            return .{ .label = md_mod.thinking(lang), .kind = .thought, .detail = text };
        },
    }
    return working;
}

fn receipt(fa: std.mem.Allocator, win: vaxis.Window, m: *const md_mod.TurnMetrics, width: u16) ![]const u8 {
    const model = try oneLine(fa, m.model[0..m.model_len]);
    var buf: [32]u8 = undefined;
    const elapsed = try turnDuration(fa, &buf, m.elapsed_ms orelse 0);
    const rate = m.receipt_rate orelse if (m.rate_estimated or m.output_estimated) 0 else turnRate(m.*);
    const unit: []const u8 = if (width < 36) "t/s" else "tok/s";
    var suffix = if (rate == 0) try fa.print(" · {s}", .{elapsed}) else try fa.print(" · {s} · {d} {s}", .{ elapsed, rate, unit });
    if (win.gwidth(suffix) + 6 > width) suffix = try fa.print(" · {s}", .{elapsed});
    const budget = width -| win.gwidth(suffix);
    if (budget < 2) return clipSliceToCols(win, elapsed, width);
    const id = try truncateUtf8ToWidth(fa, model, budget);
    return fa.print("{s}{s}", .{ id, suffix });
}

/// Borrowed from the selected transcript or the frame arena. No per-delta
/// layout rebuild, new rows or pointers into the growable line buffer.
fn liveWorkbenchStep(
    fa: std.mem.Allocator,
    state: *const TuiAppState,
    md: *const md_mod.MarkdownStreamState,
    cache: *const state_mod.VisualRowCache,
    running: bool,
    vr: VisualRow,
) !?LiveStep {
    if (vr.vkind == .turn_progress) return try turnStep(fa, state, md, vr.turn_num);
    if (md.metricsFor(vr.turn_num)) |m| if (m.hasProgress()) {
        // Details remain available during a stop or an approval. Only the
        // turn's progress row announces the current operation.
        if (vr.vkind == .thinking_header and vr.is_active)
            return .{ .label = state.language().text("Reasoning", "思考过程"), .symbol = Glyph.dot };
        return null;
    };
    if (vr.turn_num != cache.total_turns or (vr.progress_line == null and !vr.is_active)) return null;
    // Usage can close a thought one event before a tool starts. Keep this
    // header live until the next visible operation, prose, or turn completion.
    if (!vr.is_active and (!running or vr.in_group or md.hasActiveActivity() or
        std.mem.trimStart(u8, md.line_buf.items, " \t\r").len != 0 or
        state.pending_approval != null or state.pending_question != null)) return null;

    const lang = state.language();
    var committed: []const u8 = "";
    if (vr.progress_line) |li| {
        if (li >= md.lines.items.len) return null;
        const step = &md.lines.items[li];
        switch (step.kind) {
            .tool_running, .tool_ok, .tool_err => return try toolStep(fa, lang, step),
            .thinking => committed = step.text,
            else => return null,
        }
    }
    if (vr.fold_key == null or !vr.fold_is_folded or (vr.vkind != .thinking_header and vr.vkind != .activity_summary) or
        state.timeline_prefs.detail.thinking.placement == .hidden) return null;
    const pending = if (md.in_thinking) std.mem.trim(u8, md.line_buf.items, " \t\r\n") else "";
    return .{
        .label = md_mod.thinking(lang),
        .detail = if (pending.len != 0) pending else std.mem.trim(u8, committed, " \t\r\n"),
        .kind = .thought,
    };
}

// Keep the writing edge visible. Bound work on a very long unbroken line,
// and trim by terminal graphemes rather than cutting a wide character in half.
fn liveLineTail(fa: std.mem.Allocator, win: vaxis.Window, line: []const u8, cols: u16) ![]const u8 {
    if (cols == 0) return "";
    var start = line.len -| (@as(usize, cols) * 16 + 64);
    while (start < line.len and line[start] & 0xc0 == 0x80) start += 1;
    var tail = line[start..];
    if (std.mem.indexOfScalar(u8, tail, '\t') != null) {
        const clean = try fa.dupe(u8, tail);
        std.mem.replaceScalar(u8, clean, '\t', ' ');
        tail = clean;
    }
    var width = win.gwidth(tail);
    if (start == 0 and width <= cols) return tail;
    const room = cols -| win.gwidth("…");
    var iter = vaxis.unicode.graphemeIterator(tail);
    while (iter.next()) |g| {
        width -|= win.gwidth(g.bytes(tail));
        if (width <= room) return fa.print("…{s}", .{tail[g.start + g.len ..]});
    }
    return "";
}

// Keep the actual command visible when a long working directory would
// consume the entire row. The original tool summary remains in the transcript.
fn toolPreview(fa: std.mem.Allocator, win: vaxis.Window, target: []const u8, command: bool, cols: u16) ![]const u8 {
    var text = target;
    if (win.gwidth(text) <= cols) return text;
    if (command and std.mem.startsWith(u8, text, "cd ")) {
        if (std.mem.indexOf(u8, text, " && ")) |i| {
            // Only elide a simple directory operand. Preserve compound
            // commands, substitutions and quoted separators on narrow screens.
            if (i > 3 and win.gwidth(text[0..i]) > 5 and
                std.mem.indexOfAny(u8, text[3..i], " \t#;&|$()<>\\'\"\x60\r\n") == null)
                text = try fa.print("cd …{s}", .{text[i..]});
        }
    }
    if (win.gwidth(text) <= cols) return text;
    return fa.print("{s}…", .{clipSliceToCols(win, text, cols -| win.gwidth("…"))});
}

// Pending, thinking and grouped actions share one marker cell. The label
// always starts in the prose column, even on the first and last frames.
fn renderWorkbenchActivity(fa: std.mem.Allocator, body: vaxis.Window, tokens: ThemeTokens, state: *const TuiAppState, vr: VisualRow, row: u16, x: u16, width: u16, live: ?LiveStep) !void {
    const win = body.child(.{ .x_off = @intCast(x), .y_off = @intCast(row), .width = width, .height = 1 });
    const col: u16 = if (vr.in_group) Layout.timeline_col_offset else 0;
    // Expanded groups keep the live spinner on the parent only.
    const symbol = if (live) |step| step.symbol else null;
    const active = vr.is_active or (live != null and symbol == null);
    const expandable = vr.vkind == .turn_progress and vr.fold_key != null;
    const summary = live != null and live.?.kind == .summary;
    const caret_first = summary and std.mem.eql(u8, symbol orelse "", Glyph.done);
    const caret: []const u8 = if (vr.fold_is_folded) "▸" else "▾";
    const glyph: []const u8 = if (expandable and caret_first)
        caret
    else if (symbol) |mark|
        mark
    else if (active)
        (if (vr.in_group) Glyph.dot else state.activityMark())
    else if (vr.level == 2) Glyph.failed else Glyph.done;
    const fg = if (active) tokens.accent else if (vr.level == 2 or (live != null and live.?.failed)) tokens.err else tokens.fg_secondary;
    var style: vaxis.Style = .{ .fg = fg, .bg = tokens.bg_canvas, .bold = active };
    _ = win.printSegment(.{ .text = glyph, .style = style }, .{ .col_offset = col, .wrap = .none });
    var label = if (live) |step| step.label else vr.text;
    if (label.len == 0) return;
    const text_x = col + Layout.timeline_col_offset;
    // Budget for the shortest count before painting the label. At 20
    // columns the elapsed time or failure still needs to fit next to ×N.
    const minimal_count = if (summary and live.?.detail.len != 0)
        try fa.print("×{d}", .{live.?.tool_count})
    else
        "";
    if (minimal_count.len > 0) {
        const gap: u16 = if (expandable and !caret_first) 3 else 1;
        const budget = width -| text_x -| gap -| win.gwidth(minimal_count);
        if (win.gwidth(label) > budget) label = clipSliceToCols(win, live.?.short_label, budget);
    }
    if (live != null and live.?.failed) style.fg = tokens.err;
    _ = win.printSegment(.{ .text = clipSliceToCols(win, label, width -| text_x), .style = style }, .{ .col_offset = text_x, .wrap = .none });
    const step = live orelse return;
    const muted: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_canvas };
    var detail_x = text_x +| win.gwidth(label) +| 1;
    // Keep the spinner in place and the caret beside the action, independent
    // of the length of the streaming preview. The whole row is clickable.
    if (expandable and !caret_first and detail_x < width) {
        _ = win.printSegment(.{ .text = caret, .style = muted }, .{ .col_offset = detail_x, .wrap = .none });
        detail_x +|= 2;
    }
    if (step.detail.len == 0 or detail_x >= width) return;
    const room = width - detail_x;
    if (summary) {
        var calls = step.detail;
        if (win.gwidth(calls) > room) {
            const lang = state.language();
            calls = if (step.tool_count == 1)
                lang.text("· 1 call", "· 工具 1")
            else
                try lang.print(fa, "· {d} calls", "· 工具 {d}", .{step.tool_count});
            if (win.gwidth(calls) > room) calls = minimal_count;
        }
        if (win.gwidth(calls) <= room) _ = win.printSegment(.{ .text = calls, .style = muted }, .{ .col_offset = detail_x, .wrap = .none });
        return;
    }
    const shown = if (step.kind == .thought)
        try liveLineTail(fa, win, step.detail, room)
    else
        try toolPreview(fa, win, step.detail, step.kind == .command, room);
    _ = win.printSegment(.{ .text = shown, .style = muted }, .{ .col_offset = detail_x, .wrap = .none });
}

fn renderTimelineActivityBar(
    fa: std.mem.Allocator,
    body: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
) !void {
    const at = state.row_cache.active_thinking;
    const base_txt: []const u8 = if (vr.is_active and at.grouped_header_active) blk: {
        if (state.md.activeThinkingElapsedMs()) |ems| {
            const live_dur: u64 = at.grouped_base_dur_ms + @as(u64, @intCast(@max(@as(i64, 0), ems)));
            var dbuf: [32]u8 = undefined;
            const raw_live = try fa.print("◐ Thinking · {s} · {d} steps", .{
                formatDurationCompact(&dbuf, live_dur),
                at.grouped_steps,
            });
            break :blk try truncateUtf8ToWidth(fa, raw_live, at.grouped_hdr_budget);
        }
        break :blk vr.text;
    } else vr.text;

    const shown_txt: []const u8 = if (vr.is_active and std.mem.startsWith(u8, base_txt, "◐"))
        try fa.print("{s}{s}", .{ md_mod.brailleSpinner(state.shimmer_phase), base_txt[3..] })
    else
        base_txt;

    const band = paintFoldBandBackground(body, tokens, state, vr, row, card_x, card_w);
    const left_pad: u16 = if (vr.in_group) 4 else 2;
    const text_budget: u16 = card_w -| left_pad;

    if (vr.is_active) {
        const base_st: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = band.bg, .italic = true };
        const clipped = try truncateUtf8ToWidth(fa, shown_txt, text_budget);
        renderShimmerText(band.row_win, clipped, base_st, tokens, state.motion(), state.shimmer_phase, 0, left_pad);
    } else if (std.mem.startsWith(u8, shown_txt, "▸ ") or
        std.mem.startsWith(u8, shown_txt, "▾ ") or
        std.mem.startsWith(u8, shown_txt, Glyph.failed ++ " "))
    {
        const clipped = try truncateUtf8ToWidth(fa, shown_txt, text_budget);
        var col: u16 = left_pad;
        const lead_fg = if (vr.level == 2) tokens.err else tokens.fg_secondary;
        const glyph_len = if (std.mem.indexOfScalar(u8, clipped, ' ')) |space| space + 1 else clipped.len;
        const pfx = clipped[0..glyph_len];
        _ = band.row_win.printSegment(.{ .text = pfx, .style = .{ .fg = lead_fg, .bg = band.bg, .bold = true } }, .{ .row_offset = 0, .col_offset = col });
        col +|= band.row_win.gwidth(pfx);
        if (glyph_len < clipped.len) {
            const rest = clipped[glyph_len..];
            var it = std.mem.splitSequence(u8, rest, " · ");
            var sidx: usize = 0;
            while (it.next()) |seg| : (sidx += 1) {
                if (sidx > 0) {
                    _ = band.row_win.printSegment(.{ .text = " · ", .style = .{ .fg = tokens.fg_muted, .bg = band.bg } }, .{ .row_offset = 0, .col_offset = col });
                    col +|= 3;
                }
                const is_fail = std.mem.indexOf(u8, seg, "failed") != null;
                const seg_st: vaxis.Style = if (is_fail)
                    .{ .fg = tokens.err, .bg = band.bg, .bold = true }
                else if (sidx == 0)
                    .{ .fg = if (vr.level == 2) tokens.err else tokens.fg_secondary, .bg = band.bg }
                else
                    .{ .fg = tokens.fg_muted, .bg = band.bg, .italic = true };
                _ = band.row_win.printSegment(.{ .text = seg, .style = seg_st }, .{ .row_offset = 0, .col_offset = col });
                col +|= band.row_win.gwidth(seg);
            }
        }
    } else {
        const st_fg = if (vr.level == 2) tokens.err else tokens.fg_muted;
        const clipped = try truncateUtf8ToWidth(fa, shown_txt, text_budget);
        _ = band.row_win.printSegment(.{ .text = clipped, .style = .{ .fg = st_fg, .bg = band.bg, .italic = true } }, .{ .row_offset = 0, .col_offset = left_pad });
    }
}

fn renderTimelineThinkingHeader(
    fa: std.mem.Allocator,
    body: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
) !void {
    // Transient pre-token "Working · 0.xs" uses clean canvas shimmer without a fold strip
    if (vr.fold_key == null) {
        const base_st: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_canvas, .italic = true };
        const shown_txt: []const u8 = if (std.mem.indexOf(u8, vr.text, "◐")) |idx|
            try fa.print("{s}{s}{s}", .{ vr.text[0..idx], md_mod.brailleSpinner(state.shimmer_phase), vr.text[idx + 3 ..] })
        else
            vr.text;
        renderShimmerText(body, shown_txt, base_st, tokens, state.motion(), state.shimmer_phase, row, card_x);
        return;
    }

    const band = paintFoldBandBackground(body, tokens, state, vr, row, card_x, card_w);
    const left_pad: u16 = if (vr.in_group) (if (vr.fold_rail == .top) @as(u16, 6) else @as(u16, 4)) else 2;
    const at = state.row_cache.active_thinking;
    const base_txt: []const u8 = if (vr.is_active and at.kind == .standalone and vr.fold_key != null and vr.fold_key.? == at.think_fk) blk: {
        if (state.md.activeThinkingElapsedMs()) |ems| {
            const live_dur: u64 = at.base_dur_ms + @as(u64, @intCast(@max(@as(i64, 0), ems)));
            const live_stats: md_mod.ActivityRunStats = .{
                .has_thinking = true,
                .any_think_active = true,
                .think_dur_ms = live_dur,
            };
            const pt = std.mem.trim(u8, state.md.line_buf.items, " \t\r\n");
            const live_thought: []const u8 = if (pt.len > 0)
                pt
            else if (at.last_committed_thought_li) |li|
                (if (li < state.md.lines.items.len) std.mem.trim(u8, state.md.lines.items[li].text, " \t\r\n") else "")
            else
                "";
            const raw_live = try md_mod.formatThinkingHeaderBounded(state.language(), fa, live_stats, at.fold_is_folded, false, live_thought, at.hdr_budget, false);
            break :blk try truncateUtf8ToWidth(fa, raw_live, at.hdr_budget);
        }
        break :blk vr.text;
    } else vr.text;

    const text_budget: u16 = card_w -| left_pad;
    const raw_shown: []const u8 = if (vr.is_active)
        if (std.mem.indexOf(u8, base_txt, "◐")) |idx|
            try fa.print("{s}{s}{s}", .{ base_txt[0..idx], md_mod.brailleSpinner(state.shimmer_phase), base_txt[idx + 3 ..] })
        else
            base_txt
    else
        base_txt;
    const shown_txt = try truncateUtf8ToWidth(fa, raw_shown, text_budget);

    if (vr.is_active) {
        const base_st: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = band.bg, .italic = true };
        renderShimmerText(band.row_win, shown_txt, base_st, tokens, state.motion(), state.shimmer_phase, 0, left_pad);
    } else if (std.mem.indexOf(u8, shown_txt, "◇")) |dia| {
        var col: u16 = left_pad;
        const pre = shown_txt[0..dia];
        _ = band.row_win.printSegment(.{ .text = pre, .style = .{ .fg = tokens.fg_secondary, .bg = band.bg, .bold = true } }, .{ .row_offset = 0, .col_offset = col });
        col +|= band.row_win.gwidth(pre);
        _ = band.row_win.printSegment(.{ .text = "◇", .style = .{ .fg = tokens.accent_alt, .bg = band.bg } }, .{ .row_offset = 0, .col_offset = col });
        col +|= 1;
        const rest = shown_txt[dia + 3 ..];
        if (std.mem.indexOf(u8, rest, " · ")) |sep| {
            const lbl = rest[0..sep];
            _ = band.row_win.printSegment(.{ .text = lbl, .style = .{ .fg = tokens.fg_primary, .bg = band.bg } }, .{ .row_offset = 0, .col_offset = col });
            col +|= band.row_win.gwidth(lbl);
            _ = band.row_win.printSegment(.{ .text = rest[sep..], .style = .{ .fg = tokens.fg_muted, .bg = band.bg, .italic = true } }, .{ .row_offset = 0, .col_offset = col });
        } else {
            _ = band.row_win.printSegment(.{ .text = rest, .style = .{ .fg = tokens.fg_primary, .bg = band.bg } }, .{ .row_offset = 0, .col_offset = col });
        }
    } else {
        _ = band.row_win.printSegment(.{ .text = shown_txt, .style = .{ .fg = tokens.fg_secondary, .bg = band.bg, .italic = true } }, .{ .row_offset = 0, .col_offset = left_pad });
    }
}

fn toolCategoryIconColor(tool_name: []const u8, level: u8, tokens: ThemeTokens) vaxis.Color {
    if (level == 2) return tokens.err;
    if (level == 3) return tokens.fg_muted;
    if (level == 0) return tokens.accent;
    if (std.mem.eql(u8, tool_name, "bash") or std.mem.eql(u8, tool_name, "shell") or std.mem.eql(u8, tool_name, "exec") or std.mem.eql(u8, tool_name, "run") or std.mem.eql(u8, tool_name, "job")) return tokens.accent;
    if (std.mem.eql(u8, tool_name, "view") or std.mem.eql(u8, tool_name, "open") or std.mem.eql(u8, tool_name, "glob") or std.mem.eql(u8, tool_name, "ls") or std.mem.eql(u8, tool_name, "list")) return tokens.link;
    if (std.mem.eql(u8, tool_name, "patch") or std.mem.eql(u8, tool_name, "replace")) return tokens.warn;
    if (std.mem.eql(u8, tool_name, "grep") or std.mem.eql(u8, tool_name, "search") or std.mem.eql(u8, tool_name, "find") or std.mem.eql(u8, tool_name, "web_search") or std.mem.eql(u8, tool_name, "fetch")) return tokens.accent_alt;
    return tokens.ok;
}

fn renderTimelineSubagentCard(
    fa: std.mem.Allocator,
    body: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
) !void {
    const meta = vr.subagent_meta orelse state_mod.SubagentRowMeta{};
    const is_running = meta.status.isActive();
    const is_err = (meta.status == .failed);
    const is_warn = (meta.status == .interrupted or meta.status == .needs_reconciliation);
    const card_bg = if (tokens.mode == .no_color)
        tokens.bg_surface
    else if (is_err and tokens.bg_err_soft != .default)
        tokens.bg_err_soft
    else if (tokens.bg_card != .default)
        tokens.bg_card
    else
        tokens.bg_surface;
    const pill_bg = if (tokens.mode != .no_color and tokens.bg_card_header != .default) tokens.bg_card_header else card_bg;
    const state_fg = switch (meta.status) {
        .spawned, .running, .waiting => tokens.accent,
        .completed => tokens.ok,
        .failed => tokens.err,
        .interrupted, .needs_reconciliation => tokens.warn,
    };

    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_primary, .bg = card_bg } });

    var col: u16 = 0;
    if (!state.focus_layout) {
        if (card_w >= 2) {
            const rail_fg: vaxis.Color = if (is_err) tokens.err else if (is_warn) tokens.warn else tokens.border_focus;
            const top_rail: []const u8 = if (vr.fold_rail == .top) "╭ " else "  ";
            _ = row_win.printSegment(.{ .text = top_rail, .style = .{ .fg = rail_fg, .bg = card_bg } }, .{ .col_offset = col });
            col = 2;
        }

        const fold_txt: []const u8 = if (vr.fold_key != null)
            (if (vr.fold_is_folded) "▸ " else "▾ ")
        else
            "  ";
        _ = row_win.printSegment(.{ .text = fold_txt, .style = .{ .fg = state_fg, .bg = card_bg, .bold = true } }, .{ .col_offset = col });
        col +|= row_win.gwidth(fold_txt);
    }

    const status_glyph = state.agentMark(meta.status);
    _ = row_win.printSegment(.{ .text = status_glyph, .style = .{ .fg = state_fg, .bg = card_bg, .bold = true } }, .{ .col_offset = col });
    col +|= Layout.timeline_col_offset;

    const role_raw = if (meta.role.len > 0) meta.role else "subagent";
    const role_pill = if (state.focus_layout) role_raw else try fa.print(" {s} ", .{role_raw});
    const status_lbl = meta.status.shortLabel();
    const status_pill = try fa.print(" {s} ", .{status_lbl});
    const role_w = row_win.gwidth(role_pill);
    const status_w = row_win.gwidth(status_pill);

    // Role and status take priority over step/duration telemetry on narrow terminals.
    var right_txt: []const u8 = "";
    var right_w: u16 = 0;
    if (meta.elapsed_ms > 0 or meta.steps > 0) {
        var dbuf: [32]u8 = undefined;
        const dur = if (meta.elapsed_ms > 0) formatDurationCompact(&dbuf, meta.elapsed_ms) else "";
        const full_r = if (meta.elapsed_ms > 0 and meta.steps > 0)
            try fa.print(" {d}s·{s} ", .{ meta.steps, dur })
        else if (meta.steps > 0)
            try fa.print(" {d} steps ", .{meta.steps})
        else
            try fa.print(" {s} ", .{dur});
        const compact_r = if (meta.elapsed_ms > 0)
            try fa.print(" {s} ", .{dur})
        else
            try fa.print(" {d}s ", .{meta.steps});
        const min_main: u16 = col +| role_w +| 1 +| status_w;
        for ([_][]const u8{ full_r, compact_r }) |cand| {
            const cw = row_win.gwidth(cand);
            if (min_main +| cw <= card_w) {
                right_txt = cand;
                right_w = cw;
                break;
            }
        }
    }
    const right_end: u16 = card_w -| right_w;

    if (col + role_w <= right_end) {
        _ = row_win.printSegment(.{ .text = role_pill, .style = .{ .fg = tokens.accent, .bg = pill_bg, .bold = true } }, .{ .col_offset = col });
        col +|= role_w;
    }

    const body_text = if (!is_running and meta.summary.len > 0)
        meta.summary
    else if (meta.objective.len > 0)
        meta.objective
    else
        meta.session_id;
    const status_reserve: u16 = status_w + 2;
    if (body_text.len > 0 and col + 2 < right_end -| status_reserve) {
        _ = row_win.printSegment(.{ .text = " ", .style = .{ .fg = tokens.fg_secondary, .bg = card_bg } }, .{ .col_offset = col });
        col +|= 1;
        const budget: usize = (right_end -| status_reserve) -| col;
        if (budget > 0) {
            const shown = try truncateUtf8ToWidth(fa, body_text, budget);
            const txt_st: vaxis.Style = .{ .fg = tokens.fg_primary, .bg = card_bg, .bold = is_running };
            if (is_running and !state.focus_layout) {
                renderShimmerText(row_win, shown, txt_st, tokens, state.motion(), state.shimmer_phase, 0, col);
            } else {
                _ = row_win.printSegment(.{ .text = shown, .style = txt_st }, .{ .col_offset = col });
            }
            col +|= row_win.gwidth(shown);
        }
    }

    if (col + status_w <= right_end) {
        if (col + 1 + status_w <= right_end) col +|= 1;
        _ = row_win.printSegment(.{ .text = status_pill, .style = .{ .fg = state_fg, .bg = pill_bg, .bold = true } }, .{ .col_offset = col });
    }

    if (right_w > 0 and card_w > right_w + 2) {
        _ = row_win.printSegment(.{ .text = right_txt, .style = .{ .fg = tokens.fg_muted, .bg = card_bg } }, .{ .col_offset = card_w -| right_w });
    }
}

fn renderTimelineToolCard(
    fa: std.mem.Allocator,
    body: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
    md: *const md_mod.MarkdownStreamState,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
) !void {
    const raw_bg = if (vr.in_group)
        (if (vr.level == 2) tokens.bg_err_soft else tokens.bg_surface)
    else switch (vr.level) {
        0 => tokens.bg_card,
        1 => tokens.bg_card,
        2 => tokens.bg_err_soft,
        else => tokens.bg_surface,
    };
    const card_bg = if (tokens.mode == .no_color or raw_bg == .default) tokens.bg_surface else raw_bg;
    const pill_bg = if (tokens.mode != .no_color and tokens.bg_card_header != .default) tokens.bg_card_header else card_bg;
    const state_fg = switch (vr.level) {
        0 => tokens.accent,
        1 => tokens.ok,
        2 => tokens.err,
        else => tokens.fg_muted,
    };

    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_primary, .bg = card_bg } });

    const rail_fg: vaxis.Color = if (vr.level == 2)
        tokens.err
    else if (vr.level == 0 and state.shimmer_enabled and tokens.mode != .no_color)
        tokens.pulse(.tool, state.shimmer_phase)
    else
        tokens.border_focus;

    var col: u16 = 0;
    if (state.focus_layout) {
        col = if (vr.in_group) Layout.timeline_col_offset else 0;
    } else if (vr.in_group) {
        if (card_w >= 4) {
            const outer_txt: []const u8 = if (vr.outer_rail == .bottom) "╰   " else "│   ";
            _ = row_win.printSegment(.{ .text = outer_txt, .style = .{ .fg = tokens.border_focus, .bg = card_bg } }, .{ .col_offset = col });
            col = 4;
            if (vr.fold_rail == .top and card_w >= 6) {
                _ = row_win.printSegment(.{ .text = "╭ ", .style = .{ .fg = rail_fg, .bg = card_bg } }, .{ .col_offset = col });
                col = 6;
            }
        }
    } else if (card_w >= 2) {
        const top_rail: []const u8 = if (vr.fold_rail == .top) "╭ " else "  ";
        _ = row_win.printSegment(.{ .text = top_rail, .style = .{ .fg = rail_fg, .bg = card_bg } }, .{ .col_offset = col });
        col = 2;
    }

    const meta = vr.tool_meta orelse state_mod.ToolRowMeta{ .tool_name = vr.text };
    if (state.focus_layout) {
        const has_progress = if (md.metricsFor(vr.turn_num)) |m| m.hasProgress() else false;
        const icon = if (meta.cancelled) Glyph.stopped else if (vr.level == 0 and !vr.in_group and !has_progress) state.activityMark() else if (vr.level == 2) Glyph.failed else md_mod.toolSemanticIcon(meta.tool_name);
        const fg = if (meta.cancelled) tokens.warn else if (vr.level == 1) toolCategoryIconColor(meta.tool_name, vr.level, tokens) else state_fg;
        _ = row_win.printSegment(.{ .text = icon, .style = .{ .fg = fg, .bg = card_bg, .bold = true } }, .{ .col_offset = col });
        col +|= Layout.timeline_col_offset;
    } else {
        const fold_txt: []const u8 = if (vr.level == 0)
            try fa.print("{s} ", .{md_mod.brailleSpinner(state.shimmer_phase)})
        else if (vr.fold_key != null)
            (if (vr.fold_is_folded) "▸ " else "▾ ")
        else
            "  ";
        _ = row_win.printSegment(.{ .text = fold_txt, .style = .{ .fg = state_fg, .bg = card_bg, .bold = true } }, .{ .col_offset = col });
        col +|= row_win.gwidth(fold_txt);

        {
            const sem_icon = md_mod.toolSemanticIcon(meta.tool_name);
            const icon_fg = toolCategoryIconColor(meta.tool_name, vr.level, tokens);
            _ = row_win.printSegment(.{ .text = sem_icon, .style = .{ .fg = icon_fg, .bg = card_bg, .bold = true } }, .{ .col_offset = col });
            col +|= row_win.gwidth(sem_icon);
            _ = row_win.printSegment(.{ .text = " ", .style = .{ .fg = icon_fg, .bg = card_bg } }, .{ .col_offset = col });
            col +|= 1;
        }

        if (meta.cancelled) {
            _ = row_win.printSegment(.{ .text = "⊘ ", .style = .{ .fg = tokens.warn, .bg = card_bg, .bold = true } }, .{ .col_offset = col });
            col +|= 2;
        }
    }

    var dur_txt: []const u8 = "";
    var dur_w: u16 = 0;
    if (vr.level != 0 and (!state.focus_layout or (meta.duration_ms orelse 0) >= 100)) {
        if (meta.duration_ms) |d| {
            var dbuf: [32]u8 = undefined;
            dur_txt = try fa.print(" {s} ", .{formatDurationCompact(&dbuf, d)});
            dur_w = row_win.gwidth(dur_txt);
        }
    }

    const add_pill: []const u8 = if (meta.diff_added != null or meta.diff_removed != null)
        try fa.print("+{d}", .{meta.diff_added orelse 0})
    else
        "";
    const rem_pill: []const u8 = if (meta.diff_added != null or meta.diff_removed != null)
        try fa.print("−{d}", .{meta.diff_removed orelse 0})
    else
        "";
    const code = meta.exit_code orelse 0;
    const exit_pill = if (code == 0) "" else if (state.language() == .zh) try fa.print("退出 {d}", .{code}) else try fa.print("exit {d}", .{code});

    var pills_w: u16 = 0;
    if (add_pill.len > 0) pills_w +|= 1 + row_win.gwidth(add_pill) + 1 + row_win.gwidth(rem_pill) + 2;
    if (exit_pill.len > 0) pills_w +|= 1 + row_win.gwidth(exit_pill) + 2;

    const right_end: u16 = card_w -| dur_w;
    const left_budget: u16 = right_end -| col -| pills_w;

    const hdr_st: vaxis.Style = .{ .fg = tokens.fg_primary, .bg = card_bg, .bold = true };
    const name_shown = try truncateUtf8ToWidth(fa, if (state.focus_layout) md_mod.toolAction(state.language(), meta.tool_name) else meta.tool_name, @max(@as(usize, 1), left_budget));
    if (vr.level == 0 and !state.focus_layout) {
        const running_name = if (meta.target.len == 0) try fa.print("{s}…", .{name_shown}) else name_shown;
        renderShimmerText(row_win, running_name, hdr_st, tokens, state.motion(), state.shimmer_phase, 0, col);
        col +|= row_win.gwidth(running_name);
    } else {
        _ = row_win.printSegment(.{ .text = name_shown, .style = hdr_st }, .{ .col_offset = col });
        col +|= row_win.gwidth(name_shown);
    }

    if (meta.target.len > 0 and col + 2 < right_end -| pills_w) {
        const t_budget: usize = (right_end -| pills_w) -| (col + 1);
        if (t_budget > 0) {
            const t_raw = if (vr.level == 0) try fa.print("{s}…", .{meta.target}) else meta.target;
            const t_shown = if (state.focus_layout and md_mod.isShellToolName(meta.tool_name))
                try toolPreview(fa, row_win, t_raw, true, @intCast(t_budget))
            else
                try truncateUtf8ToWidth(fa, t_raw, t_budget);
            _ = row_win.printSegment(.{ .text = " ", .style = .{ .fg = tokens.fg_secondary, .bg = card_bg } }, .{ .col_offset = col });
            col +|= 1;
            const changed = state.focus_layout and add_pill.len != 0;
            _ = row_win.printSegment(.{ .text = t_shown, .style = .{ .fg = if (changed) tokens.link else tokens.fg_secondary, .bg = card_bg, .bold = changed } }, .{ .col_offset = col });
            col +|= row_win.gwidth(t_shown);
        }
    }

    if (add_pill.len > 0 and col + 2 < right_end) {
        col +|= 1;
        const ap = try fa.print(" {s} ", .{add_pill});
        if (col + row_win.gwidth(ap) <= right_end) {
            _ = row_win.printSegment(.{ .text = ap, .style = .{ .fg = tokens.ok, .bg = pill_bg, .bold = true } }, .{ .col_offset = col });
            col +|= row_win.gwidth(ap);
        }
        const rp = try fa.print(" {s} ", .{rem_pill});
        if (col + 1 + row_win.gwidth(rp) <= right_end) {
            col +|= 1;
            _ = row_win.printSegment(.{ .text = rp, .style = .{ .fg = tokens.err, .bg = pill_bg, .bold = true } }, .{ .col_offset = col });
            col +|= row_win.gwidth(rp);
        }
    }

    if (exit_pill.len > 0 and col + 2 < right_end) {
        col +|= 1;
        const ep = try fa.print(" {s} ", .{exit_pill});
        if (col + row_win.gwidth(ep) <= right_end) {
            _ = row_win.printSegment(.{ .text = ep, .style = .{ .fg = tokens.err, .bg = pill_bg, .bold = true } }, .{ .col_offset = col });
        }
    }

    if (dur_w > 0 and card_w > dur_w + 2) {
        _ = row_win.printSegment(.{
            .text = dur_txt,
            .style = .{ .fg = tokens.fg_muted, .bg = card_bg },
        }, .{ .col_offset = card_w -| dur_w });
    }
}

fn renderTimelineCodeOpen(
    chinese: bool,
    fa: std.mem.Allocator,
    body: vaxis.Window,
    tokens: ThemeTokens,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
) !void {
    const hdr_bg = if (tokens.mode == .no_color or tokens.bg_card_header == .default) tokens.bg_card else tokens.bg_card_header;
    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
    if (card_w < 2) return;
    const border: vaxis.Style = .{ .fg = tokens.border, .bg = hdr_bg };
    row_win.fill(.{ .char = .{ .grapheme = "─", .width = 1 }, .style = border });
    row_win.writeCell(0, 0, .{ .char = .{ .grapheme = "╭", .width = 1 }, .style = border });
    row_win.writeCell(card_w - 1, 0, .{ .char = .{ .grapheme = "╮", .width = 1 }, .style = border });
    if (card_w < 7) return;

    const space: vaxis.Cell = .{ .char = .{ .grapheme = " ", .width = 1 }, .style = border };
    const unit: []const u8 = if (chinese) " 行 " else if (vr.code_line_no == 1) " line " else " lines ";
    const label: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = hdr_bg };
    var limit = card_w - 1;
    if (vr.code_line_no > 0) {
        var digits: u16 = 1;
        var n = vr.code_line_no;
        while (n >= 10) : (n /= 10) digits += 1;
        const suffix = row_win.gwidth(unit);
        if (card_w >= digits + suffix + 10) {
            const end = card_w - 2 - suffix;
            limit = end - digits - 1;
            row_win.writeCell(limit, 0, space);
            drawDigitsRight(row_win, end, vr.code_line_no, label);
            _ = row_win.printSegment(.{ .text = unit, .style = label }, .{ .col_offset = end, .wrap = .none });
        }
    }
    const lang = try truncateUtf8ToWidth(fa, if (vr.text.len > 0) vr.text else "code", limit -| 4);
    row_win.writeCell(2, 0, space);
    _ = row_win.printSegment(.{ .text = lang, .style = .{ .fg = tokens.accent, .bg = hdr_bg, .bold = true } }, .{ .col_offset = 3, .wrap = .none });
    row_win.writeCell(3 + row_win.gwidth(lang), 0, space);
}

// Cell graphemes live until the frame is flushed. Static digits let both
// gutters and titles share right-aligned numbers without temporary strings.
fn drawDigitsRight(win: vaxis.Window, end: u16, number: u32, style: vaxis.Style) void {
    const digits = "0123456789";
    var col = end;
    var n = number;
    while (col > 1) { // Column zero always belongs to the frame.
        col -= 1;
        const index = n % 10;
        win.writeCell(col, 0, .{ .char = .{ .grapheme = digits[index..][0..1], .width = 1 }, .style = style });
        n /= 10;
        if (n == 0) break;
    }
}

fn renderTimelineCodeLine(
    body: vaxis.Window,
    framed: bool,
    tokens: ThemeTokens,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
) void {
    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });

    if (card_w < 2) return;
    const border: vaxis.Cell = .{ .char = .{ .grapheme = "│", .width = 1 }, .style = .{ .fg = tokens.border, .bg = tokens.bg_card } };
    // The theme sample has a pane divider instead of a transcript frame.
    if (framed) {
        row_win.writeCell(0, 0, border);
        row_win.writeCell(card_w - 1, 0, border);
    }
    const gw: u16 = vr.code_gutter_w;
    const gutter_st: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card };
    if (gw > 0 and vr.code_line_no > 0 and card_w > gw + 4) {
        drawDigitsRight(row_win, gw + 1, vr.code_line_no, gutter_st);
    }
    var col = layout.codeStartCol(vr.code_gutter_w);
    if (col >= card_w - 1) return;
    if (gw > 0) row_win.writeCell(col - 2, 0, border);
    const max_code_end = card_w -| 2;
    for (vr.code_tokens) |tok| {
        if (col >= max_code_end) break;
        const tok_style: vaxis.Style = switch (tok.kind) {
            .keyword => .{ .fg = tokens.code_keyword, .bg = tokens.bg_card, .bold = true },
            .string => .{ .fg = tokens.code_string, .bg = tokens.bg_card },
            .number => .{ .fg = tokens.code_number, .bg = tokens.bg_card },
            .comment => .{ .fg = tokens.code_comment, .bg = tokens.bg_card, .italic = true },
            .plain => tokens.cardStyle(),
        };
        const shown = clipSliceToCols(row_win, tok.text, max_code_end -| col);
        if (shown.len == 0) break;
        _ = row_win.printSegment(.{ .text = shown, .style = tok_style }, .{ .col_offset = col, .wrap = .none });
        col +|= row_win.gwidth(shown);
    }
}

fn renderTimelineCodeClose(
    body: vaxis.Window,
    tokens: ThemeTokens,
    row: u16,
    card_x: u16,
    card_w: u16,
) void {
    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
    if (card_w < 2) return;
    const border_st: vaxis.Style = .{ .fg = tokens.border, .bg = tokens.bg_card };
    row_win.fill(.{ .char = .{ .grapheme = "─", .width = 1 }, .style = border_st });
    row_win.writeCell(0, 0, .{ .char = .{ .grapheme = "╰", .width = 1 }, .style = border_st });
    row_win.writeCell(card_w - 1, 0, .{ .char = .{ .grapheme = "╯", .width = 1 }, .style = border_st });
}

fn renderTimelineTableRow(
    fa: std.mem.Allocator,
    body: vaxis.Window,
    tokens: ThemeTokens,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
    hit_opt: ?*VisibleRowHit,
) !void {
    const tbl_w: u16 = @min(card_w, if (vr.table_w > 0) vr.table_w +| 2 else card_w);
    const row_bg = if (vr.vkind == .table_sep)
        tokens.bg_card
    else switch (vr.level) {
        0 => if (tokens.mode == .no_color or tokens.bg_card_header == .default) tokens.bg_surface else tokens.bg_card_header,
        1 => tokens.bg_card,
        else => tokens.bg_surface,
    };
    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = tbl_w, .height = 1 });
    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_primary, .bg = row_bg } });
    if (vr.vkind == .table_sep) {
        _ = row_win.printSegment(.{
            .text = vr.text,
            .style = .{ .fg = tokens.border, .bg = row_bg },
        }, .{ .col_offset = 1 });
        return;
    }
    const t_style: vaxis.Style = .{
        .fg = tokens.fg_primary,
        .bg = row_bg,
        .bold = (vr.level == 0),
    };
    if (vr.spans.len > 0) {
        try renderWrappedSpansRow(fa, body, card_x + tbl_w, tokens, vr.spans, t_style, row, card_x + 1, hit_opt);
    } else {
        _ = row_win.printSegment(.{ .text = vr.text, .style = t_style }, .{ .col_offset = 1 });
    }
}

// The one-cell inset is part of the menu and mouse geometry in both layouts.
fn panelWindow(parent: vaxis.Window, tokens: ThemeTokens, opts: vaxis.Window.ChildOptions) vaxis.Window {
    if (!tokens.workbench) return parent.child(opts);
    const dock = parent.child(.{ .x_off = opts.x_off, .y_off = opts.y_off, .width = opts.width, .height = opts.height });
    dock.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.primaryStyle() });
    if (dock.height > 0) {
        const rule = dock.child(.{ .height = 1 });
        rule.fill(.{ .char = .{ .grapheme = "─", .width = 1 }, .style = .{ .fg = tokens.border, .bg = tokens.bg_canvas } });
    }
    return dock.child(.{ .x_off = 1, .y_off = 1, .width = dock.width -| 2, .height = dock.height -| 2 });
}

fn createRoundedPopupWindow(
    win: vaxis.Window,
    comp_x: u16,
    comp_w: u16,
    pop_y: i17,
    pop_h: u16,
    top_hdr_rows: u16,
    focus_layout: bool,
    title: []const u8,
    selected: usize,
    total: usize,
    tokens: ThemeTokens,
    fa: std.mem.Allocator,
) !vaxis.Window {
    const has_tonal = (tokens.mode != .no_color and !std.meta.eql(tokens.bg_card, tokens.bg_canvas));
    if (!focus_layout and has_tonal and tokens.bg_shadow != .default and pop_y > @as(i17, @intCast(top_hdr_rows)) and comp_w > 0) {
        const sh_win = win.child(.{ .x_off = @intCast(comp_x), .y_off = pop_y - 1, .width = comp_w, .height = 1 });
        sh_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_shadow } });
    }
    const pop_win = panelWindow(win, tokens, .{
        .x_off = @intCast(comp_x),
        .y_off = pop_y,
        .width = comp_w,
        .height = pop_h,
        .border = .{ .where = .all, .style = .{ .fg = tokens.border, .bg = tokens.bg_card }, .glyphs = .single_rounded },
    });
    pop_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });

    if (title.len > 0 and comp_w > 8 and pop_y >= 0) {
        const title_txt = try fa.print(" {s} ", .{try truncateUtf8ToWidth(fa, title, comp_w -| 12)});
        _ = win.printSegment(.{
            .text = title_txt,
            .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card, .bold = true },
        }, .{ .row_offset = @intCast(pop_y), .col_offset = comp_x + 2 });
    }
    try renderPopupCounterBadge(fa, win, comp_x, comp_w, pop_y, selected, total, tokens);
    return pop_win;
}

fn renderTinyTerminalNotice(win: vaxis.Window, tokens: ThemeTokens, msg: []const u8) void {
    if (win.height == 0 or win.width == 0) return;
    const shown = clipSliceToCols(win, msg, win.width);
    const st: vaxis.Style = if (tokens.mode == .no_color) tokens.selectionStyle() else .{ .fg = tokens.warn, .bg = tokens.bg_card, .bold = true };
    _ = win.printSegment(.{ .text = shown, .style = st }, .{ .row_offset = 0, .col_offset = 0, .wrap = .none });
}

fn renderImagePreview(fa: std.mem.Allocator, win: vaxis.Window, state: *TuiAppState, palette: ThemeTokens) !void {
    if (state.preview) |*image| {
        const tokens = palette.forOverlay();
        const w = @min(win.width -| 2, @as(u16, if (state.native_image != null) 104 else 68));
        const h = @min(win.height, @as(u16, if (state.native_image != null) 32 else 22));
        const area = modalWindow(win, tokens, state, w, h);
        area.fill(.{ .style = tokens.cardStyle() });
        try drawField(fa, area, 0, 1, area.width, try state.language().print(fa, "Image preview · {d} KiB", "图片预览 · {d} KiB", .{(image.size + 1023) / 1024}), tokens.cardStyle());
        try drawField(fa, area, area.height -| 1, 1, area.width, state.language().text("Esc  Back", "Esc  返回"), tokens.cardStyle());
        if (area.height <= 2) return;
        if (state.native_image) |native| {
            const cw = @max(1, win.screen.width_pix / win.width);
            const ch = @max(1, win.screen.height_pix / win.height);
            const max_w: usize = area.width - 2;
            const max_h: usize = area.height - 2;
            const ratio_w = @as(usize, native.width) * ch;
            const ratio_h = @as(usize, native.height) * cw;
            const cols: u16 = @intCast(@max(1, @min(max_w, max_h * ratio_w / ratio_h)));
            const rows: u16 = @intCast(@max(1, @min(max_h, max_w * ratio_h / ratio_w)));
            const dest = area.child(.{ .x_off = @intCast((area.width - cols) / 2), .y_off = @intCast((area.height - rows) / 2), .width = cols, .height = rows });
            try native.draw(dest, .{ .scale = .fill });
            return;
        }
        const cols = @min(area.width -| 2, (area.height -| 2) * 64 / 18);
        const rows = cols * 18 / 64;
        for (0..rows) |row| {
            for (0..cols) |col| {
                const top = image.pixels[(row * 2) * 18 / rows][col * 64 / cols];
                const bottom = image.pixels[(row * 2 + 1) * 18 / rows][col * 64 / cols];
                const mono = tokens.mode == .no_color;
                const glyph: []const u8 = if (!mono) "▀" else if (top[1] > 180) "█" else if (top[1] > 90) "▒" else " ";
                area.writeCell(@intCast((area.width - cols) / 2 + col), @intCast((area.height - rows) / 2 + row), .{
                    .char = .{ .grapheme = glyph, .width = 1 },
                    .style = tokens.imagePixelStyle(top, bottom),
                });
            }
        }
    }
}

pub fn renderFrameWithArena(l0: std.mem.Allocator, fa: std.mem.Allocator, vx: *vaxis.Vaxis, tty_w: *std.Io.Writer, state: *TuiAppState) !void {
    layout.advanceFoldMotion(state);
    const tokens = state.tokens();
    const glow = &state.pacer.glow;
    if (!state.motion() or !state.pacer.smooth or tokens.mode == .no_color or !state.auto_scroll or
        state.child_view.active or state.isModalOpen() or state.focus_key != null) glow.* = .{};
    const fresh_text = glow.fresh;
    glow.fresh = false;
    glow.next_ns = 0;
    try syncCursorColor(vx, tty_w, state, tokens);
    const win = vx.window();
    if (state.pending_approval != null or state.pending_question != null) state.preview = null;
    if (state.preview == null) {
        if (state.native_image) |native| {
            vx.freeImage(tty_w, native.imageId());
            state.native_image = null;
        }
    }
    win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.primaryStyle() });
    state.presented_approval_id = null;
    state.presented_approval_seq = null;
    state.modal_rect = .{};
    state.panel_tabs = @splat(.{});
    state.hit_count = 0;
    if (state.reconcile_review) |*review| review.presented = false;
    state.reference_rect = .{};
    state.setting_rows = @splat(null);
    state.picker_rect = .{};
    state.popup_rect = .{};
    state.queue_rect = .{};
    state.metrics_rect = .{};
    state.composer_rect = .{};
    state.commands_rect = .{};
    state.settings_rect = .{};
    state.sidebar_rect = .{};
    state.completion_visible_rows = 0;
    state.completion_end_col = null;
    if (win.height < Layout.min_height or win.width < Layout.min_width or
        (state.focus_layout and state.panel.open and win.height < Layout.panel_min_screen_height))
    {
        state.visible_hit_rows = 0;
        state.last_body_rows = 0;
        win.hideCursor();
        vx.setMouseShape(.default);
        if (state.pending_approval != null) {
            renderTinyTerminalNotice(win, tokens, state.language().text("Approval pending (terminal too small)", "等待授权，请放大终端"));
        } else if (state.pending_question != null) {
            renderTinyTerminalNotice(win, tokens, state.language().text("Question pending (terminal too small)", "等待回答，请放大终端"));
        } else if (state.focus_layout) {
            const lang = state.language();
            renderTinyTerminalNotice(win, tokens, if (state.panel.open) lang.text("Resize to 20x6", "请放大至 20x6") else lang.text("Resize to 20x4", "请放大至 20x4"));
        }
        try presentFrame(vx, tty_w, state.indexed_colors);
        return;
    }

    // 1. Layout geometry for wide-screen right sidebar, header, and docked composer
    const sidebar_w: u16 = sidebar.sidebarWidth(win.width, win.height, state);
    const main_w: u16 = win.width - sidebar_w;
    const sidebar_visible: bool = (sidebar_w > 0);
    const top_hdr_rows: u16 = if ((state.child_view.active or !chrome.welcomeVisible(state)) and win.height >= 8) 1 else 0;

    // The transcript shares space with the sidebar. The workbench dock spans both.
    const base_margin_x: u16 = if (main_w > Layout.min_margin_width) Layout.workbench_margin else 0;
    const avail_tl_w: u16 = main_w -| (base_margin_x * 2);
    const max_tl_w: u16 = switch (state.timeline_prefs.width) {
        .focused => Layout.timeline_width_focused,
        .comfortable => Layout.timeline_width_comfortable,
        .wide => avail_tl_w,
    };
    // Center the entire band, including its marker. The canvas on either side
    // is outside the card, hit targets, and any focus highlight.
    const marked_w: u16 = @min(avail_tl_w, max_tl_w);
    const marker_x: u16 = (main_w -| marked_w) / 2;
    const comp_x: u16 = 0;
    const comp_w: u16 = if (state.focus_layout) win.width else main_w;
    const floating = state.settingsOverlay();
    const prompt = state.pending_approval != null or state.pending_question != null;
    const docked_panel = state.panel.open and !floating and !prompt;
    const has_bottom_panel: bool = (state.review_line != null or docked_panel or
        (prompt and (!state.focus_layout or win.height < 12)) or state.rewind_panel_open or state.agents_modal_open) and
        win.height >= Layout.panel_min_screen_height;
    const list_open = !has_bottom_panel and state.focus_layout and state.queue.focused and
        state.queue.items.items.len > 0 and !state.editing_queue and win.height >= 16;
    const show_composer: bool = !has_bottom_panel and !list_open and !state.child_view.active;

    // A completion belongs to the editor. Only a modal or a real turn
    // should leave the centered first draft.
    const home_width = @min(main_w -| 4, Layout.timeline_width_focused);
    const setup_home = state.focus_layout and !floating and state.editingProviderSetup() and chrome.welcomeVisible(state) and win.height >= 16;
    const home = !state.child_view.active and state.focus_layout and chrome.welcomeVisible(state) and show_composer and
        (!state.isModalOpen() or floating or state.preview != null) and !state.queue.focused and !state.editing_queue and !chrome.hasPill(state) and
        win.height >= 10;
    if (home) {
        const width = home_width;
        const area = win.child(.{ .width = main_w, .height = win.height });
        state.visible_hit_rows = 0;
        state.last_body_rows = 0;
        state.composer_rows = 0;
        state.shimmer_active.store(false, .release);
        const x = (main_w - width) / 2;
        _ = try renderComposerCard(fa, area, tokens, state, x, width, 0, 0, 0, 0, true);
        if (sidebar_visible) try sidebar.renderSidebar(fa, win.child(.{ .x_off = @intCast(main_w), .width = sidebar_w, .height = win.height }), tokens, state);
        if (floating) try renderCenteredPanel(fa, win, tokens, state);
        try renderImagePreview(fa, win, state, tokens);
        state_mod.recomputeHoverAtLastMousePos(vx, state);
        try presentFrame(vx, tty_w, state.indexed_colors);
        return;
    }

    const use_comp_gaps = (win.height >= Layout.composer_gap_min_height);
    const comp_bot_gap: u16 = @intFromBool(state.focus_layout and stackedFooter(win));
    const comp_top_gap: u16 = if (use_comp_gaps) Layout.composer_top_gap else 0;
    const comp_pad_y: u16 = if (win.height >= Layout.composer_pad_min_height) Layout.composer_pad_y else 0;

    var composer_chrome_from_bottom: u16 = Layout.bottom_bar_rows + comp_bot_gap;
    var dynamic_chrome_rows: u16 = top_hdr_rows + composer_chrome_from_bottom;

    if (show_composer) {
        const comp_total_rows = try renderComposerCard(
            fa,
            win,
            tokens,
            state,
            comp_x,
            comp_w,
            top_hdr_rows,
            comp_bot_gap,
            comp_top_gap,
            comp_pad_y,
            false,
        );
        composer_chrome_from_bottom = Layout.bottom_bar_rows + comp_bot_gap + comp_total_rows + comp_top_gap;
        dynamic_chrome_rows = top_hdr_rows + composer_chrome_from_bottom;
    } else {
        win.hideCursor();
        if (state.child_view.active and !has_bottom_panel and win.height >= Layout.bottom_bar_rows + 3) {
            const ro_y: i17 = @intCast(win.height - composer_chrome_from_bottom - 1);
            const ro_win = win.child(.{ .x_off = @intCast(comp_x), .y_off = ro_y, .width = comp_w, .height = 1 });
            ro_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
            const cv_role = if (state.child_view.role().len > 0) state.child_view.role() else "subagent";
            const cv_active = if (state.findSubagent(state.child_view.sessionId())) |s| s.status.isActive() else state.child_view.status.isActive();
            const cv_sid = state.child_view.sessionId();
            const ro_tiers = if (cv_active)
                (if (state.language() == .zh)
                    [4][]const u8{
                        try fa.print("   只读子会话 · {s} ({s}) · ↑↓ 滚动 · x 中断子代理 · r 刷新 · Esc 返回主会话", .{ cv_role, cv_sid }),
                        try fa.print("   只读子会话 · {s} · ↑↓ 滚动 · x 中断 · r 刷新 · Esc 返回", .{cv_role}),
                        try fa.print("   只读 · {s} · x 中断 · Esc 返回", .{cv_role}),
                        "   只读 · Esc 返回",
                    }
                else
                    [4][]const u8{
                        try fa.print("   READ-ONLY · {s} ({s}) · ↑↓ Scroll · x Cancel child · r Refresh · Esc Return to root", .{ cv_role, cv_sid }),
                        try fa.print("   READ-ONLY · {s} · ↑↓ Scroll · x Cancel · r Refresh · Esc Return", .{cv_role}),
                        try fa.print("   READ-ONLY · {s} · x Cancel · Esc Return", .{cv_role}),
                        "   READ-ONLY · Esc Return",
                    })
            else
                (if (state.language() == .zh)
                    [4][]const u8{
                        try fa.print("   只读子会话 · {s} ({s}) · ↑↓ 滚动 · r 刷新 · Esc 返回主会话", .{ cv_role, cv_sid }),
                        try fa.print("   只读子会话 · {s} · ↑↓ 滚动 · r 刷新 · Esc 返回", .{cv_role}),
                        try fa.print("   只读 · {s} · Esc 返回", .{cv_role}),
                        "   只读 · Esc 返回",
                    }
                else
                    [4][]const u8{
                        try fa.print("   READ-ONLY · {s} ({s}) · ↑↓ Scroll · r Refresh · Esc Return to root", .{ cv_role, cv_sid }),
                        try fa.print("   READ-ONLY · {s} · ↑↓ Scroll · r Refresh · Esc Return", .{cv_role}),
                        try fa.print("   READ-ONLY · {s} · Esc Return", .{cv_role}),
                        "   READ-ONLY · Esc Return",
                    });
            var ro_msg: []const u8 = ro_tiers[ro_tiers.len - 1];
            for (ro_tiers) |tier| {
                if (utf8DisplayWidth(tier) <= comp_w) {
                    ro_msg = tier;
                    break;
                }
            }
            _ = ro_win.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, ro_msg, comp_w),
                .style = .{ .fg = tokens.accent, .bg = tokens.bg_surface, .bold = true },
            }, .{});
            composer_chrome_from_bottom += 1;
            dynamic_chrome_rows = top_hdr_rows + composer_chrome_from_bottom;
        }
    }

    // Check optional compact strip above composer (pill row when sidebar is hidden, or focused queue strip)
    const has_strip: bool = !has_bottom_panel and
        win.height >= Layout.panel_min_screen_height and
        ((sidebar_w == 0 and chrome.hasPill(state)) or (state.queue.focused and state.queue.items.items.len > 0));
    const strip_rows: u16 = if (list_open) Layout.queue_visible_rows + 2 else if (has_strip) 1 else 0;
    const popup_anchor_from_bottom: u16 = if (show_composer)
        (if (has_strip) composer_chrome_from_bottom + strip_rows else composer_chrome_from_bottom -| comp_top_gap)
    else
        composer_chrome_from_bottom;

    if (has_strip and win.height > dynamic_chrome_rows) {
        const strip_y: i17 = @intCast(win.height - composer_chrome_from_bottom - strip_rows);
        // Pill labels already include one space at either edge.
        const strip_pad: u16 = if (state.focus_layout) Layout.workbench_margin - 1 else 0;
        const strip_win = win.child(.{ .x_off = @intCast(comp_x + strip_pad), .y_off = strip_y, .width = comp_w - 2 * strip_pad, .height = 1 });
        strip_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
        if (list_open) {
            const q = &state.queue;
            q.viewport.total_items = q.items.items.len;
            q.viewport.ensureVisible(Layout.queue_visible_rows);
            const area = win.child(.{ .x_off = 0, .y_off = strip_y, .width = comp_w, .height = strip_rows });
            area.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
            const action = switch (state.queue_action) {
                .follow_up => if (state.queue_waiting) state.language().text("Paused · close to send", "已暂停 · 关闭后发送") else if (state.is_running) state.language().text("Send after this turn", "本轮结束后依次发送") else state.language().text("Paused", "队列暂停"),
                .steer => if (state.is_running) state.language().text("Steer this turn", "插话 · 补充给当前任务") else state.language().text("Turn finished", "本轮已结束"),
                .cancel => state.language().text("Remove selected message?", "移除 · 确认移除选中的消息？"),
            };
            const pos = try fa.print("{d}/{d}", .{ q.viewport.selected + 1, q.items.items.len });
            const pos_x = comp_w -| (pos.len + Layout.workbench_margin);
            try drawField(fa, area, 0, Layout.workbench_margin, pos_x -| 1, try state.language().print(fa, "Queue · {s}", "队列 · {s}", .{action}), .{ .fg = if (state.queue_action == .cancel) tokens.warn else tokens.accent, .bg = tokens.bg_card, .bold = true });
            try drawField(fa, area, 0, pos_x, comp_w, pos, .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card });
            for (q.items.items[q.viewport.scroll_offset..], 0..) |item, row| {
                if (row >= Layout.queue_visible_rows) break;
                const index = q.viewport.scroll_offset + row;
                const sel = index == q.viewport.selected;
                const w = area.child(.{ .x_off = 1, .y_off = @intCast(row + 2), .width = comp_w - 1 - Layout.workbench_margin, .height = 1 });
                const st: vaxis.Style = if (sel) tokens.selectionStyle() else tokens.cardStyle();
                w.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = st });
                try drawField(fa, w, 0, 1, 8, try fa.print("{s} #{d}", .{ if (sel) Glyph.cursor else " ", index + 1 }), .{ .fg = if (sel) tokens.accent else tokens.fg_secondary, .bg = st.bg });
                const first = std.mem.sliceTo(item.text, '\n');
                const shown = if (first.len < item.text.len) try fa.print("{s}…", .{first}) else first;
                try drawField(fa, w, 0, 8, w.width, shown, st);
            }
        } else if (!state.queue.focused) {
            try chrome.renderPill(fa, strip_win, tokens, state);
        } else if (state.queue.items.items.len > 0) {
            const q_sel = state.queue.viewport.selected;
            const first_item = state.queue.items.items[@min(q_sel, state.queue.items.items.len - 1)];
            const qmsg = if (state.focus_layout) blk: {
                const mode = if (state.editing_queue) state.language().text("Edit", "编辑") else switch (state.queue_action) {
                    .follow_up => state.language().text("Queue", "跟进"),
                    .steer => state.language().text("Steer", "插话"),
                    .cancel => state.language().text("Drop", "移除"),
                };
                const first_line = std.mem.sliceTo(first_item.text, '\n');
                const suffix = if (first_line.len < first_item.text.len) "…" else "";
                const position = @min(q_sel +| 1, state.queue.items.items.len);
                const count = try fa.print("{d}/{d}", .{ position, state.queue.items.items.len });
                const label = if (strip_win.width >= 44)
                    try state.language().print(fa, " Queue {s:<7}  {s:<5}   {s}{s}", " 队列 {s:<7}  {s}      {s}{s}", .{ count, mode, first_line, suffix })
                else
                    try state.language().print(fa, " Q {s:<5} {s:<5}  {s}{s}", " 队列 {s:<5} {s}     {s}{s}", .{ count, mode, first_line, suffix });
                break :blk try truncateUtf8ToWidth(fa, label, strip_win.width);
            } else try fa.print(" Q[{d}] ({s}) {s}  |  Ctrl+Q focus · Tab mode · Enter edit", .{
                state.queue.items.items.len,
                first_item.mode.badge(),
                first_item.text,
            });
            _ = strip_win.printSegment(.{
                .text = qmsg,
                .style = if (state.focus_layout and tokens.selection_bg == .default)
                    tokens.selectionStyle()
                else
                    .{ .fg = if (state.focus_layout and state.queue_action == .cancel) tokens.err else tokens.accent, .bg = tokens.selection_bg, .bold = true },
            }, .{});
            state.queue_rect = .{
                .x0 = comp_x + strip_pad,
                .y0 = @intCast(strip_y),
                .x1 = comp_x + comp_w - strip_pad,
                .y1 = @intCast(strip_y + 1),
                .active = true,
            };
        }
    }

    // 4. Visual-row wrapped Markdown timeline area (segmented cache + ScrollAnchor + viewport draw only)
    for (&state.visible_hits) |*vh| vh.clear();
    state.visible_hit_top_y = top_hdr_rows;
    state.visible_hit_rows = 0;
    state.visible_body_x0 = marker_x;
    state.visible_body_x1 = marker_x + marked_w;

    var inspection: Inspection = .{};
    const inspecting = state.focus_key != null and !state.isModalOpen() and !state.queue.focused and !state.completingDraft();
    var has_visible_shimmer = false;
    const fullscreen_approval_open: bool = win.height >= Layout.panel_min_screen_height and
        state.pending_approval != null and
        !state.pending_approval.?.deny_note_active and
        state.approval_preview.fullscreen and
        state.approval_preview.forApproval(state.pending_approval.?.approval_id) != null;
    const roomy = state.focus_layout and win.height >= Layout.roomy_timeline_min_rows;
    // In roomy mode the first prompt owns this row as its top padding.
    const top_gap: u16 = if (state.focus_layout and !roomy and top_hdr_rows > 0 and win.height >= 20) 1 else 0;
    // Settings float above the transcript. Keep the same scroll anchor as the
    // composer, including a multi-line draft, throughout the panel stack.
    if (show_composer and !list_open) state.composer_rows = composer_chrome_from_bottom -| Layout.bottom_bar_rows + strip_rows;
    const dock_rows: u16 = if (!state.focus_layout) 0 else if (docked_panel) state.composer_rows else if (state.rewind_panel_open or state.agents_modal_open or state.review_line != null) Layout.focus_panel_height else 0;
    const body_h = win.height -| (dynamic_chrome_rows + strip_rows + top_gap) -| dock_rows;
    state.visible_hit_top_y += top_gap;
    if (body_h > 0 and !fullscreen_approval_open) {
        state.last_body_rows = body_h;
        state.visible_hit_rows = @min(@as(usize, body_h), state.visible_hits.len);
        const body = win.child(.{ .x_off = 0, .y_off = top_hdr_rows + top_gap, .width = main_w, .height = body_h });
        const marker_width: u16 = if (state.focus_layout) Layout.timeline_col_offset else 0;
        const card_x = marker_x + marker_width;
        const card_w = marked_w -| marker_width;
        const body_text_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| 2);

        const is_root_tl = !state.child_view.active;
        const tl_md: *md_mod.MarkdownStreamState = if (is_root_tl) &state.md else &state.child_view.md;
        const tl_cache: *state_mod.VisualRowCache = if (is_root_tl) &state.row_cache else &state.child_view.row_cache;
        const tl_vp: *ListViewport = if (is_root_tl) &state.timeline_vp else &state.child_view.timeline_vp;
        const tl_auto: *bool = if (is_root_tl) &state.auto_scroll else &state.child_view.auto_scroll;
        const tl_anchor: *?state_mod.ScrollAnchor = if (is_root_tl) &state.scroll_anchor else &state.child_view.scroll_anchor;

        if (tl_auto.* or tl_vp.scroll_offset != tl_cache.last_scroll_offset) tl_cache.follow_after_fold = false;
        if (is_root_tl and state.preserve_scroll_anchor_once) {
            state.preserve_scroll_anchor_once = false;
        } else if (tl_auto.*) {
            tl_anchor.* = null;
        } else if (tl_cache.last_total_rows > 0 and
            (tl_anchor.* == null or tl_vp.scroll_offset != tl_cache.last_scroll_offset))
        {
            layout.captureScrollAnchorFor(tl_cache, tl_vp, tl_anchor);
        }

        tl_cache.setRoomy(roomy);
        const prev_misses = tl_cache.misses;
        const prev_tail_gen = tl_cache.tail_generation;
        const prev_tail_tenth = tl_cache.tail_working_tenth;
        const prev_tail_valid = tl_cache.tail_valid;
        const prev_tail_bw = tl_cache.tail_body_w;
        const prev_tail_cw = tl_cache.tail_card_w;

        const has_pending_thinking = tl_md.in_thinking and (tl_md.line_buf.items.len > 0 or tl_md.active_thinking_seg != null);
        const child_is_running = if (is_root_tl)
            state.is_running or state.pacer.finish != .none
        else if (state.findSubagent(state.child_view.sessionId())) |sub|
            sub.status.isActive()
        else
            state.child_view.status.isActive();
        const cache_key: VisualRowCacheKey = .{
            .committed_generation = tl_md.committed_generation,
            .card_w = card_w,
            .body_text_w = body_text_w,
            .view_mode = state.view_mode,
            .details_expanded = state.details_expanded,
            .global_detail_fold = state.global_detail_fold,
            .fold_override_gen = state.fold_override_gen,
            .timeline_prefs_gen = state.timeline_prefs_gen,
            .path_generation = state.path_generation,
            .subagents_gen = if (is_root_tl) state.subagents_gen else 0,
            .has_pending_thinking = has_pending_thinking,
            .is_running = child_is_running,
            .valid = true,
        };
        if (tl_cache.key.matches(cache_key)) {
            tl_cache.hits += 1;
        } else {
            try layout.rebuildVisualRowCacheFor(l0, state, tl_md, tl_cache, is_root_tl, cache_key, body_text_w, card_w);
        }
        try layout.rebuildTailRowsFor(l0, state, tl_md, tl_cache, child_is_running, body_text_w, card_w);
        const previous_hidden = tl_cache.hidden_rows;
        if (is_root_tl) try layout.projectFoldMotion(l0, state);

        const total = layout.cacheTotalRows(tl_cache);
        tl_vp.total_items = total;
        if (!is_root_tl and total == 0) {
            const empty_msg = if (state.child_view.errMsg().len > 0)
                try fa.print(" {s}", .{state.child_view.errMsg()})
            else if (state.child_view.loading)
                (state.language().text(" Loading child session transcript…", " 正在加载子代理对话记录…"))
            else
                (state.language().text(" (no messages in child session)", " （子代理会话暂无消息）"));
            const msg_st: vaxis.Style = if (state.child_view.errMsg().len > 0)
                .{ .fg = tokens.err, .bg = tokens.bg_canvas }
            else
                .{ .fg = tokens.fg_muted, .bg = tokens.bg_canvas, .italic = true };
            _ = body.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, empty_msg, card_w),
                .style = msg_st,
            }, .{ .row_offset = 0, .col_offset = card_x });
        } else if (is_root_tl and total == 0 and state.req_session_resume != null) {
            try drawField(fa, body, 0, card_x, card_x + card_w, state.language().text("Resuming session…", "正在恢复会话…"), .{ .fg = tokens.fg_muted, .bg = tokens.bg_canvas });
        } else if (is_root_tl and total == 0 and chrome.welcomeVisible(state)) {
            if (!state.focus_layout) {
                try chrome.renderWelcome(fa, body, tokens, state, card_x, card_w, sidebar_visible);
            } else if (setup_home) {
                chrome.renderHomeLogo(body, tokens, win.height / 2 -| 7);
            } else if (win.height >= 24 and state.panel.open) {
                chrome.renderHomeLogo(body, tokens, (win.height - Layout.focus_panel_height - Layout.bottom_bar_rows - 5) / 2);
            }
        }

        const cache_rebuilt = tl_cache.misses != prev_misses;
        if (is_root_tl and cache_rebuilt) layout.restorePromptFocus(state);
        const tail_rebuilt = (tl_cache.tail_generation != prev_tail_gen) or
            (tl_cache.tail_working_tenth != prev_tail_tenth) or
            (tl_cache.tail_valid != prev_tail_valid) or
            (tl_cache.tail_body_w != prev_tail_bw) or
            (tl_cache.tail_card_w != prev_tail_cw);
        if (!tl_auto.* and (cache_rebuilt or tail_rebuilt or previous_hidden != tl_cache.hidden_rows)) {
            // A sticky prompt consumes a row. Clamping to the full body here
            // loses the bottom line when the banner survives a fold toggle.
            const prev_h = if (tl_cache.last_vis_body_h == 0) body_h else tl_cache.last_vis_body_h;
            if (tl_anchor.*) |anch| layout.restoreScrollAnchorFor(tl_cache, tl_vp, anch, prev_h);
        }

        const probe_off: usize = if (tl_auto.*)
            total -| body_h
        else if (total > body_h)
            @min(tl_vp.scroll_offset, total - body_h)
        else
            0;

        var sticky_turn: usize = 0;
        if (body_h >= 2 and total > body_h and probe_off > 0 and probe_off < total) {
            const top_vr = layout.cacheVisualRowAt(tl_cache, probe_off);
            if (top_vr.turn_num > 0) {
                const tm = layout.turnMetaAt(tl_cache, top_vr.turn_num);
                if (tm.has_rows and tm.first_row < probe_off) {
                    sticky_turn = top_vr.turn_num;
                }
            }
        }

        const show_older_banner = is_root_tl and (sticky_turn == 0 and body_h >= 2 and total > 0 and state.transcript_has_more_before and probe_off == 0);
        const top_banner_rows: u16 = if (sticky_turn > 0 or show_older_banner) 1 else 0;
        const vis_body_h: u16 = body_h - top_banner_rows;
        state.last_body_rows = vis_body_h;
        if (!tl_auto.* and tl_cache.last_vis_body_h != 0 and tl_cache.last_vis_body_h != vis_body_h) {
            if (tl_anchor.*) |anch| layout.restoreScrollAnchorFor(tl_cache, tl_vp, anch, vis_body_h);
        }
        const scroll_off: usize = if (tl_auto.*)
            total -| vis_body_h
        else if (total > vis_body_h)
            @min(tl_vp.scroll_offset, total - vis_body_h)
        else
            0;
        // An open live turn can still grow after the reveal has settled.
        // Don't let the next delta push the header out from under the mouse.
        const revealing = is_root_tl and state.fold_motion != null and state.fold_motion.?.opening;
        const reading_live_turn = reading: {
            if (!tl_cache.follow_after_fold or !child_is_running) break :reading false;
            const anchor = tl_anchor.* orelse break :reading false;
            const idx = scroll_off + @min(anchor.screen_row, vis_body_h -| 1);
            if (idx >= total) break :reading false;
            const header = layout.cacheVisualRowAt(tl_cache, idx);
            break :reading header.vkind == .turn_progress and header.source_id == anchor.block_id and
                !header.fold_is_folded and layout.isLiveProgress(tl_md, header);
        };
        if (tl_cache.follow_after_fold and !revealing and !reading_live_turn and scroll_off + vis_body_h >= total) {
            tl_cache.follow_after_fold = false;
            tl_auto.* = true;
            tl_anchor.* = null;
        }
        tl_vp.scroll_offset = scroll_off;
        tl_cache.last_scroll_offset = scroll_off;
        tl_cache.last_vis_body_h = vis_body_h;
        tl_cache.last_total_rows = total;
        if (!tl_auto.* and tl_anchor.* == null and total > 0) {
            layout.captureScrollAnchorFor(tl_cache, tl_vp, tl_anchor);
        }

        var row: u16 = 0;
        if (show_older_banner) {
            const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = 0, .width = card_w, .height = 1 });
            row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
            const banner_txt = if (state.req_session_messages != null)
                " ↑ Loading older messages..."
            else if (state.transcript_earlier_messages > 0)
                try fa.print(" ↑ Scroll up to load older messages ({d} earlier)", .{state.transcript_earlier_messages})
            else
                " ↑ Scroll up to load older messages";
            _ = row_win.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, banner_txt, card_w),
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface, .italic = true },
            }, .{ .col_offset = 0 });
            row = 1;
        } else if (sticky_turn > 0) {
            const hdr_meta = layout.turnMetaAt(tl_cache, sticky_turn);
            const row_win = body.child(.{ .x_off = @intCast(marker_x), .y_off = 0, .width = marked_w, .height = 1 });
            const sent = sentMessageStyle(tokens, state.focus_layout);
            row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = sent });
            _ = row_win.printSegment(.{
                .text = if (state.focus_layout) " " else "▎",
                .style = .{ .fg = if (state.focus_layout) tokens.fg_muted else tokens.accent, .bg = sent.bg, .bold = !state.focus_layout },
            }, .{ .col_offset = 0 });
            const shown_turn: u64 = if (hdr_meta.turn_id > 0) hdr_meta.turn_id else @as(u64, @intCast(sticky_turn));
            const right_tag = if (state.focus_layout) "" else if (state.language() == .zh) try fa.print("第 {d} 轮 ", .{shown_turn}) else try fa.print("Turn #{d} ", .{shown_turn});
            const tag_width = row_win.gwidth(right_tag);
            const prompt_budget: usize = if (state.focus_layout) body_text_w else @as(usize, card_w) -| (tag_width + 4);
            const short_p = try truncateUtf8ToWidth(fa, hdr_meta.prompt_snippet, @max(@as(usize, 4), prompt_budget));
            _ = row_win.printSegment(.{
                .text = short_p,
                .style = .{ .fg = tokens.fg_primary, .bg = sent.bg, .bold = true },
            }, .{ .col_offset = if (state.focus_layout) Layout.timeline_col_offset else 2 });
            if (right_tag.len > 0 and card_w > tag_width + 4) {
                const tag_col: u16 = card_w - tag_width;
                _ = row_win.printSegment(.{
                    .text = right_tag,
                    .style = .{ .fg = tokens.accent, .bg = sent.bg, .bold = true },
                }, .{ .col_offset = tag_col });
            }
            row = 1;
        }

        var idx = scroll_off;
        while (row < body_h and idx < total) : ({
            row += 1;
            idx += 1;
        }) {
            var vr = layout.cacheVisualRowAt(tl_cache, idx);
            if (state.fold_motion) |motion| {
                if (vr.fold_key == motion.key) vr.fold_is_folded = !motion.opening;
            }
            if (idx + 1 < total) {
                const next_vr = layout.cacheVisualRowAt(tl_cache, idx + 1);
                if (vr.vkind == .thinking_header and vr.fold_rail == .none and next_vr.vkind == .thinking_line) {
                    vr.fold_rail = .top;
                } else if (vr.vkind == .thinking_line and vr.fold_rail == .bottom and next_vr.vkind == .thinking_line) {
                    vr.fold_rail = .middle;
                }
                // End the rail at the last visible step, including mid-fold
                // and when the next row is the gap before the answer.
                if (vr.in_group) vr.outer_rail = if (next_vr.in_group and next_vr.turn_num == vr.turn_num) .middle else .bottom;
            } else if (vr.in_group) {
                vr.outer_rail = .bottom;
            }
            const live = if (state.focus_layout) try liveWorkbenchStep(fa, state, tl_md, tl_cache, child_is_running, vr) else null;
            if (vr.is_active or (live != null and live.?.symbol == null)) has_visible_shimmer = true;
            const hit_opt: ?*VisibleRowHit = if (row < state.visible_hits.len) &state.visible_hits[row] else null;
            if (hit_opt) |hp| {
                hp.turn_header = vr.vkind == .turn_progress and vr.fold_key != null;
                hp.fold_key = vr.fold_key;
                hp.source_id = vr.source_id;
                hp.no_focus = vr.no_focus;
                hp.fold_is_folded = vr.fold_is_folded;
            }
            if (live != null or (state.focus_layout and (vr.vkind == .activity_summary or vr.vkind == .thinking_header))) {
                try renderWorkbenchActivity(fa, body, tokens, state, vr, row, marker_x, marked_w, live);
            } else switch (vr.vkind) {
                .blank => {},
                .turn_progress => unreachable,
                .turn_meta => {
                    const metrics = tl_md.metricsFor(vr.turn_num) orelse continue;
                    const msg = try receipt(fa, body, metrics, card_w);
                    _ = body.printSegment(.{ .text = clipSliceToCols(body, msg, card_w), .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_canvas } }, .{ .row_offset = row, .col_offset = card_x, .wrap = .none });
                },
                .user_padding => {
                    const pad = body.child(.{ .x_off = @intCast(marker_x), .y_off = @intCast(row), .width = marked_w, .height = 1 });
                    pad.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = sentMessageStyle(tokens, true) });
                },
                .user_message => try renderTimelineUserBubble(state.language(), fa, body, tokens, vr, row, marker_x, marked_w, hit_opt, state.focus_layout),
                .activity_summary => try renderTimelineActivityBar(fa, body, tokens, state, vr, row, marker_x, marked_w),
                .thinking_header => try renderTimelineThinkingHeader(fa, body, tokens, state, vr, row, marker_x, marked_w),
                .thinking_line => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    const row_bg = if (tokens.mode != .no_color and tokens.bg_surface != .default) tokens.bg_surface else tokens.bg_canvas;
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = row_bg } });
                    const inner_rail_x: u16 = if (vr.in_group) 4 else 0;
                    const body_x: u16 = Layout.activityBodyOffset(state.focus_layout, vr.in_group);
                    if (!state.focus_layout and vr.in_group) {
                        const outer_g: []const u8 = if (vr.outer_rail == .bottom) "╰" else "│";
                        _ = row_win.printSegment(.{ .text = outer_g, .style = .{ .fg = tokens.border_focus, .bg = row_bg } }, .{ .col_offset = 0 });
                    }
                    if (!state.focus_layout and vr.fold_rail == .footer) {
                        if (card_w > inner_rail_x + 3) {
                            _ = row_win.printSegment(.{
                                .text = "╰─ ",
                                .style = .{ .fg = tokens.accent_alt, .bg = row_bg },
                            }, .{ .row_offset = 0, .col_offset = inner_rail_x });
                            _ = row_win.printSegment(.{
                                .text = clipSliceToCols(row_win, vr.text, card_w -| (inner_rail_x + 3)),
                                .style = .{ .fg = tokens.fg_muted, .bg = row_bg, .italic = true },
                            }, .{ .row_offset = 0, .col_offset = inner_rail_x + 3, .wrap = .none });
                        }
                    } else {
                        const rail_glyph: []const u8 = if (vr.fold_rail == .bottom) "╰" else "│";
                        if (!state.focus_layout and card_w > inner_rail_x) {
                            _ = row_win.printSegment(.{
                                .text = rail_glyph,
                                .style = .{ .fg = tokens.accent_alt, .bg = row_bg },
                            }, .{ .row_offset = 0, .col_offset = inner_rail_x });
                        }
                        if (card_w > body_x) {
                            _ = row_win.printSegment(.{
                                .text = clipSliceToCols(row_win, vr.text, card_w -| body_x),
                                .style = tokens.thinkingStyle(row_bg),
                            }, .{ .row_offset = 0, .col_offset = body_x, .wrap = .none });
                        }
                    }
                },
                .tool_header => try renderTimelineToolCard(fa, body, tokens, state, tl_md, vr, row, marker_x, marked_w),
                .subagent_card => try renderTimelineSubagentCard(fa, body, tokens, state, vr, row, marker_x, marked_w),
                .subagent_detail => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    const row_bg = if (tokens.mode != .no_color and tokens.bg_surface != .default) tokens.bg_surface else tokens.bg_canvas;
                    const rail_fg: vaxis.Color = if (vr.level == 2) tokens.err else if (vr.level == 3) tokens.warn else tokens.border_focus;
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = row_bg } });
                    const rail_glyph: []const u8 = if (vr.fold_rail == .bottom) "╰" else "│";
                    if (!state.focus_layout and card_w > 2) {
                        _ = row_win.printSegment(.{
                            .text = rail_glyph,
                            .style = .{ .fg = rail_fg, .bg = row_bg },
                        }, .{ .col_offset = 0 });
                    }
                    const body_x = Layout.activityBodyOffset(state.focus_layout, false);
                    if (card_w > body_x) {
                        const det_st: vaxis.Style = if (vr.level == 2)
                            .{ .fg = tokens.err, .bg = row_bg }
                        else if (vr.level == 3)
                            .{ .fg = tokens.warn, .bg = row_bg }
                        else
                            .{ .fg = tokens.fg_secondary, .bg = row_bg };
                        _ = row_win.printSegment(.{
                            .text = clipSliceToCols(row_win, vr.text, card_w -| body_x),
                            .style = det_st,
                        }, .{ .row_offset = 0, .col_offset = body_x, .wrap = .none });
                    }
                },
                .tool_output => {
                    if (vr.fold_key != null and !vr.no_focus) inspection.has_output_toggle = true;
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    const row_bg = if (tokens.mode != .no_color and tokens.bg_surface != .default) tokens.bg_surface else tokens.bg_canvas;
                    const rail_fg: vaxis.Color = if (vr.level == 2) tokens.err else tokens.border_focus;
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = row_bg } });
                    const inner_rail_x: u16 = if (vr.in_group) 4 else 0;
                    const body_x: u16 = Layout.activityBodyOffset(state.focus_layout, vr.in_group);
                    if (!state.focus_layout and vr.in_group) {
                        const outer_g: []const u8 = if (vr.outer_rail == .bottom) "╰" else "│";
                        _ = row_win.printSegment(.{ .text = outer_g, .style = .{ .fg = tokens.border_focus, .bg = row_bg } }, .{ .col_offset = 0 });
                    }
                    if (!state.focus_layout and vr.fold_rail == .footer) {
                        if (card_w > inner_rail_x + 3) {
                            _ = row_win.printSegment(.{
                                .text = "╰─ ",
                                .style = .{ .fg = rail_fg, .bg = row_bg },
                            }, .{ .col_offset = inner_rail_x });
                            _ = row_win.printSegment(.{
                                .text = clipSliceToCols(row_win, vr.text, card_w -| (inner_rail_x + 3)),
                                .style = .{ .fg = tokens.fg_muted, .bg = row_bg, .italic = true },
                            }, .{ .row_offset = 0, .col_offset = inner_rail_x + 3, .wrap = .none });
                        }
                    } else {
                        const rail_glyph: []const u8 = if (vr.fold_rail == .bottom) "╰" else "│";
                        if (!state.focus_layout and card_w > inner_rail_x) {
                            _ = row_win.printSegment(.{
                                .text = rail_glyph,
                                .style = .{ .fg = rail_fg, .bg = row_bg },
                            }, .{ .col_offset = inner_rail_x });
                        }
                        const text_st: vaxis.Style = if (vr.fold_key != null)
                            .{ .fg = tokens.link, .bg = row_bg, .ul_style = .single }
                        else if (std.mem.startsWith(u8, vr.text, "… "))
                            .{ .fg = tokens.fg_muted, .bg = row_bg, .italic = true }
                        else
                            .{ .fg = tokens.fg_secondary, .bg = row_bg };
                        if (card_w > body_x) {
                            renderTextWithDetectedLinks(
                                row_win,
                                vr.text,
                                vr.links,
                                text_st,
                                tokens.link,
                                0,
                                body_x,
                                card_w,
                                @intCast(@max(@as(i17, 0), row_win.x_off)),
                                hit_opt,
                            );
                        }
                    }
                },
                .diff_row => {
                    if (vr.diff_lay) |lay| {
                        const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                        const row_bg = if (tokens.mode != .no_color and tokens.bg_surface != .default) tokens.bg_surface else tokens.bg_canvas;
                        if (vr.fold_rail == .none and !vr.in_group) {
                            _ = diff_mod.drawWithOptions(row_win, tokens, lay.*, .{ .lang = state.language(), .scroll = vr.diff_idx, .show_overflow = false });
                            continue;
                        }
                        const rail_fg: vaxis.Color = if (vr.level == 2) tokens.err else tokens.border_focus;
                        const rail_glyph: []const u8 = if (vr.fold_rail == .bottom) "╰" else "│";
                        const inner_rail_x: u16 = if (vr.in_group) 4 else 0;
                        const body_x: u16 = Layout.activityBodyOffset(state.focus_layout, vr.in_group);
                        row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = row_bg } });
                        if (!state.focus_layout and vr.in_group) {
                            const outer_g: []const u8 = if (vr.outer_rail == .bottom) "╰" else "│";
                            _ = row_win.printSegment(.{ .text = outer_g, .style = .{ .fg = tokens.border_focus, .bg = row_bg } }, .{ .col_offset = 0 });
                        }
                        if (!state.focus_layout and card_w > inner_rail_x) {
                            _ = row_win.printSegment(.{
                                .text = rail_glyph,
                                .style = .{ .fg = rail_fg, .bg = row_bg },
                            }, .{ .col_offset = inner_rail_x });
                        }
                        const dw = card_w -| body_x;
                        if (dw > 0) {
                            const diff_win = body.child(.{ .x_off = @intCast(card_x + body_x), .y_off = @intCast(row), .width = dw, .height = 1 });
                            _ = diff_mod.drawWithOptions(diff_win, tokens, lay.*, .{ .lang = state.language(), .scroll = vr.diff_idx, .show_overflow = false });
                        }
                    }
                },
                .turn_files => {
                    const reviewable = state.focus_layout and vr.has_review_diff;
                    if (reviewable) {
                        if (hit_opt) |hit| hit.review_turn = vr.turn_num;
                    }
                    const row_win = body.child(.{ .x_off = @intCast(marker_x), .y_off = @intCast(row), .width = marked_w, .height = 1 });
                    const row_bg = if (tokens.mode != .no_color and tokens.bg_surface != .default) tokens.bg_surface else tokens.bg_canvas;
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_secondary, .bg = row_bg } });
                    const st: vaxis.Style = .{ .fg = if (state.focus_layout) tokens.link else tokens.fg_secondary, .bg = row_bg, .bold = state.focus_layout, .ul_style = if (reviewable) .single else .off };
                    _ = row_win.printSegment(.{ .text = if (state.focus_layout) Glyph.dot ++ " " else " " ++ Glyph.dot ++ " ", .style = .{ .fg = if (state.focus_layout) tokens.accent else tokens.warn, .bg = row_bg, .bold = true } }, .{ .col_offset = 0 });
                    const hint = reviewable and marked_w >= 52;
                    const end = marked_w -| @as(u16, if (hint) 19 else 1);
                    var col: u16 = if (state.focus_layout) 2 else 3;
                    if (vr.tool_meta) |meta| {
                        const add = try fa.print("+{d}", .{meta.diff_added orelse 0});
                        const del = try fa.print("−{d}", .{meta.diff_removed orelse 0});
                        const reserve = row_win.gwidth(add) + row_win.gwidth(del) + 4;
                        printSegAdv(row_win, try truncateUtf8ToWidth(fa, vr.text, end -| col -| reserve), st, 0, &col, end);
                        col +|= 2;
                        printSegAdv(row_win, add, .{ .fg = tokens.ok, .bg = row_bg }, 0, &col, end);
                        col +|= 2;
                        printSegAdv(row_win, del, .{ .fg = tokens.err, .bg = row_bg }, 0, &col, end);
                    } else printSegAdv(row_win, try truncateUtf8ToWidth(fa, vr.text, end -| col), st, 0, &col, end);
                    if (hint) try drawField(fa, row_win, 0, @min(col +| 3, marked_w - 17), marked_w, state.language().text("Ctrl+D Review ›", "Ctrl+D 查看差异 ›"), .{ .fg = tokens.fg_secondary, .bg = row_bg });
                },
                .code_open => try renderTimelineCodeOpen(state.language() == .zh, fa, body, tokens, vr, row, card_x, card_w),
                .code_close => renderTimelineCodeClose(body, tokens, row, card_x, card_w),
                .code_line => renderTimelineCodeLine(body, true, tokens, vr, row, card_x, card_w),
                .heading => {
                    var hcol: u16 = card_x;
                    if (vr.prefix.len > 0) {
                        _ = body.printSegment(.{
                            .text = vr.prefix,
                            .style = .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true },
                        }, .{ .row_offset = row, .col_offset = hcol });
                        hcol +|= body.gwidth(vr.prefix);
                    }
                    const hfg = if (state.focus_layout) tokens.fg_primary else switch (vr.level) {
                        1 => tokens.accent,
                        2 => tokens.fg_primary,
                        3 => tokens.accent_alt,
                        else => tokens.fg_secondary,
                    };
                    try renderWrappedSpansRow(fa, body, state.visible_body_x1, tokens, vr.spans, .{
                        .fg = hfg,
                        .bg = tokens.bg_canvas,
                        .bold = true,
                    }, row, hcol, hit_opt);
                },
                .hr => {
                    const rule_len: usize = @min(body_text_w, 60);
                    const rule_buf = try fa.alloc(u8, rule_len * 3);
                    for (0..rule_len) |ri| {
                        @memcpy(rule_buf[ri * 3 .. ri * 3 + 3], "─");
                    }
                    _ = body.printSegment(.{
                        .text = rule_buf,
                        .style = .{ .fg = tokens.border, .bg = tokens.bg_canvas },
                    }, .{ .row_offset = row, .col_offset = card_x });
                },
                .blockquote => {
                    const bq_w: u16 = @min(card_w, @as(u16, @intCast(layout.prose_max_cols))) + (card_x - marker_x);
                    const bq_win = body.child(.{ .x_off = @intCast(marker_x), .y_off = @intCast(row), .width = bq_w, .height = 1 });
                    bq_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
                    _ = body.printSegment(.{
                        .text = vr.prefix,
                        .style = .{ .fg = tokens.accent_alt, .bg = tokens.bg_surface, .bold = true },
                    }, .{ .row_offset = row, .col_offset = marker_x });
                    try renderWrappedSpansRow(fa, body, @min(main_w, marker_x + bq_w), tokens, vr.spans, .{
                        .fg = tokens.fg_secondary,
                        .bg = tokens.bg_surface,
                        .italic = true,
                    }, row, marker_x + body.gwidth(vr.prefix), hit_opt);
                },
                .list_item => {
                    _ = body.printSegment(.{
                        .text = vr.prefix,
                        .style = .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true },
                    }, .{ .row_offset = row, .col_offset = marker_x });
                    try renderWrappedSpansRow(fa, body, state.visible_body_x1, tokens, vr.spans, tokens.primaryStyle(), row, marker_x + body.gwidth(vr.prefix), hit_opt);
                },
                .table_sep, .table_cells => try renderTimelineTableRow(fa, body, tokens, vr, row, card_x, card_w, hit_opt),
                .paragraph => {
                    try renderWrappedSpansRow(fa, body, state.visible_body_x1, tokens, vr.spans, tokens.primaryStyle(), row, card_x, hit_opt);
                },
            }
            if (state.focus_layout) paintFoldTree(body, tokens, vr, row, marker_x, marked_w);
            if (inspecting and !vr.no_focus and (vr.fold_key == state.focus_key or
                (is_root_tl and vr.vkind == .turn_progress and layout.ownsProgressFocus(state, vr.turn_num))))
            {
                inspection.visible = true;
                if (vr.fold_key != null) inspection.folded = vr.fold_is_folded;
                paintFocusedRow(body, row, marker_x, marked_w, tokens, state.focus_layout, vr.vkind == .turn_progress);
            }
        }
        if (is_root_tl) paintStreamGlow(body, tokens, state, fresh_text, scroll_off, top_banner_rows, marker_x, card_x, card_w);
    }

    // The highlighted step owns Enter. When it disappears, return the
    // visible caret and key bindings to the draft together.
    if (inspecting) {
        if (inspection.visible) {
            win.hideCursor();
        } else {
            state.focus_key = null;
            state.follow_before_inspect = false;
        }
    }

    // Render status bar, sidebar, and session header AFTER cache/turns update (P2-04)
    if (sidebar_visible) {
        const side_win = win.child(.{
            .x_off = @intCast(main_w),
            .y_off = 0,
            .width = sidebar_w,
            .height = if (state.focus_layout) win.height -| composer_chrome_from_bottom -| strip_rows else win.height - Layout.bottom_bar_rows,
        });
        try sidebar.renderSidebar(fa, side_win, tokens, state);
    }
    const need_anim = (has_visible_shimmer or state.is_running) and state.motion() and tokens.mode != .no_color;
    state.shimmer_active.store(need_anim, .release);

    try renderEditorPopup(fa, win, tokens, state, top_hdr_rows, win.height -| popup_anchor_from_bottom, comp_x, comp_w);
    if (!state.focus_layout and !state.panel.open and state.pending_approval == null and state.pending_question == null and
        !state.rewind_panel_open and !state.agents_modal_open and !state.queue.focused and !state.at_popup_dismissed and
        !isSlashPopupOpen(state) and state.at_candidates.items.len > 0 and
        win.height >= Layout.slash_popup_min_screen_height)
    {
        if (findActiveAtQuery(state.composer.items, state.cursor)) |at_q| {
            var matches: [Layout.at_popup_candidates_cap]usize = undefined;
            const mcount = filterAtCandidates(state.at_candidates.items, at_q.query, &matches);
            if (mcount > 0) {
                const max_vis: usize = @min(Layout.at_popup_max_rows, @as(usize, win.height -| (dynamic_chrome_rows + strip_rows + 2)));
                const vis_rows: usize = @min(mcount, @max(@as(usize, 1), max_vis));
                state.at_popup_vp.total_items = mcount;
                state.at_popup_vp.ensureVisible(vis_rows);
                const pop_h: u16 = @intCast(vis_rows + 2);
                const pop_y: i17 = @max(@as(i17, @intCast(top_hdr_rows)), @as(i17, @intCast(win.height)) - @as(i17, @intCast(popup_anchor_from_bottom)) - @as(i17, @intCast(pop_h)));
                const pop_win = try createRoundedPopupWindow(win, comp_x, comp_w, pop_y, pop_h, top_hdr_rows, state.focus_layout, referenceLabel(state.language(), ""), state.at_popup_vp.selected, mcount, tokens, fa);
                state.popup_rect = .{
                    .x0 = comp_x,
                    .y0 = @intCast(@max(@as(i17, 0), pop_y)),
                    .x1 = comp_x +| comp_w,
                    .y1 = @intCast(@max(@as(i17, 0), pop_y) + @as(i17, pop_h)),
                    .active = true,
                };
                const inner_w: u16 = @max(@as(u16, 4), pop_win.width);
                var r: usize = 0;
                while (r < vis_rows and state.at_popup_vp.scroll_offset + r < mcount) : (r += 1) {
                    const idx = state.at_popup_vp.scroll_offset + r;
                    const cand = state.at_candidates.items[matches[idx]];
                    const is_sel = (idx == state.at_popup_vp.selected);
                    const row_bg: vaxis.Color = if (is_sel) tokens.selection_bg else tokens.bg_card;
                    const row_st: vaxis.Style = if (is_sel)
                        tokens.selectionStyle()
                    else
                        .{ .fg = tokens.fg_primary, .bg = row_bg };
                    const rwin = pop_win.child(.{ .x_off = 0, .y_off = @intCast(r), .width = pop_win.width, .height = 1 });
                    rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

                    var col: u16 = 0;
                    const ptr_st = selectorPointerStyle(tokens, row_st, row_bg, is_sel);
                    printSegAdv(rwin, Glyph.selection(is_sel), ptr_st, 0, &col, inner_w);

                    const pill_txt = if (cand.kind == .skill) "[skill]" else if (comp.imageExtension(cand.name)) "[image]" else "[file]";
                    const pill_fg = if (cand.kind == .skill) tokens.accent else tokens.fg_secondary;
                    const pill_bg = if (is_sel) row_bg else if (cand.kind == .skill) tokens.bg_accent_soft else tokens.bg_card_header;
                    const pill_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = pill_fg, .bg = pill_bg, .bold = true };
                    printSegAdv(rwin, pill_txt, pill_st, 0, &col, inner_w);
                    printSegAdv(rwin, " @", row_st, 0, &col, inner_w);

                    const match_st = tokens.matchStyle(is_sel, row_bg);
                    printMatchedText(rwin, cand.name, at_q.query, row_st, match_st, 0, &col, inner_w);

                    if (cand.description.len > 0 and col + 4 < inner_w) {
                        const desc_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_secondary else tokens.fg_muted, .bg = row_bg };
                        printSegAdv(rwin, " — ", desc_st, 0, &col, inner_w);
                        const rem = inner_w -| col;
                        const desc_shown = try truncateUtf8ToWidth(fa, cand.description, rem);
                        printSegAdv(rwin, desc_shown, desc_st, 0, &col, inner_w);
                    }
                }
            }
        }
    }

    // Classic layout keeps its compact slash menu.
    if (!state.focus_layout and isSlashPopupOpen(state) and win.height >= Layout.slash_popup_min_screen_height) {
        const menu = state_mod.CommandMenu.collect(state);
        const mcount = menu.len;
        if (mcount > 0) {
            const slash_q = std.mem.trimStart(u8, state.composer.items, "/");
            const max_vis: usize = @min(Layout.slash_popup_max_rows, @as(usize, win.height -| (dynamic_chrome_rows + strip_rows + 2)));
            const vis_rows: usize = @min(mcount, @max(@as(usize, 1), max_vis));
            menu.syncViewport(state, vis_rows);
            state.completion_visible_rows = vis_rows;
            const pop_h: u16 = @intCast((if (state.focus_layout) @max(1, max_vis) else vis_rows) + 2);
            const pop_y: i17 = @max(@as(i17, @intCast(top_hdr_rows)), @as(i17, @intCast(win.height)) - @as(i17, @intCast(popup_anchor_from_bottom)) - @as(i17, @intCast(pop_h)));
            const pop_win = try createRoundedPopupWindow(win, comp_x, comp_w, pop_y, pop_h, top_hdr_rows, state.focus_layout, (state.language().text("Commands", "命令")), state.slash_popup_vp.selected, mcount, tokens, fa);
            state.popup_rect = .{
                .x0 = comp_x,
                .y0 = @intCast(@max(@as(i17, 0), pop_y)),
                .x1 = comp_x +| comp_w,
                .y1 = @intCast(@max(@as(i17, 0), pop_y) + @as(i17, pop_h)),
                .active = true,
            };
            state.completion_first_row = state.popup_rect.y0 + 1;
            const inner_w: u16 = @max(@as(u16, 4), pop_win.width);
            var r: usize = 0;
            while (r < vis_rows and state.slash_popup_vp.scroll_offset + r < mcount) : (r += 1) {
                const idx = state.slash_popup_vp.scroll_offset + r;
                const is_sel = (idx == state.slash_popup_vp.selected);
                const row_bg: vaxis.Color = if (is_sel) tokens.selection_bg else tokens.bg_card;
                const row_st: vaxis.Style = if (is_sel)
                    tokens.selectionStyle()
                else
                    .{ .fg = tokens.fg_primary, .bg = row_bg };
                const rwin = pop_win.child(.{ .x_off = 0, .y_off = @intCast(r), .width = pop_win.width, .height = 1 });
                rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

                var col: u16 = 0;
                const ptr_st = selectorPointerStyle(tokens, row_st, row_bg, is_sel);
                printSegAdv(rwin, if (is_sel) " ▸ /" else "   /", ptr_st, 0, &col, inner_w);

                const match_st = tokens.matchStyle(is_sel, row_bg);
                const pill_bg = if (is_sel) row_bg else tokens.bg_card_header;

                const item = menu.items[idx];
                printMatchedText(rwin, item.name, slash_q, row_st, match_st, 0, &col, inner_w);
                if (item.action == .builtin) {
                    const sp = BUILTIN_SLASH_COMMANDS[@backingInt(item.action.builtin)];
                    if (sp.args_hint.len > 0) {
                        const arg_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_secondary, .bg = row_bg };
                        printSegAdv(rwin, " ", arg_st, 0, &col, inner_w);
                        printSegAdv(rwin, sp.args_hint, arg_st, 0, &col, inner_w);
                    }
                }
                printSegAdv(rwin, " ", row_st, 0, &col, inner_w);
                const cmd_pill_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_secondary, .bg = pill_bg, .bold = true };
                printSegAdv(rwin, "[cmd]", cmd_pill_st, 0, &col, inner_w);
                if (col + 4 < inner_w) {
                    const desc_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_secondary else tokens.fg_muted, .bg = row_bg };
                    printSegAdv(rwin, " — ", desc_st, 0, &col, inner_w);
                    const desc_shown = try truncateUtf8ToWidth(fa, item.label, inner_w -| col);
                    printSegAdv(rwin, desc_shown, desc_st, 0, &col, inner_w);
                }
            }
        }
    }

    // Complete the chrome after the popup has established its hints. A long
    // notice can use the header without moving either group below the editor.
    const bar = win.child(.{ .y_off = @intCast(win.height - Layout.bottom_bar_rows), .height = Layout.bottom_bar_rows });
    bar.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
    var header_notice: []const u8 = "";
    if (state.focus_layout) {
        header_notice = try renderWorkbenchBar(fa, win, bar, tokens, state, has_visible_shimmer, top_hdr_rows > 0, inspection);
    } else {
        try renderStatusBar(fa, win, bar, tokens, state, sidebar_visible, inspection);
    }
    if (top_hdr_rows > 0) {
        const hdr_win = win.child(.{ .x_off = 0, .y_off = 0, .width = main_w, .height = 1 });
        try sidebar.renderSessionHeader(fa, hdr_win, tokens, state, win.width >= sidebar.min_screen_width and win.height >= Layout.sidebar_min_rows, header_notice);
    }

    // Draw the same transient surface above either finished scene.
    if (floating) {
        try renderCenteredPanel(fa, win, tokens, state);
    } else if (docked_panel and win.height >= Layout.panel_min_screen_height) {
        const panel_width = if (setup_home) home_width else comp_w;
        const panel_x = if (setup_home) (main_w - home_width) / 2 else comp_x;
        const ph: u16 = @min(if (state.editingProviderSetup()) @as(u16, 10) else state.panel.fixed_height, win.height -| (top_hdr_rows + composer_chrome_from_bottom));
        const bottom_y = win.height - composer_chrome_from_bottom - ph;
        const py: i17 = @intCast(if (setup_home) @min(bottom_y, win.height / 2 - 1) else bottom_y);
        if (!state.focus_layout and tokens.mode != .no_color and tokens.bg_shadow != .default and !std.meta.eql(tokens.bg_card, tokens.bg_canvas) and py > @as(i17, @intCast(top_hdr_rows)) and comp_w > 0) {
            const sh_win = win.child(.{ .x_off = @intCast(comp_x), .y_off = py - 1, .width = comp_w, .height = 1 });
            sh_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_shadow } });
        }
        const area = panelWindow(win, tokens, .{
            .x_off = panel_x,
            .y_off = py,
            .width = panel_width,
            .height = ph,
            .border = .{ .where = .all, .style = .{ .fg = tokens.border, .bg = tokens.bg_card }, .glyphs = .single_rounded },
        });
        state.modal_rect = .{ .x0 = panel_x, .y0 = @intCast(py), .x1 = panel_x + panel_width, .y1 = @intCast(py + ph), .active = true };
        try renderDataPanel(fa, area, tokens, state);
    }

    // A prompt must not resize the transcript or lose space to a multiline draft.
    const prompt_bottom = if (state.focus_layout) Layout.bottom_bar_rows + comp_bot_gap else composer_chrome_from_bottom;
    var rendered_approval_id: ?u64 = null;
    var rendered_approval_seq: ?u64 = null;
    if (win.height >= Layout.panel_min_screen_height) {
        if (state.pending_question != null) {
            try renderQuestionPanel(state, fa, win, tokens.forOverlay(), comp_x, comp_w, top_hdr_rows, prompt_bottom);
            if (!state.focus_layout) state.modal_rect = .{ .x0 = comp_x, .y0 = top_hdr_rows, .x1 = comp_x +| comp_w, .y1 = win.height -| composer_chrome_from_bottom, .active = true };
        } else if (state.pending_approval) |*ap| {
            const avail_h: u16 = win.height -| (top_hdr_rows + prompt_bottom);
            const is_full = fullscreen_approval_open;
            const full_h: u16 = win.height -| (top_hdr_rows + 1);
            try renderApprovalPanel(state, fa, win, if (is_full) tokens else tokens.forOverlay(), comp_x, comp_w, top_hdr_rows, prompt_bottom);
            if (comp_w >= 20 and avail_h >= 7 and (!is_full or full_h >= 6)) {
                rendered_approval_id = ap.approval_id;
                rendered_approval_seq = ap.instance_seq;
                if (is_full) {
                    state.modal_rect = .{ .x0 = 0, .y0 = top_hdr_rows, .x1 = win.width, .y1 = win.height -| 1, .active = true };
                } else if (!state.focus_layout) {
                    state.modal_rect = .{ .x0 = comp_x, .y0 = top_hdr_rows, .x1 = comp_x +| comp_w, .y1 = win.height -| composer_chrome_from_bottom, .active = true };
                }
            }
        } else if (state.rewind_panel_open) {
            try renderRewindPanel(fa, win, tokens, state, comp_x, comp_w, top_hdr_rows, composer_chrome_from_bottom);
            state.modal_rect = .{ .x0 = comp_x, .y0 = top_hdr_rows, .x1 = comp_x +| comp_w, .y1 = win.height -| composer_chrome_from_bottom, .active = true };
        } else if (state.agents_modal_open) {
            try renderAgentsModal(fa, win, tokens.forOverlay(), state, comp_x, comp_w, top_hdr_rows, composer_chrome_from_bottom);
            state.modal_rect = .{ .x0 = comp_x, .y0 = top_hdr_rows, .x1 = comp_x +| comp_w, .y1 = win.height -| composer_chrome_from_bottom, .active = true };
        } else if (state.review_line) |idx| {
            if (state.reviewAt(idx)) |ln| {
                const h = @min(Layout.focus_panel_height, win.height -| (top_hdr_rows + composer_chrome_from_bottom));
                const y = win.height - composer_chrome_from_bottom - h;
                const area = panelWindow(win, tokens, .{ .x_off = 0, .y_off = @intCast(y), .width = comp_w, .height = h, .border = .{ .where = .all, .style = .{ .fg = tokens.border, .bg = tokens.bg_card }, .glyphs = .single_rounded } });
                area.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
                try drawField(fa, area, 0, 1, area.width, try state.language().print(fa, "Diff · {s}", "文件差异 · {s}", .{ln.tool_target}), .{ .fg = tokens.accent, .bg = tokens.bg_card, .bold = true });
                if (try diff_mod.parseText(fa, ln.display_json)) |d| {
                    const lay = try diff_mod.layoutRows(fa, &d, .{ .split = false, .show_toggle_hint = false });
                    const body = area.child(.{ .x_off = 0, .y_off = 2, .width = area.width, .height = area.height -| 3 });
                    state.review_offset = @min(state.review_offset, lay.rows.len -| body.height);
                    _ = diff_mod.drawWithOptions(body, tokens, lay, .{ .lang = state.language(), .scroll = state.review_offset, .show_overflow = false });
                } else try drawField(fa, area, 2, 1, area.width, state.language().text("No diff available", "该条记录没有可显示的差异"), tokens.cardStyle());
                const footer_text = if (state.is_running) state.language().text("←→ Change   ↑↓ Scroll   Esc Back", "←→ 切换变更   ↑↓ 滚动   Esc 返回") else state.language().text("←→ Change   ↑↓ Scroll   r Rewind   Esc Back", "←→ 切换变更   ↑↓ 滚动   r 回退   Esc 返回");
                try drawField(fa, area, area.height -| 1, 1, area.width, footer_text, tokens.cardStyle());
                bindFooter(state, area, area.height -| 1, 1, footer_text, .{ .kind = .review, .key = 0 });
                state.modal_rect = .{ .x0 = 0, .y0 = y, .x1 = comp_w, .y1 = y + h, .active = true };
            } else state.review_line = null;
        }
    } else if (state.pending_approval != null) {
        renderTinyTerminalNotice(win, tokens, state.language().text("Approval pending (resize terminal >= 12 rows)", "等待授权，请把终端放大至 12 行"));
    } else if (state.pending_question != null) {
        renderTinyTerminalNotice(win, tokens, state.language().text("Question pending (resize terminal >= 12 rows)", "等待回答，请把终端放大至 12 行"));
    }
    try renderImagePreview(fa, win, state, tokens);
    state.presented_approval_id = rendered_approval_id;
    state.presented_approval_seq = rendered_approval_seq;

    state_mod.recomputeHoverAtLastMousePos(vx, state);
    try presentFrame(vx, tty_w, state.indexed_colors);
}

// All modals cover the root viewport. Tint the exposed cells once, including
// whitespace, so links, prompts and code don't shine through the backdrop.
fn modalWindow(win: vaxis.Window, tokens: ThemeTokens, state: *TuiAppState, width: u16, height: u16) vaxis.Window {
    const x = (win.width - width) / 2;
    const y = (win.height - height) / 2;
    win.hideCursor();
    state.composer_rect.active = false;
    state.commands_rect.active = false;
    state.settings_rect.active = false;
    state.modal_rect = .{ .x0 = x, .y0 = y, .x1 = x + width, .y1 = y + height, .active = true };

    const colored = tokens.bg_backdrop == .rgb and tokens.bg_card == .rgb;
    const bg = tokens.bg_backdrop;
    const fg = tokens.fg_backdrop;
    const quiet = tokens.fg_backdrop_quiet;
    // Leave one row and two columns around the card. Hide tiny fragments
    // at the sides instead of leaving a single character in a narrow gutter.
    const left = if (x < 5) 0 else x - 2;
    const right = if (win.width - (x + width) < 5) win.width else x + width + 2;
    std.debug.assert(win.x_off == 0 and win.y_off == 0 and win.width == win.screen.width);
    for (0..win.height) |row| {
        const cells = win.screen.buf[row * win.width ..][0..win.width];
        const near = row >= y -| 1 and row <= y + height;
        var col: usize = 0;
        while (col < cells.len) {
            if (near and col == left) {
                // Don't leave half a wide glyph at either edge of the gutter.
                const start = left -| @as(u16, @intFromBool(left > 0 and cells[left - 1].char.width > 1));
                const end = right + @as(u16, @intFromBool(right < win.width and cells[right - 1].char.width > 1));
                const blank: vaxis.Cell = .{ .style = .{ .bg = bg } };
                if (row >= y and row < y + height) {
                    @memset(cells[start..x], blank);
                    @memset(cells[x + width .. end], blank);
                } else @memset(cells[start..end], blank);
                col = end;
                continue;
            }
            const cell = &cells[col];
            if (colored) {
                const weak = cell.style.fg.eql(tokens.border) or cell.style.fg.eql(tokens.fg_muted);
                cell.style = .{ .fg = if (weak) quiet else fg, .bg = bg };
                cell.link = .{};
            }
            col += 1;
        }
    }

    const outer = win.child(.{ .x_off = x, .y_off = y, .width = width, .height = height });
    if (!colored) return outer.child(.{ .border = .{ .where = .all, .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, .glyphs = .single_rounded } });
    // Only paint the padding. The caller fills the interior with its own content.
    const pad: vaxis.Cell = .{ .style = tokens.cardStyle() };
    outer.child(.{ .height = 1 }).fill(pad);
    outer.child(.{ .y_off = height - 1, .height = 1 }).fill(pad);
    for (1..height - 1) |row| {
        outer.writeCell(0, @intCast(row), pad);
        outer.writeCell(width - 1, @intCast(row), pad);
    }
    return outer.child(.{ .x_off = 1, .y_off = 1, .width = width -| 2, .height = height -| 2 });
}

fn modalWidth(cols: u16, limit: u16) u16 {
    return @min(limit, cols -| @as(u16, if (cols >= 44) 4 else 0));
}

// Viewport coordinates only. Panel size never depends on the active field, page,
// sidebar, language, draft height, or the existence of a conversation.
fn renderCenteredPanel(fa: std.mem.Allocator, win: vaxis.Window, tokens: ThemeTokens, state: *TuiAppState) !void {
    const width = modalWidth(win.width, Layout.settings_width);
    const height = @min(Layout.settings_height, win.height -| @as(u16, if (win.height >= 12) 2 else 0));
    const palette = tokens.forOverlay();
    try renderDataPanel(fa, modalWindow(win, palette, state, width, height), palette, state);
}

// Bind exactly the key labels drawn in a footer, including UTF-8 cell
// widths. Truncated or absent labels must not create invisible actions.
fn bindFooter(state: *TuiAppState, win: vaxis.Window, row: usize, x: usize, text: []const u8, target: state_mod.PanelHit) void {
    const keys = [_]struct { label: []const u8, key: u21 }{
        .{ .label = "Enter", .key = vaxis.Key.enter }, .{ .label = "Esc", .key = vaxis.Key.escape },
        .{ .label = "Tab", .key = vaxis.Key.tab },     .{ .label = "t ", .key = 't' },
        .{ .label = "f ", .key = 'f' },                .{ .label = "r ", .key = 'r' },
        .{ .label = "←", .key = vaxis.Key.left },
        .{ .label = "→", .key = vaxis.Key.right },
        .{ .label = "↑", .key = vaxis.Key.up },
        .{ .label = "↓", .key = vaxis.Key.down },
    };
    for (keys) |key| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, key.label)) |pos| {
            from = pos + key.label.len;
            if (key.label.len == 2 and pos != 0 and text[pos - 1] != ' ') continue;
            const start = x + win.gwidth(text[0..pos]);
            var hit = target;
            hit.key = key.key;
            const end = start + win.gwidth(key.label);
            if (end <= win.width) state.bindHit(win, row, start, end, hit);
            break;
        }
    }
}

fn renderReconcile(fa: std.mem.Allocator, win: vaxis.Window, state: *TuiAppState, tokens: ThemeTokens) !void {
    const r = state.reconcile_review.?;
    const calls = state.unknown_calls.items;
    const id = calls[r.index];
    const lang = state.language();
    const warning: vaxis.Style = .{ .fg = tokens.warn, .bg = tokens.bg_card, .bold = true };
    const normal = tokens.cardStyle();
    const clean_id = try theme.sanitizeTerminalText(fa, id);

    try drawField(fa, win, 1, 1, win.width, try fa.print("{d}/{d}  {s}", .{ r.index + 1, calls.len, clean_id }), normal);
    var action = lang.text("No action details. Check external state first.", "无操作详情，请先核实实际执行结果");
    for (state.md.lines.items) |line| {
        if (std.mem.eql(u8, line.callIdSlice(), id)) {
            action = try fa.print("{s}  {s}", .{ line.text, line.tool_target });
            break;
        }
    }
    const body_end: usize = win.height -| 1;
    const list_reserve: usize = if (!r.confirming and calls.len > 1 and body_end > 8) @min(calls.len, 2) + 1 else 0;
    const copy_limit: usize = body_end -| list_reserve;
    const wrap_w: usize = @max(@as(usize, 1), win.width -| 2);
    const action_lines = try keepClosingPunctuationOffLineStart(fa, try wrapTextToWidth(fa, action, wrap_w));
    const warn_text = if (r.confirming)
        lang.text("Verified the outcome? y to record", "已核实结果？按 y 记录")
    else
        lang.text("Check the result before confirming", "请先检查文件或外部系统的实际状态");
    const warn_lines = try keepClosingPunctuationOffLineStart(fa, try wrapTextToWidth(fa, warn_text, wrap_w));
    const exp1_lines = try keepClosingPunctuationOffLineStart(fa, try wrapTextToWidth(fa, lang.text("Records the result without rerunning the tool.", "确认会移除此待核对项，不会重试工具。"), wrap_w));
    const exp2_lines = try keepClosingPunctuationOffLineStart(fa, try wrapTextToWidth(fa, lang.text("Writes resume once all calls are verified.", "全部核对后将解除写入限制。"), wrap_w));

    const avail_rows: usize = copy_limit -| 2;
    const note_rows: usize = if (r.note.len != 0 and avail_rows > warn_lines.len + 1) 1 else 0;
    const text_limit: usize = copy_limit -| note_rows;
    const trailing_rows: usize = warn_lines.len + exp1_lines.len + exp2_lines.len + note_rows;
    const action_budget: usize = if (avail_rows == 0) 0 else @min(@as(usize, 4), @max(@as(usize, 1), avail_rows -| trailing_rows));
    const action_count: usize = @min(action_lines.len, action_budget);

    var cur_y: usize = 2;
    for (action_lines[0..action_count], 0..) |ln, i| {
        const row_text = if (i + 1 == action_count and action_lines.len > action_count)
            try truncateUtf8ToWidth(fa, try fa.print("{s}…", .{ln}), wrap_w)
        else
            ln;
        try drawField(fa, win, @intCast(cur_y), 1, win.width, row_text, normal);
        cur_y += 1;
    }
    var warn_drawn = warn_lines.len > 0;
    for (warn_lines) |ln| {
        if (cur_y >= text_limit) {
            warn_drawn = false;
            break;
        }
        try drawField(fa, win, @intCast(cur_y), 1, win.width, ln, warning);
        cur_y += 1;
    }
    state.reconcile_review.?.presented = r.confirming and win.height >= 6 and win.width >= 20 and warn_drawn;
    for ([_][]const []const u8{ exp1_lines, exp2_lines }) |group| {
        for (group) |ln| {
            if (cur_y >= text_limit) break;
            try drawField(fa, win, @intCast(cur_y), 1, win.width, ln, normal);
            cur_y += 1;
        }
    }
    if (r.note.len != 0 and cur_y < copy_limit) {
        try drawField(fa, win, @intCast(cur_y), 1, win.width, r.note, normal);
        cur_y += 1;
    }
    const list_top: usize = @max(cur_y + 1, 7);
    if (!r.confirming and calls.len > 1 and body_end > list_top) {
        const count = @min(calls.len, body_end - list_top);
        const start = @min(r.index -| count / 2, calls.len - count);
        for (calls[start..][0..count], 0..) |call, i| {
            const y: u16 = @intCast(list_top + i);
            const caption = try theme.sanitizeTerminalText(fa, call);
            try drawField(fa, win, y, 1, win.width, try fa.print("{s} {s}", .{ if (start + i == r.index) "▸" else " ", caption }), if (start + i == r.index) warning else normal);
            state.bindHit(win, y, 1, win.width, .{ .kind = .reconcile, .key = 0, .index = start + i });
        }
    }
}

fn renderDataPanel(fa: std.mem.Allocator, panel_win: vaxis.Window, tokens: ThemeTokens, state: *TuiAppState) !void {
    panel_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });

    const setup = state.editingProviderSetup();
    if (setup) {
        const lang = state.language();
        const title = switch (state.provider_setup) {
            .name => lang.text("Add provider", "添加服务商"),
            .rename => lang.text("Rename provider", "修改显示名称"),
            .choice => lang.text("Set up a provider", "配置模型服务"),
            .models => lang.text("Choose a model", "选择模型"),
            .manual => lang.text("Enter a model ID", "手动指定模型"),
            else => if (state.connection.editing) lang.text("Edit connection", "修改连接") else if (state.connection.preset == 0)
                lang.text("OpenAI-compatible", "自定义 · 兼容 OpenAI")
            else
                @TypeOf(state.connection).names[state.connection.preset],
        };
        try drawField(fa, panel_win, 0, 3, panel_win.width, title, .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true });
    } else if (state.focus_layout) {
        const title: []const u8 = if (state.cfg_picker) |pk| switch (pk.field) {
            .theme => state.language().text("Settings / Theme", "设置 / 主题"),
            .model => state.language().text("Settings / Model", "设置 / 选择模型"),
            .provider => state.language().text("Settings / Providers", "设置 / 模型服务"),
            else => settingLabel(state.language(), pk.field),
        } else switch (state.panel.tab) {
            .config => state.language().text("Settings", "设置"),
            .context => state.language().text("Usage & speed", "用量与速度"),
            .jobs => state.language().text("Jobs", "后台任务"),
            .status => if (state.reconcile_review != null) state.language().text("Review unresolved calls", "核对工具调用") else state.language().text("Status", "运行状态"),
            .help => state.language().text("Shortcuts & commands", "快捷键与命令"),
            .timeline => state.language().text("Settings / Timeline", "设置 / 时间线"),
        };
        try drawField(fa, panel_win, 0, 3, panel_win.width, title, .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true });
        if (state.panel.tab == .config and state.cfg_picker == null and panel_win.width >= 22) {
            const count = try fa.print("{d:>2}/{d}", .{ state.panel.settingsIndex() + 1, comp.DataPanelState.settings_fields.len });
            try drawField(fa, panel_win, 0, panel_win.width - 7, panel_win.width, count, .{ .fg = tokens.fg_muted, .bg = tokens.bg_card });
        }
    } else {
        const hdr_bg = if (tokens.mode == .no_color or tokens.bg_card_header == .default) tokens.bg_card else tokens.bg_card_header;
        const tab_bar = panel_win.child(.{ .x_off = 0, .y_off = 0, .width = panel_win.width, .height = 1 });
        tab_bar.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_secondary, .bg = hdr_bg } });
        const all_tabs = [_]struct { tab: DataPanelTab, label: []const u8 }{
            .{ .tab = .config, .label = " 1 config " },
            .{ .tab = .context, .label = " 2 context " },
            .{ .tab = .jobs, .label = " 3 jobs " },
            .{ .tab = .status, .label = " 4 status " },
            .{ .tab = .help, .label = " 5 help " },
            .{ .tab = .timeline, .label = " 6 timeline " },
        };
        const tab_specs = &all_tabs;
        const active_tab = state.panel.tab;
        var full_tabs_w: usize = 1;
        for (tab_specs) |ts| full_tabs_w += utf8DisplayWidth(ts.label) + 1;
        const compact_tabs = full_tabs_w > panel_win.width;
        var tcol: u16 = 1;
        for (tab_specs) |ts_full| {
            if (tcol >= panel_win.width) break;
            const is_cur = (active_tab == ts_full.tab);
            var ts = ts_full;
            if (compact_tabs and !is_cur) ts.label = switch (ts_full.tab) {
                .config => " 1 ",
                .context => " 2 ",
                .jobs => " 3 ",
                .status => " 4 ",
                .help => " 5 ",
                .timeline => " 6 ",
            };
            const tstyle: vaxis.Style = if (is_cur)
                tokens.selectionStyle()
            else
                .{ .fg = tokens.fg_secondary, .bg = hdr_bg };
            _ = tab_bar.printSegment(.{ .text = ts.label, .style = tstyle }, .{ .row_offset = 0, .col_offset = tcol });
            tcol +|= tab_bar.gwidth(ts.label) + 1;
        }
    }

    const body_top: u16 = 1;
    const rows: usize = @max(@as(usize, 1), panel_win.height -| 2);
    const pw: usize = @max(@as(usize, 8), @as(usize, panel_win.width));

    state.panel.rendered_body_rows = rows;
    if (state.reconcile_review != null) {
        try renderReconcile(fa, panel_win, state, tokens);
    } else if (setup) {
        try renderConnection(fa, panel_win, state, tokens, rows);
    } else switch (state.panel.tab) {
        .config => if (state.cfg_picker != null) {
            try renderConfigPicker(fa, panel_win, state, tokens, body_top, rows, pw);
        } else {
            try renderCtrlPConfigTab(fa, panel_win, state, tokens, body_top, rows, pw);
        },
        .jobs => try renderCtrlPJobsTab(fa, panel_win, state, tokens, body_top, rows, pw),
        .context => try renderCtrlPContextTab(fa, panel_win, state, tokens, body_top, rows, pw),
        .status => try renderCtrlPStatusTab(fa, panel_win, state, tokens, body_top, rows, pw),
        .help => try renderCtrlPHelpTab(fa, panel_win, state, tokens, body_top, rows, pw),
        .timeline => try renderCtrlPTimelineTab(fa, panel_win, state, tokens, body_top, rows, pw),
    }

    // Unified bottom status slot: left = tab-specific action/status, right = fixed-position keycap hints
    const slot_row: u16 = @intCast(panel_win.height -| 1);
    const slot_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const slot_win = panel_win.child(.{ .x_off = 0, .y_off = slot_row, .width = panel_win.width, .height = 1 });
    slot_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = slot_bg } });
    const hint = if (state.reconcile_review) |r|
        (if (r.confirming) state.language().text("y Mark verified", "y 确认已核实") else state.language().text("↑↓ Select  Enter Review", "↑↓ 选择  Enter 核对"))
    else if (setup) "" else if (state.focus_layout) panelHint(state, pw) else state.panel.statusSlot();
    const show_saved = !setup and !state.panel.timeline_nested and state.reconcile_review == null and settingsSaved(state);
    const slot_msg_w: usize = if (setup) utf8DisplayWidth(hint) else if (state.panel.timeline_nested and pw < 48) @min(14, utf8DisplayWidth(hint)) else if (state.focus_layout) (if (pw >= 62) @as(usize, 34) else 14) else @min(utf8DisplayWidth(hint), 14);
    const nav_variants = if (state.reconcile_review != null)
        [_][]const u8{ state.language().text("Esc Cancel", "Esc 取消"), "Esc", "", "" }
    else if (setup)
        connectionHints(state)
    else if (!state.focus_layout)
        [_][]const u8{ "Tab/1-6 switch · Esc close", "Tab · Esc close", "Esc close", "Esc" }
    else if (state.focus_layout and state.cfg_picker != null and state.cfg_picker.?.field == .provider)
        [_][]const u8{ state.language().text("Enter Select   Esc Back", "Enter 选择   Esc 返回"), state.language().text("Esc Back", "Esc 返回"), "Esc", "" }
    else if (state.focus_layout and state.cfg_picker != null)
        [_][]const u8{ state.language().text("Enter Apply   Esc Cancel", "Enter 应用   Esc 取消"), state.language().text("Esc Cancel", "Esc 取消"), "Esc", "" }
    else if (state.cfg_picker != null)
        [_][]const u8{ state.language().text("Enter Choose   Esc Cancel", "Enter 确认   Esc 取消"), state.language().text("Esc Cancel", "Esc 取消"), "Esc", "" }
    else if (state.panel.timeline_nested)
        [_][]const u8{ state.language().text("Enter Apply   Esc Cancel", "Enter 应用   Esc 取消"), state.language().text("Esc Cancel", "Esc 取消"), "Esc", "" }
    else if (state.command_origin.text.items.len > 0)
        [_][]const u8{ state.language().text("Esc Back", "Esc 返回"), state.language().text("Esc Back", "Esc 返回"), "Esc", "" }
    else
        [_][]const u8{ state.language().text("Esc Close", "Esc 关闭"), state.language().text("Esc Close", "Esc 关闭"), "Esc", "" };
    var fixed_nav_hint: []const u8 = nav_variants[nav_variants.len - 1];
    // The left slot holds secondary help or status; the primary action (`Enter Apply`) must not be
    // dropped to make room for it, so below 62 columns it only reserves a token amount.
    const slot_reserve: usize = if (state.focus_layout and pw < 62) @min(slot_msg_w, 6) else slot_msg_w;
    for (nav_variants) |nv| {
        if (pw >= utf8DisplayWidth(nv) + slot_reserve + 4) {
            fixed_nav_hint = nv;
            break;
        }
    }
    const nav_w: usize = utf8DisplayWidth(fixed_nav_hint);
    const nav_col: u16 = if (pw > nav_w + 2) @intCast(pw -| 1 -| nav_w) else 1;
    if (nav_col > 3) {
        // Keep the exit anchored. A confirmed save takes priority over partial help.
        const saved = state.language().text("Saved", "已保存");
        const status_col = if (show_saved) @max(1, nav_col -| (slot_win.gwidth(saved) + 3)) else nav_col;
        const left_budget = status_col -| 3;
        const first = hint[0 .. std.mem.indexOf(u8, hint, "  ") orelse hint.len];
        if (!show_saved or utf8DisplayWidth(first) <= left_budget) {
            const slot_txt = if (state.focus_layout) try fitHintSegments(fa, hint, left_budget) else try truncateUtf8ToWidth(fa, hint, left_budget);
            _ = slot_win.printSegment(.{
                .text = slot_txt,
                .style = .{ .fg = tokens.fg_secondary, .bg = slot_bg },
            }, .{ .row_offset = 0, .col_offset = 1 });
        }
        if (show_saved) try drawField(fa, slot_win, 0, status_col, nav_col - 1, saved, .{ .fg = tokens.ok, .bg = slot_bg });
    }
    if (pw > nav_w + 1) {
        if (state.reconcile_review) |review| {
            if (review.confirming) {
                state.bindHit(slot_win, 0, 1, @min(nav_col, 1 + utf8DisplayWidth(hint)), .{ .kind = .reconcile, .key = 'y' });
            } else bindFooter(state, slot_win, 0, 1, hint, .{ .kind = .reconcile, .key = 0 });
            state.bindHit(slot_win, 0, nav_col, pw, .{ .kind = .reconcile, .key = vaxis.Key.escape });
        } else if (setup) {
            bindFooter(state, slot_win, 0, nav_col, fixed_nav_hint, .{ .kind = .connection, .key = 0, .request = @backingInt(state.provider_setup) });
        } else if (state.cfg_picker != null) {
            bindFooter(state, slot_win, 0, nav_col, fixed_nav_hint, .{ .kind = .picker, .key = 0 });
        }
        renderKeycapHintLine(slot_win, 0, nav_col, @intCast(pw), fixed_nav_hint, tokens, slot_bg);
        if (state.panel.timeline_nested) {
            const boundary = nav_col + utf8DisplayWidth(fixed_nav_hint[0 .. std.mem.indexOf(u8, fixed_nav_hint, "Esc") orelse fixed_nav_hint.len]);
            state.bindHit(slot_win, 0, nav_col, boundary, .{ .kind = .timeline, .key = vaxis.Key.enter });
            state.bindHit(slot_win, 0, boundary, pw, .{ .kind = .timeline, .key = vaxis.Key.escape });
        }
    }
}

pub const StatusMidVariant = struct {
    text: []const u8,
    /// Highest left/right degradation step this variant may force (0 = only with full left & right).
    max_degrade: u8 = std.math.maxInt(u8),
};

pub const StatusBarPlan = struct {
    left: []const u8 = "",
    mid: []const u8 = "",
    right: []const u8 = "",
    mid_col: u16 = 0,
    right_col: u16 = 0,
};

/// Width-aware bottom status bar layout. All widths are display columns (never bytes).
/// Degrades right/left variants alternately (right first) so segments never overlap, and gives
/// transient center messages (notices like "Press Ctrl+C again to quit") priority over secondary
/// telemetry. Returned slices are borrowed from the inputs or allocated in `fa` (frame arena).
pub fn planStatusBar(
    fa: std.mem.Allocator,
    width: u16,
    left_variants: []const []const u8, // borrowed_in_cb; ordered richest → minimal, len >= 1
    right_variants: []const []const u8, // borrowed_in_cb; ordered richest → minimal (last may be ""), len >= 1
    mid_variants: []const StatusMidVariant, // borrowed_in_cb; ordered by preference
) !StatusBarPlan {
    const W: usize = width;
    const mid_pad: usize = 2; // min gap on each side of the center message

    // Alternating degradation order: (0,0) → (0,1) → (1,1) → (1,2) → (2,2) → ...
    var combos: [16][2]u8 = undefined;
    var n_combos: usize = 0;
    {
        var li: u8 = 0;
        var ri: u8 = 0;
        combos[0] = .{ 0, 0 };
        n_combos = 1;
        while (n_combos < combos.len) {
            if (ri + 1 < right_variants.len and ri <= li) {
                ri += 1;
            } else if (li + 1 < left_variants.len) {
                li += 1;
            } else if (ri + 1 < right_variants.len) {
                ri += 1;
            } else break;
            combos[n_combos] = .{ li, ri };
            n_combos += 1;
        }
    }

    const Finish = struct {
        fn make(w: usize, l: []const u8, r: []const u8, m: []const u8) StatusBarPlan {
            const lw = utf8DisplayWidth(l);
            const rw = utf8DisplayWidth(r);
            const mw = utf8DisplayWidth(m);
            const right_col: usize = w -| rw;
            var mid_col: usize = 0;
            if (m.len > 0) {
                const gap_start = lw + 2;
                const gap_end = right_col -| 2;
                const gap = gap_end -| gap_start;
                mid_col = gap_start + ((gap -| mw) / 2);
            }
            return .{
                .left = l,
                .right = r,
                .mid = m,
                .right_col = @intCast(@min(right_col, std.math.maxInt(u16))),
                .mid_col = @intCast(@min(mid_col, std.math.maxInt(u16))),
            };
        }
    };

    // 1. Fit a center message at full width, degrading telemetry as needed.
    for (mid_variants) |mv| {
        if (mv.text.len == 0) continue;
        const mw = utf8DisplayWidth(mv.text);
        for (combos[0..n_combos], 0..) |c, ci| {
            if (ci > mv.max_degrade) break;
            const l = left_variants[c[0]];
            const r = right_variants[c[1]];
            if (utf8DisplayWidth(l) + utf8DisplayWidth(r) + mw + mid_pad * 2 <= W) {
                return Finish.make(W, l, r, mv.text);
            }
        }
    }

    // 2. Center message still too wide: use the most degraded layout and truncate the last
    //    high-priority variant (≥ 8 cols). Low-priority variants (max_degrade < max) are dropped.
    var trunc_src: ?[]const u8 = null;
    for (mid_variants) |mv| {
        if (mv.text.len > 0 and mv.max_degrade == std.math.maxInt(u8)) trunc_src = mv.text;
    }
    if (trunc_src) |src| {
        const c = combos[n_combos - 1];
        const l = left_variants[c[0]];
        const r = right_variants[c[1]];
        const used = utf8DisplayWidth(l) + utf8DisplayWidth(r) + mid_pad * 2;
        if (W > used and W - used >= 8) {
            const m = try truncateUtf8ToWidth(fa, src, W - used);
            return Finish.make(W, l, r, m);
        }
    }

    // 3. No center message: richest non-overlapping left/right pair (≥ 1 col gap).
    for (combos[0..n_combos]) |c| {
        const l = left_variants[c[0]];
        const r = right_variants[c[1]];
        const rw = utf8DisplayWidth(r);
        if (utf8DisplayWidth(l) + rw + (if (rw > 0) @as(usize, 1) else 0) <= W) {
            return Finish.make(W, l, r, "");
        }
    }

    // 4. Extremely narrow: truncated minimal left only.
    const minimal = left_variants[left_variants.len - 1];
    return Finish.make(W, try truncateUtf8ToWidth(fa, minimal, W), "", "");
}

pub fn renderPopupCounterBadge(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    margin_x: u16,
    comp_w: u16,
    pop_y: i17,
    selected: usize,
    total: usize,
    tokens: ThemeTokens,
) !void {
    if (total == 0 or pop_y < 0) return;
    const shown_idx: usize = @min(total, selected + 1);
    const badge = try fa.print(" {d}/{d} ", .{ shown_idx, total });
    const bw = utf8DisplayWidth(badge);
    if (@as(usize, comp_w) <= bw + 3) return;
    const col: u16 = @intCast(@as(usize, margin_x) + @as(usize, comp_w) - 1 - bw);
    _ = win.printSegment(.{
        .text = badge,
        .style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.accent_alt, .bg = tokens.bg_card, .bold = true },
    }, .{ .row_offset = @intCast(pop_y), .col_offset = col });
}

pub fn renderHairlineDivider(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    row_off: u16,
    border_fg: vaxis.Color,
    bg_color: vaxis.Color,
) !void {
    if (win.width == 0 or row_off >= win.height) return;
    const w: usize = @intCast(win.width);
    const buf = try fa.alloc(u8, w * 3);
    for (0..w) |idx| {
        @memcpy(buf[idx * 3 .. idx * 3 + 3], "─");
    }
    _ = win.printSegment(.{
        .text = buf,
        .style = .{ .fg = border_fg, .bg = bg_color },
    }, .{ .row_offset = row_off, .col_offset = 0 });
}

/// Formats a compact graphical meter (`▓▓░░`) into `buf` (needs >= width * 3 bytes).
/// borrowed_in_cb: returns a subslice of `buf`.
pub fn formatMiniMeter(buf: []u8, pct: u32, width: usize) []const u8 {
    const w = @min(width, buf.len / 3);
    const clamped = @min(@as(u32, 100), pct);
    const filled: usize = (@as(usize, clamped) * w + 50) / 100;
    var pos: usize = 0;
    for (0..w) |idx| {
        const ch: []const u8 = if (idx < filled) "▓" else "░";
        @memcpy(buf[pos .. pos + 3], ch);
        pos += 3;
    }
    return buf[0..pos];
}

pub fn effortDotsStr(effort_str: []const u8) []const u8 {
    if (std.mem.eql(u8, effort_str, "xhigh")) return "●●●●";
    if (std.mem.eql(u8, effort_str, "high")) return "●●●○";
    if (std.mem.eql(u8, effort_str, "medium") or std.mem.eql(u8, effort_str, "med")) return "●●○○";
    if (std.mem.eql(u8, effort_str, "low")) return "●○○○";
    return "○○○○";
}

pub fn permBadgeStr(perm_str: []const u8) []const u8 {
    if (std.mem.eql(u8, perm_str, "auto")) return "[AUTO]";
    if (std.mem.eql(u8, perm_str, "full-access") or std.mem.eql(u8, perm_str, "full_access") or std.mem.eql(u8, perm_str, "full")) return "[FULL]";
    return "[ASK]";
}

pub fn shortModelName(model: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, model, '/')) |idx| {
        if (idx + 1 < model.len) return model[idx + 1 ..];
    }
    return model;
}

pub const ComposerSpanKind = enum {
    plain,
    paste_pill,
    at_ref,
    slash_cmd,
};

pub const ComposerSpan = struct {
    start: usize,
    end: usize,
    kind: ComposerSpanKind,
};

/// Tokenizes one composer line into inline styled byte spans (`[paste #N ...]`, `@ref`, leading `/cmd`, plain).
/// Returned slice lives in `fa` (frame arena).
pub fn collectComposerSpans(fa: std.mem.Allocator, line_idx: usize, line: []const u8) ![]const ComposerSpan {
    if (line.len == 0) return &.{};
    var spans: std.ArrayList(ComposerSpan) = .empty;
    var i: usize = 0;
    var plain_start: usize = 0;

    if (line_idx == 0) {
        var p: usize = 0;
        while (p < line.len and (line[p] == ' ' or line[p] == '\t')) : (p += 1) {}
        if (p < line.len and line[p] == '/') {
            var end = p + 1;
            while (end < line.len and !theme.isWhitespace(line[end])) : (end += 1) {}
            const after = line[p + 1 .. end];
            const has_extra_slash = std.mem.indexOfScalar(u8, after, '/') != null;
            const valid_cmd = !has_extra_slash and (after.len == 0 or std.ascii.isAlphabetic(after[0]));
            if (valid_cmd) {
                if (p > 0) try spans.append(fa, .{ .start = 0, .end = p, .kind = .plain });
                try spans.append(fa, .{ .start = p, .end = end, .kind = .slash_cmd });
                i = end;
                plain_start = end;
            }
        }
    }

    while (i < line.len) {
        if (line[i] == '[') {
            if (comp.parsePasteMarkerAt(line, i)) |sp| {
                if (sp.start > plain_start) {
                    try spans.append(fa, .{ .start = plain_start, .end = sp.start, .kind = .plain });
                }
                try spans.append(fa, .{ .start = sp.start, .end = sp.end, .kind = .paste_pill });
                i = sp.end;
                plain_start = sp.end;
                continue;
            }
        }
        if (line[i] == '@') {
            const at_boundary = (i == 0) or
                theme.isWhitespace(line[i - 1]) or
                line[i - 1] == '(' or
                line[i - 1] == '[' or
                line[i - 1] == '"' or
                line[i - 1] == '\'';
            if (at_boundary) {
                const end = comp.referenceEnd(line, i);
                if (end > i + 1) {
                    if (i > plain_start) {
                        try spans.append(fa, .{ .start = plain_start, .end = i, .kind = .plain });
                    }
                    try spans.append(fa, .{ .start = i, .end = end, .kind = .at_ref });
                    i = end;
                    plain_start = end;
                    continue;
                }
            }
        }
        const step = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        i = @min(line.len, i + step);
    }

    if (plain_start < line.len) {
        try spans.append(fa, .{ .start = plain_start, .end = line.len, .kind = .plain });
    }
    return spans.items;
}

fn composerSpanStyle(tokens: ThemeTokens, kind: ComposerSpanKind) vaxis.Style {
    if (tokens.mode == .no_color) {
        return switch (kind) {
            .plain => tokens.primaryStyle(),
            .paste_pill => .{ .bold = true, .ul_style = .single },
            .at_ref => .{ .bold = true, .ul_style = .single },
            .slash_cmd => .{ .bold = true },
        };
    }
    return switch (kind) {
        .plain => tokens.primaryStyle(),
        .paste_pill => .{ .fg = tokens.fg_primary, .bg = tokens.bg_accent_soft, .bold = true },
        .at_ref => .{ .fg = tokens.link, .bg = tokens.bg_canvas, .bold = true },
        .slash_cmd => .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true },
    };
}

fn renderComposerStyledLine(
    fa: std.mem.Allocator,
    comp_win: vaxis.Window,
    tokens: ThemeTokens,
    line_idx: usize,
    raw_line: []const u8,
    drop: usize,
    draw_row: u16,
    start_col: u16,
) !void {
    if (drop >= raw_line.len or start_col >= comp_win.width) return;
    const avail_w: u16 = comp_win.width -| start_col;
    if (avail_w == 0) return;
    const line_win = comp_win.child(.{ .x_off = @intCast(start_col), .y_off = @intCast(draw_row), .width = avail_w, .height = 1 });
    const spans = try collectComposerSpans(fa, line_idx, raw_line);
    var col: u16 = 0;
    for (spans) |sp| {
        if (col >= avail_w) break;
        if (sp.end <= drop) continue;
        const vis_start = @max(sp.start, drop);
        if (vis_start >= sp.end) continue;
        const seg = clipSliceToCols(line_win, raw_line[vis_start..sp.end], avail_w -| col);
        if (seg.len == 0) break;
        _ = line_win.printSegment(.{
            .text = seg,
            .style = composerSpanStyle(tokens, sp.kind),
        }, .{ .row_offset = 0, .col_offset = col, .wrap = .none });
        col +|= line_win.gwidth(seg);
    }
}

const KeycapPair = struct {
    key: []const u8,
    action: []const u8,
    warn_key: bool = false,
};

const IDLE_HINT_TIER0 = [_]KeycapPair{
    .{ .key = "Enter", .action = "send" },
    .{ .key = "Shift+↵", .action = "newline" },
    .{ .key = "Ctrl+O", .action = "details" },
    .{ .key = "Ctrl+G", .action = "editor" },
};
const IDLE_HINT_TIER1 = [_]KeycapPair{
    .{ .key = "Enter", .action = "send" },
    .{ .key = "Shift+↵", .action = "nl" },
    .{ .key = "Ctrl+G", .action = "edit" },
};
const IDLE_HINT_TIER2 = [_]KeycapPair{
    .{ .key = "Enter", .action = "send" },
    .{ .key = "Ctrl+G", .action = "edit" },
};
const IDLE_HINT_TIER3 = [_]KeycapPair{
    .{ .key = "Enter", .action = "send" },
};

const RUN_HINT_FOLLOW_TIER0 = [_]KeycapPair{
    .{ .key = "Enter", .action = "follow-up" },
    .{ .key = "Alt+↵", .action = "steer" },
    .{ .key = "Esc", .action = "stop", .warn_key = true },
};
const RUN_HINT_FOLLOW_TIER1 = [_]KeycapPair{
    .{ .key = "Alt+↵", .action = "steer" },
    .{ .key = "Esc", .action = "stop", .warn_key = true },
};
const RUN_HINT_STEER_TIER0 = [_]KeycapPair{
    .{ .key = "Enter", .action = "steer" },
    .{ .key = "Alt+↵", .action = "follow-up" },
    .{ .key = "Esc", .action = "stop", .warn_key = true },
};
const RUN_HINT_STEER_TIER1 = [_]KeycapPair{
    .{ .key = "Alt+↵", .action = "follow-up" },
    .{ .key = "Esc", .action = "stop", .warn_key = true },
};
const RUN_HINT_TIER2 = [_]KeycapPair{
    .{ .key = "Esc", .action = "stop", .warn_key = true },
};

fn formatKeycapTier(fa: std.mem.Allocator, pairs: []const KeycapPair) ![]const u8 {
    if (pairs.len == 0) return "";
    var out: std.Io.Writer.Allocating = .init(fa);
    errdefer out.deinit();
    for (pairs, 0..) |p, idx| {
        if (idx > 0) try out.writer.writeAll(" · ");
        try out.writer.writeAll(p.key);
        try out.writer.writeByte(' ');
        try out.writer.writeAll(p.action);
    }
    try out.writer.writeByte(' ');
    return out.toOwnedSlice();
}

// Share one field order and reserve the widest permission and effort labels.
// Typing, notifications and completion hints must never change this budget.
fn renderModelInfo(fa: std.mem.Allocator, win: vaxis.Window, t: ThemeTokens, state: *TuiAppState, row: u16, start: u16, limit: u16) !u16 {
    const lang = state.language();
    const mode = state.panel.currentPerm();
    const full = std.mem.eql(u8, mode, "full-access");
    const perm = if (full) lang.text("Full", "全权") else if (std.mem.eql(u8, mode, "auto")) lang.text("Auto", "自动") else lang.text("Ask", "询问");
    const model = switch (state.provider_setup) {
        .configured => state.activeModel(),
        .saving => lang.text("Connecting…", "正在连接…"),
        else => lang.text("/provider to connect", "/provider 连接模型服务"),
    };
    const effort = if (state.provider_setup == .configured and state.active_supports_reasoning) settingValue(state, .effort, state.activeEffortStr()) else "";
    const sep = if (limit -| start < 24) "·" else " · ";
    const gap = win.gwidth(sep);
    const muted: vaxis.Style = .{ .fg = t.fg_secondary, .bg = t.bg_canvas };
    try drawField(fa, win, row, start, limit, perm, .{ .fg = if (full) t.warn else t.accent, .bg = t.bg_canvas, .bold = true });
    const model_x = start + 4 + gap;
    if (limit <= model_x) return @min(limit, start + 4);
    try drawField(fa, win, row, start + 4, model_x, sep, muted);
    const show_effort = effort.len > 0 and limit - model_x >= gap + 8;
    const model_end = if (show_effort) limit - gap - 4 else limit;
    const budget = model_end - model_x;
    const provider = state.activeProvider();
    const qualified = state.provider_setup == .configured and state.providers.items.len > 1 and
        provider.len > 0 and utf8DisplayWidth(provider) + 1 + utf8DisplayWidth(model) <= budget;
    const name = if (qualified)
        try fa.print("{s}/{s}", .{ provider, model })
    else if (state.provider_setup == .configured and budget >= 8 and win.gwidth(model) > budget) blk: {
        // Keep both the family and the size or variant at the end of a long ID.
        const head = clipSliceToCols(win, model, budget / 2);
        const tail = try chrome.tailTruncate(fa, model, budget - win.gwidth(head));
        break :blk try fa.print("{s}{s}", .{ head, tail });
    } else try truncateUtf8ToWidth(fa, model, budget);
    try drawField(fa, win, row, model_x, model_end, name, .{ .fg = t.fg_primary, .bg = t.bg_canvas });
    const end = model_x + win.gwidth(name);
    if (!show_effort) return end;
    try drawField(fa, win, row, end, end + gap, sep, muted);
    try drawField(fa, win, row, end + gap, limit, effort, muted);
    return end + gap + 4;
}

fn referenceLabel(lang: theme.Language, comptime prefix: []const u8) []const u8 {
    return lang.text(prefix ++ "References", prefix ++ "引用");
}

// Borrow the same editor and hit regions as the conversation composer.
// The workspace has a stable line of its own. Leave at least half the usable
// width for a long path, and give any unused cells to the branch.
fn renderHomeWorkspace(fa: std.mem.Allocator, row: vaxis.Window, t: ThemeTokens, state: *const TuiAppState) !void {
    const path = if (state.workspaceAbs().len > 0) state.workspaceAbs() else state.workspaceName();
    const branch = state.workspace_branch_buf[0..state.workspace_branch_len];
    const muted: vaxis.Style = .{ .fg = t.fg_muted, .bg = t.bg_canvas };
    const secondary: vaxis.Style = .{ .fg = t.fg_secondary, .bg = t.bg_canvas };
    var path_width: usize = row.width;
    if (branch.len != 0) {
        const label = "git ";
        const available = row.width -| (label.len + 2);
        const budget = available - @min(row.gwidth(path), (available + 1) / 2);
        const shown = try chrome.tailTruncate(fa, branch, budget);
        const start = row.width -| row.gwidth(shown);
        try drawField(fa, row, 0, start -| label.len, start, label, muted);
        try drawField(fa, row, 0, start, row.width, shown, secondary);
        path_width = start -| (label.len + 2);
    }
    try drawField(fa, row, 0, 0, path_width, try chrome.tailTruncate(fa, path, path_width), secondary);
}

fn renderHomeDetails(fa: std.mem.Allocator, win: vaxis.Window, card: vaxis.Window, t: ThemeTokens, state: *TuiAppState, x: u16, y: u16) !void {
    const lang = state.language();
    const completing = state.popup_rect.active;
    if (!completing and y >= 6 and win.width >= 28) {
        chrome.renderHomeLogo(win, t, y -| 7);
    } else if (!completing and y >= 2) {
        try drawField(fa, win, y - 2, (win.width - 4) / 2, win.width, "ZBIT", .{ .fg = t.fg_primary, .bg = t.bg_canvas, .bold = true });
    }
    const w = card.width;
    const info_y = card.height - 1;
    _ = try renderModelInfo(fa, card, t, state, info_y, Layout.composerPromptCols(state.focus_layout), w -| 1);
    const workspace_y = win.height - 1;
    const foot_y = @min(y + card.height + 1, workspace_y - 2);
    try renderHomeWorkspace(fa, win.child(.{ .x_off = @intCast(x), .y_off = @intCast(workspace_y), .width = w, .height = 1 }), t, state);
    const foot = win.child(.{ .x_off = @intCast(x), .y_off = @intCast(foot_y), .width = w, .height = 2 });
    const meta: vaxis.Style = .{ .fg = t.fg_secondary, .bg = t.bg_canvas };
    const key: vaxis.Style = .{ .fg = t.fg_primary, .bg = t.bg_canvas };
    const wide = w >= 46;
    // Below 46 columns the labels shrink instead of vanishing: a bare `/   Ctrl+P` explains nothing.
    const labeled = w >= 30;
    const settings = if (wide) lang.text(" Settings", " 设置") else if (labeled) lang.text(" Menu", " 设置") else "";
    const start = w - 6 - foot.gwidth(settings);
    try drawField(fa, foot, 0, start, w, "Ctrl+P", key);
    try drawField(fa, foot, 0, start + 6, w, settings, meta);
    state.settings_rect = .{ .active = true, .x0 = x + start, .x1 = x + w, .y0 = foot_y, .y1 = foot_y + 1 };
    const empty = state.composer.items.len == 0;
    const stashed = state.stash.text.items.len > 0;
    const action = if (stashed) "Ctrl+S" else if (empty) "/" else "Enter";
    const recall = lang.text(" Recall", " 取回");
    const label = if (stashed) (if (empty) recall else lang.text(" Swap", " 交换")) else if (empty) (if (wide) lang.text(" Commands", " 命令") else lang.text(" Cmds", " 命令")) else if (comp.resolveSlashCommand(state.composer.items) != null) lang.text(" Run", " 执行") else lang.text(" Send", " 发送");
    const size = foot.gwidth(action) + (if (labeled) foot.gwidth(label) else 0);
    const left = if (start >= size + 8) start - size - 2 else start;
    const ref_label = referenceLabel(lang, "@ ");
    const ref = if (left >= foot.gwidth(ref_label) + 2) ref_label else "@";
    const ref_start = left -| (foot.gwidth(ref) + 2);
    if (!completing and empty and ref_start > 0) {
        try drawField(fa, foot, 0, ref_start, left, ref, meta);
        state.reference_rect = .{ .active = true, .x0 = x + ref_start, .x1 = x + ref_start + foot.gwidth(ref), .y0 = foot_y, .y1 = foot_y + 1 };
    }
    if (!completing and left < start) {
        try drawField(fa, foot, 0, left, start, action, key);
        if (labeled) try drawField(fa, foot, 0, left + action.len, start, label, meta);
        if (!stashed and empty) state.commands_rect = .{ .active = true, .x0 = x + left, .x1 = x + left + size, .y0 = foot_y, .y1 = foot_y + 1 };
    }
    const notice = try focusNotice(fa, state);
    if (notice.len > 0) {
        try drawField(fa, foot, 1, 0, w, notice, .{ .fg = t.accent, .bg = t.bg_canvas });
    } else if (completing) {
        for (focusHints(state, .{})) |hint| {
            if (foot.gwidth(hint) > w) continue;
            try drawField(fa, foot, 1, 0, w, hint, meta);
            break;
        }
    } else if (empty and !stashed) {
        for (state.sessions.items) |session| {
            if (session.is_current or session.turns == 0) continue;
            const title = if (session.title.len > 0) session.title else lang.text("Untitled", "未命名会话");
            try drawField(fa, foot, 1, 0, w, try fa.print("/resume  {s}", .{title}), meta);
            break;
        }
    }
}

/// The window and state are borrowed_in_cb. All line slices live in the frame arena.
fn renderComposerCard(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    palette: ThemeTokens,
    state: *TuiAppState,
    margin_x: u16,
    comp_w: u16,
    top_hdr_rows: u16,
    comp_bot_gap: u16,
    comp_top_gap: u16,
    comp_pad_y: u16,
    home: bool,
) !u16 {
    const tokens = palette;
    var comp_lines: std.ArrayList([]const u8) = .empty;
    {
        var line_it = std.mem.splitScalar(u8, state.composer.items, '\n');
        while (line_it.next()) |seg| {
            try comp_lines.append(fa, seg);
        }
    }
    if (comp_lines.items.len == 0) try comp_lines.append(fa, "");

    const clamped_cur = @min(state.cursor, state.composer.items.len);
    var cur_line_idx: usize = 0;
    var cur_line_start: usize = 0;
    for (state.composer.items[0..clamped_cur], 0..) |ch, idx| {
        if (ch == '\n') {
            cur_line_idx += 1;
            cur_line_start = idx + 1;
        }
    }
    const cur_prefix_slice = state.composer.items[cur_line_start..clamped_cur];

    const border_y: u16 = if (win.height >= Layout.composer_border_min_height) 1 else 0;
    const inner_top: u16 = if (home) 1 else border_y + comp_pad_y;

    const fixed_chrome_rows: u16 = top_hdr_rows + Layout.bottom_bar_rows + comp_bot_gap + comp_top_gap + (inner_top * 2);
    const max_avail_comp_h: u16 = @max(@as(u16, 1), win.height -| (fixed_chrome_rows + 1));
    const desired_comp_rows: u16 = @intCast(@min(@as(usize, Layout.composer_max_rows), comp_lines.items.len));
    const comp_text_rows: u16 = @min(desired_comp_rows, if (home) win.height -| 9 else max_avail_comp_h);
    const comp_total_rows: u16 = comp_text_rows + (inner_top * 2) + @as(u16, @intFromBool(home));
    // Keep the first line still while additional draft rows grow downwards.
    const comp_y: i17 = if (home) @intCast(@min(win.height / 2, win.height - comp_total_rows - 3)) else @intCast(win.height - (Layout.bottom_bar_rows + comp_bot_gap + comp_total_rows));
    const comp_win = win.child(.{ .x_off = @intCast(margin_x), .y_off = comp_y, .width = comp_w, .height = comp_total_rows });
    comp_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.primaryStyle() });

    if (home) {
        try renderEditorPopup(fa, win, palette, state, 0, @intCast(comp_y), margin_x, comp_w);
        try renderHomeDetails(fa, win, comp_win, palette, state, margin_x, @intCast(comp_y));
    }

    if (border_y > 0 and comp_total_rows >= 2) {
        // Keep full-width rules static; running breathing accent stays scoped to the prompt glyph (P2-12)
        const rule_style: vaxis.Style = .{ .fg = tokens.border, .bg = tokens.bg_canvas };
        var rx: u16 = 0;
        while (rx < comp_w) : (rx += 1) {
            comp_win.writeCell(rx, 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = rule_style });
            comp_win.writeCell(rx, comp_total_rows - 1 - @as(u16, @intFromBool(home)), .{ .char = .{ .grapheme = "─", .width = 1 }, .style = rule_style });
        }
    }

    const prompt_fg: vaxis.Color = if (state.focus_layout and state.is_running) tokens.fg_secondary else if (state.is_running) blk: {
        if (state.shimmer_enabled and tokens.mode != .no_color) {
            break :blk tokens.pulse(.composer, state.shimmer_phase);
        }
        break :blk tokens.accent;
    } else if (tokens.mode == .no_color)
        tokens.fg_primary
    else
        tokens.accent;

    // Keep the viewport still when the caret moves within the visible draft.
    const comp_scroll = std.math.clamp(state.composer_view_top, cur_line_idx + 1 -| comp_text_rows, @min(cur_line_idx, comp_lines.items.len -| comp_text_rows));
    state.composer_view_top = comp_scroll;
    if (state.composer_view_line != cur_line_idx or state.composer.items.len == 0) state.composer_view_left = 0;
    state.composer_view_line = cur_line_idx;

    // Keep the rules and completion menu full width. Only the editable line
    // moves inwards. The centered home composer already has its own inset.
    const inset: u16 = if (state.focus_layout and !home) Layout.workbench_margin else 0;
    const prompt_cols: usize = inset + Layout.composerPromptCols(state.focus_layout);
    const text_avail_cols: usize = @max(@as(usize, 4), @as(usize, comp_w) -| (prompt_cols + 2));
    var comp_r: u16 = 0;
    var cursor_vis_row: u16 = 0;
    var cursor_vis_col: u16 = @intCast(@min(@as(usize, comp_w -| 1), prompt_cols));

    const first_y: u16 = @intCast(comp_y + inner_top);
    state.composer_rect = .{ .active = true, .x0 = margin_x + inset, .x1 = margin_x + comp_w - inset, .y0 = first_y, .y1 = first_y + comp_text_rows };
    var line_offset: usize = 0;
    for (comp_lines.items[0..comp_scroll]) |line| line_offset += line.len + 1;
    while (comp_r < comp_text_rows and comp_scroll + comp_r < comp_lines.items.len) : (comp_r += 1) {
        const lidx = comp_scroll + comp_r;
        const draw_row: u16 = inner_top + comp_r;
        const raw_line = comp_lines.items[lidx];
        state.composer_lines[comp_r] = .{ .start = line_offset, .end = line_offset + raw_line.len };
        line_offset += raw_line.len + 1;
        if (comp_w >= prompt_cols) {
            const glyph = if (lidx != 0) "·" else if (state.focus_layout) Glyph.cursor else if (state.is_running) md_mod.brailleSpinner(state.shimmer_phase) else ">";
            _ = comp_win.printSegment(.{
                .text = glyph,
                .style = .{ .fg = if (lidx == 0) prompt_fg else tokens.fg_muted, .bg = tokens.bg_canvas, .bold = true },
            }, .{ .row_offset = draw_row, .col_offset = @intCast(prompt_cols - 2) });
        }

        if (state.composer.items.len == 0 and lidx == 0) {
            const raw_placeholder = if (home and comp_w >= 62)
                state.language().text("Ask anything… “How is this project structured?”", "问点什么… 例如「这个项目的技术栈是什么？」")
            else if (state.focus_layout)
                (if (state.is_running) state.language().text("Steer this turn or queue another message…", "补充要求，或把消息排到下一轮…") else state.language().text("Message zbit…", "给 zbit 发消息…"))
            else
                chrome.composerPlaceholder(text_avail_cols);
            if (comp_w > prompt_cols) {
                const ph_win = comp_win.child(.{ .x_off = @intCast(prompt_cols), .y_off = @intCast(draw_row), .width = comp_w -| @as(u16, @intCast(prompt_cols)), .height = 1 });
                const shown_ph = clipSliceToCols(ph_win, raw_placeholder, @intCast(@min(text_avail_cols, @as(usize, ph_win.width))));
                const ph_muted: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_canvas };
                if (state.focus_layout and !state.is_running and state.md.turn_starts.items.len > 0 and comp_w >= inset + ph_win.gwidth(shown_ph) + 10) {
                    const commands = state.language().text("/ Commands", "/ 命令");
                    const references = referenceLabel(state.language(), "@ ");
                    const compact = comp_w < inset + ph_win.gwidth(shown_ph) + ph_win.gwidth(commands) + ph_win.gwidth(references) + 8;
                    const slash_hint = if (compact) "/" else commands;
                    const ref = if (compact) "@" else references;
                    const ref_end = comp_w -| (ph_win.gwidth(slash_hint) + 4);
                    if (ref_end > inset + ph_win.gwidth(ref) + ph_win.gwidth(shown_ph) + 3) {
                        const ref_x = ref_end - ph_win.gwidth(ref);
                        try drawField(fa, comp_win, @intCast(draw_row), ref_x, ref_end, ref, ph_muted);
                        state.reference_rect = .{ .active = true, .x0 = margin_x + ref_x, .x1 = margin_x + ref_end, .y0 = first_y, .y1 = first_y + 1 };
                    }
                    const hint_end = margin_x + comp_w - 2;
                    state.commands_rect = .{ .active = true, .x0 = hint_end - ph_win.gwidth(slash_hint), .x1 = hint_end, .y0 = first_y, .y1 = first_y + 1 };
                    _ = ph_win.printSegment(.{ .text = slash_hint, .style = ph_muted }, .{ .col_offset = ph_win.width - ph_win.gwidth(slash_hint) - 2 });
                }
                if (tokens.mode == .no_color) {
                    _ = ph_win.printSegment(.{ .text = shown_ph, .style = ph_muted }, .{ .wrap = .none });
                } else {
                    const hi_st: vaxis.Style = .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true };
                    var pcol: u16 = 0;
                    var pos: usize = 0;
                    for (shown_ph, 0..) |ch, idx| {
                        if (ch == '/' or ch == '@') {
                            if (idx > pos) {
                                const seg = shown_ph[pos..idx];
                                _ = ph_win.printSegment(.{ .text = seg, .style = ph_muted }, .{ .col_offset = pcol, .wrap = .none });
                                pcol +|= ph_win.gwidth(seg);
                            }
                            _ = ph_win.printSegment(.{ .text = shown_ph[idx .. idx + 1], .style = hi_st }, .{ .col_offset = pcol, .wrap = .none });
                            pcol +|= 1;
                            pos = idx + 1;
                        }
                    }
                    if (pos < shown_ph.len) {
                        _ = ph_win.printSegment(.{ .text = shown_ph[pos..], .style = ph_muted }, .{ .col_offset = pcol, .wrap = .none });
                    }
                }
            }
            cursor_vis_row = 0;
            cursor_vis_col = @intCast(@min(@as(usize, comp_w -| 1), prompt_cols));
        } else {
            var drop: usize = 0;
            var shown_prefix_w: usize = 0;
            if (lidx == cur_line_idx) {
                const total_prefix_w: usize = comp_win.gwidth(cur_prefix_slice);
                const min_left = total_prefix_w + 1 -| text_avail_cols;
                const max_left = if (state.composer_view_left > min_left)
                    @min(total_prefix_w, @as(usize, comp_win.gwidth(raw_line)) + 1 -| text_avail_cols)
                else
                    min_left;
                const left = std.math.clamp(state.composer_view_left, min_left, @max(min_left, max_left));
                var dropped_cols: usize = 0;
                if (left > 0) {
                    var giter = vaxis.unicode.graphemeIterator(cur_prefix_slice);
                    while (giter.next()) |g| {
                        dropped_cols += comp_win.gwidth(g.bytes(cur_prefix_slice));
                        drop = g.start + g.len;
                        if (dropped_cols >= left) break;
                    }
                }
                state.composer_view_left = dropped_cols;
                shown_prefix_w = total_prefix_w -| dropped_cols;
            }
            state.composer_lines[comp_r].start += drop;
            if (comp_w > prompt_cols) {
                try renderComposerStyledLine(
                    fa,
                    comp_win,
                    tokens,
                    lidx,
                    raw_line,
                    drop,
                    draw_row,
                    @intCast(prompt_cols),
                );
            }
            if (lidx == cur_line_idx) {
                cursor_vis_row = comp_r;
                cursor_vis_col = @intCast(@min(@as(usize, comp_w -| 1), prompt_cols + shown_prefix_w));
            }
        }
    }

    // Let the terminal draw the caret and handle blink timing.
    if (!state.queue.focused and state.pending_approval == null and state.pending_question == null and !state.rewind_panel_open and !state.agents_modal_open) {
        comp_win.showCursor(cursor_vis_col, inner_top + cursor_vis_row);
        comp_win.setCursorShape(state.composerCursorShape());
    } else {
        win.hideCursor();
    }

    return comp_total_rows;
}

// Both editors supply the first row that the popup may not cover.
// The popup and its mouse targets always share the same bounds.
fn renderEditorPopup(fa: std.mem.Allocator, win: vaxis.Window, palette: ThemeTokens, state: *TuiAppState, top_hdr_rows: u16, bottom: u16, comp_x: u16, comp_w: u16) !void {
    const tokens = palette.forOverlay();
    const room: usize = bottom -| top_hdr_rows -| 2;
    if (win.height < Layout.slash_popup_min_screen_height or room == 0 or comp_w < 8) return;
    if (isSlashArgPopupOpen(state)) {
        const arg_ctx = findActiveSlashArgContext(state.composer.items).?;
        const opts = try collectSlashArgOptions(fa, state, arg_ctx);
        if (opts.len > 0) {
            const is_theme_arg = (arg_ctx.cmd_id == .theme);
            const split_theme = is_theme_arg and state.focus_layout and comp_w >= 50 and room >= 6;
            const show_code_preview = is_theme_arg and !state.focus_layout and win.height >= 16 and room >= 4 and comp_w >= 36;
            const preview_h: usize = if (show_code_preview) 3 else 0;
            const max_rows_cap: usize = if (is_theme_arg) state.panel.field(.theme).options.len else Layout.slash_popup_max_rows;
            const max_vis: usize = @min(max_rows_cap, @as(usize, room -| preview_h));
            const vis_rows: usize = @min(opts.len, @max(@as(usize, 1), max_vis));
            state.slash_arg_vp.total_items = opts.len;
            state.slash_arg_vp.ensureVisible(vis_rows);
            // Filter the rows, not the panel. Use the unfiltered capacity of
            // each source, capped by how much room the terminal has.
            const capacity = switch (arg_ctx.cmd_id) {
                .theme => state.panel.field(.theme).options.len,
                .permissions => state.panel.field(.permission_mode).options.len,
                .thinking => state.panel.field(.effort).options.len,
                .model => if (state.models.items.len > 0) state.models.items.len else state.panel.field(.model).options.len,
                .provider => state.providers.items.len,
                .resume_cmd => state.sessions.items.len,
                else => opts.len,
            };
            const list_h = if (state.focus_layout) @max(vis_rows, @min(capacity, max_vis)) else vis_rows;
            const preview_rows = if (split_theme) @min(@as(usize, 10), @as(usize, room)) else 0;
            const pop_h: u16 = @intCast(@max(list_h, preview_rows) + preview_h + 2);
            const pop_y: i17 = bottom - pop_h;
            const arg_title: []const u8 = switch (arg_ctx.cmd_id) {
                .resume_cmd => if (state.sessions_has_more) (state.language().text("Sessions (more ↓)", "会话（更多 ↓）")) else (state.language().text("Sessions", "会话")),
                .theme => (state.language().text("Themes — live preview", "主题 · 实时预览")),
                .thinking => (state.language().text("Thinking — live preview", "思考强度 · 实时预览")),
                .permissions => (state.language().text("Permissions — live preview", "权限 · 实时预览")),
                else => (state.language().text("Options", "选项")),
            };
            const pop_win = try createRoundedPopupWindow(win, comp_x, comp_w, pop_y, pop_h, top_hdr_rows, state.focus_layout, arg_title, state.slash_arg_vp.selected, opts.len, tokens, fa);
            state.popup_rect = .{
                .x0 = comp_x,
                .y0 = @intCast(@max(@as(i17, 0), pop_y)),
                .x1 = comp_x +| comp_w,
                .y1 = @intCast(@max(@as(i17, 0), pop_y) + @as(i17, pop_h)),
                .active = true,
            };
            if (state.focus_layout) {
                state.completion_first_row = state.popup_rect.y0 + 1;
                state.completion_visible_rows = vis_rows;
                if (split_theme) state.completion_end_col = comp_x + themeColumnWidth(pop_win.width) + 2;
            }
            const inner_w: usize = if (split_theme) themeColumnWidth(pop_win.width) else @max(@as(usize, 8), pop_win.width);
            var r: usize = 0;
            while (r < vis_rows and state.slash_arg_vp.scroll_offset + r < opts.len) : (r += 1) {
                const idx = state.slash_arg_vp.scroll_offset + r;
                const opt = opts[idx];
                const is_sel = (idx == state.slash_arg_vp.selected);
                const row_bg: vaxis.Color = if (is_sel) tokens.selection_bg else tokens.bg_card;
                const row_st: vaxis.Style = if (is_sel)
                    tokens.selectionStyle()
                else
                    .{ .fg = tokens.fg_primary, .bg = row_bg };
                const rwin = pop_win.child(.{ .x_off = 0, .y_off = @intCast(r), .width = @min(pop_win.width, @as(u16, @intCast(inner_w))), .height = 1 });
                rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

                const match_st = tokens.matchStyle(is_sel, row_bg);
                const ptr_st = selectorPointerStyle(tokens, row_st, row_bg, is_sel);
                const act_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.ok, .bg = row_bg, .bold = true };

                if (opt.right_meta.len > 0) {
                    const meta_w = utf8DisplayWidth(opt.right_meta);
                    const reserve_r = if (state.focus_layout) @min(32, @as(usize, inner_w) / 2) else meta_w + 1;
                    const left_budget: u16 = @intCast(if (inner_w > reserve_r + 2) inner_w - (reserve_r + 2) else @max(@as(usize, 4), inner_w / 2));
                    var col: u16 = 0;
                    if (!state.focus_layout) {
                        printSegAdv(rwin, if (is_sel) " ▸" else "  ", ptr_st, 0, &col, left_budget);
                        printSegAdv(rwin, if (opt.is_active) "*" else " ", act_st, 0, &col, left_budget);
                    }
                    printSegAdv(rwin, " ", row_st, 0, &col, left_budget);
                    const lbl_shown = try truncateUtf8ToWidth(fa, opt.label, left_budget -| col);
                    printMatchedText(rwin, lbl_shown, arg_ctx.query, row_st, match_st, 0, &col, left_budget);
                    if (inner_w > reserve_r + 1) {
                        const meta_col: u16 = @intCast(inner_w - reserve_r);
                        const meta_st: vaxis.Style = if (is_sel) row_st else .{ .fg = tokens.fg_muted, .bg = row_bg };
                        try drawField(fa, rwin, 0, meta_col, inner_w -| 1, opt.right_meta, meta_st);
                    }
                } else {
                    const max_col: u16 = @intCast(inner_w);
                    var col: u16 = 0;
                    if (!state.focus_layout) {
                        printSegAdv(rwin, if (is_sel) " ▸" else "  ", ptr_st, 0, &col, max_col);
                        printSegAdv(rwin, if (opt.is_active) "*" else " ", act_st, 0, &col, max_col);
                    }
                    printSegAdv(rwin, " ", row_st, 0, &col, max_col);
                    const detail_x: u16 = if (max_col >= 54) 23 else 17;
                    const split_detail = state.focus_layout and !is_theme_arg and opt.detail.len > 0 and max_col >= 36;
                    const lbl_shown = try truncateUtf8ToWidth(fa, opt.label, if (split_detail) detail_x -| col -| 2 else max_col -| col);
                    printMatchedText(rwin, lbl_shown, arg_ctx.query, row_st, match_st, 0, &col, max_col);
                    if (state.focus_layout and is_theme_arg) {
                        if (max_col >= 32 and opt.is_active) {
                            _ = rwin.printSegment(.{ .text = (state.language().text("Current", "当前")), .style = act_st }, .{ .col_offset = max_col - 8 });
                        }
                        if (max_col >= 48) {
                            col = 23;
                            const desc = opt.detail;
                            const st: vaxis.Style = if (is_sel) row_st else .{ .fg = tokens.fg_secondary, .bg = row_bg };
                            printSegAdv(rwin, try truncateUtf8ToWidth(fa, desc, max_col - 32), st, 0, &col, max_col);
                        }
                    } else if (split_detail) {
                        try drawField(fa, rwin, 0, detail_x, max_col, opt.detail, if (is_sel or tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_muted, .bg = row_bg });
                    } else if (opt.detail.len > 0 and col + 4 < max_col) {
                        const det_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_secondary else tokens.fg_muted, .bg = row_bg };
                        printSegAdv(rwin, " — ", det_st, 0, &col, max_col);
                        const det_shown = try truncateUtf8ToWidth(fa, opt.detail, max_col -| col);
                        printSegAdv(rwin, det_shown, det_st, 0, &col, max_col);
                    }
                }
            }
            if (split_theme) try renderThemePane(fa, pop_win, tokens, state.codeLineNumbers(), @intCast(inner_w), 0, pop_win.height);
            if (show_code_preview) {
                try renderThemeCodePreviewBlock(fa, pop_win, tokens, @intCast(list_h), pop_win.width, state.focus_layout);
            }
        } else if (state.focus_layout or arg_ctx.cmd_id == .resume_cmd) {
            const resume_search = arg_ctx.cmd_id == .resume_cmd;
            const pop_h: u16 = 3;
            const pop_y: i17 = bottom - pop_h;
            const pop_win = try createRoundedPopupWindow(win, comp_x, comp_w, pop_y, pop_h, top_hdr_rows, state.focus_layout, if (resume_search) state.language().text("Sessions", "会话") else state.language().text("Options", "选项"), 0, 0, tokens, fa);
            state.popup_rect = .{
                .x0 = comp_x,
                .y0 = @intCast(@max(@as(i17, 0), pop_y)),
                .x1 = comp_x +| comp_w,
                .y1 = @intCast(@max(@as(i17, 0), pop_y) + @as(i17, pop_h)),
                .active = true,
            };
            _ = pop_win.printSegment(.{
                .text = if (resume_search and state.sessions.items.len == 0) state.language().text("  No saved sessions", "  暂无已保存会话") else state.language().text("  No matches", "  没有匹配项"),
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
            }, .{ .row_offset = 0 });
        }
    } else if (state.focus_layout and (isSlashPopupOpen(state) or isAtPopupOpen(state))) {
        try renderCompletion(fa, win, tokens, state, top_hdr_rows, bottom, comp_x, comp_w);
    }
}

fn renderCompletion(fa: std.mem.Allocator, win: vaxis.Window, tokens: ThemeTokens, state: *TuiAppState, header: u16, bottom: u16, x: u16, w: u16) !void {
    const lang = state.language();
    const refs = !isSlashPopupOpen(state);
    const menu = if (refs) state_mod.CommandMenu{} else state_mod.CommandMenu.collect(state);
    var matches: [Layout.at_popup_candidates_cap]usize = undefined;
    const total = if (refs) filterAtCandidates(state.at_candidates.items, findActiveAtQuery(state.composer.items, state.cursor).?.query, &matches) else menu.len;
    // Keep the lower edge against the draft. Do not obscure the transcript
    // with eight empty rows when there is only one match.
    const rows: u16 = @intCast(@min(Layout.completion_rows, bottom -| header -| 2, @max(1, total)));
    const vp = if (refs) &state.at_popup_vp else &state.slash_popup_vp;
    if (refs) {
        vp.total_items = total;
        vp.ensureVisible(rows);
    } else menu.syncViewport(state, rows);
    const y = bottom - rows - 2;
    const title = if (refs) referenceLabel(lang, "") else lang.text("Commands", "命令");
    const dock = try createRoundedPopupWindow(win, x, w, y, rows + 2, header, true, title, vp.selected, total, tokens, fa);
    state.popup_rect = .{ .active = true, .x0 = x, .x1 = x + w, .y0 = y, .y1 = bottom };
    state.completion_first_row = y + 1;
    state.completion_visible_rows = @min(rows, total);
    const quiet: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card };
    if (total == 0) {
        const message = if (refs and state.workspace_files_state == .loading)
            lang.text("Loading files…", "正在读取文件…")
        else if (refs and state.workspace_files_state == .failed)
            lang.text("Could not load files. Edit to retry.", "无法读取文件，修改关键词后重试。")
        else
            lang.text("No matches. Try another keyword.", "没有匹配项，请换个关键词。");
        try drawField(fa, dock, 0, 2, dock.width, message, quiet);
        return;
    }
    const inner = dock.width;
    const desc_x: u16 = if (refs) @min(48, inner / 2 + 4) else if (inner >= 52) 21 else 16;
    const end_x = if (inner >= 45) inner - 13 else inner;
    const Label = struct { name: []const u8, label: []const u8, shortcut: []const u8 };
    for (0..state.completion_visible_rows) |r| {
        const index = vp.scroll_offset + r;
        const item: Label = if (refs) blk: {
            const cand = state.at_candidates.items[matches[index]];
            break :blk .{
                .name = cand.name,
                .label = if (cand.kind == .file or std.mem.eql(u8, cand.description, cand.name)) "" else cand.description,
                .shortcut = if (cand.kind == .skill) lang.text("Skill", "技能") else if (comp.imageExtension(cand.name)) lang.text("Image", "图片") else lang.text("File", "文件"),
            };
        } else .{ .name = menu.items[index].name, .label = menu.items[index].label, .shortcut = menu.items[index].shortcut };
        const selected = index == vp.selected;
        const row = dock.child(.{ .y_off = @intCast(r), .width = inner, .height = 1 });
        const bg = if (selected) tokens.selection_bg else tokens.bg_card;
        const st: vaxis.Style = if (selected) tokens.selectionStyle() else tokens.cardStyle();
        row.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = st });
        const name = try fa.print("{s}{s}", .{ if (refs) "@" else "/", item.name });
        const detail = item.label.len > 0 and end_x >= desc_x + 6 and row.gwidth(name) + 4 <= desc_x;
        try drawField(fa, row, 0, 1, if (detail) desc_x - 1 else end_x, name, st);
        if (detail) try drawField(fa, row, 0, desc_x, end_x, item.label, if (selected) st else quiet);
        if (end_x < inner) try drawField(fa, row, 0, inner - 1 - row.gwidth(item.shortcut), inner, item.shortcut, if (tokens.mode == .no_color) st else .{ .fg = tokens.fg_secondary, .bg = bg });
    }
}

fn selectorPointerStyle(tokens: ThemeTokens, row: vaxis.Style, bg: vaxis.Color, selected: bool) vaxis.Style {
    if (tokens.mode == .no_color) return row;
    return .{ .fg = if (selected) tokens.accent else tokens.fg_muted, .bg = bg, .bold = selected };
}

// Only the controls painted in this frame may claim a keyboard shortcut.
const Inspection = struct {
    visible: bool = false,
    folded: ?bool = null,
    has_output_toggle: bool = false,
};

/// Footer hint tiers, richest first. The footer picks the first tier that fits, so every tier
/// of a popup keeps at least `Esc <verb>`; bare key names are never shown.
fn focusHints(state: *const TuiAppState, inspection: Inspection) [4][]const u8 {
    const lang = state.language();
    if (!state.isModalOpen() and !(state.queue.focused and state.queue.items.items.len > 0) and
        state.popup_rect.active and !isSlashArgPopupOpen(state))
    {
        const slash = isSlashPopupOpen(state);
        const total = if (slash) state.slash_popup_vp.total_items else state.at_popup_vp.total_items;
        const esc = lang.text("Esc Close", "Esc 关闭");
        if (total == 0) return .{ esc, "", "", "" };
        if (slash) return if (total == 1) .{
            lang.text("Tab Complete  Enter Open  Esc Close ", "Tab 补全  Enter 打开  Esc 关闭 "),
            lang.text("Enter Open  Esc Close ", "Enter 打开  Esc 关闭 "),
            esc,
            "",
        } else .{
            lang.text("↑↓ Select  Tab Complete  Enter Open  Esc Close ", "↑↓ 选择  Tab 补全  Enter 打开  Esc 关闭 "),
            lang.text("↑↓ Select  Enter Open  Esc Close ", "↑↓ 选择  Enter 打开  Esc 关闭 "),
            lang.text("Enter Open  Esc Close ", "Enter 打开  Esc 关闭 "),
            esc,
        };
        return .{
            lang.text("↑↓ Select  Tab Complete  Enter Insert  Esc Close ", "↑↓ 选择  Tab 补全  Enter 插入  Esc 关闭 "),
            lang.text("↑↓ Select  Enter Insert  Esc Close ", "↑↓ 选择  Enter 插入  Esc 关闭 "),
            lang.text("Enter Insert  Esc Close ", "Enter 插入  Esc 关闭 "),
            esc,
        };
    }
    const h = focusHints3(state, inspection);
    return .{ h[0], h[1], h[2], "" };
}

fn focusHints3(state: *const TuiAppState, inspection: Inspection) [3][]const u8 {
    if (state.isModalOpen()) return .{ "", "", "" };
    if (state.queue.focused and state.queue.items.items.len > 0) {
        if (state.editing_queue) return .{ state.language().text("Enter Save   Esc Cancel ", "Enter 保存   Esc 取消 "), state.language().text("Enter Save ", "Enter 保存 "), "Esc " };
        if (state.queue_action == .cancel) return .{
            state.language().text("↑↓ Select   Enter Remove   Tab Toggle                     Esc Cancel ", "↑↓ 选择   Enter 确认移除   Tab 切换                     Esc 取消 "),
            state.language().text("Tab Toggle   Enter Remove ", "Tab 切换   Enter 移除 "),
            state.language().text("Enter Remove ", "Enter 移除 "),
        };
        if (state.queue_action == .steer) return .{ state.language().text("↑↓ Select   Enter Steer       Tab Toggle                     Esc Back ", "↑↓ 选择   Enter 插话       Tab 切换                     Esc 返回 "), state.language().text("Tab Toggle   Enter Steer  ", "Tab 切换   Enter 插话  "), state.language().text("Enter Steer  ", "Enter 插话  ") };
        if (state.removed_queue != null) return .{ state.language().text("↑↓ Select   Enter Edit   Ctrl+Z Undo   Esc Back ", "↑↓ 选择   Enter 编辑   Ctrl+Z 撤销移除   Esc 返回 "), state.language().text("Ctrl+Z Undo ", "Ctrl+Z 撤销移除 "), "Ctrl+Z " };
        if (!state.is_running) return .{ if (state.queue_waiting) state.language().text("Enter Edit   Del Remove   Esc Resume ", "Enter 编辑   Del 移除   Esc 继续发送 ") else state.language().text("Enter Edit   Del Remove   Esc Back ", "Enter 编辑   Del 移除   Esc 返回 "), state.language().text("Enter Edit   Esc Back ", "Enter 编辑   Esc 返回 "), "Esc " };
        return .{ state.language().text("↑↓ Select   Enter Edit       Alt+Enter Steer   Del Remove    Esc Back ", "↑↓ 选择   Enter 编辑       Alt+Enter 插话   Del 移除    Esc 返回 "), state.language().text("Tab Toggle   Enter Edit   ", "Tab 切换   Enter 编辑   "), state.language().text("Enter Edit   ", "Enter 编辑   ") };
    }
    if (state.popup_rect.active) {
        if (isSlashArgPopupOpen(state)) {
            const cmd = findActiveSlashArgContext(state.composer.items).?.cmd_id;
            if (cmd == .theme or cmd == .permissions or cmd == .thinking)
                return .{ state.language().text("↑↓ Preview   Enter Apply   Esc Cancel ", "↑↓ 预览   Enter 应用   Esc 取消 "), state.language().text("Enter Apply   Esc Cancel ", "Enter 应用   Esc 取消 "), state.language().text("Enter Apply ", "Enter 应用 ") };
            return .{ state.language().text("↑↓ Select   Enter Choose   Esc Close ", "↑↓ 选择   Enter 确认   Esc 关闭 "), state.language().text("Enter Choose ", "Enter 确认 "), state.language().text("Esc Close ", "Esc 关闭 ") };
        }
        // Slash and `@` popups use the 4-tier table in `focusHints`.
        return .{ "", "", "" };
    }
    if (inspection.folded) |folded| {
        const lang = state.language();
        return if (folded) .{
            lang.text("Alt+↑↓ Move   Enter Expand   Esc Back ", "Alt+↑↓ 移动   Enter 展开   Esc 返回 "),
            lang.text("Enter Expand   Esc Back ", "Enter 展开   Esc 返回 "),
            lang.text("Enter Expand ", "Enter 展开 "),
        } else .{
            lang.text("Alt+↑↓ Move   Enter Collapse   Esc Back ", "Alt+↑↓ 移动   Enter 收起   Esc 返回 "),
            lang.text("Enter Collapse   Esc Back ", "Enter 收起   Esc 返回 "),
            lang.text("Enter Collapse ", "Enter 收起 "),
        };
    }
    if (inspection.visible) return @splat(state.language().text("Esc Back ", "Esc 返回 "));
    if (state.retry_prompt != null and !state.is_running and state.composer.items.len == 0)
        return .{ state.language().text("Ctrl+R Retry   Enter Send ", "Ctrl+R 取回失败请求   Enter 发送 "), state.language().text("Ctrl+R Retry ", "Ctrl+R 重试 "), "Ctrl+R " };
    if (state.removed_queue != null and state.composer.items.len == 0)
        return .{ if (state.is_running) state.language().text("Ctrl+Z Undo   Esc Stop ", "Ctrl+Z 撤销移除   Esc 停止 ") else state.language().text("Ctrl+Z Recall ", "Ctrl+Z 取回消息 "), state.language().text("Ctrl+Z Recall ", "Ctrl+Z 取回 "), "Ctrl+Z " };
    if (state.is_running and state.composer.items.len == 0) return .{ state.language().text("Esc Stop ", "Esc 停止 "), state.language().text("Esc Stop ", "Esc 停止 "), "" };
    if (state.is_running) return .{
        if (state.queue.default_mode == .steer) state.language().text("Enter Steer   Alt+Enter Queue   Esc Stop ", "Enter 插话   Alt+Enter 排队   Esc 停止 ") else state.language().text("Enter Queue   Alt+Enter Steer   Esc Stop ", "Enter 排队   Alt+Enter 插话   Esc 停止 "),
        state.language().text("Esc Stop ", "Esc 停止 "),
        "",
    };
    if (state.unknown_slash_confirm_hash != 0) return .{ state.language().text("Enter Send as text ", "Enter 作为消息发送 "), state.language().text("Enter Send ", "Enter 发送 "), "" };
    if (comp.resolveSlashCommand(state.composer.items) != null) return .{ state.language().text("Enter Run ", "Enter 执行 "), "", "" };
    if (state.composer.items.len > 0) return .{ if (state.stash.text.items.len > 0) state.language().text("Enter Send   Ctrl+S Swap ", "Enter 发送   Ctrl+S 交换 ") else state.language().text("Enter Send   Ctrl+S Stash ", "Enter 发送   Ctrl+S 暂存 "), state.language().text("Enter Send ", "Enter 发送 "), "" };
    if (state.stash.text.items.len > 0) return .{ state.language().text("Ctrl+S Recall ", "Ctrl+S 取回 "), "", "" };
    if (inspection.has_output_toggle) return .{
        state.language().text("Alt+↑↓ Select step or output", "Alt+↑↓ 选择步骤或输出"),
        state.language().text("Alt+↑↓ Select", "Alt+↑↓ 选择"),
        "",
    };
    return .{ "", "", "" };
}

fn localizedNotice(raw: []const u8) []const u8 {
    if (raw.len == 0) return raw;
    const Notice = struct { en: []const u8, zh: []const u8 };
    const known = [_]Notice{
        .{ .en = "question cancelled", .zh = "已取消回答" },
        .{ .en = "answer sent", .zh = "回答已发送" },
        .{ .en = "output truncated", .zh = "输出已截断" },
        .{ .en = "retrying request...", .zh = "正在重试请求…" },
        .{ .en = "all tool calls reconciled", .zh = "已核对全部工具调用" },
        .{ .en = "tool call reconciled", .zh = "工具调用已核对" },
        .{ .en = "steer injected", .zh = "已补充给当前任务" },
        .{ .en = "follow-up injected", .zh = "已发送跟进消息" },
        .{ .en = "theme locked", .zh = "主题已锁定" },
        .{ .en = "view locked", .zh = "视图已锁定" },
        .{ .en = "no models loaded · press r to refresh", .zh = "暂无模型，按 r 刷新" },
        .{ .en = "no providers available", .zh = "暂无可用服务商" },
        .{ .en = "model: press Enter to pick", .zh = "按 Enter 选择模型" },
        .{ .en = "provider: press Enter to pick", .zh = "按 Enter 选择服务商" },

        .{ .en = "extensions reloaded", .zh = "扩展已刷新" },
        .{ .en = "extensions up to date", .zh = "扩展已是最新版本" },
        .{ .en = "loading mcp status", .zh = "读取 MCP 状态" },
        .{ .en = "mcp status loaded", .zh = "已读取 MCP 状态" },
        .{ .en = "mcp disabled", .zh = "MCP 未启用" },
        .{ .en = "mcp err", .zh = "读取 MCP 状态失败" },
        .{ .en = "mcp load error", .zh = "加载 MCP 服务失败" },
        .{ .en = "Press Esc again to rewind", .zh = "再按 Esc 回退" },
        .{ .en = "allowed for session", .zh = "本次会话已允许" },
        .{ .en = "allowed once", .zh = "本次已允许" },
        .{ .en = "approval already resolved", .zh = "授权已处理" },
        .{ .en = "approval required", .zh = "等待授权" },
        .{ .en = "approval resolved", .zh = "授权已处理" },
        .{ .en = "approval not resolved by session (retry / interrupt)", .zh = "授权未生效，请重试或中断" },
        .{ .en = "approval send failed (retry / Esc deny / Ctrl+C interrupt)", .zh = "提交失败，Esc 拒绝，Ctrl+C 中断" },
        .{ .en = "branch restore failed to send", .zh = "未能发出恢复请求" },
        .{ .en = "context overflow", .zh = "上下文已满" },
        .{ .en = "config set requested", .zh = "正在保存配置" },
        .{ .en = "copied (OSC 52)", .zh = "已复制" },
        .{ .en = "draft cleared", .zh = "已清空草稿" },
        .{ .en = "draft non-empty · clear before editing queued item", .zh = "请先清空草稿再编辑待发消息" },
        .{ .en = "effort locked: off", .zh = "思考已锁定为关闭" },
        .{ .en = "effort locked: off (no reasoning)", .zh = "此模型不支持思考" },
        .{ .en = "explaining config", .zh = "正在读取配置信息" },
        .{ .en = "interrupted · queued follow-ups returned to composer", .zh = "已中断，待发消息已取回" },
        .{ .en = "model selected", .zh = "已选择模型" },
        .{ .en = "model/select failed (reverted)", .zh = "切换模型失败，已还原" },
        .{ .en = "new session", .zh = "已新建会话" },
        .{ .en = "no unresolved tool calls", .zh = "没有待处理的工具调用" },
        .{ .en = "provider saved (offline)", .zh = "已保存服务商，当前离线" },
        .{ .en = "provider selected", .zh = "已选择服务商" },
        .{ .en = "provider/select failed (reverted)", .zh = "切换服务商失败，已还原" },
        .{ .en = "provider/set failed (reverted)", .zh = "保存服务商失败，已还原" },
        .{ .en = "question not resolved by session (retry / interrupt)", .zh = "尚未收到回答，请重试或中断" },
        .{ .en = "question send failed (retry / Ctrl+C interrupt)", .zh = "回答提交失败，可重试或中断" },
        .{ .en = "reconciling tool call...", .zh = "正在核对工具结果…" },
        .{ .en = "refreshing models", .zh = "正在刷新模型…" },
        .{ .en = "rewind failed to send", .zh = "未能发出回退请求" },
        .{ .en = "session resume failed to send", .zh = "未能发出恢复请求" },
        .{ .en = "session resumed", .zh = "会话已恢复" },
        .{ .en = "session resumed (0 active)", .zh = "会话已恢复，暂无对话" },
        .{ .en = "session switch in progress", .zh = "正在切换会话…" },
        .{ .en = "submitting answer...", .zh = "正在提交回答…" },
        .{ .en = "submitting approval...", .zh = "正在提交授权…" },
        .{ .en = "tool denied", .zh = "已拒绝工具调用" },
        .{ .en = "turn failed", .zh = "本轮失败" },
        .{ .en = "unresolved tool calls (use /reconcile)", .zh = "有未完成的工具调用，输入 /reconcile" },
        .{ .en = "escalation required", .zh = "需要更高权限" },
        .{ .en = "permissions preview active · Enter apply · Esc revert", .zh = "权限预览中，Enter 应用，Esc 取消" },
        .{ .en = "thinking preview active · Enter apply · Esc revert", .zh = "思考强度预览，Enter 应用，Esc 取消" },
        .{ .en = "invalid effort (off|low|medium|high|xhigh)", .zh = "思考强度无效，请用 /thinking 选择" },
        .{ .en = "invalid permission mode (ask|auto|full-access)", .zh = "权限模式无效，请用 /permissions 选择" },
        .{ .en = "Unknown theme. Use /theme", .zh = "主题无效，请用 /theme 选择" },
        .{ .en = "Model refresh failed (check base_url / api_key)", .zh = "模型刷新失败，请检查服务地址与密钥" },
        .{ .en = "Provider switched", .zh = "已切换服务商" },
        .{ .en = "Provider saved & models refreshed", .zh = "服务商已保存，模型已刷新" },
        .{ .en = "Provider saved (models refresh offline)", .zh = "服务商已保存，刷新模型时离线" },
        .{ .en = "L0 cache regression", .zh = "指令缓存命中率下降" },
        .{ .en = "URI too long (>512B); cannot open", .zh = "链接超过 512 字节，无法打开" },
        .{ .en = "usage: /rewind [turn] [--files]", .zh = "用法 /rewind [轮次] [--files]" },
        .{ .en = "usage: /config [set <k> <v> | explain <k>]", .zh = "用法 /config [set <键> <值> | explain <键>]" },
        .{ .en = "cannot resume while running (Esc to interrupt)", .zh = "请先按 Esc 停止，再恢复会话" },
        .{ .en = "cannot compact while running (Esc to interrupt)", .zh = "请先按 Esc 停止，再压缩上下文" },
        .{ .en = "cannot rewind while running (Esc to interrupt)", .zh = "请先按 Esc 停止，再回退" },
        .{ .en = "cannot reconcile while running (Esc to interrupt)", .zh = "请先按 Esc 停止，再核对工具" },

        .{ .en = "modify workspace file", .zh = "修改工作区文件" },
        .{ .en = "file modification outside workspace", .zh = "修改工作区以外的文件" },
        .{ .en = "execute shell command", .zh = "执行终端命令" },
        .{ .en = "execute shell command (OS sandboxed)", .zh = "在系统沙箱内执行命令" },
        .{ .en = "discover and refresh MCP server tools", .zh = "查询并刷新 MCP 工具列表" },
        .{ .en = "MCP external tool call requires approval", .zh = "调用外部 MCP 工具需要确认" },
        .{ .en = "unable to resolve file modification path; requires approval", .zh = "无法确认要修改的文件路径" },
        .{ .en = "repeated identical tool calls", .zh = "多次重复调用同一个工具，参数相同" },
        .{ .en = "repeating multi-step tool cycle", .zh = "正在重复执行同一组操作" },
        .{ .en = "consecutive tool errors without progress", .zh = "工具接连出错，任务没有进展" },
        .{ .en = "loop detected", .zh = "检测到重复操作" },
        .{ .en = "token budget reached; allow (+50% budget) or deny to stop", .zh = "已用完令牌预算，继续将增加预算" },
        .{ .en = "reached step checkpoint; allow (+50 steps) or deny to stop", .zh = "已达到步数上限，继续将增加 50 步" },
        .{ .en = "terminate background job", .zh = "停止后台任务" },
        .{ .en = "external privileged tool", .zh = "外部工具需要额外权限" },
        .{ .en = "external side-effect tool", .zh = "外部工具会修改状态" },
        .{ .en = "Save failed", .zh = "保存失败" },
        .{ .en = "Saved", .zh = "已保存" },
        .{ .en = "Unsaved", .zh = "未保存" },
        .{ .en = "Base view", .zh = "默认视图" },
        .{ .en = "failed to save timeline prefs", .zh = "时间线设置未保存" },
        .{ .en = "config save failed", .zh = "配置保存失败" },
        .{ .en = "nothing to focus", .zh = "暂无可展开的区块" },
        .{ .en = "compacting...", .zh = "正在压缩…" },
        .{ .en = "rewinding...", .zh = "正在回退…" },
        .{ .en = "starting new session...", .zh = "正在新建会话…" },
        .{ .en = "resuming session", .zh = "正在恢复会话" },
        .{ .en = "copied", .zh = "已复制" },
        .{ .en = "reloading extensions", .zh = "正在刷新扩展" },
        .{ .en = "Refresh failed", .zh = "刷新失败" },
        .{ .en = "timeline: compact", .zh = "时间线 · 精简" },
        .{ .en = "timeline: detailed", .zh = "时间线 · 详细" },
        .{ .en = "timeline: everything", .zh = "时间线 · 全部" },
        .{ .en = "timeline: quiet", .zh = "时间线 · 简洁" },
        .{ .en = "timeline: text-only", .zh = "时间线 · 仅消息" },
        .{ .en = "Press Ctrl+C again to quit", .zh = "再按 Ctrl+C 退出" },
        .{ .en = "input cleared", .zh = "已清空输入" },
        .{ .en = "note cleared", .zh = "已清空备注" },
        .{ .en = "interrupted", .zh = "已中断" },
        .{ .en = "answer submitting...", .zh = "正在提交回答…" },
        .{ .en = "approval submitting...", .zh = "正在提交决定…" },
        .{ .en = "approval pending display (n/Esc deny)", .zh = "等待授权，按 Esc 拒绝" },
        .{ .en = "rewind cancelled", .zh = "已取消回退" },
        .{ .en = "restoring branch...", .zh = "正在恢复分支…" },
        .{ .en = "already at latest turn (nothing to rewind)", .zh = "已经在最新一轮" },
        .{ .en = "Timeline saved", .zh = "时间线设置已保存" },
        .{ .en = "Sidebar needs 120 cols and 10 rows", .zh = "侧栏需要 120 列、10 行" },
        .{ .en = "preview reverted", .zh = "已取消预览" },
        .{ .en = "queued item removed", .zh = "已移除待发消息" },
        .{ .en = "editing queued item", .zh = "编辑待发消息" },
        .{ .en = "queued as follow-up (Alt+Enter)", .zh = "已排队等待跟进" },
        .{ .en = "queued while running", .zh = "已加入待发队列" },
        .{ .en = "Config saved", .zh = "配置已保存" },
        .{ .en = "Model updated", .zh = "模型已更新" },
        .{ .en = "timeline updated", .zh = "时间线已更新" },
        .{ .en = "steer", .zh = "插话" },
        .{ .en = "follow-up", .zh = "跟进" },
    };
    for (known) |pair| if (std.mem.eql(u8, raw, pair.en)) return pair.zh;
    return raw;
}

fn focusNotice(fa: std.mem.Allocator, state: *const TuiAppState) ![]const u8 {
    if (state.ctrl_c_armed) return state.language().text("Ctrl+C again to quit", "再按 Ctrl+C 退出");
    if (state.pendingAction()) |op| return fa.print("{s} {s}", .{ state.activityMark(), op });
    if (state.notice_kind == .message) {
        const raw = state.notice();
        for ([_]ConfigFieldId{ .effort, .permission_mode, .theme }) |id| {
            const prefix: []const u8 = switch (id) {
                .effort => "effort: ",
                .permission_mode => "permissions: ",
                else => "theme: ",
            };
            if (std.mem.startsWith(u8, raw, prefix)) return fa.print("{s} · {s}", .{ settingLabel(state.language(), id), settingValue(state, id, raw[prefix.len..]) });
        }
    }
    if (state.notice_kind == .message) {
        if (theme.friendlyError(state.language(), state.notice())) |f| return f.short;
    }
    const msg = if (state.language() == .zh) localizedNotice(state.notice()) else state.notice();
    if (state.notice_kind == .message and msg.len > 0) return msg;
    if (state.timeline_save_failed) return state.language().text("Timeline not saved", "时间线设置未保存");
    return switch (state.notice_kind) {
        .routine, .message => "",
        .preview => if (state.popup_rect.active or !state.noticeIsFresh()) "" else msg,
        .transient => if (state.isModalOpen() or state.queue.focused or state.popup_rect.active or
            state.focus_key != null or !state.noticeIsFresh()) "" else msg,
    };
}

// Only terminal dimensions may change the number of footer rows.
fn stackedFooter(win: vaxis.Window) bool {
    return win.width < 90 and win.height >= Layout.composer_border_min_height;
}

fn renderWorkbenchBar(fa: std.mem.Allocator, win: vaxis.Window, bar: vaxis.Window, tokens: ThemeTokens, state: *TuiAppState, activity_visible: bool, has_header: bool, inspection: Inspection) ![]const u8 {
    if (state.editingProviderSetup()) return "";
    const y = win.height - Layout.bottom_bar_rows;
    const w = bar.width;
    const plain: vaxis.Style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface };
    const secondary: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface };
    const accent: vaxis.Style = .{ .fg = tokens.accent, .bg = tokens.bg_surface, .bold = true };
    const notice = try focusNotice(fa, state);
    const hints = focusHints(state, inspection);
    const priority = notice.len > 0 or state.queue.focused or state.focus_key != null or state.popup_rect.active;
    const action = if (activity_visible or state.isModalOpen()) null else state.currentAction();
    // Keep five cells for the rate (including ~) and the same label
    // width for "命中" and "Hit", even when only the short unit fits.
    const compact = w >= 36 and w < 52;
    const speed_cols: u16 = if (compact) 10 else 13;
    const context_cols: u16 = if (w >= 100) 14 else 8;
    const right_pad = Layout.workbench_margin;
    const cache_cols = 5 + 4 + right_pad;
    const width = if (w < 36) speed_cols else speed_cols + context_cols + cache_cols;
    const x = w -| width;
    const end = x -| 1;
    const stacked = stackedFooter(win);
    const info_y = y - @as(u16, @intFromBool(stacked));
    const info = if (stacked) win.child(.{ .y_off = @intCast(info_y), .height = 1 }) else bar;
    const info_only = !stacked and w < 52;
    // Budget for all three metrics even when their compact variants are in
    // use, so crossing the 100-column threshold cannot shorten the model.
    const info_limit = if (stacked or info_only) w -| right_pad else if (w >= 90) w - 56 else end;
    const info_end = try renderModelInfo(fa, info, tokens, state, 0, Layout.workbench_margin, info_limit);
    if (info_end > Layout.workbench_margin) state.settings_rect = .{ .active = true, .x0 = Layout.workbench_margin, .x1 = info_end, .y0 = info_y, .y1 = info_y + 1 };
    if (info_only) return notice;
    var start: u16 = if (stacked) Layout.workbench_margin else info_end +| 2;
    const overflow = if (has_header and utf8DisplayWidth(notice) > end -| start) notice else "";
    if (notice.len > 0) {
        if (overflow.len == 0) try drawField(fa, bar, 0, start, end, notice, accent);
    } else if (action != null and !priority) {
        const a = action.?;
        if (end -| start >= 3) {
            const label = try fa.print("{s} {s}", .{ state.activityMark(), a });
            try drawField(fa, bar, 0, start, end, label, accent);
            start +|= bar.gwidth(label) +| 2;
        }
    } else if (!state.auto_scroll and !state.isModalOpen() and !priority) {
        try drawField(fa, bar, 0, start, end, state.language().text("↑ Scroll", "↑ 回看中"), secondary);
        start += 10;
    }
    if (notice.len > 0) start +|= @intCast(@min(w, utf8DisplayWidth(notice) + 2));
    // On a short line, move the shortest actionable hint to the existing
    // header rather than hiding the selection or shifting the meters.
    var header_text = overflow;
    for (hints) |raw_hint| {
        const hint = std.mem.trimEnd(u8, raw_hint, " ");
        if (hint.len == 0) continue;
        if (utf8DisplayWidth(hint) <= end -| start) {
            renderKeycapHintLine(bar, 0, start, end, hint, tokens, tokens.bg_surface);
            header_text = overflow;
            break;
        }
        if (has_header and notice.len == 0 and (state.focus_key != null or state.popup_rect.active or state.is_running))
            header_text = hint;
    }

    const m = state.md.currentMetrics();
    const speed = if (m) |turn| turnRate(turn.*) else 0;
    const rate_estimated = if (m) |turn| turn.live_rate != 0 or turn.rate_estimated else false;
    const rate = if (speed >= 1_000_000) ">999k" else if (speed >= 100_000 or (speed >= 10_000 and rate_estimated))
        try fa.print("~{d}k", .{speed / 1000})
    else
        try rateLabel(fa, speed, rate_estimated);
    const used = if (m != null and m.?.prompt > 0) m.?.prompt else state.prompt_tokens;
    const capacity = if (m != null and m.?.window > 0) m.?.window else state.active_context_window;
    const estimated = if (m != null and m.?.prompt > 0) m.?.prompt_estimated else state.prompt_estimated;
    const pct = if (capacity == 0) 0 else used *| 100 / capacity;
    const cache = if (m != null and m.?.cache_inputs != 0) try fa.print("{d}%", .{m.?.cache_hits *| 100 / m.?.cache_inputs}) else "—";
    state.metrics_rect = .{ .active = true, .x0 = x, .x1 = w, .y0 = y, .y1 = y + 1 };
    const full = w >= 100;
    const icon: vaxis.Style = .{ .fg = tokens.link, .bg = tokens.bg_surface, .bold = true };
    const speed_end = x + 5;
    const rate_w = bar.gwidth(rate);
    if (m == null or m.?.outcome == null) {
        try drawField(fa, bar, 0, speed_end - rate_w, speed_end, rate, .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true });
        try drawField(fa, bar, 0, speed_end + 1, x + speed_cols - 1, if (compact) "t/s" else "tok/s", secondary);
    }
    if (w < 36) return header_text;
    const ctx = x + speed_cols;
    const hit = ctx + context_cols;
    var a: [24]u8 = undefined;
    var b: [24]u8 = undefined;
    const mark: []const u8 = if (estimated) "~" else "";
    const usage = if (used == 0 or capacity == 0) "—" else if (full)
        try fa.print("{s}{s}/{s}", .{ mark, formatCompactTokens(&a, used), formatCompactTokens(&b, capacity) })
    else
        try fa.print("{s}{d}%", .{ mark, pct });
    const ctx_icon = Glyph.contextGauge(used > 0 and capacity > 0, pct);
    try drawField(fa, bar, 0, ctx, ctx + 2, ctx_icon, if (pct >= 80) .{ .fg = tokens.warn, .bg = tokens.bg_surface, .bold = true } else icon);
    try drawField(fa, bar, 0, ctx + 2, hit - 1, usage, if (pct >= 80) .{ .fg = tokens.warn, .bg = tokens.bg_surface, .bold = true } else plain);
    const value_x = hit + 5;
    try drawField(fa, bar, 0, hit, value_x, state.language().text("Hit", "命中"), secondary);
    try drawField(fa, bar, 0, value_x, w - right_pad, cache, plain);
    return header_text;
}

fn renderStatusBar(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    bot_bar: vaxis.Window,
    tokens: ThemeTokens,
    state: *TuiAppState,
    sidebar_visible: bool,
    inspection: Inspection,
) !void {
    const show_prov_prefix = state.providers.items.len > 1 or
        (state.activeProvider().len > 0 and !std.mem.eql(u8, state.activeProvider(), "default"));
    const model_label = if (show_prov_prefix)
        try fa.print("{s}/{s}", .{ state.activeProvider(), state.activeModel() })
    else
        state.activeModel();
    const effort_str = state.activeEffortStr();
    const dots = effortDotsStr(effort_str);
    const perm_str = state.panel.currentPerm();
    const perm_badge = permBadgeStr(perm_str);
    const spin: ?[]const u8 = if (state.is_running)
        md_mod.brailleSpinner(state.shimmer_phase)
    else
        null;

    // Left variants:
    // - sidebar open:   [sp ] [PERM] · dots effort -> [sp ] [PERM] · dots -> [sp ] [PERM]
    // - sidebar hidden: [sp ] [PERM] · effort · model -> [sp ] [PERM] · model -> narrowStatusCue -> [sp ] model
    const narrow_cue = if (!sidebar_visible)
        try chrome.narrowStatusCue(fa, win.width, state.is_running, perm_badge, model_label)
    else
        "";
    const left_variants = if (sidebar_visible) [_][]const u8{
        if (spin) |sp|
            try fa.print(" {s} {s} · {s} {s}", .{ sp, perm_badge, dots, effort_str })
        else
            try fa.print(" {s} · {s} {s}", .{ perm_badge, dots, effort_str }),
        if (spin) |sp|
            try fa.print(" {s} {s} · {s}", .{ sp, perm_badge, dots })
        else
            try fa.print(" {s} · {s}", .{ perm_badge, dots }),
        if (spin) |sp|
            try fa.print(" {s} {s}", .{ sp, perm_badge })
        else
            try fa.print(" {s}", .{perm_badge}),
        "",
    } else if (win.width < 56 and state.is_running) [_][]const u8{
        narrow_cue,
        if (spin) |sp|
            try fa.print(" {s} {s}", .{ sp, model_label })
        else
            try fa.print(" {s}", .{model_label}),
        try fa.print(" {s}", .{perm_badge}),
        "",
    } else [_][]const u8{
        if (spin) |sp|
            try fa.print(" {s} {s} · {s} · {s}", .{ sp, perm_badge, effort_str, model_label })
        else
            try fa.print(" {s} · {s} · {s}", .{ perm_badge, effort_str, model_label }),
        if (spin) |sp|
            try fa.print(" {s} {s} · {s}", .{ sp, perm_badge, model_label })
        else
            try fa.print(" {s} · {s}", .{ perm_badge, model_label }),
        narrow_cue,
        if (spin) |sp|
            try fa.print(" {s} {s}", .{ sp, model_label })
        else
            try fa.print(" {s}", .{model_label}),
    };

    const eff_ctx_pct: u32 = if (state.ctx_pct > 0)
        state.ctx_pct
    else if (state.prompt_tokens > 0 and state.active_context_window > 0)
        @intCast(@min(@as(u64, 100), (state.prompt_tokens * 100) / state.active_context_window))
    else
        0;

    const idle_tiers = [_][]const KeycapPair{ &IDLE_HINT_TIER0, &IDLE_HINT_TIER1, &IDLE_HINT_TIER2, &IDLE_HINT_TIER3, &.{} };
    const run_follow_tiers = [_][]const KeycapPair{ &RUN_HINT_FOLLOW_TIER0, &RUN_HINT_FOLLOW_TIER1, &RUN_HINT_TIER2, &.{} };
    const run_steer_tiers = [_][]const KeycapPair{ &RUN_HINT_STEER_TIER0, &RUN_HINT_STEER_TIER1, &RUN_HINT_TIER2, &.{} };
    const hint_tiers: []const []const KeycapPair = if (state.is_running)
        (if (state.queue.default_mode == .steer) &run_steer_tiers else &run_follow_tiers)
    else
        &idle_tiers;

    var hint_strings_buf: [5][]const u8 = undefined;
    var telemetry_variants_buf: [6][]const u8 = undefined;
    const right_variants: []const []const u8 = if (sidebar_visible) blk: {
        for (hint_tiers, 0..) |t, idx| {
            hint_strings_buf[idx] = try formatKeycapTier(fa, t);
        }
        break :blk hint_strings_buf[0..hint_tiers.len];
    } else blk: {
        var meter_buf: [16]u8 = undefined;
        const meter = formatMiniMeter(&meter_buf, eff_ctx_pct, 4);
        var ptok_buf: [24]u8 = undefined;
        var wtok_buf: [24]u8 = undefined;
        const ctx_compact = try fa.print("ctx {s} {d}%", .{ meter, eff_ctx_pct });
        const ctx_tiny = try fa.print("{s} {d}%", .{ meter, eff_ctx_pct });
        const ctx_full = if (state.prompt_tokens > 0)
            try fa.print("ctx {s} {d}% · {s}/{s}", .{
                meter,
                eff_ctx_pct,
                formatCompactTokens(&ptok_buf, state.prompt_tokens),
                formatCompactTokens(&wtok_buf, state.active_context_window),
            })
        else
            ctx_compact;
        telemetry_variants_buf = .{
            try fa.print("{s} · cache {d}% · {d} tok/s ", .{ ctx_full, state.kv_pct, state.tok_per_sec }),
            try fa.print("{s} · cache {d}% · {d} tok/s ", .{ ctx_compact, state.kv_pct, state.tok_per_sec }),
            try fa.print("{s} · cache {d}% ", .{ ctx_compact, state.kv_pct }),
            try fa.print("{s} ", .{ctx_compact}),
            try fa.print("{s} ", .{ctx_tiny}),
            "",
        };
        break :blk &telemetry_variants_buf;
    };

    const is_scrolled = !state.auto_scroll and state.timeline_vp.total_items > state.last_body_rows;
    const notice = state.notice();
    const scrolled_variants = [_]StatusMidVariant{
        .{ .text = "↑ scrolled · PgDn/wheel", .max_degrade = 0 },
        .{ .text = "↑ scrolled" },
        .{ .text = "↑" },
    };
    const notice_fresh = state.noticeIsFresh();
    const notice_variants = [_]StatusMidVariant{.{
        .text = notice,
        .max_degrade = if (notice_fresh) std.math.maxInt(u8) else 0,
    }};
    const step_hints = if (inspection.folded != null) focusHints3(state, inspection) else [3][]const u8{ "", "", "" };
    const step_variants = [_]StatusMidVariant{
        .{ .text = step_hints[0] }, .{ .text = step_hints[1] }, .{ .text = step_hints[2] },
    };
    const mid_variants: []const StatusMidVariant = if (inspection.folded != null)
        &step_variants
    else if (is_scrolled)
        &scrolled_variants
    else if (notice.len > 0)
        &notice_variants
    else
        &.{};

    const plan = try planStatusBar(fa, win.width, &left_variants, right_variants, mid_variants);

    // Print left segments with semantic coloring preserving exact plan.left columns
    {
        var col: u16 = 0;
        var rest = plan.left;
        if (std.mem.startsWith(u8, rest, " ")) {
            _ = bot_bar.printSegment(.{ .text = " ", .style = tokens.barStyle() }, .{ .col_offset = col });
            col +|= 1;
            rest = rest[1..];
        }
        if (spin) |sp| {
            if (rest.len > sp.len and std.mem.startsWith(u8, rest, sp) and rest[sp.len] == ' ') {
                const spin_st: vaxis.Style = if (tokens.mode == .no_color)
                    .{ .bold = true }
                else
                    .{ .fg = tokens.accent, .bg = tokens.bg_surface, .bold = true };
                _ = bot_bar.printSegment(.{ .text = sp, .style = spin_st }, .{ .col_offset = col });
                col +|= bot_bar.gwidth(sp);
                _ = bot_bar.printSegment(.{ .text = " ", .style = tokens.barStyle() }, .{ .col_offset = col });
                col +|= 1;
                rest = rest[sp.len + 1 ..];
            }
        }
        if (std.mem.indexOf(u8, rest, "…") != null or tokens.mode == .no_color) {
            _ = bot_bar.printSegment(.{ .text = rest, .style = tokens.barStyle() }, .{ .col_offset = col });
        } else {
            var it = std.mem.splitSequence(u8, rest, " · ");
            var pidx: usize = 0;
            while (it.next()) |seg| : (pidx += 1) {
                if (pidx > 0) {
                    _ = bot_bar.printSegment(.{ .text = " · ", .style = tokens.barStyle() }, .{ .col_offset = col });
                    col +|= 3;
                }
                if (std.mem.startsWith(u8, seg, "[")) {
                    const pst: vaxis.Style = .{ .fg = tokens.permColor(perm_str), .bg = tokens.bg_surface, .bold = true };
                    _ = bot_bar.printSegment(.{ .text = seg, .style = pst }, .{ .col_offset = col });
                    col +|= bot_bar.gwidth(seg);
                } else if (std.mem.startsWith(u8, seg, dots)) {
                    const dst: vaxis.Style = .{ .fg = tokens.effortColor(effort_str), .bg = tokens.bg_surface, .bold = true };
                    _ = bot_bar.printSegment(.{ .text = dots, .style = dst }, .{ .col_offset = col });
                    col +|= bot_bar.gwidth(dots);
                    if (seg.len > dots.len) {
                        const rem = seg[dots.len..];
                        _ = bot_bar.printSegment(.{ .text = rem, .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface } }, .{ .col_offset = col });
                        col +|= bot_bar.gwidth(rem);
                    }
                } else if (std.mem.eql(u8, std.mem.trimEnd(u8, seg, " "), effort_str)) {
                    _ = bot_bar.printSegment(.{ .text = seg, .style = .{ .fg = tokens.effortColor(effort_str), .bg = tokens.bg_surface } }, .{ .col_offset = col });
                    col +|= bot_bar.gwidth(seg);
                } else {
                    _ = bot_bar.printSegment(.{ .text = seg, .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface } }, .{ .col_offset = col });
                    col +|= bot_bar.gwidth(seg);
                }
            }
        }
    }

    // Print right segment preserving plan.right_col: keycap hints when sidebar is open, telemetry meter when hidden
    if (plan.right.len > 0) {
        if (sidebar_visible) {
            var matched_pairs: ?[]const KeycapPair = null;
            for (right_variants, 0..) |rv, idx| {
                if (std.mem.eql(u8, rv, plan.right)) {
                    matched_pairs = hint_tiers[idx];
                    break;
                }
            }
            if (matched_pairs != null and tokens.mode != .no_color) {
                var rcol: u16 = plan.right_col;
                const muted_st: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface };
                for (matched_pairs.?, 0..) |pair, idx| {
                    if (idx > 0) {
                        _ = bot_bar.printSegment(.{ .text = " · ", .style = muted_st }, .{ .col_offset = rcol });
                        rcol +|= 3;
                    }
                    const key_fg = if (pair.warn_key) tokens.warn else tokens.fg_secondary;
                    _ = bot_bar.printSegment(.{ .text = pair.key, .style = .{ .fg = key_fg, .bg = tokens.bg_surface, .bold = true } }, .{ .col_offset = rcol });
                    rcol +|= bot_bar.gwidth(pair.key);
                    _ = bot_bar.printSegment(.{ .text = " ", .style = muted_st }, .{ .col_offset = rcol });
                    rcol +|= 1;
                    _ = bot_bar.printSegment(.{ .text = pair.action, .style = muted_st }, .{ .col_offset = rcol });
                    rcol +|= bot_bar.gwidth(pair.action);
                }
            } else {
                _ = bot_bar.printSegment(.{ .text = plan.right, .style = tokens.barStyle() }, .{ .col_offset = plan.right_col });
            }
        } else if (tokens.mode == .no_color) {
            _ = bot_bar.printSegment(.{ .text = plan.right, .style = tokens.barStyle() }, .{ .col_offset = plan.right_col });
        } else {
            const ctx_fg = if (eff_ctx_pct >= 85) tokens.err else if (eff_ctx_pct >= 60) tokens.warn else tokens.fg_secondary;
            var col: u16 = plan.right_col;
            var i: usize = 0;
            while (i < plan.right.len) {
                if (std.mem.startsWith(u8, plan.right[i..], "▓")) {
                    var end = i + 3;
                    while (end < plan.right.len and std.mem.startsWith(u8, plan.right[end..], "▓")) : (end += 3) {}
                    const seg = plan.right[i..end];
                    _ = bot_bar.printSegment(.{ .text = seg, .style = .{ .fg = ctx_fg, .bg = tokens.bg_surface } }, .{ .col_offset = col });
                    col +|= bot_bar.gwidth(seg);
                    i = end;
                } else if (std.mem.startsWith(u8, plan.right[i..], "░")) {
                    var end = i + 3;
                    while (end < plan.right.len and std.mem.startsWith(u8, plan.right[end..], "░")) : (end += 3) {}
                    const seg = plan.right[i..end];
                    _ = bot_bar.printSegment(.{ .text = seg, .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface } }, .{ .col_offset = col });
                    col +|= bot_bar.gwidth(seg);
                    i = end;
                } else {
                    var end = i + (std.unicode.utf8ByteSequenceLength(plan.right[i]) catch 1);
                    while (end < plan.right.len and
                        !std.mem.startsWith(u8, plan.right[end..], "▓") and
                        !std.mem.startsWith(u8, plan.right[end..], "░"))
                    {
                        const step = std.unicode.utf8ByteSequenceLength(plan.right[end]) catch 1;
                        end = @min(plan.right.len, end + step);
                    }
                    const seg = plan.right[i..end];
                    _ = bot_bar.printSegment(.{ .text = seg, .style = tokens.barStyle() }, .{ .col_offset = col });
                    col +|= bot_bar.gwidth(seg);
                    i = end;
                }
            }
        }
    }

    if (plan.mid.len > 0) {
        const mid_fg = if (is_scrolled and inspection.folded == null) tokens.warn else tokens.accent;
        _ = bot_bar.printSegment(.{
            .text = plan.mid,
            .style = .{ .fg = mid_fg, .bg = tokens.bg_surface, .bold = true },
        }, .{ .col_offset = if (state.focus_layout) @intCast(utf8DisplayWidth(plan.left) + 2) else plan.mid_col });
    }
}

const approval_target_indent: u16 = 10;
const approval_target_max_rows: usize = 4;
const roots_reason = "bash requested extra_write_roots: [";
const unrestricted_reason = "bash requested unrestricted execution outside OS sandbox (sandbox_unrestricted=true)";
const fallback_reason = "OS sandbox unavailable; approve unsandboxed one-shot fallback";
const cwd_reason = "bash requested cwd outside workspace";

fn approvalTool(lang: theme.Language, name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "doom_loop")) return lang.text("Repeated actions", "重复操作");
    if (std.mem.eql(u8, name, "step_checkpoint")) return lang.text("Step limit", "步数上限");
    if (std.mem.eql(u8, name, "budget_limit")) return lang.text("Token budget", "令牌预算");
    if (std.mem.eql(u8, name, "mcp_call")) return lang.text("Call MCP tool", "调用 MCP 工具");
    if (std.mem.eql(u8, name, "mcp_search")) return lang.text("Find MCP tools", "查找 MCP 工具");
    return if (lang == .zh) md_mod.toolAction(lang, name) else name;
}

fn approvalReason(fa: std.mem.Allocator, lang: theme.Language, ap: *const PendingApproval, command: ?diff_mod.Command) ![]const u8 {
    const reason = ap.reasonSlice();
    if (std.mem.eql(u8, ap.toolName(), "bash")) {
        if (std.mem.startsWith(u8, reason, roots_reason)) {
            // The full, separate path rows supersede this bounded, comma-joined copy.
            if (command != null and command.?.roots.len > 0) return "";
            if (command == null and std.mem.indexOf(u8, ap.argsSummary(), "[extra_write_roots: ") != null)
                return lang.text("Additional write access requested", "申请写入额外目录");
            return lang.print(fa, "Write access to [{s}", "申请写入 [{s}", .{reason[roots_reason.len..]});
        }
        if (std.mem.eql(u8, reason, unrestricted_reason)) {
            if (command != null and command.?.unrestricted) return "";
            return lang.text("Run outside the OS sandbox", "在系统沙箱外执行命令");
        }
        if (std.mem.eql(u8, reason, cwd_reason)) return lang.text("Working directory is outside the workspace", "工作目录位于工作区外");
        if (std.mem.eql(u8, reason, fallback_reason))
            return lang.text("OS sandbox unavailable. This run will be unsandboxed.", "系统沙箱不可用，本次将在沙箱外执行");
        if (command != null and std.mem.eql(u8, reason, "execute shell command")) return "";
    }
    return if (lang == .zh) localizedNotice(reason) else reason;
}

// Summary-only requests can lack a preview. Only translate a generated prefix
// when the escalation reason corroborates it. Keep all values and shell text.
fn approvalSummary(fa: std.mem.Allocator, lang: theme.Language, ap: *const PendingApproval) ![]const u8 {
    const raw = ap.argsSummary();
    // Only format a complete, known argument shape. An extension, extra option
    // or truncated payload must keep its original details visible.
    if (std.mem.eql(u8, ap.toolName(), "job") and std.mem.eql(u8, ap.reasonSlice(), "terminate background job")) {
        const Job = struct { action: []const u8, job_id: []const u8 };
        const job = std.json.parseFromSliceLeaky(Job, fa, raw, .{}) catch return raw;
        if (std.mem.eql(u8, job.action, "kill") and job.job_id.len > 0)
            return lang.print(fa, "Job {s}", "任务 {s}", .{try theme.sanitizeTerminalText(fa, job.job_id)});
    }
    if (std.mem.eql(u8, ap.toolName(), "mcp_search") and std.mem.eql(u8, ap.reasonSlice(), "discover and refresh MCP server tools")) {
        const Search = struct { server: []const u8 = "", query: []const u8, refresh: bool };
        const search = std.json.parseFromSliceLeaky(Search, fa, raw, .{}) catch return raw;
        if (!search.refresh) return raw;
        const server = if (search.server.len > 0) try theme.sanitizeTerminalText(fa, search.server) else lang.text("All configured servers", "所有已配置的服务器");
        if (search.query.len == 0) return server;
        return lang.print(fa, "{s} · Search “{s}”", "{s} · 搜索“{s}”", .{ server, try theme.sanitizeTerminalText(fa, search.query) });
    }
    if (!std.mem.eql(u8, ap.toolName(), "bash") or !ap.is_escalation) return raw;
    const reason = ap.reasonSlice();
    const roots = std.mem.startsWith(u8, reason, roots_reason);
    const unrestricted = std.mem.eql(u8, reason, unrestricted_reason);
    if (!roots and !unrestricted and !std.mem.eql(u8, reason, cwd_reason)) return raw;
    const cwd = "[cwd: ";
    const has_cwd = std.mem.startsWith(u8, raw, cwd);
    const prefix = if (roots) "[extra_write_roots: " else if (unrestricted) "[sandbox_unrestricted]" else "";
    const label = if (roots) lang.text("[Write access: ", "[额外写入 ") else lang.text("[Outside sandbox]", "[沙箱外执行]");
    const body = if (has_cwd) raw[cwd.len..] else raw;
    if (prefix.len > 0) {
        const pos = std.mem.indexOf(u8, body, prefix) orelse return raw;
        if (pos == 0 or (has_cwd and std.mem.endsWith(u8, body[0..pos], "] ")))
            return fa.print("{s}{s}{s}{s}", .{ if (has_cwd) lang.text("[Directory: ", "[工作目录 ") else "", body[0..pos], label, body[pos + prefix.len ..] });
    }
    return if (has_cwd) lang.print(fa, "[Directory: {s}", "[工作目录 {s}", .{body}) else raw;
}

/// Wraps the approval target (command or path) to `width` columns, keeping at most
/// `max_rows` rows. A cut is always marked with `…` on the last row.
/// Lines are borrowed from `text` or allocated in the frame arena `fa`.
fn approvalTargetLines(fa: std.mem.Allocator, text: []const u8, width: usize, max_rows: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var more = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    outer: while (it.next()) |seg| {
        const part = std.mem.trim(u8, seg, "\r");
        if (part.len == 0) continue;
        for (try wrapTextToWidth(fa, part, @max(width, 1))) |line| {
            if (out.items.len == max_rows) {
                more = true;
                break :outer;
            }
            try out.append(fa, line);
        }
    }
    if (more) {
        const last = out.items[out.items.len - 1];
        out.items[out.items.len - 1] = if (utf8DisplayWidth(last) >= width)
            try truncateUtf8ToWidth(fa, last, width -| 1)
        else
            try fa.print("{s}…", .{last});
    }
    return out.toOwnedSlice(fa);
}

/// state is borrowed_in_cb and owns the pending request and preview.
pub fn renderApprovalPanel(
    state: *TuiAppState,
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    margin_x: u16,
    available_width: u16,
    top_hdr_rows: u16,
    composer_chrome_from_bottom: u16,
) !void {
    const lang = state.language();
    const focus = state.focus_layout;
    const ap = &state.pending_approval.?;
    const pv_state = &state.approval_preview;
    const preview = pv_state.forApproval(ap.approval_id);
    const fullscreen = preview != null and pv_state.fullscreen and !ap.deny_note_active;
    const comp_w = if (focus and !fullscreen) modalWidth(available_width, if (preview != null) Layout.timeline_width_comfortable else Layout.settings_width) else available_width;
    const avail_h: u16 = win.height -| (top_hdr_rows + composer_chrome_from_bottom);
    if (comp_w < 20 or avail_h < 7) {
        if (avail_h > 0 and comp_w > 0) {
            const tiny_w = win.child(.{ .x_off = @intCast(margin_x), .y_off = @intCast(top_hdr_rows), .width = comp_w, .height = 1 });
            renderTinyTerminalNotice(tiny_w, tokens, (lang.text("Approval pending (resize terminal >= 20x12)", "等待授权，请放大至 20×12")));
        }
        return;
    }
    if (fullscreen) {
        return renderApprovalFullscreen(lang, fa, win, tokens, ap, pv_state, preview.?, margin_x, comp_w, top_hdr_rows);
    }
    const is_guardrail = std.mem.eql(u8, ap.toolName(), "doom_loop") or
        std.mem.eql(u8, ap.toolName(), "step_checkpoint") or
        std.mem.eql(u8, ap.toolName(), "budget_limit");
    const is_diff = preview != null and preview.?.* == .diff;
    const command: ?diff_mod.Command = if (preview != null and preview.?.* == .command) preview.?.command else null;
    const command_only = command != null and std.mem.eql(u8, ap.toolName(), "bash");
    const reason = if (command_only) "" else try approvalReason(fa, lang, ap, null);
    const act_count: usize = if (ap.is_escalation) 3 else 4;
    // The command or path being authorised must stay readable: wrap it over up to
    // `approval_target_max_rows` rows instead of cutting its tail off with `…`.
    const has_source: usize = @intFromBool(ap.has_session_id or ap.role().len > 0);
    const has_reason: usize = @intFromBool(reason.len > 0);
    const active_note: usize = @intFromBool(ap.deny_note_active);
    // On short screens spend the two spacer rows on the scope and command.
    const tight = command_only and focus and avail_h < 16;
    const chrome_rows: usize = if (tight) 5 else if (command_only) 7 else 8;
    const base_core = chrome_rows + has_source + has_reason + act_count + active_note;
    // A centered modal also dims one row below itself, which must stay above the prompt row.
    // `composer_chrome_from_bottom` counts the footer rows; the prompt and the composer's bottom
    // rule add two more, so height <= win.height - 2 * (footer + 2) - 1. Docked panels use `avail_h`.
    const room_h: usize = if (focus) @as(usize, win.height) -| (2 * (@as(usize, composer_chrome_from_bottom) + 2)) -| 1 else avail_h;
    // Only drop an identical path if this frame has space to show it in full in the diff header.
    const path_in_header = is_diff and avail_h >= base_core + 5 and
        std.mem.eql(u8, ap.argsSummary(), preview.?.diff.path) and utf8DisplayWidth(ap.argsSummary()) + 46 <= comp_w;
    const target = if (command_only or path_in_header or (is_guardrail and std.mem.eql(u8, ap.argsSummary(), "{}"))) "" else try approvalSummary(fa, lang, ap);
    const target_cap: usize = std.math.clamp(room_h -| base_core, 1, approval_target_max_rows);
    const target_w: usize = @as(usize, comp_w) -| approval_target_indent -| 2;
    const target_lines = try approvalTargetLines(fa, target, target_w, target_cap);
    const has_args: usize = target_lines.len;
    // Pre-reserve the idle deny-note row only when a spare row remains after wrapping `Target:`.
    const has_deny_note: usize = if (ap.deny_note_active) 1 else @intFromBool(focus and avail_h >= 18 and base_core + has_args < room_h);
    const base_h: usize = base_core + has_args + (has_deny_note - active_note);
    // Inline preview: header + body rows that still fit above the actions (at most 16 rows incl. header).
    var block: ?ApprovalPreviewBlock = null;
    if (preview) |pvw| {
        const room: usize = @min(@as(usize, avail_h) -| base_h, 16);
        if (command != null or room >= 4) {
            const limit = if (command != null) @max(room, 1) else room - 1;
            block = try getOrBuildApprovalPreviewBlock(fa, lang, ap, pv_state, pvw, @as(usize, comp_w) -| 4, limit);
        }
    }
    // Both layouts share a viewport sized for the unified diff. Counting the
    // source rows avoids building the other layout just to measure it.
    const preview_h: usize = if (block) |b| size: {
        if (!b.is_diff) break :size b.rows;
        if (!focus) break :size b.rows + 2;
        const d = preview.?.diff;
        var unified_rows = (d.hunks.len -| 1) + @as(usize, @intFromBool(d.truncated));
        for (d.hunks) |hunk| unified_rows +|= hunk.lines.len;
        break :size 2 + @as(usize, @min(unified_rows, 15));
    } else 0;
    const desired_h: usize = base_h + preview_h;
    const ph: u16 = @intCast(@min(desired_h, avail_h));
    const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);
    const border_fg = if (ap.is_escalation) tokens.err else tokens.warn;
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const mwin = if (focus) modalWindow(win, tokens, state, comp_w, ph) else panelWindow(win, tokens, .{
        .x_off = @intCast(margin_x),
        .y_off = py,
        .width = comp_w,
        .height = ph,
        .border = .{ .where = .all, .style = .{ .fg = border_fg, .bg = tokens.bg_card }, .glyphs = .single_rounded },
    });
    mwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    const inner_w: usize = @max(@as(usize, 12), @as(usize, mwin.width));
    const body_limit: u16 = mwin.height -| 2;

    // Whenever we crop access details, keep the scope visible independently
    // of how many rows the directory, command and truncation hint consume.
    const scope_in_title = command_only and block != null and block.?.rows > 0 and
        (block.?.body.cmd[0].kind == .command or block.?.body.cmd[block.?.rows - 1].kind == .notice);
    const title = if (scope_in_title and std.mem.eql(u8, ap.reasonSlice(), fallback_reason))
        lang.text(" ! Unsandboxed · OS sandbox unavailable", " ! 沙箱外执行 · 系统沙箱不可用")
    else if (scope_in_title and (command.?.unrestricted or std.mem.eql(u8, ap.reasonSlice(), unrestricted_reason)))
        lang.text(" ! Outside the OS sandbox", " ! 在系统沙箱外执行")
    else if (scope_in_title and (command.?.roots.len > 0 or std.mem.startsWith(u8, ap.reasonSlice(), roots_reason)))
        lang.text(" ! Extra write access · f full", " ! 额外写入 · f 全屏查看")
    else if (scope_in_title and std.mem.eql(u8, ap.reasonSlice(), cwd_reason))
        lang.text(" ! Outside workspace · f full", " ! 工作区外执行 · f 全屏查看")
    else if (scope_in_title and ap.is_escalation and ap.reasonSlice().len != 0)
        try fa.print(" ! {s}", .{try oneLine(fa, try approvalReason(fa, lang, ap, null))})
    else if (is_guardrail)
        (lang.text(" ! Loop / Limit Guardrail", " ! 循环或用量限制"))
    else if (ap.is_escalation)
        (lang.text(" ! Escalation Required", " ! 需要更高权限"))
    else
        (lang.text(" ? Approval Required", " ? 等待授权"));
    const hdr_win = mwin.child(.{ .x_off = 0, .y_off = 0, .width = mwin.width, .height = 1 });
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = border_fg, .bg = hdr_bg } });
    const q_total = 1 + state.interaction_queue.items.len;
    const q_badge: []const u8 = if (q_total > 1)
        (if (lang == .zh) try fa.print(" 队列 1/{d}", .{q_total}) else try fa.print(" [1/{d} queued]", .{q_total}))
    else
        "";
    const q_badge_w = hdr_win.gwidth(q_badge);
    _ = hdr_win.printSegment(.{
        .text = try truncateUtf8ToWidth(fa, title, inner_w -| (q_badge_w + 1)),
        .style = .{ .fg = border_fg, .bg = hdr_bg, .bold = true },
    }, .{ .row_offset = 0 });
    if (q_badge.len > 0 and hdr_win.width > q_badge_w + 2) {
        _ = hdr_win.printSegment(.{
            .text = q_badge,
            .style = .{ .fg = tokens.accent, .bg = hdr_bg, .bold = true },
        }, .{ .row_offset = 0, .col_offset = hdr_win.width -| q_badge_w });
    }

    if (!tokens.workbench and mwin.height >= 4) {
        try renderHairlineDivider(fa, mwin, 1, tokens.border, tokens.bg_card);
        try renderHairlineDivider(fa, mwin, @intCast(mwin.height - 2), tokens.border, tokens.bg_card);
    }

    var cur_row: u16 = if (tight) 1 else 2;
    if (has_source == 1 and cur_row < body_limit) {
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_muted, .bg = tokens.bg_card };
        const src_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.accent_alt, .bg = tokens.bg_card, .bold = true };
        var col: u16 = 0;
        printSegAdv(mwin, (lang.text("  Agent:  ", "  代理    ")), lbl_st, cur_row, &col, @intCast(inner_w));
        const role_str = if (ap.role().len > 0) ap.role() else lang.text("subagent", "子代理");
        const src_txt = if (ap.has_session_id)
            try fa.print("[{s}] {s}", .{ role_str, ap.sessionId() })
        else
            try fa.print("[{s}]", .{role_str});
        printSegAdv(mwin, try truncateUtf8ToWidth(fa, src_txt, inner_w -| col), src_st, cur_row, &col, @intCast(inner_w));
        cur_row += 1;
    }
    if (!command_only and cur_row < body_limit) {
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_muted, .bg = tokens.bg_card };
        const val_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
        var col: u16 = 0;
        printSegAdv(mwin, if (is_guardrail) lang.text("  Limit:  ", "  类型    ") else lang.text("  Tool:   ", "  工具    "), lbl_st, cur_row, &col, @intCast(inner_w));
        printSegAdv(mwin, try truncateUtf8ToWidth(fa, approvalTool(lang, ap.toolName()), inner_w -| col), val_st, cur_row, &col, @intCast(inner_w));
        cur_row += 1;
    }
    if (has_args > 0 and cur_row < body_limit) {
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_muted, .bg = tokens.bg_card };
        var col: u16 = 0;
        printSegAdv(mwin, (lang.text("  Target: ", "  目标    ")), lbl_st, cur_row, &col, @intCast(inner_w));
        for (target_lines, 0..) |line, li| {
            if (cur_row >= body_limit) break;
            if (li > 0) col = approval_target_indent;
            printSegAdv(mwin, line, tokens.cardStyle(), cur_row, &col, @intCast(inner_w));
            cur_row += 1;
        }
    }
    if (reason.len > 0 and cur_row < body_limit) {
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_muted, .bg = tokens.bg_card };
        const reason_st: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card, .italic = true };
        var col: u16 = 0;
        printSegAdv(mwin, (lang.text("  Reason: ", "  原因    ")), lbl_st, cur_row, &col, @intCast(inner_w));
        printSegAdv(mwin, try truncateUtf8ToWidth(fa, reason, inner_w -| col), reason_st, cur_row, &col, @intCast(inner_w));
        cur_row += 1;
    }

    if (block) |b| {
        if (b.is_diff and cur_row + 1 < body_limit) {
            cur_row += 1;
            const hdr = mwin.child(.{ .x_off = 1, .y_off = @intCast(cur_row), .width = mwin.width -| 2, .height = 1 });
            hdr.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg } });
            try renderApprovalPreviewHeader(lang, fa, hdr, tokens, b, hdr_bg);
            cur_row += 1;
        }
        const rows: u16 = @intCast(@min(body_limit -| cur_row, b.rows));
        if (rows > 0) {
            const pw = mwin.child(.{ .x_off = 1, .y_off = @intCast(cur_row), .width = mwin.width -| 2, .height = rows });
            drawApprovalPreviewBody(pw, lang, tokens, b, 0, 0);
            cur_row += rows;
        }
    }

    const guard_actions = [3][]const u8{
        (lang.text("[y] Continue anyway", "[y] 继续执行")),
        (lang.text("[n] Stop turn", "[n] 停止本轮")),
        (lang.text("[d] Steer with instruction...", "[d] 补充指令…")),
    };
    const esc_actions = [3][]const u8{
        (lang.text("[y] Allow once", "[y] 仅允许一次")),
        (lang.text("[n] Deny", "[n] 拒绝")),
        (lang.text("[d] Deny with note...", "[d] 拒绝并说明原因…")),
    };
    const std_actions = [4][]const u8{
        (lang.text("[y] Allow once", "[y] 仅允许一次")),
        (lang.text("[a] Allow for session", "[a] 本次会话允许")),
        (lang.text("[n] Deny", "[n] 拒绝")),
        (lang.text("[d] Deny with note...", "[d] 拒绝并说明原因…")),
    };
    const actions: []const []const u8 = if (is_guardrail)
        &guard_actions
    else if (ap.is_escalation)
        &esc_actions
    else
        &std_actions;
    if (focus) {
        cur_row = @max(cur_row, body_limit -| @as(u16, @intCast(actions.len + has_deny_note)));
    } else if (cur_row + 1 < body_limit) cur_row += 1;
    const actions_visible = cur_row + actions.len <= body_limit;
    for (actions, 0..) |act_lbl, idx| {
        if (cur_row >= body_limit) break;
        state.bindHit(mwin, cur_row, 0, mwin.width, .{ .kind = .approval, .key = 0, .index = idx, .request = ap.approval_id });
        const is_sel = (idx == ap.selected_opt);
        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const st: vaxis.Style = if (is_sel)
            tokens.selectionStyle()
        else
            tokens.cardStyle();
        const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
        rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = st });
        var col: u16 = 0;
        const max_c: u16 = @intCast(inner_w);
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        printSegAdv(rwin, Glyph.selection(is_sel), ptr_st, 0, &col, max_c);
        if (act_lbl.len >= 3 and act_lbl[0] == '[' and act_lbl[2] == ']') {
            const key_fg: vaxis.Color = if (focus) (if (is_sel) tokens.accent else tokens.fg_muted) else switch (act_lbl[1]) {
                'y' => tokens.ok,
                'a' => tokens.accent,
                'n' => tokens.err,
                'd' => tokens.warn,
                else => tokens.accent,
            };
            const key_st: vaxis.Style = if (tokens.mode == .no_color) st else .{ .fg = key_fg, .bg = row_bg, .bold = true };
            printSegAdv(rwin, act_lbl[0..3], key_st, 0, &col, max_c);
            printSegAdv(rwin, try truncateUtf8ToWidth(fa, act_lbl[3..], max_c -| col), st, 0, &col, max_c);
        } else {
            printSegAdv(rwin, try truncateUtf8ToWidth(fa, act_lbl, max_c -| col), st, 0, &col, max_c);
        }
        cur_row += 1;
    }
    if (ap.deny_note_active and cur_row < body_limit) {
        const nline = if (lang == .zh) try fa.print("  备注  [{s}|]", .{ap.denyNote()}) else try fa.print("  Note: [{s}|]", .{ap.denyNote()});
        _ = mwin.printSegment(.{
            .text = try chrome.tailTruncate(fa, nline, inner_w),
            .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true },
        }, .{ .row_offset = cur_row });
    }

    const hint_base = if (ap.submit_state == .submitting)
        (lang.text("Submitting decision… · please wait", "正在提交决定…"))
    else if (ap.submit_state == .failed)
        (lang.text("Submit failed · Retry (y/n/Enter) or Esc", "提交失败，按 Enter 重试或 Esc 返回"))
    else if (mwin.height >= 4) blk: {
        const hint = if (ap.deny_note_active)
            (if (is_guardrail) (lang.text("Type steering instruction · Enter send · Esc back", "输入补充指令 · Enter 发送 · Esc 返回")) else (lang.text("Type denial reason · Enter deny · Esc back", "输入拒绝原因 · Enter 拒绝 · Esc 返回")))
        else if (is_guardrail)
            (lang.text("↑/↓ select · y continue · n/Esc stop · d steer · Enter", "↑↓ 选择 · y 继续 · n/Esc 停止 · d 补充指令"))
        else if (ap.is_escalation)
            (lang.text("↑/↓ select · y allow · n/Esc deny · d note · Enter", "↑↓ 选择 · y 允许 · n/Esc 拒绝 · d 说明"))
        else
            (lang.text("↑/↓ select · y allow · a session · n/Esc deny · d note · Enter", "↑↓ 选择 · y 允许 · a 本次会话 · n/Esc 拒绝 · d 说明"));
        if (focus and !ap.deny_note_active and !is_guardrail and actions_visible) {
            if (preview != null and inner_w < 36)
                break :blk lang.text("f full · Esc deny", "f 全屏 · Esc 拒绝");
            if (preview != null and inner_w < 60)
                break :blk lang.text("f full · Esc deny · Enter confirm", "f 全屏 · Esc 拒绝 · Enter 确认");
            break :blk if (is_diff)
                (lang.text("↑↓ select · Enter confirm · Esc deny · t layout · f full", "↑↓ 选择 · Enter 确认 · Esc 拒绝 · t 布局 · f 全屏"))
            else if (command != null)
                lang.text("↑↓ select · Enter confirm · Esc deny · f full", "↑↓ 选择 · Enter 确认 · Esc 拒绝 · f 全屏")
            else
                (lang.text("↑↓ select · Enter confirm · Esc deny", "↑↓ 选择 · Enter 确认 · Esc 拒绝"));
        }
        break :blk if (is_diff and !ap.deny_note_active)
            try lang.print(fa, "t split · f full · {s}", "t 布局 · f 全屏 · {s}", .{hint})
        else if (command != null and !ap.deny_note_active)
            try lang.print(fa, "f full · {s}", "f 全屏 · {s}", .{hint})
        else
            hint;
    } else "";

    if (mwin.height >= 4) {
        const foot_win = mwin.child(.{ .x_off = 0, .y_off = @intCast(mwin.height - 1), .width = mwin.width, .height = 1 });
        foot_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = if (ap.submit_state == .failed) tokens.err else tokens.fg_muted, .bg = hdr_bg } });
        const hint_shown = try truncateUtf8ToWidth(fa, hint_base, @max(@as(usize, 4), inner_w -| 2));
        bindFooter(state, foot_win, 0, 1, hint_shown, .{ .kind = .approval, .key = 0, .request = ap.approval_id });
        renderKeycapHintLine(foot_win, 0, 1, @intCast(inner_w -| 1), hint_shown, tokens, hdr_bg);
    }
}

/// Layout of an approval preview (diff or command) at a fixed width. All memory is frame-arena owned.
const ApprovalPreviewBlock = struct {
    header: []const u8,
    is_diff: bool = false,
    path: []const u8 = "",
    added: usize = 0,
    removed: usize = 0,
    new_file: bool = false,
    split: bool = false,
    body: union(enum) { diff: diff_mod.Layout, cmd: []const CommandRow },
    /// Body rows (header excluded).
    rows: usize,
};

fn renderApprovalPreviewHeader(
    lang: theme.Language,
    fa: std.mem.Allocator,
    hdr_win: vaxis.Window,
    tokens: ThemeTokens,
    b: ApprovalPreviewBlock,
    bg: vaxis.Color,
) !void {
    const w: u16 = hdr_win.width;
    var col: u16 = 0;
    const base_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = if (tokens.workbench) tokens.link else tokens.fg_primary, .bg = bg, .bold = true };
    const path_txt = try fa.print(Glyph.dot ++ " {s}  ", .{if (b.path.len > 0) b.path else lang.text("(file)", "（文件）")});
    const add_txt = try fa.print("+{d} ", .{b.added});
    const rem_txt = try fa.print("−{d}", .{b.removed});
    const mode_hint = if (b.split) lang.text("[t] split   ", "[t] 并排    ") else lang.text("[t] unified ", "[t] 统一    ");
    const reserve = utf8DisplayWidth(add_txt) + utf8DisplayWidth(rem_txt) + (if (b.new_file) @as(usize, 12) else 0) + 2;
    printSegAdv(hdr_win, try truncateUtf8ToWidth(fa, path_txt, w -| @as(u16, @intCast(@min(w, reserve)))), base_st, 0, &col, w);
    const ok_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.ok, .bg = bg, .bold = true };
    const err_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.err, .bg = bg, .bold = true };
    printSegAdv(hdr_win, add_txt, ok_st, 0, &col, w);
    printSegAdv(hdr_win, rem_txt, err_st, 0, &col, w);
    if (b.new_file) {
        const nf_st: vaxis.Style = if (tokens.mode == .no_color) .{} else .{ .fg = tokens.fg_secondary, .bg = bg };
        printSegAdv(hdr_win, lang.text("  (new file)", "  （新文件）"), nf_st, 0, &col, w);
    }
    const hint_w = utf8DisplayWidth(mode_hint);
    if (w > col + hint_w + 2) {
        const hcol: u16 = @intCast(w - hint_w);
        _ = hdr_win.printSegment(.{
            .text = mode_hint,
            .style = tokens.mutedStyle(bg),
        }, .{ .col_offset = hcol });
    }
}

const CommandRow = state_mod.ApprovalPreview.CommandRow;
const command_indent = 10;

fn appendCommandField(
    arena: std.mem.Allocator,
    rows: *std.ArrayList(CommandRow),
    field: CommandRow,
    width: usize,
) !void {
    var it = std.mem.splitScalar(u8, field.text, '\n');
    const first = rows.items.len;
    while (it.next()) |ln| {
        for (try wrapTextToWidth(arena, ln, width -| command_indent)) |line| {
            const continued = rows.items.len != first;
            try rows.append(arena, .{ .label = if (continued) "" else field.label, .text = line, .kind = field.kind, .continued = continued });
        }
    }
}

// Use the exact directory from the execution plan. Legacy previews only
// carry it in a bounded summary, so require the complete matching suffix.
fn approvalDirectory(arena: std.mem.Allocator, cmd: diff_mod.Command, summary: []const u8) ![]const u8 {
    const cwd = cmd.cwd;
    if (cmd.resolved_cwd.len != 0) {
        if (std.mem.eql(u8, cwd, cmd.resolved_cwd)) return cwd;
        return arena.print("{s} → {s}", .{ cwd, cmd.resolved_cwd });
    }
    const prefix = "[cwd: ";
    if (!std.mem.startsWith(u8, summary, prefix)) return cwd;
    const value = summary[prefix.len..];
    if (!std.mem.startsWith(u8, value, cwd) or !std.mem.startsWith(u8, value[cwd.len..], " -> ")) return cwd;
    const rest = value[cwd.len + " -> ".len ..];
    const command = std.mem.trim(u8, cmd.text, " \t\r\n");
    // A UTF-8 cut at 220 bytes can drop up to three more bytes.
    if (!cmd.truncated and summary.len < 217 and std.mem.endsWith(u8, rest, command)) {
        const suffix = if (cmd.unrestricted) "] [sandbox_unrestricted] " else if (cmd.roots.len != 0)
            try arena.print("] [extra_write_roots: {s}] ", .{try std.mem.join(arena, ", ", cmd.roots)})
        else
            "] ";
        const before = rest[0 .. rest.len - command.len];
        if (std.mem.endsWith(u8, before, suffix)) {
            const path = try theme.sanitizeTerminalText(arena, before[0 .. before.len - suffix.len]);
            return arena.print("{s} → {s}", .{ cwd, path });
        }
    }
    return arena.print("{s} → …", .{cwd});
}

fn commandRows(
    arena: std.mem.Allocator,
    lang: theme.Language,
    ap: *const PendingApproval,
    cmd: diff_mod.Command,
    width: usize,
    max_rows: usize,
) ![]const CommandRow {
    var rows: std.ArrayList(CommandRow) = .empty;
    const reason = try approvalReason(arena, lang, ap, cmd);
    if (reason.len > 0 and std.mem.eql(u8, ap.toolName(), "bash")) {
        const sandboxed = std.mem.eql(u8, ap.reasonSlice(), "execute shell command (OS sandboxed)");
        try appendCommandField(arena, &rows, .{
            .label = if (sandboxed) lang.text("Access", "执行权限") else lang.text("Reason", "原因"),
            .text = if (sandboxed) lang.text("Inside the OS sandbox", "在系统沙箱内执行") else try theme.sanitizeTerminalText(arena, reason),
            .kind = if (ap.is_escalation) .permission else .directory,
        }, width);
    }
    if (cmd.unrestricted) {
        try appendCommandField(arena, &rows, .{
            .label = lang.text("Access", "执行权限"),
            .text = lang.text("Outside the OS sandbox", "在系统沙箱外执行"),
            .kind = .permission,
        }, width);
    }
    for (cmd.roots, 0..) |root, i| {
        try appendCommandField(arena, &rows, .{
            .label = if (i == 0) lang.text("Write to", "额外写入") else try lang.print(arena, "Path {d}", "路径 {d}", .{i + 1}),
            .text = root,
            .kind = .permission,
        }, width);
    }
    if (cmd.cwd.len > 0) {
        try appendCommandField(arena, &rows, .{
            .label = lang.text("Directory", "工作目录"),
            .text = try approvalDirectory(arena, cmd, ap.argsSummary()),
            .kind = .directory,
        }, width);
    }
    const start = rows.items.len;
    // Don't spend the only visible command row on blank lines or indentation.
    // Fullscreen preserves the original multiline command.
    const shown = if (max_rows == 0) cmd.text else std.mem.trimStart(u8, cmd.text, " \t\r\n");
    try appendCommandField(arena, &rows, .{ .label = lang.text("Command", "执行命令"), .text = shown, .kind = .command }, width);
    if (cmd.truncated) try rows.append(arena, .{ .kind = .notice, .text = lang.text("… Command preview truncated", "… 命令预览已截断") });
    if (max_rows == 0 or rows.items.len <= max_rows) return rows.items;
    // Keep the command in view even when the directory list fills the panel.
    // Fullscreen uses the same rows without the viewport cap.
    if (max_rows == 1) {
        rows.items[0] = rows.items[start];
        try markPartialCommandRow(arena, &rows.items[0], width);
        return rows.items[0..1];
    }
    const pin = start >= max_rows - 1;
    const cut = max_rows - 1 - @as(usize, @intFromBool(pin));
    if (cut > 0 and rows.items[cut].continued)
        try markPartialCommandRow(arena, &rows.items[cut - 1], width);
    if (pin) {
        rows.items[cut] = rows.items[start];
        if (start + 1 < rows.items.len and rows.items[start + 1].continued)
            try markPartialCommandRow(arena, &rows.items[cut], width);
    }
    rows.items[max_rows - 1] = .{
        .kind = .notice,
        .text = if (cmd.truncated)
            lang.text("… Preview truncated · f full", "… 预览已截断 · f 全屏查看")
        else
            try lang.print(arena, "… {d} more lines · f full", "… 还有 {d} 行 · f 全屏查看", .{rows.items.len - max_rows + 1}),
    };
    return rows.items[0..max_rows];
}

fn markPartialCommandRow(arena: std.mem.Allocator, row: *CommandRow, width: usize) !void {
    row.text = try truncateUtf8ToWidth(arena, try arena.print("{s}…", .{row.text}), width -| command_indent);
}

/// max_rows caps body rows (0 = unlimited).
fn buildApprovalPreviewBlock(
    fa: std.mem.Allocator,
    lang: theme.Language,
    ap: *const PendingApproval,
    pvw: *const diff_mod.Preview,
    split_toggled: bool,
    width: usize,
    max_rows: usize,
) !ApprovalPreviewBlock {
    switch (pvw.*) {
        .diff => |*d| {
            const dd = try fa.create(diff_mod.Diff);
            dd.* = d.*;
            const split = diff_mod.chooseSplit(width, split_toggled);
            const lay = try diff_mod.layoutRows(fa, dd, .{ .split = split, .max_rows = if (max_rows > 1) max_rows - 1 else max_rows });
            const header = try fa.print(Glyph.dot ++ " {s}  +{d} −{d}{s}", .{
                if (d.path.len > 0) d.path else lang.text("(file)", "（文件）"),
                d.added,
                d.removed,
                if (d.new_file) lang.text("  (new file)", "  （新文件）") else "",
            });
            return .{
                .header = header,
                .is_diff = true,
                .path = d.path,
                .added = d.added,
                .removed = d.removed,
                .new_file = d.new_file,
                .split = split,
                .body = .{ .diff = lay },
                .rows = lay.rows.len,
            };
        },
        .command => |cmd| {
            const rows = try commandRows(fa, lang, ap, cmd, width, max_rows);
            return .{ .header = lang.text("Command preview", "命令预览"), .body = .{ .cmd = rows }, .rows = rows.len };
        },
    }
}

fn getOrBuildApprovalPreviewBlock(
    fa: std.mem.Allocator,
    lang: theme.Language,
    ap: *const PendingApproval,
    pv_state: *state_mod.ApprovalPreview,
    pvw: *const diff_mod.Preview,
    width: usize,
    max_rows: usize,
) !ApprovalPreviewBlock {
    const split = switch (pvw.*) {
        .diff => diff_mod.chooseSplit(width, pv_state.split_toggled),
        .command => false,
    };
    if (pv_state.layout_valid and
        pv_state.layout_lang == lang and
        pv_state.layout_split == split and
        pv_state.layout_width == width and
        pv_state.layout_max_rows == max_rows)
    {
        pv_state.layout_hits += 1;
        return .{
            .header = pv_state.layout_header,
            .is_diff = pv_state.layout_is_diff,
            .path = pv_state.layout_path,
            .added = pv_state.layout_added,
            .removed = pv_state.layout_removed,
            .new_file = pv_state.layout_new_file,
            .split = pv_state.layout_split,
            .body = if (pv_state.layout_is_diff)
                .{ .diff = pv_state.layout_diff }
            else
                .{ .cmd = pv_state.layout_cmd },
            .rows = pv_state.layout_rows,
        };
    }

    const base_alloc = pv_state.alloc orelse return buildApprovalPreviewBlock(fa, lang, ap, pvw, pv_state.split_toggled, width, max_rows);
    pv_state.layout_valid = false;
    if (pv_state.layout_arena == null) {
        pv_state.layout_arena = std.heap.ArenaAllocator.init(base_alloc);
    } else {
        _ = pv_state.layout_arena.?.reset(.{ .retain_with_limit = 512 * 1024 });
    }
    const la = pv_state.layout_arena.?.allocator();
    const blk = try buildApprovalPreviewBlock(la, lang, ap, pvw, pv_state.split_toggled, width, max_rows);
    pv_state.layout_lang = lang;
    pv_state.layout_valid = true;
    pv_state.layout_split = split;
    pv_state.layout_width = width;
    pv_state.layout_max_rows = max_rows;
    pv_state.layout_header = blk.header;
    pv_state.layout_is_diff = blk.is_diff;
    pv_state.layout_path = blk.path;
    pv_state.layout_added = blk.added;
    pv_state.layout_removed = blk.removed;
    pv_state.layout_new_file = blk.new_file;
    pv_state.layout_rows = blk.rows;
    switch (blk.body) {
        .diff => |d| pv_state.layout_diff = d,
        .cmd => |c| pv_state.layout_cmd = c,
    }
    return blk;
}

fn drawApprovalPreviewBody(pw: vaxis.Window, lang: theme.Language, tokens: ThemeTokens, b: ApprovalPreviewBlock, scroll: usize, hscroll: usize) void {
    switch (b.body) {
        .diff => |lay| _ = diff_mod.drawWithOptions(pw, tokens, lay, .{
            .lang = lang,
            .scroll = scroll,
            .hscroll = hscroll,
            .show_overflow = true,
        }),
        .cmd => |lines| {
            const st: vaxis.Style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card };
            var y: u16 = 0;
            var i = scroll;
            while (y < pw.height and i < lines.len) : ({
                y += 1;
                i += 1;
            }) {
                const row = pw.child(.{ .y_off = y, .height = 1 });
                row.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = st });
                const line = lines[i];
                const label_st: vaxis.Style = .{
                    .fg = if (line.kind == .permission) tokens.warn else tokens.fg_secondary,
                    .bg = tokens.bg_card,
                    .bold = true,
                };
                if (line.label.len > 0) _ = row.printSegment(.{ .text = line.label, .style = label_st }, .{ .wrap = .none });
                _ = row.printSegment(.{ .text = line.text, .style = if (line.kind == .notice) tokens.mutedStyle(tokens.bg_card) else st }, .{
                    .col_offset = if (line.kind == .notice) 0 else command_indent,
                    .wrap = .none,
                });
            }
        },
    }
}

/// Fullscreen approval preview (`f`): whole area below the top session header; scroll state is clamped here.
fn renderApprovalFullscreen(
    lang: theme.Language,
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    ap: *const PendingApproval,
    pv_state: *state_mod.ApprovalPreview,
    pvw: *const diff_mod.Preview,
    margin_x: u16,
    comp_w: u16,
    top_hdr_rows: u16,
) !void {
    const zh = lang == .zh;
    const h: u16 = win.height -| (top_hdr_rows + 1); // keep the top session header (if visible) and status bar row visible
    if (h < 6) {
        if (h > 0 and comp_w > 0) {
            const tiny_w = win.child(.{ .x_off = @intCast(margin_x), .y_off = @intCast(top_hdr_rows), .width = comp_w, .height = 1 });
            renderTinyTerminalNotice(tiny_w, tokens, lang.text("Approval preview (terminal too short)", "授权预览需要更多行"));
        }
        return;
    }
    const border_fg = if (ap.is_escalation) tokens.err else tokens.warn;
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const mwin = panelWindow(win, tokens, .{
        .x_off = @intCast(margin_x),
        .y_off = @intCast(top_hdr_rows),
        .width = comp_w,
        .height = h,
        .border = .{ .where = .all, .style = .{ .fg = border_fg, .bg = tokens.bg_card }, .glyphs = .single_rounded },
    });
    mwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    const inner_w: usize = mwin.width;
    const b = try getOrBuildApprovalPreviewBlock(fa, lang, ap, pv_state, pvw, inner_w -| 2, 0);
    const body_h: usize = @as(usize, mwin.height) -| 2;
    const max_scroll = b.rows -| body_h;
    pv_state.scroll = @min(pv_state.scroll, max_scroll);
    if (b.body == .diff) {
        const lay = b.body.diff;
        const max_lw = diff_mod.maxLineWidth(lay);
        const vis_w: usize = mwin.width -| 2;
        const g: usize = lay.gutter;
        const pane_w: usize = if (lay.split) (vis_w -| 1) / 2 else vis_w;
        const prefix_w: usize = if (lay.split) g + 5 else (2 * g) + 6;
        const text_vis_w: usize = @max(@as(usize, 4), pane_w -| prefix_w);
        const max_hs = max_lw -| @min(max_lw, text_vis_w);
        pv_state.hscroll = @min(pv_state.hscroll, max_hs);
    }
    const title = if (!b.is_diff)
        try fa.print(" {s} {s}  [{d}-{d}/{d}]", .{ if (ap.is_escalation) "!" else "?", b.header, @min(pv_state.scroll + 1, b.rows), @min(pv_state.scroll + body_h, b.rows), b.rows })
    else if (pv_state.hscroll > 0)
        try fa.print(" ? {s} · {s}  [{d}-{d}/{d} +{d}]", .{
            approvalTool(lang, ap.toolName()),
            b.header,
            @min(pv_state.scroll + 1, b.rows),
            @min(pv_state.scroll + body_h, b.rows),
            b.rows,
            pv_state.hscroll,
        })
    else
        try fa.print(" ? {s} · {s}  [{d}-{d}/{d}]", .{
            approvalTool(lang, ap.toolName()),
            b.header,
            @min(pv_state.scroll + 1, b.rows),
            @min(pv_state.scroll + body_h, b.rows),
            b.rows,
        });
    const hdr_win = mwin.child(.{ .x_off = 0, .y_off = 0, .width = mwin.width, .height = 1 });
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = border_fg, .bg = hdr_bg } });
    _ = hdr_win.printSegment(.{
        .text = try truncateUtf8ToWidth(fa, title, inner_w),
        .style = .{ .fg = border_fg, .bg = hdr_bg, .bold = true },
    }, .{});
    const body = mwin.child(.{ .x_off = 1, .y_off = 1, .width = mwin.width -| 2, .height = @intCast(body_h) });
    drawApprovalPreviewBody(body, lang, tokens, b, pv_state.scroll, pv_state.hscroll);
    const foot_win = mwin.child(.{ .x_off = 0, .y_off = @intCast(mwin.height - 1), .width = mwin.width, .height = 1 });
    foot_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = hdr_bg } });
    // Fullscreen consumes decision keys. Return to the approval panel before deciding.
    const full_hint = if (ap.submit_state == .submitting)
        (if (zh) "正在提交决定…" else "Submitting decision… · please wait")
    else if (ap.submit_state == .failed)
        (if (zh) "提交失败，按 Esc 返回重试" else "Esc back · submit failed, retry in panel")
    else if (!b.is_diff)
        lang.text("f/Esc back · ↑↓ scroll · Home/End jump", "f/Esc 返回 · ↑↓ 滚动 · Home/End 跳转")
    else if (inner_w >= 64)
        (if (zh) "f/Esc 返回 · ↑↓ 滚动 · ←→ 平移 · t 布局 · Home/End 跳转" else "f/Esc back · ↑↓ scroll · ←→ pan · t layout · Home/End jump")
    else
        (if (zh) "f/Esc 返回 · ↑↓ 滚动 · ←→ 平移 · t 布局" else "f/Esc back · ↑↓ scroll · ←→ pan · t layout");
    const hint_shown = try truncateUtf8ToWidth(fa, full_hint, @max(@as(usize, 4), inner_w -| 2));
    renderKeycapHintLine(foot_win, 0, 1, @intCast(inner_w -| 1), hint_shown, tokens, hdr_bg);
}

/// state is borrowed_in_cb and owns the pending question.
pub fn renderQuestionPanel(
    state: *TuiAppState,
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    margin_x: u16,
    available_width: u16,
    top_hdr_rows: u16,
    composer_chrome_from_bottom: u16,
) !void {
    const pq = &state.pending_question.?;
    const zh = state.language() == .zh;
    const comp_w = if (state.focus_layout) modalWidth(available_width, Layout.settings_width) else available_width;
    const avail_h: u16 = win.height -| (top_hdr_rows + composer_chrome_from_bottom);
    if (comp_w < 20 or avail_h < 7) {
        if (avail_h > 0 and comp_w > 0) {
            const tiny_w = win.child(.{ .x_off = @intCast(margin_x), .y_off = @intCast(top_hdr_rows), .width = comp_w, .height = 1 });
            renderTinyTerminalNotice(tiny_w, tokens, (if (zh) "等待回答，请放大至 20×12" else "Question pending (resize terminal >= 20x12)"));
        }
        return;
    }
    const inner_w: usize = @max(@as(usize, 12), @as(usize, comp_w) -| 4);
    const has_source: usize = @intFromBool(pq.has_session_id or pq.role().len > 0);
    const q_lines = try wrapTextToWidth(fa, pq.questionText(), inner_w);
    const desired_h: usize = 2 + 2 + has_source + q_lines.len + 1 + pq.options.items.len + 1 + 2;
    const ph: u16 = @intCast(@min(desired_h, avail_h));
    const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const mwin = if (state.focus_layout) modalWindow(win, tokens, state, comp_w, ph) else panelWindow(win, tokens, .{
        .x_off = @intCast(margin_x),
        .y_off = py,
        .width = comp_w,
        .height = ph,
        .border = .{ .where = .all, .style = .{ .fg = tokens.border_focus, .bg = tokens.bg_card }, .glyphs = .single_rounded },
    });
    mwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    const row_w: usize = @max(@as(usize, 12), @as(usize, mwin.width));
    const body_limit: u16 = mwin.height -| 2;

    if (!tokens.workbench and mwin.height >= 4) {
        try renderHairlineDivider(fa, mwin, 1, tokens.border, tokens.bg_card);
        try renderHairlineDivider(fa, mwin, @intCast(mwin.height - 2), tokens.border, tokens.bg_card);
    }

    var cur_row: u16 = 2;
    if (has_source == 1 and cur_row < body_limit) {
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_muted, .bg = tokens.bg_card };
        const src_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.accent_alt, .bg = tokens.bg_card, .bold = true };
        var col: u16 = 0;
        printSegAdv(mwin, if (zh) "  代理    " else "  Agent:  ", lbl_st, cur_row, &col, @intCast(row_w));
        const role_str = if (pq.role().len > 0) pq.role() else "subagent";
        const src_txt = if (pq.has_session_id)
            try fa.print("[{s}] {s}", .{ role_str, pq.sessionId() })
        else
            try fa.print("[{s}]", .{role_str});
        printSegAdv(mwin, try truncateUtf8ToWidth(fa, src_txt, row_w -| col), src_st, cur_row, &col, @intCast(row_w));
        cur_row += 1;
    }
    const total_opts = pq.options.items.len;
    // Reserve rows for >= 1 option (when options exist) + Other row so question text cannot starve options/Other
    const min_opt_rows: usize = (if (total_opts > 0) @as(usize, 1) else 0) + 1;
    const max_q_rows: usize = @max(@as(usize, 1), @as(usize, body_limit -| cur_row) -| (min_opt_rows + 1));
    const q_shown_len: usize = @min(q_lines.len, max_q_rows);
    for (q_lines[0..q_shown_len]) |ql| {
        if (cur_row >= body_limit) break;
        const ql_txt = try truncateUtf8ToWidth(fa, try fa.print("  {s}", .{ql}), row_w);
        _ = mwin.printSegment(.{
            .text = ql_txt,
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true },
        }, .{ .row_offset = cur_row });
        cur_row += 1;
    }
    if (cur_row + min_opt_rows < body_limit) cur_row += 1;

    const rem_rows: usize = body_limit -| cur_row;
    const show_other_row = rem_rows >= 1;
    const opt_vis_rows: usize = if (show_other_row and total_opts > 0) @max(@as(usize, 1), rem_rows - 1) else rem_rows;
    if (total_opts > 0 and opt_vis_rows > 0) {
        pq.vp.total_items = total_opts;
        pq.vp.selected = @min(pq.selected_idx, total_opts - 1);
        pq.vp.ensureVisible(opt_vis_rows);
    } else {
        pq.vp.total_items = 0;
        pq.vp.scroll_offset = 0;
    }

    const hdr_win = mwin.child(.{ .x_off = 0, .y_off = 0, .width = mwin.width, .height = 1 });
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg } });
    const q_total = 1 + state.interaction_queue.items.len;
    const q_badge: []const u8 = if (q_total > 1)
        (if (zh) try fa.print(" 队列 1/{d}", .{q_total}) else try fa.print(" [1/{d} queued]", .{q_total}))
    else
        "";
    const q_badge_w = hdr_win.gwidth(q_badge);
    const q_hdr_txt = if (total_opts > opt_vis_rows and opt_vis_rows > 0)
        try fa.print("{s}  [{d}-{d}/{d}]", .{
            if (pq.multi_select) (if (zh) " ? 等待回答（多选）" else " ? Question (multi-select)") else (if (zh) " ? 等待回答" else " ? Question"),
            pq.vp.scroll_offset + 1,
            @min(pq.vp.scroll_offset + opt_vis_rows, total_opts),
            total_opts,
        })
    else if (pq.multi_select)
        (if (zh) " ? 等待回答（多选）" else " ? Question (multi-select)")
    else
        (if (zh) " ? 等待回答" else " ? Question");
    _ = hdr_win.printSegment(.{
        .text = try truncateUtf8ToWidth(fa, q_hdr_txt, row_w -| (q_badge_w + 1)),
        .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true },
    }, .{ .row_offset = 0 });
    if (q_badge.len > 0 and hdr_win.width > q_badge_w + 2) {
        _ = hdr_win.printSegment(.{
            .text = q_badge,
            .style = .{ .fg = tokens.accent, .bg = hdr_bg, .bold = true },
        }, .{ .row_offset = 0, .col_offset = hdr_win.width -| q_badge_w });
    }

    var drawn_opts: usize = 0;
    while (drawn_opts < opt_vis_rows and pq.vp.scroll_offset + drawn_opts < total_opts and cur_row < body_limit) : (drawn_opts += 1) {
        const idx = pq.vp.scroll_offset + drawn_opts;
        state.bindHit(mwin, cur_row, 0, mwin.width, .{ .kind = .question, .index = idx, .key = 0, .request = std.hash.Wyhash.hash(0, pq.questionId()) });
        const opt = pq.options.items[idx];
        const is_sel = (idx == pq.selected_idx);
        const is_checked = if (pq.multi_select)
            pq.isOptionChecked(idx)
        else
            is_sel;
        const glyph: []const u8 = if (pq.multi_select)
            (if (is_checked) "[x]" else "[ ]")
        else
            (if (is_checked) "(●)" else "(○)");
        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const qst: vaxis.Style = if (is_sel)
            tokens.selectionStyle()
        else
            tokens.cardStyle();
        const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
        rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = qst });
        var col: u16 = 0;
        const max_c: u16 = @intCast(row_w);
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) qst else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        const glyph_st: vaxis.Style = if (tokens.mode == .no_color) qst else .{ .fg = if (is_checked) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_checked };
        printSegAdv(rwin, Glyph.selection(is_sel), ptr_st, 0, &col, max_c);
        printSegAdv(rwin, glyph, glyph_st, 0, &col, max_c);
        printSegAdv(rwin, " ", qst, 0, &col, max_c);
        printSegAdv(rwin, try truncateUtf8ToWidth(fa, opt, max_c -| col), qst, 0, &col, max_c);
        cur_row += 1;
    }

    if (cur_row < body_limit) {
        state.bindHit(mwin, cur_row, 0, mwin.width, .{ .kind = .question, .index = pq.options.items.len, .key = 0, .request = std.hash.Wyhash.hash(0, pq.questionId()) });
        const is_other_sel = (pq.selected_idx >= pq.options.items.len);
        const other_s = if (pq.other_active)
            if (zh) try fa.print(" " ++ Glyph.cursor ++ " 其他  [{s}|]", .{pq.otherText()}) else try fa.print(" " ++ Glyph.cursor ++ " Other: [{s}|]", .{pq.otherText()})
        else if (zh) try fa.print(" {s} 其他（自行输入）", .{if (is_other_sel) Glyph.cursor else " "}) else try fa.print(" {s} Other... (custom answer)", .{if (is_other_sel) Glyph.cursor else " "});
        const ost: vaxis.Style = if (pq.other_active)
            .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true }
        else if (is_other_sel)
            tokens.selectionStyle()
        else
            tokens.cardStyle();
        const owin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
        owin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = ost });
        _ = owin.printSegment(.{
            .text = if (pq.other_active) try chrome.tailTruncate(fa, other_s, row_w) else try truncateUtf8ToWidth(fa, other_s, row_w),
            .style = ost,
        }, .{});
    }

    if (mwin.height >= 4) {
        const hint = if (pq.submit_state == .submitting)
            (if (zh) "正在提交回答…" else "Submitting answer… · please wait")
        else if (pq.submit_state == .failed)
            (if (zh) "提交失败，按 Enter 重试或 Esc 返回" else "Submit failed · Retry (Enter) or Esc")
        else if (pq.other_active)
            (if (zh) "输入回答 · Enter 提交 · Esc 返回" else "Type custom answer · Enter submit · Esc back")
        else if (pq.multi_select)
            (if (zh) "↑↓ 选择 · 空格切换 · Enter 提交 · Esc 取消" else "↑/↓ select · Space toggle · Enter submit · Esc cancel")
        else
            (if (zh) "↑↓ 选择 · Enter 确认 · Esc 取消" else "↑/↓ select · Enter confirm · Esc cancel");
        const foot_win = mwin.child(.{ .x_off = 0, .y_off = @intCast(mwin.height - 1), .width = mwin.width, .height = 1 });
        foot_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = if (pq.submit_state == .failed) tokens.err else tokens.fg_muted, .bg = hdr_bg } });
        const hint_shown = try truncateUtf8ToWidth(fa, hint, @max(@as(usize, 4), row_w -| 2));
        bindFooter(state, foot_win, 0, 1, hint_shown, .{ .kind = .question, .key = 0, .request = std.hash.Wyhash.hash(0, pq.questionId()) });
        renderKeycapHintLine(foot_win, 0, 1, @intCast(row_w -| 1), hint_shown, tokens, hdr_bg);
    }
}

fn flattenSingleLine(fa: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var prev_space = false;
    for (raw) |b| {
        if (b == '\n' or b == '\r' or b == '\t' or b == ' ') {
            if (!prev_space and out.items.len > 0) {
                try out.append(fa, ' ');
                prev_space = true;
            }
        } else if (b < 0x20 or b == 0x7F) {
            continue;
        } else {
            try out.append(fa, b);
            prev_space = false;
        }
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

fn drawRewindScope(fa: std.mem.Allocator, win: vaxis.Window, t: ThemeTokens, state: *TuiAppState) !void {
    const target = state.rewind_turns.items[state.rewind_vp.selected];
    const p = &state.restore_preview;
    const accent: vaxis.Style = .{ .fg = t.accent, .bg = t.bg_card, .bold = true };
    const warn: vaxis.Style = .{ .fg = t.warn, .bg = t.bg_card };
    const width = win.width;
    const footer = win.height -| 1;
    const files = state.rewind_scope != 0;
    const blocked = files and (!p.ready or p.conflict);
    const labels = [_][]const u8{ state.language().text("Chat only", "仅对话"), state.language().text("Files only", "仅文件"), state.language().text("Chat + files", "对话和文件") };
    const meanings = [_][]const u8{ state.language().text("Rewind chat, keep files", "回退对话，保留当前文件"), state.language().text("Keep chat, restore files", "对话不变，恢复文件"), state.language().text("Restore chat and files", "同时恢复对话与文件") };
    const header = try state.language().print(fa, "{s} · Before turn {d}", "{s} · 回到第 {d} 轮之前", .{ if (state.rewind_confirm) state.language().text("Confirm rewind", "确认回退") else state.language().text("Rewind", "回退"), target.turn_idx +| 1 });
    try drawField(fa, win, 0, 1, width - 5, header, accent);
    try drawField(fa, win, 0, width - 4, width, try fa.print("{d}/3", .{state.rewind_scope + 1}), t.cardStyle());
    const summary = if (!p.ready) (if (state.req_restore_preview != null) state.language().text("Checking files…", "正在核对文件…") else state.language().text("No snapshot · r Recheck", "快照不可用，按 r 重新检查")) else try state.language().print(fa, "{s}  ·  {d} files  ·  {s}", "{s}  ·  {d} 个文件  ·  {s}", .{ std.mem.sliceTo(&p.path, 0), p.count, if (p.conflict) state.language().text("External changes", "有外部修改") else state.language().text("In sync", "版本一致") });
    if (footer >= 6) try drawField(fa, win, 1, 1, width, summary, if (p.conflict) warn else t.cardStyle());
    const y: u16 = if (footer >= 8) 3 else if (footer >= 6) 2 else 1;
    for (labels, 0..) |label, i| {
        const sel = i == state.rewind_scope;
        const row = y + @as(u16, @intCast(i));
        if (row >= footer) break;
        const r = win.child(.{ .x_off = 0, .y_off = @intCast(row), .width = width, .height = 1 });
        if (!state.rewind_confirm) state.bindHit(r, 0, 0, width, .{ .kind = .rewind, .index = i, .key = 0, .request = @backingInt(state.rewind_step) });
        const bg = if (sel) t.selection_bg else t.bg_card;
        const style: vaxis.Style = if (sel) t.selectionStyle() else t.cardStyle();
        r.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
        try drawField(fa, r, 0, 1, 16, try fa.print("{s} {s}", .{ if (sel) Glyph.cursor else " ", label }), if (sel) .{ .fg = t.accent, .bg = bg, .bold = true } else style);
        if (width > 32) try drawField(fa, r, 0, if (width >= 60) 21 else 16, width - 8, meanings[i], style);
        if (i > 0 and p.ready and p.conflict) try drawField(fa, r, 0, width - 7, width, state.language().text("Clash", "有冲突"), .{ .fg = t.warn, .bg = bg });
    }
    if (files and p.ready and footer >= 10) {
        for ([_]bool{ false, true }, 0..) |add, i| {
            const r = win.child(.{ .x_off = 0, .y_off = @intCast(7 + i), .width = width, .height = 1 });
            const st: vaxis.Style = .{ .fg = if (add) t.ok else t.err, .bg = if (add) t.bg_diff_add else t.bg_diff_del };
            r.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = st });
            try drawField(fa, r, 0, 1, width, try fa.print("{d:>4}  {s}  {s}", .{ p.line, if (add) "+" else "-", std.mem.sliceTo(if (add) &p.after else &p.before, 0) }), st);
        }
    }
    if (footer > y + 3) try drawField(fa, win, footer - 1, 1, width, if (blocked) state.language().text("Cannot overwrite. Select chat only or press r to recheck.", "不能覆盖。可选择「仅对话」，或按 r 重新检查。") else if (state.rewind_confirm) meanings[state.rewind_scope] else if (!files and p.conflict and p.ready) state.language().text("External changes will be kept.", "将保留外部修改。") else "", warn);
    const footer_text = if (blocked) state.language().text("Esc Back   r Recheck", "Esc 返回   r 重新检查") else if (state.rewind_confirm) state.language().text("Enter Confirm   Esc Cancel", "Enter 确认回退   Esc 取消") else state.language().text("↑↓ Select   Enter Continue   Esc Back", "↑↓ 选择   Enter 继续   Esc 返回");
    try drawField(fa, win, footer, 1, width, footer_text, t.cardStyle());
    bindFooter(state, win, footer, 1, footer_text, .{ .kind = .rewind, .key = 0, .request = @backingInt(state.rewind_step) });
}

pub fn renderRewindPanel(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    state: *TuiAppState,
    margin_x: u16,
    comp_w: u16,
    top_hdr_rows: u16,
    composer_chrome_from_bottom: u16,
) !void {
    const avail_h: u16 = win.height -| (top_hdr_rows + composer_chrome_from_bottom);
    if (comp_w < 20 or avail_h < 7) return;

    const max_vis: usize = @min(Layout.slash_popup_max_rows, @as(usize, avail_h -| 6));
    const body_rows_desired: usize = switch (state.rewind_step) {
        .pick_turn => @max(@as(usize, 1), @min(state.rewind_turns.items.len, @max(@as(usize, 1), max_vis))),
        .pick_mode => 4,
        .confirm_chat => 3,
    };
    const desired_h: usize = if (state.focus_layout) Layout.focus_panel_height else Layout.panel_border_rows + 4 + body_rows_desired;
    const ph: u16 = @intCast(@min(desired_h, avail_h));
    const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);

    const chat_target = if (state.rewind_step == .confirm_chat and state.rewind_vp.selected < state.rewind_turns.items.len)
        state.rewind_turns.items[state.rewind_vp.selected].turn_idx
    else
        0;
    const border_fg = if (state.rewind_step == .confirm_chat) tokens.warn else tokens.border_focus;
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const mwin = panelWindow(win, tokens, .{
        .x_off = @intCast(margin_x),
        .y_off = py,
        .width = comp_w,
        .height = ph,
        .border = .{ .where = .all, .style = .{ .fg = border_fg, .bg = tokens.bg_card }, .glyphs = .single_rounded },
    });
    mwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    const inner_w: usize = @max(@as(usize, 12), @as(usize, mwin.width));
    const body_top: u16 = if (mwin.height >= 4) 2 else 1;
    const body_limit: u16 = mwin.height -| 2;

    if (state.focus_layout and state.rewind_step == .pick_mode and state.rewind_vp.selected < state.rewind_turns.items.len)
        return drawRewindScope(fa, mwin, tokens, state);
    const hdr_win = mwin.child(.{ .x_off = 0, .y_off = 0, .width = mwin.width, .height = 1 });
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = border_fg, .bg = hdr_bg } });
    if (state.rewind_step == .pick_turn) {
        _ = hdr_win.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, (state.language().text(" " ++ Glyph.rewind ++ " Rewind", " " ++ Glyph.rewind ++ " 回退")), inner_w),
            .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true },
        }, .{ .row_offset = 0 });
        if (state.rewind_turns.items.len > 0) {
            try renderPopupCounterBadge(fa, win, margin_x, comp_w, py, state.rewind_vp.selected, state.rewind_turns.items.len, tokens);
        }
    } else if (state.rewind_step == .confirm_chat) {
        _ = hdr_win.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, if (chat_target == 0) state.language().text(" " ++ Glyph.rewind ++ " Rewind · Clear all turns", " " ++ Glyph.rewind ++ " 回退 · 清空所有轮次") else state.language().text(" " ++ Glyph.rewind ++ " Confirm rewind", " " ++ Glyph.rewind ++ " 确认回退"), inner_w),
            .style = .{ .fg = tokens.warn, .bg = hdr_bg, .bold = true },
        }, .{ .row_offset = 0 });
    } else {
        const hdr_txt: []const u8 = if (state.rewind_turns.items.len > 0) blk: {
            const sel = @min(state.rewind_vp.selected, state.rewind_turns.items.len - 1);
            break :blk try fa.print(" " ++ Glyph.rewind ++ " Rewind · Turn {d}", .{state.rewind_turns.items[sel].turn_idx});
        } else (state.language().text(" " ++ Glyph.rewind ++ " Rewind", " " ++ Glyph.rewind ++ " 回退"));
        _ = hdr_win.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, hdr_txt, inner_w),
            .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true },
        }, .{ .row_offset = 0 });
    }

    if (!tokens.workbench and mwin.height >= 4) {
        try renderHairlineDivider(fa, mwin, 1, tokens.border, tokens.bg_card);
        try renderHairlineDivider(fa, mwin, @intCast(mwin.height - 2), tokens.border, tokens.bg_card);
    }

    var max_active_turn: u32 = 0;
    var active_turn_count: usize = 0;
    for (state.rewind_turns.items) |it| {
        if (it.kind == .turn and it.turn_idx > 0) {
            active_turn_count += 1;
            if (it.turn_idx > max_active_turn) max_active_turn = it.turn_idx;
        }
    }

    const vis_rows: usize = if (body_limit > body_top) @as(usize, body_limit - body_top) else 1;
    if (state.rewind_step == .pick_turn) {
        if (state.rewind_turns.items.len == 0) {
            const empty_msg = if (state.req_session_turns != null)
                (state.language().text("  Loading turn checkpoints…", "  正在加载回退点…"))
            else
                (state.language().text("  No turn checkpoints available", "  暂无回退点"));
            _ = mwin.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, empty_msg, inner_w),
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
            }, .{ .row_offset = body_top });
        } else {
            state.rewind_vp.total_items = state.rewind_turns.items.len;
            state.rewind_vp.ensureVisible(vis_rows);
            var r: usize = 0;
            while (r < vis_rows and state.rewind_vp.scroll_offset + r < state.rewind_turns.items.len) : (r += 1) {
                const idx = state.rewind_vp.scroll_offset + r;
                const t = state.rewind_turns.items[idx];
                const is_sel = (idx == state.rewind_vp.selected);
                const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
                const row_st: vaxis.Style = if (is_sel)
                    tokens.selectionStyle()
                else
                    tokens.cardStyle();
                const draw_y: u16 = body_top + @as(u16, @intCast(r));
                const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(draw_y), .width = mwin.width, .height = 1 });
                rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

                state.bindHit(rwin, 0, 0, rwin.width, .{ .kind = .rewind, .index = idx, .key = 0, .request = @backingInt(state.rewind_step) });
                const marker = if (is_sel) Glyph.cursor else " ";
                const flat = try flattenSingleLine(fa, t.prompt);
                const left_raw: []const u8 = switch (t.kind) {
                    .restore_branch => if (flat.len > 0)
                        if (state.language() == .zh) try fa.print(" {s} " ++ Glyph.restore ++ " 恢复版本 {d}（{d} 轮） · {s}", .{ marker, t.branch_generation, t.turn_count, flat }) else try fa.print(" {s} " ++ Glyph.restore ++ " Restore gen {d} ({d} turns) · {s}", .{ marker, t.branch_generation, t.turn_count, flat })
                    else if (state.language() == .zh) try fa.print(" {s} " ++ Glyph.restore ++ " 恢复版本 {d}（{d} 轮）", .{ marker, t.branch_generation, t.turn_count }) else try fa.print(" {s} " ++ Glyph.restore ++ " Restore gen {d} ({d} turns)", .{ marker, t.branch_generation, t.turn_count }),
                    .turn => if (t.turn_idx == 0)
                        if (state.language() == .zh) try fa.print(" {s} 回到开始 · 清空所有轮次", .{marker}) else try fa.print(" {s} Turn 0 · Clear all turns (start)", .{marker})
                    else if (t.turn_idx == max_active_turn and max_active_turn > 0)
                        (if (flat.len > 0)
                            if (state.language() == .zh) try fa.print(" {s} 第 {d} 轮（当前） · {s}", .{ marker, t.turn_idx, flat }) else try fa.print(" {s} Turn {d} (current) · {s}", .{ marker, t.turn_idx, flat })
                        else if (state.language() == .zh) try fa.print(" {s} 第 {d} 轮（当前）", .{ marker, t.turn_idx }) else try fa.print(" {s} Turn {d} (current)", .{ marker, t.turn_idx }))
                    else if (flat.len > 0)
                        if (state.language() == .zh) try fa.print(" {s} 第 {d} 轮（保留到第 {d} 轮） · {s}", .{ marker, t.turn_idx, t.turn_idx, flat }) else try fa.print(" {s} Turn {d} (keep through #{d}) · {s}", .{ marker, t.turn_idx, t.turn_idx, flat })
                    else if (state.language() == .zh) try fa.print(" {s} 第 {d} 轮（保留到第 {d} 轮）", .{ marker, t.turn_idx, t.turn_idx }) else try fa.print(" {s} Turn {d} (keep through #{d})", .{ marker, t.turn_idx, t.turn_idx }),
                };

                const badge_opt: ?[]const u8 = if (t.kind == .restore_branch)
                    "restore"
                else if (t.edited_files_after > 0)
                    (if (t.edited_files_after == 1)
                        (state.language().text("1 file", "1 个文件"))
                    else if (state.language() == .zh) try fa.print("{d} 个文件", .{t.edited_files_after}) else try fa.print("{d} files", .{t.edited_files_after}))
                else
                    null;

                if (badge_opt) |badge| {
                    const badge_w = utf8DisplayWidth(badge);
                    const reserve_r = badge_w + 1;
                    const left_budget: usize = if (inner_w > reserve_r + 2) inner_w - (reserve_r + 2) else @max(@as(usize, 4), inner_w / 2);
                    const left_line = try truncateUtf8ToWidth(fa, left_raw, left_budget);
                    _ = rwin.printSegment(.{ .text = left_line, .style = row_st }, .{ .col_offset = 0 });
                    if (inner_w > reserve_r + 1) {
                        const badge_col: u16 = @intCast(inner_w - reserve_r);
                        const badge_fg = if (t.kind == .restore_branch) tokens.ok else tokens.warn;
                        const badge_bg = if (is_sel) row_bg else if (t.kind == .restore_branch) tokens.bg_ok_soft else tokens.bg_warn_soft;
                        const badge_st: vaxis.Style = if (tokens.mode == .no_color)
                            row_st
                        else
                            .{ .fg = badge_fg, .bg = badge_bg, .bold = true };
                        _ = rwin.printSegment(.{ .text = badge, .style = badge_st }, .{ .col_offset = badge_col });
                    }
                } else {
                    const left_line = try truncateUtf8ToWidth(fa, left_raw, inner_w);
                    _ = rwin.printSegment(.{ .text = left_line, .style = row_st }, .{ .col_offset = 0 });
                }
            }
        }
    } else if (state.rewind_step == .confirm_chat) {
        if (body_top < body_limit) {
            const msg1 = if (chat_target > 0) try state.language().print(fa, "  Rewind chat to turn {d}? Files stay unchanged.", "  回退对话到第 {d} 轮？当前文件不变。", .{chat_target}) else try state.language().print(fa, "  Discard all {d} active turn(s) and clear the timeline?", "  确认清空当前对话的全部 {d} 轮消息？", .{active_turn_count});
            _ = mwin.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, msg1, inner_w),
                .style = .{ .fg = tokens.warn, .bg = tokens.bg_card, .bold = true },
            }, .{ .row_offset = body_top });
        }
        if (body_top + 1 < body_limit) {
            _ = mwin.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, state.language().text("  Previous turns stay in WAL and can be restored anytime via /rewind.", "  可通过 /rewind 恢复之前的对话。"), inner_w),
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
            }, .{ .row_offset = body_top + 1 });
        }
    } else if (state.rewind_turns.items.len > 0) {
        const sel = @min(state.rewind_vp.selected, state.rewind_turns.items.len - 1);
        const target = state.rewind_turns.items[sel];
        var cur_row: u16 = body_top;
        if (cur_row < body_limit) {
            const flat = try flattenSingleLine(fa, target.prompt);
            const target_line = if (target.turn_idx == 0)
                "  Target: Turn 0 · Clear all turns (start)"
            else if (flat.len > 0)
                try fa.print("  Target: Turn {d} · {s}", .{ target.turn_idx, flat })
            else
                try fa.print("  Target: Turn {d}", .{target.turn_idx});
            _ = mwin.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, target_line, inner_w),
                .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true },
            }, .{ .row_offset = cur_row });
            cur_row += 1;
        }
        if (cur_row + 2 < body_limit) cur_row += 1;

        const mode_opts = [2][]const u8{
            "[1] Conversation only",
            try fa.print("[2] Conversation + restore files ({d})", .{target.edited_files_after}),
        };
        for (mode_opts, 0..) |lbl, idx| {
            if (cur_row >= body_limit) break;
            const is_sel = (idx == @as(usize, @intFromBool(state.rewind_restore_files)));
            const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
            const row_st: vaxis.Style = if (is_sel)
                tokens.selectionStyle()
            else
                tokens.cardStyle();
            const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
            rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });
            var col: u16 = 0;
            const max_c: u16 = @intCast(inner_w);
            const ptr_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
            printSegAdv(rwin, Glyph.selection(is_sel), ptr_st, 0, &col, max_c);
            const key_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.accent_alt, .bg = row_bg, .bold = true };
            printSegAdv(rwin, lbl[0..3], key_st, 0, &col, max_c);
            printSegAdv(rwin, try truncateUtf8ToWidth(fa, lbl[3..], max_c -| col), row_st, 0, &col, max_c);
            cur_row += 1;
        }
    }

    if (mwin.height >= 4) {
        const hint = switch (state.rewind_step) {
            .pick_turn => state.language().text("↑/↓ select · Enter choose · Esc close", "↑↓ 选择 · Enter 继续 · Esc 关闭"),
            .pick_mode => "↑/↓ toggle · 1/2/Enter confirm · Esc back",
            .confirm_chat => if (chat_target == 0) state.language().text("Enter/y confirm clear · Esc/n back", "Enter 确认清空 · Esc 返回") else state.language().text("Enter Confirm   Esc Back", "Enter 确认回退   Esc 返回"),
        };
        const foot_win = mwin.child(.{ .x_off = 0, .y_off = @intCast(mwin.height - 1), .width = mwin.width, .height = 1 });
        foot_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = hdr_bg } });
        const hint_shown = try truncateUtf8ToWidth(fa, hint, @max(@as(usize, 4), inner_w -| 2));
        bindFooter(state, foot_win, 0, 1, hint_shown, .{ .kind = .rewind, .key = 0, .request = @backingInt(state.rewind_step) });
        renderKeycapHintLine(foot_win, 0, 1, @intCast(inner_w -| 1), hint_shown, tokens, hdr_bg);
    }
}

pub fn renderAgentsModal(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    state: *TuiAppState,
    margin_x: u16,
    comp_w: u16,
    top_hdr_rows: u16,
    composer_chrome_from_bottom: u16,
) !void {
    const avail_h: u16 = win.height -| (top_hdr_rows + composer_chrome_from_bottom);
    if (comp_w < 20 or avail_h < 6) return;

    const total_items: usize = 1 + state.subagents.items.len;
    state.agents_vp.total_items = total_items;
    if (state.agents_vp.selected >= total_items) state.agents_vp.selected = total_items - 1;

    const max_vis: usize = @min(Layout.slash_popup_max_rows, @as(usize, avail_h -| 6));
    const desired_vis: usize = @max(@as(usize, 1), @min(total_items, max_vis));
    const desired_h: usize = if (state.focus_layout) Layout.focus_panel_height else Layout.panel_border_rows + 4 + desired_vis;
    const ph: u16 = @intCast(@min(desired_h, avail_h));
    const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const mwin = panelWindow(win, tokens, .{
        .x_off = @intCast(margin_x),
        .y_off = py,
        .width = comp_w,
        .height = ph,
        .border = .{ .where = .all, .style = .{ .fg = tokens.border_focus, .bg = tokens.bg_card }, .glyphs = .single_rounded },
    });
    mwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    const inner_w: usize = @max(@as(usize, 12), @as(usize, mwin.width));
    const body_top: u16 = if (mwin.height >= 4) 2 else 1;
    const body_limit: u16 = mwin.height -| 2;
    const vis_rows: usize = @max(@as(usize, 1), @min(total_items, @as(usize, body_limit -| body_top)));
    state.agents_vp.ensureVisible(vis_rows);

    const hdr_win = mwin.child(.{ .x_off = 0, .y_off = 0, .width = mwin.width, .height = 1 });
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.border_focus, .bg = hdr_bg } });
    const title = state.language().text("   Agents · Session Tree", "   代理会话树");
    _ = hdr_win.printSegment(.{
        .text = try truncateUtf8ToWidth(fa, title, inner_w),
        .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true },
    }, .{ .row_offset = 0 });
    try renderPopupCounterBadge(fa, win, margin_x, comp_w, py, state.agents_vp.selected, total_items, tokens);

    if (!tokens.workbench and mwin.height >= 4) {
        try renderHairlineDivider(fa, mwin, 1, tokens.border, tokens.bg_card);
        try renderHairlineDivider(fa, mwin, @intCast(mwin.height - 2), tokens.border, tokens.bg_card);
    }

    var r: usize = 0;
    while (r < vis_rows and state.agents_vp.scroll_offset + r < total_items) : (r += 1) {
        const draw_y: u16 = body_top + @as(u16, @intCast(r));
        if (draw_y >= body_limit) break;
        const idx = state.agents_vp.scroll_offset + r;
        const is_sel = (idx == state.agents_vp.selected);
        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const row_st: vaxis.Style = if (is_sel)
            tokens.selectionStyle()
        else
            tokens.cardStyle();
        const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(draw_y), .width = mwin.width, .height = 1 });
        rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

        const marker = Glyph.selection(is_sel);
        if (idx == 0) {
            const root_tag = if (!state.child_view.active)
                state.language().text("active", "当前")
            else
                state.language().text("return", "返回");
            const root_line = if (state.root_session_id_len > 0)
                try fa.print("{s}root ({s})  [{s}]", .{ marker, state.rootSessionId(), root_tag })
            else
                try fa.print("{s}root  [{s}]", .{ marker, root_tag });
            _ = rwin.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, root_line, inner_w),
                .style = if (is_sel) row_st else .{ .fg = tokens.accent, .bg = row_bg, .bold = !state.child_view.active },
            }, .{ .col_offset = 0 });
        } else {
            const sub_idx = idx - 1;
            const sub = state.subagents.items[sub_idx];
            const branch = if (sub_idx + 1 == state.subagents.items.len) "└─" else "├─";
            const g = state.agentMark(sub.status);
            const role_s = if (sub.role.len > 0) sub.role else "subagent";
            const viewing = state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sub.session_id);
            const badge = if (viewing) state.language().text("viewing", "查看中") else sub.status.shortLabel();
            const badge_w = utf8DisplayWidth(badge);
            const reserve_r = badge_w + 2;
            const desc = if (sub.objective.len > 0) sub.objective else if (sub.summary.len > 0) sub.summary else sub.session_id;
            const left_raw = if (sub.steps > 0)
                try fa.print("{s}{s} {s} [{s}] {s} · {d}s · {s}", .{ marker, branch, g, role_s, sub.session_id, sub.steps, desc })
            else
                try fa.print("{s}{s} {s} [{s}] {s} · {s}", .{ marker, branch, g, role_s, sub.session_id, desc });
            const left_budget = if (inner_w > reserve_r + 2) inner_w - (reserve_r + 2) else @max(@as(usize, 4), inner_w / 2);
            _ = rwin.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, left_raw, left_budget),
                .style = row_st,
            }, .{ .col_offset = 0 });
            if (inner_w > reserve_r + 1) {
                const bcol: u16 = @intCast(inner_w - reserve_r);
                const bfg: vaxis.Color = switch (sub.status) {
                    .spawned, .running, .waiting => tokens.accent,
                    .completed => tokens.ok,
                    .failed => tokens.err,
                    .interrupted, .needs_reconciliation => tokens.warn,
                };
                _ = rwin.printSegment(.{
                    .text = badge,
                    .style = if (tokens.mode == .no_color) row_st else .{ .fg = bfg, .bg = row_bg, .bold = true },
                }, .{ .col_offset = bcol });
            }
        }
    }

    if (mwin.height >= 4) {
        const lang = state.language();
        const selected = state.agents_vp.selected;
        const close = lang.text("Esc Close", "Esc 关闭");
        const view = lang.text("Enter View  Esc Close", "Enter 查看  Esc 关闭");
        const hint_tiers: [4][]const u8 = if (selected == 0) .{
            if (total_items == 1) lang.text("r Refresh  Esc Close", "r 刷新  Esc 关闭") else if (state.child_view.active)
                lang.text("↑↓ Select  Enter Return  r Refresh  Esc Close", "↑↓ 选择  Enter 返回  r 刷新  Esc 关闭")
            else
                lang.text("↑↓ Select  r Refresh  Esc Close", "↑↓ 选择  r 刷新  Esc 关闭"),
            if (state.child_view.active) lang.text("Enter Return  Esc Close", "Enter 返回  Esc 关闭") else close,
            close,
            "Esc",
        } else if (state.subagents.items[selected - 1].status.isActive()) .{
            lang.text("↑↓ Select  Enter View  x Cancel  r Refresh  Esc Close", "↑↓ 选择  Enter 查看  x 中断  r 刷新  Esc 关闭"),
            lang.text("Enter View  x Cancel  Esc Close", "Enter 查看  x 中断  Esc 关闭"),
            view,
            close,
        } else .{
            lang.text("↑↓ Select  Enter View  r Refresh  Esc Close", "↑↓ 选择  Enter 查看  r 刷新  Esc 关闭"),
            lang.text("↑↓ Select  Enter View  Esc Close", "↑↓ 选择  Enter 查看  Esc 关闭"),
            view,
            close,
        };
        const foot_win = mwin.child(.{ .x_off = 0, .y_off = @intCast(mwin.height - 1), .width = mwin.width, .height = 1 });
        foot_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = hdr_bg } });
        const hint_budget = @max(@as(usize, 4), inner_w -| 2);
        var hint_pick: []const u8 = hint_tiers[hint_tiers.len - 1];
        for (hint_tiers) |ht| {
            if (utf8DisplayWidth(ht) <= hint_budget) {
                hint_pick = ht;
                break;
            }
        }
        const hint_shown = try truncateUtf8ToWidth(fa, hint_pick, hint_budget);
        renderKeycapHintLine(foot_win, 0, 1, @intCast(inner_w -| 1), hint_shown, tokens, hdr_bg);
    }
}

fn clipSliceToCols(win: vaxis.Window, text: []const u8, max_cols: u16) []const u8 {
    if (max_cols == 0 or text.len == 0) return "";
    if (win.gwidth(text) <= max_cols) return text;
    var iter = vaxis.unicode.graphemeIterator(text);
    var used: u16 = 0;
    var byte_end: usize = 0;
    while (iter.next()) |g| {
        const gw: u16 = win.gwidth(g.bytes(text));
        if (used +| gw > max_cols) break;
        used +|= gw;
        byte_end = g.start + g.len;
    }
    return text[0..byte_end];
}

pub fn renderTextWithDetectedLinks(
    win: vaxis.Window,
    text: []const u8,
    links: []const DetectedLink,
    base_style: vaxis.Style,
    accent_fg: vaxis.Color,
    row: u16,
    start_col: u16,
    max_width: u16,
    screen_x_base: u16,
    hit_opt: ?*VisibleRowHit,
) void {
    if (start_col >= max_width) return;
    if (links.len == 0) {
        const clipped = clipSliceToCols(win, text, max_width -| start_col);
        if (clipped.len > 0) {
            _ = win.printSegment(.{ .text = clipped, .style = base_style }, .{ .row_offset = row, .col_offset = start_col, .wrap = .none });
        }
        return;
    }
    var col = start_col;
    var cur: usize = 0;
    for (links) |lk| {
        if (col >= max_width) break;
        if (lk.byte_start > cur and lk.byte_start <= text.len) {
            const pre = clipSliceToCols(win, text[cur..lk.byte_start], max_width -| col);
            if (pre.len > 0) {
                _ = win.printSegment(.{ .text = pre, .style = base_style }, .{ .row_offset = row, .col_offset = col, .wrap = .none });
                col +|= win.gwidth(pre);
            }
        }
        if (col >= max_width) break;
        if (lk.byte_end > lk.byte_start and lk.byte_end <= text.len) {
            const seg = clipSliceToCols(win, text[lk.byte_start..lk.byte_end], max_width -| col);
            if (seg.len > 0) {
                // A plain underline inherits the link ink. An explicit color makes
                // vaxis emit SGR 58:2:: even in legacy mode, which can reset the background.
                const link_style: vaxis.Style = .{
                    .fg = accent_fg,
                    .bg = base_style.bg,
                    .bold = base_style.bold,
                    .ul_style = .single,
                };
                _ = win.printSegment(.{
                    .text = seg,
                    .style = link_style,
                    .link = .{ .uri = lk.uri },
                }, .{ .row_offset = row, .col_offset = col, .wrap = .none });
                const sw = win.gwidth(seg);
                if (hit_opt) |hp| {
                    hp.addLink(screen_x_base +| col, screen_x_base +| col +| sw, lk.uri);
                }
                col +|= sw;
            }
            cur = lk.byte_end;
        }
    }
    if (cur < text.len and col < max_width) {
        const rem = clipSliceToCols(win, text[cur..], max_width -| col);
        if (rem.len > 0) {
            _ = win.printSegment(.{ .text = rem, .style = base_style }, .{ .row_offset = row, .col_offset = col, .wrap = .none });
        }
    }
}

pub fn renderWrappedSpansRow(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    max_width: u16,
    tokens: ThemeTokens,
    spans: []const InlineSpan,
    base_style: vaxis.Style,
    row: u16,
    start_col: u16,
    hit_opt: ?*VisibleRowHit,
) !void {
    const sx_base: u16 = @intCast(@max(@as(i17, 0), win.x_off));
    var col = start_col;
    for (spans) |sp| {
        if (col >= max_width) break;
        const is_bold = base_style.bold or sp.flags.bold or sp.kind == .bold or sp.kind == .bold_italic;
        const is_italic = base_style.italic or sp.flags.italic or sp.kind == .italic or sp.kind == .bold_italic;
        const is_strike = base_style.strikethrough or sp.flags.strike or sp.kind == .strike;
        const is_code = sp.flags.code or sp.kind == .code;
        var style: vaxis.Style = if (is_code) .{
            .fg = if (sp.uri.len > 0) tokens.link else if (tokens.workbench) tokens.fg_primary else tokens.accent,
            .bg = if (tokens.workbench) base_style.bg else tokens.bg_accent_soft,
            .bold = is_bold,
            .italic = is_italic,
            .strikethrough = is_strike,
        } else switch (sp.kind) {
            .link_label => .{ .fg = tokens.link, .bg = base_style.bg, .bold = is_bold, .italic = is_italic, .strikethrough = is_strike, .ul_style = .single },
            .link_url => .{ .fg = tokens.fg_muted, .bg = base_style.bg, .bold = is_bold, .italic = is_italic, .strikethrough = is_strike },
            .strike => .{ .fg = tokens.fg_muted, .bg = base_style.bg, .bold = is_bold, .italic = is_italic, .strikethrough = true },
            else => .{ .fg = base_style.fg, .bg = base_style.bg, .bold = is_bold, .italic = is_italic, .strikethrough = is_strike },
        };
        if (sp.uri.len > 0 and is_code) {
            style.ul_style = .single;
        }
        const raw_txt = if (sp.kind == .link_url and std.mem.eql(u8, sp.text, sp.uri))
            try fa.print(" ({s})", .{sp.text})
        else
            sp.text;
        const out_txt = clipSliceToCols(win, raw_txt, max_width -| col);
        if (out_txt.len == 0) break;
        _ = win.printSegment(.{
            .text = out_txt,
            .style = style,
            .link = if (sp.uri.len > 0) .{ .uri = sp.uri } else .{},
        }, .{ .row_offset = row, .col_offset = col, .wrap = .none });
        const seg_w = win.gwidth(out_txt);
        if (sp.uri.len > 0 and seg_w > 0) {
            if (hit_opt) |hp| {
                hp.addLink(sx_base +| col, sx_base +| col +| seg_w, sp.uri);
            }
        }
        col +|= seg_w;
    }
}

fn themeColumnWidth(width: u16) u16 {
    return if (width < 66) 20 else @min(52, @max(32, width / 3));
}

/// Use the transcript renderer, including its gutter and actual syntax palette.
// Both live previews keep the divider outside the list and its hit targets.
fn previewPane(win: vaxis.Window, tokens: ThemeTokens, left: u16, top: u16, height: u16) vaxis.Window {
    const h = @min(height, win.height -| top);
    for (0..h) |y| win.writeCell(left, @intCast(top + y), .{
        .char = .{ .grapheme = "│", .width = 1 },
        .style = .{ .fg = tokens.border, .bg = tokens.bg_card },
    });
    return win.child(.{ .x_off = left + 1, .y_off = top, .width = win.width -| (left + 1), .height = h });
}

fn renderThemePane(fa: std.mem.Allocator, win: vaxis.Window, tokens: ThemeTokens, numbers: bool, left: u16, top: u16, height: u16) !void {
    const w = win.width -| (left + 1);
    const h = @min(height, win.height -| top);
    if (w < 20 or h < 2) return;
    const pane = previewPane(win, tokens, left, top, h);
    const lines = [_][]const u8{
        "// Back off after a timeout",
        "fn retry(n: u8) !u32 {",
        "    const msg = \"Retry\";",
        "    if (n > 3) return error.Limit;",
        "    log(msg);",
        "    return @as(u32, n) * 250;",
        "}",
    };
    const small = [_][]const u8{
        "// Retry policy",
        "fn delay() u32 {",
        "    log(\"Retry\");",
        "    return 250;",
        "}",
    };
    const sample: []const []const u8 = if (w >= 40 and h >= 8) &lines else &small;
    const head = pane.child(.{ .width = w, .height = 1 });
    head.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .bg = tokens.bg_card_header } });
    try drawField(fa, head, 0, 2, w, "retry.zig", .{ .fg = tokens.accent, .bg = tokens.bg_card_header, .bold = true });
    if (w >= 32) try drawField(fa, head, 0, w - 12, w, "Zig", .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card_header });
    for (sample[0..@min(sample.len, h - 1)], 0..) |line, i| {
        var buf: [Layout.max_code_tokens_per_line]md_mod.CodeToken = undefined;
        const n = tokenizeCodeLine(line, &buf);
        renderTimelineCodeLine(pane, false, tokens, .{ .vkind = .code_line, .code_line_no = @intCast(i + 1), .code_gutter_w = if (numbers) 2 else 0, .code_tokens = buf[0..n] }, @intCast(i + 1), 0, w);
    }
    if (h >= sample.len + 3) {
        for ([_][]const u8{ "  - const delay_ms = 100;", "  + const delay_ms = 250;" }, 0..) |line, i| {
            const diff = pane.child(.{ .y_off = @intCast(sample.len + 1 + i), .width = w, .height = 1 });
            const style: vaxis.Style = .{ .fg = if (i == 0) tokens.err else tokens.ok, .bg = if (i == 0) tokens.bg_diff_del else tokens.bg_diff_add };
            diff.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
            try drawField(fa, diff, 0, 0, w, line, style);
        }
    }
}

fn renderThemeCodePreviewBlock(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    row_start: u16,
    width: u16,
    focus: bool,
) !void {
    if (width < 20 or row_start + 3 > win.height) return;
    if (!focus) {
        const hdr_bg = if (tokens.mode == .no_color or tokens.bg_card_header == .default) tokens.bg_card else tokens.bg_card_header;
        const border_st: vaxis.Style = .{ .fg = tokens.border, .bg = hdr_bg };

        const hdr_w = win.child(.{ .x_off = 0, .y_off = @intCast(row_start), .width = width, .height = 1 });
        hdr_w.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.border, .bg = hdr_bg } });
        hdr_w.writeCell(0, 0, .{ .char = .{ .grapheme = "╭", .width = 1 }, .style = border_st });
        hdr_w.writeCell(width - 1, 0, .{ .char = .{ .grapheme = "╮", .width = 1 }, .style = border_st });
        var col: u16 = 1;
        if (col + 4 < width - 1) {
            _ = hdr_w.printSegment(.{ .text = "─ ", .style = border_st }, .{ .col_offset = col });
            col += 2;
            const lang_lbl = try truncateUtf8ToWidth(fa, "zig · code theme preview", width -| 8);
            _ = hdr_w.printSegment(.{ .text = lang_lbl, .style = .{ .fg = tokens.accent, .bg = hdr_bg, .bold = true } }, .{ .col_offset = col });
            col +|= hdr_w.gwidth(lang_lbl);
            if (col < width - 1) {
                hdr_w.writeCell(col, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = border_st });
                col += 1;
            }
        }
        const right_lbl = " 2 lines ─";
        const rw = hdr_w.gwidth(right_lbl);
        const rcol: u16 = if (width > col + rw + 1) width -| (rw + 1) else width - 1;
        while (col < rcol) : (col += 1) {
            hdr_w.writeCell(col, 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border_st });
        }
        if (rcol + rw <= width - 1) {
            _ = hdr_w.printSegment(.{ .text = right_lbl, .style = .{ .fg = tokens.fg_muted, .bg = hdr_bg } }, .{ .col_offset = rcol });
        }
    }
    const sample_lines = [_][]const u8{
        "const theme = \"warm\"; // live 42",
        "return ok(100);",
    };
    const lnos = [_][]const u8{ " 1 │ ", " 2 │ " };
    for (sample_lines, 0..) |line_txt, li| {
        const y: u16 = row_start + 1 + @as(u16, @intCast(li));
        const rwin = win.child(.{ .x_off = 0, .y_off = @intCast(y), .width = width, .height = 1 });
        rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
        _ = rwin.printSegment(.{ .text = lnos[li], .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card } }, .{ .col_offset = 1 });
        var c: u16 = 6;
        var toks: [Layout.max_code_tokens_per_line]md_mod.CodeToken = undefined;
        const ntok = md_mod.tokenizeCodeLine(line_txt, &toks);
        for (toks[0..ntok]) |tok| {
            if (c + 1 >= width) break;
            const st: vaxis.Style = switch (tok.kind) {
                .keyword => .{ .fg = tokens.code_keyword, .bg = tokens.bg_card, .bold = true },
                .string => .{ .fg = tokens.code_string, .bg = tokens.bg_card },
                .number => .{ .fg = tokens.code_number, .bg = tokens.bg_card },
                .comment => .{ .fg = tokens.code_comment, .bg = tokens.bg_card, .italic = true },
                .plain => tokens.cardStyle(),
            };
            const shown = try truncateUtf8ToWidth(fa, tok.text, width -| (c + 1));
            _ = rwin.printSegment(.{ .text = shown, .style = st }, .{ .col_offset = c });
            c +|= rwin.gwidth(shown);
        }
        if (li == 1 and tokens.mode != .no_color and c + 18 < width) {
            c +|= 2;
            _ = rwin.printSegment(.{ .text = "`fn`", .style = .{ .fg = tokens.accent, .bg = tokens.bg_accent_soft, .bold = true } }, .{ .col_offset = c });
            c +|= 5;
            if (c + 12 < width) {
                _ = rwin.printSegment(.{ .text = " +add ", .style = .{ .fg = tokens.ok, .bg = tokens.bg_diff_add, .bold = true } }, .{ .col_offset = c });
                c +|= 7;
                _ = rwin.printSegment(.{ .text = " −del ", .style = .{ .fg = tokens.err, .bg = tokens.bg_diff_del, .bold = true } }, .{ .col_offset = c });
            }
        }
    }
}

/// A8 + Live Theme Preview: Ctrl+P 配置页内的 model / provider / theme / view 选择器（Enter 打开，↑/↓ 实时预览，Enter 应用，Esc 取消/回退）。
fn renderConfigPicker(
    fa: std.mem.Allocator,
    panel_win: vaxis.Window,
    state: *TuiAppState,
    tokens: ThemeTokens,
    body_top: u16,
    rows: usize,
    pw: usize,
) !void {
    const pk = &state.cfg_picker.?;
    const is_model = pk.field == .model;
    const is_theme = pk.field == .theme;
    const is_view = pk.field == .view;
    const tf = state.panel.field(.theme);
    const vf = state.panel.field(.view);
    const search = state.modelSearchOpen();
    const manager = state.focus_layout and pk.field == .provider;
    const detail = if (manager and state.provider_detail != null and state.provider_detail.? < state.providers.items.len) state.providers.items[state.provider_detail.?] else null;
    const lang = state.language();
    const total: usize = if (search) state.model_picker.choices.items.len else if (manager) (if (detail != null) 5 else state.providers.items.len + 1) else if (is_theme) tf.options.len else if (is_view) vf.options.len else if (is_model) state.models.items.len else if (pk.field == .provider) state.providers.items.len else state.panel.field(pk.field).options.len;
    pk.vp.total_items = total;
    const split_theme = is_theme and state.focus_layout and pw >= 48;
    const list_width = if (split_theme) themeColumnWidth(panel_win.width) else panel_win.width;
    const preview_h: usize = if (is_theme and !state.focus_layout and rows >= 12 and pw >= 36) 3 else 0;
    const list_rows = if (rows > 1 + preview_h) rows - 1 - preview_h else 1;
    pk.vp.ensureVisible(list_rows);
    if (state.focus_layout) {
        const x = state.modal_rect.x0 + 1;
        const y = state.modal_rect.y0 + body_top + 2;
        const count = @min(list_rows, total -| pk.vp.scroll_offset);
        state.picker_rect = .{ .active = true, .x0 = x, .x1 = x + list_width, .y0 = y, .y1 = y + @as(u16, @intCast(count)) };
    }
    const hdr_txt = if (state.focus_layout)
        ""
    else if (is_theme)
        "  ▎ Select theme — live preview · Enter save · Esc revert"
    else if (is_view)
        "  ▎ Select view — live preview · Enter save · Esc revert"
    else if (is_model)
        "  ▎ Select model — Enter apply · Esc cancel"
    else
        "  ▎ Select provider — Enter apply · Esc cancel";
    if (search) {
        const filter = if (state.model_picker.filter != null and state.model_picker.filter.? < state.providers.items.len) state.providers.items[state.model_picker.filter.?].label() else lang.text("All", "全部");
        try connectionField(fa, panel_win, state, tokens, body_top, filter, state.connection.query.items, lang.text("Find a model or provider", "搜索模型或服务商"), true);
        if (total == 0 and rows > 1) try drawField(fa, panel_win, body_top + 1, 3, pw, if (state.req_models_refresh != null) lang.text("Loading models…", "正在读取模型…") else if (state.models.items.len == 0) lang.text("No models · Ctrl+R Refresh", "暂无模型 · Ctrl+R 刷新") else lang.text("No matches", "无匹配模型"), tokens.cardStyle());
    } else if (manager) {
        const info = if (detail) |p| try fa.print("{s}   {s}", .{ p.id, p.base_url }) else lang.text("Choose a model in /model to switch providers", "在 /model 中选择模型即可切换服务商");
        try drawField(fa, panel_win, body_top, 3, pw - 1, info, .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card });
    } else _ = panel_win.printSegment(.{
        .text = try truncateUtf8ToWidth(fa, hdr_txt, pw),
        .style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true },
    }, .{ .row_offset = body_top });

    const active_orig_theme: usize = state.theme_preview_orig_opt orelse tf.selected_opt;
    const active_orig_view: usize = state.view_preview_orig_opt orelse vf.selected_opt;
    const picker_active_target: []const u8 = if (search) state.preferredActiveModelId(true) else "";
    var r: usize = 0;
    while (r < list_rows and pk.vp.scroll_offset + r < total) : (r += 1) {
        const i = pk.vp.scroll_offset + r;
        const is_sel = i == pk.vp.selected;
        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const row_st: vaxis.Style = if (is_sel)
            tokens.selectionStyle()
        else
            tokens.cardStyle();
        const draw_y: u16 = body_top + 1 + @as(u16, @intCast(r));
        const row_w = panel_win.child(.{ .x_off = 0, .y_off = @intCast(draw_y), .width = list_width, .height = 1 });
        row_w.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

        var col: u16 = 0;
        const max_c = list_width;
        const ptr_st = selectorPointerStyle(tokens, row_st, row_bg, is_sel);
        printSegAdv(row_w, Glyph.selection(is_sel), ptr_st, 0, &col, max_c);

        const marker_x = if (state.focus_layout) (if (max_c >= 28) max_c - 8 else max_c - 2) else pw;
        const saved_label = if (!state.focus_layout) "  ✓ current" else if (max_c < 28) "*" else state.language().text("Current", "当前");
        if (is_theme) {
            const name = tf.options[i];
            const name_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = is_sel };
            const text = if (state.focus_layout) comp.optionLabel(state.language(), .theme, name) else name;
            const name_end: u16 = @intCast(if (state.focus_layout) marker_x -| 1 else max_c);
            printSegAdv(row_w, try truncateUtf8ToWidth(fa, text, name_end -| col), name_st, 0, &col, max_c);
            if (i == active_orig_theme) {
                const cur_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.ok, .bg = row_bg, .bold = true };
                if (state.focus_layout) col = @intCast(marker_x);
                printSegAdv(row_w, saved_label, cur_st, 0, &col, max_c);
            }
        } else if (is_view) {
            const name = vf.options[i];
            const desc = if (std.mem.eql(u8, name, "compact"))
                " — collapsed thinking & tools"
            else if (std.mem.eql(u8, name, "normal"))
                " — clean headers + quick overview"
            else
                " — all thinking & tool outputs expanded";
            printSegAdv(row_w, name, row_st, 0, &col, max_c);
            if (state.focus_layout) col = 12;
            const det_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_secondary else tokens.fg_muted, .bg = row_bg };
            try drawField(fa, row_w, 0, col, marker_x -| 1, desc, det_st);
            col = if (state.focus_layout) @intCast(marker_x) else @intCast(@min(pw, col + utf8DisplayWidth(desc)));
            if (i == active_orig_view) {
                const cur_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.ok, .bg = row_bg, .bold = true };
                printSegAdv(row_w, saved_label, cur_st, 0, &col, max_c);
            }
        } else if (search or manager) {
            const muted: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_secondary, .bg = row_bg };
            const accent: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.accent, .bg = row_bg, .bold = true };
            if (search) {
                const choice = state.model_picker.choices.items[i];
                const m = state.models.items[choice.index];
                const current = state.isModelItemActiveWithTarget(m.provider_id, m.id, picker_active_target, true);
                var provider: []const u8 = m.provider_id;
                for (state.providers.items) |p| if (std.mem.eql(u8, p.id, m.provider_id)) {
                    provider = p.label();
                    break;
                };
                const model_x = modelNameColumn(pw);
                try drawField(fa, row_w, 0, Layout.panel_text_x, model_x - 3, provider, muted);
                if (choice.rank == 0) try drawField(fa, row_w, 0, model_x - 2, model_x, Glyph.favorite, accent);
                try drawField(fa, row_w, 0, model_x, marker_x -| 1, m.id, row_st);
                if (current) try drawField(fa, row_w, 0, marker_x, pw, saved_label, accent) else if (m.manual and pw >= 40) try drawField(fa, row_w, 0, marker_x, pw, lang.text("Manual", "手动"), muted) else if (choice.rank > 0 and choice.rank < 10 and pw >= 40) try drawField(fa, row_w, 0, marker_x, pw, lang.text("Recent", "最近"), muted);
            } else if (detail) |p| {
                const text = switch (i) {
                    0 => lang.text("Edit connection", "编辑连接"),
                    1 => lang.text("Test & refresh models", "测试连接并刷新模型"),
                    2 => lang.text("Rename", "修改显示名称"),
                    3 => if (p.enabled) lang.text("Disable", "停用") else lang.text("Enable", "启用"),
                    else => if (state.confirm_remove and is_sel) lang.text("Enter to remove · Esc to cancel", "再次按 Enter 删除 · Esc 取消") else lang.text("Remove provider", "删除服务商"),
                };
                try drawField(fa, row_w, 0, 3, pw - 1, text, if (i == 4 and !p.is_active) .{ .fg = tokens.warn, .bg = row_bg } else if (i >= 3 and p.is_active) muted else row_st);
                if (i == 0 and pw >= 48) try drawField(fa, row_w, 0, pw / 2, pw - 1, if (p.has_api_key) lang.text("Key saved", "已设密钥") else lang.text("No key", "无密钥"), muted);
            } else if (i == state.providers.items.len) {
                try drawField(fa, row_w, 0, 3, pw - 1, lang.text("+ Add provider", "+ 添加服务商"), accent);
            } else {
                const p = state.providers.items[i];
                const start = @min(24, pw / 3);
                try drawField(fa, row_w, 0, 3, start - 1, p.label(), row_st);
                try drawField(fa, row_w, 0, start, marker_x -| 1, p.base_url, muted);
                if (p.is_active or !p.enabled) try drawField(fa, row_w, 0, marker_x, pw, if (p.enabled) saved_label else lang.text("Off", "停用"), if (p.enabled) accent else muted);
            }
        } else {
            const label: []const u8 = if (is_model) blk: {
                const m = state.models.items[i];
                break :blk if (m.provider_id.len > 0) try fa.print("{s}  ({s})", .{ m.id, m.provider_id }) else m.id;
            } else if (pk.field == .provider) state.providers.items[i].id else settingValue(state, pk.field, state.panel.field(pk.field).options[i]);
            const cur = i == (if (is_model) state.selected_model_idx else if (pk.field == .provider) state.selected_provider_idx else state.panel.field(pk.field).selected_opt);
            printSegAdv(row_w, try truncateUtf8ToWidth(fa, label, marker_x -| col -| 1), row_st, 0, &col, max_c);
            if (state.focus_layout and marker_x > 23) {
                const desc_start = if (pw >= 54) 19 else @max(@as(usize, 11), 5 + utf8DisplayWidth(label));
                const hint = if (is_model or pk.field == .provider) "" else optionHint(state.language(), pk.field, state.panel.field(pk.field).options[i], marker_x -| desc_start -| 1);
                try drawField(fa, row_w, 0, desc_start, marker_x - 1, hint, if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_secondary, .bg = row_bg });
            }
            if (state.focus_layout) col = @intCast(marker_x);
            if (cur) {
                const cur_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.ok, .bg = row_bg, .bold = true };
                printSegAdv(row_w, saved_label, cur_st, 0, &col, max_c);
            }
        }
    }
    if (split_theme) try renderThemePane(fa, panel_win, tokens, state.codeLineNumbers(), list_width, body_top, @intCast(rows));
    if (preview_h == 3) {
        const py: u16 = body_top + 1 + @as(u16, @intCast(@min(list_rows, total)));
        try renderThemeCodePreviewBlock(fa, panel_win, tokens, py, panel_win.width, state.focus_layout);
    }
}

// Half-open terminal columns. Bound each field so long values cannot wrap
// into the next row or push adjacent fields out of place.
fn drawField(fa: std.mem.Allocator, win: vaxis.Window, row: u16, start: usize, end: usize, text: []const u8, style: vaxis.Style) !void {
    const limit = @min(end, win.width);
    if (start >= limit or row >= win.height or text.len == 0) return;
    const slot = win.child(.{ .x_off = @intCast(start), .y_off = @intCast(row), .width = @intCast(limit - start), .height = 1 });
    _ = slot.printSegment(.{ .text = try truncateUtf8ToWidth(fa, text, slot.width), .style = style }, .{ .wrap = .none });
}

// Group titles share the label column, including in split panels.
fn drawPanelSection(fa: std.mem.Allocator, win: vaxis.Window, tokens: ThemeTokens, row: u16, left: u16, end: usize, title: []const u8) !void {
    const start = left +| Layout.panel_text_x;
    const limit = @min(end, win.width) -| Layout.panel_inset;
    if (start >= limit or row >= win.height) return;
    const shown = try truncateUtf8ToWidth(fa, title, limit - start);
    const heading: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
    try drawField(fa, win, row, start, limit, shown, heading);
    var x = start +| win.gwidth(shown) +| 1;
    while (x < limit) : (x += 1) win.writeCell(x, row, .{
        .char = .{ .grapheme = "─", .width = 1 },
        .style = .{ .fg = tokens.border, .bg = tokens.bg_card },
    });
}

// The data viewport tracks selectable entries. Keep an independent top row for
// the drawn list, which also includes headings and help text.
fn panelTop(top: *usize, total: usize, visible: usize, selected: usize) usize {
    top.* = @min(top.*, total -| visible);
    if (selected < top.*) top.* = selected;
    if (selected >= top.* + visible) top.* = selected + 1 - visible;
    if (selected == 1 and visible > 1) top.* = 0;
    return top.*;
}

fn optionHint(lang: theme.Language, id: ConfigFieldId, raw: []const u8, room: usize) []const u8 {
    if (room < 37) return switch (id) {
        .sandbox_enforcement => if (std.mem.eql(u8, raw, "strict")) lang.text("Block if missing", "隔离失败时拒绝") else if (std.mem.eql(u8, raw, "auto")) lang.text("Ask if missing", "隔离失败时询问") else lang.text("No isolation", "不隔离命令"),
        .compaction_enabled => if (std.mem.eql(u8, raw, "true")) lang.text("Near limit", "接近上限时压缩") else "/compact",
        .permission_mode => if (std.mem.eql(u8, raw, "full-access")) lang.text("Full access", "允许完全访问") else if (std.mem.eql(u8, raw, "auto")) lang.text("On escalation", "扩大权限时询问") else lang.text("Ask first", "操作前询问"),
        else => "",
    };
    return switch (id) {
        .sandbox_enforcement => if (std.mem.eql(u8, raw, "strict"))
            lang.text("Block if isolation is unavailable", "无法隔离时拒绝执行")
        else if (std.mem.eql(u8, raw, "auto"))
            lang.text("Ask before running without isolation", "无法隔离时单次询问")
        else
            lang.text("No OS command isolation", "不使用系统级命令隔离"),
        .compaction_enabled => if (std.mem.eql(u8, raw, "true")) lang.text("Compact near the context limit", "接近上下文上限时自动压缩") else lang.text("Run /compact when needed", "按需运行 /compact"),
        .permission_mode => if (std.mem.eql(u8, raw, "full-access")) lang.text("Unrestricted access", "允许完全访问") else if (std.mem.eql(u8, raw, "auto")) lang.text("Ask for escalations", "需要扩大权限时询问") else lang.text("Confirm actions before running", "操作前请求确认"),
        else => "",
    };
}

pub const settingLabel = comp.settingLabel;

fn settingValue(state: *const TuiAppState, id: ConfigFieldId, raw: []const u8) []const u8 {
    const lang = state.language();
    if (id == .effort and state.provider_setup == .deferred) return "—";
    if ((id == .model or id == .provider) and state.provider_setup != .configured) return lang.text("Set up a provider", "配置模型服务");
    if (id == .provider_api_key) return if (state.has_api_key) lang.text("Set", "已设置") else lang.text("Not set", "未设置");
    if (id == .view) return if (state.timeline_prefs.detail.matchedPreset()) |preset| presetName(lang, preset) else lang.text("Custom", "自定义");
    if (id == .cursor_shape) {
        if (std.mem.eql(u8, raw, "block")) return lang.text("Block", "方块");
        if (std.mem.eql(u8, raw, "underline")) return lang.text("Underline", "下划线");
        return lang.text("Beam", "竖线");
    }
    if (id == .language) return if (std.mem.eql(u8, raw, "en")) "English" else "简体中文";
    if (id == .model or id == .provider or id == .provider_base_url) return raw;
    if (id == .effort and !state.active_supports_reasoning) return lang.text("Unsupported", "模型不支持");
    return comp.optionLabel(lang, id, raw);
}

fn connectionHints(state: *const TuiAppState) [4][]const u8 {
    const lang = state.language();
    const back = lang.text("Esc Back", "Esc 返回");
    const full = switch (state.provider_setup) {
        .name => lang.text("Enter Next   Esc Back", "Enter 下一步   Esc 返回"),
        .rename => lang.text("Enter Save   Esc Back", "Enter 保存   Esc 返回"),
        .choice => if (state.connection.from_settings)
            lang.text("↑↓ Choose   Enter Next   Esc Back", "↑↓ 选择   Enter 下一步   Esc 返回")
        else
            lang.text("↑↓ Choose   Enter Next   Esc Skip", "↑↓ 选择   Enter 下一步   Esc 跳过"),
        .address => lang.text("Tab Key   Enter Next   Esc Back", "Tab 密钥   Enter 下一步   Esc 返回"),
        .key => if (state.connection.preset == 0) lang.text("Tab URL   Enter Test   Esc Back", "Tab 地址   Enter 测试连接   Esc 返回") else lang.text("Enter Test   Esc Back", "Enter 测试连接   Esc 返回"),
        .failed => lang.text("Tab Edit   Enter Retry   Esc Back", "Tab 修改   Enter 重试   Esc 返回"),
        .models => lang.text("↑↓ Choose   Enter Save   Esc Back", "↑↓ 选择   Enter 保存   Esc 返回"),
        .manual => lang.text("Enter Save   Esc Back", "Enter 保存   Esc 返回"),
        .checking => back,
        else => "",
    };
    const short = switch (state.provider_setup) {
        .choice => if (state.connection.from_settings) back else lang.text("Enter Next   Esc Skip", "Enter 下一步   Esc 跳过"),
        .key => lang.text("Enter Test   Esc Back", "Enter 测试   Esc 返回"),
        .failed => lang.text("Enter Retry   Esc Back", "Enter 重试   Esc 返回"),
        .saving => "",
        else => back,
    };
    return .{ full, short, if (state.provider_setup == .choice and !state.connection.from_settings) lang.text("Esc Skip", "Esc 跳过") else back, "" };
}

// The provider filter and model rows share columns. Reserve one cell for
// the favorite mark before the model name even when the row is unstarred.
fn modelNameColumn(width: usize) usize {
    return @min(20, @max(7, width / 4)) + 4;
}

fn connectionField(fa: std.mem.Allocator, win: vaxis.Window, state: *TuiAppState, tokens: ThemeTokens, y: u16, label: []const u8, value: []const u8, placeholder: []const u8, focused: bool) !void {
    if (y >= win.height -| 1) return;
    const w: usize = win.width;
    const search = state.modelSearchOpen();
    const x: usize = if (search) modelNameColumn(w) else if (w >= 48) 16 else 12;
    const bg = if (search) tokens.bg_input else if (focused) tokens.selection_bg else tokens.bg_card;
    const row = win.child(.{ .x_off = 0, .y_off = y, .width = win.width, .height = 1 });
    if (focused) {
        row.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .bg = bg } });
        if (state.provider_setup != .models and !state.modelSearchOpen()) try drawField(fa, row, 0, 1, 3, Glyph.cursor, .{ .fg = tokens.accent, .bg = bg, .bold = true });
    }
    try drawField(fa, row, 0, Layout.panel_text_x, x - 1, label, .{ .fg = if (focused) tokens.accent else tokens.fg_secondary, .bg = bg, .bold = focused });
    if (x + 1 >= w) return;
    var start: usize = 0;
    if (focused) {
        const cursor = @min(state.connection.cursor, value.len);
        start = cursor;
        var columns: usize = 0;
        while (start > 0) {
            const prev = theme.prevUtf8Boundary(value, start);
            const width = utf8DisplayWidth(value[prev..start]);
            if (columns + width >= w - x - 1) break;
            columns += width;
            start = prev;
        }
        row.showCursor(@intCast(x + columns), 0);
        row.setCursorShape(state.composerCursorShape());
    }
    try drawField(fa, row, 0, x, w - 1, if (value.len == 0) placeholder else value[start..], .{ .fg = if (value.len == 0) tokens.fg_muted else tokens.fg_primary, .bg = bg });
}

fn renderConnection(fa: std.mem.Allocator, win: vaxis.Window, state: *TuiAppState, tokens: ThemeTokens, rows: usize) !void {
    const form = &state.connection;
    const step = state.provider_setup;
    const lang = state.language();
    const w: usize = win.width;
    const muted: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card };
    const normal: vaxis.Style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card };
    const accent: vaxis.Style = .{ .fg = tokens.accent, .bg = tokens.bg_card, .bold = true };
    if (step == .choice) {
        const names = [_][]const u8{ lang.text("Custom", "自定义"), @TypeOf(form.*).names[1], @TypeOf(form.*).names[2] };
        const desc = [_][]const u8{ lang.text("OpenAI-compatible URL", "兼容 OpenAI 的服务地址"), "api.deepseek.com", "api.openai.com" };
        const first: u16 = if (rows >= 5) 2 else 1;
        for (names, desc, 0..) |name, detail, i| {
            const y = first + @as(u16, @intCast(i));
            state.bindHit(win, y, 0, w, .{ .kind = .connection, .key = 0, .index = i, .request = @backingInt(step) });
            const chosen = form.preset == i;
            if (chosen) try drawField(fa, win, y, 1, 3, Glyph.cursor, accent);
            try drawField(fa, win, y, 3, 14, name, if (chosen) accent else normal);
            try drawField(fa, win, y, if (w >= 48) 16 else 14, w -| 1, detail, muted);
        }
        if (rows >= 6 and !form.from_settings) try drawField(fa, win, 6, 3, w, lang.text("Connect later with /provider", "也可以稍后通过 /provider 连接"), muted);
        return;
    }
    if (step == .models) {
        const total = form.count();
        const count = try fa.print("{d}/{d}", .{ if (total > 0) form.selected + 1 else 0, total });
        if (w >= 48) try drawField(fa, win, 0, 20, w -| (count.len + 4), form.url(), muted);
        try drawField(fa, win, 0, w -| (count.len + 2), w, count, muted);
        try connectionField(fa, win, state, tokens, 1, lang.text("Filter", "筛选"), form.query.items, lang.text("Type to filter", "输入模型名称"), true);
        if (total == 0) return drawField(fa, win, 2, 3, w, lang.text("No matching models", "没有匹配的模型"), muted);
        const visible = @max(1, rows -| 1);
        const top = panelTop(&form.top, total, visible, form.selected);
        var idx: usize = 0;
        for (form.models.items) |id| {
            if (!form.matches(id)) continue;
            if (idx >= top + visible) break;
            if (idx >= top) {
                const y: u16 = @intCast(2 + idx - top);
                state.bindHit(win, y, 0, w, .{ .kind = .connection, .key = 0, .index = idx, .request = @backingInt(step) });
                if (idx == form.selected) try drawField(fa, win, y, 1, 3, Glyph.cursor, accent);
                try drawField(fa, win, y, 3, w -| 1, id, if (idx == form.selected) accent else normal);
            }
            idx += 1;
        }
        return;
    }
    const first: u16 = if (rows >= 5) 2 else 1;
    if (step == .name or step == .rename) {
        try connectionField(fa, win, state, tokens, first, if (step == .name) lang.text("Provider ID", "服务商 ID") else lang.text("Name", "显示名称"), if (step == .name) form.target.items else form.query.items, if (step == .name) lang.text("e.g. work", "例如 work") else form.target.items, true);
    } else if (step == .manual) {
        try drawField(fa, win, first, 3, w, lang.text("No model list. Check the URL or enter an ID.", "未获取到模型列表，请检查地址或手动输入模型 ID。"), muted);
        try connectionField(fa, win, state, tokens, first + 1, lang.text("Model ID", "模型 ID"), form.query.items, "", true);
    } else {
        const stars = try fa.alloc(u8, form.key.items.len);
        @memset(stars, '*');
        try connectionField(fa, win, state, tokens, first, lang.text("Base URL", "服务地址"), if (form.preset == 0) form.address.items else form.url(), "https://…/v1", step == .address);
        if (form.preset == 0 and (step == .address or step == .key))
            state.bindHit(win, first + @as(u16, @intFromBool(step == .address)), 0, w, .{ .kind = .connection, .key = vaxis.Key.tab, .request = @backingInt(step) });
        const key_hint = if (state.reuseKey()) (if (state.key_from_env and (form.target.items.len == 0 or std.mem.eql(u8, form.target.items, state.activeProvider()))) lang.text("Environment key", "环境变量密钥") else lang.text("Saved key", "已有密钥")) else if (form.preset == 0) lang.text("Optional", "可选") else lang.text("Required", "必填");
        try connectionField(fa, win, state, tokens, first + 1, lang.text("API key", "API 密钥"), stars, key_hint, step == .key);
    }
    const message = switch (form.problem) {
        .duplicate => lang.text("This ID already exists", "服务商 ID 已存在"),
        .name => if (step == .name) lang.text("Use 1–64 letters, digits, dots, - or _", "请使用 1–64 个英文字母、数字、点、短横线或下划线") else lang.text("Maximum 96 bytes", "最长 96 字节"),
        .url => lang.text("Enter a valid http:// or https:// URL", "请输入有效的 http:// 或 https:// 地址"),
        .auth => lang.text("Access denied. Check the API key.", "认证失败，请检查 API 密钥。"),
        .key => lang.text("Enter a valid API key", "请输入有效的 API 密钥"),
        .offline => lang.text("Cannot connect. Check the URL and network.", "连接失败，请检查服务地址和网络。"),
        .response => lang.text("Cannot read models. Check the API base URL.", "无法读取模型列表，请检查服务地址。"),
        .model => lang.text("Enter a model ID (1–128 bytes)", "请填写模型 ID（1–128 字节）"),
        .save => lang.text("Save failed. Check config permissions.", "保存失败，请检查配置目录权限。"),
        .none => switch (step) {
            .name => lang.text("A unique ID for /model and credentials", "用于 /model 和密钥管理的唯一标识"),
            .rename => if (state.service_notice.len > 0) state.service_notice else lang.text("The ID stays the same. Clear to restore it.", "服务商 ID 保持不变，留空恢复原名。"),
            .checking => lang.text("Checking connection…", "正在测试连接…"),
            .saving => lang.text("Saving connection…", "正在保存连接…"),
            .manual => lang.text("This model will be saved without verification.", "此模型将直接保存，尚未验证可用性。"),
            .address => lang.text("Include the API path, e.g. /v1", "请包含 API 路径，例如 /v1"),
            .key => if (state.reuseKey()) lang.text("Enter sends the key to this URL.", "按 Enter 会将已有密钥发送至上方地址。") else "",
            else => "",
        },
    };
    if (message.len == 0) return;
    const msg_row: usize = @min(rows, first + 2 + @as(u16, @intFromBool(rows >= 5)));
    const msg_style: vaxis.Style = if (form.problem == .none) muted else .{ .fg = tokens.err, .bg = tokens.bg_card };
    // A sentence that does not fit continues on a second row instead of ending in `…`. With no row
    // left below, it takes the spacer row above it.
    const msg_lines = try keepClosingPunctuationOffLineStart(fa, try wrapTextToWidth(fa, message, w -| 4));
    const shown_lines: usize = @min(msg_lines.len, 2);
    const start_row: usize = if (shown_lines == 2 and msg_row + 1 >= rows and msg_row > first + 2) msg_row - 1 else msg_row;
    const row_budget: usize = if (start_row + 2 <= rows or start_row < msg_row) 2 else 1;
    for (msg_lines[0..@min(shown_lines, row_budget)], 0..) |line, li| {
        const cut = li + 1 == row_budget and msg_lines.len > row_budget;
        const shown = if (cut) try truncateUtf8ToWidth(fa, try fa.print("{s}…", .{line}), w -| 4) else line;
        try drawField(fa, win, @intCast(start_row + li), 3, w, shown, msg_style);
    }
}

/// CJK line-breaking rule: a line must not start with closing punctuation (`。`, `，`, `）`...).
/// Moves the last glyph of the previous line down so the mark keeps its word company.
/// Lines are borrowed from the input slices or allocated in the frame arena `fa`.
fn keepClosingPunctuationOffLineStart(fa: std.mem.Allocator, lines: []const []const u8) ![]const []const u8 {
    const closing = "。，、！？；：）】》”’…";
    const out = try fa.dupe([]const u8, lines);
    for (1..out.len) |i| {
        const cur = out[i];
        if (cur.len < 3 or out[i - 1].len < 3) continue;
        const first = cur[0..(std.unicode.utf8ByteSequenceLength(cur[0]) catch 1)];
        if (first.len < 3 or std.mem.indexOf(u8, closing, first) == null) continue;
        const prev = out[i - 1];
        var start = prev.len - 1;
        while (start > 0 and prev[start] & 0xC0 == 0x80) start -= 1;
        out[i] = try fa.print("{s}{s}", .{ prev[start..], cur });
        out[i - 1] = prev[0..start];
    }
    return out;
}

fn renderCtrlPConfigTab(
    fa: std.mem.Allocator,
    panel_win: vaxis.Window,
    state: *TuiAppState,
    tokens: ThemeTokens,
    body_top: u16,
    rows: usize,
    pw: usize,
) !void {
    state.panel.config_vp.total_items = state.panel.config_fields.len;
    state.panel.config_vp.ensureVisible(rows);

    const PanelConfigRow = struct {
        is_header: bool,
        header_label: []const u8 = "",
        field_idx: usize = 0,
    };
    // Each field contributes one row and at most one heading or spacer.
    var storage: [ConfigFieldId.count * 2]PanelConfigRow = undefined;
    var cfg_rows = std.ArrayList(PanelConfigRow).initBuffer(&storage);
    var prev_group: ?ConfigGroup = null;
    var sel_visual_row: usize = 0;
    if (state.focus_layout) {
        const selected = state.panel.settingsIndex();
        for (comp.DataPanelState.settings_fields, 0..) |id, i| {
            if (comp.settingsHeading(id, state.language())) |heading| {
                cfg_rows.appendAssumeCapacity(.{ .is_header = true, .header_label = heading });
            }
            if (i == selected) sel_visual_row = cfg_rows.items.len;
            cfg_rows.appendAssumeCapacity(.{ .is_header = false, .field_idx = id.idx() });
        }
    } else for (0..state.panel.config_fields.len) |fi| {
        const fid = ConfigFieldId.fromIdx(fi).?;
        const grp = fid.group();
        if (prev_group == null or prev_group.? != grp) {
            cfg_rows.appendAssumeCapacity(.{ .is_header = true, .header_label = grp.label() });
            prev_group = grp;
        }
        if (fi == state.panel.config_vp.selected) sel_visual_row = cfg_rows.items.len;
        cfg_rows.appendAssumeCapacity(.{ .is_header = false, .field_idx = fi });
    }

    _ = panelTop(&state.panel.config_top, cfg_rows.items.len, rows, sel_visual_row);
    if (state.focus_layout and rows > 1 and sel_visual_row > 0 and cfg_rows.items[sel_visual_row - 1].is_header and
        state.panel.config_top == sel_visual_row) state.panel.config_top -= 1;
    const vis_start = state.panel.config_top;
    var r: usize = 0;
    while (r < rows and vis_start + r < cfg_rows.items.len) : (r += 1) {
        const item = cfg_rows.items[vis_start + r];
        const draw_y: u16 = body_top + @as(u16, @intCast(r));
        if (item.is_header) {
            if (item.header_label.len == 0) continue;
            if (state.focus_layout) {
                try drawPanelSection(fa, panel_win, tokens, draw_y, 0, pw, item.header_label);
            } else {
                const bar_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.border_focus, .bg = tokens.bg_card, .bold = true };
                const hdr_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
                const hdr_txt = try truncateUtf8ToWidth(fa, item.header_label, pw -| 5);
                var hcol: u16 = 0;
                printSegAdv(panel_win, "  ▎ ", bar_st, draw_y, &hcol, @intCast(pw));
                printSegAdv(panel_win, hdr_txt, hdr_st, draw_y, &hcol, @intCast(pw));
            }
            continue;
        }

        const i = item.field_idx;
        const f = state.panel.config_fields[i];
        const fid = ConfigFieldId.fromIdx(i).?;
        const is_sel = (i == state.panel.config_vp.selected);
        const val_str: []const u8 = switch (fid) {
            .provider => state.activeProvider(),
            .model => state.activeModel(),
            .effort => state.activeEffortStr(),
            .provider_base_url => state.activeBaseUrl(),
            .provider_api_key => if (state.has_api_key) DefaultStrings.redacted_key else DefaultStrings.unset_key,
            else => f.value(),
        };
        const src_tag: []const u8 = if (fid == .effort and !state.active_supports_reasoning) "model-locked" else if (f.locked) "locked" else f.source;
        const lbl = if (state.focus_layout) settingLabel(state.language(), fid) else fid.displayLabel();
        const show_src = pw >= 52;
        // Labels get up to 21 columns (17 glyphs + pointer) even on a 40-col terminal.
        const value_x: usize = @min(@as(usize, 21), pw * 3 / 5);
        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const row_st: vaxis.Style = if (is_sel)
            tokens.selectionStyle()
        else
            tokens.cardStyle();
        const row_w = panel_win.child(.{ .x_off = 0, .y_off = @intCast(draw_y), .width = panel_win.width, .height = 1 });
        row_w.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

        var col: u16 = 0;
        const max_c: u16 = @intCast(pw);
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        printSegAdv(row_w, Glyph.selection(is_sel), ptr_st, 0, &col, max_c);
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_primary else tokens.fg_secondary, .bg = row_bg, .bold = is_sel };
        if (state.focus_layout) {
            try drawField(fa, row_w, 0, col, value_x - 1, lbl, lbl_st);
        } else printSegAdv(row_w, try fa.print("{s:<17} ", .{lbl}), lbl_st, 0, &col, max_c);

        const val_st: vaxis.Style = if (tokens.mode == .no_color)
            row_st
        else if (state.focus_layout)
            .{ .fg = if (fid == .permission_mode and std.mem.eql(u8, val_str, "full-access")) tokens.warn else tokens.fg_primary, .bg = row_bg, .bold = is_sel }
        else if (fid == .theme)
            .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true }
        else if (fid == .permission_mode)
            .{ .fg = tokens.permColor(val_str), .bg = row_bg, .bold = true }
        else if (fid == .effort)
            .{ .fg = tokens.effortColor(val_str), .bg = row_bg, .bold = true }
        else if (std.mem.eql(u8, val_str, "true"))
            .{ .fg = tokens.ok, .bg = row_bg, .bold = true }
        else if (std.mem.eql(u8, val_str, "false"))
            .{ .fg = tokens.fg_muted, .bg = row_bg }
        else if (fid == .model or fid == .provider)
            .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = is_sel }
        else
            .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = is_sel };
        if (state.focus_layout) {
            const locked = state.settingLocked(fid);
            if (!locked and draw_y + 1 < state.setting_rows.len) state.setting_rows[draw_y + 1] = fid;
            const trailing: []const u8 = if (locked) state.language().text("Locked", "锁定") else if (f.editable_text) state.language().text("Edit", "编辑") else if (state.canStepSetting(fid)) " ‹  ›" else "    " ++ Glyph.enter;
            const right = pw -| Layout.setting_controls_width;
            const limit = right -| 1;
            const room = limit -| value_x;
            const visible = if (fid == .model and state.providers.items.len > 1 and
                utf8DisplayWidth(state.activeProvider()) + 1 + utf8DisplayWidth(state.activeModel()) <= room)
                try fa.print("{s}/{s}", .{ state.activeProvider(), state.activeModel() })
            else if (fid == .provider and state.providers.items.len > 0 and state.provider_setup == .configured)
                if (room < 28) state.activeProvider() else try state.language().print(fa, "{s} · {d} configured", "{s} · 已配置 {d} 个", .{ state.activeProvider(), state.providers.items.len })
            else
                settingValue(state, fid, val_str);
            const quiet: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_secondary, .bg = row_bg };
            try drawField(fa, row_w, 0, value_x, limit, visible, if (fid == .provider) quiet else val_st);
            try drawField(fa, row_w, 0, right, pw, trailing, if (is_sel) ptr_st else quiet);
            if (is_sel and (fid == .cursor_shape or fid == .cursor_blink) and value_x + 16 <= limit) {
                const sample = value_x + 11;
                try drawField(fa, row_w, 0, sample, limit, "zbit", quiet);
                row_w.showCursor(@intCast(sample + 2), 0);
                row_w.setCursorShape(state.composerCursorShape());
            }
            continue;
        }
        const fixed_cols: usize = 22 + (if (show_src) src_tag.len + 3 else 0);
        const val_shown = try truncateUtf8ToWidth(fa, val_str, @max(@as(usize, 6), pw -| fixed_cols));
        printSegAdv(row_w, val_shown, val_st, 0, &col, max_c);

        if (show_src and col + 4 < max_c) {
            const src_txt = try fa.print(" ({s})", .{src_tag});
            const src_st: vaxis.Style = if (tokens.mode == .no_color)
                row_st
            else
                .{ .fg = if (f.locked) tokens.warn else tokens.fg_muted, .bg = row_bg };
            printSegAdv(row_w, src_txt, src_st, 0, &col, max_c);
        }
    }
}

fn renderCtrlPJobsTab(
    fa: std.mem.Allocator,
    panel_win: vaxis.Window,
    state: *TuiAppState,
    tokens: ThemeTokens,
    body_top: u16,
    rows: usize,
    pw: usize,
) !void {
    state.panel.jobs_vp.total_items = state.jobs.items.len;
    if (state.focus_layout and state.jobs.items.len == 0) {
        const msg = if (state.req_jobs_list != null) state.language().text("Loading jobs…", "正在加载后台任务…") else if (std.mem.eql(u8, state.panel.statusSlot(), "Refresh failed")) state.language().text("Job list unavailable", "无法获取任务列表") else state.language().text("No background jobs", "暂无后台任务");
        try drawField(fa, panel_win, body_top, 3, pw, msg, .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true });
        return;
    }
    const job_rows = if (rows > 1) rows - 1 else 1;
    state.panel.jobs_vp.ensureVisible(job_rows);
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const hdr_win = panel_win.child(.{ .x_off = 0, .y_off = body_top, .width = panel_win.width, .height = 1 });
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_secondary, .bg = hdr_bg } });
    // The heading and the data rows use exactly the same boundaries.
    const job_cols = if (pw >= 58) [_]usize{ 3, 12, 24, 36, 47 } else if (pw >= 42) [_]usize{ 3, 10, 19, 29, 38 } else [_]usize{ 3, 10, 10, 20, 28 };
    const header_style: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = hdr_bg, .bold = true };
    for ([_][]const u8{ "ID", "PGID", (state.language().text("STATUS", "状态")), (state.language().text("ELAPSED", "用时")), (state.language().text("COMMAND", "命令")) }, 0..) |name, i| {
        const end = if (i + 1 < job_cols.len) job_cols[i + 1] - 1 else pw;
        try drawField(fa, hdr_win, 0, job_cols[i], end, name, header_style);
    }
    if (state.jobs.items.len == 0) {
        const empty_txt = try truncateUtf8ToWidth(fa, "  No active background -pgid jobs. Press r to refresh.", pw);
        _ = panel_win.printSegment(.{
            .text = empty_txt,
            .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
        }, .{ .row_offset = body_top + 1 });
        return;
    }

    var r: usize = 0;
    while (r < job_rows and state.panel.jobs_vp.scroll_offset + r < state.jobs.items.len) : (r += 1) {
        const jidx = state.panel.jobs_vp.scroll_offset + r;
        const job = state.jobs.items[jidx];
        const is_sel = (jidx == state.panel.jobs_vp.selected);
        var dur_buf: [24]u8 = undefined;
        const dur_s = formatDurationCompact(&dur_buf, job.elapsed_ms);
        const st_s: []const u8 = if (job.running) state.language().text("running", "运行中") else if (job.exit_code == 0) state.language().text("Done", "已完成") else if (state.language() == .zh) try fa.print("退出 {d}", .{job.exit_code}) else try fa.print("exit {d}", .{job.exit_code});
        const cmd_raw = if (job.command.len > 0) job.command else job.label;
        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const jst: vaxis.Style = if (is_sel)
            tokens.selectionStyle()
        else
            tokens.cardStyle();
        const jrow_y: u16 = body_top + 1 + @as(u16, @intCast(r));
        const jwin = panel_win.child(.{ .x_off = 0, .y_off = jrow_y, .width = panel_win.width, .height = 1 });
        jwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = jst });

        var col: u16 = 0;
        const max_c: u16 = @intCast(pw);
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) jst else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        printSegAdv(jwin, Glyph.selection(is_sel), ptr_st, 0, &col, max_c);
        try drawField(fa, jwin, 0, job_cols[0], job_cols[1] - 1, try fa.print("#{d}", .{job.id}), jst);
        try drawField(fa, jwin, 0, job_cols[1], job_cols[2] - 1, try fa.print("{d}", .{job.pgid}), jst);

        const pill_fg: vaxis.Color = if (job.running) tokens.ok else if (job.exit_code == 0) tokens.fg_muted else tokens.err;
        const pill_bg: vaxis.Color = if (is_sel) row_bg else if (job.running) tokens.bg_ok_soft else if (job.exit_code == 0) tokens.bg_card_header else tokens.bg_err_soft;
        const pill_st: vaxis.Style = if (tokens.mode == .no_color) jst else .{ .fg = pill_fg, .bg = pill_bg, .bold = job.running or job.exit_code != 0 };
        try drawField(fa, jwin, 0, job_cols[2], job_cols[3] - 1, st_s, pill_st);
        try drawField(fa, jwin, 0, job_cols[3], job_cols[4] - 1, dur_s, jst);
        try drawField(fa, jwin, 0, job_cols[4], pw, std.mem.sliceTo(cmd_raw, '\n'), jst);
    }
}

// Keep the unit anchored when samples arrive. A missing sample has
// one placeholder and no trailing detail.
fn usageRate(fa: std.mem.Allocator, value: []const u8, detail: []const u8) ![]const u8 {
    const padding = "    "[0..4 -| utf8DisplayWidth(value)];
    return fa.print("{s}{s} tok/s{s}{s}", .{ padding, value, if (detail.len > 0) "  " else "", detail });
}

/// Read-only pages have no selection cursor. Clamp the scroll offset to
/// the available rows without pulling it back to the first entry every frame.
fn renderFocusContext(fa: std.mem.Allocator, win: vaxis.Window, state: *TuiAppState, tokens: ThemeTokens, top: u16, rows: usize, pw: usize) !void {
    const ct = state.ctx_telemetry;
    const prompt = state.prompt_tokens;
    const capacity = if (ct.loaded and ct.context_window > 0) ct.context_window else state.active_context_window;
    const cache_known = prompt > 0 and (state.cache_reported or state.cached_tokens > 0);
    const last_rate: u32 = if (rateSampleTooShort(state.completion_tokens, state.tok_per_sec)) 0 else state.tok_per_sec;
    const rate = try rateLabel(fa, last_rate, state.speed_estimated);
    const active = state.decode_start_ms != null and state.is_running;
    const metrics = state.md.turn_metrics.items;
    const last = metrics.len -| 1;
    const index = @min(state.metric_index orelse last, last);
    const turn = if (metrics.len > 0) metrics[index] else md_mod.TurnMetrics{};
    const latest = index == last;
    const title = if (metrics.len > 0) try state.language().print(fa, "Turn {d} / {d}", "第 {d} / {d} 轮", .{ index + 1, metrics.len }) else state.language().text("No turns yet", "暂无回合记录");
    const speed = turnRate(turn);
    const turn_rate = try rateLabel(fa, speed, turn.live_rate > 0 or turn.rate_estimated);
    const fmt_prompt = if (prompt > 0) try fa.print("{s}{d} / {d} tokens", .{ if (state.prompt_estimated) "~" else "", prompt, capacity }) else state.language().text("No prompt usage yet", "暂无请求用量");
    const live = state.language().text("Live estimate", "实时估算");
    const turn_detail = if (latest and active) live else if (turn.decode_seconds > 0)
        try state.language().print(fa, "{d} out / {d:.2}s", "输出 {d} / {d:.2}s", .{ turn.timed_tokens, turn.decode_seconds })
    else
        "";
    const call_detail = if (active) live else if (latest and state.completion_tokens > 0)
        try state.language().print(fa, "{s}{d} output tokens", "{s}{d} 个输出 tokens", .{ if (state.speed_estimated) "~" else "", state.completion_tokens })
    else
        "";
    const stats = [_]struct { name: []const u8, value: []const u8 = "" }{
        .{ .name = title },
        .{ .name = state.language().text("Turn decode", "本轮解码"), .value = try usageRate(fa, turn_rate, turn_detail) },
        .{ .name = state.language().text("Context", "上下文"), .value = if (turn.prompt > 0) try fa.print("{s}{d} / {d} tokens", .{ if (turn.prompt_estimated) "~" else "", turn.prompt, turn.window }) else if (latest) fmt_prompt else "—" },
        .{ .name = state.language().text("Cache hit", "缓存命中"), .value = if (turn.cache_inputs > 0) try state.language().print(fa, "{d:>3}%   {d} / {d} tokens reused", "{d:>3}%   复用 {d} / {d} tokens", .{ turn.cache_hits *| 100 / turn.cache_inputs, turn.cache_hits, turn.cache_inputs }) else if (latest and cache_known) try state.language().print(fa, "{d:>3}%   {d} / {d} tokens reused", "{d:>3}%   复用 {d} / {d} tokens", .{ state.kv_pct, state.cached_tokens, prompt }) else "—" },
        .{ .name = if (latest and active) state.language().text("Current call", "当前调用") else state.language().text("Last call", "最近调用"), .value = if (latest) try usageRate(fa, rate, call_detail) else if (turn.last_rate > 0) try usageRate(fa, try rateLabel(fa, turn.last_rate, false), "") else "—" },
        .{ .name = state.language().text("First delta", "首个增量"), .value = if (turn.first_delta_ms) |ms| try fa.print("{d} ms", .{ms}) else "—" },
        .{ .name = state.language().text("Tool time", "工具累计"), .value = if (turn.tool_ms) |ms| try fa.print("{d} ms", .{ms}) else "—" },
        .{ .name = state.language().text("Reasoning tokens", "推理 tokens"), .value = if (turn.reasoning) |n| try fa.print("{d}", .{n}) else "—" },
        .{ .name = state.language().text("Current model", "当前模型"), .value = state.activeModel() },
        .{ .name = state.language().text("Current settings", "当前设置"), .value = try state.language().print(fa, "Effort {s}   Output limit {d} tokens", "思考强度 {s}   输出上限 {d} tokens", .{ settingValue(state, .effort, state.activeEffortStr()), state.active_max_output_tokens }) },
        .{ .name = state.language().text("Session budget", "会话预算") },
        .{ .name = state.language().text("Est. context", "上下文估算"), .value = if (ct.loaded) try state.language().print(fa, "~{d} / {d} tokens   ~{d} left", "~{d} / {d} tokens   剩余 ~{d}", .{ ct.total_est_tokens, capacity, capacity -| ct.total_est_tokens }) else state.language().text("Unavailable", "暂无估算") },
        .{ .name = state.language().text("Breakdown", "构成"), .value = try state.language().print(fa, "~{d} instructions & tools   ~{d} history ({d} messages)", "指令和工具 ~{d}   历史 ~{d}（{d} 条消息）", .{ ct.l0_est_tokens, ct.l1_est_tokens, ct.l1_message_count }) },
        .{ .name = state.language().text("Compaction", "压缩"), .value = try state.language().print(fa, "{s:<5}   {d} compactions   {d} prunes", "{s:<5}   压缩 {d} 次   裁剪 {d} 次", .{ state.panel.field(.compaction_enabled).value(), ct.compaction_count, ct.prune_count }) },
        .{ .name = state.language().text("Reserve", "预留"), .value = try state.language().print(fa, "{d} tokens reserved   {d} recent tokens kept", "预留 {d} tokens   近期保留 {d} tokens", .{ ct.reserve_tokens, ct.keep_recent_tokens }) },
        .{ .name = state.language().text("Session usage", "累计用量"), .value = try state.language().print(fa, "{d} input   {d} output tokens", "输入 {d}   输出 {d} tokens", .{ state.session_total_prompt_tokens, state.session_total_completion_tokens }) },
    };
    const vp = &state.panel.readonly_vp;
    vp.total_items = if (ct.loaded) stats.len else 12;
    vp.scrollBy(0, rows);
    // Size the label column to the longest label so none is cut while its value column has room.
    var label_w: usize = 0;
    for (stats) |entry| {
        if (entry.value.len > 0) label_w = @max(label_w, utf8DisplayWidth(entry.name));
    }
    const value_x = @min(@max(@as(usize, 19), label_w + 5), pw * 3 / 5);
    for (stats[vp.scroll_offset..@min(vp.total_items, vp.scroll_offset + rows)], 0..) |entry, i| {
        const y: u16 = top + @as(u16, @intCast(i));
        if (entry.value.len == 0) {
            try drawPanelSection(fa, win, tokens, y, 0, pw, entry.name);
        } else {
            try drawField(fa, win, y, 3, value_x - 1, entry.name, .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card });
            try drawField(fa, win, y, value_x, pw, entry.value, tokens.cardStyle());
        }
    }
}

fn renderCtrlPContextTab(
    fa: std.mem.Allocator,
    panel_win: vaxis.Window,
    state: *TuiAppState,
    tokens: ThemeTokens,
    body_top: u16,
    rows: usize,
    pw: usize,
) !void {
    if (state.focus_layout) return renderFocusContext(fa, panel_win, state, tokens, body_top, rows, pw);
    const ct = state.ctx_telemetry;
    const eff_win: u64 = if (ct.loaded and ct.context_window > 0) ct.context_window else state.active_context_window;
    const eff_used_tok: u64 = if (state.prompt_tokens > 0) state.prompt_tokens else if (ct.loaded) ct.total_est_tokens else 0;
    const eff_ctx_pct: u32 = if (state.prompt_tokens > 0) state.ctx_pct else if (ct.loaded) ct.utilization_pct else 0;
    const eff_cached_tok: u64 = if (state.cached_tokens > 0) state.cached_tokens else if (ct.loaded) @max(ct.last_cached_tokens, ct.last_cache_n) else 0;
    const eff_kv_pct: u32 = if (state.prompt_tokens > 0) state.kv_pct else if (ct.loaded) ct.kv_hit_pct else 0;
    const sha_slice: []const u8 = if (ct.l0_prefix_hex_len > 0) ct.l0_prefix_hex[0..@min(ct.l0_prefix_hex_len, 12)] else "-";

    var ptok_b: [24]u8 = undefined;
    var ctok_b: [24]u8 = undefined;
    var wtok_b: [24]u8 = undefined;

    const total_lines: usize = 9;
    state.panel.readonly_vp.total_items = total_lines;
    state.panel.readonly_vp.scrollBy(0, rows);

    const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card, .bold = true };
    const hdr_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
    const bar_accent_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.border_focus, .bg = tokens.bg_card, .bold = true };
    const ctx_bar_fg: vaxis.Color = if (eff_ctx_pct >= 85) tokens.err else if (eff_ctx_pct >= 65) tokens.warn else tokens.fg_secondary;
    const max_c: u16 = @intCast(pw);

    var r: usize = 0;
    while (r < rows and state.panel.readonly_vp.scroll_offset + r < total_lines) : (r += 1) {
        const line_idx = state.panel.readonly_vp.scroll_offset + r;
        const draw_y: u16 = body_top + @as(u16, @intCast(r));
        var col: u16 = 0;
        switch (line_idx) {
            0 => {
                printSegAdv(panel_win, "  ▎ ", bar_accent_st, draw_y, &col, max_c);
                printSegAdv(panel_win, "Context & Cache Telemetry", hdr_st, draw_y, &col, max_c);
            },
            1 => {
                printSegAdv(panel_win, "  Window   ", lbl_st, draw_y, &col, max_c);
                renderGaugeCells(panel_win, draw_y, &col, max_c, eff_ctx_pct, 16, ctx_bar_fg, tokens, tokens.bg_card);
                const pct_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = ctx_bar_fg, .bg = tokens.bg_card, .bold = true };
                printSegAdv(panel_win, try fa.print(" {d:>3}%", .{eff_ctx_pct}), pct_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print("   {s:>7} / {s:>7} tok", .{
                    formatCompactTokens(&ptok_b, eff_used_tok),
                    formatCompactTokens(&wtok_b, eff_win),
                }), tokens.cardStyle(), draw_y, &col, max_c);
            },
            2 => {
                printSegAdv(panel_win, "  Cache    ", lbl_st, draw_y, &col, max_c);
                renderGaugeCells(panel_win, draw_y, &col, max_c, eff_kv_pct, 16, tokens.accent, tokens, tokens.bg_card);
                const kv_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card, .bold = true };
                printSegAdv(panel_win, try fa.print(" {d:>3}%", .{eff_kv_pct}), kv_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print("   {s:>7} cached · branch #{d}", .{
                    formatCompactTokens(&ctok_b, eff_cached_tok),
                    state.branch_generation,
                }), tokens.cardStyle(), draw_y, &col, max_c);
            },
            3 => {
                printSegAdv(panel_win, "  L0 Pfx   ", lbl_st, draw_y, &col, max_c);
                if (!state.focus_layout) {
                    printSegAdv(panel_win, try fa.print("A:{d}B + B:{d}B + tools:{d}B (~{d} tok) sha:{s}", .{ ct.l0_a_bytes, ct.l0_b_bytes, ct.l0_tools_json_bytes, ct.l0_est_tokens, sha_slice }), tokens.cardStyle(), draw_y, &col, max_c);
                    continue;
                }
                printSegAdv(panel_win, try fa.print("A:{d:>6}B  B:{d:>6}B  tools:{d:>6}B (~{d:>6} tok) sha:{s}", .{
                    ct.l0_a_bytes,
                    ct.l0_b_bytes,
                    ct.l0_tools_json_bytes,
                    ct.l0_est_tokens,
                    sha_slice,
                }), tokens.cardStyle(), draw_y, &col, max_c);
            },
            4 => {
                printSegAdv(panel_win, "  L1 Hist  ", lbl_st, draw_y, &col, max_c);
                if (!state.focus_layout) {
                    printSegAdv(panel_win, try fa.print("{d} msgs · {d} segs · {d}B (~{d} tok)", .{ ct.l1_message_count, ct.l1_segments, ct.l1_bytes, ct.l1_est_tokens }), tokens.cardStyle(), draw_y, &col, max_c);
                    continue;
                }
                printSegAdv(panel_win, try fa.print("{d:>6} msgs · {d:>6} segs · {d:>9}B (~{d:>6} tok)", .{
                    ct.l1_message_count,
                    ct.l1_segments,
                    ct.l1_bytes,
                    ct.l1_est_tokens,
                }), tokens.cardStyle(), draw_y, &col, max_c);
            },
            5 => {
                printSegAdv(panel_win, "  Output   ", lbl_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print("{d:>7} tok · ", .{state.completion_tokens}), tokens.cardStyle(), draw_y, &col, max_c);
                const tps_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card, .bold = true };
                printSegAdv(panel_win, try fa.print("{d:>5} tok/s", .{state.tok_per_sec}), tps_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print(" · q(steer:{d:>3} follow:{d:>3})", .{ ct.steer_queued, ct.follow_up_queued }), tokens.cardStyle(), draw_y, &col, max_c);
            },
            6 => {
                printSegAdv(panel_win, "  ▎ ", bar_accent_st, draw_y, &col, max_c);
                printSegAdv(panel_win, "Governance & Model", hdr_st, draw_y, &col, max_c);
            },
            7 => {
                printSegAdv(panel_win, "  Model    ", lbl_st, draw_y, &col, max_c);
                const mod_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
                const effort_x: u16 = @intCast(@min(44, @max(23, pw / 2)));
                try drawField(fa, panel_win, draw_y, col, effort_x - 1, state.activeModel(), mod_st);
                col = effort_x;
                printSegAdv(panel_win, " · effort ", tokens.cardStyle(), draw_y, &col, max_c);
                const eff_s = state.activeEffortStr();
                const eff_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.effortColor(eff_s), .bg = tokens.bg_card, .bold = true };
                try drawField(fa, panel_win, draw_y, col, col + 6, eff_s, eff_st);
                col += 6;
                printSegAdv(panel_win, try fa.print(" · {s}", .{state.capsSummary()}), .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            },
            8 => {
                printSegAdv(panel_win, "  Policy   ", lbl_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print("prunes:{d:>4} · compacts:{d:>4} · ", .{ ct.prune_count, ct.compaction_count }), tokens.cardStyle(), draw_y, &col, max_c);
                const reg_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = if (ct.cache_regressions > 0) tokens.warn else tokens.fg_primary, .bg = tokens.bg_card, .bold = ct.cache_regressions > 0 };
                printSegAdv(panel_win, try fa.print("cache_reg:{d:>4}", .{ct.cache_regressions}), reg_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print(" · resv:{d}k/keep:{d}k", .{ ct.reserve_tokens / 1000, ct.keep_recent_tokens / 1000 }), .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            },
            else => {},
        }
    }
}

fn renderCtrlPStatusTab(
    fa: std.mem.Allocator,
    panel_win: vaxis.Window,
    state: *TuiAppState,
    tokens: ThemeTokens,
    body_top: u16,
    rows: usize,
    pw: usize,
) !void {
    const skill_cnt: usize = state.at_skill_count;
    const ver = if (state.chrome.version().len > 0) state.chrome.version() else "0.5.0";
    const unknown_line: []const u8 = if (state.unknown_calls.items.len > 0)
        try fa.print("  Unresolved {d} call(s): {s} (run /reconcile)", .{ state.unknown_calls.items.len, state.unknown_calls.items[0] })
    else
        "  Unresolved 0 call(s) · WAL outcome tracking clean";
    const status_lines = [10][]const u8{
        "  ▎ Runtime",
        try fa.print("  Engine   zbit {s} (zig 0.17.1) · serve via UnixSocketPair", .{ver}),
        try fa.print("  State    running:{} · theme:{s} · view:{s} · perm:{s}", .{
            state.is_running,
            @tagName(state.panel.currentTheme()),
            @tagName(state.view_mode),
            state.panel.currentPerm(),
        }),
        if (state.focus_layout)
            try fa.print("  Exts     skills:{d:<5} · cmds:{d:<5} · rules:{d}", .{ skill_cnt, state.custom_commands.items.len, state.loaded_rules.items.len })
        else
            try fa.print("  Exts     skills:{d} · cmds:{d} · rules:{d}", .{ skill_cnt, state.custom_commands.items.len, state.loaded_rules.items.len }),
        "  ▎ Safety & Storage",
        try fa.print("  Policy   permissions={s} · wal.fsync_mode=full_barrier", .{
            state.panel.currentPerm(),
        }),
        unknown_line,
        "  ▎ Renderer",
        try fa.print("  Cache    VisualRowCache hits={d:<8} misses={d:<8} last={d}B", .{
            state.row_cache.hits,
            state.row_cache.misses,
            state.row_cache.last_build_bytes,
        }),
        try fa.print("  TTY      Cursor {s} · mouse {s}", .{ @tagName(state.composerCursorShape()), if (state.mouse_enabled) "on" else "off" }),
    };
    const session_lines = [_][]const u8{
        state.language().text("  ▎ Current session", "  ▎ 当前会话"),
        try state.language().print(fa, "   Workspace     {s}", "   工作区        {s}", .{state.workspaceName()}),
        try state.language().print(fa, "   Session       {s}   {d} turns   {d} queued", "   会话          {s}   {d} 轮   待发 {d} 条", .{ if (state.is_running) state.language().text("Running", "进行中") else state.language().text("Idle", "空闲"), state.md.turn_starts.items.len, state.queue.items.items.len }),
        try state.language().print(fa, "   Provider      {s}", "   服务商        {s}", .{state.activeProvider()}),
        try state.language().print(fa, "   Model         {s}", "   模型          {s}", .{state.activeModel()}),
        try state.language().print(fa, "   Permissions   {s}    Shift+Tab to change", "   权限          {s}    对话中按 Shift+Tab 切换", .{comp.optionLabel(state.language(), .permission_mode, state.panel.currentPerm())}),
        try state.language().print(fa, "   Extensions    {d} skills   {d} commands   {d} rules", "   扩展          {d} 个技能   {d} 条命令   {d} 条规则", .{ skill_cnt, state.custom_commands.items.len, state.loaded_rules.items.len }),
        if (state.unknown_calls.items.len > 0) try state.language().print(fa, "   Pending       {d} calls    /reconcile", "   待核对        {d} 个工具调用    /reconcile", .{state.unknown_calls.items.len}) else try state.language().print(fa, "   Recent files  {d} changed (up to 16 shown)", "   近期改动      {d} 个文件（最多显示 16 个）", .{state.chrome.modified_files.items.len}),
    };
    const ro_lines = try chrome.withPlan(fa, state, if (state.focus_layout) &session_lines else &status_lines);
    state.panel.readonly_vp.total_items = ro_lines.len;
    state.panel.readonly_vp.scrollBy(0, rows);

    const hdr_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
    const bar_accent_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.border_focus, .bg = tokens.bg_card, .bold = true };
    const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card, .bold = true };
    const max_c: u16 = @intCast(pw);

    var r: usize = 0;
    while (r < rows and state.panel.readonly_vp.scroll_offset + r < ro_lines.len) : (r += 1) {
        const raw_line = ro_lines[state.panel.readonly_vp.scroll_offset + r];
        const draw_y: u16 = body_top + @as(u16, @intCast(r));
        if (std.mem.startsWith(u8, raw_line, "  ▎ ")) {
            if (state.focus_layout) {
                try drawPanelSection(fa, panel_win, tokens, draw_y, 0, pw, raw_line["  ▎ ".len..]);
                continue;
            }
            var hcol: u16 = 0;
            printSegAdv(panel_win, "  ▎ ", bar_accent_st, draw_y, &hcol, max_c);
            printSegAdv(panel_win, try truncateUtf8ToWidth(fa, raw_line["  ▎ ".len..], pw -| 4), hdr_st, draw_y, &hcol, max_c);
            continue;
        }
        if (std.mem.indexOf(u8, raw_line, "──") != null) {
            _ = panel_win.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, raw_line, pw),
                .style = hdr_st,
            }, .{ .row_offset = draw_y });
            continue;
        }
        var col: u16 = 0;
        if (std.mem.startsWith(u8, raw_line, "  State    ")) {
            const perm = state.panel.currentPerm();
            printSegAdv(panel_win, "  State    ", lbl_st, draw_y, &col, max_c);
            printSegAdv(panel_win, "running:", .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            const run_fg = if (state.is_running) tokens.ok else tokens.fg_muted;
            const run_bg = if (tokens.mode == .no_color) tokens.bg_card else if (state.is_running) tokens.bg_ok_soft else tokens.bg_card_header;
            printSegAdv(panel_win, if (state.is_running) "true" else "false", .{ .fg = run_fg, .bg = run_bg, .bold = state.is_running }, draw_y, &col, max_c);
            col = 24;
            printSegAdv(panel_win, " · theme:", .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            printSegAdv(panel_win, @tagName(state.panel.currentTheme()), if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true }, draw_y, &col, max_c);
            col = 43;
            printSegAdv(panel_win, " · view:", .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            printSegAdv(panel_win, @tagName(state.view_mode), if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card }, draw_y, &col, max_c);
            col = 58;
            printSegAdv(panel_win, " · perm:", .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            const pbg = if (tokens.mode == .no_color) tokens.bg_card else tokens.permSoftBg(perm);
            printSegAdv(panel_win, perm, if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.permColor(perm), .bg = pbg, .bold = true }, draw_y, &col, max_c);
        } else if (std.mem.startsWith(u8, raw_line, "  Policy   permissions=")) {
            const perm = state.panel.currentPerm();
            printSegAdv(panel_win, "  Policy   ", lbl_st, draw_y, &col, max_c);
            printSegAdv(panel_win, "permissions=", .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            const pbg = if (tokens.mode == .no_color) tokens.bg_card else tokens.permSoftBg(perm);
            printSegAdv(panel_win, perm, if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.permColor(perm), .bg = pbg, .bold = true }, draw_y, &col, max_c);
            col = 34;
            printSegAdv(panel_win, " · wal.fsync_mode=full_barrier", tokens.cardStyle(), draw_y, &col, max_c);
        } else if (std.mem.startsWith(u8, raw_line, "  Unresolved ")) {
            const ok_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{
                .fg = if (state.unknown_calls.items.len > 0) tokens.warn else tokens.ok,
                .bg = tokens.bg_card,
                .bold = state.unknown_calls.items.len > 0,
            };
            printSegAdv(panel_win, try truncateUtf8ToWidth(fa, raw_line, pw), ok_st, draw_y, &col, max_c);
        } else if (std.mem.startsWith(u8, raw_line, "  " ++ Glyph.done ++ " ") or std.mem.startsWith(u8, raw_line, "  " ++ Glyph.active ++ " ") or std.mem.startsWith(u8, raw_line, "  " ++ Glyph.waiting ++ " ")) {
            const glyph_len = ("  " ++ Glyph.done ++ " ").len;
            const mark_fg = if (std.mem.startsWith(u8, raw_line, "  " ++ Glyph.done ++ " "))
                tokens.ok
            else if (std.mem.startsWith(u8, raw_line, "  " ++ Glyph.active ++ " "))
                tokens.accent
            else
                tokens.fg_muted;
            const mark_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = mark_fg, .bg = tokens.bg_card, .bold = true };
            printSegAdv(panel_win, raw_line[0..glyph_len], mark_st, draw_y, &col, max_c);
            printSegAdv(panel_win, try truncateUtf8ToWidth(fa, raw_line[glyph_len..], pw -| col), tokens.cardStyle(), draw_y, &col, max_c);
        } else {
            const line = try truncateUtf8ToWidth(fa, raw_line, pw);
            _ = panel_win.printSegment(.{ .text = line, .style = tokens.cardStyle() }, .{ .row_offset = draw_y });
        }
    }
}

fn settingsSaved(state: *const TuiAppState) bool {
    if (!state.focus_layout or state.panel.tab != .config or state.cfg_picker != null) return false;
    const msg = state.panel.statusSlot();
    return std.mem.eql(u8, msg, "Config saved") or std.mem.eql(u8, msg, "Model updated");
}

/// Fits a hint made of segments separated by two or more spaces into `max` columns by dropping
/// whole trailing segments (`* Star  ^F Filter` -> `* Star`) instead of cutting one mid-word.
/// Falls back to an ellipsis cut when even the first segment is too wide.
/// Returns a subslice of `text` or a frame-arena string.
fn fitHintSegments(fa: std.mem.Allocator, text: []const u8, max: usize) ![]const u8 {
    var end = text.len;
    while (utf8DisplayWidth(text[0..end]) > max) {
        const cut = std.mem.lastIndexOf(u8, text[0..end], "  ") orelse return truncateUtf8ToWidth(fa, text, max);
        end = std.mem.trimEnd(u8, text[0..cut], " ").len;
        if (end == 0) return truncateUtf8ToWidth(fa, text, max);
    }
    return text[0..end];
}

fn panelHint(state: *const TuiAppState, width: usize) []const u8 {
    const panel = &state.panel;
    if (state.cfg_picker) |pk| if (state.focus_layout and (pk.field == .model or pk.field == .provider)) {
        if (state.switching_model) return state.language().text("Checking model…", "正在验证模型…");
        if (state.service_notice.len != 0) return state.service_notice;
        if (pk.field == .model) return if (width >= 62) state.language().text("* Star  Ctrl+F Filter  Ctrl+R Sync", "* 收藏  Ctrl+F 筛选  Ctrl+R 刷新") else state.language().text("* Star  ^F Filter", "* 收藏  ^F 筛选");
    };
    if (state.cfg_picker) |pk| return if (pk.field == .theme or pk.field == .view) state.language().text("↑↓ Preview", "↑↓ 预览") else state.language().text("↑↓ Select", "↑↓ 选择");

    const msg = panel.statusSlot();
    switch (panel.tab) {
        .timeline => return timelineHints(state, width),
        .config => {
            if (msg.len > 0 and !std.mem.startsWith(u8, msg, "↑/↓ sel") and !std.mem.startsWith(u8, msg, "Config updated") and
                !settingsSaved(state)) return if (state.language() == .zh) localizedNotice(msg) else msg;
            const id = ConfigFieldId.fromIdx(panel.config_vp.selected) orelse return "";
            if (state.settingLocked(id)) return state.language().text("Locked", "此项已锁定");
            const lang = state.language();
            const can_step = state.canStepSetting(id);
            // Preserve the entry point to subpages even when only one hint fits.
            if (id == .view) {
                if (width < 32) return lang.text("Enter Layout", "Enter 布局");
                if (!can_step) return lang.text("Enter Layout", "Enter 宽度与布局");
                if (width < 48) return lang.text("←→  Enter Layout", "←→  Enter 布局");
                return lang.text("←→ Change   Enter Width & layout", "←→ 切换   Enter 宽度与布局");
            }
            if (id == .theme) {
                if (!can_step or width < 32) return lang.text("Enter Preview", "Enter 预览");
                if (width < 42) return lang.text("←→  Enter Preview", "←→  Enter 预览");
                return lang.text("←→ Change   Enter Preview", "←→ 切换   Enter 预览");
            }
            if (can_step) {
                if (id == .model) {
                    if (state.switching_model) return lang.text("Checking model…", "正在验证模型…");
                    if (width < 32) return lang.text("Enter List", "Enter 列表");
                    if (width < 38) return lang.text("←→  Enter List", "←→  Enter 列表");
                    if (width < 55) return lang.text("←→ Change   Enter Search", "←→ 切换   Enter 搜索");
                    return lang.text("←→ Change   Enter Search   r Refresh", "←→ 切换   Enter 搜索   r 刷新");
                }
                if (width < 32) return lang.text("←→  Enter", "←→  Enter");
                if (width < 42) return lang.text("←→  Enter Options", "←→  Enter 选项");
                if (id == .permission_mode) return lang.text("←→ Change   Approval policy", "←→ 切换   何时请求确认");
                if (id == .sandbox_enforcement) return lang.text("←→ Change   Command isolation", "←→ 切换   命令的系统级隔离");
                if (id == .compaction_enabled and !std.mem.eql(u8, panel.field(id).value(), "true")) return lang.text("←→ Change   Run /compact manually", "←→ 切换   用 /compact 手动压缩");
                if (width >= 62 and id == .smooth_timeline) return if (state.pacer.smooth)
                    lang.text("←→ Change   Smooth streaming", "←→ 切换   平滑显示流式回复")
                else
                    lang.text("←→ Change   Show deltas immediately", "←→ 切换   增量到达即显示");
                if (width >= 62 and id == .code_line_numbers) return lang.text("←→ Change   Code blocks only", "←→ 切换   仅影响代码块，差异保留行号");
                if (state.no_color and id == .shimmer) return lang.text("←→ Change   NO_COLOR active", "←→ 切换   当前为无彩色模式");
                if (id == .shimmer) return lang.text("←→ Change   Spinner, tint, step motion", "←→ 切换   转圈、文字流光和步骤展开收起");
                return lang.text("←→ Change   Enter Options", "←→ 切换   Enter 选项");
            }
            return switch (id) {
                .model => if (width >= 62) state.language().text("↑↓ Select   Enter Model   r Refresh", "↑↓ 选择   Enter 切换模型   r 刷新") else state.language().text("Enter Model", "Enter 切换模型"),
                .provider => state.language().text("Enter Manage", "Enter 管理服务商"),
                .provider_api_key, .provider_base_url => state.language().text("Enter Edit", "Enter 编辑"),
                .effort => state.language().text("Enter Set up provider", "Enter 配置模型服务"),
                else => state.language().text("↑↓ Select   Enter Choose", "↑↓ 选择   Enter 选择"),
            };
        },
        .jobs => {
            if (msg.len > 0 and !std.mem.startsWith(u8, msg, "↑/↓ select")) return if (state.language() == .zh) localizedNotice(msg) else msg;
            if (state.jobs.items.len == 0) return (state.language().text("r refresh", "r 刷新"));
            const job = state.jobs.items[@min(panel.jobs_vp.selected, state.jobs.items.len - 1)];
            return if (job.running) (state.language().text("↑↓ select · x stop group · r refresh", "↑↓ 选择 · x 停止任务组 · r 刷新")) else (state.language().text("↑↓ select · r refresh", "↑↓ 选择 · r 刷新"));
        },
        .context => {
            if (msg.len > 0 and !std.mem.eql(u8, msg, "↑/↓ scroll")) return if (state.language() == .zh) localizedNotice(msg) else msg;
            if (state.md.turn_metrics.items.len > 1) return state.language().text("←→ Turn · ↑↓ Scroll · r Refresh", "←→ 回合 · ↑↓ 滚动 · r 刷新");
            return if (panel.readonly_vp.total_items > panel.bodyRows()) (state.language().text("↑↓ scroll · r refresh", "↑↓ 滚动 · r 刷新")) else (state.language().text("r refresh", "r 刷新"));
        },
        .status, .help => return if (panel.readonly_vp.total_items > panel.bodyRows()) (state.language().text("↑↓ scroll", "↑↓ 滚动")) else "",
    }
}

fn timelineHints(state: *const TuiAppState, width: usize) []const u8 {
    const sel = state.panel.timeline_vp.selected;
    const undo = state.timeline_before_edit != null;
    if (state.panel.timeline_nested) {
        const lang = state.language();
        if (state.timeline_prefs_dirty and std.mem.eql(u8, state.notice(), "failed to save timeline prefs"))
            return lang.text("Save failed · Enter retry", "保存失败 · Enter 重试");
        if (sel == 1) return if (width < 48) lang.text("Space Toggle", "空格 切换") else lang.text("Space Expand / collapse", "空格 展开或收起");
        if (state.panel.timeline_advanced_open and sel >= 2 and sel <= 5) {
            if (state.timeline_prefs.detail.category(@fromBackingInt(@as(u8, @intCast(sel - 2)))).placement == .hidden) return lang.text("v Show", "v 显示");
            if (width < 48) {
                if (sel == 5) return lang.text("v Show g Group", "v显 g组");
                return lang.text("v/g/f", "v显 g组 f折");
            }
            if (sel == 5) return lang.text("v Show  g Group", "v 显示  g 分组");
            return lang.text("v Show  g Group  f Fold", "v 显示  g 分组  f 折叠");
        }
        if (width < 42) return if (undo) lang.text("u Undo", "u 撤销") else lang.text("←→ Set", "←→ 切换");
        if (width < 48) return if (undo) lang.text("←→  u Undo", "←→  u 撤销") else lang.text("↑↓  ←→ Change", "↑↓  ←→ 切换");
        return if (undo) lang.text("←→ Change  u Undo  r Reset", "←→ 切换  u 撤销  r 重置") else lang.text("↑↓ Select  ←→ Change  r Reset", "↑↓ 选择  ←→ 切换  r 重置");
    }
    if (width < 62) {
        if (undo) return (state.language().text("u undo · r reset", "u 撤销 · r 重置"));
        if (sel == 1) return (state.language().text("Enter toggle", "Enter 切换"));
        if (state.panel.timeline_advanced_open and sel >= 2 and sel <= 5) return (state.language().text("v show · g group · f fold", "v 显示 · g 分组 · f 折叠"));
        return state.language().text("←→ Change · r Reset", "←→ 切换 · r 重置");
    }
    if (sel == 1) return if (undo) (state.language().text("Enter toggle · u undo", "Enter 切换 · u 撤销")) else (state.language().text("Enter toggle", "Enter 切换"));
    if (state.panel.timeline_advanced_open and sel >= 2 and sel <= 5)
        return if (undo) (state.language().text("v show · g group · f fold · u undo", "v 显示 · g 分组 · f 折叠 · u 撤销")) else (state.language().text("v show · g group · f fold", "v 显示 · g 分组 · f 折叠"));
    return if (undo) state.language().text("←→ Change · r Reset · u Undo", "←→ 切换 · r 重置 · u 撤销") else state.language().text("←→ Change · r Reset", "←→ 切换 · r 重置");
}

fn presetName(lang: theme.Language, preset: theme.TimelinePreset) []const u8 {
    return switch (preset) {
        .text_only => lang.text("Text", "仅消息"),
        .quiet => lang.text("Quiet", "简洁"),
        .compact => lang.text("Compact", "精简"),
        .detailed => lang.text("Detailed", "详细"),
        .everything => lang.text("All", "全部"),
    };
}

fn presetHint(lang: theme.Language, preset: theme.TimelinePreset) []const u8 {
    return switch (preset) {
        .text_only => lang.text("Show messages only", "只看对话"),
        .quiet => lang.text("File edits only", "只保留文件修改"),
        .compact => lang.text("Group and fold steps", "合并步骤，收起详情"),
        .detailed => lang.text("Show separate steps", "分开显示命令和修改"),
        .everything => lang.text("Expand all details", "展开所有步骤与思考"),
    };
}
// Render a small, deterministic turn from the same placement and fold
// settings as the real timeline, including when the conversation is empty.
fn renderTimelineSample(fa: std.mem.Allocator, win: vaxis.Window, state: *const TuiAppState, t: ThemeTokens) !void {
    if (win.height < 2 or win.width < 6) return;
    const lang = state.language();
    const detail = state.timeline_prefs.detail;
    const muted: vaxis.Style = .{ .fg = t.fg_secondary, .bg = t.bg_card };
    const text = t.cardStyle();
    const text_x = 1 + Layout.timeline_col_offset;
    const title = if (win.height >= 5) @as(u16, 1) else 0;
    if (title == 1) try drawField(fa, win, 0, 1, win.width, lang.text("Preview", "预览"), muted);
    const sent = sentMessageStyle(t, true);
    win.child(.{ .y_off = title, .height = 1 }).fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = sent });
    try drawField(fa, win, title, text_x, win.width, lang.text("Fix the tests", "修复测试"), .{ .fg = t.fg_primary, .bg = sent.bg, .bold = true });
    var y = title + 1;
    const Step = struct { mark: []const u8, setting: theme.TimelineCategorySetting, label: []const u8, body: []const u8 };
    const steps = [_]Step{
        .{ .mark = Glyph.done, .setting = detail.thinking, .label = lang.text("Thought", "思考"), .body = lang.text("Check the failure", "检查失败原因") },
        .{ .mark = md_mod.toolSemanticIcon("read"), .setting = detail.tools, .label = lang.text("Read test.zig", "读取 test.zig"), .body = "expect(n == 2)" },
        .{ .mark = md_mod.toolSemanticIcon("edit"), .setting = detail.edit, .label = lang.text("Edit test.zig", "修改 test.zig"), .body = "+ expect(n == 3)" },
        .{ .mark = md_mod.toolSemanticIcon("bash"), .setting = detail.shell, .label = "zig build test", .body = lang.text("Tests passed", "测试通过") },
    };
    var group_drawn = false;
    var grouped: usize = 0;
    for (steps) |step| {
        if (step.setting.placement == .grouped) grouped += 1;
    }
    const limit = win.height - 1;
    for (steps) |step| {
        if (step.setting.placement == .hidden or y >= limit) continue;
        if (step.setting.placement == .grouped and grouped > 1) {
            if (group_drawn) continue;
            try drawField(fa, win, y, 1, win.width, try lang.print(fa, Glyph.done ++ " Completed {d} steps", Glyph.done ++ " 已完成 {d} 步", .{grouped}), muted);
            group_drawn = true;
            y += 1;
            continue;
        }
        const open = step.setting.details == .expanded;
        try drawField(fa, win, y, 1, win.width, step.mark, muted);
        try drawField(fa, win, y, text_x, win.width, step.label, text);
        y += 1;
        if (open and y < limit) {
            try drawField(fa, win, y, 1, win.width, "╰", muted);
            try drawField(fa, win, y, text_x, win.width, step.body, muted);
            y += 1;
        }
    }
    try drawField(fa, win, y, text_x, win.width, lang.text("All tests pass.", "测试已全部通过。"), text);
}

fn renderCtrlPTimelineTab(
    fa: std.mem.Allocator,
    panel_win: vaxis.Window,
    state: *TuiAppState,
    tokens: ThemeTokens,
    body_top: u16,
    rows: usize,
    available: usize,
) !void {
    const split = state.panel.timeline_nested and available >= 64;
    const pw: usize = if (split) available - @min(31, available / 2 - 6) else available;
    if (split) try renderTimelineSample(fa, previewPane(panel_win, tokens, @intCast(pw), body_top, @intCast(rows)), state, tokens);
    const item_count: usize = if (state.panel.timeline_advanced_open) 11 else 7;
    state.panel.timeline_vp.total_items = item_count;
    if (state.panel.timeline_vp.selected >= item_count) state.panel.timeline_vp.selected = item_count - 1;

    const TlRowKind = enum {
        section_hdr,
        preset_slider,
        preset_desc,
        advanced_toggle,
        category_row,
        width_row,
        bool_row,
    };
    const TlRow = struct {
        kind: TlRowKind,
        label: []const u8 = "",
        sel_idx: ?usize = null,
        cat: theme.TimelineCategory = .shell,
        bool_val: bool = false,
    };

    var tl_rows: std.ArrayList(TlRow) = .empty;
    var sel_visual_row: usize = 0;

    const detail_header = if (state.focus_layout)
        try state.language().print(fa, "Detail  ·  {s}", "显示详细度  ·  {s}", .{if (state.language() == .zh) localizedNotice(state.timelineSource()) else state.timelineSource()})
    else
        "Timeline detail";
    try tl_rows.append(fa, .{ .kind = .section_hdr, .label = detail_header });
    if (state.panel.timeline_vp.selected == 0) sel_visual_row = tl_rows.items.len;
    try tl_rows.append(fa, .{ .kind = .preset_slider, .label = (state.language().text("Preset", "预设")), .sel_idx = 0 });
    try tl_rows.append(fa, .{ .kind = .preset_desc });

    if (state.panel.timeline_vp.selected == 1) sel_visual_row = tl_rows.items.len;
    try tl_rows.append(fa, .{ .kind = .advanced_toggle, .sel_idx = 1 });

    var next_idx: usize = 2;
    if (state.panel.timeline_advanced_open) {
        const cats = [_]struct { cat: theme.TimelineCategory, lbl: []const u8 }{
            .{ .cat = .shell, .lbl = (state.language().text("Shell (bash/exec)", "终端命令")) },
            .{ .cat = .edit, .lbl = (state.language().text("Edit (edit/write/patch)", "文件修改")) },
            .{ .cat = .thinking, .lbl = (state.language().text("Thinking (reasoning)", "思考")) },
            .{ .cat = .tools, .lbl = (state.language().text("Other tools (read/grep/…)", "其他工具")) },
        };
        for (cats) |c| {
            if (state.panel.timeline_vp.selected == next_idx) sel_visual_row = tl_rows.items.len;
            try tl_rows.append(fa, .{ .kind = .category_row, .label = c.lbl, .cat = c.cat, .sel_idx = next_idx });
            next_idx += 1;
        }
    }

    try tl_rows.append(fa, .{ .kind = .section_hdr, .label = (state.language().text("Layout & Behavior", "布局与交互")) });
    const p = state.timeline_prefs;
    const flags = [_]bool{ false, p.fold_long_messages, p.changed_files, p.wrap_code, p.scroll_on_submit };
    for (state_mod.timeline_options[1..], flags, 0..) |opt, flag, i| {
        if (state.panel.timeline_vp.selected == next_idx) sel_visual_row = tl_rows.items.len;
        try tl_rows.append(fa, .{ .kind = if (i == 0) .width_row else .bool_row, .label = opt.label(state.language()), .bool_val = flag, .sel_idx = next_idx });
        next_idx += 1;
    }

    const vis_start = panelTop(&state.panel.timeline_top, tl_rows.items.len, rows, sel_visual_row);
    const bar_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.border_focus, .bg = tokens.bg_card, .bold = true };
    const hdr_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
    const max_c: u16 = @intCast(pw);
    const matched = p.detail.matchedPreset();

    var r: usize = 0;
    while (r < rows and vis_start + r < tl_rows.items.len) : (r += 1) {
        const item = tl_rows.items[vis_start + r];
        const draw_y: u16 = body_top + @as(u16, @intCast(r));
        if (item.kind == .section_hdr) {
            if (state.focus_layout) {
                try drawPanelSection(fa, panel_win, tokens, draw_y, 0, pw, item.label);
                continue;
            }
            var hcol: u16 = 0;
            printSegAdv(panel_win, "  ▎ ", bar_st, draw_y, &hcol, max_c);
            printSegAdv(panel_win, try truncateUtf8ToWidth(fa, item.label, pw -| 4), hdr_st, draw_y, &hcol, max_c);
            continue;
        }
        if (item.kind == .preset_desc) {
            const desc_txt = if (matched) |mp| (if (state.focus_layout) presetHint(state.language(), mp) else mp.summaryDesc()) else state.language().text("Custom visibility, grouping, and folding rules.", "自定义各类工具的展示方式");
            const shown = try truncateUtf8ToWidth(fa, try fa.print("     {s}", .{desc_txt}), pw);
            _ = panel_win.printSegment(.{ .text = shown, .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card, .italic = true } }, .{ .row_offset = draw_y });
            continue;
        }

        const is_sel = (item.sel_idx != null and item.sel_idx.? == state.panel.timeline_vp.selected);
        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const row_st: vaxis.Style = if (is_sel)
            tokens.selectionStyle()
        else
            tokens.cardStyle();
        const row_w = panel_win.child(.{ .x_off = 0, .y_off = @intCast(draw_y), .width = @intCast(pw), .height = 1 });
        row_w.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

        var col: u16 = 0;
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        printSegAdv(row_w, Glyph.selection(is_sel), ptr_st, 0, &col, max_c);
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_primary else tokens.fg_secondary, .bg = row_bg, .bold = is_sel };

        if (state.panel.timeline_nested) {
            const split_at = pw -| 3;
            if (item.kind == .category_row) {
                const stride: usize = if (pw < 34) 4 else 7;
                const start = pw -| (stride * 3 - 1);
                const cs = p.detail.category(item.cat);
                try drawField(fa, row_w, 0, col, start, item.label, lbl_st);
                const cells = [_][]const u8{
                    if (cs.placement == .hidden) "[ ]" else "[●]",
                    if (cs.placement == .hidden) " — " else if (cs.placement == .grouped) "[●]" else "[ ]",
                    if (cs.placement == .hidden or !theme.TimelineDetail.hasDetailsToggle(item.cat)) " — " else if (cs.details == .collapsed) "[●]" else "[ ]",
                };
                for (cells, 0..) |value, i| {
                    const x = start + i * stride;
                    try drawField(fa, row_w, 0, x, x + stride, value, ptr_st);
                    if (!std.mem.eql(u8, value, " — ")) state.bindHit(row_w, 0, x, x + 3, .{ .kind = .timeline, .index = item.sel_idx, .key = "vgf"[i] });
                }
                continue;
            }
            if (item.kind == .advanced_toggle) {
                state.bindHit(row_w, 0, 0, pw, .{ .kind = .timeline, .index = item.sel_idx, .key = ' ' });
                const open = state.panel.timeline_advanced_open;
                try drawField(fa, row_w, 0, col, pw, if (open) state.language().text("Tools −", "工具 −") else state.language().text("Tools & thinking  +", "工具与思考  +"), lbl_st);
                if (open) {
                    if (pw >= 34) try drawField(fa, row_w, 0, pw - 20, pw, state.language().text("Show   Group  Fold", "显示   分组   折叠"), lbl_st) else try drawField(fa, row_w, 0, pw -| 11, pw, " v   g   f", lbl_st);
                }
                continue;
            }
            const value = switch (item.kind) {
                .preset_slider => if (matched) |preset| presetName(state.language(), preset) else state.language().text("Custom", "自定义"),
                .width_row => switch (p.width) {
                    .focused => state.language().text("Focused", "紧凑"),
                    .comfortable => state.language().text("Comfort", "适中"),
                    .wide => state.language().text("Wide", "宽屏"),
                },
                else => if (item.bool_val) state.language().text("On", "开启") else state.language().text("Off", "关闭"),
            };
            const value_x = @min(24, pw -| 15);
            try drawField(fa, row_w, 0, col, value_x -| 1, item.label, lbl_st);
            try drawField(fa, row_w, 0, value_x, pw -| 5, value, row_st);
            try drawField(fa, row_w, 0, pw -| 5, pw, "‹  ›", ptr_st);
            state.bindHit(row_w, 0, pw -| 6, split_at, .{ .kind = .timeline, .index = item.sel_idx, .key = vaxis.Key.left });
            state.bindHit(row_w, 0, 0, pw, .{ .kind = .timeline, .index = item.sel_idx, .key = vaxis.Key.right });
            continue;
        }
        switch (item.kind) {
            .preset_slider => {
                if (state.focus_layout) {
                    printSegAdv(row_w, state.language().text("Preset   ", "预设     "), lbl_st, 0, &col, max_c);
                    if (pw >= 68) {
                        for (theme.TimelinePreset.all) |preset| {
                            const active = matched == preset;
                            const label = if (active) try fa.print("[{s}]", .{presetName(state.language(), preset)}) else try fa.print(" {s} ", .{presetName(state.language(), preset)});
                            const st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (active) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = active };
                            printSegAdv(row_w, label, st, 0, &col, max_c);
                            col +|= 1;
                        }
                    } else printSegAdv(row_w, if (matched) |preset| presetName(state.language(), preset) else state.language().text("Custom", "自定义"), row_st, 0, &col, max_c);
                    continue;
                }
                printSegAdv(row_w, "Preset    ", lbl_st, 0, &col, max_c);
                const active_stop: ?usize = if (matched) |mp| @backingInt(mp) else null;
                for (theme.TimelinePreset.all, 0..) |_, si| {
                    if (si > 0) {
                        const seg_fg = if (active_stop != null and si <= active_stop.?) tokens.accent else tokens.border;
                        printSegAdv(row_w, "───", if (tokens.mode == .no_color) row_st else .{ .fg = seg_fg, .bg = row_bg }, 0, &col, max_c);
                    }
                    const dot: []const u8 = if (active_stop != null and si == active_stop.?)
                        "◉"
                    else if (active_stop != null and si < active_stop.?)
                        "●"
                    else
                        "○";
                    const dot_fg = if (active_stop != null and si <= active_stop.?) tokens.accent else tokens.fg_muted;
                    printSegAdv(row_w, dot, if (tokens.mode == .no_color) row_st else .{ .fg = dot_fg, .bg = row_bg, .bold = (active_stop == si) }, 0, &col, max_c);
                }
                const pname = if (matched) |mp| mp.toStr() else "custom";
                printSegAdv(row_w, try fa.print("  {s}", .{pname}), if (tokens.mode == .no_color) row_st else .{ .fg = tokens.accent, .bg = row_bg, .bold = true }, 0, &col, max_c);
            },
            .advanced_toggle => {
                const arrow = if (state.focus_layout)
                    (if (state.panel.timeline_advanced_open) state.language().text("Advanced  −", "高级设置  −") else state.language().text("Advanced  +", "高级设置  +"))
                else if (state.panel.timeline_advanced_open) "▾ Advanced" else "▸ Advanced";
                printSegAdv(row_w, arrow, if (state.focus_layout) lbl_st else hdr_st, 0, &col, max_c);
                if (state.panel.timeline_advanced_open and pw >= 54) {
                    const hdr_col: u16 = @intCast(pw -| 22);
                    if (hdr_col > col + 1) {
                        var ccol = hdr_col;
                        printSegAdv(row_w, (state.language().text("Show  Group  Fold", "显示  分组   折叠")), if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_muted, .bg = row_bg }, 0, &ccol, max_c);
                    }
                } else if (!state.focus_layout) {
                    printSegAdv(row_w, " (per-category show / group / fold)", .{ .fg = tokens.fg_muted, .bg = row_bg }, 0, &col, max_c);
                }
            },
            .category_row => {
                const cs = p.detail.category(item.cat);
                const lbl_budget = if (pw >= 54) pw -| 27 else pw -| 14;
                printSegAdv(row_w, try truncateUtf8ToWidth(fa, item.label, lbl_budget), lbl_st, 0, &col, max_c);
                if (pw >= 54) {
                    var ccol: u16 = @intCast(pw -| 22);
                    const vis_txt = if (cs.placement != .hidden) "[●]" else "[○]";
                    const vis_fg = if (cs.placement != .hidden) tokens.ok else tokens.fg_muted;
                    printSegAdv(row_w, vis_txt, if (tokens.mode == .no_color) row_st else .{ .fg = vis_fg, .bg = row_bg, .bold = cs.placement != .hidden }, 0, &ccol, max_c);
                    printSegAdv(row_w, "   ", row_st, 0, &ccol, max_c);

                    const grp_on = (cs.placement == .grouped);
                    const grp_txt = if (cs.placement == .hidden) " —  " else if (grp_on) (state.language().text("[ON]", "[开]")) else "[  ]";
                    const grp_fg = if (cs.placement == .hidden) tokens.fg_muted else if (grp_on) tokens.accent else tokens.fg_muted;
                    printSegAdv(row_w, grp_txt, if (tokens.mode == .no_color) row_st else .{ .fg = grp_fg, .bg = row_bg, .bold = grp_on }, 0, &ccol, max_c);
                    printSegAdv(row_w, "   ", row_st, 0, &ccol, max_c);

                    const fold_on = (cs.details == .collapsed);
                    const fold_txt = if (!theme.TimelineDetail.hasDetailsToggle(item.cat) or cs.placement == .hidden) " —  " else if (fold_on) (state.language().text("[ON]", "[开]")) else "[  ]";
                    const fold_fg = if (!theme.TimelineDetail.hasDetailsToggle(item.cat) or cs.placement == .hidden) tokens.fg_muted else if (fold_on) tokens.accent else tokens.fg_muted;
                    printSegAdv(row_w, fold_txt, if (tokens.mode == .no_color) row_st else .{ .fg = fold_fg, .bg = row_bg, .bold = (theme.TimelineDetail.hasDetailsToggle(item.cat) and fold_on) }, 0, &ccol, max_c);
                } else {
                    const st_txt = if (cs.placement == .hidden) (state.language().text(" hidden", " 隐藏")) else if (cs.placement == .grouped) (state.language().text(" grouped", " 分组")) else (state.language().text(" separate", " 单独"));
                    try drawField(fa, row_w, 0, pw -| 10, pw, st_txt, .{ .fg = tokens.accent, .bg = row_bg });
                }
            },
            .width_row, .bool_row => {
                const is_width = item.kind == .width_row;
                const val_txt = if (state.focus_layout) (if (is_width) switch (p.width) {
                    .focused => state.language().text("Focused", "紧凑"),
                    .comfortable => state.language().text("Comfort", "适中"),
                    .wide => state.language().text("Wide", "宽屏"),
                } else if (item.bool_val) state.language().text("On", "开启") else state.language().text("Off", "关闭")) else if (is_width) p.width.toStr() else if (item.bool_val) "on" else "off";
                const val_fg = if (is_width) tokens.accent else if (item.bool_val) tokens.ok else tokens.fg_muted;
                const value_x = @min(@as(usize, 34), @max(@as(usize, 7), pw -| 12));
                try drawField(fa, row_w, 0, col, value_x - 1, item.label, lbl_st);
                try drawField(fa, row_w, 0, value_x, pw, val_txt, if (tokens.mode == .no_color) row_st else .{ .fg = val_fg, .bg = row_bg, .bold = is_width or item.bool_val });
            },
            else => {},
        }
    }
}

const HelpEntry = struct {
    is_hdr: bool = false,
    key: []const u8 = "",
    desc: []const u8 = "",
};

fn renderCtrlPHelpTab(
    fa: std.mem.Allocator,
    panel_win: vaxis.Window,
    state: *TuiAppState,
    tokens: ThemeTokens,
    body_top: u16,
    rows: usize,
    pw: usize,
) !void {
    var actions: [state_mod.discoverable.len]HelpEntry = undefined;
    for (state_mod.discoverable, 0..) |action, i| actions[i] = .{ .key = action.shortcut, .desc = action.label(state.language()) };
    const compose_entries = [_]HelpEntry{
        .{ .is_hdr = true, .key = (state.language().text("▎ Compose", "▎ 输入")) },
        .{ .key = "/", .desc = state.language().text("Search actions, settings and shortcuts", "搜索命令、设置或快捷键") },
        .{ .key = actions[0].key, .desc = actions[0].desc },
        .{ .key = "Enter", .desc = (state.language().text("Send (queued while running)", "发送，生成中加入队列")) },
        .{ .key = "Shift+Enter", .desc = (state.language().text("New line (Ctrl+J; Alt+Enter idle)", "换行，也可按 Ctrl+J")) },
        .{ .key = "Alt+Enter", .desc = (state.language().text("Steer / follow-up while running", "生成时插话或排队")) },
        .{ .key = "↑/↓", .desc = (state.language().text("Prompt history (first/last line)", "首行或末行浏览历史")) },
        .{ .key = "Esc", .desc = (state.language().text("Interrupt running turn (returns queue)", "停止本轮，保留队列")) },
        .{ .key = "Esc Esc", .desc = (state.language().text("Clear draft, or open Rewind panel", "清空草稿或打开回退")) },
        .{ .key = "Ctrl+U/K/W", .desc = state.language().text("Delete left / right / word", "删除左侧、右侧或前一个词") },
        .{ .key = "Ctrl+C", .desc = (state.language().text("Clear → interrupt → twice to quit", "清空、中断或连按两次退出")) },
        .{ .key = "PgUp/PgDn", .desc = (state.language().text("Scroll transcript (also mouse wheel)", "滚动对话，也可用滚轮")) },
    };
    const keybind_entries = [_]HelpEntry{
        .{ .is_hdr = true, .key = (state.language().text("▎ Keybindings", "▎ 快捷键")) },
        .{ .key = "Ctrl+P", .desc = if (state.focus_layout) state.language().text("Settings · a Appearance · t Timeline", "设置 · a 外观 · t 时间线") else "Toggle Config / Data panel" },
        .{ .key = "Shift+Tab", .desc = (state.language().text("Cycle permissions (ask / auto / full)", "切换权限模式")) },
        .{ .key = "Alt+E", .desc = (state.language().text("Cycle reasoning effort", "切换思考强度")) },
        .{ .key = "Ctrl+Q", .desc = (state.language().text("Focus queue · Tab mode · Esc back", "待发队列 · Tab 切换 · Esc 返回")) },
        .{ .key = "Alt+↑/↓", .desc = (state.language().text("Select step or output · Enter toggles", "选择步骤或输出行，按 Enter 展开或收起")) },
        .{ .key = if (state.focus_layout) state.language().text("Click row", "点击行") else state.language().text("Click ▸/▾", "点击 ▸/▾"), .desc = (state.language().text("Toggle step details", "点击步骤，展开或折叠详情")) },
    } ++ actions[1..].*;
    const approval_entries = [_]HelpEntry{
        .{ .is_hdr = true, .key = (state.language().text("▎ Approval", "▎ 授权")) },
        .{ .key = "y a n d", .desc = (state.language().text("Allow once / always / deny / note", "允许一次、会话允许、拒绝、说明")) },
        .{ .key = "t", .desc = (state.language().text("Toggle unified / split diff preview", "切换统一或并排差异")) },
        .{ .key = "f", .desc = (state.language().text("Fullscreen preview (Esc/f back)", "全屏预览，Esc 或 f 返回")) },
        .{ .key = "Ctrl+Click", .desc = (state.language().text("Open URL or workspace path", "打开链接或工作区路径")) },
    };
    const slash_entries = [_]HelpEntry{
        .{ .is_hdr = true, .key = (state.language().text("▎ Slash Commands & CLI", "▎ 命令")) },
        .{ .key = "/config", .desc = state.language().text("set <key> <value> or explain <key>", "set <键> <值> 或 explain <键>") },
        .{ .key = "/compact", .desc = state.language().text("Compress with optional [focus]", "压缩上下文 [压缩重点]") },
        .{ .key = "/provider", .desc = (state.language().text("Manage providers", "管理模型服务商")) },
        .{ .key = "/model", .desc = (state.language().text("Switch/refresh bound models", "切换或刷新模型")) },
        .{ .key = "/thinking", .desc = (state.language().text("Set reasoning effort level", "设置思考强度")) },
        .{ .key = "/permissions", .desc = (state.language().text("Set ask / auto / full-access", "设置操作权限")) },
        .{ .key = "/theme", .desc = (state.language().text("Switch color theme (live preview)", "预览和切换主题")) },
        .{ .key = "/resume", .desc = (state.language().text("Resume a saved workspace session", "恢复已保存的会话")) },
        .{ .key = "/rewind", .desc = (state.language().text("Rewind turns & files [turn] [--files]", "回退对话和文件 [轮次] [--files]")) },
        .{ .key = "/jobs /status", .desc = (state.language().text("Inspect jobs or runtime status", "查看后台任务或运行状态")) },
        if (state.focus_layout) HelpEntry{ .key = "/timeline", .desc = state.language().text("Presets, width and tool display", "预设、宽度和工具显示") } else HelpEntry{ .key = "CLI", .desc = "zbit run|provider|model|session|doctor" },
    };

    const shortcuts = [_]HelpEntry{
        .{ .key = "Ctrl+Y", .desc = state.language().text("Copy the latest reply", "复制最近回复") },
        .{ .key = "Ctrl+S", .desc = state.language().text("Stash, swap or retrieve draft", "暂存、交换或取回草稿") },
        .{ .key = "Ctrl+D", .desc = state.language().text("Review changes · r Rewind", "审阅改动 · r 回退") },
    };
    const extra: usize = if (state.focus_layout) shortcuts.len else 0;
    if (pw >= 96) {
        const left_all = compose_entries ++ approval_entries ++ shortcuts;
        const left_col = left_all[0 .. left_all.len - shortcuts.len + extra];
        const right_col = keybind_entries ++ slash_entries;
        const total_rows = @max(left_col.len, right_col.len);
        state.panel.readonly_vp.total_items = total_rows;
        state.panel.readonly_vp.scrollBy(0, rows);

        const mid_x: u16 = @intCast(pw / 2);
        const col_w: usize = @max(@as(usize, 12), @as(usize, mid_x) -| 1);
        const right_w: usize = @max(@as(usize, 12), pw -| (@as(usize, mid_x) + 1));

        var r: usize = 0;
        while (r < rows and state.panel.readonly_vp.scroll_offset + r < total_rows) : (r += 1) {
            const row_idx = state.panel.readonly_vp.scroll_offset + r;
            const draw_y: u16 = body_top + @as(u16, @intCast(r));
            if (row_idx < left_col.len) {
                try renderHelpEntry(fa, panel_win, draw_y, 0, col_w, left_col[row_idx], tokens, state.focus_layout);
            }
            _ = panel_win.printSegment(.{
                .text = "│",
                .style = .{ .fg = tokens.border, .bg = tokens.bg_card },
            }, .{ .row_offset = draw_y, .col_offset = mid_x });
            if (row_idx < right_col.len) {
                try renderHelpEntry(fa, panel_win, draw_y, mid_x + 1, right_w, right_col[row_idx], tokens, state.focus_layout);
            }
        }
        return;
    }

    const all_entries = compose_entries ++ keybind_entries ++ approval_entries ++ slash_entries ++ shortcuts;
    const single_col = all_entries[0 .. all_entries.len - shortcuts.len + extra];
    state.panel.readonly_vp.total_items = single_col.len;
    state.panel.readonly_vp.scrollBy(0, rows);
    var r: usize = 0;
    while (r < rows and state.panel.readonly_vp.scroll_offset + r < single_col.len) : (r += 1) {
        const ent = single_col[state.panel.readonly_vp.scroll_offset + r];
        const draw_y: u16 = body_top + @as(u16, @intCast(r));
        try renderHelpEntry(fa, panel_win, draw_y, 0, pw, ent, tokens, state.focus_layout);
    }
}

fn renderHelpEntry(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    row_off: u16,
    x_off: u16,
    max_w: usize,
    ent: HelpEntry,
    tokens: ThemeTokens,
    focus: bool,
) !void {
    const max_c: u16 = x_off +| @as(u16, @intCast(max_w));
    var col: u16 = x_off;
    if (ent.is_hdr) {
        if (focus) {
            const title = if (std.mem.startsWith(u8, ent.key, "▎ ")) ent.key["▎ ".len..] else ent.key;
            return drawPanelSection(fa, win, tokens, row_off, x_off, max_c, title);
        }
        const bar_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.border_focus, .bg = tokens.bg_card, .bold = true };
        const hdr_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
        printSegAdv(win, "  ", tokens.cardStyle(), row_off, &col, max_c);
        if (std.mem.startsWith(u8, ent.key, "▎ ")) {
            printSegAdv(win, "▎ ", bar_st, row_off, &col, max_c);
            printSegAdv(win, try truncateUtf8ToWidth(fa, ent.key["▎ ".len..], max_c -| col), hdr_st, row_off, &col, max_c);
        } else {
            printSegAdv(win, try truncateUtf8ToWidth(fa, ent.key, max_c -| col), hdr_st, row_off, &col, max_c);
        }
        return;
    }
    const chip_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const chip_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = chip_bg, .bold = true };
    printSegAdv(win, "  ", tokens.cardStyle(), row_off, &col, max_c);
    const chip = try fa.print(" {s} ", .{ent.key});
    const kw = utf8DisplayWidth(chip);
    printSegAdv(win, try truncateUtf8ToWidth(fa, chip, max_c -| col), chip_st, row_off, &col, max_c);
    const key_slot_w: usize = 15;
    if (kw < key_slot_w) {
        const pad_n = @min(key_slot_w - kw, max_c -| col);
        if (pad_n > 0) {
            const spaces = try fa.alloc(u8, pad_n);
            @memset(spaces, ' ');
            printSegAdv(win, spaces, tokens.cardStyle(), row_off, &col, max_c);
        }
    } else {
        printSegAdv(win, " ", tokens.cardStyle(), row_off, &col, max_c);
    }
    if (col < max_c) {
        const desc_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card };
        printSegAdv(win, try truncateUtf8ToWidth(fa, ent.desc, max_c -| col), desc_st, row_off, &col, max_c);
    }
}

fn clipUtf8Cols(text: []const u8, max_cols: usize) []const u8 {
    if (max_cols == 0 or text.len == 0) return "";
    if (utf8DisplayWidth(text) <= max_cols) return text;
    var used: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
        const next_pos = @min(text.len, pos + seq_len);
        const w = utf8DisplayWidth(text[pos..next_pos]);
        if (used + w > max_cols) break;
        used += w;
        pos = next_pos;
    }
    return text[0..pos];
}

fn printSegAdv(win: vaxis.Window, text: []const u8, style: vaxis.Style, row_off: u16, col_ptr: *u16, max_col: u16) void {
    if (text.len == 0 or col_ptr.* >= max_col) return;
    const shown = clipUtf8Cols(text, max_col -| col_ptr.*);
    if (shown.len == 0) return;
    _ = win.printSegment(.{ .text = shown, .style = style }, .{ .row_offset = row_off, .col_offset = col_ptr.*, .wrap = .none });
    col_ptr.* +|= win.gwidth(shown);
}

fn findIgnoreCaseSubstr(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn printMatchedText(
    win: vaxis.Window,
    text: []const u8,
    query: []const u8,
    base_st: vaxis.Style,
    match_st: vaxis.Style,
    row_off: u16,
    col_ptr: *u16,
    max_col: u16,
) void {
    if (query.len == 0) {
        printSegAdv(win, text, base_st, row_off, col_ptr, max_col);
        return;
    }
    if (findIgnoreCaseSubstr(text, query)) |m0| {
        const m1 = m0 + query.len;
        printSegAdv(win, text[0..m0], base_st, row_off, col_ptr, max_col);
        printSegAdv(win, text[m0..m1], match_st, row_off, col_ptr, max_col);
        printSegAdv(win, text[m1..], base_st, row_off, col_ptr, max_col);
        return;
    }
    var qi: usize = 0;
    var i: usize = 0;
    while (i < text.len and col_ptr.* < max_col) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const next_i = @min(text.len, i + seq_len);
        const is_hit = qi < query.len and next_i == i + 1 and std.ascii.toLower(text[i]) == std.ascii.toLower(query[qi]);
        if (is_hit) qi += 1;
        printSegAdv(win, text[i..next_i], if (is_hit) match_st else base_st, row_off, col_ptr, max_col);
        i = next_i;
    }
}

fn renderKeycapHintLine(
    win: vaxis.Window,
    row_off: u16,
    col_off: u16,
    max_col: u16,
    hint: []const u8,
    tokens: ThemeTokens,
    bg: vaxis.Color,
) void {
    if (tokens.mode == .no_color) {
        var col = col_off;
        printSegAdv(win, hint, tokens.mutedStyle(bg), row_off, &col, max_col);
        return;
    }
    const key_st: vaxis.Style = .{ .fg = tokens.fg_primary, .bg = bg, .bold = true };
    const desc_st: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = bg };
    var col = col_off;
    var it = std.mem.splitSequence(u8, hint, " · ");
    var first = true;
    while (it.next()) |seg| {
        if (!first) printSegAdv(win, " · ", desc_st, row_off, &col, max_col);
        first = false;
        if (std.mem.indexOfScalar(u8, seg, ' ')) |sp| {
            printSegAdv(win, seg[0..sp], key_st, row_off, &col, max_col);
            printSegAdv(win, seg[sp..], desc_st, row_off, &col, max_col);
        } else {
            printSegAdv(win, seg, key_st, row_off, &col, max_col);
        }
    }
}

fn renderGaugeCells(
    win: vaxis.Window,
    row_off: u16,
    col_ptr: *u16,
    max_col: u16,
    pct: u32,
    cells: usize,
    fill_fg: vaxis.Color,
    tokens: ThemeTokens,
    bg: vaxis.Color,
) void {
    const clamped = @min(pct, 100);
    const filled = (clamped * cells + 50) / 100;
    const bracket_st: vaxis.Style = if (tokens.mode == .no_color) .{} else .{ .fg = tokens.fg_muted, .bg = bg };
    const fill_st: vaxis.Style = if (tokens.mode == .no_color) .{} else .{ .fg = fill_fg, .bg = bg };
    const empty_st: vaxis.Style = tokens.mutedStyle(bg);
    printSegAdv(win, "[", bracket_st, row_off, col_ptr, max_col);
    for (0..cells) |idx| {
        printSegAdv(win, if (idx < filled) "█" else "░", if (idx < filled) fill_st else empty_st, row_off, col_ptr, max_col);
    }
    printSegAdv(win, "]", bracket_st, row_off, col_ptr, max_col);
}
