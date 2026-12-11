//! tui/composer.zig — Slash commands, atomic @ references, running queue, and Config/DataPanel state.

const std = @import("std");
const theme = @import("theme.zig");

const ThemeMode = theme.ThemeMode;
const ViewMode = theme.ViewMode;
const Layout = theme.Layout;
const DefaultStrings = theme.DefaultStrings;
const ListViewport = theme.ListViewport;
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
    new,
    resume_cmd,
    fork,
    compact,
    context,
    jobs,
    status,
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

pub const BUILTIN_SLASH_COMMANDS = [_]SlashCommandSpec{
    // 模型与运行态 (6)
    .{ .id = .provider, .name = "provider", .args_hint = "[id]", .domain = .model_runtime, .summary = "Switch active LLM provider" },
    .{ .id = .model, .name = "model", .args_hint = "<[provider/]model>", .domain = .model_runtime, .summary = "Switch active model profile" },
    .{ .id = .thinking, .name = "thinking", .alias = "effort", .args_hint = "<off|low|medium|high|xhigh>", .domain = .model_runtime, .summary = "Set reasoning effort level" },
    .{ .id = .permissions, .name = "permissions", .args_hint = "<ask|auto|full-access>", .domain = .model_runtime, .summary = "Switch permission mode (ask/auto/full-access)" },
    .{ .id = .config, .name = "config", .alias = "settings", .args_hint = "[set|explain]", .domain = .model_runtime, .summary = "Open 5-tab config & policy panel" },
    .{ .id = .theme, .name = "theme", .args_hint = "[system|dark|light]", .domain = .model_runtime, .summary = "Switch TUI theme (system follows the terminal)" },
    // 会话生命周期 (4)
    .{ .id = .new, .name = "new", .alias = "clear", .domain = .session_lifecycle, .summary = "Start a fresh session" },
    .{ .id = .resume_cmd, .name = "resume", .args_hint = "[title]", .domain = .session_lifecycle, .summary = "Resume an existing WAL session" },
    .{ .id = .fork, .name = "fork", .alias = "rewind", .args_hint = "[turn] [--files]", .domain = .session_lifecycle, .summary = "Fork/rewind branch_generation" },
    .{ .id = .compact, .name = "compact", .args_hint = "[focus]", .domain = .session_lifecycle, .summary = "Run 9-section iterative compaction" },
    // 检查与状态 (4)
    .{ .id = .context, .name = "context", .domain = .inspect_security, .summary = "Inspect 256K window, cache% & L0-L4" },
    .{ .id = .jobs, .name = "jobs", .domain = .inspect_security, .summary = "Inspect/kill -pgid background jobs" },
    .{ .id = .status, .name = "status", .domain = .inspect_security, .summary = "Open read-only status panel" },
    .{ .id = .reconcile, .name = "reconcile", .args_hint = "[call_id] [note]", .domain = .inspect_security, .summary = "Reconcile unresolved WAL tool call(s)" },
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

pub const RunningQueue = struct {
    items: std.ArrayList(QueueItem) = .empty,
    viewport: ListViewport = .{},
    focused: bool = false,
    default_mode: QueueItemMode = .follow_up,

    pub fn deinit(self: *RunningQueue, alloc: std.mem.Allocator) void {
        for (self.items.items) |it| alloc.free(it.text);
        self.items.deinit(alloc);
    }

    pub fn clear(self: *RunningQueue, alloc: std.mem.Allocator) void {
        for (self.items.items) |it| alloc.free(it.text);
        self.items.clearRetainingCapacity();
        self.viewport.total_items = 0;
        self.viewport.selected = 0;
        self.viewport.scroll_offset = 0;
        self.focused = false;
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
    provider = 0,
    provider_base_url = 1,
    provider_api_key = 2,
    model = 3,
    effort = 4,
    compaction_enabled = 5,
    theme = 6,
    view = 7,
    shimmer = 8,
    mouse = 9,
    running_queue_mode = 10,
    notify = 11,
    permission_mode = 12,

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
            .theme, .view, .shimmer, .mouse, .running_queue_mode, .notify => .appearance,
            .permission_mode => .safety,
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
            .mouse => "mouse",
            .running_queue_mode => "queue mode",
            .notify => "notify",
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

pub const DataPanelState = struct {
    pub const tab_count = @typeInfo(DataPanelTab).@"enum".field_names.len;
    pub const panel_fixed_height: u16 = Layout.panel_height;
    pub const panel_chrome_rows: u16 = 6;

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
        const v = self.field(.theme).value();
        if (std.mem.eql(u8, v, "light")) return .light;
        if (std.mem.eql(u8, v, "dark")) return .dark;
        return .system;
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
        .{ .key = "tui.theme", .locked = false, .source = "default", .options = &.{ "system", "dark", "light" }, .selected_opt = 0 },
        .{ .key = "tui.view", .locked = false, .source = "default", .options = enumOptionNames(ViewMode), .selected_opt = 0 },
        .{ .key = "tui.shimmer", .locked = false, .source = "default", .options = &.{ "true", "false" }, .selected_opt = 0 },
        .{ .key = "tui.mouse", .locked = false, .source = "default", .options = &.{ "true", "false" }, .selected_opt = 0 },
        .{ .key = "input.running_queue_mode", .locked = false, .source = "default", .options = &.{ "follow_up", "steer" }, .selected_opt = 0 },
        .{ .key = "tui.notify", .locked = false, .source = "default", .options = &.{ "auto", "osc9", "bell", "off" }, .selected_opt = 0 },
        .{ .key = "permission_mode", .locked = false, .source = "default", .options = &.{ "ask", "auto", "full-access" }, .selected_opt = 0 },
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

pub fn moveCursorVertical(bytes: []const u8, cur: usize, dir: isize) ?usize {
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
