//! tui/layout.zig — Visual row flattening cache, incremental streaming tail, table alignment, and auto-link detection.

const std = @import("std");
const mem_mod = @import("../mem.zig");
const theme = @import("theme.zig");
const md_mod = @import("markdown.zig");
const comp = @import("composer.zig");
const state_mod = @import("state.zig");
pub const diff_mod = @import("diff.zig");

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
const formatThinkingHeaderBounded = md_mod.formatThinkingHeaderBounded;
const boundDisplayWidthPrefix = md_mod.boundDisplayWidthPrefix;
const DetectedLink = state_mod.DetectedLink;
const PathExistsCache = state_mod.PathExistsCache;
const VisualRow = state_mod.VisualRow;
const VisualRowKind = state_mod.VisualRowKind;
const TurnVisualMeta = state_mod.TurnVisualMeta;
const FocusableItem = state_mod.FocusableItem;
const ScrollAnchor = state_mod.ScrollAnchor;
const VisualRowCache = state_mod.VisualRowCache;
const VisualRowCacheKey = state_mod.VisualRowCacheKey;
const TuiAppState = state_mod.TuiAppState;

/// Prose (paragraphs, lists, headings, quotes, thinking) never wraps wider than this many columns.
pub const prose_max_cols: usize = 110;

/// Starting column inside a code card row where code tokens begin (`" " + gutter + " │ "`).
pub fn codeStartCol(gutter_w: u8) u16 {
    return if (gutter_w == 0) 2 else @as(u16, gutter_w) + 4;
}

/// Shared single source of truth for code-content column budget between layout and render.
pub fn codeContentWidth(card_w: u16, gutter_w: u8) usize {
    // Leave a blank cell and a fixed closing rule even when a line fills the card.
    return @max(@as(usize, 1), @as(usize, card_w) -| codeStartCol(gutter_w) -| 2);
}

pub fn makeFoldKey(kind_tag: u8, id: usize) u64 {
    return (@as(u64, kind_tag) << 48) | (@as(u64, id) & 0x0000_FFFF_FFFF_FFFF);
}

fn lineStableId(ln: *const RenderedLine, fallback_li: usize) u64 {
    if (ln.stable_id != 0) return ln.stable_id;
    if (ln.call_id_len > 0) return std.hash.Wyhash.hash(0, ln.callIdSlice()) & 0x0000_FFFF_FFFF_FFFF;
    return @intCast(fallback_li);
}

fn segFoldKey(turn_num: usize, seg_idx: usize) u64 {
    const payload = (@as(u64, 1) << 44) | ((@as(u64, turn_num) & 0xFFFFF) << 24) | (@as(u64, seg_idx) & 0xFFFFFF);
    return (@as(u64, 3) << 48) | payload;
}

fn thinkingFoldKeys(
    lines_slice: []const RenderedLine,
    li: usize,
    run_end: usize,
    tail_pending_seg: ?usize,
    turn_num: usize,
) struct { primary: u64, seg_fallback: ?u64 } {
    const seg_opt: ?usize = if (li < run_end and lines_slice[li].thinking_seg_idx != null)
        @intCast(lines_slice[li].thinking_seg_idx.?)
    else
        tail_pending_seg;
    const seg_fk: ?u64 = if (seg_opt) |si| segFoldKey(turn_num, si) else null;
    if (li < run_end) {
        const sid = lineStableId(&lines_slice[li], li);
        return .{ .primary = makeFoldKey(3, sid), .seg_fallback = seg_fk };
    }
    if (seg_fk) |sfk| {
        return .{ .primary = sfk, .seg_fallback = null };
    }
    return .{ .primary = makeFoldKey(3, li), .seg_fallback = null };
}

fn getFoldOverrideWithFallback(state: *const TuiAppState, primary: u64, fallback: ?u64) ?bool {
    if (state.foldOverride(primary)) |v| return v;
    if (fallback) |fb| return state.foldOverride(fb);
    return null;
}

