//! tui/markdown.zig — Streaming Markdown/thinking/code state machine, inline parser, and activity summary formatting.

const std = @import("std");
const theme = @import("theme.zig");

const nowTuiMs = theme.nowTuiMs;
const codepointDisplayWidth = theme.codepointDisplayWidth;
const utf8DisplayWidth = theme.utf8DisplayWidth;
const truncateUtf8ToWidth = theme.truncateUtf8ToWidth;
const formatDurationCompact = theme.formatDurationCompact;
const isWhitespace = theme.isWhitespace;
const sanitizeTerminalText = theme.sanitizeTerminalText;
const Telemetry = theme.Telemetry;
const Layout = theme.Layout;

pub const LineKind = enum {
    paragraph,
    heading1,
    heading2,
    heading3,
    heading4,
    bullet_list,
    ordered_list,
    code_fence_open,
    code_line,
    code_fence_close,
    thinking,
    blockquote,
    hr,
    table_row,
    tool_running,
    tool_ok,
    tool_err,
    tool_output,
    user_message,
};

pub const InlineSpanKind = enum {
    plain,
    bold,
    italic,
    bold_italic,
    code,
    strike,
    link_label,
    link_url,
};

pub const InlineStyleFlags = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    code: bool = false,
    strike: bool = false,
    _pad: u4 = 0,
};

pub const InlineSpan = struct {
    kind: InlineSpanKind,
    text: []const u8,
    uri: []const u8 = "",
    flags: InlineStyleFlags = .{},
};

pub fn isInlineWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

pub fn kindFromFlags(f: InlineStyleFlags) InlineSpanKind {
    if (f.code) return .code;
    if (f.bold and f.italic) return .bold_italic;
    if (f.bold) return .bold;
    if (f.italic) return .italic;
    if (f.strike) return .strike;
    return .plain;
}

pub fn findClosingDelimSkippingCode(text: []const u8, start: usize, delim: []const u8) ?usize {
    var j = start;
    while (j + delim.len <= text.len) {
        if (text[j] == '\\' and j + 1 < text.len) {
            j += 2;
            continue;
        }
        if (text[j] == '`' and !std.mem.eql(u8, delim, "`")) {
            if (std.mem.indexOfScalarPos(u8, text, j + 1, '`')) |c_end| {
                j = c_end + 1;
                continue;
            }
        }
        if (std.mem.startsWith(u8, text[j..], delim)) {
            return j;
        }
        j += 1;
    }
    return null;
}

pub fn findClosingItalicStar(text: []const u8, start: usize) ?usize {
    var j = start;
    while (j < text.len) {
        if (text[j] == '\\' and j + 1 < text.len) {
            j += 2;
            continue;
        }
        if (text[j] == '`') {
            if (std.mem.indexOfScalarPos(u8, text, j + 1, '`')) |c_end| {
                j = c_end + 1;
                continue;
            }
        }
        if (text[j] == '*') {
            if (j + 1 < text.len and text[j + 1] == '*') {
                while (j < text.len and text[j] == '*') : (j += 1) {}
                continue;
            }
            if (j > start and text[j - 1] != ' ') {
                return j;
            }
        }
        j += 1;
    }
    return null;
}

pub fn findClosingItalicUnderscore(text: []const u8, start: usize) ?usize {
    var j = start;
    while (j < text.len) {
        if (text[j] == '\\' and j + 1 < text.len) {
            j += 2;
            continue;
        }
        if (text[j] == '`') {
            if (std.mem.indexOfScalarPos(u8, text, j + 1, '`')) |c_end| {
                j = c_end + 1;
                continue;
            }
        }
        if (text[j] == '_' and j > start and text[j - 1] != ' ' and
            (j + 1 >= text.len or !isInlineWordByte(text[j + 1])))
        {
            return j;
        }
        j += 1;
    }
    return null;
}

fn parseInlineRecursive(
    preview: bool,
    alloc: std.mem.Allocator,
    text: []const u8,
    inherited: InlineStyleFlags,
    depth: u8,
    spans: *std.ArrayList(InlineSpan),
) !void {
    const plain_kind = kindFromFlags(inherited);
    var i: usize = 0;
    var plain_start: usize = 0;
    var cached_close_br: ?usize = null;
    var no_more_brackets = false;
    var failed_paren_br: ?usize = null;
    var no_more_parens_from: usize = text.len;
    var no_more_backtick = false;
    var no_more_triple_star = false;
    var no_more_dbl_star = false;
    var no_more_dbl_under = false;
    var no_more_tilde = false;
    var no_more_italic_star = false;
    var no_more_italic_under = false;

    while (i < text.len) {
        // 0. Backslash escape for Markdown punctuation
        if (text[i] == '\\' and i + 1 < text.len and switch (text[i + 1]) {
            '\\', '`', '*', '_', '~', '[', ']', '|' => true,
            else => false,
        }) {
            if (i > plain_start) {
                try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
            }
            try spans.append(alloc, .{ .kind = plain_kind, .text = text[i + 1 .. i + 2], .flags = inherited });
            i += 2;
            plain_start = i;
            continue;
        }

        // 1. Inline code: `...` (preserves outer bold/italic/strike)
        if (text[i] == '`' and !no_more_backtick) {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |close_idx| {
                if (close_idx > i + 1) {
                    if (i > plain_start) {
                        try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                    }
                    var cf = inherited;
                    cf.code = true;
                    try spans.append(alloc, .{ .kind = .code, .text = text[i + 1 .. close_idx], .flags = cf });
                    i = close_idx + 1;
                    plain_start = i;
                    continue;
                }
            } else {
                no_more_backtick = true;
            }
        }

        // 2. Link: [label](url) — O(L) cached bracket/paren lookahead to prevent O(L^2) on unclosed `[`
        if (text[i] == '[' and !no_more_brackets) {
            if (cached_close_br == null or i >= cached_close_br.?) {
                cached_close_br = std.mem.indexOfScalarPos(u8, text, i + 1, ']');
                if (cached_close_br == null) no_more_brackets = true;
            }
            if (cached_close_br) |close_br| {
                const image = i > plain_start and text[i - 1] == '!';
                if ((image or close_br > i + 1) and close_br + 1 < text.len and text[close_br + 1] == '(' and
                    (failed_paren_br == null or failed_paren_br.? != close_br) and
                    close_br + 2 < no_more_parens_from)
                {
                    if (std.mem.indexOfScalarPos(u8, text, close_br + 2, ')')) |close_par| {
                        const before = if (image) i - 1 else i;
                        if (before > plain_start) {
                            try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..before], .flags = inherited });
                        }
                        const raw_url = text[close_br + 2 .. close_par];
                        const label = text[i + 1 .. close_br];
                        if (image) {
                            // Never auto-load an image URL from assistant output.
                            try spans.append(alloc, .{ .kind = .link_label, .text = try alloc.print(theme.Glyph.image ++ " {s}", .{if (label.len > 0) label else std.fs.path.basename(raw_url)}), .uri = raw_url, .flags = inherited });
                            if (std.mem.indexOf(u8, raw_url, "://") == null and !std.fs.path.isAbsolute(raw_url))
                                try spans.append(alloc, .{ .kind = .plain, .text = " [Alt+I]", .flags = inherited });
                        } else try spans.append(alloc, .{ .kind = .link_label, .text = label, .uri = raw_url, .flags = inherited });
                        if (close_par > close_br + 2 and !image) {
                            try spans.append(alloc, .{ .kind = .link_url, .text = raw_url, .uri = raw_url, .flags = inherited });
                        }
                        i = close_par + 1;
                        plain_start = i;
                        cached_close_br = null;
                        continue;
                    } else {
                        failed_paren_br = close_br;
                        no_more_parens_from = @min(no_more_parens_from, close_br + 2);
                    }
                }
            }
        }

        if (depth < 4) {
            // 3. Bold italic: ***...***
            if (!no_more_triple_star and i + 5 < text.len and text[i] == '*' and text[i + 1] == '*' and text[i + 2] == '*') {
                if (findClosingDelimSkippingCode(text, i + 3, "***")) |close_idx| {
                    if (close_idx > i + 3) {
                        if (i > plain_start) {
                            try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                        }
                        var nf = inherited;
                        nf.bold = true;
                        nf.italic = true;
                        try parseInlineRecursive(false, alloc, text[i + 3 .. close_idx], nf, depth + 1, spans);
                        i = close_idx + 3;
                        plain_start = i;
                        continue;
                    }
                } else {
                    no_more_triple_star = true;
                }
            }

            // 4. Bold: **...** or __...__
            if (i + 3 < text.len and ((text[i] == '*' and text[i + 1] == '*' and !no_more_dbl_star) or
                (text[i] == '_' and text[i + 1] == '_' and !no_more_dbl_under)))
            {
                const delim = text[i .. i + 2];
                if (findClosingDelimSkippingCode(text, i + 2, delim)) |close_idx| {
                    if (close_idx > i + 2) {
                        if (i > plain_start) {
                            try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                        }
                        var nf = inherited;
                        nf.bold = true;
                        try parseInlineRecursive(false, alloc, text[i + 2 .. close_idx], nf, depth + 1, spans);
                        i = close_idx + 2;
                        plain_start = i;
                        continue;
                    }
                } else {
                    if (text[i] == '*') no_more_dbl_star = true else no_more_dbl_under = true;
                }
            }

            // 5. Strikethrough: ~~...~~
            if (!no_more_tilde and i + 3 < text.len and text[i] == '~' and text[i + 1] == '~') {
                if (findClosingDelimSkippingCode(text, i + 2, "~~")) |close_idx| {
                    if (close_idx > i + 2) {
                        if (i > plain_start) {
                            try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                        }
                        var nf = inherited;
                        nf.strike = true;
                        try parseInlineRecursive(false, alloc, text[i + 2 .. close_idx], nf, depth + 1, spans);
                        i = close_idx + 2;
                        plain_start = i;
                        continue;
                    }
                } else {
                    no_more_tilde = true;
                }
            }

            // 6. Italic: *...* (supports `*这是\`test\`*` and `* 这是\`test\`*` while rejecting `a * b * c`) or word-boundary _..._
            const allow_star_open = !no_more_italic_star and text[i] == '*' and i + 2 < text.len and text[i + 1] != '*' and
                (text[i + 1] != ' ' or (i == 0 and text[i + 2] != ' '));
            if (allow_star_open) {
                if (findClosingItalicStar(text, i + 1)) |close_idx| {
                    if (close_idx > i + 1 and text[close_idx - 1] != ' ') {
                        if (i > plain_start) {
                            try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                        }
                        var nf = inherited;
                        nf.italic = true;
                        try parseInlineRecursive(false, alloc, text[i + 1 .. close_idx], nf, depth + 1, spans);
                        i = close_idx + 1;
                        plain_start = i;
                        continue;
                    }
                } else {
                    no_more_italic_star = true;
                }
            }
            if (!no_more_italic_under and text[i] == '_' and i + 2 < text.len and text[i + 1] != '_' and text[i + 1] != ' ' and
                (i == 0 or !isInlineWordByte(text[i - 1])))
            {
                if (findClosingItalicUnderscore(text, i + 1)) |close_idx| {
                    if (i > plain_start) {
                        try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                    }
                    var nf = inherited;
                    nf.italic = true;
                    try parseInlineRecursive(false, alloc, text[i + 1 .. close_idx], nf, depth + 1, spans);
                    i = close_idx + 1;
                    plain_start = i;
                    continue;
                } else {
                    no_more_italic_under = true;
                }
            }
        }

        // Only the live, unfinished line may have an opening delimiter
        // without its closer. Style its contents in place, retaining the
        // original bytes for normal parsing when the line is committed.
        if (preview and depth < 4) {
            const rest = text[i..];
            const c = rest[0];
            const word = i > 0 and isInlineWordByte(text[i - 1]);
            // A partial link has no clickable URI. Show the label in its final
            // position, and keep a long image path from flashing on screen.
            if (c == '[' and !word) {
                const close = std.mem.indexOfScalar(u8, rest, ']') orelse rest.len;
                const next = @min(close + 1, rest.len);
                if (next == rest.len or rest[next] == '(') {
                    const image = i > plain_start and text[i - 1] == '!';
                    const prefix = i - @as(usize, @intFromBool(image));
                    if (prefix > plain_start) try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..prefix], .flags = inherited });
                    if (image) try spans.append(alloc, .{ .kind = .plain, .text = theme.Glyph.image ++ " ", .flags = inherited });
                    if (close > 1) try spans.append(alloc, .{ .kind = .link_label, .text = rest[1..close], .flags = inherited });
                    if (!image and next < rest.len) {
                        try spans.append(alloc, .{ .kind = .plain, .text = " ", .flags = inherited });
                        try spans.append(alloc, .{ .kind = .plain, .text = rest[next..], .flags = inherited });
                    }
                    return;
                }
            }
            var flags = inherited;
            var n: usize = 0;
            if (c == '`') {
                flags.code = true;
                n = 1;
            } else if (std.mem.startsWith(u8, rest, "***")) {
                flags.bold = true;
                flags.italic = true;
                n = 3;
            } else if (std.mem.startsWith(u8, rest, "**") or std.mem.startsWith(u8, rest, "__")) {
                flags.bold = true;
                n = 2;
            } else if (std.mem.startsWith(u8, rest, "~~")) {
                flags.strike = true;
                n = 2;
            } else if ((c == '*' or c == '_') and !word and (rest.len == 1 or rest[1] != ' ')) {
                flags.italic = true;
                n = 1;
            }
            if (n != 0) {
                if (i > plain_start) try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                var body = rest[n..];
                if (n > 1 and body.len > 0 and body[body.len - 1] == c) body = body[0 .. body.len - 1];
                if (flags.code) {
                    if (body.len > 0) try spans.append(alloc, .{ .kind = .code, .text = body, .flags = flags });
                } else try parseInlineRecursive(true, alloc, body, flags, depth + 1, spans);
                return;
            }
        }

        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i = @min(text.len, i + seq_len);
        if (i < text.len) {
            const next = std.mem.indexOfAnyPos(u8, text, i, "\\`[*_~") orelse text.len;
            if (next > i) {
                const guard = @max(i, next -| 3);
                var clean_tail = true;
                for (text[guard..next]) |tb| {
                    if (tb >= 0x80) {
                        clean_tail = false;
                        break;
                    }
                }
                i = if (clean_tail) next else guard;
            }
        }
    }

    if (plain_start < text.len) {
        try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..], .flags = inherited });
    }
}

