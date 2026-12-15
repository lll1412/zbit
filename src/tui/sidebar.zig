//! tui/sidebar.zig — Collapsible wide-screen right sidebar (>= 120 cols) and 1-row Top Session Header Bar.
//! Pure Vaxis window drawing using frame-arena (`fa`) allocations only.

const std = @import("std");
const vaxis = @import("vaxis");
const theme = @import("theme.zig");
const state_mod = @import("state.zig");
const chrome_data = @import("chrome_data.zig");

const plan_spinner_frames = [10][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

const ThemeTokens = theme.ThemeTokens;
const TuiAppState = state_mod.TuiAppState;
const utf8DisplayWidth = theme.utf8DisplayWidth;
const truncateUtf8ToWidth = theme.truncateUtf8ToWidth;
const formatCompactTokens = theme.formatCompactTokens;

pub const min_screen_width: u16 = theme.Layout.sidebar_min_cols;
pub const wide_threshold_width: u16 = 150;
pub const narrow_sidebar_width: u16 = 30;
pub const wide_sidebar_width: u16 = 34;

/// Returns the sidebar width in columns (0 when hidden or below 120 cols; 30 for 120..149; 34 for >= 150).
pub fn sidebarWidth(screen_w: u16, screen_h: u16, state: *const TuiAppState) u16 {
    if (screen_w < min_screen_width or screen_h < theme.Layout.sidebar_min_rows or state.chrome.sidebar_hidden) return 0;
    return if (screen_w >= wide_threshold_width) wide_sidebar_width else narrow_sidebar_width;
}

pub fn effortDots(effort: []const u8) []const u8 {
    if (std.mem.eql(u8, effort, "xhigh")) return "●●●●●";
    if (std.mem.eql(u8, effort, "high")) return "●●●●○";
    if (std.mem.eql(u8, effort, "medium") or std.mem.eql(u8, effort, "med")) return "●●●○○";
    if (std.mem.eql(u8, effort, "low")) return "●●○○○";
    return "○○○○○";
}

pub fn permBadgeLabel(perm: []const u8) []const u8 {
    if (std.mem.eql(u8, perm, "auto")) return " AUTO ";
    if (std.mem.eql(u8, perm, "full-access") or std.mem.eql(u8, perm, "full_access") or std.mem.eql(u8, perm, "full")) return " FULL ";
    return " ASK ";
}

fn tailTruncate(fa: std.mem.Allocator, s: []const u8, max_cols: usize) ![]const u8 {
    var rem_w = utf8DisplayWidth(s);
    if (rem_w <= max_cols) return s;
    if (max_cols == 0) return "";
    if (max_cols == 1) return "…";
    var start: usize = 0;
    while (start < s.len and rem_w + 1 > max_cols) {
        const sl = std.unicode.utf8ByteSequenceLength(s[start]) catch 1;
        const next_s = @min(s.len, start + sl);
        const cp: u21 = if (next_s - start == sl)
            (std.unicode.utf8Decode(s[start..next_s]) catch s[start])
        else
            s[start];
        rem_w -|= theme.codepointDisplayWidth(cp);
        start = next_s;
    }
    start = @min(start, s.len);
    return fa.print("…{s}", .{s[start..]});
}

fn drawGraphicalBar(
    win: vaxis.Window,
    row: u16,
    col: u16,
    bar_cols: u16,
    pct: u32,
    filled_fg: vaxis.Color,
    empty_fg: vaxis.Color,
    bg: vaxis.Color,
    glint_fg: vaxis.Color,
    glint_phase: ?u32,
) void {
    if (row >= win.height or col >= win.width or bar_cols == 0) return;
    const avail: u16 = @min(bar_cols, win.width - col);
    const clamped: u32 = @min(@as(u32, 100), pct);
    var filled: u16 = @intCast((@as(usize, clamped) * avail + 50) / 100);
    if (clamped > 0 and filled == 0) filled = 1;
    const glint_col: ?u16 = if (glint_phase != null and filled > 1)
        @intCast(glint_phase.? % filled)
    else
        null;

    var i: u16 = 0;
    while (i < avail) : (i += 1) {
        const is_filled = i < filled;
        const fg = if (!is_filled)
            empty_fg
        else if (glint_col != null and i == glint_col.?)
            glint_fg
        else
            filled_fg;
        win.writeCell(col + i, row, .{
            .char = .{ .grapheme = if (is_filled) "█" else "░", .width = 1 },
            .style = .{
                .fg = fg,
                .bg = bg,
            },
        });
    }
}

fn drawRightAligned(
    win: vaxis.Window,
    row: u16,
    x_start: u16,
    inner_w: u16,
    text: []const u8,
    style: vaxis.Style,
) void {
    const tw: usize = utf8DisplayWidth(text);
    if (tw == 0 or tw > inner_w or row >= win.height) return;
    const col: u16 = x_start + @as(u16, @intCast(inner_w - tw));
    _ = win.printSegment(.{ .text = text, .style = style }, .{ .row_offset = row, .col_offset = col });
}

/// Renders the 1-row Top Session Header Bar above the transcript when the transcript is non-empty.
/// `hdr_win` is borrowed for the frame; all temporary slices live in `fa`.
pub fn renderSessionHeader(
    fa: std.mem.Allocator,
    hdr_win: vaxis.Window,
    tokens: ThemeTokens,
    state: *TuiAppState,
    is_wide: bool,
    notice: []const u8,
) !void {
    if (hdr_win.height == 0 or hdr_win.width < 8) return;
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });

    const w: usize = hdr_win.width;
    const show_sidebar_hint = is_wide and state.chrome.sidebar_hidden;
    const feedback = try truncateUtf8ToWidth(fa, notice, w -| 10);
    const overlay = (state.isModalOpen() and !state.settingsOverlay()) or (state.focus_layout and state_mod.isSlashPopupOpen(state));
    var right_key: []const u8 = "";
    var right_lbl: []const u8 = "";
    var sidebar_action = false;
    if (feedback.len > 0) {
        right_lbl = feedback;
    } else if (state.child_view.active) {
        right_key = "Esc";
        right_lbl = state.language().text(" root", " 返回主会话");
    } else if (state.focus_layout) {
        if (!overlay) {
            if (state.editing_queue) {
                right_lbl = state.language().text("Editing queue", "编辑待发消息");
            } else if (state.queue.focused) {
                right_key = "Ctrl+Q";
                right_lbl = state.language().text(" Back", " 返回");
            } else if (show_sidebar_hint) {
                right_key = "Ctrl+B";
                right_lbl = state.language().text(" Sidebar", " 侧栏");
                sidebar_action = true;
            }
        }
    } else if (show_sidebar_hint) {
        right_key = "[Ctrl+B]";
        right_lbl = " sidebar";
    } else if (state.row_cache.total_turns > 0) {
        right_lbl = try fa.print("Turn #{d}", .{if (state.row_cache.last_turn_id > 0) state.row_cache.last_turn_id else state.row_cache.total_turns});
    }

    const right_w: usize = utf8DisplayWidth(right_key) + utf8DisplayWidth(right_lbl);
    const show_right = feedback.len > 0 or (right_w > 0 and w >= right_w + 18);
    const right_reserve: usize = if (show_right) right_w + 2 else 1;

    const diamond_fg = if (state.focus_layout) tokens.fg_secondary else if (state.is_running and state.shimmer_enabled and tokens.mode != .no_color)
        theme.breatheColor(tokens.fg_secondary, tokens.accent, state.shimmer_phase, 12)
    else
        tokens.accent;

    var col: u16 = 1;
    _ = hdr_win.printSegment(.{
        .text = "◈",
        .style = .{ .fg = diamond_fg, .bg = tokens.bg_surface, .bold = true },
    }, .{ .row_offset = 0, .col_offset = col });
    col +|= 1;
    _ = hdr_win.printSegment(.{
        .text = " zbit",
        .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true },
    }, .{ .row_offset = 0, .col_offset = col });
    col +|= 5;

    const left_limit: usize = w -| right_reserve;
    if (state.child_view.active and col + 4 < left_limit) {
        const ro_badge = state.language().text(" [READ-ONLY] ", " [只读查看] ");
        const ro_st: vaxis.Style = if (tokens.mode == .no_color)
            .{ .reverse = true, .bold = true }
        else
            .{ .fg = tokens.warn, .bg = tokens.bg_warn_soft, .bold = true };
        const ro_shown = try truncateUtf8ToWidth(fa, ro_badge, left_limit - col);
        _ = hdr_win.printSegment(.{ .text = ro_shown, .style = ro_st }, .{ .row_offset = 0, .col_offset = col });
        col +|= hdr_win.gwidth(ro_shown);
        if (col + 2 < left_limit) {
            const cid = state.child_view.sessionId();
            const short_cid = if (cid.len > 14) cid[0..14] else cid;
            const child_lbl = try fa.print(" {s} ({s})", .{ state.child_view.role(), short_cid });
            const child_shown = try truncateUtf8ToWidth(fa, child_lbl, left_limit - col);
            _ = hdr_win.printSegment(.{
                .text = child_shown,
                .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true },
            }, .{ .row_offset = 0, .col_offset = col });
            col +|= hdr_win.gwidth(child_shown);
        }
    } else {
        const ws = state.workspaceName();
        if (col + 4 < left_limit and ws.len > 0) {
            _ = hdr_win.printSegment(.{
                .text = if (state.focus_layout) " / " else "  ",
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
            }, .{ .row_offset = 0, .col_offset = col });
            col +|= if (state.focus_layout) @as(u16, 3) else 2;
            const max_ws: usize = @min(left_limit - col, 32);
            const ws_shown = try truncateUtf8ToWidth(fa, ws, max_ws);
            _ = hdr_win.printSegment(.{
                .text = ws_shown,
                .style = .{ .fg = if (state.focus_layout) tokens.fg_secondary else tokens.fg_primary, .bg = tokens.bg_surface },
            }, .{ .row_offset = 0, .col_offset = col });
        }
    }

    if (show_right) {
        var rcol: u16 = @intCast(w -| (right_w + 1));
        if (sidebar_action) {
            state.sidebar_rect = .{ .active = true, .x0 = rcol, .x1 = hdr_win.width - 1, .y0 = 0, .y1 = 1 };
        }
        if (right_key.len > 0) {
            const kst: vaxis.Style = if (state.focus_layout) .{ .fg = tokens.fg_secondary, .bg = tokens.bg_canvas } else if (tokens.mode == .no_color)
                .{ .bold = true }
            else
                .{ .fg = tokens.fg_primary, .bg = tokens.bg_card_header, .bold = true };
            _ = hdr_win.printSegment(.{ .text = right_key, .style = kst }, .{ .row_offset = 0, .col_offset = rcol });
            rcol +|= @intCast(utf8DisplayWidth(right_key));
        }
        if (right_lbl.len > 0) {
            const lst: vaxis.Style = if (feedback.len > 0) .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true } else if (show_sidebar_hint or state.focus_layout)
                .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface }
            else
                .{ .fg = tokens.accent, .bg = tokens.bg_surface, .bold = true };
            _ = hdr_win.printSegment(.{ .text = right_lbl, .style = lst }, .{ .row_offset = 0, .col_offset = rcol });
        }
    }
}

