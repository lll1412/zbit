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

pub fn parseInlineRecursive(
    alloc: std.mem.Allocator,
    text: []const u8,
    inherited: InlineStyleFlags,
    depth: u8,
    spans: *std.ArrayList(InlineSpan),
) !void {
    const plain_kind = kindFromFlags(inherited);
    var i: usize = 0;
    var plain_start: usize = 0;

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
        if (text[i] == '`') {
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
            }
        }

        // 2. Link: [label](url)
        if (text[i] == '[') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, ']')) |close_br| {
                if (close_br + 1 < text.len and text[close_br + 1] == '(') {
                    if (std.mem.indexOfScalarPos(u8, text, close_br + 2, ')')) |close_par| {
                        if (close_br > i + 1) {
                            if (i > plain_start) {
                                try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                            }
                            const raw_url = text[close_br + 2 .. close_par];
                            try spans.append(alloc, .{ .kind = .link_label, .text = text[i + 1 .. close_br], .uri = raw_url, .flags = inherited });
                            if (close_par > close_br + 2) {
                                try spans.append(alloc, .{ .kind = .link_url, .text = raw_url, .uri = raw_url, .flags = inherited });
                            }
                            i = close_par + 1;
                            plain_start = i;
                            continue;
                        }
                    }
                }
            }
        }

        if (depth < 4) {
            // 3. Bold italic: ***...***
            if (i + 5 < text.len and text[i] == '*' and text[i + 1] == '*' and text[i + 2] == '*') {
                if (findClosingDelimSkippingCode(text, i + 3, "***")) |close_idx| {
                    if (close_idx > i + 3) {
                        if (i > plain_start) {
                            try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                        }
                        var nf = inherited;
                        nf.bold = true;
                        nf.italic = true;
                        try parseInlineRecursive(alloc, text[i + 3 .. close_idx], nf, depth + 1, spans);
                        i = close_idx + 3;
                        plain_start = i;
                        continue;
                    }
                }
            }

            // 4. Bold: **...** or __...__
            if (i + 3 < text.len and ((text[i] == '*' and text[i + 1] == '*') or (text[i] == '_' and text[i + 1] == '_'))) {
                const delim = text[i .. i + 2];
                if (findClosingDelimSkippingCode(text, i + 2, delim)) |close_idx| {
                    if (close_idx > i + 2) {
                        if (i > plain_start) {
                            try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                        }
                        var nf = inherited;
                        nf.bold = true;
                        try parseInlineRecursive(alloc, text[i + 2 .. close_idx], nf, depth + 1, spans);
                        i = close_idx + 2;
                        plain_start = i;
                        continue;
                    }
                }
            }

            // 5. Strikethrough: ~~...~~
            if (i + 3 < text.len and text[i] == '~' and text[i + 1] == '~') {
                if (findClosingDelimSkippingCode(text, i + 2, "~~")) |close_idx| {
                    if (close_idx > i + 2) {
                        if (i > plain_start) {
                            try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                        }
                        var nf = inherited;
                        nf.strike = true;
                        try parseInlineRecursive(alloc, text[i + 2 .. close_idx], nf, depth + 1, spans);
                        i = close_idx + 2;
                        plain_start = i;
                        continue;
                    }
                }
            }

            // 6. Italic: *...* (supports `*这是\`test\`*` and `* 这是\`test\`*` while rejecting `a * b * c`) or word-boundary _..._
            const allow_star_open = text[i] == '*' and i + 2 < text.len and text[i + 1] != '*' and
                (text[i + 1] != ' ' or (i == 0 and text[i + 2] != ' '));
            if (allow_star_open) {
                if (findClosingItalicStar(text, i + 1)) |close_idx| {
                    if (close_idx > i + 1 and text[close_idx - 1] != ' ') {
                        if (i > plain_start) {
                            try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                        }
                        var nf = inherited;
                        nf.italic = true;
                        try parseInlineRecursive(alloc, text[i + 1 .. close_idx], nf, depth + 1, spans);
                        i = close_idx + 1;
                        plain_start = i;
                        continue;
                    }
                }
            }
            if (text[i] == '_' and i + 2 < text.len and text[i + 1] != '_' and text[i + 1] != ' ' and
                (i == 0 or !isInlineWordByte(text[i - 1])))
            {
                if (findClosingItalicUnderscore(text, i + 1)) |close_idx| {
                    if (i > plain_start) {
                        try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..i], .flags = inherited });
                    }
                    var nf = inherited;
                    nf.italic = true;
                    try parseInlineRecursive(alloc, text[i + 1 .. close_idx], nf, depth + 1, spans);
                    i = close_idx + 1;
                    plain_start = i;
                    continue;
                }
            }
        }

        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i = @min(text.len, i + seq_len);
    }

    if (plain_start < text.len) {
        try spans.append(alloc, .{ .kind = plain_kind, .text = text[plain_start..], .flags = inherited });
    }
}