/// Preview spans borrow their text from the current tail arena (borrowed_in_cb).
pub fn previewInlineMarkdown(alloc: std.mem.Allocator, text: []const u8) ![]InlineSpan {
    var spans: std.ArrayList(InlineSpan) = .empty;
    errdefer spans.deinit(alloc);
    try parseInlineRecursive(true, alloc, text, .{}, 0, &spans);
    return spans.toOwnedSlice(alloc);
}

pub fn parseInlineMarkdown(alloc: std.mem.Allocator, text: []const u8) ![]InlineSpan {
    if (text.len == 0) return &.{};
    if (std.mem.indexOfAny(u8, text, "\\`[*_~") == null) {
        const single = try alloc.alloc(InlineSpan, 1);
        single[0] = .{ .kind = .plain, .text = text };
        return single;
    }
    var spans: std.ArrayList(InlineSpan) = .empty;
    errdefer spans.deinit(alloc);
    try parseInlineRecursive(false, alloc, text, .{}, 0, &spans);
    return spans.toOwnedSlice(alloc);
}

pub fn freeWrappedSpanRows(alloc: std.mem.Allocator, rows: [][]InlineSpan) void {
    for (rows) |r| alloc.free(r);
    alloc.free(rows);
}

pub fn wrapSpansToWidth(alloc: std.mem.Allocator, spans: []const InlineSpan, max_cols: usize) ![][]InlineSpan {
    var rows: std.ArrayList([]InlineSpan) = .empty;
    errdefer {
        for (rows.items) |r| alloc.free(r);
        rows.deinit(alloc);
    }
    var cur_row: std.ArrayList(InlineSpan) = .empty;
    errdefer cur_row.deinit(alloc);

    if (spans.len == 0 or max_cols == 0) {
        const dup = try alloc.dupe(InlineSpan, spans);
        errdefer alloc.free(dup);
        try rows.append(alloc, dup);
        cur_row.deinit(alloc);
        return rows.toOwnedSlice(alloc);
    }

    // Fast path: non-empty printable-ASCII spans that fit on a single row need no UTF-8 decode or ArrayList slack.
    blk_fit: {
        var total_ascii: usize = 0;
        for (spans) |sp| {
            if (sp.text.len == 0) break :blk_fit;
            total_ascii += sp.text.len;
            if (total_ascii > max_cols) break :blk_fit;
            for (sp.text) |b| {
                if (b < 0x20 or b >= 0x7F) break :blk_fit;
            }
        }
        const dup = try alloc.dupe(InlineSpan, spans);
        errdefer alloc.free(dup);
        const one = try alloc.alloc([]InlineSpan, 1);
        one[0] = dup;
        return one;
    }

    var cur_cols: usize = 0;
    for (spans) |sp| {
        if (sp.text.len == 0) continue;
        var seg_start: usize = 0;
        var pos: usize = 0;
        var last_sp_start: ?usize = null;
        var last_sp_end: ?usize = null;
        var has_ideograph = false;

        while (pos < sp.text.len) {
            while (pos < sp.text.len and cur_cols < max_cols) {
                const ab = sp.text[pos];
                if (ab < 0x20 or ab >= 0x7F) break;
                if (ab == ' ') {
                    last_sp_start = pos;
                    last_sp_end = pos + 1;
                }
                cur_cols += 1;
                pos += 1;
            }
            if (pos >= sp.text.len) break;

            const b0 = sp.text[pos];
            var next_pos: usize = pos + 1;
            var w: usize = 1;
            var ideograph = false;
            if (b0 < 0x20 or b0 >= 0x7F) {
                const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch 1;
                next_pos = @min(sp.text.len, pos + seq_len);
                const cp: u21 = if (next_pos - pos == seq_len)
                    (std.unicode.utf8Decode(sp.text[pos..next_pos]) catch b0)
                else
                    b0;
                w = codepointDisplayWidth(cp);
                ideograph = (cp >= 0x3400 and cp <= 0x9fff) or (cp >= 0xf900 and cp <= 0xfaff) or
                    (cp >= 0x20000 and cp <= 0x323af);
            }

            if (cur_cols + w > max_cols and (cur_cols > 0 or pos > seg_start)) {
                if (last_sp_start) |sp_st| {
                    if (sp_st > seg_start) {
                        try cur_row.append(alloc, .{ .kind = sp.kind, .text = sp.text[seg_start..sp_st], .uri = sp.uri, .flags = sp.flags });
                        try rows.append(alloc, try cur_row.toOwnedSlice(alloc));
                        seg_start = last_sp_end.?;
                        pos = seg_start;
                        cur_cols = 0;
                        last_sp_start = null;
                        last_sp_end = null;
                        continue;
                    }
                }
                if (seg_start == 0 and !has_ideograph and last_sp_start == null and cur_row.items.len > 0) {
                    const last_idx = cur_row.items.len - 1;
                    const prev_txt = cur_row.items[last_idx].text;
                    if (prev_txt.len > 0 and prev_txt[prev_txt.len - 1] == ' ' and
                        (cur_row.items.len > 1 or prev_txt.len > 1))
                    {
                        if (prev_txt.len == 1) {
                            _ = cur_row.pop();
                        } else {
                            cur_row.items[last_idx].text = prev_txt[0 .. prev_txt.len - 1];
                        }
                        try rows.append(alloc, try cur_row.toOwnedSlice(alloc));
                        pos = 0;
                        cur_cols = 0;
                        continue;
                    }
                }
                if (pos > seg_start) {
                    try cur_row.append(alloc, .{ .kind = sp.kind, .text = sp.text[seg_start..pos], .uri = sp.uri, .flags = sp.flags });
                }
                try rows.append(alloc, try cur_row.toOwnedSlice(alloc));
                seg_start = pos;
                cur_cols = 0;
                last_sp_start = null;
                last_sp_end = null;
                // Re-evaluate current char on fresh row
                continue;
            }

            // A Chinese run after a space can wrap between ideographs. Never
            // rewind the whole run to that space as the live paragraph grows.
            if (ideograph) {
                has_ideograph = true;
                last_sp_start = null;
                last_sp_end = null;
            } else if (sp.text[pos] == ' ') {
                last_sp_start = pos;
                last_sp_end = next_pos;
            }
            cur_cols += w;
            pos = next_pos;
        }
        if (seg_start < sp.text.len) {
            try cur_row.append(alloc, .{ .kind = sp.kind, .text = sp.text[seg_start..], .uri = sp.uri, .flags = sp.flags });
        }
    }

    if (cur_row.items.len > 0 or rows.items.len == 0) {
        try rows.append(alloc, try cur_row.toOwnedSlice(alloc));
    } else {
        cur_row.deinit(alloc);
    }
    return rows.toOwnedSlice(alloc);
}

pub const ThinkingSegment = struct {
    turn_num: usize = 0,
    start_ms: i64 = 0,
    end_ms: ?i64 = null,
    raw_bytes: usize = 0,
    exact_tokens: ?u64 = null,
    tokens_attached: bool = false,
};

pub const RenderedLine = struct {
    kind: LineKind,
    text: []u8, // owned by MarkdownStreamState
    tool_target: []u8 = &.{}, // owned by MarkdownStreamState when len > 0
    fence_lang: [32]u8 = @splat(0),
    fence_lang_len: usize = 0,
    indent: u8 = 0,
    call_id: [64]u8 = @splat(0),
    call_id_len: u8 = 0,
    thinking_seg_idx: ?u32 = null,
    stable_id: u64 = 0,
    code_line_no: usize = 0,
    // Tool-row metadata (tool_* lines only); all optional so old fixtures/replays render as before.
    start_ms: i64 = 0,
    duration_ms: ?u64 = null,
    exit_code: ?i32 = null,
    diff_added: ?u32 = null,
    diff_removed: ?u32 = null,
    output_total: u32 = 0, // total non-empty output lines (>= stored tool_output lines)
    cancelled: bool = false,
    display_json: []u8 = &.{}, // raw protocol `display` object (diff/todo); owned when len > 0

    pub fn hasReviewDiff(self: *const RenderedLine) bool {
        return self.kind == .tool_ok and self.display_json.len > 0 and (self.diff_added != null or self.diff_removed != null);
    }

    pub fn langSlice(self: *const RenderedLine) []const u8 {
        return self.fence_lang[0..self.fence_lang_len];
    }

    pub fn callIdSlice(self: *const RenderedLine) []const u8 {
        return self.call_id[0..self.call_id_len];
    }
};

pub const TurnOutcome = enum {
    completed,
    failed,
    interrupted,
};

pub const TurnIndex = std.ArrayList(usize);

pub const ActiveToolEntry = struct {
    line_idx: usize,
    stable_id: u64,
    tool_index: ?u32 = null,
};

/// Optional metadata carried by a `tool_end` event (all fields additive in the wire protocol).
pub const ToolEndInfo = struct {
    tool_index: ?u32 = null,
    duration_ms: ?u64 = null,
    exit_code: ?i32 = null,
    output_total_lines: ?u32 = null,
    diff_added: ?u32 = null,
    diff_removed: ?u32 = null,
    /// Raw JSON of the protocol `display` object; borrowed_in_cb, copied_by_callee.
    display_json: []const u8 = "",
};

pub const CodeTokenKind = enum {
    plain,
    keyword,
    string,
    comment,
    number,
};

pub const CodeToken = struct {
    kind: CodeTokenKind,
    text: []const u8, // borrowed from input line
};

/// One user turn may include several model calls. Keep its snapshot separate
/// from the transcript text so rendering a rate never invalidates wrapped rows.
pub const TurnMetrics = struct {
    // Only a turn-end event seals a turn. Tool completion and the end of a
    // thought leave the last visible action in place between model calls.
    pub const Action = enum { processing, thinking, tool, replying };
    action: Action = .processing,
    // The local optimistic turn number may differ after a branch change.
    server_turn: ?u64 = null,
    // A steer has its own user bubble but shares the turn's disclosure.
    continues_previous: bool = false,
    // Ordered event identity survives a steer. Tool call IDs can be reused.
    last_accounted_seq: ?u64 = null,
    last_unsequenced_end: ?u64 = null,
    outcome: ?TurnOutcome = null,
    elapsed_ms: ?u64 = null,
    model: [128]u8 = @splat(0),
    model_len: u8 = 0,
    tool_count: u32 = 0,
    // Offsets from the prompt survive prepending an older transcript page.
    reply_end: ?usize = null,
    // A steer can move the active prompt past a still-running tool.
    last_tool: ?isize = null,
    last_thought: ?usize = null,
    tracked: bool = false,
    prompt: u64 = 0,
    window: u32 = 0,
    prompt_estimated: bool = false,
    cache_inputs: u64 = 0,
    cache_hits: u64 = 0,
    output: u64 = 0,
    output_estimated: bool = false,
    timed_tokens: u64 = 0,
    started_ms: ?i64 = null,
    first_delta_ms: ?u64 = null,
    tool_ms: ?u64 = null,
    reasoning: ?u64 = null,
    decode_seconds: f64 = 0,
    last_rate: u32 = 0,
    receipt_rate: ?u32 = null,
    live_rate: u32 = 0,
    rate_estimated: bool = false,

    pub fn hasProgress(self: *const TurnMetrics) bool {
        return self.started_ms != null or self.outcome != null;
    }

    /// Model id copied_by_callee. Never resolve a previous reply against current settings.
    pub fn setModel(self: *TurnMetrics, id: []const u8) void {
        var len = @min(id.len, self.model.len);
        while (len < id.len and len > 0 and id[len] & 0xc0 == 0x80) len -= 1;
        @memcpy(self.model[0..len], id[0..len]);
        self.model_len = @intCast(len);
    }

    pub fn rate(self: TurnMetrics) u32 {
        if (self.live_rate > 0) return self.live_rate;
        if (self.decode_seconds <= 0) return self.last_rate;
        return @intFromFloat(@round(@as(f64, @floatFromInt(self.timed_tokens)) / self.decode_seconds));
    }

    pub fn record(self: *TurnMetrics, prompt: u64, window: u32, estimated_prompt: bool, hits: ?u64, output: u64, estimated_output: bool, speed: u32) void {
        self.tracked = true;
        self.live_rate = 0;
        self.prompt = prompt;
        self.window = window;
        self.prompt_estimated = estimated_prompt;
        if (hits) |n| {
            self.cache_inputs +|= prompt;
            self.cache_hits +|= @min(prompt, n);
        }
        self.output +|= output;
        self.output_estimated = self.output_estimated or estimated_output;
        self.last_rate = speed;
        if (speed > 0 and output > 0) {
            self.timed_tokens +|= output;
            self.decode_seconds += @as(f64, @floatFromInt(output)) / @as(f64, @floatFromInt(speed));
        }
    }
};

