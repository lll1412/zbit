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
/// Temporary tokenization and DP tables use `scratch`; only the final `Span` slices are allocated in `out_arena`.
fn intraSpans(out_arena: std.mem.Allocator, scratch: std.mem.Allocator, a: []const u8, b: []const u8) !IntraPair {
    const none: IntraPair = .{ .a = &.{}, .b = &.{} };
    const ta = try tokenize(scratch, a);
    const tb = try tokenize(scratch, b);
    if (ta.len == 0 or tb.len == 0 or ta.len > max_intra_tokens or tb.len > max_intra_tokens or ta.len * tb.len > max_intra_cells) return none;
    const n = ta.len;
    const m = tb.len;
    const w = m + 1;
    const dp = try scratch.alloc(u16, (n + 1) * w);
    @memset(dp, 0);
    for (1..n + 1) |i| {
        const sa = a[ta[i - 1].start..ta[i - 1].end];
        for (1..m + 1) |j| {
            const sb = b[tb[j - 1].start..tb[j - 1].end];
            dp[i * w + j] = if (std.mem.eql(u8, sa, sb))
                dp[(i - 1) * w + (j - 1)] + 1
            else
                @max(dp[(i - 1) * w + j], dp[i * w + (j - 1)]);
        }
    }
    const ma = try scratch.alloc(bool, n);
    const mb = try scratch.alloc(bool, m);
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
    const sa_tmp = try unmatchedSpans(scratch, ta, ma);
    const sb_tmp = try unmatchedSpans(scratch, tb, mb);
    return .{
        .a = if (sa_tmp.len == 0) &.{} else try out_arena.dupe(Span, sa_tmp),
        .b = if (sb_tmp.len == 0) &.{} else try out_arena.dupe(Span, sb_tmp),
    };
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
    var scratch_arena = std.heap.ArenaAllocator.init(arena);
    defer scratch_arena.deinit();
    var extra_rows: usize = 0;

    if (opts.include_file_header) {
        if (opts.max_rows == 0 or rows.items.len < opts.max_rows) {
            try rows.append(arena, .{ .file_header = .{
                .path = d.path,
                .added = d.added,
                .removed = d.removed,
                .new_file = d.new_file,
                .split = opts.split,
                .show_toggle_hint = opts.show_toggle_hint,
            } });
        } else {
            extra_rows += 1;
        }
    }
    for (d.hunks, 0..) |h, hi| {
        if (hi > 0) {
            if (opts.max_rows == 0 or rows.items.len < opts.max_rows) {
                try rows.append(arena, .{ .hunk = try hunkHeader(arena, h) });
            } else {
                extra_rows += 1;
            }
        }
        var old_no = h.old_start;
        var new_no = h.new_start;
        var i: usize = 0;
        while (i < h.lines.len) {
            const ln = h.lines[i];
            if (ln.op == .ctx) {
                if (opts.max_rows == 0 or rows.items.len < opts.max_rows) {
                    if (opts.split) {
                        try rows.append(arena, .{ .pair = .{
                            .left = .{ .lineno = old_no, .op = .ctx, .text = ln.text },
                            .right = .{ .lineno = new_no, .op = .ctx, .text = ln.text },
                        } });
                    } else {
                        try rows.append(arena, .{ .line = .{ .old_no = old_no, .new_no = new_no, .op = .ctx, .text = ln.text } });
                    }
                } else {
                    extra_rows += 1;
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
            const total_block_rows: usize = if (opts.split) @max(dels.len, adds.len) else dels.len + adds.len;
            const rem_budget: usize = if (opts.max_rows > 0) opts.max_rows -| rows.items.len else total_block_rows;
            if (rem_budget == 0) {
                extra_rows += total_block_rows;
                old_no +|= @intCast(dels.len);
                new_no +|= @intCast(adds.len);
                i = k;
                continue;
            }

            const take: usize = @min(total_block_rows, rem_budget);
            extra_rows += total_block_rows - take;

            const np = @min(dels.len, adds.len);
            const intra_limit: usize = @min(np, take);
            const dspans = try arena.alloc([]const Span, @min(dels.len, take));
            const aspans = try arena.alloc([]const Span, if (opts.split) @min(adds.len, take) else @min(adds.len, take -| @min(dels.len, take)));
            @memset(dspans, &.{});
            @memset(aspans, &.{});
            for (0..intra_limit) |p| {
                const ip = try intraSpans(arena, scratch_arena.allocator(), dels[p].text, adds[p].text);
                _ = scratch_arena.reset(.retain_capacity);
                if (p < dspans.len) dspans[p] = ip.a;
                if (p < aspans.len) aspans[p] = ip.b;
            }
            if (opts.split) {
                for (0..take) |p| {
                    const l: ?Cell = if (p < dels.len) .{ .lineno = old_no +| @as(u32, @intCast(p)), .op = .del, .text = dels[p].text, .spans = dspans[p] } else null;
                    const r: ?Cell = if (p < adds.len) .{ .lineno = new_no +| @as(u32, @intCast(p)), .op = .add, .text = adds[p].text, .spans = aspans[p] } else null;
                    try rows.append(arena, .{ .pair = .{ .left = l, .right = r } });
                }
            } else {
                const dels_take = @min(dels.len, take);
                const adds_take = @min(adds.len, take - dels_take);
                for (dels[0..dels_take], 0..) |dl, p| try rows.append(arena, .{ .line = .{ .old_no = old_no +| @as(u32, @intCast(p)), .op = .del, .text = dl.text, .spans = dspans[p] } });
                for (adds[0..adds_take], 0..) |al, p| try rows.append(arena, .{ .line = .{ .new_no = new_no +| @as(u32, @intCast(p)), .op = .add, .text = al.text, .spans = aspans[p] } });
            }
            old_no +|= @intCast(dels.len);
            new_no +|= @intCast(adds.len);
            i = k;
        }
    }
    var capped = false;
    if (extra_rows > 0) {
        try rows.append(arena, .{ .more = extra_rows });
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

fn exceedsDisplayCols(text: []const u8, limit_cols: usize) bool {
    var cols: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const sl = std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
        const next_pos = @min(text.len, pos + sl);
        const cp: u21 = if (next_pos - pos == sl) (std.unicode.utf8Decode(text[pos..next_pos]) catch text[pos]) else text[pos];
        cols += theme.codepointDisplayWidth(cp);
        if (cols > limit_cols) return true;
        pos = next_pos;
    }
    return false;
}

fn drawTextScrolled(
    win: vaxis.Window,
    text: []const u8,
    spans: []const Span,
    line_style: vaxis.Style,
    hl_style: vaxis.Style,
    overflow_style: vaxis.Style,
    start_col: usize,
    hscroll: usize,
    show_overflow: bool,
) void {
    if (start_col >= win.width) return;
    const avail: usize = win.width - start_col;
    const has_left = show_overflow and hscroll > 0 and text.len > 0;
    if (has_left and avail < 3) {
        _ = printAt(win, "‹", overflow_style, start_col);
        return;
    }
    const draw_x0: usize = if (has_left) start_col + 1 else start_col;
    const min_src_col: usize = if (has_left) hscroll + 1 else hscroll;
    const max_vis_cols: usize = win.width - draw_x0;
    const has_right = show_overflow and max_vis_cols >= 2 and exceedsDisplayCols(text, min_src_col + max_vis_cols);
    const draw_avail: usize = if (has_right) max_vis_cols - 1 else max_vis_cols;

    if (has_left) _ = printAt(win, "‹", overflow_style, start_col);
    if (has_right) _ = printAt(win, "›", overflow_style, win.width - 1);

    var src_col: usize = 0;
    var sp_idx: usize = 0;
    var pos: usize = 0;
    var run_start: usize = 0;
    var run_draw_col: usize = draw_x0;
    var run_hl: bool = false;
    var run_active: bool = false;

    while (pos < text.len) {
        const sl = std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
        const next_pos = @min(text.len, pos + sl);
        const cp: u21 = if (next_pos - pos == sl) (std.unicode.utf8Decode(text[pos..next_pos]) catch text[pos]) else text[pos];
        const cw = theme.codepointDisplayWidth(cp);
        while (sp_idx < spans.len and spans[sp_idx].end <= pos) : (sp_idx += 1) {}
        const is_hl = sp_idx < spans.len and pos >= spans[sp_idx].start and pos < spans[sp_idx].end;
        const cp_start = src_col;
        const cp_end = src_col + cw;
        src_col = cp_end;

        if (cw == 0) {
            pos = next_pos;
            continue;
        }
        if (cp_end <= min_src_col) {
            pos = next_pos;
            continue;
        }
        if (cp_start < min_src_col) {
            const pad = @min(cp_end - min_src_col, draw_avail);
            _ = spaces(win, pad, if (is_hl) hl_style else line_style, draw_x0);
            pos = next_pos;
            continue;
        }
        const rel_col = cp_start - min_src_col;
        if (rel_col + cw > draw_avail) break;

        if (!run_active) {
            run_start = pos;
            run_draw_col = draw_x0 + rel_col;
            run_hl = is_hl;
            run_active = true;
        } else if (is_hl != run_hl) {
            _ = win.printSegment(
                .{ .text = text[run_start..pos], .style = if (run_hl) hl_style else line_style },
                .{ .col_offset = @intCast(run_draw_col), .wrap = .none },
            );
            run_start = pos;
            run_draw_col = draw_x0 + rel_col;
            run_hl = is_hl;
        }
        pos = next_pos;
    }
    if (run_active and pos > run_start) {
        _ = win.printSegment(
            .{ .text = text[run_start..pos], .style = if (run_hl) hl_style else line_style },
            .{ .col_offset = @intCast(run_draw_col), .wrap = .none },
        );
    }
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
    const icon_fg = if (fh.new_file) t.ok else if (t.workbench) t.accent else t.fg_secondary;
    var col = printAt(win, icon, .{ .fg = icon_fg, .bg = bg, .bold = true }, 0);
    const p = if (fh.path.len > 0) fh.path else "(file)";
    if (col < path_limit) {
        const pw = theme.utf8DisplayWidth(p);
        if (col + pw <= path_limit) {
            col = printAt(win, p, .{ .fg = if (t.workbench) t.link else t.fg_primary, .bg = bg, .bold = true }, col);
        } else if (path_limit > col + 1) {
            col = printBounded(win, p, .{ .fg = if (t.workbench) t.link else t.fg_primary, .bg = bg, .bold = true }, col, path_limit - 1);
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

fn drawSideCell(win: vaxis.Window, t: theme.ThemeTokens, cell: ?Cell, g: usize, hscroll: usize, show_overflow: bool) void {
    const c = cell orelse {
        fillRow(win, .{ .fg = t.fg_muted, .bg = t.bg_canvas });
        // Keep the number divider on both sides of an uneven split.
        if (t.workbench) _ = printAt(win, "│", .{ .fg = t.border, .bg = t.bg_canvas }, g + 1);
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
    const ov_st: vaxis.Style = .{ .fg = t.accent_alt, .bg = st.line.bg, .bold = true };
    drawTextScrolled(win, c.text, c.spans, st.line, st.hl, ov_st, col, hscroll, show_overflow);
}

fn drawRow(win: vaxis.Window, t: theme.ThemeTokens, lay: Layout, row: Row, hscroll: usize, show_overflow: bool) void {
    const g: usize = lay.gutter;
    const dim: vaxis.Style = .{ .fg = t.fg_muted, .bg = t.bg_canvas, .dim = true };
    switch (row) {
        .file_header => |fh| drawFileHeader(win, t, fh),
        .hunk => |text| {
            const hunk_st: vaxis.Style = .{ .fg = t.accent_alt, .bg = t.bg_card_header, .bold = true };
            fillRow(win, hunk_st);
            _ = printAt(win, " ", hunk_st, 0);
            drawTextScrolled(win, text, &.{}, hunk_st, hunk_st, hunk_st, 1, hscroll, show_overflow);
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
            const ov_st: vaxis.Style = .{ .fg = t.accent_alt, .bg = st.line.bg, .bold = true };
            drawTextScrolled(win, l.text, l.spans, st.line, st.hl, ov_st, col, hscroll, show_overflow);
        },
        .pair => |p| {
            const half: u16 = (win.width -| 1) / 2;
            const left = win.child(.{ .width = half, .height = 1 });
            const sep = win.child(.{ .x_off = half, .width = 1, .height = 1 });
            const right = win.child(.{ .x_off = half + 1, .width = win.width -| (half + 1), .height = 1 });
            drawSideCell(left, t, p.left, g, hscroll, show_overflow);
            fillRow(sep, .{ .fg = t.border, .bg = t.bg_canvas });
            _ = printAt(sep, "│", .{ .fg = t.border, .bg = t.bg_canvas }, 0);
            drawSideCell(right, t, p.right, g, hscroll, show_overflow);
        },
    }
}

pub const DrawOptions = struct {
    scroll: usize = 0,
    hscroll: usize = 0,
    /// Show `‹` / `›` overflow indicators when horizontal content extends outside the viewport.
    show_overflow: bool = true,
};

/// Maximum display width of line/hunk text across all rows in `lay` (useful for clamping `hscroll`).
pub fn maxLineWidth(lay: Layout) usize {
    var max_w: usize = 0;
    for (lay.rows) |row| {
        switch (row) {
            .line => |l| max_w = @max(max_w, theme.utf8DisplayWidth(l.text)),
            .hunk => |h| max_w = @max(max_w, theme.utf8DisplayWidth(h)),
            .pair => |p| {
                if (p.left) |c| max_w = @max(max_w, theme.utf8DisplayWidth(c.text));
                if (p.right) |c| max_w = @max(max_w, theme.utf8DisplayWidth(c.text));
            },
            else => {},
        }
    }
    return max_w;
}

/// Returns true if any visible row in `scroll..` overflows horizontally at `win_width` and `hscroll`.
pub fn hasHorizontalOverflow(lay: Layout, win_width: usize, scroll: usize, hscroll: usize, vis_rows: usize) bool {
    if (hscroll > 0) return true;
    const g: usize = lay.gutter;
    const prefix_w: usize = if (lay.split) g + 5 else (2 * g) + 6;
    const pane_w: usize = if (lay.split) (win_width -| 1) / 2 else win_width;
    const text_w: usize = pane_w -| prefix_w;
    const end = @min(lay.rows.len, scroll + vis_rows);
    for (lay.rows[scroll..end]) |row| {
        switch (row) {
            .line => |l| if (theme.utf8DisplayWidth(l.text) > text_w) return true,
            .hunk => |h| if (theme.utf8DisplayWidth(h) > win_width -| 1) return true,
            .pair => |p| {
                if (p.left) |c| if (theme.utf8DisplayWidth(c.text) > text_w) return true;
                if (p.right) |c| if (theme.utf8DisplayWidth(c.text) > text_w) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Draw rows with vertical and horizontal scroll options and optional `‹` / `›` overflow indicators.
pub fn drawWithOptions(win: vaxis.Window, t: theme.ThemeTokens, lay: Layout, opts: DrawOptions) usize {
    var y: usize = 0;
    var idx = opts.scroll;
    while (y < win.height and idx < lay.rows.len) : ({
        y += 1;
        idx += 1;
    }) {
        const rw = win.child(.{ .y_off = @intCast(y), .height = 1 });
        drawRow(rw, t, lay, lay.rows[idx], opts.hscroll, opts.show_overflow);
    }
    return y;
}

/// Draw rows `scroll..` into `win` (one row per window line, text clipped, never wrapped).
/// Returns the number of rows drawn. `lay` is borrowed_in_cb.
pub fn draw(win: vaxis.Window, t: theme.ThemeTokens, lay: Layout, scroll: usize) usize {
    return drawWithOptions(win, t, lay, .{ .scroll = scroll, .hscroll = 0, .show_overflow = false });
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

test "intra-line LCS forward DP handles append, suffix, insert, repeated tokens, and CJK" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // 1. a b -> a b c
    {
        const lines = [_]Line{ .{ .op = .del, .text = "a b" }, .{ .op = .add, .text = "a b c" } };
        const d: Diff = .{ .hunks = &.{.{ .old_start = 1, .old_lines = 1, .new_start = 1, .new_lines = 1, .lines = &lines }} };
        const lay = try layoutRows(a, &d, .{});
        try std.testing.expectEqual(@as(usize, 0), lay.rows[0].line.spans.len);
        try std.testing.expectEqual(@as(usize, 1), lay.rows[1].line.spans.len);
        try std.testing.expectEqualStrings(" c", lay.rows[1].line.text[lay.rows[1].line.spans[0].start..lay.rows[1].line.spans[0].end]);
    }
    // 2. x=y -> x=y+z
    {
        const lines = [_]Line{ .{ .op = .del, .text = "x=y" }, .{ .op = .add, .text = "x=y+z" } };
        const d: Diff = .{ .hunks = &.{.{ .old_start = 1, .old_lines = 1, .new_start = 1, .new_lines = 1, .lines = &lines }} };
        const lay = try layoutRows(a, &d, .{});
        try std.testing.expectEqual(@as(usize, 0), lay.rows[0].line.spans.len);
        try std.testing.expectEqual(@as(usize, 1), lay.rows[1].line.spans.len);
        try std.testing.expectEqualStrings("+z", lay.rows[1].line.text[lay.rows[1].line.spans[0].start..lay.rows[1].line.spans[0].end]);
    }
    // 3. x=y; -> x=y+z;
    {
        const lines = [_]Line{ .{ .op = .del, .text = "x=y;" }, .{ .op = .add, .text = "x=y+z;" } };
        const d: Diff = .{ .hunks = &.{.{ .old_start = 1, .old_lines = 1, .new_start = 1, .new_lines = 1, .lines = &lines }} };
        const lay = try layoutRows(a, &d, .{});
        try std.testing.expectEqual(@as(usize, 0), lay.rows[0].line.spans.len);
        try std.testing.expectEqual(@as(usize, 1), lay.rows[1].line.spans.len);
        try std.testing.expectEqualStrings("+z", lay.rows[1].line.text[lay.rows[1].line.spans[0].start..lay.rows[1].line.spans[0].end]);
    }
    // 4. pure middle insert: foo(a) -> foo(x, a)
    {
        const lines = [_]Line{ .{ .op = .del, .text = "foo(a)" }, .{ .op = .add, .text = "foo(x, a)" } };
        const d: Diff = .{ .hunks = &.{.{ .old_start = 1, .old_lines = 1, .new_start = 1, .new_lines = 1, .lines = &lines }} };
        const lay = try layoutRows(a, &d, .{});
        try std.testing.expectEqual(@as(usize, 0), lay.rows[0].line.spans.len);
        try std.testing.expectEqual(@as(usize, 1), lay.rows[1].line.spans.len);
        try std.testing.expectEqualStrings("x, ", lay.rows[1].line.text[lay.rows[1].line.spans[0].start..lay.rows[1].line.spans[0].end]);
    }
    // 5. repeated tokens: a + a -> a + b + a
    {
        const lines = [_]Line{ .{ .op = .del, .text = "a + a" }, .{ .op = .add, .text = "a + b + a" } };
        const d: Diff = .{ .hunks = &.{.{ .old_start = 1, .old_lines = 1, .new_start = 1, .new_lines = 1, .lines = &lines }} };
        const lay = try layoutRows(a, &d, .{});
        try std.testing.expectEqual(@as(usize, 0), lay.rows[0].line.spans.len);
        try std.testing.expectEqual(@as(usize, 1), lay.rows[1].line.spans.len);
        try std.testing.expectEqualStrings(" + b", lay.rows[1].line.text[lay.rows[1].line.spans[0].start..lay.rows[1].line.spans[0].end]);
    }
    // 6. CJK tokens & mixed CJK string literal
    {
        const lines = [_]Line{ .{ .op = .del, .text = "你好 世界" }, .{ .op = .add, .text = "你好 新 世界" } };
        const d: Diff = .{ .hunks = &.{.{ .old_start = 1, .old_lines = 1, .new_start = 1, .new_lines = 1, .lines = &lines }} };
        const lay = try layoutRows(a, &d, .{});
        try std.testing.expectEqual(@as(usize, 0), lay.rows[0].line.spans.len);
        try std.testing.expectEqual(@as(usize, 1), lay.rows[1].line.spans.len);
        try std.testing.expectEqualStrings(" 新", lay.rows[1].line.text[lay.rows[1].line.spans[0].start..lay.rows[1].line.spans[0].end]);
    }
    {
        const lines = [_]Line{ .{ .op = .del, .text = "const msg = \"你好\";" }, .{ .op = .add, .text = "const msg = \"你好世界\";" } };
        const d: Diff = .{ .hunks = &.{.{ .old_start = 1, .old_lines = 1, .new_start = 1, .new_lines = 1, .lines = &lines }} };
        const lay = try layoutRows(a, &d, .{});
        try std.testing.expectEqual(@as(usize, 1), lay.rows[0].line.spans.len);
        try std.testing.expectEqualStrings("你好", lay.rows[0].line.text[lay.rows[0].line.spans[0].start..lay.rows[0].line.spans[0].end]);
        try std.testing.expectEqual(@as(usize, 1), lay.rows[1].line.spans.len);
        try std.testing.expectEqualStrings("你好世界", lay.rows[1].line.text[lay.rows[1].line.spans[0].start..lay.rows[1].line.spans[0].end]);
    }
}

test "max_rows budget keeps exact more count and skips invisible pairs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const lines = [_]Line{
        .{ .op = .del, .text = "alpha one" },
        .{ .op = .del, .text = "beta two" },
        .{ .op = .add, .text = "alpha ONE" },
        .{ .op = .add, .text = "beta TWO" },
        .{ .op = .ctx, .text = "end" },
    };
    const d: Diff = .{ .hunks = &.{.{ .old_start = 1, .old_lines = 3, .new_start = 1, .new_lines = 3, .lines = &lines }} };
    const lay = try layoutRows(a, &d, .{ .max_rows = 2 });
    try std.testing.expectEqual(@as(usize, 3), lay.rows.len);
    try std.testing.expectEqual(@as(usize, 1), lay.rows[0].line.spans.len);
    try std.testing.expectEqualStrings("one", lay.rows[0].line.text[lay.rows[0].line.spans[0].start..lay.rows[0].line.spans[0].end]);
    try std.testing.expectEqual(@as(usize, 3), lay.rows[2].more);
}

test "drawWithOptions horizontal scroll and overflow indicators handle ASCII, split, and CJK" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = (try parseText(a, fixture)).?;
    const lay = try layoutRows(a, &d, .{});
    const t = theme.themeTokens(.dark);

    var screen = try vaxis.Screen.init(alloc, .{ .rows = 8, .cols = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);

    // At hscroll = 0 with show_overflow = true, right edge displays ›
    _ = drawWithOptions(testWin(&screen), t, lay, .{ .scroll = 0, .hscroll = 0, .show_overflow = true });
    const r0_right = try screenRow(a, &screen, 1);
    try std.testing.expectEqualStrings(" 9    │ - const value =›", r0_right);

    // At hscroll = 6 with show_overflow = true, both ‹ and › show
    _ = drawWithOptions(testWin(&screen), t, lay, .{ .scroll = 0, .hscroll = 6, .show_overflow = true });
    const r1_mid = try screenRow(a, &screen, 1);
    try std.testing.expectEqualStrings(" 9    │ - ‹alue = compu›", r1_mid);

    // At hscroll = 15, right indicator disappears once end of line fits
    _ = drawWithOptions(testWin(&screen), t, lay, .{ .scroll = 0, .hscroll = 15, .show_overflow = true });
    const r1_end = try screenRow(a, &screen, 1);
    try std.testing.expect(std.mem.indexOf(u8, r1_end, "‹mpute(a, b);") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1_end, "›") == null);

    // CJK character straddling hscroll pads cleanly without splitting wide glyph
    const cjk_lines = [_]Line{.{ .op = .del, .text = "你好abc" }};
    const cjk_d: Diff = .{ .hunks = &.{.{ .old_start = 1, .old_lines = 1, .new_start = 1, .new_lines = 0, .lines = &cjk_lines }} };
    const cjk_lay = try layoutRows(a, &cjk_d, .{});
    var cjk_screen = try vaxis.Screen.init(alloc, .{ .rows = 1, .cols = 16, .x_pixel = 0, .y_pixel = 0 });
    defer cjk_screen.deinit(alloc);
    _ = drawWithOptions(testWin(&cjk_screen), t, cjk_lay, .{ .scroll = 0, .hscroll = 2, .show_overflow = true });
    // Prefix is 8 cols (" 1    │ "), col 8 is '‹', col 9 is padded space for second half of '好', col 10..12 is "abc"
    try std.testing.expectEqualStrings("‹", cjk_screen.readCell(8, 0).?.char.grapheme);
    try std.testing.expectEqualStrings(" ", cjk_screen.readCell(9, 0).?.char.grapheme);
    try std.testing.expectEqualStrings("a", cjk_screen.readCell(10, 0).?.char.grapheme);
    try std.testing.expect(maxLineWidth(lay) >= 28);
}
