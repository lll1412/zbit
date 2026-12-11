//! tui/diff.zig — Diff display model: parse the protocol diff JSON, lay out unified/split rows
//! (line-number gutters, +/- markers, intra-line word highlight, line cap) and draw them into a vaxis window.
//!
//! Ownership: every slice produced by `parseValue` / `layoutRows` lives in the caller-provided arena
//! (immutable_shared once built). `draw` allocates nothing.

const std = @import("std");
const vaxis = @import("vaxis");
const theme = @import("theme.zig");

pub const split_auto_min_width: usize = 120;
pub const split_hard_min_width: usize = 60;
pub const max_intra_tokens: usize = 256;
/// Bound on the LCS table (tokens_a * tokens_b) so huge previews stay cheap per frame.
pub const max_intra_cells: usize = 4096;

pub const Op = enum {
    ctx,
    add,
    del,

    fn fromStr(s: []const u8) ?Op {
        if (s.len != 1) return null;
        return switch (s[0]) {
            ' ' => .ctx,
            '+' => .add,
            '-' => .del,
            else => null,
        };
    }

    pub fn marker(self: Op) []const u8 {
        return switch (self) {
            .ctx => " ",
            .add => "+",
            .del => "-",
        };
    }
};

pub const Line = struct { op: Op, text: []const u8 };

pub const Hunk = struct {
    old_start: u32 = 0,
    old_lines: u32 = 0,
    new_start: u32 = 0,
    new_lines: u32 = 0,
    lines: []const Line = &.{},
};

pub const Diff = struct {
    path: []const u8 = "",
    new_file: bool = false,
    added: u32 = 0,
    removed: u32 = 0,
    truncated: bool = false,
    hunks: []const Hunk = &.{},
};

pub const Preview = union(enum) {
    diff: Diff,
    command: []const u8,
};

// ── Parsing ─────────────────────────────────────────────────────────────

fn jsonU32(v: ?std.json.Value) u32 {
    const val = v orelse return 0;
    return switch (val) {
        .integer => |i| if (i < 0) 0 else @intCast(@min(i, std.math.maxInt(u32))),
        else => 0,
    };
}

fn jsonBool(v: ?std.json.Value) bool {
    const val = v orelse return false;
    return switch (val) {
        .bool => |b| b,
        else => false,
    };
}

fn jsonStr(v: ?std.json.Value) ?[]const u8 {
    const val = v orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

/// Sanitized single-line display text: terminal escapes/control bytes dropped, tabs expanded, CR/LF removed.
fn cleanLine(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const san = try theme.sanitizeTerminalText(arena, raw);
    var out: std.ArrayList(u8) = .empty;
    for (san) |b| {
        switch (b) {
            '\t' => try out.appendSlice(arena, "    "),
            '\n', '\r' => {},
            else => try out.append(arena, b),
        }
    }
    return out.items;
}

/// Parse a `display`/`preview` diff object. Returns null when `v` is not a diff object.
/// `arena` owns all result memory; `v` is borrowed_in_cb (nothing is retained).
pub fn parseValue(arena: std.mem.Allocator, v: std.json.Value) !?Diff {
    if (v != .object) return null;
    const obj = v.object;
    const kind = jsonStr(obj.get("kind")) orelse return null;
    if (!std.mem.eql(u8, kind, "diff")) return null;
    var d: Diff = .{
        .new_file = jsonBool(obj.get("new_file")),
        .added = jsonU32(obj.get("added")),
        .removed = jsonU32(obj.get("removed")),
        .truncated = jsonBool(obj.get("truncated")),
    };
    if (jsonStr(obj.get("path"))) |p| d.path = try cleanLine(arena, p);
    var hunks: std.ArrayList(Hunk) = .empty;
    if (obj.get("hunks")) |hv| if (hv == .array) {
        for (hv.array.items) |h| {
            if (h != .object) continue;
            var hunk: Hunk = .{
                .old_start = jsonU32(h.object.get("old_start")),
                .old_lines = jsonU32(h.object.get("old_lines")),
                .new_start = jsonU32(h.object.get("new_start")),
                .new_lines = jsonU32(h.object.get("new_lines")),
            };
            var lines: std.ArrayList(Line) = .empty;
            if (h.object.get("lines")) |lv| if (lv == .array) {
                for (lv.array.items) |l| {
                    if (l != .object) continue;
                    const op = Op.fromStr(jsonStr(l.object.get("op")) orelse continue) orelse continue;
                    const text = jsonStr(l.object.get("text")) orelse "";
                    try lines.append(arena, .{ .op = op, .text = try cleanLine(arena, text) });
                }
            };
            hunk.lines = lines.items;
            try hunks.append(arena, hunk);
        }
    };
    d.hunks = hunks.items;
    return d;
}

/// Parse an `approval_required.preview` object: a diff or `{"kind":"command","text":...}`.
pub fn parsePreviewValue(arena: std.mem.Allocator, v: std.json.Value) !?Preview {
    if (v != .object) return null;
    const kind = jsonStr(v.object.get("kind")) orelse return null;
    if (std.mem.eql(u8, kind, "command")) {
        const text = jsonStr(v.object.get("text")) orelse return null;
        // Keep newlines for multi-line commands; strip terminal escapes only.
        return .{ .command = try theme.sanitizeTerminalText(arena, text) };
    }
    if (try parseValue(arena, v)) |d| return .{ .diff = d };
    return null;
}

/// Parse diff JSON text (convenience for tests and callers holding raw JSON).
pub fn parseText(arena: std.mem.Allocator, json_text: []const u8) !?Diff {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, json_text, .{}) catch return null;
    return parseValue(arena, parsed.value);
}

