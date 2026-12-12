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

const ThemeMode = theme.ThemeMode;
const ThemeTokens = theme.ThemeTokens;
const themeTokens = theme.themeTokens;
const ListViewport = theme.ListViewport;
const Layout = theme.Layout;
const Telemetry = theme.Telemetry;
const DefaultStrings = theme.DefaultStrings;
const formatCompactTokens = theme.formatCompactTokens;
const formatDurationCompact = theme.formatDurationCompact;
const formatProgressBar = theme.formatProgressBar;
const mixRgbColor = theme.mixRgbColor;
const utf8DisplayWidth = theme.utf8DisplayWidth;
const wrapTextToWidth = theme.wrapTextToWidth;
const truncateUtf8ToWidth = theme.truncateUtf8ToWidth;
const nowTuiMs = theme.nowTuiMs;
const CodeTokenKind = md_mod.CodeTokenKind;
const InlineSpan = md_mod.InlineSpan;
const InlineSpanKind = md_mod.InlineSpanKind;
const tokenizeCodeLine = md_mod.tokenizeCodeLine;
const SlashCommandSpec = comp.SlashCommandSpec;
const BUILTIN_SLASH_COMMANDS = comp.BUILTIN_SLASH_COMMANDS;
const filterSlashCommands = comp.filterSlashCommands;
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
const filterCustomCommandIndices = state_mod.filterCustomCommandIndices;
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
    const base_fg: vaxis.Color = tokens.fg_secondary;
    const mid_fg: vaxis.Color = tokens.accent;
    const peak_fg: vaxis.Color = tokens.fg_primary;

    var col: u16 = col_off;
    var idx: usize = 0;
    var i: usize = 0;
    while (i < text.len and col < win.width) : (idx += 1) {
        const slen = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const next_i = @min(text.len, i + slen);
        const ch = text[i..next_i];
        const dist = if (idx >= center) idx - center else center - idx;
        var st = base_style;
        st.fg = if (dist <= 2)
            mixRgbColor(mid_fg, peak_fg, @intCast(2 - dist), 2)
        else if (dist < 6)
            mixRgbColor(base_fg, mid_fg, @intCast(6 - dist), 4)
        else
            base_fg;
        _ = win.printSegment(.{ .text = ch, .style = st }, .{ .row_offset = row_off, .col_offset = col });
        col +|= win.gwidth(ch);
        i = next_i;
    }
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
fn paintFocusedRow(body: vaxis.Window, row: u16, card_x: u16, card_w: u16, tokens: anytype) void {
    var c: u16 = 0;
    while (c < card_w) : (c += 1) {
        const col = card_x + c;
        var cell = body.readCell(col, row) orelse continue;
        cell.style.bg = tokens.selection_bg;
        if (c == 0 and card_x == 0 and (cell.char.grapheme.len == 0 or std.mem.eql(u8, cell.char.grapheme, " "))) {
            cell.char = .{ .grapheme = "▌", .width = 1 };
            cell.style.fg = tokens.accent;
        }
        body.writeCell(col, row, cell);
    }
    if (card_x > 0) {
        body.writeCell(card_x - 1, row, .{
            .char = .{ .grapheme = "▌", .width = 1 },
            .style = .{ .fg = tokens.accent, .bg = tokens.selection_bg, .bold = true },
        });
    }
}

fn renderTimelineUserBubble(
    fa: std.mem.Allocator,
    body: vaxis.Window,
    tokens: ThemeTokens,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
    hit_opt: ?*VisibleRowHit,
) !void {
    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    _ = row_win.printSegment(.{
        .text = "┃",
        .style = .{ .fg = tokens.accent, .bg = tokens.bg_card, .bold = true },
    }, .{ .col_offset = 0 });
    _ = row_win.printSegment(.{
        .text = vr.prefix,
        .style = .{ .fg = tokens.accent, .bg = tokens.bg_card, .bold = true },
    }, .{ .col_offset = 1 });

    var text_limit: u16 = card_w;
    if (vr.fold_key != null and !vr.no_focus and vr.turn_num > 0 and card_w >= 28) {
        const shown_turn: u64 = if (vr.turn_id > 0) vr.turn_id else @as(u64, @intCast(vr.turn_num));
        const badge = try fa.print(" Turn #{d} ", .{shown_turn});
        const badge_w = row_win.gwidth(badge);
        if (card_w > badge_w + 5) {
            text_limit = card_w -| badge_w -| 1;
            const badge_st: vaxis.Style = if (tokens.mode == .no_color)
                .{ .reverse = true, .bold = true }
            else
                .{ .fg = tokens.accent, .bg = tokens.bg_card_header, .bold = true };
            _ = row_win.printSegment(.{
                .text = badge,
                .style = badge_st,
            }, .{ .col_offset = card_w -| badge_w });
        }
    }
    renderTextWithDetectedLinks(
        row_win,
        vr.text,
        vr.links,
        .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true },
        tokens.link,
        0,
        3,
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
            theme.breatheColor(tokens.accent_alt, tokens.accent, state.shimmer_phase, 10)
        else
            tokens.accent_alt)
    else if (vr.is_active and state.shimmer_enabled and tokens.mode != .no_color)
        theme.breatheColor(tokens.border_focus, tokens.accent, state.shimmer_phase, 10)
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
        renderShimmerText(band.row_win, clipped, base_st, tokens, state.shimmer_enabled, state.shimmer_phase, 0, left_pad);
    } else if (std.mem.startsWith(u8, shown_txt, "▸ ") or
        std.mem.startsWith(u8, shown_txt, "▾ ") or
        std.mem.startsWith(u8, shown_txt, "✕ "))
    {
        const clipped = try truncateUtf8ToWidth(fa, shown_txt, text_budget);
        var col: u16 = left_pad;
        const lead_fg = if (vr.level == 2) tokens.err else tokens.fg_secondary;
        const glyph_len = @min(@as(usize, 4), clipped.len); // 3-byte indicator + space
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
        renderShimmerText(body, shown_txt, base_st, tokens, state.shimmer_enabled, state.shimmer_phase, row, card_x);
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
            const raw_live = try md_mod.formatThinkingHeaderBounded(fa, live_stats, at.fold_is_folded, false, live_thought, at.hdr_budget);
            break :blk try truncateUtf8ToWidth(fa, raw_live, at.hdr_budget);
        }
        break :blk vr.text;
    } else vr.text;

    const raw_shown: []const u8 = if (vr.is_active)
        if (std.mem.indexOf(u8, base_txt, "◐")) |idx|
            try fa.print("{s}{s}{s}", .{ base_txt[0..idx], md_mod.brailleSpinner(state.shimmer_phase), base_txt[idx + 3 ..] })
        else
            base_txt
    else
        base_txt;
    const text_budget: u16 = card_w -| left_pad;
    const shown_txt = try truncateUtf8ToWidth(fa, raw_shown, text_budget);

    if (vr.is_active) {
        const base_st: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = band.bg, .italic = true };
        renderShimmerText(band.row_win, shown_txt, base_st, tokens, state.shimmer_enabled, state.shimmer_phase, 0, left_pad);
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
    if (std.mem.eql(u8, tool_name, "read") or std.mem.eql(u8, tool_name, "view") or std.mem.eql(u8, tool_name, "open") or std.mem.eql(u8, tool_name, "glob") or std.mem.eql(u8, tool_name, "ls") or std.mem.eql(u8, tool_name, "list")) return tokens.link;
    if (std.mem.eql(u8, tool_name, "edit") or std.mem.eql(u8, tool_name, "write") or std.mem.eql(u8, tool_name, "patch") or std.mem.eql(u8, tool_name, "replace")) return tokens.warn;
    if (std.mem.eql(u8, tool_name, "grep") or std.mem.eql(u8, tool_name, "search") or std.mem.eql(u8, tool_name, "find") or std.mem.eql(u8, tool_name, "web_search") or std.mem.eql(u8, tool_name, "fetch")) return tokens.accent_alt;
    return tokens.ok;
}

fn renderTimelineToolCard(
    fa: std.mem.Allocator,
    body: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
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
        theme.breatheColor(tokens.border_focus, tokens.accent, state.shimmer_phase, 10)
    else
        tokens.border_focus;

    var col: u16 = 0;
    if (vr.in_group) {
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
    const fold_txt: []const u8 = if (vr.level == 0)
        try fa.print("{s} ", .{md_mod.brailleSpinner(state.shimmer_phase)})
    else if (vr.fold_key != null)
        (if (vr.fold_is_folded) "▸ " else "▾ ")
    else
        "  ";
    _ = row_win.printSegment(.{ .text = fold_txt, .style = .{ .fg = state_fg, .bg = card_bg, .bold = true } }, .{ .col_offset = col });
    col +|= row_win.gwidth(fold_txt);

    const sem_icon = md_mod.toolSemanticIcon(meta.tool_name);
    const icon_fg = toolCategoryIconColor(meta.tool_name, vr.level, tokens);
    _ = row_win.printSegment(.{ .text = sem_icon, .style = .{ .fg = icon_fg, .bg = card_bg, .bold = true } }, .{ .col_offset = col });
    col +|= row_win.gwidth(sem_icon);
    _ = row_win.printSegment(.{ .text = " ", .style = .{ .fg = icon_fg, .bg = card_bg } }, .{ .col_offset = col });
    col +|= 1;

    if (meta.cancelled) {
        _ = row_win.printSegment(.{ .text = "⊘ ", .style = .{ .fg = tokens.warn, .bg = card_bg, .bold = true } }, .{ .col_offset = col });
        col +|= 2;
    }

    var dur_txt: []const u8 = "";
    var dur_w: u16 = 0;
    if (vr.level != 0) {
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
    const exit_pill: []const u8 = if (meta.exit_code) |ec|
        try fa.print("exit {d}", .{ec})
    else
        "";

    var pills_w: u16 = 0;
    if (add_pill.len > 0) pills_w +|= 1 + row_win.gwidth(add_pill) + 1 + row_win.gwidth(rem_pill) + 2;
    if (exit_pill.len > 0) pills_w +|= 1 + row_win.gwidth(exit_pill) + 2;

    const right_end: u16 = card_w -| dur_w;
    const left_budget: u16 = right_end -| col -| pills_w;

    const hdr_st: vaxis.Style = .{ .fg = tokens.fg_primary, .bg = card_bg, .bold = true };
    const name_shown = try truncateUtf8ToWidth(fa, meta.tool_name, @max(@as(usize, 1), left_budget));
    if (vr.level == 0) {
        const running_name = if (meta.target.len == 0) try fa.print("{s}…", .{name_shown}) else name_shown;
        renderShimmerText(row_win, running_name, hdr_st, tokens, state.shimmer_enabled, state.shimmer_phase, 0, col);
        col +|= row_win.gwidth(running_name);
    } else {
        _ = row_win.printSegment(.{ .text = name_shown, .style = hdr_st }, .{ .col_offset = col });
        col +|= row_win.gwidth(name_shown);
    }

    if (meta.target.len > 0 and col + 2 < right_end -| pills_w) {
        const t_budget: usize = (right_end -| pills_w) -| (col + 1);
        if (t_budget > 0) {
            const t_raw = if (vr.level == 0) try fa.print("{s}…", .{meta.target}) else meta.target;
            const t_shown = try truncateUtf8ToWidth(fa, t_raw, t_budget);
            _ = row_win.printSegment(.{ .text = " ", .style = .{ .fg = tokens.fg_secondary, .bg = card_bg } }, .{ .col_offset = col });
            col +|= 1;
            _ = row_win.printSegment(.{ .text = t_shown, .style = .{ .fg = tokens.fg_secondary, .bg = card_bg } }, .{ .col_offset = col });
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
            const efg = if (meta.exit_code.? == 0) tokens.ok else tokens.err;
            _ = row_win.printSegment(.{ .text = ep, .style = .{ .fg = efg, .bg = pill_bg, .bold = true } }, .{ .col_offset = col });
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
    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.border, .bg = hdr_bg } });
    if (card_w < 6) return;

    const border_st: vaxis.Style = .{ .fg = tokens.border, .bg = hdr_bg };
    row_win.writeCell(0, 0, .{ .char = .{ .grapheme = "╭", .width = 1 }, .style = border_st });
    row_win.writeCell(card_w - 1, 0, .{ .char = .{ .grapheme = "╮", .width = 1 }, .style = border_st });

    const count_str: []const u8 = if (vr.code_line_no == 0)
        ""
    else if (vr.code_line_no == 1)
        "1 line"
    else
        try fa.print("{d} lines", .{vr.code_line_no});
    const right_w: u16 = if (count_str.len > 0) row_win.gwidth(count_str) + 3 else 0;
    const lang = if (vr.text.len > 0) vr.text else "code";
    const lang_shown = try truncateUtf8ToWidth(fa, lang, @max(@as(usize, 2), card_w -| (right_w + 6)));
    const lang_w = row_win.gwidth(lang_shown);

    var col: u16 = 1;
    if (col + 2 < card_w - 1) {
        _ = row_win.printSegment(.{ .text = "─ ", .style = border_st }, .{ .row_offset = 0, .col_offset = col });
        col += 2;
        _ = row_win.printSegment(.{ .text = lang_shown, .style = .{ .fg = tokens.accent, .bg = hdr_bg, .bold = true } }, .{ .row_offset = 0, .col_offset = col });
        col +|= lang_w;
        if (col < card_w - 1) {
            row_win.writeCell(col, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = border_st });
            col += 1;
        }
    }
    const count_col: u16 = if (right_w > 0 and card_w > col + right_w + 1) card_w -| (right_w + 1) else card_w - 1;
    while (col < count_col) : (col += 1) {
        row_win.writeCell(col, 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border_st });
    }
    if (right_w > 0 and count_col + right_w <= card_w - 1) {
        const badge = try fa.print(" {s} ─", .{count_str});
        _ = row_win.printSegment(.{ .text = badge, .style = .{ .fg = tokens.fg_muted, .bg = hdr_bg } }, .{ .row_offset = 0, .col_offset = count_col });
    }
    row_win.writeCell(card_w - 1, 0, .{ .char = .{ .grapheme = "╮", .width = 1 }, .style = border_st });
}

const static_digits = [10][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" };

fn renderTimelineCodeLine(
    body: vaxis.Window,
    tokens: ThemeTokens,
    vr: VisualRow,
    row: u16,
    card_x: u16,
    card_w: u16,
) void {
    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });

    const gw: u16 = @max(@as(u16, 2), vr.code_gutter_w);
    const gutter_st: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card };
    if (vr.code_line_no > 0 and card_w > gw + 4) {
        var nd: u16 = 1;
        var v = vr.code_line_no;
        while (v >= 10) : (v /= 10) nd += 1;
        var nc: u16 = 1 + (gw -| nd);
        var div: u64 = 1;
        for (1..nd) |_| div *= 10;
        while (div > 0) : (div /= 10) {
            const dgt: usize = @intCast((vr.code_line_no / div) % 10);
            if (nc < card_w) row_win.writeCell(nc, 0, .{ .char = .{ .grapheme = static_digits[dgt], .width = 1 }, .style = gutter_st });
            nc += 1;
        }
    }
    var col: u16 = 1 + gw;
    if (col + 3 < card_w) {
        _ = row_win.printSegment(.{ .text = " │ ", .style = .{ .fg = tokens.border, .bg = tokens.bg_card } }, .{ .col_offset = col });
        col = layout.codeStartCol(@intCast(gw));
    }
    const max_code_end: u16 = @min(card_w, col +| @as(u16, @intCast(layout.codeContentWidth(card_w, @intCast(gw)))));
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
    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    if (card_w < 2) return;
    const border_st: vaxis.Style = .{ .fg = tokens.border, .bg = tokens.bg_card };
    row_win.writeCell(0, 0, .{ .char = .{ .grapheme = "╰", .width = 1 }, .style = border_st });
    var col: u16 = 1;
    while (col + 1 < card_w) : (col += 1) {
        row_win.writeCell(col, 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = border_st });
    }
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