pub fn hasPathLikeExt(tok: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, tok, '.') orelse return false;
    if (dot == 0) return false;
    const ext = tok[dot..];
    return switch (ext.len) {
        2 => std.mem.eql(u8, ext, ".c") or std.mem.eql(u8, ext, ".h"),
        3 => std.mem.eql(u8, ext, ".py") or std.mem.eql(u8, ext, ".md") or
            std.mem.eql(u8, ext, ".ts") or std.mem.eql(u8, ext, ".js") or
            std.mem.eql(u8, ext, ".sh") or std.mem.eql(u8, ext, ".rs") or
            std.mem.eql(u8, ext, ".go"),
        4 => std.mem.eql(u8, ext, ".zig") or std.mem.eql(u8, ext, ".tsx") or
            std.mem.eql(u8, ext, ".jsx") or std.mem.eql(u8, ext, ".txt") or
            std.mem.eql(u8, ext, ".yml") or std.mem.eql(u8, ext, ".css"),
        5 => std.mem.eql(u8, ext, ".json") or std.mem.eql(u8, ext, ".toml") or
            std.mem.eql(u8, ext, ".yaml") or std.mem.eql(u8, ext, ".html") or
            std.mem.eql(u8, ext, ".lock") or std.mem.eql(u8, ext, ".conf"),
        else => false,
    };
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
    if (text.len < 4 or std.mem.indexOfAny(u8, text, "/.") == null) return &.{};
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
        if (e -| s < 3) continue;
        const cand = text[s..e];
        if (std.mem.indexOfAny(u8, cand, "/.") == null) continue;

        if (try resolveCandidateTokenUriCached(l0_opt, ca, io_opt, workspace_abs, cand, path_cache_opt)) |uri| {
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
    var materialized = false;
    for (spans, 0..) |sp, sp_idx| {
        if (sp.uri.len > 0 or (sp.kind != .plain and sp.kind != .code) or sp.text.len < 4 or
            std.mem.indexOfAny(u8, sp.text, "/.") == null)
        {
            if (materialized) try out.append(ca, sp);
            continue;
        }
        const detected = try detectLinksInTextCached(l0_opt, ca, io_opt, workspace_abs, sp.text, path_cache_opt);
        if (detected.len == 0) {
            if (materialized) try out.append(ca, sp);
            continue;
        }
        if (!materialized) {
            try out.ensureTotalCapacity(ca, spans.len + detected.len * 2);
            try out.appendSlice(ca, spans[0..sp_idx]);
            materialized = true;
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
    return if (materialized) out.items else @constCast(spans);
}

pub const TABLE_PAD_SPACES_ARR: [128]u8 = @splat(' ');

pub const TABLE_PAD_SPACES: []const u8 = &TABLE_PAD_SPACES_ARR;

pub const FormattedTableRow = struct {
    is_sep: bool,
    is_header: bool,
    text: []const u8 = "",
    spans: []const InlineSpan = &.{},
};

const WrappedTextRow = struct {
    text: []const u8,
    links: []const DetectedLink = &.{},
    byte_offset: usize = 0,
};

fn projectLinksForSlice(
    ca: std.mem.Allocator,
    full_text: []const u8,
    full_links: []const DetectedLink,
    chunk: []const u8,
) !struct { links: []const DetectedLink, byte_offset: usize } {
    if (chunk.len == 0 or full_text.len == 0) return .{ .links = &.{}, .byte_offset = 0 };
    const base_addr = @intFromPtr(full_text.ptr);
    const chunk_addr = @intFromPtr(chunk.ptr);
    if (chunk_addr < base_addr or chunk_addr > base_addr + full_text.len) return .{ .links = &.{}, .byte_offset = 0 };
    const chunk_start = chunk_addr - base_addr;
    const chunk_end = chunk_start + chunk.len;
    if (full_links.len == 0) return .{ .links = &.{}, .byte_offset = chunk_start };
    var list: std.ArrayList(DetectedLink) = .empty;
    for (full_links) |lk| {
        const ov_start = @max(lk.byte_start, chunk_start);
        const ov_end = @min(lk.byte_end, chunk_end);
        if (ov_end > ov_start) {
            try list.append(ca, .{
                .byte_start = ov_start - chunk_start,
                .byte_end = ov_end - chunk_start,
                .uri = lk.uri,
            });
        }
    }
    return .{ .links = list.items, .byte_offset = chunk_start };
}

fn wrapTextWithLinks(
    l0: std.mem.Allocator,
    ca: std.mem.Allocator,
    io_opt: ?std.Io,
    ws_abs: []const u8,
    path_cache_opt: ?*PathExistsCache,
    text: []const u8,
    max_cols: usize,
) ![]const WrappedTextRow {
    const full_links = try detectLinksInTextCached(l0, ca, io_opt, ws_abs, text, path_cache_opt);
    const wrapped = try wrapTextToWidth(ca, text, max_cols);
    var out = try ca.alloc(WrappedTextRow, wrapped.len);
    for (wrapped, 0..) |chunk, i| {
        const proj = try projectLinksForSlice(ca, text, full_links, chunk);
        out[i] = .{ .text = chunk, .links = proj.links, .byte_offset = proj.byte_offset };
    }
    return out;
}

fn wrapSpansWithUrlBudget(ca: std.mem.Allocator, spans: []const InlineSpan, max_cols: usize) ![][]InlineSpan {
    var has_raw_url = false;
    for (spans) |sp| {
        if (sp.kind == .link_url and std.mem.eql(u8, sp.text, sp.uri)) {
            has_raw_url = true;
            break;
        }
    }
    if (!has_raw_url) return wrapSpansToWidth(ca, spans, max_cols);
    const expanded = try ca.alloc(InlineSpan, spans.len);
    for (spans, 0..) |sp, i| {
        expanded[i] = sp;
        if (sp.kind == .link_url and std.mem.eql(u8, sp.text, sp.uri)) {
            expanded[i].text = try ca.print(" ({s})", .{sp.text});
        }
    }
    return wrapSpansToWidth(ca, expanded, max_cols);
}

pub fn spansDisplayWidth(spans: []const InlineSpan) usize {
    var total: usize = 0;
    for (spans) |sp| {
        if (sp.kind == .link_url and std.mem.eql(u8, sp.text, sp.uri)) {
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
        const text = if (sp.kind == .link_url and std.mem.eql(u8, sp.text, sp.uri))
            try fa.print(" ({s})", .{sp.text})
        else
            sp.text;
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

/// Splits a Markdown table row into trimmed cell slices, respecting escaped `\|` and inline-code `` `|` `` pipes.
/// `row_text` is borrowed_in_cb; returned slices point into `row_text`.
fn splitTableCells(fa: std.mem.Allocator, row_text: []const u8) ![]const []const u8 {
    const trimmed = std.mem.trim(u8, row_text, " \t");
    if (trimmed.len == 0) return &.{};
    const s: usize = if (trimmed[0] == '|') 1 else 0;
    var e: usize = trimmed.len;
    if (e > s and trimmed[e - 1] == '|') {
        var bs_count: usize = 0;
        var k = e - 1;
        while (k > s and trimmed[k - 1] == '\\') {
            bs_count += 1;
            k -= 1;
        }
        if (bs_count % 2 == 0) e -= 1;
    }
    var cells: std.ArrayList([]const u8) = .empty;
    var cell_start: usize = s;
    var i: usize = s;
    while (i < e) {
        if (trimmed[i] == '\\' and i + 1 < e) {
            i += 2;
            continue;
        }
        if (trimmed[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, trimmed[0..e], i + 1, '`')) |c_end| {
                i = c_end + 1;
                continue;
            }
        }
        if (trimmed[i] == '|') {
            try cells.append(fa, std.mem.trim(u8, trimmed[cell_start..i], " \t"));
            i += 1;
            cell_start = i;
            continue;
        }
        i += 1;
    }
    try cells.append(fa, std.mem.trim(u8, trimmed[cell_start..e], " \t"));
    return cells.toOwnedSlice(fa);
}

pub fn formatAlignedTableVisuals(
    fa: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    lines: []const RenderedLine,
    max_width: usize,
) ![]const FormattedTableRow {
    return formatAlignedTableVisualsCached(null, fa, io_opt, workspace_abs, lines, max_width, null, .{});
}

const TableOptions = struct {
    workbench: bool = false,
    capture: ?*state_mod.TableGeometry = null,
    preview: ?state_mod.TableGeometry = null,
};

fn formatAlignedTableVisualsCached(
    l0_opt: ?std.mem.Allocator,
    fa: std.mem.Allocator,
    io_opt: ?std.Io,
    workspace_abs: []const u8,
    lines: []const RenderedLine,
    max_width: usize,
    path_cache_opt: ?*PathExistsCache,
    opts: TableOptions,
) ![]const FormattedTableRow {
    var col_widths: std.ArrayList(usize) = .empty;
    const seed = opts.preview orelse state_mod.TableGeometry{};
    try col_widths.appendSlice(fa, seed.widths);
    var num_cols: usize = seed.widths.len;

    const ParsedRow = struct {
        is_sep: bool,
        cell_spans: []const []const InlineSpan = &.{},
        raw_text: []const u8 = "",
    };
    var parsed_rows = try fa.alloc(ParsedRow, lines.len);
    var alignment = seed.alignment;

    // 1. Parse inline Markdown inside every cell and measure rendered column widths (unlimited columns)
    for (lines, 0..) |ln, r_idx| {
        if (isMarkdownTableSeparator(ln.text)) {
            if (alignment.len == 0) alignment = try splitTableCells(fa, try fa.dupe(u8, ln.text));
            parsed_rows[r_idx] = .{ .is_sep = true, .raw_text = ln.text };
            continue;
        }
        const owned_row = try fa.dupe(u8, ln.text);
        const raw_cells = try splitTableCells(fa, owned_row);
        const row_cells = try fa.alloc([]const InlineSpan, raw_cells.len);
        for (raw_cells, 0..) |cell, ci| {
            const inline_spans = if (opts.preview != null) try md_mod.previewInlineMarkdown(fa, cell) else try parseInlineMarkdown(fa, cell);
            const spans = try enrichSpansWithAutoLinksCached(l0_opt, fa, io_opt, workspace_abs, inline_spans, path_cache_opt);
            row_cells[ci] = spans;
            const cw = @max(@as(usize, 1), spansDisplayWidth(spans));
            while (col_widths.items.len <= ci) {
                try col_widths.append(fa, 0);
            }
            col_widths.items[ci] = @max(col_widths.items[ci], cw);
        }
        parsed_rows[r_idx] = .{ .is_sep = false, .cell_spans = row_cells, .raw_text = owned_row };
        num_cols = @max(num_cols, raw_cells.len);
    }
    if (num_cols == 0) {
        var fb: std.ArrayList(FormattedTableRow) = .empty;
        for (lines, 0..) |ln, i| {
            try fb.append(fa, .{ .is_sep = isMarkdownTableSeparator(ln.text), .is_header = i == 0, .text = ln.text });
        }
        return try fb.toOwnedSlice(fa);
    }

    // 2. When columns cannot fit horizontally at minimum 2-col cell width within max_width,
    //    degrade cleanly to stacked key-value vertical card rows instead of overflowing or dropping columns.
    const sep_overhead = (num_cols - 1) * 3;
    const min_horiz_w = num_cols * 2 + sep_overhead;
    if (num_cols > 1 and min_horiz_w > max_width) {
        if (opts.capture) |geometry| geometry.stacked = true;
        if (opts.preview != null) return &.{};
        var hdr_cells: ?[]const []const InlineSpan = null;
        var data_rows: std.ArrayList(ParsedRow) = .empty;
        for (parsed_rows) |pr| {
            if (pr.is_sep) continue;
            if (hdr_cells == null) {
                hdr_cells = pr.cell_spans;
            } else {
                try data_rows.append(fa, pr);
            }
        }
        var stacked_out: std.ArrayList(FormattedTableRow) = .empty;
        const card_w_budget = @max(@as(usize, 4), max_width);
        const div_dashes: usize = @min(card_w_budget, @as(usize, 16));
        var div_w: std.Io.Writer.Allocating = .init(fa);
        for (0..div_dashes) |_| try div_w.writer.writeAll("─");
        const div_txt = try div_w.toOwnedSlice();

        if (data_rows.items.len == 0) {
            if (hdr_cells) |hc| {
                for (hc, 0..) |cell_sp, ci| {
                    var bold_sp = try fa.alloc(InlineSpan, cell_sp.len);
                    for (cell_sp, 0..) |sp, si| {
                        bold_sp[si] = sp;
                        bold_sp[si].flags.bold = true;
                    }
                    const wrapped = try wrapSpansWithUrlBudget(fa, bold_sp, card_w_budget);
                    for (wrapped) |wrow| {
                        try stacked_out.append(fa, .{ .is_sep = false, .is_header = (ci == 0), .spans = wrow });
                    }
                }
            }
            return try stacked_out.toOwnedSlice(fa);
        }

        for (data_rows.items, 0..) |dr, ri| {
            if (ri > 0) {
                try stacked_out.append(fa, .{ .is_sep = true, .is_header = false, .text = div_txt });
            }
            const cols_in_row = @max(dr.cell_spans.len, if (hdr_cells) |hc| hc.len else 0);
            for (0..cols_in_row) |ci| {
                var kv: std.ArrayList(InlineSpan) = .empty;
                if (hdr_cells != null and ci < hdr_cells.?.len and hdr_cells.?[ci].len > 0) {
                    for (hdr_cells.?[ci]) |hsp| {
                        var bsp = hsp;
                        bsp.flags.bold = true;
                        try kv.append(fa, bsp);
                    }
                    try kv.append(fa, .{ .kind = .plain, .text = ": ", .flags = .{ .bold = true } });
                } else {
                    try kv.append(fa, .{ .kind = .plain, .text = try fa.print("Col {d}: ", .{ci + 1}), .flags = .{ .bold = true } });
                }
                if (ci < dr.cell_spans.len) {
                    for (dr.cell_spans[ci]) |csp| try kv.append(fa, csp);
                }
                const wrapped = try wrapSpansWithUrlBudget(fa, kv.items, card_w_budget);
                for (wrapped) |wrow| {
                    try stacked_out.append(fa, .{ .is_sep = false, .is_header = (ci == 0), .spans = wrow });
                }
            }
        }
        return try stacked_out.toOwnedSlice(fa);
    }

    // Clamp column widths to fit max_width (3 cols per " │ ")
    const avail_cell_total = if (max_width > sep_overhead) max_width - sep_overhead else num_cols * 2;
    // Reserve a modest column width so common values arriving after a short
    // header do not push the entire table sideways. Never steal space from
    // existing content when the table is already width-constrained.
    var sum_w: usize = 0;
    for (col_widths.items) |width| sum_w += width;
    if (opts.workbench and sum_w < avail_cell_total) {
        const floor = @min(10, avail_cell_total / num_cols);
        for (col_widths.items) |*width| {
            const extra = @min(floor -| width.*, avail_cell_total - sum_w);
            width.* += extra;
            sum_w += extra;
        }
    }
    while (sum_w > avail_cell_total) {
        var max_i: usize = 0;
        for (1..num_cols) |ci| {
            if (col_widths.items[ci] > col_widths.items[max_i]) max_i = ci;
        }
        if (col_widths.items[max_i] <= 2) break;
        col_widths.items[max_i] -= 1;
        sum_w -= 1;
    }

    var out: std.ArrayList(FormattedTableRow) = .empty;
    if (opts.capture) |geometry| {
        geometry.widths = col_widths.items;
        geometry.alignment = alignment;
    }
    var header_seen = seed.widths.len > 0;
    for (parsed_rows) |pr| {
        if (pr.is_sep) {
            var w: std.Io.Writer.Allocating = .init(fa);
            // Reveal the rule as each separator cell arrives. Drawing the
            // entire rule on the first dash leaves a long, motionless pause.
            const visible = if (opts.preview != null) @min(num_cols, std.mem.count(u8, pr.raw_text, "|")) else num_cols;
            for (0..visible) |ci| {
                for (0..col_widths.items[ci]) |_| try w.writer.writeAll("─");
                if (ci + 1 < num_cols) try w.writer.writeAll("─┼─");
            }
            try out.append(fa, .{ .is_sep = true, .is_header = false, .text = try w.toOwnedSlice() });
            continue;
        }

        const is_hdr = !header_seen;
        header_seen = true;
        var row_spans: std.ArrayList(InlineSpan) = .empty;
        for (0..num_cols) |ci| {
            if (ci > 0) try row_spans.append(fa, .{ .kind = .plain, .text = " │ " });
            const target_w = col_widths.items[ci];
            const cell_sp: []const InlineSpan = if (ci < pr.cell_spans.len) pr.cell_spans[ci] else &.{};
            // Alignment arrives one row after the header. Keep workbench
            // labels anchored and apply the requested alignment to values.
            const spec = if (!(opts.workbench and is_hdr) and ci < alignment.len) alignment[ci] else "";
            const pad = target_w -| spansDisplayWidth(cell_sp);
            const leading = if (!std.mem.endsWith(u8, spec, ":")) 0 else if (std.mem.startsWith(u8, spec, ":")) pad / 2 else pad;
            try appendTablePadding(fa, &row_spans, leading);
            const used = try appendTruncatedTableCellSpans(fa, &row_spans, cell_sp, target_w);
            try appendTablePadding(fa, &row_spans, target_w -| (leading + used));
        }
        try out.append(fa, .{ .is_sep = false, .is_header = is_hdr, .spans = try row_spans.toOwnedSlice(fa) });
    }
    return try out.toOwnedSlice(fa);
}

fn appendTablePadding(fa: std.mem.Allocator, spans: *std.ArrayList(InlineSpan), width: usize) !void {
    var rem = width;
    while (rem > 0) {
        const chunk = @min(rem, TABLE_PAD_SPACES.len);
        try spans.append(fa, .{ .kind = .plain, .text = TABLE_PAD_SPACES[0..chunk] });
        rem -= chunk;
    }
}

// Shared by streaming and committed rows. Wrapped lines align to the first
// glyph of the body. Cap deep nesting to leave room for prose on narrow screens.
fn listMarker(fa: std.mem.Allocator, raw: []const u8, bullet: bool, width: usize) !struct { marker: []const u8, body: []const u8 } {
    const parts = splitListMarker(raw, bullet);
    var indent: usize = 0;
    for (raw) |c| {
        if (c == ' ') indent += 1 else if (c == '\t') indent += 4 else break;
    }
    indent = @min(indent, width / 3, TABLE_PAD_SPACES.len);
    return .{ .marker = if (indent == 0) parts.marker else try fa.print("{s}{s}", .{ TABLE_PAD_SPACES[0..indent], parts.marker }), .body = parts.body };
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

pub const toolCategory = md_mod.toolCategory;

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
    tool_fk: u64,
    covered_path: []const u8, // borrowed_in_cb, already shown in a successful tool header
) !bool {
    const outer: state_mod.FoldRail = if (in_group) .middle else .none;
    if (try diff_mod.parseText(ca, json)) |d| {
        const dp = try ca.create(diff_mod.Diff);
        dp.* = d;
        const lay = try ca.create(diff_mod.Layout);
        lay.* = try diff_mod.layoutRows(ca, dp, .{
            .split = false,
            .max_rows = tool_diff_cap_rows,
            .include_file_header = covered_path.len == 0 or !std.mem.eql(u8, covered_path, d.path),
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
                .source_id = tool_fk,
                .source_offset = i,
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
    for (items.array.items, 0..) |it, idx| {
        if (it != .object) continue;
        const txt = if (it.object.get("text")) |tv| (if (tv == .string) tv.string else "") else "";
        const st = if (it.object.get("status")) |sv| (if (sv == .string) sv.string else "") else "";
        const glyph: []const u8 = if (std.mem.eql(u8, st, "done")) theme.Glyph.done else if (std.mem.eql(u8, st, "in_progress")) theme.Glyph.active else theme.Glyph.waiting;
        const clean = try theme.sanitizeTerminalText(ca, txt);
        try rows.append(ca, .{
            .vkind = .tool_output,
            .turn_num = turn_num,
            .level = child_level,
            .fold_rail = .middle,
            .in_group = in_group,
            .outer_rail = outer,
            .text = try ca.print("{s} {s}", .{ glyph, clean }),
            .source_id = tool_fk,
            .source_offset = idx,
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
        if (std.mem.trimStart(u8, lines_slice[i].text, " \t\r\n").len > 0) return i;
    }
    return null;
}

fn emitThinkingItem(
    ca: std.mem.Allocator,
    state: *TuiAppState,
    md: *const md_mod.MarkdownStreamState,
    row_cache: *state_mod.VisualRowCache,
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
    const fks = thinkingFoldKeys(lines_slice, li, run_end, tail_pending_seg, turn_num);
    const think_fk = fks.primary;
    const default_folded_think = !state.effectiveDefaultExpanded(setting.details);
    const folded_think = getFoldOverrideWithFallback(state, think_fk, fks.seg_fallback) orelse default_folded_think;
    const live_thought = if (state.focus_layout) "" else latestThoughtLine(
        lines_slice[li..run_end],
        if (tail_pending_seg != null) md.line_buf.items else "",
    );
    const hdr_budget = if (in_group) @max(@as(usize, 8), body_text_w -| 4) else body_text_w;
    const raw_hdr = try formatThinkingHeaderBounded(state.language(), ca, t_stats, folded_think, tail_pending_seg != null and li == run_end, live_thought, hdr_budget, state.focus_layout);
    const hdr = try truncateUtf8ToWidth(ca, raw_hdr, hdr_budget);
    if (t_stats.any_think_active) has_active_shimmer.* = true;
    const delegate_tail = tail_pending_seg != null;
    const at_end = state.focus_layout and afterActivity(lines_slice, run_end) == lines_slice.len;
    const last_thought = if (t_stats.any_think_active or delegate_tail or at_end)
        lastNonEmptyThinkingIdx(lines_slice, li, run_end)
    else
        null;
    const hdr_idx = visual_rows.items.len;
    try visual_rows.append(ca, .{
        .vkind = .thinking_header,
        .turn_num = turn_num,
        .is_active = t_stats.any_think_active,
        .progress_line = if (at_end) last_thought else null,
        .fold_key = think_fk,
        .fold_is_folded = folded_think,
        .in_group = in_group,
        .outer_rail = outer,
        .text = hdr,
        .source_id = think_fk,
        .source_offset = 0,
    });
    const think_w: usize = detailWidth(state.focus_layout, in_group, card_w);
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
                    .source_id = think_fk,
                    .source_offset = body_rows,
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
                    .text = state.language().text("Collapse thinking", "收起思考"),
                    .source_id = think_fk,
                    .source_offset = body_rows,
                });
            }
        }
        if (visual_rows.items.len > hdr_idx + 1) {
            visual_rows.items[hdr_idx].fold_rail = .top;
            if (!delegate_tail and visual_rows.items[visual_rows.items.len - 1].fold_rail == .middle) {
                visual_rows.items[visual_rows.items.len - 1].fold_rail = .bottom;
            }
        }
    }
    if (t_stats.any_think_active or delegate_tail) {
        const active_elapsed_ms: u64 = if (md.activeThinkingElapsedMs()) |ms|
            @intCast(@max(@as(i64, 0), ms))
        else
            0;
        row_cache.active_thinking.kind = .standalone;
        row_cache.active_thinking.fold_is_folded = folded_think;
        row_cache.active_thinking.in_group = in_group;
        row_cache.active_thinking.outer_rail = outer;
        row_cache.active_thinking.think_fk = think_fk;
        row_cache.active_thinking.turn_num = turn_num;
        row_cache.active_thinking.think_w = think_w;
        row_cache.active_thinking.hdr_budget = hdr_budget;
        row_cache.active_thinking.base_dur_ms = t_stats.think_dur_ms -| active_elapsed_ms;
        row_cache.active_thinking.last_committed_thought_li = last_thought;
        row_cache.active_thinking.committed_body_rows = body_rows;
        row_cache.active_thinking.tail_open = !folded_think and delegate_tail;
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
    const sid = lineStableId(ln, li);
    const tool_fk = makeFoldKey(4, sid);
    const default_expanded = state.effectiveDefaultExpanded(setting.details);
    const default_tool_folded = !default_expanded;
    const tool_folded = state.foldOverride(tool_fk) orelse default_tool_folded;
    const expand_outputs = !tool_folded;
    const hdr_text = try formatToolRowText(ca, ln);
    const target = if (state.focus_layout and st_lvl != 2 and std.mem.eql(u8, ln.text, "todo") and
        std.mem.startsWith(u8, ln.tool_target, "{")) "" else ln.tool_target;
    const child_level: u8 = if (ln.cancelled) 3 else st_lvl;
    const hdr_idx = visual_rows.items.len;
    try visual_rows.append(ca, .{
        .vkind = .tool_header,
        .turn_num = turn_num,
        .level = child_level,
        .is_active = (st_lvl == 0),
        .progress_line = if (state.focus_layout and !in_group and (st_lvl == 0 or afterActivity(lines_slice, out_end) == lines_slice.len)) li else null,
        .fold_key = if (st_lvl != 0 and (out_count > 0 or ln.display_json.len > 0)) tool_fk else null,
        .fold_is_folded = tool_folded,
        .in_group = in_group,
        .outer_rail = outer,
        .text = hdr_text,
        .tool_meta = .{
            .tool_name = try ca.dupe(u8, ln.text),
            .target = if (target.len > 0) try ca.dupe(u8, target) else "",
            .diff_added = ln.diff_added,
            .diff_removed = ln.diff_removed,
            .exit_code = ln.exit_code,
            .duration_ms = ln.duration_ms,
            .cancelled = ln.cancelled,
        },
        .source_id = tool_fk,
        .source_offset = 0,
    });

    var shown_display = false;
    if (expand_outputs and ln.display_json.len > 0) {
        const covered_path = if (state.focus_layout and child_level == 1 and ln.diff_added != null and ln.diff_removed != null and
            theme.utf8DisplayWidth(hdr_text) + 16 <= card_w) target else "";
        shown_display = try appendDisplayRows(ca, visual_rows, ln.display_json, turn_num, child_level, in_group, tool_fk, covered_path);
    }
    if (expand_outputs and out_count > 0 and !shown_display) {
        const all_fk = makeFoldKey(5, sid);
        const show_all = (state.foldOverride(all_fk) == false);
        const preview = @min(out_count, Layout.tool_output_cap_lines);
        const extra = out_count - preview;
        const omitted = ln.output_total -| out_count;
        const cap = if (show_all) out_count else preview;
        const from_tail = isShellToolName(ln.text);
        const first = if (from_tail) li + 1 + (out_count - cap) else li + 1;
        const out_w: usize = detailWidth(state.focus_layout, in_group, card_w);
        const lang = state.language();
        var out_row_idx: usize = 0;
        // Only retained lines can be revealed. Keep the toggle immediately before
        // the extra lines so expanding them leaves the pointer and selection in place.
        for (0..cap + 1) |i| {
            if (extra > 0 and i == (if (from_tail) @as(usize, 0) else preview)) {
                const action = if (show_all)
                    lang.text("Show less", "收起输出")
                else if (lang == .zh)
                    try ca.print("展开{s} {d} 行", .{ if (from_tail) "上方" else "下方", extra })
                else
                    try ca.print("Show {d} {s} {s}", .{ extra, if (from_tail) "earlier" else "more", if (extra == 1) "line" else "lines" });
                try visual_rows.append(ca, .{
                    .vkind = .tool_output,
                    .turn_num = turn_num,
                    .level = child_level,
                    .fold_key = all_fk,
                    .fold_is_folded = !show_all,
                    .fold_rail = .middle,
                    .in_group = in_group,
                    .outer_rail = outer,
                    .text = action,
                    .source_id = tool_fk,
                    .source_offset = out_row_idx,
                });
                out_row_idx += 1;
            }
            if (omitted > 0 and i == (if (from_tail) @as(usize, 0) else cap)) {
                try visual_rows.append(ca, .{
                    .vkind = .tool_output,
                    .turn_num = turn_num,
                    .level = child_level,
                    .fold_rail = .middle,
                    .in_group = in_group,
                    .outer_rail = outer,
                    .text = if (lang == .zh) try ca.print("… {d} 行未保留", .{omitted}) else try ca.print("… {d} {s} omitted", .{ omitted, if (omitted == 1) "line" else "lines" }),
                    .source_id = tool_fk,
                    .source_offset = out_row_idx,
                });
                out_row_idx += 1;
            }
            if (i == cap) break;
            const oln = lines_slice[first + i];
            const o_owned = try ca.dupe(u8, oln.text);
            const wrapped = try wrapTextWithLinks(l0, ca, state.io_opt, ws_abs, &state.path_exists_cache, o_owned, out_w);
            for (wrapped) |wrow| {
                try visual_rows.append(ca, .{
                    .vkind = .tool_output,
                    .turn_num = turn_num,
                    .level = child_level,
                    .fold_rail = .middle,
                    .in_group = in_group,
                    .outer_rail = outer,
                    .text = wrow.text,
                    .links = wrow.links,
                    .source_id = tool_fk,
                    .source_offset = out_row_idx,
                });
                out_row_idx += 1;
            }
        }
        if (extra == 0 and cap > 6) {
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
                .text = lang.text("Collapse output", "收起输出"),
                .source_id = tool_fk,
                .source_offset = out_row_idx,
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
    lang: theme.Language,
    workbench: bool,
    turn_lines: []const RenderedLine,
    turn_num: usize,
    visual_rows: *std.ArrayList(VisualRow),
) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    var seen_map: std.StringHashMapUnmanaged(void) = .empty;
    var add_sum: u32 = 0;
    var rem_sum: u32 = 0;
    var has_review_diff = false;
    for (turn_lines) |ln| {
        if (ln.kind == .tool_ok and toolCategory(ln.text) == .edit and ln.tool_target.len > 0) {
            const gop = try seen_map.getOrPut(ca, ln.tool_target);
            if (!gop.found_existing) {
                try paths.append(ca, ln.tool_target);
            }
            has_review_diff = has_review_diff or ln.hasReviewDiff();
            add_sum += ln.diff_added orelse 0;
            rem_sum += ln.diff_removed orelse 0;
        }
    }
    if (paths.items.len == 0) return;

    var w: std.Io.Writer.Allocating = .init(ca);
    errdefer w.deinit();
    if (workbench and (visual_rows.items.len == 0 or visual_rows.items[visual_rows.items.len - 1].vkind != .blank)) {
        try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = turn_num });
    }
    if (!workbench or paths.items.len != 1) {
        if (lang == .zh) try w.writer.print("已修改 {d} 个文件 · ", .{paths.items.len}) else try w.writer.print("{d} {s} changed · ", .{ paths.items.len, if (paths.items.len == 1) "file" else "files" });
    }
    const shown_n = @min(paths.items.len, 3);
    for (paths.items[0..shown_n], 0..) |p, idx| {
        if (idx > 0) try w.writer.writeAll(", ");
        try w.writer.writeAll(p);
    }
    if (paths.items.len > 3) {
        if (lang == .zh) try w.writer.print(" 等另 {d} 个", .{paths.items.len - 3}) else try w.writer.print(" +{d} more", .{paths.items.len - 3});
    }
    if (!workbench and (add_sum > 0 or rem_sum > 0)) {
        try w.writer.print(" (+{d} −{d})", .{ add_sum, rem_sum });
    }
    try visual_rows.append(ca, .{
        .vkind = .turn_files,
        .has_review_diff = has_review_diff,
        .tool_meta = if (workbench and (add_sum != 0 or rem_sum != 0)) .{ .diff_added = add_sum, .diff_removed = rem_sum } else null,
        .turn_num = turn_num,
        .text = try w.toOwnedSlice(),
        .source_id = makeFoldKey(7, turn_num),
        .source_offset = 0,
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
    if (ln.exit_code) |ec| {
        if (ec != 0) try w.writer.print(" · exit {d}", .{ec});
    }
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
    turn_id: u64,
    start_li: usize,
    end_li: usize,
    user_end_li: usize,
    prompt_snippet: []const u8,
};

/// Slice of a turn's lines laid out by one `appendTurnRows` call. `stop_li` must sit on a boundary where no
/// construct (activity run, table, code fence) spans, so splitting a turn yields the same rows as one pass.
const LayoutRange = struct {
    start_li: usize,
    stop_li: usize,
    /// Emit the turn separator and `turn_meta_slot` (first range of the turn only).
    header: bool = true,
    /// Kind of the row preceding this range when `visual_rows` starts empty.
    prev_vkind: ?VisualRowKind = null,
};

/// `session_id` is borrowed_in_cb for hashing only; nothing is retained.
pub fn subagentFoldKey(session_id: []const u8) u64 {
    const h = std.hash.Wyhash.hash(0, session_id) & 0x0000_FFFF_FFFF_FFFF;
    return makeFoldKey(8, @intCast(h));
}

fn emitSubagentCard(
    ca: std.mem.Allocator,
    state: *const TuiAppState,
    sub: *const state_mod.SubagentInfo,
    turn_num: usize,
    card_w: u16,
    visual_rows: *std.ArrayList(VisualRow),
    has_active_shimmer: *bool,
) !void {
    const sub_fk = subagentFoldKey(sub.session_id);
    const folded = state.foldOverride(sub_fk) orelse true;
    const is_active = sub.status.isActive();
    if (is_active) has_active_shimmer.* = true;

    const sid_dup = try ca.dupe(u8, sub.session_id);
    const role_dup = try ca.dupe(u8, sub.role);
    const obj_dup = try ca.dupe(u8, sub.objective);
    const sum_dup = try ca.dupe(u8, sub.summary);
    const iso_dup = try ca.dupe(u8, sub.isolation);

    const lvl: u8 = switch (sub.status) {
        .spawned, .running, .waiting => 0,
        .completed => 1,
        .failed => 2,
        .interrupted, .needs_reconciliation => 3,
    };

    const snippet_src = if (sum_dup.len > 0 and !is_active) sum_dup else if (obj_dup.len > 0) obj_dup else sum_dup;
    var dbuf: [32]u8 = undefined;
    const dur_txt = if (sub.elapsed_ms > 0) theme.formatDurationCompact(&dbuf, sub.elapsed_ms) else "";
    const hdr_text = if (dur_txt.len > 0)
        try ca.print("[{s}] {s} · {d} steps · {s}", .{ role_dup, snippet_src, sub.steps, dur_txt })
    else
        try ca.print("[{s}] {s} · {d} steps", .{ role_dup, snippet_src, sub.steps });

    const hdr_idx = visual_rows.items.len;
    try visual_rows.append(ca, .{
        .vkind = .subagent_card,
        .turn_num = turn_num,
        .level = lvl,
        .is_active = is_active,
        .fold_key = sub_fk,
        .fold_is_folded = folded,
        .text = hdr_text,
        .subagent_meta = .{
            .session_id = sid_dup,
            .role = role_dup,
            .objective = obj_dup,
            .summary = sum_dup,
            .isolation = iso_dup,
            .status = sub.status,
            .steps = sub.steps,
            .tokens = sub.tokens,
            .elapsed_ms = sub.elapsed_ms,
            .background = sub.background,
        },
        .source_id = sub_fk,
        .source_offset = 0,
    });

    if (!folded) {
        const detail_w: usize = @max(@as(usize, 10), @as(usize, card_w) -| 5);
        var row_off: usize = 0;
        const meta_line = if (iso_dup.len > 0)
            try ca.print("session {s} · {s} · {s}{s}", .{ sid_dup, sub.status.shortLabel(), iso_dup, if (sub.background) " · bg" else "" })
        else
            try ca.print("session {s} · {s}{s}", .{ sid_dup, sub.status.shortLabel(), if (sub.background) " · bg" else "" });
        try visual_rows.append(ca, .{
            .vkind = .subagent_detail,
            .turn_num = turn_num,
            .level = lvl,
            .fold_rail = .middle,
            .text = try truncateUtf8ToWidth(ca, meta_line, detail_w),
            .source_id = sub_fk,
            .source_offset = row_off,
        });
        row_off += 1;

        if (sub.steps > 0 or sub.tokens > 0 or sub.elapsed_ms > 0) {
            var ebuf: [32]u8 = undefined;
            const el_s = if (sub.elapsed_ms > 0) theme.formatDurationCompact(&ebuf, sub.elapsed_ms) else "—";
            const stats_line = try ca.print("steps {d} · tokens {d} · elapsed {s}", .{ sub.steps, sub.tokens, el_s });
            try visual_rows.append(ca, .{
                .vkind = .subagent_detail,
                .turn_num = turn_num,
                .level = lvl,
                .fold_rail = .middle,
                .text = try truncateUtf8ToWidth(ca, stats_line, detail_w),
                .source_id = sub_fk,
                .source_offset = row_off,
            });
            row_off += 1;
        }

        if (obj_dup.len > 0) {
            const obj_full = try ca.print("objective: {s}", .{obj_dup});
            for (try wrapTextToWidth(ca, obj_full, detail_w)) |chunk| {
                try visual_rows.append(ca, .{
                    .vkind = .subagent_detail,
                    .turn_num = turn_num,
                    .level = lvl,
                    .fold_rail = .middle,
                    .text = chunk,
                    .source_id = sub_fk,
                    .source_offset = row_off,
                });
                row_off += 1;
            }
        }

        if (sum_dup.len > 0) {
            const sum_full = try ca.print("summary: {s}", .{sum_dup});
            for (try wrapTextToWidth(ca, sum_full, detail_w)) |chunk| {
                try visual_rows.append(ca, .{
                    .vkind = .subagent_detail,
                    .turn_num = turn_num,
                    .level = lvl,
                    .fold_rail = .middle,
                    .text = chunk,
                    .source_id = sub_fk,
                    .source_offset = row_off,
                });
                row_off += 1;
            }
        }

        if (visual_rows.items.len > hdr_idx + 1) {
            visual_rows.items[hdr_idx].fold_rail = .top;
            visual_rows.items[visual_rows.items.len - 1].fold_rail = .bottom;
        }
    }
}

// Live tails and committed rows must reserve the same number of cells.
fn proseWidth(focus: bool, card_w: u16, body_w: usize) usize {
    return @min(if (focus) @as(usize, card_w) else body_w, prose_max_cols);
}

fn detailWidth(focus: bool, in_group: bool, card_w: u16) usize {
    return @max(8, card_w -| Layout.activityBodyOffset(focus, in_group) -| 1);
}

fn prefixedWidth(focus: bool, prose_w: usize, prefix_w: usize) usize {
    const margin: usize = if (focus) Layout.timeline_col_offset else 0;
    return @max(8, prose_w -| (prefix_w -| margin));
}

fn blankParagraph(line: *const RenderedLine) bool {
    return line.kind == .paragraph and std.mem.trimStart(u8, line.text, " \t\r").len == 0;
}

// Whitespace-only content between two operations has no workbench row.
// Keep it out of tool output, thought text and the group's step count.
fn afterActivity(lines: []const RenderedLine, end: usize) usize {
    var i = end;
    while (i < lines.len and blankParagraph(&lines[i])) i += 1;
    return i;
}

fn lastKind(rows: []const VisualRow, fallback: ?VisualRowKind) ?VisualRowKind {
    return if (rows.len == 0) fallback else rows[rows.len - 1].vkind;
}

// A gap belongs to the next visible block. Never store trailing model
// whitespace in the previous block: it may be followed by a footer, a
// collapsed group, another turn or a live line in a different cache.
fn startWorkbenchBlock(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList(VisualRow),
    fallback: ?VisualRowKind,
    turn: usize,
    roomy: bool,
    next: enum { activity, child, answer },
    preceding: []const RenderedLine,
) !void {
    const previous = lastKind(rows.items, fallback) orelse return;
    const needs_gap = switch (previous) {
        .blank => false,
        .user_message, .user_padding, .turn_meta => true,
        // Related one-line actions stay adjacent. Only a visible detail
        // (including the last diff row) ends an expanded action block.
        .thinking_line, .tool_output, .diff_row, .subagent_detail => next == .answer or roomy,
        .turn_progress, .activity_summary, .thinking_header, .tool_header, .subagent_card => next == .answer,
        else => next == .activity or (previous != .heading and preceding.len > 0 and blankParagraph(&preceding[preceding.len - 1])),
    };
    if (needs_gap) try rows.append(alloc, .{ .vkind = .blank, .turn_num = turn, .in_group = next == .child });
}

// The prompt owns the disclosure key, even when a thought turns into a
// parallel tool batch or a retry discards the first activity.
fn firstPrompt(md: *const md_mod.MarkdownStreamState, number: usize) usize {
    var first = number;
    while (first > 1) : (first -= 1) {
        const m = md.metricsFor(first) orelse break;
        if (!m.continues_previous) break;
    }
    return first;
}

fn promptSource(md: *const md_mod.MarkdownStreamState, number: usize) u64 {
    const start = md.turn_starts.items[number - 1];
    return makeFoldKey(2, lineStableId(&md.lines.items[start], start));
}

// A retry can temporarily remove every child. Retain the already selected
// prompt even if another turn has since started, without adding a new stop.
pub fn ownsProgressFocus(state: *const TuiAppState, number: usize) bool {
    const key = state.focus_key orelse return false;
    const md = &state.md;
    const m = md.metricsFor(number) orelse return false;
    return state.focus_layout and m.hasProgress() and key == promptSource(md, firstPrompt(md, number));
}

// A steer moves the keyboard stop exactly once, even behind an overlay or
// when the next queued turn arrives before paint. Subsequent stream frames
// must respect the user's scroll anchor instead of reselecting the header.
pub fn anchorNewSteer(state: *TuiAppState, previous_turns: usize) void {
    if (state.focus_key == null) return;
    const anchor = &(state.scroll_anchor orelse return);
    const md = &state.md;
    var n = md.turn_starts.items.len;
    while (n > previous_turns) : (n -= 1) {
        const m = md.metricsFor(n) orelse continue;
        if (!m.continues_previous or !ownsProgressFocus(state, n)) continue;
        anchor.block_id = promptSource(md, n);
        anchor.turn_id = turnMetaAt(&state.row_cache, n).turn_id;
        anchor.source_offset = 0;
        return;
    }
}

fn progressKey(state: *const TuiAppState, md: *const md_mod.MarkdownStreamState, t: TurnSlice) ?u64 {
    if (!state.focus_layout or t.start_li >= t.user_end_li) return null;
    const m = md.metricsFor(t.turn_num) orelse return null;
    if (!m.hasProgress()) return null;
    return promptSource(md, firstPrompt(md, t.turn_num));
}

fn progressFolded(state: *const TuiAppState, key: u64) bool {
    if (state.fold_motion) |m| {
        if (m.key == key) return false;
    }
    return state.foldOverride(key) orelse !state.effectiveDefaultExpanded(.collapsed);
}

// The status survives direct replies, hidden categories and standalone tools,
// but only a header with actual children is a mouse or keyboard target.
fn hasTurnDetails(state: *const TuiAppState, md: *const md_mod.MarkdownStreamState, t: TurnSlice) bool {
    const detail = state.timeline_prefs.detail;
    if (t.turn_num == md.turn_starts.items.len and md.in_thinking and
        (md.line_buf.items.len > 0 or md.active_thinking_seg != null) and detail.thinking.placement == .grouped) return true;
    const m = md.metricsFor(t.turn_num) orelse return false;
    for ([_]theme.TimelineCategory{ .thinking, .shell, .edit, .tools }) |cat| {
        if (m.activities.contains(cat) and detail.category(cat).placement == .grouped) return true;
    }
    return false;
}

// A local command can append status text without opening a new user turn.
// Bind the receipt to the completed response, including after pagination.
fn receiptLine(md: *const md_mod.MarkdownStreamState, t: TurnSlice) ?usize {
    const m = md.metricsFor(t.turn_num) orelse return null;
    if (m.outcome != .completed or m.elapsed_ms == null or m.model_len == 0) return null;
    if (m.action != .replying and m.receipt_rate == null) return null;
    return if (m.reply_end) |offset| @min(t.start_li + offset, t.end_li) else t.end_li;
}

fn appendReceipt(ca: std.mem.Allocator, turn: usize, rows: *std.ArrayList(VisualRow)) !void {
    try rows.append(ca, .{ .vkind = .blank, .turn_num = turn });
    try rows.append(ca, .{ .vkind = .turn_meta, .turn_num = turn });
}

fn appendTurnRows(
    l0: std.mem.Allocator,
    ca: std.mem.Allocator,
    state: *TuiAppState,
    md: *const md_mod.MarkdownStreamState,
    row_cache: *state_mod.VisualRowCache,
    t: TurnSlice,
    total_turns: usize,
    has_pre_turn: bool,
    has_pending_thinking: bool,
    now_ms: i64,
    ws_abs: []const u8,
    prose_w: usize,
    body_text_w: usize,
    card_w: u16,
    lines_slice: []const RenderedLine,
    segs: []const md_mod.ThinkingSegment,
    turn_meta_slot: *TurnVisualMeta,
    row_base_offset: usize,
    visual_rows: *std.ArrayList(VisualRow),
    has_active_shimmer: *bool,
    consumed_pending_thinking: *bool,
    emit_changed_files: bool,
    subagent_rows: ?*std.ArrayList(VisualRow),
    range: LayoutRange,
) !void {
    const shown_turn: u64 = if (t.turn_id > 0) t.turn_id else @as(u64, @intCast(t.turn_num));
    // The header (turn separator and metadata) is emitted once, with the turn's first range.
    if (range.header) {
        if (state.focus_layout and t.turn_num > 1) {
            try visual_rows.appendNTimes(ca, .{ .vkind = .blank, .turn_num = t.turn_num }, Layout.turn_gap_rows);
        }
        if (row_cache.roomy and t.turn_num > 0) {
            try visual_rows.append(ca, .{ .vkind = .user_padding, .turn_num = t.turn_num });
        }
        const snip_owned = if (t.prompt_snippet.len > 0) try ca.dupe(u8, t.prompt_snippet) else "";
        turn_meta_slot.* = .{
            .first_row = row_base_offset + visual_rows.items.len,
            .has_rows = true,
            .turn_id = shown_turn,
            .prompt_snippet = snip_owned,
        };
    }

    const progress = progressKey(state, md, t);
    const receipt_li = if (progress != null) receiptLine(md, t) else null;
    var li: usize = range.start_li;
    var active_code_line_no: u32 = 0;
    var active_code_gutter_w: u8 = if (state.codeLineNumbers()) 2 else 0;
    while (li < range.stop_li) {
        if (receipt_li == li) try appendReceipt(ca, t.turn_num, visual_rows);
        const ln = &lines_slice[li];

        // OpenCode-aligned activity placement & grouping: separate | grouped | hidden
        if (ln.kind == .thinking or ln.kind == .tool_running or ln.kind == .tool_ok or ln.kind == .tool_err) {
            const sp0 = nextActivityItemEnd(lines_slice, li, t.end_li);
            const pend_active0 = has_pending_thinking and sp0.is_think and t.turn_num == total_turns and sp0.end_li == lines_slice.len;
            const res0 = resolveActivityPlacement(state, lines_slice, li, sp0, pend_active0);

            // With a turn header, grouped operations are its children. They
            // never compete with the live row for its label or spinner.
            if (progress) |key| {
                // With a progress row, a hidden running tool already has a
                // visible action. Keep failures available for inspection.
                if (res0.setting.placement == .hidden and (sp0.is_think or ln.kind == .tool_running)) {
                    if (pend_active0) consumed_pending_thinking.* = true;
                    li = sp0.end_li;
                    continue;
                }
                if (res0.placement == .grouped) {
                    if (pend_active0) consumed_pending_thinking.* = true;
                    if (!progressFolded(state, key)) {
                        if (row_cache.roomy) try startWorkbenchBlock(ca, visual_rows, range.prev_vkind, t.turn_num, true, .child, lines_slice[0..li]);
                        if (sp0.is_think) {
                            // The turn itself is the first disclosure in compact mode.
                            // Opening it must reveal the thought in one keystroke.
                            var setting = res0.setting;
                            if (state.timeline_prefs.detail.matchedPreset() == .compact) setting.details = .expanded;
                            try emitThinkingItem(ca, state, md, row_cache, segs, now_ms, lines_slice, li, sp0.end_li, if (pend_active0) md.active_thinking_seg else null, t.turn_num, card_w, body_text_w, true, setting, visual_rows, has_active_shimmer);
                        } else {
                            try emitToolItem(l0, ca, state, ws_abs, lines_slice, li, sp0.end_li, t.turn_num, card_w, true, res0.setting, visual_rows, has_active_shimmer);
                        }
                    }
                    li = sp0.end_li;
                    continue;
                }
            }

            if (res0.placement == .hidden) {
                if (pend_active0) consumed_pending_thinking.* = true;
                li = sp0.end_li;
                continue;
            }

            if (state.focus_layout) try startWorkbenchBlock(ca, visual_rows, range.prev_vkind, t.turn_num, row_cache.roomy, .activity, lines_slice[0..li]);

            if (res0.placement == .separate) {
                if (sp0.is_think) {
                    const tail_seg: ?usize = if (pend_active0) blk: {
                        consumed_pending_thinking.* = true;
                        break :blk md.active_thinking_seg;
                    } else null;
                    try emitThinkingItem(ca, state, md, row_cache, segs, now_ms, lines_slice, li, sp0.end_li, tail_seg, t.turn_num, card_w, body_text_w, false, res0.setting, visual_rows, has_active_shimmer);
                    if (!state.focus_layout and sp0.end_li < t.end_li) {
                        const nxt = lines_slice[sp0.end_li];
                        if ((nxt.kind != .paragraph or nxt.text.len > 0) and nxt.kind != .tool_running and nxt.kind != .tool_ok and nxt.kind != .tool_err) {
                            try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                        }
                    }
                } else {
                    try emitToolItem(l0, ca, state, ws_abs, lines_slice, li, sp0.end_li, t.turn_num, card_w, false, res0.setting, visual_rows, has_active_shimmer);
                    if (!state.focus_layout and sp0.end_li < t.end_li) {
                        const nxt = lines_slice[sp0.end_li];
                        if (nxt.kind != .tool_running and nxt.kind != .tool_ok and nxt.kind != .tool_err and !(nxt.kind == .paragraph and nxt.text.len == 0)) {
                            try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                        }
                    }
                }
                li = sp0.end_li;
                continue;
            }

            // Grouped placement: scan contiguous grouped (or hidden skipped) activity run,
            // including brand-new un-newlined pending thinking if thinking placement is .grouped.
            var grouped_count: usize = 0;
            var scan_end: usize = li;
            var pending_in_last_item = false;
            while (scan_end < t.end_li) {
                const lk = lines_slice[scan_end].kind;
                if (lk != .thinking and lk != .tool_running and lk != .tool_ok and lk != .tool_err) break;
                const sp = nextActivityItemEnd(lines_slice, scan_end, t.end_li);
                const pa = has_pending_thinking and sp.is_think and t.turn_num == total_turns and sp.end_li == lines_slice.len;
                const res = resolveActivityPlacement(state, lines_slice, scan_end, sp, pa);
                if (res.placement == .separate) break;
                if (res.placement == .grouped) {
                    grouped_count += 1;
                    pending_in_last_item = pa;
                }
                scan_end = if (state.focus_layout) afterActivity(lines_slice[0..t.end_li], sp.end_li) else sp.end_li;
            }

            const pend_think_setting = state.timeline_prefs.detail.category(.thinking);
            const append_pending_think_to_group = has_pending_thinking and
                t.turn_num == total_turns and
                scan_end == lines_slice.len and
                !pending_in_last_item and
                pend_think_setting.placement == .grouped;
            if (append_pending_think_to_group) grouped_count += 1;

            if (grouped_count <= 1) {
                // Single-item grouped run behaves cleanly as standalone 1-click item
                if (sp0.is_think) {
                    const tail_seg: ?usize = if (pend_active0) blk: {
                        consumed_pending_thinking.* = true;
                        break :blk md.active_thinking_seg;
                    } else null;
                    try emitThinkingItem(ca, state, md, row_cache, segs, now_ms, lines_slice, li, sp0.end_li, tail_seg, t.turn_num, card_w, body_text_w, false, res0.setting, visual_rows, has_active_shimmer);
                } else {
                    try emitToolItem(l0, ca, state, ws_abs, lines_slice, li, sp0.end_li, t.turn_num, card_w, false, res0.setting, visual_rows, has_active_shimmer);
                }
                if (!state.focus_layout and scan_end < t.end_li) {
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
            var any_think_active = false;
            var any_tool_running = false;
            var group_owns_pending_thinking = append_pending_think_to_group;
            var any_child_user_expanded = false;
            var err_count: usize = 0;
            var total_dur_ms: u64 = 0;
            var running_tool_name: []const u8 = "";
            var running_tool_target: []const u8 = "";
            var progress_line: ?usize = null;

            var cur_i = li;
            while (cur_i < scan_end) {
                const sp = nextActivityItemEnd(lines_slice, cur_i, scan_end);
                const next = if (state.focus_layout) afterActivity(lines_slice[0..scan_end], sp.end_li) else sp.end_li;
                const pa = has_pending_thinking and sp.is_think and t.turn_num == total_turns and sp.end_li == lines_slice.len;
                const res = resolveActivityPlacement(state, lines_slice, cur_i, sp, pa);
                if (res.placement != .hidden) {
                    if (sp.is_think) {
                        if (pa) group_owns_pending_thinking = true;
                        const tseg: ?usize = if (pa) md.active_thinking_seg else null;
                        const ts = summarizeActivityRange(lines_slice[cur_i..sp.end_li], segs, tseg, now_ms);
                        if (ts.any_think_active) any_think_active = true;
                        if (state.focus_layout and !any_tool_running and next == lines_slice.len)
                            progress_line = lastNonEmptyThinkingIdx(lines_slice, cur_i, sp.end_li);
                        total_dur_ms += ts.think_dur_ms;
                        appendUniqueCat(&cats, &cat_n, "Thought");
                        const fks = thinkingFoldKeys(lines_slice, cur_i, sp.end_li, tseg, t.turn_num);
                        if (getFoldOverrideWithFallback(state, fks.primary, fks.seg_fallback) == false) {
                            any_child_user_expanded = true;
                        }
                    } else {
                        const tln = &lines_slice[cur_i];
                        if (state.focus_layout and (tln.kind == .tool_running or
                            (!any_tool_running and next == lines_slice.len))) progress_line = cur_i;
                        if (tln.kind == .tool_running) {
                            any_tool_running = true;
                            running_tool_name = tln.text;
                            running_tool_target = tln.tool_target;
                        }
                        if (tln.kind == .tool_err) err_count += 1;
                        if (tln.duration_ms) |d| total_dur_ms += d;
                        appendUniqueCat(&cats, &cat_n, activityDisplayCategoryName(tln));
                        const sid = lineStableId(tln, cur_i);
                        if (state.foldOverride(makeFoldKey(4, sid)) == false or
                            state.foldOverride(makeFoldKey(5, sid)) == false)
                        {
                            any_child_user_expanded = true;
                        }
                    }
                } else if (pa) {
                    group_owns_pending_thinking = true;
                }
                cur_i = next;
            }
            if (append_pending_think_to_group) {
                var ps: ActivityRunStats = .{};
                if (md.active_thinking_seg) |psi| {
                    if (psi < segs.len) accumulateThinkingSeg(&ps, segs[psi], now_ms);
                }
                any_think_active = true;
                total_dur_ms += ps.think_dur_ms;
                appendUniqueCat(&cats, &cat_n, "Thought");
                const fks = thinkingFoldKeys(lines_slice, lines_slice.len, lines_slice.len, md.active_thinking_seg, t.turn_num);
                if (getFoldOverrideWithFallback(state, fks.primary, fks.seg_fallback) == false) {
                    any_child_user_expanded = true;
                }
            }

            const any_active = any_think_active or any_tool_running;
            if (any_active) {
                has_active_shimmer.* = true;
                if (!state.focus_layout and any_think_active and !any_tool_running) {
                    const active_elapsed_ms: u64 = if (md.activeThinkingElapsedMs()) |ms|
                        @intCast(@max(@as(i64, 0), ms))
                    else
                        0;
                    row_cache.active_thinking.grouped_header_active = true;
                    row_cache.active_thinking.grouped_steps = grouped_count;
                    row_cache.active_thinking.grouped_base_dur_ms = total_dur_ms -| active_elapsed_ms;
                    row_cache.active_thinking.grouped_hdr_budget = body_text_w;
                }
            }
            const group_fk = makeFoldKey(2, lineStableId(&lines_slice[li], li));
            const default_group_folded = if (any_child_user_expanded) false else !state.effectiveDefaultExpanded(.collapsed);
            const group_folded = state.foldOverride(group_fk) orelse default_group_folded;
            const raw_grp_hdr: []const u8 = if (any_tool_running) blk: {
                if (state.focus_layout) {
                    const action = md_mod.toolAction(state.language(), running_tool_name);
                    const target = if (std.mem.eql(u8, running_tool_name, "todo")) "" else running_tool_target;
                    break :blk try state.language().print(ca, "{s} · {d} steps  {s}", "{s} · {d} 步  {s}", .{ action, grouped_count, target });
                }
                if (running_tool_target.len > 0) {
                    break :blk try ca.print("◐ {s} {s} · {d} steps", .{ running_tool_name, running_tool_target, grouped_count });
                } else {
                    break :blk try ca.print("◐ {s} · {d} steps", .{ running_tool_name, grouped_count });
                }
            } else if (any_think_active) blk: {
                var dbuf: [32]u8 = undefined;
                if (state.focus_layout) break :blk state.language().text("Thinking", "思考中");
                break :blk try ca.print("◐ Thinking · {s} · {d} steps", .{ theme.formatDurationCompact(&dbuf, total_dur_ms), grouped_count });
            } else blk: {
                var gw: std.Io.Writer.Allocating = .init(ca);
                const marker = if (group_folded) "▸" else "▾";
                if (state.focus_layout) {
                    const label = if (err_count == 0) state.language().text("Completed", "已完成") else state.language().text("Total", "共");
                    try gw.writer.print("{s} {d} {s}", .{ label, grouped_count, state.language().text("steps", "步") });
                } else {
                    try gw.writer.print("{s} Used {d} ", .{ marker, grouped_count });
                    for (cats[0..cat_n], 0..) |cn, ci| {
                        if (ci > 0) try gw.writer.writeAll(", ");
                        try gw.writer.writeAll(cn);
                    }
                }
                if (total_dur_ms > 0 and (!state.focus_layout or (!group_folded and total_dur_ms >= 100))) {
                    var dbuf: [32]u8 = undefined;
                    try gw.writer.print(" · {s}", .{theme.formatDurationCompact(&dbuf, total_dur_ms)});
                }
                if (err_count > 0) {
                    if (state.language() == .zh) try gw.writer.print(" · {d} 步失败", .{err_count}) else try gw.writer.print(" · {d} failed", .{err_count});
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
                .progress_line = if (append_pending_think_to_group and !any_tool_running) null else progress_line,
                .fold_key = group_fk,
                .fold_is_folded = group_folded,
                .text = grp_hdr,
                .source_id = group_fk,
                .source_offset = 0,
            });

            if (!group_folded) {
                var emit_i = li;
                while (emit_i < scan_end) {
                    const sp = nextActivityItemEnd(lines_slice, emit_i, scan_end);
                    const pa = has_pending_thinking and sp.is_think and t.turn_num == total_turns and sp.end_li == lines_slice.len;
                    const res = resolveActivityPlacement(state, lines_slice, emit_i, sp, pa);
                    if (res.placement != .hidden) {
                        if (row_cache.roomy) try startWorkbenchBlock(ca, visual_rows, null, t.turn_num, true, .child, &.{});
                        if (sp.is_think) {
                            const tseg: ?usize = if (pa) blk: {
                                consumed_pending_thinking.* = true;
                                break :blk md.active_thinking_seg;
                            } else null;
                            try emitThinkingItem(ca, state, md, row_cache, segs, now_ms, lines_slice, emit_i, sp.end_li, tseg, t.turn_num, card_w, body_text_w, true, res.setting, visual_rows, has_active_shimmer);
                        } else {
                            try emitToolItem(l0, ca, state, ws_abs, lines_slice, emit_i, sp.end_li, t.turn_num, card_w, true, res.setting, visual_rows, has_active_shimmer);
                        }
                    } else if (pa) {
                        consumed_pending_thinking.* = true;
                    }
                    emit_i = if (state.focus_layout) afterActivity(lines_slice[0..scan_end], sp.end_li) else sp.end_li;
                }
                if (append_pending_think_to_group) {
                    if (row_cache.roomy) try startWorkbenchBlock(ca, visual_rows, null, t.turn_num, true, .child, &.{});
                    try emitThinkingItem(
                        ca,
                        state,
                        md,
                        row_cache,
                        segs,
                        now_ms,
                        lines_slice,
                        lines_slice.len,
                        lines_slice.len,
                        md.active_thinking_seg,
                        t.turn_num,
                        card_w,
                        body_text_w,
                        true,
                        pend_think_setting,
                        visual_rows,
                        has_active_shimmer,
                    );
                    consumed_pending_thinking.* = true;
                }
                if (visual_rows.items.len > grp_hdr_idx + 1) {
                    visual_rows.items[grp_hdr_idx].fold_rail = .top;
                    if (!(row_cache.active_thinking.tail_open and row_cache.active_thinking.in_group)) {
                        visual_rows.items[visual_rows.items.len - 1].outer_rail = .bottom;
                    }
                }
            } else {
                // Only consume pending thinking if this folded group actually owns it
                if (group_owns_pending_thinking) {
                    consumed_pending_thinking.* = true;
                }
            }

            if (!state.focus_layout and scan_end < t.end_li) {
                const nxt = lines_slice[scan_end];
                if ((nxt.kind != .paragraph or nxt.text.len > 0) and nxt.kind != .tool_running and nxt.kind != .tool_ok and nxt.kind != .tool_err) {
                    try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                }
            }
            li = scan_end;
            continue;
        }

        if (state.focus_layout and ln.kind != .user_message and ln.kind != .tool_output) {
            if (blankParagraph(ln)) {
                li += 1;
                continue;
            }
            try startWorkbenchBlock(ca, visual_rows, range.prev_vkind, t.turn_num, row_cache.roomy, .answer, lines_slice[0..li]);
        }

        // Group B: contiguous .table_row block -> aligned Unicode table with full inline Markdown
        if (ln.kind == .table_row) {
            var run_end = li + 1;
            while (run_end < t.end_li and run_end != receipt_li and lines_slice[run_end].kind == .table_row) : (run_end += 1) {}
            const tbl_sid = lineStableId(&lines_slice[li], li);
            const live = run_end == lines_slice.len and t.turn_num == total_turns;
            const tbl_rows = try formatAlignedTableVisualsCached(l0, ca, state.io_opt, ws_abs, lines_slice[li..run_end], body_text_w, &state.path_exists_cache, .{
                .workbench = state.focus_layout,
                .capture = if (live) &row_cache.tail_table else null,
            });
            var tbl_w: u16 = 0;
            for (tbl_rows) |tr| {
                const rw = if (tr.is_sep) utf8DisplayWidth(tr.text) else spansDisplayWidth(tr.spans);
                tbl_w = @max(tbl_w, @as(u16, @intCast(@min(rw, @as(usize, card_w)))));
            }
            var data_row_idx: usize = 0;
            for (tbl_rows, 0..) |tr, tri| {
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
                    .source_id = tbl_sid,
                    .source_offset = tri,
                });
            }
            if (live) row_cache.tail_table.next_level = if (data_row_idx % 2 == 0) 1 else 2;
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
                    const u_sid = lineStableId(&uln, u_li);
                    const is_first = std.mem.startsWith(u8, uln.text, "> ");
                    const raw_msg = try ca.dupe(u8, if (uln.text.len >= 2) uln.text[2..] else uln.text);
                    const full_ulinks = try detectLinksInTextCached(l0, ca, state.io_opt, ws_abs, raw_msg, &state.path_exists_cache);
                    const u_w: usize = if (state.focus_layout) body_text_w else @max(@as(usize, 6), @as(usize, card_w) -| 4);
                    const badge_reserve: usize = if (!state.focus_layout and t.turn_num > 0 and u_li == t.start_li and card_w >= 32) 12 else 0;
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
                        const proj = try projectLinksForSlice(ca, raw_msg, full_ulinks, chunk);
                        try u_rows.append(ca, .{
                            .vkind = .user_message,
                            .turn_num = t.turn_num,
                            .turn_id = shown_turn,
                            .prefix = if (is_first and ci == 0) "> " else "  ",
                            .text = chunk,
                            .links = proj.links,
                            .source_id = u_sid,
                            .source_offset = proj.byte_offset,
                        });
                    }
                }

                if (state.timeline_prefs.fold_long_messages and u_rows.items.len > Layout.user_msg_fold_lines) {
                    const msg_fk = makeFoldKey(6, lineStableId(&lines_slice[li], li));
                    const msg_folded = state.foldOverride(msg_fk) orelse true;
                    const shown_cnt = if (msg_folded) Layout.user_msg_fold_lines else u_rows.items.len;
                    for (u_rows.items[0..shown_cnt]) |ur| try visual_rows.append(ca, ur);
                    const extra = u_rows.items.len - Layout.user_msg_fold_lines;
                    try visual_rows.append(ca, .{
                        .vkind = .user_message,
                        .turn_num = t.turn_num,
                        .turn_id = shown_turn,
                        .fold_key = msg_fk,
                        .fold_is_folded = msg_folded,
                        .no_focus = true,
                        .prefix = "  ",
                        .text = if (msg_folded)
                            try ca.print("▸ Read more (+{d} lines)", .{extra})
                        else
                            "▴ Show less",
                        .source_id = msg_fk,
                        .source_offset = shown_cnt,
                    });
                } else {
                    for (u_rows.items) |ur| try visual_rows.append(ca, ur);
                }
                if (row_cache.roomy and u_li > li) try visual_rows.append(ca, .{ .vkind = .user_padding, .turn_num = t.turn_num });
                if (progress) |key| {
                    const folded = progressFolded(state, key);
                    const continues = if (md.metricsFor(t.turn_num + 1)) |next| next.continues_previous else false;
                    try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num });
                    try visual_rows.append(ca, .{
                        .vkind = .turn_progress,
                        .turn_num = t.turn_num,
                        .source_id = promptSource(md, t.turn_num),
                        .fold_key = if (hasTurnDetails(state, md, t)) key else null,
                        // One keyboard stop per disclosure. Earlier prompts in
                        // a steered turn share the last prompt's toggle.
                        .no_focus = continues,
                        .fold_is_folded = folded,
                    });
                }
                // A user line outside the turn's leading block (inconsistent turn index) must not stall layout.
                li = if (u_li == li) li + 1 else u_li;
                continue;
            },
            .tool_running, .tool_ok, .tool_err => unreachable,
            .tool_output => {
                if (state.view_mode != .compact) {
                    const out_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| 5);
                    const t_owned = try ca.dupe(u8, ln.text);
                    const o_sid = lineStableId(ln, li);
                    const wrapped = try wrapTextWithLinks(l0, ca, state.io_opt, ws_abs, &state.path_exists_cache, t_owned, out_w);
                    for (wrapped) |wrow| {
                        try visual_rows.append(ca, .{
                            .vkind = .tool_output,
                            .turn_num = t.turn_num,
                            .fold_rail = .middle,
                            .text = wrow.text,
                            .links = wrow.links,
                            .source_id = o_sid,
                            .source_offset = wrow.byte_offset,
                        });
                    }
                }
            },
            .code_fence_open => {
                var scan_i = li + 1;
                var line_cnt: u32 = 0;
                while (scan_i < t.end_li and lines_slice[scan_i].kind == .code_line) : (scan_i += 1) {
                    line_cnt += 1;
                }
                active_code_line_no = 0;
                active_code_gutter_w = if (state.codeLineNumbers()) codeGutterWidth(line_cnt) else 0;
                try visual_rows.append(ca, .{
                    .vkind = .code_open,
                    .turn_num = t.turn_num,
                    .text = try ca.dupe(u8, ln.langSlice()),
                    .code_line_no = line_cnt,
                    .code_gutter_w = active_code_gutter_w,
                    .source_id = lineStableId(ln, li),
                    .source_offset = 0,
                });
            },
            .code_fence_close => {
                try visual_rows.append(ca, .{
                    .vkind = .code_close,
                    .turn_num = t.turn_num,
                    .code_gutter_w = active_code_gutter_w,
                    .source_id = lineStableId(ln, li),
                    .source_offset = 0,
                });
                active_code_line_no = 0;
            },
            .code_line => {
                active_code_line_no += 1;
                const line_no: u32 = if (ln.code_line_no > 0) @intCast(@min(ln.code_line_no, @as(usize, std.math.maxInt(u32)))) else active_code_line_no;
                const gw = active_code_gutter_w;
                const code_w = codeContentWidth(card_w, gw);
                const c_owned = try ca.dupe(u8, ln.text);
                var ctoks: [Layout.max_code_tokens_per_line]CodeToken = undefined;
                const ccount = tokenizeCodeLine(c_owned, &ctoks);
                const wrows = try wrapCodeTokensToWidth(ca, ctoks[0..ccount], code_w);
                const emit_rows = if (!state.timeline_prefs.wrap_code and wrows.len > 1) wrows[0..1] else wrows;
                const c_sid = lineStableId(ln, li);
                for (emit_rows, 0..) |crow, wi| {
                    try visual_rows.append(ca, .{
                        .vkind = .code_line,
                        .turn_num = t.turn_num,
                        .code_tokens = crow,
                        .code_line_no = if (wi == 0) line_no else 0,
                        .code_gutter_w = gw,
                        .source_id = c_sid,
                        .source_offset = wi,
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
                const pfx_len: usize = if (lvl == 1 and !state.focus_layout) 2 else 0;
                const h_w: usize = @max(@as(usize, 8), prose_w -| pfx_len);
                const h_owned = try ca.dupe(u8, ln.text);
                const spans = try enrichSpansWithAutoLinksCached(l0, ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, h_owned), &state.path_exists_cache);
                const wrows = try wrapSpansWithUrlBudget(ca, spans, h_w);
                const h_sid = lineStableId(ln, li);
                for (wrows, 0..) |srow, ci| {
                    try visual_rows.append(ca, .{
                        .vkind = .heading,
                        .turn_num = t.turn_num,
                        .level = lvl,
                        .prefix = if (state.focus_layout or lvl != 1) "" else if (ci == 0) "▌ " else "  ",
                        .spans = srow,
                        .source_id = h_sid,
                        .source_offset = ci,
                    });
                }
            },
            .hr => try visual_rows.append(ca, .{ .vkind = .hr, .turn_num = t.turn_num, .source_id = lineStableId(ln, li), .source_offset = 0 }),
            .blockquote => {
                const bq_w: usize = prefixedWidth(state.focus_layout, prose_w, 2);
                const bq_owned = try ca.dupe(u8, ln.text);
                const spans = try enrichSpansWithAutoLinksCached(l0, ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, bq_owned), &state.path_exists_cache);
                const wrows = try wrapSpansWithUrlBudget(ca, spans, bq_w);
                const bq_sid = lineStableId(ln, li);
                for (wrows, 0..) |srow, ci| {
                    try visual_rows.append(ca, .{ .vkind = .blockquote, .turn_num = t.turn_num, .prefix = "┃ ", .spans = srow, .source_id = bq_sid, .source_offset = ci });
                }
            },
            .bullet_list, .ordered_list => {
                const list_owned = try ca.dupe(u8, ln.text);
                const split_res = try listMarker(ca, list_owned, ln.kind == .bullet_list, prose_w);
                const marker_cols = utf8DisplayWidth(split_res.marker);
                const item_w: usize = prefixedWidth(state.focus_layout, prose_w, marker_cols);
                const cont_spaces = try ca.alloc(u8, marker_cols);
                @memset(cont_spaces, ' ');
                const spans = try enrichSpansWithAutoLinksCached(l0, ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, split_res.body), &state.path_exists_cache);
                const wrows = try wrapSpansWithUrlBudget(ca, spans, item_w);
                const l_sid = lineStableId(ln, li);
                for (wrows, 0..) |srow, ci| {
                    try visual_rows.append(ca, .{
                        .vkind = .list_item,
                        .turn_num = t.turn_num,
                        .prefix = if (ci == 0) split_res.marker else cont_spaces,
                        .spans = srow,
                        .source_id = l_sid,
                        .source_offset = ci,
                    });
                }
            },
            .paragraph => {
                if (ln.text.len == 0) {
                    try visual_rows.append(ca, .{ .vkind = .blank, .turn_num = t.turn_num, .source_id = lineStableId(ln, li), .source_offset = 0 });
                } else {
                    const p_owned = try ca.dupe(u8, ln.text);
                    const spans = try enrichSpansWithAutoLinksCached(l0, ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, p_owned), &state.path_exists_cache);
                    const wrows = try wrapSpansWithUrlBudget(ca, spans, prose_w);
                    const p_sid = lineStableId(ln, li);
                    for (wrows, 0..) |srow, ci| {
                        try visual_rows.append(ca, .{ .vkind = .paragraph, .turn_num = t.turn_num, .spans = srow, .source_id = p_sid, .source_offset = ci });
                    }
                }
            },
            .thinking, .table_row => unreachable,
        }
        li += 1;
    }

    // Keep the receipt and child cards after the streaming tail. For a
    // historical turn both use the regular transcript before its separator.
    if ((emit_changed_files or subagent_rows != null) and range.stop_li == t.end_li and receipt_li == t.end_li)
        try appendReceipt(ca, t.turn_num, subagent_rows orelse visual_rows);
    if (subagent_rows) |cards| {
        if (range.stop_li != t.end_li) return;
        for (state.subagents.items) |*sub| {
            const belongs = (sub.turn_num == t.turn_num) or
                (t.turn_num == 1 and !has_pre_turn and sub.turn_num == 0) or
                (t.turn_num == total_turns and sub.turn_num > total_turns);
            if (belongs) {
                if (state.focus_layout) try startWorkbenchBlock(ca, cards, lastKind(visual_rows.items, range.prev_vkind), t.turn_num, row_cache.roomy, .activity, lines_slice[0..t.end_li]);
                try emitSubagentCard(ca, state, sub, t.turn_num, card_w, cards, has_active_shimmer);
            }
        }
    }
    if (emit_changed_files and range.stop_li == t.end_li and state.timeline_prefs.changed_files and t.turn_num > 0 and t.end_li > t.user_end_li) {
        try appendTurnChangedFilesRow(ca, state.language(), state.focus_layout, lines_slice[t.user_end_li..t.end_li], t.turn_num, visual_rows);
    }
}