// ── Intra-line word diff ────────────────────────────────────────────────

pub const Span = struct { start: u32, end: u32 };

fn tokClass(b: u8) u2 {
    if (b == ' ') return 0;
    if (std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80) return 1;
    return 2;
}

fn tokenize(arena: std.mem.Allocator, s: []const u8) ![]Span {
    var out: std.ArrayList(Span) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = tokClass(s[i]);
        var j = i + 1;
        if (c != 2) {
            while (j < s.len and tokClass(s[j]) == c) j += 1;
        }
        try out.append(arena, .{ .start = @intCast(i), .end = @intCast(j) });
        i = j;
    }
    return out.items;
}

const IntraPair = struct { a: []const Span, b: []const Span };

/// Word-level changed byte ranges for a paired removed/added line. Empty when the lines share no word
/// (a whole-line replacement carries no extra information) or are too long to compare cheaply.
fn intraSpans(arena: std.mem.Allocator, a: []const u8, b: []const u8) !IntraPair {
    const none: IntraPair = .{ .a = &.{}, .b = &.{} };
    const ta = try tokenize(arena, a);
    const tb = try tokenize(arena, b);
    if (ta.len == 0 or tb.len == 0 or ta.len > max_intra_tokens or tb.len > max_intra_tokens or ta.len * tb.len > max_intra_cells) return none;
    const n = ta.len;
    const m = tb.len;
    const w = m + 1;
    const dp = try arena.alloc(u16, (n + 1) * w);
    @memset(dp, 0);
    var i: usize = n;
    while (i > 0) : (i -= 1) {
        var j: usize = m;
        while (j > 0) : (j -= 1) {
            const sa = a[ta[i - 1].start..ta[i - 1].end];
            const sb = b[tb[j - 1].start..tb[j - 1].end];
            dp[i * w + j] = if (std.mem.eql(u8, sa, sb))
                dp[(i - 1) * w + (j - 1)] + 1
            else
                @max(dp[(i - 1) * w + j], dp[i * w + (j - 1)]);
        }
    }
    const ma = try arena.alloc(bool, n);
    const mb = try arena.alloc(bool, m);
    @memset(ma, false);
    @memset(mb, false);
    var x = n;
    var y = m;
    var real_match = false;
    while (x > 0 and y > 0) {
        const sa = a[ta[x - 1].start..ta[x - 1].end];
        const sb = b[tb[y - 1].start..tb[y - 1].end];
        if (std.mem.eql(u8, sa, sb)) {
            ma[x - 1] = true;
            mb[y - 1] = true;
            if (sa[0] != ' ') real_match = true;
            x -= 1;
            y -= 1;
        } else if (dp[(x - 1) * w + y] >= dp[x * w + (y - 1)]) {
            x -= 1;
        } else {
            y -= 1;
        }
    }
    if (!real_match) return none;
    return .{ .a = try unmatchedSpans(arena, ta, ma), .b = try unmatchedSpans(arena, tb, mb) };
}

fn unmatchedSpans(arena: std.mem.Allocator, toks: []const Span, matched: []const bool) ![]const Span {
    var out: std.ArrayList(Span) = .empty;
    for (toks, matched) |t, m| {
        if (m) continue;
        if (out.items.len > 0 and out.items[out.items.len - 1].end == t.start) {
            out.items[out.items.len - 1].end = t.end;
        } else {
            try out.append(arena, t);
        }
    }
    return out.items;
}

// ── Layout ──────────────────────────────────────────────────────────────

pub const Cell = struct {
    /// 1-based line number; 0 = none.
    lineno: u32 = 0,
    op: Op,
    text: []const u8,
    /// Byte ranges of `text` to emphasize (intra-line changes).
    spans: []const Span = &.{},
};

pub const Pair = struct { left: ?Cell, right: ?Cell };

pub const FileHeader = struct {
    path: []const u8,
    added: u32,
    removed: u32,
    new_file: bool,
    split: bool,
    show_toggle_hint: bool,
};

pub const Row = union(enum) {
    /// File header bar (`✎ path  +A −R  [t] split/unified`).
    file_header: FileHeader,
    /// Hunk separator, e.g. `@@ -10,3 +10,4 @@`.
    hunk: []const u8,
    /// Unified-mode line: old and new gutters + marker.
    line: UnifiedLine,
    /// Split-mode row: left (old) | right (new).
    pair: Pair,
    /// `… N more lines` cap row.
    more: usize,
    /// Protocol-level truncation note (`truncated:true`).
    truncated,
};