pub const MarkdownStreamState = struct {
    in_code_fence: bool = false,
    fence_lang: [32]u8 = @splat(0),
    fence_lang_len: usize = 0,
    in_thinking: bool = false,
    turn_count: usize = 0,
    content_generation: u64 = 0,
    committed_generation: u64 = 0,
    prefix_generation: u64 = 0,
    /// Bumped by every in-place edit of already committed lines or thinking segments (tool end, freeze, rewind,
    /// prepend, ...). Plain appends leave it alone, which lets the layout keep rows of the closed prefix of the active turn.
    edit_generation: u64 = 0,
    last_turn_start_li: usize = 0,
    active_tool_count: usize = 0,
    next_line_id: u64 = 1,
    current_code_line_no: usize = 0,
    io_opt: ?std.Io = null,
    clock_override_ms: ?i64 = null,
    line_buf: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(RenderedLine) = .empty,
    turn_starts: TurnIndex = .empty,
    turn_metrics: std.ArrayList(TurnMetrics) = .empty,
    // A transcript page can start with the end of one earlier turn.
    leading_summary: ?TurnMetrics = null,
    turn_ids: std.ArrayList(u64) = .empty,
    next_turn_id_hint: u64 = 1,
    // Only confirmed server IDs belong here. Optimistic prompts, including
    // steers, can advance next_turn_id_hint without starting a server turn.
    last_done_turn: u64 = 0,
    active_tools: std.ArrayList(ActiveToolEntry) = .empty,
    thinking_segments: std.ArrayList(ThinkingSegment) = .empty,
    active_thinking_seg: ?usize = null,
    attempt_line_mark: usize = 0,
    attempt_thinking_mark: usize = 0,
    attempt_action: TurnMetrics.Action = .processing,
    attempt_tool_count: u32 = 0,
    attempt_tool: ?isize = null,
    attempt_thought: ?usize = null,

    pub fn init() MarkdownStreamState {
        return .{};
    }

    fn allocLineId(self: *MarkdownStreamState) u64 {
        const id = self.next_line_id;
        self.next_line_id += 1;
        return id;
    }

    fn appendLineWithId(self: *MarkdownStreamState, alloc: std.mem.Allocator, item_in: RenderedLine) !usize {
        var item = item_in;
        if (item.stable_id == 0) item.stable_id = self.allocLineId();
        const idx = self.lines.items.len;
        try self.lines.append(alloc, item);
        return idx;
    }

    // A call rejected during planning can finish ahead of an earlier, identical
    // call. Use the model step's slot. Older peers only carry an ID and target.
    fn activeToolIndex(self: *const MarkdownStreamState, call_id: []const u8, name: []const u8, target: []const u8, tool_index: ?u32) ?usize {
        const cid = call_id[0..@min(call_id.len, 64)];
        var selected: ?usize = null;
        for (self.active_tools.items, 0..) |entry, i| {
            if (entry.line_idx >= self.lines.items.len) continue;
            const line = &self.lines.items[entry.line_idx];
            if (line.stable_id != entry.stable_id or line.kind != .tool_running or !std.mem.eql(u8, line.text, name)) continue;
            if (cid.len != 0 and !std.mem.eql(u8, cid, line.callIdSlice())) continue;
            if (tool_index != null and entry.tool_index != null) {
                if (tool_index == entry.tool_index) return i;
                continue;
            }
            if (selected == null) selected = i;
            if (target.len > 0 and std.mem.eql(u8, target, line.tool_target)) {
                selected = i;
                break;
            }
        }
        return selected;
    }

    pub fn awaitingToolResult(self: *const MarkdownStreamState, call_id: []const u8, name: []const u8, target: []const u8, tool_index: ?u32) bool {
        const index = self.activeToolIndex(call_id, name, target, tool_index) orelse return false;
        const line = &self.lines.items[self.active_tools.items[index].line_idx];
        return target.len == 0 or line.tool_target.len == 0 or std.mem.eql(u8, target, line.tool_target);
    }

    fn takeActiveTool(self: *MarkdownStreamState, call_id: []const u8, name: []const u8, target: []const u8, tool_index: ?u32) ?usize {
        const index = self.activeToolIndex(call_id, name, target, tool_index) orelse return null;
        return self.active_tools.orderedRemove(index).line_idx;
    }

    pub fn pendingCodeLineNo(self: *const MarkdownStreamState) usize {
        return self.current_code_line_no + 1;
    }

    pub fn ownedBytes(self: *const MarkdownStreamState) usize {
        var total: usize = self.line_buf.capacity +
            self.lines.capacity * @sizeOf(RenderedLine) +
            self.turn_starts.capacity * @sizeOf(usize) +
            self.turn_metrics.capacity * @sizeOf(TurnMetrics) +
            self.turn_ids.capacity * @sizeOf(u64) +
            self.active_tools.capacity * @sizeOf(ActiveToolEntry) +
            self.thinking_segments.capacity * @sizeOf(ThinkingSegment);
        for (self.lines.items) |ln| {
            total += ln.text.len + ln.tool_target.len + ln.display_json.len;
        }
        return total;
    }

    pub fn deinit(self: *MarkdownStreamState, alloc: std.mem.Allocator) void {
        self.line_buf.deinit(alloc);
        for (self.lines.items) |ln| {
            alloc.free(ln.text);
            if (ln.tool_target.len > 0) alloc.free(ln.tool_target);
            if (ln.display_json.len > 0) alloc.free(ln.display_json);
        }
        self.lines.deinit(alloc);
        self.turn_starts.deinit(alloc);
        self.turn_metrics.deinit(alloc);
        self.turn_ids.deinit(alloc);
        self.active_tools.deinit(alloc);
        self.thinking_segments.deinit(alloc);
    }

    pub fn reset(self: *MarkdownStreamState, alloc: std.mem.Allocator) void {
        self.line_buf.clearRetainingCapacity();
        for (self.lines.items) |ln| {
            alloc.free(ln.text);
            if (ln.tool_target.len > 0) alloc.free(ln.tool_target);
            if (ln.display_json.len > 0) alloc.free(ln.display_json);
        }
        self.lines.clearRetainingCapacity();
        self.turn_starts.clearRetainingCapacity();
        self.turn_metrics.clearRetainingCapacity();
        self.leading_summary = null;
        self.turn_ids.clearRetainingCapacity();
        self.next_turn_id_hint = 1;
        self.last_done_turn = 0;
        self.active_tools.clearRetainingCapacity();
        self.thinking_segments.clearRetainingCapacity();
        self.active_thinking_seg = null;
        self.turn_count = 0;
        self.in_code_fence = false;
        self.fence_lang_len = 0;
        self.current_code_line_no = 0;
        self.in_thinking = false;
        self.attempt_line_mark = 0;
        self.attempt_thinking_mark = 0;
        self.last_turn_start_li = 0;
        self.active_tool_count = 0;
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
        self.edit_generation +%= 1;
        self.prefix_generation +%= 1;
    }

    pub fn markAttemptBoundary(self: *MarkdownStreamState) void {
        self.attempt_line_mark = self.lines.items.len;
        self.attempt_thinking_mark = self.thinking_segments.items.len;
        if (self.currentMetrics()) |m| {
            self.attempt_action = m.action;
            self.attempt_tool_count = m.tool_count;
            self.attempt_tool = m.last_tool;
            self.attempt_thought = m.last_thought;
        }
    }

    pub fn discardCurrentAttempt(self: *MarkdownStreamState, alloc: std.mem.Allocator) void {
        const line_mark = @min(self.attempt_line_mark, self.lines.items.len);
        for (self.lines.items[line_mark..]) |ln| {
            alloc.free(ln.text);
            if (ln.tool_target.len > 0) alloc.free(ln.tool_target);
            if (ln.display_json.len > 0) alloc.free(ln.display_json);
        }
        self.lines.shrinkRetainingCapacity(line_mark);
        const think_mark = @min(self.attempt_thinking_mark, self.thinking_segments.items.len);
        self.thinking_segments.shrinkRetainingCapacity(think_mark);
        self.active_thinking_seg = null;
        self.line_buf.clearRetainingCapacity();
        self.in_code_fence = false;
        self.fence_lang_len = 0;
        self.current_code_line_no = 0;
        self.in_thinking = false;
        var ai: usize = self.active_tools.items.len;
        while (ai > 0) {
            ai -= 1;
            const entry = self.active_tools.items[ai];
            if (entry.line_idx >= line_mark) {
                _ = self.active_tools.orderedRemove(ai);
            }
        }
        while (self.turn_starts.items.len > 0 and self.turn_starts.items[self.turn_starts.items.len - 1] >= line_mark) {
            _ = self.turn_starts.pop();
        }
        self.turn_metrics.shrinkRetainingCapacity(self.turn_starts.items.len);
        if (self.currentMetrics()) |m| {
            m.action = self.attempt_action;
            m.tool_count = self.attempt_tool_count;
            m.last_tool = self.attempt_tool;
            m.last_thought = self.attempt_thought;
        }
        if (self.turn_ids.items.len > self.turn_starts.items.len) {
            self.turn_ids.shrinkRetainingCapacity(self.turn_starts.items.len);
        }
        self.active_tool_count = self.active_tools.items.len;
        self.last_turn_start_li = if (self.turn_starts.items.len > 0) self.turn_starts.items[self.turn_starts.items.len - 1] else 0;
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
        self.edit_generation +%= 1;
        self.prefix_generation +%= 1;
    }

    pub fn currentMetrics(self: *MarkdownStreamState) ?*TurnMetrics {
        if (self.turn_metrics.items.len == 0) return null;
        return &self.turn_metrics.items[self.turn_metrics.items.len - 1];
    }

    /// borrowed_in_cb, invalidated by appending or paging turns.
    pub fn metricsFor(self: *const MarkdownStreamState, number: usize) ?*const TurnMetrics {
        if (number == 0 or number > self.turn_metrics.items.len) return null;
        return &self.turn_metrics.items[number - 1];
    }

    pub fn currentMs(self: *const MarkdownStreamState) i64 {
        if (self.clock_override_ms) |cms| return cms;
        if (self.io_opt) |io| return nowTuiMs(io);
        return 0;
    }

    pub fn activeThinkingElapsedMs(self: *const MarkdownStreamState) ?i64 {
        const idx = self.active_thinking_seg orelse return null;
        if (idx >= self.thinking_segments.items.len) return null;
        const seg = self.thinking_segments.items[idx];
        if (seg.end_ms != null) return null;
        return @max(@as(i64, 0), self.currentMs() - seg.start_ms);
    }

    pub fn hasActiveActivity(self: *const MarkdownStreamState) bool {
        return self.activeThinkingElapsedMs() != null or self.active_tool_count > 0;
    }

    pub fn freezeActiveThinking(self: *MarkdownStreamState) void {
        if (self.active_thinking_seg) |idx| {
            var seg_turn = self.turn_count;
            if (idx < self.thinking_segments.items.len) {
                const seg = &self.thinking_segments.items[idx];
                seg_turn = seg.turn_num;
                if (seg.end_ms == null) {
                    seg.end_ms = @max(seg.start_ms, self.currentMs());
                }
            }
            self.active_thinking_seg = null;
            self.content_generation +%= 1;
            self.committed_generation +%= 1;
            self.edit_generation +%= 1;
            if (seg_turn < self.turn_count) self.prefix_generation +%= 1;
        }
    }

    pub fn attachTurnReasoningTokens(self: *MarkdownStreamState, tokens: u64) void {
        var i = self.thinking_segments.items.len;
        while (i > 0) {
            i -= 1;
            const seg = &self.thinking_segments.items[i];
            if (seg.turn_num == self.turn_count and !seg.tokens_attached) {
                seg.exact_tokens = tokens;
                seg.tokens_attached = true;
                self.content_generation +%= 1;
                self.committed_generation +%= 1;
                self.edit_generation +%= 1;
                return;
            }
        }
    }

    pub fn currentFenceLang(self: *const MarkdownStreamState) []const u8 {
        if (!self.in_code_fence) return "";
        return self.fence_lang[0..self.fence_lang_len];
    }

    /// 供 16ms 帧合并实时预览未闭合当前行（避免等待换行或 ``` 闭合才跳闪）。
    pub fn previewCurrentLine(self: *const MarkdownStreamState) LineKind {
        if (self.in_thinking) return .thinking;
        if (self.in_code_fence) return .code_line;
        return classifyMarkdownLine(self.line_buf.items);
    }

    pub fn feedThinking(self: *MarkdownStreamState, alloc: std.mem.Allocator, chunk: []const u8) !void {
        if (!self.in_thinking) {
            if (self.line_buf.items.len > 0) try self.commitLine(alloc);
            try self.thinking_segments.append(alloc, .{
                .turn_num = self.turn_count,
                .start_ms = self.currentMs(),
                .end_ms = null,
                .raw_bytes = chunk.len,
            });
            self.active_thinking_seg = self.thinking_segments.items.len - 1;
            self.committed_generation +%= 1;
        } else if (self.active_thinking_seg) |idx| {
            if (idx < self.thinking_segments.items.len) {
                self.thinking_segments.items[idx].raw_bytes += chunk.len;
            }
        }
        self.in_thinking = true;
        try self.feedRaw(alloc, chunk);
        if (std.mem.trim(u8, chunk, " \t\r\n").len != 0) {
            if (self.currentMetrics()) |m| m.action = .thinking;
        }
        self.content_generation +%= 1;
    }

    pub fn feedText(self: *MarkdownStreamState, alloc: std.mem.Allocator, chunk: []const u8) !void {
        if (self.in_thinking) {
            if (self.line_buf.items.len > 0) try self.commitLine(alloc);
            self.freezeActiveThinking();
            self.in_thinking = false;
        }
        try self.feedRaw(alloc, chunk);
        self.content_generation +%= 1;
    }

    // Local notices also use Markdown. Only assistant output advances the turn.
    pub fn feedReply(self: *MarkdownStreamState, alloc: std.mem.Allocator, chunk: []const u8) !void {
        try self.feedText(alloc, chunk);
        if (std.mem.trim(u8, chunk, " \t\r\n").len != 0) {
            if (self.currentMetrics()) |m| {
                if (m.outcome == null) m.action = .replying;
            }
        }
    }

    pub fn flushPending(self: *MarkdownStreamState, alloc: std.mem.Allocator) !void {
        var changed = false;
        if (self.line_buf.items.len > 0) {
            try self.commitLine(alloc);
            changed = true;
        }
        if (self.in_thinking or self.active_thinking_seg != null) {
            self.freezeActiveThinking();
            self.in_thinking = false;
            changed = true;
        }
        if (changed) self.content_generation +%= 1;
    }

    /// Finalizes a turn at completion, failure, interruption, or EOF:
    /// flushes `line_buf` BEFORE freezing active thinking, transitions any remaining `.tool_running`
    /// lines to `.tool_err` (marked `cancelled` on `.interrupted`), and resets `active_tool_count = 0`.
    pub fn finalizeIncompleteTurn(
        self: *MarkdownStreamState,
        alloc: std.mem.Allocator,
        outcome: TurnOutcome,
    ) !void {
        try self.flushPending(alloc);
        self.in_code_fence = false;
        self.fence_lang_len = 0;
        self.current_code_line_no = 0;

        const now = self.currentMs();
        var changed = false;
        var prefix_changed = false;
        if (self.currentMetrics()) |m| {
            if (m.started_ms != null and m.outcome == null) {
                m.outcome = outcome;
                if (outcome == .completed) m.reply_end = self.lines.items.len -| self.last_turn_start_li;
                if (m.elapsed_ms == null) m.elapsed_ms = @intCast(@max(0, now - m.started_ms.?));
                m.live_rate = 0;
                changed = true;
            }
        }
        for (self.active_tools.items) |entry| {
            if (entry.line_idx >= self.lines.items.len) continue;
            const ln = &self.lines.items[entry.line_idx];
            if (ln.stable_id != entry.stable_id or ln.kind != .tool_running) continue;
            ln.kind = .tool_err;
            ln.cancelled = (outcome == .interrupted);
            if (ln.duration_ms == null and (ln.start_ms != 0 or self.clock_override_ms != null)) {
                ln.duration_ms = @intCast(@max(@as(i64, 0), now - ln.start_ms));
            }
            changed = true;
            if (entry.line_idx < self.last_turn_start_li) prefix_changed = true;
        }
        self.active_tools.clearRetainingCapacity();
        if (self.active_tool_count != 0) {
            self.active_tool_count = 0;
            changed = true;
        }
        if (changed) {
            self.content_generation +%= 1;
            self.committed_generation +%= 1;
            self.edit_generation +%= 1;
            if (prefix_changed) self.prefix_generation +%= 1;
        }
    }

    /// Max output lines stored per tool call; the layout caps what is displayed.
    pub const tool_store_max_lines: usize = 400;

    pub fn copyCallId(dst: *[64]u8, call_id: []const u8) u8 {
        const len: usize = @min(call_id.len, dst.len);
        if (len > 0) @memcpy(dst[0..len], call_id[0..len]);
        return @intCast(len);
    }

    pub fn appendToolStart(self: *MarkdownStreamState, alloc: std.mem.Allocator, name: []const u8) !void {
        return self.appendToolStartWithTarget(alloc, "", name, "");
    }

    pub fn appendToolStartWithId(self: *MarkdownStreamState, alloc: std.mem.Allocator, call_id: []const u8, name: []const u8) !void {
        return self.appendToolStartWithTarget(alloc, call_id, name, "");
    }

    pub fn appendToolStartWithTarget(
        self: *MarkdownStreamState,
        alloc: std.mem.Allocator,
        call_id: []const u8,
        name: []const u8,
        target: []const u8,
    ) !void {
        return self.appendToolStartAt(alloc, call_id, name, target, null);
    }

    pub fn appendToolStartAt(
        self: *MarkdownStreamState,
        alloc: std.mem.Allocator,
        call_id: []const u8,
        name: []const u8,
        target: []const u8,
        tool_index: ?u32,
    ) !void {
        try self.flushPending(alloc);
        self.freezeActiveThinking();
        self.in_thinking = false;
        self.in_code_fence = false;
        self.current_code_line_no = 0;

        const name_owned = try alloc.dupe(u8, name);
        var name_transferred = false;
        errdefer if (!name_transferred) alloc.free(name_owned);

        const t_owned = if (target.len > 0) try alloc.dupe(u8, target) else @as([]u8, &.{});
        var target_transferred = false;
        errdefer if (!target_transferred and t_owned.len > 0) alloc.free(t_owned);

        var item: RenderedLine = .{
            .kind = .tool_running,
            .text = name_owned,
            .tool_target = t_owned,
            .start_ms = self.currentMs(),
        };
        item.call_id_len = copyCallId(&item.call_id, call_id);
        const line_idx = try self.appendLineWithId(alloc, item);
        name_transferred = true;
        target_transferred = true;
        errdefer {
            const popped = self.lines.pop().?;
            alloc.free(popped.text);
            if (popped.tool_target.len > 0) alloc.free(popped.tool_target);
        }
        try self.active_tools.append(alloc, .{ .line_idx = line_idx, .stable_id = self.lines.items[line_idx].stable_id, .tool_index = tool_index });
        if (self.currentMetrics()) |m| {
            m.action = .tool;
            m.last_tool = @intCast(line_idx - self.last_turn_start_li);
            m.tool_count +|= 1;
        }
        self.active_tool_count += 1;
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
    }

    pub fn appendToolEnd(
        self: *MarkdownStreamState,
        alloc: std.mem.Allocator,
        name: []const u8,
        is_err: bool,
        content: []const u8,
    ) !void {
        return self.appendToolEndWithTarget(alloc, "", name, "", is_err, content);
    }

    pub fn appendToolEndWithId(
        self: *MarkdownStreamState,
        alloc: std.mem.Allocator,
        call_id: []const u8,
        name: []const u8,
        is_err: bool,
        content: []const u8,
    ) !void {
        return self.appendToolEndWithTarget(alloc, call_id, name, "", is_err, content);
    }

    pub fn appendToolEndWithTarget(
        self: *MarkdownStreamState,
        alloc: std.mem.Allocator,
        call_id: []const u8,
        name: []const u8,
        target: []const u8,
        is_err: bool,
        content: []const u8,
    ) !void {
        return self.appendToolEndInfo(alloc, call_id, name, target, is_err, content, .{});
    }

    pub fn appendToolEndInfo(
        self: *MarkdownStreamState,
        alloc: std.mem.Allocator,
        call_id: []const u8,
        name: []const u8,
        target: []const u8,
        is_err: bool,
        content: []const u8,
        info: ToolEndInfo,
    ) !void {
        try self.flushPending(alloc);
        self.freezeActiveThinking();
        self.in_thinking = false;
        self.in_code_fence = false;
        self.current_code_line_no = 0;
        const end_kind: LineKind = if (is_err) .tool_err else .tool_ok;

        const matched_idx = self.takeActiveTool(call_id, name, target, info.tool_index);
        var insert_idx: usize = self.lines.items.len;
        var hdr_idx: usize = 0;
        if (matched_idx) |mi| {
            hdr_idx = mi;
            self.lines.items[mi].kind = end_kind;
            self.active_tool_count -|= 1;
            // A pre-tool hook can change the target after the start event.
            const previous = self.lines.items[mi].tool_target;
            if (target.len > 0 and !std.mem.eql(u8, target, previous)) {
                self.lines.items[mi].tool_target = try alloc.dupe(u8, target);
                if (previous.len > 0) alloc.free(previous);
            }
            insert_idx = mi + 1;
            while (insert_idx < self.lines.items.len and self.lines.items[insert_idx].kind == .tool_output) : (insert_idx += 1) {}
        } else {
            const name_owned = try alloc.dupe(u8, name);
            errdefer alloc.free(name_owned);
            const t_owned = if (target.len > 0) try alloc.dupe(u8, target) else @as([]u8, &.{});
            errdefer if (t_owned.len > 0) alloc.free(t_owned);
            var item: RenderedLine = .{
                .kind = end_kind,
                .text = name_owned,
                .tool_target = t_owned,
            };
            item.call_id_len = copyCallId(&item.call_id, call_id);
            hdr_idx = try self.appendLineWithId(alloc, item);
            if (self.currentMetrics()) |m| m.tool_count +|= 1;
            insert_idx = self.lines.items.len;
        }
        {
            const h = &self.lines.items[hdr_idx];
            h.duration_ms = info.duration_ms orelse if (h.start_ms != 0 or self.clock_override_ms != null)
                @as(?u64, @intCast(@max(@as(i64, 0), self.currentMs() - h.start_ms)))
            else
                null;
            h.exit_code = info.exit_code;
            h.diff_added = info.diff_added;
            h.diff_removed = info.diff_removed;
            h.cancelled = is_err and isCancelledContent(content);
            if (info.display_json.len > 0) {
                const dj = try alloc.dupe(u8, info.display_json);
                if (h.display_json.len > 0) alloc.free(h.display_json);
                h.display_json = dj;
            }
        }

        if (content.len > 0) {
            const clean = try sanitizeTerminalText(alloc, content);
            defer alloc.free(clean);

            // Keep the first N lines, except shell-like tools where the tail is what matters.
            const keep_tail = isShellToolName(name);
            var total: usize = 0;
            {
                var cnt = std.mem.splitScalar(u8, clean, '\n');
                while (cnt.next()) |raw_ln| {
                    if (std.mem.trim(u8, raw_ln, " \t\r").len > 0) total += 1;
                }
            }
            const skip: usize = if (keep_tail and total > tool_store_max_lines) total - tool_store_max_lines else 0;
            var seen: usize = 0;
            var shown: usize = 0;
            var out_lines: std.ArrayList(RenderedLine) = .empty;
            defer {
                for (out_lines.items) |ol| alloc.free(ol.text);
                out_lines.deinit(alloc);
            }
            var it = std.mem.splitScalar(u8, clean, '\n');
            while (it.next()) |raw_ln| {
                const tr = std.mem.trim(u8, raw_ln, " \t\r");
                if (tr.len == 0) continue;
                defer seen += 1;
                if (seen < skip) continue;
                if (shown >= tool_store_max_lines) break;
                const out_txt = try alloc.dupe(u8, tr);
                errdefer alloc.free(out_txt);
                try out_lines.append(alloc, .{
                    .kind = .tool_output,
                    .text = out_txt,
                    .stable_id = self.allocLineId(),
                });
                shown += 1;
            }
            if (out_lines.items.len > 0) {
                try self.lines.insertSlice(alloc, insert_idx, out_lines.items);
                const inserted = out_lines.items.len;
                out_lines.clearRetainingCapacity();
                if (insert_idx < self.lines.items.len - inserted) {
                    if (insert_idx <= self.last_turn_start_li) {
                        for (self.turn_starts.items) |*start| {
                            if (start.* >= insert_idx) start.* += inserted;
                        }
                        self.last_turn_start_li += inserted;
                    }
                    for (self.active_tools.items) |*e| {
                        if (e.line_idx >= insert_idx) e.line_idx += inserted;
                    }
                }
            }
            const tot32: u32 = @intCast(@min(total, std.math.maxInt(u32)));
            self.lines.items[hdr_idx].output_total = @max(tot32, info.output_total_lines orelse 0);
        }
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
        self.edit_generation +%= 1;
        if (hdr_idx < self.last_turn_start_li) self.prefix_generation +%= 1;
        if (self.currentMetrics()) |m| {
            m.last_tool = @as(isize, @intCast(hdr_idx)) - @as(isize, @intCast(self.last_turn_start_li));
            m.action = .tool;
        }
        self.markAttemptBoundary();
    }

    pub fn noteSeenTurnId(self: *MarkdownStreamState, turn_id: u64) void {
        if (turn_id > 0 and turn_id + 1 > self.next_turn_id_hint) {
            self.next_turn_id_hint = turn_id + 1;
        }
    }

    pub fn setLastTurnId(self: *MarkdownStreamState, turn_id: u64) void {
        if (turn_id == 0) return;
        self.noteSeenTurnId(turn_id);
        if (self.turn_ids.items.len > 0 and self.turn_ids.items[self.turn_ids.items.len - 1] != turn_id) {
            self.turn_ids.items[self.turn_ids.items.len - 1] = turn_id;
            self.content_generation +%= 1;
            self.committed_generation +%= 1;
            self.edit_generation +%= 1;
        }
    }

    pub fn turnIdAt(self: *const MarkdownStreamState, turn_idx_zero_based: usize) u64 {
        if (turn_idx_zero_based < self.turn_ids.items.len and self.turn_ids.items[turn_idx_zero_based] > 0) {
            return self.turn_ids.items[turn_idx_zero_based];
        }
        return turn_idx_zero_based + 1;
    }

    /// Prepends all committed lines, turns, and thinking segments from `older` in front of `self`,
    /// preserving every existing `stable_id` and authoritative `turn_id` in `self`.
    /// Transfers line ownership out of `older` atomically after pre-allocating capacity.
    pub fn prependFrom(self: *MarkdownStreamState, alloc: std.mem.Allocator, older: *MarkdownStreamState) !void {
        try older.flushPending(alloc);
        self.last_done_turn = @max(self.last_done_turn, older.last_done_turn);
        if (older.lines.items.len == 0) {
            if (self.leading_summary == null) self.leading_summary = older.leading_summary;
            return;
        }

        if (self.lines.items.len > 0) {
            _ = try older.appendLineWithId(alloc, .{ .kind = .paragraph, .text = try alloc.dupe(u8, "") });
        }

        const old_line_count = older.lines.items.len;
        const old_turn_count = older.turn_starts.items.len;
        const old_tid_count = older.turn_ids.items.len;
        const old_seg_count = older.thinking_segments.items.len;

        try self.lines.ensureUnusedCapacity(alloc, old_line_count);
        try self.turn_starts.ensureUnusedCapacity(alloc, old_turn_count);
        try self.turn_metrics.ensureUnusedCapacity(alloc, old_turn_count);
        try self.turn_ids.ensureUnusedCapacity(alloc, old_tid_count);
        try self.thinking_segments.ensureUnusedCapacity(alloc, old_seg_count);

        // Shift indices in existing `self` entries
        if (old_seg_count > 0) {
            const seg_shift: u32 = @intCast(old_seg_count);
            for (self.lines.items) |*ln| {
                if (ln.thinking_seg_idx) |si| ln.thinking_seg_idx = si + seg_shift;
            }
            if (self.active_thinking_seg) |si| self.active_thinking_seg = si + old_seg_count;
        }
        if (old_turn_count > 0) {
            for (self.thinking_segments.items) |*seg| {
                if (seg.turn_num > 0) seg.turn_num += old_turn_count;
            }
        }
        for (self.turn_starts.items) |*ts| ts.* += old_line_count;
        for (self.active_tools.items) |*at| at.line_idx += old_line_count;
        if (self.lines.items.len > 0) {
            self.last_turn_start_li += old_line_count;
            self.attempt_line_mark += old_line_count;
        } else if (old_turn_count > 0) {
            self.last_turn_start_li = older.turn_starts.items[old_turn_count - 1];
            self.attempt_line_mark = old_line_count;
        }
        self.attempt_thinking_mark += old_seg_count;

        // Prepend lines (ownership transferred)
        const prev_lines_len = self.lines.items.len;
        self.lines.items.len = prev_lines_len + old_line_count;
        if (prev_lines_len > 0) {
            std.mem.copyBackwards(RenderedLine, self.lines.items[old_line_count..], self.lines.items[0..prev_lines_len]);
        }
        @memcpy(self.lines.items[0..old_line_count], older.lines.items);
        older.lines.clearRetainingCapacity();

        // Prepend turn_starts
        if (old_turn_count > 0) {
            const prev_ts_len = self.turn_starts.items.len;
            self.turn_metrics.items.len += old_turn_count;
            std.mem.copyBackwards(TurnMetrics, self.turn_metrics.items[old_turn_count..], self.turn_metrics.items[0..prev_ts_len]);
            @memcpy(self.turn_metrics.items[0..old_turn_count], older.turn_metrics.items);
            self.turn_starts.items.len = prev_ts_len + old_turn_count;
            if (prev_ts_len > 0) {
                std.mem.copyBackwards(usize, self.turn_starts.items[old_turn_count..], self.turn_starts.items[0..prev_ts_len]);
            }
            @memcpy(self.turn_starts.items[0..old_turn_count], older.turn_starts.items);
        }

        // Prepend turn_ids
        if (old_tid_count > 0) {
            const prev_tid_len = self.turn_ids.items.len;
            self.turn_ids.items.len = prev_tid_len + old_tid_count;
            if (prev_tid_len > 0) {
                std.mem.copyBackwards(u64, self.turn_ids.items[old_tid_count..], self.turn_ids.items[0..prev_tid_len]);
            }
            @memcpy(self.turn_ids.items[0..old_tid_count], older.turn_ids.items);
        }

        // A page containing only tool messages can separate the answer from
        // its prompt. Keep one unmatched summary until we cross that boundary.
        if (self.leading_summary) |*summary| {
            if (summary.reply_end) |*end| end.* += old_line_count;
        }
        if (old_tid_count > 0) {
            const idx = old_tid_count - 1;
            const m = &self.turn_metrics.items[idx];
            // Only this boundary can join a split turn. Recount its actual
            // headers, including tools on intermediate prompt-less pages.
            const end = if (old_tid_count < self.turn_starts.items.len) self.turn_starts.items[old_tid_count] else self.lines.items.len;
            const start = self.turn_starts.items[idx];
            m.tool_count = 0;
            for (self.lines.items[start..end], 0..) |line, offset| {
                if (line.kind == .tool_ok or line.kind == .tool_err or line.kind == .tool_running) {
                    m.tool_count +|= 1;
                    m.last_tool = @intCast(offset);
                }
            }
            self.last_turn_start_li = self.turn_starts.items[self.turn_starts.items.len - 1];
            if (self.leading_summary) |summary| {
                if (summary.server_turn == self.turn_ids.items[idx]) {
                    m.model = summary.model;
                    m.model_len = summary.model_len;
                    m.elapsed_ms = summary.elapsed_ms;
                    m.receipt_rate = summary.receipt_rate;
                    m.outcome = summary.outcome;
                    m.reply_end = if (summary.reply_end) |n| n -| start else null;
                    m.action = .replying;
                }
            }
            self.leading_summary = older.leading_summary;
        } else if (self.leading_summary == null) self.leading_summary = older.leading_summary;

        // Prepend thinking_segments
        if (old_seg_count > 0) {
            const prev_seg_len = self.thinking_segments.items.len;
            self.thinking_segments.items.len = prev_seg_len + old_seg_count;
            if (prev_seg_len > 0) {
                std.mem.copyBackwards(ThinkingSegment, self.thinking_segments.items[old_seg_count..], self.thinking_segments.items[0..prev_seg_len]);
            }
            @memcpy(self.thinking_segments.items[0..old_seg_count], older.thinking_segments.items);
        }

        self.turn_count = self.turn_starts.items.len;
        if (older.next_line_id > self.next_line_id) self.next_line_id = older.next_line_id;
        for (older.turn_ids.items) |tid| self.noteSeenTurnId(tid);
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
        self.edit_generation +%= 1;
        self.prefix_generation +%= 1;
    }

    pub fn appendUserMessage(self: *MarkdownStreamState, alloc: std.mem.Allocator, text: []const u8) !void {
        return self.appendUserMessageWithTurnId(alloc, text, null);
    }

    pub fn replaceLastUserMessage(self: *MarkdownStreamState, alloc: std.mem.Allocator, text: []const u8) !bool {
        if (self.turn_starts.items.len == 0) return false;
        const start = self.turn_starts.items[self.turn_starts.items.len - 1];
        if (start >= self.lines.items.len) return false;
        var end = start;
        while (end < self.lines.items.len and self.lines.items[end].kind == .user_message) : (end += 1) {}
        if (end == start) return false;

        const clean = try sanitizeTerminalText(alloc, text);
        defer alloc.free(clean);

        var replacement: std.ArrayList(RenderedLine) = .empty;
        errdefer {
            for (replacement.items) |ln| alloc.free(ln.text);
            replacement.deinit(alloc);
        }
        var line_idx: usize = 0;
        var it = std.mem.splitScalar(u8, clean, '\n');
        while (it.next()) |seg| : (line_idx += 1) {
            const prefix = if (line_idx == 0) "> " else "  ";
            const owned = try alloc.print("{s}{s}", .{ prefix, seg });
            errdefer alloc.free(owned);
            try replacement.append(alloc, .{ .kind = .user_message, .text = owned });
        }

        const old_count = end - start;
        const new_count = replacement.items.len;
        if (new_count == old_count) {
            var unchanged = true;
            for (replacement.items, 0..) |ln, i| {
                if (!std.mem.eql(u8, ln.text, self.lines.items[start + i].text)) {
                    unchanged = false;
                    break;
                }
            }
            if (unchanged) {
                for (replacement.items) |ln| alloc.free(ln.text);
                replacement.deinit(alloc);
                return false;
            }
        }

        if (new_count > old_count) {
            try self.lines.ensureUnusedCapacity(alloc, new_count - old_count);
        }
        for (replacement.items) |*ln| ln.stable_id = self.allocLineId();
        for (self.lines.items[start..end]) |ln| {
            alloc.free(ln.text);
            if (ln.tool_target.len > 0) alloc.free(ln.tool_target);
            if (ln.display_json.len > 0) alloc.free(ln.display_json);
        }
        self.lines.replaceRangeAssumeCapacity(start, old_count, replacement.items);
        replacement.deinit(alloc);

        if (new_count != old_count) {
            for (self.active_tools.items) |*entry| {
                if (entry.line_idx >= end) {
                    if (new_count >= old_count) {
                        entry.line_idx += new_count - old_count;
                    } else {
                        entry.line_idx -|= old_count - new_count;
                    }
                }
            }
            if (self.currentMetrics()) |m| {
                if (m.reply_end) |re| {
                    if (new_count >= old_count) {
                        m.reply_end = re + (new_count - old_count);
                    } else {
                        m.reply_end = re -| (old_count - new_count);
                    }
                }
            }
        }

        self.content_generation +%= 1;
        self.committed_generation +%= 1;
        self.edit_generation +%= 1;
        self.prefix_generation +%= 1;
        return true;
    }

    pub fn appendUserMessageWithTurnId(
        self: *MarkdownStreamState,
        alloc: std.mem.Allocator,
        text: []const u8,
        explicit_turn_id: ?u64,
    ) !void {
        try self.flushPending(alloc);
        self.freezeActiveThinking();
        self.in_thinking = false;
        self.in_code_fence = false;
        self.current_code_line_no = 0;
        const resolved_tid: u64 = if (explicit_turn_id) |tid|
            (if (tid > 0) tid else @max(@as(u64, @intCast(self.turn_count + 1)), self.next_turn_id_hint))
        else
            @max(@as(u64, @intCast(self.turn_count + 1)), self.next_turn_id_hint);
        try self.turn_starts.ensureUnusedCapacity(alloc, 1);
        try self.turn_ids.ensureUnusedCapacity(alloc, 1);
        try self.turn_metrics.ensureUnusedCapacity(alloc, 1);
        self.turn_count += 1;
        if (self.lines.items.len > 0) {
            _ = try self.appendLineWithId(alloc, .{ .kind = .paragraph, .text = try alloc.dupe(u8, "") });
            self.prefix_generation +%= 1;
        }
        self.last_turn_start_li = self.lines.items.len;
        const prev_turns_len = self.turn_starts.items.len;
        self.turn_starts.appendAssumeCapacity(self.last_turn_start_li);
        self.turn_ids.appendAssumeCapacity(resolved_tid);
        self.turn_metrics.appendAssumeCapacity(.{});
        errdefer {
            if (self.turn_starts.items.len > prev_turns_len) _ = self.turn_starts.pop();
            if (self.turn_ids.items.len > prev_turns_len) _ = self.turn_ids.pop();
            if (self.turn_metrics.items.len > prev_turns_len) _ = self.turn_metrics.pop();
        }
        self.noteSeenTurnId(resolved_tid);
        const clean = try sanitizeTerminalText(alloc, text);
        defer alloc.free(clean);

        var line_idx: usize = 0;
        var it = std.mem.splitScalar(u8, clean, '\n');
        while (it.next()) |seg| : (line_idx += 1) {
            const prefix = if (line_idx == 0) "> " else "  ";
            const owned = try alloc.print("{s}{s}", .{ prefix, seg });
            _ = try self.appendLineWithId(alloc, .{ .kind = .user_message, .text = owned });
        }
        _ = try self.appendLineWithId(alloc, .{ .kind = .paragraph, .text = try alloc.dupe(u8, "") });
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
        self.edit_generation +%= 1;
        self.markAttemptBoundary();
    }

    fn isCleanTerminalChunk(s: []const u8) bool {
        for (s) |b| {
            if ((b < 0x20 and b != '\n' and b != '\t') or b == 0x7f) return false;
        }
        return true;
    }

    pub fn feedRaw(self: *MarkdownStreamState, alloc: std.mem.Allocator, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        const san_owned: ?[]u8 = if (isCleanTerminalChunk(chunk)) null else try sanitizeTerminalText(alloc, chunk);
        defer if (san_owned) |buf| alloc.free(buf);
        const clean: []const u8 = san_owned orelse chunk;

        var pos: usize = 0;
        if (self.line_buf.items.len > 0) {
            if (std.mem.indexOfScalar(u8, clean, '\n')) |nl| {
                try self.line_buf.appendSlice(alloc, clean[0..nl]);
                try self.commitLine(alloc);
                pos = nl + 1;
            } else {
                try self.line_buf.appendSlice(alloc, clean);
                return;
            }
        }
        while (std.mem.indexOfScalarPos(u8, clean, pos, '\n')) |nl| {
            try self.commitLineSlice(alloc, clean[pos..nl]);
            pos = nl + 1;
        }
        if (pos < clean.len) {
            try self.line_buf.appendSlice(alloc, clean[pos..]);
        }
    }

    pub fn commitLine(self: *MarkdownStreamState, alloc: std.mem.Allocator) !void {
        try self.commitLineSlice(alloc, self.line_buf.items);
        self.line_buf.clearRetainingCapacity();
    }

    fn commitLineSlice(self: *MarkdownStreamState, alloc: std.mem.Allocator, raw: []const u8) !void {
        const trimmed = std.mem.trimStart(u8, raw, " \t");
        const indent: u8 = @intCast(@min(@as(usize, 255), raw.len - trimmed.len));

        if (self.in_thinking) {
            const copy = try alloc.dupe(u8, raw);
            errdefer alloc.free(copy);
            const seg_idx: ?u32 = if (self.active_thinking_seg) |si| @intCast(si) else null;
            const li = try self.appendLineWithId(alloc, .{ .kind = .thinking, .text = copy, .indent = indent, .thinking_seg_idx = seg_idx });
            if (trimmed.len > 0) {
                if (self.currentMetrics()) |m| m.last_thought = li -| self.last_turn_start_li;
            }
            self.content_generation +%= 1;
            self.committed_generation +%= 1;
            return;
        }

        if (std.mem.startsWith(u8, trimmed, "```")) {
            if (!self.in_code_fence) {
                self.in_code_fence = true;
                self.current_code_line_no = 0;
                const lang_raw = std.mem.trim(u8, trimmed[3..], " \t\r");
                const lang_len = @min(lang_raw.len, self.fence_lang.len);
                @memcpy(self.fence_lang[0..lang_len], lang_raw[0..lang_len]);
                self.fence_lang_len = lang_len;

                const txt_copy = try alloc.dupe(u8, lang_raw[0..lang_len]);
                errdefer alloc.free(txt_copy);
                var item: RenderedLine = .{
                    .kind = .code_fence_open,
                    .text = txt_copy,
                    .fence_lang_len = lang_len,
                    .indent = indent,
                };
                @memcpy(item.fence_lang[0..lang_len], lang_raw[0..lang_len]);
                _ = try self.appendLineWithId(alloc, item);
            } else {
                const txt_copy = try alloc.dupe(u8, "");
                errdefer alloc.free(txt_copy);
                var item: RenderedLine = .{
                    .kind = .code_fence_close,
                    .text = txt_copy,
                    .fence_lang_len = self.fence_lang_len,
                    .indent = indent,
                };
                @memcpy(item.fence_lang[0..self.fence_lang_len], self.fence_lang[0..self.fence_lang_len]);
                _ = try self.appendLineWithId(alloc, item);
                self.in_code_fence = false;
                self.fence_lang_len = 0;
                self.current_code_line_no = 0;
            }
            self.content_generation +%= 1;
            self.committed_generation +%= 1;
            return;
        }

        if (self.in_code_fence) {
            self.current_code_line_no += 1;
            const txt_copy = try alloc.dupe(u8, raw);
            errdefer alloc.free(txt_copy);
            var item: RenderedLine = .{
                .kind = .code_line,
                .text = txt_copy,
                .fence_lang_len = self.fence_lang_len,
                .indent = indent,
                .code_line_no = self.current_code_line_no,
            };
            @memcpy(item.fence_lang[0..self.fence_lang_len], self.fence_lang[0..self.fence_lang_len]);
            _ = try self.appendLineWithId(alloc, item);
            self.content_generation +%= 1;
            self.committed_generation +%= 1;
            return;
        }

        const kind = classifyMarkdownLine(raw);
        const text_slice: []const u8 = switch (kind) {
            .heading1 => std.mem.trimStart(u8, trimmed[1..], " "),
            .heading2 => std.mem.trimStart(u8, trimmed[2..], " "),
            .heading3 => std.mem.trimStart(u8, trimmed[3..], " "),
            .heading4 => std.mem.trimStart(u8, trimmed[4..], " "),
            .blockquote => if (trimmed.len > 1) std.mem.trimStart(u8, trimmed[1..], " ") else "",
            else => raw,
        };
        const txt_copy = try alloc.dupe(u8, text_slice);
        errdefer alloc.free(txt_copy);
        _ = try self.appendLineWithId(alloc, .{
            .kind = kind,
            .text = txt_copy,
            .indent = indent,
        });
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
    }
};