/// Renders the wide-screen collapsible right sidebar into `side_win` (already sliced to 30 or 34 cols).
/// `side_win` is borrowed for the frame; all temporary slices live in `fa`.
const SideRows = struct {
    fa: std.mem.Allocator,
    win: vaxis.Window,
    t: ThemeTokens,
    y: u16 = 0,

    fn line(self: *SideRows, name: []const u8, value: []const u8, fg: vaxis.Color, heading: bool) !void {
        if (self.y >= self.win.height) return;
        const width = self.win.width - 3;
        const right = try truncateUtf8ToWidth(self.fa, std.mem.sliceTo(value, '\n'), width -| 7);
        const left = try truncateUtf8ToWidth(self.fa, std.mem.sliceTo(name, '\n'), width -| (if (right.len == 0) @as(usize, 0) else utf8DisplayWidth(right) + 1));
        _ = self.win.printSegment(.{ .text = left, .style = .{ .fg = fg, .bold = heading, .bg = self.t.bg_surface } }, .{ .row_offset = self.y, .col_offset = 2, .wrap = .none });
        drawRightAligned(self.win, self.y, 2, width, right, .{ .fg = self.t.fg_secondary, .bg = self.t.bg_surface });
        self.y += 1;
    }

    fn section(self: *SideRows, name: []const u8, value: []const u8) !void {
        if (self.y > 0) self.y += 1;
        if (self.y + 1 >= self.win.height) {
            self.y = self.win.height;
            return;
        }
        try self.line(name, value, self.t.fg_primary, true);
        if (self.win.height >= 28 and self.y + 2 < self.win.height) self.y += 1;
    }
};