fn createRoundedPopupWindow(
    win: vaxis.Window,
    comp_x: u16,
    comp_w: u16,
    pop_y: i17,
    pop_h: u16,
    top_hdr_rows: u16,
    title: []const u8,
    selected: usize,
    total: usize,
    tokens: ThemeTokens,
    fa: std.mem.Allocator,
) !vaxis.Window {
    const has_tonal = (tokens.mode != .no_color and !std.meta.eql(tokens.bg_card, tokens.bg_canvas));
    if (has_tonal and tokens.bg_shadow != .default and pop_y > @as(i17, @intCast(top_hdr_rows)) and comp_w > 0) {
        const sh_win = win.child(.{ .x_off = @intCast(comp_x), .y_off = pop_y - 1, .width = comp_w, .height = 1 });
        sh_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_shadow } });
    }
    const pop_win = win.child(.{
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
    const st: vaxis.Style = if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.warn, .bg = tokens.bg_card, .bold = true };
    _ = win.printSegment(.{ .text = shown, .style = st }, .{ .row_offset = 0, .col_offset = 0, .wrap = .none });
}

pub fn renderFrameWithArena(l0: std.mem.Allocator, fa: std.mem.Allocator, vx: *vaxis.Vaxis, tty_w: *std.Io.Writer, state: *TuiAppState) !void {
    const tokens = state.tokens();
    const win = vx.window();
    win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.primaryStyle() });
    state.presented_approval_id = null;
    state.modal_rect = .{};
    state.popup_rect = .{};
    state.queue_rect = .{};
    if (win.height < Layout.min_height or win.width < Layout.min_width) {
        if (state.pending_approval != null) {
            renderTinyTerminalNotice(win, tokens, "Approval pending (terminal too small)");
        } else if (state.pending_question != null) {
            renderTinyTerminalNotice(win, tokens, "Question pending (terminal too small)");
        }
        try vx.render(tty_w);
        return;
    }

    // 1. Layout geometry for wide-screen right sidebar, header, and docked composer
    const sidebar_w: u16 = sidebar.sidebarWidth(win.width, win.height, state);
    const main_w: u16 = win.width - sidebar_w;
    const sidebar_visible: bool = (sidebar_w > 0);
    const top_hdr_rows: u16 = if (!chrome.welcomeVisible(state) and win.height >= 8) 1 else 0;

    // 3. Full-width docked composer card (x=0, width=main_w, flush onto status bar) + width-controlled timeline
    const base_margin_x: u16 = if (main_w > Layout.min_margin_width) Layout.composer_margin_x else 0;
    const avail_tl_w: u16 = main_w -| (base_margin_x * 2);
    const max_tl_w: u16 = switch (state.timeline_prefs.width) {
        .focused => Layout.timeline_width_focused,
        .comfortable => Layout.timeline_width_comfortable,
        .wide => avail_tl_w,
    };
    const tl_w: u16 = @min(avail_tl_w, max_tl_w);
    const tl_margin_x: u16 = (main_w -| tl_w) / 2;
    const comp_x: u16 = 0;
    const comp_w: u16 = main_w;
    const has_bottom_panel: bool = (state.panel.open or state.pending_approval != null or state.pending_question != null or state.rewind_panel_open) and
        win.height >= Layout.panel_min_screen_height;
    const show_composer: bool = !has_bottom_panel;

    const use_comp_gaps = (win.height >= Layout.composer_gap_min_height);
    const comp_bot_gap: u16 = 0;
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
        );
        composer_chrome_from_bottom = Layout.bottom_bar_rows + comp_bot_gap + comp_total_rows + comp_top_gap;
        dynamic_chrome_rows = top_hdr_rows + composer_chrome_from_bottom;
    } else {
        win.hideCursor();
    }

    // Check optional compact strip above composer (pill row when sidebar is hidden, or focused queue strip)
    const has_strip: bool = !has_bottom_panel and
        win.height >= Layout.panel_min_screen_height and
        ((sidebar_w == 0 and chrome.hasPill(state)) or (state.queue.focused and state.queue.items.items.len > 0));
    const strip_rows: u16 = if (has_strip) 1 else 0;
    const popup_anchor_from_bottom: u16 = if (show_composer)
        (if (has_strip) composer_chrome_from_bottom + strip_rows else composer_chrome_from_bottom -| comp_top_gap)
    else
        composer_chrome_from_bottom;

    if (has_strip and win.height > dynamic_chrome_rows) {
        const strip_y: i17 = @intCast(win.height - composer_chrome_from_bottom - 1);
        const strip_win = win.child(.{ .x_off = @intCast(comp_x), .y_off = strip_y, .width = comp_w, .height = 1 });
        strip_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
        if (!state.queue.focused) {
            try chrome.renderPill(fa, strip_win, tokens, state);
        } else if (state.queue.items.items.len > 0) {
            const q_sel = state.queue.viewport.selected;
            const first_item = state.queue.items.items[@min(q_sel, state.queue.items.items.len - 1)];
            const qmsg = try fa.print(" Q[{d}] ({s}) {s}  |  Ctrl+Q focus · Tab mode · Enter edit", .{
                state.queue.items.items.len,
                first_item.mode.badge(),
                first_item.text,
            });
            _ = strip_win.printSegment(.{
                .text = qmsg,
                .style = if (state.queue.focused)
                    .{ .fg = tokens.accent, .bg = tokens.selection_bg, .bold = true }
                else
                    tokens.barStyle(),
            }, .{});
            state.queue_rect = .{
                .x0 = comp_x,
                .y0 = @intCast(strip_y),
                .x1 = comp_x +| comp_w,
                .y1 = @intCast(strip_y + 1),
                .active = true,
            };
        }
    }

    // 4. Visual-row wrapped Markdown timeline area (segmented cache + ScrollAnchor + viewport draw only)
    for (&state.visible_hits) |*vh| vh.clear();
    state.visible_hit_top_y = top_hdr_rows;
    state.visible_hit_rows = 0;
    state.visible_body_x0 = tl_margin_x;
    state.visible_body_x1 = tl_margin_x +| tl_w;

    var has_visible_shimmer = false;
    const fullscreen_approval_open: bool = win.height >= Layout.panel_min_screen_height and
        state.pending_approval != null and
        !state.pending_approval.?.deny_note_active and
        state.approval_preview.fullscreen and
        state.approval_preview.forApproval(state.pending_approval.?.approval_id) != null;
    const body_h: u16 = if (win.height > dynamic_chrome_rows + strip_rows) win.height - (dynamic_chrome_rows + strip_rows) else 0;
    if (body_h > 0 and !fullscreen_approval_open) {
        state.last_body_rows = body_h;
        state.visible_hit_rows = @min(@as(usize, body_h), state.visible_hits.len);
        const body = win.child(.{ .x_off = 0, .y_off = top_hdr_rows, .width = main_w, .height = body_h });
        const card_x: u16 = tl_margin_x;
        const card_w: u16 = tl_w;
        const body_text_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| 2);

        if (state.preserve_scroll_anchor_once) {
            state.preserve_scroll_anchor_once = false;
        } else if (state.auto_scroll) {
            state.scroll_anchor = null;
        } else if (state.row_cache.last_total_rows > 0 and
            (state.scroll_anchor == null or state.timeline_vp.scroll_offset != state.row_cache.last_scroll_offset))
        {
            layout.captureScrollAnchor(state);
        }

        const prev_misses = state.row_cache.misses;
        const prev_tail_gen = state.row_cache.tail_generation;
        const prev_tail_tenth = state.row_cache.tail_working_tenth;
        const prev_tail_valid = state.row_cache.tail_valid;
        const prev_tail_bw = state.row_cache.tail_body_w;
        const prev_tail_cw = state.row_cache.tail_card_w;

        const has_pending_thinking = state.md.in_thinking and (state.md.line_buf.items.len > 0 or state.md.active_thinking_seg != null);
        const cache_key: VisualRowCacheKey = .{
            .committed_generation = state.md.committed_generation,
            .card_w = card_w,
            .body_text_w = body_text_w,
            .view_mode = state.view_mode,
            .details_expanded = state.details_expanded,
            .global_detail_fold = state.global_detail_fold,
            .effective_turn_fold = state.effectiveTurnFold(),
            .fold_override_gen = state.fold_override_gen,
            .timeline_prefs_gen = state.timeline_prefs_gen,
            .path_generation = state.path_generation,
            .has_pending_thinking = has_pending_thinking,
            .is_running = state.is_running,
            .valid = true,
        };
        if (state.row_cache.key.matches(cache_key)) {
            state.row_cache.hits += 1;
        } else {
            try rebuildVisualRowCache(l0, state, cache_key, body_text_w, card_w);
        }
        try rebuildTailRows(l0, state, body_text_w, card_w);

        const total = layout.cacheTotalRows(&state.row_cache);
        state.timeline_vp.total_items = total;
        if (total == 0 and chrome.welcomeVisible(state)) try chrome.renderWelcome(fa, body, tokens, state, card_x, card_w, sidebar_visible);

        const cache_rebuilt = state.row_cache.misses != prev_misses;
        const tail_rebuilt = (state.row_cache.tail_generation != prev_tail_gen) or
            (state.row_cache.tail_working_tenth != prev_tail_tenth) or
            (state.row_cache.tail_valid != prev_tail_valid) or
            (state.row_cache.tail_body_w != prev_tail_bw) or
            (state.row_cache.tail_card_w != prev_tail_cw);
        if (!state.auto_scroll and (cache_rebuilt or tail_rebuilt)) {
            if (state.scroll_anchor) |anch| layout.restoreScrollAnchor(state, anch, body_h);
        }

        const probe_off: usize = if (state.auto_scroll)
            total -| body_h
        else if (total > body_h)
            @min(state.timeline_vp.scroll_offset, total - body_h)
        else
            0;

        var sticky_turn: usize = 0;
        if (body_h >= 2 and total > body_h and probe_off > 0 and probe_off < total) {
            const top_vr = layout.cacheVisualRowAt(&state.row_cache, probe_off);
            if (top_vr.turn_num > 0) {
                const tm = layout.turnMetaAt(&state.row_cache, top_vr.turn_num);
                if (tm.has_rows and tm.first_row < probe_off) {
                    sticky_turn = top_vr.turn_num;
                }
            }
        }

        const show_older_banner = (sticky_turn == 0 and body_h >= 2 and total > 0 and state.transcript_has_more_before and probe_off == 0);
        const top_banner_rows: u16 = if (sticky_turn > 0 or show_older_banner) 1 else 0;
        const vis_body_h: u16 = body_h - top_banner_rows;
        state.last_body_rows = vis_body_h;
        if (!state.auto_scroll and state.row_cache.last_vis_body_h != 0 and state.row_cache.last_vis_body_h != vis_body_h) {
            if (state.scroll_anchor) |anch| layout.restoreScrollAnchor(state, anch, vis_body_h);
        }
        const scroll_off: usize = if (state.auto_scroll)
            total -| vis_body_h
        else if (total > vis_body_h)
            @min(state.timeline_vp.scroll_offset, total - vis_body_h)
        else
            0;
        state.timeline_vp.scroll_offset = scroll_off;
        state.row_cache.last_scroll_offset = scroll_off;
        state.row_cache.last_vis_body_h = vis_body_h;
        state.row_cache.last_total_rows = total;
        if (!state.auto_scroll and state.scroll_anchor == null and total > 0) {
            layout.captureScrollAnchor(state);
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
            const hdr_meta = layout.turnMetaAt(&state.row_cache, sticky_turn);
            const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = 0, .width = card_w, .height = 1 });
            row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
            _ = row_win.printSegment(.{
                .text = "▎",
                .style = .{ .fg = tokens.accent, .bg = tokens.bg_card, .bold = true },
            }, .{ .col_offset = 0 });
            const shown_turn: u64 = if (hdr_meta.turn_id > 0) hdr_meta.turn_id else @as(u64, @intCast(sticky_turn));
            const right_tag = try fa.print("Turn #{d} ", .{shown_turn});
            const prompt_budget: usize = @as(usize, card_w) -| (right_tag.len + 6);
            const short_p = try truncateUtf8ToWidth(fa, hdr_meta.prompt_snippet, @max(@as(usize, 4), prompt_budget));
            const left_txt = try fa.print("▸ {s}", .{short_p});
            _ = row_win.printSegment(.{
                .text = left_txt,
                .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true },
            }, .{ .col_offset = 2 });
            if (card_w > right_tag.len + 4) {
                const tag_col: u16 = @intCast(card_w - right_tag.len);
                _ = row_win.printSegment(.{
                    .text = right_tag,
                    .style = .{ .fg = tokens.accent, .bg = tokens.bg_card, .bold = true },
                }, .{ .col_offset = tag_col });
            }
            row = 1;
        }

        var idx = scroll_off;
        while (row < body_h and idx < total) : ({
            row += 1;
            idx += 1;
        }) {
            var vr = layout.cacheVisualRowAt(&state.row_cache, idx);
            if (idx + 1 < total) {
                const next_vr = layout.cacheVisualRowAt(&state.row_cache, idx + 1);
                if (vr.vkind == .thinking_header and vr.fold_rail == .none and next_vr.vkind == .thinking_line) {
                    vr.fold_rail = .top;
                } else if (vr.vkind == .thinking_line and vr.fold_rail == .bottom and next_vr.vkind == .thinking_line) {
                    vr.fold_rail = .middle;
                }
                if (vr.in_group and vr.outer_rail == .bottom and next_vr.in_group) {
                    vr.outer_rail = .middle;
                }
            }
            if (vr.is_active) has_visible_shimmer = true;
            const hit_opt: ?*VisibleRowHit = if (row < state.visible_hits.len) &state.visible_hits[row] else null;
            if (hit_opt) |hp| {
                hp.fold_key = vr.fold_key;
                hp.fold_is_folded = vr.fold_is_folded;
            }
            switch (vr.vkind) {
                .blank => {},
                .folded_turn => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
                    _ = row_win.printSegment(.{
                        .text = vr.text,
                        .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface, .italic = true },
                    }, .{ .col_offset = 1 });
                },
                .user_message => try renderTimelineUserBubble(fa, body, tokens, vr, row, card_x, card_w, hit_opt),
                .activity_summary => try renderTimelineActivityBar(fa, body, tokens, state, vr, row, card_x, card_w),
                .thinking_header => try renderTimelineThinkingHeader(fa, body, tokens, state, vr, row, card_x, card_w),
                .thinking_line => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    const row_bg = if (tokens.mode != .no_color and tokens.bg_surface != .default) tokens.bg_surface else tokens.bg_canvas;
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = row_bg } });
                    const inner_rail_x: u16 = if (vr.in_group) 4 else 0;
                    const body_x: u16 = if (vr.in_group) 8 else 4;
                    if (vr.in_group) {
                        const outer_g: []const u8 = if (vr.outer_rail == .bottom) "╰" else "│";
                        _ = row_win.printSegment(.{ .text = outer_g, .style = .{ .fg = tokens.border_focus, .bg = row_bg } }, .{ .col_offset = 0 });
                    }
                    if (vr.fold_rail == .footer) {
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
                        if (card_w > inner_rail_x) {
                            _ = row_win.printSegment(.{
                                .text = rail_glyph,
                                .style = .{ .fg = tokens.accent_alt, .bg = row_bg },
                            }, .{ .row_offset = 0, .col_offset = inner_rail_x });
                        }
                        if (card_w > body_x) {
                            _ = row_win.printSegment(.{
                                .text = clipSliceToCols(row_win, vr.text, card_w -| body_x),
                                .style = .{ .fg = tokens.fg_subtle_text, .bg = row_bg, .dim = (tokens.mode == .no_color), .italic = true },
                            }, .{ .row_offset = 0, .col_offset = body_x, .wrap = .none });
                        }
                    }
                },
                .tool_header => try renderTimelineToolCard(fa, body, tokens, state, vr, row, card_x, card_w),
                .tool_output => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    const row_bg = if (tokens.mode != .no_color and tokens.bg_surface != .default) tokens.bg_surface else tokens.bg_canvas;
                    const rail_fg: vaxis.Color = if (vr.level == 2) tokens.err else tokens.border_focus;
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = row_bg } });
                    const inner_rail_x: u16 = if (vr.in_group) 4 else 0;
                    const body_x: u16 = if (vr.in_group) 8 else 4;
                    if (vr.in_group) {
                        const outer_g: []const u8 = if (vr.outer_rail == .bottom) "╰" else "│";
                        _ = row_win.printSegment(.{ .text = outer_g, .style = .{ .fg = tokens.border_focus, .bg = row_bg } }, .{ .col_offset = 0 });
                    }
                    if (vr.fold_rail == .footer) {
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
                        if (card_w > inner_rail_x) {
                            _ = row_win.printSegment(.{
                                .text = rail_glyph,
                                .style = .{ .fg = rail_fg, .bg = row_bg },
                            }, .{ .col_offset = inner_rail_x });
                        }
                        const text_st: vaxis.Style = if (std.mem.startsWith(u8, vr.text, "… "))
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
                        const rail_fg: vaxis.Color = if (vr.level == 2) tokens.err else tokens.border_focus;
                        const rail_glyph: []const u8 = if (vr.fold_rail == .bottom) "╰" else "│";
                        const inner_rail_x: u16 = if (vr.in_group) 4 else 0;
                        const body_x: u16 = if (vr.in_group) 8 else 4;
                        row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = row_bg } });
                        if (vr.in_group) {
                            const outer_g: []const u8 = if (vr.outer_rail == .bottom) "╰" else "│";
                            _ = row_win.printSegment(.{ .text = outer_g, .style = .{ .fg = tokens.border_focus, .bg = row_bg } }, .{ .col_offset = 0 });
                        }
                        if (card_w > inner_rail_x) {
                            _ = row_win.printSegment(.{
                                .text = rail_glyph,
                                .style = .{ .fg = rail_fg, .bg = row_bg },
                            }, .{ .col_offset = inner_rail_x });
                        }
                        const dw = card_w -| body_x;
                        if (dw > 0) {
                            const diff_win = body.child(.{ .x_off = @intCast(card_x + body_x), .y_off = @intCast(row), .width = dw, .height = 1 });
                            _ = diff_mod.draw(diff_win, tokens, lay.*, vr.diff_idx);
                        }
                    }
                },
                .turn_files => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    const row_bg = if (tokens.mode != .no_color and tokens.bg_surface != .default) tokens.bg_surface else tokens.bg_canvas;
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_secondary, .bg = row_bg } });
                    _ = row_win.printSegment(.{ .text = " ✎ ", .style = .{ .fg = tokens.warn, .bg = row_bg, .bold = true } }, .{ .col_offset = 0 });
                    const shown = try truncateUtf8ToWidth(fa, vr.text, card_w -| 4);
                    _ = row_win.printSegment(.{ .text = shown, .style = .{ .fg = tokens.fg_secondary, .bg = row_bg } }, .{ .col_offset = 3 });
                },
                .code_open => try renderTimelineCodeOpen(fa, body, tokens, vr, row, card_x, card_w),
                .code_close => renderTimelineCodeClose(body, tokens, row, card_x, card_w),
                .code_line => renderTimelineCodeLine(body, tokens, vr, row, card_x, card_w),
                .heading => {
                    var hcol: u16 = card_x;
                    if (vr.prefix.len > 0) {
                        _ = body.printSegment(.{
                            .text = vr.prefix,
                            .style = .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true },
                        }, .{ .row_offset = row, .col_offset = hcol });
                        hcol +|= body.gwidth(vr.prefix);
                    }
                    const hfg = switch (vr.level) {
                        1 => tokens.accent,
                        2 => tokens.fg_primary,
                        3 => tokens.accent_alt,
                        else => tokens.fg_secondary,
                    };
                    try renderWrappedSpansRow(fa, body, main_w, tokens, vr.spans, .{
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
                    const bq_w: u16 = @min(card_w, @as(u16, @intCast(layout.prose_max_cols)));
                    const bq_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = bq_w, .height = 1 });
                    bq_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
                    _ = body.printSegment(.{
                        .text = vr.prefix,
                        .style = .{ .fg = tokens.accent_alt, .bg = tokens.bg_surface, .bold = true },
                    }, .{ .row_offset = row, .col_offset = card_x });
                    try renderWrappedSpansRow(fa, body, @min(main_w, card_x + bq_w), tokens, vr.spans, .{
                        .fg = tokens.fg_secondary,
                        .bg = tokens.bg_surface,
                        .italic = true,
                    }, row, card_x + body.gwidth(vr.prefix), hit_opt);
                },
                .list_item => {
                    _ = body.printSegment(.{
                        .text = vr.prefix,
                        .style = .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true },
                    }, .{ .row_offset = row, .col_offset = card_x });
                    try renderWrappedSpansRow(fa, body, main_w, tokens, vr.spans, tokens.primaryStyle(), row, card_x + body.gwidth(vr.prefix), hit_opt);
                },
                .table_sep, .table_cells => try renderTimelineTableRow(fa, body, tokens, vr, row, card_x, card_w, hit_opt),
                .paragraph => {
                    try renderWrappedSpansRow(fa, body, main_w, tokens, vr.spans, tokens.primaryStyle(), row, card_x, hit_opt);
                },
            }
            if (state.focus_key) |fk| {
                if (vr.fold_key) |vk| if (vk == fk) paintFocusedRow(body, row, card_x, card_w, tokens);
            }
        }
    }

    // Render status bar, sidebar, and session header AFTER cache/turns update (P2-04)
    try renderStatusBar(fa, win, tokens, state, sidebar_visible);
    if (sidebar_visible) {
        const side_win = win.child(.{
            .x_off = @intCast(main_w),
            .y_off = 0,
            .width = sidebar_w,
            .height = win.height - Layout.bottom_bar_rows,
        });
        try sidebar.renderSidebar(fa, side_win, tokens, state);
    }
    if (top_hdr_rows > 0) {
        const hdr_win = win.child(.{ .x_off = 0, .y_off = 0, .width = main_w, .height = 1 });
        try sidebar.renderSessionHeader(fa, hdr_win, tokens, state, win.width >= sidebar.min_screen_width);
    }

    const need_anim = (has_visible_shimmer or state.is_running) and state.shimmer_enabled and tokens.mode != .no_color;
    const need_fast = state.pacer.hasPending() or state.paced_dirty;
    state.shimmer_active.store(need_anim, .release);
    state.ticker_fast.store(need_fast, .release);
    state.ticker_active.store(need_fast or need_anim, .release);

    // 5a. `@` reference autocomplete popup flush above composer
    if (!state.panel.open and state.pending_approval == null and state.pending_question == null and
        !state.rewind_panel_open and !state.queue.focused and !state.at_popup_dismissed and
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
                const pop_win = try createRoundedPopupWindow(win, comp_x, comp_w, pop_y, pop_h, top_hdr_rows, "References", state.at_popup_vp.selected, mcount, tokens, fa);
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
                        (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
                    else
                        .{ .fg = tokens.fg_primary, .bg = row_bg };
                    const rwin = pop_win.child(.{ .x_off = 0, .y_off = @intCast(r), .width = pop_win.width, .height = 1 });
                    rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

                    var col: u16 = 0;
                    const ptr_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
                    printSegAdv(rwin, if (is_sel) " ▸ " else "   ", ptr_st, 0, &col, inner_w);

                    const pill_txt = if (cand.kind == .skill) "[skill]" else "[file]";
                    const pill_fg = if (cand.kind == .skill) tokens.accent else tokens.fg_secondary;
                    const pill_bg = if (is_sel) row_bg else if (cand.kind == .skill) tokens.bg_accent_soft else tokens.bg_card_header;
                    const pill_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = pill_fg, .bg = pill_bg, .bold = true };
                    printSegAdv(rwin, pill_txt, pill_st, 0, &col, inner_w);
                    printSegAdv(rwin, " @", row_st, 0, &col, inner_w);

                    const match_st: vaxis.Style = if (tokens.mode == .no_color)
                        .{ .reverse = is_sel, .bold = true, .ul_style = .single }
                    else
                        .{ .fg = tokens.accent, .bg = row_bg, .bold = true };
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

    // 5b. Slash command autocomplete popup flush above composer
    if (isSlashPopupOpen(state) and win.height >= Layout.slash_popup_min_screen_height) {
        var matches: [BUILTIN_SLASH_COMMANDS.len]SlashCommandSpec = undefined;
        const bcount = filterSlashCommands(state.composer.items, &matches);
        var custom_matches: [32]usize = undefined;
        const ccount = filterCustomCommandIndices(state.custom_commands.items, state.composer.items, &custom_matches);
        const mcount = bcount + ccount;
        if (mcount > 0) {
            const slash_q = std.mem.trimStart(u8, state.composer.items, "/");
            const max_vis: usize = @min(Layout.slash_popup_max_rows, @as(usize, win.height -| (dynamic_chrome_rows + strip_rows + 2)));
            const vis_rows: usize = @min(mcount, @max(@as(usize, 1), max_vis));
            state.slash_popup_vp.total_items = mcount;
            state.slash_popup_vp.ensureVisible(vis_rows);
            const pop_h: u16 = @intCast(vis_rows + 2);
            const pop_y: i17 = @max(@as(i17, @intCast(top_hdr_rows)), @as(i17, @intCast(win.height)) - @as(i17, @intCast(popup_anchor_from_bottom)) - @as(i17, @intCast(pop_h)));
            const pop_win = try createRoundedPopupWindow(win, comp_x, comp_w, pop_y, pop_h, top_hdr_rows, "Commands", state.slash_popup_vp.selected, mcount, tokens, fa);
            state.popup_rect = .{
                .x0 = comp_x,
                .y0 = @intCast(@max(@as(i17, 0), pop_y)),
                .x1 = comp_x +| comp_w,
                .y1 = @intCast(@max(@as(i17, 0), pop_y) + @as(i17, pop_h)),
                .active = true,
            };
            const inner_w: u16 = @max(@as(u16, 4), pop_win.width);
            var r: usize = 0;
            while (r < vis_rows and state.slash_popup_vp.scroll_offset + r < mcount) : (r += 1) {
                const idx = state.slash_popup_vp.scroll_offset + r;
                const is_sel = (idx == state.slash_popup_vp.selected);
                const row_bg: vaxis.Color = if (is_sel) tokens.selection_bg else tokens.bg_card;
                const row_st: vaxis.Style = if (is_sel)
                    (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
                else
                    .{ .fg = tokens.fg_primary, .bg = row_bg };
                const rwin = pop_win.child(.{ .x_off = 0, .y_off = @intCast(r), .width = pop_win.width, .height = 1 });
                rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

                var col: u16 = 0;
                const ptr_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
                printSegAdv(rwin, if (is_sel) " ▸ /" else "   /", ptr_st, 0, &col, inner_w);

                const match_st: vaxis.Style = if (tokens.mode == .no_color)
                    .{ .reverse = is_sel, .bold = true, .ul_style = .single }
                else
                    .{ .fg = tokens.accent, .bg = row_bg, .bold = true };
                const pill_bg = if (is_sel) row_bg else tokens.bg_card_header;

                if (idx < bcount) {
                    const sp = matches[idx];
                    printMatchedText(rwin, sp.name, slash_q, row_st, match_st, 0, &col, inner_w);
                    if (sp.args_hint.len > 0) {
                        const arg_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_secondary, .bg = row_bg };
                        printSegAdv(rwin, " ", arg_st, 0, &col, inner_w);
                        printSegAdv(rwin, sp.args_hint, arg_st, 0, &col, inner_w);
                    }
                    printSegAdv(rwin, " ", row_st, 0, &col, inner_w);
                    const cmd_pill_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_secondary, .bg = pill_bg, .bold = true };
                    printSegAdv(rwin, "[cmd]", cmd_pill_st, 0, &col, inner_w);
                    if (col + 4 < inner_w) {
                        const desc_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_secondary else tokens.fg_muted, .bg = row_bg };
                        printSegAdv(rwin, " — ", desc_st, 0, &col, inner_w);
                        const summary_shown = try truncateUtf8ToWidth(fa, sp.summary, inner_w -| col);
                        printSegAdv(rwin, summary_shown, desc_st, 0, &col, inner_w);
                    }
                } else {
                    const cc = state.custom_commands.items[custom_matches[idx - bcount]];
                    printMatchedText(rwin, cc.name, slash_q, row_st, match_st, 0, &col, inner_w);
                    printSegAdv(rwin, " ", row_st, 0, &col, inner_w);
                    const cmd_pill_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_secondary, .bg = pill_bg, .bold = true };
                    printSegAdv(rwin, "[cmd]", cmd_pill_st, 0, &col, inner_w);
                    if (col + 4 < inner_w) {
                        const desc_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_secondary else tokens.fg_muted, .bg = row_bg };
                        printSegAdv(rwin, " — ", desc_st, 0, &col, inner_w);
                        const desc_txt = if (cc.description.len > 0) cc.description else "custom command";
                        const desc_shown = try truncateUtf8ToWidth(fa, desc_txt, inner_w -| col);
                        printSegAdv(rwin, desc_shown, desc_st, 0, &col, inner_w);
                    }
                }
            }
        }
    }

    // 5c. Slash argument option picker flush above composer
    if (isSlashArgPopupOpen(state) and win.height >= Layout.slash_popup_min_screen_height) {
        const arg_ctx = findActiveSlashArgContext(state.composer.items).?;
        const opts = try collectSlashArgOptions(fa, state, arg_ctx);
        if (opts.len > 0) {
            const is_theme_arg = (arg_ctx.cmd_id == .theme);
            const show_code_preview = is_theme_arg and win.height >= 16 and comp_w >= 36;
            const preview_h: usize = if (show_code_preview) 3 else 0;
            const max_rows_cap: usize = if (is_theme_arg) 7 else Layout.slash_popup_max_rows;
            const max_vis: usize = @min(max_rows_cap, @as(usize, win.height -| (dynamic_chrome_rows + strip_rows + 2 + @as(u16, @intCast(preview_h)))));
            const vis_rows: usize = @min(opts.len, @max(@as(usize, 1), max_vis));
            state.slash_arg_vp.total_items = opts.len;
            state.slash_arg_vp.ensureVisible(vis_rows);
            const pop_h: u16 = @intCast(vis_rows + preview_h + 2);
            const pop_y: i17 = @max(@as(i17, @intCast(top_hdr_rows)), @as(i17, @intCast(win.height)) - @as(i17, @intCast(popup_anchor_from_bottom)) - @as(i17, @intCast(pop_h)));
            const arg_title: []const u8 = switch (arg_ctx.cmd_id) {
                .resume_cmd => if (state.sessions_has_more) "Sessions (more ↓)" else "Sessions",
                .theme => "Themes — live preview",
                .thinking => "Thinking — live preview",
                .permissions => "Permissions — live preview",
                else => "Options",
            };
            const pop_win = try createRoundedPopupWindow(win, comp_x, comp_w, pop_y, pop_h, top_hdr_rows, arg_title, state.slash_arg_vp.selected, opts.len, tokens, fa);
            state.popup_rect = .{
                .x0 = comp_x,
                .y0 = @intCast(@max(@as(i17, 0), pop_y)),
                .x1 = comp_x +| comp_w,
                .y1 = @intCast(@max(@as(i17, 0), pop_y) + @as(i17, pop_h)),
                .active = true,
            };
            const inner_w: usize = @max(@as(usize, 8), pop_win.width);
            var r: usize = 0;
            while (r < vis_rows and state.slash_arg_vp.scroll_offset + r < opts.len) : (r += 1) {
                const idx = state.slash_arg_vp.scroll_offset + r;
                const opt = opts[idx];
                const is_sel = (idx == state.slash_arg_vp.selected);
                const row_bg: vaxis.Color = if (is_sel) tokens.selection_bg else tokens.bg_card;
                const row_st: vaxis.Style = if (is_sel)
                    (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
                else
                    .{ .fg = tokens.fg_primary, .bg = row_bg };
                const rwin = pop_win.child(.{ .x_off = 0, .y_off = @intCast(r), .width = pop_win.width, .height = 1 });
                rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

                const match_st: vaxis.Style = if (tokens.mode == .no_color)
                    .{ .reverse = is_sel, .bold = true, .ul_style = .single }
                else
                    .{ .fg = tokens.accent, .bg = row_bg, .bold = true };
                const ptr_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
                const act_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.ok, .bg = row_bg, .bold = true };

                if (opt.right_meta.len > 0) {
                    const meta_w = utf8DisplayWidth(opt.right_meta);
                    const reserve_r = meta_w + 1;
                    const left_budget: u16 = @intCast(if (inner_w > reserve_r + 2) inner_w - (reserve_r + 2) else @max(@as(usize, 4), inner_w / 2));
                    var col: u16 = 0;
                    printSegAdv(rwin, if (is_sel) " ▸" else "  ", ptr_st, 0, &col, left_budget);
                    printSegAdv(rwin, if (opt.is_active) "*" else " ", act_st, 0, &col, left_budget);
                    printSegAdv(rwin, " ", row_st, 0, &col, left_budget);
                    const lbl_shown = try truncateUtf8ToWidth(fa, opt.label, left_budget -| col);
                    printMatchedText(rwin, lbl_shown, arg_ctx.query, row_st, match_st, 0, &col, left_budget);
                    if (inner_w > reserve_r + 1) {
                        const meta_col: u16 = @intCast(inner_w - reserve_r);
                        const meta_st: vaxis.Style = if (is_sel) row_st else .{ .fg = tokens.fg_muted, .bg = row_bg };
                        _ = rwin.printSegment(.{ .text = opt.right_meta, .style = meta_st }, .{ .col_offset = meta_col });
                    }
                } else {
                    const max_col: u16 = @intCast(inner_w);
                    var col: u16 = 0;
                    printSegAdv(rwin, if (is_sel) " ▸" else "  ", ptr_st, 0, &col, max_col);
                    printSegAdv(rwin, if (opt.is_active) "*" else " ", act_st, 0, &col, max_col);
                    printSegAdv(rwin, " ", row_st, 0, &col, max_col);
                    if (is_theme_arg and tokens.mode != .no_color) {
                        if (ThemeMode.fromStr(opt.value)) |tm| {
                            const sw = if (tm == .system) state.systemPalette() else themeTokens(tm);
                            printSegAdv(rwin, "■", .{ .fg = sw.accent, .bg = row_bg }, 0, &col, max_col);
                            printSegAdv(rwin, "■", .{ .fg = sw.accent_alt, .bg = row_bg }, 0, &col, max_col);
                            printSegAdv(rwin, "■ ", .{ .fg = sw.ok, .bg = row_bg }, 0, &col, max_col);
                        }
                    }
                    const lbl_shown = try truncateUtf8ToWidth(fa, opt.label, max_col -| col);
                    printMatchedText(rwin, lbl_shown, arg_ctx.query, row_st, match_st, 0, &col, max_col);
                    if (opt.detail.len > 0 and col + 4 < max_col) {
                        const det_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_secondary else tokens.fg_muted, .bg = row_bg };
                        printSegAdv(rwin, " — ", det_st, 0, &col, max_col);
                        const det_shown = try truncateUtf8ToWidth(fa, opt.detail, max_col -| col);
                        printSegAdv(rwin, det_shown, det_st, 0, &col, max_col);
                    }
                }
            }
            if (show_code_preview) {
                try renderThemeCodePreviewBlock(fa, pop_win, tokens, @intCast(vis_rows), pop_win.width);
            }
        } else if (arg_ctx.cmd_id == .resume_cmd) {
            const pop_h: u16 = 3;
            const pop_y: i17 = @max(@as(i17, @intCast(top_hdr_rows)), @as(i17, @intCast(win.height)) - @as(i17, @intCast(popup_anchor_from_bottom)) - @as(i17, @intCast(pop_h)));
            const pop_win = try createRoundedPopupWindow(win, comp_x, comp_w, pop_y, pop_h, top_hdr_rows, "Sessions", 0, 0, tokens, fa);
            state.popup_rect = .{
                .x0 = comp_x,
                .y0 = @intCast(@max(@as(i17, 0), pop_y)),
                .x1 = comp_x +| comp_w,
                .y1 = @intCast(@max(@as(i17, 0), pop_y) + @as(i17, pop_h)),
                .active = true,
            };
            _ = pop_win.printSegment(.{
                .text = "  No saved workspace sessions yet",
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
            }, .{ .row_offset = 0 });
        }
    }

    // 6. Soft-rounded Command Data Panel overlay (if open; composer hidden below for zero duplication)
    if (state.panel.open and win.height >= Layout.panel_min_screen_height) {
        const ph: u16 = @min(state.panel.fixed_height, win.height -| (top_hdr_rows + composer_chrome_from_bottom));
        const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);
        if (tokens.mode != .no_color and tokens.bg_shadow != .default and !std.meta.eql(tokens.bg_card, tokens.bg_canvas) and py > @as(i17, @intCast(top_hdr_rows)) and comp_w > 0) {
            const sh_win = win.child(.{ .x_off = @intCast(comp_x), .y_off = py - 1, .width = comp_w, .height = 1 });
            sh_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_shadow } });
        }
        const panel_win = win.child(.{
            .x_off = @intCast(comp_x),
            .y_off = py,
            .width = comp_w,
            .height = ph,
            .border = .{ .where = .all, .style = .{ .fg = tokens.border, .bg = tokens.bg_card }, .glyphs = .single_rounded },
        });
        state.modal_rect = .{
            .x0 = comp_x,
            .y0 = @intCast(@max(@as(i17, 0), py)),
            .x1 = comp_x +| comp_w,
            .y1 = @intCast(@max(@as(i17, 0), py) + @as(i17, ph)),
            .active = true,
        };
        panel_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });

        // Fixed left-to-right Tab Strip on bg_card_header at row 0 (active tab = monochrome high-contrast pill)
        {
            const hdr_bg = if (tokens.mode == .no_color or tokens.bg_card_header == .default) tokens.bg_card else tokens.bg_card_header;
            const tab_bar = panel_win.child(.{ .x_off = 0, .y_off = 0, .width = panel_win.width, .height = 1 });
            tab_bar.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_secondary, .bg = hdr_bg } });
            const tab_specs = [_]struct { tab: DataPanelTab, label: []const u8 }{
                .{ .tab = .config, .label = " 1 config " },
                .{ .tab = .context, .label = " 2 context " },
                .{ .tab = .jobs, .label = " 3 jobs " },
                .{ .tab = .status, .label = " 4 status " },
                .{ .tab = .help, .label = " 5 help " },
                .{ .tab = .timeline, .label = " 6 timeline " },
            };
            var full_tabs_w: usize = 1;
            for (tab_specs) |ts| full_tabs_w += utf8DisplayWidth(ts.label) + 1;
            const compact_tabs = full_tabs_w > panel_win.width;
            var tcol: u16 = 1;
            for (tab_specs) |ts_full| {
                if (tcol >= panel_win.width) break;
                const is_cur = (state.panel.tab == ts_full.tab);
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
                    tokens.activeTabStyle()
                else
                    .{ .fg = tokens.fg_secondary, .bg = hdr_bg };
                _ = tab_bar.printSegment(.{ .text = ts.label, .style = tstyle }, .{ .row_offset = 0, .col_offset = tcol });
                tcol +|= tab_bar.gwidth(ts.label) + 1;
            }
        }

        const body_top: u16 = 1;
        const rows: usize = @max(@as(usize, 1), panel_win.height -| 2);
        const pw: usize = @max(@as(usize, 8), @as(usize, panel_win.width));

        switch (state.panel.tab) {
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
        const slot_msg_w: usize = @min(utf8DisplayWidth(state.panel.statusSlot()), 14);
        const nav_variants = [_][]const u8{ "Tab/1-6 switch · Esc close", "Tab · Esc close", "Esc close", "Esc" };
        var fixed_nav_hint: []const u8 = nav_variants[nav_variants.len - 1];
        for (nav_variants) |nv| {
            if (pw >= utf8DisplayWidth(nv) + slot_msg_w + 4) {
                fixed_nav_hint = nv;
                break;
            }
        }
        const nav_w: usize = utf8DisplayWidth(fixed_nav_hint);
        const nav_col: u16 = if (pw > nav_w + 2) @intCast(pw -| 1 -| nav_w) else 1;
        if (nav_col > 3) {
            const left_budget: usize = nav_col - 3;
            const slot_txt = try truncateUtf8ToWidth(fa, state.panel.statusSlot(), left_budget);
            _ = slot_win.printSegment(.{
                .text = slot_txt,
                .style = .{ .fg = tokens.fg_secondary, .bg = slot_bg },
            }, .{ .row_offset = 0, .col_offset = 1 });
        }
        if (pw > nav_w + 1) {
            renderKeycapHintLine(slot_win, 0, nav_col, @intCast(pw), fixed_nav_hint, tokens, slot_bg);
        }
    }

    // 7. Bottom-docked interactive panels (Question, Approval/Escalation, Rewind — covering composer cleanly like Ctrl+P)
    var rendered_approval_id: ?u64 = null;
    if (win.height >= Layout.panel_min_screen_height) {
        if (state.pending_question) |*pq| {
            try renderQuestionPanel(fa, win, tokens, pq, comp_x, comp_w, top_hdr_rows, composer_chrome_from_bottom);
            state.modal_rect = .{ .x0 = comp_x, .y0 = top_hdr_rows, .x1 = comp_x +| comp_w, .y1 = win.height -| composer_chrome_from_bottom, .active = true };
        } else if (state.pending_approval) |*ap| {
            const avail_h: u16 = win.height -| (top_hdr_rows + composer_chrome_from_bottom);
            const is_full = state.approval_preview.forApproval(ap.approval_id) != null and state.approval_preview.fullscreen and !ap.deny_note_active;
            const full_h: u16 = win.height -| (top_hdr_rows + 1);
            try renderApprovalPanel(fa, win, tokens, ap, &state.approval_preview, comp_x, comp_w, top_hdr_rows, composer_chrome_from_bottom);
            if (comp_w >= 20 and avail_h >= 7 and (!is_full or full_h >= 6)) {
                rendered_approval_id = ap.approval_id;
                state.modal_rect = if (is_full)
                    .{ .x0 = 0, .y0 = top_hdr_rows, .x1 = win.width, .y1 = win.height -| 1, .active = true }
                else
                    .{ .x0 = comp_x, .y0 = top_hdr_rows, .x1 = comp_x +| comp_w, .y1 = win.height -| composer_chrome_from_bottom, .active = true };
            }
        } else if (state.rewind_panel_open) {
            try renderRewindPanel(fa, win, tokens, state, comp_x, comp_w, top_hdr_rows, composer_chrome_from_bottom);
            state.modal_rect = .{ .x0 = comp_x, .y0 = top_hdr_rows, .x1 = comp_x +| comp_w, .y1 = win.height -| composer_chrome_from_bottom, .active = true };
        }
    } else if (state.pending_approval != null) {
        renderTinyTerminalNotice(win, tokens, "Approval pending (resize terminal >= 12 rows)");
    } else if (state.pending_question != null) {
        renderTinyTerminalNotice(win, tokens, "Question pending (resize terminal >= 12 rows)");
    }
    state.presented_approval_id = rendered_approval_id;

    state_mod.recomputeHoverAtLastMousePos(vx, state);
    try vx.render(tty_w);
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