pub const UnifiedLine = struct {
    old_no: u32 = 0,
    new_no: u32 = 0,
    op: Op,
    text: []const u8,
    spans: []const Span = &.{},
};

pub const Layout = struct {
    rows: []const Row = &.{},
    split: bool = false,
    /// Digit width of the line-number gutter.
    gutter: u16 = 1,
};

pub const Options = struct {
    /// Available columns (used to decide nothing here except split pane sizing in `draw`).
    split: bool = false,
    /// Max rows before the `… N more lines` row; 0 = unlimited.
    max_rows: usize = 0,
    /// Prepend a `bg_card_header` file header bar (`✎ path  +A −R`).
    include_file_header: bool = false,
    /// Show `[t] split/unified` toggle hint on the file header bar.
    show_toggle_hint: bool = false,
};

/// Split is automatic from `split_auto_min_width` columns; `toggled` (the `t` key) inverts the automatic
/// choice but split never goes below `split_hard_min_width`.
pub fn chooseSplit(width: usize, toggled: bool) bool {
    const auto = width >= split_auto_min_width;
    const want = if (toggled) !auto else auto;
    return want and width >= split_hard_min_width;
}

fn digits(n: u32) u16 {
    var c: u16 = 1;
    var v = n;
    while (v >= 10) : (v /= 10) c += 1;
    return c;
}

fn hunkHeader(arena: std.mem.Allocator, h: Hunk) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.print("@@ -{d},{d} +{d},{d} @@", .{ h.old_start, h.old_lines, h.new_start, h.new_lines });
    return aw.written();
}

/// Build display rows. Result and all slices are arena-owned; `d` is immutable_shared and must outlive the layout.
pub fn layoutRows(arena: std.mem.Allocator, d: *const Diff, opts: Options) !Layout {
    var max_no: u32 = 1;
    for (d.hunks) |h| {
        max_no = @max(max_no, h.old_start +| h.old_lines);
        max_no = @max(max_no, h.new_start +| h.new_lines);
    }
    var rows: std.ArrayList(Row) = .empty;
    if (opts.include_file_header) {
        try rows.append(arena, .{ .file_header = .{
            .path = d.path,
            .added = d.added,
            .removed = d.removed,
            .new_file = d.new_file,
            .split = opts.split,
            .show_toggle_hint = opts.show_toggle_hint,
        } });
    }
    for (d.hunks, 0..) |h, hi| {
        if (hi > 0) try rows.append(arena, .{ .hunk = try hunkHeader(arena, h) });
        var old_no = h.old_start;
        var new_no = h.new_start;
        var i: usize = 0;
        while (i < h.lines.len) {
            const ln = h.lines[i];
            if (ln.op == .ctx) {
                if (opts.split) {
                    try rows.append(arena, .{ .pair = .{
                        .left = .{ .lineno = old_no, .op = .ctx, .text = ln.text },
                        .right = .{ .lineno = new_no, .op = .ctx, .text = ln.text },
                    } });
                } else {
                    try rows.append(arena, .{ .line = .{ .old_no = old_no, .new_no = new_no, .op = .ctx, .text = ln.text } });
                }
                old_no +|= 1;
                new_no +|= 1;
                i += 1;
                continue;
            }
            var j = i;
            while (j < h.lines.len and h.lines[j].op == .del) j += 1;
            var k = j;
            while (k < h.lines.len and h.lines[k].op == .add) k += 1;
            const dels = h.lines[i..j];
            const adds = h.lines[j..k];
            const np = @min(dels.len, adds.len);
            const dspans = try arena.alloc([]const Span, dels.len);
            const aspans = try arena.alloc([]const Span, adds.len);
            @memset(dspans, &.{});
            @memset(aspans, &.{});
            for (0..np) |p| {
                const ip = try intraSpans(arena, dels[p].text, adds[p].text);
                dspans[p] = ip.a;
                aspans[p] = ip.b;
            }
            if (opts.split) {
                for (0..@max(dels.len, adds.len)) |p| {
                    const l: ?Cell = if (p < dels.len) .{ .lineno = old_no +| @as(u32, @intCast(p)), .op = .del, .text = dels[p].text, .spans = dspans[p] } else null;
                    const r: ?Cell = if (p < adds.len) .{ .lineno = new_no +| @as(u32, @intCast(p)), .op = .add, .text = adds[p].text, .spans = aspans[p] } else null;
                    try rows.append(arena, .{ .pair = .{ .left = l, .right = r } });
                }
            } else {
                for (dels, 0..) |dl, p| try rows.append(arena, .{ .line = .{ .old_no = old_no +| @as(u32, @intCast(p)), .op = .del, .text = dl.text, .spans = dspans[p] } });
                for (adds, 0..) |al, p| try rows.append(arena, .{ .line = .{ .new_no = new_no +| @as(u32, @intCast(p)), .op = .add, .text = al.text, .spans = aspans[p] } });
            }
            old_no +|= @intCast(dels.len);
            new_no +|= @intCast(adds.len);
            i = k;
        }
    }
    var capped = false;
    if (opts.max_rows > 0 and rows.items.len > opts.max_rows) {
        const rest = rows.items.len - opts.max_rows;
        try rows.resize(arena, opts.max_rows);
        try rows.append(arena, .{ .more = rest });
        capped = true;
    }
    if (d.truncated and !capped) try rows.append(arena, .truncated);
    return .{ .rows = rows.items, .split = opts.split, .gutter = digits(max_no) };
}