pub fn tokenizeCodeLine(line: []const u8, out: []CodeToken) usize {
    if (out.len == 0 or line.len == 0) return 0;
    var count: usize = 0;
    var i: usize = 0;
    while (i < line.len and count < out.len) {
        // Line comment // or #
        if ((line[i] == '/' and i + 1 < line.len and line[i + 1] == '/') or line[i] == '#') {
            out[count] = .{ .kind = .comment, .text = line[i..] };
            count += 1;
            i = line.len;
            break;
        }
        // String literal "..." or '...'
        if (line[i] == '"' or line[i] == '\'') {
            const quote = line[i];
            var j = i + 1;
            while (j < line.len) : (j += 1) {
                if (line[j] == '\\' and j + 1 < line.len) {
                    j += 1;
                    continue;
                }
                if (line[j] == quote) {
                    j += 1;
                    break;
                }
            }
            out[count] = .{ .kind = .string, .text = line[i..j] };
            count += 1;
            i = j;
            continue;
        }
        // Number
        if (std.ascii.isDigit(line[i])) {
            var j = i + 1;
            while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_' or line[j] == '.')) : (j += 1) {}
            out[count] = .{ .kind = .number, .text = line[i..j] };
            count += 1;
            i = j;
            continue;
        }
        // Identifier / keyword
        if (std.ascii.isAlphabetic(line[i]) or line[i] == '_') {
            var j = i + 1;
            while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_')) : (j += 1) {}
            const word = line[i..j];
            out[count] = .{
                .kind = if (isCodeKeyword(word)) .keyword else .plain,
                .text = word,
            };
            count += 1;
            i = j;
            continue;
        }
        // Plain punctuation/spaces run
        var j = i + 1;
        while (j < line.len and
            !std.ascii.isAlphanumeric(line[j]) and
            line[j] != '_' and line[j] != '"' and line[j] != '\'' and line[j] != '#' and
            !(line[j] == '/' and j + 1 < line.len and line[j + 1] == '/')) : (j += 1)
        {}
        out[count] = .{ .kind = .plain, .text = line[i..j] };
        count += 1;
        i = j;
    }
    // Never silently drop tail text when hitting the token array capacity: fold remaining bytes into the final slot as .plain.
    if (i < line.len and count > 0) {
        const last = &out[count - 1];
        const tail_start = i - last.text.len;
        last.* = .{ .kind = .plain, .text = line[tail_start..] };
    }
    return count;
}

