//! tui/chrome.zig — rendering of secondary chrome: redesigned Cold Cyber welcome screen (gradient ZBIT
//! wordmark + rounded Bento cards), tinted todo/queue pill row, and Plan section of the status tab.
//! Pure layout helpers return frame-arena slices (`fa`) so they are unit-testable without a terminal.

const std = @import("std");
const vaxis = @import("vaxis");
const theme = @import("theme.zig");
const state_mod = @import("state.zig");
const chrome_data = @import("chrome_data.zig");

const TuiAppState = state_mod.TuiAppState;
const ThemeTokens = theme.ThemeTokens;
const utf8DisplayWidth = theme.utf8DisplayWidth;
const truncateUtf8ToWidth = theme.truncateUtf8ToWidth;

// ════════════════ Pill row (todo progress + queue count) ════════════════

pub fn hasPill(state: *const TuiAppState) bool {
    if (state.queue.items.items.len > 0) return true;
    if (state.focus_layout) return state.chrome.todoDone() < state.chrome.todos.items.len;
    return state.chrome.todos.items.len > 0;
}

pub const PillPlan = struct {
    left: []const u8 = "",
    left_badge: []const u8 = "",
    left_task: []const u8 = "",
    right: []const u8 = "",
    right_col: u16 = 0,
};

/// Plans the one-row pill above the composer. Degrades by width like the status bar:
/// queue ` ↳ N queued · Ctrl+Q ` → ` ↳ N queued ` → ` ↳ N ` → hidden; todo item text is truncated, then ` ≡ d/t ` stays.
/// Returned slices are allocated in `fa` (frame arena).
pub fn planPill(fa: std.mem.Allocator, width: u16, todo_done: usize, todo_total: usize, current: ?[]const u8, queued: usize) !PillPlan {
    return planPillFor(false, fa, width, todo_done, todo_total, current, queued);
}
fn planPillFor(focus: bool, fa: std.mem.Allocator, width: u16, todo_done: usize, todo_total: usize, current: ?[]const u8, queued: usize) !PillPlan {
    const w: usize = width;
    const badge: []const u8 = if (todo_total > 0) try fa.print(" " ++ theme.Glyph.plan ++ " {d}/{d} ", .{ todo_done, todo_total }) else "";
    const badge_w = utf8DisplayWidth(badge);
    const rights = [_][]const u8{
        if (queued > 0 and focus) try fa.print(" " ++ theme.Glyph.queued ++ " 待发 {d} · Ctrl+Q ", .{queued}) else if (queued > 0) try fa.print(" " ++ theme.Glyph.queued ++ " {d} queued · Ctrl+Q ", .{queued}) else "",
        if (queued > 0 and focus) try fa.print(" " ++ theme.Glyph.queued ++ " 待发 {d} ", .{queued}) else if (queued > 0) try fa.print(" " ++ theme.Glyph.queued ++ " {d} queued ", .{queued}) else "",
        if (queued > 0) try fa.print(" " ++ theme.Glyph.queued ++ " {d} ", .{queued}) else "",
        "",
    };
    for (rights) |r| {
        const rw = utf8DisplayWidth(r);
        if (r.len == 0 and queued > 0 and todo_total == 0 and w < 4) continue;
        const gap: usize = if (r.len > 0 and badge.len > 0) 1 else 0;
        const left_budget: usize = if (w > rw + gap) w - rw - gap else 0;
        if (todo_total > 0 and badge_w > left_budget) continue;
        if (todo_total == 0 and rw > w) continue;

        var left_task: []const u8 = "";
        if (todo_total > 0) {
            if (current) |c| {
                const task_budget = left_budget -| badge_w;
                if (task_budget >= 4) {
                    const full_task = try fa.print("· {s}", .{c});
                    left_task = try truncateUtf8ToWidth(fa, full_task, task_budget);
                }
            }
        }
        const left: []const u8 = if (left_task.len > 0)
            try fa.print("{s}{s}", .{ badge, left_task })
        else
            badge;
        const right_col: u16 = if (r.len > 0) @intCast(w - rw) else 0;
        return .{
            .left = left,
            .left_badge = badge,
            .left_task = left_task,
            .right = r,
            .right_col = right_col,
        };
    }
    return .{};
}

pub fn renderPill(fa: std.mem.Allocator, strip_win: vaxis.Window, tokens: ThemeTokens, state: *const TuiAppState) !void {
    const done = state.chrome.todoDone();
    const total = state.chrome.todos.items.len;
    const plan = try planPillFor(
        state.language() == .zh,
        fa,
        strip_win.width,
        done,
        if (state.focus_layout and done == total) 0 else total,
        state.chrome.todoCurrent(),
        state.queue.items.items.len,
    );
    strip_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.primaryStyle() });

    if (plan.left_badge.len > 0) {
        const all_done = total > 0 and done == total;
        const badge_st: vaxis.Style = if (tokens.mode == .no_color)
            .{ .reverse = true, .bold = true }
        else
            .{
                .fg = if (all_done) tokens.ok else tokens.fg_primary,
                .bg = if (all_done) tokens.bg_ok_soft else tokens.bg_card_header,
                .bold = true,
            };
        _ = strip_win.printSegment(.{ .text = plan.left_badge, .style = badge_st }, .{});
        if (plan.left_task.len > 0) {
            const reserve: usize = if (state.focus_layout and strip_win.width >= 48) 11 else 0;
            const task_col: u16 = @intCast(@max(reserve, utf8DisplayWidth(plan.left_badge)));
            const task_end = if (plan.right.len > 0) plan.right_col -| 1 else strip_win.width;
            _ = strip_win.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, plan.left_task, task_end -| task_col),
                .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_canvas },
            }, .{ .col_offset = task_col });
        }
    }
    if (plan.right.len > 0) {
        const q_st: vaxis.Style = if (tokens.mode == .no_color)
            .{ .reverse = true, .bold = true }
        else
            .{ .fg = tokens.warn, .bg = tokens.bg_warn_soft, .bold = true };
        _ = strip_win.printSegment(.{ .text = plan.right, .style = q_st }, .{ .col_offset = plan.right_col });
    }
}

// ════════════════ Plan section (Ctrl+P status tab) ════════════════

/// Keep runtime rows anchored in focus mode by listing the plan below them.
/// `status_lines` is borrowed_in_cb; the returned slice and its text live in `fa`.
pub fn withPlan(fa: std.mem.Allocator, state: *const TuiAppState, status_lines: []const []const u8) ![]const []const u8 {
    const todos = state.chrome.todos.items;
    if (todos.len == 0) return status_lines;
    var out: std.ArrayList([]const u8) = .empty;
    if (state.focus_layout) try out.appendSlice(fa, status_lines);
    try out.append(fa, if (state.language() == .zh) try fa.print("  ── 计划 ({d}/{d}) ──", .{ state.chrome.todoDone(), todos.len }) else try fa.print("  ── Plan ({d}/{d}) ──", .{ state.chrome.todoDone(), todos.len }));
    for (todos) |it| {
        const mark: []const u8 = switch (it.status) {
            .done => theme.Glyph.done,
            .in_progress => theme.Glyph.active,
            .pending => theme.Glyph.waiting,
        };
        try out.append(fa, try fa.print("  {s} {s}", .{ mark, it.text }));
    }
    if (!state.focus_layout) try out.appendSlice(fa, status_lines);
    return out.items;
}

/// Returns the composer placeholder tailored to `avail_cols`, keeping `/ · @` discovery at 36 cols (`text_avail_cols >= 22`).
pub fn composerPlaceholder(avail_cols: usize) []const u8 {
    if (avail_cols >= 38) return "Message zbit…  (/ commands · @ files)";
    if (avail_cols >= 22) return "Message zbit…  / · @";
    return "Message zbit…";
}