fn renderWorkbenchSidebar(fa: std.mem.Allocator, win: vaxis.Window, t: ThemeTokens, state: *TuiAppState) !void {
    var rows = SideRows{ .fa = fa, .win = win, .t = t };
    const hide = state.language().text("Ctrl+B hide", "Ctrl+B 收起");
    try rows.section(state.language().text("Session", "当前会话"), hide);
    const end: u16 = @intCast(win.x_off + win.width - 1);
    state.sidebar_rect = .{ .active = true, .x0 = end - win.gwidth(hide), .x1 = end, .y0 = 0, .y1 = 1 };
    try rows.line(try tailTruncate(fa, state.workspaceAbs(), win.width - 3), "", t.fg_primary, false);
    try rows.line(state.activeModel(), try state.language().print(fa, "{d} turns", "{d} 轮", .{state.md.turn_starts.items.len}), t.fg_secondary, false);

    const todos = state.chrome.todos.items;
    if (todos.len > 0) {
        try rows.section(state.language().text("Plan", "计划"), try fa.print("{d}/{d}", .{ state.chrome.todoDone(), todos.len }));
        const start = for (todos, 0..) |todo, i| {
            if (todo.status == .in_progress) break i -| 1;
        } else @min(state.chrome.todoDone() -| 1, todos.len -| 4);
        for (todos[start..@min(todos.len, start + 4)]) |todo| {
            const mark: []const u8 = switch (todo.status) {
                .done => "✓",
                .in_progress => "›",
                .pending => "○",
            };
            try rows.line(try fa.print("{s} {s}", .{ mark, std.mem.sliceTo(todo.text, '\n') }), "", switch (todo.status) {
                .done => t.fg_muted,
                .in_progress => t.accent,
                .pending => t.fg_primary,
            }, false);
        }
    }
    const queue = state.queue.items.items;
    if (queue.len > 0) {
        try rows.section(try state.language().print(fa, "Queue · {d}", "待发消息 · {d}", .{queue.len}), "Ctrl+Q");
        for (queue[0..@min(queue.len, 2)]) |item| try rows.line(item.text, "", t.fg_primary, false);
    }
    const files = state.chrome.modified_files.items;
    if (files.len > 0) {
        try rows.section(try state.language().print(fa, "Changes · {d}", "文件改动 · {d}", .{files.len}), "Ctrl+D");
        for (0..@min(5, files.len)) |i| {
            const file = files[files.len - 1 - i];
            const changes = try fa.print("+{d} −{d}", .{ file.added, file.removed });
            try rows.line(try tailTruncate(fa, file.path, win.width -| (4 + utf8DisplayWidth(changes))), changes, t.link, true);
        }
    }
    if (state.subagents.items.len > 0 and rows.y < win.height) {
        const act_cnt = state.activeSubagentCount();
        try rows.section(
            state.language().text("Agents", "子代理"),
            try fa.print("{d}/{d}", .{ act_cnt, state.subagents.items.len }),
        );
        const root_st_lbl = if (state.is_running) state.language().text("Running", "运行中") else state.language().text("Idle", "空闲");
        try rows.line("◆ root", root_st_lbl, if (!state.child_view.active) t.accent else t.fg_primary, !state.child_view.active);
        const max_children: usize = 4;
        const child_n = @min(state.subagents.items.len, max_children);
        var ci: usize = 0;
        while (ci < child_n and rows.y < win.height) : (ci += 1) {
            const sub = state.subagents.items[ci];
            const is_last = (ci + 1 == state.subagents.items.len);
            const branch = if (is_last) "└─" else "├─";
            const icon: []const u8 = if (sub.status == .running or sub.status == .spawned)
                (if (state.motion()) plan_spinner_frames[state.shimmer_phase % plan_spinner_frames.len] else sub.status.glyph())
            else
                sub.status.glyph();
            const is_inspected = state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sub.session_id);
            const left = try fa.print("{s}{s} {s}{s}", .{ branch, icon, sub.role, if (is_inspected) " *" else "" });
            const right = try fa.print("{d}s", .{sub.steps});
            const fg = switch (sub.status) {
                .failed => t.err,
                .needs_reconciliation, .waiting => t.warn,
                .completed => t.ok,
                .interrupted => t.fg_muted,
                .spawned, .running => t.accent,
            };
            try rows.line(left, right, if (is_inspected) t.fg_primary else fg, is_inspected);
        }
        if (state.subagents.items.len > child_n and rows.y < win.height) {
            try rows.line(try fa.print("… +{d} more (/agents)", .{state.subagents.items.len - child_n}), "", t.fg_muted, false);
        }
    }
    var shown: usize = 0;
    for (state.jobs.items) |job| {
        if (!job.running) continue;
        if (shown == 0) try rows.section(state.language().text("Jobs", "后台任务"), "/jobs");
        try rows.line(if (job.label.len > 0) job.label else job.command, state.language().text("Running", "运行中"), t.fg_primary, false);
        shown += 1;
        if (shown == 2) break;
    }
    if (rows.y >= win.height) return;
    if (state.md.turn_metrics.items.len > 0) {
        const m = state.md.turn_metrics.items[state.md.turn_metrics.items.len - 1];
        if (m.first_delta_ms != null or m.tool_ms != null or m.output > 0) {
            try rows.section(state.language().text("This turn", "本轮用量"), "/context");
            if (m.first_delta_ms) |ms| try rows.line(state.language().text("First delta", "首个增量"), try fa.print("{d} ms", .{ms}), t.fg_primary, false);
            if (m.tool_ms) |ms| try rows.line(state.language().text("Tool time", "工具累计"), try fa.print("{d} ms", .{ms}), t.fg_primary, false);
            if (m.output > 0) try rows.line(state.language().text("Output", "输出"), try fa.print("{d} tokens", .{m.output}), t.fg_primary, false);
        }
    }
    if (state.session_total_prompt_tokens > 0 or state.session_total_completion_tokens > 0) {
        try rows.section(state.language().text("Session usage", "累计用量"), "tokens");
        try rows.line(state.language().text("Input", "输入"), try fa.print("{d}", .{state.session_total_prompt_tokens}), t.fg_primary, false);
        try rows.line(state.language().text("Output", "输出"), try fa.print("{d}", .{state.session_total_completion_tokens}), t.fg_primary, false);
    } else {
        try rows.section(state.language().text("Model setup", "模型配置"), "Ctrl+P");
        if (state.activeProvider().len > 0) try rows.line(state.language().text("Provider", "服务"), state.activeProvider(), t.fg_primary, false);
        if (state.active_context_window > 0) try rows.line(state.language().text("Window", "窗口"), try fa.print("{d} tokens", .{state.active_context_window}), t.fg_primary, false);
        if (state.active_max_output_tokens > 0) try rows.line(state.language().text("Output limit", "输出上限"), try fa.print("{d} tokens", .{state.active_max_output_tokens}), t.fg_primary, false);
    }
}

