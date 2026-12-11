//! tui.zig — 基于 libvaxis 的终端客户端视图、流式增量 Markdown 状态机、命令数据专显面板与 TTY 恢复保证。
//! 边界：严禁直接引用 agent.zig / tools.zig / ext.zig / store.zig / net.zig / llm.zig；仅消费 serve.Client。
//! 内存：长期视图配置使用 L0；流式渲染行缓冲独立管理并在会话退出时确定性释放。

const std = @import("std");
const builtin = @import("builtin");
const mem_mod = @import("mem.zig");
const serve = @import("serve.zig");
const vaxis = @import("vaxis");

// ════════════════ § 1 公共 API ════════════════

pub const ThemeMode = enum {
    dark,
    light,
    no_color,
};

pub const DetailLevel = enum {
    compact,
    normal,
    verbose,

    pub fn next(self: DetailLevel) DetailLevel {
        return switch (self) {
            .compact => .normal,
            .normal => .verbose,
            .verbose => .compact,
        };
    }

    pub fn fromStr(s: []const u8) ?DetailLevel {
        if (std.mem.eql(u8, s, "compact")) return .compact;
        if (std.mem.eql(u8, s, "normal")) return .normal;
        if (std.mem.eql(u8, s, "verbose")) return .verbose;
        return null;
    }
};

pub const TurnFoldMode = enum {
    auto,
    all,
    off,

    pub fn next(self: TurnFoldMode) TurnFoldMode {
        return switch (self) {
            .auto => .all,
            .all => .off,
            .off => .auto,
        };
    }

    pub fn fromStr(s: []const u8) ?TurnFoldMode {
        if (std.mem.eql(u8, s, "auto")) return .auto;
        if (std.mem.eql(u8, s, "all")) return .all;
        if (std.mem.eql(u8, s, "off")) return .off;
        return null;
    }
};

pub const ActivityGroupMode = enum {
    collapse,
    separate,
    expand,

    pub fn next(self: ActivityGroupMode) ActivityGroupMode {
        return switch (self) {
            .collapse => .separate,
            .separate => .expand,
            .expand => .collapse,
        };
    }

    pub fn fromStr(s: []const u8) ?ActivityGroupMode {
        if (std.mem.eql(u8, s, "collapse")) return .collapse;
        if (std.mem.eql(u8, s, "separate")) return .separate;
        if (std.mem.eql(u8, s, "expand")) return .expand;
        return null;
    }
};

pub const ViewMode = enum {
    compact,
    normal,
    verbose,

    pub fn next(self: ViewMode) ViewMode {
        return switch (self) {
            .compact => .normal,
            .normal => .verbose,
            .verbose => .compact,
        };
    }

    pub fn fromStr(s: []const u8) ?ViewMode {
        if (std.mem.eql(u8, s, "compact")) return .compact;
        if (std.mem.eql(u8, s, "normal")) return .normal;
        if (std.mem.eql(u8, s, "verbose")) return .verbose;
        return null;
    }
};

pub const ThemeTokens = struct {
    mode: ThemeMode,
    bg_canvas: vaxis.Color,
    bg_surface: vaxis.Color,
    bg_card: vaxis.Color,
    fg_primary: vaxis.Color,
    fg_secondary: vaxis.Color,
    fg_muted: vaxis.Color,
    accent: vaxis.Color,
    code_keyword: vaxis.Color,
    code_string: vaxis.Color,
    code_number: vaxis.Color,
    link: vaxis.Color,
    ok: vaxis.Color,
    warn: vaxis.Color,
    err: vaxis.Color,
    border: vaxis.Color,
    selection_bg: vaxis.Color,

    pub fn thinkingStyle(self: ThemeTokens) vaxis.Style {
        return .{
            .fg = self.fg_muted,
            .bg = self.bg_canvas,
            .dim = true,
            .italic = true,
        };
    }

    pub fn primaryStyle(self: ThemeTokens) vaxis.Style {
        return .{
            .fg = self.fg_primary,
            .bg = self.bg_canvas,
        };
    }

    pub fn barStyle(self: ThemeTokens) vaxis.Style {
        return .{
            .fg = self.fg_secondary,
            .bg = self.bg_surface,
        };
    }

    pub fn cardStyle(self: ThemeTokens) vaxis.Style {
        return .{
            .fg = self.fg_primary,
            .bg = self.bg_card,
        };
    }
};

pub fn resolveTheme(requested: ThemeMode, no_color_env: bool) ThemeMode {
    if (no_color_env) return .no_color;
    return requested;
}

/// 标准黑白单色主题 + 代码块/链接/状态语义着色：Dark（#0F0F10）/ Light（#FFFFFF）/ NO_COLOR（0 颜色 SGR 码）。
pub fn themeTokens(mode: ThemeMode) ThemeTokens {
    return switch (mode) {
        .dark => .{
            .mode = .dark,
            .bg_canvas = vaxis.Color.rgbFromUint(0x0F0F10),
            .bg_surface = vaxis.Color.rgbFromUint(0x171719),
            .bg_card = vaxis.Color.rgbFromUint(0x1F1F22),
            .fg_primary = vaxis.Color.rgbFromUint(0xF4F4F5),
            .fg_secondary = vaxis.Color.rgbFromUint(0xA1A1AA),
            .fg_muted = vaxis.Color.rgbFromUint(0x71717A),
            .accent = vaxis.Color.rgbFromUint(0xFFFFFF),
            .code_keyword = vaxis.Color.rgbFromUint(0xC084FC),
            .code_string = vaxis.Color.rgbFromUint(0x86EFAC),
            .code_number = vaxis.Color.rgbFromUint(0xFCD34D),
            .link = vaxis.Color.rgbFromUint(0x60A5FA),
            .ok = vaxis.Color.rgbFromUint(0x4ADE80),
            .warn = vaxis.Color.rgbFromUint(0xFBBF24),
            .err = vaxis.Color.rgbFromUint(0xF87171),
            .border = vaxis.Color.rgbFromUint(0x2E2E33),
            .selection_bg = vaxis.Color.rgbFromUint(0x2B2B31),
        },
        .light => .{
            .mode = .light,
            .bg_canvas = vaxis.Color.rgbFromUint(0xFFFFFF),
            .bg_surface = vaxis.Color.rgbFromUint(0xF4F4F5),
            .bg_card = vaxis.Color.rgbFromUint(0xEBECEF),
            .fg_primary = vaxis.Color.rgbFromUint(0x111113),
            .fg_secondary = vaxis.Color.rgbFromUint(0x52525B),
            .fg_muted = vaxis.Color.rgbFromUint(0x71717A),
            .accent = vaxis.Color.rgbFromUint(0x09090B),
            .code_keyword = vaxis.Color.rgbFromUint(0x7C3AED),
            .code_string = vaxis.Color.rgbFromUint(0x15803D),
            .code_number = vaxis.Color.rgbFromUint(0xB45309),
            .link = vaxis.Color.rgbFromUint(0x2563EB),
            .ok = vaxis.Color.rgbFromUint(0x16A34A),
            .warn = vaxis.Color.rgbFromUint(0xD97706),
            .err = vaxis.Color.rgbFromUint(0xDC2626),
            .border = vaxis.Color.rgbFromUint(0xD4D4D8),
            .selection_bg = vaxis.Color.rgbFromUint(0xDCDCE1),
        },
        .no_color => .{
            .mode = .no_color,
            .bg_canvas = .default,
            .bg_surface = .default,
            .bg_card = .default,
            .fg_primary = .default,
            .fg_secondary = .default,
            .fg_muted = .default,
            .accent = .default,
            .code_keyword = .default,
            .code_string = .default,
            .code_number = .default,
            .link = .default,
            .ok = .default,
            .warn = .default,
            .err = .default,
            .border = .default,
            .selection_bg = .default,
        },
    };
}

/// 列表视口跟随光标：严格夹紧 (selected, scroll_offset)，支持等高项与变高（展开/CJK折行）项。
pub const ListViewport = struct {
    selected: usize = 0,
    scroll_offset: usize = 0,
    total_items: usize = 0,

    pub fn ensureVisible(self: *ListViewport, visible_rows: usize) void {
        if (self.total_items == 0) {
            self.selected = 0;
            self.scroll_offset = 0;
            return;
        }
        if (self.selected >= self.total_items) {
            self.selected = self.total_items - 1;
        }
        if (visible_rows == 0) return;

        if (self.selected < self.scroll_offset) {
            self.scroll_offset = self.selected;
        } else if (self.selected >= self.scroll_offset + visible_rows) {
            self.scroll_offset = self.selected + 1 - visible_rows;
        }

        if (self.total_items <= visible_rows) {
            self.scroll_offset = 0;
        } else if (self.scroll_offset > self.total_items - visible_rows) {
            self.scroll_offset = self.total_items - visible_rows;
        }
    }

    /// 按实际渲染单元格行数（item_heights[i]）夹紧视口，适应展开尾行与 CJK 折行。
    pub fn ensureVisibleWeighted(self: *ListViewport, item_heights: []const usize, visible_rows: usize) void {
        self.total_items = item_heights.len;
        if (self.total_items == 0) {
            self.selected = 0;
            self.scroll_offset = 0;
            return;
        }
        if (self.selected >= self.total_items) {
            self.selected = self.total_items - 1;
        }
        if (visible_rows == 0) return;

        if (self.selected < self.scroll_offset) {
            self.scroll_offset = self.selected;
            return;
        }

        // 确保从 scroll_offset 到 selected（含）的总单元格行数不超过 visible_rows
        while (self.scroll_offset < self.selected) {
            var rows: usize = 0;
            var i = self.scroll_offset;
            while (i <= self.selected) : (i += 1) {
                rows += @max(@as(usize, 1), item_heights[i]);
            }
            if (rows <= visible_rows) break;
            self.scroll_offset += 1;
        }
    }

    pub fn moveUp(self: *ListViewport, visible_rows: usize) void {
        if (self.selected > 0) self.selected -= 1;
        self.ensureVisible(visible_rows);
    }

    pub fn moveDown(self: *ListViewport, visible_rows: usize) void {
        if (self.total_items > 0 and self.selected + 1 < self.total_items) {
            self.selected += 1;
        }
        self.ensureVisible(visible_rows);
    }

    pub fn moveUpWrap(self: *ListViewport, visible_rows: usize) void {
        if (self.total_items == 0) {
            self.selected = 0;
            self.scroll_offset = 0;
            return;
        }
        if (self.selected > 0) {
            self.selected -= 1;
        } else {
            self.selected = self.total_items - 1;
        }
        self.ensureVisible(visible_rows);
    }

    pub fn moveDownWrap(self: *ListViewport, visible_rows: usize) void {
        if (self.total_items == 0) {
            self.selected = 0;
            self.scroll_offset = 0;
            return;
        }
        if (self.selected + 1 < self.total_items) {
            self.selected += 1;
        } else {
            self.selected = 0;
        }
        self.ensureVisible(visible_rows);
    }

    pub fn scrollBy(self: *ListViewport, delta: isize, visible_rows: usize) void {
        if (self.total_items <= visible_rows) {
            self.scroll_offset = 0;
            return;
        }
        const max_off = self.total_items - visible_rows;
        if (delta < 0) {
            const dec: usize = @intCast(-delta);
            self.scroll_offset = if (self.scroll_offset > dec) self.scroll_offset - dec else 0;
        } else {
            const inc: usize = @intCast(delta);
            self.scroll_offset = @min(max_off, self.scroll_offset + inc);
        }
    }
};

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

fn isInlineWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

fn kindFromFlags(f: InlineStyleFlags) InlineSpanKind {
    if (f.code) return .code;
    if (f.bold and f.italic) return .bold_italic;
    if (f.bold) return .bold;
    if (f.italic) return .italic;
    if (f.strike) return .strike;
    return .plain;
}

fn findClosingDelimSkippingCode(text: []const u8, start: usize, delim: []const u8) ?usize {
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

fn findClosingItalicStar(text: []const u8, start: usize) ?usize {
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

fn findClosingItalicUnderscore(text: []const u8, start: usize) ?usize {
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

/// 单遍+递归嵌套内联 Markdown 解析器（支持 `*这是\`test\`*`、`**加粗 `代码`***` 等组合样式与反斜杠转义）。
/// 切片直接借用 `text`；调用方仅需释放返回切片本身。未闭合分隔符安全回退。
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

/// 将已解析的 InlineSpan 序列按展示列宽折行，跨越软折行时保持各段落原有样式不变。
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

pub fn codepointDisplayWidth(cp: u21) usize {
    if (cp < 0x20 or cp == 0x7F) return 0;
    if ((cp >= 0x0300 and cp <= 0x036F) or (cp >= 0x200B and cp <= 0x200F) or (cp >= 0xFE00 and cp <= 0xFE0F)) return 0;
    if ((cp >= 0x1100 and cp <= 0x115F) or
        (cp >= 0x2E80 and cp <= 0x9FFF) or
        (cp >= 0xAC00 and cp <= 0xD7AF) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE6F) or
        (cp >= 0xFF01 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        cp >= 0x1F300)
    {
        return 2;
    }
    return 1;
}

pub fn utf8DisplayWidth(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            cols += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > s.len) {
            cols += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + seq_len]) catch {
            cols += 1;
            i += 1;
            continue;
        };
        cols += codepointDisplayWidth(cp);
        i += seq_len;
    }
    return cols;
}

/// 按终端展示列宽（CJK 宽字符 = 2 列）软换行；返回切片借用 `text`，仅释放外层数组。
pub fn wrapTextToWidth(alloc: std.mem.Allocator, text: []const u8, max_cols: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);

    if (text.len == 0 or max_cols == 0) {
        try out.append(alloc, text);
        return out.toOwnedSlice(alloc);
    }

    var line_start: usize = 0;
    var line_cols: usize = 0;
    var last_space_end: ?usize = null;
    var last_space_start: ?usize = null;

    var i: usize = 0;
    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const next_i = @min(text.len, i + seq_len);
        const cp: u21 = if (next_i - i == seq_len)
            (std.unicode.utf8Decode(text[i..next_i]) catch text[i])
        else
            text[i];
        const w = codepointDisplayWidth(cp);

        if (line_cols + w > max_cols and i > line_start) {
            if (last_space_start) |sp_start| {
                if (sp_start > line_start) {
                    try out.append(alloc, text[line_start..sp_start]);
                    line_start = last_space_end.?;
                    last_space_start = null;
                    last_space_end = null;
                    line_cols = utf8DisplayWidth(text[line_start..i]);
                    if (line_cols + w > max_cols and i > line_start) {
                        try out.append(alloc, text[line_start..i]);
                        line_start = i;
                        line_cols = w;
                    } else {
                        line_cols += w;
                    }
                    i = next_i;
                    continue;
                }
            }
            try out.append(alloc, text[line_start..i]);
            line_start = i;
            line_cols = w;
            last_space_start = null;
            last_space_end = null;
            i = next_i;
            continue;
        }

        if (text[i] == ' ') {
            last_space_start = i;
            last_space_end = next_i;
        }
        line_cols += w;
        i = next_i;
    }

    if (line_start <= text.len) {
        try out.append(alloc, text[line_start..]);
    }
    return out.toOwnedSlice(alloc);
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

    pub fn langSlice(self: *const RenderedLine) []const u8 {
        return self.fence_lang[0..self.fence_lang_len];
    }

    pub fn callIdSlice(self: *const RenderedLine) []const u8 {
        return self.call_id[0..self.call_id_len];
    }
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

/// 零外部依赖流式增量 Markdown 状态机：逐行追踪 fence_lang、标题、列表缩进、call_id 匹配与思考块计时/Token。
pub const MarkdownStreamState = struct {
    in_code_fence: bool = false,
    fence_lang: [32]u8 = @splat(0),
    fence_lang_len: usize = 0,
    in_thinking: bool = false,
    turn_count: usize = 0,
    content_generation: u64 = 0,
    committed_generation: u64 = 0,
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
        }
        self.lines.deinit(alloc);
        self.thinking_segments.deinit(alloc);
    }

    pub fn reset(self: *MarkdownStreamState, alloc: std.mem.Allocator) void {
        self.line_buf.clearRetainingCapacity();
        for (self.lines.items) |ln| {
            alloc.free(ln.text);
            if (ln.tool_target.len > 0) alloc.free(ln.tool_target);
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
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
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
        }
        self.lines.shrinkRetainingCapacity(line_mark);
        const think_mark = @min(self.attempt_thinking_mark, self.thinking_segments.items.len);
        self.thinking_segments.shrinkRetainingCapacity(think_mark);
        self.active_thinking_seg = null;
        self.line_buf.clearRetainingCapacity();
        self.in_code_fence = false;
        self.fence_lang_len = 0;
        self.in_thinking = false;
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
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
        if (self.activeThinkingElapsedMs() != null) return true;
        for (self.lines.items) |ln| {
            if (ln.kind == .tool_running) return true;
        }
        return false;
    }

    pub fn freezeActiveThinking(self: *MarkdownStreamState) void {
        if (self.active_thinking_seg) |idx| {
            if (idx < self.thinking_segments.items.len) {
                const seg = &self.thinking_segments.items[idx];
                if (seg.end_ms == null) {
                    seg.end_ms = @max(seg.start_ms, self.currentMs());
                }
            }
            self.active_thinking_seg = null;
            self.content_generation +%= 1;
            self.committed_generation +%= 1;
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

    pub const tool_preview_max_lines: usize = 8;

    fn copyCallId(dst: *[64]u8, call_id: []const u8) u8 {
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
        };
        item.call_id_len = copyCallId(&item.call_id, call_id);
        try self.lines.append(alloc, item);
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
        if (matched_idx) |mi| {
            self.lines.items[mi].kind = end_kind;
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
        }

        if (content.len > 0) {
            const clean = try sanitizeTerminalText(alloc, content);
            defer alloc.free(clean);

            var shown: usize = 0;
            var extra: usize = 0;
            var it = std.mem.splitScalar(u8, clean, '\n');
            while (it.next()) |raw_ln| {
                const tr = std.mem.trim(u8, raw_ln, " \t\r");
                if (tr.len == 0) continue;
                if (shown < tool_preview_max_lines) {
                    const out_txt = try alloc.dupe(u8, tr);
                    errdefer alloc.free(out_txt);
                    try self.lines.insert(alloc, insert_idx, .{ .kind = .tool_output, .text = out_txt });
                    insert_idx += 1;
                    shown += 1;
                } else {
                    extra += 1;
                }
            }
            if (extra > 0) {
                const more = try alloc.print("… (+{d} more lines)", .{extra});
                errdefer alloc.free(more);
                try self.lines.insert(alloc, insert_idx, .{ .kind = .tool_output, .text = more });
            }
        }
        self.content_generation +%= 1;
        self.committed_generation +%= 1;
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
        }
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

    fn feedRaw(self: *MarkdownStreamState, alloc: std.mem.Allocator, chunk: []const u8) !void {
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

    fn commitLine(self: *MarkdownStreamState, alloc: std.mem.Allocator) !void {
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

/// 单遍无分配代码行词法着色器（关键字/字符串/注释/数字），供代码块渲染零延迟使用。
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

pub const SlashDomain = enum {
    model_runtime,
    session_lifecycle,
    inspect_security,
    ext_utility,
};

pub const SlashCommandId = enum {
    model,
    thinking,
    permissions,
    config,
    theme,
    new,
    resume_cmd,
    fork,
    compact,
    context,
    jobs,
    status,
    reload,
    copy,
    help,
    quit,
};

pub const SlashCommandSpec = struct {
    id: SlashCommandId,
    name: []const u8,
    alias: ?[]const u8 = null,
    args_hint: []const u8 = "",
    domain: SlashDomain,
    summary: []const u8,
};

/// 16 个已实现内置斜杠命令（严格对齐 § 3.12 四域结构，无空壳条目）。
pub const BUILTIN_SLASH_COMMANDS = [_]SlashCommandSpec{
    // 模型与运行态 (5)
    .{ .id = .model, .name = "model", .args_hint = "<alias>", .domain = .model_runtime, .summary = "Switch active model profile" },
    .{ .id = .thinking, .name = "thinking", .alias = "effort", .args_hint = "<off|low|medium|high|xhigh>", .domain = .model_runtime, .summary = "Set reasoning effort level" },
    .{ .id = .permissions, .name = "permissions", .args_hint = "<ask|auto|full-access>", .domain = .model_runtime, .summary = "Switch permission mode (ask/auto/full-access)" },
    .{ .id = .config, .name = "config", .alias = "settings", .args_hint = "[set|explain]", .domain = .model_runtime, .summary = "Open 5-tab config & policy panel" },
    .{ .id = .theme, .name = "theme", .args_hint = "[dark|light]", .domain = .model_runtime, .summary = "Switch TUI dark/light theme" },
    // 会话生命周期 (4)
    .{ .id = .new, .name = "new", .alias = "clear", .domain = .session_lifecycle, .summary = "Start a fresh session" },
    .{ .id = .resume_cmd, .name = "resume", .args_hint = "[title]", .domain = .session_lifecycle, .summary = "Resume an existing WAL session" },
    .{ .id = .fork, .name = "fork", .alias = "rewind", .args_hint = "[turn]", .domain = .session_lifecycle, .summary = "Fork/rewind branch_generation" },
    .{ .id = .compact, .name = "compact", .args_hint = "[focus]", .domain = .session_lifecycle, .summary = "Run 9-section iterative compaction" },
    // 检查与状态 (3)
    .{ .id = .context, .name = "context", .domain = .inspect_security, .summary = "Inspect 256K window, cache% & L0-L4" },
    .{ .id = .jobs, .name = "jobs", .domain = .inspect_security, .summary = "Inspect/kill -pgid background jobs" },
    .{ .id = .status, .name = "status", .domain = .inspect_security, .summary = "Open read-only status panel" },
    // 扩展与实用 (4)
    .{ .id = .reload, .name = "reload", .domain = .ext_utility, .summary = "Rescan skills and append <skills_delta>" },
    .{ .id = .copy, .name = "copy", .domain = .ext_utility, .summary = "Copy latest response via OSC 52" },
    .{ .id = .help, .name = "help", .alias = "hotkeys", .domain = .ext_utility, .summary = "Show shortcuts & Tier 1 CLI overview" },
    .{ .id = .quit, .name = "quit", .alias = "exit", .domain = .ext_utility, .summary = "Cleanly exit and restore TTY" },
};

pub const ParsedSlashCommand = struct {
    spec: SlashCommandSpec,
    args: []const u8, // borrowed from input
};

pub fn resolveSlashCommand(input: []const u8) ?ParsedSlashCommand {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return null;
    const body = trimmed[1..];
    var split_idx: usize = body.len;
    for (body, 0..) |c, i| {
        if (c == ' ' or c == '\t') {
            split_idx = i;
            break;
        }
    }
    const cmd_name = body[0..split_idx];
    const args = std.mem.trim(u8, body[split_idx..], " \t");

    for (BUILTIN_SLASH_COMMANDS) |spec| {
        if (std.mem.eql(u8, spec.name, cmd_name)) {
            return .{ .spec = spec, .args = args };
        }
        if (spec.alias) |al| {
            if (std.mem.eql(u8, al, cmd_name)) {
                return .{ .spec = spec, .args = args };
            }
        }
    }
    return null;
}

pub fn filterSlashCommands(prefix_query: []const u8, out: []SlashCommandSpec) usize {
    const q = std.mem.trimStart(u8, prefix_query, "/");
    var n: usize = 0;
    for (BUILTIN_SLASH_COMMANDS) |spec| {
        if (n >= out.len) break;
        if (q.len == 0 or
            std.mem.indexOf(u8, spec.name, q) != null or
            (spec.alias != null and std.mem.indexOf(u8, spec.alias.?, q) != null))
        {
            out[n] = spec;
            n += 1;
        }
    }
    return n;
}

pub const TokenSpan = struct {
    start: usize,
    end: usize,
};

pub const DeleteDir = enum {
    backspace,
    delete,
};

/// 统一 `@<skill|file>` 原子整块删除判定（无 `/skill:` 前缀）：
/// 补全关闭时，在 `@token` 末尾（含尾随 1 空格）或内部按 Backspace，或在起点/内部按 Delete，返回整块删除范围。
pub fn findAtomicAtTokenSpan(text: []const u8, cursor: usize, dir: DeleteDir) ?TokenSpan {
    if (text.len == 0 or cursor > text.len) return null;

    var i: usize = 0;
    while (i < text.len) {
        const at_boundary = (i == 0) or isWhitespace(text[i - 1]);
        if (at_boundary and text[i] == '@') {
            var end = i + 1;
            while (end < text.len and !isWhitespace(text[end])) : (end += 1) {}
            // 仅把长度 >= 2 的完整 `@<name>` 视为原子令牌（裸 `@` 保持逐字编辑）
            if (end > i + 1) {
                const end_with_space = if (end < text.len and text[end] == ' ') end + 1 else end;
                switch (dir) {
                    .backspace => {
                        if (cursor > i and cursor <= end) {
                            return .{ .start = i, .end = end };
                        }
                        if (cursor == end_with_space and end_with_space > end) {
                            return .{ .start = i, .end = end_with_space };
                        }
                    },
                    .delete => {
                        if (cursor >= i and cursor < end) {
                            return .{ .start = i, .end = end_with_space };
                        }
                    },
                }
            }
            i = end;
            continue;
        }
        i += 1;
    }
    return null;
}

pub fn prevUtf8Boundary(bytes: []const u8, pos: usize) usize {
    if (pos == 0 or bytes.len == 0) return 0;
    var i: usize = @min(pos, bytes.len) - 1;
    while (i > 0 and (bytes[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

pub fn nextUtf8Boundary(bytes: []const u8, pos: usize) usize {
    if (pos >= bytes.len) return bytes.len;
    const len = std.unicode.utf8ByteSequenceLength(bytes[pos]) catch 1;
    return @min(bytes.len, pos + len);
}

/// 在输入框上执行删除：补全关闭时优先按 `@<skill|file>` 原子整块删除，否则按完整 UTF-8 码点退格/删除。
pub fn deleteComposerAtCursor(buf: *std.ArrayList(u8), cursor: *usize, dir: DeleteDir, popup_open: bool) bool {
    if (!popup_open) {
        if (findAtomicAtTokenSpan(buf.items, cursor.*, dir)) |span| {
            const count = span.end - span.start;
            const tail = buf.items.len - span.end;
            if (tail > 0) {
                std.mem.copyForwards(u8, buf.items[span.start .. span.start + tail], buf.items[span.end..]);
            }
            buf.items.len -= count;
            cursor.* = span.start;
            return true;
        }
    }
    switch (dir) {
        .backspace => {
            if (cursor.* == 0 or buf.items.len == 0) return false;
            const prev = prevUtf8Boundary(buf.items, cursor.*);
            const remove_len = cursor.* - prev;
            const tail = buf.items.len - cursor.*;
            if (tail > 0) {
                std.mem.copyForwards(u8, buf.items[prev .. prev + tail], buf.items[cursor.*..]);
            }
            buf.items.len -= remove_len;
            cursor.* = prev;
            return true;
        },
        .delete => {
            if (cursor.* >= buf.items.len) return false;
            const next = nextUtf8Boundary(buf.items, cursor.*);
            const remove_len = next - cursor.*;
            const tail = buf.items.len - next;
            if (tail > 0) {
                std.mem.copyForwards(u8, buf.items[cursor.* .. cursor.* + tail], buf.items[next..]);
            }
            buf.items.len -= remove_len;
            return true;
        },
    }
}

pub const AtCandidateKind = enum {
    skill,
    file,
};

pub const AtCandidate = struct {
    kind: AtCandidateKind,
    name: []const u8,
    description: []const u8 = "",
};

pub const ActiveAtQuery = struct {
    token_start: usize,
    query: []const u8,
};

/// 检测光标是否正处于 `@<query>` 引用令牌内部（要求 `@` 前为起首或空白/分隔符且中间无空白）。
pub fn findActiveAtQuery(text: []const u8, cursor: usize) ?ActiveAtQuery {
    const pos = @min(cursor, text.len);
    if (pos == 0) return null;

    var i = pos;
    while (i > 0) {
        const ch = text[i - 1];
        if (isWhitespace(ch)) return null;
        if (ch == '@') {
            const at_idx = i - 1;
            const at_boundary = (at_idx == 0) or
                isWhitespace(text[at_idx - 1]) or
                text[at_idx - 1] == '(' or
                text[at_idx - 1] == '[' or
                text[at_idx - 1] == '"' or
                text[at_idx - 1] == '\'';
            if (!at_boundary) return null;
            return .{
                .token_start = at_idx,
                .query = text[at_idx + 1 .. pos],
            };
        }
        i -= 1;
    }
    return null;
}

fn containsCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn startsWithCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

fn matchesFuzzySubsequence(haystack: []const u8, needle: []const u8) bool {
    var ni: usize = 0;
    for (haystack) |hc| {
        if (ni >= needle.len) break;
        if (std.ascii.toLower(hc) == std.ascii.toLower(needle[ni])) ni += 1;
    }
    return ni == needle.len;
}

/// 过滤并排序 `@` 补全候选（前缀匹配 > 子串匹配 > 有序模糊匹配）。
pub fn filterAtCandidates(candidates: []const AtCandidate, query: []const u8, out: []usize) usize {
    var count: usize = 0;
    if (query.len == 0) {
        for (candidates, 0..) |_, idx| {
            if (count >= out.len) break;
            out[count] = idx;
            count += 1;
        }
        return count;
    }

    for (candidates, 0..) |cand, idx| {
        if (count >= out.len) return count;
        if (startsWithCaseInsensitive(cand.name, query)) {
            out[count] = idx;
            count += 1;
        }
    }
    for (candidates, 0..) |cand, idx| {
        if (count >= out.len) return count;
        if (!startsWithCaseInsensitive(cand.name, query) and containsCaseInsensitive(cand.name, query)) {
            out[count] = idx;
            count += 1;
        }
    }
    for (candidates, 0..) |cand, idx| {
        if (count >= out.len) return count;
        if (!containsCaseInsensitive(cand.name, query) and matchesFuzzySubsequence(cand.name, query)) {
            out[count] = idx;
            count += 1;
        }
    }
    return count;
}

/// 将选中的 `@<name>` 补全写入编辑器（追加尾随空格以配合原子删除）。
pub fn applyAtCandidate(
    alloc: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    cursor: *usize,
    query: ActiveAtQuery,
    name: []const u8,
) !void {
    const cur = @min(cursor.*, buf.items.len);
    const rep = try alloc.print("@{s} ", .{name});
    defer alloc.free(rep);
    try buf.replaceRange(alloc, query.token_start, cur - query.token_start, rep);
    cursor.* = query.token_start + rep.len;
}

pub const QueueItemMode = enum {
    follow_up,
    steer,
    cancel,

    pub fn next(self: QueueItemMode) QueueItemMode {
        return switch (self) {
            .follow_up => .steer,
            .steer => .cancel,
            .cancel => .follow_up,
        };
    }

    pub fn badge(self: QueueItemMode) []const u8 {
        return switch (self) {
            .follow_up => "↳ follow_up",
            .steer => "⚡ steer",
            .cancel => "✕ cancel",
        };
    }
};

pub const QueueItem = struct {
    text: []u8, // owned by RunningQueue
    mode: QueueItemMode = .follow_up,
};

pub const QueueActionResult = union(enum) {
    none,
    edit_in_composer: []u8, // owned_transfer
    cancelled,
};

/// 三态待发送队列（follow_up / steer / cancel），支持 ↑/Ctrl+Q 聚焦、Tab 切三态、Enter 拉回编辑或确认移除。
pub const RunningQueue = struct {
    items: std.ArrayList(QueueItem) = .empty,
    viewport: ListViewport = .{},
    focused: bool = false,
    default_mode: QueueItemMode = .follow_up,

    pub fn deinit(self: *RunningQueue, alloc: std.mem.Allocator) void {
        for (self.items.items) |it| alloc.free(it.text);
        self.items.deinit(alloc);
    }

    pub fn enqueue(self: *RunningQueue, alloc: std.mem.Allocator, text: []const u8, mode_opt: ?QueueItemMode) !void {
        const copy = try alloc.dupe(u8, text);
        errdefer alloc.free(copy);
        try self.items.append(alloc, .{
            .text = copy,
            .mode = mode_opt orelse self.default_mode,
        });
        self.viewport.total_items = self.items.items.len;
        self.viewport.ensureVisible(4);
    }

    pub fn cycleSelectedMode(self: *RunningQueue) ?QueueItemMode {
        if (self.items.items.len == 0) return null;
        self.viewport.total_items = self.items.items.len;
        self.viewport.ensureVisible(4);
        const it = &self.items.items[self.viewport.selected];
        it.mode = it.mode.next();
        return it.mode;
    }

    /// Enter 操作：follow_up/steer 拉回主输入框编辑，cancel 直接确认移除。
    pub fn activateSelected(self: *RunningQueue, alloc: std.mem.Allocator) QueueActionResult {
        if (self.items.items.len == 0) return .none;
        self.viewport.total_items = self.items.items.len;
        self.viewport.ensureVisible(4);
        const removed = self.items.orderedRemove(self.viewport.selected);
        self.viewport.total_items = self.items.items.len;
        self.viewport.ensureVisible(4);
        if (self.items.items.len == 0) self.focused = false;

        if (removed.mode == .cancel) {
            alloc.free(removed.text);
            return .cancelled;
        }
        return .{ .edit_in_composer = removed.text };
    }

    /// 取出下一条可发送条目（自动跳过并清理 cancel 项）。
    pub fn popNextSendable(self: *RunningQueue, alloc: std.mem.Allocator) ?QueueItem {
        while (self.items.items.len > 0) {
            const head = self.items.orderedRemove(0);
            self.viewport.total_items = self.items.items.len;
            self.viewport.ensureVisible(4);
            if (head.mode == .cancel) {
                alloc.free(head.text);
                continue;
            }
            return head;
        }
        return null;
    }
};

pub const DataPanelTab = enum(u8) {
    config = 0,
    context = 1,
    jobs = 2,
    status = 3,
    help = 4,

    pub fn label(self: DataPanelTab) []const u8 {
        return switch (self) {
            .config => "config",
            .context => "context",
            .jobs => "jobs",
            .status => "status",
            .help => "help",
        };
    }

    pub fn isReadOnly(self: DataPanelTab) bool {
        return switch (self) {
            .context, .status, .help => true,
            .config, .jobs => false,
        };
    }
};

pub const ConfigEditOutcome = enum {
    updated,
    theme_changed,
    policy_locked,
};

pub const ConfigGroup = enum {
    provider,
    model,
    appearance,
    safety,

    pub fn label(self: ConfigGroup) []const u8 {
        return switch (self) {
            .provider => "Provider",
            .model => "Model",
            .appearance => "Appearance",
            .safety => "Safety",
        };
    }
};

pub const ConfigFieldId = enum(usize) {
    provider_base_url = 0,
    provider_api_key = 1,
    model = 2,
    effort = 3,
    theme = 4,
    view = 5,
    shimmer = 6,
    running_queue_mode = 7,
    permission_mode = 8,

    pub const count = @typeInfo(ConfigFieldId).@"enum".field_names.len;

    pub fn idx(self: ConfigFieldId) usize {
        return @backingInt(self);
    }

    pub fn fromIdx(i: usize) ?ConfigFieldId {
        if (i >= count) return null;
        return @fromBackingInt(@intCast(i));
    }

    pub fn group(self: ConfigFieldId) ConfigGroup {
        return switch (self) {
            .provider_base_url, .provider_api_key => .provider,
            .model, .effort => .model,
            .theme, .view, .shimmer, .running_queue_mode => .appearance,
            .permission_mode => .safety,
        };
    }

    pub fn displayLabel(self: ConfigFieldId) []const u8 {
        return switch (self) {
            .provider_base_url => "base_url",
            .provider_api_key => "api_key",
            .model => "active model",
            .effort => "reasoning effort",
            .theme => "theme",
            .view => "view",
            .shimmer => "shimmer",
            .running_queue_mode => "queue mode",
            .permission_mode => "permissions",
        };
    }
};

pub const ConfigField = struct {
    key: []const u8,
    locked: bool,
    editable_text: bool = false,
    masked: bool = false,
    source: []const u8,
    options: []const []const u8,
    selected_opt: usize = 0,

    pub fn value(self: ConfigField) []const u8 {
        return self.options[self.selected_opt];
    }
};

/// 固定高度零抖动命令数据专显面板（Tab 切 config/context/jobs/status/help，←/→ 编辑 /config）。
pub const DataPanelState = struct {
    const tab_count = @typeInfo(DataPanelTab).@"enum".field_names.len;
    const panel_fixed_height: u16 = 18;
    const panel_chrome_rows: u16 = 6;

    open: bool = false,
    tab: DataPanelTab = .config,
    fixed_height: u16 = panel_fixed_height,
    config_vp: ListViewport = .{ .total_items = ConfigFieldId.count },
    jobs_vp: ListViewport = .{},
    readonly_vp: ListViewport = .{},
    status_slot_buf: [128]u8 = @splat(0),
    status_slot_len: usize = 0,
    config_fields: [ConfigFieldId.count]ConfigField = defaultConfigFields(),

    pub fn init() DataPanelState {
        var s = DataPanelState{};
        s.setStatusSlot("↑/↓ sel · ←/→ chg · Enter edit · r refresh");
        return s;
    }

    pub fn fieldPtr(self: *DataPanelState, id: ConfigFieldId) *ConfigField {
        return &self.config_fields[id.idx()];
    }

    pub fn field(self: *const DataPanelState, id: ConfigFieldId) ConfigField {
        return self.config_fields[id.idx()];
    }

    pub fn openTab(self: *DataPanelState, tab: DataPanelTab) void {
        self.open = true;
        self.tab = tab;
        self.readonly_vp.scroll_offset = 0;
        self.setStatusSlot(switch (tab) {
            .config => "↑/↓ sel · ←/→ chg · Enter edit · r refresh",
            .jobs => "↑/↓ select · x kill -pgid · r refresh",
            .context, .status, .help => "↑/↓ scroll",
        });
    }

    pub fn nextTab(self: *DataPanelState) void {
        const next_idx = (@backingInt(self.tab) + 1) % tab_count;
        self.openTab(@fromBackingInt(@intCast(next_idx)));
    }

    pub fn prevTab(self: *DataPanelState) void {
        const prev_idx = (@backingInt(self.tab) + tab_count - 1) % tab_count;
        self.openTab(@fromBackingInt(@intCast(prev_idx)));
    }

    pub fn rendersSelectionCursor(self: *const DataPanelState) bool {
        return !self.tab.isReadOnly();
    }

    pub fn bodyRows(self: *const DataPanelState) usize {
        return if (self.fixed_height > panel_chrome_rows) self.fixed_height - panel_chrome_rows else 1;
    }

    pub fn editSelectedConfig(self: *DataPanelState, delta: i8) ConfigEditOutcome {
        self.config_vp.total_items = self.config_fields.len;
        self.config_vp.ensureVisible(self.bodyRows());
        const selected_field = &self.config_fields[self.config_vp.selected];
        if (selected_field.locked) {
            self.setStatusSlot("-32003 Policy locked: field cannot be modified interactively");
            return .policy_locked;
        }
        const n = selected_field.options.len;
        if (delta > 0) {
            selected_field.selected_opt = (selected_field.selected_opt + 1) % n;
        } else if (delta < 0) {
            selected_field.selected_opt = (selected_field.selected_opt + n - 1) % n;
        }
        self.setStatusSlot("Config updated (live preview)");
        if (std.mem.eql(u8, selected_field.key, "tui.theme")) return .theme_changed;
        return .updated;
    }

    pub fn currentTheme(self: *const DataPanelState) ThemeMode {
        return if (std.mem.eql(u8, self.field(.theme).value(), "light")) .light else .dark;
    }

    pub fn currentModel(self: *const DataPanelState) []const u8 {
        return self.field(.model).value();
    }

    pub fn currentEffort(self: *const DataPanelState) []const u8 {
        return self.field(.effort).value();
    }

    pub fn currentPerm(self: *const DataPanelState) []const u8 {
        return self.field(.permission_mode).value();
    }

    pub fn statusSlot(self: *const DataPanelState) []const u8 {
        return self.status_slot_buf[0..self.status_slot_len];
    }

    pub fn setStatusSlot(self: *DataPanelState, msg: []const u8) void {
        const len = @min(msg.len, self.status_slot_buf.len);
        @memcpy(self.status_slot_buf[0..len], msg[0..len]);
        self.status_slot_len = len;
    }
};

/// 净化任意入屏文本：剥离 ESC 注入序列（CSI/OSC/控制符），保留可打印字符与合法换行/制表。
/// owned_transfer: 返回切片由调用方在 alloc 上释放。
pub fn sanitizeTerminalText(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < input.len) {
        const b = input[i];
        if (b == 0x1b) {
            i += 1;
            if (i < input.len) {
                if (input[i] == '[') {
                    // Skip CSI sequence until final byte 0x40..0x7E
                    i += 1;
                    while (i < input.len and (input[i] < 0x40 or input[i] > 0x7E)) : (i += 1) {}
                    if (i < input.len) i += 1;
                } else if (input[i] == ']') {
                    // Skip OSC sequence until BEL (0x07) or ST (ESC \)
                    i += 1;
                    while (i < input.len) {
                        if (input[i] == 0x07) {
                            i += 1;
                            break;
                        }
                        if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '\\') {
                            i += 2;
                            break;
                        }
                        i += 1;
                    }
                } else {
                    i += 1;
                }
            }
            continue;
        }
        if (b < 0x20 and b != '\n' and b != '\t') {
            i += 1;
            continue;
        }
        if (b == 0x7f) {
            i += 1;
            continue;
        }
        try out.append(alloc, b);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

pub fn run(l0: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map, client: *serve.Client) !void {
    return runWithPrompt(l0, io, env_map, client, null);
}

pub fn runWithPrompt(
    l0: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    client: *serve.Client,
    initial_prompt: ?[]const u8,
) !void {
    const no_color = env_map.get("NO_COLOR") != null;

    var tty_buf: [8192]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buf);
    defer tty.deinit();

    // 退出时无条件恢复终端默认光标形状（DECSCUSR 0）
    defer {
        tty.writer().writeAll("\x1b[0 q") catch {};
        tty.writer().flush() catch {};
    }

    var vx = try vaxis.init(io, l0, env_map, .{
        .kitty_keyboard_flags = .{
            .disambiguate = true,
            .report_events = false,
            .report_alternate_keys = false,
            .report_all_as_ctl_seqs = false,
            .report_text = false,
        },
        .system_clipboard_allocator = l0,
    });
    defer vx.deinit(l0, tty.writer());

    var loop: vaxis.Loop(AppEvent) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    vx.setBracketedPaste(tty.writer(), true) catch {};
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    // 统一使用分号 SGR truecolor (\x1b[38;2;R;G;Bm)，消除不同终端对冒号分隔解析差异导致的背景错乱
    vx.sgr = .legacy;
    vx.setMouseMode(tty.writer(), true) catch {};
    if (tty.getWinsize()) |ws| {
        vx.resize(l0, tty.writer(), ws) catch {};
    } else |_| {}
    // 输入框采用硬件闪烁粗方块光标（DECSCUSR 1）
    try tty.writer().writeAll("\x1b[1 q");
    try tty.writer().flush();

    var state = TuiAppState.init(no_color);
    state.io_opt = io;
    state.md.io_opt = io;
    state.stream_pacing_enabled = true;
    loadLocalTimezone(l0, io, env_map, &state);
    {
        var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().realPath(io, &ws_buf)) |rp_n| {
            const abs_ws = ws_buf[0..rp_n];
            state.setWorkspaceName(std.fs.path.basename(abs_ws));
            state.setWorkspaceAbs(abs_ws);
        } else |_| {}
    }
    defer state.deinit(l0);

    _ = try client.request("initialize", "{}");
    _ = try client.request("session/subscribe", "{\"from_seq\":0}");
    state.req_config_get = client.request("config/get", "{}") catch null;
    state.req_provider_get = client.request("provider/get", "{}") catch null;
    state.req_models_list = client.request("models/list", "{}") catch null;
    state.req_models_refresh = client.request("models/refresh", "{}") catch null;
    state.req_sessions_list = client.request("session/list", "{}") catch null;
    state.req_ext_list = client.request("ext/list", "{}") catch null;
    state.req_workspace_files = client.request("workspace/files", "{\"limit\":256}") catch null;
    if (initial_prompt) |p| {
        if (p.len > 0) {
            try sendPromptRpc(l0, client, p, &state);
        }
    }

    var reader_stop: std.atomic.Value(bool) = .init(false);
    var ticker_stop: std.atomic.Value(bool) = .init(false);
    var group: std.Io.Group = .init;
    try group.concurrent(io, rpcReaderTask, .{ client, &loop, &reader_stop });
    try group.concurrent(io, frameTickerTask, .{ io, &loop, &ticker_stop, &state.ticker_active, &state.tick_pending });
    defer {
        ticker_stop.store(true, .release);
        reader_stop.store(true, .release);
        _ = client.request("session/close", "{}") catch {};
        group.await(io) catch {};
        while (loop.tryEvent() catch null) |pending_ev| {
            switch (pending_ev) {
                .rpc_msg => |msg| client.freeMessage(msg),
                .paste => |txt| l0.free(txt),
                else => {},
            }
        }
    }

    try renderFrame(l0, &vx, tty.writer(), &state);
    var last_render_ns: i96 = std.Io.Timestamp.now(io, .awake).nanoseconds;

    while (!state.should_quit) {
        const first_ev = loop.nextEvent() catch break;
        state.immediate_render_needed = (first_ev != .rpc_msg and first_ev != .shimmer_tick);
        state.paced_dirty = false;
        try dispatchAppEvent(l0, &vx, tty.writer(), client, &state, first_ev);

        var drained: usize = 0;
        while (!state.should_quit and drained < Layout.batch_drain_max_events) : (drained += 1) {
            const next_ev = (loop.tryEvent() catch null) orelse break;
            if (next_ev != .rpc_msg and next_ev != .shimmer_tick) state.immediate_render_needed = true;
            try dispatchAppEvent(l0, &vx, tty.writer(), client, &state, next_ev);
        }
        if (state.mouse_enabled != state.applied_mouse_enabled) {
            vx.setMouseMode(tty.writer(), state.mouse_enabled) catch {};
            state.applied_mouse_enabled = state.mouse_enabled;
            state.immediate_render_needed = true;
        }
        if (state.needs_full_refresh) {
            vx.queueRefresh();
            state.needs_full_refresh = false;
            state.immediate_render_needed = true;
        }
        const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
        const frame_due = (now_ns - last_render_ns) >= Layout.frame_interval_ns;
        if (state.paced_dirty and !state.immediate_render_needed and frame_due and state.pacer.hasPending()) {
            if (try state.pacer.stepDrain(l0, &state.md)) {
                state.immediate_render_needed = true;
            }
        }
        if (state.immediate_render_needed or (state.paced_dirty and frame_due)) {
            try renderFrame(l0, &vx, tty.writer(), &state);
            last_render_ns = now_ns;
            state.immediate_render_needed = false;
            state.paced_dirty = false;
        }
        state.ticker_active.store(state.pacer.hasPending() or state.shimmer_active.load(.acquire), .release);
    }
}

pub const TuiBenchMetrics = struct {
    turns: usize,
    fold_mode: TurnFoldMode,
    samples: usize,
    visual_rows: usize,
    wall_p50_ns: u64,
    wall_p95_ns: u64,
    wall_p99_ns: u64,
    cpu_p50_ns: u64,
    cpu_p95_ns: u64,
    cpu_p99_ns: u64,
    peak_frame_bytes: usize,
    frame_allocs: usize,
    peak_cache_bytes: usize = 0,
    cold_wall_ns: u64 = 0,
    hot_hit_p50_ns: u64 = 0,
    cache_hits: usize = 0,
    cache_misses: usize = 0,
};

/// 80x24 真实 Vaxis 帧渲染微基准（覆盖 Markdown、折叠轮次、吸顶提示与双 Arena 统计）。
pub fn benchmarkRenderFrames(
    io: std.Io,
    gpa: std.mem.Allocator,
    turns: usize,
    fold_mode: TurnFoldMode,
    sample_iters: usize,
) !TuiBenchMetrics {
    const samples = @max(@as(usize, 1), sample_iters);
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    state.turn_fold = fold_mode;
    state.detail_level = .compact;
    var client = serve.Client.connectFd(gpa, io, -1);

    for (0..turns) |ti| {
        var ubuf: [48]u8 = undefined;
        const umsg = try std.fmt.bufPrint(&ubuf, "Inspect module #{d} implementation details", .{ti + 1});
        try state.md.appendUserMessage(gpa, umsg);
        try state.md.feedThinking(gpa, "checking dependencies and memory lifetimes\n");
        try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"c1\",\"name\":\"bash\"}}");
        try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"c1\",\"name\":\"bash\",\"is_error\":false,\"content\":\"L1\\nL2\\nL3\\nL4\\n\"}}");
        try state.md.feedText(
            gpa,
            "## Summary\nParagraph with **bold** and `inline` spans.\n```zig\nconst x = 42;\n```\n| K | V |\n| - | - |\n| a | b |\n",
        );
    }
    try state.md.flushPending(gpa);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    vx.sgr = .legacy;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    defer vx.deinit(gpa, &out.writer);
    try vx.resize(gpa, &out.writer, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    const wall_samples = try gpa.alloc(u64, samples);
    defer gpa.free(wall_samples);
    const cpu_samples = try gpa.alloc(u64, samples);
    defer gpa.free(cpu_samples);

    const warmup: usize = 3;
    var peak_frame_bytes: usize = 0;
    var frame_allocs: usize = 0;
    var cold_wall_ns: u64 = 0;

    for (0..warmup + samples) |iter| {
        out.clearRetainingCapacity();
        var frame_arena: std.heap.ArenaAllocator = .init(gpa);
        defer frame_arena.deinit();
        var fa_counter = mem_mod.CountingAllocator.init(frame_arena.allocator());

        const w0 = std.Io.Clock.awake.now(io);
        const c0 = std.Io.Clock.cpu_thread.now(io);
        try renderFrameWithArena(gpa, fa_counter.allocator(), &vx, &out.writer, &state);
        const c1 = std.Io.Clock.cpu_thread.now(io);
        const w1 = std.Io.Clock.awake.now(io);

        if (iter == 0) {
            const wd0 = w1.nanoseconds - w0.nanoseconds;
            cold_wall_ns = if (wd0 > 0) @intCast(wd0) else 0;
        }
        if (iter >= warmup) {
            const idx = iter - warmup;
            const wd = w1.nanoseconds - w0.nanoseconds;
            const cd = c1.nanoseconds - c0.nanoseconds;
            wall_samples[idx] = if (wd > 0) @intCast(wd) else 0;
            cpu_samples[idx] = if (cd > 0) @intCast(cd) else 0;
            peak_frame_bytes = @max(peak_frame_bytes, fa_counter.bytes_allocated);
            frame_allocs = @max(frame_allocs, fa_counter.alloc_calls);
        }
    }

    std.mem.sort(u64, wall_samples, {}, std.sort.asc(u64));
    std.mem.sort(u64, cpu_samples, {}, std.sort.asc(u64));
    const wall_p50 = wall_samples[@min(samples - 1, (samples * 50) / 100)];

    return .{
        .turns = turns,
        .fold_mode = fold_mode,
        .samples = samples,
        .visual_rows = state.timeline_vp.total_items,
        .wall_p50_ns = wall_p50,
        .wall_p95_ns = wall_samples[@min(samples - 1, (samples * 95) / 100)],
        .wall_p99_ns = wall_samples[@min(samples - 1, (samples * 99) / 100)],
        .cpu_p50_ns = cpu_samples[@min(samples - 1, (samples * 50) / 100)],
        .cpu_p95_ns = cpu_samples[@min(samples - 1, (samples * 95) / 100)],
        .cpu_p99_ns = cpu_samples[@min(samples - 1, (samples * 99) / 100)],
        .peak_frame_bytes = peak_frame_bytes,
        .frame_allocs = frame_allocs,
        .peak_cache_bytes = state.row_cache.last_build_bytes,
        .cold_wall_ns = cold_wall_ns,
        .hot_hit_p50_ns = wall_p50,
        .cache_hits = state.row_cache.hits,
        .cache_misses = state.row_cache.misses,
    };
}

// ════════════════ § 2 内部布局渲染、事件处理与单元测试 ════════════════

const AppEvent = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste_start,
    paste_end,
    paste: []const u8,
    rpc_msg: serve.RpcMessage,
    rpc_eof,
    shimmer_tick,
};

const VisualRowKind = enum {
    blank,
    folded_turn,
    user_message,
    activity_summary,
    thinking_header,
    thinking_line,
    tool_header,
    tool_output,
    heading,
    code_open,
    code_line,
    code_close,
    blockquote,
    list_item,
    hr,
    table_sep,
    table_cells,
    paragraph,
};

const DetectedLink = struct {
    byte_start: usize,
    byte_end: usize,
    uri: []const u8,
};

const LinkHit = struct {
    col_start: u16 = 0,
    col_end: u16 = 0,
    uri_buf: [512]u8 = @splat(0),
    uri_len: usize = 0,

    fn uriSlice(self: *const LinkHit) []const u8 {
        return self.uri_buf[0..self.uri_len];
    }
};

const VisibleRowHit = struct {
    fold_key: ?u64 = null,
    fold_is_folded: bool = false,
    link_count: u8 = 0,
    links: [4]LinkHit = @splat(.{}),

    fn clear(self: *VisibleRowHit) void {
        self.fold_key = null;
        self.fold_is_folded = false;
        self.link_count = 0;
    }

    fn addLink(self: *VisibleRowHit, col_start: u16, col_end: u16, uri: []const u8) void {
        if (uri.len == 0 or col_end <= col_start or self.link_count >= self.links.len) return;
        var slot = &self.links[self.link_count];
        slot.col_start = col_start;
        slot.col_end = col_end;
        const n = @min(uri.len, slot.uri_buf.len);
        @memcpy(slot.uri_buf[0..n], uri[0..n]);
        slot.uri_len = n;
        self.link_count += 1;
    }

    fn linkAt(self: *const VisibleRowHit, col: u16) ?[]const u8 {
        var i: usize = 0;
        while (i < self.link_count) : (i += 1) {
            const lk = &self.links[i];
            if (col >= lk.col_start and col < lk.col_end) {
                return lk.uriSlice();
            }
        }
        return null;
    }
};

const TrackedJobInfo = struct {
    id: u64,
    pgid: i64,
    running: bool,
    exit_code: i32,
    elapsed_ms: u64,
    label: []u8,
    command: []u8,
};

const SessionInfo = struct {
    id: []u8,
    path: []u8,
    title: []u8,
    turns: usize,
    updated_sec: i64,
    is_current: bool,
};

const SlashArgContext = struct {
    cmd_id: SlashCommandId,
    cmd_name: []const u8,
    query: []const u8,
};

const SlashArgOption = struct {
    value: []const u8,
    label: []const u8,
    detail: []const u8,
    right_meta: []const u8 = "",
    is_active: bool = false,
};

const VisualRow = struct {
    vkind: VisualRowKind,
    turn_num: usize = 0,
    level: u8 = 0,
    is_active: bool = false,
    fold_key: ?u64 = null,
    fold_is_folded: bool = false,
    prefix: []const u8 = "",
    text: []const u8 = "",
    spans: []const InlineSpan = &.{},
    code_tokens: []const CodeToken = &.{},
    links: []const DetectedLink = &.{},
};

const TurnVisualMeta = struct {
    first_row: usize = 0,
    has_rows: bool = false,
    prompt_snippet: []const u8 = "",
};

const VisualRowCacheKey = struct {
    committed_generation: u64 = std.math.maxInt(u64),
    card_w: u16 = 0,
    body_text_w: usize = 0,
    detail_level: DetailLevel = .compact,
    turn_fold: TurnFoldMode = .auto,
    activity_group: ActivityGroupMode = .collapse,
    fold_override_gen: u64 = 0,
    active_thinking_tenth: ?u64 = null,
    has_pending_thinking: bool = false,
    valid: bool = false,

    fn matches(a: VisualRowCacheKey, b: VisualRowCacheKey) bool {
        if (!a.valid or !b.valid) return false;
        return a.committed_generation == b.committed_generation and
            a.card_w == b.card_w and
            a.body_text_w == b.body_text_w and
            a.detail_level == b.detail_level and
            a.turn_fold == b.turn_fold and
            a.activity_group == b.activity_group and
            a.fold_override_gen == b.fold_override_gen and
            a.active_thinking_tenth == b.active_thinking_tenth and
            a.has_pending_thinking == b.has_pending_thinking;
    }
};

const VisualRowCache = struct {
    arena: ?std.heap.ArenaAllocator = null,
    key: VisualRowCacheKey = .{},
    rows: []const VisualRow = &.{},
    turn_meta: []const TurnVisualMeta = &.{},
    total_turns: usize = 0,
    last_turn_folded: bool = false,
    has_active_shimmer: bool = false,
    last_build_bytes: usize = 0,
    hits: usize = 0,
    misses: usize = 0,

    // Incremental intra-line tail cache (avoids rebuilding past turns per streamed character)
    tail_arena: ?std.heap.ArenaAllocator = null,
    tail_rows: []const VisualRow = &.{},
    tail_generation: u64 = std.math.maxInt(u64),
    tail_body_w: usize = 0,
    tail_card_w: u16 = 0,
    tail_valid: bool = false,

    fn invalidate(self: *VisualRowCache) void {
        self.key.valid = false;
        self.tail_valid = false;
    }

    fn deinit(self: *VisualRowCache) void {
        if (self.arena) |*ar| {
            ar.deinit();
            self.arena = null;
        }
        if (self.tail_arena) |*tar| {
            tar.deinit();
            self.tail_arena = null;
        }
        self.rows = &.{};
        self.turn_meta = &.{};
        self.tail_rows = &.{};
        self.key.valid = false;
        self.tail_valid = false;
    }
};

/// Smooth 60 FPS UTF-8 stream pacer: drains irregular SSE/RPC bursts into even frame slices.
const StreamPacer = struct {
    text_buf: std.ArrayList(u8) = .empty,
    text_head: usize = 0,
    think_buf: std.ArrayList(u8) = .empty,
    think_head: usize = 0,

    fn deinit(self: *StreamPacer, alloc: std.mem.Allocator) void {
        self.text_buf.deinit(alloc);
        self.think_buf.deinit(alloc);
    }

    fn clearRetainingCapacity(self: *StreamPacer) void {
        self.text_buf.clearRetainingCapacity();
        self.text_head = 0;
        self.think_buf.clearRetainingCapacity();
        self.think_head = 0;
    }

    fn hasPending(self: *const StreamPacer) bool {
        return self.think_head < self.think_buf.items.len or self.text_head < self.text_buf.items.len;
    }

    fn enqueueThinking(self: *StreamPacer, alloc: std.mem.Allocator, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        try self.think_buf.appendSlice(alloc, chunk);
    }

    fn enqueueText(self: *StreamPacer, alloc: std.mem.Allocator, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        try self.text_buf.appendSlice(alloc, chunk);
    }

    fn nextUtf8Slice(buf: []const u8, head: *usize) []const u8 {
        if (head.* >= buf.len) return "";
        const rem = buf.len - head.*;
        const target = @min(rem, @max(@as(usize, 4), (rem + 2) / 3));
        var end = head.* + target;
        while (end < buf.len and (buf[end] & 0xC0) == 0x80) : (end += 1) {}
        const slice = buf[head.*..end];
        head.* = end;
        return slice;
    }

    fn stepDrain(self: *StreamPacer, alloc: std.mem.Allocator, md: *MarkdownStreamState) !bool {
        if (self.think_head < self.think_buf.items.len) {
            const s = nextUtf8Slice(self.think_buf.items, &self.think_head);
            var wrote = false;
            if (s.len > 0) {
                try md.feedThinking(alloc, s);
                wrote = true;
            }
            if (self.think_head >= self.think_buf.items.len) {
                self.think_buf.clearRetainingCapacity();
                self.think_head = 0;
            }
            return wrote;
        }
        if (self.text_head < self.text_buf.items.len) {
            const s = nextUtf8Slice(self.text_buf.items, &self.text_head);
            var wrote = false;
            if (s.len > 0) {
                try md.feedText(alloc, s);
                wrote = true;
            }
            if (self.text_head >= self.text_buf.items.len) {
                self.text_buf.clearRetainingCapacity();
                self.text_head = 0;
            }
            return wrote;
        }
        return false;
    }

    fn flushAll(self: *StreamPacer, alloc: std.mem.Allocator, md: *MarkdownStreamState) !void {
        if (self.think_head < self.think_buf.items.len) {
            try md.feedThinking(alloc, self.think_buf.items[self.think_head..]);
        }
        self.think_buf.clearRetainingCapacity();
        self.think_head = 0;
        if (self.text_head < self.text_buf.items.len) {
            try md.feedText(alloc, self.text_buf.items[self.text_head..]);
        }
        self.text_buf.clearRetainingCapacity();
        self.text_head = 0;
    }
};

const Layout = struct {
    const min_width: u16 = 20;
    const min_height: u16 = 4;
    const top_bar_rows: u16 = 0;
    const bottom_bar_rows: u16 = 1;
    const composer_rows: u16 = 1;
    const composer_max_rows: u16 = 5;
    const composer_bottom_gap: u16 = 1;
    const composer_top_gap: u16 = 1;
    const composer_pad_y: u16 = 1;
    const composer_pad_min_height: u16 = 12;
    const composer_gap_min_height: u16 = 10;
    const normal_tool_preview_lines: usize = 3;
    const auto_fold_keep_recent_turns: usize = 2;
    const chrome_rows: u16 = top_bar_rows + composer_rows + bottom_bar_rows;
    const composer_margin_x: u16 = 2;
    const min_margin_width: u16 = 10;
    const composer_prompt: []const u8 = " > ";
    const composer_cont_prompt: []const u8 = " · ";
    const composer_prompt_cols: usize = 3;
    const timeline_col_offset: u16 = 2;
    const panel_min_screen_height: u16 = 6;
    const panel_height: u16 = DataPanelState.panel_fixed_height;
    const panel_border_rows: u16 = 2;
    const slash_popup_max_rows: usize = 6;
    const slash_popup_min_screen_height: u16 = 6;
    const at_popup_max_rows: usize = 6;
    const at_popup_candidates_cap: usize = 512;
    const prompt_history_max: usize = 64;
    const batch_drain_max_events: usize = 64;
    const frame_interval_ns: i96 = 16 * std.time.ns_per_ms;
    const frame_tick_ms: i64 = 16;
    const idle_tick_ms: i64 = 64;
    const shimmer_tick_divisor: u8 = 7;
    const max_code_tokens_per_line: usize = 128;
    const max_inline_spans_per_line: usize = 64;
    const queue_visible_rows: usize = 4;
    const fallback_page_rows: usize = 10;
    const page_scroll_step: isize = 5;
    const mouse_scroll_step: isize = 3;
};

const Telemetry = struct {
    const default_context_window: u32 = 262_144;
    const default_max_output_tokens: u32 = 32_768;
    const fallback_model_ctx: u32 = 128_000;
    const fallback_model_out: u32 = 16_384;
    const live_tps_min_ms: i64 = 50;
    const bytes_per_token: usize = 4;
};

const Unicode = struct {
    const ascii_space: u21 = 0x20;
    const ascii_del: u21 = 0x7F;
    const kitty_pua_start: u21 = 0xE000;
    const kitty_pua_end: u21 = 0xF8FF;
    const max_scalar: u21 = 0x10FFFF;
};

const DefaultStrings = struct {
    const model: []const u8 = "qwen-35b";
    const base_url: []const u8 = "http://127.0.0.1:8083/v1";
    const redacted_key: []const u8 = "sk-***REDACTED***";
    const unset_key: []const u8 = "(not set)";
};

const DiscoveredModelInfo = struct {
    id: []u8,
    context_window: u32,
    max_output_tokens: u32,
    supports_vision: bool,
    supports_reasoning: bool,
    discovered: bool,
};

const PendingApproval = struct {
    approval_id: u64,
    is_escalation: bool = false,
    tool_name_buf: [64]u8 = @splat(0),
    tool_name_len: usize = 0,
    args_buf: [256]u8 = @splat(0),
    args_len: usize = 0,
    reason_buf: [128]u8 = @splat(0),
    reason_len: usize = 0,
    selected_opt: u8 = 0, // 0=allow_once, 1=allow_session, 2=deny, 3=deny_with_note
    deny_note_active: bool = false,
    deny_note_buf: [160]u8 = @splat(0),
    deny_note_len: usize = 0,

    fn init(id: u64, name: []const u8, args_summary: []const u8, is_escalation: bool, reason: []const u8) PendingApproval {
        var pa: PendingApproval = .{
            .approval_id = id,
            .is_escalation = is_escalation,
        };
        const tn = @min(name.len, pa.tool_name_buf.len);
        @memcpy(pa.tool_name_buf[0..tn], name[0..tn]);
        pa.tool_name_len = tn;
        const an = @min(args_summary.len, pa.args_buf.len);
        @memcpy(pa.args_buf[0..an], args_summary[0..an]);
        pa.args_len = an;
        const rn = @min(reason.len, pa.reason_buf.len);
        @memcpy(pa.reason_buf[0..rn], reason[0..rn]);
        pa.reason_len = rn;
        return pa;
    }

    fn fromTool(id: u64, name: []const u8) PendingApproval {
        return init(id, name, "", false, "");
    }

    fn toolName(self: *const PendingApproval) []const u8 {
        return self.tool_name_buf[0..self.tool_name_len];
    }

    fn argsSummary(self: *const PendingApproval) []const u8 {
        return self.args_buf[0..self.args_len];
    }

    fn reasonSlice(self: *const PendingApproval) []const u8 {
        return self.reason_buf[0..self.reason_len];
    }

    fn denyNote(self: *const PendingApproval) []const u8 {
        return self.deny_note_buf[0..self.deny_note_len];
    }
};

const PendingQuestion = struct {
    question_id_buf: [32]u8 = @splat(0),
    question_id_len: usize = 0,
    question_buf: [512]u8 = @splat(0),
    question_len: usize = 0,
    options: std.ArrayList([]u8) = .empty,
    multi_select: bool = false,
    selected_idx: usize = 0,
    checked_mask: u32 = 0,
    other_active: bool = false,
    other_buf: [256]u8 = @splat(0),
    other_len: usize = 0,

    fn deinit(self: *PendingQuestion, alloc: std.mem.Allocator) void {
        for (self.options.items) |opt| alloc.free(opt);
        self.options.deinit(alloc);
    }

    fn questionId(self: *const PendingQuestion) []const u8 {
        return self.question_id_buf[0..self.question_id_len];
    }

    fn questionText(self: *const PendingQuestion) []const u8 {
        return self.question_buf[0..self.question_len];
    }

    fn otherText(self: *const PendingQuestion) []const u8 {
        return self.other_buf[0..self.other_len];
    }
};

const TuiAppState = struct {
    no_color: bool,
    theme_mode: ThemeMode,
    panel: DataPanelState,
    queue: RunningQueue = .{},
    md: MarkdownStreamState = .init(),
    composer: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    timeline_vp: ListViewport = .{},
    last_body_rows: usize = Layout.fallback_page_rows,
    slash_popup_vp: ListViewport = .{},
    slash_popup_dismissed: bool = false,
    slash_arg_vp: ListViewport = .{},
    slash_arg_dismissed: bool = false,
    at_candidates: std.ArrayList(AtCandidate) = .empty,
    at_popup_vp: ListViewport = .{},
    at_popup_dismissed: bool = false,
    pending_approval: ?PendingApproval = null,
    pending_question: ?PendingQuestion = null,
    history: std.ArrayList([]u8) = .empty,
    history_idx: ?usize = null,
    history_draft: std.ArrayList(u8) = .empty,
    auto_scroll: bool = true,
    is_running: bool = false,
    view_mode: ViewMode = .compact,
    detail_level: DetailLevel = .compact,
    turn_fold: TurnFoldMode = .auto,
    activity_group: ActivityGroupMode = .collapse,
    fold_overrides: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    fold_override_gen: u64 = 0,
    shimmer_enabled: bool = true,
    shimmer_phase: u32 = 0,
    branch_generation: u32 = 0,
    trusted: bool = false,
    ctx_pct: u32 = 0,
    kv_pct: u32 = 0,
    tok_per_sec: u32 = 0,
    prompt_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    shimmer_active: std.atomic.Value(bool) = .init(false),
    ticker_active: std.atomic.Value(bool) = .init(false),
    tick_pending: std.atomic.Value(bool) = .init(false),
    shimmer_tick_div: u8 = 0,
    stream_pacing_enabled: bool = false,
    paced_dirty: bool = false,
    immediate_render_needed: bool = true,
    pacer: StreamPacer = .{},
    row_cache: VisualRowCache = .{},
    visible_hits: [128]VisibleRowHit = @splat(.{}),
    visible_hit_top_y: u16 = 0,
    visible_hit_rows: usize = 0,
    visible_body_x0: u16 = 0,
    visible_body_x1: u16 = 0,
    hover_pointer: bool = false,
    last_opened_uri_buf: [256]u8 = @splat(0),
    last_opened_uri_len: usize = 0,
    suppress_system_open_for_test: bool = false,
    io_opt: ?std.Io = null,
    local_tz: ?std.Tz = null,
    local_tz_fixed_offset: ?i32 = null,
    turn_start_ms: i64 = 0,
    stream_bytes: usize = 0,
    in_paste: bool = false,
    notice_buf: [96]u8 = @splat(0),
    notice_len: usize = 0,
    esc_count: u8 = 0,
    ctrl_c_armed: bool = false,
    should_quit: bool = false,
    needs_full_refresh: bool = false,
    mouse_enabled: bool = true,
    applied_mouse_enabled: bool = true,
    workspace_name_buf: [64]u8 = @splat(0),
    workspace_name_len: usize = 0,
    workspace_abs_buf: [std.fs.max_path_bytes]u8 = @splat(0),
    workspace_abs_len: usize = 0,

    // Live provider & model discovery state (updated via RPC)
    models: std.ArrayList(DiscoveredModelInfo) = .empty,
    jobs: std.ArrayList(TrackedJobInfo) = .empty,
    sessions: std.ArrayList(SessionInfo) = .empty,
    selected_model_idx: usize = 0,
    active_model_buf: [128]u8 = @splat(0),
    active_model_len: usize = 0,
    base_url_buf: [256]u8 = @splat(0),
    base_url_len: usize = 0,
    has_api_key: bool = false,
    active_context_window: u32 = Telemetry.default_context_window,
    active_max_output_tokens: u32 = Telemetry.default_max_output_tokens,
    active_supports_vision: bool = true,
    active_supports_reasoning: bool = true,
    caps_buf: [96]u8 = @splat(0),
    caps_len: usize = 0,

    // Inline editor inside Config panel (for provider.base_url / provider.api_key)
    inline_edit_active: bool = false,
    inline_edit_field: ?ConfigFieldId = null,
    inline_edit_buf: std.ArrayList(u8) = .empty,

    // Outbound JSON-RPC correlation IDs
    req_config_get: ?u64 = null,
    req_config_set: ?u64 = null,
    req_provider_get: ?u64 = null,
    req_provider_set: ?u64 = null,
    req_models_list: ?u64 = null,
    req_models_refresh: ?u64 = null,
    req_model_select: ?u64 = null,
    req_ext_list: ?u64 = null,
    req_ext_reload: ?u64 = null,
    req_workspace_files: ?u64 = null,
    req_approval_resolve: ?u64 = null,
    req_question_respond: ?u64 = null,
    req_jobs_list: ?u64 = null,
    req_jobs_kill: ?u64 = null,
    req_sessions_list: ?u64 = null,
    req_session_resume: ?u64 = null,
    req_turn_send: ?u64 = null,

    fn init(no_color: bool) TuiAppState {
        const panel = DataPanelState.init();
        var s: TuiAppState = .{
            .no_color = no_color,
            .theme_mode = resolveTheme(panel.currentTheme(), no_color),
            .panel = panel,
        };
        s.setActiveModelBuf(DefaultStrings.model);
        s.setBaseUrlBuf(DefaultStrings.base_url);
        s.refreshCapsSummary();
        return s;
    }

    fn deinit(self: *TuiAppState, alloc: std.mem.Allocator) void {
        if (self.local_tz) |*tz| tz.deinit();
        if (self.pending_question) |*pq| pq.deinit(alloc);
        self.clearSessions(alloc);
        self.sessions.deinit(alloc);
        self.clearJobs(alloc);
        self.jobs.deinit(alloc);
        self.fold_overrides.deinit(alloc);
        self.clearModels(alloc);
        self.models.deinit(alloc);
        self.clearAtCandidates(alloc);
        self.at_candidates.deinit(alloc);
        for (self.history.items) |h| alloc.free(h);
        self.history.deinit(alloc);
        self.history_draft.deinit(alloc);
        if (self.inline_edit_buf.items.len > 0) @memset(self.inline_edit_buf.items, 0);
        self.inline_edit_buf.deinit(alloc);
        self.queue.deinit(alloc);
        self.pacer.deinit(alloc);
        self.row_cache.deinit();
        self.md.deinit(alloc);
        self.composer.deinit(alloc);
    }

    fn clearJobs(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.jobs.items) |j| {
            alloc.free(j.label);
            alloc.free(j.command);
        }
        self.jobs.clearRetainingCapacity();
    }

    fn clearSessions(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.sessions.items) |s| {
            alloc.free(s.id);
            alloc.free(s.path);
            alloc.free(s.title);
        }
        self.sessions.clearRetainingCapacity();
    }

    fn setWorkspaceAbs(self: *TuiAppState, path: []const u8) void {
        const clean = std.mem.trimEnd(u8, path, "/");
        const src = if (clean.len > 0) clean else if (path.len > 0) "/" else "";
        const n = @min(src.len, self.workspace_abs_buf.len);
        @memcpy(self.workspace_abs_buf[0..n], src[0..n]);
        self.workspace_abs_len = n;
    }

    fn workspaceAbs(self: *const TuiAppState) []const u8 {
        return self.workspace_abs_buf[0..self.workspace_abs_len];
    }

    fn setLastOpenedUri(self: *TuiAppState, uri: []const u8) void {
        const n = @min(uri.len, self.last_opened_uri_buf.len);
        @memcpy(self.last_opened_uri_buf[0..n], uri[0..n]);
        self.last_opened_uri_len = n;
    }

    fn lastOpenedUri(self: *const TuiAppState) []const u8 {
        return self.last_opened_uri_buf[0..self.last_opened_uri_len];
    }

    fn clearFoldOverrides(self: *TuiAppState) void {
        if (self.fold_overrides.count() > 0) {
            self.fold_overrides.clearRetainingCapacity();
            self.fold_override_gen +%= 1;
        }
    }

    fn toggleFoldOverride(self: *TuiAppState, alloc: std.mem.Allocator, key: u64, current_folded: bool) !void {
        try self.fold_overrides.put(alloc, key, !current_folded);
        self.fold_override_gen +%= 1;
    }

    fn clearAtCandidates(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.at_candidates.items) |c| {
            alloc.free(c.name);
            if (c.description.len > 0) alloc.free(c.description);
        }
        self.at_candidates.clearRetainingCapacity();
    }

    fn replaceAtCandidatesByKind(
        self: *TuiAppState,
        alloc: std.mem.Allocator,
        kind: AtCandidateKind,
        items: []const AtCandidate,
    ) !void {
        // Partition-keep the other kind, rebuild keeping skills before files
        var kept: std.ArrayList(AtCandidate) = .empty;
        errdefer kept.deinit(alloc);
        for (self.at_candidates.items) |c| {
            if (c.kind == kind) {
                alloc.free(c.name);
                if (c.description.len > 0) alloc.free(c.description);
            } else {
                try kept.append(alloc, c);
            }
        }
        self.at_candidates.clearRetainingCapacity();
        if (kind == .skill) {
            for (items) |it| try self.at_candidates.append(alloc, it);
            for (kept.items) |it| try self.at_candidates.append(alloc, it);
        } else {
            for (kept.items) |it| try self.at_candidates.append(alloc, it);
            for (items) |it| try self.at_candidates.append(alloc, it);
        }
        kept.deinit(alloc);
    }

    fn pushHistory(self: *TuiAppState, alloc: std.mem.Allocator, text: []const u8) !void {
        if (text.len == 0) return;
        if (self.history.items.len > 0 and std.mem.eql(u8, self.history.items[self.history.items.len - 1], text)) {
            self.history_idx = null;
            return;
        }
        if (self.history.items.len >= Layout.prompt_history_max) {
            const oldest = self.history.orderedRemove(0);
            alloc.free(oldest);
        }
        try self.history.append(alloc, try alloc.dupe(u8, text));
        self.history_idx = null;
    }

    fn clearModels(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.models.items) |m| alloc.free(m.id);
        self.models.clearRetainingCapacity();
    }

    fn setActiveModelBuf(self: *TuiAppState, id: []const u8) void {
        const len = @min(id.len, self.active_model_buf.len);
        @memcpy(self.active_model_buf[0..len], id[0..len]);
        self.active_model_len = len;
    }

    fn activeModel(self: *const TuiAppState) []const u8 {
        return if (self.active_model_len > 0) self.active_model_buf[0..self.active_model_len] else self.panel.currentModel();
    }

    fn setBaseUrlBuf(self: *TuiAppState, url: []const u8) void {
        const len = @min(url.len, self.base_url_buf.len);
        @memcpy(self.base_url_buf[0..len], url[0..len]);
        self.base_url_len = len;
    }

    fn activeBaseUrl(self: *const TuiAppState) []const u8 {
        return if (self.base_url_len > 0) self.base_url_buf[0..self.base_url_len] else DefaultStrings.base_url;
    }

    fn activeEffortStr(self: *const TuiAppState) []const u8 {
        if (!self.active_supports_reasoning) return "off";
        return self.panel.currentEffort();
    }

    fn refreshCapsSummary(self: *TuiAppState) void {
        const ctx_k = self.active_context_window / 1000;
        const out_k = self.active_max_output_tokens / 1000;
        var w: std.Io.Writer = .fixed(&self.caps_buf);
        w.print("ctx {d}k · out {d}k · vision:{s} · reason:{s}", .{
            ctx_k,
            out_k,
            if (self.active_supports_vision) "on" else "off",
            if (self.active_supports_reasoning) "on" else "off",
        }) catch {};
        self.caps_len = w.end;
    }

    fn capsSummary(self: *const TuiAppState) []const u8 {
        return self.caps_buf[0..self.caps_len];
    }

    fn setEffortIdxByStr(self: *TuiAppState, eff: []const u8) void {
        const ef = self.panel.fieldPtr(.effort);
        for (ef.options, 0..) |opt, idx| {
            if (std.mem.eql(u8, opt, eff)) {
                ef.selected_opt = idx;
                return;
            }
        }
    }

    fn syncSelectionToActiveModel(self: *TuiAppState) void {
        const cur = self.activeModel();
        for (self.models.items, 0..) |m, idx| {
            if (std.mem.eql(u8, m.id, cur)) {
                self.selected_model_idx = idx;
                self.active_context_window = m.context_window;
                self.active_max_output_tokens = m.max_output_tokens;
                self.active_supports_vision = m.supports_vision;
                self.active_supports_reasoning = m.supports_reasoning;
                if (!m.supports_reasoning) self.setEffortIdxByStr("off");
                self.refreshCapsSummary();
                return;
            }
        }
        self.selected_model_idx = 0;
        self.refreshCapsSummary();
    }

    fn setNotice(self: *TuiAppState, msg: []const u8) void {
        const len = @min(msg.len, self.notice_buf.len);
        @memcpy(self.notice_buf[0..len], msg[0..len]);
        self.notice_len = len;
    }

    fn notice(self: *const TuiAppState) []const u8 {
        return self.notice_buf[0..self.notice_len];
    }

    fn setWorkspaceName(self: *TuiAppState, name: []const u8) void {
        const clean = std.mem.trim(u8, name, " \t\r\n");
        const n = @min(clean.len, self.workspace_name_buf.len);
        @memcpy(self.workspace_name_buf[0..n], clean[0..n]);
        self.workspace_name_len = n;
    }

    fn workspaceName(self: *const TuiAppState) []const u8 {
        return if (self.workspace_name_len > 0) self.workspace_name_buf[0..self.workspace_name_len] else "workspace";
    }
};

fn enumOptionNames(comptime E: type) []const []const u8 {
    const names = @typeInfo(E).@"enum".field_names;
    comptime var out: [names.len][]const u8 = undefined;
    inline for (names, 0..) |fname, i| {
        out[i] = fname;
    }
    const final = out;
    return &final;
}

fn defaultConfigFields() [ConfigFieldId.count]ConfigField {
    return .{
        .{ .key = "provider.base_url", .locked = false, .editable_text = true, .source = "provider", .options = &.{DefaultStrings.base_url}, .selected_opt = 0 },
        .{ .key = "provider.api_key", .locked = false, .editable_text = true, .masked = true, .source = "provider", .options = &.{DefaultStrings.unset_key}, .selected_opt = 0 },
        .{ .key = "model", .locked = false, .source = "discovered", .options = &.{ DefaultStrings.model, "qwen-fn", "qwen-27b", "inkling" }, .selected_opt = 0 },
        .{ .key = "effort", .locked = false, .source = "default", .options = &.{ "off", "low", "medium", "high", "xhigh" }, .selected_opt = 4 },
        .{ .key = "tui.theme", .locked = false, .source = "default", .options = &.{ "dark", "light" }, .selected_opt = 0 },
        .{ .key = "tui.view", .locked = false, .source = "default", .options = enumOptionNames(ViewMode), .selected_opt = 0 },
        .{ .key = "tui.shimmer", .locked = false, .source = "default", .options = &.{ "true", "false" }, .selected_opt = 0 },
        .{ .key = "input.running_queue_mode", .locked = false, .source = "default", .options = &.{ "follow_up", "steer" }, .selected_opt = 0 },
        .{ .key = "permission_mode", .locked = false, .source = "default", .options = &.{ "ask", "auto", "full-access" }, .selected_opt = 0 },
    };
}

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn hasStarOutsideCode(slice: []const u8) bool {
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

fn classifyMarkdownLine(raw: []const u8) LineKind {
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

fn isCodeKeyword(word: []const u8) bool {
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

fn isSlashPopupOpen(state: *const TuiAppState) bool {
    if (state.panel.open or state.pending_approval != null or state.pending_question != null or state.queue.focused or state.slash_popup_dismissed) return false;
    if (state.composer.items.len == 0 or state.composer.items[0] != '/') return false;
    return std.mem.indexOfScalar(u8, state.composer.items, ' ') == null;
}

fn findActiveSlashArgContext(composer: []const u8) ?SlashArgContext {
    if (composer.len < 3 or composer[0] != '/') return null;
    const sp = std.mem.indexOfScalar(u8, composer, ' ') orelse return null;
    if (sp <= 1) return null;
    const cmd_prefix = composer[0..sp];
    const parsed = resolveSlashCommand(cmd_prefix) orelse return null;
    switch (parsed.spec.id) {
        .model, .thinking, .permissions, .theme, .resume_cmd => {},
        else => return null,
    }
    const query = std.mem.trimStart(u8, composer[sp + 1 ..], " \t");
    if (std.mem.indexOfScalar(u8, query, '\n') != null) return null;
    return .{
        .cmd_id = parsed.spec.id,
        .cmd_name = parsed.spec.name,
        .query = query,
    };
}

fn isSlashArgPopupOpen(state: *const TuiAppState) bool {
    if (state.panel.open or state.pending_approval != null or state.pending_question != null or state.queue.focused or state.slash_arg_dismissed) return false;
    return findActiveSlashArgContext(state.composer.items) != null;
}

fn slashCmdHasArgPicker(id: SlashCommandId) bool {
    return switch (id) {
        .model, .thinking, .permissions, .theme, .resume_cmd => true,
        else => false,
    };
}

fn collectSlashArgOptions(
    alloc: std.mem.Allocator,
    state: *const TuiAppState,
    ctx: SlashArgContext,
) ![]const SlashArgOption {
    var out: std.ArrayList(SlashArgOption) = .empty;
    switch (ctx.cmd_id) {
        .model => {
            if (state.models.items.len > 0) {
                for (state.models.items) |m| {
                    if (ctx.query.len > 0 and std.mem.indexOf(u8, m.id, ctx.query) == null) continue;
                    const detail = try alloc.print("ctx {d}k · out {d}k", .{ m.context_window / 1000, m.max_output_tokens / 1000 });
                    try out.append(alloc, .{
                        .value = m.id,
                        .label = m.id,
                        .detail = detail,
                        .is_active = std.mem.eql(u8, m.id, state.activeModel()),
                    });
                }
            } else {
                const mf = state.panel.field(.model);
                for (mf.options) |opt| {
                    if (ctx.query.len > 0 and std.mem.indexOf(u8, opt, ctx.query) == null) continue;
                    try out.append(alloc, .{
                        .value = opt,
                        .label = opt,
                        .detail = "profile",
                        .is_active = std.mem.eql(u8, opt, state.activeModel()),
                    });
                }
            }
            if (ctx.query.len == 0 or std.mem.indexOf(u8, "refresh", ctx.query) != null) {
                try out.append(alloc, .{
                    .value = "refresh",
                    .label = "refresh",
                    .detail = "Reload models from provider /v1/models",
                    .is_active = false,
                });
            }
        },
        .thinking => {
            const cur = state.activeEffortStr();
            const levels = [_]struct { name: []const u8, desc: []const u8 }{
                .{ .name = "off", .desc = "Disable extended reasoning" },
                .{ .name = "low", .desc = "Fast lightweight reasoning" },
                .{ .name = "medium", .desc = "Balanced reasoning budget" },
                .{ .name = "high", .desc = "Deep step-by-step reasoning" },
                .{ .name = "xhigh", .desc = "Maximum reasoning budget" },
            };
            for (levels) |lv| {
                if (ctx.query.len > 0 and std.mem.indexOf(u8, lv.name, ctx.query) == null) continue;
                try out.append(alloc, .{
                    .value = lv.name,
                    .label = lv.name,
                    .detail = lv.desc,
                    .is_active = std.mem.eql(u8, lv.name, cur),
                });
            }
        },
        .permissions => {
            const cur = state.panel.currentPerm();
            const perms = [_]struct { name: []const u8, desc: []const u8 }{
                .{ .name = "ask", .desc = "Read-only allowed; writes/bash require approval" },
                .{ .name = "auto", .desc = "Workspace writes/bash allowed; outside prompts" },
                .{ .name = "full-access", .desc = "Allow all except deny rules & hooks" },
            };
            for (perms) |pm| {
                if (ctx.query.len > 0 and std.mem.indexOf(u8, pm.name, ctx.query) == null) continue;
                try out.append(alloc, .{
                    .value = pm.name,
                    .label = pm.name,
                    .detail = pm.desc,
                    .is_active = std.mem.eql(u8, pm.name, cur),
                });
            }
        },
        .theme => {
            const cur = @tagName(state.panel.currentTheme());
            const themes = [_]struct { name: []const u8, desc: []const u8 }{
                .{ .name = "dark", .desc = "Standard black monochrome + code/link highlights" },
                .{ .name = "light", .desc = "Standard white monochrome + code/link highlights" },
            };
            for (themes) |th| {
                if (ctx.query.len > 0 and std.mem.indexOf(u8, th.name, ctx.query) == null) continue;
                try out.append(alloc, .{
                    .value = th.name,
                    .label = th.name,
                    .detail = th.desc,
                    .is_active = std.mem.eql(u8, th.name, cur),
                });
            }
        },
        .resume_cmd => {
            const tz_ptr: ?*const std.Tz = if (state.local_tz) |*tz| tz else null;
            for (state.sessions.items) |s| {
                if (ctx.query.len > 0 and
                    std.mem.indexOf(u8, s.title, ctx.query) == null and
                    std.mem.indexOf(u8, s.id, ctx.query) == null)
                {
                    continue;
                }
                var ts_buf: [32]u8 = undefined;
                const ts_str = formatEpochLocal(&ts_buf, s.updated_sec, tz_ptr, state.local_tz_fixed_offset);
                const ts_dup = try alloc.dupe(u8, ts_str);
                try out.append(alloc, .{
                    .value = s.id,
                    .label = s.title,
                    .detail = "",
                    .right_meta = ts_dup,
                    .is_active = s.is_current,
                });
            }
        },
        else => {},
    }
    return out.items;
}

fn sendSessionsListRpc(client: *serve.Client, state: *TuiAppState) void {
    state.req_sessions_list = client.request("session/list", "{}") catch null;
}

fn sendSessionResumeRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, session_id: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"session_id\":");
    try std.json.Stringify.encodeJsonString(session_id, .{}, &w.writer);
    try w.writer.writeByte('}');
    state.req_session_resume = client.request("session/resume", w.written()) catch null;
}

fn applySessionsListPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    state.clearSessions(l0);
    const arr_val = obj.get("sessions") orelse return;
    if (arr_val != .array) return;
    for (arr_val.array.items) |item| {
        if (item != .object) continue;
        const so = item.object;
        const id = if (so.get("id")) |v| if (v == .string) v.string else continue else continue;
        const path = if (so.get("path")) |v| if (v == .string) v.string else "" else "";
        const title = if (so.get("title")) |v| if (v == .string) v.string else "(untitled)" else "(untitled)";
        const turns: usize = if (so.get("turns")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
        const upd: i64 = if (so.get("updated_sec")) |v| if (v == .integer) v.integer else 0 else 0;
        const is_cur: bool = if (so.get("is_current")) |v| if (v == .bool) v.bool else false else false;

        const id_dup = try l0.dupe(u8, id);
        errdefer l0.free(id_dup);
        const path_dup = try l0.dupe(u8, path);
        errdefer l0.free(path_dup);
        const title_dup = try l0.dupe(u8, title);
        try state.sessions.append(l0, .{
            .id = id_dup,
            .path = path_dup,
            .title = title_dup,
            .turns = turns,
            .updated_sec = upd,
            .is_current = is_cur,
        });
    }
}

fn applySessionResumePayload(l0: std.mem.Allocator, state: *TuiAppState, client: *serve.Client, obj: std.json.ObjectMap) !void {
    state.pacer.clearRetainingCapacity();
    state.ticker_active.store(false, .release);
    state.md.reset(l0);
    state.clearFoldOverrides();
    state.pending_approval = null;
    if (state.pending_question) |*pq| {
        pq.deinit(l0);
        state.pending_question = null;
    }
    state.prompt_tokens = 0;
    state.cached_tokens = 0;
    state.completion_tokens = 0;
    state.ctx_pct = 0;
    state.kv_pct = 0;
    state.tok_per_sec = 0;
    state.stream_bytes = 0;

    if (obj.get("branch_generation")) |bg| if (bg == .integer and bg.integer >= 0) {
        state.branch_generation = @intCast(bg.integer);
    };

    if (obj.get("messages")) |mv| if (mv == .array) {
        for (mv.array.items) |item| {
            if (item != .object) continue;
            const mobj = item.object;
            const role = if (mobj.get("role")) |rv| if (rv == .string) rv.string else "" else "";
            const name = if (mobj.get("name")) |nv| if (nv == .string) nv.string else "tool" else "tool";
            const content = if (mobj.get("content")) |cv| if (cv == .string) cv.string else "" else "";
            if (std.mem.eql(u8, role, "user")) {
                if (content.len > 0) try state.md.appendUserMessage(l0, content);
            } else if (std.mem.eql(u8, role, "assistant")) {
                if (content.len > 0) {
                    try state.md.feedText(l0, content);
                    try state.md.flushPending(l0);
                }
            } else if (std.mem.eql(u8, role, "tool")) {
                const args_sum = if (mobj.get("args_summary")) |sv| if (sv == .string) sv.string else "" else "";
                try state.md.appendToolStartWithTarget(l0, "", name, args_sum);
                try state.md.appendToolEndWithTarget(l0, "", name, args_sum, false, content);
            }
        }
    };
    state.is_running = false;
    state.req_turn_send = null;
    state.shimmer_active.store(false, .release);
    state.auto_scroll = true;
    state.setNotice("session resumed");
    sendSessionsListRpc(client, state);
}

fn isAtPopupOpen(state: *const TuiAppState) bool {
    if (state.panel.open or state.pending_approval != null or state.pending_question != null or state.queue.focused or state.at_popup_dismissed) return false;
    if (isSlashPopupOpen(state)) return false;
    const q = findActiveAtQuery(state.composer.items, state.cursor) orelse return false;
    if (state.at_candidates.items.len == 0) return false;
    var tmp: [1]usize = undefined;
    return filterAtCandidates(state.at_candidates.items, q.query, &tmp) > 0;
}

fn openUriWithSystemDefault(l0: std.mem.Allocator, state: *TuiAppState, uri: []const u8) void {
    _ = l0;
    if (uri.len == 0) return;
    state.setLastOpenedUri(uri);
    state.setNotice(uri);
    if (state.suppress_system_open_for_test) return;
    const io = state.io_opt orelse return;
    const opener: []const u8 = if (builtin.os.tag == .macos) "open" else "xdg-open";
    var child = std.process.spawn(io, .{
        .argv = &.{ opener, uri },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch {
        state.setNotice("open failed");
        return;
    };
    _ = &child;
}

fn hitForMousePos(state: *const TuiAppState, row_in: i16, col_in: i16) ?*const VisibleRowHit {
    if (row_in < 0 or col_in < 0) return null;
    const row: u16 = @intCast(row_in);
    const col: u16 = @intCast(col_in);
    if (state.panel.open or state.pending_approval != null or state.pending_question != null) return null;
    if (col < state.visible_body_x0 or col >= state.visible_body_x1) return null;
    if (row < state.visible_hit_top_y) return null;
    const rel = row - state.visible_hit_top_y;
    if (rel >= state.visible_hit_rows or rel >= state.visible_hits.len) return null;
    return &state.visible_hits[rel];
}

fn handleMouseEvent(l0: std.mem.Allocator, vx: *vaxis.Vaxis, state: *TuiAppState, mouse: vaxis.Mouse) !void {
    if (mouse.type == .motion) {
        const hover = if (hitForMousePos(state, mouse.row, mouse.col)) |hit|
            (hit.linkAt(@intCast(mouse.col)) != null or hit.fold_key != null)
        else
            false;
        if (hover != state.hover_pointer) {
            state.hover_pointer = hover;
            vx.setMouseShape(if (hover) .pointer else .default);
        }
        return;
    }

    switch (mouse.button) {
        .left => if (mouse.type == .press) {
            if (hitForMousePos(state, mouse.row, mouse.col)) |hit| {
                const ucol: u16 = @intCast(mouse.col);
                if (mouse.mods.ctrl) {
                    if (hit.linkAt(ucol)) |uri| {
                        openUriWithSystemDefault(l0, state, uri);
                        return;
                    }
                }
                if (hit.fold_key) |fk| {
                    try state.toggleFoldOverride(l0, fk, hit.fold_is_folded);
                    return;
                }
                if (hit.linkAt(ucol)) |uri| {
                    if (mouse.mods.alt) {
                        openUriWithSystemDefault(l0, state, uri);
                    }
                }
            }
        },
        .wheel_up => {
            if (state.panel.open) {
                if (state.panel.tab == .config) {
                    state.panel.config_vp.moveUp(state.panel.bodyRows());
                } else if (state.panel.tab == .jobs) {
                    state.panel.jobs_vp.moveUp(state.panel.bodyRows());
                } else if (state.panel.tab.isReadOnly()) {
                    state.panel.readonly_vp.scrollBy(-Layout.mouse_scroll_step, state.panel.bodyRows());
                }
                return;
            }
            state.auto_scroll = false;
            state.timeline_vp.scrollBy(-Layout.mouse_scroll_step, state.last_body_rows);
        },
        .wheel_down => {
            if (state.panel.open) {
                if (state.panel.tab == .config) {
                    state.panel.config_vp.moveDown(state.panel.bodyRows());
                } else if (state.panel.tab == .jobs) {
                    state.panel.jobs_vp.moveDown(state.panel.bodyRows());
                } else if (state.panel.tab.isReadOnly()) {
                    state.panel.readonly_vp.scrollBy(Layout.mouse_scroll_step, state.panel.bodyRows());
                }
                return;
            }
            state.timeline_vp.scrollBy(Layout.mouse_scroll_step, state.last_body_rows);
            if (state.timeline_vp.total_items <= state.last_body_rows or
                state.timeline_vp.scroll_offset + state.last_body_rows >= state.timeline_vp.total_items)
            {
                state.auto_scroll = true;
            }
        },
        else => {},
    }
}

fn dispatchAppEvent(
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    tty_w: *std.Io.Writer,
    client: *serve.Client,
    state: *TuiAppState,
    ev: AppEvent,
) !void {
    switch (ev) {
        .winsize => |ws| try vx.resize(l0, tty_w, ws),
        .mouse => |mouse| try handleMouseEvent(l0, vx, state, mouse),
        .paste_start => state.in_paste = true,
        .paste_end => state.in_paste = false,
        .paste => |txt| {
            defer l0.free(txt);
            try insertSanitizedText(l0, state, txt);
        },
        .rpc_msg => |msg| {
            defer client.freeMessage(msg);
            try handleRpcEvent(l0, state, client, msg.raw_json);
        },
        .rpc_eof => {
            state.is_running = false;
            state.req_turn_send = null;
            state.shimmer_active.store(false, .release);
            state.setNotice("disconnected");
            try state.md.feedText(l0, "\n[error] backend connection closed\n");
            try state.md.flushPending(l0);
            state.immediate_render_needed = true;
        },
        .shimmer_tick => {
            state.tick_pending.store(false, .release);
            var changed = false;
            if (try state.pacer.stepDrain(l0, &state.md)) {
                changed = true;
            }
            state.shimmer_tick_div +%= 1;
            if (state.shimmer_tick_div >= Layout.shimmer_tick_divisor) {
                state.shimmer_tick_div = 0;
                if (state.shimmer_enabled and !state.no_color and (state.is_running or state.md.hasActiveActivity())) {
                    state.shimmer_phase +%= 1;
                    changed = true;
                }
            }
            if (changed) state.immediate_render_needed = true;
        },
        .key_press => |key| try handleKeyPress(l0, vx, tty_w, client, state, key),
    }
}

fn currentLineBounds(bytes: []const u8, cur: usize) struct { start: usize, end: usize } {
    const pos = @min(cur, bytes.len);
    var start = pos;
    while (start > 0 and bytes[start - 1] != '\n') : (start -= 1) {}
    var end = pos;
    while (end < bytes.len and bytes[end] != '\n') : (end += 1) {}
    return .{ .start = start, .end = end };
}

fn moveCursorVertical(bytes: []const u8, cur: usize, dir: isize) ?usize {
    const bounds = currentLineBounds(bytes, cur);
    const col_bytes = cur - bounds.start;
    if (dir < 0) {
        if (bounds.start == 0) return null;
        const prev_end = bounds.start - 1;
        var prev_start = prev_end;
        while (prev_start > 0 and bytes[prev_start - 1] != '\n') : (prev_start -= 1) {}
        return @min(prev_end, prev_start + col_bytes);
    } else {
        if (bounds.end >= bytes.len) return null;
        const next_start = bounds.end + 1;
        var next_end = next_start;
        while (next_end < bytes.len and bytes[next_end] != '\n') : (next_end += 1) {}
        return @min(next_end, next_start + col_bytes);
    }
}

fn rpcReaderTask(client: *serve.Client, loop: *vaxis.Loop(AppEvent), stop_flag: *std.atomic.Value(bool)) void {
    while (!stop_flag.load(.acquire)) {
        const maybe = client.pollMessage() catch {
            loop.postEvent(.rpc_eof) catch {};
            return;
        };
        if (maybe) |msg| {
            if (stop_flag.load(.acquire)) {
                client.freeMessage(msg);
                return;
            }
            loop.postEvent(.{ .rpc_msg = msg }) catch {
                client.freeMessage(msg);
                return;
            };
        } else {
            loop.postEvent(.rpc_eof) catch {};
            return;
        }
    }
}

fn frameTickerTask(
    io: std.Io,
    loop: *vaxis.Loop(AppEvent),
    stop_flag: *std.atomic.Value(bool),
    active_flag: *std.atomic.Value(bool),
    tick_pending: *std.atomic.Value(bool),
) void {
    while (!stop_flag.load(.acquire)) {
        const active = active_flag.load(.acquire);
        const sleep_ms: i64 = if (active) Layout.frame_tick_ms else Layout.idle_tick_ms;
        io.sleep(.fromMilliseconds(sleep_ms), .awake) catch return;
        if (stop_flag.load(.acquire)) return;
        if (!active_flag.load(.acquire)) continue;
        if (tick_pending.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
            const posted = loop.tryPostEvent(.shimmer_tick) catch {
                tick_pending.store(false, .release);
                return;
            };
            if (!posted) tick_pending.store(false, .release);
        }
    }
}

fn flushStreamPacer(l0: std.mem.Allocator, state: *TuiAppState) !void {
    if (!state.pacer.hasPending()) return;
    try state.pacer.flushAll(l0, &state.md);
    state.paced_dirty = false;
    state.ticker_active.store(state.shimmer_active.load(.acquire), .release);
}

fn nowTuiMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

fn isPrintableUnicodeScalar(cp: u21) bool {
    if (cp < Unicode.ascii_space or cp == Unicode.ascii_del) return false;
    if (cp >= Unicode.kitty_pua_start and cp <= Unicode.kitty_pua_end) return false;
    if (cp > Unicode.max_scalar) return false;
    return true;
}

fn isAllowedInlineByte(b: u8) bool {
    return b >= Unicode.ascii_space and b != Unicode.ascii_del;
}

fn updateLiveStreamTps(state: *TuiAppState, delta_len: usize) void {
    const io = state.io_opt orelse return;
    const now = nowTuiMs(io);
    if (state.turn_start_ms == 0) state.turn_start_ms = now;
    state.stream_bytes += delta_len;
    const dt = now - state.turn_start_ms;
    if (dt >= Telemetry.live_tps_min_ms) {
        const est_tok = @max(@as(u64, 1), (state.stream_bytes + (Telemetry.bytes_per_token - 1)) / Telemetry.bytes_per_token);
        state.tok_per_sec = @intCast((est_tok * 1000) / @as(u64, @intCast(dt)));
    }
}

fn insertSanitizedText(l0: std.mem.Allocator, state: *TuiAppState, raw_txt: []const u8) !void {
    if (state.panel.open and state.panel.tab == .config and state.inline_edit_active) {
        for (raw_txt) |b| {
            if (b < 0x20 or b == 0x7F) continue;
            try state.inline_edit_buf.append(l0, b);
        }
        return;
    }
    if (state.panel.open or state.queue.focused) return;

    var clean_buf: std.ArrayList(u8) = .empty;
    defer clean_buf.deinit(l0);
    for (raw_txt) |b| {
        if (b == '\r' or b == '\n' or b == '\t') {
            try clean_buf.append(l0, ' ');
        } else if (b < 0x20 or b == 0x7F) {
            continue;
        } else {
            try clean_buf.append(l0, b);
        }
    }
    if (clean_buf.items.len == 0) return;

    try state.composer.insertSlice(l0, state.cursor, clean_buf.items);
    state.cursor += clean_buf.items.len;
    state.history_idx = null;
    state.slash_popup_dismissed = false;
    state.slash_popup_vp.selected = 0;
    state.slash_popup_vp.scroll_offset = 0;
    state.slash_arg_dismissed = false;
    state.slash_arg_vp.selected = 0;
    state.slash_arg_vp.scroll_offset = 0;
    state.at_popup_dismissed = false;
    state.at_popup_vp.selected = 0;
    state.at_popup_vp.scroll_offset = 0;
}

fn formatCompactTokens(buf: []u8, count: u64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (count < 1000) {
        w.print("{d}", .{count}) catch {};
    } else if (count < 100_000) {
        const whole_k = count / 1000;
        const tenths = (count % 1000) / 100;
        if (tenths > 0) {
            w.print("{d}.{d}k", .{ whole_k, tenths }) catch {};
        } else {
            w.print("{d}k", .{whole_k}) catch {};
        }
    } else {
        w.print("{d}k", .{count / 1000}) catch {};
    }
    return buf[0..w.end];
}

fn sendPromptRpc(l0: std.mem.Allocator, client: *serve.Client, prompt: []const u8, state: *TuiAppState) !void {
    try state.md.appendUserMessage(l0, prompt);
    state.auto_scroll = true;
    state.stream_bytes = 0;
    state.turn_start_ms = if (state.io_opt) |io| nowTuiMs(io) else 0;

    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"prompt\":");
    try std.json.Stringify.encodeJsonString(prompt, .{}, &w.writer);
    try w.writer.writeByte('}');
    state.req_turn_send = try client.request("turn/send", w.written());
    state.is_running = true;
    state.setNotice("turn sent");
}

fn parsePosixTzFixedOffsetSec(spec_raw: []const u8) ?i32 {
    const spec = std.mem.trim(u8, spec_raw, " \t\r\n");
    if (spec.len == 0) return null;
    var i: usize = 0;
    if (spec[0] == '<') {
        i = 1;
        while (i < spec.len and spec[i] != '>') : (i += 1) {}
        if (i >= spec.len) return null;
        i += 1;
    } else {
        while (i < spec.len and std.ascii.isAlphabetic(spec[i])) : (i += 1) {}
        if (i < 3) return null;
    }
    if (i >= spec.len) return 0;

    var west_sign: i32 = 1;
    if (spec[i] == '-') {
        west_sign = -1;
        i += 1;
    } else if (spec[i] == '+') {
        west_sign = 1;
        i += 1;
    }
    const h_start = i;
    while (i < spec.len and std.ascii.isDigit(spec[i])) : (i += 1) {}
    if (i == h_start) return null;
    const hours = std.fmt.parseInt(i32, spec[h_start..i], 10) catch return null;
    var mins: i32 = 0;
    if (i < spec.len and spec[i] == ':') {
        i += 1;
        const m_start = i;
        while (i < spec.len and std.ascii.isDigit(spec[i])) : (i += 1) {}
        if (i > m_start) {
            mins = std.fmt.parseInt(i32, spec[m_start..i], 10) catch return null;
        }
    }
    // POSIX TZ offset is hours WEST of UTC (so CST-8 => west_sign=-1 => +8h east of UTC)
    return -west_sign * (hours * 3600 + mins * 60);
}

fn parseTzFileAlloc(l0: std.mem.Allocator, io: std.Io, path: []const u8) ?std.Tz {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var rbuf: [4096]u8 = undefined;
    var r = f.reader(io, &rbuf);
    return std.Tz.parse(l0, &r.interface) catch null;
}

fn loadLocalTimezone(l0: std.mem.Allocator, io: std.Io, env_map: *const std.process.Environ.Map, state: *TuiAppState) void {
    if (env_map.get("TZ")) |tz_raw| {
        const spec = std.mem.trimStart(u8, tz_raw, ":");
        if (spec.len > 0) {
            if (spec[0] == '/') {
                if (parseTzFileAlloc(l0, io, spec)) |tz| {
                    state.local_tz = tz;
                    return;
                }
            } else {
                var path_buf: [256]u8 = undefined;
                if (std.fmt.bufPrint(&path_buf, "/usr/share/zoneinfo/{s}", .{spec})) |zp| {
                    if (parseTzFileAlloc(l0, io, zp)) |tz| {
                        state.local_tz = tz;
                        return;
                    }
                } else |_| {}
            }
            if (parsePosixTzFixedOffsetSec(spec)) |off| {
                state.local_tz_fixed_offset = off;
                return;
            }
        }
    }
    if (parseTzFileAlloc(l0, io, "/etc/localtime")) |tz| {
        state.local_tz = tz;
    }
}

fn resolveTzOffsetSeconds(tz_opt: ?*const std.Tz, fixed_offset: ?i32, epoch_sec: i64) i64 {
    if (tz_opt) |tz| {
        var found: ?i32 = null;
        for (tz.transitions) |tr| {
            if (tr.ts <= epoch_sec) {
                found = tr.timetype.offset;
            } else {
                break;
            }
        }
        if (found) |off| return off;
        if (tz.timetypes.len > 0) return tz.timetypes[0].offset;
    }
    if (fixed_offset) |off| return off;
    return 0;
}

fn formatEpochLocal(buf: []u8, epoch_sec: i64, tz_opt: ?*const std.Tz, fixed_offset: ?i32) []const u8 {
    if (epoch_sec <= 0) return "--";
    const off = resolveTzOffsetSeconds(tz_opt, fixed_offset, epoch_sec);
    const local_s: i64 = epoch_sec + off;
    if (local_s < 0) return "--";
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(local_s) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        @as(u8, md.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
    }) catch "--";
}

fn applyProviderPayload(state: *TuiAppState, obj: std.json.ObjectMap) void {
    if (obj.get("base_url")) |v| if (v == .string) state.setBaseUrlBuf(v.string);
    if (obj.get("has_api_key")) |v| if (v == .bool) {
        state.has_api_key = v.bool;
    };
    if (obj.get("model")) |v| if (v == .string) state.setActiveModelBuf(v.string);
    if (obj.get("context_window")) |v| if (v == .integer and v.integer > 0) {
        state.active_context_window = @intCast(v.integer);
    };
    if (obj.get("max_output_tokens")) |v| if (v == .integer and v.integer > 0) {
        state.active_max_output_tokens = @intCast(v.integer);
    };
    if (obj.get("supports_vision")) |v| if (v == .bool) {
        state.active_supports_vision = v.bool;
    };
    if (obj.get("supports_reasoning")) |v| if (v == .bool) {
        state.active_supports_reasoning = v.bool;
    };
    if (obj.get("effort")) |v| if (v == .string) state.setEffortIdxByStr(v.string);
    if (!state.active_supports_reasoning) state.setEffortIdxByStr("off");
    state.syncSelectionToActiveModel();
}

fn setFieldOptionByStr(field: *ConfigField, val: []const u8) void {
    for (field.options, 0..) |opt, idx| {
        if (std.mem.eql(u8, opt, val)) {
            field.selected_opt = idx;
            return;
        }
    }
}

const CONFIG_SOURCE_LITERALS = std.StaticStringMap([]const u8).initComptime(.{
    .{ "builtin", "builtin" },
    .{ "plugin", "plugin" },
    .{ "global", "global" },
    .{ "project", "project" },
    .{ "env", "env" },
    .{ "cli", "cli" },
    .{ "default", "default" },
    .{ "policy", "policy" },
    .{ "discovered", "discovered" },
    .{ "provider", "provider" },
});

fn syncViewSubModes(state: *TuiAppState, vm: ViewMode) void {
    state.view_mode = vm;
    switch (vm) {
        .compact => {
            state.detail_level = .compact;
            state.turn_fold = .auto;
            state.activity_group = .collapse;
        },
        .normal => {
            state.detail_level = .normal;
            state.turn_fold = .auto;
            state.activity_group = .separate;
        },
        .verbose => {
            state.detail_level = .verbose;
            state.turn_fold = .off;
            state.activity_group = .expand;
        },
    }
    state.clearFoldOverrides();
}

fn syncLocalStateFromPanelField(state: *TuiAppState, fid: ConfigFieldId) void {
    switch (fid) {
        .theme => {
            const new_mode = resolveTheme(state.panel.currentTheme(), state.no_color);
            if (new_mode != state.theme_mode) state.needs_full_refresh = true;
            state.theme_mode = new_mode;
        },
        .view => {
            if (ViewMode.fromStr(state.panel.field(.view).value())) |vm| {
                syncViewSubModes(state, vm);
            }
        },
        .shimmer => {
            const sv = state.panel.field(.shimmer).value();
            state.shimmer_enabled = !(std.mem.eql(u8, sv, "false") or std.mem.eql(u8, sv, "off"));
        },
        .running_queue_mode => {
            const qm = state.panel.field(.running_queue_mode).value();
            state.queue.default_mode = if (std.mem.eql(u8, qm, "steer")) .steer else .follow_up;
        },
        else => {},
    }
}

fn normalizePermStr(raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, "full_access") or std.mem.eql(u8, raw, "full-access")) return "full-access";
    if (std.mem.eql(u8, raw, "accept_edits") or std.mem.eql(u8, raw, "accept-edits") or std.mem.eql(u8, raw, "auto")) return "auto";
    return "ask";
}

fn applyConfigPayload(state: *TuiAppState, obj: std.json.ObjectMap) void {
    // 1. Hydrate from self-describing `"fields"` descriptors if provided by serve.zig
    if (obj.get("fields")) |fv| if (fv == .array) {
        for (fv.array.items) |item| {
            if (item != .object) continue;
            const fobj = item.object;
            const k = if (fobj.get("key")) |kv| if (kv == .string) kv.string else continue else continue;
            for (&state.panel.config_fields, 0..) |*cf, idx| {
                if (!std.mem.eql(u8, cf.key, k)) continue;
                if (fobj.get("value")) |vv| if (vv == .string) {
                    const norm = if (std.mem.eql(u8, k, "permission_mode")) normalizePermStr(vv.string) else vv.string;
                    setFieldOptionByStr(cf, norm);
                };
                if (fobj.get("source")) |sv| if (sv == .string) {
                    if (CONFIG_SOURCE_LITERALS.get(sv.string)) |lit| cf.source = lit;
                };
                if (fobj.get("locked")) |lv| if (lv == .bool) {
                    cf.locked = lv.bool;
                };
                if (ConfigFieldId.fromIdx(idx)) |fid| syncLocalStateFromPanelField(state, fid);
                break;
            }
        }
    };

    // 2. Flat key hydration (backward-compatible with compact RPC payloads)
    if (obj.get("tui_theme")) |v| if (v == .string) {
        setFieldOptionByStr(state.panel.fieldPtr(.theme), v.string);
        syncLocalStateFromPanelField(state, .theme);
    };
    if (obj.get("tui_view")) |v| {
        if (v == .string) {
            setFieldOptionByStr(state.panel.fieldPtr(.view), v.string);
            syncLocalStateFromPanelField(state, .view);
        }
    } else if (obj.get("tui_detail_level")) |dlv| {
        if (dlv == .string) {
            setFieldOptionByStr(state.panel.fieldPtr(.view), dlv.string);
            syncLocalStateFromPanelField(state, .view);
        }
    }
    if (obj.get("tui_shimmer")) |v| {
        if (v == .bool) {
            setFieldOptionByStr(state.panel.fieldPtr(.shimmer), if (v.bool) "true" else "false");
            syncLocalStateFromPanelField(state, .shimmer);
        } else if (v == .string) {
            const norm = if (std.mem.eql(u8, v.string, "off") or std.mem.eql(u8, v.string, "false")) "false" else "true";
            setFieldOptionByStr(state.panel.fieldPtr(.shimmer), norm);
            syncLocalStateFromPanelField(state, .shimmer);
        }
    }
    if (obj.get("permission_mode")) |v| if (v == .string) {
        setFieldOptionByStr(state.panel.fieldPtr(.permission_mode), normalizePermStr(v.string));
    };
    if (obj.get("running_queue_mode")) |v| if (v == .string) {
        setFieldOptionByStr(state.panel.fieldPtr(.running_queue_mode), v.string);
        syncLocalStateFromPanelField(state, .running_queue_mode);
    };
    if (obj.get("tui_mouse")) |v| {
        if (v == .bool) {
            state.mouse_enabled = v.bool;
        } else if (v == .string) {
            state.mouse_enabled = !(std.mem.eql(u8, v.string, "false") or std.mem.eql(u8, v.string, "off"));
        }
    }
    if (obj.get("trusted")) |v| if (v == .bool) {
        state.trusted = v.bool;
    };
    if (obj.get("branch_generation")) |v| if (v == .integer and v.integer >= 0) {
        state.branch_generation = @intCast(v.integer);
    };
}

fn sendConfigSetRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, key: []const u8, value: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"key\":");
    try std.json.Stringify.encodeJsonString(key, .{}, &w.writer);
    try w.writer.writeAll(",\"value\":");
    try std.json.Stringify.encodeJsonString(value, .{}, &w.writer);
    try w.writer.writeAll(",\"persist\":true}");
    state.req_config_set = client.request("config/set", w.written()) catch null;
}

fn applyModelsPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    if (obj.get("active_model")) |v| if (v == .string) state.setActiveModelBuf(v.string);
    if (obj.get("active_effort")) |v| if (v == .string) state.setEffortIdxByStr(v.string);

    if (obj.get("models")) |mv| if (mv == .array) {
        state.clearModels(l0);
        for (mv.array.items) |item| {
            if (item != .object) continue;
            const mobj = item.object;
            const id = if (mobj.get("id")) |iv| if (iv == .string) iv.string else continue else continue;
            const ctx: u32 = if (mobj.get("context_window")) |cv| if (cv == .integer and cv.integer > 0) @intCast(cv.integer) else Telemetry.fallback_model_ctx else Telemetry.fallback_model_ctx;
            const max_out: u32 = if (mobj.get("max_output_tokens")) |ov| if (ov == .integer and ov.integer > 0) @intCast(ov.integer) else Telemetry.fallback_model_out else Telemetry.fallback_model_out;
            const vis: bool = if (mobj.get("supports_vision")) |vv| if (vv == .bool) vv.bool else false else false;
            const reas: bool = if (mobj.get("supports_reasoning")) |rv| if (rv == .bool) rv.bool else false else false;
            const disc: bool = if (mobj.get("discovered")) |dv| if (dv == .bool) dv.bool else false else false;
            try state.models.append(l0, .{
                .id = try l0.dupe(u8, id),
                .context_window = ctx,
                .max_output_tokens = max_out,
                .supports_vision = vis,
                .supports_reasoning = reas,
                .discovered = disc,
            });
        }
    };
    state.syncSelectionToActiveModel();
}

fn sendModelSelectRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, model_id: []const u8, effort_opt: ?[]const u8) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"model\":");
    try std.json.Stringify.encodeJsonString(model_id, .{}, &w.writer);
    if (effort_opt) |eff| {
        try w.writer.writeAll(",\"effort\":");
        try std.json.Stringify.encodeJsonString(eff, .{}, &w.writer);
    }
    try w.writer.writeAll(",\"persist\":true}");
    state.req_model_select = client.request("model/select", w.written()) catch null;
}

fn sendApprovalResolveRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    approval_id: u64,
    decision: []const u8,
    note: ?[]const u8,
) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.print("{{\"approval_id\":{d},\"decision\":", .{approval_id});
    try std.json.Stringify.encodeJsonString(decision, .{}, &w.writer);
    if (note) |nt| {
        if (nt.len > 0) {
            try w.writer.writeAll(",\"note\":");
            try std.json.Stringify.encodeJsonString(nt, .{}, &w.writer);
        }
    }
    try w.writer.writeByte('}');
    state.req_approval_resolve = client.request("approval/resolve", w.written()) catch null;
    state.pending_approval = null;
}

fn sendQuestionRespondRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    question_id: []const u8,
    answer: []const u8,
    cancelled: bool,
) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"question_id\":");
    try std.json.Stringify.encodeJsonString(question_id, .{}, &w.writer);
    try w.writer.writeAll(",\"answer\":");
    try std.json.Stringify.encodeJsonString(answer, .{}, &w.writer);
    try w.writer.print(",\"cancelled\":{}}}", .{cancelled});
    state.req_question_respond = client.request("question/respond", w.written()) catch null;
    if (state.pending_question) |*pq| {
        pq.deinit(l0);
        state.pending_question = null;
    }
}

fn sendJobsListRpc(client: *serve.Client, state: *TuiAppState) void {
    state.req_jobs_list = client.request("jobs/list", "{}") catch null;
}

fn sendJobsKillRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, job_id: u64) !void {
    const body = try l0.print("{{\"job_id\":{d}}}", .{job_id});
    defer l0.free(body);
    state.req_jobs_kill = client.request("jobs/kill", body) catch null;
}

fn applyJobsListPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    state.clearJobs(l0);
    const jobs_val = obj.get("jobs") orelse {
        state.panel.jobs_vp.total_items = 0;
        return;
    };
    if (jobs_val != .array) {
        state.panel.jobs_vp.total_items = 0;
        return;
    }
    for (jobs_val.array.items) |item| {
        if (item != .object) continue;
        const j = item.object;
        const id: u64 = if (j.get("id")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
        const pgid: i64 = if (j.get("pgid")) |v| if (v == .integer) v.integer else 0 else 0;
        const running: bool = if (j.get("running")) |v| if (v == .bool) v.bool else false else false;
        const exit_code: i32 = if (j.get("exit_code")) |v| if (v == .integer) @intCast(v.integer) else -1 else -1;
        const elapsed_ms: u64 = if (j.get("elapsed_ms")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
        const lbl = if (j.get("label")) |v| if (v == .string) v.string else "" else "";
        const cmd = if (j.get("command")) |v| if (v == .string) v.string else "" else "";
        const dup_lbl = try l0.dupe(u8, lbl);
        errdefer l0.free(dup_lbl);
        const dup_cmd = try l0.dupe(u8, cmd);
        try state.jobs.append(l0, .{
            .id = id,
            .pgid = pgid,
            .running = running,
            .exit_code = exit_code,
            .elapsed_ms = elapsed_ms,
            .label = dup_lbl,
            .command = dup_cmd,
        });
    }
    state.panel.jobs_vp.total_items = state.jobs.items.len;
    state.panel.jobs_vp.ensureVisible(state.panel.bodyRows());
}

fn stepConfigField(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    field_id: ?ConfigFieldId,
    delta: i8,
) !void {
    if (field_id == .model and state.models.items.len > 0) {
        const n = state.models.items.len;
        state.selected_model_idx = if (delta > 0) (state.selected_model_idx + 1) % n else (state.selected_model_idx + n - 1) % n;
        const m = state.models.items[state.selected_model_idx];
        state.setActiveModelBuf(m.id);
        state.active_context_window = m.context_window;
        state.active_max_output_tokens = m.max_output_tokens;
        state.active_supports_vision = m.supports_vision;
        state.active_supports_reasoning = m.supports_reasoning;
        if (!m.supports_reasoning) state.setEffortIdxByStr("off") else if (std.mem.eql(u8, state.panel.currentEffort(), "off")) state.setEffortIdxByStr("high");
        state.refreshCapsSummary();
        state.panel.setStatusSlot("Model switched");
        try sendModelSelectRpc(l0, client, state, state.activeModel(), state.activeEffortStr());
    } else if (field_id == .effort and !state.active_supports_reasoning) {
        state.setEffortIdxByStr("off");
        state.panel.setStatusSlot("Reasoning disabled by active model capabilities");
    } else {
        const outcome = state.panel.editSelectedConfig(delta);
        if (outcome == .theme_changed or outcome == .updated) {
            if (field_id) |fid| {
                syncLocalStateFromPanelField(state, fid);
                switch (fid) {
                    .model => {
                        state.setActiveModelBuf(state.panel.currentModel());
                        try sendModelSelectRpc(l0, client, state, state.activeModel(), state.activeEffortStr());
                    },
                    .effort => try sendModelSelectRpc(l0, client, state, state.activeModel(), state.activeEffortStr()),
                    .theme, .view, .shimmer => {
                        const f = state.panel.field(fid);
                        state.setNotice(f.value());
                        try sendConfigSetRpc(l0, client, state, f.key, f.value());
                    },
                    .permission_mode, .running_queue_mode => {
                        const f = state.panel.field(fid);
                        try sendConfigSetRpc(l0, client, state, f.key, f.value());
                    },
                    else => {},
                }
            }
        }
    }
}

fn applyExtListPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    if (obj.get("trusted")) |tv| if (tv == .bool) {
        state.trusted = tv.bool;
    };
    const skills_val = obj.get("skills") orelse return;
    if (skills_val != .array) return;

    var list: std.ArrayList(AtCandidate) = .empty;
    errdefer {
        for (list.items) |it| {
            l0.free(it.name);
            if (it.description.len > 0) l0.free(it.description);
        }
        list.deinit(l0);
    }

    for (skills_val.array.items) |item| {
        if (item != .object) continue;
        const name = if (item.object.get("name")) |nv| if (nv == .string) nv.string else continue else continue;
        const desc = if (item.object.get("description")) |dv| if (dv == .string) dv.string else "" else "";
        const dup_name = try l0.dupe(u8, name);
        errdefer l0.free(dup_name);
        const dup_desc = if (desc.len > 0) try l0.dupe(u8, desc) else "";
        try list.append(l0, .{ .kind = .skill, .name = dup_name, .description = dup_desc });
    }
    try state.replaceAtCandidatesByKind(l0, .skill, list.items);
    list.deinit(l0);
}

fn applyWorkspaceFilesPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    const files_val = obj.get("files") orelse return;
    if (files_val != .array) return;

    var list: std.ArrayList(AtCandidate) = .empty;
    errdefer {
        for (list.items) |it| l0.free(it.name);
        list.deinit(l0);
    }

    for (files_val.array.items) |item| {
        if (item != .string or item.string.len == 0) continue;
        if (list.items.len >= Layout.at_popup_candidates_cap) break;
        try list.append(l0, .{ .kind = .file, .name = try l0.dupe(u8, item.string) });
    }
    try state.replaceAtCandidatesByKind(l0, .file, list.items);
    list.deinit(l0);
}

fn sendProviderSetRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, base_url: []const u8, api_key: ?[]const u8) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"base_url\":");
    try std.json.Stringify.encodeJsonString(base_url, .{}, &w.writer);
    if (api_key) |k| {
        try w.writer.writeAll(",\"api_key\":");
        try std.json.Stringify.encodeJsonString(k, .{}, &w.writer);
    }
    try w.writer.writeAll(",\"persist\":true,\"refresh\":true}");
    state.req_provider_set = client.request("provider/set", w.written()) catch null;
}

fn handleRpcEvent(l0: std.mem.Allocator, state: *TuiAppState, client: *serve.Client, raw_json: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, l0, raw_json, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const obj = parsed.value.object;

    if (obj.get("id")) |idv| {
        if (idv == .integer and idv.integer >= 0) {
            const resp_id: u64 = @intCast(idv.integer);
            if (obj.get("error")) |errv| {
                if (errv == .object) {
                    const msg = if (errv.object.get("message")) |mv| if (mv == .string) mv.string else "rpc error" else "rpc error";
                    if (state.req_models_refresh != null and resp_id == state.req_models_refresh.?) {
                        state.req_models_refresh = null;
                        state.panel.setStatusSlot("Model refresh failed (check base_url / api_key)");
                        state.setNotice(msg);
                    } else if ((state.req_provider_set != null and resp_id == state.req_provider_set.?) or
                        (state.req_model_select != null and resp_id == state.req_model_select.?))
                    {
                        state.panel.setStatusSlot(msg);
                        state.setNotice(msg);
                    } else if (state.req_session_resume != null and resp_id == state.req_session_resume.?) {
                        state.req_session_resume = null;
                        state.setNotice(msg);
                        const err_line = try l0.print("\n[error] resume failed: {s}\n", .{msg});
                        defer l0.free(err_line);
                        try state.md.feedText(l0, err_line);
                        try state.md.flushPending(l0);
                    } else if (state.req_turn_send != null and resp_id == state.req_turn_send.?) {
                        state.req_turn_send = null;
                        state.is_running = false;
                        state.shimmer_active.store(false, .release);
                        state.setNotice(msg);
                        const err_line = try l0.print("\n[error] send failed: {s}\n", .{msg});
                        defer l0.free(err_line);
                        try state.md.feedText(l0, err_line);
                        try state.md.flushPending(l0);
                    } else {
                        if (state.panel.open) state.panel.setStatusSlot(msg);
                        state.setNotice(msg);
                    }
                }
                state.immediate_render_needed = true;
                return;
            }
            if (obj.get("result")) |resv| {
                if (resv == .object) {
                    const robj = resv.object;
                    if (state.req_config_get != null and resp_id == state.req_config_get.?) {
                        state.req_config_get = null;
                        applyConfigPayload(state, robj);
                    } else if (state.req_config_set != null and resp_id == state.req_config_set.?) {
                        state.req_config_set = null;
                        state.panel.setStatusSlot("Config saved");
                    } else if (state.req_provider_get != null and resp_id == state.req_provider_get.?) {
                        state.req_provider_get = null;
                        applyProviderPayload(state, robj);
                    } else if (state.req_model_select != null and resp_id == state.req_model_select.?) {
                        state.req_model_select = null;
                        applyProviderPayload(state, robj);
                        state.panel.setStatusSlot("Model updated");
                    } else if (state.req_provider_set != null and resp_id == state.req_provider_set.?) {
                        state.req_provider_set = null;
                        if (robj.get("provider")) |pv| if (pv == .object) applyProviderPayload(state, pv.object);
                        if (robj.get("models_info")) |mv| if (mv == .object) try applyModelsPayload(l0, state, mv.object);
                        const ok_ref = if (robj.get("refreshed")) |rv| if (rv == .bool) rv.bool else false else false;
                        if (ok_ref) {
                            state.panel.setStatusSlot("Provider saved & models refreshed");
                            state.setNotice("provider ready");
                        } else {
                            state.panel.setStatusSlot("Provider saved (models refresh offline)");
                            state.setNotice("provider saved (offline)");
                        }
                    } else if (state.req_models_list != null and resp_id == state.req_models_list.?) {
                        state.req_models_list = null;
                        try applyModelsPayload(l0, state, robj);
                    } else if (state.req_models_refresh != null and resp_id == state.req_models_refresh.?) {
                        state.req_models_refresh = null;
                        try applyModelsPayload(l0, state, robj);
                        var msg_buf: [64]u8 = undefined;
                        var mw: std.Io.Writer = .fixed(&msg_buf);
                        mw.print("Discovered {d} model(s)", .{state.models.items.len}) catch {};
                        state.panel.setStatusSlot(msg_buf[0..mw.end]);
                        state.setNotice("models refreshed");
                    } else if (state.req_ext_list != null and resp_id == state.req_ext_list.?) {
                        state.req_ext_list = null;
                        try applyExtListPayload(l0, state, robj);
                    } else if (state.req_ext_reload != null and resp_id == state.req_ext_reload.?) {
                        state.req_ext_reload = null;
                        const changed = if (robj.get("changed")) |cv| if (cv == .bool) cv.bool else false else false;
                        state.setNotice(if (changed) "skills reloaded" else "skills up to date");
                    } else if (state.req_workspace_files != null and resp_id == state.req_workspace_files.?) {
                        state.req_workspace_files = null;
                        try applyWorkspaceFilesPayload(l0, state, robj);
                    } else if (state.req_approval_resolve != null and resp_id == state.req_approval_resolve.?) {
                        state.req_approval_resolve = null;
                    } else if (state.req_question_respond != null and resp_id == state.req_question_respond.?) {
                        state.req_question_respond = null;
                    } else if (state.req_jobs_list != null and resp_id == state.req_jobs_list.?) {
                        state.req_jobs_list = null;
                        try applyJobsListPayload(l0, state, robj);
                    } else if (state.req_jobs_kill != null and resp_id == state.req_jobs_kill.?) {
                        state.req_jobs_kill = null;
                        sendJobsListRpc(client, state);
                    } else if (state.req_sessions_list != null and resp_id == state.req_sessions_list.?) {
                        state.req_sessions_list = null;
                        try applySessionsListPayload(l0, state, robj);
                    } else if (state.req_session_resume != null and resp_id == state.req_session_resume.?) {
                        state.req_session_resume = null;
                        try applySessionResumePayload(l0, state, client, robj);
                    }
                }
            }
            state.immediate_render_needed = true;
            return;
        }
    }

    if (obj.get("method")) |mv| {
        if (mv == .string and std.mem.eql(u8, mv.string, "event")) {
            const params = obj.get("params") orelse return;
            if (params != .object) return;
            const p = params.object;
            const ev_type = if (p.get("type")) |tv| if (tv == .string) tv.string else "" else "";

            if (p.get("branch_generation")) |bg| if (bg == .integer and bg.integer >= 0) {
                state.branch_generation = @intCast(bg.integer);
            };

            if (std.mem.eql(u8, ev_type, "text_delta")) {
                if (p.get("text")) |tv| if (tv == .string and tv.string.len > 0) {
                    if (state.stream_pacing_enabled) {
                        try state.pacer.enqueueText(l0, tv.string);
                        state.paced_dirty = true;
                        state.ticker_active.store(true, .release);
                    } else {
                        try state.md.feedText(l0, tv.string);
                        state.immediate_render_needed = true;
                    }
                    updateLiveStreamTps(state, tv.string.len);
                };
            } else if (std.mem.eql(u8, ev_type, "reasoning_delta")) {
                if (p.get("reasoning")) |rv| if (rv == .string and rv.string.len > 0) {
                    if (state.stream_pacing_enabled) {
                        if (state.pacer.text_head < state.pacer.text_buf.items.len) {
                            try flushStreamPacer(l0, state);
                        }
                        try state.pacer.enqueueThinking(l0, rv.string);
                        state.paced_dirty = true;
                        state.ticker_active.store(true, .release);
                    } else {
                        try state.md.feedThinking(l0, rv.string);
                        state.immediate_render_needed = true;
                    }
                    updateLiveStreamTps(state, rv.string.len);
                };
            } else if (std.mem.eql(u8, ev_type, "tool_start")) {
                try flushStreamPacer(l0, state);
                state.immediate_render_needed = true;
                const name = if (p.get("name")) |nv| if (nv == .string) nv.string else "tool" else "tool";
                const call_id = if (p.get("call_id")) |cv| if (cv == .string) cv.string else "" else "";
                const args_sum = if (p.get("args_summary")) |sv| if (sv == .string) sv.string else "" else "";
                try state.md.appendToolStartWithTarget(l0, call_id, name, args_sum);
            } else if (std.mem.eql(u8, ev_type, "approval_required")) {
                try flushStreamPacer(l0, state);
                state.immediate_render_needed = true;
                const aid: u64 = if (p.get("approval_id")) |av| if (av == .integer and av.integer >= 0) @intCast(av.integer) else 0 else 0;
                const tname = if (p.get("tool_name")) |nv| if (nv == .string) nv.string else "tool" else "tool";
                const args_sum = if (p.get("args_summary")) |sv| if (sv == .string) sv.string else "" else "";
                const is_esc = if (p.get("is_escalation")) |ev| if (ev == .bool) ev.bool else false else false;
                const reason = if (p.get("reason")) |rv| if (rv == .string) rv.string else "" else "";
                state.pending_approval = PendingApproval.init(aid, tname, args_sum, is_esc, reason);
                state.setNotice(if (is_esc) "escalation required" else "approval required");
            } else if (std.mem.eql(u8, ev_type, "question_required")) {
                try flushStreamPacer(l0, state);
                state.immediate_render_needed = true;
                const qid = if (p.get("question_id")) |qv| if (qv == .string) qv.string else "q1" else "q1";
                const qtext = if (p.get("question")) |qv| if (qv == .string) qv.string else "Please choose:" else "Please choose:";
                const multi = if (p.get("multi_select")) |mv2| if (mv2 == .bool) mv2.bool else false else false;
                if (state.pending_question) |*old_pq| {
                    old_pq.deinit(l0);
                    state.pending_question = null;
                }
                var pq: PendingQuestion = .{ .multi_select = multi };
                const qid_n = @min(qid.len, pq.question_id_buf.len);
                @memcpy(pq.question_id_buf[0..qid_n], qid[0..qid_n]);
                pq.question_id_len = qid_n;
                const qt_n = @min(qtext.len, pq.question_buf.len);
                @memcpy(pq.question_buf[0..qt_n], qtext[0..qt_n]);
                pq.question_len = qt_n;
                errdefer pq.deinit(l0);
                if (p.get("options")) |ov| if (ov == .array) {
                    for (ov.array.items) |item| {
                        const label_str: ?[]const u8 = if (item == .string)
                            item.string
                        else if (item == .object)
                            (if (item.object.get("label")) |lv| if (lv == .string) lv.string else null else if (item.object.get("text")) |tv| if (tv == .string) tv.string else null else null)
                        else
                            null;
                        if (label_str) |lbl| {
                            if (lbl.len > 0) try pq.options.append(l0, try l0.dupe(u8, lbl));
                        }
                    }
                };
                state.pending_question = pq;
                state.setNotice("question required");
            } else if (std.mem.eql(u8, ev_type, "attempt_discarded")) {
                state.pacer.clearRetainingCapacity();
                state.md.discardCurrentAttempt(l0);
                state.immediate_render_needed = true;
                const reason = if (p.get("reason")) |rv| if (rv == .string) rv.string else "retryable_http" else "retryable_http";
                state.setNotice(if (std.mem.eql(u8, reason, "truncated_length")) "output truncated" else "retrying request...");
            } else if (std.mem.eql(u8, ev_type, "tool_end")) {
                try flushStreamPacer(l0, state);
                state.immediate_render_needed = true;
                const name = if (p.get("name")) |nv| if (nv == .string) nv.string else "tool" else "tool";
                const call_id = if (p.get("call_id")) |cv| if (cv == .string) cv.string else "" else "";
                const args_sum = if (p.get("args_summary")) |sv| if (sv == .string) sv.string else "" else "";
                const is_err = if (p.get("is_error")) |ev| if (ev == .bool) ev.bool else false else false;
                const content = if (p.get("content")) |cv| if (cv == .string) cv.string else "" else "";
                try state.md.appendToolEndWithTarget(l0, call_id, name, args_sum, is_err, content);
            } else if (std.mem.eql(u8, ev_type, "turn_stats")) {
                try flushStreamPacer(l0, state);
                state.immediate_render_needed = true;
                state.md.freezeActiveThinking();
                if (p.get("reasoning_tokens")) |rv| if (rv == .integer and rv.integer >= 0) {
                    state.md.attachTurnReasoningTokens(@intCast(rv.integer));
                };
                const prompt_tok: u64 = if (p.get("prompt_tokens")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                const cached_tok: u64 = if (p.get("cached_tokens")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                const cache_n: u64 = if (p.get("cache_n")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                const comp_tok: u64 = if (p.get("completion_tokens")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                const elapsed_ms: u64 = if (p.get("elapsed_ms")) |v| if (v == .integer and v.integer > 0) @intCast(v.integer) else 0 else 0;
                const tps: u64 = if (p.get("tok_per_sec")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;

                const eff_cached = @max(cached_tok, cache_n);
                if (prompt_tok > 0) {
                    state.prompt_tokens = prompt_tok;
                    state.cached_tokens = eff_cached;
                    const win_tok: u64 = @max(@as(u64, 1), @as(u64, state.active_context_window));
                    state.ctx_pct = @intCast(@min(@as(u64, 100), (prompt_tok * 100) / win_tok));
                    state.kv_pct = @intCast(@min(@as(u64, 100), (eff_cached * 100) / prompt_tok));
                }
                if (comp_tok > 0) state.completion_tokens = comp_tok;
                if (tps > 0) {
                    state.tok_per_sec = @intCast(tps);
                } else if (comp_tok > 0 and elapsed_ms > 0) {
                    state.tok_per_sec = @intCast((comp_tok * 1000) / elapsed_ms);
                }
                state.md.markAttemptBoundary();
            } else if (std.mem.eql(u8, ev_type, "done")) {
                try flushStreamPacer(l0, state);
                try state.md.flushPending(l0);
                state.md.markAttemptBoundary();
                state.immediate_render_needed = true;
                state.is_running = false;
                state.shimmer_active.store(false, .release);
                state.ticker_active.store(false, .release);
                state.pending_approval = null;
                if (state.pending_question) |*pq| {
                    pq.deinit(l0);
                    state.pending_question = null;
                }
                const ok = if (p.get("ok")) |ov| if (ov == .bool) ov.bool else true else true;
                const err_msg = if (p.get("err_msg")) |ev| if (ev == .string) ev.string else "" else "";
                if (!ok and err_msg.len > 0) {
                    state.setNotice(err_msg);
                    const err_line = try l0.print("\n[error] {s}\n", .{err_msg});
                    defer l0.free(err_line);
                    try state.md.feedText(l0, err_line);
                } else {
                    state.setNotice("ready");
                }
                if (state.queue.popNextSendable(l0)) |queued| {
                    defer l0.free(queued.text);
                    try sendPromptRpc(l0, client, queued.text, state);
                }
            }
        }
    }
}

fn handleKeyPress(
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    tty_w: *std.Io.Writer,
    client: *serve.Client,
    state: *TuiAppState,
    key: vaxis.Key,
) !void {
    // Ctrl+C: clear composer first -> interrupt if running -> double Ctrl+C exits
    if (key.matches('c', .{ .ctrl = true })) {
        if (state.composer.items.len > 0) {
            state.composer.clearRetainingCapacity();
            state.cursor = 0;
            state.ctrl_c_armed = false;
            state.setNotice("input cleared");
            return;
        }
        if (state.is_running) {
            _ = client.request("turn/interrupt", "{}") catch {};
            state.ctrl_c_armed = false;
            state.setNotice("interrupted");
            return;
        }
        if (state.ctrl_c_armed) {
            state.should_quit = true;
            return;
        }
        state.ctrl_c_armed = true;
        state.setNotice("Press Ctrl+C again to quit");
        return;
    }
    state.ctrl_c_armed = false;

    // Priority modal capture 1: ask_user_question modal
    if (state.pending_question != null) {
        var pq = &state.pending_question.?;
        if (pq.other_active) {
            if (key.matches(vaxis.Key.escape, .{})) {
                pq.other_active = false;
                return;
            }
            if (key.matches(vaxis.Key.enter, .{})) {
                var ans_w: std.Io.Writer.Allocating = .init(l0);
                defer ans_w.deinit();
                var count: usize = 0;
                if (pq.multi_select) {
                    for (pq.options.items, 0..) |opt, idx| {
                        if (idx < 32 and (pq.checked_mask & (@as(u32, 1) << @intCast(idx))) != 0) {
                            if (count > 0) try ans_w.writer.writeAll(", ");
                            try ans_w.writer.writeAll(opt);
                            count += 1;
                        }
                    }
                }
                const custom = std.mem.trim(u8, pq.otherText(), " \t\r\n");
                if (custom.len > 0) {
                    if (count > 0) try ans_w.writer.writeAll(", ");
                    try ans_w.writer.writeAll(custom);
                    count += 1;
                }
                if (count > 0) {
                    var id_copy_buf: [32]u8 = undefined;
                    const qid_len = pq.question_id_len;
                    @memcpy(id_copy_buf[0..qid_len], pq.question_id_buf[0..qid_len]);
                    try sendQuestionRespondRpc(l0, client, state, id_copy_buf[0..qid_len], ans_w.written(), false);
                    state.setNotice("answer sent");
                } else {
                    pq.other_active = false;
                }
                return;
            }
            if (key.matches(vaxis.Key.backspace, .{})) {
                if (pq.other_len > 0) {
                    const prev = prevUtf8Boundary(pq.other_buf[0..pq.other_len], pq.other_len);
                    @memset(pq.other_buf[prev..pq.other_len], 0);
                    pq.other_len = prev;
                }
                return;
            }
            if (key.text) |txt| {
                if (txt.len > 0 and !key.mods.ctrl and !key.mods.alt and isAllowedInlineByte(txt[0])) {
                    const avail = pq.other_buf.len - pq.other_len;
                    const n = @min(txt.len, avail);
                    if (n > 0) {
                        @memcpy(pq.other_buf[pq.other_len .. pq.other_len + n], txt[0..n]);
                        pq.other_len += n;
                    }
                    return;
                }
            }
            if (!key.mods.ctrl and !key.mods.alt and isPrintableUnicodeScalar(key.codepoint)) {
                var u8_buf: [4]u8 = undefined;
                const u8_len = std.unicode.utf8Encode(key.codepoint, &u8_buf) catch 0;
                const avail = pq.other_buf.len - pq.other_len;
                if (u8_len > 0 and u8_len <= avail) {
                    @memcpy(pq.other_buf[pq.other_len .. pq.other_len + u8_len], u8_buf[0..u8_len]);
                    pq.other_len += u8_len;
                }
            }
            return;
        }

        const total_q_opts = pq.options.items.len + 1; // +1 for "Other..."
        if (key.matches(vaxis.Key.escape, .{})) {
            var id_copy_buf: [32]u8 = undefined;
            const qid_len = pq.question_id_len;
            @memcpy(id_copy_buf[0..qid_len], pq.question_id_buf[0..qid_len]);
            try sendQuestionRespondRpc(l0, client, state, id_copy_buf[0..qid_len], "", true);
            state.setNotice("question cancelled");
            return;
        }
        if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
            pq.selected_idx = if (pq.selected_idx > 0) pq.selected_idx - 1 else total_q_opts - 1;
            return;
        }
        if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
            pq.selected_idx = (pq.selected_idx + 1) % total_q_opts;
            return;
        }
        if (key.matches(' ', .{}) and !key.mods.ctrl and !key.mods.alt) {
            if (pq.selected_idx < pq.options.items.len) {
                if (pq.multi_select and pq.selected_idx < 32) {
                    pq.checked_mask ^= (@as(u32, 1) << @intCast(pq.selected_idx));
                }
            } else {
                pq.other_active = true;
            }
            return;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            if (pq.selected_idx >= pq.options.items.len) {
                pq.other_active = true;
                return;
            }
            var ans_w: std.Io.Writer.Allocating = .init(l0);
            defer ans_w.deinit();
            if (pq.multi_select) {
                var cnt: usize = 0;
                for (pq.options.items, 0..) |opt, idx| {
                    if (idx < 32 and (pq.checked_mask & (@as(u32, 1) << @intCast(idx))) != 0) {
                        if (cnt > 0) try ans_w.writer.writeAll(", ");
                        try ans_w.writer.writeAll(opt);
                        cnt += 1;
                    }
                }
                if (cnt == 0) try ans_w.writer.writeAll(pq.options.items[pq.selected_idx]);
            } else {
                try ans_w.writer.writeAll(pq.options.items[pq.selected_idx]);
            }
            var id_copy_buf: [32]u8 = undefined;
            const qid_len = pq.question_id_len;
            @memcpy(id_copy_buf[0..qid_len], pq.question_id_buf[0..qid_len]);
            try sendQuestionRespondRpc(l0, client, state, id_copy_buf[0..qid_len], ans_w.written(), false);
            state.setNotice("answer sent");
            return;
        }
        return;
    }

    // Priority modal capture 2: tool Approval / Escalation modal
    if (state.pending_approval != null) {
        var ap = &state.pending_approval.?;
        if (ap.deny_note_active) {
            if (key.matches(vaxis.Key.escape, .{})) {
                ap.deny_note_active = false;
                return;
            }
            if (key.matches(vaxis.Key.enter, .{})) {
                const aid = ap.approval_id;
                const note_copy = try l0.dupe(u8, ap.denyNote());
                defer l0.free(note_copy);
                try sendApprovalResolveRpc(l0, client, state, aid, "deny", note_copy);
                state.setNotice("tool denied");
                return;
            }
            if (key.matches(vaxis.Key.backspace, .{})) {
                if (ap.deny_note_len > 0) {
                    const prev = prevUtf8Boundary(ap.deny_note_buf[0..ap.deny_note_len], ap.deny_note_len);
                    @memset(ap.deny_note_buf[prev..ap.deny_note_len], 0);
                    ap.deny_note_len = prev;
                }
                return;
            }
            if (key.text) |txt| {
                if (txt.len > 0 and !key.mods.ctrl and !key.mods.alt and isAllowedInlineByte(txt[0])) {
                    const avail = ap.deny_note_buf.len - ap.deny_note_len;
                    const n = @min(txt.len, avail);
                    if (n > 0) {
                        @memcpy(ap.deny_note_buf[ap.deny_note_len .. ap.deny_note_len + n], txt[0..n]);
                        ap.deny_note_len += n;
                    }
                    return;
                }
            }
            if (!key.mods.ctrl and !key.mods.alt and isPrintableUnicodeScalar(key.codepoint)) {
                var u8_buf: [4]u8 = undefined;
                const u8_len = std.unicode.utf8Encode(key.codepoint, &u8_buf) catch 0;
                const avail = ap.deny_note_buf.len - ap.deny_note_len;
                if (u8_len > 0 and u8_len <= avail) {
                    @memcpy(ap.deny_note_buf[ap.deny_note_len .. ap.deny_note_len + u8_len], u8_buf[0..u8_len]);
                    ap.deny_note_len += u8_len;
                }
            }
            return;
        }

        if (!key.mods.ctrl and !key.mods.alt) {
            const opt_count: u8 = if (ap.is_escalation) 3 else 4;
            if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
                ap.selected_opt = if (ap.selected_opt > 0) ap.selected_opt - 1 else opt_count - 1;
                return;
            }
            if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
                ap.selected_opt = (ap.selected_opt + 1) % opt_count;
                return;
            }
            if (key.matches('y', .{})) {
                try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "allow_once", null);
                state.setNotice("allowed once");
                return;
            }
            if (key.matches('a', .{}) and !ap.is_escalation) {
                try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "allow_session", null);
                state.setNotice("allowed for session");
                return;
            }
            if (key.matches('n', .{}) or key.matches(vaxis.Key.escape, .{})) {
                try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "deny", null);
                state.setNotice("tool denied");
                return;
            }
            if (key.matches('d', .{})) {
                ap.selected_opt = opt_count - 1;
                ap.deny_note_active = true;
                return;
            }
            if (key.matches(vaxis.Key.enter, .{})) {
                if (ap.is_escalation) {
                    switch (ap.selected_opt) {
                        0 => {
                            try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "allow_once", null);
                            state.setNotice("allowed once");
                        },
                        1 => {
                            try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "deny", null);
                            state.setNotice("tool denied");
                        },
                        else => {
                            ap.deny_note_active = true;
                        },
                    }
                } else {
                    switch (ap.selected_opt) {
                        0 => {
                            try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "allow_once", null);
                            state.setNotice("allowed once");
                        },
                        1 => {
                            try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "allow_session", null);
                            state.setNotice("allowed for session");
                        },
                        2 => {
                            try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "deny", null);
                            state.setNotice("tool denied");
                        },
                        else => {
                            ap.deny_note_active = true;
                        },
                    }
                }
                return;
            }
        }
        return;
    }

    // Ctrl+P: toggle Command Data Panel
    if (key.matches('p', .{ .ctrl = true })) {
        if (state.panel.open) {
            state.panel.open = false;
        } else {
            state.panel.openTab(.config);
        }
        return;
    }

    // Ctrl+L: force redraw
    if (key.matches('l', .{ .ctrl = true })) {
        vx.queueRefresh();
        return;
    }

    // Ctrl+T: cycle local turn fold mode (auto -> all -> off)
    if (key.matches('t', .{ .ctrl = true })) {
        state.turn_fold = state.turn_fold.next();
        state.clearFoldOverrides();
        const tf_str = @tagName(state.turn_fold);
        var nbuf: [32]u8 = undefined;
        var nw: std.Io.Writer = .fixed(&nbuf);
        nw.print("turns: {s}", .{tf_str}) catch {};
        state.setNotice(nbuf[0..nw.end]);
        return;
    }

    // Ctrl+Y: OSC 52 copy latest text
    if (key.matches('y', .{ .ctrl = true })) {
        if (state.md.lines.items.len > 0) {
            const last = state.md.lines.items[state.md.lines.items.len - 1].text;
            vx.copyToSystemClipboard(tty_w, last, l0) catch {};
            state.setNotice("copied (OSC 52)");
        }
        return;
    }

    // Shift+Tab: cycle permission mode
    if (key.matches(vaxis.Key.tab, .{ .shift = true }) and !state.panel.open) {
        const perm_field = state.panel.fieldPtr(.permission_mode);
        perm_field.selected_opt = (perm_field.selected_opt + 1) % perm_field.options.len;
        state.setNotice(perm_field.value());
        try sendConfigSetRpc(l0, client, state, "permission_mode", perm_field.value());
        return;
    }

    // Alt+E: cycle effort (locked to off when active model doesn't support reasoning)
    if (key.matches('e', .{ .alt = true })) {
        if (!state.active_supports_reasoning) {
            state.setEffortIdxByStr("off");
            state.setNotice("effort locked: off (no reasoning)");
            return;
        }
        const effort_field = state.panel.fieldPtr(.effort);
        effort_field.selected_opt = (effort_field.selected_opt + 1) % effort_field.options.len;
        state.setNotice(effort_field.value());
        try sendModelSelectRpc(l0, client, state, state.activeModel(), effort_field.value());
        return;
    }

    // Command Data Panel focus capture
    if (state.panel.open) {
        if (state.panel.tab == .config and state.inline_edit_active) {
            // `@` reference popup navigation & completion
            if (isAtPopupOpen(state)) {
                const at_q = findActiveAtQuery(state.composer.items, state.cursor).?;
                var matches: [Layout.at_popup_candidates_cap]usize = undefined;
                const mcount = filterAtCandidates(state.at_candidates.items, at_q.query, &matches);
                state.at_popup_vp.total_items = mcount;
                state.at_popup_vp.ensureVisible(Layout.at_popup_max_rows);

                if (key.matches(vaxis.Key.up, .{})) {
                    state.at_popup_vp.moveUp(Layout.at_popup_max_rows);
                    return;
                }
                if (key.matches(vaxis.Key.down, .{})) {
                    state.at_popup_vp.moveDown(Layout.at_popup_max_rows);
                    return;
                }
                if (key.matches(vaxis.Key.escape, .{})) {
                    state.at_popup_dismissed = true;
                    return;
                }
                if ((key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.enter, .{})) and mcount > 0) {
                    const picked = state.at_candidates.items[matches[state.at_popup_vp.selected]];
                    try applyAtCandidate(l0, &state.composer, &state.cursor, at_q, picked.name);
                    state.at_popup_vp.selected = 0;
                    state.at_popup_vp.scroll_offset = 0;
                    state.at_popup_dismissed = false;
                    return;
                }
            }

            if (key.matches(vaxis.Key.escape, .{})) {
                if (state.inline_edit_buf.items.len > 0) @memset(state.inline_edit_buf.items, 0);
                state.inline_edit_buf.clearRetainingCapacity();
                state.inline_edit_active = false;
                state.inline_edit_field = null;
                state.panel.setStatusSlot("Edit cancelled");
                return;
            }
            if (key.matches(vaxis.Key.enter, .{})) {
                const edited = std.mem.trim(u8, state.inline_edit_buf.items, " \t\r\n");
                if (edited.len > 0) {
                    if (state.inline_edit_field) |edit_id| switch (edit_id) {
                        .provider_base_url => {
                            state.setBaseUrlBuf(edited);
                            try sendProviderSetRpc(l0, client, state, state.activeBaseUrl(), null);
                            state.panel.setStatusSlot("Updating provider.base_url & refreshing...");
                        },
                        .provider_api_key => {
                            state.has_api_key = true;
                            try sendProviderSetRpc(l0, client, state, state.activeBaseUrl(), edited);
                            state.panel.setStatusSlot("Updating provider.api_key & refreshing...");
                        },
                        else => {},
                    };
                }
                if (state.inline_edit_buf.items.len > 0) @memset(state.inline_edit_buf.items, 0);
                state.inline_edit_buf.clearRetainingCapacity();
                state.inline_edit_active = false;
                state.inline_edit_field = null;
                return;
            }
            if (key.matches(vaxis.Key.backspace, .{})) {
                if (state.inline_edit_buf.items.len > 0) {
                    const prev = prevUtf8Boundary(state.inline_edit_buf.items, state.inline_edit_buf.items.len);
                    @memset(state.inline_edit_buf.items[prev..], 0);
                    state.inline_edit_buf.items.len = prev;
                }
                return;
            }
            if (key.text) |txt| {
                if (txt.len > 0 and !key.mods.ctrl and !key.mods.alt and isAllowedInlineByte(txt[0])) {
                    try state.inline_edit_buf.appendSlice(l0, txt);
                    return;
                }
            }
            if (!key.mods.ctrl and !key.mods.alt and isPrintableUnicodeScalar(key.codepoint)) {
                var u8_buf: [4]u8 = undefined;
                const u8_len = std.unicode.utf8Encode(key.codepoint, &u8_buf) catch 0;
                if (u8_len > 0) try state.inline_edit_buf.appendSlice(l0, u8_buf[0..u8_len]);
            }
            return;
        }

        if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
            state.panel.open = false;
            return;
        }
        if (key.matches(vaxis.Key.tab, .{ .shift = true })) {
            state.panel.prevTab();
            if (state.panel.tab == .jobs) sendJobsListRpc(client, state);
            return;
        }
        if (key.matches(vaxis.Key.tab, .{})) {
            state.panel.nextTab();
            if (state.panel.tab == .jobs) sendJobsListRpc(client, state);
            return;
        }
        if (key.codepoint >= '1' and key.codepoint <= '5' and !key.mods.ctrl and !key.mods.alt) {
            const idx: u8 = @intCast(key.codepoint - '1');
            state.panel.openTab(@fromBackingInt(@intCast(idx)));
            if (state.panel.tab == .jobs) sendJobsListRpc(client, state);
            return;
        }
        if (state.panel.tab == .config) {
            if (key.matches('r', .{}) and !key.mods.ctrl and !key.mods.alt) {
                state.req_models_refresh = client.request("models/refresh", "{}") catch null;
                state.panel.setStatusSlot("Refreshing /v1/models...");
                state.setNotice("refreshing models");
                return;
            }
            const field_id = ConfigFieldId.fromIdx(state.panel.config_vp.selected);
            if (key.matches(vaxis.Key.enter, .{})) {
                if (field_id) |fid| {
                    if (fid == .provider_base_url or fid == .provider_api_key) {
                        if (state.inline_edit_buf.items.len > 0) @memset(state.inline_edit_buf.items, 0);
                        state.inline_edit_buf.clearRetainingCapacity();
                        if (fid == .provider_base_url) {
                            try state.inline_edit_buf.appendSlice(l0, state.activeBaseUrl());
                            state.panel.setStatusSlot("Editing base_url (Enter save | Esc cancel)");
                        } else {
                            state.panel.setStatusSlot("Enter API key (Enter save | Esc cancel)");
                        }
                        state.inline_edit_field = fid;
                        state.inline_edit_active = true;
                    } else {
                        try stepConfigField(l0, client, state, field_id, 1);
                    }
                }
                return;
            }
            if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
                state.panel.config_vp.moveUpWrap(state.panel.bodyRows());
            } else if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
                state.panel.config_vp.moveDownWrap(state.panel.bodyRows());
            } else if (key.matches(vaxis.Key.left, .{}) or key.matches(vaxis.Key.right, .{})) {
                const delta: i8 = if (key.matches(vaxis.Key.right, .{})) 1 else -1;
                try stepConfigField(l0, client, state, field_id, delta);
            }
        } else if (state.panel.tab == .jobs) {
            state.panel.jobs_vp.total_items = state.jobs.items.len;
            if (key.matches('r', .{}) and !key.mods.ctrl and !key.mods.alt) {
                sendJobsListRpc(client, state);
                state.panel.setStatusSlot("Refreshing jobs...");
            } else if (key.matches('x', .{}) and !key.mods.ctrl and !key.mods.alt and state.jobs.items.len > 0) {
                const jidx = @min(state.panel.jobs_vp.selected, state.jobs.items.len - 1);
                const job = state.jobs.items[jidx];
                try sendJobsKillRpc(l0, client, state, job.id);
                state.panel.setStatusSlot("Kill signal sent (-pgid)");
            } else if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
                state.panel.jobs_vp.moveUpWrap(state.panel.bodyRows());
            } else if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
                state.panel.jobs_vp.moveDownWrap(state.panel.bodyRows());
            }
        } else if (state.panel.tab.isReadOnly()) {
            if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
                state.panel.readonly_vp.scrollBy(-1, state.panel.bodyRows());
            } else if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
                state.panel.readonly_vp.scrollBy(1, state.panel.bodyRows());
            }
        }
        return;
    }

    // Running queue focus (Ctrl+Q or Up on empty composer)
    if (state.queue.focused) {
        // `@` reference popup navigation & completion
        if (isAtPopupOpen(state)) {
            const at_q = findActiveAtQuery(state.composer.items, state.cursor).?;
            var matches: [Layout.at_popup_candidates_cap]usize = undefined;
            const mcount = filterAtCandidates(state.at_candidates.items, at_q.query, &matches);
            state.at_popup_vp.total_items = mcount;
            state.at_popup_vp.ensureVisible(Layout.at_popup_max_rows);

            if (key.matches(vaxis.Key.up, .{})) {
                state.at_popup_vp.moveUpWrap(Layout.at_popup_max_rows);
                return;
            }
            if (key.matches(vaxis.Key.down, .{})) {
                state.at_popup_vp.moveDownWrap(Layout.at_popup_max_rows);
                return;
            }
            if (key.matches(vaxis.Key.escape, .{})) {
                state.at_popup_dismissed = true;
                return;
            }
            if ((key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.enter, .{})) and mcount > 0) {
                const picked = state.at_candidates.items[matches[state.at_popup_vp.selected]];
                try applyAtCandidate(l0, &state.composer, &state.cursor, at_q, picked.name);
                state.at_popup_vp.selected = 0;
                state.at_popup_vp.scroll_offset = 0;
                state.at_popup_dismissed = false;
                return;
            }
        }

        if (key.matches(vaxis.Key.escape, .{})) {
            state.queue.focused = false;
            return;
        }
        if (key.matches(vaxis.Key.up, .{})) {
            state.queue.viewport.moveUpWrap(Layout.queue_visible_rows);
            return;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            state.queue.viewport.moveDownWrap(Layout.queue_visible_rows);
            return;
        }
        if (key.matches(vaxis.Key.tab, .{})) {
            if (state.queue.cycleSelectedMode()) |m| state.setNotice(m.badge());
            return;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            switch (state.queue.activateSelected(l0)) {
                .edit_in_composer => |text| {
                    defer l0.free(text);
                    state.composer.clearRetainingCapacity();
                    try state.composer.appendSlice(l0, text);
                    state.cursor = state.composer.items.len;
                    state.queue.focused = false;
                    state.setNotice("editing queued item");
                },
                .cancelled => state.setNotice("queued item removed"),
                .none => {},
            }
            return;
        }
        return;
    }

    if ((key.matches('q', .{ .ctrl = true }) or (key.matches(vaxis.Key.up, .{}) and state.composer.items.len == 0)) and
        state.queue.items.items.len > 0)
    {
        state.queue.focused = true;
        return;
    }

    // Slash command popup navigation & completion
    if (isSlashPopupOpen(state)) {
        var matches: [BUILTIN_SLASH_COMMANDS.len]SlashCommandSpec = undefined;
        const mcount = filterSlashCommands(state.composer.items, &matches);
        state.slash_popup_vp.total_items = mcount;
        state.slash_popup_vp.ensureVisible(Layout.slash_popup_max_rows);

        if (key.matches(vaxis.Key.up, .{})) {
            state.slash_popup_vp.moveUpWrap(Layout.slash_popup_max_rows);
            return;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            state.slash_popup_vp.moveDownWrap(Layout.slash_popup_max_rows);
            return;
        }
        if (key.matches(vaxis.Key.escape, .{})) {
            state.slash_popup_dismissed = true;
            return;
        }
        if (key.matches(vaxis.Key.tab, .{}) and mcount > 0) {
            const picked = matches[state.slash_popup_vp.selected];
            state.composer.clearRetainingCapacity();
            try state.composer.append(l0, '/');
            try state.composer.appendSlice(l0, picked.name);
            if (picked.args_hint.len > 0) try state.composer.append(l0, ' ');
            state.cursor = state.composer.items.len;
            state.slash_arg_dismissed = false;
            state.slash_arg_vp.selected = 0;
            state.slash_arg_vp.scroll_offset = 0;
            if (picked.id == .resume_cmd) sendSessionsListRpc(client, state);
            return;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            const text = std.mem.trim(u8, state.composer.items, " \t\r\n");
            const picked_spec: ?SlashCommandSpec = if (resolveSlashCommand(text)) |s|
                s.spec
            else if (mcount > 0)
                matches[state.slash_popup_vp.selected]
            else
                null;
            if (picked_spec) |sp| {
                if (slashCmdHasArgPicker(sp.id)) {
                    state.composer.clearRetainingCapacity();
                    try state.composer.append(l0, '/');
                    try state.composer.appendSlice(l0, sp.name);
                    try state.composer.append(l0, ' ');
                    state.cursor = state.composer.items.len;
                    state.slash_popup_dismissed = false;
                    state.slash_arg_dismissed = false;
                    state.slash_arg_vp.selected = 0;
                    state.slash_arg_vp.scroll_offset = 0;
                    if (sp.id == .resume_cmd) sendSessionsListRpc(client, state);
                    return;
                }
                try executeSlashCommand(l0, vx, tty_w, client, state, .{ .spec = sp, .args = "" });
                state.composer.clearRetainingCapacity();
                state.cursor = 0;
                state.slash_popup_dismissed = false;
                return;
            }
        }
    }

    // Slash argument option picker (`/model `, `/thinking `, `/permissions `, `/theme `, `/resume `)
    if (isSlashArgPopupOpen(state)) {
        const arg_ctx = findActiveSlashArgContext(state.composer.items).?;
        var arg_arena: std.heap.ArenaAllocator = .init(l0);
        defer arg_arena.deinit();
        const opts = try collectSlashArgOptions(arg_arena.allocator(), state, arg_ctx);
        state.slash_arg_vp.total_items = opts.len;
        state.slash_arg_vp.ensureVisible(Layout.slash_popup_max_rows);

        if (key.matches(vaxis.Key.up, .{})) {
            state.slash_arg_vp.moveUpWrap(Layout.slash_popup_max_rows);
            return;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            state.slash_arg_vp.moveDownWrap(Layout.slash_popup_max_rows);
            return;
        }
        if (key.matches(vaxis.Key.escape, .{})) {
            state.slash_arg_dismissed = true;
            return;
        }
        if (key.matches(vaxis.Key.tab, .{}) and opts.len > 0) {
            const picked = opts[state.slash_arg_vp.selected];
            state.composer.clearRetainingCapacity();
            try state.composer.append(l0, '/');
            try state.composer.appendSlice(l0, arg_ctx.cmd_name);
            try state.composer.append(l0, ' ');
            try state.composer.appendSlice(l0, picked.value);
            state.cursor = state.composer.items.len;
            return;
        }
        if (key.matches(vaxis.Key.enter, .{}) and opts.len > 0) {
            const picked = opts[state.slash_arg_vp.selected];
            const val_dup = try l0.dupe(u8, picked.value);
            defer l0.free(val_dup);
            const cmd_spec = resolveSlashCommand(try arg_arena.allocator().print("/{s}", .{arg_ctx.cmd_name})).?.spec;
            try executeSlashCommand(l0, vx, tty_w, client, state, .{ .spec = cmd_spec, .args = val_dup });
            state.composer.clearRetainingCapacity();
            state.cursor = 0;
            state.slash_popup_dismissed = false;
            state.slash_arg_dismissed = false;
            state.slash_arg_vp.selected = 0;
            state.slash_arg_vp.scroll_offset = 0;
            return;
        }
    }

    // `@` reference popup navigation & completion
    if (isAtPopupOpen(state)) {
        const at_q = findActiveAtQuery(state.composer.items, state.cursor).?;
        var matches: [Layout.at_popup_candidates_cap]usize = undefined;
        const mcount = filterAtCandidates(state.at_candidates.items, at_q.query, &matches);
        state.at_popup_vp.total_items = mcount;
        state.at_popup_vp.ensureVisible(Layout.at_popup_max_rows);

        if (key.matches(vaxis.Key.up, .{})) {
            state.at_popup_vp.moveUpWrap(Layout.at_popup_max_rows);
            return;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            state.at_popup_vp.moveDownWrap(Layout.at_popup_max_rows);
            return;
        }
        if (key.matches(vaxis.Key.escape, .{})) {
            state.at_popup_dismissed = true;
            return;
        }
        if ((key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.enter, .{})) and mcount > 0) {
            const picked = state.at_candidates.items[matches[state.at_popup_vp.selected]];
            try applyAtCandidate(l0, &state.composer, &state.cursor, at_q, picked.name);
            state.at_popup_vp.selected = 0;
            state.at_popup_vp.scroll_offset = 0;
            state.at_popup_dismissed = false;
            return;
        }
    }

    if (key.matches(vaxis.Key.escape, .{})) {
        if (state.is_running) {
            _ = client.request("turn/interrupt", "{}") catch {};
            state.setNotice("interrupted");
            return;
        }
        state.esc_count += 1;
        if (state.esc_count >= 2) {
            state.esc_count = 0;
            if (state.composer.items.len > 0) {
                state.composer.clearRetainingCapacity();
                state.cursor = 0;
                state.slash_popup_dismissed = false;
                state.setNotice("draft cleared");
            } else {
                _ = client.request("session/rewind", "{\"turn_idx\":0,\"restore_files\":false}") catch {};
                state.setNotice("rewind requested");
            }
        }
        return;
    }
    state.esc_count = 0;

    if (key.matches(vaxis.Key.backspace, .{})) {
        const at_open = isAtPopupOpen(state);
        if (deleteComposerAtCursor(&state.composer, &state.cursor, .backspace, at_open)) {
            state.history_idx = null;
            state.slash_popup_dismissed = false;
            state.slash_popup_vp.selected = 0;
            state.slash_popup_vp.scroll_offset = 0;
            state.slash_arg_dismissed = false;
            state.slash_arg_vp.selected = 0;
            state.slash_arg_vp.scroll_offset = 0;
            state.at_popup_dismissed = false;
            state.at_popup_vp.selected = 0;
            state.at_popup_vp.scroll_offset = 0;
        }
        return;
    }
    if (key.matches(vaxis.Key.delete, .{})) {
        const at_open = isAtPopupOpen(state);
        if (deleteComposerAtCursor(&state.composer, &state.cursor, .delete, at_open)) {
            state.history_idx = null;
            state.slash_popup_dismissed = false;
            state.slash_popup_vp.selected = 0;
            state.slash_popup_vp.scroll_offset = 0;
            state.slash_arg_dismissed = false;
            state.slash_arg_vp.selected = 0;
            state.slash_arg_vp.scroll_offset = 0;
            state.at_popup_dismissed = false;
            state.at_popup_vp.selected = 0;
            state.at_popup_vp.scroll_offset = 0;
        }
        return;
    }
    if (key.matches('a', .{ .ctrl = true }) or key.matches(vaxis.Key.home, .{})) {
        state.cursor = currentLineBounds(state.composer.items, state.cursor).start;
        return;
    }
    if (key.matches('e', .{ .ctrl = true }) or key.matches(vaxis.Key.end, .{})) {
        state.cursor = currentLineBounds(state.composer.items, state.cursor).end;
        return;
    }
    if (key.matches('u', .{ .ctrl = true })) {
        const bounds = currentLineBounds(state.composer.items, state.cursor);
        if (state.cursor > bounds.start) {
            try state.composer.replaceRange(l0, bounds.start, state.cursor - bounds.start, "");
            state.cursor = bounds.start;
            state.history_idx = null;
        }
        return;
    }
    if (key.matches('k', .{ .ctrl = true })) {
        const bounds = currentLineBounds(state.composer.items, state.cursor);
        if (bounds.end > state.cursor) {
            try state.composer.replaceRange(l0, state.cursor, bounds.end - state.cursor, "");
            state.history_idx = null;
        }
        return;
    }
    if (key.matches('w', .{ .ctrl = true })) {
        if (state.cursor > 0) {
            const bounds = currentLineBounds(state.composer.items, state.cursor);
            var start = state.cursor;
            while (start > bounds.start and isWhitespace(state.composer.items[start - 1])) : (start -= 1) {}
            while (start > bounds.start and !isWhitespace(state.composer.items[start - 1])) : (start = prevUtf8Boundary(state.composer.items, start)) {}
            try state.composer.replaceRange(l0, start, state.cursor - start, "");
            state.cursor = start;
            state.history_idx = null;
            state.at_popup_dismissed = false;
        }
        return;
    }
    if (key.matches(vaxis.Key.up, .{})) {
        if (moveCursorVertical(state.composer.items, state.cursor, -1)) |new_cur| {
            state.cursor = new_cur;
            return;
        }
        if (state.history.items.len > 0) {
            if (state.history_idx == null) {
                state.history_draft.clearRetainingCapacity();
                try state.history_draft.appendSlice(l0, state.composer.items);
                state.history_idx = state.history.items.len - 1;
            } else if (state.history_idx.? > 0) {
                state.history_idx.? -= 1;
            }
            state.composer.clearRetainingCapacity();
            try state.composer.appendSlice(l0, state.history.items[state.history_idx.?]);
            state.cursor = state.composer.items.len;
        }
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        if (moveCursorVertical(state.composer.items, state.cursor, 1)) |new_cur| {
            state.cursor = new_cur;
            return;
        }
        if (state.history_idx) |hidx| {
            state.composer.clearRetainingCapacity();
            if (hidx + 1 < state.history.items.len) {
                state.history_idx = hidx + 1;
                try state.composer.appendSlice(l0, state.history.items[hidx + 1]);
            } else {
                state.history_idx = null;
                try state.composer.appendSlice(l0, state.history_draft.items);
            }
            state.cursor = state.composer.items.len;
        }
        return;
    }
    if (key.matches(vaxis.Key.left, .{}) and state.cursor > 0) {
        state.cursor = prevUtf8Boundary(state.composer.items, state.cursor);
        return;
    }
    if (key.matches(vaxis.Key.right, .{}) and state.cursor < state.composer.items.len) {
        state.cursor = nextUtf8Boundary(state.composer.items, state.cursor);
        return;
    }
    if (key.matches(vaxis.Key.page_up, .{})) {
        state.auto_scroll = false;
        state.timeline_vp.scrollBy(-Layout.page_scroll_step, state.last_body_rows);
        return;
    }
    if (key.matches(vaxis.Key.page_down, .{})) {
        state.timeline_vp.scrollBy(Layout.page_scroll_step, state.last_body_rows);
        if (state.timeline_vp.total_items <= state.last_body_rows or
            state.timeline_vp.scroll_offset + state.last_body_rows >= state.timeline_vp.total_items)
        {
            state.auto_scroll = true;
        }
        return;
    }

    if (key.matches(vaxis.Key.enter, .{ .shift = true }) or
        key.matches(vaxis.Key.enter, .{ .alt = true }) or
        key.matches('j', .{ .ctrl = true }))
    {
        try state.composer.insert(l0, state.cursor, '\n');
        state.cursor += 1;
        state.history_idx = null;
        state.slash_popup_dismissed = false;
        state.at_popup_dismissed = false;
        return;
    }

    if (key.matches(vaxis.Key.enter, .{})) {
        if (state.in_paste) {
            try insertSanitizedText(l0, state, " ");
            return;
        }
        const text = std.mem.trim(u8, state.composer.items, " \t\r\n");
        if (text.len == 0) return;

        try state.pushHistory(l0, text);
        if (resolveSlashCommand(text)) |slash| {
            if (slash.args.len == 0 and slashCmdHasArgPicker(slash.spec.id)) {
                state.composer.clearRetainingCapacity();
                try state.composer.append(l0, '/');
                try state.composer.appendSlice(l0, slash.spec.name);
                try state.composer.append(l0, ' ');
                state.cursor = state.composer.items.len;
                state.slash_popup_dismissed = false;
                state.slash_arg_dismissed = false;
                state.slash_arg_vp.selected = 0;
                state.slash_arg_vp.scroll_offset = 0;
                if (slash.spec.id == .resume_cmd and state.sessions.items.len == 0) sendSessionsListRpc(client, state);
                return;
            }
            try executeSlashCommand(l0, vx, tty_w, client, state, slash);
        } else if (state.is_running) {
            try state.queue.enqueue(l0, text, null);
            state.setNotice("queued while running");
        } else {
            try sendPromptRpc(l0, client, text, state);
        }
        state.composer.clearRetainingCapacity();
        state.cursor = 0;
        state.slash_popup_dismissed = false;
        state.slash_arg_dismissed = false;
        state.slash_arg_vp.selected = 0;
        state.slash_arg_vp.scroll_offset = 0;
        state.at_popup_dismissed = false;
        return;
    }

    if (key.text) |txt| {
        if (txt.len > 0 and !key.mods.ctrl and !key.mods.alt and isAllowedInlineByte(txt[0])) {
            try insertSanitizedText(l0, state, txt);
            if (findActiveSlashArgContext(state.composer.items)) |ctx| {
                if (ctx.cmd_id == .resume_cmd and state.sessions.items.len == 0) sendSessionsListRpc(client, state);
            }
            return;
        }
    }
    if (!key.mods.ctrl and !key.mods.alt and isPrintableUnicodeScalar(key.codepoint)) {
        var u8_buf: [4]u8 = undefined;
        const u8_len = std.unicode.utf8Encode(key.codepoint, &u8_buf) catch 0;
        if (u8_len > 0) {
            try insertSanitizedText(l0, state, u8_buf[0..u8_len]);
            if (findActiveSlashArgContext(state.composer.items)) |ctx| {
                if (ctx.cmd_id == .resume_cmd and state.sessions.items.len == 0) sendSessionsListRpc(client, state);
            }
        }
    }
}

fn executeSlashCommand(
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    tty_w: *std.Io.Writer,
    client: *serve.Client,
    state: *TuiAppState,
    slash: ParsedSlashCommand,
) !void {
    switch (slash.spec.id) {
        .quit => state.should_quit = true,
        .model => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
                state.panel.config_vp.selected = ConfigFieldId.model.idx();
            } else if (std.mem.eql(u8, arg, "refresh")) {
                state.req_models_refresh = client.request("models/refresh", "{}") catch null;
                state.setNotice("refreshing models");
            } else {
                state.setActiveModelBuf(arg);
                state.syncSelectionToActiveModel();
                try sendModelSelectRpc(l0, client, state, arg, null);
                state.setNotice("model selected");
            }
        },
        .thinking => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
                state.panel.config_vp.selected = ConfigFieldId.effort.idx();
            } else if (!state.active_supports_reasoning) {
                state.setEffortIdxByStr("off");
                state.setNotice("effort locked: off");
            } else {
                state.setEffortIdxByStr(arg);
                try sendModelSelectRpc(l0, client, state, state.activeModel(), state.activeEffortStr());
                state.setNotice(state.activeEffortStr());
            }
        },
        .permissions => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
                state.panel.config_vp.selected = ConfigFieldId.permission_mode.idx();
            } else {
                const norm = normalizePermStr(arg);
                setFieldOptionByStr(state.panel.fieldPtr(.permission_mode), norm);
                state.setNotice(norm);
                try sendConfigSetRpc(l0, client, state, "permission_mode", norm);
            }
        },
        .config => state.panel.openTab(.config),
        .context => state.panel.openTab(.context),
        .jobs => {
            state.panel.openTab(.jobs);
            sendJobsListRpc(client, state);
        },
        .status => state.panel.openTab(.status),
        .help => state.panel.openTab(.help),
        .theme => {
            const tf = state.panel.fieldPtr(.theme);
            if (std.mem.eql(u8, slash.args, "light")) {
                tf.selected_opt = 1;
            } else if (std.mem.eql(u8, slash.args, "dark")) {
                tf.selected_opt = 0;
            } else {
                tf.selected_opt = (tf.selected_opt + 1) % tf.options.len;
            }
            state.theme_mode = resolveTheme(state.panel.currentTheme(), state.no_color);
            state.needs_full_refresh = true;
            state.setNotice(tf.value());
            try sendConfigSetRpc(l0, client, state, "tui.theme", tf.value());
        },
        .compact => {
            var w: std.Io.Writer.Allocating = .init(l0);
            defer w.deinit();
            try w.writer.writeAll("{\"focus\":");
            try std.json.Stringify.encodeJsonString(slash.args, .{}, &w.writer);
            try w.writer.writeByte('}');
            _ = try client.request("session/compact", w.written());
            state.setNotice("compact requested");
        },
        .fork => {
            _ = try client.request("session/rewind", "{\"turn_idx\":0,\"restore_files\":false}");
            state.setNotice("fork requested");
        },
        .new => {
            state.pacer.clearRetainingCapacity();
            state.ticker_active.store(false, .release);
            state.md.reset(l0);
            state.clearFoldOverrides();
            state.pending_approval = null;
            if (state.pending_question) |*pq| {
                pq.deinit(l0);
                state.pending_question = null;
            }
            state.prompt_tokens = 0;
            state.cached_tokens = 0;
            state.completion_tokens = 0;
            state.ctx_pct = 0;
            state.kv_pct = 0;
            state.tok_per_sec = 0;
            state.stream_bytes = 0;
            _ = try client.request("session/new", "{}");
            sendSessionsListRpc(client, state);
            state.setNotice("new session");
        },
        .resume_cmd => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                sendSessionsListRpc(client, state);
                state.composer.clearRetainingCapacity();
                try state.composer.appendSlice(l0, "/resume ");
                state.cursor = state.composer.items.len;
                state.slash_arg_dismissed = false;
                state.slash_arg_vp.selected = 0;
                state.slash_arg_vp.scroll_offset = 0;
            } else {
                try sendSessionResumeRpc(l0, client, state, arg);
                state.setNotice("resuming session");
            }
        },
        .copy => {
            if (state.md.lines.items.len > 0) {
                vx.copyToSystemClipboard(tty_w, state.md.lines.items[state.md.lines.items.len - 1].text, l0) catch {};
                state.setNotice("copied");
            }
        },
        .reload => {
            state.req_ext_reload = client.request("ext/reload", "{}") catch null;
            state.req_ext_list = client.request("ext/list", "{}") catch null;
            state.setNotice("reloading skills");
        },
    }
}

fn formatDurationCompact(buf: []u8, dur_ms: u64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (dur_ms < 60_000) {
        const secs = dur_ms / 1000;
        const tenths = (dur_ms % 1000) / 100;
        w.print("{d}.{d}s", .{ secs, tenths }) catch {};
    } else {
        const mins = dur_ms / 60_000;
        const secs = (dur_ms % 60_000) / 1000;
        w.print("{d}m {d}s", .{ mins, secs }) catch {};
    }
    return buf[0..w.end];
}

const ActivityRunStats = struct {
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

fn accumulateThinkingSeg(stats: *ActivityRunStats, seg: ThinkingSegment, now_ms: i64) void {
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

fn writeActivityTokCount(w: *std.Io.Writer, stats: ActivityRunStats) void {
    if (stats.all_think_exact) {
        w.print("{d} tok", .{stats.think_exact_tok}) catch {};
    } else {
        w.print("~{d} tok", .{stats.think_exact_tok + stats.think_est_tok}) catch {};
    }
}

fn classifyToolCategory(stats: *ActivityRunStats, name: []const u8, kind: LineKind) void {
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

fn isActivityLineKind(kind: LineKind) bool {
    return kind == .thinking or kind == .tool_running or kind == .tool_ok or kind == .tool_err or kind == .tool_output;
}

fn summarizeActivityRange(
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

fn formatThinkingHeader(alloc: std.mem.Allocator, stats: ActivityRunStats, folded: bool, streaming_only: bool) ![]const u8 {
    var dur_buf: [32]u8 = undefined;
    const dur_str = formatDurationCompact(&dur_buf, stats.think_dur_ms);
    var tok_buf: [32]u8 = undefined;
    var tw: std.Io.Writer = .fixed(&tok_buf);
    writeActivityTokCount(&tw, stats);
    const tok_str = tok_buf[0..tw.end];

    if (folded) {
        if (streaming_only) {
            return alloc.print("▸ ◇ Thinking · {s} · {s} · streaming", .{ dur_str, tok_str });
        }
        return alloc.print("▸ ◇ Thinking · {s} · {s} · {d} lines", .{ dur_str, tok_str, stats.think_line_count });
    }
    if (stats.has_thinking) {
        return alloc.print("▾ ◇ Thinking · {s} · {s}", .{ dur_str, tok_str });
    }
    return alloc.dupe(u8, "▾ ◇ Thinking");
}

fn formatCollapsedActivityHeader(alloc: std.mem.Allocator, stats: ActivityRunStats, expanded: bool) ![]const u8 {
    var dur_buf: [32]u8 = undefined;
    const dur_str = formatDurationCompact(&dur_buf, stats.think_dur_ms);
    var tok_buf: [32]u8 = undefined;
    var tw: std.Io.Writer = .fixed(&tok_buf);
    writeActivityTokCount(&tw, stats);
    const tok_str = tok_buf[0..tw.end];

    if (stats.total_tools == 0) {
        if (expanded) return alloc.print("▾ ◇ Thinking · {s} · {s}", .{ dur_str, tok_str });
        return alloc.print("▸ ◇ Thinking · {s} · {s}", .{ dur_str, tok_str });
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    if (expanded) {
        try w.writeAll("▾ Activity");
    } else if (stats.running > 0 or stats.any_think_active) {
        try w.writeAll("◐ Activity");
    } else if (stats.failed > 0) {
        try w.writeAll("✕ Activity");
    } else {
        try w.writeAll("▸ Activity");
    }
    if (stats.cmds > 0) try w.print(" · ran {d} {s}", .{ stats.cmds, if (stats.cmds == 1) "cmd" else "cmds" });
    if (stats.reads > 0) try w.print(" · read {d} {s}", .{ stats.reads, if (stats.reads == 1) "file" else "files" });
    if (stats.edits > 0) try w.print(" · edited {d} {s}", .{ stats.edits, if (stats.edits == 1) "file" else "files" });
    if (stats.searches > 0) try w.print(" · searched {d}", .{stats.searches});
    if (stats.others > 0) try w.print(" · {d} {s}", .{ stats.others, if (stats.others == 1) "tool" else "tools" });
    if (stats.failed > 0) try w.print(" · {d} failed", .{stats.failed});
    if (stats.has_thinking) try w.print(" · thought {s} ({s})", .{ dur_str, tok_str });
    return alloc.dupe(u8, out.written());
}

fn mixRgbColor(base: vaxis.Color, hi: vaxis.Color, num: u32, den: u32) vaxis.Color {
    if (den == 0 or num == 0) return base;
    const clamped = @min(num, den);
    switch (base) {
        .rgb => |b| switch (hi) {
            .rgb => |h| {
                const r: u8 = @intCast((@as(u32, b[0]) * (den - clamped) + @as(u32, h[0]) * clamped) / den);
                const g: u8 = @intCast((@as(u32, b[1]) * (den - clamped) + @as(u32, h[1]) * clamped) / den);
                const bl: u8 = @intCast((@as(u32, b[2]) * (den - clamped) + @as(u32, h[2]) * clamped) / den);
                return .{ .rgb = .{ r, g, bl } };
            },
            else => return base,
        },
        else => return base,
    }
}

fn renderShimmerText(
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
    const period: usize = @max(@as(usize, 12), total_cp + 8);
    const center: usize = phase % period;
    const base_fg: vaxis.Color = tokens.fg_muted;
    const hi_fg: vaxis.Color = tokens.accent;

    var col: u16 = col_off;
    var idx: usize = 0;
    var i: usize = 0;
    while (i < text.len and col < win.width) : (idx += 1) {
        const slen = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const next_i = @min(text.len, i + slen);
        const ch = text[i..next_i];
        const dist = if (idx >= center) idx - center else center - idx;
        const k: u32 = if (dist < 4) @intCast(4 - dist) else 0;
        var st = base_style;
        st.fg = mixRgbColor(base_fg, hi_fg, k, 4);
        _ = win.printSegment(.{ .text = ch, .style = st }, .{ .row_offset = row_off, .col_offset = col });
        col +|= win.gwidth(ch);
        i = next_i;
    }
}

fn makeFoldKey(kind_tag: u8, id: usize) u64 {
    return (@as(u64, kind_tag) << 48) | (@as(u64, id) & 0x0000_FFFF_FFFF_FFFF);
}

fn hasPathLikeExt(tok: []const u8) bool {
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

fn stripLineColSuffix(tok: []const u8) []const u8 {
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

fn resolveCandidateTokenUri(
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

fn trimTokenStartByte(c: u8) bool {
    return c == '(' or c == '[' or c == '<' or c == '"' or c == '\'' or c == '`';
}

fn trimTokenEndByte(c: u8) bool {
    return c == ')' or c == ']' or c == '>' or c == '"' or c == '\'' or c == '`' or
        c == '.' or c == ',' or c == ';' or c == '!' or c == '?';
}

fn detectLinksInText(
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

fn enrichSpansWithAutoLinks(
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

fn rebuildVisualRowCache(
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
    const has_pending_thinking = state.md.line_buf.items.len > 0 and state.md.previewCurrentLine() == .thinking;
    var last_turn_folded = false;

    for (turns.items) |t| {
        const turn_fk = makeFoldKey(1, t.turn_num);
        const default_turn_folded: bool = if (t.turn_num == 0) false else switch (state.turn_fold) {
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
                if (a_stats.total_tools > 0) {
                    const act_fk = makeFoldKey(2, li);
                    const default_act_collapse = (state.activity_group == .collapse and state.detail_level == .compact);
                    const act_override = if (li < expanded_act_until) null else state.fold_overrides.get(act_fk);
                    const act_collapsed = act_override orelse default_act_collapse;
                    if (act_collapsed and li >= expanded_act_until) {
                        if (tail_pending_seg != null) consumed_pending_thinking = true;
                        const is_act = (a_stats.any_think_active or a_stats.running > 0);
                        if (is_act) has_active_shimmer = true;
                        const raw_hdr = try formatCollapsedActivityHeader(ca, a_stats, false);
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
                        if (default_act_collapse and act_override == false) {
                            const raw_hdr = try formatCollapsedActivityHeader(ca, a_stats, true);
                            const hdr = try truncateUtf8ToWidth(ca, raw_hdr, body_text_w);
                            const lvl: u8 = if (a_stats.any_think_active or a_stats.running > 0) 0 else if (a_stats.failed > 0) 2 else 1;
                            try visual_rows.append(ca, .{
                                .vkind = .activity_summary,
                                .turn_num = t.turn_num,
                                .level = lvl,
                                .is_active = (lvl == 0),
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
                const default_folded_think = (state.detail_level != .verbose and state.activity_group != .expand);
                const folded_think = state.fold_overrides.get(think_fk) orelse default_folded_think;
                const raw_hdr = try formatThinkingHeader(ca, t_stats, folded_think, false);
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
                    const think_w: usize = @max(@as(usize, 8), body_text_w -| 2);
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
                const default_tool_folded = (state.detail_level == .compact and state.activity_group != .expand);
                const tool_folded = state.fold_overrides.get(tool_fk) orelse default_tool_folded;
                const expand_outputs = !tool_folded;
                const name_duped = try ca.dupe(u8, ln.text);
                const target_label = if (ln.tool_target.len > 0)
                    try ca.print("{s} ({s})", .{ name_duped, try ca.dupe(u8, ln.tool_target) })
                else
                    name_duped;
                const hdr_text = if (st_lvl == 0)
                    target_label
                else if (out_count > 0)
                    try ca.print("{s} · {d} {s}", .{ target_label, out_count, if (out_count == 1) "line" else "lines" })
                else
                    target_label;
                try visual_rows.append(ca, .{
                    .vkind = .tool_header,
                    .turn_num = t.turn_num,
                    .level = st_lvl,
                    .is_active = (st_lvl == 0),
                    .fold_key = if (st_lvl != 0 and out_count > 0) tool_fk else null,
                    .fold_is_folded = tool_folded,
                    .text = hdr_text,
                });

                if (expand_outputs and out_count > 0) {
                    const explicit_expanded = (state.fold_overrides.get(tool_fk) == false);
                    const show_limit: usize = if (state.detail_level == .verbose or explicit_expanded)
                        out_count
                    else
                        @min(out_count, Layout.normal_tool_preview_lines);
                    const out_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| 6);
                    var shown_rows: usize = 0;
                    for (lines_slice[li + 1 .. li + 1 + show_limit]) |oln| {
                        const o_owned = try ca.dupe(u8, oln.text);
                        const wrapped = try wrapTextToWidth(ca, o_owned, out_w);
                        for (wrapped) |chunk| {
                            const olinks = try detectLinksInText(ca, state.io_opt, ws_abs, chunk);
                            try visual_rows.append(ca, .{ .vkind = .tool_output, .turn_num = t.turn_num, .text = chunk, .links = olinks });
                            shown_rows += 1;
                        }
                    }
                    if (!explicit_expanded and state.detail_level != .verbose and out_count > Layout.normal_tool_preview_lines) {
                        const more_msg = try ca.print("… (+{d} more lines — click to expand)", .{out_count - Layout.normal_tool_preview_lines});
                        try visual_rows.append(ca, .{
                            .vkind = .tool_output,
                            .turn_num = t.turn_num,
                            .fold_key = tool_fk,
                            .fold_is_folded = true,
                            .text = more_msg,
                        });
                    } else if (shown_rows > 6) {
                        try visual_rows.append(ca, .{
                            .vkind = .tool_output,
                            .turn_num = t.turn_num,
                            .fold_key = tool_fk,
                            .fold_is_folded = false,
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
                for (tbl_rows) |tr| {
                    try visual_rows.append(ca, .{
                        .vkind = if (tr.is_sep) .table_sep else .table_cells,
                        .turn_num = t.turn_num,
                        .level = if (tr.is_header) 0 else 1,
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
                    const wrapped = try wrapTextToWidth(ca, raw_msg, u_w);
                    for (wrapped, 0..) |chunk, ci| {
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
                    if (state.detail_level != .compact or state.activity_group == .expand) {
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
                    try visual_rows.append(ca, .{ .vkind = .code_open, .turn_num = t.turn_num, .text = try ca.dupe(u8, ln.langSlice()) });
                },
                .code_fence_close => {
                    try visual_rows.append(ca, .{ .vkind = .code_close, .turn_num = t.turn_num });
                },
                .code_line => {
                    const code_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| 2);
                    const c_owned = try ca.dupe(u8, ln.text);
                    var ctoks: [Layout.max_code_tokens_per_line]CodeToken = undefined;
                    const ccount = tokenizeCodeLine(c_owned, &ctoks);
                    const wrows = try wrapCodeTokensToWidth(ca, ctoks[0..ccount], code_w);
                    for (wrows) |crow| {
                        try visual_rows.append(ca, .{ .vkind = .code_line, .turn_num = t.turn_num, .code_tokens = crow });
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
                    const h_w: usize = @max(@as(usize, 8), body_text_w -| pfx_len);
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
                    const bq_w: usize = @max(@as(usize, 8), body_text_w -| 2);
                    const bq_owned = try ca.dupe(u8, ln.text);
                    const spans = try enrichSpansWithAutoLinks(ca, state.io_opt, ws_abs, try parseInlineMarkdown(ca, bq_owned));
                    const wrows = try wrapSpansToWidth(ca, spans, bq_w);
                    for (wrows) |srow| {
                        try visual_rows.append(ca, .{ .vkind = .blockquote, .turn_num = t.turn_num, .prefix = "│ ", .spans = srow });
                    }
                },
                .bullet_list, .ordered_list => {
                    const list_owned = try ca.dupe(u8, ln.text);
                    const split_res = splitListMarker(list_owned, ln.kind == .bullet_list);
                    const marker_cols = utf8DisplayWidth(split_res.marker);
                    const item_w: usize = @max(@as(usize, 8), body_text_w -| marker_cols);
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
                        const wrows = try wrapSpansToWidth(ca, spans, body_text_w);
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
        if (pend_act_collapsed) {
            const hdr = try truncateUtf8ToWidth(ca, try formatCollapsedActivityHeader(ca, p_stats, false), body_text_w);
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
            const folded_think = state.fold_overrides.get(pend_think_fk) orelse (state.detail_level != .verbose and state.activity_group != .expand);
            const hdr = try truncateUtf8ToWidth(ca, try formatThinkingHeader(ca, p_stats, folded_think, true), body_text_w);
            try visual_rows.append(ca, .{
                .vkind = .thinking_header,
                .turn_num = total_turns,
                .is_active = is_act,
                .fold_key = pend_think_fk,
                .fold_is_folded = folded_think,
                .text = hdr,
            });
            if (!folded_think) {
                const wrapped = try wrapTextToWidth(ca, raw_p, @max(@as(usize, 8), body_text_w -| 2));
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

fn rebuildTailRows(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    body_text_w: usize,
    card_w: u16,
) !void {
    const pend_kind = state.md.previewCurrentLine();
    if (state.md.line_buf.items.len == 0 or pend_kind == .thinking or state.row_cache.last_turn_folded) {
        state.row_cache.tail_rows = &.{};
        state.row_cache.tail_valid = false;
        return;
    }
    if (state.row_cache.tail_valid and
        state.row_cache.tail_generation == state.md.content_generation and
        state.row_cache.tail_body_w == body_text_w and
        state.row_cache.tail_card_w == card_w)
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
            const code_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| 2);
            var ctoks: [Layout.max_code_tokens_per_line]CodeToken = undefined;
            const ccount = tokenizeCodeLine(raw_p, &ctoks);
            const wrows = try wrapCodeTokensToWidth(ta, ctoks[0..ccount], code_w);
            for (wrows) |crow| {
                try tail_list.append(ta, .{ .vkind = .code_line, .turn_num = total_turns, .code_tokens = crow });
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
            const wrows = try wrapSpansToWidth(ta, spans, body_text_w);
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
                    .blockquote => try tail_list.append(ta, .{ .vkind = .blockquote, .turn_num = total_turns, .prefix = "│ ", .spans = srow }),
                    else => try tail_list.append(ta, .{ .vkind = .paragraph, .turn_num = total_turns, .spans = srow }),
                }
            }
        },
    }

    state.row_cache.tail_rows = tail_list.items;
    state.row_cache.tail_generation = state.md.content_generation;
    state.row_cache.tail_body_w = body_text_w;
    state.row_cache.tail_card_w = card_w;
    state.row_cache.tail_valid = true;
}

fn visualRowAt(committed: []const VisualRow, tail: []const VisualRow, idx: usize) VisualRow {
    if (idx < committed.len) return committed[idx];
    return tail[idx - committed.len];
}

fn renderFrame(l0: std.mem.Allocator, vx: *vaxis.Vaxis, tty_w: *std.Io.Writer, state: *TuiAppState) !void {
    // 全部每帧临时切片在 frame_arena 上分配，保证借用至 vx.render() 完结（消除 UAF）
    var frame_arena: std.heap.ArenaAllocator = .init(l0);
    defer frame_arena.deinit();
    try renderFrameWithArena(l0, frame_arena.allocator(), vx, tty_w, state);
}

fn renderFrameWithArena(l0: std.mem.Allocator, fa: std.mem.Allocator, vx: *vaxis.Vaxis, tty_w: *std.Io.Writer, state: *TuiAppState) !void {
    const tokens = themeTokens(state.theme_mode);
    const win = vx.window();
    win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.primaryStyle() });
    if (win.height < Layout.min_height or win.width < Layout.min_width) {
        try vx.render(tty_w);
        return;
    }

    // 1. Bottom status bar (last row): left `model · effort · perm`, center scroll/notice, right `ctx · cache · tok/s`
    const bot_y: i17 = @intCast(win.height - Layout.bottom_bar_rows);
    const bot_bar = win.child(.{ .x_off = 0, .y_off = bot_y, .width = win.width, .height = Layout.bottom_bar_rows });
    bot_bar.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
    const bot_left = try fa.print(" {s} · {s} · {s}", .{
        state.activeModel(),
        state.activeEffortStr(),
        state.panel.currentPerm(),
    });
    _ = bot_bar.printSegment(.{ .text = bot_left, .style = tokens.barStyle() }, .{});

    var ptok_buf: [24]u8 = undefined;
    var wtok_buf: [24]u8 = undefined;
    const bot_right = if (state.prompt_tokens > 0)
        try fa.print("ctx {s}/{s} · cache {d}% · {d} tok/s ", .{
            formatCompactTokens(&ptok_buf, state.prompt_tokens),
            formatCompactTokens(&wtok_buf, state.active_context_window),
            state.kv_pct,
            state.tok_per_sec,
        })
    else
        try fa.print("ctx {d}% · cache {d}% · {d} tok/s ", .{
            state.ctx_pct,
            state.kv_pct,
            state.tok_per_sec,
        });
    const right_start: u16 = if (win.width > bot_right.len + 2) @intCast(win.width - bot_right.len) else win.width;
    if (right_start < win.width) {
        _ = bot_bar.printSegment(.{ .text = bot_right, .style = tokens.barStyle() }, .{ .col_offset = right_start });
    }
    const left_end: u16 = bot_bar.gwidth(bot_left);
    const is_scrolled = !state.auto_scroll and state.timeline_vp.total_items > state.last_body_rows;
    const notice = state.notice();
    if (right_start > left_end + 4) {
        const gap_w: usize = right_start - left_end - 4;
        const mid_msg: []const u8 = if (is_scrolled)
            (if (gap_w >= 23) "↑ scrolled · PgDn/wheel" else if (gap_w >= 10) "↑ scrolled" else "↑")
        else
            notice;
        if (mid_msg.len > 0) {
            const shown_mid = try truncateUtf8ToWidth(fa, mid_msg, gap_w);
            const shown_w: u16 = bot_bar.gwidth(shown_mid);
            const mid_col: u16 = left_end + 2 + ((@as(u16, @intCast(gap_w)) -| shown_w) / 2);
            const mid_fg = if (is_scrolled) tokens.warn else tokens.accent;
            _ = bot_bar.printSegment(.{
                .text = shown_mid,
                .style = .{ .fg = mid_fg, .bg = tokens.bg_surface, .bold = true },
            }, .{ .col_offset = mid_col });
        }
    }

    // 3. Adaptive multi-line composer with comfortable vertical padding (hidden when Data/Approval/Question panel is open)
    const margin_x: u16 = if (win.width > Layout.min_margin_width) Layout.composer_margin_x else 0;
    const comp_w: u16 = win.width - (margin_x * 2);
    const has_bottom_panel: bool = (state.panel.open or state.pending_approval != null or state.pending_question != null) and
        win.height >= Layout.panel_min_screen_height;
    const show_composer: bool = !has_bottom_panel;

    const use_comp_gaps = (win.height >= Layout.composer_gap_min_height);
    const comp_bot_gap: u16 = if (use_comp_gaps) Layout.composer_bottom_gap else 0;
    const comp_top_gap: u16 = if (use_comp_gaps) Layout.composer_top_gap else 0;
    const comp_pad_y: u16 = if (win.height >= Layout.composer_pad_min_height) Layout.composer_pad_y else 0;

    var composer_chrome_from_bottom: u16 = Layout.bottom_bar_rows + comp_bot_gap;
    var dynamic_chrome_rows: u16 = Layout.top_bar_rows + composer_chrome_from_bottom;

    if (show_composer) {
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

        const fixed_chrome_rows: u16 = Layout.top_bar_rows + Layout.bottom_bar_rows + comp_bot_gap + comp_top_gap + (comp_pad_y * 2);
        const max_avail_comp_h: u16 = @max(@as(u16, 1), win.height -| (fixed_chrome_rows + 1));
        const desired_comp_rows: u16 = @intCast(@min(@as(usize, Layout.composer_max_rows), comp_lines.items.len));
        const comp_text_rows: u16 = @min(desired_comp_rows, max_avail_comp_h);
        const comp_total_rows: u16 = comp_text_rows + (comp_pad_y * 2);

        composer_chrome_from_bottom = Layout.bottom_bar_rows + comp_bot_gap + comp_total_rows + comp_top_gap;
        dynamic_chrome_rows = Layout.top_bar_rows + composer_chrome_from_bottom;
        const comp_y: i17 = @intCast(win.height - (Layout.bottom_bar_rows + comp_bot_gap + comp_total_rows));
        const comp_win = win.child(.{ .x_off = @intCast(margin_x), .y_off = comp_y, .width = comp_w, .height = comp_total_rows });
        comp_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.primaryStyle() });
        if (comp_pad_y > 0) {
            try renderHairlineDivider(fa, comp_win, 0, tokens.border, tokens.bg_canvas);
            try renderHairlineDivider(fa, comp_win, @intCast(comp_pad_y + comp_text_rows), tokens.border, tokens.bg_canvas);
        }

        var comp_scroll: usize = 0;
        if (cur_line_idx >= comp_text_rows) {
            comp_scroll = cur_line_idx - comp_text_rows + 1;
        }

        const text_avail_cols: usize = @max(@as(usize, 4), @as(usize, comp_w) -| Layout.composer_prompt_cols);
        var comp_r: u16 = 0;
        var cursor_vis_row: u16 = 0;
        var cursor_vis_col: u16 = @intCast(Layout.composer_prompt_cols);

        while (comp_r < comp_text_rows and comp_scroll + comp_r < comp_lines.items.len) : (comp_r += 1) {
            const lidx = comp_scroll + comp_r;
            const pfx = if (lidx == 0) Layout.composer_prompt else Layout.composer_cont_prompt;
            const draw_row: u16 = comp_pad_y + comp_r;
            _ = comp_win.printSegment(.{
                .text = pfx,
                .style = .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true },
            }, .{ .row_offset = draw_row });

            if (state.composer.items.len == 0 and lidx == 0) {
                const raw_placeholder: []const u8 = "Message zbit…  / cmd · @ ref · Ctrl+P panel";
                const shown_ph = try truncateUtf8ToWidth(fa, raw_placeholder, text_avail_cols);
                _ = comp_win.printSegment(.{
                    .text = shown_ph,
                    .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_canvas },
                }, .{ .row_offset = draw_row, .col_offset = Layout.composer_prompt_cols });
                cursor_vis_row = 0;
                cursor_vis_col = Layout.composer_prompt_cols;
            } else {
                const raw_line = comp_lines.items[lidx];
                var shown_line = raw_line;
                var shown_prefix = if (lidx == cur_line_idx) cur_prefix_slice else "";
                if (lidx == cur_line_idx and comp_win.gwidth(shown_prefix) >= text_avail_cols) {
                    var drop: usize = 0;
                    while (drop < shown_prefix.len and comp_win.gwidth(shown_prefix[drop..]) >= text_avail_cols) {
                        const step = std.unicode.utf8ByteSequenceLength(shown_prefix[drop]) catch 1;
                        drop = @min(shown_prefix.len, drop + step);
                    }
                    if (drop <= raw_line.len) {
                        shown_line = raw_line[drop..];
                        shown_prefix = shown_prefix[drop..];
                    }
                }
                _ = comp_win.printSegment(.{
                    .text = shown_line,
                    .style = tokens.primaryStyle(),
                }, .{ .row_offset = draw_row, .col_offset = Layout.composer_prompt_cols });
                if (lidx == cur_line_idx) {
                    cursor_vis_row = comp_r;
                    cursor_vis_col = @intCast(@min(@as(usize, comp_w -| 1), Layout.composer_prompt_cols + comp_win.gwidth(shown_prefix)));
                }
            }
        }

        // Hardware blinking block cursor (DECSCUSR 1) positioned by display width inside padded composer
        if (!state.queue.focused and state.pending_approval == null and state.pending_question == null) {
            comp_win.showCursor(cursor_vis_col, comp_pad_y + cursor_vis_row);
            comp_win.setCursorShape(.block_blink);
        } else {
            win.hideCursor();
        }
    } else {
        win.hideCursor();
    }

    // Check optional compact strip above composer (queued prompt preview)
    const has_strip: bool = !has_bottom_panel and
        (state.queue.items.items.len > 0 and win.height >= Layout.panel_min_screen_height);
    const strip_rows: u16 = if (has_strip) 1 else 0;
    const popup_anchor_from_bottom: u16 = if (show_composer)
        (if (has_strip) composer_chrome_from_bottom + strip_rows else composer_chrome_from_bottom -| comp_top_gap)
    else
        composer_chrome_from_bottom;

    if (has_strip and win.height > dynamic_chrome_rows) {
        const strip_y: i17 = @intCast(win.height - composer_chrome_from_bottom - 1);
        const strip_win = win.child(.{ .x_off = @intCast(margin_x), .y_off = strip_y, .width = comp_w, .height = 1 });
        strip_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
        if (state.queue.items.items.len > 0) {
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
        }
    }

    // 4. Visual-row wrapped Markdown timeline area (cache_arena backed + viewport draw only)
    for (&state.visible_hits) |*vh| vh.clear();
    state.visible_hit_top_y = Layout.top_bar_rows;
    state.visible_hit_rows = 0;
    state.visible_body_x0 = margin_x;
    state.visible_body_x1 = margin_x +| comp_w;

    var has_visible_shimmer = false;
    const body_h: u16 = if (win.height > dynamic_chrome_rows + strip_rows) win.height - (dynamic_chrome_rows + strip_rows) else 0;
    if (body_h > 0) {
        state.last_body_rows = body_h;
        state.visible_hit_rows = @min(@as(usize, body_h), state.visible_hits.len);
        const body = win.child(.{ .x_off = 0, .y_off = Layout.top_bar_rows, .width = win.width, .height = body_h });
        const card_x: u16 = margin_x;
        const card_w: u16 = comp_w;
        const body_text_w: usize = @max(@as(usize, 8), @as(usize, card_w) -| 2);

        const active_thinking_tenth: ?u64 = if (state.md.activeThinkingElapsedMs()) |ms|
            @divFloor(@as(u64, @intCast(@max(@as(i64, 0), ms))), 100)
        else
            null;
        const has_pending_thinking = state.md.line_buf.items.len > 0 and state.md.previewCurrentLine() == .thinking;
        const cache_key: VisualRowCacheKey = .{
            .committed_generation = state.md.committed_generation,
            .card_w = card_w,
            .body_text_w = body_text_w,
            .detail_level = state.detail_level,
            .turn_fold = state.turn_fold,
            .activity_group = state.activity_group,
            .fold_override_gen = state.fold_override_gen,
            .active_thinking_tenth = active_thinking_tenth,
            .has_pending_thinking = has_pending_thinking,
            .valid = true,
        };
        if (state.row_cache.key.matches(cache_key)) {
            state.row_cache.hits += 1;
        } else {
            try rebuildVisualRowCache(l0, state, cache_key, body_text_w, card_w);
        }
        try rebuildTailRows(l0, state, body_text_w, card_w);
        const committed_rows = state.row_cache.rows;
        const tail_rows = state.row_cache.tail_rows;
        const turn_meta = state.row_cache.turn_meta;

        const total = committed_rows.len + tail_rows.len;
        state.timeline_vp.total_items = total;
        const probe_off: usize = if (state.auto_scroll)
            total -| body_h
        else if (total > body_h)
            @min(state.timeline_vp.scroll_offset, total - body_h)
        else
            0;

        var sticky_turn: usize = 0;
        if (body_h >= 2 and total > body_h and probe_off > 0 and probe_off < total) {
            const top_vr = visualRowAt(committed_rows, tail_rows, probe_off);
            if (top_vr.turn_num > 0 and top_vr.turn_num < turn_meta.len and turn_meta[top_vr.turn_num].has_rows) {
                if (turn_meta[top_vr.turn_num].first_row < probe_off) {
                    sticky_turn = top_vr.turn_num;
                }
            }
        }

        const vis_body_h: u16 = if (sticky_turn > 0) body_h - 1 else body_h;
        state.last_body_rows = vis_body_h;
        const scroll_off: usize = if (state.auto_scroll)
            total -| vis_body_h
        else if (total > vis_body_h)
            @min(state.timeline_vp.scroll_offset, total - vis_body_h)
        else
            0;
        state.timeline_vp.scroll_offset = scroll_off;

        var row: u16 = 0;
        if (sticky_turn > 0) {
            const hdr_meta = turn_meta[sticky_turn];
            const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = 0, .width = card_w, .height = 1 });
            row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
            _ = row_win.printSegment(.{
                .text = "▎",
                .style = .{ .fg = tokens.accent, .bg = tokens.bg_card, .bold = true },
            }, .{ .col_offset = 0 });
            const right_tag = try fa.print("Turn #{d} ", .{sticky_turn});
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
            const vr = visualRowAt(committed_rows, tail_rows, idx);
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
                .user_message => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
                    _ = row_win.printSegment(.{
                        .text = "▎",
                        .style = .{ .fg = tokens.accent, .bg = tokens.bg_card, .bold = true },
                    }, .{ .col_offset = 0 });
                    _ = row_win.printSegment(.{
                        .text = vr.prefix,
                        .style = .{ .fg = tokens.accent, .bg = tokens.bg_card, .bold = true },
                    }, .{ .col_offset = 1 });
                    renderTextWithDetectedLinks(
                        row_win,
                        vr.text,
                        vr.links,
                        .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true },
                        tokens.link,
                        0,
                        3,
                        card_w,
                        card_x,
                        hit_opt,
                    );
                },
                .activity_summary => {
                    const st_fg = if (vr.level == 2) tokens.err else if (vr.is_active) tokens.fg_secondary else tokens.fg_muted;
                    const base_st: vaxis.Style = .{ .fg = st_fg, .bg = tokens.bg_canvas, .italic = true };
                    if (vr.is_active) {
                        renderShimmerText(body, vr.text, base_st, tokens, state.shimmer_enabled, state.shimmer_phase, row, card_x);
                    } else {
                        _ = body.printSegment(.{ .text = vr.text, .style = base_st }, .{ .row_offset = row, .col_offset = card_x });
                    }
                },
                .thinking_header => {
                    const base_st: vaxis.Style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_canvas, .italic = true };
                    if (vr.is_active) {
                        renderShimmerText(body, vr.text, base_st, tokens, state.shimmer_enabled, state.shimmer_phase, row, card_x);
                    } else {
                        _ = body.printSegment(.{ .text = vr.text, .style = base_st }, .{ .row_offset = row, .col_offset = card_x });
                    }
                },
                .thinking_line => {
                    _ = body.printSegment(.{
                        .text = "│ ",
                        .style = .{ .fg = tokens.border, .bg = tokens.bg_canvas },
                    }, .{ .row_offset = row, .col_offset = card_x });
                    _ = body.printSegment(.{
                        .text = vr.text,
                        .style = tokens.thinkingStyle(),
                    }, .{ .row_offset = row, .col_offset = card_x + 2 });
                },
                .tool_header => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
                    const icon: []const u8 = switch (vr.level) {
                        0 => " ◐ ",
                        1 => if (vr.fold_key == null) " ✓ " else if (vr.fold_is_folded) " ▸ ✓ " else " ▾ ✓ ",
                        else => if (vr.fold_key == null) " ✕ " else if (vr.fold_is_folded) " ▸ ✕ " else " ▾ ✕ ",
                    };
                    const icon_fg = switch (vr.level) {
                        0 => tokens.warn,
                        1 => tokens.ok,
                        else => tokens.err,
                    };
                    _ = row_win.printSegment(.{
                        .text = icon,
                        .style = .{ .fg = icon_fg, .bg = tokens.bg_surface, .bold = true },
                    }, .{});
                    const tmsg = if (vr.level == 0) try fa.print("{s}…", .{vr.text}) else vr.text;
                    const hdr_st: vaxis.Style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true };
                    if (vr.level == 0) {
                        renderShimmerText(row_win, tmsg, hdr_st, tokens, state.shimmer_enabled, state.shimmer_phase, 0, row_win.gwidth(icon));
                    } else {
                        _ = row_win.printSegment(.{ .text = tmsg, .style = hdr_st }, .{ .col_offset = row_win.gwidth(icon) });
                    }
                },
                .tool_output => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
                    _ = row_win.printSegment(.{
                        .text = "   │ ",
                        .style = .{ .fg = tokens.border, .bg = tokens.bg_surface },
                    }, .{});
                    renderTextWithDetectedLinks(
                        row_win,
                        vr.text,
                        vr.links,
                        .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
                        tokens.link,
                        0,
                        5,
                        card_w,
                        card_x,
                        hit_opt,
                    );
                },
                .code_open => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
                    const hdr = if (vr.text.len > 0) try fa.print(" ╭─ {s} ", .{vr.text}) else " ╭─ code ";
                    _ = row_win.printSegment(.{
                        .text = hdr,
                        .style = .{ .fg = tokens.accent, .bg = tokens.bg_card, .bold = true },
                    }, .{});
                },
                .code_close => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
                    _ = row_win.printSegment(.{
                        .text = " ╰────────────",
                        .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_card },
                    }, .{});
                },
                .code_line => {
                    const row_win = body.child(.{ .x_off = @intCast(card_x), .y_off = @intCast(row), .width = card_w, .height = 1 });
                    row_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.cardStyle() });
                    var col: u16 = 1;
                    for (vr.code_tokens) |tok| {
                        if (col +| 1 >= card_w) break;
                        const tok_style: vaxis.Style = switch (tok.kind) {
                            .keyword => .{ .fg = tokens.code_keyword, .bg = tokens.bg_card, .bold = true },
                            .string => .{ .fg = tokens.code_string, .bg = tokens.bg_card },
                            .number => .{ .fg = tokens.code_number, .bg = tokens.bg_card },
                            .comment => .{ .fg = tokens.fg_muted, .bg = tokens.bg_card, .italic = true },
                            .plain => tokens.cardStyle(),
                        };
                        _ = row_win.printSegment(.{ .text = tok.text, .style = tok_style }, .{ .col_offset = col });
                        col +|= row_win.gwidth(tok.text);
                    }
                },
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
                        3 => tokens.fg_secondary,
                        else => tokens.fg_muted,
                    };
                    try renderWrappedSpansRow(fa, body, win.width, tokens, vr.spans, .{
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
                    _ = body.printSegment(.{
                        .text = vr.prefix,
                        .style = .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true },
                    }, .{ .row_offset = row, .col_offset = card_x });
                    try renderWrappedSpansRow(fa, body, win.width, tokens, vr.spans, .{
                        .fg = tokens.fg_secondary,
                        .bg = tokens.bg_canvas,
                        .italic = true,
                    }, row, card_x + body.gwidth(vr.prefix), hit_opt);
                },
                .list_item => {
                    _ = body.printSegment(.{
                        .text = vr.prefix,
                        .style = .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true },
                    }, .{ .row_offset = row, .col_offset = card_x });
                    try renderWrappedSpansRow(fa, body, win.width, tokens, vr.spans, tokens.primaryStyle(), row, card_x + body.gwidth(vr.prefix), hit_opt);
                },
                .table_sep => {
                    _ = body.printSegment(.{
                        .text = vr.text,
                        .style = .{ .fg = tokens.border, .bg = tokens.bg_surface },
                    }, .{ .row_offset = row, .col_offset = card_x });
                },
                .table_cells => {
                    const t_style: vaxis.Style = .{
                        .fg = tokens.fg_primary,
                        .bg = tokens.bg_surface,
                        .bold = (vr.level == 0),
                    };
                    if (vr.spans.len > 0) {
                        try renderWrappedSpansRow(fa, body, win.width, tokens, vr.spans, t_style, row, card_x, hit_opt);
                    } else {
                        _ = body.printSegment(.{ .text = vr.text, .style = t_style }, .{ .row_offset = row, .col_offset = card_x });
                    }
                },
                .paragraph => {
                    try renderWrappedSpansRow(fa, body, win.width, tokens, vr.spans, tokens.primaryStyle(), row, card_x, hit_opt);
                },
            }
        }
    }

    state.shimmer_active.store(has_visible_shimmer and state.shimmer_enabled and tokens.mode != .no_color, .release);
    state.ticker_active.store(state.pacer.hasPending() or state.shimmer_active.load(.acquire), .release);

    // 5a. `@` reference autocomplete popup flush above composer
    if (isAtPopupOpen(state) and win.height >= Layout.slash_popup_min_screen_height) {
        if (findActiveAtQuery(state.composer.items, state.cursor)) |at_q| {
            var matches: [Layout.at_popup_candidates_cap]usize = undefined;
            const mcount = filterAtCandidates(state.at_candidates.items, at_q.query, &matches);
            if (mcount > 0) {
                const max_vis: usize = @min(Layout.at_popup_max_rows, @as(usize, win.height -| (dynamic_chrome_rows + strip_rows + 1)));
                const vis_rows: usize = @min(mcount, @max(@as(usize, 1), max_vis));
                state.at_popup_vp.total_items = mcount;
                state.at_popup_vp.ensureVisible(vis_rows);
                const pop_h: u16 = @intCast(vis_rows + Layout.panel_border_rows);
                const pop_y: i17 = @intCast(win.height - popup_anchor_from_bottom - pop_h);
                const pop_win = win.child(.{
                    .x_off = @intCast(margin_x),
                    .y_off = pop_y,
                    .width = comp_w,
                    .height = pop_h,
                    .border = .{ .where = .all, .style = .{ .fg = tokens.border, .bg = tokens.bg_surface } },
                });
                pop_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
                try renderPopupCounterBadge(fa, win, margin_x, comp_w, pop_y, state.at_popup_vp.selected, mcount, tokens);
                const inner_w: usize = @max(@as(usize, 4), pop_win.width);
                var r: usize = 0;
                while (r < vis_rows and state.at_popup_vp.scroll_offset + r < mcount) : (r += 1) {
                    const idx = state.at_popup_vp.scroll_offset + r;
                    const cand = state.at_candidates.items[matches[idx]];
                    const is_sel = (idx == state.at_popup_vp.selected);
                    const tag = if (cand.kind == .skill) "skill" else "file";
                    const raw_line = if (cand.description.len > 0)
                        try fa.print(" {s} [{s}] @{s} — {s}", .{
                            if (is_sel) "▸" else " ",
                            tag,
                            cand.name,
                            cand.description,
                        })
                    else
                        try fa.print(" {s} [{s}] @{s}", .{
                            if (is_sel) "▸" else " ",
                            tag,
                            cand.name,
                        });
                    const line = try truncateUtf8ToWidth(fa, raw_line, inner_w);
                    const row_st: vaxis.Style = if (is_sel)
                        (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.selection_bg, .bold = true })
                    else
                        tokens.barStyle();
                    const rwin = pop_win.child(.{ .x_off = 0, .y_off = @intCast(r), .width = pop_win.width, .height = 1 });
                    rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });
                    _ = rwin.printSegment(.{ .text = line, .style = row_st }, .{});
                }
            }
        }
    }

    // 5b. Slash command autocomplete popup flush above composer
    if (isSlashPopupOpen(state) and win.height >= Layout.slash_popup_min_screen_height) {
        var matches: [BUILTIN_SLASH_COMMANDS.len]SlashCommandSpec = undefined;
        const mcount = filterSlashCommands(state.composer.items, &matches);
        if (mcount > 0) {
            const max_vis: usize = @min(Layout.slash_popup_max_rows, @as(usize, win.height -| (dynamic_chrome_rows + strip_rows + 1)));
            const vis_rows: usize = @min(mcount, @max(@as(usize, 1), max_vis));
            state.slash_popup_vp.total_items = mcount;
            state.slash_popup_vp.ensureVisible(vis_rows);
            const pop_h: u16 = @intCast(vis_rows + Layout.panel_border_rows);
            const pop_y: i17 = @intCast(win.height - popup_anchor_from_bottom - pop_h);
            const pop_win = win.child(.{
                .x_off = @intCast(margin_x),
                .y_off = pop_y,
                .width = comp_w,
                .height = pop_h,
                .border = .{ .where = .all, .style = .{ .fg = tokens.border, .bg = tokens.bg_surface } },
            });
            pop_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
            try renderPopupCounterBadge(fa, win, margin_x, comp_w, pop_y, state.slash_popup_vp.selected, mcount, tokens);
            const inner_w: usize = @max(@as(usize, 4), pop_win.width);
            var r: usize = 0;
            while (r < vis_rows and state.slash_popup_vp.scroll_offset + r < mcount) : (r += 1) {
                const idx = state.slash_popup_vp.scroll_offset + r;
                const sp = matches[idx];
                const is_sel = (idx == state.slash_popup_vp.selected);
                const raw_line = try fa.print(" {s} /{s} {s} — {s}", .{
                    if (is_sel) "▸" else " ",
                    sp.name,
                    sp.args_hint,
                    sp.summary,
                });
                const line = try truncateUtf8ToWidth(fa, raw_line, inner_w);
                const row_st: vaxis.Style = if (is_sel)
                    (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.selection_bg, .bold = true })
                else
                    tokens.barStyle();
                const rwin = pop_win.child(.{ .x_off = 0, .y_off = @intCast(r), .width = pop_win.width, .height = 1 });
                rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });
                _ = rwin.printSegment(.{ .text = line, .style = row_st }, .{});
            }
        }
    }

    // 5c. Slash argument option picker flush above composer
    if (isSlashArgPopupOpen(state) and win.height >= Layout.slash_popup_min_screen_height) {
        const arg_ctx = findActiveSlashArgContext(state.composer.items).?;
        const opts = try collectSlashArgOptions(fa, state, arg_ctx);
        if (opts.len > 0) {
            const max_vis: usize = @min(Layout.slash_popup_max_rows, @as(usize, win.height -| (dynamic_chrome_rows + strip_rows + 1)));
            const vis_rows: usize = @min(opts.len, @max(@as(usize, 1), max_vis));
            state.slash_arg_vp.total_items = opts.len;
            state.slash_arg_vp.ensureVisible(vis_rows);
            const pop_h: u16 = @intCast(vis_rows + Layout.panel_border_rows);
            const pop_y: i17 = @intCast(win.height - popup_anchor_from_bottom - pop_h);
            const pop_win = win.child(.{
                .x_off = @intCast(margin_x),
                .y_off = pop_y,
                .width = comp_w,
                .height = pop_h,
                .border = .{ .where = .all, .style = .{ .fg = tokens.border, .bg = tokens.bg_surface } },
            });
            pop_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
            try renderPopupCounterBadge(fa, win, margin_x, comp_w, pop_y, state.slash_arg_vp.selected, opts.len, tokens);
            const inner_w: usize = @max(@as(usize, 8), pop_win.width);
            var r: usize = 0;
            while (r < vis_rows and state.slash_arg_vp.scroll_offset + r < opts.len) : (r += 1) {
                const idx = state.slash_arg_vp.scroll_offset + r;
                const opt = opts[idx];
                const is_sel = (idx == state.slash_arg_vp.selected);
                const row_st: vaxis.Style = if (is_sel)
                    (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.selection_bg, .bold = true })
                else
                    tokens.barStyle();
                const rwin = pop_win.child(.{ .x_off = 0, .y_off = @intCast(r), .width = pop_win.width, .height = 1 });
                rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });

                if (opt.right_meta.len > 0) {
                    const meta_w = utf8DisplayWidth(opt.right_meta);
                    const reserve_r = meta_w + 1;
                    const left_budget: usize = if (inner_w > reserve_r + 2) inner_w - (reserve_r + 2) else @max(@as(usize, 4), inner_w / 2);
                    const left_raw = try fa.print(" {s}{s} {s}", .{
                        if (is_sel) "▸" else " ",
                        if (opt.is_active) "*" else " ",
                        opt.label,
                    });
                    const left_line = try truncateUtf8ToWidth(fa, left_raw, left_budget);
                    _ = rwin.printSegment(.{ .text = left_line, .style = row_st }, .{ .col_offset = 0 });
                    if (inner_w > reserve_r + 1) {
                        const meta_col: u16 = @intCast(inner_w - reserve_r);
                        const meta_st: vaxis.Style = if (is_sel) row_st else .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface };
                        _ = rwin.printSegment(.{ .text = opt.right_meta, .style = meta_st }, .{ .col_offset = meta_col });
                    }
                } else {
                    const raw_line = if (opt.detail.len > 0)
                        try fa.print(" {s}{s} {s} — {s}", .{
                            if (is_sel) "▸" else " ",
                            if (opt.is_active) "*" else " ",
                            opt.label,
                            opt.detail,
                        })
                    else
                        try fa.print(" {s}{s} {s}", .{
                            if (is_sel) "▸" else " ",
                            if (opt.is_active) "*" else " ",
                            opt.label,
                        });
                    const line = try truncateUtf8ToWidth(fa, raw_line, inner_w);
                    _ = rwin.printSegment(.{ .text = line, .style = row_st }, .{});
                }
            }
        } else if (arg_ctx.cmd_id == .resume_cmd) {
            const pop_h: u16 = 1 + Layout.panel_border_rows;
            const pop_y: i17 = @intCast(win.height - popup_anchor_from_bottom - pop_h);
            const pop_win = win.child(.{
                .x_off = @intCast(margin_x),
                .y_off = pop_y,
                .width = comp_w,
                .height = pop_h,
                .border = .{ .where = .all, .style = .{ .fg = tokens.border, .bg = tokens.bg_surface } },
            });
            pop_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
            _ = pop_win.printSegment(.{
                .text = "  No saved workspace sessions yet",
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
            }, .{ .row_offset = 0 });
        }
    }

    // 6. Fixed-height Command Data Panel overlay (if open; composer hidden below for zero duplication)
    if (state.panel.open and win.height >= Layout.panel_min_screen_height) {
        const ph: u16 = @min(state.panel.fixed_height, win.height -| (Layout.top_bar_rows + composer_chrome_from_bottom));
        const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);
        const panel_win = win.child(.{
            .x_off = @intCast(margin_x),
            .y_off = py,
            .width = comp_w,
            .height = ph,
            .border = .{ .where = .all, .style = .{ .fg = tokens.border, .bg = tokens.bg_surface } },
        });
        panel_win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });

        // Fixed left-to-right Tab Strip at row 0 (no shifting active prefix)
        {
            const tab_specs = [_]struct { tab: DataPanelTab, label: []const u8 }{
                .{ .tab = .config, .label = " 1 config " },
                .{ .tab = .context, .label = " 2 context " },
                .{ .tab = .jobs, .label = " 3 jobs " },
                .{ .tab = .status, .label = " 4 status " },
                .{ .tab = .help, .label = " 5 help " },
            };
            var tcol: u16 = 1;
            for (tab_specs) |ts| {
                if (tcol >= panel_win.width) break;
                const is_cur = (state.panel.tab == ts.tab);
                const tstyle: vaxis.Style = if (is_cur)
                    (if (tokens.mode == .no_color)
                        .{ .reverse = true, .bold = true }
                    else
                        .{ .fg = tokens.bg_canvas, .bg = tokens.accent, .bold = true })
                else
                    .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface };
                _ = panel_win.printSegment(.{ .text = ts.label, .style = tstyle }, .{ .row_offset = 0, .col_offset = tcol });
                tcol +|= panel_win.gwidth(ts.label) + 1;
            }
        }

        // Top & bottom hairline dividers (fixed geometry: row 1 and height-2)
        if (panel_win.height >= 4) {
            try renderHairlineDivider(fa, panel_win, 1, tokens.border, tokens.bg_surface);
            try renderHairlineDivider(fa, panel_win, @intCast(panel_win.height - 2), tokens.border, tokens.bg_surface);
        }

        const body_top: u16 = if (panel_win.height >= 4) 2 else 1;
        const rows: usize = if (panel_win.height >= 4) panel_win.height - 4 else @max(@as(usize, 1), panel_win.height -| 2);
        const pw: usize = @max(@as(usize, 8), @as(usize, panel_win.width));

        if (state.panel.tab == .config) {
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
                    const hdr_txt = try truncateUtf8ToWidth(fa, try fa.print("  ── {s} ──", .{item.header_label}), pw);
                    _ = panel_win.printSegment(.{
                        .text = hdr_txt,
                        .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true },
                    }, .{ .row_offset = draw_y });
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
                const fixed_cols: usize = 22 + src_tag.len + 3;
                const val_budget: usize = @max(@as(usize, 6), pw -| fixed_cols);
                const val_shown = try truncateUtf8ToWidth(fa, val_str, val_budget);
                const row_txt = try truncateUtf8ToWidth(fa, try fa.print(" {s} {s:<17} {s} ({s})", .{
                    if (is_sel) "▸" else " ",
                    lbl,
                    val_shown,
                    src_tag,
                }), pw);
                const row_st: vaxis.Style = if (is_sel)
                    (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.selection_bg, .bold = true })
                else
                    tokens.barStyle();
                const row_w = panel_win.child(.{ .x_off = 0, .y_off = @intCast(draw_y), .width = panel_win.width, .height = 1 });
                row_w.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = row_st });
                _ = row_w.printSegment(.{ .text = row_txt, .style = row_st }, .{});
            }
        } else if (state.panel.tab == .jobs) {
            state.panel.jobs_vp.total_items = state.jobs.items.len;
            const job_rows = if (rows > 1) rows - 1 else 1;
            state.panel.jobs_vp.ensureVisible(job_rows);
            const hdr_txt = try truncateUtf8ToWidth(fa, "  ID   PGID     STATUS    ELAPSED   COMMAND", pw);
            _ = panel_win.printSegment(.{
                .text = hdr_txt,
                .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true },
            }, .{ .row_offset = body_top });
            if (state.jobs.items.len == 0) {
                const empty_txt = try truncateUtf8ToWidth(fa, "  No active background -pgid jobs. Press r to refresh.", pw);
                _ = panel_win.printSegment(.{
                    .text = empty_txt,
                    .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
                }, .{ .row_offset = body_top + 1 });
            } else {
                var r: usize = 0;
                while (r < job_rows and state.panel.jobs_vp.scroll_offset + r < state.jobs.items.len) : (r += 1) {
                    const jidx = state.panel.jobs_vp.scroll_offset + r;
                    const job = state.jobs.items[jidx];
                    const is_sel = (jidx == state.panel.jobs_vp.selected);
                    var dur_buf: [24]u8 = undefined;
                    const dur_s = formatDurationCompact(&dur_buf, job.elapsed_ms);
                    var st_buf: [16]u8 = undefined;
                    const st_s: []const u8 = if (job.running) "running" else blk: {
                        var sw: std.Io.Writer = .fixed(&st_buf);
                        sw.print("exit:{d}", .{job.exit_code}) catch {};
                        break :blk st_buf[0..sw.end];
                    };
                    const cmd_raw = if (job.command.len > 0) job.command else job.label;
                    const cmd_budget: usize = @max(@as(usize, 8), pw -| 38);
                    const cmd_short = try truncateUtf8ToWidth(fa, cmd_raw, cmd_budget);
                    const jline = try truncateUtf8ToWidth(fa, try fa.print(" {s} #{d:<3} {d:<7}  {s:<8}  {s:<7}  {s}", .{
                        if (is_sel) "▸" else " ",
                        job.id,
                        job.pgid,
                        st_s,
                        dur_s,
                        cmd_short,
                    }), pw);
                    const jrow_y: u16 = body_top + 1 + @as(u16, @intCast(r));
                    const jst: vaxis.Style = if (is_sel)
                        (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.selection_bg, .bold = true })
                    else
                        tokens.barStyle();
                    const jwin = panel_win.child(.{ .x_off = 0, .y_off = @intCast(jrow_y), .width = panel_win.width, .height = 1 });
                    jwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = jst });
                    _ = jwin.printSegment(.{ .text = jline, .style = jst }, .{});
                }
            }
        } else {
            var ptok_b: [24]u8 = undefined;
            var ctok_b: [24]u8 = undefined;
            var wtok_b: [24]u8 = undefined;
            var win_bar_b: [48]u8 = undefined;
            var cache_bar_b: [48]u8 = undefined;
            const win_bar = formatProgressBar(&win_bar_b, state.ctx_pct, 12);
            const cache_bar = formatProgressBar(&cache_bar_b, state.kv_pct, 12);
            const ctx_lines = [7][]const u8{
                "  ── Context & Cache Telemetry ──",
                try fa.print("  Window   [{s}] {d:>3}%   {s} / {s} tok", .{
                    win_bar,
                    state.ctx_pct,
                    formatCompactTokens(&ptok_b, state.prompt_tokens),
                    formatCompactTokens(&wtok_b, state.active_context_window),
                }),
                try fa.print("  Cache    [{s}] {d:>3}%   {s} cached (cache hit rate)", .{
                    cache_bar,
                    state.kv_pct,
                    formatCompactTokens(&ctok_b, state.cached_tokens),
                }),
                try fa.print("  Output   {d} tok · {d} tok/s · branch #{d}", .{
                    state.completion_tokens,
                    state.tok_per_sec,
                    state.branch_generation,
                }),
                "  ── Model & Compaction ──",
                try fa.print("  Model    {s} · effort {s} · {s}", .{
                    state.activeModel(),
                    state.activeEffortStr(),
                    state.capsSummary(),
                }),
                "  Policy   Stage A: 80% prune · Stage B: /compact [focus] + <=6K",
            };
            const status_lines = [8][]const u8{
                "  ── Runtime ──",
                "  Engine   zbit 0.1.0 (zig 0.17.1) · serve via UnixSocketPair",
                try fa.print("  State    {s} · running:{} · theme:{s} · view:{s}", .{
                    if (state.trusted) "trusted workspace" else "untrusted workspace",
                    state.is_running,
                    @tagName(state.panel.currentTheme()),
                    @tagName(state.view_mode),
                }),
                "  ── Safety & Storage ──",
                try fa.print("  Policy   permissions={s} · wal.fsync_mode=full_barrier", .{
                    state.panel.currentPerm(),
                }),
                "  ── Renderer ──",
                try fa.print("  Cache    VisualRowCache hits={d} misses={d} last={d}B", .{
                    state.row_cache.hits,
                    state.row_cache.misses,
                    state.row_cache.last_build_bytes,
                }),
                "  TTY      0 probes · DECSCUSR 1 block · OSC 8/22 links active",
            };
            const help_lines = [16][]const u8{
                "  ── Keybindings ──",
                "  Ctrl+P         Toggle Config / Data panel",
                "  Ctrl+T         Cycle turn fold (auto / all / off)",
                "  Shift+Tab      Cycle permissions (ask / auto / full-access)",
                "  Alt+E          Cycle reasoning effort",
                "  Ctrl+Q         Focus running message queue",
                "  Click ▸/▾      Expand or collapse Activity / Thinking / Tool",
                "  Click >        Fold or unfold a turn block",
                "  Ctrl+Click     Open URL or workspace file / directory",
                "  ── Slash Commands ──",
                "  /model         Switch or refresh provider models",
                "  /thinking      Set reasoning effort level",
                "  /permissions   Set ask / auto / full-access",
                "  /resume        Resume a saved workspace session",
                "  /jobs /status  Inspect background jobs or runtime status",
                "  /compact /new  Run 9-section compact, /fork, or fresh session",
            };
            const ro_lines: []const []const u8 = switch (state.panel.tab) {
                .context => &ctx_lines,
                .status => &status_lines,
                .help => &help_lines,
                .config, .jobs => &.{},
            };
            state.panel.readonly_vp.total_items = ro_lines.len;
            state.panel.readonly_vp.ensureVisible(rows);
            var r: usize = 0;
            while (r < rows and state.panel.readonly_vp.scroll_offset + r < ro_lines.len) : (r += 1) {
                const raw_line = ro_lines[state.panel.readonly_vp.scroll_offset + r];
                const is_hdr = std.mem.indexOf(u8, raw_line, "──") != null;
                const line = try truncateUtf8ToWidth(fa, raw_line, pw);
                _ = panel_win.printSegment(.{
                    .text = line,
                    .style = if (is_hdr)
                        .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true }
                    else
                        tokens.barStyle(),
                }, .{ .row_offset = body_top + @as(u16, @intCast(r)) });
            }
        }

        // Unified bottom status slot: left = tab-specific action/status, right = fixed-position navigation hints
        const slot_row: u16 = @intCast(panel_win.height -| 1);
        const fixed_nav_hint: []const u8 = "Tab/1-5 switch · Esc close";
        const nav_w: usize = utf8DisplayWidth(fixed_nav_hint);
        const nav_col: u16 = if (pw > nav_w + 2) @intCast(pw -| 1 -| nav_w) else 1;
        if (nav_col > 3) {
            const left_budget: usize = nav_col - 3;
            const slot_txt = try truncateUtf8ToWidth(fa, state.panel.statusSlot(), left_budget);
            _ = panel_win.printSegment(.{
                .text = slot_txt,
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
            }, .{ .row_offset = slot_row, .col_offset = 1 });
        }
        if (pw > nav_w + 1) {
            _ = panel_win.printSegment(.{
                .text = fixed_nav_hint,
                .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
            }, .{ .row_offset = slot_row, .col_offset = nav_col });
        }
    }

    // 7. Bottom-docked interactive panels (Approval/Escalation and ask_user_question, covering composer cleanly like Ctrl+P)
    if (win.height >= Layout.panel_min_screen_height) {
        if (state.pending_question) |pq| {
            try renderQuestionPanel(fa, win, tokens, &pq, margin_x, comp_w, composer_chrome_from_bottom);
        } else if (state.pending_approval) |ap| {
            try renderApprovalPanel(fa, win, tokens, &ap, margin_x, comp_w, composer_chrome_from_bottom);
        }
    }

    try vx.render(tty_w);
}

fn renderPopupCounterBadge(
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
        .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
    }, .{ .row_offset = @intCast(pop_y), .col_offset = col });
}

fn renderHairlineDivider(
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

fn formatProgressBar(buf: []u8, pct: u32, width: usize) []const u8 {
    const w = @min(width, buf.len / 3);
    const clamped = @min(@as(u32, 100), pct);
    const filled: usize = (@as(usize, clamped) * w + 50) / 100;
    var pos: usize = 0;
    for (0..w) |idx| {
        const ch: []const u8 = if (idx < filled) "█" else "░";
        @memcpy(buf[pos .. pos + 3], ch);
        pos += 3;
    }
    return buf[0..pos];
}

fn renderApprovalPanel(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    ap: *const PendingApproval,
    margin_x: u16,
    comp_w: u16,
    composer_chrome_from_bottom: u16,
) !void {
    const avail_h: u16 = win.height -| (Layout.top_bar_rows + composer_chrome_from_bottom);
    if (comp_w < 20 or avail_h < 7) return;
    const act_count: usize = if (ap.is_escalation) 3 else 4;
    const has_args: usize = @intFromBool(ap.argsSummary().len > 0);
    const has_reason: usize = @intFromBool(ap.reasonSlice().len > 0);
    const has_deny_note: usize = @intFromBool(ap.deny_note_active);
    const desired_h: usize = 8 + has_args + has_reason + act_count + has_deny_note;
    const ph: u16 = @intCast(@min(desired_h, avail_h));
    const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);
    const border_fg = if (ap.is_escalation) tokens.err else tokens.warn;
    const mwin = win.child(.{
        .x_off = @intCast(margin_x),
        .y_off = py,
        .width = comp_w,
        .height = ph,
        .border = .{ .where = .all, .style = .{ .fg = border_fg, .bg = tokens.bg_surface } },
    });
    mwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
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
    _ = mwin.printSegment(.{
        .text = try truncateUtf8ToWidth(fa, title, inner_w),
        .style = .{ .fg = border_fg, .bg = tokens.bg_surface, .bold = true },
    }, .{ .row_offset = 0 });

    if (mwin.height >= 4) {
        try renderHairlineDivider(fa, mwin, 1, tokens.border, tokens.bg_surface);
        try renderHairlineDivider(fa, mwin, @intCast(mwin.height - 2), tokens.border, tokens.bg_surface);
    }

    var cur_row: u16 = 2;
    if (cur_row < body_limit) {
        const tool_line = try fa.print("  Tool:   {s}", .{ap.toolName()});
        _ = mwin.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, tool_line, inner_w),
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = cur_row });
        cur_row += 1;
    }
    if (ap.argsSummary().len > 0 and cur_row < body_limit) {
        const arg_line = try fa.print("  Target: {s}", .{ap.argsSummary()});
        _ = mwin.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, arg_line, inner_w),
            .style = tokens.barStyle(),
        }, .{ .row_offset = cur_row });
        cur_row += 1;
    }
    if (ap.reasonSlice().len > 0 and cur_row < body_limit) {
        const reason_line = try fa.print("  Reason: {s}", .{ap.reasonSlice()});
        _ = mwin.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, reason_line, inner_w),
            .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface, .italic = true },
        }, .{ .row_offset = cur_row });
        cur_row += 1;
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
        const line = try truncateUtf8ToWidth(fa, try fa.print(" {s} {s}", .{ if (is_sel) "▸" else " ", act_lbl }), inner_w);
        const st: vaxis.Style = if (is_sel)
            (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.selection_bg, .bold = true })
        else
            tokens.barStyle();
        const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
        rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = st });
        _ = rwin.printSegment(.{ .text = line, .style = st }, .{});
        cur_row += 1;
    }
    if (ap.deny_note_active and cur_row < body_limit) {
        const nline = try fa.print("  Note: [{s}|]", .{ap.denyNote()});
        _ = mwin.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, nline, inner_w),
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true },
        }, .{ .row_offset = cur_row });
    }

    if (mwin.height >= 4) {
        const hint = if (ap.deny_note_active)
            (if (is_guardrail) "Type steering instruction · Enter send · Esc back" else "Type denial reason · Enter deny · Esc back")
        else if (is_guardrail)
            "↑/↓ select · y continue · n stop · d steer · Enter"
        else if (ap.is_escalation)
            "↑/↓ select · y allow · n deny · d note · Enter"
        else
            "↑/↓ select · y allow · a session · n deny · d note · Enter";
        _ = mwin.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, hint, @max(@as(usize, 4), inner_w -| 2)),
            .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
        }, .{ .row_offset = @intCast(mwin.height - 1), .col_offset = 1 });
    }
}

fn renderQuestionPanel(
    fa: std.mem.Allocator,
    win: vaxis.Window,
    tokens: ThemeTokens,
    pq: *const PendingQuestion,
    margin_x: u16,
    comp_w: u16,
    composer_chrome_from_bottom: u16,
) !void {
    const avail_h: u16 = win.height -| (Layout.top_bar_rows + composer_chrome_from_bottom);
    if (comp_w < 20 or avail_h < 7) return;
    const inner_w: usize = @max(@as(usize, 12), @as(usize, comp_w) -| 4);
    const q_lines = try wrapTextToWidth(fa, pq.questionText(), inner_w);
    const desired_h: usize = 2 + 2 + q_lines.len + 1 + pq.options.items.len + 1 + 2;
    const ph: u16 = @intCast(@min(desired_h, avail_h));
    const py: i17 = @intCast(win.height - composer_chrome_from_bottom - ph);
    const mwin = win.child(.{
        .x_off = @intCast(margin_x),
        .y_off = py,
        .width = comp_w,
        .height = ph,
        .border = .{ .where = .all, .style = .{ .fg = tokens.border, .bg = tokens.bg_surface } },
    });
    mwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = tokens.barStyle() });
    const row_w: usize = @max(@as(usize, 12), @as(usize, mwin.width));
    const body_limit: u16 = mwin.height -| 2;

    _ = mwin.printSegment(.{
        .text = if (pq.multi_select) " ? Question (multi-select)" else " ? Question",
        .style = .{ .fg = tokens.accent, .bg = tokens.bg_surface, .bold = true },
    }, .{ .row_offset = 0 });

    if (mwin.height >= 4) {
        try renderHairlineDivider(fa, mwin, 1, tokens.border, tokens.bg_surface);
        try renderHairlineDivider(fa, mwin, @intCast(mwin.height - 2), tokens.border, tokens.bg_surface);
    }

    var cur_row: u16 = 2;
    for (q_lines) |ql| {
        if (cur_row + 1 >= body_limit) break;
        const ql_txt = try truncateUtf8ToWidth(fa, try fa.print("  {s}", .{ql}), row_w);
        _ = mwin.printSegment(.{
            .text = ql_txt,
            .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface, .bold = true },
        }, .{ .row_offset = cur_row });
        cur_row += 1;
    }
    if (cur_row + 1 < body_limit) cur_row += 1;

    for (pq.options.items, 0..) |opt, idx| {
        if (cur_row >= body_limit) break;
        const is_sel = (idx == pq.selected_idx);
        const is_checked = if (pq.multi_select and idx < 32)
            (pq.checked_mask & (@as(u32, 1) << @intCast(idx))) != 0
        else
            is_sel;
        const glyph: []const u8 = if (pq.multi_select)
            (if (is_checked) "[x]" else "[ ]")
        else
            (if (is_checked) "(●)" else "(○)");
        const row_s = try truncateUtf8ToWidth(fa, try fa.print(" {s} {s} {s}", .{ if (is_sel) "▸" else " ", glyph, opt }), row_w);
        const qst: vaxis.Style = if (is_sel)
            (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.selection_bg, .bold = true })
        else
            tokens.barStyle();
        const rwin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
        rwin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = qst });
        _ = rwin.printSegment(.{ .text = row_s, .style = qst }, .{});
        cur_row += 1;
    }

    if (cur_row < body_limit) {
        const is_other_sel = (pq.selected_idx >= pq.options.items.len);
        const other_s = if (pq.other_active)
            try fa.print("  ✎ Other: [{s}|]", .{pq.otherText()})
        else
            try fa.print(" {s} Other... (custom answer)", .{if (is_other_sel) "▸" else " "});
        const ost: vaxis.Style = if (pq.other_active)
            .{ .fg = tokens.fg_primary, .bg = tokens.bg_card, .bold = true }
        else if (is_other_sel)
            (if (tokens.mode == .no_color) .{ .reverse = true, .bold = true } else .{ .fg = tokens.fg_primary, .bg = tokens.selection_bg, .bold = true })
        else
            tokens.barStyle();
        const owin = mwin.child(.{ .x_off = 0, .y_off = @intCast(cur_row), .width = mwin.width, .height = 1 });
        owin.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = ost });
        _ = owin.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, other_s, row_w),
            .style = ost,
        }, .{});
    }

    if (mwin.height >= 4) {
        const hint = if (pq.other_active)
            "Type custom answer · Enter submit · Esc back"
        else if (pq.multi_select)
            "↑/↓ select · Space toggle · Enter submit · Esc cancel"
        else
            "↑/↓ select · Enter confirm · Esc cancel";
        _ = mwin.printSegment(.{
            .text = try truncateUtf8ToWidth(fa, hint, @max(@as(usize, 4), row_w -| 2)),
            .style = .{ .fg = tokens.fg_muted, .bg = tokens.bg_surface },
        }, .{ .row_offset = @intCast(mwin.height - 1), .col_offset = 1 });
    }
}

fn truncateUtf8ToWidth(fa: std.mem.Allocator, text: []const u8, max_cols: usize) ![]const u8 {
    if (utf8DisplayWidth(text) <= max_cols) return text;
    if (max_cols == 0) return "";
    if (max_cols == 1) return "…";
    const budget = max_cols - 1;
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
        if (used + w > budget) break;
        used += w;
        pos = next_pos;
    }
    return try fa.print("{s}…", .{text[0..pos]});
}

fn splitListMarker(raw: []const u8, is_bullet: bool) struct { marker: []const u8, body: []const u8 } {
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

fn wrapCodeTokensToWidth(fa: std.mem.Allocator, toks: []const CodeToken, max_cols: usize) ![]const []const CodeToken {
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

const TABLE_PAD_SPACES_ARR: [128]u8 = @splat(' ');
const TABLE_PAD_SPACES: []const u8 = &TABLE_PAD_SPACES_ARR;

const FormattedTableRow = struct {
    is_sep: bool,
    is_header: bool,
    text: []const u8 = "",
    spans: []const InlineSpan = &.{},
};

fn spansDisplayWidth(spans: []const InlineSpan) usize {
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

fn appendTruncatedTableCellSpans(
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

fn formatAlignedTableVisuals(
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

fn isMarkdownTableSeparator(line: []const u8) bool {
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

fn renderTextWithDetectedLinks(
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
    if (links.len == 0) {
        _ = win.printSegment(.{ .text = text, .style = base_style }, .{ .row_offset = row, .col_offset = start_col });
        return;
    }
    var col = start_col;
    var cur: usize = 0;
    for (links) |lk| {
        if (col >= max_width) break;
        if (lk.byte_start > cur and lk.byte_start <= text.len) {
            const pre = text[cur..lk.byte_start];
            _ = win.printSegment(.{ .text = pre, .style = base_style }, .{ .row_offset = row, .col_offset = col });
            col +|= win.gwidth(pre);
        }
        if (col >= max_width) break;
        if (lk.byte_end > lk.byte_start and lk.byte_end <= text.len) {
            const seg = text[lk.byte_start..lk.byte_end];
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
            }, .{ .row_offset = row, .col_offset = col });
            const sw = win.gwidth(seg);
            if (hit_opt) |hp| {
                hp.addLink(screen_x_base +| col, screen_x_base +| col +| sw, lk.uri);
            }
            col +|= sw;
            cur = lk.byte_end;
        }
    }
    if (cur < text.len and col < max_width) {
        _ = win.printSegment(.{ .text = text[cur..], .style = base_style }, .{ .row_offset = row, .col_offset = col });
    }
}

fn renderWrappedSpansRow(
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
    var col = start_col;
    for (spans) |sp| {
        if (col >= max_width) break;
        const is_bold = base_style.bold or sp.flags.bold or sp.kind == .bold or sp.kind == .bold_italic;
        const is_italic = base_style.italic or sp.flags.italic or sp.kind == .italic or sp.kind == .bold_italic;
        const is_strike = base_style.strikethrough or sp.flags.strike or sp.kind == .strike;
        const is_code = sp.flags.code or sp.kind == .code;
        var style: vaxis.Style = if (is_code) .{
            .fg = if (sp.uri.len > 0) tokens.link else tokens.code_keyword,
            .bg = tokens.bg_card,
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
        const out_txt = if (sp.kind == .link_url)
            try fa.print(" ({s})", .{sp.text})
        else
            sp.text;
        _ = win.printSegment(.{
            .text = out_txt,
            .style = style,
            .link = if (sp.uri.len > 0) .{ .uri = sp.uri } else .{},
        }, .{ .row_offset = row, .col_offset = col });
        const seg_w = win.gwidth(out_txt);
        if (sp.uri.len > 0) {
            if (hit_opt) |hp| {
                hp.addLink(col, col +| seg_w, sp.uri);
            }
        }
        col +|= seg_w;
    }
}

test "ListViewport.ensureVisible tracks selection across uniform and weighted rows" {
    _ = mem_mod;
    var vp: ListViewport = .{ .selected = 0, .scroll_offset = 0, .total_items = 10 };
    vp.ensureVisible(4);
    try std.testing.expectEqual(@as(usize, 0), vp.scroll_offset);

    // Move past bottom edge
    vp.selected = 6;
    vp.ensureVisible(4);
    try std.testing.expectEqual(@as(usize, 3), vp.scroll_offset);

    // Move back above top edge
    vp.selected = 1;
    vp.ensureVisible(4);
    try std.testing.expectEqual(@as(usize, 1), vp.scroll_offset);

    // Clamp out-of-bounds selection
    vp.selected = 99;
    vp.ensureVisible(4);
    try std.testing.expectEqual(@as(usize, 9), vp.selected);
    try std.testing.expectEqual(@as(usize, 6), vp.scroll_offset);

    // Weighted heights (expanded tail / CJK wrapped rows)
    const heights = [_]usize{ 1, 2, 3, 1, 2 };
    vp.selected = 3;
    vp.scroll_offset = 0;
    vp.ensureVisibleWeighted(&heights, 4);
    // Rows [0..3] = 1+2+3+1 = 7 > 4 -> scrolls to index 2 (3+1 = 4 <= 4)
    try std.testing.expectEqual(@as(usize, 2), vp.scroll_offset);
}

test "MarkdownStreamState handles incremental headings, lists, code fences, thinking, and syntax tokens" {
    const gpa = std.testing.allocator;
    var md = MarkdownStreamState.init();
    defer md.deinit(gpa);

    try md.feedThinking(gpa, "checking store.zig\nline two");
    try md.feedText(gpa, "# Title\n- item one\n```zig\nconst x = 42; // ok\n");
    // Unclosed code fence must remain active with fence_lang == "zig"
    try std.testing.expect(md.in_code_fence);
    try std.testing.expectEqualStrings("zig", md.currentFenceLang());
    try std.testing.expectEqual(LineKind.code_line, md.previewCurrentLine());

    try md.feedText(gpa, "```\nDone.");
    try md.flushPending(gpa);
    try std.testing.expect(!md.in_code_fence);

    try std.testing.expectEqual(LineKind.thinking, md.lines.items[0].kind);
    try std.testing.expectEqual(LineKind.thinking, md.lines.items[1].kind);
    try std.testing.expectEqual(LineKind.heading1, md.lines.items[2].kind);
    try std.testing.expectEqualStrings("Title", md.lines.items[2].text);
    try std.testing.expectEqual(LineKind.bullet_list, md.lines.items[3].kind);
    try std.testing.expectEqual(LineKind.code_fence_open, md.lines.items[4].kind);
    try std.testing.expectEqualStrings("zig", md.lines.items[4].langSlice());
    try std.testing.expectEqual(LineKind.code_line, md.lines.items[5].kind);
    try std.testing.expectEqual(LineKind.code_fence_close, md.lines.items[6].kind);
    try std.testing.expectEqual(LineKind.paragraph, md.lines.items[7].kind);

    var toks: [16]CodeToken = undefined;
    const n = tokenizeCodeLine("const x = \"hi\" // note", &toks);
    try std.testing.expect(n >= 4);
    try std.testing.expectEqual(CodeTokenKind.keyword, toks[0].kind);
    try std.testing.expectEqualStrings("const", toks[0].text);
    try std.testing.expectEqual(CodeTokenKind.comment, toks[n - 1].kind);
}

test "ThemeTokens dark (#0F0F10), light (#FFFFFF), NO_COLOR, and thinking dim+italic" {
    const dark = themeTokens(.dark);
    try std.testing.expect(vaxis.Color.eql(dark.bg_canvas, vaxis.Color.rgbFromUint(0x0F0F10)));
    try std.testing.expect(!vaxis.Color.eql(dark.code_keyword, dark.fg_primary));
    try std.testing.expect(!vaxis.Color.eql(dark.link, dark.fg_primary));
    try std.testing.expect(dark.thinkingStyle().dim and dark.thinkingStyle().italic);

    const light = themeTokens(.light);
    try std.testing.expect(vaxis.Color.eql(light.bg_canvas, vaxis.Color.rgbFromUint(0xFFFFFF)));
    try std.testing.expect(!vaxis.Color.eql(light.code_keyword, light.fg_primary));
    try std.testing.expect(!vaxis.Color.eql(light.link, light.fg_primary));

    const nc = themeTokens(resolveTheme(.dark, true));
    try std.testing.expectEqual(ThemeMode.no_color, nc.mode);
    try std.testing.expect(vaxis.Color.eql(nc.bg_canvas, .default));
    try std.testing.expect(vaxis.Color.eql(nc.fg_primary, .default));
    try std.testing.expect(vaxis.Color.eql(nc.accent, .default));
    try std.testing.expect(vaxis.Color.eql(nc.code_keyword, .default));
    try std.testing.expect(vaxis.Color.eql(nc.link, .default));
}

test "16 built-in slash commands, /compact [focus], RunningQueue 3-state, and Command Data Panel" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 16), BUILTIN_SLASH_COMMANDS.len);

    const compact = resolveSlashCommand("/compact preserve exact file paths").?;
    try std.testing.expectEqual(SlashCommandId.compact, compact.spec.id);
    try std.testing.expectEqualStrings("preserve exact file paths", compact.args);

    const effort_alias = resolveSlashCommand("/effort high").?;
    try std.testing.expectEqual(SlashCommandId.thinking, effort_alias.spec.id);
    try std.testing.expectEqualStrings("high", effort_alias.args);

    // 3-state queue
    var q: RunningQueue = .{};
    defer q.deinit(gpa);
    try q.enqueue(gpa, "next task", null);
    try std.testing.expectEqual(QueueItemMode.follow_up, q.items.items[0].mode);
    try std.testing.expectEqual(QueueItemMode.steer, q.cycleSelectedMode().?);
    try std.testing.expectEqual(QueueItemMode.cancel, q.cycleSelectedMode().?);
    try std.testing.expectEqual(QueueActionResult.cancelled, q.activateSelected(gpa));
    try std.testing.expectEqual(@as(usize, 0), q.items.items.len);

    // Command Data Panel: Tab switching, /config <-/-> editing, policy lock, and read-only cursor suppression
    var panel = DataPanelState.init();
    panel.openTab(.config);
    try std.testing.expect(panel.rendersSelectionCursor());
    // Select tui.theme and toggle dark -> light
    panel.config_vp.selected = ConfigFieldId.theme.idx();
    try std.testing.expectEqual(ConfigEditOutcome.theme_changed, panel.editSelectedConfig(1));
    try std.testing.expectEqual(ThemeMode.light, panel.currentTheme());
    // Select locked field -> rejected with -32003 notice
    panel.config_vp.selected = ConfigFieldId.permission_mode.idx();
    panel.fieldPtr(.permission_mode).locked = true;
    try std.testing.expectEqual(ConfigEditOutcome.policy_locked, panel.editSelectedConfig(1));
    try std.testing.expect(std.mem.indexOf(u8, panel.statusSlot(), "-32003") != null);
    // Switch to read-only context tab -> no selection cursor rendered
    panel.nextTab();
    try std.testing.expectEqual(DataPanelTab.context, panel.tab);
    try std.testing.expect(!panel.rendersSelectionCursor());
}

test "findAtomicAtTokenSpan and atomic @<skill|file> deletion" {
    const gpa = std.testing.allocator;

    // Backspace right after trailing space deletes `@zig-017-style ` atomically
    const s1 = "use @zig-017-style please";
    const span_bs = findAtomicAtTokenSpan(s1, 19, .backspace).?;
    try std.testing.expectEqual(@as(usize, 4), span_bs.start);
    try std.testing.expectEqual(@as(usize, 19), span_bs.end);

    // Delete at `@` deletes `@src/serve.zig ` atomically
    const s2 = "check @src/serve.zig now";
    const span_del = findAtomicAtTokenSpan(s2, 6, .delete).?;
    try std.testing.expectEqual(@as(usize, 6), span_del.start);
    try std.testing.expectEqual(@as(usize, 21), span_del.end);

    // Embedded email address is NOT treated as @token
    try std.testing.expectEqual(@as(?TokenSpan, null), findAtomicAtTokenSpan("a@b.com", 4, .backspace));

    // Composer integration: popup closed -> atomic delete; popup open -> single char delete
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "hi @skill ");
    var cur: usize = buf.items.len;
    try std.testing.expect(deleteComposerAtCursor(&buf, &cur, .backspace, false));
    try std.testing.expectEqualStrings("hi ", buf.items);
    try std.testing.expectEqual(@as(usize, 3), cur);

    try buf.appendSlice(gpa, "@abc");
    cur = buf.items.len;
    try std.testing.expect(deleteComposerAtCursor(&buf, &cur, .backspace, true));
    try std.testing.expectEqualStrings("hi @ab", buf.items);
}

test "sanitizeTerminalText strips dangerous CSI and OSC terminal escapes" {
    const gpa = std.testing.allocator;
    const dirty = "hello \x1b[31mred\x1b[0m \x1b]0;FAKE_TITLE\x07world\r\n!";
    const clean = try sanitizeTerminalText(gpa, dirty);
    defer gpa.free(clean);
    try std.testing.expectEqualStrings("hello red world\n!", clean);
}

test "slash command popup filtering, Tab completion, Enter execution, and Ctrl+P toggle" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    try state.composer.appendSlice(gpa, "/co");
    state.cursor = state.composer.items.len;
    try std.testing.expect(isSlashPopupOpen(&state));

    var matches: [BUILTIN_SLASH_COMMANDS.len]SlashCommandSpec = undefined;
    const n = filterSlashCommands(state.composer.items, &matches);
    try std.testing.expectEqual(@as(usize, 4), n); // config, compact, context, copy
    try std.testing.expectEqual(SlashCommandId.config, matches[0].id);

    // Prepare dummy Vaxis & Client (not used by Ctrl+P or /config panel opening)
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);

    var client = serve.Client.connectFd(gpa, io, -1);

    // Tab autocompletes `/config `
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/config ", state.composer.items);

    // Enter executes /config and opens the Command Data Panel
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(state.panel.open);
    try std.testing.expectEqual(DataPanelTab.config, state.panel.tab);

    // Ctrl+P toggles panel closed, then open again
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(!state.panel.open);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(state.panel.open);
}

test "TUI provider/models RPC hydration, model cycling, effort clamping, and /model refresh" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    var client = serve.Client.connectFd(gpa, io, -1);

    // 1. Hydrate provider/get response
    state.req_provider_get = 10;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":{\"base_url\":\"https://api.example.com/v1\",\"has_api_key\":true,\"model\":\"gpt-4o-mini\",\"effort\":\"off\",\"context_window\":128000,\"max_output_tokens\":4096,\"supports_vision\":true,\"supports_reasoning\":false}}");
    try std.testing.expectEqualStrings("https://api.example.com/v1", state.activeBaseUrl());
    try std.testing.expect(state.has_api_key);
    try std.testing.expectEqualStrings("gpt-4o-mini", state.activeModel());
    try std.testing.expectEqualStrings("off", state.activeEffortStr());

    // 2. Hydrate models/list response with 2 distinct models
    state.req_models_list = 11;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"active_model\":\"gpt-4o-mini\",\"active_effort\":\"off\",\"models\":[{\"id\":\"gpt-4o-mini\",\"context_window\":128000,\"max_output_tokens\":4096,\"supports_vision\":true,\"supports_reasoning\":false,\"discovered\":true},{\"id\":\"o3-mini\",\"context_window\":200000,\"max_output_tokens\":16384,\"supports_vision\":false,\"supports_reasoning\":true,\"discovered\":true}]}}");
    try std.testing.expectEqual(@as(usize, 2), state.models.items.len);

    // Effort locked to off when on non-reasoning gpt-4o-mini
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'e', .mods = .{ .alt = true } });
    try std.testing.expectEqualStrings("off", state.activeEffortStr());

    // Open Config panel and cycle model -> o3-mini (enables reasoning & updates caps)
    state.panel.openTab(.config);
    state.panel.config_vp.selected = ConfigFieldId.model.idx();
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualStrings("o3-mini", state.activeModel());
    try std.testing.expect(state.active_supports_reasoning);
    try std.testing.expect(!state.active_supports_vision);
    try std.testing.expectEqualStrings("high", state.activeEffortStr());

    // Inline edit provider.base_url -> Enter, append URL, Enter saves
    state.panel.config_vp.selected = ConfigFieldId.provider_base_url.idx();
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(state.inline_edit_active);
    state.inline_edit_buf.clearRetainingCapacity();
    try state.inline_edit_buf.appendSlice(gpa, "http://127.0.0.1:9000/v1");
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(!state.inline_edit_active);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000/v1", state.activeBaseUrl());

    // /model refresh & /model gpt-4o-mini slash commands
    state.panel.open = false;
    try executeSlashCommand(gpa, &vx, &null_w, &client, &state, .{
        .spec = BUILTIN_SLASH_COMMANDS[0],
        .args = "refresh",
    });
    try std.testing.expectEqualStrings("refreshing models", state.notice());
    try executeSlashCommand(gpa, &vx, &null_w, &client, &state, .{
        .spec = BUILTIN_SLASH_COMMANDS[0],
        .args = "gpt-4o-mini",
    });
    try std.testing.expectEqualStrings("gpt-4o-mini", state.activeModel());
    try std.testing.expectEqualStrings("off", state.activeEffortStr());
}

test "TUI config/get hydrates light theme, permission_mode, and running_queue_mode" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    try std.testing.expectEqual(ThemeMode.dark, state.theme_mode);

    var client = serve.Client.connectFd(gpa, io, -1);
    state.req_config_get = 99;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"tui_theme\":\"light\",\"permission_mode\":\"accept-edits\",\"running_queue_mode\":\"steer\",\"trusted\":true,\"branch_generation\":2}}");

    try std.testing.expectEqual(ThemeMode.light, state.theme_mode);
    try std.testing.expectEqual(ThemeMode.light, state.panel.currentTheme());
    try std.testing.expectEqualStrings("auto", state.panel.currentPerm());
    try std.testing.expectEqual(QueueItemMode.steer, state.queue.default_mode);
    try std.testing.expect(state.trusted);
    try std.testing.expectEqual(@as(u32, 2), state.branch_generation);
}

test "TUI CJK UTF-8 input, backspace/arrow navigation, paste, user message display, and turn_stats telemetry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    var client = serve.Client.connectFd(gpa, io, -1);

    // 1. Insert Chinese text + fullwidth comma + typo character, then backspace full UTF-8 codepoint
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = '你', .text = "你" });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = '好', .text = "好" });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = '，', .text = null });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = '错', .text = "错" });
    try std.testing.expectEqualStrings("你好，错", state.composer.items);

    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.backspace });
    try std.testing.expectEqualStrings("你好，", state.composer.items);
    try std.testing.expect(std.unicode.utf8ValidateSlice(state.composer.items));

    // Left arrow moves one whole Chinese char back, insert "说"
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.left });
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = '说', .text = "说" });
    try std.testing.expectEqualStrings("你好说，", state.composer.items);

    // Paste Chinese string with newline
    try insertSanitizedText(gpa, &state, "世界\n完成");
    try std.testing.expectEqualStrings("你好说世界 完成，", state.composer.items);

    // 2. Sending prompt records .user_message in timeline BEFORE AI text_delta
    sendPromptRpc(gpa, &client, "你好，测试", &state) catch {};
    try std.testing.expect(state.md.lines.items.len >= 2);
    try std.testing.expectEqual(LineKind.user_message, state.md.lines.items[0].kind);
    try std.testing.expectEqualStrings("> 你好，测试", state.md.lines.items[0].text);

    // 3. turn_stats event hydrates prompt_tokens, cached_tokens (cache_n), kv_pct, ctx_pct, and tok_per_sec
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"prompt_tokens\":12000,\"cached_tokens\":0,\"cache_n\":9000,\"completion_tokens\":36,\"elapsed_ms\":250,\"tok_per_sec\":149}}");
    try std.testing.expectEqual(@as(u64, 12000), state.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 9000), state.cached_tokens);
    try std.testing.expectEqual(@as(u32, 75), state.kv_pct);
    try std.testing.expectEqual(@as(u32, 4), state.ctx_pct);
    try std.testing.expectEqual(@as(u32, 149), state.tok_per_sec);

    // 4. Failed done event surfaces error message to both notice and timeline
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":false,\"err_msg\":\"Unauthorized\"}}");
    try std.testing.expect(!state.is_running);
    try std.testing.expectEqualStrings("Unauthorized", state.notice());
    var saw_err = false;
    for (state.md.lines.items) |ln| {
        if (std.mem.indexOf(u8, ln.text, "[error] Unauthorized") != null) saw_err = true;
    }
    try std.testing.expect(saw_err);
}

test "parseInlineMarkdown and CJK wrapTextToWidth preserve UTF-8 boundaries and column limits" {
    const gpa = std.testing.allocator;

    const spans = try parseInlineMarkdown(gpa, "Use `zig` for **fast** *code* and ~~old~~ [doc](https://x.dev)!");
    defer gpa.free(spans);
    // 0: "Use ", 1: code "zig", 2: " for ", 3: bold "fast", 4: " ", 5: italic "code",
    // 6: " and ", 7: strike "old", 8: " ", 9: link_label "doc", 10: link_url "https://x.dev", 11: "!"
    try std.testing.expectEqual(@as(usize, 12), spans.len);
    try std.testing.expectEqual(InlineSpanKind.plain, spans[0].kind);
    try std.testing.expectEqualStrings("Use ", spans[0].text);
    try std.testing.expectEqual(InlineSpanKind.code, spans[1].kind);
    try std.testing.expectEqualStrings("zig", spans[1].text);
    try std.testing.expectEqual(InlineSpanKind.bold, spans[3].kind);
    try std.testing.expectEqualStrings("fast", spans[3].text);
    try std.testing.expectEqual(InlineSpanKind.italic, spans[5].kind);
    try std.testing.expectEqualStrings("code", spans[5].text);
    try std.testing.expectEqual(InlineSpanKind.strike, spans[7].kind);
    try std.testing.expectEqualStrings("old", spans[7].text);
    try std.testing.expectEqual(InlineSpanKind.link_label, spans[9].kind);
    try std.testing.expectEqualStrings("doc", spans[9].text);
    try std.testing.expectEqual(InlineSpanKind.link_url, spans[10].kind);
    try std.testing.expectEqualStrings("https://x.dev", spans[10].text);
    try std.testing.expectEqual(InlineSpanKind.plain, spans[11].kind);
    try std.testing.expectEqualStrings("!", spans[11].text);

    // Unmatched markers fall back safely to plain text without panicking
    const fallback = try parseInlineMarkdown(gpa, "a * b and **unclosed 中文");
    defer gpa.free(fallback);
    try std.testing.expectEqual(@as(usize, 1), fallback.len);
    try std.testing.expectEqual(InlineSpanKind.plain, fallback[0].kind);

    // CJK wide char display width wrapping: max 6 columns wraps every <= 6 cols cleanly
    const cjk = "你好世界测试ABC";
    const wrapped = try wrapTextToWidth(gpa, cjk, 6);
    defer gpa.free(wrapped);
    try std.testing.expect(wrapped.len >= 3);
    for (wrapped) |line| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(line));
        try std.testing.expect(utf8DisplayWidth(line) <= 6);
    }
}

test "TUI @ autocomplete, RPC hydration, multi-line composer, history, shortcuts, and approval" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    var client = serve.Client.connectFd(gpa, io, -1);

    // 1. Hydrate @ candidates from ext/list + workspace/files
    state.req_ext_list = 41;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":41,\"result\":{\"trusted\":true,\"skills\":[{\"name\":\"zig-017-style\",\"description\":\"Zig style guide\"}]}}");
    state.req_workspace_files = 42;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":42,\"result\":{\"files\":[\"README.md\",\"src/serve.zig\",\"src/main.zig\"]}}");

    try std.testing.expect(state.trusted);
    try std.testing.expectEqual(@as(usize, 4), state.at_candidates.items.len);

    // Type "check @RE" -> Tab completes to "check @README.md "
    try insertSanitizedText(gpa, &state, "check @RE");
    try std.testing.expect(isAtPopupOpen(&state));
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("check @README.md ", state.composer.items);
    try std.testing.expect(!isAtPopupOpen(&state));

    // Ctrl+W removes "README.md " word, Ctrl+U clears to line start
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'w', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("check ", state.composer.items);
    try insertSanitizedText(gpa, &state, "alpha beta");
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'a', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'k', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("", state.composer.items);

    // Multi-line composer via Alt+Enter + Ctrl+U + History Up/Down
    try insertSanitizedText(gpa, &state, "first line");
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } });
    try insertSanitizedText(gpa, &state, "second line");
    try std.testing.expectEqualStrings("first line\nsecond line", state.composer.items);

    // Up moves inside multi-line composer to line 0
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.up });
    try std.testing.expect(state.cursor <= "first line".len);

    // Push prompt history entry directly and recall via Up/Down
    try state.pushHistory(gpa, "prior prompt");
    state.composer.clearRetainingCapacity();
    state.cursor = 0;
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqualStrings("prior prompt", state.composer.items);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqualStrings("", state.composer.items);

    // approval_required event sets pending_approval and 'y' clears/resolves it
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":77,\"tool_name\":\"bash\"}}");
    try std.testing.expect(state.pending_approval != null);
    try std.testing.expectEqualStrings("bash", state.pending_approval.?.toolName());
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'y' });
    try std.testing.expect(state.pending_approval == null);
    try std.testing.expectEqualStrings("allowed once", state.notice());
}

test "wrapSpansToWidth preserves inline styles across CJK and ASCII wraps, plus tool blocks and mouse scroll" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. wrapSpansToWidth preserves **bold** and `code` cleanly across soft wrap without leaking delimiters
    const spans = try parseInlineMarkdown(gpa, "这是***斜粗***与**非常长的加粗说明文字**和`code_fn()`以及snake_case_name与_em_");
    defer gpa.free(spans);
    try std.testing.expect(spans[1].kind == .bold_italic);
    var saw_italic_em = false;
    var broke_snake_case = false;
    for (spans) |sp| {
        if (sp.kind == .italic and std.mem.eql(u8, sp.text, "em")) saw_italic_em = true;
        if (sp.kind == .italic and std.mem.eql(u8, sp.text, "case")) broke_snake_case = true;
    }
    try std.testing.expect(saw_italic_em);
    try std.testing.expect(!broke_snake_case);

    const wrows = try wrapSpansToWidth(gpa, spans, 12);
    defer freeWrappedSpanRows(gpa, wrows);
    try std.testing.expect(wrows.len >= 3);
    var saw_wrapped_bold = false;
    for (wrows) |wrow| {
        var row_cols: usize = 0;
        for (wrow) |sp| {
            try std.testing.expect(std.unicode.utf8ValidateSlice(sp.text));
            row_cols += utf8DisplayWidth(sp.text);
            if (sp.kind == .bold) saw_wrapped_bold = true;
        }
        try std.testing.expect(row_cols <= 12);
    }
    try std.testing.expect(saw_wrapped_bold);

    // 2. Structured tool_start -> tool_end replacement + 3-line output cap
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    var client = serve.Client.connectFd(gpa, io, -1);

    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"name\":\"bash\"}}");
    try std.testing.expectEqual(@as(usize, 1), state.md.lines.items.len);
    try std.testing.expectEqual(LineKind.tool_running, state.md.lines.items[0].kind);

    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"name\":\"bash\",\"is_error\":false,\"content\":\"L1\\nL2\\nL3\\nL4\\nL5\\nL6\\nL7\\nL8\\nL9\\nL10\"}}");
    try std.testing.expectEqual(LineKind.tool_ok, state.md.lines.items[0].kind);
    try std.testing.expectEqual(@as(usize, 10), state.md.lines.items.len); // tool_ok + 8 preview lines + "... (+2 more lines)"
    try std.testing.expectEqual(LineKind.tool_output, state.md.lines.items[1].kind);
    try std.testing.expect(std.mem.indexOf(u8, state.md.lines.items[9].text, "+2 more lines") != null);

    // 3. Mouse wheel_up disengages auto_scroll and wheel_down re-engages auto_scroll at bottom
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    state.last_body_rows = 5;
    state.timeline_vp.total_items = 20;
    state.timeline_vp.scroll_offset = 15;
    state.auto_scroll = true;
    try handleMouseEvent(gpa, &vx, &state, .{ .col = 5, .row = 5, .button = .wheel_up, .mods = .{}, .type = .press });
    try std.testing.expect(!state.auto_scroll);
    try std.testing.expectEqual(@as(usize, 12), state.timeline_vp.scroll_offset);
    try handleMouseEvent(gpa, &vx, &state, .{ .col = 5, .row = 5, .button = .wheel_down, .mods = .{}, .type = .press });
    try std.testing.expect(state.auto_scroll);
    try std.testing.expectEqual(@as(usize, 15), state.timeline_vp.scroll_offset);
}

const TestRenderHarness = struct {
    alloc: std.mem.Allocator,
    env_map: std.process.Environ.Map,
    vx: vaxis.Vaxis,
    out: std.Io.Writer.Allocating,
    frame_arena: std.heap.ArenaAllocator,
    state: TuiAppState,
    client: serve.Client,

    fn init(alloc: std.mem.Allocator, io: std.Io, cols: u16, rows: u16) !TestRenderHarness {
        var env_map: std.process.Environ.Map = .init(alloc);
        errdefer env_map.deinit();
        var vx = try vaxis.init(io, alloc, &env_map, .{});
        vx.sgr = .legacy;
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try vx.resize(alloc, &out.writer, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
        return .{
            .alloc = alloc,
            .env_map = env_map,
            .vx = vx,
            .out = out,
            .frame_arena = .init(alloc),
            .state = TuiAppState.init(false),
            .client = serve.Client.connectFd(alloc, io, -1),
        };
    }

    fn deinit(self: *TestRenderHarness) void {
        self.state.deinit(self.alloc);
        self.vx.deinit(self.alloc, &self.out.writer);
        self.frame_arena.deinit();
        self.out.deinit();
        self.env_map.deinit();
    }

    fn render(self: *TestRenderHarness) !void {
        _ = self.frame_arena.reset(.retain_capacity);
        try renderFrameWithArena(self.alloc, self.frame_arena.allocator(), &self.vx, &self.out.writer, &self.state);
    }
};

fn extractRowText(alloc: std.mem.Allocator, screen: *const vaxis.Screen, row: u16) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var col: u16 = 0;
    while (col < screen.width) {
        const cell = screen.readCell(col, row) orelse {
            col += 1;
            continue;
        };
        const g = if (cell.char.grapheme.len > 0) cell.char.grapheme else " ";
        try buf.appendSlice(alloc, g);
        col += @max(@as(u16, 1), cell.char.width);
    }
    return try buf.toOwnedSlice(alloc);
}

fn findRowContaining(alloc: std.mem.Allocator, screen: *const vaxis.Screen, needle: []const u8) !?u16 {
    var r: u16 = 0;
    while (r < screen.height) : (r += 1) {
        const txt = try extractRowText(alloc, screen, r);
        defer alloc.free(txt);
        if (std.mem.indexOf(u8, txt, needle) != null) return r;
    }
    return null;
}

fn findCellAtText(alloc: std.mem.Allocator, screen: *const vaxis.Screen, row: u16, needle: []const u8) !?vaxis.Cell {
    const txt = try extractRowText(alloc, screen, row);
    defer alloc.free(txt);
    const byte_idx = std.mem.indexOf(u8, txt, needle) orelse return null;
    var col: u16 = 0;
    var cur_byte: usize = 0;
    while (col < screen.width) {
        if (cur_byte == byte_idx) return screen.readCell(col, row);
        const cell = screen.readCell(col, row) orelse break;
        const g = if (cell.char.grapheme.len > 0) cell.char.grapheme else " ";
        cur_byte += g.len;
        col += @max(@as(u16, 1), cell.char.width);
    }
    return null;
}

test "renderFrame: rich Markdown layout, code syntax colors, and aligned table" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 32);
    defer h.deinit();

    const tokens = themeTokens(.dark);
    try h.state.md.appendUserMessage(gpa, "render markdown");
    try h.state.md.feedText(gpa,
        \\# Title One
        \\Paragraph with **bold** and `inline` here.
        \\- Bullet item
        \\> Quote note
        \\```zig
        \\const x = 42;
        \\```
        \\| ColA | ColB |
        \\| --- | --- |
        \\| 1 | 2 |
        \\
    );
    try h.render();

    const screen = &h.vx.screen;
    const h1_row = (try findRowContaining(gpa, screen, "▌ Title One")).?;
    const h1_cell = (try findCellAtText(gpa, screen, h1_row, "Title")).?;
    try std.testing.expect(h1_cell.style.bold);
    try std.testing.expectEqual(tokens.accent, h1_cell.style.fg);

    const p_row = (try findRowContaining(gpa, screen, "Paragraph with bold and inline here.")).?;
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, screen, "**bold**"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, screen, "`inline`"));
    const bold_cell = (try findCellAtText(gpa, screen, p_row, "bold")).?;
    try std.testing.expect(bold_cell.style.bold);
    const code_span_cell = (try findCellAtText(gpa, screen, p_row, "inline")).?;
    try std.testing.expectEqual(tokens.bg_card, code_span_cell.style.bg);

    try std.testing.expect((try findRowContaining(gpa, screen, "• Bullet item")) != null);
    try std.testing.expect((try findRowContaining(gpa, screen, "│ Quote note")) != null);

    const fence_row = (try findRowContaining(gpa, screen, "╭─ zig")).?;
    const fence_cell = (try findCellAtText(gpa, screen, fence_row, "zig")).?;
    try std.testing.expectEqual(tokens.bg_card, fence_cell.style.bg);
    try std.testing.expect((try findRowContaining(gpa, screen, "╰────────────")) != null);

    const code_row = (try findRowContaining(gpa, screen, "const x = 42;")).?;
    const kw_cell = (try findCellAtText(gpa, screen, code_row, "const")).?;
    try std.testing.expect(kw_cell.style.bold);
    try std.testing.expectEqual(tokens.code_keyword, kw_cell.style.fg);
    const num_cell = (try findCellAtText(gpa, screen, code_row, "42")).?;
    try std.testing.expectEqual(tokens.code_number, num_cell.style.fg);

    try std.testing.expect((try findRowContaining(gpa, screen, "─┼─")) != null);
    try std.testing.expect((try findRowContaining(gpa, screen, "ColA │ ColB")) != null);
    try std.testing.expect((try findRowContaining(gpa, screen, "1    │ 2")) != null);
}

test "renderFrame: tui.view presets (compact/normal/verbose), tool (target) headers, and Ctrl+O removed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 28);
    defer h.deinit();
    h.state.md.clock_override_ms = 1000;

    try std.testing.expectEqual(DetailLevel.compact, h.state.detail_level);
    try std.testing.expectEqual(ActivityGroupMode.collapse, h.state.activity_group);
    try h.state.md.appendUserMessage(gpa, "inspect tool");
    try h.state.md.feedThinking(gpa, "secret thought 1\nsecret thought 2\n");
    h.state.md.clock_override_ms = 2400;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"prompt_tokens\":100,\"completion_tokens\":20,\"reasoning_tokens\":31}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_start\",\"call_id\":\"c1\",\"name\":\"bash\",\"args_summary\":\"git status\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"c1\",\"name\":\"bash\",\"args_summary\":\"git status\",\"is_error\":false,\"content\":\"L1\\nL2\\nL3\\nL4\\nL5\"}}");
    try h.state.md.feedText(gpa, "Done.\n");

    // 1. Default compact + collapse: single activity summary; Ctrl+O is removed and leaves view unchanged
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(ViewMode.compact, h.state.view_mode);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Activity · ran 1 cmd · thought 1.4s (31 tok)")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Ctrl+O"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "secret thought 1"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "L1"));

    // 2. normal preset: bash (git status) header + 3 tool lines + clickable expand hint
    syncViewSubModes(&h.state, .normal);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ ◇ Thinking · 1.4s · 31 tok · 2 lines")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "bash (git status) · 5 lines")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L3")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "L4"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "+2 more lines")) != null);

    // 3. verbose preset: full thinking + header duration/tok + all 5 tool lines
    syncViewSubModes(&h.state, .verbose);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▾ ◇ Thinking · 1.4s · 31 tok")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "secret thought 1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "secret thought 2")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L1")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "L5")) != null);

    // 4. back to compact
    syncViewSubModes(&h.state, .compact);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Activity · ran 1 cmd")) != null);
}

test "renderFrame: multi-turn folding auto/all/off cycles via Ctrl+T" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 30);
    defer h.deinit();

    try std.testing.expectEqual(TurnFoldMode.auto, h.state.turn_fold);
    try h.state.md.appendUserMessage(gpa, "Turn one prompt");
    try h.state.md.feedText(gpa, "Reply 1A\nReply 1B\n");
    try h.state.md.appendUserMessage(gpa, "Turn two prompt");
    try h.state.md.feedText(gpa, "Reply 2A\n");
    try h.state.md.appendUserMessage(gpa, "Turn three prompt");
    try h.state.md.feedText(gpa, "Reply 3A\n");

    // 1. auto: Turn 1 folded, Turns 2 & 3 expanded
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Turn 1: Turn one prompt")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Reply 1A"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn two prompt")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Reply 2A")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn three prompt")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Reply 3A")) != null);

    // 2. Ctrl+T -> all: Turns 1 & 2 folded, only Turn 3 expanded
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 't', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(TurnFoldMode.all, h.state.turn_fold);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Turn 1: Turn one prompt")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Turn 2: Turn two prompt")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Reply 2A"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Turn three prompt")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Reply 3A")) != null);

    // 3. Ctrl+T -> off: all 3 turns expanded
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 't', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(TurnFoldMode.off, h.state.turn_fold);
    try h.render();
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "▸ Turn 1:"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Reply 1A")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Reply 2A")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Reply 3A")) != null);
}

test "renderFrame: sticky scrolled user prompt header and unclipped bottom" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 20);
    defer h.deinit();

    h.state.turn_fold = .off;
    try h.state.md.appendUserMessage(gpa, "First prompt alpha");
    for (1..26) |idx| {
        var line_buf: [32]u8 = undefined;
        const s = try std.fmt.bufPrint(&line_buf, "AlphaLine {d:02}\n", .{idx});
        try h.state.md.feedText(gpa, s);
    }
    try h.state.md.appendUserMessage(gpa, "Second prompt beta");
    for (1..16) |idx| {
        var line_buf: [32]u8 = undefined;
        const s = try std.fmt.bufPrint(&line_buf, "BetaLine {d:02}\n", .{idx});
        try h.state.md.feedText(gpa, s);
    }
    try h.state.md.feedText(gpa, "FINAL_LINE_END\n");

    // 1. scroll_offset == 0: original user_message at body row 0 (screen row 0, no top bar), no sticky duplicate
    h.state.auto_scroll = false;
    h.state.timeline_vp.scroll_offset = 0;
    try h.render();
    const top_row_zero = try extractRowText(gpa, &h.vx.screen, 0);
    defer gpa.free(top_row_zero);
    try std.testing.expect(std.mem.indexOf(u8, top_row_zero, "▎> First prompt alpha") != null or std.mem.indexOf(u8, top_row_zero, "▎ > First prompt alpha") != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Turn #1"));

    // 2. Scrolled into Turn 1 -> sticky Turn #1 header pinned at body row 0 (screen row 0)
    h.state.timeline_vp.scroll_offset = 6;
    try h.render();
    const sticky1 = try extractRowText(gpa, &h.vx.screen, 0);
    defer gpa.free(sticky1);
    try std.testing.expect(std.mem.indexOf(u8, sticky1, "▎ ▸ First prompt alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, sticky1, "Turn #1") != null);

    // 3. Scrolled into Turn 2 -> sticky switches to Turn #2
    h.state.timeline_vp.scroll_offset = 30;
    try h.render();
    const sticky2 = try extractRowText(gpa, &h.vx.screen, 0);
    defer gpa.free(sticky2);
    try std.testing.expect(std.mem.indexOf(u8, sticky2, "▎ ▸ Second prompt beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, sticky2, "Turn #2") != null);

    // 4. Auto-scroll to bottom: sticky Turn #2 shown AND FINAL_LINE_END is unclipped
    h.state.auto_scroll = true;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "FINAL_LINE_END")) != null);
    const sticky_bot = try extractRowText(gpa, &h.vx.screen, 0);
    defer gpa.free(sticky_bot);
    try std.testing.expect(std.mem.indexOf(u8, sticky_bot, "Turn #2") != null);
}

test "renderFrame: composer has vertical padding and canvas breathing room and collapses on short height" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    const tokens = themeTokens(.dark);
    try h.render();

    const screen = &h.vx.screen;
    // Row 23 = bottom status bar, Row 22 = blank bottom gap, Rows 19 & 21 = hairline dividers on bg_canvas, Row 20 = composer on bg_canvas, Row 18 = blank top gap
    const bar_txt = try extractRowText(gpa, screen, 23);
    defer gpa.free(bar_txt);
    try std.testing.expect(std.mem.indexOf(u8, bar_txt, "ctx ") != null);

    const top_div = try extractRowText(gpa, screen, 19);
    defer gpa.free(top_div);
    const bot_div = try extractRowText(gpa, screen, 21);
    defer gpa.free(bot_div);
    try std.testing.expect(std.mem.indexOf(u8, top_div, "────") != null);
    try std.testing.expect(std.mem.indexOf(u8, bot_div, "────") != null);

    const comp_txt = try extractRowText(gpa, screen, 20);
    defer gpa.free(comp_txt);
    try std.testing.expect(std.mem.indexOf(u8, comp_txt, ">") != null);
    try std.testing.expect(std.mem.indexOf(u8, comp_txt, "Message zbit") != null);
    for ([_]u16{ 19, 20, 21 }) |pad_row| {
        const comp_cell = screen.readCell(Layout.composer_margin_x, pad_row).?;
        try std.testing.expectEqual(tokens.bg_canvas, comp_cell.style.bg);
    }

    for ([_]u16{ 18, 22 }) |gap_row| {
        var c: u16 = 0;
        while (c < screen.width) : (c += 1) {
            const cell = screen.readCell(c, gap_row).?;
            try std.testing.expectEqualStrings(" ", cell.char.grapheme);
            try std.testing.expectEqual(tokens.bg_canvas, cell.style.bg);
        }
    }

    // Tiny terminal height (< composer_gap_min_height & composer_pad_min_height): padding & gaps collapse cleanly
    try h.vx.resize(gpa, &h.out.writer, .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    try h.render();
    const tiny_bar = try extractRowText(gpa, &h.vx.screen, 7);
    defer gpa.free(tiny_bar);
    try std.testing.expect(std.mem.indexOf(u8, tiny_bar, "ctx ") != null);
    const tiny_comp_cell = h.vx.screen.readCell(Layout.composer_margin_x, 6).?;
    try std.testing.expectEqual(tokens.bg_canvas, tiny_comp_cell.style.bg);
}

test "renderFrame: dark/light theme RGB cells, user > highlight, and no top bar" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 20);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "hello user");

    // Dark theme
    h.state.theme_mode = .dark;
    try h.render();
    const dark_tokens = themeTokens(.dark);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "zbit · "));

    const u_row_d = (try findRowContaining(gpa, &h.vx.screen, "hello user")).?;
    const u_row_d_txt = try extractRowText(gpa, &h.vx.screen, u_row_d);
    defer gpa.free(u_row_d_txt);
    try std.testing.expect(std.mem.indexOf(u8, u_row_d_txt, "▎") != null);
    const u_cell_d = (try findCellAtText(gpa, &h.vx.screen, u_row_d, "hello")).?;
    try std.testing.expectEqual(dark_tokens.bg_card, u_cell_d.style.bg);
    try std.testing.expectEqual(dark_tokens.bg_canvas, h.vx.screen.readCell(0, 5).?.style.bg);
    try std.testing.expectEqual(dark_tokens.bg_surface, h.vx.screen.readCell(0, 19).?.style.bg);

    // Light theme
    h.state.theme_mode = .light;
    try h.render();
    const light_tokens = themeTokens(.light);
    const u_row_l = (try findRowContaining(gpa, &h.vx.screen, "hello user")).?;
    const u_cell_l = (try findCellAtText(gpa, &h.vx.screen, u_row_l, "hello")).?;
    try std.testing.expectEqual(light_tokens.bg_card, u_cell_l.style.bg);
    try std.testing.expectEqual(light_tokens.fg_primary, u_cell_l.style.fg);
    try std.testing.expectEqual(light_tokens.bg_canvas, h.vx.screen.readCell(0, 5).?.style.bg);
    try std.testing.expectEqual(light_tokens.bg_surface, h.vx.screen.readCell(0, 19).?.style.bg);
}

test "renderFrame: Ctrl+P grouped Config panel exposes tui.view & editable 3-tier permissions and Esc closes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // Open Config panel via Ctrl+P
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(h.state.panel.open);
    try h.render();

    // Navigate down to `view` -> Appearance group + unified view visible
    var steps: usize = 0;
    while (steps < @backingInt(ConfigFieldId.view)) : (steps += 1) {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    }
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "── Appearance ──")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "view")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "compact (")) != null);

    // Cycle view compact -> normal -> verbose via Right arrow
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqual(ViewMode.verbose, h.state.view_mode);
    try std.testing.expectEqual(DetailLevel.verbose, h.state.detail_level);
    try std.testing.expectEqual(TurnFoldMode.off, h.state.turn_fold);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "verbose (")) != null);

    // Move down to permissions and cycle ask -> auto -> full-access cleanly (never locked)
    while (steps < @backingInt(ConfigFieldId.permission_mode)) : (steps += 1) {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    }
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "── Safety ──")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "ask (")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualStrings("auto", h.state.panel.currentPerm());
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualStrings("full-access", h.state.panel.currentPerm());

    // Esc closes panel cleanly
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!h.state.panel.open);
    try h.render();
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "1 config"));
}

test "applyConfigPayload hydrates source, locked, tui.view, normalized permissions, and legacy fallback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    var client = serve.Client.connectFd(gpa, io, -1);

    state.req_config_get = 77;
    try handleRpcEvent(
        gpa,
        &state,
        &client,
        "{\"jsonrpc\":\"2.0\",\"id\":77,\"result\":{\"fields\":[" ++
            "{\"key\":\"tui.theme\",\"group\":\"appearance\",\"label\":\"theme\",\"value\":\"light\",\"options\":[\"dark\",\"light\"],\"source\":\"global\",\"locked\":false}," ++
            "{\"key\":\"tui.view\",\"group\":\"appearance\",\"label\":\"view\",\"value\":\"verbose\",\"options\":[\"compact\",\"normal\",\"verbose\"],\"source\":\"project\",\"locked\":true}," ++
            "{\"key\":\"permission_mode\",\"group\":\"safety\",\"label\":\"permissions\",\"value\":\"full_access\",\"options\":[\"ask\",\"auto\",\"full-access\"],\"source\":\"cli\",\"locked\":false}" ++
            "]}}",
    );

    try std.testing.expectEqual(ThemeMode.light, state.theme_mode);
    try std.testing.expectEqual(ViewMode.verbose, state.view_mode);
    try std.testing.expectEqual(DetailLevel.verbose, state.detail_level);
    try std.testing.expectEqual(TurnFoldMode.off, state.turn_fold);
    try std.testing.expectEqualStrings("global", state.panel.field(.theme).source);
    try std.testing.expectEqualStrings("project", state.panel.field(.view).source);
    try std.testing.expect(state.panel.field(.view).locked);
    try std.testing.expectEqualStrings("full-access", state.panel.currentPerm());
    try std.testing.expect(!state.panel.field(.permission_mode).locked);

    // Legacy flat fallback (`tui_detail_level`) hydrates `view` cleanly
    state.req_config_get = 78;
    try handleRpcEvent(
        gpa,
        &state,
        &client,
        "{\"jsonrpc\":\"2.0\",\"id\":78,\"result\":{\"tui_detail_level\":\"normal\",\"permission_mode\":\"accept_edits\"}}",
    );
    try std.testing.expectEqual(ViewMode.normal, state.view_mode);
    try std.testing.expectEqual(ActivityGroupMode.separate, state.activity_group);
    try std.testing.expectEqualStrings("auto", state.panel.currentPerm());
}

test "benchmarkRenderFrames measures 80x24 TUI frames cleanly with zero leaks" {
    const m = try benchmarkRenderFrames(std.testing.io, std.testing.allocator, 6, .auto, 3);
    try std.testing.expectEqual(@as(usize, 6), m.turns);
    try std.testing.expect(m.visual_rows > 0);
    try std.testing.expect(m.peak_frame_bytes > 0);
    try std.testing.expect(m.peak_cache_bytes > 0);
    try std.testing.expect(m.frame_allocs > 0);
    try std.testing.expectEqual(@as(usize, 1), m.cache_misses);
    try std.testing.expect(m.cache_hits >= 5);
}

test "MarkdownStreamState matches overlapping tool_start/tool_end by call_id and attaches output per call" {
    const gpa = std.testing.allocator;
    var md = MarkdownStreamState.init();
    defer md.deinit(gpa);

    try md.appendToolStartWithId(gpa, "call_a", "read");
    try md.appendToolStartWithId(gpa, "call_b", "read");
    try md.appendToolEndWithId(gpa, "call_a", "read", false, "alpha line");
    try md.appendToolEndWithId(gpa, "call_b", "read", true, "beta error");

    try std.testing.expectEqual(LineKind.tool_ok, md.lines.items[0].kind);
    try std.testing.expectEqualStrings("call_a", md.lines.items[0].callIdSlice());
    try std.testing.expectEqual(LineKind.tool_output, md.lines.items[1].kind);
    try std.testing.expectEqualStrings("alpha line", md.lines.items[1].text);
    try std.testing.expectEqual(LineKind.tool_err, md.lines.items[2].kind);
    try std.testing.expectEqualStrings("call_b", md.lines.items[2].callIdSlice());
    try std.testing.expectEqual(LineKind.tool_output, md.lines.items[3].kind);
    try std.testing.expectEqualStrings("beta error", md.lines.items[3].text);
}

test "thinking duration and token counter distinguish exact zero vs byte fallback and freeze on text/done" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. Live streaming estimated fallback (~N tok) and ticking duration
    h.state.md.clock_override_ms = 5000;
    try h.state.md.appendUserMessage(gpa, "think about tokens");
    try h.state.md.feedThinking(gpa, "abcdefgh"); // 8 bytes -> ~2 tok
    h.state.md.clock_override_ms = 5600;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "◇ Thinking · 0.6s · ~2 tok")) != null);
    try std.testing.expect(h.state.shimmer_active.load(.acquire));

    // Advance clock before freeze -> freezes on text arrival
    h.state.md.clock_override_ms = 6200;
    try h.state.md.feedText(gpa, "Final reply");
    try h.state.md.flushPending(gpa);
    h.state.md.clock_override_ms = 9999; // frozen duration must NOT advance to 4.9s
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "◇ Thinking · 1.2s · ~2 tok")) != null);
    try std.testing.expect(!h.state.shimmer_active.load(.acquire));

    // 2. Provider explicit reasoning_tokens = 0 overrides estimate
    h.state.md.clock_override_ms = 10000;
    try h.state.md.appendUserMessage(gpa, "zero tok turn");
    try h.state.md.feedThinking(gpa, "some short thought\n");
    h.state.md.clock_override_ms = 10300;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"prompt_tokens\":20,\"completion_tokens\":5,\"reasoning_tokens\":0}}");
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "◇ Thinking · 0.3s · 0 tok")) != null);
}

test "activity_group modes collapse semantic categories, separate, and expand cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 120, 28);
    defer h.deinit();
    h.state.md.clock_override_ms = 100;

    try h.state.md.appendUserMessage(gpa, "multi-tool activity");
    try h.state.md.feedThinking(gpa, "plan reads and edits\n");
    h.state.md.clock_override_ms = 1200;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"prompt_tokens\":50,\"completion_tokens\":10,\"reasoning_tokens\":15}}");
    for ([_][]const u8{ "bash", "bash", "read", "edit", "grep", "bash" }) |tname| {
        const is_err = std.mem.eql(u8, tname, "bash");
        try h.state.md.appendToolStart(gpa, tname);
        try h.state.md.appendToolEnd(gpa, tname, is_err and false, "ok");
    }
    try h.state.md.appendToolStart(gpa, "job");
    try h.state.md.appendToolEnd(gpa, "job", true, "boom");
    try h.state.md.feedText(gpa, "All done.\n");

    // 1. Default collapse: single semantic activity header summarizing all adjacent ops
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "✕ Activity · ran 4 cmds · read 1 file · edited 1 file · searched 1 · 1 failed · thought 1.1s (15 tok)")) != null);

    // 2. separate: displays separate ◇ Thinking + individual tool headers
    h.state.activity_group = .separate;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ ◇ Thinking · 1.1s · 15 tok · 1 lines")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "read · 1 line")) != null);

    // 3. expand: shows thinking body and tool outputs even at compact detail_level
    h.state.activity_group = .expand;
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "plan reads and edits")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "boom")) != null);
}

test "RGB shimmer sweeps active header when enabled and respects NO_COLOR and shimmer=false" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Shimmer ON in dark mode: produces varied RGB cell fg across active header across phases
    var h = try TestRenderHarness.init(gpa, io, 80, 20);
    defer h.deinit();
    h.state.md.clock_override_ms = 1000;
    try h.state.md.appendUserMessage(gpa, "shimmer");
    try h.state.md.feedThinking(gpa, "active stream");
    h.state.shimmer_phase = 2;
    try h.render();
    const srow = (try findRowContaining(gpa, &h.vx.screen, "◇ Thinking")).?;
    const c_a = h.vx.screen.readCell(2, srow).?;
    const c_b = h.vx.screen.readCell(4, srow).?;
    try std.testing.expect(!std.meta.eql(c_a.style.fg, c_b.style.fg));

    // 2. shimmer_enabled = false disables shimmer wave (uniform fg, shimmer_active = false)
    h.state.shimmer_enabled = false;
    try h.render();
    try std.testing.expect(!h.state.shimmer_active.load(.acquire));
    const u_a = h.vx.screen.readCell(2, srow).?;
    const u_b = h.vx.screen.readCell(4, srow).?;
    try std.testing.expectEqual(u_a.style.fg, u_b.style.fg);

    // 3. NO_COLOR disables color completely (.default fg)
    var h_nc = try TestRenderHarness.init(gpa, io, 80, 20);
    defer h_nc.deinit();
    h_nc.state.no_color = true;
    h_nc.state.theme_mode = .no_color;
    try h_nc.state.md.appendUserMessage(gpa, "no color");
    try h_nc.state.md.feedThinking(gpa, "active");
    try h_nc.render();
    const nc_row = (try findRowContaining(gpa, &h_nc.vx.screen, "◇ Thinking")).?;
    const nc_cell = h_nc.vx.screen.readCell(2, nc_row).?;
    try std.testing.expectEqual(vaxis.Color.default, nc_cell.style.fg);
    try std.testing.expect(!h_nc.state.shimmer_active.load(.acquire));
}

test "VisualRowCache hits on scroll/phase updates and invalidates on empty-output tool_end, Ctrl+T, resize, and reset" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "cache test");
    try h.state.md.appendToolStartWithId(gpa, "c_empty", "read");
    try h.render();
    try std.testing.expectEqual(@as(usize, 1), h.state.row_cache.misses);
    try std.testing.expectEqual(@as(usize, 0), h.state.row_cache.hits);

    // Idle re-render & shimmer phase tick hit cache without rebuild
    h.state.shimmer_phase +%= 1;
    try h.render();
    try std.testing.expectEqual(@as(usize, 1), h.state.row_cache.misses);
    try std.testing.expectEqual(@as(usize, 1), h.state.row_cache.hits);

    // Empty-output tool_end MUST invalidate cache via committed_generation
    try h.state.md.appendToolEndWithId(gpa, "c_empty", "read", false, "");
    try h.render();
    try std.testing.expectEqual(@as(usize, 2), h.state.row_cache.misses);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Activity · read 1 file")) != null);

    // Ctrl+T invalidates cache
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 't', .mods = .{ .ctrl = true } });
    try h.render();
    try std.testing.expectEqual(@as(usize, 3), h.state.row_cache.misses);

    // Width resize invalidates cache
    try h.vx.resize(gpa, &h.out.writer, .{ .rows = 24, .cols = 64, .x_pixel = 0, .y_pixel = 0 });
    try h.render();
    try std.testing.expectEqual(@as(usize, 4), h.state.row_cache.misses);

    // /new reset invalidates cache cleanly
    h.state.md.reset(gpa);
    try h.render();
    try std.testing.expectEqual(@as(usize, 5), h.state.row_cache.misses);
    try std.testing.expectEqual(@as(usize, 0), h.state.row_cache.rows.len);
}

test "mouse click-to-fold toggles local activity and turn folding symmetrically and sets hover pointer shape" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 28);
    defer h.deinit();
    h.state.md.clock_override_ms = 500;

    try h.state.md.appendUserMessage(gpa, "foldable turn prompt");
    try h.state.md.feedThinking(gpa, "inner thought body\n");
    try h.state.md.appendToolStartWithTarget(gpa, "", "read", "src/tui.zig");
    try h.state.md.appendToolEndWithTarget(gpa, "", "read", "src/tui.zig", false, "line one content");
    try h.state.md.feedText(gpa, "Turn reply line\n");
    try h.render();

    // 1. Motion over activity header sets pointer hover; off-target resets to default
    const act_row = (try findRowContaining(gpa, &h.vx.screen, "▸ Activity")).?;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(act_row),
        .button = .none,
        .mods = .{},
        .type = .motion,
    });
    try std.testing.expect(h.state.hover_pointer);

    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 0,
        .row = 27,
        .button = .none,
        .mods = .{},
        .type = .motion,
    });
    try std.testing.expect(!h.state.hover_pointer);

    // 2. Left click on activity header expands it AND keeps clickable `▾ Activity` header + child `read (src/tui.zig)`
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(act_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try std.testing.expectEqual(ViewMode.compact, h.state.view_mode);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▾ Activity")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "◇ Thinking")) != null);

    // 3. Click on tool header expands tool output locally (`▾ ✓ read (src/tui.zig)`)
    const tool_row = (try findRowContaining(gpa, &h.vx.screen, "read (src/tui.zig) · 1 line")).?;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(tool_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "line one content")) != null);

    // 3b. Click `▾ Activity` parent header collapses whole activity group symmetrically in 1 click
    const act_exp_row = (try findRowContaining(gpa, &h.vx.screen, "▾ Activity")).?;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(act_exp_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Activity")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "line one content"));

    // 4. Click on user prompt row folds/unfolds the turn
    const user_row = (try findRowContaining(gpa, &h.vx.screen, "foldable turn prompt")).?;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 4,
        .row = @intCast(user_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ Turn 1: foldable turn prompt")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Turn reply line"));
}

test "auto-link detects URLs and existing workspace files/dirs with OSC 8 and Ctrl+click open" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/hello.zig", .data = "pub fn main() void {}\n" });
    var ws_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_len = try tmp.dir.realPath(io, &ws_abs_buf);
    const ws_abs = ws_abs_buf[0..ws_len];

    var h = try TestRenderHarness.init(gpa, io, 100, 24);
    defer h.deinit();
    h.state.io_opt = io;
    h.state.setWorkspaceAbs(ws_abs);
    h.state.suppress_system_open_for_test = true;

    try h.state.md.appendUserMessage(gpa, "check docs");
    try h.state.md.feedText(gpa, "Visit https://ziglang.org/docs and edit src/hello.zig or src plus missing/ghost.zig\n");
    try h.render();

    const row = (try findRowContaining(gpa, &h.vx.screen, "ziglang.org")).?;
    const url_cell = (try findCellAtText(gpa, &h.vx.screen, row, "https://ziglang.org/docs")).?;
    try std.testing.expectEqualStrings("https://ziglang.org/docs", url_cell.link.uri);

    const file_cell = (try findCellAtText(gpa, &h.vx.screen, row, "src/hello.zig")).?;
    const exp_uri = try gpa.print("file://{s}/src/hello.zig", .{ws_abs});
    defer gpa.free(exp_uri);
    try std.testing.expectEqualStrings(exp_uri, file_cell.link.uri);

    const ghost_cell = (try findCellAtText(gpa, &h.vx.screen, row, "missing/ghost.zig")).?;
    try std.testing.expectEqualStrings("", ghost_cell.link.uri);

    // Verify Ctrl+click records lastOpenedUri on URL
    const txt = try extractRowText(gpa, &h.vx.screen, row);
    defer gpa.free(txt);
    const url_col: u16 = @intCast(std.mem.indexOf(u8, txt, "https://ziglang.org/docs").?);
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = @intCast(url_col + 2),
        .row = @intCast(row),
        .button = .left,
        .mods = .{ .ctrl = true },
        .type = .press,
    });
    try std.testing.expectEqualStrings("https://ziglang.org/docs", h.state.lastOpenedUri());
}

test "bottom-docked Approval and Escalation panels cover composer cleanly and resolve with deny note" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. Escalation event renders bottom-docked panel covering composer (matches Ctrl+P width/docking)
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":42,\"tool_name\":\"bash\",\"args_summary\":\"rm -rf /tmp/outside\",\"is_escalation\":true,\"reason\":\"outside workspace write\"}}",
    );
    try std.testing.expect(h.state.pending_approval != null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Escalation Required")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Tool:   bash")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "outside workspace write")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "y allow")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Allow for session"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Message zbit"));
    // Bottom border of panel sits at row 21 (flush above row 22 bottom gap & row 23 bottom bar)
    const esc_hint_row = (try findRowContaining(gpa, &h.vx.screen, "d note")).?;
    try std.testing.expectEqual(@as(u16, 20), esc_hint_row);

    // Pressing 'a' MUST NOT dismiss an escalation modal
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a' });
    try std.testing.expect(h.state.pending_approval != null);

    // 2. Press 'd', type denial reason, press Enter -> resolves and clears modal
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'd' });
    try std.testing.expect(h.state.pending_approval.?.deny_note_active);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Type denial reason")) != null);
    for ("use read only") |ch| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch });
    }
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.pending_approval == null);
    try std.testing.expectEqualStrings("tool denied", h.state.notice());

    // 3. Standard approval card with 'y' quick accept
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":43,\"tool_name\":\"write\",\"args_summary\":\"foo.zig\",\"is_escalation\":false,\"reason\":\"permission mode ask\"}}",
    );
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Approval Required")) != null);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'y' });
    try std.testing.expect(h.state.pending_approval == null);
    try std.testing.expectEqualStrings("allowed once", h.state.notice());
}

test "bottom-docked ask_user_question panel covers composer and supports multi-select & Other" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"question_required\",\"question_id\":\"q9\",\"question\":\"Pick features?\",\"options\":[\"Auth\",\"Cache\"],\"multi_select\":true}}",
    );
    try std.testing.expect(h.state.pending_question != null);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Question (multi-select)")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "[ ] Auth")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Other...")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Space toggle")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Question pending…"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Message zbit"));

    // Toggle first checkbox, navigate to Other..., enter custom text, submit
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ' ' });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.pending_question.?.other_active);
    for ("TLS") |ch| {
        try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = ch });
    }
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "✎ Other: [TLS|]")) != null);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.pending_question == null);
    try std.testing.expectEqualStrings("answer sent", h.state.notice());
}

test "bottom bar shows cache%, panel hides composer with fixed tabs and stable footer across all tabs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 26);
    defer h.deinit();

    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"turn_stats\",\"prompt_tokens\":1000,\"cached_tokens\":400,\"completion_tokens\":80,\"tok_per_sec\":125}}",
    );
    try h.render();
    const bot = try extractRowText(gpa, &h.vx.screen, 25);
    defer gpa.free(bot);
    try std.testing.expect(std.mem.indexOf(u8, bot, "cache 40%") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, bot, "KV "));

    // Verify "Tab/1-5 switch · Esc close" sits at the exact same display column index across all 5 tabs
    var expected_nav_col: ?usize = null;
    for ([_]DataPanelTab{ .config, .context, .jobs, .status, .help }) |tab| {
        h.state.panel.openTab(tab);
        try h.render();
        const nav_row = (try findRowContaining(gpa, &h.vx.screen, "Tab/1-5 switch · Esc close")).?;
        const row_txt = try extractRowText(gpa, &h.vx.screen, nav_row);
        defer gpa.free(row_txt);
        const byte_col = std.mem.indexOf(u8, row_txt, "Tab/1-5 switch · Esc close").?;
        const col = utf8DisplayWidth(row_txt[0..byte_col]);
        if (expected_nav_col) |prev| {
            try std.testing.expectEqual(prev, col);
        } else {
            expected_nav_col = col;
        }
    }

    // Transient status message on left keeps right-hand nav hints at exact same display column
    h.state.panel.openTab(.config);
    h.state.panel.setStatusSlot("Config saved");
    try h.render();
    {
        const nav_row = (try findRowContaining(gpa, &h.vx.screen, "Tab/1-5 switch · Esc close")).?;
        const row_txt = try extractRowText(gpa, &h.vx.screen, nav_row);
        defer gpa.free(row_txt);
        try std.testing.expect(std.mem.indexOf(u8, row_txt, "Config saved") != null);
        const byte_col = std.mem.indexOf(u8, row_txt, "Tab/1-5 switch · Esc close").?;
        try std.testing.expectEqual(expected_nav_col.?, utf8DisplayWidth(row_txt[0..byte_col]));
    }

    // Context tab: composer hidden, fixed tab strip, progress bars
    h.state.panel.openTab(.context);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "1 config")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "2 context")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "── Context & Cache Telemetry ──")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "cache hit rate")) != null);
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "Message zbit"));

    // Jobs tab: table header & hydrated row
    h.state.req_jobs_list = 88;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":88,\"result\":{\"jobs\":[{\"id\":3,\"pgid\":9001,\"running\":true,\"exit_code\":-1,\"elapsed_ms\":1200,\"label\":\"dev\",\"command\":\"sleep 60\"}]}}",
    );
    h.state.panel.openTab(.jobs);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "PGID")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "9001")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "x kill -pgid")) != null);

    // Status tab: includes read-only wal.fsync_mode=full_barrier
    h.state.panel.openTab(.status);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "wal.fsync_mode=full_barrier")) != null);

    // Help tab: structured non-clipped single-column sections at 80 cols
    h.state.panel.openTab(.help);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "── Keybindings ──")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Toggle Config / Data panel")) != null);
}

test "ListViewport, flush popup positioning, 1/N counter, and slash popup wrap-around" {
    var vp: ListViewport = .{ .total_items = 4 };
    vp.moveUpWrap(4);
    try std.testing.expectEqual(@as(usize, 3), vp.selected);
    vp.moveDownWrap(4);
    try std.testing.expectEqual(@as(usize, 0), vp.selected);

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // Default placeholder must not advertise newline hints
    try h.render();
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "newline"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Message zbit")) != null);

    // Shift+Enter, Alt+Enter, and Ctrl+J all insert newlines into composer
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'a' });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'b' });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'j', .mods = .{ .ctrl = true } });
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'c' });
    try std.testing.expectEqualStrings("a\nb\nc", h.state.composer.items);
    h.state.composer.clearRetainingCapacity();
    h.state.cursor = 0;

    try h.state.composer.appendSlice(gpa, "/");
    h.state.cursor = h.state.composer.items.len;
    try h.render();

    var matches: [BUILTIN_SLASH_COMMANDS.len]SlashCommandSpec = undefined;
    const mcount = filterSlashCommands(h.state.composer.items, &matches);
    try std.testing.expect(mcount > 1);
    try std.testing.expectEqual(@as(usize, 0), h.state.slash_popup_vp.selected);

    // Top border includes 1/N index counter and bottom border sits flush above composer top divider (row 18 vs row 19)
    var cnt_buf: [24]u8 = undefined;
    const expect_cnt1 = try std.fmt.bufPrint(&cnt_buf, "1/{d}", .{mcount});
    const badge_row = (try findRowContaining(gpa, &h.vx.screen, expect_cnt1)).?;
    const vis_rows = @min(mcount, Layout.slash_popup_max_rows);
    const bot_border_row = badge_row + @as(u16, @intCast(vis_rows)) + 1;
    // Composer top hairline divider is at row 19 on an 80x24 screen -> popup bottom border MUST be at row 18
    try std.testing.expectEqual(@as(u16, 18), bot_border_row);

    // Up from 0 wraps to last command and updates badge to N/N
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(mcount - 1, h.state.slash_popup_vp.selected);
    try h.render();
    const expect_cnt_last = try std.fmt.bufPrint(&cnt_buf, "{d}/{d}", .{ mcount, mcount });
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, expect_cnt_last)) != null);

    // Down from last wraps back to 0
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(@as(usize, 0), h.state.slash_popup_vp.selected);
}

test "slash argument pickers and /resume hides session ID and shows local TZ timestamp on right" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 90, 24);
    defer h.deinit();
    // CST-8 => UTC+8 so 1765411200 (2025-12-11 00:00 UTC) displays as 2025-12-11 08:00
    h.state.local_tz_fixed_offset = parsePosixTzFixedOffsetSec("CST-8");
    try std.testing.expectEqual(@as(?i32, 8 * 3600), h.state.local_tz_fixed_offset);

    // Hydrate /models/list and /session/list responses
    h.state.req_models_list = 41;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":41,\"result\":{\"models\":[{\"id\":\"qwen-35b\",\"context_window\":262144,\"max_output_tokens\":32768,\"supports_vision\":true,\"supports_reasoning\":true,\"default_effort\":\"high\"},{\"id\":\"qwen-27b\",\"context_window\":131072,\"max_output_tokens\":16384,\"supports_vision\":false,\"supports_reasoning\":true,\"default_effort\":\"medium\"}]}}",
    );
    h.state.req_sessions_list = 42;
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"id\":42,\"result\":{\"sessions\":[{\"id\":\"s_1765411200_405233\",\"title\":\"previous bugfix session\",\"turns\":2,\"updated_sec\":1765411200,\"is_current\":false}]}}",
    );

    // 1. `/model ` opens argument picker listing both models + refresh, Enter selects qwen-27b
    try h.state.composer.appendSlice(gpa, "/model ");
    h.state.cursor = h.state.composer.items.len;
    try std.testing.expect(isSlashArgPopupOpen(&h.state));
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "qwen-27b")) != null);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(@as(usize, 1), h.state.slash_arg_vp.selected);
    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("qwen-27b", h.state.activeModel());
    try std.testing.expectEqual(@as(usize, 0), h.state.composer.items.len);

    // 2. `/thinking `, `/permissions `, `/theme ` open pickers
    for ([_][]const u8{ "/thinking ", "/permissions ", "/theme " }) |prefix| {
        h.state.composer.clearRetainingCapacity();
        try h.state.composer.appendSlice(gpa, prefix);
        h.state.cursor = h.state.composer.items.len;
        try std.testing.expect(isSlashArgPopupOpen(&h.state));
        try h.render();
    }

    // 3. `/resume ` hides session ID (`405233`), shows title on left & local-TZ time on right, and handles resume RPC error visibly
    h.state.composer.clearRetainingCapacity();
    try h.state.composer.appendSlice(gpa, "/resume ");
    h.state.cursor = h.state.composer.items.len;
    try h.render();
    const res_row = (try findRowContaining(gpa, &h.vx.screen, "previous bugfix session")).?;
    const res_txt = try extractRowText(gpa, &h.vx.screen, res_row);
    defer gpa.free(res_txt);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, res_txt, "405233"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, res_txt, "turns"));
    const title_col = std.mem.indexOf(u8, res_txt, "previous bugfix session").?;
    const time_col = std.mem.indexOf(u8, res_txt, "2025-12-11 08:00").?;
    try std.testing.expect(time_col > title_col + 20);

    try handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("resuming session", h.state.notice());
    try std.testing.expectEqual(@as(usize, 0), h.state.composer.items.len);

    // Verify RPC error on session/resume is surfaced visibly rather than silently dropped
    h.state.req_session_resume = 99;
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"id\":99,\"error\":{\"code\":-32003,\"message\":\"session is locked by another process\"}}");
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "session is locked")) != null);

    // Now verify successful resume response hydrates timeline
    const resume_req: i64 = 43;
    h.state.req_session_resume = resume_req;
    var resp_buf: [512]u8 = undefined;
    const resp_json = try std.fmt.bufPrint(
        &resp_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"session_id\":\"s_1765411200_405233\",\"resumed\":true,\"messages\":[{{\"role\":\"user\",\"name\":\"\",\"content\":\"fix the bug\"}},{{\"role\":\"assistant\",\"name\":\"\",\"content\":\"Bug fixed in store.zig\\n\"}}]}}}}",
        .{resume_req},
    );
    try handleRpcEvent(gpa, &h.state, &h.client, resp_json);
    try std.testing.expect(!h.state.is_running);
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "fix the bug")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Bug fixed in store.zig")) != null);
}

test "StreamPacer smooth UTF-8 CJK draining and immediate flush" {
    const gpa = std.testing.allocator;
    var pacer: StreamPacer = .{};
    defer pacer.deinit(gpa);
    var md = MarkdownStreamState.init();
    defer md.deinit(gpa);

    try md.appendUserMessage(gpa, "你好");
    try pacer.enqueueThinking(gpa, "正在检查文件");
    try pacer.enqueueText(gpa, "完成检查，准备输出第一行。\n第二行内容");
    try std.testing.expect(pacer.hasPending());

    // Step drain preserves valid UTF-8 codepoint boundaries and drains thinking before assistant text
    var steps: usize = 0;
    while (pacer.think_head < pacer.think_buf.items.len and steps < 20) : (steps += 1) {
        try std.testing.expect(try pacer.stepDrain(gpa, &md));
    }
    try std.testing.expectEqual(@as(usize, 0), pacer.think_buf.items.len);
    try std.testing.expect(md.thinking_segments.items.len == 1);

    // Next step begins assistant prose without splitting multi-byte UTF-8 sequences
    try std.testing.expect(try pacer.stepDrain(gpa, &md));
    try pacer.flushAll(gpa, &md);
    try std.testing.expect(!pacer.hasPending());
    try md.flushPending(gpa);
    try std.testing.expect(std.unicode.utf8ValidateSlice(md.lines.items[md.lines.items.len - 1].text));
}

test "VisualRowCache incremental tail avoids full rebuild during intra-line streaming" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "stream tail perf");
    try h.render();
    try std.testing.expectEqual(@as(usize, 1), h.state.row_cache.misses);

    // Stream 10 intra-line tokens without '\n': committed cache MUST hit while screen updates
    for (0..10) |i| {
        var buf: [16]u8 = undefined;
        const tok = try std.fmt.bufPrint(&buf, "tok{d} ", .{i});
        try h.state.md.feedText(gpa, tok);
        try h.render();
    }
    try std.testing.expectEqual(@as(usize, 1), h.state.row_cache.misses);
    try std.testing.expectEqual(@as(usize, 10), h.state.row_cache.hits);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "tok9")) != null);

    // Committing newline promotes line and increments misses once
    try h.state.md.feedText(gpa, "end\n");
    try h.render();
    try std.testing.expectEqual(@as(usize, 2), h.state.row_cache.misses);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "tok9 end")) != null);
}

test "nested inline Markdown and styled tables render *这是`test`* and | **k** | *这是`v`* | cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Direct nested inline spans: `*这是\`test\`*` -> italic "这是" + italic&code "test"
    const s1 = try parseInlineMarkdown(gpa, "*这是`test`*");
    defer gpa.free(s1);
    try std.testing.expectEqual(@as(usize, 2), s1.len);
    try std.testing.expectEqual(InlineSpanKind.italic, s1[0].kind);
    try std.testing.expect(s1[0].flags.italic);
    try std.testing.expectEqual(InlineSpanKind.code, s1[1].kind);
    try std.testing.expect(s1[1].flags.italic and s1[1].flags.code);

    // 2. `* 这是\`test\`*` classified as paragraph (NOT bullet_list), while `* see *em*` stays bullet_list
    try std.testing.expectEqual(LineKind.paragraph, classifyMarkdownLine("* 这是`test`*"));
    try std.testing.expectEqual(LineKind.bullet_list, classifyMarkdownLine("* see *em*"));

    // 3. Rendered frame: both paragraph `* 这是\`test\`*` and table `| **k** | *这是\`v\`* |` render without raw markers
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();
    const tokens = themeTokens(.dark);

    try h.state.md.appendUserMessage(gpa, "nested md");
    try h.state.md.feedText(gpa, "* 这是`test`*\n\n| **Key** | *Value* |\n| --- | --- |\n| **k** | *这是`v`* |\n");
    try h.render();

    const p_row = (try findRowContaining(gpa, &h.vx.screen, "这是test")).?;
    const p_txt = try extractRowText(gpa, &h.vx.screen, p_row);
    defer gpa.free(p_txt);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, p_txt, "*"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, p_txt, "`"));
    const p_code_cell = (try findCellAtText(gpa, &h.vx.screen, p_row, "test")).?;
    try std.testing.expect(p_code_cell.style.italic);
    try std.testing.expectEqual(tokens.bg_card, p_code_cell.style.bg);

    const t_row = (try findRowContaining(gpa, &h.vx.screen, "这是v")).?;
    const t_txt = try extractRowText(gpa, &h.vx.screen, t_row);
    defer gpa.free(t_txt);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, t_txt, "**"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, t_txt, "*"));
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, t_txt, "`"));
    const t_k_cell = (try findCellAtText(gpa, &h.vx.screen, t_row, "k")).?;
    try std.testing.expect(t_k_cell.style.bold);
    const t_v_cell = (try findCellAtText(gpa, &h.vx.screen, t_row, "v")).?;
    try std.testing.expect(t_v_cell.style.italic);
    try std.testing.expectEqual(tokens.bg_card, t_v_cell.style.bg);
}

test "expanded long tool/thinking block renders clickable bottom collapse footer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 28);
    defer h.deinit();

    try h.state.md.appendUserMessage(gpa, "long output");
    try h.state.md.appendToolStartWithTarget(gpa, "c9", "bash", "seq 1 8");
    try h.state.md.appendToolEndWithTarget(gpa, "c9", "bash", "seq 1 8", false, "R1\nR2\nR3\nR4\nR5\nR6\nR7\nR8");
    syncViewSubModes(&h.state, .verbose);
    try h.render();

    const foot_row = (try findRowContaining(gpa, &h.vx.screen, "╰─ ▴ collapse")).?;
    try handleMouseEvent(gpa, &h.vx, &h.state, .{
        .col = 8,
        .row = @intCast(foot_row),
        .button = .left,
        .mods = .{},
        .type = .press,
    });
    try h.render();
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "R1"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "▸ ✓ bash (seq 1 8) · 8 lines")) != null);
}

test "attempt_discarded rolls back partial stream text cleanly and guardrail panel renders steer labels" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var h = try TestRenderHarness.init(gpa, io, 80, 24);
    defer h.deinit();

    // 1. Mid-stream partial text + thinking followed by attempt_discarded rolls back cleanly before retry text
    try h.state.md.appendUserMessage(gpa, "hello retry");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"reasoning_delta\",\"reasoning\":\"stale thought\\n\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"text\":\"stale partial\\n\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"attempt_discarded\",\"attempt_id\":1,\"reason\":\"retryable_http\"}}");
    try handleRpcEvent(gpa, &h.state, &h.client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"text_delta\",\"text\":\"fresh clean reply\\n\"}}");
    try h.render();

    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "stale partial"));
    try std.testing.expectEqual(@as(?u16, null), try findRowContaining(gpa, &h.vx.screen, "stale thought"));
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "fresh clean reply")) != null);

    // 2. Guardrail approval_required("doom_loop") displays Guardrail title & steer action
    try handleRpcEvent(
        gpa,
        &h.state,
        &h.client,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":77,\"tool_name\":\"doom_loop\",\"is_escalation\":true,\"reason\":\"repeated identical tool calls\"}}",
    );
    try h.render();
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Loop / Limit Guardrail")) != null);
    try std.testing.expect((try findRowContaining(gpa, &h.vx.screen, "Steer with instruction")) != null);
    h.state.pending_approval = null;
}

test "tui_mouse defaults to true, hydrates via applyConfigPayload, and removed slash stubs resolve null" {
    const gpa = std.testing.allocator;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    try std.testing.expect(state.mouse_enabled);
    try std.testing.expect(state.applied_mouse_enabled);

    const parsed_off = try std.json.parseFromSlice(std.json.Value, gpa, "{\"tui_mouse\":false}", .{});
    defer parsed_off.deinit();
    applyConfigPayload(&state, parsed_off.value.object);
    try std.testing.expect(!state.mouse_enabled);

    const parsed_on = try std.json.parseFromSlice(std.json.Value, gpa, "{\"tui_mouse\":true}", .{});
    defer parsed_on.deinit();
    applyConfigPayload(&state, parsed_on.value.object);
    try std.testing.expect(state.mouse_enabled);

    try std.testing.expectEqual(SlashCommandId.reload, resolveSlashCommand("/reload").?.spec.id);
    try std.testing.expect(resolveSlashCommand("/diff") == null);
    try std.testing.expect(resolveSlashCommand("/rename foo") == null);
    try std.testing.expect(resolveSlashCommand("/export out.json") == null);
    try std.testing.expect(resolveSlashCommand("/trust") == null);
}