/// Formats a narrow-chrome status segment that preserves permission badge and running/Esc priority over model name.
pub fn narrowStatusCue(
    fa: std.mem.Allocator,
    width: usize,
    is_running: bool,
    perm_badge: []const u8,
    model_label: []const u8,
) ![]const u8 {
    const candidates = if (is_running) [_][]const u8{
        try fa.print(" {s} · Esc stop · {s}", .{ perm_badge, model_label }),
        try fa.print(" {s} · Esc stop", .{perm_badge}),
        try fa.print(" {s} · Esc", .{perm_badge}),
        try fa.print(" {s}", .{perm_badge}),
    } else [_][]const u8{
        try fa.print(" {s} · {s}", .{ perm_badge, model_label }),
        try fa.print(" {s}", .{perm_badge}),
        try fa.print(" {s}", .{perm_badge}),
        try fa.print(" {s}", .{perm_badge}),
    };
    for (candidates) |cand| {
        if (utf8DisplayWidth(cand) <= width) return cand;
    }
    return try truncateUtf8ToWidth(fa, perm_badge, width);
}

// ════════════════ Welcome screen ════════════════

pub fn welcomeVisible(state: *const TuiAppState) bool {
    return state.isWelcomeVisible();
}

pub const WelcomeLayoutMode = enum {
    ultra_compact,
    stacked_card,
    two_col_bento,
};

pub fn chooseWelcomeLayout(w: usize, h: usize) WelcomeLayoutMode {
    if (h < 14 or w < 34) return .ultra_compact;
    if (w >= 76 and h >= 16) return .two_col_bento;
    return .stacked_card;
}

const ZBIT_LOGO = [5][]const u8{
    "███████  ██████▄  ██  ██████",
    "   ▄██▀  ██   ██  ██    ██  ",
    "  ▄██▀   ██████   ██    ██  ",
    " ▄██▀    ██   ██  ██    ██  ",
    "███████  ██████▀  ██    ██  ",
};
const zbit_logo_cols: usize = 28;

/// Input borrowed_in_cb. The result borrows it or lives in the frame arena.
pub fn tailTruncate(fa: std.mem.Allocator, s: []const u8, max_cols: usize) ![]const u8 {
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

fn drawGradientLine(
    win: vaxis.Window,
    row: u16,
    col_start: u16,
    text: []const u8,
    total_cols: usize,
    tokens: ThemeTokens,
) void {
    if (row >= win.height or col_start >= win.width) return;
    var col: u16 = col_start;
    var vis_idx: usize = 0;
    var i: usize = 0;
    while (i < text.len and col < win.width) {
        const slen = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const next_i = @min(text.len, i + slen);
        const ch = text[i..next_i];
        const gw = win.gwidth(ch);
        if (!std.mem.eql(u8, ch, " ")) {
            const fg = if (tokens.mode == .no_color)
                tokens.fg_primary
            else if (total_cols > 2 and vis_idx * 2 < total_cols)
                theme.gradientRgb(tokens.fg_primary, tokens.accent, vis_idx, (total_cols + 1) / 2)
            else
                theme.gradientRgb(tokens.accent, tokens.accent_alt, vis_idx -| (total_cols / 2), total_cols -| (total_cols / 2));
            _ = win.printSegment(.{
                .text = ch,
                .style = .{ .fg = fg, .bg = tokens.bg_canvas, .bold = true },
            }, .{ .row_offset = row, .col_offset = col });
        }
        col +|= gw;
        vis_idx += gw;
        i = next_i;
    }
}

fn paintElevatedCardShadow(
    parent: vaxis.Window,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    tokens: ThemeTokens,
) void {
    if (tokens.mode == .no_color or tokens.bg_shadow == .default or std.meta.eql(tokens.bg_card, tokens.bg_canvas)) return;
    if (w < 4 or h < 2) return;
    const sh_st: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_shadow };
    if (x + w < parent.width) {
        var r: u16 = 1;
        while (r <= h and y + r < parent.height) : (r += 1) {
            parent.writeCell(x + w, y + r, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = sh_st });
        }
    }
    if (y + h < parent.height) {
        var c: u16 = 1;
        while (c <= w and x + c < parent.width) : (c += 1) {
            parent.writeCell(x + c, y + h, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = sh_st });
        }
    }
}

fn drawElevatedCardSurface(
    win: vaxis.Window,
    title: []const u8,
    title_fg: vaxis.Color,
    tokens: ThemeTokens,
) void {
    if (win.width < 6 or win.height < 3) return;
    win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    const border_st: vaxis.Style = .{ .fg = tokens.border, .bg = tokens.bg_card };
    const title_st: vaxis.Style = .{ .fg = title_fg, .bg = tokens.bg_card, .bold = true };

    // Top rounded edge: ╭─ Title ────────╮
    win.writeCell(0, 0, .{ .char = .{ .grapheme = "╭", .width = 1 }, .style = border_st });
    win.writeCell(win.width - 1, 0, .{ .char = .{ .grapheme = "╮", .width = 1 }, .style = border_st });
    var col: u16 = 1;
    const trimmed_title = std.mem.trim(u8, title, " ");
    if (trimmed_title.len > 0 and win.width > 8) {
        win.writeCell(col, 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border_st });
        col += 1;
        win.writeCell(col, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = border_st });
        col += 1;
        const max_title_cols = win.width -| 6;
        var ti: usize = 0;
        var used: u16 = 0;
        while (ti < trimmed_title.len and col < win.width - 1) {
            const slen = std.unicode.utf8ByteSequenceLength(trimmed_title[ti]) catch 1;
            const next_ti = @min(trimmed_title.len, ti + slen);
            const ch = trimmed_title[ti..next_ti];
            const cw = win.gwidth(ch);
            if (used + cw > max_title_cols) break;
            _ = win.printSegment(.{ .text = ch, .style = title_st }, .{ .row_offset = 0, .col_offset = col });
            col +|= cw;
            used +|= cw;
            ti = next_ti;
        }
        if (col < win.width - 1) {
            win.writeCell(col, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = border_st });
            col += 1;
        }
    }
    while (col < win.width - 1) : (col += 1) {
        win.writeCell(col, 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border_st });
    }

    // Quiet rounded side rails
    var r: u16 = 1;
    while (r + 1 < win.height) : (r += 1) {
        win.writeCell(0, r, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = border_st });
        win.writeCell(win.width - 1, r, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = border_st });
    }

    // Bottom rounded edge: ╰────────────────╯
    const bot_y = win.height - 1;
    win.writeCell(0, bot_y, .{ .char = .{ .grapheme = "╰", .width = 1 }, .style = border_st });
    var bc: u16 = 1;
    while (bc < win.width - 1) : (bc += 1) {
        win.writeCell(bc, bot_y, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border_st });
    }
    win.writeCell(win.width - 1, bot_y, .{ .char = .{ .grapheme = "╯", .width = 1 }, .style = border_st });
}

const KeyChip = struct {
    key: []const u8,
    label: []const u8,
};

fn renderKeyChipsLine(
    win: vaxis.Window,
    row: u16,
    x_start: u16,
    max_w: u16,
    chips: []const KeyChip,
    tokens: ThemeTokens,
) void {
    if (row >= win.height or max_w == 0) return;
    var col = x_start;
    const end_col = x_start +| max_w;
    const key_st: vaxis.Style = if (tokens.mode == .no_color)
        .{ .bold = true }
    else
        .{ .fg = tokens.fg_primary, .bg = tokens.bg_card_header, .bold = true };
    const lbl_st: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card };

    for (chips, 0..) |ch, idx| {
        const kw: u16 = @intCast(utf8DisplayWidth(ch.key));
        const lw: u16 = @intCast(utf8DisplayWidth(ch.label));
        var sep: u16 = if (idx > 0) 2 else 0;
        if (col + sep + kw + 1 + lw > end_col and idx > 0) sep = 1;
        if (col + sep + kw + 1 + lw > end_col) break;
        col += sep;
        _ = win.printSegment(.{ .text = ch.key, .style = key_st }, .{ .row_offset = row, .col_offset = col });
        col += kw + 1;
        _ = win.printSegment(.{ .text = ch.label, .style = lbl_st }, .{ .row_offset = row, .col_offset = col });
        col += lw;
    }
}