pub const BRAILLE_SPINNER_FRAMES = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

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
                var end = i + 1;
                while (end < line.len and !theme.isWhitespace(line[end])) : (end += 1) {}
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

/// Renders the elevated state-aware composer card and returns its total height in rows.
pub fn renderComposerCard(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
    margin_x: u16,
    comp_w: u16,
    top_hdr_rows: u16,
    comp_bot_gap: u16,
    comp_top_gap: u16,
    comp_pad_y: u16,
) !u16 {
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
    const inner_top: u16 = border_y + comp_pad_y;

    const fixed_chrome_rows: u16 = top_hdr_rows + Layout.bottom_bar_rows + comp_bot_gap + comp_top_gap + (inner_top * 2);
    const max_avail_comp_h: u16 = @max(@as(u16, 1), win.height -| (fixed_chrome_rows + 1));
    const desired_comp_rows: u16 = @intCast(@min(@as(usize, Layout.composer_max_rows), comp_lines.items.len));
    const comp_text_rows: u16 = @min(desired_comp_rows, max_avail_comp_h);
    const comp_total_rows: u16 = comp_text_rows + (inner_top * 2);

    const comp_y: i17 = @intCast(win.height - (Layout.bottom_bar_rows + comp_bot_gap + comp_total_rows));
    const comp_win = win.child(.{ .x_off = @intCast(margin_x), .y_off = comp_y, .width = comp_w, .height = comp_total_rows });
    comp_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.primaryStyle() });

    if (border_y > 0 and comp_total_rows >= 2) {
        // Keep full-width rules static; running breathing accent stays scoped to the prompt glyph (P2-12)
        const rule_style: vaxis.Style = .{ .fg = tokens.border, .bg = tokens.bg_canvas };
        var rx: u16 = 0;
        while (rx < comp_w) : (rx += 1) {
            comp_win.writeCell(rx, 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = rule_style });
            comp_win.writeCell(rx, comp_total_rows - 1, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = rule_style });
        }
    }

    const prompt_fg: vaxis.Color = if (state.is_running) blk: {
        if (state.shimmer_enabled and tokens.mode != .no_color) {
            break :blk theme.breatheColor(tokens.accent_alt, tokens.accent, state.shimmer_phase, 8);
        }
        break :blk tokens.accent;
    } else if (tokens.mode == .no_color)
        tokens.fg_primary
    else
        tokens.accent;

    var comp_scroll: usize = 0;
    if (cur_line_idx >= comp_text_rows) {
        comp_scroll = cur_line_idx - comp_text_rows + 1;
    }

    const prompt_cols: usize = Layout.composer_prompt_cols;
    const text_avail_cols: usize = @max(@as(usize, 4), @as(usize, comp_w) -| (prompt_cols + 2));
    var comp_r: u16 = 0;
    var cursor_vis_row: u16 = 0;
    var cursor_vis_col: u16 = @intCast(@min(@as(usize, comp_w -| 1), prompt_cols));

    while (comp_r < comp_text_rows and comp_scroll + comp_r < comp_lines.items.len) : (comp_r += 1) {
        const lidx = comp_scroll + comp_r;
        const draw_row: u16 = inner_top + comp_r;
        if (lidx == 0) {
            if (comp_w >= prompt_cols) {
                const glyph: []const u8 = if (state.is_running) md_mod.brailleSpinner(state.shimmer_phase) else ">";
                const lead_txt = try fa.print(" {s} ", .{glyph});
                _ = comp_win.printSegment(.{
                    .text = lead_txt,
                    .style = .{ .fg = prompt_fg, .bg = tokens.bg_canvas, .bold = true },
                }, .{ .row_offset = draw_row, .col_offset = 0 });
            }
        } else if (comp_w >= prompt_cols) {
            _ = comp_win.printSegment(.{
                .text = Layout.composer_cont_prompt,
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_canvas, .bold = true },
            }, .{ .row_offset = draw_row, .col_offset = 0 });
        }

        if (state.composer.items.len == 0 and lidx == 0) {
            const raw_placeholder = chrome.composerPlaceholder(text_avail_cols);
            if (comp_w > prompt_cols) {
                const ph_win = comp_win.child(.{ .x_off = @intCast(prompt_cols), .y_off = @intCast(draw_row), .width = comp_w -| @as(u16, @intCast(prompt_cols)), .height = 1 });
                const shown_ph = clipSliceToCols(ph_win, raw_placeholder, @intCast(@min(text_avail_cols, @as(usize, ph_win.width))));
                const ph_muted: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_canvas };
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
            const raw_line = comp_lines.items[lidx];
            var drop: usize = 0;
            var shown_prefix_w: usize = 0;
            if (lidx == cur_line_idx) {
                const total_prefix_w: usize = comp_win.gwidth(cur_prefix_slice);
                if (total_prefix_w >= text_avail_cols) {
                    var rem_w = total_prefix_w;
                    var giter = vaxis.unicode.graphemeIterator(cur_prefix_slice);
                    while (giter.next()) |g| {
                        const gw = comp_win.gwidth(g.bytes(cur_prefix_slice));
                        rem_w -|= gw;
                        drop = g.start + g.len;
                        if (rem_w < text_avail_cols) break;
                    }
                    if (drop > raw_line.len) {
                        drop = 0;
                        shown_prefix_w = @min(total_prefix_w, text_avail_cols);
                    } else {
                        shown_prefix_w = rem_w;
                    }
                } else {
                    shown_prefix_w = total_prefix_w;
                }
            }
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

    // Hardware blinking block cursor (DECSCUSR 1) positioned by display width inside transparent ruled composer
    if (!state.queue.focused and state.pending_approval == null and state.pending_question == null and !state.rewind_panel_open) {
        comp_win.showCursor(cursor_vis_col, inner_top + cursor_vis_row);
        comp_win.setCursorShape(.block_blink);
    } else {
        win.hideCursor();
    }

    return comp_total_rows;
}