const max_tail_preview_bytes: usize = 8192;

fn boundUtf8PrefixBytes(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

fn getTurnSlice(
    lines_slice: []const RenderedLine,
    turn_starts: []const usize,
    turn_ids: []const u64,
    has_pre_turn: bool,
    slice_idx: usize,
) TurnSlice {
    if (has_pre_turn and slice_idx == 0) {
        const end_li = if (turn_starts.len > 0) @min(lines_slice.len, turn_starts[0]) else lines_slice.len;
        return .{
            .turn_num = 0,
            .turn_id = 0,
            .start_li = 0,
            .end_li = end_li,
            .user_end_li = 0,
            .prompt_snippet = "",
        };
    }
    const ti = slice_idx - (if (has_pre_turn) @as(usize, 1) else 0);
    const start_li = @min(turn_starts[ti], lines_slice.len);
    const end_li = if (ti + 1 < turn_starts.len) @min(turn_starts[ti + 1], lines_slice.len) else lines_slice.len;
    var u_end = start_li;
    while (u_end < end_li and lines_slice[u_end].kind == .user_message) : (u_end += 1) {}
    const first_u = if (start_li < end_li) lines_slice[start_li].text else "";
    const raw_snippet = std.mem.trim(u8, if (std.mem.startsWith(u8, first_u, "> ")) first_u[2..] else first_u, " \t\r\n");
    const resolved_tid: u64 = if (ti < turn_ids.len and turn_ids[ti] > 0) turn_ids[ti] else @as(u64, @intCast(ti + 1));
    return .{
        .turn_num = ti + 1,
        .turn_id = resolved_tid,
        .start_li = start_li,
        .end_li = end_li,
        .user_end_li = u_end,
        .prompt_snippet = raw_snippet,
    };
}

fn collectFocusItems(
    alloc: std.mem.Allocator,
    rows: []const VisualRow,
    segment_base: usize,
    out: *std.ArrayList(state_mod.FocusableItem),
    last_fk: *?u64,
) !void {
    for (rows, 0..) |r, idx| {
        const k = r.fold_key orelse continue;
        if (r.no_focus) continue;
        if (last_fk.* != null and last_fk.*.? == k) continue;
        last_fk.* = k;
        try out.append(alloc, .{
            .key = k,
            .row = segment_base + idx,
            .folded = r.fold_is_folded,
        });
    }
}

fn lastFocusKey(rc: *const VisualRowCache) ?u64 {
    if (rc.stable_valid and rc.stable_focus_items.items.len > 0) return rc.stable_focus_items.items[rc.stable_focus_items.items.len - 1].key;
    if (rc.prefix_focus_items.len > 0) return rc.prefix_focus_items[rc.prefix_focus_items.len - 1].key;
    return null;
}

/// End (exclusive) of the self-contained layout segment starting at `li`, or null when its rows may still change.
/// A segment is a unit `appendTurnRows` lays out without looking past its end: one prose/list/heading line, a whole
/// table run, a closed code fence or a whole activity run. Running tools and open thinking are never stable.
fn stableSegmentEnd(md: *const md_mod.MarkdownStreamState, lines: []const RenderedLine, segs: []const md_mod.ThinkingSegment, li: usize, user_end_li: usize) ?usize {
    switch (lines[li].kind) {
        .user_message => return if (li < user_end_li) user_end_li else null,
        .thinking, .tool_running, .tool_ok, .tool_err => {
            var cur = li;
            while (cur < lines.len) {
                switch (lines[cur].kind) {
                    .tool_running => return null,
                    .thinking => {
                        if (md.in_thinking) return null;
                        if (lines[cur].thinking_seg_idx) |si| {
                            if (si < segs.len and segs[si].end_ms == null) return null;
                        }
                    },
                    .tool_ok, .tool_err => {},
                    else => break,
                }
                // Don't freeze a group while an invisible separator can
                // still be followed by another activity in the same group.
                cur = afterActivity(lines, nextActivityItemEnd(lines, cur, lines.len).end_li);
            }
            return cur;
        },
        .table_row => {
            var j = li + 1;
            while (j < lines.len and lines[j].kind == .table_row) : (j += 1) {}
            return j;
        },
        .code_fence_open => {
            var j = li + 1;
            while (j < lines.len and lines[j].kind == .code_line) : (j += 1) {}
            return if (j < lines.len and lines[j].kind == .code_fence_close) j + 1 else null;
        },
        .code_line, .code_fence_close => return null,
        .paragraph, .heading1, .heading2, .heading3, .heading4, .hr, .blockquote, .bullet_list, .ordered_list, .tool_output => return li + 1,
    }
}

/// Largest line index `b` (`from <= b < lines.len`) such that lines `[from, b)` form complete segments that are
/// followed by a committed line, so their rows cannot change when more lines are appended.
fn findStableBoundary(md: *const md_mod.MarkdownStreamState, lines: []const RenderedLine, segs: []const md_mod.ThinkingSegment, from: usize, user_end_li: usize) usize {
    var li = from;
    var best = from;
    while (li < lines.len) {
        const end = stableSegmentEnd(md, lines, segs, li, user_end_li) orelse break;
        if (end >= lines.len) break;
        best = end;
        li = end;
    }
    return best;
}

/// Extends (or restarts) `row_cache.stable_*` so it covers every finished segment of the active turn `t`.
/// Leaves `stable_valid` false when nothing is stable yet or the turn has no number.
fn advanceStableRows(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    md: *const md_mod.MarkdownStreamState,
    rc: *state_mod.VisualRowCache,
    is_root: bool,
    is_running: bool,
    has_pre_turn: bool,
    t: TurnSlice,
    total_turns: usize,
    now_ms: i64,
    ws_abs: []const u8,
    prose_w: usize,
    body_text_w: usize,
    card_w: u16,
    lines_slice: []const RenderedLine,
    segs: []const md_mod.ThinkingSegment,
    prefix_len: usize,
) !void {
    const min_stable_turn_lines: usize = 16;
    if (t.turn_num == 0 or (t.end_li -| t.start_li) < min_stable_turn_lines) {
        if (rc.stable_valid) {
            rc.stable_valid = false;
            if (rc.stable_arena) |*sar| _ = sar.reset(.{ .retain_with_limit = 128 * 1024 });
            rc.stable_rows = .empty;
            rc.stable_focus_items = .empty;
        }
        return;
    }
    const key: state_mod.StableRowCacheKey = .{
        .base = .{
            .prefix_end_li = t.start_li,
            .total_turns = total_turns,
            .prefix_generation = md.prefix_generation,
            .card_w = card_w,
            .body_text_w = body_text_w,
            .view_mode = state.view_mode,
            .details_expanded = state.details_expanded,
            .global_detail_fold = state.global_detail_fold,
            .fold_override_gen = state.fold_override_gen,
            .timeline_prefs_gen = state.timeline_prefs_gen,
            .path_generation = state.path_generation,
            .subagents_gen = if (is_root) state.subagents_gen else 0,
            .valid = true,
        },
        .edit_generation = md.edit_generation,
        .is_running = is_running,
        // A long answer may cache its prompt before the first tool or thought.
        .turn_details = progressKey(state, md, t) != null and hasTurnDetails(state, md, t),
        .prefix_len = prefix_len,
    };
    const resumed = rc.stable_valid and rc.stable_key.matches(key) and
        rc.stable_end_li >= t.start_li and rc.stable_end_li <= t.end_li;
    const from = if (resumed) rc.stable_end_li else t.start_li;
    const boundary = findStableBoundary(md, lines_slice, segs, from, t.user_end_li);
    if (boundary <= from) {
        if (!resumed and rc.stable_valid) {
            rc.stable_valid = false;
            if (rc.stable_arena) |*sar| _ = sar.reset(.{ .retain_with_limit = 128 * 1024 });
            rc.stable_rows = .empty;
            rc.stable_focus_items = .empty;
        }
        return;
    }

    if (!resumed) {
        rc.stable_valid = false;
        if (rc.stable_arena == null) {
            rc.stable_arena = std.heap.ArenaAllocator.init(l0);
        } else {
            _ = rc.stable_arena.?.reset(.{ .retain_with_limit = 256 * 1024 });
        }
        rc.stable_rows = .empty;
        rc.stable_focus_items = .empty;
        rc.stable_turn_meta = .{};
    }
    const sa = rc.stable_arena.?.allocator();
    if (!resumed and boundary -| from > 8) {
        const span_lines = boundary - from;
        try rc.stable_rows.ensureTotalCapacityPrecise(sa, span_lines + span_lines / 4 + 8);
    }
    const before = rc.stable_rows.items.len;
    var shimmer = false;
    var consumed = false;
    var meta_scratch: TurnVisualMeta = .{};
    try appendTurnRows(
        l0,
        sa,
        state,
        md,
        rc,
        t,
        total_turns,
        has_pre_turn,
        false,
        now_ms,
        ws_abs,
        prose_w,
        body_text_w,
        card_w,
        lines_slice,
        segs,
        if (resumed) &meta_scratch else &rc.stable_turn_meta,
        prefix_len,
        &rc.stable_rows,
        &shimmer,
        &consumed,
        false,
        null,
        .{
            .start_li = from,
            .stop_li = boundary,
            .header = !resumed,
            .prev_vkind = lastKind(rc.stable_rows.items[0..before], null),
        },
    );
    // Segments are chosen so no animation or pending state can appear; if one does, give up on caching this turn.
    if (shimmer or consumed) {
        rc.stable_valid = false;
        return;
    }
    var last_fk: ?u64 = lastFocusKey(rc);
    if (!resumed) last_fk = if (rc.prefix_focus_items.len > 0) rc.prefix_focus_items[rc.prefix_focus_items.len - 1].key else null;
    try collectFocusItems(sa, rc.stable_rows.items[before..], before, &rc.stable_focus_items, &last_fk);
    rc.stable_end_li = boundary;
    rc.stable_key = key;
    rc.stable_valid = true;
}

pub fn rebuildVisualRowCache(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    cache_key: VisualRowCacheKey,
    body_text_w: usize,
    card_w: u16,
) !void {
    return rebuildVisualRowCacheFor(l0, state, &state.md, &state.row_cache, true, cache_key, body_text_w, card_w);
}

/// `state`, `md`, and `row_cache` are borrowed_in_cb for cache rebuild; generated slices live in `row_cache` arena.
pub fn rebuildVisualRowCacheFor(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    md: *const md_mod.MarkdownStreamState,
    row_cache: *state_mod.VisualRowCache,
    is_root: bool,
    cache_key: VisualRowCacheKey,
    body_text_w: usize,
    card_w: u16,
) !void {
    row_cache.active_thinking = .{};

    const now_ms = md.currentMs();
    const ws_abs = state.workspaceAbs();
    const prose_w = proseWidth(state.focus_layout, card_w, body_text_w);
    const lines_slice = md.lines.items;
    const segs = md.thinking_segments.items;
    const turn_starts = md.turn_starts.items;
    const turn_ids = md.turn_ids.items;
    const has_pre_turn = lines_slice.len > 0 and (turn_starts.len == 0 or turn_starts[0] > 0);
    const total_turns = turn_starts.len;
    const num_slices: usize = (if (has_pre_turn) @as(usize, 1) else 0) + total_turns;

    var dummy_consumed = false;
    if (num_slices > 1) {
        const last_t = getTurnSlice(lines_slice, turn_starts, turn_ids, has_pre_turn, num_slices - 1);
        const pkey: state_mod.PrefixRowCacheKey = .{
            .prefix_end_li = last_t.start_li,
            .total_turns = total_turns,
            .prefix_generation = md.prefix_generation,
            .card_w = card_w,
            .body_text_w = body_text_w,
            .view_mode = state.view_mode,
            .details_expanded = state.details_expanded,
            .global_detail_fold = state.global_detail_fold,
            .fold_override_gen = state.fold_override_gen,
            .timeline_prefs_gen = state.timeline_prefs_gen,
            .path_generation = state.path_generation,
            .subagents_gen = if (is_root) state.subagents_gen else 0,
            .valid = true,
        };
        if (row_cache.prefix_key.matches(pkey)) {
            row_cache.prefix_hits += 1;
        } else {
            const prev_pk = row_cache.prefix_key;
            const prev_pa_cap: usize = if (row_cache.prefix_arena) |par| par.queryCapacity() else std.math.maxInt(usize);
            const turn_delta: usize = pkey.total_turns -| prev_pk.total_turns;
            const can_extend_raw = prev_pk.valid and
                turn_delta > 0 and
                pkey.prefix_end_li > prev_pk.prefix_end_li and
                pkey.card_w == prev_pk.card_w and
                pkey.body_text_w == prev_pk.body_text_w and
                pkey.view_mode == prev_pk.view_mode and
                pkey.details_expanded == prev_pk.details_expanded and
                pkey.global_detail_fold == prev_pk.global_detail_fold and
                pkey.fold_override_gen == prev_pk.fold_override_gen and
                pkey.timeline_prefs_gen == prev_pk.timeline_prefs_gen and
                pkey.path_generation == prev_pk.path_generation and
                pkey.subagents_gen == prev_pk.subagents_gen and
                !row_cache.prefix_has_active_shimmer and
                md.prefix_generation == prev_pk.prefix_generation +% @as(u64, @intCast(turn_delta)) and
                prev_pa_cap <= 8 * 1024 * 1024;

            // Closed turns retain their layout as newer turns arrive.
            const kept_row_count = if (can_extend_raw) row_cache.prefix_rows.len else 0;
            const first_dirty_turn = if (can_extend_raw) prev_pk.total_turns else 0;

            if (row_cache.prefix_arena == null) {
                row_cache.prefix_arena = std.heap.ArenaAllocator.init(l0);
            } else if (kept_row_count == 0) {
                _ = row_cache.prefix_arena.?.reset(.{ .retain_with_limit = 1024 * 1024 });
            }
            const pa = row_cache.prefix_arena.?.allocator();
            var p_rows: std.ArrayList(VisualRow) = .empty;
            var p_focus: std.ArrayList(state_mod.FocusableItem) = .empty;
            var p_shimmer = false;
            const p_meta = try pa.alloc(TurnVisualMeta, total_turns);
            @memset(p_meta, TurnVisualMeta{});
            var last_p_fk: ?u64 = null;

            {
                var est_p_rows: usize = kept_row_count;
                var est_i: usize = 0;
                while (est_i < num_slices - 1) : (est_i += 1) {
                    const pt = getTurnSlice(lines_slice, turn_starts, turn_ids, has_pre_turn, est_i);
                    if (kept_row_count > 0 and pt.turn_num < first_dirty_turn) continue;
                    if (pt.turn_num >= p_meta.len) continue;
                    const tl = pt.end_li -| pt.start_li;
                    est_p_rows += tl + tl / 4 + 4;
                }
                if (est_p_rows > 0) try p_rows.ensureTotalCapacityPrecise(pa, est_p_rows);
                if (total_turns > 0) try p_focus.ensureTotalCapacityPrecise(pa, total_turns + 4);
            }

            if (kept_row_count > 0) {
                const copy_meta_n = @min(first_dirty_turn, @min(p_meta.len, row_cache.prefix_turn_meta.len));
                if (copy_meta_n > 0) {
                    @memcpy(p_meta[0..copy_meta_n], row_cache.prefix_turn_meta[0..copy_meta_n]);
                }
                try p_rows.appendSlice(pa, row_cache.prefix_rows[0..kept_row_count]);
                for (row_cache.prefix_focus_items) |fit| {
                    if (fit.row < kept_row_count) {
                        try p_focus.append(pa, fit);
                        last_p_fk = fit.key;
                    }
                }
            }

            var slice_i: usize = 0;
            while (slice_i < num_slices - 1) : (slice_i += 1) {
                const pt = getTurnSlice(lines_slice, turn_starts, turn_ids, has_pre_turn, slice_i);
                if (kept_row_count > 0 and pt.turn_num < first_dirty_turn) continue;
                if (pt.turn_num >= p_meta.len) continue;
                try appendTurnRows(
                    l0,
                    pa,
                    state,
                    md,
                    row_cache,
                    pt,
                    total_turns,
                    has_pre_turn,
                    false,
                    now_ms,
                    ws_abs,
                    prose_w,
                    body_text_w,
                    card_w,
                    lines_slice,
                    segs,
                    &p_meta[pt.turn_num],
                    0,
                    &p_rows,
                    &p_shimmer,
                    &dummy_consumed,
                    true,
                    if (is_root) &p_rows else null,
                    .{ .start_li = pt.start_li, .stop_li = pt.end_li },
                );
            }
            if (p_rows.items.len > kept_row_count) {
                try collectFocusItems(pa, p_rows.items[kept_row_count..], kept_row_count, &p_focus, &last_p_fk);
            }
            row_cache.prefix_rows = p_rows.items;
            row_cache.prefix_turn_meta = p_meta;
            row_cache.prefix_focus_items = p_focus.items;
            row_cache.prefix_has_active_shimmer = p_shimmer;
            row_cache.prefix_key = pkey;
        }
    } else {
        if (row_cache.prefix_arena) |*par| {
            _ = par.reset(.{ .retain_with_limit = 256 * 1024 });
        }
        row_cache.prefix_rows = &.{};
        row_cache.prefix_turn_meta = &.{};
        row_cache.prefix_focus_items = &.{};
        row_cache.prefix_has_active_shimmer = false;
        row_cache.prefix_key.valid = false;
    }

    if (row_cache.arena == null) {
        row_cache.arena = std.heap.ArenaAllocator.init(l0);
    } else {
        _ = row_cache.arena.?.reset(.{ .retain_with_limit = 512 * 1024 });
    }
    var ca_counter = mem_mod.CountingAllocator.init(row_cache.arena.?.allocator());
    const ca = ca_counter.allocator();

    var visual_rows: std.ArrayList(VisualRow) = .empty;
    var footer_list: std.ArrayList(VisualRow) = .empty;
    var focus_list: std.ArrayList(state_mod.FocusableItem) = .empty;
    var has_active_shimmer = row_cache.prefix_has_active_shimmer;
    const prefix_len = row_cache.prefix_rows.len;
    const turn_meta_cur: []TurnVisualMeta = if (num_slices > 0) try ca.alloc(TurnVisualMeta, 1) else &.{};
    if (turn_meta_cur.len > 0) turn_meta_cur[0] = .{};

    row_cache.tail_table = .{};
    var consumed_pending_thinking = false;
    const has_pending_thinking = md.in_thinking and (md.line_buf.items.len > 0 or md.active_thinking_seg != null);

    if (num_slices == 0) row_cache.stable_valid = false;
    if (num_slices > 0) {
        const last_t = getTurnSlice(lines_slice, turn_starts, turn_ids, has_pre_turn, num_slices - 1);
        // Rows of the finished blocks of the active turn are kept across streamed lines; only the open tail is laid out here.
        try advanceStableRows(l0, state, md, row_cache, is_root, cache_key.is_running, has_pre_turn, last_t, total_turns, now_ms, ws_abs, prose_w, body_text_w, card_w, lines_slice, segs, prefix_len);
        const rc = row_cache;
        const resumed = rc.stable_valid;
        var range: LayoutRange = .{ .start_li = last_t.start_li, .stop_li = last_t.end_li };
        if (resumed) {
            turn_meta_cur[0] = rc.stable_turn_meta;
            range = .{
                .start_li = rc.stable_end_li,
                .stop_li = last_t.end_li,
                .header = false,
                .prev_vkind = lastKind(rc.stable_rows.items, null),
            };
            rc.stable_hits += 1;
        } else if (range.stop_li -| range.start_li > 8) {
            const tl = range.stop_li - range.start_li;
            try visual_rows.ensureTotalCapacityPrecise(ca, tl + tl / 4 + 8);
        }
        try appendTurnRows(
            l0,
            ca,
            state,
            md,
            row_cache,
            last_t,
            total_turns,
            has_pre_turn,
            has_pending_thinking,
            now_ms,
            ws_abs,
            prose_w,
            body_text_w,
            card_w,
            lines_slice,
            segs,
            &turn_meta_cur[0],
            prefix_len,
            &visual_rows,
            &has_active_shimmer,
            &consumed_pending_thinking,
            false,
            if (is_root) &footer_list else null,
            range,
        );

        // Pending thinking preview when in active thinking block (live duration/body uses O(1) tail & render)
        const progress = progressKey(state, md, last_t);
        const grouped = progress != null and state.timeline_prefs.detail.thinking.placement == .grouped;
        if (has_pending_thinking and !consumed_pending_thinking and
            !(progress != null and state.timeline_prefs.detail.thinking.placement == .hidden) and
            !(grouped and progressFolded(state, progress.?)))
        {
            const raw_p = md.line_buf.items;
            var p_stats: ActivityRunStats = .{};
            if (md.active_thinking_seg) |psi| {
                if (psi < segs.len) accumulateThinkingSeg(&p_stats, segs[psi], now_ms);
            }
            const is_act = p_stats.any_think_active or md.in_thinking;
            if (is_act) has_active_shimmer = true;
            const fks = thinkingFoldKeys(lines_slice, lines_slice.len, lines_slice.len, md.active_thinking_seg, total_turns);
            const pend_think_fk = fks.primary;
            const details = if (grouped and state.timeline_prefs.detail.matchedPreset() == .compact) .expanded else state.timeline_prefs.detail.thinking.details;
            const folded_think = getFoldOverrideWithFallback(state, pend_think_fk, fks.seg_fallback) orelse
                !state.effectiveDefaultExpanded(details);
            const live_thought = if (state.focus_layout) "" else std.mem.trim(u8, raw_p, " \t\r\n");
            const raw_hdr = try formatThinkingHeaderBounded(state.language(), ca, p_stats, folded_think, true, live_thought, body_text_w, state.focus_layout);
            const hdr = try truncateUtf8ToWidth(ca, raw_hdr, body_text_w);
            if (state.focus_layout) try startWorkbenchBlock(ca, &visual_rows, range.prev_vkind, total_turns, row_cache.roomy, .activity, lines_slice);
            try visual_rows.append(ca, .{
                .vkind = .thinking_header,
                .turn_num = total_turns,
                .is_active = is_act,
                .fold_key = pend_think_fk,
                .fold_is_folded = folded_think,
                .in_group = grouped,
                .text = hdr,
                .source_id = pend_think_fk,
                .source_offset = 0,
            });
            const active_elapsed_ms: u64 = if (md.activeThinkingElapsedMs()) |ms|
                @intCast(@max(@as(i64, 0), ms))
            else
                0;
            row_cache.active_thinking.kind = .standalone;
            row_cache.active_thinking.fold_is_folded = folded_think;
            row_cache.active_thinking.in_group = grouped;
            row_cache.active_thinking.outer_rail = .none;
            row_cache.active_thinking.think_fk = pend_think_fk;
            row_cache.active_thinking.turn_num = total_turns;
            row_cache.active_thinking.think_w = detailWidth(state.focus_layout, grouped, card_w);
            row_cache.active_thinking.hdr_budget = body_text_w;
            row_cache.active_thinking.base_dur_ms = p_stats.think_dur_ms -| active_elapsed_ms;
            row_cache.active_thinking.last_committed_thought_li = null;
            row_cache.active_thinking.committed_body_rows = 0;
            row_cache.active_thinking.tail_open = !folded_think;
        }

        if (!is_root and progress != null and receiptLine(md, last_t) == last_t.end_li)
            try appendReceipt(ca, last_t.turn_num, &footer_list);
        // Current turn changed-files footer stays AFTER live tail_rows (P1-03)
        if (state.timeline_prefs.changed_files and last_t.turn_num > 0 and last_t.end_li > last_t.user_end_li) {
            try appendTurnChangedFilesRow(ca, state.language(), state.focus_layout, lines_slice[last_t.user_end_li..last_t.end_li], last_t.turn_num, &footer_list);
        }
    } else if (is_root and state.subagents.items.len > 0) {
        for (state.subagents.items) |*sub| {
            try emitSubagentCard(ca, state, sub, 0, card_w, &visual_rows, &has_active_shimmer);
        }
    }

    var last_c_fk: ?u64 = lastFocusKey(row_cache);
    try collectFocusItems(ca, visual_rows.items, 0, &focus_list, &last_c_fk);
    // The live tail changes height between cache rebuilds. Keep footer
    // offsets independent of that height until keyboard navigation.
    try collectFocusItems(ca, footer_list.items, visual_rows.items.len, &focus_list, &last_c_fk);

    row_cache.rows = visual_rows.items;
    row_cache.footer_rows = footer_list.items;
    row_cache.turn_meta = turn_meta_cur;
    row_cache.focus_items = focus_list.items;
    row_cache.total_turns = total_turns;
    row_cache.last_turn_id = if (total_turns > 0) md.turnIdAt(total_turns - 1) else 0;
    row_cache.key = cache_key;
    row_cache.has_active_shimmer = has_active_shimmer;
    row_cache.last_build_bytes = ca_counter.bytes_allocated;
    row_cache.tail_valid = false;
    row_cache.misses += 1;
}

pub fn rebuildTailRows(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    body_text_w: usize,
    card_w: u16,
) !void {
    return rebuildTailRowsFor(l0, state, &state.md, &state.row_cache, state.is_running, body_text_w, card_w);
}

/// `state`, `md`, and `row_cache` are borrowed_in_cb for tail cache rebuild.
pub fn rebuildTailRowsFor(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    md: *const md_mod.MarkdownStreamState,
    row_cache: *state_mod.VisualRowCache,
    is_running: bool,
    body_text_w: usize,
    card_w: u16,
) !void {
    if (md == &state.md) state.pacer.columns = proseWidth(state.focus_layout, card_w, body_text_w);
    const pend_kind = md.previewCurrentLine();
    if (pend_kind == .thinking) {
        const at = row_cache.active_thinking;
        if (at.tail_open) {
            if (row_cache.tail_valid and
                row_cache.tail_generation == md.content_generation and
                row_cache.tail_body_w == body_text_w and
                row_cache.tail_card_w == card_w and
                row_cache.tail_working_tenth == null)
            {
                return;
            }

            const full_buf = md.line_buf.items;
            const preview_src = boundUtf8PrefixBytes(full_buf, max_tail_preview_bytes);
            const truncated_tail = full_buf.len > preview_src.len;
            const outer: state_mod.FoldRail = if (at.in_group) .middle else .none;

            // Count existing non-footer thinking lines in tail_rows for incremental long-line prefix reuse
            var prev_body_count: usize = 0;
            for (row_cache.tail_rows) |tr| {
                if (tr.vkind == .thinking_line and tr.fold_rail != .footer and !std.mem.eql(u8, tr.text, "… (tail truncated)")) {
                    prev_body_count += 1;
                }
            }
            const prev_ta_cap: usize = if (row_cache.tail_arena) |tar| tar.queryCapacity() else std.math.maxInt(usize);
            const can_reuse_prefix = row_cache.tail_valid and
                row_cache.tail_arena != null and
                row_cache.tail_body_w == body_text_w and
                row_cache.tail_card_w == card_w and
                row_cache.tail_working_tenth == null and
                prev_body_count >= 3 and
                prev_ta_cap <= 512 * 1024;

            var reuse_count: usize = 0;
            var resume_off: usize = 0;
            if (can_reuse_prefix) {
                const cand = prev_body_count - 2;
                const cand_off = row_cache.tail_rows[cand].source_offset;
                if (cand_off > 0 and cand_off <= preview_src.len) {
                    reuse_count = cand;
                    resume_off = cand_off;
                }
            }

            if (row_cache.tail_arena == null) {
                row_cache.tail_arena = std.heap.ArenaAllocator.init(l0);
            } else if (reuse_count == 0) {
                _ = row_cache.tail_arena.?.reset(.{ .retain_with_limit = 128 * 1024 });
            }
            const ta = row_cache.tail_arena.?.allocator();
            var tail_list: std.ArrayList(VisualRow) = .empty;
            var tail_body_rows: usize = 0;
            if (reuse_count > 0) {
                try tail_list.appendSlice(ta, row_cache.tail_rows[0..reuse_count]);
                for (tail_list.items) |*kr| {
                    kr.fold_rail = .middle;
                    kr.outer_rail = outer;
                }
                tail_body_rows = reuse_count;
            }
            if (resume_off < preview_src.len) {
                const pend_owned = try ta.dupe(u8, preview_src[resume_off..]);
                const wrapped_p = try wrapTextToWidth(ta, pend_owned, at.think_w);
                const base_ptr = @intFromPtr(pend_owned.ptr);
                for (wrapped_p) |chunk| {
                    const rel_off: usize = if (chunk.len > 0) @intFromPtr(chunk.ptr) - base_ptr else 0;
                    try tail_list.append(ta, .{
                        .vkind = .thinking_line,
                        .turn_num = at.turn_num,
                        .fold_rail = .middle,
                        .in_group = at.in_group,
                        .outer_rail = outer,
                        .text = chunk,
                        .source_id = at.think_fk,
                        .source_offset = resume_off + rel_off,
                    });
                    tail_body_rows += 1;
                }
            }
            if (truncated_tail) {
                try tail_list.append(ta, .{
                    .vkind = .thinking_line,
                    .turn_num = at.turn_num,
                    .fold_rail = .middle,
                    .in_group = at.in_group,
                    .outer_rail = outer,
                    .text = "… (tail truncated)",
                    .source_id = at.think_fk,
                    .source_offset = preview_src.len,
                });
                tail_body_rows += 1;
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
                    .text = state.language().text("Collapse thinking", "收起思考"),
                    .source_id = at.think_fk,
                    .source_offset = tail_body_rows,
                });
            } else if (tail_list.items.len > 0) {
                tail_list.items[tail_list.items.len - 1].fold_rail = .bottom;
            }
            if (at.in_group and tail_list.items.len > 0) {
                tail_list.items[tail_list.items.len - 1].outer_rail = .bottom;
            }
            row_cache.tail_rows = tail_list.items;
            row_cache.tail_generation = md.content_generation;
            row_cache.tail_body_w = body_text_w;
            row_cache.tail_card_w = card_w;
            row_cache.tail_working_tenth = null;
            row_cache.tail_valid = true;
            return;
        }
        row_cache.tail_rows = &.{};
        row_cache.tail_working_tenth = null;
        row_cache.tail_valid = false;
        return;
    }

    const previous = lastKind(row_cache.rows, lastKind(stableRowsOf(row_cache), null));
    const empty_tail = md.line_buf.items.len == 0 or
        (state.focus_layout and pend_kind == .paragraph and std.mem.trimStart(u8, md.line_buf.items, " \t\r").len == 0);
    if (empty_tail) {
        // A newline in an active answer is not a new wait for the model.
        const lines = md.lines.items;
        const awaiting_response = if (state.focus_layout) (previous == .user_message or previous == .user_padding) else lines.len > 0 and switch (lines[lines.len - 1].kind) {
            .paragraph => lines.len >= 2 and lines[lines.len - 2].kind == .user_message and lines[lines.len - 1].text.len == 0,
            .user_message => true,
            .tool_ok, .tool_err, .tool_output, .thinking => true,
            else => false,
        };
        if (is_running and awaiting_response and pend_kind != .thinking and !row_cache.has_active_shimmer) {
            const now_ms = if (state.focus_layout) 0 else md.currentMs();
            const elapsed_ms: u64 = if (state.turn_start_ms > 0 and now_ms >= state.turn_start_ms)
                @intCast(now_ms - state.turn_start_ms)
            else
                0;
            const tenth: u64 = @divFloor(elapsed_ms, 100);
            if (row_cache.tail_valid and
                row_cache.tail_generation == md.content_generation and
                row_cache.tail_body_w == body_text_w and
                row_cache.tail_card_w == card_w and
                row_cache.tail_working_tenth == tenth)
            {
                return;
            }
            if (row_cache.tail_arena == null) {
                row_cache.tail_arena = std.heap.ArenaAllocator.init(l0);
            } else {
                _ = row_cache.tail_arena.?.reset(.{ .retain_with_limit = 128 * 1024 });
            }
            const ta = row_cache.tail_arena.?.allocator();
            const work_txt: []const u8 = if (state.focus_layout) "" else blk: {
                var dur_buf: [32]u8 = undefined;
                const raw = try ta.print("◐ Working · {s}", .{theme.formatDurationCompact(&dur_buf, elapsed_ms)});
                break :blk try truncateUtf8ToWidth(ta, raw, body_text_w);
            };
            var tail_list: std.ArrayList(VisualRow) = .empty;
            if (state.focus_layout) try startWorkbenchBlock(ta, &tail_list, previous, row_cache.total_turns, row_cache.roomy, .activity, lines);
            try tail_list.append(ta, .{
                .vkind = .thinking_header,
                .turn_num = row_cache.total_turns,
                .is_active = true,
                .text = work_txt,
            });
            row_cache.tail_rows = tail_list.items;
            row_cache.tail_generation = md.content_generation;
            row_cache.tail_body_w = body_text_w;
            row_cache.tail_card_w = card_w;
            row_cache.tail_working_tenth = tenth;
            row_cache.tail_valid = true;
            return;
        }
        row_cache.tail_rows = &.{};
        row_cache.tail_working_tenth = null;
        row_cache.tail_valid = false;
        return;
    }
    if (row_cache.tail_valid and
        row_cache.tail_generation == md.content_generation and
        row_cache.tail_body_w == body_text_w and
        row_cache.tail_card_w == card_w and
        row_cache.tail_working_tenth == null)
    {
        return;
    }

    if (row_cache.tail_arena == null) {
        row_cache.tail_arena = std.heap.ArenaAllocator.init(l0);
    } else {
        _ = row_cache.tail_arena.?.reset(.{ .retain_with_limit = 128 * 1024 });
    }
    const ta = row_cache.tail_arena.?.allocator();
    const total_turns = row_cache.total_turns;
    var tail_list: std.ArrayList(VisualRow) = .empty;
    if (state.focus_layout) try startWorkbenchBlock(ta, &tail_list, previous, total_turns, row_cache.roomy, .answer, md.lines.items);
    const gap_len = tail_list.items.len;
    const bounded_buf = boundUtf8PrefixBytes(md.line_buf.items, max_tail_preview_bytes);
    const prose_w = proseWidth(state.focus_layout, card_w, body_text_w);

    const trimmed = std.mem.trimStart(u8, bounded_buf, " \t");
    const fence = std.mem.startsWith(u8, trimmed, "```");
    const possible_fence = trimmed.len > 0 and std.mem.startsWith(u8, "``", trimmed);
    const possible_marker = !md.in_code_fence and trimmed.len > 0 and
        (std.mem.startsWith(u8, "####", trimmed) or std.mem.startsWith(u8, "--", trimmed) or std.mem.eql(u8, trimmed, "+"));
    if (possible_marker or possible_fence) {
        // Do not flash raw block markers before the next character disambiguates them.
    } else if (fence) {
        if (md.in_code_fence) {
            try tail_list.append(ta, .{ .vkind = .code_close, .turn_num = total_turns });
        } else {
            const lang = std.mem.trim(u8, trimmed[3..], " \t\r");
            try tail_list.append(ta, .{ .vkind = .code_open, .turn_num = total_turns, .text = try ta.dupe(u8, lang) });
        }
    } else if (!md.in_code_fence and trimmed.len > 0 and trimmed[0] == '|') {
        // Reuse the committed geometry. Only parse the unfinished row on each
        // frame, without turning a raw pipe-delimited paragraph into a table.
        const geometry = row_cache.tail_table;
        const content = std.mem.trim(u8, trimmed, " \t|:");
        if (!geometry.stacked and content.len > 0) {
            const line = RenderedLine{ .kind = .table_row, .text = try ta.dupe(u8, trimmed) };
            const rows = try formatAlignedTableVisualsCached(null, ta, null, "", &.{line}, body_text_w, null, .{
                .workbench = state.focus_layout,
                .preview = geometry,
            });
            for (rows) |tr| {
                const width = if (tr.is_sep) utf8DisplayWidth(tr.text) else spansDisplayWidth(tr.spans);
                try tail_list.append(ta, .{
                    .vkind = if (tr.is_sep) .table_sep else .table_cells,
                    .turn_num = total_turns,
                    .level = if (tr.is_sep) 0 else geometry.next_level,
                    .table_w = @intCast(@min(width, card_w)),
                    .text = tr.text,
                    .spans = tr.spans,
                });
            }
        }
    } else switch (pend_kind) {
        .code_line => {
            const cur_no: u32 = @intCast(@min(md.pendingCodeLineNo(), @as(usize, std.math.maxInt(u32))));
            const gw = if (state.codeLineNumbers()) codeGutterWidth(cur_no) else 0;
            const code_w = codeContentWidth(card_w, gw);
            const src_c = if (!state.timeline_prefs.wrap_code)
                try ta.dupe(u8, md_mod.boundDisplayWidthPrefix(bounded_buf, code_w + 4).slice)
            else
                try ta.dupe(u8, bounded_buf);
            var ctoks: [Layout.max_code_tokens_per_line]CodeToken = undefined;
            const ccount = tokenizeCodeLine(src_c, &ctoks);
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
        .hr => try tail_list.append(ta, .{ .vkind = .hr, .turn_num = total_turns }),
        .bullet_list, .ordered_list => {
            const raw_p = try ta.dupe(u8, bounded_buf);
            const split_res = try listMarker(ta, raw_p, pend_kind == .bullet_list, prose_w);
            const marker_cols = utf8DisplayWidth(split_res.marker);
            const item_w: usize = prefixedWidth(state.focus_layout, prose_w, marker_cols);
            const cont_spaces = try ta.alloc(u8, marker_cols);
            @memset(cont_spaces, ' ');
            const spans = try enrichSpansWithAutoLinks(ta, null, "", try md_mod.previewInlineMarkdown(ta, split_res.body));
            const wrows = try wrapSpansWithUrlBudget(ta, spans, item_w);
            for (wrows, 0..) |srow, ci| {
                try tail_list.append(ta, .{
                    .vkind = .list_item,
                    .turn_num = total_turns,
                    .prefix = if (ci == 0) split_res.marker else cont_spaces,
                    .spans = srow,
                });
            }
        },
        else => {
            const raw_p = try ta.dupe(u8, bounded_buf);
            const ptrim = std.mem.trimStart(u8, raw_p, " \t");
            const ptext: []const u8 = switch (pend_kind) {
                .heading1 => std.mem.trimStart(u8, ptrim[1..], " "),
                .heading2 => std.mem.trimStart(u8, ptrim[2..], " "),
                .heading3 => std.mem.trimStart(u8, ptrim[3..], " "),
                .heading4 => std.mem.trimStart(u8, ptrim[4..], " "),
                .blockquote => if (ptrim.len > 1) std.mem.trimStart(u8, ptrim[1..], " ") else "",
                else => raw_p,
            };
            const wrap_w: usize = switch (pend_kind) {
                .heading1, .blockquote => prefixedWidth(state.focus_layout, prose_w, 2),
                .table_row => body_text_w,
                else => prose_w,
            };
            // Skip per-character workspace stat/access checks while typing intra-line; workspace links activate at '\n' commit
            const spans = try enrichSpansWithAutoLinks(ta, null, "", try md_mod.previewInlineMarkdown(ta, ptext));
            const wrows = try wrapSpansWithUrlBudget(ta, spans, wrap_w);
            for (wrows, 0..) |srow, ci| {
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
                            .prefix = if (state.focus_layout or lvl != 1) "" else if (ci == 0) "▌ " else "  ",
                            .spans = srow,
                        });
                    },
                    .blockquote => try tail_list.append(ta, .{ .vkind = .blockquote, .turn_num = total_turns, .prefix = "┃ ", .spans = srow }),
                    else => try tail_list.append(ta, .{ .vkind = .paragraph, .turn_num = total_turns, .spans = srow }),
                }
            }
        },
    }

    // Partial Markdown markers may not produce a visible row yet.
    row_cache.tail_rows = if (tail_list.items.len == gap_len) &.{} else tail_list.items;
    row_cache.tail_generation = md.content_generation;
    row_cache.tail_body_w = body_text_w;
    row_cache.tail_card_w = card_w;
    row_cache.tail_working_tenth = null;
    row_cache.tail_valid = true;
}

