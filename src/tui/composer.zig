//! tui/composer.zig — Slash commands, atomic @ references, running queue, and Config/DataPanel state.

const std = @import("std");
const theme = @import("theme.zig");

const ThemeMode = theme.ThemeMode;
const ViewMode = theme.ViewMode;
const Layout = theme.Layout;
const DefaultStrings = theme.DefaultStrings;
const ListViewport = theme.ListViewport;
const codepointDisplayWidth = theme.codepointDisplayWidth;
const utf8DisplayWidth = theme.utf8DisplayWidth;
const prevUtf8Boundary = theme.prevUtf8Boundary;
const nextUtf8Boundary = theme.nextUtf8Boundary;
const isWhitespace = theme.isWhitespace;

pub const SlashDomain = enum {
    model_runtime,
    session_lifecycle,
    inspect_security,
    ext_utility,
};

pub const SlashCommandId = enum {
    provider,
    model,
    thinking,
    permissions,
    config,
    theme,
    timeline,
    new,
    resume_cmd,
    fork,
    compact,
    context,
    jobs,
    agents,
    status,
    mcp,
    reconcile,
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

// NO_COLOR is an environment override, never a selectable setting.
const theme_options = enumOptionNames(ThemeMode)[0..@backingInt(ThemeMode.no_color)];
const theme_hint = blk: {
    var names: []const u8 = "[";
    for (theme_options, 0..) |name, i| names = names ++ (if (i == 0) "" else "|") ++ name;
    break :blk names ++ "]";
};

pub const BUILTIN_SLASH_COMMANDS = [_]SlashCommandSpec{
    // 模型与运行态 (6)
    .{ .id = .provider, .name = "provider", .args_hint = "[id]", .domain = .model_runtime, .summary = "Manage model providers" },
    .{ .id = .model, .name = "model", .args_hint = "<[provider/]model>", .domain = .model_runtime, .summary = "Switch active model profile" },
    .{ .id = .thinking, .name = "thinking", .alias = "effort", .args_hint = "<off|low|medium|high|xhigh>", .domain = .model_runtime, .summary = "Set reasoning effort level" },
    .{ .id = .permissions, .name = "permissions", .args_hint = "<ask|auto|full-access>", .domain = .model_runtime, .summary = "Switch permission mode (ask/auto/full-access)" },
    .{ .id = .config, .name = "config", .alias = "settings", .args_hint = "[set|explain]", .domain = .model_runtime, .summary = "Open settings · Ctrl+P" },
    .{ .id = .theme, .name = "theme", .args_hint = theme_hint, .domain = .model_runtime, .summary = "Switch TUI theme (system follows the terminal)" },
    .{ .id = .timeline, .name = "timeline", .args_hint = "[text-only|quiet|compact|detailed|everything]", .domain = .model_runtime, .summary = "Configure timeline detail, grouping & layout" },
    // 会话生命周期 (4)
    .{ .id = .new, .name = "new", .alias = "clear", .domain = .session_lifecycle, .summary = "Start a fresh session" },
    .{ .id = .resume_cmd, .name = "resume", .args_hint = "[title]", .domain = .session_lifecycle, .summary = "Resume an existing WAL session" },
    .{ .id = .fork, .name = "fork", .alias = "rewind", .args_hint = "[turn] [--files]", .domain = .session_lifecycle, .summary = "Rewind conversation or files" },
    .{ .id = .compact, .name = "compact", .args_hint = "[focus]", .domain = .session_lifecycle, .summary = "Run 9-section iterative compaction" },
    // 检查与状态 (4)
    .{ .id = .context, .name = "context", .domain = .inspect_security, .summary = "Inspect usage and speed" },
    .{ .id = .jobs, .name = "jobs", .domain = .inspect_security, .summary = "Manage background jobs" },
    .{ .id = .agents, .name = "agents", .domain = .inspect_security, .summary = "Inspect subagents & child transcripts" },
    .{ .id = .status, .name = "status", .domain = .inspect_security, .summary = "Open read-only status panel" },
    .{ .id = .mcp, .name = "mcp", .domain = .ext_utility, .summary = "Show trusted MCP servers and cached tool counts" },
    .{ .id = .reconcile, .name = "reconcile", .args_hint = "[call_id] [note]", .domain = .inspect_security, .summary = "Reconcile unresolved WAL tool call(s)" },
    // 扩展与实用 (5)
    .{ .id = .reload, .name = "reload", .domain = .ext_utility, .summary = "Rescan skills/MCP and emit L1 delta" },
    .{ .id = .copy, .name = "copy", .domain = .ext_utility, .summary = "Copy latest response via OSC 52" },
    .{ .id = .help, .name = "help", .alias = "hotkeys", .domain = .ext_utility, .summary = "Show shortcuts & Tier 1 CLI overview" },
    .{ .id = .quit, .name = "quit", .alias = "exit", .domain = .ext_utility, .summary = "Cleanly exit and restore TTY" },
};

comptime {
    for (BUILTIN_SLASH_COMMANDS, 0..) |spec, i| {
        if (@backingInt(spec.id) != i) @compileError("slash command table must follow SlashCommandId order");
    }
}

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

/// Returns the command token (without `/`) when `input` looks like a slash command
/// (`/name` or `/name args`, name = `[A-Za-z][A-Za-z0-9_-]*`) but is not a builtin.
/// Paths such as `/etc/hosts` or `/tmp/a.py` never match. Callers must still check custom commands.
pub fn unknownSlashCommandName(input: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return null;
    const body = trimmed[1..];
    var end: usize = 0;
    while (end < body.len and body[end] != ' ' and body[end] != '\t' and body[end] != '\n') : (end += 1) {}
    const name = body[0..end];
    if (name.len == 0 or name.len > 32 or !std.ascii.isAlphabetic(name[0])) return null;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return null;
    }
    if (resolveSlashCommand(trimmed) != null) return null;
    return name;
}

/// Returns immutable_shared display text for both the settings list and slash arguments.
pub fn optionLabel(lang: theme.Language, id: ConfigFieldId, raw: []const u8) []const u8 {
    if (id == .compaction_enabled) return if (std.mem.eql(u8, raw, "true")) lang.text("Automatic", "自动") else lang.text("Manual", "手动");
    if (id == .theme) {
        if (ThemeMode.fromStr(raw)) |mode| return mode.label(lang);
    }
    const names = .{
        .{ "true", "On", "开启" },
        .{ "false", "Off", "关闭" },
        .{ "low", "Low", "低" },
        .{ "medium", "Med", "中" },
        .{ "high", "High", "高" },
        .{ "xhigh", "Max", "极高" },
        .{ "theme", "Theme", "主题原色" },
        .{ "system", "System", "跟随系统" },
        .{ "dark", "Dark", "深色" },
        .{ "light", "Light", "浅色" },
        .{ "ask", "Ask", "每次询问" },
        .{ "auto", "Auto", "自动" },
        .{ "full-access", "Full access", "完全访问" },
        .{ "strict", "Strict", "严格" },
        .{ "steer", "Steer", "立即插话" },
        .{ "follow_up", "Queue", "排队发送" },
        .{ "off", "Off", "关闭" },
        .{ "bell", "Bell", "响铃" },
        .{ "osc9", "System notification", "系统通知" },
    };
    inline for (names) |pair| if (std.mem.eql(u8, raw, pair[0])) return lang.text(pair[1], pair[2]);
    return raw;
}

pub fn commandLabel(spec: SlashCommandSpec) []const u8 {
    return switch (spec.id) {
        .provider => "管理模型服务商",
        .model => "切换当前模型",
        .thinking => "设置思考强度",
        .permissions => "设置操作权限",
        .mcp => "查看已信任的 MCP 服务和工具数量",
        .config => "打开配置",
        .context => "查看速度、缓存和上下文",
        .theme => "预览终端主题",
        .timeline => "时间线预设与布局",
        .jobs => "查看后台任务",
        .agents => "查看子代理与对话树",
        .status => "查看会话状态",
        .help => "查看可用命令与按键",
        .new => "新建会话",
        .resume_cmd => "恢复历史会话",
        .fork => "回退对话或文件",
        .compact => "压缩上下文",
        .copy => "复制最近的回复",
        .reload => "刷新技能与 MCP 扩展",
        .reconcile => "核对未确认的工具调用",
        .quit => "退出终端",
    };
}