fn renderWorkspaceCard(
    fa: std.mem.Allocator,
    card: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
) !void {
    drawElevatedCardSurface(card, "◈ Workspace", tokens.accent, tokens);
    if (card.width < 12 or card.height < 4) return;
    const x0: u16 = 2;
    const inner_w: u16 = card.width -| 4;
    const max_r: u16 = card.height -| 1;
    var row: u16 = 1;

    // 1. CWD
    if (row < max_r) {
        const cwd = state.workspaceAbs();
        const cwd_src = if (cwd.len > 0) cwd else state.workspaceName();
        const cwd_short = try tailTruncate(fa, cwd_src, inner_w -| 2);
        const line = try fa.print("⌂ {s}", .{cwd_short});
        _ = card.printSegment(.{
            .text = line,
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card },
        }, .{ .row_offset = row, .col_offset = x0 });
        row += 1;
    }

    // Model, effort, and permission live in the bottom status bar (<120 cols) and sidebar (>=120 cols)
    // to avoid duplicating them in the welcome workspace card.

    // 2. Theme & notify
    if (row < max_r) {
        const tn_line = try fa.print("theme: {s} · notify: {s}", .{
            @tagName(state.panel.currentTheme()),
            @tagName(state.chrome.notify_mode),
        });
        _ = card.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, tn_line, inner_w),
            .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card },
        }, .{ .row_offset = row, .col_offset = x0 });
        row += 1;
    }

    // 3. Provider & view (if room)
    if (row < max_r) {
        const pv_line = try fa.print("provider: {s} · view: {s}", .{
            state.activeProvider(),
            @tagName(state.view_mode),
        });
        _ = card.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, pv_line, inner_w),
            .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
        }, .{ .row_offset = row, .col_offset = x0 });
        row += 1;
    }

    // 4. Context window, output & capability summary (if room)
    if (row < max_r) {
        const cap_line = try fa.print("ctx {d}k · out {d}k · vision:{s} · reason:{s}", .{
            state.active_context_window / 1000,
            state.active_max_output_tokens / 1000,
            if (state.active_supports_vision) "on" else "off",
            if (state.active_supports_reasoning) "on" else "off",
        });
        _ = card.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, cap_line, inner_w),
            .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
        }, .{ .row_offset = row, .col_offset = x0 });
    }
}

fn renderRecentAndKeysCard(
    fa: std.mem.Allocator,
    card: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
) !void {
    drawElevatedCardSurface(card, "◷ Recent & Keys", tokens.accent_alt, tokens);
    if (card.width < 12 or card.height < 5) return;
    const x0: u16 = 2;
    const inner_w: u16 = card.width -| 4;
    const max_r: u16 = card.height -| 1;
    var row: u16 = 1;

    // Reserve bottom 3 inner rows (divider + 2 shortcut lines) when height >= 8
    const key_rows: u16 = if (card.height >= 9) 3 else 2;
    const sess_cap_rows: u16 = max_r -| (row + key_rows);
    const max_sessions: usize = @min(@as(usize, 3), sess_cap_rows);

    var shown: usize = 0;
    const tz_ptr: ?*const std.Tz = if (state.local_tz) |*tz| tz else null;
    for (state.sessions.items) |s| {
        if (s.is_current or s.turns == 0) continue;
        if (shown >= max_sessions or row >= max_r -| key_rows) break;
        var ts_buf: [32]u8 = undefined;
        const ts = try fa.dupe(u8, state_mod.formatEpochLocal(&ts_buf, s.updated_sec, tz_ptr, state.local_tz_fixed_offset));
        const title = if (s.title.len > 0) s.title else "(untitled)";
        const ts_w = utf8DisplayWidth(ts);
        const title_budget: usize = if (inner_w > ts_w + 4) inner_w - ts_w - 2 else 6;
        const shown_title = try truncateUtf8ToWidth(fa, title, title_budget);
        _ = card.printSegment(.{
            .text = shown_title,
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card },
        }, .{ .row_offset = row, .col_offset = x0 });
        if (inner_w > ts_w + 8) {
            const ts_col: u16 = x0 + inner_w - @as(u16, @intCast(ts_w));
            _ = card.printSegment(.{
                .text = ts,
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
            }, .{ .row_offset = row, .col_offset = ts_col });
        }
        row += 1;
        shown += 1;
    }

    if (shown == 0 and row < max_r -| key_rows) {
        _ = card.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, "No recent sessions · /resume", inner_w),
            .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card, .italic = true },
        }, .{ .row_offset = row, .col_offset = x0 });
        row += 1;
    }

    // Position keycap rows cleanly at the bottom of the elevated card with a blank breathing row above
    const key_rows_used: u16 = if (key_rows >= 3) 2 else 1;
    const row1_y = max_r -| key_rows_used;
    const row2_y = row1_y + 1;
    const chips1 = [_]KeyChip{
        .{ .key = "[/]", .label = "cmd" },
        .{ .key = "[@]", .label = "files" },
        .{ .key = "[Ctrl+P]", .label = "panel" },
    };
    const chips2 = [_]KeyChip{
        .{ .key = "[Ctrl+G]", .label = "edit" },
        .{ .key = "[Ctrl+O]", .label = "det" },
        .{ .key = "[Ctrl+B]", .label = "side" },
    };
    if (row1_y < max_r) renderKeyChipsLine(card, row1_y, x0, inner_w, &chips1, tokens);
    if (row2_y < max_r and key_rows >= 3) renderKeyChipsLine(card, row2_y, x0, inner_w, &chips2, tokens);
}

fn renderStackedCard(
    fa: std.mem.Allocator,
    card: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
) !void {
    drawElevatedCardSurface(card, "◈ Workspace & Keys", tokens.accent, tokens);
    if (card.width < 12 or card.height < 5) return;
    const x0: u16 = 2;
    const inner_w: u16 = card.width -| 4;
    const max_r: u16 = card.height -| 1;
    var row: u16 = 1;

    if (row < max_r) {
        const cwd = state.workspaceAbs();
        const cwd_src = if (cwd.len > 0) cwd else state.workspaceName();
        const cwd_short = try tailTruncate(fa, cwd_src, inner_w -| 2);
        _ = card.printSegment(.{
            .text = try fa.print("⌂ {s}", .{cwd_short}),
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card },
        }, .{ .row_offset = row, .col_offset = x0 });
        row += 1;
    }
    if (row < max_r) {
        const tn_line = try fa.print("theme: {s} · notify: {s}", .{
            @tagName(state.panel.currentTheme()),
            @tagName(state.chrome.notify_mode),
        });
        _ = card.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, tn_line, inner_w),
            .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card },
        }, .{ .row_offset = row, .col_offset = x0 });
        row += 1;
    }
    if (row < max_r) {
        const ctx_line = try fa.print("ctx {d}k · provider: {s} · view: {s}", .{
            state.active_context_window / 1000,
            state.activeProvider(),
            @tagName(state.view_mode),
        });
        _ = card.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, ctx_line, inner_w),
            .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
        }, .{ .row_offset = row, .col_offset = x0 });
        row += 1;
    }

    // Optional recent session summary if there's space above the 3-row footer
    if (row + 4 <= max_r) {
        for (state.sessions.items) |s| {
            if (s.is_current or s.turns == 0) continue;
            const title = if (s.title.len > 0) s.title else "(untitled)";
            const rec_line = try fa.print("◷ {s}", .{title});
            _ = card.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, rec_line, inner_w),
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
            }, .{ .row_offset = row, .col_offset = x0 });
            row += 1;
            break;
        }
    }

    const key_rows: u16 = if (max_r > row + 2) 3 else 2;
    const div_row: u16 = max_r -| key_rows;
    const chips1 = [_]KeyChip{
        .{ .key = "[/]", .label = "cmd" },
        .{ .key = "[@]", .label = "files" },
        .{ .key = "[Ctrl+P]", .label = "panel" },
    };
    const chips2 = [_]KeyChip{
        .{ .key = "[Ctrl+G]", .label = "edit" },
        .{ .key = "[Ctrl+O]", .label = "det" },
        .{ .key = "[Ctrl+B]", .label = "side" },
    };
    if (div_row + 1 < max_r) renderKeyChipsLine(card, div_row + 1, x0, inner_w, &chips1, tokens);
    if (div_row + 2 < max_r and key_rows >= 3) renderKeyChipsLine(card, div_row + 2, x0, inner_w, &chips2, tokens);
}