pub fn isCodeKeyword(word: []const u8) bool {
    return switch (word.len) {
        2 => std.mem.eql(u8, word, "fn") or std.mem.eql(u8, word, "if"),
        3 => std.mem.eql(u8, word, "var") or std.mem.eql(u8, word, "pub") or
            std.mem.eql(u8, word, "for") or std.mem.eql(u8, word, "try") or
            std.mem.eql(u8, word, "def") or std.mem.eql(u8, word, "let"),
        4 => std.mem.eql(u8, word, "else") or std.mem.eql(u8, word, "enum") or
            std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "null"),
        5 => std.mem.eql(u8, word, "const") or std.mem.eql(u8, word, "while") or
            std.mem.eql(u8, word, "defer") or std.mem.eql(u8, word, "break") or
            std.mem.eql(u8, word, "union") or std.mem.eql(u8, word, "false") or
            std.mem.eql(u8, word, "class"),
        6 => std.mem.eql(u8, word, "return") or std.mem.eql(u8, word, "switch") or
            std.mem.eql(u8, word, "struct") or std.mem.eql(u8, word, "import"),
        8 => std.mem.eql(u8, word, "errdefer"),
        else => false,
    };
}

pub fn classifyMarkdownLine(raw: []const u8) LineKind {
    const trimmed = std.mem.trimStart(u8, raw, " \t");
    if (trimmed.len == 0) return .paragraph;
    if (std.mem.startsWith(u8, trimmed, "#### ")) return .heading4;
    if (std.mem.startsWith(u8, trimmed, "### ")) return .heading3;
    if (std.mem.startsWith(u8, trimmed, "## ")) return .heading2;
    if (std.mem.startsWith(u8, trimmed, "# ")) return .heading1;
    if (std.mem.eql(u8, trimmed, ">") or std.mem.startsWith(u8, trimmed, "> ")) return .blockquote;
    if (std.mem.eql(u8, trimmed, "---") or std.mem.eql(u8, trimmed, "***") or std.mem.eql(u8, trimmed, "___")) return .hr;
    if (trimmed.len >= 3 and trimmed[0] == '|' and std.mem.indexOfScalarPos(u8, trimmed, 1, '|') != null) return .table_row;
    if (std.mem.startsWith(u8, trimmed, "* ")) {
        const right_trim = std.mem.trimEnd(u8, trimmed, " \t\r");
        if (right_trim.len >= 4 and right_trim[right_trim.len - 1] == '*' and
            right_trim[right_trim.len - 2] != ' ' and right_trim[right_trim.len - 2] != '*' and
            !hasStarOutsideCode(right_trim[2 .. right_trim.len - 1]))
        {
            return .paragraph;
        }
        return .bullet_list;
    }
    if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "+ ")) return .bullet_list;
    // Ordered list: digits followed by ". "
    var d: usize = 0;
    while (d < trimmed.len and std.ascii.isDigit(trimmed[d])) : (d += 1) {}
    if (d > 0 and d + 1 < trimmed.len and trimmed[d] == '.' and trimmed[d + 1] == ' ') {
        return .ordered_list;
    }
    return .paragraph;
}

