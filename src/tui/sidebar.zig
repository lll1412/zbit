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

pub const min_screen_width: u16 = 120;
pub const wide_threshold_width: u16 = 150;
pub const narrow_sidebar_width: u16 = 30;
pub const wide_sidebar_width: u16 = 34;

/// Returns the sidebar width in columns (0 when hidden or below 120 cols; 30 for 120..149; 34 for >= 150).
pub fn sidebarWidth(screen_w: u16, screen_h: u16, state: *const TuiAppState) u16 {
    if (screen_w < min_screen_width or screen_h < 10 or state.chrome.sidebar_hidden) return 0;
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
    state: *const TuiAppState,
    is_wide: bool,
) !void {
    if (hdr_win.height == 0 or hdr_win.width < 8) return;
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });

    const w: usize = hdr_win.width;
    const show_sidebar_hint = is_wide and state.chrome.sidebar_hidden;
    const right_key: []const u8 = if (show_sidebar_hint) "[Ctrl+B]" else "";
    const right_lbl: []const u8 = if (show_sidebar_hint)
        " sidebar"
    else if (state.row_cache.total_turns > 0)
        try fa.print("Turn #{d}", .{if (state.row_cache.last_turn_id > 0) state.row_cache.last_turn_id else state.row_cache.total_turns})
    else
        "";

    const right_w: usize = utf8DisplayWidth(right_key) + utf8DisplayWidth(right_lbl);
    const show_right = right_w > 0 and w >= right_w + 18;
    const right_reserve: usize = if (show_right) right_w + 2 else 1;

    const diamond_fg = if (state.is_running and state.shimmer_enabled and tokens.mode != .no_color)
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
    const ws = state.workspaceName();
    if (col + 4 < left_limit and ws.len > 0) {
        _ = hdr_win.printSegment(.{
            .text = "  ",
            .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
        }, .{ .row_offset = 0, .col_offset = col });
        col +|= 2;
        const max_ws: usize = @min(left_limit - col, 32);
        const ws_shown = try truncateUtf8ToWidth(fa, ws, max_ws);
        _ = hdr_win.printSegment(.{
            .text = ws_shown,
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface },
        }, .{ .row_offset = 0, .col_offset = col });
    }

    if (show_right) {
        var rcol: u16 = @intCast(w -| (right_w + 1));
        if (right_key.len > 0) {
            const kst: vaxis.Style = if (tokens.mode == .no_color)
                .{ .bold = true }
            else
                .{ .fg = tokens.fg_primary, .bg = tokens.bg_card_header, .bold = true };
            _ = hdr_win.printSegment(.{ .text = right_key, .style = kst }, .{ .row_offset = 0, .col_offset = rcol });
            rcol +|= @intCast(utf8DisplayWidth(right_key));
        }
        if (right_lbl.len > 0) {
            const lst: vaxis.Style = if (show_sidebar_hint)
                .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface }
            else
                .{ .fg = tokens.accent, .bg = tokens.bg_surface, .bold = true };
            _ = hdr_win.printSegment(.{ .text = right_lbl, .style = lst }, .{ .row_offset = 0, .col_offset = rcol });
        }
    }
}

/// Renders the wide-screen collapsible right sidebar into `side_win` (already sliced to 30 or 34 cols).
/// `side_win` is borrowed for the frame; all temporary slices live in `fa`.
pub fn renderSidebar(
    fa: std.mem.Allocator,
    side_win: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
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
    if (row < content_limit and (state.providers.items.len > 1 or !std.mem.eql(u8, state.activeProvider(), "default"))) {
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
            try fa.print("{d} tok/s", .{state.tok_per_sec})
        else
            "— tok/s";
        _ = side_win.printSegment(.{
            .text = "KV Cache",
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
        drawGraphicalBar(side_win, row, x0, bar_cols, eff_kv_pct, tokens.accent, tokens.border, tokens.bg_surface, kv_glint_fg, bar_glint);
        const kv_lbl = try fa.print("{d}%", .{eff_kv_pct});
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
        // Leave room for FILES CHANGED + optional QUEUE & JOBS below
        const reserve_below: u16 = 4 + @as(u16, if (state.queue.items.items.len > 0 or state.jobs.items.len > 0) 3 else 0);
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
        const reserve_q: u16 = if (state.queue.items.items.len > 0 or state.jobs.items.len > 0) 3 else 0;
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

    // Section 4: QUEUE & JOBS (shown when queued > 0 or jobs > 0)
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