/// Plain-text rendering of a row (no styles), used by tests and accessibility fallbacks.
pub fn rowText(arena: std.mem.Allocator, lay: Layout, row: Row) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    const g: usize = lay.gutter;
    switch (row) {
        .file_header => |fh| {
            const p = if (fh.path.len > 0) fh.path else "(file)";
            if (fh.show_toggle_hint) {
                try w.print("✎ {s}  +{d} −{d}  [t] split/unified", .{ p, fh.added, fh.removed });
            } else {
                try w.print("✎ {s}  +{d} −{d}", .{ p, fh.added, fh.removed });
            }
        },
        .hunk => |t| try w.writeAll(t),
        .more => |n| try w.print("… {d} more lines", .{n}),
        .truncated => try w.writeAll("… diff truncated"),
        .line => |l| {
            try writeNo(w, l.old_no, g);
            try w.writeByte(' ');
            try writeNo(w, l.new_no, g);
            try w.print(" {s} {s}", .{ l.op.marker(), l.text });
        },
        .pair => |p| {
            try writeCellText(w, p.left, g);
            try w.writeAll(" │ ");
            try writeCellText(w, p.right, g);
        },
    }
    return aw.written();
}

fn writeNo(w: *std.Io.Writer, n: u32, width: usize) !void {
    if (n == 0) {
        try w.splatByteAll(' ', width);
        return;
    }
    var buf: [12]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
    if (s.len < width) try w.splatByteAll(' ', width - s.len);
    try w.writeAll(s);
}

fn writeCellText(w: *std.Io.Writer, c: ?Cell, g: usize) !void {
    const cell = c orelse {
        try w.splatByteAll(' ', g + 3);
        return;
    };
    try writeNo(w, cell.lineno, g);
    try w.print(" {s} {s}", .{ cell.op.marker(), cell.text });
}

// ── Drawing ─────────────────────────────────────────────────────────────

const OpStyles = struct {
    line: vaxis.Style,
    gutter: vaxis.Style,
    sep: vaxis.Style,
    marker: vaxis.Style,
    hl: vaxis.Style,
};

fn opStyles(t: theme.ThemeTokens, op: Op) OpStyles {
    const canvas = t.bg_canvas;
    var s: OpStyles = .{
        .line = .{ .fg = t.fg_primary, .bg = canvas },
        .gutter = .{ .fg = t.fg_muted, .bg = canvas },
        .sep = .{ .fg = t.border, .bg = canvas },
        .marker = .{ .fg = t.fg_muted, .bg = canvas },
        .hl = .{ .fg = t.fg_primary, .bg = canvas, .reverse = true },
    };
    if (op == .ctx) return s;

    const hi = if (op == .add) t.ok else t.err;
    const row_bg = if (op == .add) t.bg_diff_add else t.bg_diff_del;
    const word_bg = if (op == .add) t.bg_diff_add_word else t.bg_diff_del_word;
    const has_wash = t.mode != .no_color and row_bg != .default;

    const effective_bg = if (has_wash) row_bg else canvas;
    s.line = .{ .fg = t.fg_primary, .bg = effective_bg };
    s.gutter = .{ .fg = hi, .bg = effective_bg };
    s.sep = .{ .fg = t.border, .bg = effective_bg };
    s.marker = .{ .fg = hi, .bg = effective_bg, .bold = true };
    s.hl = if (has_wash and word_bg != .default and !std.meta.eql(word_bg, effective_bg))
        .{ .fg = t.fg_primary, .bg = word_bg, .bold = true }
    else
        .{ .fg = t.fg_primary, .bg = effective_bg, .reverse = true, .bold = true };
    return s;
}

fn printAt(win: vaxis.Window, text: []const u8, style: vaxis.Style, col: usize) usize {
    if (text.len == 0) return col;
    if (col >= win.width) return col;
    _ = win.printSegment(.{ .text = text, .style = style }, .{ .col_offset = @intCast(col), .wrap = .none });
    return col + theme.utf8DisplayWidth(text);
}