/// Center the original welcome wordmark above the workbench composer.
pub fn renderHomeLogo(win: vaxis.Window, tokens: ThemeTokens, y: u16) void {
    if (win.width < zbit_logo_cols or win.height -| y < ZBIT_LOGO.len) return;
    const x = (win.width - @as(u16, zbit_logo_cols)) / 2;
    for (ZBIT_LOGO, 0..) |line, i| {
        drawGradientLine(win, y + @as(u16, @intCast(i)), x, line, zbit_logo_cols, tokens);
    }
}

/// Draws the centered Cold Cyber welcome block into `body` (bounded by `x0 .. x0 + card_w`).
pub fn renderWelcome(fa: std.mem.Allocator, body: vaxis.Window, tokens: ThemeTokens, state: *const TuiAppState, x0: u16, card_w: u16, sidebar_visible: bool) !void {
    _ = sidebar_visible;
    if (card_w < 8 or body.height == 0 or x0 >= body.width) return;
    const area_w: u16 = @min(card_w, body.width - x0);
    const area_h: u16 = body.height;
    const ver_raw = state.chrome.version();
    const ver_str = if (ver_raw.len > 0) ver_raw else "0.2.0";
    const ver_pill = try fa.print(" v{s} ", .{ver_str});
    const mode = chooseWelcomeLayout(area_w, area_h);

    if (mode == .ultra_compact) {
        const brand_hdr = "◆ Z B I T";
        const hdr_total_w = utf8DisplayWidth(brand_hdr) + 1 + utf8DisplayWidth(ver_pill);
        const raw_tips: []const u8 = if (area_w >= 36)
            "/ commands · @ files · Ctrl+P panel"
        else if (area_w >= 24)
            "/ cmd · @ files · Ctrl+P"
        else
            "/ · @ · Ctrl+P";
        const tips_line = try truncateUtf8ToWidth(fa, raw_tips, area_w);
        const cwd = state.workspaceAbs();
        const cwd_line = if (cwd.len > 0) try tailTruncate(fa, cwd, area_w) else "";
        const want_rows: u16 = 2 + @as(u16, @intFromBool(cwd_line.len > 0));
        const line_count: u16 = @min(area_h, want_rows);
        const top: u16 = (area_h -| line_count) / 2;
        var urow: u16 = top;

        if (urow < area_h) {
            const h_col: u16 = x0 + @as(u16, @intCast((@as(usize, area_w) -| hdr_total_w) / 2));
            drawGradientLine(body, urow, h_col, brand_hdr, utf8DisplayWidth(brand_hdr), tokens);
            const pcol = h_col + @as(u16, @intCast(utf8DisplayWidth(brand_hdr))) + 1;
            if (pcol < x0 + area_w) {
                const pst: vaxis.Style = if (tokens.mode == .no_color)
                    .{ .reverse = true }
                else
                    .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card_header, .bold = true };
                _ = body.printSegment(.{ .text = try truncateUtf8ToWidth(fa, ver_pill, (x0 + area_w) -| pcol), .style = pst }, .{ .row_offset = urow, .col_offset = pcol });
            }
            urow += 1;
        }
        if (urow < area_h) {
            const tcol: u16 = x0 + @as(u16, @intCast((@as(usize, area_w) -| utf8DisplayWidth(tips_line)) / 2));
            _ = body.printSegment(.{ .text = tips_line, .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_canvas } }, .{ .row_offset = urow, .col_offset = tcol });
            urow += 1;
        }
        if (urow < area_h and cwd_line.len > 0) {
            const ccol: u16 = x0 + @as(u16, @intCast((@as(usize, area_w) -| utf8DisplayWidth(cwd_line)) / 2));
            _ = body.printSegment(.{ .text = cwd_line, .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_canvas } }, .{ .row_offset = urow, .col_offset = ccol });
        }
        return;
    }

    const use_big_logo = (area_h >= 18 and area_w >= 32) and (mode == .two_col_bento or area_h >= 21);
    const bento_h: u16 = if (mode == .two_col_bento)
        (if (area_h >= 18) 9 else 8)
    else
        (if (area_h >= 20) 10 else 9);
    const header_h: u16 = if (use_big_logo) 7 else 3;
    const total_h: u16 = header_h + bento_h;
    const top: u16 = (area_h -| total_h) / 2;
    var row: u16 = top;

    if (use_big_logo) {
        const logo_col: u16 = x0 + @as(u16, @intCast((@as(usize, area_w) -| zbit_logo_cols) / 2));
        for (ZBIT_LOGO) |ln| {
            if (row >= area_h) break;
            drawGradientLine(body, row, logo_col, ln, zbit_logo_cols, tokens);
            row += 1;
        }
        if (row < area_h) {
            const sub = "Zig Coding Agent Harness";
            const meta_w = utf8DisplayWidth(ver_pill) + 2 + utf8DisplayWidth(sub);
            if (meta_w <= area_w) {
                const mcol: u16 = x0 + @as(u16, @intCast((@as(usize, area_w) -| meta_w) / 2));
                const pst: vaxis.Style = if (tokens.mode == .no_color)
                    .{ .reverse = true }
                else
                    .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card_header, .bold = true };
                _ = body.printSegment(.{ .text = ver_pill, .style = pst }, .{ .row_offset = row, .col_offset = mcol });
                _ = body.printSegment(.{
                    .text = sub,
                    .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_canvas },
                }, .{ .row_offset = row, .col_offset = mcol + @as(u16, @intCast(utf8DisplayWidth(ver_pill))) + 2 });
            } else {
                const pcol: u16 = x0 + @as(u16, @intCast((@as(usize, area_w) -| utf8DisplayWidth(ver_pill)) / 2));
                _ = body.printSegment(.{
                    .text = ver_pill,
                    .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card_header, .bold = true },
                }, .{ .row_offset = row, .col_offset = pcol });
            }
            row += 1;
        }
        if (row < area_h) row += 1; // blank gap before Bento cards
    } else {
        const brand_hdr = "◆ Z B I T";
        const hdr_w = utf8DisplayWidth(brand_hdr) + 2 + utf8DisplayWidth(ver_pill);
        if (row < area_h) {
            const hcol: u16 = x0 + @as(u16, @intCast((@as(usize, area_w) -| hdr_w) / 2));
            drawGradientLine(body, row, hcol, brand_hdr, utf8DisplayWidth(brand_hdr), tokens);
            const pst: vaxis.Style = if (tokens.mode == .no_color)
                .{ .reverse = true }
            else
                .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card_header, .bold = true };
            _ = body.printSegment(.{
                .text = ver_pill,
                .style = pst,
            }, .{ .row_offset = row, .col_offset = hcol + @as(u16, @intCast(utf8DisplayWidth(brand_hdr))) + 2 });
            row += 1;
        }
        if (row < area_h) {
            const sub = "Zig Coding Agent Harness";
            const scol: u16 = x0 + @as(u16, @intCast((@as(usize, area_w) -| utf8DisplayWidth(sub)) / 2));
            _ = body.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, sub, area_w),
                .style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_canvas },
            }, .{ .row_offset = row, .col_offset = scol });
            row += 1;
        }
        if (row < area_h) row += 1;
    }

    if (row + 3 > area_h) return;
    const avail_bento_h: u16 = @min(bento_h, area_h - row);

    if (mode == .two_col_bento) {
        const bento_w: u16 = @min(area_w, @as(u16, 94));
        const bx: u16 = x0 + (area_w - bento_w) / 2;
        const gap: u16 = 3;
        const left_w: u16 = (bento_w - gap) / 2;
        const right_w: u16 = bento_w - gap - left_w;
        paintElevatedCardShadow(body, bx, row, left_w, avail_bento_h, tokens);
        paintElevatedCardShadow(body, bx + left_w + gap, row, right_w, avail_bento_h, tokens);
        const left_card = body.child(.{ .x_off = @intCast(bx), .y_off = @intCast(row), .width = left_w, .height = avail_bento_h });
        const right_card = body.child(.{ .x_off = @intCast(bx + left_w + gap), .y_off = @intCast(row), .width = right_w, .height = avail_bento_h });
        try renderWorkspaceCard(fa, left_card, tokens, state);
        try renderRecentAndKeysCard(fa, right_card, tokens, state);
    } else {
        const stack_w: u16 = @min(area_w, @as(u16, 64));
        const sx: u16 = x0 + (area_w - stack_w) / 2;
        paintElevatedCardShadow(body, sx, row, stack_w, avail_bento_h, tokens);
        const stack_card = body.child(.{ .x_off = @intCast(sx), .y_off = @intCast(row), .width = stack_w, .height = avail_bento_h });
        try renderStackedCard(fa, stack_card, tokens, state);
    }
}