/// Renders the unified bottom status bar cleanly without duplicating sidebar telemetry.
pub fn renderStatusBar(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    state: *const TuiAppState,
    sidebar_visible: bool,
) !void {
    const bot_y: i17 = @intCast(win.height - Layout.bottom_bar_rows);
    const bot_bar = win.child(.{ .x_off = 0, .y_off = bot_y, .width = win.width, .height = Layout.bottom_bar_rows });
    bot_bar.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });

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
        BRAILLE_SPINNER_FRAMES[state.shimmer_phase % BRAILLE_SPINNER_FRAMES.len]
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
    const mid_variants: []const StatusMidVariant = if (is_scrolled)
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
                } else if (std.mem.eql(u8, seg, effort_str)) {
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
        const mid_fg = if (is_scrolled) tokens.warn else tokens.accent;
        _ = bot_bar.printSegment(.{
            .text = plan.mid,
            .style = .{ .fg = mid_fg, .bg = tokens.bg_surface, .bold = true },
        }, .{ .col_offset = plan.mid_col });
    }
}

pub fn renderApprovalPanel(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    ap: *const PendingApproval,
    pv_state: *state_mod.ApprovalPreview,
    margin_x: u16,
    comp_w: u16,
    top_hdr_rows: u16,
    composer_chrome_from_bottom: u16,
) !void {
    const avail_h: u16 = win.height -| (top_hdr_rows + composer_chrome_from_bottom);
    if (comp_w < 20 or avail_h < 7) {
        if (avail_h > 0 and comp_w > 0) {
            const tiny_w = win.child(.{ .x_off = @intCast(margin_x), .y_off = @intCast(top_hdr_rows), .width = comp_w, .height = 1 });
            renderTinyTerminalNotice(tiny_w, tokens, "Approval pending (resize terminal >= 20x12)");
        }
        return;
    }
    const preview = pv_state.forApproval(ap.approval_id);
    if (preview != null and pv_state.fullscreen and !ap.deny_note_active) {
        return renderApprovalFullscreen(fa, win, tokens, ap, pv_state, preview.?, margin_x, comp_w, top_hdr_rows);
    }
    const act_count: usize = if (ap.is_escalation) 3 else 4;
    const has_args: usize = @intFromBool(ap.argsSummary().len > 0);
    const has_reason: usize = @intFromBool(ap.reasonSlice().len > 0);
    const has_deny_note: usize = @intFromBool(ap.deny_note_active);
    const base_h: usize = 8 + has_args + has_reason + act_count + has_deny_note;
    // Inline preview: header + body rows that still fit above the actions (at most 16 rows incl. header).
    var block: ?ApprovalPreviewBlock = null;
    if (preview) |pvw| {
        const room: usize = @min(@as(usize, avail_h) -| base_h, 16);
        if (room >= 4) {
            block = try getOrBuildApprovalPreviewBlock(fa, pv_state, pvw, @as(usize, comp_w) -| 4, room - 1);
        }
    }
    const preview_h: usize = if (block) |b| 1 + b.rows + 1 else 0;
    const desired_h: usize = base_h + preview_h;
    const ph: u16 = @intCast(@min(desired_h, avail_h));
    const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);
    const border_fg = if (ap.is_escalation) tokens.err else tokens.warn;
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const mwin = win.child(.{
        .x_off = @intCast(margin_x),
        .y_off = py,
        .width = comp_w,
        .height = ph,
        .border = .{ .where = .all, .style = .{ .fg = border_fg, .bg = tokens.bg_card }, .glyphs = .single_rounded },
    });
    mwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    const inner_w: usize = @max(@as(usize, 12), @as(usize, mwin.width));
    const body_limit: u16 = mwin.height -| 2;

    const is_guardrail = std.mem.eql(u8, ap.toolName(), "doom_loop") or
        std.mem.eql(u8, ap.toolName(), "step_checkpoint") or
        std.mem.eql(u8, ap.toolName(), "budget_limit");
    const title = if (is_guardrail)
        " ⚠ Loop / Limit Guardrail"
    else if (ap.is_escalation)
        " ⚠ Escalation Required"
    else
        " ? Approval Required";
    const hdr_win = mwin.child(.{ .x_off = 0, .y_off = 0, .width = mwin.width, .height = 1 });
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = border_fg, .bg = hdr_bg } });
    _ = hdr_win.printSegment(.{
        .text = try truncateUtf8ToWidth(fa, title, inner_w),
        .style = .{ .fg = border_fg, .bg = hdr_bg, .bold = true },
    }, .{ .row_offset = 0 });

    if (mwin.height >= 4) {
        try renderHairlineDivider(fa, mwin, 1, tokens.border, tokens.bg_card);
        try renderHairlineDivider(fa, mwin, @intCast(mwin.height - 2), tokens.border, tokens.bg_card);
    }

    var cur_row: u16 = 2;
    if (cur_row < body_limit) {
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_muted, .bg = tokens.bg_card };
        const val_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
        var col: u16 = 0;
        printSegAdv(mwin, "  Tool:   ", lbl_st, cur_row, &col, @intCast(inner_w));
        printSegAdv(mwin, try truncateUtf8ToWidth(fa, ap.toolName(), inner_w -| col), val_st, cur_row, &col, @intCast(inner_w));
        cur_row += 1;
    }
    if (ap.argsSummary().len > 0 and cur_row < body_limit) {
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_muted, .bg = tokens.bg_card };
        var col: u16 = 0;
        printSegAdv(mwin, "  Target: ", lbl_st, cur_row, &col, @intCast(inner_w));
        printSegAdv(mwin, try truncateUtf8ToWidth(fa, ap.argsSummary(), inner_w -| col), tokens.cardStyle(), cur_row, &col, @intCast(inner_w));
        cur_row += 1;
    }
    if (ap.reasonSlice().len > 0 and cur_row < body_limit) {
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_muted, .bg = tokens.bg_card };
        const reason_st: vaxis.Style = .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card, .italic = true };
        var col: u16 = 0;
        printSegAdv(mwin, "  Reason: ", lbl_st, cur_row, &col, @intCast(inner_w));
        printSegAdv(mwin, try truncateUtf8ToWidth(fa, ap.reasonSlice(), inner_w -| col), reason_st, cur_row, &col, @intCast(inner_w));
        cur_row += 1;
    }

    if (block) |b| {
        if (cur_row + 1 < body_limit) cur_row += 1;
        const pw = mwin.child(.{ .x_off = 1, .y_off = @intCast(cur_row), .width = mwin.width -| 2, .height = @intCast(1 + b.rows) });
        const pvw_hdr = pw.child(.{ .x_off = 0, .y_off = 0, .width = pw.width, .height = 1 });
        pvw_hdr.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg } });
        try renderApprovalPreviewHeader(fa, pvw_hdr, tokens, b, hdr_bg);
        drawApprovalPreviewBody(pw.child(.{ .y_off = 1 }), tokens, b, 0, 0);
        cur_row += @intCast(1 + b.rows);
    }

    const guard_actions = [3][]const u8{
        "[y] Continue anyway",
        "[n] Stop turn",
        "[d] Steer with instruction...",
    };
    const esc_actions = [3][]const u8{
        "[y] Allow once",
        "[n] Deny",
        "[d] Deny with note...",
    };
    const std_actions = [4][]const u8{
        "[y] Allow once",
        "[a] Allow for session",
        "[n] Deny",
        "[d] Deny with note...",
    };
    const actions: []const []const u8 = if (is_guardrail)
        &guard_actions
    else if (ap.is_escalation)
        &esc_actions
    else
        &std_actions;
    if (cur_row + 1 < body_limit) cur_row += 1;
    for (actions, 0..) |act_lbl, idx| {
        if (cur_row >= body_limit) break;
        const is_sel = (idx == ap.selected_opt);
        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const st: vaxis.Style = if (is_sel)
            (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
        else
            tokens.cardStyle();
        const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
        rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = st });
        var col: u16 = 0;
        const max_c: u16 = @intCast(inner_w);
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        printSegAdv(rwin, if (is_sel) " ▸ " else "   ", ptr_st, 0, &col, max_c);
        if (act_lbl.len >= 3 and act_lbl[0] == '[' and act_lbl[2] == ']') {
            const key_fg: vaxis.Color = switch (act_lbl[1]) {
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
        const nline = try fa.print("  Note: [{s}|]", .{ap.denyNote()});
        _ = mwin.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, nline, inner_w),
            .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true },
        }, .{ .row_offset = cur_row });
    }

    const hint_base = if (ap.submit_state == .submitting)
        "Submitting decision… · please wait"
    else if (ap.submit_state == .failed)
        "Submit failed · Retry (y/n/Enter) or Esc"
    else if (mwin.height >= 4) blk: {
        const hint = if (ap.deny_note_active)
            (if (is_guardrail) "Type steering instruction · Enter send · Esc back" else "Type denial reason · Enter deny · Esc back")
        else if (is_guardrail)
            "↑/↓ select · y continue · n/Esc stop · d steer · Enter"
        else if (ap.is_escalation)
            "↑/↓ select · y allow · n/Esc deny · d note · Enter"
        else
            "↑/↓ select · y allow · a session · n/Esc deny · d note · Enter";
        break :blk if (preview != null and !ap.deny_note_active)
            try fa.print("t split · f full · {s}", .{hint})
        else
            hint;
    } else "";

    if (mwin.height >= 4) {
        const foot_win = mwin.child(.{ .x_off = 0, .y_off = @intCast(mwin.height - 1), .width = mwin.width, .height = 1 });
        foot_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = if (ap.submit_state == .failed) tokens.err else tokens.fg_muted, .bg = hdr_bg } });
        const hint_shown = try truncateUtf8ToWidth(fa, hint_base, @max(@as(usize, 4), inner_w -| 2));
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
    body: union(enum) { diff: diff_mod.Layout, cmd: []const []const u8 },
    /// Body rows (header excluded).
    rows: usize,
};