pub fn visualRowAt(committed: []const VisualRow, tail: []const VisualRow, idx: usize) VisualRow {
    if (idx < committed.len) return committed[idx];
    return tail[idx - committed.len];
}

/// Rows of the active turn that are final and kept across streamed lines (empty unless `stable_valid`).
fn stableRowsOf(cache: *const state_mod.VisualRowCache) []const VisualRow {
    return if (cache.stable_valid) cache.stable_rows.items else &.{};
}

fn stableFocusOf(cache: *const state_mod.VisualRowCache) []const FocusableItem {
    return if (cache.stable_valid) cache.stable_focus_items.items else &.{};
}

pub fn cacheTotalRows(cache: *const state_mod.VisualRowCache) usize {
    return (cache.prefix_rows.len + stableRowsOf(cache).len + cache.rows.len + cache.tail_rows.len + cache.footer_rows.len) -| cache.hidden_rows;
}

pub fn cacheVisualRowAt(cache: *const state_mod.VisualRowCache, visible: usize) VisualRow {
    var idx = visible;
    for (cache.hidden_runs) |run| {
        if (visible < run.visible) break;
        idx += run.len;
    }
    return rawVisualRowAt(cache, idx);
}

fn rawVisualRowAt(cache: *const state_mod.VisualRowCache, idx: usize) VisualRow {
    if (idx < cache.prefix_rows.len) return cache.prefix_rows[idx];
    var rem = idx - cache.prefix_rows.len;
    const stable = stableRowsOf(cache);
    if (rem < stable.len) return stable[rem];
    rem -= stable.len;
    if (rem < cache.rows.len) {
        var vr = cache.rows[rem];
        if (rem + 1 == cache.rows.len and cache.active_thinking.tail_open) {
            const has_live_think_tail = cache.tail_rows.len > 0 and cache.tail_rows[0].vkind == .thinking_line;
            if (has_live_think_tail) {
                if (vr.vkind == .thinking_header) vr.fold_rail = .top;
                if (vr.in_group and vr.outer_rail == .bottom) vr.outer_rail = .middle;
            } else {
                if (vr.vkind == .thinking_line and vr.fold_rail == .middle) vr.fold_rail = .bottom;
                if (vr.in_group and vr.outer_rail == .middle) vr.outer_rail = .bottom;
            }
        }
        return vr;
    }
    rem -= cache.rows.len;
    if (rem < cache.tail_rows.len) return cache.tail_rows[rem];
    rem -= cache.tail_rows.len;
    return cache.footer_rows[rem];
}

