//! tui/layout.zig — Visual row flattening cache, incremental streaming tail, table alignment, and auto-link detection.

const std = @import("std");
const mem_mod = @import("../mem.zig");
const theme = @import("theme.zig");
const md_mod = @import("markdown.zig");
const comp = @import("composer.zig");
const state_mod = @import("state.zig");
const diff_mod = @import("diff.zig");

const Layout = theme.Layout;
const nowTuiMs = theme.nowTuiMs;
const codepointDisplayWidth = theme.codepointDisplayWidth;
const utf8DisplayWidth = theme.utf8DisplayWidth;
const wrapTextToWidth = theme.wrapTextToWidth;
const truncateUtf8ToWidth = theme.truncateUtf8ToWidth;
const LineKind = md_mod.LineKind;
const RenderedLine = md_mod.RenderedLine;
const InlineSpan = md_mod.InlineSpan;
const InlineSpanKind = md_mod.InlineSpanKind;
const InlineStyleFlags = md_mod.InlineStyleFlags;
const parseInlineMarkdown = md_mod.parseInlineMarkdown;
const wrapSpansToWidth = md_mod.wrapSpansToWidth;
const CodeToken = md_mod.CodeToken;
const tokenizeCodeLine = md_mod.tokenizeCodeLine;
const splitListMarker = md_mod.splitListMarker;
const wrapCodeTokensToWidth = md_mod.wrapCodeTokensToWidth;
const isActivityLineKind = md_mod.isActivityLineKind;
const isShellToolName = md_mod.isShellToolName;
const ActivityRunStats = md_mod.ActivityRunStats;
const LiveActivityPreview = md_mod.LiveActivityPreview;
const accumulateThinkingSeg = md_mod.accumulateThinkingSeg;
const summarizeActivityRange = md_mod.summarizeActivityRange;
const inspectActivityRun = md_mod.inspectActivityRun;
const formatThinkingHeader = md_mod.formatThinkingHeader;
const formatCollapsedActivityHeader = md_mod.formatCollapsedActivityHeader;
const DetectedLink = state_mod.DetectedLink;
const VisualRow = state_mod.VisualRow;
const TurnVisualMeta = state_mod.TurnVisualMeta;
const VisualRowCacheKey = state_mod.VisualRowCacheKey;
const TuiAppState = state_mod.TuiAppState;

/// Prose (paragraphs, lists, headings, quotes, thinking) never wraps wider than this many columns.
pub const prose_max_cols: usize = 110;

pub fn makeFoldKey(kind_tag: u8, id: usize) u64 {
    return (@as(u64, kind_tag) << 48) | (@as(u64, id) & 0x0000_FFFF_FFFF_FFFF);
}

pub fn hasPathLikeExt(tok: []const u8) bool {
    const exts = [_][]const u8{
        ".zig", ".py", ".md",   ".json", ".ts",   ".tsx",  ".js",  ".jsx",
        ".txt", ".sh", ".toml", ".yaml", ".yml",  ".html", ".css", ".c",
        ".h",   ".rs", ".go",   ".lock", ".conf",
    };
    for (exts) |ext| {
        if (std.mem.endsWith(u8, tok, ext) and tok.len > ext.len) return true;
    }
    return false;
}

pub fn stripLineColSuffix(tok: []const u8) []const u8 {
    var out = tok;
    if (std.mem.indexOf(u8, out, "#L")) |idx| {
        if (idx > 0) out = out[0..idx];
    }
    if (std.mem.lastIndexOfScalar(u8, out, ':')) |c1| {
        if (c1 > 0 and c1 + 1 < out.len) {
            var all_dig1 = true;
            for (out[c1 + 1 ..]) |ch| {
                if (!std.ascii.isDigit(ch)) {
                    all_dig1 = false;
                    break;
                }
            }
            if (all_dig1) {
                out = out[0..c1];
                if (std.mem.lastIndexOfScalar(u8, out, ':')) |c2| {
                    if (c2 > 0 and c2 + 1 < out.len) {
                        var all_dig2 = true;
                        for (out[c2 + 1 ..]) |ch| {
                            if (!std.ascii.isDigit(ch)) {
                                all_dig2 = false;
                                break;
                            }
                        }
                        if (all_dig2) out = out[0..c2];
                    }
                }
            }
        }
    }
    return out;
}

pub fn resolveCandidateTokenUri(
    ca: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    raw_tok: []const u8,
) !?[]const u8 {
    if (std.mem.startsWith(u8, raw_tok, "http://") or std.mem.startsWith(u8, raw_tok, "https://")) {
        const after_scheme = if (std.mem.startsWith(u8, raw_tok, "https://")) raw_tok[8..] else raw_tok[7..];
        if (after_scheme.len < 3) return null;
        if (std.mem.indexOfScalar(u8, after_scheme, '.') == null and
            !std.mem.startsWith(u8, after_scheme, "localhost"))
        {
            return null;
        }
        return try ca.dupe(u8, raw_tok);
    }

    if (std.mem.indexOf(u8, raw_tok, "://") != null) return null;
    const io = io_opt orelse return null;
    const clean = stripLineColSuffix(raw_tok);
    if (clean.len < 2) return null;
    if (clean[0] == '-' or clean[0] == '@') return null;
    const has_slash = std.mem.indexOfScalar(u8, clean, '/') != null;
    if (!has_slash and !hasPathLikeExt(clean)) return null;

    if (clean[0] == '/') {
        std.Io.Dir.accessAbsolute(io, clean, .{}) catch return null;
        return try ca.print("file://{s}", .{clean});
    }

    if (workspace_abs.len == 0 or workspace_abs[0] != '/') return null;
    const rel = if (std.mem.startsWith(u8, clean, "./")) clean[2..] else clean;
    if (rel.len == 0 or std.mem.eql(u8, rel, ".")) return null;
    const base = std.mem.trimEnd(u8, workspace_abs, "/");
    const abs = try ca.print("{s}/{s}", .{ base, rel });
    std.Io.Dir.accessAbsolute(io, abs, .{}) catch return null;
    return try ca.print("file://{s}", .{abs});
}

pub fn trimTokenStartByte(c: u8) bool {
    return c == '(' or c == '[' or c == '<' or c == '"' or c == '\'' or c == '`';
}

pub fn trimTokenEndByte(c: u8) bool {
    return c == ')' or c == ']' or c == '>' or c == '"' or c == '\'' or c == '`' or
        c == '.' or c == ',' or c == ';' or c == '!' or c == '?';
}

pub fn detectLinksInText(
    ca: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    text: []const u8,
) ![]const DetectedLink {
    if (text.len < 4) return &.{};
    var out: std.ArrayList(DetectedLink) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r')) : (i += 1) {}
        if (i >= text.len) break;
        const wstart = i;
        while (i < text.len and text[i] != ' ' and text[i] != '\t' and text[i] != '\n' and text[i] != '\r') : (i += 1) {}
        const wend = i;

        var s = wstart;
        var e = wend;
        while (s < e and trimTokenStartByte(text[s])) : (s += 1) {}
        while (e > s and trimTokenEndByte(text[e - 1])) : (e -= 1) {}
        if (e <= s) continue;
        // Strip trailing ':' unless URL scheme
        while (e > s and text[e - 1] == ':') : (e -= 1) {}
        if (e <= s) continue;

        if (try resolveCandidateTokenUri(ca, io_opt, workspace_abs, text[s..e])) |uri| {
            try out.append(ca, .{ .byte_start = s, .byte_end = e, .uri = uri });
        }
    }
    return out.items;
}