// ════════════════ Tests ════════════════

test "planPill degrades by width and never overflows" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();
    var width: u16 = 120;
    while (width >= 6) : (width -= 1) {
        const p = try planPill(fa, width, 2, 5, "wire the parser into the build", 3);
        const lw = utf8DisplayWidth(p.left);
        const rw = utf8DisplayWidth(p.right);
        try std.testing.expect(lw <= width);
        if (p.right.len > 0) {
            try std.testing.expect(p.right_col >= lw);
            try std.testing.expect(p.right_col + rw <= width);
        }
    }
    const wide = try planPill(fa, 120, 2, 5, "build it", 3);
    try std.testing.expectEqualStrings(" ≡ 2/5 · build it", wide.left);
    try std.testing.expectEqualStrings(" ↳ 3 queued · Ctrl+Q ", wide.right);
    const narrow = try planPill(fa, 24, 2, 5, "build it", 3);
    try std.testing.expect(std.mem.startsWith(u8, narrow.left, " ≡ 2/5"));
    try std.testing.expect(narrow.right.len > 0 and !std.mem.containsAtLeast(u8, narrow.right, 1, "Ctrl"));
}

test "planPill queue only and todo only" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();
    const q = try planPill(fa, 40, 0, 0, null, 2);
    try std.testing.expectEqualStrings("", q.left);
    try std.testing.expectEqualStrings(" ↳ 2 queued · Ctrl+Q ", q.right);
    const t = try planPill(fa, 40, 1, 2, "x", 0);
    try std.testing.expectEqualStrings(" ≡ 1/2 · x", t.left);
    try std.testing.expectEqualStrings("", t.right);
}

test "withPlan prepends plan section only with todos" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();
    var st = TuiAppState.init(false);
    defer st.deinit(std.testing.allocator);
    const base = [_][]const u8{ "  ── Runtime ──", "  x" };
    const none = try withPlan(fa, &st, &base);
    try std.testing.expectEqual(@as(usize, 2), none.len);
    try st.chrome.setTodo(std.testing.allocator, &.{ "a", "b" }, &.{ .done, .in_progress });
    const with = try withPlan(fa, &st, &base);
    try std.testing.expectEqual(@as(usize, 5), with.len);
    try std.testing.expect(std.mem.indexOf(u8, with[0], "Plan (1/2)") != null);
    try std.testing.expectEqualStrings("  ── Runtime ──", with[3]);
}

test "chooseWelcomeLayout selects two-column, stacked, or ultra-compact" {
    try std.testing.expectEqual(WelcomeLayoutMode.two_col_bento, chooseWelcomeLayout(76, 16));
    try std.testing.expectEqual(WelcomeLayoutMode.two_col_bento, chooseWelcomeLayout(120, 40));
    try std.testing.expectEqual(WelcomeLayoutMode.stacked_card, chooseWelcomeLayout(56, 18));
    try std.testing.expectEqual(WelcomeLayoutMode.ultra_compact, chooseWelcomeLayout(40, 10));
    try std.testing.expectEqual(WelcomeLayoutMode.ultra_compact, chooseWelcomeLayout(24, 8));
}

test "welcome hidden once the transcript has content" {
    var st = TuiAppState.init(false);
    defer st.deinit(std.testing.allocator);
    try std.testing.expect(welcomeVisible(&st));
    try st.md.appendUserMessage(std.testing.allocator, "hi");
    try std.testing.expect(!welcomeVisible(&st));
}

test "composerPlaceholder preserves / and @ cue at 36 cols and narrowStatusCue prioritizes perm and Esc" {
    try std.testing.expect(std.mem.indexOf(u8, composerPlaceholder(31), "/") != null);
    try std.testing.expect(std.mem.indexOf(u8, composerPlaceholder(31), "@") != null);
    try std.testing.expect(utf8DisplayWidth(composerPlaceholder(31)) <= 31);
    try std.testing.expectEqualStrings("Message zbit…", composerPlaceholder(18));

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();
    const cue = try narrowStatusCue(fa, 24, true, "[ASK]", "very-long-model-name");
    try std.testing.expect(std.mem.indexOf(u8, cue, "[ASK]") != null);
    try std.testing.expect(std.mem.indexOf(u8, cue, "Esc") != null);
    try std.testing.expect(utf8DisplayWidth(cue) <= 24);
}

// ════════════════ Terminal exit summary card ════════════════