// Each prompt moves up by the number of hidden rows preceding it.
fn visibleTurnMeta(cache: *const state_mod.VisualRowCache, meta: TurnVisualMeta) TurnVisualMeta {
    var visible = meta;
    visible.first_row = projectedRow(cache, meta.first_row) orelse meta.first_row;
    return visible;
}

pub fn turnMetaAt(cache: *const state_mod.VisualRowCache, turn_num: usize) TurnVisualMeta {
    if (turn_num < cache.prefix_turn_meta.len) return visibleTurnMeta(cache, cache.prefix_turn_meta[turn_num]);
    if (cache.turn_meta.len > 0 and turn_num == cache.total_turns) return visibleTurnMeta(cache, cache.turn_meta[0]);
    return .{};
}

pub fn turnMetaByTurnId(cache: *const state_mod.VisualRowCache, target_turn_id: u64) TurnVisualMeta {
    if (target_turn_id == 0) {
        if (cache.prefix_turn_meta.len > 0 and cache.prefix_turn_meta[0].has_rows) return cache.prefix_turn_meta[0];
        if (cache.turn_meta.len > 0 and cache.total_turns == 0 and cache.turn_meta[0].has_rows) return cache.turn_meta[0];
        return .{};
    }
    for (cache.prefix_turn_meta, 0..) |tm, idx| {
        if (!tm.has_rows) continue;
        const tid: u64 = if (tm.turn_id > 0) tm.turn_id else @as(u64, @intCast(idx));
        if (tid == target_turn_id) return visibleTurnMeta(cache, tm);
    }
    if (cache.turn_meta.len > 0 and cache.turn_meta[0].has_rows) {
        const tm = cache.turn_meta[0];
        const tid: u64 = if (tm.turn_id > 0) tm.turn_id else @as(u64, @intCast(cache.total_turns));
        if (tid == target_turn_id) return visibleTurnMeta(cache, tm);
    }
    return .{};
}