pub fn enrichSpansWithAutoLinks(
    ca: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    spans: []const InlineSpan,
) ![]InlineSpan {
    if (spans.len == 0) return @constCast(spans);
    var out: std.ArrayList(InlineSpan) = .empty;
    for (spans) |sp| {
        if (sp.uri.len > 0 or (sp.kind != .plain and sp.kind != .code) or sp.text.len < 4) {
            try out.append(ca, sp);
            continue;
        }
        const detected = try detectLinksInText(ca, io_opt, workspace_abs, sp.text);
        if (detected.len == 0) {
            try out.append(ca, sp);
            continue;
        }
        var cur: usize = 0;
        for (detected) |lk| {
            if (lk.byte_start > cur) {
                try out.append(ca, .{ .kind = sp.kind, .text = sp.text[cur..lk.byte_start], .flags = sp.flags });
            }
            try out.append(ca, .{
                .kind = if (sp.kind == .code) .code else .link_label,
                .text = sp.text[lk.byte_start..lk.byte_end],
                .uri = lk.uri,
                .flags = sp.flags,
            });
            cur = lk.byte_end;
        }
        if (cur < sp.text.len) {
            try out.append(ca, .{ .kind = sp.kind, .text = sp.text[cur..], .flags = sp.flags });
        }
    }
    return out.items;
}

pub const TABLE_PAD_SPACES_ARR: [128]u8 = @splat(' ');

pub const TABLE_PAD_SPACES: []const u8 = &TABLE_PAD_SPACES_ARR;

pub const FormattedTableRow = struct {
    is_sep: bool,
    is_header: bool,
    text: []const u8 = "",
    spans: []const InlineSpan = &.{},
};

pub fn spansDisplayWidth(spans: []const InlineSpan) usize {
    var total: usize = 0;
    for (spans) |sp| {
        if (sp.kind == .link_url) {
            total += 3 + utf8DisplayWidth(sp.text);
        } else {
            total += utf8DisplayWidth(sp.text);
        }
    }
    return total;
}

pub fn appendTruncatedTableCellSpans(
    fa: std.mem.Allocator,
    out: *std.ArrayList(InlineSpan),
    cell_spans: []const InlineSpan,
    target_w: usize,
) !usize {
    const cw = spansDisplayWidth(cell_spans);
    if (cw <= target_w) {
        for (cell_spans) |sp| try out.append(fa, sp);
        return cw;
    }
    const budget = target_w -| 1;
    var used: usize = 0;
    for (cell_spans) |sp| {
        if (used >= budget) break;
        const text = if (sp.kind == .link_url) try fa.print(" ({s})", .{sp.text}) else sp.text;
        const kind: InlineSpanKind = if (sp.kind == .link_url) .link_url else sp.kind;
        var bpos: usize = 0;
        while (bpos < text.len) {
            const sl = std.unicode.utf8ByteSequenceLength(text[bpos]) catch 1;
            if (bpos + sl > text.len) break;
            const cp = std.unicode.utf8Decode(text[bpos .. bpos + sl]) catch break;
            const wcp = codepointDisplayWidth(cp);
            if (used + wcp > budget) break;
            used += wcp;
            bpos += sl;
        }
        if (bpos > 0) {
            if (kind == .link_url) {
                try out.append(fa, .{ .kind = .plain, .text = text[0..bpos], .uri = sp.uri, .flags = sp.flags });
            } else {
                try out.append(fa, .{ .kind = kind, .text = text[0..bpos], .uri = sp.uri, .flags = sp.flags });
            }
        }
        if (bpos < text.len) break;
    }
    try out.append(fa, .{ .kind = .plain, .text = "…" });
    return used + 1;
}

pub fn formatAlignedTableVisuals(
    fa: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    lines: []const RenderedLine,
    max_width: usize,
) ![]const FormattedTableRow {
    const max_cols_supported: usize = 12;
    var col_widths: [max_cols_supported]usize = @splat(0);
    var num_cols: usize = 0;

    const ParsedRow = struct {
        is_sep: bool,
        cell_spans: [max_cols_supported][]const InlineSpan = @splat(&.{}),
        raw_text: []const u8 = "",
    };
    var parsed_rows = try fa.alloc(ParsedRow, lines.len);

    // 1. Parse inline Markdown inside every cell and measure rendered column widths
    for (lines, 0..) |ln, r_idx| {
        if (isMarkdownTableSeparator(ln.text)) {
            parsed_rows[r_idx] = .{ .is_sep = true, .raw_text = ln.text };
            continue;
        }
        const owned_row = try fa.dupe(u8, ln.text);
        parsed_rows[r_idx] = .{ .is_sep = false, .raw_text = owned_row };
        var cells_it = std.mem.splitScalar(u8, std.mem.trim(u8, owned_row, " \t|"), '|');
        var ci: usize = 0;
        while (cells_it.next()) |raw_cell| : (ci += 1) {
            if (ci >= max_cols_supported) break;
            const cell = std.mem.trim(u8, raw_cell, " \t");
            const spans = try enrichSpansWithAutoLinks(fa, io_opt, workspace_abs, try parseInlineMarkdown(fa, cell));
            parsed_rows[r_idx].cell_spans[ci] = spans;
            col_widths[ci] = @max(col_widths[ci], @max(@as(usize, 1), spansDisplayWidth(spans)));
        }
        num_cols = @max(num_cols, @min(ci, max_cols_supported));
    }
    if (num_cols == 0) {
        var fb: std.ArrayList(FormattedTableRow) = .empty;
        for (lines, 0..) |ln, i| {
            try fb.append(fa, .{ .is_sep = isMarkdownTableSeparator(ln.text), .is_header = i == 0, .text = ln.text });
        }
        return try fb.toOwnedSlice(fa);
    }

    // Clamp column widths to fit max_width (3 cols per " │ ")
    const sep_overhead = (num_cols - 1) * 3;
    const avail_cell_total = @max(num_cols * 2, max_width -| sep_overhead);
    var sum_w: usize = 0;
    for (0..num_cols) |ci| sum_w += col_widths[ci];
    while (sum_w > avail_cell_total) {
        var max_i: usize = 0;
        for (1..num_cols) |ci| {
            if (col_widths[ci] > col_widths[max_i]) max_i = ci;
        }
        if (col_widths[max_i] <= 2) break;
        col_widths[max_i] -= 1;
        sum_w -= 1;
    }

    var out: std.ArrayList(FormattedTableRow) = .empty;
    var header_seen = false;
    for (parsed_rows) |pr| {
        if (pr.is_sep) {
            var w: std.Io.Writer.Allocating = .init(fa);
            for (0..num_cols) |ci| {
                if (ci > 0) try w.writer.writeAll("─┼─");
                for (0..col_widths[ci]) |_| try w.writer.writeAll("─");
            }
            try out.append(fa, .{ .is_sep = true, .is_header = false, .text = try w.toOwnedSlice() });
            continue;
        }

        const is_hdr = !header_seen;
        header_seen = true;
        var row_spans: std.ArrayList(InlineSpan) = .empty;
        for (0..num_cols) |ci| {
            if (ci > 0) try row_spans.append(fa, .{ .kind = .plain, .text = " │ " });
            const target_w = col_widths[ci];
            const used = try appendTruncatedTableCellSpans(fa, &row_spans, pr.cell_spans[ci], target_w);
            var rem = target_w -| used;
            while (rem > 0) {
                const chunk = @min(rem, TABLE_PAD_SPACES.len);
                try row_spans.append(fa, .{ .kind = .plain, .text = TABLE_PAD_SPACES[0..chunk] });
                rem -= chunk;
            }
        }
        try out.append(fa, .{ .is_sep = false, .is_header = is_hdr, .spans = try row_spans.toOwnedSlice(fa) });
    }
    return try out.toOwnedSlice(fa);
}