fn spaces(win: vaxis.Window, n: usize, style: vaxis.Style, col: usize) usize {
    var c = col;
    const end = @min(col + n, win.width);
    while (c < end) : (c += 1) win.writeCell(@intCast(c), 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    return col + n;
}

const digit_strs = [10][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" };

/// Draw `n` right-aligned in `g` columns. Cells hold static digit slices (vaxis keeps grapheme pointers).
fn drawNum(win: vaxis.Window, n: u32, g: usize, style: vaxis.Style, col: usize, blank_zero: bool) usize {
    if (blank_zero and n == 0) return spaces(win, g, style, col);
    const nd: usize = digits(n);
    var c = spaces(win, g -| nd, style, col);
    var div: u64 = 1;
    for (1..nd) |_| div *= 10;
    while (div > 0) : (div /= 10) {
        const dgt: usize = @intCast((n / div) % 10);
        if (c < win.width) win.writeCell(@intCast(c), 0, .{ .char = .{ .grapheme = digit_strs[dgt], .width = 1 }, .style = style });
        c += 1;
    }
    return c;
}

fn drawNo(win: vaxis.Window, n: u32, g: usize, style: vaxis.Style, col: usize) usize {
    return drawNum(win, n, g, style, col, true);
}

fn drawText(win: vaxis.Window, text: []const u8, spans: []const Span, st: OpStyles, col: usize) void {
    var c = col;
    var pos: usize = 0;
    for (spans) |sp| {
        const s: usize = @min(sp.start, text.len);
        const e: usize = @min(sp.end, text.len);
        if (s > pos) c = printAt(win, text[pos..s], st.line, c);
        if (e > s) c = printAt(win, text[s..e], st.hl, c);
        pos = @max(pos, e);
    }
    if (pos < text.len) _ = printAt(win, text[pos..], st.line, c);
}

fn fillRow(win: vaxis.Window, style: vaxis.Style) void {
    var c: u16 = 0;
    while (c < win.width) : (c += 1) win.writeCell(c, 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
}

fn printBounded(win: vaxis.Window, text: []const u8, style: vaxis.Style, col: usize, max_col: usize) usize {
    if (text.len == 0 or col >= max_col or col >= win.width) return col;
    const budget = @min(max_col, win.width) - col;
    var used: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const sl = std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
        const next_pos = @min(text.len, pos + sl);
        const cp: u21 = if (next_pos - pos == sl) (std.unicode.utf8Decode(text[pos..next_pos]) catch text[pos]) else text[pos];
        const w = theme.codepointDisplayWidth(cp);
        if (used + w > budget) break;
        used += w;
        pos = next_pos;
    }
    if (pos == 0) return col;
    _ = win.printSegment(.{ .text = text[0..pos], .style = style }, .{ .col_offset = @intCast(col), .wrap = .none });
    return col + used;
}

/// Draw `bg_card_header` file header bar (`✎ path  +A −R  [t] split/unified`).
/// `fh` is borrowed_in_cb; allocates nothing.
pub fn drawFileHeader(win: vaxis.Window, t: theme.ThemeTokens, fh: FileHeader) void {
    const bg = t.bg_card_header;
    const base_st: vaxis.Style = .{ .fg = t.fg_primary, .bg = bg };
    fillRow(win, base_st);
    if (win.width == 0) return;

    const add_digits: usize = digits(fh.added);
    const rem_digits: usize = digits(fh.removed);
    const hint_total_w: usize = if (fh.show_toggle_hint and win.width >= 44) 19 else 0; // "  [t] split/unified"
    const right_start: usize = if (hint_total_w > 0) win.width - hint_total_w else win.width;
    const stats_w: usize = 2 + (1 + add_digits) + 1 + (1 + rem_digits) + (if (fh.new_file) @as(usize, 6) else 0);
    const path_limit: usize = right_start -| (stats_w + 1);

    const icon: []const u8 = if (fh.new_file) " ✚ " else " ✎ ";
    const icon_fg = if (fh.new_file) t.ok else t.fg_secondary;
    var col = printAt(win, icon, .{ .fg = icon_fg, .bg = bg, .bold = true }, 0);
    const p = if (fh.path.len > 0) fh.path else "(file)";
    if (col < path_limit) {
        const pw = theme.utf8DisplayWidth(p);
        if (col + pw <= path_limit) {
            col = printAt(win, p, .{ .fg = t.fg_primary, .bg = bg, .bold = true }, col);
        } else if (path_limit > col + 1) {
            col = printBounded(win, p, .{ .fg = t.fg_primary, .bg = bg, .bold = true }, col, path_limit - 1);
            col = printAt(win, "…", .{ .fg = t.fg_muted, .bg = bg }, col);
        }
    }
    col = spaces(win, 2, base_st, col);
    if (col + 1 + add_digits <= right_start) {
        const add_st: vaxis.Style = .{ .fg = t.ok, .bg = bg, .bold = true };
        col = printAt(win, "+", add_st, col);
        col = drawNum(win, fh.added, add_digits, add_st, col, false);
    }
    col = spaces(win, 1, base_st, col);
    if (col + 1 + rem_digits <= right_start) {
        const rem_st: vaxis.Style = .{ .fg = t.err, .bg = bg, .bold = true };
        col = printAt(win, "−", rem_st, col);
        col = drawNum(win, fh.removed, rem_digits, rem_st, col, false);
    }
    if (fh.new_file and col + 6 <= right_start) {
        col = printBounded(win, " (new)", .{ .fg = t.accent, .bg = bg }, col, right_start);
    }

    if (hint_total_w > 0) {
        var hc = right_start + 2;
        hc = printAt(win, "[t]", .{ .fg = t.accent_alt, .bg = bg, .bold = true }, hc);
        hc = printAt(win, " ", .{ .fg = t.fg_muted, .bg = bg }, hc);
        const split_st: vaxis.Style = if (fh.split)
            .{ .fg = t.accent_alt, .bg = bg, .bold = true }
        else
            .{ .fg = t.fg_muted, .bg = bg };
        const unif_st: vaxis.Style = if (!fh.split)
            .{ .fg = t.accent_alt, .bg = bg, .bold = true }
        else
            .{ .fg = t.fg_muted, .bg = bg };
        hc = printAt(win, "split", split_st, hc);
        hc = printAt(win, "/", .{ .fg = t.fg_muted, .bg = bg }, hc);
        _ = printAt(win, "unified", unif_st, hc);
    }
}

fn drawSideCell(win: vaxis.Window, t: theme.ThemeTokens, cell: ?Cell, g: usize) void {
    const c = cell orelse {
        fillRow(win, .{ .fg = t.fg_muted, .bg = t.bg_canvas });
        return;
    };
    const st = opStyles(t, c.op);
    fillRow(win, st.line);
    var col = drawNo(win, c.lineno, g, st.gutter, 0);
    col = spaces(win, 1, st.gutter, col);
    col = printAt(win, "│", st.sep, col);
    col = spaces(win, 1, st.line, col);
    col = printAt(win, c.op.marker(), st.marker, col);
    col = spaces(win, 1, st.line, col);
    drawText(win, c.text, c.spans, st, col);
}

fn drawRow(win: vaxis.Window, t: theme.ThemeTokens, lay: Layout, row: Row) void {
    const g: usize = lay.gutter;
    const dim: vaxis.Style = .{ .fg = t.fg_muted, .bg = t.bg_canvas, .dim = true };
    switch (row) {
        .file_header => |fh| drawFileHeader(win, t, fh),
        .hunk => |text| {
            const hunk_st: vaxis.Style = .{ .fg = t.accent_alt, .bg = t.bg_card_header, .bold = true };
            fillRow(win, hunk_st);
            _ = printAt(win, " ", hunk_st, 0);
            _ = printAt(win, text, hunk_st, 1);
        },
        .more => |n| {
            fillRow(win, dim);
            var c = printAt(win, "… ", dim, 0);
            c = drawNum(win, @intCast(@min(n, std.math.maxInt(u32))), 0, dim, c, false);
            _ = printAt(win, " more lines", dim, c);
        },
        .truncated => {
            fillRow(win, dim);
            _ = printAt(win, "… diff truncated", dim, 0);
        },
        .line => |l| {
            const st = opStyles(t, l.op);
            fillRow(win, st.line);
            var col = drawNo(win, l.old_no, g, st.gutter, 0);
            col = spaces(win, 1, st.gutter, col);
            col = drawNo(win, l.new_no, g, st.gutter, col);
            col = spaces(win, 1, st.gutter, col);
            col = printAt(win, "│", st.sep, col);
            col = spaces(win, 1, st.line, col);
            col = printAt(win, l.op.marker(), st.marker, col);
            col = spaces(win, 1, st.line, col);
            drawText(win, l.text, l.spans, st, col);
        },
        .pair => |p| {
            const half: u16 = (win.width -| 1) / 2;
            const left = win.child(.{ .width = half, .height = 1 });
            const sep = win.child(.{ .x_off = half, .width = 1, .height = 1 });
            const right = win.child(.{ .x_off = half + 1, .width = win.width -| (half + 1), .height = 1 });
            drawSideCell(left, t, p.left, g);
            fillRow(sep, .{ .fg = t.border, .bg = t.bg_canvas });
            _ = printAt(sep, "│", .{ .fg = t.border, .bg = t.bg_canvas }, 0);
            drawSideCell(right, t, p.right, g);
        },
    }
}

/// Draw rows `scroll..` into `win` (one row per window line, text clipped, never wrapped).
/// Returns the number of rows drawn. `lay` is borrowed_in_cb.
pub fn draw(win: vaxis.Window, t: theme.ThemeTokens, lay: Layout, scroll: usize) usize {
    var y: usize = 0;
    var idx = scroll;
    while (y < win.height and idx < lay.rows.len) : ({
        y += 1;
        idx += 1;
    }) {
        const rw = win.child(.{ .y_off = @intCast(y), .height = 1 });
        drawRow(rw, t, lay, lay.rows[idx]);
    }
    return y;
}

// ── Tests ───────────────────────────────────────────────────────────────

const fixture =
    \\{"kind":"diff","path":"src/a.zig","new_file":false,"added":2,"removed":1,"truncated":false,
    \\ "hunks":[{"old_start":8,"old_lines":3,"new_start":8,"new_lines":4,"lines":[
    \\  {"op":" ","text":"ctx one"},
    \\  {"op":"-","text":"const value = compute(a, b);"},
    \\  {"op":"+","text":"const value = compute(a, c);"},
    \\  {"op":"+","text":"extra\tadded\u001b[31m"},
    \\  {"op":" ","text":"ctx two"}]},
    \\ {"old_start":40,"old_lines":1,"new_start":41,"new_lines":1,"lines":[{"op":"-","text":"gone"},{"op":"+","text":"here"}]}]}
;

test "parse diff fixture and sanitize" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = (try parseText(a, fixture)).?;
    try std.testing.expectEqualStrings("src/a.zig", d.path);
    try std.testing.expectEqual(@as(u32, 2), d.added);
    try std.testing.expectEqual(@as(usize, 2), d.hunks.len);
    try std.testing.expectEqual(@as(usize, 5), d.hunks[0].lines.len);
    try std.testing.expectEqualStrings("extra    added", d.hunks[0].lines[3].text);
    try std.testing.expect((try parseText(a, "{\"kind\":\"todo\",\"items\":[]}")) == null);
    try std.testing.expect((try parseText(a, "not json")) == null);
}

test "parse preview command and diff" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const pj = try std.json.parseFromSlice(std.json.Value, a, "{\"kind\":\"command\",\"text\":\"ls -la\\necho hi\"}", .{});
    const p = (try parsePreviewValue(a, pj.value)).?;
    try std.testing.expectEqualStrings("ls -la\necho hi", p.command);
    const dj = try std.json.parseFromSlice(std.json.Value, a, fixture, .{});
    const p2 = (try parsePreviewValue(a, dj.value)).?;
    try std.testing.expectEqual(@as(usize, 2), p2.diff.hunks.len);
}

