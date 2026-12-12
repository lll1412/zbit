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
const isShellToolName = md_mod.isShellToolName;
const ActivityRunStats = md_mod.ActivityRunStats;
const accumulateThinkingSeg = md_mod.accumulateThinkingSeg;
const summarizeActivityRange = md_mod.summarizeActivityRange;
const formatThinkingHeader = md_mod.formatThinkingHeader;
const DetectedLink = state_mod.DetectedLink;
const PathExistsCache = state_mod.PathExistsCache;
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

fn isDigitsAndSlashesOnly(s: []const u8) bool {
    var has_digit = false;
    for (s) |ch| {
        if (std.ascii.isDigit(ch)) {
            has_digit = true;
        } else if (ch != '/') {
            return false;
        }
    }
    return has_digit;
}

pub fn resolveCandidateTokenUri(
    ca: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    raw_tok: []const u8,
) !?[]const u8 {
    return resolveCandidateTokenUriCached(null, ca, io_opt, workspace_abs, raw_tok, null);
}

pub fn resolveCandidateTokenUriCached(
    l0_opt: ?std.mem.Allocator,
    ca: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    raw_tok: []const u8,
    path_cache_opt: ?*PathExistsCache,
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
    if (isDigitsAndSlashesOnly(clean)) return null;
    const has_slash = std.mem.indexOfScalar(u8, clean, '/') != null;
    if (!has_slash and !hasPathLikeExt(clean)) return null;

    if (clean[0] == '/') {
        if (path_cache_opt) |pc| {
            if (l0_opt) |l0| {
                if (!pc.check(l0, io, clean)) return null;
            } else {
                std.Io.Dir.accessAbsolute(io, clean, .{}) catch return null;
            }
        } else {
            std.Io.Dir.accessAbsolute(io, clean, .{}) catch return null;
        }
        return try ca.print("file://{s}", .{clean});
    }

    if (workspace_abs.len == 0 or workspace_abs[0] != '/') return null;
    const rel = if (std.mem.startsWith(u8, clean, "./")) clean[2..] else clean;
    if (rel.len == 0 or std.mem.eql(u8, rel, ".")) return null;
    const base = std.mem.trimEnd(u8, workspace_abs, "/");
    const abs = try ca.print("{s}/{s}", .{ base, rel });
    if (path_cache_opt) |pc| {
        if (l0_opt) |l0| {
            if (!pc.check(l0, io, abs)) return null;
        } else {
            std.Io.Dir.accessAbsolute(io, abs, .{}) catch return null;
        }
    } else {
        std.Io.Dir.accessAbsolute(io, abs, .{}) catch return null;
    }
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
    return detectLinksInTextCached(null, ca, io_opt, workspace_abs, text, null);
}