pub fn renderSidebar(
    fa: std.mem.Allocator,
    side_win: vaxis.Window,
    tokens: ThemeTokens,
    state: *TuiAppState,
) !void {
    if (side_win.width < 16 or side_win.height < 6) return;
    side_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });

    const has_tonal = (tokens.mode != .no_color and !std.meta.eql(tokens.bg_surface, tokens.bg_canvas));
    if (!has_tonal) {
        var y: u16 = 0;
        while (y < side_win.height) : (y += 1) {
            side_win.writeCell(0, y, .{
                .char = .{ .grapheme = "│", .width = 1 },
                .style = .{ .fg = tokens.border, .bg = tokens.bg_surface },
            });
        }
    }

    const x0: u16 = 2;
    const inner_w: u16 = side_win.width -| 3;
    if (inner_w < 10) return;
    if (state.focus_layout) return renderWorkbenchSidebar(fa, side_win, tokens, state);

    // Footer shortcuts pinned at the bottom of the sidebar (clean spacing, zero decorative divider)
    const has_footer_space = side_win.height >= 8;
    const footer_row: u16 = side_win.height - 1;
    const content_limit: u16 = if (has_footer_space) side_win.height - 2 else side_win.height - 1;

    const footer_txt = try truncateUtf8ToWidth(fa, "/ cmd · @ ref · Ctrl+P", inner_w);
    _ = side_win.printSegment(.{
        .text = footer_txt,
        .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
    }, .{ .row_offset = footer_row, .col_offset = x0 });

    // Row 0: Tonal top strip `◈ SESSION` + `[Ctrl+B]` (bg_card_header when tonal; zero horizontal line)
    var row: u16 = 0;
    const top_bg = if (has_tonal and tokens.bg_card_header != .default) tokens.bg_card_header else tokens.bg_surface;
    const top_strip = side_win.child(.{ .x_off = 0, .y_off = 0, .width = side_win.width, .height = 1 });
    top_strip.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_primary, .bg = top_bg } });
    const side_diamond_fg = if (state.is_running and state.shimmer_enabled and tokens.mode != .no_color)
        theme.breatheColor(tokens.fg_secondary, tokens.accent, state.shimmer_phase, 12)
    else
        tokens.accent;
    _ = top_strip.printSegment(.{
        .text = "◈",
        .style = .{ .fg = side_diamond_fg, .bg = top_bg, .bold = true },
    }, .{ .row_offset = 0, .col_offset = x0 });
    _ = top_strip.printSegment(.{
        .text = " SESSION",
        .style = .{ .fg = tokens.fg_primary, .bg = top_bg, .bold = true },
    }, .{ .row_offset = 0, .col_offset = x0 + 1 });
    drawRightAligned(top_strip, 0, x0, inner_w, "[Ctrl+B]", .{ .fg = tokens.fg_muted, .bg = top_bg });
    row += 1;

    // Row 1: Clean breathing space
    if (row < content_limit) row += 1;

    // Section 1: MODEL & CONTEXT
    if (row < content_limit) {
        _ = side_win.printSegment(.{
            .text = "▎",
            .style = .{ .fg = tokens.border_focus, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 });
        _ = side_win.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, " MODEL & CONTEXT", inner_w -| 1),
            .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 + 1 });
        row += 1;
    }
    if (row < content_limit) {
        const model_s = try truncateUtf8ToWidth(fa, state.activeModel(), inner_w);
        _ = side_win.printSegment(.{
            .text = model_s,
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 });
        row += 1;
    }
    if (row < content_limit and (state.focus_layout or state.providers.items.len > 1 or !std.mem.eql(u8, state.activeProvider(), "default"))) {
        const prov_s = try truncateUtf8ToWidth(fa, state.activeProvider(), inner_w);
        _ = side_win.printSegment(.{
            .text = prov_s,
            .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface },
        }, .{ .row_offset = row, .col_offset = x0 });
        row += 1;
    }

    // Telemetry computations (aligned with Context tab)
    const ct = state.ctx_telemetry;
    const eff_win: u64 = if (ct.loaded and ct.context_window > 0) ct.context_window else state.active_context_window;
    const eff_used_tok: u64 = if (state.prompt_tokens > 0) state.prompt_tokens else if (ct.loaded) ct.total_est_tokens else 0;
    const eff_ctx_pct: u32 = if (state.prompt_tokens > 0) state.ctx_pct else if (ct.loaded) ct.utilization_pct else 0;
    const eff_kv_pct: u32 = if (state.prompt_tokens > 0) state.kv_pct else if (ct.loaded) ct.kv_hit_pct else 0;

    if (row + 1 < content_limit) {
        var ubuf: [24]u8 = undefined;
        var wbuf: [24]u8 = undefined;
        const tok_lbl = try fa.print("{s}/{s}", .{
            formatCompactTokens(&ubuf, eff_used_tok),
            formatCompactTokens(&wbuf, eff_win),
        });
        _ = side_win.printSegment(.{
            .text = "Context",
            .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface },
        }, .{ .row_offset = row, .col_offset = x0 });
        drawRightAligned(side_win, row, x0, inner_w, tok_lbl, .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface });
        row += 1;

        const ctx_color = if (eff_ctx_pct >= 90) tokens.err else if (eff_ctx_pct >= 70) tokens.warn else tokens.fg_secondary;
        const bar_cols: u16 = @min(@as(u16, 16), inner_w -| 6);
        const bar_glint: ?u32 = if (state.is_running and state.shimmer_enabled and tokens.mode != .no_color)
            state.shimmer_phase
        else
            null;
        const glint_fg = theme.mixRgbColor(ctx_color, tokens.fg_primary, 2, 5);
        drawGraphicalBar(side_win, row, x0, bar_cols, eff_ctx_pct, ctx_color, tokens.border, tokens.bg_surface, glint_fg, bar_glint);
        const pct_lbl = try fa.print("{d}%", .{eff_ctx_pct});
        drawRightAligned(side_win, row, x0, inner_w, pct_lbl, .{ .fg = ctx_color, .bg = tokens.bg_surface, .bold = true });
        row += 1;
    }

    if (row + 1 < content_limit) {
        const tps_lbl = if (state.tok_per_sec > 0)
            try fa.print("{s}{d} tok/s", .{ if (state.speed_estimated) "~" else "", state.tok_per_sec })
        else
            "— tok/s";
        _ = side_win.printSegment(.{
            .text = if (state.focus_layout) "Call decode" else "KV Cache",
            .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface },
        }, .{ .row_offset = row, .col_offset = x0 });
        drawRightAligned(side_win, row, x0, inner_w, tps_lbl, .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface });
        row += 1;

        const bar_cols: u16 = @min(@as(u16, 16), inner_w -| 6);
        const bar_glint: ?u32 = if (state.is_running and state.shimmer_enabled and tokens.mode != .no_color)
            state.shimmer_phase +% 4
        else
            null;
        const kv_glint_fg = theme.mixRgbColor(tokens.accent, tokens.fg_primary, 2, 5);
        if (state.focus_layout) {
            _ = side_win.printSegment(.{ .text = "Cache hit", .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface } }, .{ .row_offset = row, .col_offset = x0 });
        } else drawGraphicalBar(side_win, row, x0, bar_cols, eff_kv_pct, tokens.accent, tokens.border, tokens.bg_surface, kv_glint_fg, bar_glint);
        const kv_lbl = if (state.focus_layout and !state.cache_reported and state.cached_tokens == 0) "—" else try fa.print("{d}%", .{eff_kv_pct});
        drawRightAligned(side_win, row, x0, inner_w, kv_lbl, .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface, .bold = true });
        row += 1;
    }

    if (row < content_limit) row += 1; // blank separator

    // Section 2: PLAN (live todo checklist + progress bar)
    const todos = state.chrome.todos.items;
    if (row < content_limit) {
        _ = side_win.printSegment(.{
            .text = "▎",
            .style = .{ .fg = tokens.border_focus, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 });
        _ = side_win.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, " PLAN", inner_w -| 7),
            .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 + 1 });
        if (todos.len > 0) {
            const pcnt = try fa.print("{d}/{d}", .{ state.chrome.todoDone(), todos.len });
            drawRightAligned(side_win, row, x0, inner_w, pcnt, .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface, .bold = true });
        }
        row += 1;
    }
    if (todos.len == 0) {
        if (row < content_limit) {
            _ = side_win.printSegment(.{
                .text = "No active plan",
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface, .italic = true },
            }, .{ .row_offset = row, .col_offset = x0 });
            row += 1;
        }
    } else {
        const done_cnt = state.chrome.todoDone();
        const plan_pct: u32 = @intCast((done_cnt * 100) / todos.len);
        if (row < content_limit) {
            const bar_cols: u16 = @min(@as(u16, 16), inner_w -| 6);
            const bar_fg = if (done_cnt == todos.len) tokens.ok else tokens.accent;
            const bar_glint: ?u32 = if (state.is_running and state.shimmer_enabled and tokens.mode != .no_color and done_cnt < todos.len)
                state.shimmer_phase +% 2
            else
                null;
            const plan_glint_fg = theme.mixRgbColor(bar_fg, tokens.fg_primary, 2, 5);
            drawGraphicalBar(side_win, row, x0, bar_cols, plan_pct, bar_fg, tokens.border, tokens.bg_surface, plan_glint_fg, bar_glint);
            const pp_lbl = try fa.print("{d}%", .{plan_pct});
            drawRightAligned(side_win, row, x0, inner_w, pp_lbl, .{ .fg = bar_fg, .bg = tokens.bg_surface, .bold = true });
            row += 1;
        }
        // Leave room for FILES CHANGED + optional AGENTS / QUEUE & JOBS below
        const agents_reserve: u16 = if (state.subagents.items.len > 0) 3 + @as(u16, @intCast(@min(state.subagents.items.len, 3))) else 0;
        const reserve_below: u16 = 4 + agents_reserve + @as(u16, if (state.queue.items.items.len > 0 or state.jobs.items.len > 0) 3 else 0);
        const avail_plan: usize = if (content_limit > row + reserve_below)
            @as(usize, content_limit - row - reserve_below)
        else
            @as(usize, content_limit -| row);
        const max_show: usize = @min(todos.len, @max(@as(usize, 2), avail_plan));
        const has_overflow = todos.len > max_show;
        const item_slots: usize = if (has_overflow and max_show > 1) max_show - 1 else max_show;
        for (todos[0..item_slots]) |it| {
            if (row >= content_limit) break;
            const mark: []const u8 = switch (it.status) {
                .done => "✓ ",
                .in_progress => if (state.is_running)
                    try fa.print("{s} ", .{plan_spinner_frames[state.shimmer_phase % plan_spinner_frames.len]})
                else
                    "◐ ",
                .pending => "○ ",
            };
            const mark_fg = switch (it.status) {
                .done => tokens.ok,
                .in_progress => tokens.accent,
                .pending => tokens.fg_muted,
            };
            const text_st: vaxis.Style = switch (it.status) {
                .done => .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
                .in_progress => .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true },
                .pending => .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface },
            };
            _ = side_win.printSegment(.{
                .text = mark,
                .style = .{ .fg = mark_fg, .bg = tokens.bg_surface, .bold = (it.status == .in_progress) },
            }, .{ .row_offset = row, .col_offset = x0 });
            const txt_shown = try truncateUtf8ToWidth(fa, it.text, inner_w -| 2);
            _ = side_win.printSegment(.{ .text = txt_shown, .style = text_st }, .{ .row_offset = row, .col_offset = x0 + 2 });
            row += 1;
        }
        if (has_overflow and row < content_limit) {
            const more = try fa.print("… +{d} more", .{todos.len - item_slots});
            _ = side_win.printSegment(.{
                .text = more,
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
            }, .{ .row_offset = row, .col_offset = x0 });
            row += 1;
        }
    }

    if (row < content_limit) row += 1; // blank separator

    // Section 3: FILES CHANGED
    const files = state.chrome.modified_files.items;
    if (row < content_limit) {
        var total_add: u64 = 0;
        var total_rem: u64 = 0;
        for (files) |f| {
            total_add += f.added;
            total_rem += f.removed;
        }
        _ = side_win.printSegment(.{
            .text = "▎",
            .style = .{ .fg = tokens.border_focus, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 });
        _ = side_win.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, " FILES CHANGED", inner_w -| 11),
            .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 + 1 });
        if (files.len > 0) {
            const add_s = try fa.print("+{d}", .{total_add});
            const rem_s = try fa.print("−{d}", .{total_rem});
            const rem_w = utf8DisplayWidth(rem_s);
            const add_w = utf8DisplayWidth(add_s);
            if (inner_w > rem_w + add_w + 15) {
                const rem_col: u16 = x0 + inner_w - @as(u16, @intCast(rem_w));
                const add_col: u16 = rem_col - @as(u16, @intCast(add_w + 1));
                _ = side_win.printSegment(.{ .text = add_s, .style = .{ .fg = tokens.ok, .bg = tokens.bg_surface, .bold = true } }, .{ .row_offset = row, .col_offset = add_col });
                _ = side_win.printSegment(.{ .text = rem_s, .style = .{ .fg = tokens.err, .bg = tokens.bg_surface, .bold = true } }, .{ .row_offset = row, .col_offset = rem_col });
            }
        }
        row += 1;
    }
    if (files.len == 0) {
        if (row < content_limit) {
            _ = side_win.printSegment(.{
                .text = "No modified files",
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface, .italic = true },
            }, .{ .row_offset = row, .col_offset = x0 });
            row += 1;
        }
    } else {
        const agents_reserve_f: u16 = if (state.subagents.items.len > 0) 3 + @as(u16, @intCast(@min(state.subagents.items.len, 3))) else 0;
        const reserve_q: u16 = agents_reserve_f + if (state.queue.items.items.len > 0 or state.jobs.items.len > 0) @as(u16, 3) else 0;
        const avail_files: usize = if (content_limit > row + reserve_q)
            @as(usize, content_limit - row - reserve_q)
        else
            @as(usize, content_limit -| row);
        const show_files: usize = @min(files.len, avail_files);
        const has_file_overflow = files.len > show_files;
        const file_slots: usize = if (has_file_overflow and show_files > 1) show_files - 1 else show_files;
        var fi: usize = 0;
        while (fi < file_slots and row < content_limit) : (fi += 1) {
            // Show most recently modified files first
            const mf = files[files.len - 1 - fi];
            const add_s = try fa.print("+{d}", .{mf.added});
            const rem_s = try fa.print("−{d}", .{mf.removed});
            const stat_w = utf8DisplayWidth(add_s) + 1 + utf8DisplayWidth(rem_s);
            const path_budget: usize = @max(@as(usize, 6), @as(usize, inner_w) -| (stat_w + 1));
            const shown_path = try tailTruncate(fa, mf.path, path_budget);
            _ = side_win.printSegment(.{
                .text = shown_path,
                .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface },
            }, .{ .row_offset = row, .col_offset = x0 });
            const rem_col: u16 = x0 + inner_w - @as(u16, @intCast(utf8DisplayWidth(rem_s)));
            const add_col: u16 = rem_col - @as(u16, @intCast(utf8DisplayWidth(add_s) + 1));
            _ = side_win.printSegment(.{ .text = add_s, .style = .{ .fg = tokens.ok, .bg = tokens.bg_surface } }, .{ .row_offset = row, .col_offset = add_col });
            _ = side_win.printSegment(.{ .text = rem_s, .style = .{ .fg = tokens.err, .bg = tokens.bg_surface } }, .{ .row_offset = row, .col_offset = rem_col });
            row += 1;
        }
        if (has_file_overflow and row < content_limit) {
            const more = try fa.print("… +{d} more", .{files.len - file_slots});
            _ = side_win.printSegment(.{
                .text = more,
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
            }, .{ .row_offset = row, .col_offset = x0 });
            row += 1;
        }
    }

    // Section 4: AGENTS (shown when subagents exist)
    if (state.subagents.items.len > 0 and row + 2 < content_limit) {
        row += 1;
        const act_cnt = state.activeSubagentCount();
        _ = side_win.printSegment(.{
            .text = "▎",
            .style = .{ .fg = tokens.border_focus, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 });
        _ = side_win.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, " AGENTS", inner_w -| 7),
            .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 + 1 });
        const cnt_lbl = try fa.print("{d}/{d}", .{ act_cnt, state.subagents.items.len });
        drawRightAligned(side_win, row, x0, inner_w, cnt_lbl, .{ .fg = if (act_cnt > 0) tokens.accent else tokens.fg_secondary, .bg = tokens.bg_surface, .bold = true });
        row += 1;

        if (row < content_limit) {
            const root_mark = if (state.is_running and state.motion())
                plan_spinner_frames[state.shimmer_phase % plan_spinner_frames.len]
            else
                "◆";
            const root_left = try fa.print("{s} root", .{root_mark});
            const root_right = if (state.is_running) "running" else "idle";
            _ = side_win.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, root_left, inner_w -| 8),
                .style = .{ .fg = if (!state.child_view.active) tokens.fg_primary else tokens.fg_secondary, .bg = tokens.bg_surface, .bold = !state.child_view.active },
            }, .{ .row_offset = row, .col_offset = x0 });
            drawRightAligned(side_win, row, x0, inner_w, root_right, .{ .fg = if (state.is_running) tokens.accent else tokens.fg_muted, .bg = tokens.bg_surface });
            row += 1;
        }

        const q_reserve: u16 = if (state.queue.items.items.len > 0 or state.jobs.items.len > 0) 3 else 0;
        const avail_agents: usize = if (content_limit > row + q_reserve) @as(usize, content_limit - row - q_reserve) else @as(usize, content_limit -| row);
        const max_show_agents: usize = @min(state.subagents.items.len, @max(@as(usize, 1), avail_agents));
        const has_agent_overflow = state.subagents.items.len > max_show_agents;
        const agent_slots: usize = if (has_agent_overflow and max_show_agents > 1) max_show_agents - 1 else max_show_agents;
        var ai: usize = 0;
        while (ai < agent_slots and row < content_limit) : (ai += 1) {
            const sub = state.subagents.items[ai];
            const is_last = (ai + 1 == state.subagents.items.len);
            const branch = if (is_last) "└─" else "├─";
            const icon: []const u8 = if (sub.status == .running or sub.status == .spawned)
                (if (state.motion()) plan_spinner_frames[state.shimmer_phase % plan_spinner_frames.len] else sub.status.glyph())
            else
                sub.status.glyph();
            const icon_fg = switch (sub.status) {
                .failed => tokens.err,
                .needs_reconciliation, .waiting => tokens.warn,
                .completed => tokens.ok,
                .interrupted => tokens.fg_muted,
                .spawned, .running => tokens.accent,
            };
            const steps_s = try fa.print("{d}s", .{sub.steps});
            const steps_w = utf8DisplayWidth(steps_s);
            const is_inspected = state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sub.session_id);
            const pfx = try fa.print("{s}{s} ", .{ branch, icon });
            const pfx_w: u16 = @intCast(utf8DisplayWidth(pfx));
            _ = side_win.printSegment(.{
                .text = branch,
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
            }, .{ .row_offset = row, .col_offset = x0 });
            _ = side_win.printSegment(.{
                .text = icon,
                .style = .{ .fg = icon_fg, .bg = tokens.bg_surface, .bold = sub.status.isActive() },
            }, .{ .row_offset = row, .col_offset = x0 + 2 });
            const role_budget: usize = inner_w -| (@as(usize, pfx_w) + steps_w + 1);
            const role_lbl = if (is_inspected) try fa.print("{s} *", .{sub.role}) else sub.role;
            _ = side_win.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, role_lbl, role_budget),
                .style = .{ .fg = if (is_inspected) tokens.accent else tokens.fg_primary, .bg = tokens.bg_surface, .bold = is_inspected },
            }, .{ .row_offset = row, .col_offset = x0 + pfx_w });
            drawRightAligned(side_win, row, x0, inner_w, steps_s, .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface });
            row += 1;
        }
        if (has_agent_overflow and row < content_limit) {
            const more = try fa.print("… +{d} more", .{state.subagents.items.len - agent_slots});
            _ = side_win.printSegment(.{
                .text = more,
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
            }, .{ .row_offset = row, .col_offset = x0 });
            row += 1;
        }
    }

    // Section 5: QUEUE & JOBS (shown when queued > 0 or jobs > 0)
    const q_len = state.queue.items.items.len;
    const j_len = state.jobs.items.len;
    if ((q_len > 0 or j_len > 0) and row + 1 < content_limit) {
        row += 1;
        if (row < content_limit) {
            _ = side_win.printSegment(.{
                .text = "▎",
                .style = .{ .fg = tokens.border_focus, .bg = tokens.bg_surface, .bold = true },
            }, .{ .row_offset = row, .col_offset = x0 });
            _ = side_win.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, " QUEUE & JOBS", inner_w -| 1),
                .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_surface, .bold = true },
            }, .{ .row_offset = row, .col_offset = x0 + 1 });
            row += 1;
        }
        if (q_len > 0 and row < content_limit) {
            const q_txt = try fa.print("⧗ {d} queued · {s}", .{ q_len, state.queue.items.items[0].text });
            _ = side_win.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, q_txt, inner_w),
                .style = .{ .fg = tokens.warn, .bg = tokens.bg_surface },
            }, .{ .row_offset = row, .col_offset = x0 });
            row += 1;
        }
        if (j_len > 0 and row < content_limit) {
            var running_jobs: usize = 0;
            for (state.jobs.items) |jb| {
                if (jb.running) running_jobs += 1;
            }
            const j_txt = try fa.print("⚙ {d} running ({d} total)", .{ running_jobs, j_len });
            _ = side_win.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, j_txt, inner_w),
                .style = .{ .fg = if (running_jobs > 0) tokens.accent else tokens.fg_secondary, .bg = tokens.bg_surface },
            }, .{ .row_offset = row, .col_offset = x0 });
        }
    }
}