pub fn isMarkdownTableSeparator(line: []const u8) bool {
    var has_dash = false;
    for (line) |ch| {
        if (ch == '-') {
            has_dash = true;
        } else if (ch != '|' and ch != ':' and ch != ' ' and ch != '\t') {
            return false;
        }
    }
    return has_dash;
}

/// Inline `display` payloads of a finished tool call: diff (unified, capped at 40 rows) or todo list.
/// Appends rows and returns true when something was shown. `json` is borrowed_in_cb; all rows live in `ca`.
fn appendDisplayRows(
    ca: std.mem.Allocator,
    rows: *std.ArrayList(VisualRow),
    json: []const u8,
    turn_num: usize,
) !bool {
    if (try diff_mod.parseText(ca, json)) |d| {
        const dp = try ca.create(diff_mod.Diff);
        dp.* = d;
        const lay = try ca.create(diff_mod.Layout);
        lay.* = try diff_mod.layoutRows(ca, dp, .{
            .split = false,
            .max_rows = tool_diff_cap_rows,
            .include_file_header = true,
            .show_toggle_hint = false,
        });
        if (lay.rows.len == 0) return false;
        for (0..lay.rows.len) |i| {
            try rows.append(ca, .{ .vkind = .diff_row, .turn_num = turn_num, .diff_lay = lay, .diff_idx = @intCast(i) });
        }
        return true;
    }
    const parsed = std.json.parseFromSlice(std.json.Value, ca, json, .{}) catch return false;
    const root = parsed.value;
    if (root != .object) return false;
    const kind = root.object.get("kind") orelse return false;
    if (kind != .string or !std.mem.eql(u8, kind.string, "todo")) return false;
    const items = root.object.get("items") orelse return false;
    if (items != .array) return false;
    var any = false;
    for (items.array.items) |it| {
        if (it != .object) continue;
        const txt = if (it.object.get("text")) |tv| (if (tv == .string) tv.string else "") else "";
        const st = if (it.object.get("status")) |sv| (if (sv == .string) sv.string else "") else "";
        const glyph: []const u8 = if (std.mem.eql(u8, st, "done")) "☑" else if (std.mem.eql(u8, st, "in_progress")) "◐" else "☐";
        const clean = try theme.sanitizeTerminalText(ca, txt);
        try rows.append(ca, .{ .vkind = .tool_output, .turn_num = turn_num, .text = try ca.print("{s} {s}", .{ glyph, clean }) });
        any = true;
    }
    return any;
}

/// Max rows of an inline diff in the transcript before the `… N more lines` row.
const tool_diff_cap_rows: usize = 40;

/// One-line tool row text: `<tool> <target> · +A −R · exit N · <dur>` (glyph is drawn by the renderer).
/// `ln` is borrowed_in_cb; result is allocated from `ca`.
pub fn formatToolRowText(ca: std.mem.Allocator, ln: *const md_mod.RenderedLine) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(ca);
    errdefer w.deinit();
    try w.writer.writeAll(ln.text);
    if (ln.tool_target.len > 0) try w.writer.print(" {s}", .{ln.tool_target});
    if (ln.diff_added != null or ln.diff_removed != null) {
        try w.writer.print(" · +{d} −{d}", .{ ln.diff_added orelse 0, ln.diff_removed orelse 0 });
    }
    if (ln.exit_code) |ec| try w.writer.print(" · exit {d}", .{ec});
    if (ln.kind != .tool_running) {
        if (ln.duration_ms) |d| {
            var dbuf: [32]u8 = undefined;
            try w.writer.print(" · {s}", .{theme.formatDurationCompact(&dbuf, d)});
        }
    }
    return w.toOwnedSlice();
}

/// Digit width for code block line numbers (minimum 2 columns so ` 1 │ ` aligns cleanly).
fn codeGutterWidth(total_lines: u32) u8 {
    var c: u8 = 1;
    var v = total_lines;
    while (v >= 10) : (v /= 10) c += 1;
    return @max(@as(u8, 2), c);
}

/// Latest non-empty thought line: the pending partial line if any, else the last committed `.thinking` line.
/// Result borrows from `pending` or `lines` (borrowed_in_cb); not owned.
fn latestThoughtLine(lines: []const md_mod.RenderedLine, pending: []const u8) []const u8 {
    const pt = std.mem.trim(u8, pending, " \t\r\n");
    if (pt.len > 0) return pt;
    var i = lines.len;
    while (i > 0) {
        i -= 1;
        if (lines[i].kind != .thinking) continue;
        const tt = std.mem.trim(u8, lines[i].text, " \t\r\n");
        if (tt.len > 0) return tt;
    }
    return "";
}