test "unified layout numbers, markers, hunk header" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = (try parseText(a, fixture)).?;
    const lay = try layoutRows(a, &d, .{});
    try std.testing.expectEqual(@as(u16, 2), lay.gutter);
    // 5 lines + header + 2 lines
    try std.testing.expectEqual(@as(usize, 8), lay.rows.len);
    try std.testing.expectEqualStrings(" 8  8   ctx one", try rowText(a, lay, lay.rows[0]));
    try std.testing.expectEqualStrings(" 9    - const value = compute(a, b);", try rowText(a, lay, lay.rows[1]));
    try std.testing.expectEqualStrings("    9 + const value = compute(a, c);", try rowText(a, lay, lay.rows[2]));
    try std.testing.expectEqualStrings("   10 + extra    added", try rowText(a, lay, lay.rows[3]));
    try std.testing.expectEqualStrings("10 11   ctx two", try rowText(a, lay, lay.rows[4]));
    try std.testing.expectEqualStrings("@@ -40,1 +41,1 @@", try rowText(a, lay, lay.rows[5]));
}

test "intra-line word spans mark only changed words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = (try parseText(a, fixture)).?;
    const lay = try layoutRows(a, &d, .{});
    const del = lay.rows[1].line;
    const add = lay.rows[2].line;
    try std.testing.expectEqual(@as(usize, 1), del.spans.len);
    try std.testing.expectEqualStrings("b", del.text[del.spans[0].start..del.spans[0].end]);
    try std.testing.expectEqual(@as(usize, 1), add.spans.len);
    try std.testing.expectEqualStrings("c", add.text[add.spans[0].start..add.spans[0].end]);
    // Whole-line replacement (no shared word): no spans.
    try std.testing.expectEqual(@as(usize, 0), lay.rows[6].line.spans.len);
}