pub fn parseInlineMarkdown(alloc: std.mem.Allocator, text: []const u8) ![]InlineSpan {
    var spans: std.ArrayList(InlineSpan) = .empty;
    errdefer spans.deinit(alloc);
    try parseInlineRecursive(alloc, text, .{}, 0, &spans);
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

    var cur_cols: usize = 0;
    for (spans) |sp| {
        if (sp.text.len == 0) continue;
        var seg_start: usize = 0;
        var pos: usize = 0;
        var last_sp_start: ?usize = null;
        var last_sp_end: ?usize = null;

        while (pos < sp.text.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(sp.text[pos]) catch 1;
            const next_pos = @min(sp.text.len, pos + seq_len);
            const cp: u21 = if (next_pos - pos == seq_len)
                (std.unicode.utf8Decode(sp.text[pos..next_pos]) catch sp.text[pos])
            else
                sp.text[pos];
            const w = codepointDisplayWidth(cp);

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

            if (sp.text[pos] == ' ') {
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
    // Tool-row metadata (tool_* lines only); all optional so old fixtures/replays render as before.
    start_ms: i64 = 0,
    duration_ms: ?u64 = null,
    exit_code: ?i32 = null,
    diff_added: ?u32 = null,
    diff_removed: ?u32 = null,
    output_total: u32 = 0, // total non-empty output lines (>= stored tool_output lines)
    cancelled: bool = false,
    display_json: []u8 = &.{}, // raw protocol `display` object (diff/todo); owned when len > 0

    pub fn langSlice(self: *const RenderedLine) []const u8 {
        return self.fence_lang[0..self.fence_lang_len];
    }

    pub fn callIdSlice(self: *const RenderedLine) []const u8 {
        return self.call_id[0..self.call_id_len];
    }
};

/// Optional metadata carried by a `tool_end` event (all fields additive in the wire protocol).
pub const ToolEndInfo = struct {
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

pub const MarkdownStreamState = struct {
    in_code_fence: bool = false,
    fence_lang: [32]u8 = @splat(0),
    fence_lang_len: usize = 0,
    in_thinking: bool = false,
    turn_count: usize = 0,
    content_generation: u64 = 0,
    committed_generation: u64 = 0,
    prefix_generation: u64 = 0,
    last_turn_start_li: usize = 0,
    active_tool_count: usize = 0,
    io_opt: ?std.Io = null,
    clock_override_ms: ?i64 = null,
    line_buf: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(RenderedLine) = .empty,
    thinking_segments: std.ArrayList(ThinkingSegment) = .empty,
    active_thinking_seg: ?usize = null,
    attempt_line_mark: usize = 0,
    attempt_thinking_mark: usize = 0,

    pub fn init() MarkdownStreamState {
        return .{};
    }

    pub fn deinit(self: *MarkdownStreamState, alloc: std.mem.Allocator) void {
        self.line_buf.deinit(alloc);
        for (self.lines.items) |ln| {
            alloc.free(ln.text);
            if (ln.tool_target.len > 0) alloc.free(ln.tool_target);
            if (ln.display_json.len > 0) alloc.free(ln.display_json);
        }
        self.lines.deinit(alloc);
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
        self.thinking_segments.clearRetainingCapacity();
        self.active_thinking_seg = null;
        self.turn_count = 0;
        self.in_code_fence = false;
        self.fence_lang_len = 0;
        self.in_thinking = false;
        self.attempt_line_mark = 0;
        self.attempt_thinking_mark = 0;
        self.last_turn_start_li = 0;
        self.active_tool_count = 0;
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
        self.prefix_generation +%= 1;
    }

    pub fn markAttemptBoundary(self: *MarkdownStreamState) void {
        self.attempt_line_mark = self.lines.items.len;
        self.attempt_thinking_mark = self.thinking_segments.items.len;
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
        self.in_thinking = false;
        var active_tools: usize = 0;
        var last_user_li: usize = 0;
        var in_user_run = false;
        for (self.lines.items, 0..) |ln, idx| {
            if (ln.kind == .tool_running) active_tools += 1;
            if (ln.kind == .user_message) {
                if (!in_user_run) {
                    last_user_li = idx;
                    in_user_run = true;
                }
            } else {
                in_user_run = false;
            }
        }
        self.active_tool_count = active_tools;
        self.last_turn_start_li = last_user_li;
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
        self.prefix_generation +%= 1;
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
        try self.flushPending(alloc);
        self.freezeActiveThinking();
        self.in_thinking = false;
        self.in_code_fence = false;
        const t_owned = if (target.len > 0) try alloc.dupe(u8, target) else @as([]u8, &.{});
        errdefer if (t_owned.len > 0) alloc.free(t_owned);
        var item: RenderedLine = .{
            .kind = .tool_running,
            .text = try alloc.dupe(u8, name),
            .tool_target = t_owned,
            .start_ms = self.currentMs(),
        };
        item.call_id_len = copyCallId(&item.call_id, call_id);
        try self.lines.append(alloc, item);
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
        const end_kind: LineKind = if (is_err) .tool_err else .tool_ok;

        var matched_idx: ?usize = null;
        var i = self.lines.items.len;
        while (i > 0) {
            i -= 1;
            const ln = self.lines.items[i];
            if (ln.kind != .tool_running) continue;
            if (call_id.len > 0) {
                const cid = call_id[0..@min(call_id.len, 64)];
                if (std.mem.eql(u8, ln.callIdSlice(), cid)) {
                    matched_idx = i;
                    break;
                }
            } else if (std.mem.eql(u8, ln.text, name)) {
                matched_idx = i;
                break;
            }
        }

        var insert_idx: usize = self.lines.items.len;
        var hdr_idx: usize = 0;
        if (matched_idx) |mi| {
            hdr_idx = mi;
            self.lines.items[mi].kind = end_kind;
            self.active_tool_count -|= 1;
            if (target.len > 0 and self.lines.items[mi].tool_target.len == 0) {
                self.lines.items[mi].tool_target = try alloc.dupe(u8, target);
            }
            insert_idx = mi + 1;
            while (insert_idx < self.lines.items.len and self.lines.items[insert_idx].kind == .tool_output) : (insert_idx += 1) {}
        } else {
            const t_owned = if (target.len > 0) try alloc.dupe(u8, target) else @as([]u8, &.{});
            errdefer if (t_owned.len > 0) alloc.free(t_owned);
            var item: RenderedLine = .{
                .kind = end_kind,
                .text = try alloc.dupe(u8, name),
                .tool_target = t_owned,
            };
            item.call_id_len = copyCallId(&item.call_id, call_id);
            try self.lines.append(alloc, item);
            insert_idx = self.lines.items.len;
            hdr_idx = insert_idx - 1;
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
                try out_lines.append(alloc, .{ .kind = .tool_output, .text = out_txt });
                shown += 1;
            }
            if (out_lines.items.len > 0) {
                try self.lines.insertSlice(alloc, insert_idx, out_lines.items);
                out_lines.clearRetainingCapacity();
            }
            const tot32: u32 = @intCast(@min(total, std.math.maxInt(u32)));
            self.lines.items[hdr_idx].output_total = @max(tot32, info.output_total_lines orelse 0);
        }
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
        if (hdr_idx < self.last_turn_start_li) self.prefix_generation +%= 1;
        self.markAttemptBoundary();
    }

    pub fn appendUserMessage(self: *MarkdownStreamState, alloc: std.mem.Allocator, text: []const u8) !void {
        try self.flushPending(alloc);
        self.freezeActiveThinking();
        self.in_thinking = false;
        self.in_code_fence = false;
        self.turn_count += 1;
        if (self.lines.items.len > 0) {
            try self.lines.append(alloc, .{ .kind = .paragraph, .text = try alloc.dupe(u8, "") });
            self.prefix_generation +%= 1;
        }
        self.last_turn_start_li = self.lines.items.len;
        const clean = try sanitizeTerminalText(alloc, text);
        defer alloc.free(clean);

        var line_idx: usize = 0;
        var it = std.mem.splitScalar(u8, clean, '\n');
        while (it.next()) |seg| : (line_idx += 1) {
            const prefix = if (line_idx == 0) "> " else "  ";
            const owned = try alloc.print("{s}{s}", .{ prefix, seg });
            try self.lines.append(alloc, .{ .kind = .user_message, .text = owned });
        }
        try self.lines.append(alloc, .{ .kind = .paragraph, .text = try alloc.dupe(u8, "") });
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
        self.markAttemptBoundary();
    }

    pub fn feedRaw(self: *MarkdownStreamState, alloc: std.mem.Allocator, chunk: []const u8) !void {
        const clean = try sanitizeTerminalText(alloc, chunk);
        defer alloc.free(clean);
        for (clean) |b| {
            if (b == '\n') {
                try self.commitLine(alloc);
            } else {
                try self.line_buf.append(alloc, b);
            }
        }
    }

    pub fn commitLine(self: *MarkdownStreamState, alloc: std.mem.Allocator) !void {
        const raw = self.line_buf.items;
        const trimmed = std.mem.trimStart(u8, raw, " \t");
        const indent: u8 = @intCast(@min(@as(usize, 255), raw.len - trimmed.len));

        if (self.in_thinking) {
            const copy = try alloc.dupe(u8, raw);
            const seg_idx: ?u32 = if (self.active_thinking_seg) |si| @intCast(si) else null;
            try self.lines.append(alloc, .{ .kind = .thinking, .text = copy, .indent = indent, .thinking_seg_idx = seg_idx });
            self.line_buf.clearRetainingCapacity();
            self.content_generation +%= 1;
            self.committed_generation +%= 1;
            return;
        }

        if (std.mem.startsWith(u8, trimmed, "```")) {
            if (!self.in_code_fence) {
                self.in_code_fence = true;
                const lang_raw = std.mem.trim(u8, trimmed[3..], " \t\r");
                const lang_len = @min(lang_raw.len, self.fence_lang.len);
                @memcpy(self.fence_lang[0..lang_len], lang_raw[0..lang_len]);
                self.fence_lang_len = lang_len;

                var item: RenderedLine = .{
                    .kind = .code_fence_open,
                    .text = try alloc.dupe(u8, lang_raw[0..lang_len]),
                    .fence_lang_len = lang_len,
                    .indent = indent,
                };
                @memcpy(item.fence_lang[0..lang_len], lang_raw[0..lang_len]);
                try self.lines.append(alloc, item);
            } else {
                var item: RenderedLine = .{
                    .kind = .code_fence_close,
                    .text = try alloc.dupe(u8, ""),
                    .fence_lang_len = self.fence_lang_len,
                    .indent = indent,
                };
                @memcpy(item.fence_lang[0..self.fence_lang_len], self.fence_lang[0..self.fence_lang_len]);
                try self.lines.append(alloc, item);
                self.in_code_fence = false;
                self.fence_lang_len = 0;
            }
            self.line_buf.clearRetainingCapacity();
            self.content_generation +%= 1;
            self.committed_generation +%= 1;
            return;
        }

        if (self.in_code_fence) {
            var item: RenderedLine = .{
                .kind = .code_line,
                .text = try alloc.dupe(u8, raw),
                .fence_lang_len = self.fence_lang_len,
                .indent = indent,
            };
            @memcpy(item.fence_lang[0..self.fence_lang_len], self.fence_lang[0..self.fence_lang_len]);
            try self.lines.append(alloc, item);
            self.line_buf.clearRetainingCapacity();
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
        try self.lines.append(alloc, .{
            .kind = kind,
            .text = try alloc.dupe(u8, text_slice),
            .indent = indent,
        });
        self.line_buf.clearRetainingCapacity();
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
    }
};

pub fn tokenizeCodeLine(line: []const u8, out: []CodeToken) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < line.len and count < out.len) {
        // Line comment // or #
        if ((line[i] == '/' and i + 1 < line.len and line[i + 1] == '/') or line[i] == '#') {
            out[count] = .{ .kind = .comment, .text = line[i..] };
            count += 1;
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
    return count;
}

pub fn isCodeKeyword(word: []const u8) bool {
    const kws = [_][]const u8{
        "const", "var",  "pub",   "fn",       "return", "if",    "else",   "while",
        "for",   "try",  "defer", "errdefer", "switch", "break", "struct", "enum",
        "union", "true", "false", "null",     "import", "def",   "class",  "let",
    };
    for (kws) |kw| {
        if (std.mem.eql(u8, word, kw)) return true;
    }
    return false;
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

pub fn formatThinkingHeader(
    alloc: std.mem.Allocator,
    stats: ActivityRunStats,
    folded: bool,
    streaming_only: bool,
    live_thought: []const u8,
) ![]const u8 {
    var dur_buf: [32]u8 = undefined;
    const dur_str = formatDurationCompact(&dur_buf, stats.think_dur_ms);
    var tok_buf: [32]u8 = undefined;
    var tw: std.Io.Writer = .fixed(&tok_buf);
    writeActivityTokCount(&tw, stats);
    const tok_str = tok_buf[0..tw.end];

    // Live: `▸ ◐ Thinking · 3.2s — <thought>`; finished: `▸ ◇ Thought · 12.0s · ~840 tok`.
    const live = streaming_only or stats.any_think_active;
    const marker: []const u8 = if (folded) "▸ " else "▾ ";
    if (live) {
        if (folded and live_thought.len > 0) {
            return alloc.print("{s}◐ Thinking · {s} — {s}", .{ marker, dur_str, live_thought });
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

pub fn toolSemanticIcon(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "job")) return "⌘";
    if (std.mem.eql(u8, name, "read")) return "▤";
    if (std.mem.eql(u8, name, "edit")) return "✎";
    if (std.mem.eql(u8, name, "write")) return "✚";
    if (std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "find") or std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "search")) return "⌕";
    if (std.mem.eql(u8, name, "todo")) return "☑";
    return "⚙";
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
                return alloc.print("{s}Thinking · {s} — {s}", .{ prefix, dur_str, live.latest_thought });
            }
            return alloc.print("{s}Thinking · {s}", .{ prefix, dur_str });
        }
        if (live.block_still_open and live.last_tool_name.len > 0) {
            if (live.latest_is_thought and live.latest_thought.len > 0) {
                return alloc.print("{s}Thinking · {s} — {s}", .{ prefix, dur_str, live.latest_thought });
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
        try w.writeAll("✕ ");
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