pub fn hasStarOutsideCode(slice: []const u8) bool {
    var k: usize = 0;
    while (k < slice.len) {
        if (slice[k] == '\\' and k + 1 < slice.len) {
            k += 2;
            continue;
        }
        if (slice[k] == '`') {
            if (std.mem.indexOfScalarPos(u8, slice, k + 1, '`')) |c_end| {
                k = c_end + 1;
                continue;
            }
        }
        if (slice[k] == '*') return true;
        k += 1;
    }
    return false;
}

pub fn splitListMarker(raw: []const u8, is_bullet: bool) struct { marker: []const u8, body: []const u8 } {
    const trimmed = std.mem.trimStart(u8, raw, " \t");
    if (is_bullet and trimmed.len >= 2) {
        return .{ .marker = "• ", .body = std.mem.trimStart(u8, trimmed[2..], " ") };
    }
    var d: usize = 0;
    while (d < trimmed.len and std.ascii.isDigit(trimmed[d])) : (d += 1) {}
    if (d > 0 and d + 2 <= trimmed.len and trimmed[d] == '.' and trimmed[d + 1] == ' ') {
        return .{ .marker = trimmed[0 .. d + 2], .body = std.mem.trimStart(u8, trimmed[d + 2 ..], " ") };
    }
    return .{ .marker = "", .body = trimmed };
}