fn visualRowAuthoritativeTurnId(cache: *const state_mod.VisualRowCache, vr: VisualRow) u64 {
    if (vr.turn_id > 0) return vr.turn_id;
    if (vr.turn_num == 0) return 0;
    const tm = turnMetaAt(cache, vr.turn_num);
    if (tm.turn_id > 0) return tm.turn_id;
    return @as(u64, @intCast(vr.turn_num));
}

pub fn captureScrollAnchor(state: *TuiAppState) void {
    captureScrollAnchorFor(&state.row_cache, &state.timeline_vp, &state.scroll_anchor);
}

/// `cache`, `vp`, and `anchor_out` are borrowed_in_cb for the frame.
pub fn captureScrollAnchorFor(
    cache: *const state_mod.VisualRowCache,
    vp: *const theme.ListViewport,
    anchor_out: *?state_mod.ScrollAnchor,
) void {
    const total = cacheTotalRows(cache);
    if (total == 0) {
        anchor_out.* = null;
        return;
    }
    const off = @min(vp.scroll_offset, total - 1);
    var probe = off;
    const probe_end = @min(total, off + 6);
    var chosen = cacheVisualRowAt(cache, probe);
    while (probe + 1 < probe_end and (chosen.vkind == .blank or chosen.source_id == 0)) {
        probe += 1;
        chosen = cacheVisualRowAt(cache, probe);
    }
    anchor_out.* = .{
        .turn_id = visualRowAuthoritativeTurnId(cache, chosen),
        .block_id = chosen.source_id,
        .source_offset = chosen.source_offset,
        .screen_row = @intCast(probe - off),
    };
}