pub fn commandDescription(lang: theme.Language, spec: SlashCommandSpec) []const u8 {
    if (lang == .zh) return commandLabel(spec);
    return switch (spec.id) {
        .config => "Open settings",
        .context => "Inspect speed, cache and context",
        .theme => "Preview terminal theme",
        .timeline => "Timeline presets and layout",
        .jobs => "Manage background jobs",
        .agents => "Inspect subagents and transcripts",
        .status => "Inspect session",
        .help => "Show commands and shortcuts",
        .model => "Switch model",
        .provider => "Manage providers",
        .thinking => "Set reasoning effort",
        .permissions => "Set permissions",
        .resume_cmd => "Resume a session",
        .copy => "Copy the latest reply",
        .compact => "Compact context",
        .reload => "Reload skills and MCP extensions",
        .reconcile => "Review unresolved tool calls",
        else => spec.summary,
    };
}

pub fn commandShortcut(id: SlashCommandId) []const u8 {
    return switch (id) {
        .config => "Ctrl+P",
        .context => "",
        .timeline => "Ctrl+P t",
        .copy => "Ctrl+Y",
        .jobs => "",
        .status => "",
        .help => "",
        .thinking => "Alt+E",
        .permissions => "Shift+Tab",
        .fork => "/fork",
        else => "",
    };
}

pub fn filterSlashCommands(prefix_query: []const u8, out: []SlashCommandSpec) usize {
    const q = std.mem.trimStart(u8, prefix_query, "/");
    // Keep the dispatch table indexed by ID. Even a short result buffer gets the first names.
    const by_name = comptime blk: {
        @setEvalBranchQuota(10000);
        var commands = BUILTIN_SLASH_COMMANDS;
        std.sort.insertion(SlashCommandSpec, &commands, {}, struct {
            fn before(_: void, a: SlashCommandSpec, b: SlashCommandSpec) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.before);
        break :blk commands;
    };
    // Rank name/alias prefixes ahead of interior substrings so `/m` offers `/mcp` and `/model`
    // before `/compact`, `/p` offers `/permissions` and `/provider` before `/compact`, and `/t`
    // offers `/theme`, `/thinking`, `/timeline` before `/agents`. Order within each tier stays A-Z.
    var n: usize = 0;
    for (0..3) |rank| {
        for (by_name) |spec| {
            if (n >= out.len) return n;
            const name_prefix = std.ascii.startsWithIgnoreCase(spec.name, q);
            const alias_prefix = spec.alias != null and std.ascii.startsWithIgnoreCase(spec.alias.?, q);
            const name_has = std.ascii.findIgnoreCase(spec.name, q) != null;
            const other_has = std.ascii.findIgnoreCase(commandLabel(spec), q) != null or
                (spec.alias != null and std.ascii.findIgnoreCase(spec.alias.?, q) != null);
            const hit = if (q.len == 0) rank == 0 else switch (rank) {
                0 => name_prefix or alias_prefix,
                1 => !(name_prefix or alias_prefix) and name_has,
                else => !(name_prefix or alias_prefix) and !name_has and other_has,
            };
            if (hit) {
                out[n] = spec;
                n += 1;
            }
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

pub fn findAtomicAtTokenSpan(text: []const u8, cursor: usize, dir: DeleteDir) ?TokenSpan {
    if (text.len == 0 or cursor > text.len) return null;

    var i: usize = 0;
    while (i < text.len) {
        const at_boundary = (i == 0) or isWhitespace(text[i - 1]);
        if (at_boundary and text[i] == '@') {
            const end = referenceEnd(text, i);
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

/// Searches only explicitly accepted `@` spans (confirmed via autocomplete),
/// leaving freehand `@xxx` typing untouched for character-by-character editing.
pub fn findAcceptedAtTokenSpan(
    text: []const u8,
    accepted_spans: []const TokenSpan,
    cursor: usize,
    dir: DeleteDir,
) ?TokenSpan {
    if (text.len == 0 or cursor > text.len) return null;
    for (accepted_spans) |sp| {
        if (sp.start >= sp.end or sp.end > text.len) continue;
        if (text[sp.start] != '@') continue;
        const end_with_space = if (sp.end < text.len and text[sp.end] == ' ') sp.end + 1 else sp.end;
        switch (dir) {
            .backspace => {
                if (cursor > sp.start and cursor <= sp.end) return sp;
                if (cursor == end_with_space and end_with_space > sp.end) {
                    return .{ .start = sp.start, .end = end_with_space };
                }
            },
            .delete => {
                if (cursor >= sp.start and cursor < sp.end) {
                    return .{ .start = sp.start, .end = end_with_space };
                }
            },
        }
    }
    return null;
}

pub fn isAtTokenAccepted(accepted_spans: []const TokenSpan, span: TokenSpan) bool {
    for (accepted_spans) |sp| {
        if (sp.start == span.start and sp.end == span.end) return true;
    }
    return false;
}

/// Shifts or invalidates accepted `@` spans after a buffer splice `[edit_start .. edit_start + old_len)` -> `new_len`.
pub fn adjustAcceptedAtSpans(
    spans: *std.ArrayList(TokenSpan),
    edit_start: usize,
    old_len: usize,
    new_len: usize,
) void {
    const old_end = edit_start + old_len;
    var i: usize = 0;
    while (i < spans.items.len) {
        const sp = &spans.items[i];
        if (sp.end <= edit_start) {
            i += 1;
        } else if (sp.start >= old_end) {
            sp.start = sp.start - old_len + new_len;
            sp.end = sp.end - old_len + new_len;
            i += 1;
        } else {
            _ = spans.orderedRemove(i);
        }
    }
}

/// Snaps `pos` outside any accepted `@` token span to the nearer edge.
pub fn snapOutsideAcceptedAtTokens(text: []const u8, accepted_spans: []const TokenSpan, pos: usize) usize {
    for (accepted_spans) |sp| {
        if (sp.start >= sp.end or sp.end > text.len) continue;
        if (pos > sp.start and pos < sp.end) {
            return if (pos - sp.start <= sp.end - pos) sp.start else sp.end;
        }
    }
    return pos;
}

fn deleteRangeInBuf(buf: *std.ArrayList(u8), start: usize, end: usize) void {
    const count = end - start;
    const tail = buf.items.len - end;
    if (tail > 0) {
        std.mem.copyForwards(u8, buf.items[start .. start + tail], buf.items[end..]);
    }
    buf.items.len -= count;
}

pub fn deleteComposerAtCursor(buf: *std.ArrayList(u8), cursor: *usize, dir: DeleteDir, popup_open: bool) bool {
    if (findPasteMarkerSpan(buf.items, cursor.*, dir)) |span| {
        deleteRangeInBuf(buf, span.start, span.end);
        cursor.* = span.start;
        return true;
    }
    if (!popup_open) {
        if (findAtomicAtTokenSpan(buf.items, cursor.*, dir)) |span| {
            deleteRangeInBuf(buf, span.start, span.end);
            cursor.* = span.start;
            return true;
        }
    }
    switch (dir) {
        .backspace => {
            if (cursor.* == 0 or buf.items.len == 0) return false;
            const prev = prevUtf8Boundary(buf.items, cursor.*);
            deleteRangeInBuf(buf, prev, cursor.*);
            cursor.* = prev;
            return true;
        },
        .delete => {
            if (cursor.* >= buf.items.len) return false;
            const next = nextUtf8Boundary(buf.items, cursor.*);
            deleteRangeInBuf(buf, cursor.*, next);
            return true;
        },
    }
}

/// Variant of `deleteComposerAtCursor` that only treats explicitly accepted `@` spans as atomic
/// (freehand unconfirmed `@xxx` falls back to character-by-character deletion) and keeps `accepted_spans` synced.
pub fn deleteComposerAtCursorTracked(
    buf: *std.ArrayList(u8),
    cursor: *usize,
    accepted_spans: *std.ArrayList(TokenSpan),
    dir: DeleteDir,
    popup_open: bool,
) bool {
    if (findPasteMarkerSpan(buf.items, cursor.*, dir)) |span| {
        deleteRangeInBuf(buf, span.start, span.end);
        adjustAcceptedAtSpans(accepted_spans, span.start, span.end - span.start, 0);
        cursor.* = span.start;
        return true;
    }
    if (!popup_open) {
        if (findAcceptedAtTokenSpan(buf.items, accepted_spans.items, cursor.*, dir)) |span| {
            deleteRangeInBuf(buf, span.start, span.end);
            adjustAcceptedAtSpans(accepted_spans, span.start, span.end - span.start, 0);
            cursor.* = span.start;
            return true;
        }
    }
    switch (dir) {
        .backspace => {
            if (cursor.* == 0 or buf.items.len == 0) return false;
            const prev = prevUtf8Boundary(buf.items, cursor.*);
            const del_len = cursor.* - prev;
            deleteRangeInBuf(buf, prev, cursor.*);
            adjustAcceptedAtSpans(accepted_spans, prev, del_len, 0);
            cursor.* = prev;
            return true;
        },
        .delete => {
            if (cursor.* >= buf.items.len) return false;
            const next = nextUtf8Boundary(buf.items, cursor.*);
            const del_len = next - cursor.*;
            deleteRangeInBuf(buf, cursor.*, next);
            adjustAcceptedAtSpans(accepted_spans, cursor.*, del_len, 0);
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
            if (!at_boundary or (at_idx + 1 < pos and text[at_idx + 1] == '"')) return null;
            return .{
                .token_start = at_idx,
                .query = text[at_idx + 1 .. pos],
            };
        }
        i -= 1;
    }
    return null;
}

pub fn containsCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn startsWithCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

pub fn matchesFuzzySubsequence(haystack: []const u8, needle: []const u8) bool {
    var ni: usize = 0;
    for (haystack) |hc| {
        if (ni >= needle.len) break;
        if (std.ascii.toLower(hc) == std.ascii.toLower(needle[ni])) ni += 1;
    }
    return ni == needle.len;
}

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

// Whitespace and sentence punctuation must round-trip even when a draft is
// queued, recalled or edited outside the TUI. Keep simple references compact.
pub fn formatReference(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    if (std.mem.indexOfAny(u8, name, " \t\r\n\"\\") == null and
        std.mem.trimEnd(u8, name, ".,;)]}'!?").len == name.len)
        return alloc.print("@{s} ", .{name});
    return alloc.print("@{f} ", .{std.json.fmt(name, .{})});
}

pub fn imageExtension(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp" }) |suffix| {
        if (std.ascii.eqlIgnoreCase(ext, suffix)) return true;
    }
    return false;
}

/// Borrowed token (still JSON-quoted if necessary). Prefer the image at
/// the cursor, otherwise the last one. Do not treat email addresses as refs.
pub fn draftImage(text: []const u8, cursor: usize) ?[]const u8 {
    var last: ?[]const u8 = null;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '@' or (i != 0 and std.mem.indexOfScalar(u8, " \t\r\n([{\"',:", text[i - 1]) == null)) continue;
        const end = referenceEnd(text, i);
        const token = std.mem.trimEnd(u8, text[i + 1 .. end], ",;)]}'!?.");
        if (imageExtension(std.mem.trim(u8, token, "\""))) {
            if (cursor >= i and cursor <= end + 1) return token;
            last = token;
        }
        i = end - 1;
    }
    return last;
}

// Restore only unambiguous references. A freehand @query must remain editable.
pub fn restoreImageSpans(alloc: std.mem.Allocator, text: []const u8, spans: *std.ArrayList(TokenSpan)) !void {
    spans.clearRetainingCapacity();
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '@' or (i > 0 and !isWhitespace(text[i - 1]))) continue;
        const end = referenceEnd(text, i);
        const name = text[i + 1 .. end];
        if ((name.len > 1 and name[0] == '"' and name[name.len - 1] == '"') or imageExtension(name)) {
            try spans.append(alloc, .{ .start = i, .end = if (end < text.len and text[end] == ' ') end + 1 else end });
        }
        i = end - 1;
    }
}

pub fn referenceEnd(text: []const u8, at: usize) usize {
    var end = at + 1;
    if (end < text.len and text[end] == '"') {
        end += 1;
        while (end < text.len) : (end += 1) {
            if (text[end] == '"') return end + 1;
            if (text[end] == '\\' and end + 1 < text.len) end += 1;
        }
    } else {
        while (end < text.len and !isWhitespace(text[end])) : (end += 1) {}
    }
    return end;
}

pub fn applyAtCandidate(
    alloc: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    cursor: *usize,
    query: ActiveAtQuery,
    name: []const u8,
) !void {
    const cur = @min(cursor.*, buf.items.len);
    const rep = try formatReference(alloc, name);
    defer alloc.free(rep);
    try buf.replaceRange(alloc, query.token_start, cur - query.token_start, rep);
    cursor.* = query.token_start + rep.len;
}

/// Applies an `@` completion and records the resulting span in `accepted_spans`.
pub fn applyAtCandidateTracked(
    alloc: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    cursor: *usize,
    accepted_spans: *std.ArrayList(TokenSpan),
    query: ActiveAtQuery,
    name: []const u8,
) !TokenSpan {
    const cur = @min(cursor.*, buf.items.len);
    const rep = try formatReference(alloc, name);
    defer alloc.free(rep);
    try accepted_spans.ensureUnusedCapacity(alloc, 1);
    const old_len = cur - query.token_start;
    try buf.replaceRange(alloc, query.token_start, old_len, rep);
    adjustAcceptedAtSpans(accepted_spans, query.token_start, old_len, rep.len);
    const span: TokenSpan = .{
        .start = query.token_start,
        .end = query.token_start + rep.len,
    };
    accepted_spans.appendAssumeCapacity(span);
    cursor.* = span.end;
    return span;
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
            .follow_up => theme.Glyph.queued ++ " follow_up",
            .steer => theme.Glyph.steer ++ " steer",
            .cancel => theme.Glyph.failed ++ " cancel",
        };
    }
};