pub fn wrapCodeTokensToWidth(fa: std.mem.Allocator, toks: []const CodeToken, max_cols: usize) ![]const []const CodeToken {
    var rows: std.ArrayList([]const CodeToken) = .empty;
    var cur: std.ArrayList(CodeToken) = .empty;
    if (toks.len == 0 or max_cols == 0) {
        try rows.append(fa, try fa.dupe(CodeToken, toks));
        return try rows.toOwnedSlice(fa);
    }
    var cur_cols: usize = 0;
    for (toks) |tok| {
        if (tok.text.len == 0) continue;
        var seg_start: usize = 0;
        var pos: usize = 0;
        while (pos < tok.text.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(tok.text[pos]) catch 1;
            const next_pos = @min(tok.text.len, pos + seq_len);
            const cp: u21 = if (next_pos - pos == seq_len)
                (std.unicode.utf8Decode(tok.text[pos..next_pos]) catch tok.text[pos])
            else
                tok.text[pos];
            const w = codepointDisplayWidth(cp);
            if (cur_cols + w > max_cols and (cur_cols > 0 or pos > seg_start)) {
                if (pos > seg_start) {
                    try cur.append(fa, .{ .kind = tok.kind, .text = tok.text[seg_start..pos] });
                }
                try rows.append(fa, try cur.toOwnedSlice(fa));
                seg_start = pos;
                cur_cols = 0;
                continue;
            }
            cur_cols += w;
            pos = next_pos;
        }
        if (seg_start < tok.text.len) {
            try cur.append(fa, .{ .kind = tok.kind, .text = tok.text[seg_start..] });
        }
    }
    if (cur.items.len > 0 or rows.items.len == 0) {
        try rows.append(fa, try cur.toOwnedSlice(fa));
    }
    return try rows.toOwnedSlice(fa);
}

pub fn isShellToolName(name: []const u8) bool {
    return std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "job");
}

pub fn isCancelledContent(content: []const u8) bool {
    const head = content[0..@min(content.len, 64)];
    return std.ascii.findIgnoreCase(head, "cancel") != null or std.ascii.findIgnoreCase(head, "interrupted") != null;
}

pub fn isActivityLineKind(kind: LineKind) bool {
    return kind == .thinking or kind == .tool_running or kind == .tool_ok or kind == .tool_err or kind == .tool_output;
}

pub const ActivityRunStats = struct {
    has_thinking: bool = false,
    any_think_active: bool = false,
    think_dur_ms: u64 = 0,
    think_exact_tok: u64 = 0,
    think_est_tok: u64 = 0,
    all_think_exact: bool = true,
    think_line_count: usize = 0,
    cmds: usize = 0,
    reads: usize = 0,
    edits: usize = 0,
    searches: usize = 0,
    others: usize = 0,
    failed: usize = 0,
    running: usize = 0,
    total_tools: usize = 0,
};

pub fn accumulateThinkingSeg(stats: *ActivityRunStats, seg: ThinkingSegment, now_ms: i64) void {
    stats.has_thinking = true;
    if (seg.end_ms == null) stats.any_think_active = true;
    const end_t = seg.end_ms orelse @max(seg.start_ms, now_ms);
    stats.think_dur_ms += @intCast(@max(@as(i64, 0), end_t - seg.start_ms));
    if (seg.exact_tokens) |et| {
        stats.think_exact_tok += et;
    } else {
        stats.all_think_exact = false;
        if (seg.raw_bytes > 0) {
            stats.think_est_tok += @max(@as(u64, 1), (seg.raw_bytes + Telemetry.bytes_per_token - 1) / Telemetry.bytes_per_token);
        }
    }
}

pub fn writeActivityTokCount(w: *std.Io.Writer, stats: ActivityRunStats) void {
    if (stats.all_think_exact) {
        w.print("{d} tok", .{stats.think_exact_tok}) catch {};
    } else {
        w.print("~{d} tok", .{stats.think_exact_tok + stats.think_est_tok}) catch {};
    }
}

pub fn classifyToolCategory(stats: *ActivityRunStats, name: []const u8, kind: LineKind) void {
    stats.total_tools += 1;
    if (kind == .tool_running) stats.running += 1;
    if (kind == .tool_err) stats.failed += 1;
    if (std.mem.eql(u8, name, "read")) {
        stats.reads += 1;
    } else if (std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "write")) {
        stats.edits += 1;
    } else if (std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "find")) {
        stats.searches += 1;
    } else if (std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "job")) {
        stats.cmds += 1;
    } else {
        stats.others += 1;
    }
}

pub fn summarizeActivityRange(
    lines: []const RenderedLine,
    segs: []const ThinkingSegment,
    pending_active_seg_idx: ?usize,
    now_ms: i64,
) ActivityRunStats {
    var stats: ActivityRunStats = .{};
    var last_seg_idx: ?usize = null;
    for (lines) |ln| {
        switch (ln.kind) {
            .thinking => {
                stats.think_line_count += 1;
                if (ln.thinking_seg_idx) |si| {
                    if (si < segs.len and (last_seg_idx == null or last_seg_idx.? != si)) {
                        accumulateThinkingSeg(&stats, segs[si], now_ms);
                        last_seg_idx = si;
                    }
                } else {
                    stats.has_thinking = true;
                    stats.all_think_exact = false;
                    stats.think_est_tok += @max(@as(u64, 1), (ln.text.len + Telemetry.bytes_per_token - 1) / Telemetry.bytes_per_token);
                }
            },
            .tool_running, .tool_ok, .tool_err => classifyToolCategory(&stats, ln.text, ln.kind),
            else => {},
        }
    }
    if (pending_active_seg_idx) |psi| {
        if (psi < segs.len and (last_seg_idx == null or last_seg_idx.? != psi)) {
            accumulateThinkingSeg(&stats, segs[psi], now_ms);
        }
    }
    return stats;
}

pub const LiveActivityPreview = struct {
    running_tool_name: []const u8 = "",
    running_tool_target: []const u8 = "",
    last_tool_name: []const u8 = "",
    last_tool_target: []const u8 = "",
    latest_thought: []const u8 = "",
    latest_is_thought: bool = false,
    block_still_open: bool = false,
};

/// Extracts the latest executing/recent tool and latest non-empty thinking line from an activity slice.
/// Borrowed slices reference `lines` or `pending_thought` (borrowed_in_cb); not owned.
pub fn inspectActivityRun(lines: []const RenderedLine, pending_thought: []const u8) LiveActivityPreview {
    var out: LiveActivityPreview = .{};
    var run_idx: ?usize = null;
    var tool_idx: ?usize = null;
    var thought_idx: ?usize = null;
    var i = lines.len;
    while (i > 0) {
        i -= 1;
        const ln = lines[i];
        if (run_idx == null and ln.kind == .tool_running) {
            run_idx = i;
            out.running_tool_name = ln.text;
            out.running_tool_target = ln.tool_target;
        }
        if (tool_idx == null and (ln.kind == .tool_running or ln.kind == .tool_ok or ln.kind == .tool_err)) {
            tool_idx = i;
            out.last_tool_name = ln.text;
            out.last_tool_target = ln.tool_target;
        }
        if (thought_idx == null and ln.kind == .thinking) {
            const tt = std.mem.trim(u8, ln.text, " \t\r\n");
            if (tt.len > 0) {
                thought_idx = i;
                out.latest_thought = tt;
            }
        }
        if (run_idx != null and tool_idx != null and thought_idx != null) break;
    }
    const pt = std.mem.trim(u8, pending_thought, " \t\r\n");
    if (pt.len > 0) {
        out.latest_thought = pt;
        out.latest_is_thought = true;
    } else if (thought_idx) |ti| {
        const cmp_tool = run_idx orelse tool_idx;
        out.latest_is_thought = (cmp_tool == null or ti > cmp_tool.?);
    }
    return out;
}

pub const default_live_summary_cols: usize = 256;

/// Scans at most `max_cols` display columns of `text` in O(max_cols) time with zero allocations.
pub fn boundDisplayWidthPrefix(text: []const u8, max_cols: usize) struct { slice: []const u8, truncated: bool } {
    if (max_cols == 0) return .{ .slice = "", .truncated = text.len > 0 };
    var used: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
        const next_pos = @min(text.len, pos + seq_len);
        const cp: u21 = if (next_pos - pos == seq_len)
            (std.unicode.utf8Decode(text[pos..next_pos]) catch text[pos])
        else
            text[pos];
        const w = codepointDisplayWidth(cp);
        if (used + w > max_cols) {
            return .{ .slice = text[0..pos], .truncated = true };
        }
        used += w;
        pos = next_pos;
    }
    return .{ .slice = text, .truncated = false };
}

fn boundSummaryForHeader(raw: []const u8, summary_budget: usize) struct { slice: []const u8, ellipsis: bool } {
    const trimmed_start = std.mem.trimStart(u8, raw, " \t\r\n");
    if (trimmed_start.len == 0 or summary_budget == 0) return .{ .slice = "", .ellipsis = false };
    const full = boundDisplayWidthPrefix(trimmed_start, summary_budget);
    if (!full.truncated) {
        return .{ .slice = std.mem.trimEnd(u8, full.slice, " \t\r\n"), .ellipsis = false };
    }
    if (summary_budget == 1) return .{ .slice = "", .ellipsis = true };
    const capped = boundDisplayWidthPrefix(trimmed_start, summary_budget - 1);
    return .{ .slice = std.mem.trimEnd(u8, capped.slice, " \t\r\n"), .ellipsis = true };
}

pub fn formatThinkingHeader(
    alloc: std.mem.Allocator,
    stats: ActivityRunStats,
    folded: bool,
    streaming_only: bool,
    live_thought: []const u8,
) ![]const u8 {
    return formatThinkingHeaderBounded(.en, alloc, stats, folded, streaming_only, live_thought, default_live_summary_cols, false);
}

/// Bounded variant of `formatThinkingHeader`: scans at most `max_summary_cols` display columns of `live_thought`.
pub fn formatThinkingHeaderBounded(
    lang: theme.Language,
    alloc: std.mem.Allocator,
    stats: ActivityRunStats,
    folded: bool,
    streaming_only: bool,
    live_thought: []const u8,
    max_summary_cols: usize,
    focus: bool,
) ![]const u8 {
    const live = streaming_only or stats.any_think_active;
    if (focus) {
        // The workbench paints the live line separately, even on cache hits.
        if (live) return lang.text("Thinking", "思考中");
        if (folded or !stats.has_thinking) return lang.text("Thought", "思考完成");
    }
    var dur_buf: [32]u8 = undefined;
    const dur_str = formatDurationCompact(&dur_buf, stats.think_dur_ms);
    var tok_buf: [32]u8 = undefined;
    var tw: std.Io.Writer = .fixed(&tok_buf);
    writeActivityTokCount(&tw, stats);
    const tok_str = tok_buf[0..tw.end];

    if (focus) return lang.print(alloc, "Thought · {s} · {s}", "思考完成 · {s} · {s}", .{ dur_str, tok_str });

    // Live: `▸ ◐ Thinking · 3.2s — <thought>`; finished: `▸ ◇ Thought · 12.0s · ~840 tok`.
    const marker: []const u8 = if (folded) "▸ " else "▾ ";
    if (live) {
        if (folded and live_thought.len > 0) {
            const bounded = boundSummaryForHeader(live_thought, max_summary_cols);
            if (bounded.slice.len > 0 or bounded.ellipsis) {
                const suffix: []const u8 = if (bounded.ellipsis) "…" else "";
                return alloc.print("{s}◐ Thinking · {s} — {s}{s}", .{ marker, dur_str, bounded.slice, suffix });
            }
        }
        return alloc.print("{s}◐ Thinking · {s}", .{ marker, dur_str });
    }
    if (stats.has_thinking) return alloc.print("{s}◇ Thought · {s} · {s}", .{ marker, dur_str, tok_str });
    return alloc.print("{s}◇ Thought", .{marker});
}

