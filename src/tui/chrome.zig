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
    return state.queue.items.items.len > 0 or state.chrome.todos.items.len > 0;
}

pub const PillPlan = struct {
    left: []const u8 = "",
    left_badge: []const u8 = "",
    left_task: []const u8 = "",
    right: []const u8 = "",
    right_col: u16 = 0,
};

/// Plans the one-row pill above the composer. Degrades by width like the status bar:
/// queue ` ⧗ N queued · Ctrl+Q ` → ` ⧗ N queued ` → ` ⧗ N ` → hidden; todo item text is truncated, then ` ☑ d/t ` stays.
/// Returned slices are allocated in `fa` (frame arena).
pub fn planPill(fa: std.mem.Allocator, width: u16, todo_done: usize, todo_total: usize, current: ?[]const u8, queued: usize) !PillPlan {
    const w: usize = width;
    const badge: []const u8 = if (todo_total > 0) try fa.print(" ☑ {d}/{d} ", .{ todo_done, todo_total }) else "";
    const badge_w = utf8DisplayWidth(badge);
    const rights = [_][]const u8{
        if (queued > 0) try fa.print(" ⧗ {d} queued · Ctrl+Q ", .{queued}) else "",
        if (queued > 0) try fa.print(" ⧗ {d} queued ", .{queued}) else "",
        if (queued > 0) try fa.print(" ⧗ {d} ", .{queued}) else "",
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
    const plan = try planPill(
        fa,
        strip_win.width,
        done,
        total,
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
            const task_col: u16 = @intCast(utf8DisplayWidth(plan.left_badge));
            _ = strip_win.printSegment(.{
                .text = plan.left_task,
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

/// Returns `status_lines` prefixed by a `── Plan ──` section when a todo list exists.
/// `status_lines` is borrowed_in_cb; the returned slice and its text live in `fa`.
pub fn withPlan(fa: std.mem.Allocator, state: *const TuiAppState, status_lines: []const []const u8) ![]const []const u8 {
    const todos = state.chrome.todos.items;
    if (todos.len == 0) return status_lines;
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(fa, try fa.print("  ── Plan ({d}/{d}) ──", .{ state.chrome.todoDone(), todos.len }));
    for (todos) |it| {
        const mark: []const u8 = switch (it.status) {
            .done => "☑",
            .in_progress => "▸",
            .pending => "☐",
        };
        try out.append(fa, try fa.print("  {s} {s}", .{ mark, it.text }));
    }
    try out.appendSlice(fa, status_lines);
    return out.items;
}

// ════════════════ Welcome screen ════════════════

pub fn welcomeVisible(state: *const TuiAppState) bool {
    return state.md.lines.items.len == 0 and state.md.line_buf.items.len == 0 and !state.is_running;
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

fn effortDots(effort: []const u8) []const u8 {
    if (std.mem.eql(u8, effort, "xhigh")) return "●●●●●";
    if (std.mem.eql(u8, effort, "high")) return "●●●●○";
    if (std.mem.eql(u8, effort, "medium") or std.mem.eql(u8, effort, "med")) return "●●●○○";
    if (std.mem.eql(u8, effort, "low")) return "●●○○○";
    return "○○○○○";
}

fn permPillText(perm: []const u8) []const u8 {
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
    sidebar_visible: bool,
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

    // 2. Model + [262k] context pill (only when sidebar is hidden; avoids duplication)
    if (!sidebar_visible and row < max_r) {
        const ctx_k = state.active_context_window / 1000;
        const ctx_pill = try fa.print(" {d}k ", .{ctx_k});
        const pill_w = utf8DisplayWidth(ctx_pill);
        const mod_budget = inner_w -| @as(u16, @intCast(pill_w + 1));
        const mod_shown = try truncateUtf8ToWidth(fa, state.activeModel(), mod_budget);
        _ = card.printSegment(.{
            .text = mod_shown,
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 });
        if (inner_w > pill_w + 4) {
            const pcol: u16 = x0 + @as(u16, @intCast(utf8DisplayWidth(mod_shown))) + 1;
            const pst: vaxis.Style = if (tokens.mode == .no_color)
                .{ .reverse = true }
            else
                .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card_header, .bold = true };
            _ = card.printSegment(.{ .text = ctx_pill, .style = pst }, .{ .row_offset = row, .col_offset = pcol });
        }
        row += 1;
    }

    // 3. Effort dot meter + Permission pill (only when sidebar is hidden; effort & perm sit in status bar)
    if (!sidebar_visible and row < max_r) {
        const effort = state.activeEffortStr();
        const eff_s = try fa.print("{s} {s}", .{ effortDots(effort), effort });
        const perm = state.panel.currentPerm();
        const ptxt = permPillText(perm);
        const pw = utf8DisplayWidth(ptxt);
        const eff_shown = try truncateUtf8ToWidth(fa, eff_s, inner_w -| @as(u16, @intCast(pw + 2)));
        _ = card.printSegment(.{
            .text = eff_shown,
            .style = .{ .fg = tokens.effortColor(effort), .bg = tokens.bg_card, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 });
        if (inner_w > pw + 4) {
            const pcol: u16 = x0 + @as(u16, @intCast(utf8DisplayWidth(eff_shown))) + 2;
            const pst: vaxis.Style = if (tokens.mode == .no_color)
                .{ .reverse = true, .bold = true }
            else
                .{ .fg = tokens.permColor(perm), .bg = tokens.permSoftBg(perm), .bold = true };
            _ = card.printSegment(.{ .text = ptxt, .style = pst }, .{ .row_offset = row, .col_offset = pcol });
        }
        row += 1;
    }

    // 4. Theme & notify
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

    // 5. Provider & view (if room)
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

    // 6. Output & capability summary (if room)
    if (row < max_r) {
        const cap_line = try fa.print("out {d}k · vision:{s} · reason:{s}", .{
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
        const ts = state_mod.formatEpochLocal(&ts_buf, s.updated_sec, tz_ptr, state.local_tz_fixed_offset);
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
    sidebar_visible: bool,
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
    if (!sidebar_visible and row < max_r) {
        const ctx_k = state.active_context_window / 1000;
        const ctx_pill = try fa.print(" {d}k ", .{ctx_k});
        const pill_w = utf8DisplayWidth(ctx_pill);
        const mod_shown = try truncateUtf8ToWidth(fa, state.activeModel(), inner_w -| @as(u16, @intCast(pill_w + 1)));
        _ = card.printSegment(.{
            .text = mod_shown,
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 });
        if (inner_w > pill_w + 4) {
            const pcol: u16 = x0 + @as(u16, @intCast(utf8DisplayWidth(mod_shown))) + 1;
            const pst: vaxis.Style = if (tokens.mode == .no_color)
                .{ .reverse = true }
            else
                .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card_header, .bold = true };
            _ = card.printSegment(.{ .text = ctx_pill, .style = pst }, .{ .row_offset = row, .col_offset = pcol });
        }
        row += 1;
    }
    if (!sidebar_visible and row < max_r) {
        const effort = state.activeEffortStr();
        const perm = state.panel.currentPerm();
        const ptxt = permPillText(perm);
        const eff_s = try fa.print("{s} {s}", .{ effortDots(effort), effort });
        const pw = utf8DisplayWidth(ptxt);
        const eff_shown = try truncateUtf8ToWidth(fa, eff_s, inner_w -| @as(u16, @intCast(pw + 2)));
        _ = card.printSegment(.{
            .text = eff_shown,
            .style = .{ .fg = tokens.effortColor(effort), .bg = tokens.bg_card, .bold = true },
        }, .{ .row_offset = row, .col_offset = x0 });
        if (inner_w > pw + 4) {
            const pcol: u16 = x0 + @as(u16, @intCast(utf8DisplayWidth(eff_shown))) + 2;
            const pst: vaxis.Style = if (tokens.mode == .no_color)
                .{ .reverse = true, .bold = true }
            else
                .{ .fg = tokens.permColor(perm), .bg = tokens.permSoftBg(perm), .bold = true };
            _ = card.printSegment(.{ .text = ptxt, .style = pst }, .{ .row_offset = row, .col_offset = pcol });
        }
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

/// Draws the centered Cold Cyber welcome block into `body` (bounded by `x0 .. x0 + card_w`).
pub fn renderWelcome(fa: std.mem.Allocator, body: vaxis.Window, tokens: ThemeTokens, state: *const TuiAppState, x0: u16, card_w: u16, sidebar_visible: bool) !void {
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
        const mod_line = if (!sidebar_visible)
            try truncateUtf8ToWidth(fa, try fa.print("{s} · {s} · {s}", .{
                state.activeModel(),
                state.activeEffortStr(),
                state.panel.currentPerm(),
            }), area_w)
        else
            "";
        const tips_line = try truncateUtf8ToWidth(fa, "/ commands · @ files · Ctrl+P panel", area_w);
        const cwd = state.workspaceAbs();
        const cwd_line = if (cwd.len > 0) try tailTruncate(fa, cwd, area_w) else "";
        const want_rows: u16 = 2 + @as(u16, @intFromBool(mod_line.len > 0)) + @as(u16, @intFromBool(cwd_line.len > 0));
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
        if (urow < area_h and mod_line.len > 0) {
            const mcol: u16 = x0 + @as(u16, @intCast((@as(usize, area_w) -| utf8DisplayWidth(mod_line)) / 2));
            _ = body.printSegment(.{ .text = mod_line, .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_canvas } }, .{ .row_offset = urow, .col_offset = mcol });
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
        try renderWorkspaceCard(fa, left_card, tokens, state, sidebar_visible);
        try renderRecentAndKeysCard(fa, right_card, tokens, state);
    } else {
        const stack_w: u16 = @min(area_w, @as(u16, 64));
        const sx: u16 = x0 + (area_w - stack_w) / 2;
        paintElevatedCardShadow(body, sx, row, stack_w, avail_bento_h, tokens);
        const stack_card = body.child(.{ .x_off = @intCast(sx), .y_off = @intCast(row), .width = stack_w, .height = avail_bento_h });
        try renderStackedCard(fa, stack_card, tokens, state, sidebar_visible);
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
    try std.testing.expectEqualStrings(" ☑ 2/5 · build it", wide.left);
    try std.testing.expectEqualStrings(" ⧗ 3 queued · Ctrl+Q ", wide.right);
    const narrow = try planPill(fa, 24, 2, 5, "build it", 3);
    try std.testing.expect(std.mem.startsWith(u8, narrow.left, " ☑ 2/5"));
    try std.testing.expect(narrow.right.len > 0 and !std.mem.containsAtLeast(u8, narrow.right, 1, "Ctrl"));
}

test "planPill queue only and todo only" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();
    const q = try planPill(fa, 40, 0, 0, null, 2);
    try std.testing.expectEqualStrings("", q.left);
    try std.testing.expectEqualStrings(" ⧗ 2 queued · Ctrl+Q ", q.right);
    const t = try planPill(fa, 40, 1, 2, "x", 0);
    try std.testing.expectEqualStrings(" ☑ 1/2 · x", t.left);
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