pub fn restoreScrollAnchor(state: *TuiAppState, anch: state_mod.ScrollAnchor, vis_body_h: u16) void {
    restoreScrollAnchorFor(&state.row_cache, &state.timeline_vp, anch, vis_body_h);
}

/// `cache` and `vp` are borrowed_in_cb for scroll restoration.
pub fn restoreScrollAnchorFor(
    cache: *const state_mod.VisualRowCache,
    vp: *theme.ListViewport,
    anch: state_mod.ScrollAnchor,
    vis_body_h: u16,
) void {
    const total = cacheTotalRows(cache);
    if (total == 0) {
        vp.scroll_offset = 0;
        return;
    }
    const max_off = total -| @as(usize, @max(@as(u16, 1), vis_body_h));

    var start_idx: usize = 0;
    const meta = turnMetaByTurnId(cache, anch.turn_id);
    if (meta.has_rows and meta.first_row < total) {
        start_idx = meta.first_row;
    }

    var best_row: ?usize = null;
    var best_dist: usize = std.math.maxInt(usize);
    var turn_first_row: ?usize = if (meta.has_rows and meta.first_row < total) meta.first_row else null;

    var i = start_idx;
    while (i < total) : (i += 1) {
        const vr = cacheVisualRowAt(cache, i);
        const vr_tid = visualRowAuthoritativeTurnId(cache, vr);
        if (vr_tid > anch.turn_id and best_row != null) break;
        if (turn_first_row == null and vr_tid == anch.turn_id) turn_first_row = i;
        if (anch.block_id != 0 and vr.source_id == anch.block_id) {
            if (vr.source_offset == anch.source_offset) {
                best_row = i;
                best_dist = 0;
                break;
            }
            const dist = if (vr.source_offset > anch.source_offset)
                vr.source_offset - anch.source_offset
            else
                anch.source_offset - vr.source_offset;
            if (best_row == null or dist < best_dist) {
                best_row = i;
                best_dist = dist;
            }
        }
    }

    const target_row = best_row orelse turn_first_row orelse @min(vp.scroll_offset, max_off);
    // A sticky prompt can take the last slot between two frames. Keep the
    // anchored row inside the new body even when the old slot no longer fits.
    const screen_row = @min(anch.screen_row, vis_body_h -| 1);
    vp.scroll_offset = @min(target_row -| screen_row, max_off);
}

// ── Block focus (Alt+Up/Down) and Ctrl+O ─────────────────────────────────────

/// Scrolls the timeline so visual row `idx` is visible (keeps one row for the sticky turn header).
fn ensureRowVisible(state: *TuiAppState, idx: usize) void {
    const h: usize = @max(@as(usize, 1), @as(usize, state.last_body_rows));
    const off = state.timeline_vp.scroll_offset;
    state.auto_scroll = false;
    state.scroll_anchor = null;
    if (idx < off + 1) {
        state.timeline_vp.scroll_offset = idx -| 1;
    } else if (idx >= off + h) {
        state.timeline_vp.scroll_offset = idx + 1 -| h;
    }
    if (state.focus_layout) {
        // Alt+Up/Down can switch targets while another disclosure is still
        // moving. Follow the selected source row through the remaining frames.
        const cache = &state.row_cache;
        cache.follow_after_fold = false;
        const vr = cacheVisualRowAt(cache, idx);
        state.scroll_anchor = .{
            .turn_id = visualRowAuthoritativeTurnId(cache, vr),
            .block_id = vr.source_id,
            .source_offset = vr.source_offset,
            .screen_row = @intCast(idx - state.timeline_vp.scroll_offset),
        };
        state.preserve_scroll_anchor_once = true;
    }
}

fn closingParent(state: *const TuiAppState, row: VisualRow) ?u64 {
    if (!row.in_group or !state.focus_layout) return null;
    const md = &state.md;
    const m = md.metricsFor(row.turn_num) orelse return null;
    if (!m.hasProgress()) return null;
    const first = firstPrompt(md, row.turn_num);
    const start = md.turn_starts.items[first - 1];
    const key = makeFoldKey(2, lineStableId(&md.lines.items[start], start));
    // The current projection still contains children during a close. Keyboard
    // selection observes the requested final disclosure instead.
    const folded = state.foldOverride(key) orelse (state.global_detail_fold != .expanded);
    return if (folded) key else null;
}

/// Moves block focus up or down. A zero step revalidates the current selection.
/// Prefer the last visible block when inspecting history, then fall back to the latest block.
pub fn focusStep(state: *TuiAppState, dir: i32) bool {
    const cache = &state.row_cache;
    var cur: ?u64 = null;
    var cur_row: usize = 0;
    var prev: ?u64 = null;
    var prev_row: usize = 0;
    var next: ?u64 = null;
    var next_row: usize = 0;
    var last: ?u64 = null;
    var last_row: usize = 0;
    var passed_cur = false;
    var visible: ?state_mod.FocusableItem = null;

    const stable_len = stableRowsOf(cache).len;
    const segs = [_]struct { items: []const state_mod.FocusableItem, base: usize }{
        .{ .items = cache.prefix_focus_items, .base = 0 },
        .{ .items = stableFocusOf(cache), .base = cache.prefix_rows.len },
        .{ .items = cache.focus_items, .base = cache.prefix_rows.len + stable_len },
    };
    for (segs) |seg| {
        for (seg.items) |it| {
            const k = it.key;
            // Keyboard navigation must see the same rows as hit testing and
            // painting, including the offset of rows below a moving group.
            const offset = seg.base + it.row;
            const raw_row = if (offset >= cache.prefix_rows.len + stable_len + cache.rows.len)
                offset + cache.tail_rows.len
            else
                offset;
            const global_row = projectedRow(cache, raw_row) orelse continue;
            if (closingParent(state, rawVisualRowAt(cache, raw_row))) |parent| {
                if (state.focus_key == k and parent != k) {
                    state.focus_key = parent;
                    return focusStep(state, 0);
                }
                continue;
            }
            last = k;
            last_row = global_row;
            if (global_row >= cache.last_scroll_offset and global_row < cache.last_scroll_offset + cache.last_vis_body_h) {
                visible = .{ .key = k, .row = global_row, .folded = it.folded };
            }
            if (state.focus_key) |fk| {
                if (k == fk) {
                    cur = k;
                    cur_row = global_row;
                    passed_cur = true;
                    continue;
                }
                if (!passed_cur) {
                    prev = k;
                    prev_row = global_row;
                } else if (next == null) {
                    next = k;
                    next_row = global_row;
                }
            }
        }
    }
    const target_row: usize = if (cur == null) blk: {
        if (visible) |item| {
            state.focus_key = item.key;
            break :blk item.row;
        }
        state.focus_key = last orelse return false;
        break :blk last_row;
    } else if (dir == 0) cur_row else if (dir < 0) blk: {
        state.focus_key = prev orelse cur.?;
        break :blk if (prev != null) prev_row else cur_row;
    } else blk: {
        state.focus_key = next orelse cur.?;
        break :blk if (next != null) next_row else cur_row;
    };
    ensureRowVisible(state, target_row);
    return true;
}

/// Toggles the focused block (Enter/Space). Returns false when no block is focused or it vanished.
pub fn focusToggle(l0: std.mem.Allocator, state: *TuiAppState) !bool {
    const fk = state.focus_key orelse return false;
    for (state.row_cache.prefix_focus_items) |it| {
        if (it.key == fk) {
            try toggleBlock(l0, state, fk, it.folded);
            return true;
        }
    }
    for (stableFocusOf(&state.row_cache)) |it| {
        if (it.key == fk) {
            try toggleBlock(l0, state, fk, it.folded);
            return true;
        }
    }
    for (state.row_cache.focus_items) |it| {
        if (it.key == fk) {
            try toggleBlock(l0, state, fk, it.folded);
            return true;
        }
    }
    // A temporarily empty header is still the target of Enter.
    for (state.md.turn_starts.items, 1..) |_, n| {
        if (ownsProgressFocus(state, n)) return true;
    }
    return false;
}

// Only the visible disclosure moves. The expanded layout and its source ids
// stay intact, so a second click can reverse from the current reveal.
fn startFoldMotion(state: *TuiAppState, clicked: ?u64) void {
    const old = state.fold_motion;
    state.fold_motion = null;
    if (!state.focus_layout or state.child_view.active or !state.shimmer_enabled or
        !state.pacer.smooth or state.pending_approval != null or state.pending_question != null or
        (state.md.clock_override_ms == null and state.md.io_opt == null)) return;
    const cache = &state.row_cache;
    const first = cache.last_scroll_offset;
    var i = @min(cacheTotalRows(cache), first + cache.last_vis_body_h);
    while (i > first) {
        i -= 1;
        const row = cacheVisualRowAt(cache, i);
        if (row.vkind != .turn_progress) continue;
        const key = row.fold_key orelse continue;
        if (clicked != null and clicked.? != key) continue;
        // Ctrl+O restores individual choices. A manually opened turn may
        // remain open throughout both presses.
        const opening = !progressFolded(state, key);
        const now = state.md.currentMs();
        // Reverse from the last frame the user actually saw, even if the
        // terminal delivered the click between two scheduled frames.
        const reversing = old != null and old.?.key == key;
        // A second toggle in the same input batch cancels a transition
        // that never painted. The cached row is still the starting state.
        if (reversing and old.?.painted_rows == null and opening != old.?.opening) return;
        if (!reversing and opening != row.fold_is_folded) continue;
        state.fold_motion = .{
            .key = key,
            .turn = row.turn_num,
            .opening = opening,
            .global = clicked == null,
            .start_ms = now,
            .from = if (opening) 0 else 1000,
            .painted_rows = if (reversing) old.?.painted_rows else null,
        };
        return;
    }
}

pub fn advanceFoldMotion(state: *TuiAppState) void {
    const motion = state.fold_motion orelse return;
    const f = motion.fraction(state.md.currentMs());
    if (f == @as(u16, if (motion.opening) 1000 else 0) or state.child_view.active or
        state.pending_approval != null or state.pending_question != null or !state.shimmer_enabled or !state.pacer.smooth)
    {
        state.fold_motion = null;
        if (!motion.opening) state.fold_override_gen +%= 1;
    }
}

fn projectedRow(cache: *const state_mod.VisualRowCache, raw: usize) ?usize {
    var visible = raw;
    for (cache.hidden_runs) |run| {
        if (raw < run.raw) break;
        if (raw - run.raw < run.len) return null;
        visible -= run.len;
    }
    return visible;
}

pub fn projectFoldMotion(l0: std.mem.Allocator, state: *TuiAppState) !void {
    const cache = &state.row_cache;
    cache.hidden_runs = &.{};
    cache.hidden_rows = 0;
    const runs = &state.fold_ranges;
    runs.clearRetainingCapacity();
    const motion = &(state.fold_motion orelse return);
    const total = cacheTotalRows(cache);
    const first_turn = firstPrompt(&state.md, motion.turn);
    var last_turn = first_turn;
    while (state.md.metricsFor(last_turn + 1)) |m| {
        if (!m.continues_previous) break;
        last_turn += 1;
    }
    var i = turnMetaAt(cache, first_turn).first_row;
    while (i < total) : (i += 1) {
        const row = rawVisualRowAt(cache, i);
        if (row.turn_num > last_turn) return;
        if (row.fold_key != motion.key) continue;
        // Reveal child rows in order even when prose separates tool calls.
        // Prose and the reply receipt always stay visible.
        var count: usize = 0;
        i += 1;
        while (i < total) : (i += 1) {
            const child = rawVisualRowAt(cache, i);
            if (child.turn_num > last_turn or child.turn_num < first_turn) break;
            if (!child.in_group) continue;
            if (runs.getLastOrNull()) |last| {
                if (last.raw + last.len == i) {
                    runs.items[runs.items.len - 1].len += 1;
                    count += 1;
                    continue;
                }
            }
            try runs.append(l0, .{ .raw = i, .visible = 0, .len = 1 });
            count += 1;
        }
        const visible: u16 = @intCast(@min(count, cache.last_vis_body_h));
        if (motion.rows == null) {
            motion.rows = visible;
            // Rebase the previous frame's row count on the new group size.
            // A stream can grow between the click and this first layout.
            if (motion.painted_rows) |previous| {
                if (visible != 0) motion.from = @intCast((@as(u32, @min(previous, visible)) * 1000 + visible / 2) / visible);
            }
        }
        // Appended deltas must not make a closing group grow again.
        const span = if (motion.opening) visible else @min(visible, motion.rows.?);
        var shown = (@as(usize, span) * motion.fraction(state.md.currentMs()) + 500) / 1000;
        motion.painted_rows = @intCast(shown);
        var first: usize = 0;
        for (runs.items) |*run| {
            const reveal = @min(shown, run.len);
            run.raw += reveal;
            run.len -= reveal;
            shown -= reveal;
            if (run.len == 0) first += 1;
            run.visible = run.raw - cache.hidden_rows;
            cache.hidden_rows += run.len;
        }
        cache.hidden_runs = runs.items[first..];
        return;
    }
}

pub fn toggleBlock(l0: std.mem.Allocator, state: *TuiAppState, key: u64, folded: bool) !void {
    return toggleBlockAt(l0, state, key, folded, 0);
}

pub fn toggleBlockAt(l0: std.mem.Allocator, state: *TuiAppState, key: u64, folded: bool, source_id: u64) !void {
    const opening = if (state.fold_motion) |m| (if (m.key == key) !m.opening else folded) else folded;
    try state.toggleFoldOverride(l0, key, opening);
    if (opening) anchorExpansion(state, key, source_id);
    startFoldMotion(state, key);
}