pub fn rebuildVisualRowCache(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    cache_key: VisualRowCacheKey,
    body_text_w: usize,
    card_w: u16,
) !void {
    if (state.row_cache.arena == null) {
        state.row_cache.arena = std.heap.ArenaAllocator.init(l0);
    } else {
        _ = state.row_cache.arena.?.reset(.retain_capacity);
    }
    var ca_counter = mem_mod.CountingAllocator.init(state.row_cache.arena.?.allocator());
    const ca = ca_counter.allocator();

    const TurnSlice = struct {
        turn_num: usize,
        start_li: usize,
        end_li: usize,
        user_end_li: usize,
        prompt_snippet: []const u8,
    };
    var visual_rows: std.ArrayList(VisualRow) = .empty;
    var has_active_shimmer = false;

    const now_ms = state.md.currentMs();
    const ws_abs = state.workspaceAbs();
    const prose_w = @min(body_text_w, prose_max_cols);
    const lines_slice = state.md.lines.items;
    const segs = state.md.thinking_segments.items;
    var turns: std.ArrayList(TurnSlice) = .empty;
    var total_turns: usize = 0;
    {
        var scan: usize = 0;
        while (scan < lines_slice.len and lines_slice[scan].kind != .user_message) : (scan += 1) {}
        if (scan > 0) {
            try turns.append(ca, .{
                .turn_num = 0,
                .start_li = 0,
                .end_li = scan,
                .user_end_li = 0,
                .prompt_snippet = "",
            });
        }
        while (scan < lines_slice.len) {
            total_turns += 1;
            const first_u = lines_slice[scan].text;
            const raw_snippet = std.mem.trim(u8, if (std.mem.startsWith(u8, first_u, "> ")) first_u[2..] else first_u, " \t\r\n");
            var u_end = scan + 1;
            while (u_end < lines_slice.len and lines_slice[u_end].kind == .user_message) : (u_end += 1) {}
            var t_end = u_end;
            while (t_end < lines_slice.len and lines_slice[t_end].kind != .user_message) : (t_end += 1) {}
            try turns.append(ca, .{
                .turn_num = total_turns,
                .start_li = scan,
                .end_li = t_end,
                .user_end_li = u_end,
                .prompt_snippet = try ca.dupe(u8, raw_snippet),
            });
            scan = t_end;
        }
    }

    const turn_meta = try ca.alloc(TurnVisualMeta, total_turns + 1);
    @memset(turn_meta, TurnVisualMeta{});

    var consumed_pending_thinking = false;
    const has_pending_thinking = state.md.in_thinking and (state.md.line_buf.items.len > 0 or state.md.active_thinking_seg != null);
    var last_turn_folded = false;

    for (turns.items) |t| {
        const turn_fk = makeFoldKey(1, t.turn_num);
        const default_turn_folded: bool = if (t.turn_num == 0) false else switch (state.effectiveTurnFold()) {
            .off => false,
            .auto => t.turn_num + Layout.auto_fold_keep_recent_turns <= total_turns,
            .all => t.turn_num < total_turns,
        };
        const is_folded: bool = if (t.turn_num == 0) false else (state.fold_overrides.get(turn_fk) orelse default_turn_folded);
        if (t.turn_num == total_turns and t.turn_num > 0) last_turn_folded = is_folded;
        turn_meta[t.turn_num] = .{
            .first_row = visual_rows.items.len,
            .has_rows = true,
            .prompt_snippet = t.prompt_snippet,
        };

        if (is_folded) {
            var tool_count: usize = 0;
            var reply_lines: usize = 0;
            for (lines_slice[t.user_end_li..t.end_li]) |rln| {
                switch (rln.kind) {
                    .tool_running, .tool_ok, .tool_err => tool_count += 1,
                    .paragraph => if (rln.text.len > 0) {
                        reply_lines += 1;
                    },
                    else => reply_lines += 1,
                }
            }
            const max_snip_cols: usize = @max(@as(usize, 10), body_text_w -| 36);
            const short_p = try truncateUtf8ToWidth(ca, if (t.prompt_snippet.len > 0) t.prompt_snippet else "(prompt)", max_snip_cols);
            const summary = if (tool_count > 0)
                try ca.print("▸ Turn {d}: {s} ({d} lines · {d} tools · Ctrl+T)", .{ t.turn_num, short_p, reply_lines, tool_count })
            else
                try ca.print("▸ Turn {d}: {s} ({d} lines · Ctrl+T)", .{ t.turn_num, short_p, reply_lines });
            try visual_rows.append(ca, .{
                .vkind = .folded_turn,
                .turn_num = t.turn_num,
                .fold_key = turn_fk,
                .fold_is_folded = true,
                .text = summary,
            });
            continue;
        }

        var li: usize = t.start_li;
        var expanded_act_until: usize = 0;
        var active_code_line_no: u32 = 0;
        var active_code_gutter_w: u8 = 2;
        while (li < t.end_li) {
            const ln = &lines_slice[li];

            // Collapse adjacent activity (thinking + tool blocks) when run includes tools or >1 items
            if (isActivityLineKind(ln.kind)) {
                var run_end = li + 1;
                while (run_end < t.end_li and isActivityLineKind(lines_slice[run_end].kind)) : (run_end += 1) {}
                const tail_pending_seg: ?usize = if (has_pending_thinking and t.turn_num == total_turns and run_end == lines_slice.len)
                    state.md.active_thinking_seg
                else
                    null;
                const a_stats = summarizeActivityRange(lines_slice[li..run_end], segs, tail_pending_seg, now_ms);
                var live_preview = inspectActivityRun(
                    lines_slice[li..run_end],
                    if (tail_pending_seg != null) state.md.line_buf.items else "",
                );
                live_preview.block_still_open = (state.is_running and t.turn_num == total_turns and run_end == lines_slice.len and state.md.line_buf.items.len == 0);
                if (a_stats.total_tools > 0) {
                    const act_fk = makeFoldKey(2, li);
                    const default_act_collapse = (state.view_mode == .compact);
                    const act_override = if (li < expanded_act_until) null else state.fold_overrides.get(act_fk);
                    const act_collapsed = act_override orelse default_act_collapse;
                    if (act_collapsed and li >= expanded_act_until) {
                        if (tail_pending_seg != null) consumed_pending_thinking = true;
                        const is_act = (a_stats.any_think_active or a_stats.running > 0 or live_preview.block_still_open);
                        if (is_act) has_active_shimmer = true;
                        const raw_hdr = try formatCollapsedActivityHeader(ca, a_stats, false, live_preview);
                        const hdr = try truncateUtf8ToWidth(ca, raw_hdr, body_text_w);
                        const lvl: u8 = if (is_act) 0 else if (a_stats.failed > 0) 2 else 1;
                        try visual_rows.append(ca, .{
                            .vkind = .activity_summary,
                            .turn_num = t.turn_num,
                            .level = lvl,
                            .is_active = is_act,
                            .fold_key = act_fk,
                            .fold_is_folded = true,
                            .text = hdr,
                        });
                        if (run_end < t.end_li) {
                            const nxt = lines_slice[run_end];
                            if (nxt.kind != .paragraph or nxt.text.len > 0) {
                                try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                            }
                        }
                        li = run_end;
                        continue;
                    } else if (li >= expanded_act_until) {
                        expanded_act_until = run_end;
                        {
                            const raw_hdr = try formatCollapsedActivityHeader(ca, a_stats, true, live_preview);
                            const hdr = try truncateUtf8ToWidth(ca, raw_hdr, body_text_w);
                            const is_act = (a_stats.any_think_active or a_stats.running > 0 or live_preview.block_still_open);
                            if (is_act) has_active_shimmer = true;
                            const lvl: u8 = if (is_act) 0 else if (a_stats.failed > 0) 2 else 1;
                            try visual_rows.append(ca, .{
                                .vkind = .activity_summary,
                                .turn_num = t.turn_num,
                                .level = lvl,
                                .is_active = is_act,
                                .fold_key = act_fk,
                                .fold_is_folded = false,
                                .text = hdr,
                            });
                        }
                    }
                }
            }

            // Group A: contiguous .thinking run
            if (ln.kind == .thinking) {
                var run_end = li + 1;
                while (run_end < t.end_li and lines_slice[run_end].kind == .thinking) : (run_end += 1) {}
                const tail_pending_seg: ?usize = if (has_pending_thinking and t.turn_num == total_turns and run_end == lines_slice.len) blk: {
                    consumed_pending_thinking = true;
                    break :blk state.md.active_thinking_seg;
                } else null;
                const t_stats = summarizeActivityRange(lines_slice[li..run_end], segs, tail_pending_seg, now_ms);
                const think_fk = makeFoldKey(3, li);
                const default_folded_think = (state.view_mode != .verbose);
                const folded_think = state.fold_overrides.get(think_fk) orelse default_folded_think;
                const live_thought = latestThoughtLine(
                    lines_slice[li..run_end],
                    if (tail_pending_seg != null) state.md.line_buf.items else "",
                );
                const raw_hdr = try formatThinkingHeader(ca, t_stats, folded_think, false, live_thought);
                const hdr = try truncateUtf8ToWidth(ca, raw_hdr, body_text_w);
                if (t_stats.any_think_active) has_active_shimmer = true;
                try visual_rows.append(ca, .{
                    .vkind = .thinking_header,
                    .turn_num = t.turn_num,
                    .is_active = t_stats.any_think_active,
                    .fold_key = think_fk,
                    .fold_is_folded = folded_think,
                    .text = hdr,
                });
                if (!folded_think) {
                    const think_w: usize = @max(@as(usize, 8), prose_w -| 2);
                    var body_rows: usize = 0;
                    for (lines_slice[li..run_end]) |tln| {
                        const t_owned = try ca.dupe(u8, tln.text);
                        const wrapped = try wrapTextToWidth(ca, t_owned, think_w);
                        for (wrapped) |chunk| {
                            try visual_rows.append(ca, .{ .vkind = .thinking_line, .turn_num = t.turn_num, .text = chunk });
                            body_rows += 1;
                        }
                    }
                    if (tail_pending_seg != null) {
                        const pend_owned = try ca.dupe(u8, state.md.line_buf.items);
                        const wrapped_p = try wrapTextToWidth(ca, pend_owned, think_w);
                        for (wrapped_p) |chunk| {
                            try visual_rows.append(ca, .{ .vkind = .thinking_line, .turn_num = t.turn_num, .text = chunk });
                            body_rows += 1;
                        }
                    }
                    if (body_rows > 6) {
                        try visual_rows.append(ca, .{
                            .vkind = .thinking_line,
                            .turn_num = t.turn_num,
                            .fold_key = think_fk,
                            .fold_is_folded = false,
                            .no_focus = true,
                            .text = "╰─ ▴ collapse thinking",
                        });
                    }
                }
                if (run_end < t.end_li) {
                    const nxt = lines_slice[run_end];
                    if (nxt.kind != .paragraph or nxt.text.len > 0) {
                        if (nxt.kind != .tool_running and nxt.kind != .tool_ok and nxt.kind != .tool_err) {
                            try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                        }
                    }
                }
                li = run_end;
                continue;
            }

            // Group B0: tool header + contiguous .tool_output run (respects tui.view & local fold_overrides)
            if (ln.kind == .tool_running or ln.kind == .tool_ok or ln.kind == .tool_err) {
                var out_end = li + 1;
                while (out_end < t.end_li and lines_slice[out_end].kind == .tool_output) : (out_end += 1) {}
                const out_count = out_end - (li + 1);
                const st_lvl: u8 = switch (ln.kind) {
                    .tool_running => 0,
                    .tool_ok => 1,
                    else => 2,
                };
                if (st_lvl == 0) has_active_shimmer = true;
                const tool_fk = makeFoldKey(4, li);
                const default_tool_folded = (state.view_mode != .verbose);
                const tool_folded = state.fold_overrides.get(tool_fk) orelse default_tool_folded;
                const expand_outputs = !tool_folded;
                const hdr_text = try formatToolRowText(ca, ln);
                try visual_rows.append(ca, .{
                    .vkind = .tool_header,
                    .turn_num = t.turn_num,
                    .level = if (ln.cancelled) 3 else st_lvl,
                    .is_active = (st_lvl == 0),
                    .fold_key = if (st_lvl != 0 and (out_count > 0 or ln.display_json.len > 0)) tool_fk else null,
                    .fold_is_folded = tool_folded,
                    .text = hdr_text,
                    .tool_meta = .{
                        .tool_name = try ca.dupe(u8, ln.text),
                        .target = if (ln.tool_target.len > 0) try ca.dupe(u8, ln.tool_target) else "",
                        .diff_added = ln.diff_added,
                        .diff_removed = ln.diff_removed,
                        .exit_code = ln.exit_code,
                        .duration_ms = ln.duration_ms,
                        .cancelled = ln.cancelled,
                    },
                });

                var shown_display = false;
                if (expand_outputs and ln.display_json.len > 0) {
                    shown_display = try appendDisplayRows(ca, &visual_rows, ln.display_json, t.turn_num);
                }
                if (expand_outputs and out_count > 0 and !shown_display) {
                    const all_fk = makeFoldKey(5, li);
                    const show_all = (state.fold_overrides.get(all_fk) == false);
                    const total_out: usize = @max(@as(usize, ln.output_total), out_count);
                    const cap: usize = if (show_all) out_count else @min(out_count, Layout.tool_output_cap_lines);
                    const from_tail = isShellToolName(ln.text);
                    const first = if (from_tail) li + 1 + (out_count - cap) else li + 1;
                    const hidden: usize = total_out - cap;
                    const out_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| 6);
                    if (hidden > 0 and from_tail) {
                        try visual_rows.append(ca, .{
                            .vkind = .tool_output,
                            .turn_num = t.turn_num,
                            .fold_key = if (hidden > 0 and out_count > cap) all_fk else null,
                            .fold_is_folded = true,
                            .text = try ca.print("… {d} more {s} above{s}", .{ hidden, if (hidden == 1) "line" else "lines", if (out_count > cap) " · Enter: show all" else "" }),
                        });
                    }
                    for (lines_slice[first .. first + cap]) |oln| {
                        const o_owned = try ca.dupe(u8, oln.text);
                        const wrapped = try wrapTextToWidth(ca, o_owned, out_w);
                        for (wrapped) |chunk| {
                            const olinks = try detectLinksInText(ca, state.io_opt, ws_abs, chunk);
                            try visual_rows.append(ca, .{ .vkind = .tool_output, .turn_num = t.turn_num, .text = chunk, .links = olinks });
                        }
                    }
                    if (hidden > 0 and !from_tail) {
                        try visual_rows.append(ca, .{
                            .vkind = .tool_output,
                            .turn_num = t.turn_num,
                            .fold_key = if (out_count > cap) all_fk else null,
                            .fold_is_folded = true,
                            .text = try ca.print("… {d} more {s}{s}", .{ hidden, if (hidden == 1) "line" else "lines", if (out_count > cap) " · Enter: show all" else "" }),
                        });
                    } else if (show_all and out_count > Layout.tool_output_cap_lines) {
                        try visual_rows.append(ca, .{
                            .vkind = .tool_output,
                            .turn_num = t.turn_num,
                            .fold_key = all_fk,
                            .fold_is_folded = false,
                            .text = "╰─ ▴ show less",
                        });
                    } else if (cap > 6) {
                        try visual_rows.append(ca, .{
                            .vkind = .tool_output,
                            .turn_num = t.turn_num,
                            .fold_key = tool_fk,
                            .fold_is_folded = false,
                            .no_focus = true,
                            .text = "╰─ ▴ collapse",
                        });
                    }
                }

                if (out_end < t.end_li) {
                    const nxt = lines_slice[out_end];
                    if (nxt.kind != .tool_running and nxt.kind != .tool_ok and nxt.kind != .tool_err and
                        !(nxt.kind == .paragraph and nxt.text.len == 0))
                    {
                        try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                    }
                }
                li = out_end;
                continue;
            }

            // Group B: contiguous .table_row block -> aligned Unicode table with full inline Markdown
            if (ln.kind == .table_row) {
                var run_end = li + 1;
                while (run_end < t.end_li and lines_slice[run_end].kind == .table_row) : (run_end += 1) {}
                const tbl_rows = try formatAlignedTableVisuals(ca, state.io_opt, ws_abs, lines_slice[li..run_end], body_text_w);
                var tbl_w: u16 = 0;
                for (tbl_rows) |tr| {
                    const rw = if (tr.is_sep) utf8DisplayWidth(tr.text) else spansDisplayWidth(tr.spans);
                    tbl_w = @max(tbl_w, @as(u16, @intCast(@min(rw, @as(usize, card_w)))));
                }
                var data_row_idx: usize = 0;
                for (tbl_rows) |tr| {
                    const lvl: u8 = if (tr.is_sep) 0 else if (tr.is_header) 0 else blk: {
                        const z: u8 = if (data_row_idx % 2 == 0) 1 else 2;
                        data_row_idx += 1;
                        break :blk z;
                    };
                    try visual_rows.append(ca, .{
                        .vkind = if (tr.is_sep) .table_sep else .table_cells,
                        .turn_num = t.turn_num,
                        .level = lvl,
                        .table_w = tbl_w,
                        .text = if (tr.is_sep) tr.text else "",
                        .spans = tr.spans,
                    });
                }
                li = run_end;
                continue;
            }

            // Group C: single lines (user, headings, code, lists, blockquote, hr, paragraph)
            switch (ln.kind) {
                .user_message => {
                    const is_first = std.mem.startsWith(u8, ln.text, "> ");
                    const raw_msg = try ca.dupe(u8, if (ln.text.len >= 2) ln.text[2..] else ln.text);
                    const u_w: usize = @max(@as(usize, 6), @as(usize, card_w) -| 4);
                    const badge_reserve: usize = if (t.turn_num > 0 and li == t.start_li and card_w >= 32) 12 else 0;
                    const first_w: usize = @max(@as(usize, 6), u_w -| badge_reserve);
                    var wrapped_list: std.ArrayList([]const u8) = .empty;
                    if (badge_reserve > 0 and utf8DisplayWidth(raw_msg) > first_w) {
                        const w1 = try wrapTextToWidth(ca, raw_msg, first_w);
                        if (w1.len > 0) {
                            try wrapped_list.append(ca, w1[0]);
                            const rem = std.mem.trimStart(u8, raw_msg[w1[0].len..], " ");
                            if (rem.len > 0) {
                                for (try wrapTextToWidth(ca, rem, u_w)) |c| try wrapped_list.append(ca, c);
                            }
                        }
                    } else {
                        for (try wrapTextToWidth(ca, raw_msg, u_w)) |c| try wrapped_list.append(ca, c);
                    }
                    if (wrapped_list.items.len == 0) try wrapped_list.append(ca, "");
                    for (wrapped_list.items, 0..) |chunk, ci| {
                        const ulinks = try detectLinksInText(ca, state.io_opt, ws_abs, chunk);
                        try visual_rows.append(ca, .{
                            .vkind = .user_message,
                            .turn_num = t.turn_num,
                            .fold_key = if (t.turn_num > 0 and li == t.start_li and ci == 0) turn_fk else null,
                            .fold_is_folded = false,
                            .prefix = if (is_first and ci == 0) "> " else "  ",
                            .text = chunk,
                            .links = ulinks,
                        });
                    }
                },
                .tool_running, .tool_ok, .tool_err => unreachable,
                .tool_output => {
                    if (state.view_mode != .compact) {
                        const out_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| 6);
                        const t_owned = try ca.dupe(u8, ln.text);
                        const wrapped = try wrapTextToWidth(ca, t_owned, out_w);
                        for (wrapped) |chunk| {
                            const olinks = try detectLinksInText(ca, state.io_opt, ws_abs, chunk);
                            try visual_rows.append(ca, .{ .vkind = .tool_output, .turn_num = t.turn_num, .text = chunk, .links = olinks });
                        }
                    }
                },
                .code_fence_open => {
                    var scan_i = li + 1;
                    var line_cnt: u32 = 0;
                    while (scan_i < t.end_li and lines_slice[scan_i].kind == .code_line) : (scan_i += 1) {
                        line_cnt += 1;
                    }
                    if (t.turn_num == total_turns and scan_i == lines_slice.len and state.md.in_code_fence and state.md.line_buf.items.len > 0) {
                        line_cnt += 1;
                    }
                    active_code_line_no = 0;
                    active_code_gutter_w = codeGutterWidth(line_cnt);
                    try visual_rows.append(ca, .{
                        .vkind = .code_open,
                        .turn_num = t.turn_num,
                        .text = try ca.dupe(u8, ln.langSlice()),
                        .code_line_no = line_cnt,
                        .code_gutter_w = active_code_gutter_w,
                    });
                },
                .code_fence_close => {
                    try visual_rows.append(ca, .{
                        .vkind = .code_close,
                        .turn_num = t.turn_num,
                        .code_gutter_w = active_code_gutter_w,
                    });
                    active_code_line_no = 0;
                },
                .code_line => {
                    active_code_line_no += 1;
                    const gw = @max(@as(u8, 2), active_code_gutter_w);
                    const code_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| (@as(usize, gw) + 4));
                    const c_owned = try ca.dupe(u8, ln.text);
                    var ctoks: [Layout.max_code_tokens_per_line]CodeToken = undefined;
                    const ccount = tokenizeCodeLine(c_owned, &ctoks);
                    const wrows = try wrapCodeTokensToWidth(ca, ctoks[0..ccount], code_w);
                    for (wrows, 0..) |crow, wi| {
                        try visual_rows.append(ca, .{
                            .vkind = .code_line,
                            .turn_num = t.turn_num,
                            .code_tokens = crow,
                            .code_line_no = if (wi == 0) active_code_line_no else 0,
                            .code_gutter_w = gw,
                        });
                    }
                },
                .heading1, .heading2, .heading3, .heading4 => {
                    const lvl: u8 = switch (ln.kind) {
                        .heading1 => 1,
                        .heading2 => 2,
                        .heading3 => 3,
                        else => 4,
                    };
                    const pfx_len: usize = if (lvl == 1) 2 else 0;
                    const h_w: usize = @max(@as(usize, 8), prose_w -| pfx_len);
                    const h_owned = try ca.dupe(u8, ln.text);
                    const spans = try enrichSpansWithAutoLinks(ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, h_owned));
                    const wrows = try wrapSpansToWidth(ca, spans, h_w);
                    for (wrows, 0..) |srow, ci| {
                        try visual_rows.append(ca, .{
                            .vkind = .heading,
                            .turn_num = t.turn_num,
                            .level = lvl,
                            .prefix = if (lvl == 1 and ci == 0) "▌ " else if (lvl == 1) "  " else "",
                            .spans = srow,
                        });
                    }
                },
                .hr => try visual_rows.append(ca, .{ .vkind = .hr, .turn_num = t.turn_num }),
                .blockquote => {
                    const bq_w: usize = @max(@as(usize, 8), prose_w -| 2);
                    const bq_owned = try ca.dupe(u8, ln.text);
                    const spans = try enrichSpansWithAutoLinks(ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, bq_owned));
                    const wrows = try wrapSpansToWidth(ca, spans, bq_w);
                    for (wrows) |srow| {
                        try visual_rows.append(ca, .{ .vkind = .blockquote, .turn_num = t.turn_num, .prefix = "┃ ", .spans = srow });
                    }
                },
                .bullet_list, .ordered_list => {
                    const list_owned = try ca.dupe(u8, ln.text);
                    const split_res = splitListMarker(list_owned, ln.kind == .bullet_list);
                    const marker_cols = utf8DisplayWidth(split_res.marker);
                    const item_w: usize = @max(@as(usize, 8), prose_w -| marker_cols);
                    const cont_spaces = try ca.alloc(u8, marker_cols);
                    @memset(cont_spaces, ' ');
                    const spans = try enrichSpansWithAutoLinks(ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, split_res.body));
                    const wrows = try wrapSpansToWidth(ca, spans, item_w);
                    for (wrows, 0..) |srow, ci| {
                        try visual_rows.append(ca, .{
                            .vkind = .list_item,
                            .turn_num = t.turn_num,
                            .prefix = if (ci == 0) split_res.marker else cont_spaces,
                            .spans = srow,
                        });
                    }
                },
                .paragraph => {
                    if (ln.text.len == 0) {
                        try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                    } else {
                        const p_owned = try ca.dupe(u8, ln.text);
                        const spans = try enrichSpansWithAutoLinks(ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, p_owned));
                        const wrows = try wrapSpansToWidth(ca, spans, prose_w);
                        for (wrows) |srow| {
                            try visual_rows.append(ca, .{ .vkind = .paragraph, .turn_num = t.turn_num, .spans = srow });
                        }
                    }
                },
                .thinking, .table_row => unreachable,
            }
            li += 1;
        }
    }

    // Pending thinking preview when in active thinking block (prose/code tail uses incremental O(1) rebuildTailRows)
    if (has_pending_thinking and !consumed_pending_thinking and !last_turn_folded) {
        const raw_p = try ca.dupe(u8, state.md.line_buf.items);
        var p_stats: ActivityRunStats = .{};
        if (state.md.active_thinking_seg) |psi| {
            if (psi < segs.len) accumulateThinkingSeg(&p_stats, segs[psi], now_ms);
        }
        const is_act = p_stats.any_think_active or state.md.in_thinking;
        if (is_act) has_active_shimmer = true;
        const pend_act_fk = makeFoldKey(2, lines_slice.len);
        const pend_act_collapsed = state.fold_overrides.get(pend_act_fk) orelse false;
        const pend_live: LiveActivityPreview = inspectActivityRun(&.{}, raw_p);
        if (pend_act_collapsed) {
            const hdr = try truncateUtf8ToWidth(ca, try formatCollapsedActivityHeader(ca, p_stats, false, pend_live), body_text_w);
            try visual_rows.append(ca, .{
                .vkind = .activity_summary,
                .turn_num = total_turns,
                .level = 0,
                .is_active = is_act,
                .fold_key = pend_act_fk,
                .fold_is_folded = true,
                .text = hdr,
            });
        } else {
            const pend_think_fk = makeFoldKey(3, lines_slice.len);
            const folded_think = state.fold_overrides.get(pend_think_fk) orelse (state.view_mode != .verbose);
            const hdr = try truncateUtf8ToWidth(ca, try formatThinkingHeader(ca, p_stats, folded_think, true, pend_live.latest_thought), body_text_w);
            try visual_rows.append(ca, .{
                .vkind = .thinking_header,
                .turn_num = total_turns,
                .is_active = is_act,
                .fold_key = pend_think_fk,
                .fold_is_folded = folded_think,
                .text = hdr,
            });
            if (!folded_think) {
                const wrapped = try wrapTextToWidth(ca, raw_p, @max(@as(usize, 8), prose_w -| 2));
                for (wrapped) |chunk| {
                    try visual_rows.append(ca, .{ .vkind = .thinking_line, .turn_num = total_turns, .text = chunk });
                }
            }
        }
    }

    state.row_cache.rows = visual_rows.items;
    state.row_cache.turn_meta = turn_meta;
    state.row_cache.total_turns = total_turns;
    state.row_cache.last_turn_folded = last_turn_folded;
    state.row_cache.key = cache_key;
    state.row_cache.has_active_shimmer = has_active_shimmer;
    state.row_cache.last_build_bytes = ca_counter.bytes_allocated;
    state.row_cache.misses += 1;
}