pub fn detectLinksInTextCached(
    l0_opt: ?std.mem.Allocator,
    ca: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    text: []const u8,
    path_cache_opt: ?*PathExistsCache,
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

        if (try resolveCandidateTokenUriCached(l0_opt, ca, io_opt, workspace_abs, text[s..e], path_cache_opt)) |uri| {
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
    return enrichSpansWithAutoLinksCached(null, ca, io_opt, workspace_abs, spans, null);
}

pub fn enrichSpansWithAutoLinksCached(
    l0_opt: ?std.mem.Allocator,
    ca: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    spans: []const InlineSpan,
    path_cache_opt: ?*PathExistsCache,
) ![]InlineSpan {
    if (spans.len == 0) return @constCast(spans);
    var out: std.ArrayList(InlineSpan) = .empty;
    for (spans) |sp| {
        if (sp.uri.len > 0 or (sp.kind != .plain and sp.kind != .code) or sp.text.len < 4) {
            try out.append(ca, sp);
            continue;
        }
        const detected = try detectLinksInTextCached(l0_opt, ca, io_opt, workspace_abs, sp.text, path_cache_opt);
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
    return formatAlignedTableVisualsCached(null, fa, io_opt, workspace_abs, lines, max_width, null);
}

pub fn formatAlignedTableVisualsCached(
    l0_opt: ?std.mem.Allocator,
    fa: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    lines: []const RenderedLine,
    max_width: usize,
    path_cache_opt: ?*PathExistsCache,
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
            const spans = try enrichSpansWithAutoLinksCached(l0_opt, fa, io_opt, workspace_abs, try parseInlineMarkdown(fa, cell), path_cache_opt);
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

fn toolCategory(name: []const u8) theme.TimelineCategory {
    if (std.mem.eql(u8, name, "bash") or
        std.mem.eql(u8, name, "shell") or
        std.mem.eql(u8, name, "exec") or
        std.mem.eql(u8, name, "run") or
        std.mem.eql(u8, name, "job"))
    {
        return .shell;
    }
    if (std.mem.eql(u8, name, "edit") or
        std.mem.eql(u8, name, "write") or
        std.mem.eql(u8, name, "patch") or
        std.mem.eql(u8, name, "replace"))
    {
        return .edit;
    }
    return .tools;
}

fn activityDisplayCategoryName(ln: *const RenderedLine) []const u8 {
    if (ln.kind == .thinking) return "Thought";
    return switch (toolCategory(ln.text)) {
        .shell => "Shell",
        .edit => "Edit",
        .thinking => "Thought",
        .tools => if (std.mem.eql(u8, ln.text, "read") or std.mem.eql(u8, ln.text, "view") or std.mem.eql(u8, ln.text, "open"))
            "Read"
        else if (std.mem.eql(u8, ln.text, "grep") or std.mem.eql(u8, ln.text, "search"))
            "Grep"
        else if (std.mem.eql(u8, ln.text, "glob") or std.mem.eql(u8, ln.text, "find") or std.mem.eql(u8, ln.text, "ls") or std.mem.eql(u8, ln.text, "list"))
            "Glob"
        else
            "Tools",
    };
}

const ActivitySpan = struct {
    is_think: bool,
    end_li: usize,
};

fn nextActivityItemEnd(lines: []const RenderedLine, start_li: usize, limit_li: usize) ActivitySpan {
    if (lines[start_li].kind == .thinking) {
        var j = start_li + 1;
        while (j < limit_li and lines[j].kind == .thinking) : (j += 1) {}
        return .{ .is_think = true, .end_li = j };
    }
    var j = start_li + 1;
    while (j < limit_li and lines[j].kind == .tool_output) : (j += 1) {}
    return .{ .is_think = false, .end_li = j };
}

fn resolveActivityPlacement(
    state: *const TuiAppState,
    lines: []const RenderedLine,
    start_li: usize,
    sp: ActivitySpan,
    tail_pending_active: bool,
) struct { placement: theme.TimelinePlacement, setting: theme.TimelineCategorySetting } {
    const cat: theme.TimelineCategory = if (sp.is_think) .thinking else toolCategory(lines[start_li].text);
    const setting = state.timeline_prefs.detail.category(cat);
    const is_active = if (sp.is_think) tail_pending_active else (lines[start_li].kind == .tool_running);
    const is_err = (!sp.is_think and lines[start_li].kind == .tool_err);
    const pl: theme.TimelinePlacement = if (setting.placement == .hidden and (is_active or is_err)) .separate else setting.placement;
    return .{ .placement = pl, .setting = setting };
}

fn appendUniqueCat(cats: *[7][]const u8, count: *usize, name: []const u8) void {
    for (cats[0..count.*]) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    if (count.* < cats.len) {
        cats[count.*] = name;
        count.* += 1;
    }
}

/// Inline `display` payloads of a finished tool call: diff (unified, capped at 40 rows) or todo list.
/// Appends rows and returns true when something was shown. `json` is borrowed_in_cb; all rows live in `ca`.
fn appendDisplayRows(
    ca: std.mem.Allocator,
    rows: *std.ArrayList(VisualRow),
    json: []const u8,
    turn_num: usize,
    child_level: u8,
    in_group: bool,
) !bool {
    const outer: state_mod.FoldRail = if (in_group) .middle else .none;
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
            try rows.append(ca, .{
                .vkind = .diff_row,
                .turn_num = turn_num,
                .level = child_level,
                .fold_rail = .middle,
                .in_group = in_group,
                .outer_rail = outer,
                .diff_lay = lay,
                .diff_idx = @intCast(i),
            });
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
        try rows.append(ca, .{
            .vkind = .tool_output,
            .turn_num = turn_num,
            .level = child_level,
            .fold_rail = .middle,
            .in_group = in_group,
            .outer_rail = outer,
            .text = try ca.print("{s} {s}", .{ glyph, clean }),
        });
        any = true;
    }
    return any;
}

fn lastNonEmptyThinkingIdx(lines_slice: []const RenderedLine, li: usize, run_end: usize) ?usize {
    var i = run_end;
    while (i > li) {
        i -= 1;
        if (lines_slice[i].kind != .thinking) continue;
        if (std.mem.trim(u8, lines_slice[i].text, " \t\r\n").len > 0) return i;
    }
    return null;
}

fn emitThinkingItem(
    ca: std.mem.Allocator,
    state: *TuiAppState,
    segs: []const md_mod.ThinkingSegment,
    now_ms: i64,
    lines_slice: []const RenderedLine,
    li: usize,
    run_end: usize,
    tail_pending_seg: ?usize,
    turn_num: usize,
    card_w: u16,
    body_text_w: usize,
    in_group: bool,
    setting: theme.TimelineCategorySetting,
    visual_rows: *std.ArrayList(VisualRow),
    has_active_shimmer: *bool,
) !void {
    const outer: state_mod.FoldRail = if (in_group) .middle else .none;
    const t_stats = summarizeActivityRange(lines_slice[li..run_end], segs, tail_pending_seg, now_ms);
    const think_fk = makeFoldKey(3, li);
    const default_folded_think = !state.effectiveDefaultExpanded(setting.details);
    const folded_think = state.fold_overrides.get(think_fk) orelse default_folded_think;
    const live_thought = latestThoughtLine(
        lines_slice[li..run_end],
        if (tail_pending_seg != null) state.md.line_buf.items else "",
    );
    const raw_hdr = try formatThinkingHeader(ca, t_stats, folded_think, false, live_thought);
    const hdr_budget = if (in_group) @max(@as(usize, 8), body_text_w -| 4) else body_text_w;
    const hdr = try truncateUtf8ToWidth(ca, raw_hdr, hdr_budget);
    if (t_stats.any_think_active) has_active_shimmer.* = true;
    const hdr_idx = visual_rows.items.len;
    try visual_rows.append(ca, .{
        .vkind = .thinking_header,
        .turn_num = turn_num,
        .is_active = t_stats.any_think_active,
        .fold_key = think_fk,
        .fold_is_folded = folded_think,
        .in_group = in_group,
        .outer_rail = outer,
        .text = hdr,
    });
    const think_w: usize = if (in_group) @max(@as(usize, 8), @as(usize, card_w) -| 9) else @max(@as(usize, 8), @as(usize, card_w) -| 5);
    const delegate_tail = (tail_pending_seg != null);
    var body_rows: usize = 0;
    if (!folded_think) {
        for (lines_slice[li..run_end]) |tln| {
            const t_owned = try ca.dupe(u8, tln.text);
            const wrapped = try wrapTextToWidth(ca, t_owned, think_w);
            for (wrapped) |chunk| {
                try visual_rows.append(ca, .{
                    .vkind = .thinking_line,
                    .turn_num = turn_num,
                    .fold_rail = .middle,
                    .in_group = in_group,
                    .outer_rail = outer,
                    .text = chunk,
                });
                body_rows += 1;
            }
        }
        if (!delegate_tail) {
            if (body_rows > 6) {
                try visual_rows.append(ca, .{
                    .vkind = .thinking_line,
                    .turn_num = turn_num,
                    .fold_key = think_fk,
                    .fold_is_folded = false,
                    .fold_rail = .footer,
                    .in_group = in_group,
                    .outer_rail = outer,
                    .no_focus = true,
                    .text = "▴ collapse thinking",
                });
            }
        }
        if (visual_rows.items.len > hdr_idx + 1) {
            visual_rows.items[hdr_idx].fold_rail = .top;
            if (visual_rows.items[visual_rows.items.len - 1].fold_rail == .middle) {
                visual_rows.items[visual_rows.items.len - 1].fold_rail = .bottom;
            }
        }
    }
    if (t_stats.any_think_active or delegate_tail) {
        const active_elapsed_ms: u64 = if (state.md.activeThinkingElapsedMs()) |ms|
            @intCast(@max(@as(i64, 0), ms))
        else
            0;
        state.row_cache.active_thinking.kind = .standalone;
        state.row_cache.active_thinking.fold_is_folded = folded_think;
        state.row_cache.active_thinking.in_group = in_group;
        state.row_cache.active_thinking.outer_rail = outer;
        state.row_cache.active_thinking.think_fk = think_fk;
        state.row_cache.active_thinking.turn_num = turn_num;
        state.row_cache.active_thinking.think_w = think_w;
        state.row_cache.active_thinking.hdr_budget = hdr_budget;
        state.row_cache.active_thinking.base_dur_ms = t_stats.think_dur_ms -| active_elapsed_ms;
        state.row_cache.active_thinking.last_committed_thought_li = lastNonEmptyThinkingIdx(lines_slice, li, run_end);
        state.row_cache.active_thinking.committed_body_rows = body_rows;
        state.row_cache.active_thinking.tail_open = !folded_think and delegate_tail;
    }
}

fn emitToolItem(
    l0: std.mem.Allocator,
    ca: std.mem.Allocator,
    state: *TuiAppState,
    ws_abs: []const u8,
    lines_slice: []const RenderedLine,
    li: usize,
    out_end: usize,
    turn_num: usize,
    card_w: u16,
    in_group: bool,
    setting: theme.TimelineCategorySetting,
    visual_rows: *std.ArrayList(VisualRow),
    has_active_shimmer: *bool,
) !void {
    const ln = &lines_slice[li];
    const outer: state_mod.FoldRail = if (in_group) .middle else .none;
    const out_count = out_end - (li + 1);
    const st_lvl: u8 = switch (ln.kind) {
        .tool_running => 0,
        .tool_ok => 1,
        else => 2,
    };
    if (st_lvl == 0) has_active_shimmer.* = true;
    const tool_fk = makeFoldKey(4, li);
    const default_expanded = state.effectiveDefaultExpanded(setting.details);
    const default_tool_folded = !default_expanded;
    const tool_folded = state.fold_overrides.get(tool_fk) orelse default_tool_folded;
    const expand_outputs = !tool_folded;
    const hdr_text = try formatToolRowText(ca, ln);
    const child_level: u8 = if (ln.cancelled) 3 else st_lvl;
    const hdr_idx = visual_rows.items.len;
    try visual_rows.append(ca, .{
        .vkind = .tool_header,
        .turn_num = turn_num,
        .level = child_level,
        .is_active = (st_lvl == 0),
        .fold_key = if (st_lvl != 0 and (out_count > 0 or ln.display_json.len > 0)) tool_fk else null,
        .fold_is_folded = tool_folded,
        .in_group = in_group,
        .outer_rail = outer,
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
        shown_display = try appendDisplayRows(ca, visual_rows, ln.display_json, turn_num, child_level, in_group);
    }
    if (expand_outputs and out_count > 0 and !shown_display) {
        const all_fk = makeFoldKey(5, li);
        const show_all = (state.fold_overrides.get(all_fk) == false);
        const total_out: usize = @max(@as(usize, ln.output_total), out_count);
        const cap: usize = if (show_all) out_count else @min(out_count, Layout.tool_output_cap_lines);
        const from_tail = isShellToolName(ln.text);
        const first = if (from_tail) li + 1 + (out_count - cap) else li + 1;
        const hidden: usize = total_out - cap;
        const out_w: usize = if (in_group) @max(@as(usize, 8), @as(usize, card_w) -| 9) else @max(@as(usize, 8), @as(usize, card_w) -| 5);
        if (hidden > 0 and from_tail) {
            try visual_rows.append(ca, .{
                .vkind = .tool_output,
                .turn_num = turn_num,
                .level = child_level,
                .fold_key = if (hidden > 0 and out_count > cap) all_fk else null,
                .fold_is_folded = true,
                .fold_rail = .middle,
                .in_group = in_group,
                .outer_rail = outer,
                .text = try ca.print("… {d} more {s} above{s}", .{ hidden, if (hidden == 1) "line" else "lines", if (out_count > cap) " · Enter: show all" else "" }),
            });
        }
        for (lines_slice[first .. first + cap]) |oln| {
            const o_owned = try ca.dupe(u8, oln.text);
            const wrapped = try wrapTextToWidth(ca, o_owned, out_w);
            for (wrapped) |chunk| {
                const olinks = try detectLinksInTextCached(l0, ca, state.io_opt, ws_abs, chunk, &state.path_exists_cache);
                try visual_rows.append(ca, .{
                    .vkind = .tool_output,
                    .turn_num = turn_num,
                    .level = child_level,
                    .fold_rail = .middle,
                    .in_group = in_group,
                    .outer_rail = outer,
                    .text = chunk,
                    .links = olinks,
                });
            }
        }
        if (hidden > 0 and !from_tail) {
            try visual_rows.append(ca, .{
                .vkind = .tool_output,
                .turn_num = turn_num,
                .level = child_level,
                .fold_key = if (out_count > cap) all_fk else null,
                .fold_is_folded = true,
                .fold_rail = .middle,
                .in_group = in_group,
                .outer_rail = outer,
                .text = try ca.print("… {d} more {s}{s}", .{ hidden, if (hidden == 1) "line" else "lines", if (out_count > cap) " · Enter: show all" else "" }),
            });
        } else if (show_all and out_count > Layout.tool_output_cap_lines) {
            try visual_rows.append(ca, .{
                .vkind = .tool_output,
                .turn_num = turn_num,
                .level = child_level,
                .fold_key = all_fk,
                .fold_is_folded = false,
                .fold_rail = .footer,
                .in_group = in_group,
                .outer_rail = outer,
                .text = "▴ show less",
            });
        } else if (cap > 6) {
            try visual_rows.append(ca, .{
                .vkind = .tool_output,
                .turn_num = turn_num,
                .level = child_level,
                .fold_key = tool_fk,
                .fold_is_folded = false,
                .fold_rail = .footer,
                .in_group = in_group,
                .outer_rail = outer,
                .no_focus = true,
                .text = "▴ collapse",
            });
        }
    }
    if (visual_rows.items.len > hdr_idx + 1) {
        visual_rows.items[hdr_idx].fold_rail = .top;
        if (visual_rows.items[visual_rows.items.len - 1].fold_rail == .middle) {
            visual_rows.items[visual_rows.items.len - 1].fold_rail = .bottom;
        }
    }
}

fn appendTurnChangedFilesRow(
    ca: std.mem.Allocator,
    turn_lines: []const RenderedLine,
    turn_num: usize,
    visual_rows: *std.ArrayList(VisualRow),
) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    var add_sum: u32 = 0;
    var rem_sum: u32 = 0;
    for (turn_lines) |ln| {
        if ((ln.kind == .tool_ok or ln.kind == .tool_err) and toolCategory(ln.text) == .edit and ln.tool_target.len > 0) {
            var seen = false;
            for (paths.items) |p| {
                if (std.mem.eql(u8, p, ln.tool_target)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try paths.append(ca, ln.tool_target);
            add_sum += ln.diff_added orelse 0;
            rem_sum += ln.diff_removed orelse 0;
        }
    }
    if (paths.items.len == 0) return;

    var w: std.Io.Writer.Allocating = .init(ca);
    errdefer w.deinit();
    try w.writer.print("{d} {s} changed · ", .{ paths.items.len, if (paths.items.len == 1) "file" else "files" });
    const shown_n = @min(paths.items.len, 3);
    for (paths.items[0..shown_n], 0..) |p, idx| {
        if (idx > 0) try w.writer.writeAll(", ");
        try w.writer.writeAll(p);
    }
    if (paths.items.len > 3) {
        try w.writer.print(" +{d} more", .{paths.items.len - 3});
    }
    if (add_sum > 0 or rem_sum > 0) {
        try w.writer.print(" (+{d} −{d})", .{ add_sum, rem_sum });
    }
    try visual_rows.append(ca, .{
        .vkind = .turn_files,
        .turn_num = turn_num,
        .text = try w.toOwnedSlice(),
    });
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

const TurnSlice = struct {
    turn_num: usize,
    start_li: usize,
    end_li: usize,
    user_end_li: usize,
    prompt_snippet: []const u8,
};

fn appendTurnRows(
    l0: std.mem.Allocator,
    ca: std.mem.Allocator,
    state: *TuiAppState,
    t: TurnSlice,
    total_turns: usize,
    has_pending_thinking: bool,
    now_ms: i64,
    ws_abs: []const u8,
    prose_w: usize,
    body_text_w: usize,
    card_w: u16,
    lines_slice: []const RenderedLine,
    segs: []const md_mod.ThinkingSegment,
    turn_meta: []TurnVisualMeta,
    visual_rows: *std.ArrayList(VisualRow),
    has_active_shimmer: *bool,
    consumed_pending_thinking: *bool,
    last_turn_folded: *bool,
) !void {
    const turn_fk = makeFoldKey(1, t.turn_num);
    const default_turn_folded: bool = if (t.turn_num == 0) false else switch (state.effectiveTurnFold()) {
        .off => false,
        .auto => t.turn_num + Layout.auto_fold_keep_recent_turns <= total_turns,
        .all => t.turn_num < total_turns,
    };
    const is_folded: bool = if (t.turn_num == 0) false else (state.fold_overrides.get(turn_fk) orelse default_turn_folded);
    if (t.turn_num == total_turns and t.turn_num > 0) last_turn_folded.* = is_folded;
    const snip_owned = if (t.prompt_snippet.len > 0) try ca.dupe(u8, t.prompt_snippet) else "";
    turn_meta[t.turn_num] = .{
        .first_row = visual_rows.items.len,
        .has_rows = true,
        .prompt_snippet = snip_owned,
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
        const short_p = try truncateUtf8ToWidth(ca, if (snip_owned.len > 0) snip_owned else "(prompt)", max_snip_cols);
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
        return;
    }

    var li: usize = t.start_li;
    var active_code_line_no: u32 = 0;
    var active_code_gutter_w: u8 = 2;
    while (li < t.end_li) {
        const ln = &lines_slice[li];

        // OpenCode-aligned activity placement & grouping: separate | grouped | hidden
        if (ln.kind == .thinking or ln.kind == .tool_running or ln.kind == .tool_ok or ln.kind == .tool_err) {
            const sp0 = nextActivityItemEnd(lines_slice, li, t.end_li);
            const pend_active0 = has_pending_thinking and t.turn_num == total_turns and sp0.end_li == lines_slice.len;
            const res0 = resolveActivityPlacement(state, lines_slice, li, sp0, pend_active0);

            if (res0.placement == .hidden) {
                if (pend_active0) consumed_pending_thinking.* = true;
                li = sp0.end_li;
                continue;
            }

            if (res0.placement == .separate) {
                if (sp0.is_think) {
                    const tail_seg: ?usize = if (pend_active0) blk: {
                        consumed_pending_thinking.* = true;
                        break :blk state.md.active_thinking_seg;
                    } else null;
                    try emitThinkingItem(ca, state, segs, now_ms, lines_slice, li, sp0.end_li, tail_seg, t.turn_num, card_w, body_text_w, false, res0.setting, visual_rows, has_active_shimmer);
                    if (sp0.end_li < t.end_li) {
                        const nxt = lines_slice[sp0.end_li];
                        if ((nxt.kind != .paragraph or nxt.text.len > 0) and nxt.kind != .tool_running and nxt.kind != .tool_ok and nxt.kind != .tool_err) {
                            try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                        }
                    }
                } else {
                    try emitToolItem(l0, ca, state, ws_abs, lines_slice, li, sp0.end_li, t.turn_num, card_w, false, res0.setting, visual_rows, has_active_shimmer);
                    if (sp0.end_li < t.end_li) {
                        const nxt = lines_slice[sp0.end_li];
                        if (nxt.kind != .tool_running and nxt.kind != .tool_ok and nxt.kind != .tool_err and !(nxt.kind == .paragraph and nxt.text.len == 0)) {
                            try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                        }
                    }
                }
                li = sp0.end_li;
                continue;
            }

            // Grouped placement: scan contiguous grouped (or hidden skipped) activity run
            var grouped_count: usize = 0;
            var scan_end: usize = li;
            var scan_li: usize = li;
            while (scan_li < t.end_li) {
                const lk = lines_slice[scan_li].kind;
                if (lk != .thinking and lk != .tool_running and lk != .tool_ok and lk != .tool_err) break;
                const sp = nextActivityItemEnd(lines_slice, scan_li, t.end_li);
                const pa = has_pending_thinking and t.turn_num == total_turns and sp.end_li == lines_slice.len;
                const res = resolveActivityPlacement(state, lines_slice, scan_li, sp, pa);
                if (res.placement == .separate) break;
                if (res.placement == .grouped) grouped_count += 1;
                scan_end = sp.end_li;
                scan_li = sp.end_li;
            }

            if (grouped_count <= 1) {
                // Single-item grouped run behaves cleanly as standalone 1-click item
                if (sp0.is_think) {
                    const tail_seg: ?usize = if (pend_active0) blk: {
                        consumed_pending_thinking.* = true;
                        break :blk state.md.active_thinking_seg;
                    } else null;
                    try emitThinkingItem(ca, state, segs, now_ms, lines_slice, li, sp0.end_li, tail_seg, t.turn_num, card_w, body_text_w, false, res0.setting, visual_rows, has_active_shimmer);
                } else {
                    try emitToolItem(l0, ca, state, ws_abs, lines_slice, li, sp0.end_li, t.turn_num, card_w, false, res0.setting, visual_rows, has_active_shimmer);
                }
                if (scan_end < t.end_li) {
                    const nxt = lines_slice[scan_end];
                    if ((nxt.kind != .paragraph or nxt.text.len > 0) and nxt.kind != .tool_running and nxt.kind != .tool_ok and nxt.kind != .tool_err) {
                        try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                    }
                }
                li = scan_end;
                continue;
            }

            // Multi-item OpenCode activity group ("▸ Used N Cat1, Cat2 · dur")
            var cats: [7][]const u8 = undefined;
            var cat_n: usize = 0;
            var any_active = false;
            var err_count: usize = 0;
            var only_thinking = true;
            var total_dur_ms: u64 = 0;
            var latest_tool_name: []const u8 = "";
            var latest_tool_target: []const u8 = "";

            var cur_i = li;
            while (cur_i < scan_end) {
                const sp = nextActivityItemEnd(lines_slice, cur_i, scan_end);
                const pa = has_pending_thinking and t.turn_num == total_turns and sp.end_li == lines_slice.len;
                const res = resolveActivityPlacement(state, lines_slice, cur_i, sp, pa);
                if (res.placement != .hidden) {
                    if (sp.is_think) {
                        const tseg: ?usize = if (pa) state.md.active_thinking_seg else null;
                        const ts = summarizeActivityRange(lines_slice[cur_i..sp.end_li], segs, tseg, now_ms);
                        if (ts.any_think_active) any_active = true;
                        total_dur_ms += ts.think_dur_ms;
                        appendUniqueCat(&cats, &cat_n, "Thought");
                    } else {
                        only_thinking = false;
                        const tln = &lines_slice[cur_i];
                        if (tln.kind == .tool_running) any_active = true;
                        if (tln.kind == .tool_err) err_count += 1;
                        if (tln.duration_ms) |d| total_dur_ms += d;
                        if (tln.kind == .tool_running or latest_tool_name.len == 0 or (!any_active)) {
                            latest_tool_name = tln.text;
                            latest_tool_target = tln.tool_target;
                        }
                        appendUniqueCat(&cats, &cat_n, activityDisplayCategoryName(tln));
                    }
                }
                cur_i = sp.end_li;
            }

            if (any_active) {
                has_active_shimmer.* = true;
                if (only_thinking) {
                    const active_elapsed_ms: u64 = if (state.md.activeThinkingElapsedMs()) |ms|
                        @intCast(@max(@as(i64, 0), ms))
                    else
                        0;
                    state.row_cache.active_thinking.grouped_header_active = true;
                    state.row_cache.active_thinking.grouped_steps = grouped_count;
                    state.row_cache.active_thinking.grouped_base_dur_ms = total_dur_ms -| active_elapsed_ms;
                    state.row_cache.active_thinking.grouped_hdr_budget = body_text_w;
                }
            }
            const group_fk = makeFoldKey(2, li);
            const group_folded = state.fold_overrides.get(group_fk) orelse (state.global_detail_fold != .expanded);
            const raw_grp_hdr: []const u8 = if (any_active) blk: {
                if (only_thinking) {
                    var dbuf: [32]u8 = undefined;
                    break :blk try ca.print("◐ Thinking · {s} · {d} steps", .{ theme.formatDurationCompact(&dbuf, total_dur_ms), grouped_count });
                } else if (latest_tool_target.len > 0) {
                    break :blk try ca.print("◐ {s} {s} · {d} steps", .{ latest_tool_name, latest_tool_target, grouped_count });
                } else {
                    break :blk try ca.print("◐ {s} · {d} steps", .{ latest_tool_name, grouped_count });
                }
            } else blk: {
                var gw: std.Io.Writer.Allocating = .init(ca);
                try gw.writer.print("{s} Used {d} ", .{ if (group_folded) "▸" else "▾", grouped_count });
                for (cats[0..cat_n], 0..) |cn, ci| {
                    if (ci > 0) try gw.writer.writeAll(", ");
                    try gw.writer.writeAll(cn);
                }
                if (total_dur_ms > 0) {
                    var dbuf: [32]u8 = undefined;
                    try gw.writer.print(" · {s}", .{theme.formatDurationCompact(&dbuf, total_dur_ms)});
                }
                if (err_count > 0) {
                    try gw.writer.print(" · {d} failed", .{err_count});
                }
                break :blk try gw.toOwnedSlice();
            };
            const grp_hdr = try truncateUtf8ToWidth(ca, raw_grp_hdr, body_text_w);
            const grp_hdr_idx = visual_rows.items.len;
            try visual_rows.append(ca, .{
                .vkind = .activity_summary,
                .turn_num = t.turn_num,
                .level = if (err_count > 0) 2 else if (any_active) 0 else 1,
                .is_active = any_active,
                .fold_key = group_fk,
                .fold_is_folded = group_folded,
                .text = grp_hdr,
            });

            if (!group_folded) {
                var emit_i = li;
                while (emit_i < scan_end) {
                    const sp = nextActivityItemEnd(lines_slice, emit_i, scan_end);
                    const pa = has_pending_thinking and t.turn_num == total_turns and sp.end_li == lines_slice.len;
                    const res = resolveActivityPlacement(state, lines_slice, emit_i, sp, pa);
                    if (res.placement != .hidden) {
                        if (sp.is_think) {
                            const tseg: ?usize = if (pa) blk: {
                                consumed_pending_thinking.* = true;
                                break :blk state.md.active_thinking_seg;
                            } else null;
                            try emitThinkingItem(ca, state, segs, now_ms, lines_slice, emit_i, sp.end_li, tseg, t.turn_num, card_w, body_text_w, true, res.setting, visual_rows, has_active_shimmer);
                        } else {
                            try emitToolItem(l0, ca, state, ws_abs, lines_slice, emit_i, sp.end_li, t.turn_num, card_w, true, res.setting, visual_rows, has_active_shimmer);
                        }
                    } else if (pa) {
                        consumed_pending_thinking.* = true;
                    }
                    emit_i = sp.end_li;
                }
                if (visual_rows.items.len > grp_hdr_idx + 1) {
                    visual_rows.items[grp_hdr_idx].fold_rail = .top;
                    visual_rows.items[visual_rows.items.len - 1].outer_rail = .bottom;
                }
            } else {
                // Check if pending thinking fell inside folded group
                if (has_pending_thinking and t.turn_num == total_turns and scan_end == lines_slice.len) {
                    consumed_pending_thinking.* = true;
                }
            }

            if (scan_end < t.end_li) {
                const nxt = lines_slice[scan_end];
                if ((nxt.kind != .paragraph or nxt.text.len > 0) and nxt.kind != .tool_running and nxt.kind != .tool_ok and nxt.kind != .tool_err) {
                    try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                }
            }
            li = scan_end;
            continue;
        }

        // Group B: contiguous .table_row block -> aligned Unicode table with full inline Markdown
        if (ln.kind == .table_row) {
            var run_end = li + 1;
            while (run_end < t.end_li and lines_slice[run_end].kind == .table_row) : (run_end += 1) {}
            const tbl_rows = try formatAlignedTableVisualsCached(l0, ca, state.io_opt, ws_abs, lines_slice[li..run_end], body_text_w, &state.path_exists_cache);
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
                var u_rows: std.ArrayList(VisualRow) = .empty;
                var u_li = li;
                while (u_li < t.user_end_li and lines_slice[u_li].kind == .user_message) : (u_li += 1) {
                    const uln = lines_slice[u_li];
                    const is_first = std.mem.startsWith(u8, uln.text, "> ");
                    const raw_msg = try ca.dupe(u8, if (uln.text.len >= 2) uln.text[2..] else uln.text);
                    const u_w: usize = @max(@as(usize, 6), @as(usize, card_w) -| 4);
                    const badge_reserve: usize = if (t.turn_num > 0 and u_li == t.start_li and card_w >= 32) 12 else 0;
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
                        const ulinks = try detectLinksInTextCached(l0, ca, state.io_opt, ws_abs, chunk, &state.path_exists_cache);
                        try u_rows.append(ca, .{
                            .vkind = .user_message,
                            .turn_num = t.turn_num,
                            .fold_key = if (t.turn_num > 0 and u_li == t.start_li and ci == 0) turn_fk else null,
                            .fold_is_folded = false,
                            .prefix = if (is_first and ci == 0) "> " else "  ",
                            .text = chunk,
                            .links = ulinks,
                        });
                    }
                }

                if (state.timeline_prefs.fold_long_messages and u_rows.items.len > Layout.user_msg_fold_lines) {
                    const msg_fk = makeFoldKey(6, li);
                    const msg_folded = state.fold_overrides.get(msg_fk) orelse true;
                    const shown_cnt = if (msg_folded) Layout.user_msg_fold_lines else u_rows.items.len;
                    for (u_rows.items[0..shown_cnt]) |ur| try visual_rows.append(ca, ur);
                    const extra = u_rows.items.len - Layout.user_msg_fold_lines;
                    try visual_rows.append(ca, .{
                        .vkind = .user_message,
                        .turn_num = t.turn_num,
                        .fold_key = msg_fk,
                        .fold_is_folded = msg_folded,
                        .no_focus = true,
                        .prefix = "  ",
                        .text = if (msg_folded)
                            try ca.print("▸ Read more (+{d} lines)", .{extra})
                        else
                            "▴ Show less",
                    });
                } else {
                    for (u_rows.items) |ur| try visual_rows.append(ca, ur);
                }
                li = u_li;
                continue;
            },
            .tool_running, .tool_ok, .tool_err => unreachable,
            .tool_output => {
                if (state.view_mode != .compact) {
                    const out_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| 5);
                    const t_owned = try ca.dupe(u8, ln.text);
                    const wrapped = try wrapTextToWidth(ca, t_owned, out_w);
                    for (wrapped) |chunk| {
                        const olinks = try detectLinksInTextCached(l0, ca, state.io_opt, ws_abs, chunk, &state.path_exists_cache);
                        try visual_rows.append(ca, .{ .vkind = .tool_output, .turn_num = t.turn_num, .fold_rail = .middle, .text = chunk, .links = olinks });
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
                const emit_rows = if (!state.timeline_prefs.wrap_code and wrows.len > 1) wrows[0..1] else wrows;
                for (emit_rows, 0..) |crow, wi| {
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
                const spans = try enrichSpansWithAutoLinksCached(l0, ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, h_owned), &state.path_exists_cache);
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
                const spans = try enrichSpansWithAutoLinksCached(l0, ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, bq_owned), &state.path_exists_cache);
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
                const spans = try enrichSpansWithAutoLinksCached(l0, ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, split_res.body), &state.path_exists_cache);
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
                    const spans = try enrichSpansWithAutoLinksCached(l0, ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, p_owned), &state.path_exists_cache);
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

    if (state.timeline_prefs.changed_files and t.turn_num > 0 and t.end_li > t.user_end_li) {
        try appendTurnChangedFilesRow(ca, lines_slice[t.user_end_li..t.end_li], t.turn_num, visual_rows);
    }
}

pub fn rebuildVisualRowCache(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    cache_key: VisualRowCacheKey,
    body_text_w: usize,
    card_w: u16,
) !void {
    state.row_cache.active_thinking = .{};

    const now_ms = state.md.currentMs();
    const ws_abs = state.workspaceAbs();
    const prose_w = @min(body_text_w, prose_max_cols);
    const lines_slice = state.md.lines.items;
    const segs = state.md.thinking_segments.items;

    var turns: std.ArrayList(TurnSlice) = .empty;
    defer turns.deinit(l0);
    var total_turns: usize = 0;
    {
        var scan: usize = 0;
        while (scan < lines_slice.len and lines_slice[scan].kind != .user_message) : (scan += 1) {}
        if (scan > 0) {
            try turns.append(l0, .{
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
            try turns.append(l0, .{
                .turn_num = total_turns,
                .start_li = scan,
                .end_li = t_end,
                .user_end_li = u_end,
                .prompt_snippet = raw_snippet,
            });
            scan = t_end;
        }
    }

    const eff_fold = state.effectiveTurnFold();
    var dummy_consumed = false;
    var dummy_last_folded = false;
    if (turns.items.len > 1) {
        const last_start_li = turns.items[turns.items.len - 1].start_li;
        const pkey: state_mod.PrefixRowCacheKey = .{
            .prefix_end_li = last_start_li,
            .total_turns = total_turns,
            .prefix_generation = state.md.prefix_generation,
            .card_w = card_w,
            .body_text_w = body_text_w,
            .view_mode = state.view_mode,
            .details_expanded = state.details_expanded,
            .global_detail_fold = state.global_detail_fold,
            .effective_turn_fold = eff_fold,
            .fold_override_gen = state.fold_override_gen,
            .timeline_prefs_gen = state.timeline_prefs_gen,
            .path_generation = state.path_generation,
            .valid = true,
        };
        if (state.row_cache.prefix_key.matches(pkey)) {
            state.row_cache.prefix_hits += 1;
        } else {
            if (state.row_cache.prefix_arena == null) {
                state.row_cache.prefix_arena = std.heap.ArenaAllocator.init(l0);
            } else {
                _ = state.row_cache.prefix_arena.?.reset(.retain_capacity);
            }
            const pa = state.row_cache.prefix_arena.?.allocator();
            var p_rows: std.ArrayList(VisualRow) = .empty;
            var p_shimmer = false;
            const p_meta = try pa.alloc(TurnVisualMeta, total_turns + 1);
            @memset(p_meta, TurnVisualMeta{});
            for (turns.items[0 .. turns.items.len - 1]) |pt| {
                try appendTurnRows(
                    l0,
                    pa,
                    state,
                    pt,
                    total_turns,
                    false,
                    now_ms,
                    ws_abs,
                    prose_w,
                    body_text_w,
                    card_w,
                    lines_slice,
                    segs,
                    p_meta,
                    &p_rows,
                    &p_shimmer,
                    &dummy_consumed,
                    &dummy_last_folded,
                );
            }
            state.row_cache.prefix_rows = p_rows.items;
            state.row_cache.prefix_turn_meta = p_meta;
            state.row_cache.prefix_has_active_shimmer = p_shimmer;
            state.row_cache.prefix_key = pkey;
        }
    } else {
        state.row_cache.prefix_rows = &.{};
        state.row_cache.prefix_turn_meta = &.{};
        state.row_cache.prefix_has_active_shimmer = false;
        state.row_cache.prefix_key.valid = false;
    }

    if (state.row_cache.arena == null) {
        state.row_cache.arena = std.heap.ArenaAllocator.init(l0);
    } else {
        _ = state.row_cache.arena.?.reset(.retain_capacity);
    }
    var ca_counter = mem_mod.CountingAllocator.init(state.row_cache.arena.?.allocator());
    const ca = ca_counter.allocator();

    var visual_rows: std.ArrayList(VisualRow) = .empty;
    var has_active_shimmer = state.row_cache.prefix_has_active_shimmer;
    const turn_meta = try ca.alloc(TurnVisualMeta, total_turns + 1);
    if (state.row_cache.prefix_turn_meta.len == turn_meta.len) {
        @memcpy(turn_meta, state.row_cache.prefix_turn_meta);
    } else {
        @memset(turn_meta, TurnVisualMeta{});
    }
    if (state.row_cache.prefix_rows.len > 0) {
        try visual_rows.appendSlice(ca, state.row_cache.prefix_rows);
    }

    var consumed_pending_thinking = false;
    const has_pending_thinking = state.md.in_thinking and (state.md.line_buf.items.len > 0 or state.md.active_thinking_seg != null);
    var last_turn_folded = false;

    if (turns.items.len > 0) {
        const last_t = turns.items[turns.items.len - 1];
        try appendTurnRows(
            l0,
            ca,
            state,
            last_t,
            total_turns,
            has_pending_thinking,
            now_ms,
            ws_abs,
            prose_w,
            body_text_w,
            card_w,
            lines_slice,
            segs,
            turn_meta,
            &visual_rows,
            &has_active_shimmer,
            &consumed_pending_thinking,
            &last_turn_folded,
        );
    }

    // Pending thinking preview when in active thinking block (live duration/body uses O(1) tail & render)
    if (has_pending_thinking and !consumed_pending_thinking and !last_turn_folded) {
        const raw_p = state.md.line_buf.items;
        var p_stats: ActivityRunStats = .{};
        if (state.md.active_thinking_seg) |psi| {
            if (psi < segs.len) accumulateThinkingSeg(&p_stats, segs[psi], now_ms);
        }
        const is_act = p_stats.any_think_active or state.md.in_thinking;
        if (is_act) has_active_shimmer = true;
        const pend_think_fk = makeFoldKey(3, lines_slice.len);
        const folded_think = state.fold_overrides.get(pend_think_fk) orelse !state.effectiveDefaultExpanded(state.timeline_prefs.detail.thinking.details);
        const hdr = try truncateUtf8ToWidth(ca, try formatThinkingHeader(ca, p_stats, folded_think, true, std.mem.trim(u8, raw_p, " \t\r\n")), body_text_w);
        try visual_rows.append(ca, .{
            .vkind = .thinking_header,
            .turn_num = total_turns,
            .is_active = is_act,
            .fold_key = pend_think_fk,
            .fold_is_folded = folded_think,
            .text = hdr,
        });
        const active_elapsed_ms: u64 = if (state.md.activeThinkingElapsedMs()) |ms|
            @intCast(@max(@as(i64, 0), ms))
        else
            0;
        state.row_cache.active_thinking.kind = .standalone;
        state.row_cache.active_thinking.fold_is_folded = folded_think;
        state.row_cache.active_thinking.in_group = false;
        state.row_cache.active_thinking.outer_rail = .none;
        state.row_cache.active_thinking.think_fk = pend_think_fk;
        state.row_cache.active_thinking.turn_num = total_turns;
        state.row_cache.active_thinking.think_w = @max(@as(usize, 8), @as(usize, card_w) -| 5);
        state.row_cache.active_thinking.hdr_budget = body_text_w;
        state.row_cache.active_thinking.base_dur_ms = p_stats.think_dur_ms -| active_elapsed_ms;
        state.row_cache.active_thinking.last_committed_thought_li = null;
        state.row_cache.active_thinking.committed_body_rows = 0;
        state.row_cache.active_thinking.tail_open = !folded_think;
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
    if (pend_kind == .thinking) {
        const at = state.row_cache.active_thinking;
        if (at.tail_open and !state.row_cache.last_turn_folded) {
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
            var tail_list: std.ArrayList(VisualRow) = .empty;
            const outer: state_mod.FoldRail = if (at.in_group) .middle else .none;
            var tail_body_rows: usize = 0;
            if (state.md.line_buf.items.len > 0) {
                const pend_owned = try ta.dupe(u8, state.md.line_buf.items);
                const wrapped_p = try wrapTextToWidth(ta, pend_owned, at.think_w);
                for (wrapped_p) |chunk| {
                    try tail_list.append(ta, .{
                        .vkind = .thinking_line,
                        .turn_num = at.turn_num,
                        .fold_rail = .middle,
                        .in_group = at.in_group,
                        .outer_rail = outer,
                        .text = chunk,
                    });
                    tail_body_rows += 1;
                }
            }
            if (at.committed_body_rows + tail_body_rows > 6) {
                try tail_list.append(ta, .{
                    .vkind = .thinking_line,
                    .turn_num = at.turn_num,
                    .fold_key = at.think_fk,
                    .fold_is_folded = false,
                    .fold_rail = .footer,
                    .in_group = at.in_group,
                    .outer_rail = outer,
                    .no_focus = true,
                    .text = "▴ collapse thinking",
                });
            } else if (tail_list.items.len > 0) {
                tail_list.items[tail_list.items.len - 1].fold_rail = .bottom;
            }
            if (at.in_group and tail_list.items.len > 0) {
                tail_list.items[tail_list.items.len - 1].outer_rail = .bottom;
            }
            state.row_cache.tail_rows = tail_list.items;
            state.row_cache.tail_generation = state.md.content_generation;
            state.row_cache.tail_body_w = body_text_w;
            state.row_cache.tail_card_w = card_w;
            state.row_cache.tail_working_tenth = null;
            state.row_cache.tail_valid = true;
            return;
        }
        state.row_cache.tail_rows = &.{};
        state.row_cache.tail_working_tenth = null;
        state.row_cache.tail_valid = false;
        return;
    }

    if (state.md.line_buf.items.len == 0 or state.row_cache.last_turn_folded) {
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
            const emit_rows = if (!state.timeline_prefs.wrap_code and wrows.len > 1) wrows[0..1] else wrows;
            for (emit_rows, 0..) |crow, wi| {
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

/// Ctrl+O: 3-state global fold toggle (inherit -> expanded -> collapsed -> inherit), preserving manual overrides.
pub fn toggleLatestActivity(l0: std.mem.Allocator, state: *TuiAppState) !bool {
    _ = l0;
    const next_fold: state_mod.GlobalDetailFold = switch (state.global_detail_fold) {
        .inherit => .expanded,
        .expanded => .collapsed,
        .collapsed => .inherit,
    };
    state.setGlobalDetailFold(next_fold);
    return true;
}