/// Preserve the clicked header (or the last visible folded activity for Ctrl+O)
/// before expanding it. Borrowed state only, no pointers into a rebuilt arena.
fn anchorExpansion(state: *TuiAppState, clicked: ?u64, source_id: u64) void {
    if (!state.focus_layout) return;
    const child = state.child_view.active;
    const cache = if (child) &state.child_view.row_cache else &state.row_cache;
    const follow = if (child) &state.child_view.auto_scroll else &state.auto_scroll;
    const anchor = if (child) &state.child_view.scroll_anchor else &state.scroll_anchor;
    // Keyboard inspection suspends auto-follow. Its exact row still needs
    // anchoring when a shared disclosure reveals activity above that row.
    if (!follow.* and clicked == null and state.focus_key == null) return;
    const inspecting = !child and state.focus_key != null;
    const first = if (inspecting and source_id == 0) state.timeline_vp.scroll_offset else cache.last_scroll_offset;
    var i = @min(cacheTotalRows(cache), first + cache.last_vis_body_h);
    while (i > first) {
        i -= 1;
        const vr = cacheVisualRowAt(cache, i);
        if (vr.fold_key == null or vr.source_id == 0) continue;
        // A global toggle also moves already-open headers when a preceding
        // turn changes height. Keep the inspected header in place both ways.
        if (!vr.fold_is_folded and !inspecting) continue;
        if (clicked) |key| {
            if (vr.fold_key != key) continue;
            if (source_id != 0 and vr.source_id != source_id) continue;
            if (source_id == 0 and vr.no_focus) continue;
        } else if (state.focus_key) |fk| {
            if (vr.fold_key != fk or vr.no_focus) continue;
        } else switch (vr.vkind) {
            .turn_progress, .activity_summary, .thinking_header, .tool_header => {},
            else => continue,
        }
        anchor.* = .{
            .turn_id = visualRowAuthoritativeTurnId(cache, vr),
            .block_id = vr.source_id,
            .source_offset = vr.source_offset,
            .screen_row = @intCast(i - first),
        };
        if (follow.*) cache.follow_after_fold = true;
        if (inspecting) state.preserve_scroll_anchor_once = true;
        follow.* = false;
        return;
    }
}

/// Ctrl+O returns the workbench to its saved disclosures on the second
/// press. Legacy timelines retain their three-state cycle.
pub fn toggleLatestActivity(l0: std.mem.Allocator, state: *TuiAppState) !bool {
    _ = l0;
    const progress = state.focus_layout and for (state.md.turn_metrics.items) |*m| {
        if (m.hasProgress()) break true;
    } else false;
    const opening = state.global_detail_fold == .inherit or (progress and state.global_detail_fold == .collapsed);
    if (opening or state.focus_key != null) anchorExpansion(state, null, 0);
    if (progress and state.global_detail_fold == .expanded) {
        // Return to the user's own disclosure choices on the second press.
        state.cycleDetailFold();
        state.setGlobalDetailFold(.inherit);
    } else {
        if (opening and state.global_detail_fold == .collapsed) state.setGlobalDetailFold(.inherit);
        state.cycleDetailFold();
    }
    startFoldMotion(state, null);
    if (progress and state.focus_key != null) _ = focusStep(state, 0);
    return true;
}

// ── Tests: the closed-prefix cache of the active turn must be invisible ──────────────────────────

const StableFixture = struct {
    gpa: std.mem.Allocator,
    st: TuiAppState,
    /// Incremental states keep their caches between steps; reference states are invalidated before each rebuild.
    fn init(gpa: std.mem.Allocator) StableFixture {
        var st = TuiAppState.init(false);
        st.focus_layout = true;
        st.view_mode = .compact;
        st.is_running = true;
        st.md.clock_override_ms = 1_000;
        return .{ .gpa = gpa, .st = st };
    }

    fn deinit(self: *StableFixture) void {
        self.st.deinit(self.gpa);
    }

    fn rebuild(self: *StableFixture, full: bool) !void {
        const rc = &self.st.row_cache;
        if (full) rc.invalidate();
        const card_w: u16 = 60;
        const body_w: usize = 58;
        const key: VisualRowCacheKey = .{
            .committed_generation = self.st.md.committed_generation,
            .card_w = card_w,
            .body_text_w = body_w,
            .view_mode = self.st.view_mode,
            .is_running = self.st.is_running,
            .valid = true,
        };
        try rebuildVisualRowCache(self.gpa, &self.st, key, body_w, card_w);
        try rebuildTailRows(self.gpa, &self.st, body_w, card_w);
    }
};

const StableOp = enum { text, text_partial, thinking, tool_start, tool_end, tool_end_err, new_turn, flush, finalize, fence, table, list };

fn applyStableOp(st: *TuiAppState, gpa: std.mem.Allocator, op: StableOp, n: usize) !void {
    var buf: [96]u8 = undefined;
    const md = &st.md;
    md.clock_override_ms = 1_000 + @as(i64, @intCast(n)) * 37;
    switch (op) {
        .text => try md.feedText(gpa, try std.fmt.bufPrint(&buf, "Paragraph {d} with **bold** and `code` and https://example.com/{d}\n", .{ n, n })),
        .text_partial => try md.feedText(gpa, try std.fmt.bufPrint(&buf, "partial {d} words ", .{n})),
        .thinking => try md.feedThinking(gpa, try std.fmt.bufPrint(&buf, "thinking step {d}\n", .{n})),
        .tool_start => try md.appendToolStartWithId(gpa, try std.fmt.bufPrint(&buf, "call{d}", .{n}), "bash"),
        .tool_end, .tool_end_err => {
            // Close the oldest running tool, if any.
            for (md.lines.items) |ln| {
                if (ln.kind == .tool_running) {
                    try md.appendToolEndWithId(gpa, ln.callIdSlice(), "bash", op == .tool_end_err, "out1\nout2\nout3\n");
                    break;
                }
            }
        },
        .new_turn => {
            // A finished turn leaves no running tools or open thinking behind, as in the real client.
            try md.finalizeIncompleteTurn(gpa, .completed);
            try md.appendUserMessage(gpa, try std.fmt.bufPrint(&buf, "question number {d}", .{n}));
        },
        .flush => try md.flushPending(gpa),
        .finalize => try md.finalizeIncompleteTurn(gpa, .completed),
        .fence => try md.feedText(gpa, "```zig\nconst a = 1;\nconst b = 2;\n```\n"),
        .table => try md.feedText(gpa, "| A | B |\n| - | - |\n| 1 | 2 |\n| 3 | 4 |\nafter table\n"),
        .list => try md.feedText(gpa, "- item one\n- item two with `code`\n1. first\n2. second\n"),
    }
}

fn expectSameCaches(inc: *const VisualRowCache, full: *const VisualRowCache, label: []const u8) !void {
    const n = cacheTotalRows(full);
    std.testing.expectEqual(n, cacheTotalRows(inc)) catch |e| {
        std.debug.print("row count mismatch at {s}\n", .{label});
        for (0..@max(n, cacheTotalRows(inc))) |i| {
            const a: ?VisualRow = if (i < n) cacheVisualRowAt(full, i) else null;
            const b: ?VisualRow = if (i < cacheTotalRows(inc)) cacheVisualRowAt(inc, i) else null;
            std.debug.print("  {d:>3} full={s:<14} inc={s:<14} | {s}\n", .{ i, if (a) |r| @tagName(r.vkind) else "-", if (b) |r| @tagName(r.vkind) else "-", if (b) |r| r.text else "" });
        }
        return e;
    };
    for (0..n) |i| {
        std.testing.expectEqualDeep(cacheVisualRowAt(full, i), cacheVisualRowAt(inc, i)) catch |e| {
            std.debug.print("row {d} of {d} differs at {s}\n", .{ i, n, label });
            return e;
        };
    }
    try std.testing.expectEqualDeep(full.turn_meta, inc.turn_meta);
    try std.testing.expectEqualDeep(full.prefix_turn_meta, inc.prefix_turn_meta);
    // Focus order and global rows, flattened across prefix / stable / open segments.
    const fsegs = [_][]const FocusableItem{ full.prefix_focus_items, stableFocusOf(full), full.focus_items };
    const fbase = [_]usize{ 0, full.prefix_rows.len, full.prefix_rows.len + stableRowsOf(full).len };
    const isegs = [_][]const FocusableItem{ inc.prefix_focus_items, stableFocusOf(inc), inc.focus_items };
    const ibase = [_]usize{ 0, inc.prefix_rows.len, inc.prefix_rows.len + stableRowsOf(inc).len };
    var fi: usize = 0;
    var ii: usize = 0;
    var fseg: usize = 0;
    var iseg: usize = 0;
    while (true) {
        while (fseg < 3 and fi >= fsegs[fseg].len) : (fseg += 1) fi = 0;
        while (iseg < 3 and ii >= isegs[iseg].len) : (iseg += 1) ii = 0;
        if (fseg >= 3 or iseg >= 3) {
            try std.testing.expect(fseg >= 3 and iseg >= 3);
            break;
        }
        const a = fsegs[fseg][fi];
        const b = isegs[iseg][ii];
        try std.testing.expectEqual(a.key, b.key);
        try std.testing.expectEqual(a.folded, b.folded);
        try std.testing.expectEqual(fbase[fseg] + a.row, ibase[iseg] + b.row);
        fi += 1;
        ii += 1;
    }
}

test "layout: closed-prefix cache of the active turn matches a from-scratch layout under random streaming" {
    const gpa = std.testing.allocator;
    var inc = StableFixture.init(gpa);
    defer inc.deinit();
    var full = StableFixture.init(gpa);
    defer full.deinit();
    for ([_]*StableFixture{ &inc, &full }) |f| try f.st.md.appendUserMessage(gpa, "first question");

    var prng = std.Random.DefaultPrng.init(0x5eed_cafe);
    const rnd = prng.random();
    const ops = std.enums.values(StableOp);
    var label_buf: [48]u8 = undefined;
    for (0..400) |step| {
        // Weighted toward plain text so long closed prefixes build up between the rarer structural ops.
        const op: StableOp = if (rnd.intRangeLessThan(u8, 0, 10) < 5) .text else ops[rnd.intRangeLessThan(usize, 0, ops.len)];
        for ([_]*StableFixture{ &inc, &full }) |f| {
            f.st.row_cache.setRoomy((step / 80) % 2 == 0);
            try applyStableOp(&f.st, gpa, op, step);
        }
        const label = try std.fmt.bufPrint(&label_buf, "step {d} op {s}", .{ step, @tagName(op) });
        try inc.rebuild(false);
        try full.rebuild(true);
        try expectSameCaches(&inc.st.row_cache, &full.st.row_cache, label);
    }
    try std.testing.expect(inc.st.row_cache.stable_hits > 50);
}

test "layout: closed-prefix cache survives fold toggles, width changes and rewinds" {
    const gpa = std.testing.allocator;
    var inc = StableFixture.init(gpa);
    defer inc.deinit();
    try inc.st.md.appendUserMessage(gpa, "question");
    for (0..40) |i| try applyStableOp(&inc.st, gpa, .text, i);
    try applyStableOp(&inc.st, gpa, .fence, 41);
    for (0..10) |i| try applyStableOp(&inc.st, gpa, .text, 50 + i);
    try inc.rebuild(false);
    try std.testing.expect(inc.st.row_cache.stable_valid);
    const stable_len = inc.st.row_cache.stable_rows.items.len;
    try std.testing.expect(stable_len > 40);

    // Same key and no edits: a streamed line resumes the stable rows instead of restarting.
    try applyStableOp(&inc.st, gpa, .text, 60);
    try inc.rebuild(false);
    try std.testing.expect(inc.st.row_cache.stable_valid and inc.st.row_cache.stable_rows.items.len > stable_len);
    const hits = inc.st.row_cache.stable_hits;
    try applyStableOp(&inc.st, gpa, .text, 61);
    try inc.rebuild(false);
    try std.testing.expectEqual(hits + 1, inc.st.row_cache.stable_hits);

    // An in-place edit (tool end rewrites an earlier line) drops the stable rows.
    try applyStableOp(&inc.st, gpa, .tool_start, 70);
    try applyStableOp(&inc.st, gpa, .text, 71);
    try applyStableOp(&inc.st, gpa, .tool_end, 72);
    try applyStableOp(&inc.st, gpa, .text, 73);
    try inc.rebuild(false);
    var ref = StableFixture.init(gpa);
    defer ref.deinit();
    // Rebuild the identical stream in a reference state and compare.
    try ref.st.md.appendUserMessage(gpa, "question");
    for (0..40) |i| try applyStableOp(&ref.st, gpa, .text, i);
    try applyStableOp(&ref.st, gpa, .fence, 41);
    for (0..10) |i| try applyStableOp(&ref.st, gpa, .text, 50 + i);
    for ([_]usize{ 60, 61 }) |n| try applyStableOp(&ref.st, gpa, .text, n);
    try applyStableOp(&ref.st, gpa, .tool_start, 70);
    try applyStableOp(&ref.st, gpa, .text, 71);
    try applyStableOp(&ref.st, gpa, .tool_end, 72);
    try applyStableOp(&ref.st, gpa, .text, 73);
    try ref.rebuild(true);
    try expectSameCaches(&inc.st.row_cache, &ref.st.row_cache, "after tool end");

    // Toggling a detail override bumps the fold generation and must not leave stale rows.
    inc.st.fold_override_gen +%= 1;
    inc.st.timeline_prefs_gen +%= 1;
    try inc.rebuild(false);
    ref.st.fold_override_gen +%= 1;
    ref.st.timeline_prefs_gen +%= 1;
    try ref.rebuild(true);
    try expectSameCaches(&inc.st.row_cache, &ref.st.row_cache, "after prefs bump");

    // Session rewind to an earlier length.
    inc.st.md.reset(gpa);
    try inc.rebuild(false);
    try std.testing.expectEqual(@as(usize, 0), cacheTotalRows(&inc.st.row_cache));
}

test "layout: fast inline scan, ASCII span wrap, lazy auto-link passthrough and path extension lookup preserve exact semantics" {
    const gpa = std.testing.allocator;

    // 1. Plain line with no markdown delimiters takes the single-span fast path and zero-alloc link passthrough.
    var ca_count = mem_mod.CountingAllocator.init(gpa);
    const ca = ca_count.allocator();
    const plain = try parseInlineMarkdown(gpa, "Plain English sentence without links or styling");
    defer gpa.free(plain);
    try std.testing.expectEqual(@as(usize, 1), plain.len);
    ca_count.resetCounts();
    const passthrough = try enrichSpansWithAutoLinks(ca, null, "", plain);
    try std.testing.expectEqual(@as(usize, 0), ca_count.alloc_calls);
    try std.testing.expectEqual(plain.ptr, passthrough.ptr);

    // 2. Link-bearing span materializes only when a URL is actually present.
    const with_url = try parseInlineMarkdown(gpa, "Read **guide** at https://example.com/a.zig:12 today.");
    defer gpa.free(with_url);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const enriched = try enrichSpansWithAutoLinks(arena.allocator(), null, "", with_url);
    try std.testing.expect(enriched.len > with_url.len);
    var found_uri = false;
    for (enriched) |sp| {
        if (std.mem.eql(u8, sp.uri, "https://example.com/a.zig:12")) found_uri = true;
    }
    try std.testing.expect(found_uri);

    // 3. Combining marks at the exact column boundary and CJK/emoji right before delimiters.
    const comb = "abcde\u{0301}fg";
    const comb_spans = try parseInlineMarkdown(gpa, comb);
    defer gpa.free(comb_spans);
    const comb_rows = try wrapSpansToWidth(gpa, comb_spans, 5);
    defer md_mod.freeWrappedSpanRows(gpa, comb_rows);
    try std.testing.expectEqual(@as(usize, 2), comb_rows.len);
    try std.testing.expectEqualStrings("abcde\u{0301}", comb_rows[0][0].text);
    try std.testing.expectEqualStrings("fg", comb_rows[1][0].text);

    const cjk_md = try parseInlineMarkdown(gpa, "你好🚀**世界**与`代码`");
    defer gpa.free(cjk_md);
    try std.testing.expectEqual(@as(usize, 4), cjk_md.len);
    try std.testing.expectEqual(InlineSpanKind.bold, cjk_md[1].kind);
    try std.testing.expectEqualStrings("世界", cjk_md[1].text);
    try std.testing.expectEqual(InlineSpanKind.code, cjk_md[3].kind);

    // 4. Path-extension table covers all 21 extensions and rejects bare ".zig".
    for ([_][]const u8{
        "a.c",    "a.h",    "a.py",   "a.md",    "a.ts",  "a.js",  "a.sh",   "a.rs",   "a.go",
        "a.zig",  "a.tsx",  "a.jsx",  "a.txt",   "a.yml", "a.css", "a.json", "a.toml", "a.yaml",
        "a.html", "a.lock", "a.conf", "x.y.zig",
    }) |ok_name| try std.testing.expect(hasPathLikeExt(ok_name));
    for ([_][]const u8{ "", ".zig", "zig", "foo.bar", "foo.tar.gz" }) |bad_name| {
        try std.testing.expect(!hasPathLikeExt(bad_name));
    }

    // 5. Cross-span URL / word moves whole onto the next line instead of stranding "URL: h" + "ttps://...".
    var url_arena = std.heap.ArenaAllocator.init(gpa);
    defer url_arena.deinit();
    const url_ua = url_arena.allocator();
    const url_line = "Check this repository file URL: https://raw.githubusercontent.com/org/repo/main/src/tui.zig";
    const url_spans = try enrichSpansWithAutoLinks(url_ua, null, "", try parseInlineMarkdown(url_ua, url_line));
    const url_rows = try wrapSpansWithUrlBudget(url_ua, url_spans, 74);
    try std.testing.expectEqual(@as(usize, 2), url_rows.len);
    try std.testing.expectEqualStrings("Check this repository file URL:", url_rows[0][0].text);
    try std.testing.expectEqualStrings("https://raw.githubusercontent.com/org/repo/main/src/tui.zig", url_rows[1][0].text);

    // 6. Output controls stay actionable at narrow widths without claiming Enter.
    var narrow = TuiAppState.init(false);
    defer narrow.deinit(gpa);
    narrow.focus_layout = true;
    narrow.panel.config_fields[comp.ConfigFieldId.language.idx()].selected_opt = 1; // .en
    narrow.timeline_prefs.detail.tools = .{ .placement = .separate, .details = .expanded };
    try narrow.md.appendUserMessage(gpa, "run tool");
    try narrow.md.appendToolStartWithId(gpa, "c40", "read");
    try narrow.md.appendToolEndWithId(gpa, "c40", "read", false, "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12\nl13\nl14\nl15\n");
    for ([_]u16{ 34, 35, 36, 38 }) |card_w| {
        const nkey: VisualRowCacheKey = .{
            .committed_generation = narrow.md.committed_generation,
            .card_w = card_w,
            .body_text_w = card_w - 2,
            .view_mode = narrow.view_mode,
            .valid = true,
        };
        try rebuildVisualRowCache(gpa, &narrow, nkey, card_w - 2, card_w);
        const expected = "Show 5 more lines";
        var saw_hint = false;
        for (0..cacheTotalRows(&narrow.row_cache)) |ri| {
            const vr = cacheVisualRowAt(&narrow.row_cache, ri);
            if (vr.vkind == .tool_output and vr.fold_key != null) {
                try std.testing.expect(utf8DisplayWidth(vr.text) <= card_w - 1);
                try std.testing.expectEqualStrings(expected, vr.text);
                saw_hint = true;
            }
        }
        try std.testing.expect(saw_hint);
    }
}