pub fn rebuildTailRows(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    body_text_w: usize,
    card_w: u16,
) !void {
    const pend_kind = state.md.previewCurrentLine();
    if (state.md.line_buf.items.len == 0 or pend_kind == .thinking or state.row_cache.last_turn_folded) {
        if (state.is_running and state.md.lines.items.len > 0 and state.md.line_buf.items.len == 0 and pend_kind != .thinking and !state.row_cache.last_turn_folded and !state.row_cache.has_active_shimmer) {
            const now_ms = state.md.currentMs();
            const elapsed_ms: u64 = if (state.turn_start_ms > 0 and now_ms >= state.turn_start_ms)
                @intCast(now_ms - state.turn_start_ms)
            else
                0;
            const tenth: u64 = @divFloor(elapsed_ms, 100);
            if (state.row_cache.tail_valid and
                state.row_cache.tail_generation == state.md.content_generation and
                state.row_cache.tail_body_w == body_text_w and
                state.row_cache.tail_card_w == card_w and
                state.row_cache.tail_working_tenth == tenth)
            {
                return;
            }
            if (state.row_cache.tail_arena == null) {
                state.row_cache.tail_arena = std.heap.ArenaAllocator.init(l0);
            } else {
                _ = state.row_cache.tail_arena.?.reset(.retain_capacity);
            }
            const ta = state.row_cache.tail_arena.?.allocator();
            var dur_buf: [32]u8 = undefined;
            const dur_str = theme.formatDurationCompact(&dur_buf, elapsed_ms);
            const raw_work = try ta.print("◐ Working · {s}", .{dur_str});
            const work_txt = try truncateUtf8ToWidth(ta, raw_work, body_text_w);
            var tail_list: std.ArrayList(VisualRow) = .empty;
            try tail_list.append(ta, .{
                .vkind = .thinking_header,
                .turn_num = state.row_cache.total_turns,
                .is_active = true,
                .text = work_txt,
            });
            state.row_cache.tail_rows = tail_list.items;
            state.row_cache.tail_generation = state.md.content_generation;
            state.row_cache.tail_body_w = body_text_w;
            state.row_cache.tail_card_w = card_w;
            state.row_cache.tail_working_tenth = tenth;
            state.row_cache.tail_valid = true;
            return;
        }
        state.row_cache.tail_rows = &.{};
        state.row_cache.tail_working_tenth = null;
        state.row_cache.tail_valid = false;
        return;
    }
    if (state.row_cache.tail_valid and
        state.row_cache.tail_generation == state.md.content_generation and
        state.row_cache.tail_body_w == body_text_w and
        state.row_cache.tail_card_w == card_w and
        state.row_cache.tail_working_tenth == null)
    {
        return;
    }

    if (state.row_cache.tail_arena == null) {
        state.row_cache.tail_arena = std.heap.ArenaAllocator.init(l0);
    } else {
        _ = state.row_cache.tail_arena.?.reset(.retain_capacity);
    }
    const ta = state.row_cache.tail_arena.?.allocator();
    const total_turns = state.row_cache.total_turns;
    var tail_list: std.ArrayList(VisualRow) = .empty;
    const raw_p = try ta.dupe(u8, state.md.line_buf.items);

    switch (pend_kind) {
        .code_line => {
            var prev_lines: u32 = 0;
            var bi = state.md.lines.items.len;
            while (bi > 0) {
                bi -= 1;
                if (state.md.lines.items[bi].kind == .code_line) {
                    prev_lines += 1;
                } else {
                    break;
                }
            }
            const cur_no: u32 = prev_lines + 1;
            const gw = codeGutterWidth(cur_no);
            const code_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| (@as(usize, gw) + 4));
            var ctoks: [Layout.max_code_tokens_per_line]CodeToken = undefined;
            const ccount = tokenizeCodeLine(raw_p, &ctoks);
            const wrows = try wrapCodeTokensToWidth(ta, ctoks[0..ccount], code_w);
            for (wrows, 0..) |crow, wi| {
                try tail_list.append(ta, .{
                    .vkind = .code_line,
                    .turn_num = total_turns,
                    .code_tokens = crow,
                    .code_line_no = if (wi == 0) cur_no else 0,
                    .code_gutter_w = gw,
                });
            }
        },
        else => {
            const ptrim = std.mem.trimStart(u8, raw_p, " \t");
            const ptext: []const u8 = switch (pend_kind) {
                .heading1 => std.mem.trimStart(u8, ptrim[1..], " "),
                .heading2 => std.mem.trimStart(u8, ptrim[2..], " "),
                .heading3 => std.mem.trimStart(u8, ptrim[3..], " "),
                .heading4 => std.mem.trimStart(u8, ptrim[4..], " "),
                .blockquote => if (ptrim.len > 1) std.mem.trimStart(u8, ptrim[1..], " ") else "",
                else => raw_p,
            };
            // Skip per-character workspace stat/access checks while typing intra-line; workspace links activate at '\n' commit
            const spans = try enrichSpansWithAutoLinks(ta, null, "", try parseInlineMarkdown(ta, ptext));
            const wrows = try wrapSpansToWidth(ta, spans, @min(body_text_w, prose_max_cols));
            for (wrows) |srow| {
                switch (pend_kind) {
                    .heading1, .heading2, .heading3, .heading4 => {
                        const lvl: u8 = switch (pend_kind) {
                            .heading1 => 1,
                            .heading2 => 2,
                            .heading3 => 3,
                            else => 4,
                        };
                        try tail_list.append(ta, .{
                            .vkind = .heading,
                            .turn_num = total_turns,
                            .level = lvl,
                            .prefix = if (lvl == 1) "▌ " else "",
                            .spans = srow,
                        });
                    },
                    .blockquote => try tail_list.append(ta, .{ .vkind = .blockquote, .turn_num = total_turns, .prefix = "┃ ", .spans = srow }),
                    else => try tail_list.append(ta, .{ .vkind = .paragraph, .turn_num = total_turns, .spans = srow }),
                }
            }
        },
    }

    state.row_cache.tail_rows = tail_list.items;
    state.row_cache.tail_generation = state.md.content_generation;
    state.row_cache.tail_body_w = body_text_w;
    state.row_cache.tail_card_w = card_w;
    state.row_cache.tail_working_tenth = null;
    state.row_cache.tail_valid = true;
}