pub const ExitSummary = struct {
    focus_layout: bool = false,
    language: theme.Language = .zh,
    enabled: bool = true,
    no_color: bool = false,
    indexed_colors: bool = false,
    cols: u16 = 80,
    tokens: ThemeTokens = theme.themeTokens(.dark),

    version_buf: [32]u8 = @splat(0),
    version_len: usize = 0,
    workspace_buf: [128]u8 = @splat(0),
    workspace_len: usize = 0,
    session_id_buf: [128]u8 = @splat(0),
    session_id_len: usize = 0,
    session_saved: bool = false,
    title_buf: [160]u8 = @splat(0),
    title_len: usize = 0,
    provider_buf: [64]u8 = @splat(0),
    provider_len: usize = 0,
    model_buf: [128]u8 = @splat(0),
    model_len: usize = 0,

    turns: usize = 0,
    duration_ms: u64 = 0,
    total_prompt_tokens: u64 = 0,
    total_cached_tokens: u64 = 0,
    total_completion_tokens: u64 = 0,
    kv_hit_pct: u8 = 0,
    cache_known: bool = true,
    ctx_pct: u8 = 0,
    modified_files_count: usize = 0,
    modified_added: u32 = 0,
    modified_removed: u32 = 0,

    fn copyUtf8Truncated(dst: []u8, src: []const u8) usize {
        if (src.len <= dst.len) {
            @memcpy(dst[0..src.len], src);
            return src.len;
        }
        var end = dst.len;
        while (end > 0 and (src[end] & 0xC0) == 0x80) : (end -= 1) {}
        if (end > 0) @memcpy(dst[0..end], src[0..end]);
        return end;
    }

    pub fn setVersion(self: *ExitSummary, s: []const u8) void {
        self.version_len = copyUtf8Truncated(&self.version_buf, s);
    }
    pub fn version(self: *const ExitSummary) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    pub fn setWorkspace(self: *ExitSummary, s: []const u8) void {
        self.workspace_len = copyUtf8Truncated(&self.workspace_buf, s);
    }
    pub fn workspace(self: *const ExitSummary) []const u8 {
        return self.workspace_buf[0..self.workspace_len];
    }

    pub fn setSessionId(self: *ExitSummary, s: []const u8) void {
        self.session_id_len = copyUtf8Truncated(&self.session_id_buf, s);
    }
    pub fn sessionId(self: *const ExitSummary) []const u8 {
        return self.session_id_buf[0..self.session_id_len];
    }

    pub fn setTitle(self: *ExitSummary, s: []const u8) void {
        self.title_len = copyUtf8Truncated(&self.title_buf, s);
    }
    pub fn title(self: *const ExitSummary) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn setProvider(self: *ExitSummary, s: []const u8) void {
        self.provider_len = copyUtf8Truncated(&self.provider_buf, s);
    }
    pub fn provider(self: *const ExitSummary) []const u8 {
        return self.provider_buf[0..self.provider_len];
    }

    pub fn setModel(self: *ExitSummary, s: []const u8) void {
        self.model_len = copyUtf8Truncated(&self.model_buf, s);
    }
    pub fn model(self: *const ExitSummary) []const u8 {
        return self.model_buf[0..self.model_len];
    }
};

pub fn formatCompactTokens(buf: []u8, n: u64) []const u8 {
    if (n >= 1_000_000) {
        const tenths = (n + 50_000) / 100_000;
        return std.fmt.bufPrint(buf, "{d}.{d}M", .{ tenths / 10, tenths % 10 }) catch "0";
    }
    if (n >= 1_000) {
        const tenths = (n + 50) / 100;
        if (tenths >= 1000) {
            return std.fmt.bufPrint(buf, "{d}k", .{tenths / 10}) catch "0";
        }
        return std.fmt.bufPrint(buf, "{d}.{d}k", .{ tenths / 10, tenths % 10 }) catch "0";
    }
    return std.fmt.bufPrint(buf, "{d}", .{n}) catch "0";
}

pub fn formatCompactDuration(buf: []u8, ms: u64) []const u8 {
    if (ms < 1000) return "<1s";
    const total_sec = ms / 1000;
    if (total_sec < 60) {
        return std.fmt.bufPrint(buf, "{d}s", .{total_sec}) catch "<1s";
    }
    const mins = total_sec / 60;
    const secs = total_sec % 60;
    if (mins < 60) {
        if (secs == 0) return std.fmt.bufPrint(buf, "{d}m", .{mins}) catch "<1s";
        return std.fmt.bufPrint(buf, "{d}m {d}s", .{ mins, secs }) catch "<1s";
    }
    const hours = mins / 60;
    const rem_mins = mins % 60;
    return std.fmt.bufPrint(buf, "{d}h {d:0>2}m", .{ hours, rem_mins }) catch "<1s";
}

fn sanitizeInlineInto(dst: []u8, raw: []const u8) []const u8 {
    var tmp: [256]u8 = undefined;
    var n: usize = 0;
    var prev_space = false;
    var i: usize = 0;
    while (i < raw.len and n < tmp.len) {
        const b = raw[i];
        if (b == '\x1b') {
            i += 1;
            if (i < raw.len and raw[i] == '[') {
                i += 1;
                while (i < raw.len and !(raw[i] >= 0x40 and raw[i] <= 0x7E)) : (i += 1) {}
                if (i < raw.len) i += 1;
            }
            continue;
        }
        if (b == '\r' or b == '\n' or b == '\t' or b == ' ') {
            if (n > 0 and !prev_space) {
                tmp[n] = ' ';
                n += 1;
                prev_space = true;
            }
            i += 1;
            continue;
        }
        if (b < 0x20 or b == 0x7F) {
            i += 1;
            continue;
        }
        const sl = std.unicode.utf8ByteSequenceLength(b) catch 1;
        if (i + sl <= raw.len) {
            if (n + sl > tmp.len) break;
            @memcpy(tmp[n .. n + sl], raw[i .. i + sl]);
            n += sl;
            i += sl;
        } else {
            tmp[n] = '?';
            n += 1;
            i += 1;
        }
        prev_space = false;
    }
    while (n > 0 and tmp[n - 1] == ' ') : (n -= 1) {}
    const end: usize = if (n <= dst.len) n else blk: {
        var e = dst.len;
        while (e > 0 and (tmp[e] & 0xC0) == 0x80) : (e -= 1) {}
        break :blk e;
    };
    if (end > 0) @memcpy(dst[0..end], tmp[0..end]);
    return dst[0..end];
}

fn truncateSliceToCols(s: []const u8, max_cols: usize, buf: []u8) []const u8 {
    if (max_cols == 0) return "";
    if (utf8DisplayWidth(s) <= max_cols) return s;
    if (max_cols == 1) return "…";
    const budget = max_cols - 1;
    var used: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const sl = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const next_i = @min(s.len, i + sl);
        const cp: u21 = if (next_i - i == sl) (std.unicode.utf8Decode(s[i..next_i]) catch s[i]) else s[i];
        const cw = theme.codepointDisplayWidth(cp);
        if (used + cw > budget) break;
        used += cw;
        i = next_i;
    }
    const copy_n = @min(i, buf.len -| 3);
    if (copy_n > 0) @memcpy(buf[0..copy_n], s[0..copy_n]);
    const ell = "…";
    if (copy_n + ell.len <= buf.len) {
        @memcpy(buf[copy_n .. copy_n + ell.len], ell);
        return buf[0 .. copy_n + ell.len];
    }
    return buf[0..copy_n];
}

const ExitColor = enum { none, indexed, rgb };