pub const braille_spinner_frames = [10][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

pub fn brailleSpinner(phase: u32) []const u8 {
    return braille_spinner_frames[phase % braille_spinner_frames.len];
}

pub fn thinking(lang: theme.Language) []const u8 {
    return lang.text("Thinking", "思考中");
}

/// The name is borrowed for this call. Custom tool identifiers remain verbatim.
pub fn toolAction(lang: theme.Language, name: []const u8) []const u8 {
    const labels = .{
        .{ "bash", lang.text("Run", "执行命令") },
        .{ "shell", lang.text("Run", "执行命令") },
        .{ "job", lang.text("Jobs", "后台任务") },
        .{ "read", lang.text("Read", "读取文件") },
        .{ "edit", lang.text("Edit", "修改文件") },
        .{ "write", lang.text("Write", "写入文件") },
        .{ "apply_patch", lang.text("Apply patch", "应用补丁") },
        .{ "grep", lang.text("Grep", "搜索内容") },
        .{ "find", lang.text("Find", "查找文件") },
        .{ "glob", lang.text("Glob", "匹配路径") },
        .{ "search", lang.text("Search", "搜索") },
        .{ "todo", lang.text("Plan", "更新计划") },
        .{ "ls", lang.text("List", "列出目录") },
        .{ "ask", lang.text("Ask", "提问") },
        .{ "question", lang.text("Ask", "提问") },
        .{ "ask_user_question", lang.text("Ask", "提问") },
        .{ "web_fetch", lang.text("Fetch", "读取网页") },
        .{ "web_search", lang.text("Web search", "搜索网页") },
        .{ "task", lang.text("Task", "执行任务") },
    };
    inline for (labels) |pair| if (std.mem.eql(u8, name, pair[0])) return pair[1];
    return name;
}

/// Tool name is borrowed_in_cb. The returned mark is immutable_shared.
pub fn toolSemanticIcon(name: []const u8) []const u8 {
    const Glyph = theme.Glyph;
    const icons = .{
        .{ "bash", Glyph.command },   .{ "shell", Glyph.command },              .{ "exec", Glyph.command },
        .{ "job", Glyph.background }, .{ "read", Glyph.dot },                   .{ "write", Glyph.dot },
        .{ "edit", Glyph.dot },       .{ "apply_patch", Glyph.dot },            .{ "grep", Glyph.search },
        .{ "find", Glyph.search },    .{ "glob", Glyph.search },                .{ "search", Glyph.search },
        .{ "ls", Glyph.directory },   .{ "todo", Glyph.plan },                  .{ "task", Glyph.agent },
        .{ "ask", Glyph.question },   .{ "ask_user_question", Glyph.question }, .{ "question", Glyph.question },
    };
    inline for (icons) |pair| if (std.mem.eql(u8, name, pair[0])) return pair[1];
    if (std.mem.startsWith(u8, name, "web_")) return Glyph.web;
    return Glyph.other;
}

pub fn formatCollapsedActivityHeader(
    alloc: std.mem.Allocator,
    stats: ActivityRunStats,
    expanded: bool,
    live: LiveActivityPreview,
) ![]const u8 {
    var dur_buf: [32]u8 = undefined;
    const dur_str = formatDurationCompact(&dur_buf, stats.think_dur_ms);
    var tok_buf: [32]u8 = undefined;
    var tw: std.Io.Writer = .fixed(&tok_buf);
    writeActivityTokCount(&tw, stats);
    const tok_str = tok_buf[0..tw.end];

    if (stats.total_tools == 0) {
        return formatThinkingHeader(alloc, stats, !expanded, false, live.latest_thought);
    }

    const block_active = (stats.running > 0 or stats.any_think_active or live.block_still_open);
    if (block_active) {
        const prefix: []const u8 = if (expanded) "▾ " else "◐ ";
        if (stats.running > 0 and (!stats.any_think_active or !live.latest_is_thought) and live.running_tool_name.len > 0) {
            const icon = toolSemanticIcon(live.running_tool_name);
            if (live.running_tool_target.len > 0) {
                return alloc.print("{s}{s} {s} {s}", .{ prefix, icon, live.running_tool_name, live.running_tool_target });
            }
            return alloc.print("{s}{s} {s}", .{ prefix, icon, live.running_tool_name });
        }
        if (stats.any_think_active) {
            if (live.latest_thought.len > 0) {
                const bounded = boundSummaryForHeader(live.latest_thought, default_live_summary_cols);
                if (bounded.slice.len > 0 or bounded.ellipsis) {
                    const suffix: []const u8 = if (bounded.ellipsis) "…" else "";
                    return alloc.print("{s}Thinking · {s} — {s}{s}", .{ prefix, dur_str, bounded.slice, suffix });
                }
            }
            return alloc.print("{s}Thinking · {s}", .{ prefix, dur_str });
        }
        if (live.block_still_open and live.last_tool_name.len > 0) {
            if (live.latest_is_thought and live.latest_thought.len > 0) {
                const bounded = boundSummaryForHeader(live.latest_thought, default_live_summary_cols);
                if (bounded.slice.len > 0 or bounded.ellipsis) {
                    const suffix: []const u8 = if (bounded.ellipsis) "…" else "";
                    return alloc.print("{s}Thinking · {s} — {s}{s}", .{ prefix, dur_str, bounded.slice, suffix });
                }
            }
            const icon = toolSemanticIcon(live.last_tool_name);
            if (live.last_tool_target.len > 0) {
                return alloc.print("{s}{s} {s} {s}", .{ prefix, icon, live.last_tool_name, live.last_tool_target });
            }
            return alloc.print("{s}{s} {s}", .{ prefix, icon, live.last_tool_name });
        }
        return alloc.print("{s}Working", .{prefix});
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    if (expanded) {
        try w.writeAll("▾ ");
    } else if (stats.failed > 0) {
        try w.writeAll(theme.Glyph.failed ++ " ");
    } else {
        try w.writeAll("▸ ");
    }
    var has_part = false;
    if (stats.cmds > 0) {
        try w.print("ran {d} {s}", .{ stats.cmds, if (stats.cmds == 1) "cmd" else "cmds" });
        has_part = true;
    }
    if (stats.reads > 0) {
        if (has_part) try w.writeAll(" · ");
        try w.print("read {d} {s}", .{ stats.reads, if (stats.reads == 1) "file" else "files" });
        has_part = true;
    }
    if (stats.edits > 0) {
        if (has_part) try w.writeAll(" · ");
        try w.print("edited {d} {s}", .{ stats.edits, if (stats.edits == 1) "file" else "files" });
        has_part = true;
    }
    if (stats.searches > 0) {
        if (has_part) try w.writeAll(" · ");
        try w.print("searched {d}", .{stats.searches});
        has_part = true;
    }
    if (stats.others > 0) {
        if (has_part) try w.writeAll(" · ");
        try w.print("{d} {s}", .{ stats.others, if (stats.others == 1) "tool" else "tools" });
        has_part = true;
    }
    if (stats.failed > 0) {
        if (has_part) try w.writeAll(" · ");
        try w.print("{d} failed", .{stats.failed});
        has_part = true;
    }
    if (stats.has_thinking) {
        if (has_part) try w.writeAll(" · ");
        try w.print("thought {s} ({s})", .{ dur_str, tok_str });
        has_part = true;
    }
    if (!has_part) try w.writeAll("completed");
    return out.toOwnedSlice();
}

test "RenderedLine assigns monotonic stable_id and incremental code_line_no" {
    const a = std.testing.allocator;
    var md = MarkdownStreamState.init();
    defer md.deinit(a);

    try md.appendUserMessage(a, "turn 1");
    try md.feedText(a, "```zig\nconst x = 1;\nconst y = 2;\n```\n");
    try md.flushPending(a);

    // Every line has strictly increasing stable_id
    var prev_id: u64 = 0;
    var code_nos: [2]usize = .{ 0, 0 };
    var ci: usize = 0;
    for (md.lines.items) |ln| {
        try std.testing.expect(ln.stable_id > prev_id);
        prev_id = ln.stable_id;
        if (ln.kind == .code_line) {
            code_nos[ci] = ln.code_line_no;
            ci += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), ci);
    try std.testing.expectEqual(@as(usize, 1), code_nos[0]);
    try std.testing.expectEqual(@as(usize, 2), code_nos[1]);

    // stable_id stays monotonic even after discardCurrentAttempt and reset
    md.markAttemptBoundary();
    try md.feedText(a, "temp\n");
    md.discardCurrentAttempt(a);
    md.reset(a);
    try md.appendUserMessage(a, "fresh");
    try std.testing.expect(md.lines.items[0].stable_id > prev_id);
}

test "turn_starts tracks appendUserMessage, discardCurrentAttempt, and reset" {
    const a = std.testing.allocator;
    var md = MarkdownStreamState.init();
    defer md.deinit(a);

    try md.appendUserMessage(a, "first");
    try md.feedText(a, "reply 1\n");
    const after_first_len = md.lines.items.len;
    try md.appendUserMessage(a, "second");
    try md.feedText(a, "reply 2\n");
    try std.testing.expectEqual(@as(usize, 2), md.turn_starts.items.len);
    try std.testing.expectEqual(LineKind.user_message, md.lines.items[md.turn_starts.items[0]].kind);
    try std.testing.expectEqual(LineKind.user_message, md.lines.items[md.turn_starts.items[1]].kind);

    // appendUserMessage advances attempt_line_mark, so discarding drops only reply 2
    md.discardCurrentAttempt(a);
    try std.testing.expectEqual(@as(usize, 2), md.turn_starts.items.len);
    try std.testing.expectEqual(md.turn_starts.items[1], md.last_turn_start_li);

    // Discarding back before the second turn boundary shrinks turn_starts cleanly
    md.attempt_line_mark = after_first_len;
    md.discardCurrentAttempt(a);
    try std.testing.expectEqual(@as(usize, 1), md.turn_starts.items.len);
    try std.testing.expectEqual(md.turn_starts.items[0], md.last_turn_start_li);

    md.reset(a);
    try std.testing.expectEqual(@as(usize, 0), md.turn_starts.items.len);
}

test "active tool list tracks out-of-order completions and slice insertions" {
    const a = std.testing.allocator;
    var md = MarkdownStreamState.init();
    defer md.deinit(a);

    try md.appendToolStartWithId(a, "c1", "bash");
    try md.appendToolStartWithId(a, "c2", "read");
    try std.testing.expectEqual(@as(usize, 2), md.active_tool_count);

    // c1 finishes first with output lines inserted before c2
    try md.appendToolEndWithId(a, "c1", "bash", false, "out1\nout2\n");
    try std.testing.expectEqual(@as(usize, 1), md.active_tool_count);

    // c2 index was shifted by insertion and still matches cleanly
    try md.appendToolEndWithId(a, "c2", "read", true, "err");
    try std.testing.expectEqual(@as(usize, 0), md.active_tool_count);
    try std.testing.expectEqual(LineKind.tool_ok, md.lines.items[0].kind);
    try std.testing.expectEqual(LineKind.tool_err, md.lines.items[3].kind);
}

test "finalizeIncompleteTurn flushes line_buf before freezing thinking and ends running tools" {
    const a = std.testing.allocator;
    var md = MarkdownStreamState.init();
    defer md.deinit(a);
    md.clock_override_ms = 1000;

    try md.appendToolStartWithId(a, "stuck", "bash");
    md.clock_override_ms = 1500;
    try md.feedThinking(a, "trailing line without newline");
    try std.testing.expectEqual(@as(usize, 1), md.active_tool_count);
    try std.testing.expect(md.active_thinking_seg != null);

    md.clock_override_ms = 2200;
    try md.finalizeIncompleteTurn(a, .interrupted);

    try std.testing.expectEqual(@as(usize, 0), md.active_tool_count);
    try std.testing.expect(md.active_thinking_seg == null);
    try std.testing.expect(!md.in_thinking);
    try std.testing.expectEqual(@as(usize, 0), md.line_buf.items.len);
    try std.testing.expectEqual(LineKind.tool_err, md.lines.items[0].kind);
    try std.testing.expect(md.lines.items[0].cancelled);
    try std.testing.expectEqual(LineKind.thinking, md.lines.items[1].kind);
    try std.testing.expectEqual(@as(?u32, 0), md.lines.items[1].thinking_seg_idx);
}

test "tokenizeCodeLine preserves tail bytes when hitting token capacity" {
    const a = std.testing.allocator;
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(a);
    // > 128 tokens on a single line
    for (0..80) |idx| {
        if (idx > 0) try line_buf.appendSlice(a, " + ");
        try line_buf.appendSlice(a, "v");
    }

    var toks: [Layout.max_code_tokens_per_line]CodeToken = undefined;
    const count = tokenizeCodeLine(line_buf.items, &toks);
    try std.testing.expectEqual(Layout.max_code_tokens_per_line, count);
    try std.testing.expectEqual(CodeTokenKind.plain, toks[count - 1].kind);

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(a);
    for (toks[0..count]) |tok| try joined.appendSlice(a, tok.text);
    try std.testing.expectEqualStrings(line_buf.items, joined.items);
}

test "parseInlineRecursive handles massive unclosed brackets and formatThinkingHeaderBounded caps summary" {
    const a = std.testing.allocator;

    // Unclosed '[' sequence must stay linear and emit intact text
    const brackets = try a.alloc(u8, 4096);
    defer a.free(brackets);
    @memset(brackets, '[');
    const spans = try parseInlineMarkdown(a, brackets);
    defer a.free(spans);
    try std.testing.expectEqual(@as(usize, 1), spans.len);
    try std.testing.expectEqualStrings(brackets, spans[0].text);

    // Long live_thought is bounded to budget + ellipsis
    const huge = try a.alloc(u8, 8192);
    defer a.free(huge);
    @memset(huge, 'x');
    const hdr = try formatThinkingHeaderBounded(.en, a, .{
        .has_thinking = true,
        .any_think_active = true,
        .think_dur_ms = 1200,
    }, true, false, huge, 20, false);
    defer a.free(hdr);
    try std.testing.expect(utf8DisplayWidth(hdr) <= 45);
    try std.testing.expect(std.mem.endsWith(u8, hdr, "…"));
}

test "paging older history never reassigns a live turn's decode metrics" {
    const a = std.testing.allocator;
    var current: MarkdownStreamState = .{};
    defer current.deinit(a);
    var older: MarkdownStreamState = .{};
    defer older.deinit(a);
    try current.appendUserMessage(a, "latest");
    current.currentMetrics().?.record(1280, 131072, false, 1024, 320, false, 222);
    try older.appendUserMessage(a, "old 1");
    try older.appendUserMessage(a, "old 2");
    try current.prependFrom(a, &older);
    try std.testing.expectEqual(@as(usize, 3), current.turn_metrics.items.len);
    try std.testing.expect(!current.turn_metrics.items[0].tracked);
    try std.testing.expectEqual(@as(u32, 222), current.currentMetrics().?.rate());
}