fn renderApprovalPreviewHeader(
    fa: std.mem.Allocator,
    hdr_win: vaxis.Window,
    tokens: ThemeTokens,
    b: ApprovalPreviewBlock,
    bg: vaxis.Color,
) !void {
    const w: u16 = hdr_win.width;
    if (!b.is_diff) {
        const txt = try truncateUtf8ToWidth(fa, b.header, w);
        _ = hdr_win.printSegment(.{
            .text = txt,
            .style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = bg, .bold = true },
        }, .{});
        return;
    }
    var col: u16 = 0;
    const base_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = bg, .bold = true };
    const path_txt = try fa.print("± {s}  ", .{if (b.path.len > 0) b.path else "(file)"});
    const add_txt = try fa.print("+{d} ", .{b.added});
    const rem_txt = try fa.print("−{d}", .{b.removed});
    const mode_hint = if (b.split) "[t] split " else "[t] unified ";
    const reserve = utf8DisplayWidth(add_txt) + utf8DisplayWidth(rem_txt) + (if (b.new_file) @as(usize, 12) else 0) + 2;
    printSegAdv(hdr_win, try truncateUtf8ToWidth(fa, path_txt, w -| @as(u16, @intCast(@min(w, reserve)))), base_st, 0, &col, w);
    const ok_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.ok, .bg = bg, .bold = true };
    const err_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.err, .bg = bg, .bold = true };
    printSegAdv(hdr_win, add_txt, ok_st, 0, &col, w);
    printSegAdv(hdr_win, rem_txt, err_st, 0, &col, w);
    if (b.new_file) {
        const nf_st: vaxis.Style = if (tokens.mode == .no_color) .{} else .{ .fg = tokens.fg_secondary, .bg = bg };
        printSegAdv(hdr_win, "  (new file)", nf_st, 0, &col, w);
    }
    const hint_w = utf8DisplayWidth(mode_hint);
    if (w > col + hint_w + 2) {
        const hcol: u16 = @intCast(w - hint_w);
        _ = hdr_win.printSegment(.{
            .text = mode_hint,
            .style = if (tokens.mode == .no_color) .{ .dim = true } else .{ .fg = tokens.fg_muted, .bg = bg },
        }, .{ .col_offset = hcol });
    }
}