fn writeFgSgr(writer: *std.Io.Writer, use_color: ExitColor, color: vaxis.Color, is_bold: bool) !void {
    if (use_color == .none) return;
    switch (if (use_color == .indexed) theme.indexedColor(color) else color) {
        .index => |idx| try writer.print("\x1b[{s}38;5;{d}m", .{ if (is_bold) "1;" else "", idx }),
        .rgb => |rgb| {
            if (is_bold) {
                try writer.print("\x1b[1;38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] });
            } else {
                try writer.print("\x1b[38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] });
            }
        },
        else => {
            if (is_bold) try writer.writeAll("\x1b[1m");
        },
    }
}

fn writeResetSgr(writer: *std.Io.Writer, use_color: ExitColor) !void {
    if (use_color != .none) try writer.writeAll("\x1b[0m");
}

fn writeGradientLogoRow(writer: *std.Io.Writer, row_text: []const u8, use_color: ExitColor, tokens: ThemeTokens) !void {
    if (use_color == .none) {
        try writer.writeAll(row_text);
        return;
    }
    var prev_rgb: ?[3]u8 = null;
    var vis_idx: usize = 0;
    var i: usize = 0;
    while (i < row_text.len) {
        const slen = std.unicode.utf8ByteSequenceLength(row_text[i]) catch 1;
        const next_i = @min(row_text.len, i + slen);
        const ch = row_text[i..next_i];
        const gw = utf8DisplayWidth(ch);
        if (std.mem.eql(u8, ch, " ")) {
            try writer.writeByte(' ');
        } else {
            const fg = if (vis_idx * 2 < zbit_logo_cols)
                theme.gradientRgb(tokens.fg_primary, tokens.accent, vis_idx, (zbit_logo_cols + 1) / 2)
            else
                theme.gradientRgb(tokens.accent, tokens.accent_alt, vis_idx -| (zbit_logo_cols / 2), zbit_logo_cols -| (zbit_logo_cols / 2));
            switch (fg) {
                .rgb => |rgb| {
                    if (prev_rgb == null or !std.meta.eql(prev_rgb.?, rgb)) {
                        try writeFgSgr(writer, use_color, fg, true);
                        prev_rgb = rgb;
                    }
                },
                else => {},
            }
            try writer.writeAll(ch);
        }
        vis_idx += gw;
        i = next_i;
    }
    if (prev_rgb != null) try writer.writeAll("\x1b[0m");
}

fn writeExitLabel(writer: *std.Io.Writer, use_color: ExitColor, tokens: ThemeTokens, label: []const u8) !void {
    try writeFgSgr(writer, use_color, tokens.fg_muted, false);
    try writer.writeAll(label);
    try writer.splatByteAll(' ', 9 -| utf8DisplayWidth(label));
    try writeResetSgr(writer, use_color);
}

pub fn formatExitSummary(writer: *std.Io.Writer, summary: *const ExitSummary) !void {
    if (!summary.enabled) return;

    const tokens = summary.tokens;
    const use_color: ExitColor = if (summary.no_color or tokens.mode == .no_color) .none else if (summary.indexed_colors) .indexed else .rgb;

    var ver_raw: [32]u8 = undefined;
    const ver_clean = sanitizeInlineInto(&ver_raw, summary.version());
    const ver_str = if (ver_clean.len > 0) ver_clean else "0.5.0";

    var ws_raw: [128]u8 = undefined;
    const ws_str = sanitizeInlineInto(&ws_raw, summary.workspace());

    var sid_raw: [128]u8 = undefined;
    const sid_str = sanitizeInlineInto(&sid_raw, summary.sessionId());

    var title_raw: [160]u8 = undefined;
    const title_str = sanitizeInlineInto(&title_raw, summary.title());

    var prov_raw: [64]u8 = undefined;
    const prov_str = sanitizeInlineInto(&prov_raw, summary.provider());

    var model_raw: [128]u8 = undefined;
    const model_clean = sanitizeInlineInto(&model_raw, summary.model());
    const model_base = if (model_clean.len > 0) model_clean else "default";

    var model_full_buf: [196]u8 = undefined;
    const model_full = if (prov_str.len > 0 and std.mem.indexOfScalar(u8, model_base, '/') == null)
        std.fmt.bufPrint(&model_full_buf, "{s}/{s}", .{ prov_str, model_base }) catch model_base
    else
        model_base;

    // Empty unsaved session: emit a crisp single line and omit dead `--resume`.
    if (!summary.session_saved and summary.turns == 0) {
        try writer.writeAll("\n  ");
        try writeFgSgr(writer, use_color, tokens.accent, true);
        try writer.writeAll("zbit");
        try writeResetSgr(writer, use_color);
        try writer.writeByte(' ');
        try writeFgSgr(writer, use_color, tokens.fg_muted, false);
        if (summary.focus_layout and summary.language == .zh) try writer.print("v{s} · 未发送消息，已退出", .{ver_str}) else try writer.print("v{s} · exited (no messages sent)", .{ver_str});
        try writeResetSgr(writer, use_color);
        try writer.writeByte('\n');
        return;
    }

    var in_tok_buf: [24]u8 = undefined;
    var out_tok_buf: [24]u8 = undefined;
    var dur_buf: [32]u8 = undefined;
    var kv_buf: [8]u8 = undefined;
    const kv = if (summary.cache_known) try std.fmt.bufPrint(&kv_buf, "{d}%", .{summary.kv_hit_pct}) else "—";
    const in_str = formatCompactTokens(&in_tok_buf, summary.total_prompt_tokens);
    const out_str = formatCompactTokens(&out_tok_buf, summary.total_completion_tokens);
    const dur_str = formatCompactDuration(&dur_buf, summary.duration_ms);
    const turn_noun: []const u8 = if (summary.focus_layout and summary.language == .zh) "轮" else if (summary.turns == 1) "turn" else "turns";

    const wide = summary.cols >= 72;
    const right_budget: usize = if (wide) @max(@as(usize, 32), @as(usize, summary.cols) -| 33) else @max(@as(usize, 24), @as(usize, summary.cols) -| 13);

    try writer.writeByte('\n');

    if (wide) {
        // Row 0: logo[0] + vX.Y.Z · workspace
        try writer.writeAll("  ");
        try writeGradientLogoRow(writer, ZBIT_LOGO[0], use_color, tokens);
        try writer.writeAll("   ");
        try writeFgSgr(writer, use_color, tokens.accent, true);
        try writer.print("v{s}", .{ver_str});
        try writeResetSgr(writer, use_color);
        if (ws_str.len > 0) {
            var ws_trunc_buf: [132]u8 = undefined;
            const ws_budget = right_budget -| (ver_str.len + 4);
            const ws_disp = truncateSliceToCols(ws_str, @max(@as(usize, 8), ws_budget), &ws_trunc_buf);
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.writeAll(" · ");
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            try writer.writeAll(ws_disp);
            try writeResetSgr(writer, use_color);
        }
        try writer.writeByte('\n');

        // Row 1: logo[1] + Session  <id> · "<title>"
        try writer.writeAll("  ");
        try writeGradientLogoRow(writer, ZBIT_LOGO[1], use_color, tokens);
        try writer.writeAll("   ");
        try writeExitLabel(writer, use_color, tokens, if (summary.focus_layout and summary.language == .zh) "会话" else "Session");
        if (sid_str.len > 0) {
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            try writer.writeAll(sid_str);
            try writeResetSgr(writer, use_color);
            if (title_str.len > 0 and right_budget > 9 + sid_str.len + 8) {
                var t_trunc_buf: [164]u8 = undefined;
                const t_budget = @min(@as(usize, 36), right_budget -| (9 + sid_str.len + 5));
                const t_disp = truncateSliceToCols(title_str, t_budget, &t_trunc_buf);
                if (t_disp.len > 0) {
                    try writeFgSgr(writer, use_color, tokens.fg_muted, false);
                    try writer.print(" · \"{s}\"", .{t_disp});
                    try writeResetSgr(writer, use_color);
                }
            }
        } else if (title_str.len > 0) {
            var t_trunc_buf: [164]u8 = undefined;
            const t_disp = truncateSliceToCols(title_str, right_budget -| 11, &t_trunc_buf);
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            try writer.print("\"{s}\"", .{t_disp});
            try writeResetSgr(writer, use_color);
        } else {
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.writeAll(if (summary.focus_layout and summary.language == .zh) "（临时会话）" else "(ephemeral)");
            try writeResetSgr(writer, use_color);
        }
        try writer.writeByte('\n');

        // Row 2: logo[2] + Model  <provider/model> · <N> turns · <duration>
        try writer.writeAll("  ");
        try writeGradientLogoRow(writer, ZBIT_LOGO[2], use_color, tokens);
        try writer.writeAll("   ");
        try writeExitLabel(writer, use_color, tokens, if (summary.focus_layout and summary.language == .zh) "模型" else "Model");
        {
            var m_trunc_buf: [200]u8 = undefined;
            const tail_meta_reserve: usize = 22;
            const m_budget = @max(@as(usize, 12), right_budget -| (9 + tail_meta_reserve));
            const m_disp = truncateSliceToCols(model_full, m_budget, &m_trunc_buf);
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            try writer.writeAll(m_disp);
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.print(" · {d} {s} · {s}", .{ summary.turns, turn_noun, dur_str });
            try writeResetSgr(writer, use_color);
        }
        try writer.writeByte('\n');

        // Row 3: logo[3] + Usage
        try writer.writeAll("  ");
        try writeGradientLogoRow(writer, ZBIT_LOGO[3], use_color, tokens);
        try writer.writeAll("   ");
        try writeExitLabel(writer, use_color, tokens, if (summary.focus_layout and summary.language == .zh) "用量" else "Usage");
        const has_usage = summary.total_prompt_tokens > 0 or summary.total_completion_tokens > 0;
        if (summary.focus_layout and has_usage) {
            var usage_buf: [96]u8 = undefined;
            const usage = if (summary.language == .en) try std.fmt.bufPrint(&usage_buf, "{s} in · {s} out · KV {s} · ctx {d}%", .{ in_str, out_str, kv, summary.ctx_pct }) else try std.fmt.bufPrint(&usage_buf, "输入 {s} · 输出 {s} · 命中 {s} · 上下文 {d}%", .{ in_str, out_str, kv, summary.ctx_pct });
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            if (utf8DisplayWidth(usage) <= right_budget -| 9) {
                try writer.writeAll(usage);
            } else {
                if (summary.language == .en) try writer.print("↓{s} ↑{s} KV{s} ctx{d}%", .{ in_str, out_str, kv, summary.ctx_pct }) else try writer.print("↓{s} ↑{s} 命中{s} 窗{d}%", .{ in_str, out_str, kv, summary.ctx_pct });
            }
            try writeResetSgr(writer, use_color);
        } else if (has_usage) {
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            try writer.print("{s} in", .{in_str});
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.print(" ({s} KV cache)", .{kv});
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            try writer.print(" · {s} out", .{out_str});
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.print(" · ctx {d}%", .{summary.ctx_pct});
            try writeResetSgr(writer, use_color);
        } else if (summary.ctx_pct > 0) {
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.print("ctx {d}%", .{summary.ctx_pct});
            try writeResetSgr(writer, use_color);
        } else {
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.writeAll("—");
            try writeResetSgr(writer, use_color);
        }
        try writer.writeByte('\n');

        // Row 4: logo[4] + optional summary-only Files row
        try writer.writeAll("  ");
        try writeGradientLogoRow(writer, ZBIT_LOGO[4], use_color, tokens);
        if (summary.modified_files_count > 0) {
            try writer.writeAll("   ");
            try writeExitLabel(writer, use_color, tokens, if (summary.focus_layout and summary.language == .zh) "文件" else "Files");
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            if (summary.focus_layout and summary.language == .zh) try writer.print("已修改 {d} 个文件 (", .{summary.modified_files_count}) else try writer.print("{d} modified (", .{summary.modified_files_count});
            try writeFgSgr(writer, use_color, tokens.ok, false);
            try writer.print("+{d}", .{summary.modified_added});
            try writeResetSgr(writer, use_color);
            try writer.writeByte(' ');
            try writeFgSgr(writer, use_color, tokens.err, false);
            try writer.print("-{d}", .{summary.modified_removed});
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            try writer.writeByte(')');
            try writeResetSgr(writer, use_color);
        }
        try writer.writeByte('\n');
    } else {
        // Narrow (< 72 cols) stacked compact summary
        try writer.writeAll("  ");
        try writeFgSgr(writer, use_color, tokens.accent, true);
        try writer.print("zbit v{s}", .{ver_str});
        try writeResetSgr(writer, use_color);
        if (ws_str.len > 0) {
            var ws_trunc_buf: [132]u8 = undefined;
            const ws_disp = truncateSliceToCols(ws_str, @max(@as(usize, 8), right_budget), &ws_trunc_buf);
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.print(" · {s}", .{ws_disp});
            try writeResetSgr(writer, use_color);
        }
        try writer.writeByte('\n');

        try writer.writeAll("  ");
        try writeExitLabel(writer, use_color, tokens, if (summary.focus_layout and summary.language == .zh) "会话" else "Session");
        if (sid_str.len > 0) {
            var s_trunc_buf: [132]u8 = undefined;
            const s_disp = truncateSliceToCols(sid_str, right_budget, &s_trunc_buf);
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            try writer.writeAll(s_disp);
            try writeResetSgr(writer, use_color);
        } else {
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.writeAll(if (summary.focus_layout and summary.language == .zh) "（临时会话）" else "(ephemeral)");
            try writeResetSgr(writer, use_color);
        }
        try writer.writeByte('\n');

        try writer.writeAll("  ");
        try writeExitLabel(writer, use_color, tokens, if (summary.focus_layout and summary.language == .zh) "模型" else "Model");
        {
            var m_trunc_buf: [200]u8 = undefined;
            const m_disp = truncateSliceToCols(model_full, @max(@as(usize, 10), right_budget -| 16), &m_trunc_buf);
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            try writer.print("{s} · {d} {s} · {s}", .{ m_disp, summary.turns, turn_noun, dur_str });
            try writeResetSgr(writer, use_color);
        }
        try writer.writeByte('\n');

        try writer.writeAll("  ");
        try writeExitLabel(writer, use_color, tokens, if (summary.focus_layout and summary.language == .zh) "用量" else "Usage");
        if (summary.total_prompt_tokens > 0 or summary.total_completion_tokens > 0) {
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            if (summary.focus_layout and summary.language == .zh) try writer.print("↓{s} 命中{s} ↑{s} 窗{d}%", .{ in_str, kv, out_str, summary.ctx_pct }) else try writer.print("{s} in ({s} cache) · {s} out · ctx {d}%", .{ in_str, kv, out_str, summary.ctx_pct });
            try writeResetSgr(writer, use_color);
        } else {
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.print("ctx {d}%", .{summary.ctx_pct});
            try writeResetSgr(writer, use_color);
        }
        try writer.writeByte('\n');

        if (summary.modified_files_count > 0) {
            try writer.writeAll("  ");
            try writeExitLabel(writer, use_color, tokens, if (summary.focus_layout and summary.language == .zh) "文件" else "Files");
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            if (summary.focus_layout and summary.language == .zh) try writer.print("已修改 {d} 个文件 (", .{summary.modified_files_count}) else try writer.print("{d} modified (", .{summary.modified_files_count});
            try writeFgSgr(writer, use_color, tokens.ok, false);
            try writer.print("+{d}", .{summary.modified_added});
            try writeResetSgr(writer, use_color);
            try writer.writeByte(' ');
            try writeFgSgr(writer, use_color, tokens.err, false);
            try writer.print("-{d}", .{summary.modified_removed});
            try writeFgSgr(writer, use_color, tokens.fg_primary, false);
            try writer.writeByte(')');
            try writeResetSgr(writer, use_color);
            try writer.writeByte('\n');
        }
    }

    if (summary.session_saved and sid_str.len > 0) {
        try writer.writeAll("\n  ");
        try writeFgSgr(writer, use_color, tokens.fg_muted, false);
        try writer.writeAll(if (summary.focus_layout and summary.language == .zh) "恢复会话  " else "Resume: ");
        try writeFgSgr(writer, use_color, tokens.accent, true);
        try writer.print("zbit --resume {s}", .{sid_str});
        try writeResetSgr(writer, use_color);
        if (summary.cols >= 68) {
            try writeFgSgr(writer, use_color, tokens.fg_muted, false);
            try writer.writeAll(if (summary.focus_layout and summary.language == .zh) "  （最近会话用 zbit -c）" else "  (or zbit -c for latest)");
            try writeResetSgr(writer, use_color);
        }
        try writer.writeByte('\n');
    }
}