pub const QueueItem = struct {
    server_id: u64 = 0,
    text: []u8, // owned by RunningQueue
    client_op_id: ?[]u8 = null, // owned by RunningQueue
    mode: QueueItemMode = .follow_up,
    session_epoch: u64 = 0,

    pub fn deinit(self: QueueItem, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        if (self.client_op_id) |op| alloc.free(op);
    }
};

pub const QueueActionResult = union(enum) {
    none,
    edit_in_composer: []u8, // owned_transfer
    cancelled,
};

pub const RunningQueue = struct {
    items: std.ArrayList(QueueItem) = .empty,
    viewport: ListViewport = .{},
    focused: bool = false,
    default_mode: QueueItemMode = .follow_up,

    pub fn deinit(self: *RunningQueue, alloc: std.mem.Allocator) void {
        for (self.items.items) |it| it.deinit(alloc);
        self.items.deinit(alloc);
    }

    pub fn clear(self: *RunningQueue, alloc: std.mem.Allocator) void {
        for (self.items.items) |it| it.deinit(alloc);
        self.items.clearRetainingCapacity();
        self.viewport.total_items = 0;
        self.viewport.selected = 0;
        self.viewport.scroll_offset = 0;
        self.focused = false;
    }

    pub fn enqueue(self: *RunningQueue, alloc: std.mem.Allocator, text: []const u8, mode_opt: ?QueueItemMode) !void {
        return self.enqueueWithEpoch(alloc, text, mode_opt, 0);
    }

    pub fn enqueueWithEpoch(
        self: *RunningQueue,
        alloc: std.mem.Allocator,
        text: []const u8,
        mode_opt: ?QueueItemMode,
        session_epoch: u64,
    ) !void {
        const copy = try alloc.dupe(u8, text);
        errdefer alloc.free(copy);
        try self.items.append(alloc, .{
            .text = copy,
            .mode = mode_opt orelse self.default_mode,
            .session_epoch = session_epoch,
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
            removed.deinit(alloc);
            return .cancelled;
        }
        if (removed.client_op_id) |op| alloc.free(op);
        return .{ .edit_in_composer = removed.text };
    }

    pub fn popSelected(self: *RunningQueue) ?QueueItem {
        if (self.items.items.len == 0) return null;
        self.viewport.total_items = self.items.items.len;
        self.viewport.ensureVisible(4);
        const removed = self.items.orderedRemove(self.viewport.selected);
        self.viewport.total_items = self.items.items.len;
        self.viewport.ensureVisible(4);
        if (self.items.items.len == 0) self.focused = false;
        return removed;
    }

    /// 取出下一条可发送条目（自动跳过并清理 cancel 项）。
    pub fn popNextSendable(self: *RunningQueue, alloc: std.mem.Allocator) ?QueueItem {
        while (self.items.items.len > 0) {
            const head = self.items.orderedRemove(0);
            self.viewport.total_items = self.items.items.len;
            self.viewport.ensureVisible(4);
            if (self.items.items.len == 0) self.focused = false;
            if (head.mode == .cancel) {
                head.deinit(alloc);
                continue;
            }
            return head;
        }
        self.focused = false;
        return null;
    }

    /// 取出下一条属于指定 `epoch` 的可发送条目（自动跳过并清理同 epoch 的 cancel 项；保留其他 epoch 项）。
    pub fn popNextSendableForEpoch(self: *RunningQueue, alloc: std.mem.Allocator, epoch: u64) ?QueueItem {
        var i: usize = 0;
        while (i < self.items.items.len) {
            if (self.items.items[i].session_epoch != epoch) {
                i += 1;
                continue;
            }
            const item = self.items.orderedRemove(i);
            self.viewport.total_items = self.items.items.len;
            self.viewport.ensureVisible(4);
            if (self.items.items.len == 0) self.focused = false;
            if (item.mode == .cancel) {
                item.deinit(alloc);
                continue;
            }
            return item;
        }
        if (self.items.items.len == 0) self.focused = false;
        return null;
    }

    /// 清除所有不属于 `epoch` 的排队条目并维持焦点不变量。
    pub fn clearOtherEpochs(self: *RunningQueue, alloc: std.mem.Allocator, epoch: u64) void {
        var i: usize = 0;
        while (i < self.items.items.len) {
            if (self.items.items[i].session_epoch != epoch) {
                const removed = self.items.orderedRemove(i);
                removed.deinit(alloc);
            } else {
                i += 1;
            }
        }
        self.viewport.total_items = self.items.items.len;
        self.viewport.ensureVisible(4);
        if (self.items.items.len == 0) self.focused = false;
    }
};

pub const DataPanelTab = enum(u8) {
    config = 0,
    context = 1,
    jobs = 2,
    status = 3,
    help = 4,
    timeline = 5,

    pub fn label(self: DataPanelTab) []const u8 {
        return switch (self) {
            .config => "config",
            .context => "context",
            .jobs => "jobs",
            .status => "status",
            .help => "help",
            .timeline => "timeline",
        };
    }

    pub fn isReadOnly(self: DataPanelTab) bool {
        return switch (self) {
            .context, .status, .help => true,
            .config, .jobs, .timeline => false,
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
    interaction,
    safety,

    pub fn label(self: ConfigGroup) []const u8 {
        return switch (self) {
            .provider => "Provider",
            .model => "Model",
            .appearance => "Appearance",
            .interaction => "Interaction",
            .safety => "Safety",
        };
    }
};

pub const ConfigFieldId = enum(usize) {
    provider,
    provider_base_url,
    provider_api_key,
    model,
    effort,
    compaction_enabled,
    theme,
    view,
    shimmer,
    smooth_timeline,
    mouse,
    running_queue_mode,
    notify,
    exit_summary,
    permission_mode,
    language,
    code_line_numbers,
    cursor_shape,
    cursor_blink,
    sandbox_enforcement,
    mcp_enabled,
    trace_auto_enabled,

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
            .provider, .provider_base_url, .provider_api_key => .provider,
            .model, .effort, .compaction_enabled => .model,
            .theme, .view, .shimmer, .smooth_timeline, .code_line_numbers, .cursor_shape, .cursor_blink, .language => .appearance,
            .mouse, .running_queue_mode, .notify, .exit_summary => .interaction,
            .permission_mode, .sandbox_enforcement, .mcp_enabled, .trace_auto_enabled => .safety,
        };
    }

    pub fn displayLabel(self: ConfigFieldId) []const u8 {
        return switch (self) {
            .provider => "provider",
            .provider_base_url => "base_url",
            .provider_api_key => "api_key",
            .model => "active model",
            .effort => "reasoning effort",
            .compaction_enabled => "auto compact",
            .theme => "theme",
            .view => "view",
            .shimmer => "shimmer",
            .language => "language",
            .code_line_numbers => "code line numbers",
            .cursor_shape => "cursor shape",
            .cursor_blink => "blink cursor",
            .smooth_timeline => "smooth timeline",
            .mouse => "mouse",
            .running_queue_mode => "queue mode",
            .notify => "notify",
            .exit_summary => "exit summary",
            .permission_mode => "permissions",
            .sandbox_enforcement => "sandbox enforcement",
            .mcp_enabled => "mcp enabled",
            .trace_auto_enabled => "auto trace",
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

/// Localized display name (immutable_shared) shared by search and settings.
pub fn settingLabel(lang: theme.Language, id: ConfigFieldId) []const u8 {
    return switch (id) {
        .model => lang.text("Model", "模型"),
        .effort => lang.text("Reasoning", "思考强度"),
        .theme => lang.text("Theme", "主题"),
        .view => lang.text("Timeline", "时间线"),
        .language => lang.text("Language", "界面语言"),
        .running_queue_mode => lang.text("While running", "生成时发送"),
        .shimmer => lang.text("Motion", "动态高亮"),
        .smooth_timeline => lang.text("Smooth output", "平滑输出"),
        .code_line_numbers => lang.text("Code line numbers", "代码块行号"),
        .cursor_shape => lang.text("Cursor shape", "输入光标"),
        .cursor_blink => lang.text("Blink cursor", "光标闪烁"),
        .mouse => lang.text("Mouse", "鼠标操作"),
        .notify => lang.text("Notifications", "完成通知"),
        .exit_summary => lang.text("Exit summary", "退出摘要"),
        .permission_mode => lang.text("Approvals", "操作审批"),
        .sandbox_enforcement => lang.text("Command sandbox", "命令沙箱"),
        .mcp_enabled => lang.text("MCP client", "MCP 客户端"),
        .trace_auto_enabled => lang.text("Auto trace", "自动追踪"),
        .compaction_enabled => lang.text("Compress context", "上下文压缩"),
        .provider => lang.text("Providers", "模型服务"),
        .provider_base_url => lang.text("Base URL", "服务地址"),
        .provider_api_key => lang.text("API key", "API 密钥"),
    };
}

pub fn settingsHeading(id: ConfigFieldId, lang: theme.Language) ?[]const u8 {
    return switch (id) {
        .model => lang.text("Models and context", "模型与上下文"),
        .theme => lang.text("Appearance and motion", "外观与动效"),
        .running_queue_mode => lang.text("Input and notifications", "交互与通知"),
        .permission_mode => lang.text("Permissions and extensions", "权限与扩展"),
        else => null,
    };
}

pub const DataPanelState = struct {
    // One navigation order for keys, scrolling and mouse hit testing. Headings
    // have no RPC field and never take focus. Connections have a dedicated form.
    pub const settings_fields = [_]ConfigFieldId{
        .model,              .effort,              .provider,     .compaction_enabled,
        .theme,              .view,                .shimmer,      .smooth_timeline,
        .code_line_numbers,  .cursor_shape,        .cursor_blink, .language,
        .running_queue_mode, .mouse,               .notify,       .exit_summary,
        .permission_mode,    .sandbox_enforcement, .mcp_enabled,  .trace_auto_enabled,
    };

    pub const tab_count = @typeInfo(DataPanelTab).@"enum".field_names.len;
    pub const panel_fixed_height: u16 = Layout.panel_height;
    pub const panel_chrome_rows: u16 = 6;

    open: bool = false,
    tab: DataPanelTab = .config,
    fixed_height: u16 = panel_fixed_height,
    config_vp: ListViewport = .{ .total_items = ConfigFieldId.count },
    jobs_vp: ListViewport = .{},
    readonly_vp: ListViewport = .{},
    rendered_body_rows: ?usize = null,
    timeline_vp: ListViewport = .{ .total_items = 7 },
    timeline_advanced_open: bool = false,
    timeline_nested: bool = false,
    config_top: usize = 0,
    timeline_top: usize = 0,
    status_slot_buf: [128]u8 = @splat(0),
    status_slot_len: usize = 0,
    config_fields: [ConfigFieldId.count]ConfigField = defaultConfigFields(),

    pub fn init() DataPanelState {
        var s = DataPanelState{};
        s.setStatusSlot("↑/↓ sel · ←/→ chg · Enter edit · r refresh");
        return s;
    }

    pub fn selectConfig(self: *DataPanelState, id: ConfigFieldId) void {
        self.config_vp.selected = id.idx();
        self.config_top = 0;
        self.setStatusSlot("");
    }

    pub fn settingsIndex(self: *const DataPanelState) usize {
        for (settings_fields, 0..) |id, i| if (self.config_vp.selected == id.idx()) return i;
        return 0;
    }

    pub fn moveSetting(self: *DataPanelState, up: bool, wrap: bool) void {
        const fields = settings_fields;
        const i = self.settingsIndex();
        const next = if (up) (if (wrap and i == 0) fields.len - 1 else i -| 1) else if (wrap) (i + 1) % fields.len else @min(i + 1, fields.len - 1);
        self.config_vp.selected = fields[next].idx();
        self.setStatusSlot("");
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
        self.timeline_nested = false;
        self.readonly_vp.scroll_offset = 0;
        self.setStatusSlot(switch (tab) {
            .config => "↑/↓ sel · ←/→ chg · Enter edit · r refresh",
            .jobs => "↑/↓ select · x kill -pgid · r refresh",
            .timeline => "↑/↓ sel · ←/→ adj · v show · g group · f fold · Esc close",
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
        if (self.rendered_body_rows) |rows| return rows;
        return if (self.fixed_height > panel_chrome_rows) self.fixed_height - panel_chrome_rows else 1;
    }

    pub fn editSelectedConfig(self: *DataPanelState, delta: i8) ConfigEditOutcome {
        return self.updateSelectedConfig(delta, null);
    }

    pub fn updateSelectedConfig(self: *DataPanelState, delta: i8, choice: ?usize) ConfigEditOutcome {
        self.config_vp.total_items = self.config_fields.len;
        self.config_vp.ensureVisible(self.bodyRows());
        const selected_field = &self.config_fields[self.config_vp.selected];
        if (selected_field.locked) {
            self.setStatusSlot("-32003 Policy locked: field cannot be modified interactively");
            return .policy_locked;
        }
        const n = selected_field.options.len;
        if (choice) |idx| {
            std.debug.assert(idx < n);
            selected_field.selected_opt = idx;
        } else if (delta > 0) {
            selected_field.selected_opt = (selected_field.selected_opt + 1) % n;
        } else if (delta < 0) {
            selected_field.selected_opt = (selected_field.selected_opt + n - 1) % n;
        }
        self.setStatusSlot("Config updated (live preview)");
        if (std.mem.eql(u8, selected_field.key, "tui.theme")) return .theme_changed;
        return .updated;
    }

    pub fn currentTheme(self: *const DataPanelState) ThemeMode {
        return ThemeMode.fromStr(self.field(.theme).value()) orelse .system;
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

pub fn enumOptionNames(comptime E: type) []const []const u8 {
    const names = @typeInfo(E).@"enum".field_names;
    comptime var out: [names.len][]const u8 = undefined;
    inline for (names, 0..) |fname, i| {
        out[i] = fname;
    }
    const final = out;
    return &final;
}

pub fn defaultConfigFields() [ConfigFieldId.count]ConfigField {
    return .{
        .{ .key = "provider", .locked = false, .source = "provider", .options = &.{"default"}, .selected_opt = 0 },
        .{ .key = "provider.base_url", .locked = false, .editable_text = true, .source = "provider", .options = &.{DefaultStrings.base_url}, .selected_opt = 0 },
        .{ .key = "provider.api_key", .locked = false, .editable_text = true, .masked = true, .source = "provider", .options = &.{DefaultStrings.unset_key}, .selected_opt = 0 },
        .{ .key = "model", .locked = false, .source = "discovered", .options = &.{ DefaultStrings.model, "qwen-fn", "qwen-27b", "inkling" }, .selected_opt = 0 },
        .{ .key = "effort", .locked = false, .source = "default", .options = &.{ "off", "low", "medium", "high", "xhigh" }, .selected_opt = 4 },
        .{ .key = "compaction.enabled", .locked = false, .source = "default", .options = &.{ "true", "false" }, .selected_opt = 0 },
        .{ .key = "tui.theme", .locked = false, .source = "default", .options = theme_options, .selected_opt = 0 },
        .{ .key = "tui.view", .locked = false, .source = "default", .options = enumOptionNames(ViewMode), .selected_opt = 0 },
        .{ .key = "tui.shimmer", .locked = false, .source = "default", .options = &.{ "true", "false" }, .selected_opt = 0 },
        .{ .key = "tui.smooth_timeline", .locked = false, .source = "default", .options = &.{ "true", "false" }, .selected_opt = 0 },
        .{ .key = "tui.mouse", .locked = false, .source = "default", .options = &.{ "true", "false" }, .selected_opt = 0 },
        .{ .key = "input.running_queue_mode", .locked = false, .source = "default", .options = &.{ "follow_up", "steer" }, .selected_opt = 0 },
        .{ .key = "tui.notify", .locked = false, .source = "default", .options = &.{ "auto", "osc9", "bell", "off" }, .selected_opt = 0 },
        .{ .key = "tui.exit_summary", .locked = false, .source = "default", .options = &.{ "true", "false" }, .selected_opt = 0 },
        .{ .key = "permission_mode", .locked = false, .source = "default", .options = &.{ "ask", "auto", "full-access" }, .selected_opt = 0 },
        .{ .key = "tui.language", .locked = false, .source = "default", .options = &.{ "zh", "en" }, .selected_opt = 0 },
        .{ .key = "tui.code_line_numbers", .locked = false, .source = "default", .options = &.{ "true", "false" }, .selected_opt = 0 },
        .{ .key = "tui.cursor_shape", .locked = false, .source = "default", .options = &.{ "beam", "block", "underline" }, .selected_opt = 0 },
        .{ .key = "tui.cursor_blink", .locked = false, .source = "default", .options = &.{ "true", "false" }, .selected_opt = 0 },
        .{ .key = "sandbox.enforcement", .locked = false, .source = "default", .options = &.{ "auto", "strict", "off" }, .selected_opt = 0 },
        .{ .key = "mcp.enabled", .locked = false, .source = "default", .options = &.{ "false", "true" }, .selected_opt = 0 },
        .{ .key = "trace.auto_enabled", .locked = false, .source = "default", .options = &.{ "false", "true" }, .selected_opt = 0 },
    };
}

pub const SlashArgContext = struct {
    cmd_id: SlashCommandId,
    cmd_name: []const u8,
    query: []const u8,
};

pub const SlashArgOption = struct {
    value: []const u8,
    label: []const u8,
    detail: []const u8,
    right_meta: []const u8 = "",
    is_active: bool = false,
};

pub fn findActiveSlashArgContext(composer: []const u8) ?SlashArgContext {
    if (composer.len < 3 or composer[0] != '/') return null;
    const sp = std.mem.indexOfScalar(u8, composer, ' ') orelse return null;
    if (sp <= 1) return null;
    const cmd_prefix = composer[0..sp];
    const parsed = resolveSlashCommand(cmd_prefix) orelse return null;
    switch (parsed.spec.id) {
        .provider, .model, .thinking, .permissions, .theme, .resume_cmd => {},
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

pub fn slashCmdHasArgPicker(id: SlashCommandId) bool {
    return switch (id) {
        .provider, .model, .thinking, .permissions, .theme, .resume_cmd => true,
        else => false,
    };
}

pub fn currentLineBounds(bytes: []const u8, cur: usize) struct { start: usize, end: usize } {
    const pos = @min(cur, bytes.len);
    var start = pos;
    while (start > 0 and bytes[start - 1] != '\n') : (start -= 1) {}
    var end = pos;
    while (end < bytes.len and bytes[end] != '\n') : (end += 1) {}
    return .{ .start = start, .end = end };
}

fn isCombiningOrZeroWidthExt(cp: u21) bool {
    if (cp >= 0x20 and codepointDisplayWidth(cp) == 0) return true;
    // Combining marks outside 0x0300..0x036F, enclosing keycap, Fitzpatrick skin tones, variation selectors supplement.
    return (cp >= 0x1AB0 and cp <= 0x1AFF) or
        (cp >= 0x1DC0 and cp <= 0x1DFF) or
        (cp >= 0x20D0 and cp <= 0x20FF) or
        (cp >= 0xFE20 and cp <= 0xFE2F) or
        (cp >= 0x1F3FB and cp <= 0x1F3FF) or
        (cp >= 0xE0100 and cp <= 0xE01EF);
}

fn nextCodepoint(bytes: []const u8, pos: usize, limit: usize) struct { next: usize, cp: ?u21 } {
    if (pos >= limit) return .{ .next = limit, .cp = null };
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[pos]) catch return .{ .next = pos + 1, .cp = null };
    if (pos + seq_len > limit) return .{ .next = pos + 1, .cp = null };
    const cp = std.unicode.utf8Decode(bytes[pos .. pos + seq_len]) catch return .{ .next = pos + 1, .cp = null };
    return .{ .next = pos + seq_len, .cp = cp };
}

fn nextGraphemeBoundaryInLine(bytes: []const u8, pos: usize, limit: usize) usize {
    if (pos >= limit) return limit;
    const first = nextCodepoint(bytes, pos, limit);
    var cur = first.next;
    if (first.cp == null) return cur;

    while (cur < limit) {
        const peek = nextCodepoint(bytes, cur, limit);
        const cp = peek.cp orelse break;
        if (cp == 0x200D) {
            // ZWJ joins the following codepoint into the same grapheme cluster.
            cur = peek.next;
            if (cur < limit) {
                const joined = nextCodepoint(bytes, cur, limit);
                cur = joined.next;
            }
            continue;
        }
        if (isCombiningOrZeroWidthExt(cp)) {
            cur = peek.next;
            continue;
        }
        break;
    }
    return cur;
}

fn graphemeDisplayWidth(bytes: []const u8, start: usize, end: usize) usize {
    if (start >= end) return 0;
    const first = nextCodepoint(bytes, start, end);
    const cp = first.cp orelse return 1;
    return codepointDisplayWidth(cp);
}

fn displayColsBetween(bytes: []const u8, start: usize, end: usize) usize {
    var col: usize = 0;
    var p = start;
    while (p < end) {
        const g_end = nextGraphemeBoundaryInLine(bytes, p, end);
        col += graphemeDisplayWidth(bytes, p, g_end);
        p = g_end;
    }
    return col;
}

fn snapOutsidePasteMarkerInLine(bytes: []const u8, line_start: usize, line_end: usize, pos: usize, target_col: usize) usize {
    var i = line_start;
    while (i < line_end) : (i += 1) {
        if (bytes[i] != '[') continue;
        const sp = parsePasteMarkerAt(bytes, i) orelse continue;
        if (sp.end > line_end) break;
        if (pos > sp.start and pos < sp.end) {
            const col_start = displayColsBetween(bytes, line_start, sp.start);
            const col_end = col_start + displayColsBetween(bytes, sp.start, sp.end);
            const dist_start = if (target_col >= col_start) target_col - col_start else col_start - target_col;
            const dist_end = if (col_end >= target_col) col_end - target_col else target_col - col_end;
            return if (dist_start <= dist_end) sp.start else sp.end;
        }
        i = sp.end - 1;
    }
    return pos;
}

pub fn moveCursorVertical(bytes: []const u8, cur: usize, dir: isize) ?usize {
    const pos = @min(cur, bytes.len);
    const bounds = currentLineBounds(bytes, pos);
    const target_col = displayColsBetween(bytes, bounds.start, pos);

    var target_start: usize = 0;
    var target_end: usize = 0;
    if (dir < 0) {
        if (bounds.start == 0) return null;
        target_end = bounds.start - 1;
        target_start = target_end;
        while (target_start > 0 and bytes[target_start - 1] != '\n') : (target_start -= 1) {}
    } else {
        if (bounds.end >= bytes.len) return null;
        target_start = bounds.end + 1;
        target_end = target_start;
        while (target_end < bytes.len and bytes[target_end] != '\n') : (target_end += 1) {}
    }

    var p = target_start;
    var col: usize = 0;
    while (p < target_end) {
        const g_end = nextGraphemeBoundaryInLine(bytes, p, target_end);
        const gw = graphemeDisplayWidth(bytes, p, g_end);
        if (col + gw > target_col) {
            const d_before = target_col - col;
            const d_after = (col + gw) - target_col;
            p = if (d_before <= d_after) p else g_end;
            break;
        }
        col += gw;
        p = g_end;
    }

    return snapOutsidePasteMarkerInLine(bytes, target_start, target_end, p, target_col);
}

/// Computes the Ctrl+W deletion start offset on the current line while respecting `[paste #N ...]` boundaries.
pub fn findWordDeleteStart(text: []const u8, cursor: usize) usize {
    const pos = @min(cursor, text.len);
    if (pos == 0) return 0;
    const bounds = currentLineBounds(text, pos);
    if (pos <= bounds.start) return bounds.start;

    if (findPasteMarkerSpan(text, pos, .backspace)) |sp| {
        if (sp.start >= bounds.start) return sp.start;
    }

    var start = pos;
    while (start > bounds.start and isWhitespace(text[start - 1])) : (start -= 1) {}
    if (findPasteMarkerSpan(text, start, .backspace)) |sp| {
        if (sp.start >= bounds.start) return sp.start;
    }
    while (start > bounds.start and !isWhitespace(text[start - 1])) {
        if (findPasteMarkerSpan(text, start, .backspace) != null) break;
        start = prevUtf8Boundary(text, start);
    }
    return start;
}

/// Deletes the word before `cursor` (Ctrl+W) without ever splitting `[paste #N ...]` markers at internal spaces.
pub fn deleteWordBeforeCursor(buf: *std.ArrayList(u8), cursor: *usize) bool {
    const pos = @min(cursor.*, buf.items.len);
    if (pos == 0 or buf.items.len == 0) return false;
    var del_end = pos;
    if (findPasteMarkerSpan(buf.items, pos, .backspace)) |sp| {
        if (pos < sp.end) del_end = sp.end;
    }
    const start = findWordDeleteStart(buf.items, pos);
    if (start >= del_end) return false;
    deleteRangeInBuf(buf, start, del_end);
    cursor.* = start;
    return true;
}

// ──────── A5 原子粘贴标记 `[paste #N +L lines]` / `[paste #N C chars]` ────────

pub const paste_line_threshold: usize = 10;
pub const paste_byte_threshold: usize = 1000;

/// 行数（末尾换行不计入新行）。
pub fn pasteLineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    var n: usize = 1;
    for (text, 0..) |c, i| {
        if (c == '\n' and i + 1 < text.len) n += 1;
    }
    return n;
}

/// 大粘贴判定：> 10 行或 > 1000 字节。
pub fn pasteIsLarge(text: []const u8) bool {
    return text.len > paste_byte_threshold or pasteLineCount(text) > paste_line_threshold;
}

/// 把 `\r\n` / `\r` 规范化为 `\n`，制表符展开为一个空格，丢弃其它控制字节。
/// owned_transfer: 调用方释放返回切片。
pub fn normalizePasteText(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const b = raw[i];
        if (b == '\r') {
            if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
            try out.append(alloc, '\n');
        } else if (b == '\n') {
            try out.append(alloc, '\n');
        } else if (b == '\t') {
            try out.append(alloc, ' ');
        } else if (b < 0x20 or b == 0x7F) {
            continue;
        } else {
            try out.append(alloc, b);
        }
    }
    return out.toOwnedSlice(alloc);
}

/// 写入标记文本到 buf；borrowed_in_cb: 返回 buf 的子切片。
pub fn formatPasteMarker(buf: []u8, id: usize, text: []const u8) []const u8 {
    const lines = pasteLineCount(text);
    return (if (lines > 1)
        std.fmt.bufPrint(buf, "[paste #{d} +{d} lines]", .{ id, lines })
    else
        std.fmt.bufPrint(buf, "[paste #{d} {d} chars]", .{ id, text.len })) catch buf[0..0];
}

pub fn formatPasteMarkerZh(buf: []u8, id: usize, text: []const u8) []const u8 {
    const lines = pasteLineCount(text);
    return (if (lines > 1) std.fmt.bufPrint(buf, "[粘贴 #{d} +{d} 行]", .{ id, lines }) else std.fmt.bufPrint(buf, "[粘贴 #{d} {d} 字节]", .{ id, text.len })) catch buf[0..0];
}

pub const PasteSpan = struct { start: usize, end: usize, id: usize };

/// 解析 text[i..] 开头的标记（语法检查，不校验 id 是否登记）。
pub fn parsePasteMarkerAt(text: []const u8, i: usize) ?PasteSpan {
    if (i >= text.len) return null;
    const zh = std.mem.startsWith(u8, text[i..], "[粘贴 #");
    const prefix = if (zh) "[粘贴 #" else "[paste #";
    if (!zh and !std.mem.startsWith(u8, text[i..], prefix)) return null;
    var p = i + prefix.len;
    const id_start = p;
    while (p < text.len and text[p] >= '0' and text[p] <= '9') : (p += 1) {}
    if (p == id_start or p - id_start > 6 or p >= text.len or text[p] != ' ') return null;
    const id = std.fmt.parseInt(usize, text[id_start..p], 10) catch return null;
    p += 1;
    if (p < text.len and text[p] == '+') p += 1;
    const n_start = p;
    while (p < text.len and text[p] >= '0' and text[p] <= '9') : (p += 1) {}
    if (p == n_start or p - n_start > 9) return null;
    const tail = text[p..];
    const suffix: []const u8 = if (zh) (if (std.mem.startsWith(u8, tail, " 行]")) " 行]" else if (std.mem.startsWith(u8, tail, " 字节]")) " 字节]" else return null) else if (std.mem.startsWith(u8, tail, " lines]")) " lines]" else if (std.mem.startsWith(u8, tail, " chars]")) " chars]" else return null;
    return .{ .start = i, .end = p + suffix.len, .id = id };
}

/// 光标处的标记 span：backspace 取光标在 (start, end]，delete 取 [start, end)。
pub fn findPasteMarkerSpan(text: []const u8, cursor: usize, dir: DeleteDir) ?TokenSpan {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '[') continue;
        const sp = parsePasteMarkerAt(text, i) orelse continue;
        const hit = switch (dir) {
            .backspace => cursor > sp.start and cursor <= sp.end,
            .delete => cursor >= sp.start and cursor < sp.end,
        };
        if (hit) return .{ .start = sp.start, .end = sp.end };
        i = sp.end - 1;
    }
    return null;
}

/// Left/Right 越过标记时整体跳过；非标记返回 null（由调用方走 UTF-8 步进）。
pub fn pasteMarkerJump(text: []const u8, cursor: usize, left: bool) ?usize {
    if (findPasteMarkerSpan(text, cursor, if (left) .backspace else .delete)) |sp| {
        return if (left) sp.start else sp.end;
    }
    return null;
}

/// 把登记过的标记展开为原文；`pastes[id-1]` 为原文。未登记或标签不一致的文本原样保留。
/// owned_transfer: 调用方释放返回切片。pastes 为 borrowed_in_cb。
pub fn expandPasteMarkers(alloc: std.mem.Allocator, text: []const u8, pastes: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '[') {
            if (parsePasteMarkerAt(text, i)) |sp| {
                if (sp.id >= 1 and sp.id <= pastes.len) {
                    var lbl: [48]u8 = undefined;
                    const want = if (std.mem.startsWith(u8, text[sp.start..], "[粘贴 #")) formatPasteMarkerZh(&lbl, sp.id, pastes[sp.id - 1]) else formatPasteMarker(&lbl, sp.id, pastes[sp.id - 1]);
                    if (std.mem.eql(u8, want, text[sp.start..sp.end])) {
                        try out.appendSlice(alloc, pastes[sp.id - 1]);
                        i = sp.end;
                        continue;
                    }
                }
            }
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

// ──────── A10 队列：Esc 中断时取回 follow_up ────────

/// 取出所有 follow_up 条目，以空行连接；无则返回 null。owned_transfer。
pub fn drainFollowUps(q: *RunningQueue, alloc: std.mem.Allocator) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    var taken: usize = 0;
    while (i < q.items.items.len) {
        if (q.items.items[i].mode != .follow_up) {
            i += 1;
            continue;
        }
        const it = q.items.orderedRemove(i);
        defer it.deinit(alloc);
        if (taken > 0) try out.appendSlice(alloc, "\n\n");
        try out.appendSlice(alloc, it.text);
        taken += 1;
    }
    q.viewport.total_items = q.items.items.len;
    q.viewport.ensureVisible(4);
    if (q.items.items.len == 0) q.focused = false;
    if (taken == 0) {
        out.deinit(alloc);
        return null;
    }
    return try out.toOwnedSlice(alloc);
}

/// 草稿在前、取回内容在后，空行分隔。
pub fn appendDraftBlock(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, block: []const u8) !void {
    const trimmed_len = std.mem.trimEnd(u8, buf.items, " \t\r\n").len;
    if (trimmed_len > 0) {
        buf.items.len = trimmed_len;
        try buf.appendSlice(alloc, "\n\n");
    } else {
        buf.clearRetainingCapacity();
    }
    try buf.appendSlice(alloc, block);
}

// ──────── A8 配置面板：选择器与通知 ────────

pub const ConfigPicker = struct {
    field: ConfigFieldId,
    vp: ListViewport = .{},
};

/// model / provider 行只能经 Enter 选择器修改。
pub fn configFieldUsesPicker(id: ?ConfigFieldId) bool {
    const f = id orelse return false;
    return f == .model or f == .provider;
}

/// 通知文本 `<label>: <value>`；布尔值显示 on/off。borrowed_in_cb: 返回 buf 子切片。
pub fn formatConfigNotice(buf: []u8, key: []const u8, value: []const u8) []const u8 {
    var k = key;
    if (std.mem.startsWith(u8, k, "tui.")) k = k["tui.".len..];
    if (std.mem.startsWith(u8, k, "input.")) k = k["input.".len..];
    if (std.mem.eql(u8, k, "compaction.enabled")) k = "compaction";
    if (std.mem.eql(u8, k, "running_queue_mode")) k = "queue mode";
    if (std.mem.eql(u8, k, "exit_summary")) k = "exit summary";
    if (std.mem.eql(u8, k, "permission_mode")) k = "permissions";
    const v: []const u8 = if (std.mem.eql(u8, value, "true")) "on" else if (std.mem.eql(u8, value, "false")) "off" else value;
    return std.fmt.bufPrint(buf, "{s}: {s}", .{ k, v }) catch buf[0..0];
}

test "paste markers: classify, format, atomic span, expand" {
    const a = std.testing.allocator;
    try std.testing.expect(!pasteIsLarge("short\nthree\nlines"));
    try std.testing.expect(pasteIsLarge("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk"));
    try std.testing.expect(!pasteIsLarge("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n"));
    const long = try a.alloc(u8, 1001);
    defer a.free(long);
    @memset(long, 'x');
    try std.testing.expect(pasteIsLarge(long));
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("[paste #1 1001 chars]", formatPasteMarker(&buf, 1, long));
    try std.testing.expectEqualStrings("[paste #2 +11 lines]", formatPasteMarker(&buf, 2, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk"));

    const text = "ab [paste #1 +11 lines] cd";
    const sp = findPasteMarkerSpan(text, 23, .backspace).?;
    try std.testing.expectEqual(@as(usize, 3), sp.start);
    try std.testing.expectEqual(@as(usize, 23), sp.end);
    try std.testing.expect(findPasteMarkerSpan(text, 3, .backspace) == null);
    try std.testing.expect(findPasteMarkerSpan(text, 3, .delete) != null);
    try std.testing.expectEqual(@as(?usize, 3), pasteMarkerJump(text, 23, true));
    try std.testing.expectEqual(@as(?usize, 23), pasteMarkerJump(text, 3, false));
    try std.testing.expect(parsePasteMarkerAt("[paste #x]", 0) == null);

    const body = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk";
    const pastes = [_][]const u8{body};
    const ex = try expandPasteMarkers(a, "x [paste #1 +11 lines] y [paste #1 +99 lines] [paste #2 3 chars]", &pastes);
    defer a.free(ex);
    try std.testing.expectEqualStrings("x a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk y [paste #1 +99 lines] [paste #2 3 chars]", ex);
}

test "paste marker delete removes the whole marker" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendSlice(a, "hi [paste #1 +12 lines]!");
    var cur: usize = 23;
    try std.testing.expect(deleteComposerAtCursor(&buf, &cur, .backspace, false));
    try std.testing.expectEqualStrings("hi !", buf.items);
    try std.testing.expectEqual(@as(usize, 3), cur);
}

test "normalizePasteText handles CRLF and tabs" {
    const a = std.testing.allocator;
    const out = try normalizePasteText(a, "a\r\nb\rc\td\x01");
    defer a.free(out);
    try std.testing.expectEqualStrings("a\nb\nc d", out);
}

test "drainFollowUps joins follow_up items and keeps steer" {
    const a = std.testing.allocator;
    var q: RunningQueue = .{};
    defer q.deinit(a);
    try q.enqueue(a, "one", .follow_up);
    try q.enqueue(a, "steer me", .steer);
    try q.enqueue(a, "two", .follow_up);
    const joined = (try drainFollowUps(&q, a)).?;
    defer a.free(joined);
    try std.testing.expectEqualStrings("one\n\ntwo", joined);
    try std.testing.expectEqual(@as(usize, 1), q.items.items.len);
    try std.testing.expect((try drainFollowUps(&q, a)) == null);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(a);
    try b.appendSlice(a, "draft\n");
    try appendDraftBlock(&b, a, "back");
    try std.testing.expectEqualStrings("draft\n\nback", b.items);
}

test "formatConfigNotice never emits a bare boolean" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("shimmer: off", formatConfigNotice(&buf, "tui.shimmer", "false"));
    try std.testing.expectEqualStrings("view: verbose", formatConfigNotice(&buf, "tui.view", "verbose"));
    try std.testing.expectEqualStrings("compaction: on", formatConfigNotice(&buf, "compaction.enabled", "true"));
    try std.testing.expectEqualStrings("exit summary: off", formatConfigNotice(&buf, "tui.exit_summary", "false"));
    try std.testing.expect(configFieldUsesPicker(.model) and !configFieldUsesPicker(.theme));
}

test "moveCursorVertical respects UTF-8 display columns, emoji, and paste markers" {
    // Regression: "中\nx" at end of line 2 (col 1) must not land inside 3-byte '中'
    const cjk = "中\nx";
    const up_cjk = moveCursorVertical(cjk, cjk.len, -1).?;
    try std.testing.expect(up_cjk == 0 or up_cjk == 3);
    try std.testing.expectEqual(@as(usize, 0), up_cjk);

    // Display column alignment: "中a" (中=2 cols, a=1 col) vs "xy" (end=col 2 -> lands on 'a')
    const cjk2 = "中a\nxy";
    try std.testing.expectEqual(@as(usize, 3), moveCursorVertical(cjk2, cjk2.len, -1).?);

    // Emoji: 4-byte "😀" (2 cols) followed by 'a'; moving up from col 2 lands right after '😀'
    const emoji = "😀a\nxy";
    try std.testing.expectEqual(@as(usize, 4), moveCursorVertical(emoji, emoji.len, -1).?);
    // Moving up from col 1 must not land mid-emoji
    const up_mid_emoji = moveCursorVertical(emoji, emoji.len - 1, -1).?;
    try std.testing.expectEqual(@as(usize, 0), up_mid_emoji);

    // ZWJ emoji cluster: must not split inside "👩\u{200D}🔬"
    const zwj = "👩\u{200D}🔬z\nxy";
    const up_zwj = moveCursorVertical(zwj, zwj.len - 1, -1).?;
    try std.testing.expect(up_zwj == 0 or up_zwj == "👩\u{200D}🔬".len);

    // Paste marker snapping: moving vertically into "[paste #1 +12 lines]" snaps outside it
    const pasted = "hi [paste #1 +12 lines]!\n1234567890";
    const up_pasted = moveCursorVertical(pasted, pasted.len, -1).?;
    try std.testing.expect(up_pasted <= 3 or up_pasted >= 23);
    try std.testing.expectEqual(@as(usize, 3), up_pasted);
}

test "deleteWordBeforeCursor never splits paste markers at internal spaces" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);

    try buf.appendSlice(a, "hi [paste #1 +12 lines] ");
    var cur: usize = buf.items.len;
    try std.testing.expect(deleteWordBeforeCursor(&buf, &cur));
    try std.testing.expectEqualStrings("hi ", buf.items);
    try std.testing.expectEqual(@as(usize, 3), cur);

    buf.clearRetainingCapacity();
    try buf.appendSlice(a, "hi [paste #2 1024 chars]tail");
    cur = buf.items.len;
    try std.testing.expect(deleteWordBeforeCursor(&buf, &cur));
    try std.testing.expectEqualStrings("hi [paste #2 1024 chars]", buf.items);
    try std.testing.expect(deleteWordBeforeCursor(&buf, &cur));
    try std.testing.expectEqualStrings("hi ", buf.items);
}

test "accepted @ token spans distinguish confirmed completions from freehand typing" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var accepted: std.ArrayList(TokenSpan) = .empty;
    defer accepted.deinit(a);

    try buf.appendSlice(a, "check @RE");
    var cur: usize = buf.items.len;
    const q = findActiveAtQuery(buf.items, cur).?;
    _ = try applyAtCandidateTracked(a, &buf, &cur, &accepted, q, "README.md");
    try std.testing.expectEqualStrings("check @README.md ", buf.items);
    try std.testing.expectEqual(@as(usize, 1), accepted.items.len);

    // Freehand @unconfirmed typing is NOT deleted atomically
    try buf.appendSlice(a, "@freehand");
    cur = buf.items.len;
    try std.testing.expect(deleteComposerAtCursorTracked(&buf, &cur, &accepted, .backspace, false));
    try std.testing.expectEqualStrings("check @README.md @freehan", buf.items);
    try std.testing.expectEqual(@as(usize, 1), accepted.items.len);

    // Backspacing at end of accepted @README.md removes it atomically
    cur = "check @README.md ".len;
    try std.testing.expect(deleteComposerAtCursorTracked(&buf, &cur, &accepted, .backspace, false));
    try std.testing.expectEqualStrings("check @freehan", buf.items);
    try std.testing.expectEqual(@as(usize, 0), accepted.items.len);
}

test "RunningQueue enforces focus invariant and isolates session epochs" {
    const a = std.testing.allocator;
    var q: RunningQueue = .{};
    defer q.deinit(a);

    try q.enqueueWithEpoch(a, "old-session", .follow_up, 1);
    try q.enqueueWithEpoch(a, "new-cancel", .cancel, 2);
    try q.enqueueWithEpoch(a, "new-msg", .follow_up, 2);
    q.focused = true;

    // Popping for epoch 2 skips epoch 1 and auto-cleans epoch 2 cancel
    const item2 = q.popNextSendableForEpoch(a, 2).?;
    defer a.free(item2.text);
    try std.testing.expectEqualStrings("new-msg", item2.text);
    try std.testing.expectEqual(@as(u64, 2), item2.session_epoch);
    try std.testing.expectEqual(@as(usize, 1), q.items.items.len);
    try std.testing.expect(q.focused);

    // Popping last item via popNextSendable clears focused
    const item1 = q.popNextSendable(a).?;
    defer a.free(item1.text);
    try std.testing.expectEqualStrings("old-session", item1.text);
    try std.testing.expect(!q.focused);

    // clearOtherEpochs discards stale epochs and maintains focused=false when empty
    try q.enqueueWithEpoch(a, "stale", .follow_up, 1);
    q.focused = true;
    q.clearOtherEpochs(a, 2);
    try std.testing.expectEqual(@as(usize, 0), q.items.items.len);
    try std.testing.expect(!q.focused);
}

test "Chinese paste markers are atomic and require the exact registered content length" {
    const alloc = std.testing.allocator;
    const sample = "a\nb\nc";
    var buf: [48]u8 = undefined;
    const marker = formatPasteMarkerZh(&buf, 1, sample);
    try std.testing.expectEqualStrings("[粘贴 #1 +3 行]", marker);
    try std.testing.expectEqual(marker.len, pasteMarkerJump(marker, 0, false).?);
    try std.testing.expectEqual(0, pasteMarkerJump(marker, marker.len, true).?);
    const valid = try expandPasteMarkers(alloc, marker, &.{sample});
    defer alloc.free(valid);
    try std.testing.expectEqualStrings(sample, valid);
    const invalid = try expandPasteMarkers(alloc, marker, &.{"other"});
    defer alloc.free(invalid);
    try std.testing.expectEqualStrings(marker, invalid);
}

test "quoted references survive draft round trips and remove as one token" {
    const alloc = std.testing.allocator;
    const path = "assets/表格 \"v2\".PNG";
    const text = try formatReference(alloc, path);
    defer alloc.free(text);
    const token = draftImage(text, text.len).?;
    const parsed = try std.json.parseFromSlice([]const u8, alloc, token, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(path, parsed.value);
    try std.testing.expectEqual(text.len - 1, referenceEnd(text, 0));
    var spans: std.ArrayList(TokenSpan) = .empty;
    defer spans.deinit(alloc);
    try restoreImageSpans(alloc, text, &spans);
    try std.testing.expectEqual(text.len, findAcceptedAtTokenSpan(text, spans.items, text.len, .backspace).?.end);
    try std.testing.expect(draftImage("dev@site.png", 0) == null);
    try std.testing.expectEqualStrings("one.png", draftImage("@one.png @two.png", 4).?);
}

test "filterSlashCommands ranks name and alias prefixes ahead of substring matches" {
    var out: [32]SlashCommandSpec = undefined;
    // `/m` must offer `/mcp` and `/model` ahead of `/compact` (which only contains 'm').
    var n = filterSlashCommands("m", &out);
    try std.testing.expect(n >= 3);
    try std.testing.expectEqualStrings("mcp", out[0].name);
    try std.testing.expectEqualStrings("model", out[1].name);
    // `/p` must offer `/permissions` and `/provider` ahead of `/compact` and `/copy`.
    n = filterSlashCommands("p", &out);
    try std.testing.expect(n >= 3);
    try std.testing.expectEqualStrings("permissions", out[0].name);
    try std.testing.expectEqualStrings("provider", out[1].name);
    // `/t` must offer `/theme`, `/thinking`, `/timeline` ahead of `/agents`.
    n = filterSlashCommands("t", &out);
    try std.testing.expect(n >= 4);
    try std.testing.expectEqualStrings("theme", out[0].name);
    try std.testing.expectEqualStrings("thinking", out[1].name);
    try std.testing.expectEqualStrings("timeline", out[2].name);
    // Alias prefix (`settings` -> `/config`) still ranks in tier 0.
    n = filterSlashCommands("set", &out);
    try std.testing.expect(n >= 1);
    try std.testing.expectEqual(SlashCommandId.config, out[0].id);
    // Empty query lists every command alphabetically once.
    n = filterSlashCommands("/", &out);
    try std.testing.expectEqual(BUILTIN_SLASH_COMMANDS.len, n);
    for (1..n) |i| try std.testing.expect(std.mem.order(u8, out[i - 1].name, out[i].name) == .lt);
}