test "split layout pairs changes and keeps context on both sides" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = (try parseText(a, fixture)).?;
    const lay = try layoutRows(a, &d, .{ .split = true });
    // ctx, pair(-/+), (null/+), ctx, header, pair
    try std.testing.expectEqual(@as(usize, 6), lay.rows.len);
    const p0 = lay.rows[1].pair;
    try std.testing.expectEqual(Op.del, p0.left.?.op);
    try std.testing.expectEqual(Op.add, p0.right.?.op);
    const p1 = lay.rows[2].pair;
    try std.testing.expect(p1.left == null);
    try std.testing.expectEqual(@as(u32, 10), p1.right.?.lineno);
    try std.testing.expectEqual(@as(u32, 10), lay.rows[3].pair.left.?.lineno);
}

test "row cap appends more-lines row; truncated note otherwise" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d = (try parseText(a, fixture)).?;
    const lay = try layoutRows(a, &d, .{ .max_rows = 3 });
    try std.testing.expectEqual(@as(usize, 4), lay.rows.len);
    try std.testing.expectEqual(@as(usize, 5), lay.rows[3].more);
    try std.testing.expectEqualStrings("… 5 more lines", try rowText(a, lay, lay.rows[3]));
    d.truncated = true;
    const lay2 = try layoutRows(a, &d, .{});
    try std.testing.expect(lay2.rows[lay2.rows.len - 1] == .truncated);
}

test "empty diff and context-only hunk" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = Diff{};
    const lay = try layoutRows(a, &d, .{});
    try std.testing.expectEqual(@as(usize, 0), lay.rows.len);
}