pub fn visualRowAt(committed: []const VisualRow, tail: []const VisualRow, idx: usize) VisualRow {
    if (idx < committed.len) return committed[idx];
    return tail[idx - committed.len];
}

// ── Block focus (Alt+Up/Down) and Ctrl+O ─────────────────────────────────────

/// Index of the first committed visual row carrying fold key `key`.
fn firstRowWithKey(state: *const TuiAppState, key: u64) ?usize {
    for (state.row_cache.rows, 0..) |r, i| {
        if (r.fold_key) |k| if (k == key) return i;
    }
    return null;
}

/// Scrolls the timeline so visual row `idx` is visible (keeps one row for the sticky turn header).
fn ensureRowVisible(state: *TuiAppState, idx: usize) void {
    const h: usize = @max(@as(usize, 1), @as(usize, state.last_body_rows));
    const off = state.timeline_vp.scroll_offset;
    state.auto_scroll = false;
    if (idx < off + 1) {
        state.timeline_vp.scroll_offset = idx -| 1;
    } else if (idx >= off + h) {
        state.timeline_vp.scroll_offset = idx + 1 -| h;
    }
}

/// Moves block focus to the previous (`dir < 0`) or next (`dir > 0`) foldable block.
/// Entering focus mode selects the most recent block. Returns false when nothing is foldable.
pub fn focusStep(state: *TuiAppState, dir: i32) bool {
    const rows = state.row_cache.rows;
    var cur: ?u64 = null;
    var prev: ?u64 = null; // last distinct key before the current one
    var next: ?u64 = null;
    var last: ?u64 = null;
    var last_seen: ?u64 = null;
    var passed_cur = false;
    for (rows) |r| {
        const k = r.fold_key orelse continue;
        if (r.no_focus or (last_seen != null and last_seen.? == k)) continue;
        last_seen = k;
        last = k;
        if (state.focus_key) |fk| {
            if (k == fk) {
                cur = k;
                passed_cur = true;
                continue;
            }
            if (!passed_cur) {
                prev = k;
            } else if (next == null) {
                next = k;
            }
        }
    }
    const target: ?u64 = if (cur == null) last else if (dir < 0) (prev orelse cur) else (next orelse cur);
    const t = target orelse return false;
    state.focus_key = t;
    if (firstRowWithKey(state, t)) |i| ensureRowVisible(state, i);
    return true;
}

/// Toggles the focused block (Enter/Space). Returns false when no block is focused or it vanished.
pub fn focusToggle(l0: std.mem.Allocator, state: *TuiAppState) !bool {
    const fk = state.focus_key orelse return false;
    for (state.row_cache.rows) |r| {
        if (r.fold_key) |k| if (k == fk) {
            try state.toggleFoldOverride(l0, fk, r.fold_is_folded);
            return true;
        };
    }
    return false;
}

/// Ctrl+O: toggles the most recent Activity group (falls back to the latest thinking block).
pub fn toggleLatestActivity(l0: std.mem.Allocator, state: *TuiAppState) !bool {
    const rows = state.row_cache.rows;
    var i = rows.len;
    var fallback: ?usize = null;
    while (i > 0) {
        i -= 1;
        const r = rows[i];
        if (r.fold_key == null) continue;
        if (r.vkind == .activity_summary) {
            try state.toggleFoldOverride(l0, r.fold_key.?, r.fold_is_folded);
            return true;
        }
        if (r.vkind == .thinking_header and fallback == null) fallback = i;
    }
    if (fallback) |f| {
        try state.toggleFoldOverride(l0, rows[f].fold_key.?, rows[f].fold_is_folded);
        return true;
    }
    return false;
}