/// `max_rows` caps body rows (0 = unlimited); capped bodies end with `… N more lines`.
fn buildApprovalPreviewBlock(
    fa: std.mem.Allocator,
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
            const header = try fa.print("± {s}  +{d} −{d}{s}", .{
                if (d.path.len > 0) d.path else "(file)",
                d.added,
                d.removed,
                if (d.new_file) "  (new file)" else "",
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
        .command => |text| {
            var lines: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |raw| {
                const ln = std.mem.trimEnd(u8, raw, "\r");
                if (ln.len == 0) {
                    try lines.append(fa, "");
                    continue;
                }
                for (try wrapTextToWidth(fa, ln, @max(@as(usize, 8), width))) |w| try lines.append(fa, w);
            }
            var rows = lines.items;
            if (max_rows > 1 and rows.len > max_rows) {
                const rest = rows.len - (max_rows - 1);
                rows = rows[0 .. max_rows - 1];
                try lines.resize(fa, max_rows - 1);
                try lines.append(fa, try fa.print("… {d} more lines", .{rest}));
                rows = lines.items;
            }
            return .{ .header = "$ command", .body = .{ .cmd = rows }, .rows = rows.len };
        },
    }
}

fn getOrBuildApprovalPreviewBlock(
    fa: std.mem.Allocator,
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

    const base_alloc = pv_state.alloc orelse return buildApprovalPreviewBlock(fa, pvw, pv_state.split_toggled, width, max_rows);
    if (pv_state.layout_arena == null) {
        pv_state.layout_arena = std.heap.ArenaAllocator.init(base_alloc);
    } else {
        _ = pv_state.layout_arena.?.reset(.{ .retain_with_limit = 512 * 1024 });
    }
    const la = pv_state.layout_arena.?.allocator();
    const blk = try buildApprovalPreviewBlock(la, pvw, pv_state.split_toggled, width, max_rows);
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

fn drawApprovalPreviewBody(pw: vaxis.Window, tokens: ThemeTokens, b: ApprovalPreviewBlock, scroll: usize, hscroll: usize) void {
    switch (b.body) {
        .diff => |lay| _ = diff_mod.drawWithOptions(pw, tokens, lay, .{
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
                _ = row.printSegment(.{ .text = lines[i], .style = st }, .{ .wrap = .none });
            }
        },
    }
}

/// Fullscreen approval preview (`f`): whole area below the top session header; scroll state is clamped here.
fn renderApprovalFullscreen(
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
    const h: u16 = win.height -| (top_hdr_rows + 1); // keep the top session header (if visible) and status bar row visible
    if (h < 6) {
        if (h > 0 and comp_w > 0) {
            const tiny_w = win.child(.{ .x_off = @intCast(margin_x), .y_off = @intCast(top_hdr_rows), .width = comp_w, .height = 1 });
            renderTinyTerminalNotice(tiny_w, tokens, "Approval preview (terminal too short)");
        }
        return;
    }
    const border_fg = if (ap.is_escalation) tokens.err else tokens.warn;
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const mwin = win.child(.{
        .x_off = @intCast(margin_x),
        .y_off = @intCast(top_hdr_rows),
        .width = comp_w,
        .height = h,
        .border = .{ .where = .all, .style = .{ .fg = border_fg, .bg = tokens.bg_card }, .glyphs = .single_rounded },
    });
    mwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    const inner_w: usize = mwin.width;
    const b = try getOrBuildApprovalPreviewBlock(fa, pv_state, pvw, inner_w -| 2, 0);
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
    const title = if (pv_state.hscroll > 0)
        try fa.print(" ? {s} · {s}  [{d}-{d}/{d} +{d}]", .{
            ap.toolName(),
            b.header,
            @min(pv_state.scroll + 1, b.rows),
            @min(pv_state.scroll + body_h, b.rows),
            b.rows,
            pv_state.hscroll,
        })
    else
        try fa.print(" ? {s} · {s}  [{d}-{d}/{d}]", .{
            ap.toolName(),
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
    drawApprovalPreviewBody(body, tokens, b, pv_state.scroll, pv_state.hscroll);
    const foot_win = mwin.child(.{ .x_off = 0, .y_off = @intCast(mwin.height - 1), .width = mwin.width, .height = 1 });
    foot_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = hdr_bg } });
    const full_hint = if (ap.submit_state == .submitting)
        "Submitting decision… · please wait"
    else if (ap.submit_state == .failed)
        "Submit failed · Retry (y/n) or Esc"
    else
        "↑/↓ scroll · ←/→ hscroll · t split · f/Esc back · y allow · n deny";
    const hint_shown = try truncateUtf8ToWidth(fa, full_hint, @max(@as(usize, 4), inner_w -| 2));
    renderKeycapHintLine(foot_win, 0, 1, @intCast(inner_w -| 1), hint_shown, tokens, hdr_bg);
}

pub fn renderQuestionPanel(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    pq: *state_mod.PendingQuestion,
    margin_x: u16,
    comp_w: u16,
    top_hdr_rows: u16,
    composer_chrome_from_bottom: u16,
) !void {
    const avail_h: u16 = win.height -| (top_hdr_rows + composer_chrome_from_bottom);
    if (comp_w < 20 or avail_h < 7) {
        if (avail_h > 0 and comp_w > 0) {
            const tiny_w = win.child(.{ .x_off = @intCast(margin_x), .y_off = @intCast(top_hdr_rows), .width = comp_w, .height = 1 });
            renderTinyTerminalNotice(tiny_w, tokens, "Question pending (resize terminal >= 20x12)");
        }
        return;
    }
    const inner_w: usize = @max(@as(usize, 12), @as(usize, comp_w) -| 4);
    const q_lines = try wrapTextToWidth(fa, pq.questionText(), inner_w);
    const desired_h: usize = 2 + 2 + q_lines.len + 1 + pq.options.items.len + 1 + 2;
    const ph: u16 = @intCast(@min(desired_h, avail_h));
    const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const mwin = win.child(.{
        .x_off = @intCast(margin_x),
        .y_off = py,
        .width = comp_w,
        .height = ph,
        .border = .{ .where = .all, .style = .{ .fg = tokens.border_focus, .bg = tokens.bg_card }, .glyphs = .single_rounded },
    });
    mwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
    const row_w: usize = @max(@as(usize, 12), @as(usize, mwin.width));
    const body_limit: u16 = mwin.height -| 2;

    if (mwin.height >= 4) {
        try renderHairlineDivider(fa, mwin, 1, tokens.border, tokens.bg_card);
        try renderHairlineDivider(fa, mwin, @intCast(mwin.height - 2), tokens.border, tokens.bg_card);
    }

    var cur_row: u16 = 2;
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
    const q_hdr_txt = if (total_opts > opt_vis_rows and opt_vis_rows > 0)
        try fa.print("{s}  [{d}-{d}/{d}]", .{
            if (pq.multi_select) " ? Question (multi-select)" else " ? Question",
            pq.vp.scroll_offset + 1,
            @min(pq.vp.scroll_offset + opt_vis_rows, total_opts),
            total_opts,
        })
    else if (pq.multi_select)
        " ? Question (multi-select)"
    else
        " ? Question";
    _ = hdr_win.printSegment(.{
        .text = try truncateUtf8ToWidth(fa, q_hdr_txt, row_w),
        .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true },
    }, .{ .row_offset = 0 });

    var drawn_opts: usize = 0;
    while (drawn_opts < opt_vis_rows and pq.vp.scroll_offset + drawn_opts < total_opts and cur_row < body_limit) : (drawn_opts += 1) {
        const idx = pq.vp.scroll_offset + drawn_opts;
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
            (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
        else
            tokens.cardStyle();
        const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
        rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = qst });
        var col: u16 = 0;
        const max_c: u16 = @intCast(row_w);
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) qst else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        const glyph_st: vaxis.Style = if (tokens.mode == .no_color) qst else .{ .fg = if (is_checked) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_checked };
        printSegAdv(rwin, if (is_sel) " ▸ " else "   ", ptr_st, 0, &col, max_c);
        printSegAdv(rwin, glyph, glyph_st, 0, &col, max_c);
        printSegAdv(rwin, " ", qst, 0, &col, max_c);
        printSegAdv(rwin, try truncateUtf8ToWidth(fa, opt, max_c -| col), qst, 0, &col, max_c);
        cur_row += 1;
    }

    if (cur_row < body_limit) {
        const is_other_sel = (pq.selected_idx >= pq.options.items.len);
        const other_s = if (pq.other_active)
            try fa.print("  ✎ Other: [{s}|]", .{pq.otherText()})
        else
            try fa.print(" {s} Other... (custom answer)", .{if (is_other_sel) "▸" else " "});
        const ost: vaxis.Style = if (pq.other_active)
            .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true }
        else if (is_other_sel)
            (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.selection_bg, .bold = true })
        else
            tokens.cardStyle();
        const owin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
        owin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = ost });
        _ = owin.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, other_s, row_w),
            .style = ost,
        }, .{});
    }

    if (mwin.height >= 4) {
        const hint = if (pq.submit_state == .submitting)
            "Submitting answer… · please wait"
        else if (pq.submit_state == .failed)
            "Submit failed · Retry (Enter) or Esc"
        else if (pq.other_active)
            "Type custom answer · Enter submit · Esc back"
        else if (pq.multi_select)
            "↑/↓ select · Space toggle · Enter submit · Esc cancel"
        else
            "↑/↓ select · Enter confirm · Esc cancel";
        const foot_win = mwin.child(.{ .x_off = 0, .y_off = @intCast(mwin.height - 1), .width = mwin.width, .height = 1 });
        foot_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = if (pq.submit_state == .failed) tokens.err else tokens.fg_muted, .bg = hdr_bg } });
        const hint_shown = try truncateUtf8ToWidth(fa, hint, @max(@as(usize, 4), row_w -| 2));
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
        .confirm_clear_all => 3,
    };
    const desired_h: usize = Layout.panel_border_rows + 4 + body_rows_desired;
    const ph: u16 = @intCast(@min(desired_h, avail_h));
    const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);

    const border_fg = if (state.rewind_step == .confirm_clear_all) tokens.warn else tokens.border_focus;
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const mwin = win.child(.{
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

    const hdr_win = mwin.child(.{ .x_off = 0, .y_off = 0, .width = mwin.width, .height = 1 });
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = border_fg, .bg = hdr_bg } });
    if (state.rewind_step == .pick_turn) {
        _ = hdr_win.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, " ↺ Rewind", inner_w),
            .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true },
        }, .{ .row_offset = 0 });
        if (state.rewind_turns.items.len > 0) {
            try renderPopupCounterBadge(fa, win, margin_x, comp_w, py, state.rewind_vp.selected, state.rewind_turns.items.len, tokens);
        }
    } else if (state.rewind_step == .confirm_clear_all) {
        _ = hdr_win.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, " ↺ Rewind · Clear all turns", inner_w),
            .style = .{ .fg = tokens.warn, .bg = hdr_bg, .bold = true },
        }, .{ .row_offset = 0 });
    } else {
        const hdr_txt: []const u8 = if (state.rewind_turns.items.len > 0) blk: {
            const sel = @min(state.rewind_vp.selected, state.rewind_turns.items.len - 1);
            break :blk try fa.print(" ↺ Rewind · Turn {d}", .{state.rewind_turns.items[sel].turn_idx});
        } else " ↺ Rewind";
        _ = hdr_win.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, hdr_txt, inner_w),
            .style = .{ .fg = tokens.fg_primary, .bg = hdr_bg, .bold = true },
        }, .{ .row_offset = 0 });
    }

    if (mwin.height >= 4) {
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
                "  Loading turn checkpoints…"
            else
                "  No turn checkpoints available";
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
                    (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
                else
                    tokens.cardStyle();
                const draw_y: u16 = body_top + @as(u16, @intCast(r));
                const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(draw_y), .width = mwin.width, .height = 1 });
                rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

                const marker = if (is_sel) "▸" else " ";
                const flat = try flattenSingleLine(fa, t.prompt);
                const left_raw: []const u8 = switch (t.kind) {
                    .restore_branch => if (flat.len > 0)
                        try fa.print(" {s} ↩ Restore gen {d} ({d} turns) · {s}", .{ marker, t.branch_generation, t.turn_count, flat })
                    else
                        try fa.print(" {s} ↩ Restore gen {d} ({d} turns)", .{ marker, t.branch_generation, t.turn_count }),
                    .turn => if (t.turn_idx == 0)
                        try fa.print(" {s} Turn 0 · Clear all turns (start)", .{marker})
                    else if (t.turn_idx == max_active_turn and max_active_turn > 0)
                        (if (flat.len > 0)
                            try fa.print(" {s} Turn {d} (current) · {s}", .{ marker, t.turn_idx, flat })
                        else
                            try fa.print(" {s} Turn {d} (current)", .{ marker, t.turn_idx }))
                    else if (flat.len > 0)
                        try fa.print(" {s} Turn {d} (keep through #{d}) · {s}", .{ marker, t.turn_idx, t.turn_idx, flat })
                    else
                        try fa.print(" {s} Turn {d} (keep through #{d})", .{ marker, t.turn_idx, t.turn_idx }),
                };

                const badge_opt: ?[]const u8 = if (t.kind == .restore_branch)
                    "restore"
                else if (t.edited_files_after > 0)
                    (if (t.edited_files_after == 1)
                        "1 file"
                    else
                        try fa.print("{d} files", .{t.edited_files_after}))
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
    } else if (state.rewind_step == .confirm_clear_all) {
        if (body_top < body_limit) {
            const msg1 = try fa.print("  Discard all {d} active turn(s) and clear the timeline?", .{active_turn_count});
            _ = mwin.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, msg1, inner_w),
                .style = .{ .fg = tokens.warn, .bg = tokens.bg_card, .bold = true },
            }, .{ .row_offset = body_top });
        }
        if (body_top + 1 < body_limit) {
            _ = mwin.printSegment(.{
                .text = try truncateUtf8ToWidth(fa, "  Previous turns stay in WAL and can be restored anytime via /rewind.", inner_w),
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
                (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
            else
                tokens.cardStyle();
            const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
            rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });
            var col: u16 = 0;
            const max_c: u16 = @intCast(inner_w);
            const ptr_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
            printSegAdv(rwin, if (is_sel) " ▸ " else "   ", ptr_st, 0, &col, max_c);
            const key_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.accent_alt, .bg = row_bg, .bold = true };
            printSegAdv(rwin, lbl[0..3], key_st, 0, &col, max_c);
            printSegAdv(rwin, try truncateUtf8ToWidth(fa, lbl[3..], max_c -| col), row_st, 0, &col, max_c);
            cur_row += 1;
        }
    }

    if (mwin.height >= 4) {
        const hint = switch (state.rewind_step) {
            .pick_turn => "↑/↓ select · Enter choose · Esc close",
            .pick_mode => "↑/↓ toggle · 1/2/Enter confirm · Esc back",
            .confirm_clear_all => "Enter/y confirm clear · Esc/n back",
        };
        const foot_win = mwin.child(.{ .x_off = 0, .y_off = @intCast(mwin.height - 1), .width = mwin.width, .height = 1 });
        foot_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_muted, .bg = hdr_bg } });
        const hint_shown = try truncateUtf8ToWidth(fa, hint, @max(@as(usize, 4), inner_w -| 2));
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
                const link_style: vaxis.Style = .{
                    .fg = accent_fg,
                    .bg = base_style.bg,
                    .bold = base_style.bold,
                    .ul = accent_fg,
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
            .fg = if (sp.uri.len > 0) tokens.link else tokens.accent,
            .bg = tokens.bg_accent_soft,
            .bold = is_bold,
            .italic = is_italic,
            .strikethrough = is_strike,
        } else switch (sp.kind) {
            .link_label => .{ .fg = tokens.link, .bg = base_style.bg, .bold = is_bold, .italic = is_italic, .strikethrough = is_strike, .ul = tokens.link, .ul_style = .single },
            .link_url => .{ .fg = tokens.fg_muted, .bg = base_style.bg, .bold = is_bold, .italic = is_italic, .strikethrough = is_strike },
            .strike => .{ .fg = tokens.fg_muted, .bg = base_style.bg, .bold = is_bold, .italic = is_italic, .strikethrough = true },
            else => .{ .fg = base_style.fg, .bg = base_style.bg, .bold = is_bold, .italic = is_italic, .strikethrough = is_strike },
        };
        if (sp.uri.len > 0 and is_code) {
            style.ul = tokens.link;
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

fn renderThemeCodePreviewBlock(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    row_start: u16,
    width: u16,
) !void {
    if (width < 20 or row_start + 3 > win.height) return;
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
    const total: usize = if (is_theme) tf.options.len else if (is_view) vf.options.len else if (is_model) state.models.items.len else state.providers.items.len;
    pk.vp.total_items = total;
    const preview_h: usize = if (is_theme and rows >= 12 and pw >= 36) 3 else 0;
    const list_rows = if (rows > 1 + preview_h) rows - 1 - preview_h else 1;
    pk.vp.ensureVisible(list_rows);
    const hdr_txt = if (is_theme)
        "  ▎ Select theme — live preview · Enter save · Esc revert"
    else if (is_view)
        "  ▎ Select view — live preview · Enter save · Esc revert"
    else if (is_model)
        "  ▎ Select model — Enter apply · Esc cancel"
    else
        "  ▎ Select provider — Enter apply · Esc cancel";
    _ = panel_win.printSegment(.{
        .text = try truncateUtf8ToWidth(fa, hdr_txt, pw),
        .style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true },
    }, .{ .row_offset = body_top });

    const active_orig_theme: usize = state.theme_preview_orig_opt orelse tf.selected_opt;
    const active_orig_view: usize = state.view_preview_orig_opt orelse vf.selected_opt;
    var r: usize = 0;
    while (r < list_rows and pk.vp.scroll_offset + r < total) : (r += 1) {
        const i = pk.vp.scroll_offset + r;
        const is_sel = i == pk.vp.selected;
        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const row_st: vaxis.Style = if (is_sel)
            (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
        else
            tokens.cardStyle();
        const draw_y: u16 = body_top + 1 + @as(u16, @intCast(r));
        const row_w = panel_win.child(.{ .x_off = 0, .y_off = @intCast(draw_y), .width = panel_win.width, .height = 1 });
        row_w.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

        var col: u16 = 0;
        const max_c: u16 = @intCast(pw);
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        printSegAdv(row_w, if (is_sel) " ▸ " else "   ", ptr_st, 0, &col, max_c);

        if (is_theme) {
            const name = tf.options[i];
            if (tokens.mode != .no_color) {
                if (ThemeMode.fromStr(name)) |tm| {
                    const sw = if (tm == .system) state.systemPalette() else themeTokens(tm);
                    printSegAdv(row_w, "■", .{ .fg = sw.accent, .bg = row_bg }, 0, &col, max_c);
                    printSegAdv(row_w, "■", .{ .fg = sw.accent_alt, .bg = row_bg }, 0, &col, max_c);
                    printSegAdv(row_w, "■ ", .{ .fg = sw.ok, .bg = row_bg }, 0, &col, max_c);
                }
            }
            const name_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = is_sel };
            printSegAdv(row_w, try truncateUtf8ToWidth(fa, name, max_c -| col), name_st, 0, &col, max_c);
            if (i == active_orig_theme) {
                const cur_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.ok, .bg = row_bg, .bold = true };
                printSegAdv(row_w, "  ✓ current", cur_st, 0, &col, max_c);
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
            const det_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_secondary else tokens.fg_muted, .bg = row_bg };
            printSegAdv(row_w, try truncateUtf8ToWidth(fa, desc, max_c -| col), det_st, 0, &col, max_c);
            if (i == active_orig_view) {
                const cur_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.ok, .bg = row_bg, .bold = true };
                printSegAdv(row_w, "  ✓ current", cur_st, 0, &col, max_c);
            }
        } else {
            const label: []const u8 = if (is_model) blk: {
                const m = state.models.items[i];
                break :blk if (m.provider_id.len > 0) try fa.print("{s}  ({s})", .{ m.id, m.provider_id }) else m.id;
            } else state.providers.items[i].id;
            const cur = if (is_model) i == state.selected_model_idx else i == state.selected_provider_idx;
            printSegAdv(row_w, try truncateUtf8ToWidth(fa, label, max_c -| col), row_st, 0, &col, max_c);
            if (cur) {
                const cur_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = tokens.ok, .bg = row_bg, .bold = true };
                printSegAdv(row_w, "  ✓ current", cur_st, 0, &col, max_c);
            }
        }
    }
    if (preview_h == 3) {
        const py: u16 = body_top + 1 + @as(u16, @intCast(@min(list_rows, total)));
        try renderThemeCodePreviewBlock(fa, panel_win, tokens, py, panel_win.width);
    }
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
    var cfg_rows: std.ArrayList(PanelConfigRow) = .empty;
    var prev_group: ?ConfigGroup = null;
    var sel_visual_row: usize = 0;
    for (0..state.panel.config_fields.len) |fi| {
        const fid = ConfigFieldId.fromIdx(fi).?;
        const grp = fid.group();
        if (prev_group == null or prev_group.? != grp) {
            try cfg_rows.append(fa, .{ .is_header = true, .header_label = grp.label() });
            prev_group = grp;
        }
        if (fi == state.panel.config_vp.selected) sel_visual_row = cfg_rows.items.len;
        try cfg_rows.append(fa, .{ .is_header = false, .field_idx = fi });
    }

    var vis_start: usize = 0;
    if (cfg_rows.items.len > rows) {
        if (sel_visual_row >= rows) {
            vis_start = @min(cfg_rows.items.len - rows, sel_visual_row - rows + 1);
            if (vis_start > 0 and cfg_rows.items[vis_start - 1].is_header and sel_visual_row - (vis_start - 1) < rows) {
                vis_start -= 1;
            }
        }
    }

    var r: usize = 0;
    while (r < rows and vis_start + r < cfg_rows.items.len) : (r += 1) {
        const item = cfg_rows.items[vis_start + r];
        const draw_y: u16 = body_top + @as(u16, @intCast(r));
        if (item.is_header) {
            const bar_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.border_focus, .bg = tokens.bg_card, .bold = true };
            const hdr_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
            const hdr_txt = try truncateUtf8ToWidth(fa, item.header_label, pw -| 5);
            var hcol: u16 = 0;
            printSegAdv(panel_win, "  ▎ ", bar_st, draw_y, &hcol, @intCast(pw));
            printSegAdv(panel_win, hdr_txt, hdr_st, draw_y, &hcol, @intCast(pw));
            continue;
        }

        const i = item.field_idx;
        const f = state.panel.config_fields[i];
        const fid = ConfigFieldId.fromIdx(i);
        const is_sel = (i == state.panel.config_vp.selected);
        const is_editing_row = state.inline_edit_active and state.inline_edit_field != null and state.inline_edit_field.?.idx() == i;
        const val_str: []const u8 = if (is_editing_row) blk: {
            if (f.masked) {
                const stars = try fa.alloc(u8, state.inline_edit_buf.items.len);
                @memset(stars, '*');
                break :blk try fa.print("[{s}|]", .{stars});
            }
            break :blk try fa.print("[{s}|]", .{state.inline_edit_buf.items});
        } else if (fid) |field_id| switch (field_id) {
            .provider => state.activeProvider(),
            .model => state.activeModel(),
            .effort => state.activeEffortStr(),
            .provider_base_url => state.activeBaseUrl(),
            .provider_api_key => if (state.has_api_key) DefaultStrings.redacted_key else DefaultStrings.unset_key,
            else => f.value(),
        } else f.value();
        const src_tag: []const u8 = if (fid == .effort and !state.active_supports_reasoning)
            "model-locked"
        else if (f.locked)
            "locked"
        else
            f.source;
        const lbl = if (fid) |field_id| field_id.displayLabel() else f.key;
        const show_src = pw >= 52;
        const fixed_cols: usize = 22 + (if (show_src) src_tag.len + 3 else 0);
        const val_budget: usize = @max(@as(usize, 6), pw -| fixed_cols);
        const val_shown = try truncateUtf8ToWidth(fa, val_str, val_budget);

        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const row_st: vaxis.Style = if (is_sel)
            (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
        else
            tokens.cardStyle();
        const row_w = panel_win.child(.{ .x_off = 0, .y_off = @intCast(draw_y), .width = panel_win.width, .height = 1 });
        row_w.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

        var col: u16 = 0;
        const max_c: u16 = @intCast(pw);
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        printSegAdv(row_w, if (is_sel) " ▸ " else "   ", ptr_st, 0, &col, max_c);
        const lbl_txt = try fa.print("{s:<17} ", .{lbl});
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_primary else tokens.fg_secondary, .bg = row_bg, .bold = is_sel };
        printSegAdv(row_w, lbl_txt, lbl_st, 0, &col, max_c);

        const val_st: vaxis.Style = if (tokens.mode == .no_color)
            row_st
        else if (is_editing_row)
            .{ .fg = tokens.accent, .bg = row_bg, .bold = true }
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
    const job_rows = if (rows > 1) rows - 1 else 1;
    state.panel.jobs_vp.ensureVisible(job_rows);
    const hdr_bg = if (tokens.mode == .no_color) tokens.bg_card else tokens.bg_card_header;
    const hdr_win = panel_win.child(.{ .x_off = 0, .y_off = body_top, .width = panel_win.width, .height = 1 });
    hdr_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .fg = tokens.fg_secondary, .bg = hdr_bg } });
    const hdr_txt = try truncateUtf8ToWidth(fa, "  ID   PGID     STATUS    ELAPSED   COMMAND", pw);
    _ = hdr_win.printSegment(.{
        .text = hdr_txt,
        .style = .{ .fg = tokens.fg_secondary, .bg = hdr_bg, .bold = true },
    }, .{});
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
        const st_s: []const u8 = if (job.running) "running" else try fa.print("exit:{d}", .{job.exit_code});
        const cmd_raw = if (job.command.len > 0) job.command else job.label;
        const cmd_budget: usize = @max(@as(usize, 8), pw -| 38);
        const cmd_short = try truncateUtf8ToWidth(fa, cmd_raw, cmd_budget);

        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const jst: vaxis.Style = if (is_sel)
            (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
        else
            tokens.cardStyle();
        const jrow_y: u16 = body_top + 1 + @as(u16, @intCast(r));
        const jwin = panel_win.child(.{ .x_off = 0, .y_off = jrow_y, .width = panel_win.width, .height = 1 });
        jwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = jst });

        var col: u16 = 0;
        const max_c: u16 = @intCast(pw);
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) jst else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        printSegAdv(jwin, if (is_sel) " ▸ " else "   ", ptr_st, 0, &col, max_c);
        printSegAdv(jwin, try fa.print("#{d:<3} {d:<7}  ", .{ job.id, job.pgid }), jst, 0, &col, max_c);

        const pill_fg: vaxis.Color = if (job.running) tokens.ok else if (job.exit_code == 0) tokens.fg_muted else tokens.err;
        const pill_bg: vaxis.Color = if (is_sel) row_bg else if (job.running) tokens.bg_ok_soft else if (job.exit_code == 0) tokens.bg_card_header else tokens.bg_err_soft;
        const pill_st: vaxis.Style = if (tokens.mode == .no_color) jst else .{ .fg = pill_fg, .bg = pill_bg, .bold = job.running or job.exit_code != 0 };
        printSegAdv(jwin, st_s, pill_st, 0, &col, max_c);
        const pad_len = 8 -| utf8DisplayWidth(st_s);
        if (pad_len > 0) {
            const spaces = try fa.alloc(u8, pad_len);
            @memset(spaces, ' ');
            printSegAdv(jwin, spaces, jst, 0, &col, max_c);
        }
        printSegAdv(jwin, try fa.print("  {s:<7}  {s}", .{ dur_s, cmd_short }), jst, 0, &col, max_c);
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
    state.panel.readonly_vp.ensureVisible(rows);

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
                printSegAdv(panel_win, try fa.print("   {s} / {s} tok", .{
                    formatCompactTokens(&ptok_b, eff_used_tok),
                    formatCompactTokens(&wtok_b, eff_win),
                }), tokens.cardStyle(), draw_y, &col, max_c);
            },
            2 => {
                printSegAdv(panel_win, "  Cache    ", lbl_st, draw_y, &col, max_c);
                renderGaugeCells(panel_win, draw_y, &col, max_c, eff_kv_pct, 16, tokens.accent, tokens, tokens.bg_card);
                const kv_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card, .bold = true };
                printSegAdv(panel_win, try fa.print(" {d:>3}%", .{eff_kv_pct}), kv_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print("   {s} cached · branch #{d}", .{
                    formatCompactTokens(&ctok_b, eff_cached_tok),
                    state.branch_generation,
                }), tokens.cardStyle(), draw_y, &col, max_c);
            },
            3 => {
                printSegAdv(panel_win, "  L0 Pfx   ", lbl_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print("A:{d}B + B:{d}B + tools:{d}B (~{d} tok) sha:{s}", .{
                    ct.l0_a_bytes,
                    ct.l0_b_bytes,
                    ct.l0_tools_json_bytes,
                    ct.l0_est_tokens,
                    sha_slice,
                }), tokens.cardStyle(), draw_y, &col, max_c);
            },
            4 => {
                printSegAdv(panel_win, "  L1 Hist  ", lbl_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print("{d} msgs · {d} segs · {d}B (~{d} tok)", .{
                    ct.l1_message_count,
                    ct.l1_segments,
                    ct.l1_bytes,
                    ct.l1_est_tokens,
                }), tokens.cardStyle(), draw_y, &col, max_c);
            },
            5 => {
                printSegAdv(panel_win, "  Output   ", lbl_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print("{d} tok · ", .{state.completion_tokens}), tokens.cardStyle(), draw_y, &col, max_c);
                const tps_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card, .bold = true };
                printSegAdv(panel_win, try fa.print("{d} tok/s", .{state.tok_per_sec}), tps_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print(" · q(steer:{d} follow:{d})", .{ ct.steer_queued, ct.follow_up_queued }), tokens.cardStyle(), draw_y, &col, max_c);
            },
            6 => {
                printSegAdv(panel_win, "  ▎ ", bar_accent_st, draw_y, &col, max_c);
                printSegAdv(panel_win, "Governance & Model", hdr_st, draw_y, &col, max_c);
            },
            7 => {
                printSegAdv(panel_win, "  Model    ", lbl_st, draw_y, &col, max_c);
                const mod_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
                printSegAdv(panel_win, state.activeModel(), mod_st, draw_y, &col, max_c);
                printSegAdv(panel_win, " · effort ", tokens.cardStyle(), draw_y, &col, max_c);
                const eff_s = state.activeEffortStr();
                const eff_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.effortColor(eff_s), .bg = tokens.bg_card, .bold = true };
                printSegAdv(panel_win, eff_s, eff_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print(" · {s}", .{state.capsSummary()}), .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            },
            8 => {
                printSegAdv(panel_win, "  Policy   ", lbl_st, draw_y, &col, max_c);
                printSegAdv(panel_win, try fa.print("prunes:{d} · compacts:{d} · ", .{ ct.prune_count, ct.compaction_count }), tokens.cardStyle(), draw_y, &col, max_c);
                const reg_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = if (ct.cache_regressions > 0) tokens.warn else tokens.fg_primary, .bg = tokens.bg_card, .bold = ct.cache_regressions > 0 };
                printSegAdv(panel_win, try fa.print("cache_reg:{d}", .{ct.cache_regressions}), reg_st, draw_y, &col, max_c);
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
    const ver = if (state.chrome.version().len > 0) state.chrome.version() else "0.3.0";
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
        try fa.print("  Exts     skills:{d} · cmds:{d} · rules:{d}", .{
            skill_cnt,
            state.custom_commands.items.len,
            state.loaded_rules.items.len,
        }),
        "  ▎ Safety & Storage",
        try fa.print("  Policy   permissions={s} · wal.fsync_mode=full_barrier", .{
            state.panel.currentPerm(),
        }),
        unknown_line,
        "  ▎ Renderer",
        try fa.print("  Cache    VisualRowCache hits={d} misses={d} last={d}B", .{
            state.row_cache.hits,
            state.row_cache.misses,
            state.row_cache.last_build_bytes,
        }),
        "  TTY      0 probes · DECSCUSR 1 block · OSC 8/22 links active",
    };
    const ro_lines = try chrome.withPlan(fa, state, &status_lines);
    state.panel.readonly_vp.total_items = ro_lines.len;
    state.panel.readonly_vp.ensureVisible(rows);

    const hdr_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
    const bar_accent_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.border_focus, .bg = tokens.bg_card, .bold = true };
    const lbl_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card, .bold = true };
    const max_c: u16 = @intCast(pw);

    var r: usize = 0;
    while (r < rows and state.panel.readonly_vp.scroll_offset + r < ro_lines.len) : (r += 1) {
        const raw_line = ro_lines[state.panel.readonly_vp.scroll_offset + r];
        const draw_y: u16 = body_top + @as(u16, @intCast(r));
        if (std.mem.startsWith(u8, raw_line, "  ▎ ")) {
            var hcol: u16 = 0;
            printSegAdv(panel_win, "  ▎ ", bar_accent_st, draw_y, &hcol, max_c);
            printSegAdv(panel_win, try truncateUtf8ToWidth(fa, raw_line[6..], pw -| 4), hdr_st, draw_y, &hcol, max_c);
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
            printSegAdv(panel_win, " · theme:", .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            printSegAdv(panel_win, @tagName(state.panel.currentTheme()), if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true }, draw_y, &col, max_c);
            printSegAdv(panel_win, " · view:", .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            printSegAdv(panel_win, @tagName(state.view_mode), if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.fg_secondary, .bg = tokens.bg_card }, draw_y, &col, max_c);
            printSegAdv(panel_win, " · perm:", .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            const pbg = if (tokens.mode == .no_color) tokens.bg_card else tokens.permSoftBg(perm);
            printSegAdv(panel_win, perm, if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.permColor(perm), .bg = pbg, .bold = true }, draw_y, &col, max_c);
        } else if (std.mem.startsWith(u8, raw_line, "  Policy   permissions=")) {
            const perm = state.panel.currentPerm();
            printSegAdv(panel_win, "  Policy   ", lbl_st, draw_y, &col, max_c);
            printSegAdv(panel_win, "permissions=", .{ .fg = tokens.fg_muted, .bg = tokens.bg_card }, draw_y, &col, max_c);
            const pbg = if (tokens.mode == .no_color) tokens.bg_card else tokens.permSoftBg(perm);
            printSegAdv(panel_win, perm, if (tokens.mode == .no_color) tokens.cardStyle() else .{ .fg = tokens.permColor(perm), .bg = pbg, .bold = true }, draw_y, &col, max_c);
            printSegAdv(panel_win, " · wal.fsync_mode=full_barrier", tokens.cardStyle(), draw_y, &col, max_c);
        } else if (std.mem.startsWith(u8, raw_line, "  Unresolved ")) {
            const ok_st: vaxis.Style = if (tokens.mode == .no_color) tokens.cardStyle() else .{
                .fg = if (state.unknown_calls.items.len > 0) tokens.warn else tokens.ok,
                .bg = tokens.bg_card,
                .bold = state.unknown_calls.items.len > 0,
            };
            printSegAdv(panel_win, try truncateUtf8ToWidth(fa, raw_line, pw), ok_st, draw_y, &col, max_c);
        } else if (std.mem.startsWith(u8, raw_line, "  ☑ ") or std.mem.startsWith(u8, raw_line, "  ▸ ") or std.mem.startsWith(u8, raw_line, "  ☐ ")) {
            const glyph_len = "  ☑ ".len;
            const mark_fg = if (std.mem.startsWith(u8, raw_line, "  ☑ "))
                tokens.ok
            else if (std.mem.startsWith(u8, raw_line, "  ▸ "))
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

fn renderCtrlPTimelineTab(
    fa: std.mem.Allocator,
    panel_win: vaxis.Window,
    state: *TuiAppState,
    tokens: ThemeTokens,
    body_top: u16,
    rows: usize,
    pw: usize,
) !void {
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

    try tl_rows.append(fa, .{ .kind = .section_hdr, .label = "Timeline detail" });
    if (state.panel.timeline_vp.selected == 0) sel_visual_row = tl_rows.items.len;
    try tl_rows.append(fa, .{ .kind = .preset_slider, .label = "Preset", .sel_idx = 0 });
    try tl_rows.append(fa, .{ .kind = .preset_desc });

    if (state.panel.timeline_vp.selected == 1) sel_visual_row = tl_rows.items.len;
    try tl_rows.append(fa, .{ .kind = .advanced_toggle, .sel_idx = 1 });

    var next_idx: usize = 2;
    if (state.panel.timeline_advanced_open) {
        const cats = [_]struct { cat: theme.TimelineCategory, lbl: []const u8 }{
            .{ .cat = .shell, .lbl = "Shell (bash/exec)" },
            .{ .cat = .edit, .lbl = "Edit (edit/write/patch)" },
            .{ .cat = .thinking, .lbl = "Thinking (reasoning)" },
            .{ .cat = .tools, .lbl = "Other tools (read/grep/…)" },
        };
        for (cats) |c| {
            if (state.panel.timeline_vp.selected == next_idx) sel_visual_row = tl_rows.items.len;
            try tl_rows.append(fa, .{ .kind = .category_row, .label = c.lbl, .cat = c.cat, .sel_idx = next_idx });
            next_idx += 1;
        }
    }

    try tl_rows.append(fa, .{ .kind = .section_hdr, .label = "Layout & Behavior" });
    const p = state.timeline_prefs;
    const layout_specs = [_]struct { kind: TlRowKind, label: []const u8, bval: bool }{
        .{ .kind = .width_row, .label = "Timeline width", .bval = false },
        .{ .kind = .bool_row, .label = "Fold long messages (>12 lines)", .bval = p.fold_long_messages },
        .{ .kind = .bool_row, .label = "Changed files per turn", .bval = p.changed_files },
        .{ .kind = .bool_row, .label = "Code block word wrap", .bval = p.wrap_code },
        .{ .kind = .bool_row, .label = "Scroll to bottom on submit", .bval = p.scroll_on_submit },
    };
    for (layout_specs) |ls| {
        if (state.panel.timeline_vp.selected == next_idx) sel_visual_row = tl_rows.items.len;
        try tl_rows.append(fa, .{ .kind = ls.kind, .label = ls.label, .bool_val = ls.bval, .sel_idx = next_idx });
        next_idx += 1;
    }

    var vis_start: usize = 0;
    if (tl_rows.items.len > rows) {
        if (sel_visual_row >= rows) {
            vis_start = @min(tl_rows.items.len - rows, sel_visual_row - rows + 1);
            if (vis_start > 0 and tl_rows.items[vis_start - 1].kind == .section_hdr and sel_visual_row - (vis_start - 1) < rows) {
                vis_start -= 1;
            }
        }
    }

    const bar_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.border_focus, .bg = tokens.bg_card, .bold = true };
    const hdr_st: vaxis.Style = if (tokens.mode == .no_color) .{ .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true };
    const max_c: u16 = @intCast(pw);
    const matched = p.detail.matchedPreset();

    var r: usize = 0;
    while (r < rows and vis_start + r < tl_rows.items.len) : (r += 1) {
        const item = tl_rows.items[vis_start + r];
        const draw_y: u16 = body_top + @as(u16, @intCast(r));
        if (item.kind == .section_hdr) {
            var hcol: u16 = 0;
            printSegAdv(panel_win, "  ▎ ", bar_st, draw_y, &hcol, max_c);
            printSegAdv(panel_win, try truncateUtf8ToWidth(fa, item.label, pw -| 4), hdr_st, draw_y, &hcol, max_c);
            continue;
        }
        if (item.kind == .preset_desc) {
            const desc_txt = if (matched) |mp| mp.summaryDesc() else "Custom visibility, grouping, and folding rules.";
            const shown = try truncateUtf8ToWidth(fa, try fa.print("     {s}", .{desc_txt}), pw);
            _ = panel_win.printSegment(.{ .text = shown, .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card, .italic = true } }, .{ .row_offset = draw_y });
            continue;
        }

        const is_sel = (item.sel_idx != null and item.sel_idx.? == state.panel.timeline_vp.selected);
        const row_bg = if (is_sel) tokens.selection_bg else tokens.bg_card;
        const row_st: vaxis.Style = if (is_sel)
            (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = row_bg, .bold = true })
        else
            tokens.cardStyle();
        const row_w = panel_win.child(.{ .x_off = 0, .y_off = @intCast(draw_y), .width = panel_win.width, .height = 1 });
        row_w.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

        var col: u16 = 0;
        const ptr_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.accent else tokens.fg_muted, .bg = row_bg, .bold = is_sel };
        printSegAdv(row_w, if (is_sel) " ▸ " else "   ", ptr_st, 0, &col, max_c);
        const lbl_st: vaxis.Style = if (tokens.mode == .no_color) row_st else .{ .fg = if (is_sel) tokens.fg_primary else tokens.fg_secondary, .bg = row_bg, .bold = is_sel };

        switch (item.kind) {
            .preset_slider => {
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
                const arrow = if (state.panel.timeline_advanced_open) "▾ Advanced" else "▸ Advanced";
                printSegAdv(row_w, arrow, hdr_st, 0, &col, max_c);
                if (state.panel.timeline_advanced_open and pw >= 54) {
                    const hdr_col: u16 = @intCast(pw -| 22);
                    if (hdr_col > col + 1) {
                        var ccol = hdr_col;
                        printSegAdv(row_w, "Show   Group   Fold", if (tokens.mode == .no_color) row_st else .{ .fg = tokens.fg_muted, .bg = row_bg }, 0, &ccol, max_c);
                    }
                } else {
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
                    const grp_txt = if (cs.placement == .hidden) " —  " else if (grp_on) "[ON]" else "[  ]";
                    const grp_fg = if (cs.placement == .hidden) tokens.fg_muted else if (grp_on) tokens.accent else tokens.fg_muted;
                    printSegAdv(row_w, grp_txt, if (tokens.mode == .no_color) row_st else .{ .fg = grp_fg, .bg = row_bg, .bold = grp_on }, 0, &ccol, max_c);
                    printSegAdv(row_w, "   ", row_st, 0, &ccol, max_c);

                    const fold_on = (cs.details == .collapsed);
                    const fold_txt = if (!theme.TimelineDetail.hasDetailsToggle(item.cat) or cs.placement == .hidden) " —  " else if (fold_on) "[ON]" else "[  ]";
                    const fold_fg = if (!theme.TimelineDetail.hasDetailsToggle(item.cat) or cs.placement == .hidden) tokens.fg_muted else if (fold_on) tokens.accent else tokens.fg_muted;
                    printSegAdv(row_w, fold_txt, if (tokens.mode == .no_color) row_st else .{ .fg = fold_fg, .bg = row_bg, .bold = (theme.TimelineDetail.hasDetailsToggle(item.cat) and fold_on) }, 0, &ccol, max_c);
                } else {
                    const st_txt = if (cs.placement == .hidden) " hidden" else if (cs.placement == .grouped) " grouped" else " separate";
                    printSegAdv(row_w, st_txt, .{ .fg = tokens.accent, .bg = row_bg }, 0, &col, max_c);
                }
            },
            .width_row => {
                const lbl_shown = try fa.print("{s:<30} ", .{item.label});
                printSegAdv(row_w, lbl_shown, lbl_st, 0, &col, max_c);
                printSegAdv(row_w, p.width.toStr(), if (tokens.mode == .no_color) row_st else .{ .fg = tokens.accent, .bg = row_bg, .bold = true }, 0, &col, max_c);
            },
            .bool_row => {
                const lbl_shown = try fa.print("{s:<30} ", .{item.label});
                printSegAdv(row_w, lbl_shown, lbl_st, 0, &col, max_c);
                const val_txt = if (item.bool_val) "on" else "off";
                const val_fg = if (item.bool_val) tokens.ok else tokens.fg_muted;
                printSegAdv(row_w, val_txt, if (tokens.mode == .no_color) row_st else .{ .fg = val_fg, .bg = row_bg, .bold = item.bool_val }, 0, &col, max_c);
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
    const compose_entries = [_]HelpEntry{
        .{ .is_hdr = true, .key = "▎ Compose" },
        .{ .key = "Enter", .desc = "Send (queued while running)" },
        .{ .key = "Shift+Enter", .desc = "New line (Ctrl+J; Alt+Enter idle)" },
        .{ .key = "Alt+Enter", .desc = "Steer / follow-up while running" },
        .{ .key = "Ctrl+G", .desc = "Edit draft in $VISUAL / $EDITOR" },
        .{ .key = "↑/↓", .desc = "Prompt history (first/last line)" },
        .{ .key = "Esc", .desc = "Interrupt running turn (returns queue)" },
        .{ .key = "Esc Esc", .desc = "Clear draft, or open Rewind panel" },
        .{ .key = "Ctrl+C", .desc = "Clear → interrupt → twice to quit" },
        .{ .key = "PgUp/PgDn", .desc = "Scroll transcript (also mouse wheel)" },
    };
    const keybind_entries = [_]HelpEntry{
        .{ .is_hdr = true, .key = "▎ Keybindings" },
        .{ .key = "Ctrl+P", .desc = "Toggle Config / Data panel" },
        .{ .key = "Ctrl+B", .desc = "Toggle right sidebar (wide >= 120)" },
        .{ .key = "Ctrl+T", .desc = "Cycle turn fold (auto / all / off)" },
        .{ .key = "Shift+Tab", .desc = "Cycle permissions (ask / auto / full)" },
        .{ .key = "Alt+E", .desc = "Cycle reasoning effort" },
        .{ .key = "Ctrl+Q", .desc = "Focus running message queue" },
        .{ .key = "Ctrl+O", .desc = "Toggle all thinking & tool details" },
        .{ .key = "Alt+↑/↓", .desc = "Focus blocks (Enter fold · Esc exit)" },
        .{ .key = "Click ▸/▾", .desc = "Expand/collapse a thinking or tool block" },
    };
    const approval_entries = [_]HelpEntry{
        .{ .is_hdr = true, .key = "▎ Approval" },
        .{ .key = "y a n d", .desc = "Allow once / always / deny / note" },
        .{ .key = "t", .desc = "Toggle unified / split diff preview" },
        .{ .key = "f", .desc = "Fullscreen preview (Esc/f back)" },
        .{ .key = "Click >", .desc = "Fold or unfold a turn block" },
        .{ .key = "Ctrl+Click", .desc = "Open URL or workspace path" },
    };
    const slash_entries = [_]HelpEntry{
        .{ .is_hdr = true, .key = "▎ Slash Commands & CLI" },
        .{ .key = "/provider", .desc = "Switch active LLM provider" },
        .{ .key = "/model", .desc = "Switch/refresh bound models" },
        .{ .key = "/thinking", .desc = "Set reasoning effort level" },
        .{ .key = "/permissions", .desc = "Set ask / auto / full-access" },
        .{ .key = "/theme", .desc = "Switch color theme (live preview)" },
        .{ .key = "/resume", .desc = "Resume a saved workspace session" },
        .{ .key = "/rewind", .desc = "Rewind turns & files [turn] [--files]" },
        .{ .key = "/jobs /status", .desc = "Inspect jobs or runtime status" },
        .{ .key = "CLI", .desc = "zbit run|provider|model|session|doctor" },
    };

    if (pw >= 96) {
        const left_col = compose_entries ++ approval_entries;
        const right_col = keybind_entries ++ slash_entries;
        const total_rows = @max(left_col.len, right_col.len);
        state.panel.readonly_vp.total_items = total_rows;
        state.panel.readonly_vp.ensureVisible(rows);

        const mid_x: u16 = @intCast(pw / 2);
        const col_w: usize = @max(@as(usize, 12), @as(usize, mid_x) -| 1);
        const right_w: usize = @max(@as(usize, 12), pw -| (@as(usize, mid_x) + 1));

        var r: usize = 0;
        while (r < rows and state.panel.readonly_vp.scroll_offset + r < total_rows) : (r += 1) {
            const row_idx = state.panel.readonly_vp.scroll_offset + r;
            const draw_y: u16 = body_top + @as(u16, @intCast(r));
            if (row_idx < left_col.len) {
                try renderHelpEntry(fa, panel_win, draw_y, 0, col_w, left_col[row_idx], tokens);
            }
            _ = panel_win.printSegment(.{
                .text = "│",
                .style = .{ .fg = tokens.border, .bg = tokens.bg_card },
            }, .{ .row_offset = draw_y, .col_offset = mid_x });
            if (row_idx < right_col.len) {
                try renderHelpEntry(fa, panel_win, draw_y, mid_x + 1, right_w, right_col[row_idx], tokens);
            }
        }
        return;
    }

    const single_col = compose_entries ++ keybind_entries ++ approval_entries ++ slash_entries;
    state.panel.readonly_vp.total_items = single_col.len;
    state.panel.readonly_vp.ensureVisible(rows);
    var r: usize = 0;
    while (r < rows and state.panel.readonly_vp.scroll_offset + r < single_col.len) : (r += 1) {
        const ent = single_col[state.panel.readonly_vp.scroll_offset + r];
        const draw_y: u16 = body_top + @as(u16, @intCast(r));
        try renderHelpEntry(fa, panel_win, draw_y, 0, pw, ent, tokens);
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
) !void {
    const max_c: u16 = x_off +| @as(u16, @intCast(max_w));
    var col: u16 = x_off;
    if (ent.is_hdr) {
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
        printSegAdv(win, hint, .{ .dim = true }, row_off, &col, max_col);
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
    const empty_st: vaxis.Style = if (tokens.mode == .no_color) .{ .dim = true } else .{ .fg = tokens.fg_muted, .bg = bg };
    printSegAdv(win, "[", bracket_st, row_off, col_ptr, max_col);
    for (0..cells) |idx| {
        printSegAdv(win, if (idx < filled) "█" else "░", if (idx < filled) fill_st else empty_st, row_off, col_ptr, max_col);
    }
    printSegAdv(win, "]", bracket_st, row_off, col_ptr, max_col);
}