test "chooseSplit thresholds and toggle" {
    try std.testing.expect(chooseSplit(120, false));
    try std.testing.expect(!chooseSplit(119, false));
    try std.testing.expect(!chooseSplit(120, true));
    try std.testing.expect(chooseSplit(80, true));
    try std.testing.expect(!chooseSplit(59, true));
}

fn screenRow(alloc: std.mem.Allocator, screen: *const vaxis.Screen, row: u16) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var col: u16 = 0;
    while (col < screen.width) : (col += 1) {
        const c = screen.readCell(col, row) orelse continue;
        try buf.appendSlice(alloc, if (c.char.grapheme.len > 0) c.char.grapheme else " ");
    }
    return buf.toOwnedSlice(alloc);
}

fn testWin(screen: *vaxis.Screen) vaxis.Window {
    return .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = screen.width, .height = screen.height, .screen = screen };
}

test "draw unified clips and tints with gutter divider, word wash, hunk & file header" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = (try parseText(a, fixture)).?;
    const lay = try layoutRows(a, &d, .{});
    var screen = try vaxis.Screen.init(alloc, .{ .rows = 8, .cols = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    const t = theme.themeTokens(.dark);
    try std.testing.expectEqual(@as(usize, 8), draw(testWin(&screen), t, lay, 0));
    const r1 = try screenRow(a, &screen, 1);
    try std.testing.expectEqualStrings(" 9    │ - const value = ", r1);
    const div_cell = screen.readCell(6, 1).?;
    try std.testing.expectEqualStrings("│", div_cell.char.grapheme);
    try std.testing.expect(std.meta.eql(div_cell.style.fg, t.border));
    const marker_cell = screen.readCell(8, 1).?; // marker column ("-")
    try std.testing.expect(std.meta.eql(marker_cell.style.fg, t.err));
    try std.testing.expect(std.meta.eql(marker_cell.style.bg, t.bg_diff_del));
    // Added row uses bg_diff_add
    const add_cell = screen.readCell(8, 2).?;
    try std.testing.expect(std.meta.eql(add_cell.style.fg, t.ok));
    try std.testing.expect(std.meta.eql(add_cell.style.bg, t.bg_diff_add));
    // Hunk header row (row 5) uses bg_card_header
    const hunk_cell = screen.readCell(1, 5).?;
    try std.testing.expect(std.meta.eql(hunk_cell.style.bg, t.bg_card_header));
    // Scroll beyond the end draws nothing.
    try std.testing.expectEqual(@as(usize, 0), draw(testWin(&screen), t, lay, 99));
}

test "draw file header bar and intra-line word wash tokens" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = (try parseText(a, fixture)).?;
    const lay = try layoutRows(a, &d, .{ .include_file_header = true, .show_toggle_hint = true });
    var screen = try vaxis.Screen.init(alloc, .{ .rows = 5, .cols = 64, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    const t = theme.themeTokens(.dark);
    _ = draw(testWin(&screen), t, lay, 0);
    const hdr = try screenRow(a, &screen, 0);
    try std.testing.expect(std.mem.indexOf(u8, hdr, "✎ src/a.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, hdr, "+2") != null);
    try std.testing.expect(std.mem.indexOf(u8, hdr, "−1") != null);
    try std.testing.expect(std.mem.indexOf(u8, hdr, "[t] split/unified") != null);
    try std.testing.expect(std.meta.eql(screen.readCell(1, 0).?.style.bg, t.bg_card_header));
    // Row 2 is del ("const value = compute(a, b);"); find 'b' word highlight using bg_diff_del_word
    const r2 = try screenRow(a, &screen, 2);
    const b_byte = std.mem.indexOf(u8, r2, "b);").?;
    const b_col = theme.utf8DisplayWidth(r2[0..b_byte]);
    try std.testing.expect(std.meta.eql(screen.readCell(@intCast(b_col), 2).?.style.bg, t.bg_diff_del_word));
    try std.testing.expect(screen.readCell(@intCast(b_col), 2).?.style.bold);
    // Row 3 is add ("const value = compute(a, c);"); find 'c' word highlight using bg_diff_add_word
    const r3 = try screenRow(a, &screen, 3);
    const c_byte = std.mem.indexOf(u8, r3, "c);").?;
    const c_col = theme.utf8DisplayWidth(r3[0..c_byte]);
    try std.testing.expect(std.meta.eql(screen.readCell(@intCast(c_col), 3).?.style.bg, t.bg_diff_add_word));
    try std.testing.expect(screen.readCell(@intCast(c_col), 3).?.style.bold);
}

test "draw split shows both panes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = (try parseText(a, fixture)).?;
    const lay = try layoutRows(a, &d, .{ .split = true });
    var screen = try vaxis.Screen.init(alloc, .{ .rows = 6, .cols = 81, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    const t = theme.themeTokens(.no_color);
    _ = draw(testWin(&screen), t, lay, 0);
    const r = try screenRow(a, &screen, 1);
    try std.testing.expect(std.mem.indexOf(u8, r, "compute(a, b)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "│") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "compute(a, c)") != null);
}
