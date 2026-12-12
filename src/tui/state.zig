//! tui/state.zig — Canonical TUI application state, row-cache metadata, StreamPacer, and local UI helpers.

const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");
const theme = @import("theme.zig");
const md_mod = @import("markdown.zig");
const comp = @import("composer.zig");
const chrome_data = @import("chrome_data.zig");
const diff_mod = @import("diff.zig");

const ThemeMode = theme.ThemeMode;
const TurnFoldMode = theme.TurnFoldMode;
const ViewMode = theme.ViewMode;
const resolveTheme = theme.resolveTheme;
const ListViewport = theme.ListViewport;
const Layout = theme.Layout;
const Telemetry = theme.Telemetry;
const Unicode = theme.Unicode;
const DefaultStrings = theme.DefaultStrings;
const nowTuiMs = theme.nowTuiMs;
const sanitizeTerminalText = theme.sanitizeTerminalText;
const LineKind = md_mod.LineKind;
const InlineSpan = md_mod.InlineSpan;
const RenderedLine = md_mod.RenderedLine;
const CodeToken = md_mod.CodeToken;
const MarkdownStreamState = md_mod.MarkdownStreamState;
const freeWrappedSpanRows = md_mod.freeWrappedSpanRows;
const SlashCommandId = comp.SlashCommandId;
const SlashCommandSpec = comp.SlashCommandSpec;
const BUILTIN_SLASH_COMMANDS = comp.BUILTIN_SLASH_COMMANDS;
const filterSlashCommands = comp.filterSlashCommands;
const AtCandidateKind = comp.AtCandidateKind;
const AtCandidate = comp.AtCandidate;
const findActiveAtQuery = comp.findActiveAtQuery;
const filterAtCandidates = comp.filterAtCandidates;
const RunningQueue = comp.RunningQueue;
const ConfigFieldId = comp.ConfigFieldId;
const ConfigField = comp.ConfigField;
const DataPanelState = comp.DataPanelState;
const SlashArgContext = comp.SlashArgContext;
const SlashArgOption = comp.SlashArgOption;
const findActiveSlashArgContext = comp.findActiveSlashArgContext;
const slashCmdHasArgPicker = comp.slashCmdHasArgPicker;

pub const VisualRowKind = enum {
    blank,
    folded_turn,
    user_message,
    activity_summary,
    thinking_header,
    thinking_line,
    tool_header,
    tool_output,
    diff_row,
    turn_files,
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

pub const DetectedLink = struct {
    byte_start: usize,
    byte_end: usize,
    uri: []const u8,
};

pub const LinkHit = struct {
    col_start: u16 = 0,
    col_end: u16 = 0,
    uri_buf: [512]u8 = @splat(0),
    uri_len: usize = 0,

    pub fn uriSlice(self: *const LinkHit) []const u8 {
        return self.uri_buf[0..self.uri_len];
    }
};

pub const VisibleRowHit = struct {
    fold_key: ?u64 = null,
    fold_is_folded: bool = false,
    link_count: u8 = 0,
    links: [4]LinkHit = @splat(.{}),

    pub fn clear(self: *VisibleRowHit) void {
        self.fold_key = null;
        self.fold_is_folded = false;
        self.link_count = 0;
    }

    pub fn addLink(self: *VisibleRowHit, col_start: u16, col_end: u16, uri: []const u8) void {
        if (uri.len == 0 or col_end <= col_start or self.link_count >= self.links.len) return;
        var slot = &self.links[self.link_count];
        slot.col_start = col_start;
        slot.col_end = col_end;
        const n = @min(uri.len, slot.uri_buf.len);
        @memcpy(slot.uri_buf[0..n], uri[0..n]);
        slot.uri_len = n;
        self.link_count += 1;
    }

    pub fn linkAt(self: *const VisibleRowHit, col: u16) ?[]const u8 {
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

pub const TrackedJobInfo = struct {
    id: u64,
    pgid: i64,
    running: bool,
    exit_code: i32,
    elapsed_ms: u64,
    label: []u8,
    command: []u8,
};

pub const SessionInfo = struct {
    id: []u8,
    path: []u8,
    title: []u8,
    turns: usize,
    updated_sec: i64,
    is_current: bool,
};

pub const RewindItemKind = enum {
    turn,
    restore_branch,
};

pub const RewindTurnInfo = struct {
    kind: RewindItemKind = .turn,
    turn_idx: u32 = 0,
    restore_seq: u64 = 0,
    branch_generation: u32 = 0,
    turn_count: usize = 0,
    prompt: []u8,
    edited_files_after: usize = 0,
};

pub const CustomCommandItem = struct {
    name: []u8,
    description: []u8,
    template: []u8,
};

pub const RuleHookSummary = struct {
    id: []u8,
    point: []u8,
    action: []u8,
    source: []u8,
};

pub const ContextTelemetry = struct {
    loaded: bool = false,
    context_window: u32 = Telemetry.default_context_window,
    reserve_tokens: u32 = 0,
    keep_recent_tokens: u32 = 0,
    l0_a_bytes: usize = 0,
    l0_b_bytes: usize = 0,
    l0_tools_json_bytes: usize = 0,
    l0_total_bytes: usize = 0,
    l0_est_tokens: usize = 0,
    l0_prefix_hex: [16]u8 = @splat(0),
    l0_prefix_hex_len: usize = 0,
    l1_bytes: usize = 0,
    l1_est_tokens: usize = 0,
    l1_segments: usize = 0,
    l1_message_count: usize = 0,
    total_est_tokens: usize = 0,
    utilization_pct: u8 = 0,
    last_prompt_tokens: u64 = 0,
    last_cached_tokens: u64 = 0,
    last_cache_n: u64 = 0,
    kv_hit_pct: u8 = 0,
    cache_regressions: u32 = 0,
    prune_count: u32 = 0,
    compaction_count: u32 = 0,
    unknown_call_count: usize = 0,
    follow_up_queued: usize = 0,
    steer_queued: usize = 0,
};

pub const RewindStep = enum {
    pick_turn,
    pick_mode,
    confirm_clear_all,
};

/// Structured tool header metadata (slices arena-owned, immutable_shared once built).
pub const ToolRowMeta = struct {
    tool_name: []const u8 = "",
    target: []const u8 = "",
    diff_added: ?u32 = null,
    diff_removed: ?u32 = null,
    exit_code: ?i32 = null,
    duration_ms: ?u64 = null,
    cancelled: bool = false,
};

pub const FoldRail = enum(u8) {
    none,
    top,
    middle,
    bottom,
    footer,
};

pub const VisualRow = struct {
    vkind: VisualRowKind,
    turn_num: usize = 0,
    level: u8 = 0,
    is_active: bool = false,
    fold_key: ?u64 = null,
    fold_is_folded: bool = false,
    fold_rail: FoldRail = .none,
    in_group: bool = false,
    outer_rail: FoldRail = .none,
    prefix: []const u8 = "",
    text: []const u8 = "",
    spans: []const InlineSpan = &.{},
    code_tokens: []const CodeToken = &.{},
    links: []const DetectedLink = &.{},
    /// `.tool_header` only: structured metadata for semantic icons, colored pills, and right-aligned duration.
    tool_meta: ?ToolRowMeta = null,
    /// `.code_open`: total source lines in block; `.code_line`: 1-based line number (0 = wrapped continuation).
    code_line_no: u32 = 0,
    /// `.code_open`/`.code_line`: digit width of the line-number gutter.
    code_gutter_w: u8 = 0,
    /// `.table_sep`/`.table_cells`: rendered display width of the table in columns.
    table_w: u16 = 0,
    /// `.diff_row` only: arena-owned layout (immutable_shared) and the row index to draw.
    diff_lay: ?*const diff_mod.Layout = null,
    diff_idx: u32 = 0,
    /// Repeats another row's fold key (e.g. a `collapse` footer): clickable but skipped by block focus.
    no_focus: bool = false,
};

pub const TurnVisualMeta = struct {
    first_row: usize = 0,
    has_rows: bool = false,
    prompt_snippet: []const u8 = "",
};

pub const VisualRowCacheKey = struct {
    committed_generation: u64 = std.math.maxInt(u64),
    card_w: u16 = 0,
    body_text_w: usize = 0,
    view_mode: ViewMode = .compact,
    details_expanded: bool = false,
    effective_turn_fold: TurnFoldMode = .auto,
    fold_override_gen: u64 = 0,
    timeline_prefs_gen: u64 = 0,
    has_pending_thinking: bool = false,
    is_running: bool = false,
    valid: bool = false,

    pub fn matches(a: VisualRowCacheKey, b: VisualRowCacheKey) bool {
        if (!a.valid or !b.valid) return false;
        return a.committed_generation == b.committed_generation and
            a.card_w == b.card_w and
            a.body_text_w == b.body_text_w and
            a.view_mode == b.view_mode and
            a.details_expanded == b.details_expanded and
            a.effective_turn_fold == b.effective_turn_fold and
            a.fold_override_gen == b.fold_override_gen and
            a.timeline_prefs_gen == b.timeline_prefs_gen and
            a.has_pending_thinking == b.has_pending_thinking and
            a.is_running == b.is_running;
    }
};

pub const PrefixRowCacheKey = struct {
    prefix_end_li: usize = 0,
    total_turns: usize = 0,
    prefix_generation: u64 = std.math.maxInt(u64),
    card_w: u16 = 0,
    body_text_w: usize = 0,
    view_mode: ViewMode = .compact,
    details_expanded: bool = false,
    effective_turn_fold: TurnFoldMode = .auto,
    fold_override_gen: u64 = 0,
    timeline_prefs_gen: u64 = 0,
    valid: bool = false,

    pub fn matches(a: PrefixRowCacheKey, b: PrefixRowCacheKey) bool {
        if (!a.valid or !b.valid) return false;
        return a.prefix_end_li == b.prefix_end_li and
            a.total_turns == b.total_turns and
            a.prefix_generation == b.prefix_generation and
            a.card_w == b.card_w and
            a.body_text_w == b.body_text_w and
            a.view_mode == b.view_mode and
            a.details_expanded == b.details_expanded and
            a.effective_turn_fold == b.effective_turn_fold and
            a.fold_override_gen == b.fold_override_gen and
            a.timeline_prefs_gen == b.timeline_prefs_gen;
    }
};

pub const ActiveThinkingLiveKind = enum(u8) {
    none,
    standalone,
    grouped_thinking_only,
};

pub const ActiveThinkingLiveMeta = struct {
    kind: ActiveThinkingLiveKind = .none,
    fold_is_folded: bool = true,
    in_group: bool = false,
    outer_rail: FoldRail = .none,
    think_fk: u64 = 0,
    turn_num: usize = 0,
    think_w: usize = 40,
    hdr_budget: usize = 40,
    base_dur_ms: u64 = 0,
    grouped_header_active: bool = false,
    grouped_steps: usize = 0,
    grouped_base_dur_ms: u64 = 0,
    grouped_hdr_budget: usize = 40,
    last_committed_thought_li: ?usize = null,
    committed_body_rows: usize = 0,
    tail_open: bool = false,
};

pub const VisualRowCache = struct {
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

    // Turn-incremental prefix cache (avoids re-parsing & re-wrapping completed earlier turns)
    prefix_arena: ?std.heap.ArenaAllocator = null,
    prefix_key: PrefixRowCacheKey = .{},
    prefix_rows: []const VisualRow = &.{},
    prefix_turn_meta: []const TurnVisualMeta = &.{},
    prefix_has_active_shimmer: bool = false,
    prefix_hits: usize = 0,

    // Live thinking metadata so timer ticks & intra-line chunks avoid full cache rebuilds
    active_thinking: ActiveThinkingLiveMeta = .{},

    // Incremental intra-line tail cache (avoids rebuilding past turns per streamed character)
    tail_arena: ?std.heap.ArenaAllocator = null,
    tail_rows: []const VisualRow = &.{},
    tail_generation: u64 = std.math.maxInt(u64),
    tail_body_w: usize = 0,
    tail_card_w: u16 = 0,
    tail_working_tenth: ?u64 = null,
    tail_valid: bool = false,

    pub fn invalidate(self: *VisualRowCache) void {
        self.key.valid = false;
        self.prefix_key.valid = false;
        self.tail_valid = false;
        self.active_thinking = .{};
    }

    pub fn deinit(self: *VisualRowCache) void {
        if (self.arena) |*ar| {
            ar.deinit();
            self.arena = null;
        }
        if (self.prefix_arena) |*par| {
            par.deinit();
            self.prefix_arena = null;
        }
        if (self.tail_arena) |*tar| {
            tar.deinit();
            self.tail_arena = null;
        }
        self.rows = &.{};
        self.turn_meta = &.{};
        self.prefix_rows = &.{};
        self.prefix_turn_meta = &.{};
        self.tail_rows = &.{};
        self.key.valid = false;
        self.prefix_key.valid = false;
        self.tail_valid = false;
        self.active_thinking = .{};
    }
};

pub const PathExistsCache = struct {
    pub const max_entries: usize = 1024;
    arena: ?std.heap.ArenaAllocator = null,
    map: std.StringHashMapUnmanaged(bool) = .empty,

    pub fn clear(self: *PathExistsCache) void {
        self.map.clearRetainingCapacity();
        if (self.arena) |*ar| _ = ar.reset(.retain_capacity);
    }

    pub fn deinit(self: *PathExistsCache, alloc: std.mem.Allocator) void {
        self.map.deinit(alloc);
        if (self.arena) |*ar| {
            ar.deinit();
            self.arena = null;
        }
    }

    pub fn check(self: *PathExistsCache, alloc: std.mem.Allocator, io: std.Io, abs_path: []const u8) bool {
        if (self.map.get(abs_path)) |exists| return exists;
        if (self.map.count() >= max_entries) self.clear();
        const exists = if (std.Io.Dir.accessAbsolute(io, abs_path, .{})) |_| true else |_| false;
        if (self.arena == null) self.arena = std.heap.ArenaAllocator.init(alloc);
        const k = self.arena.?.allocator().dupe(u8, abs_path) catch return exists;
        self.map.put(alloc, k, exists) catch {};
        return exists;
    }
};

pub const StreamPacer = struct {
    text_buf: std.ArrayList(u8) = .empty,
    text_head: usize = 0,
    think_buf: std.ArrayList(u8) = .empty,
    think_head: usize = 0,

    pub fn deinit(self: *StreamPacer, alloc: std.mem.Allocator) void {
        self.text_buf.deinit(alloc);
        self.think_buf.deinit(alloc);
    }

    pub fn clearRetainingCapacity(self: *StreamPacer) void {
        self.text_buf.clearRetainingCapacity();
        self.text_head = 0;
        self.think_buf.clearRetainingCapacity();
        self.think_head = 0;
    }

    pub fn hasPending(self: *const StreamPacer) bool {
        return self.think_head < self.think_buf.items.len or self.text_head < self.text_buf.items.len;
    }

    pub fn enqueueThinking(self: *StreamPacer, alloc: std.mem.Allocator, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        try self.think_buf.appendSlice(alloc, chunk);
    }

    pub fn enqueueText(self: *StreamPacer, alloc: std.mem.Allocator, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        try self.text_buf.appendSlice(alloc, chunk);
    }

    pub fn nextUtf8Slice(buf: []const u8, head: *usize) []const u8 {
        if (head.* >= buf.len) return "";
        const rem = buf.len - head.*;
        const target = @min(rem, @max(@as(usize, 4), (rem + 2) / 3));
        var end = head.* + target;
        while (end < buf.len and (buf[end] & 0xC0) == 0x80) : (end += 1) {}
        const slice = buf[head.*..end];
        head.* = end;
        return slice;
    }

    pub fn stepDrain(self: *StreamPacer, alloc: std.mem.Allocator, md: *MarkdownStreamState) !bool {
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

    pub fn flushAll(self: *StreamPacer, alloc: std.mem.Allocator, md: *MarkdownStreamState) !void {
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

pub const ProviderInfo = struct {
    id: []u8,
    base_url: []u8,
    has_api_key: bool,
    is_active: bool,
};

pub const DiscoveredModelInfo = struct {
    id: []u8,
    provider_id: []u8,
    context_window: u32,
    max_output_tokens: u32,
    supports_vision: bool,
    supports_reasoning: bool,
    discovered: bool,
};

pub const PendingApproval = struct {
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

    pub fn init(id: u64, name: []const u8, args_summary: []const u8, is_escalation: bool, reason: []const u8) PendingApproval {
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

    pub fn fromTool(id: u64, name: []const u8) PendingApproval {
        return init(id, name, "", false, "");
    }

    pub fn toolName(self: *const PendingApproval) []const u8 {
        return self.tool_name_buf[0..self.tool_name_len];
    }

    pub fn argsSummary(self: *const PendingApproval) []const u8 {
        return self.args_buf[0..self.args_len];
    }

    pub fn reasonSlice(self: *const PendingApproval) []const u8 {
        return self.reason_buf[0..self.reason_len];
    }

    pub fn denyNote(self: *const PendingApproval) []const u8 {
        return self.deny_note_buf[0..self.deny_note_len];
    }
};

/// Preview (diff or full command) attached to the current approval request. Owns its own arena;
/// matched to a PendingApproval by `approval_id`, so stale data is ignored once the approval changes.
pub const ApprovalPreview = struct {
    alloc: ?std.mem.Allocator = null,
    arena: ?std.heap.ArenaAllocator = null,
    approval_id: u64 = 0,
    preview: ?diff_mod.Preview = null,
    /// `t`: invert the automatic unified/split choice.
    split_toggled: bool = false,
    /// `f`: fullscreen preview; scroll applies in fullscreen only.
    fullscreen: bool = false,
    scroll: usize = 0,

    // Cached diff/command layout so shimmer/scroll frames do not recompute LCS DP
    layout_arena: ?std.heap.ArenaAllocator = null,
    layout_valid: bool = false,
    layout_split: bool = false,
    layout_width: usize = 0,
    layout_max_rows: usize = 0,
    layout_header: []const u8 = "",
    layout_is_diff: bool = false,
    layout_path: []const u8 = "",
    layout_added: usize = 0,
    layout_removed: usize = 0,
    layout_new_file: bool = false,
    layout_diff: diff_mod.Layout = .{},
    layout_cmd: []const []const u8 = &.{},
    layout_rows: usize = 0,
    layout_hits: usize = 0,

    pub fn clear(self: *ApprovalPreview) void {
        if (self.layout_arena) |*la| la.deinit();
        if (self.arena) |*a| a.deinit();
        self.* = .{};
    }

    /// `v` is borrowed_in_cb (copied into the owned arena); null or malformed previews leave no preview.
    pub fn set(self: *ApprovalPreview, alloc: std.mem.Allocator, id: u64, v: ?std.json.Value) void {
        self.clear();
        self.alloc = alloc;
        self.approval_id = id;
        const val = v orelse return;
        self.arena = std.heap.ArenaAllocator.init(alloc);
        self.preview = diff_mod.parsePreviewValue(self.arena.?.allocator(), val) catch null;
        if (self.preview == null) {
            self.arena.?.deinit();
            self.arena = null;
        }
    }

    pub fn forApproval(self: *const ApprovalPreview, id: u64) ?*const diff_mod.Preview {
        if (self.approval_id != id) return null;
        if (self.preview) |*p| return p;
        return null;
    }
};

pub const PendingQuestion = struct {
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

    pub fn deinit(self: *PendingQuestion, alloc: std.mem.Allocator) void {
        for (self.options.items) |opt| alloc.free(opt);
        self.options.deinit(alloc);
    }

    pub fn questionId(self: *const PendingQuestion) []const u8 {
        return self.question_id_buf[0..self.question_id_len];
    }

    pub fn questionText(self: *const PendingQuestion) []const u8 {
        return self.question_buf[0..self.question_len];
    }

    pub fn otherText(self: *const PendingQuestion) []const u8 {
        return self.other_buf[0..self.other_len];
    }
};

pub const TuiAppState = struct {
    no_color: bool,
    theme_mode: ThemeMode,
    panel: DataPanelState,
    queue: RunningQueue = .{},
    /// Notifications, focus, system-theme probe, todo progress, version (see chrome_data.zig).
    chrome: chrome_data.ChromeState = .{},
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
    at_skill_count: usize = 0,
    at_popup_vp: ListViewport = .{},
    at_popup_dismissed: bool = false,
    pending_approval: ?PendingApproval = null,
    approval_preview: ApprovalPreview = .{},
    pending_question: ?PendingQuestion = null,
    rewind_panel_open: bool = false,
    rewind_step: RewindStep = .pick_turn,
    rewind_turns: std.ArrayList(RewindTurnInfo) = .empty,
    rewind_vp: ListViewport = .{},
    rewind_restore_files: bool = false,
    history: std.ArrayList([]u8) = .empty,
    history_idx: ?usize = null,
    history_draft: std.ArrayList(u8) = .empty,
    auto_scroll: bool = true,
    is_running: bool = false,
    view_mode: ViewMode = .compact,
    details_expanded: bool = false,
    turn_fold_override: ?TurnFoldMode = null,
    fold_overrides: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    fold_override_gen: u64 = 0,
    /// Block-focus mode (Alt+Up/Down): fold key of the focused transcript block, or null.
    focus_key: ?u64 = null,
    shimmer_enabled: bool = true,
    shimmer_phase: u32 = 0,
    branch_generation: u32 = 0,
    ctx_pct: u32 = 0,
    kv_pct: u32 = 0,
    tok_per_sec: u32 = 0,
    prompt_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    shimmer_active: std.atomic.Value(bool) = .init(false),
    ticker_active: std.atomic.Value(bool) = .init(false),
    ticker_fast: std.atomic.Value(bool) = .init(false),
    tick_pending: std.atomic.Value(bool) = .init(false),
    shimmer_tick_div: u8 = 0,
    last_shimmer_ms: i64 = 0,
    stream_pacing_enabled: bool = false,
    paced_dirty: bool = false,
    immediate_render_needed: bool = true,
    pacer: StreamPacer = .{},
    row_cache: VisualRowCache = .{},
    path_exists_cache: PathExistsCache = .{},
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
    /// A5: 原文登记表，标记 `[paste #N ...]` 的 N = 下标 + 1（owned，每项 l0 分配）。
    pastes: std.ArrayList([]u8) = .empty,
    /// A5: 括号粘贴期间累积的字节（vaxis 把括号粘贴内容当作按键事件送来）。
    paste_buf: std.ArrayList(u8) = .empty,
    /// A6: Ctrl+G 请求；由 tui.zig 事件循环在 dispatch 后挂起终端并启动编辑器。
    editor_requested: bool = false,
    /// A10: Alt+Enter 本次提交使用的非默认队列模式（仅在 Enter 分支内有效）。
    submit_mode_override: ?comp.QueueItemMode = null,
    /// A8: model/provider/theme 选择器（Ctrl+P 配置页内）。
    cfg_picker: ?comp.ConfigPicker = null,
    /// Original option indices saved while browsing live previews in pickers or slash-arg popups.
    theme_preview_orig_opt: ?usize = null,
    effort_preview_orig_opt: ?usize = null,
    perm_preview_orig_opt: ?usize = null,
    view_preview_orig_opt: ?usize = null,
    notice_buf: [96]u8 = @splat(0),
    notice_len: usize = 0,
    /// Monotonic ms when the current notice was set (0 = unknown → treated as fresh).
    notice_set_ms: i64 = 0,
    esc_count: u8 = 0,
    /// Hash of a submitted `/unknown` draft awaiting confirmation (0 = none).
    unknown_slash_confirm_hash: u64 = 0,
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
    providers: std.ArrayList(ProviderInfo) = .empty,
    models: std.ArrayList(DiscoveredModelInfo) = .empty,
    jobs: std.ArrayList(TrackedJobInfo) = .empty,
    sessions: std.ArrayList(SessionInfo) = .empty,
    unknown_calls: std.ArrayList([]u8) = .empty,
    custom_commands: std.ArrayList(CustomCommandItem) = .empty,
    loaded_rules: std.ArrayList(RuleHookSummary) = .empty,
    ctx_telemetry: ContextTelemetry = .{},
    selected_provider_idx: usize = 0,
    active_provider_buf: [64]u8 = @splat(0),
    active_provider_len: usize = 0,
    selected_model_idx: usize = 0,
    active_model_buf: [128]u8 = @splat(0),
    active_model_len: usize = 0,
    prev_model_buf: [128]u8 = @splat(0),
    prev_model_len: usize = 0,
    prev_effort_idx: usize = 0,
    has_prev_model: bool = false,
    workspace_files_capped: bool = false,
    last_file_query_buf: [128]u8 = @splat(0),
    last_file_query_len: usize = 0,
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

    // OpenCode-style Timeline preferences + disk persistence (`timeline.json`)
    timeline_prefs: theme.TimelinePrefs = .{},
    timeline_prefs_gen: u64 = 0,
    timeline_prefs_dirty: bool = false,
    timeline_prefs_path_buf: [std.fs.max_path_bytes]u8 = @splat(0),
    timeline_prefs_path_len: usize = 0,
    frame_arena: ?std.heap.ArenaAllocator = null,
    cached_system_tokens: ?theme.ThemeTokens = null,
    cached_system_light: bool = false,
    cached_system_bg: ?[3]u8 = null,

    // Outbound JSON-RPC correlation IDs
    req_config_get: ?u64 = null,
    req_config_set: ?u64 = null,
    req_config_explain: ?u64 = null,
    req_provider_get: ?u64 = null,
    req_provider_list: ?u64 = null,
    req_provider_set: ?u64 = null,
    req_provider_select: ?u64 = null,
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
    req_session_new: ?u64 = null,
    req_session_resume: ?u64 = null,
    req_session_compact: ?u64 = null,
    req_session_turns: ?u64 = null,
    req_session_rewind: ?u64 = null,
    req_context_stats: ?u64 = null,
    req_outcome_reconcile: ?u64 = null,
    req_turn_send: ?u64 = null,

    pub fn init(no_color: bool) TuiAppState {
        const panel = DataPanelState.init();
        var s: TuiAppState = .{
            .no_color = no_color,
            .theme_mode = resolveTheme(panel.currentTheme(), no_color),
            .panel = panel,
        };
        s.setActiveProviderBuf("default");
        s.setActiveModelBuf(DefaultStrings.model);
        s.setBaseUrlBuf(DefaultStrings.base_url);
        s.refreshCapsSummary();
        s.refreshSystemTokensCache();
        return s;
    }

    pub fn deinit(self: *TuiAppState, alloc: std.mem.Allocator) void {
        self.flushTimelinePrefsToDisk(alloc);
        if (self.frame_arena) |*fa| {
            fa.deinit();
            self.frame_arena = null;
        }
        if (self.local_tz) |*tz| tz.deinit();
        self.clearPastes(alloc);
        self.pastes.deinit(alloc);
        self.paste_buf.deinit(alloc);
        self.chrome.deinit(alloc);
        if (self.pending_question) |*pq| pq.deinit(alloc);
        self.approval_preview.clear();
        self.clearSessions(alloc);
        self.sessions.deinit(alloc);
        self.clearCustomCommands(alloc);
        self.custom_commands.deinit(alloc);
        self.clearLoadedRules(alloc);
        self.loaded_rules.deinit(alloc);
        self.clearUnknownCalls(alloc);
        self.unknown_calls.deinit(alloc);
        self.clearRewindTurns(alloc);
        self.rewind_turns.deinit(alloc);
        self.clearJobs(alloc);
        self.jobs.deinit(alloc);
        self.fold_overrides.deinit(alloc);
        self.clearProviders(alloc);
        self.providers.deinit(alloc);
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
        self.path_exists_cache.deinit(alloc);
        self.md.deinit(alloc);
        self.composer.deinit(alloc);
    }

    pub fn clearJobs(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.jobs.items) |j| {
            alloc.free(j.label);
            alloc.free(j.command);
        }
        self.jobs.clearRetainingCapacity();
    }

    pub fn clearSessions(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.sessions.items) |s| {
            alloc.free(s.id);
            alloc.free(s.path);
            alloc.free(s.title);
        }
        self.sessions.clearRetainingCapacity();
    }

    pub fn clearRewindTurns(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.rewind_turns.items) |t| alloc.free(t.prompt);
        self.rewind_turns.clearRetainingCapacity();
    }

    pub fn clearUnknownCalls(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.unknown_calls.items) |cid| alloc.free(cid);
        self.unknown_calls.clearRetainingCapacity();
    }

    pub fn clearCustomCommands(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.custom_commands.items) |c| {
            alloc.free(c.name);
            alloc.free(c.description);
            alloc.free(c.template);
        }
        self.custom_commands.clearRetainingCapacity();
    }

    pub fn clearLoadedRules(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.loaded_rules.items) |r| {
            alloc.free(r.id);
            alloc.free(r.point);
            alloc.free(r.action);
            alloc.free(r.source);
        }
        self.loaded_rules.clearRetainingCapacity();
    }

    pub fn findCustomCommand(self: *const TuiAppState, name: []const u8) ?CustomCommandItem {
        for (self.custom_commands.items) |c| {
            if (std.mem.eql(u8, c.name, name)) return c;
        }
        return null;
    }

    pub fn savePrevModelForRollback(self: *TuiAppState) void {
        const cur = self.activeModel();
        const len = @min(cur.len, self.prev_model_buf.len);
        @memcpy(self.prev_model_buf[0..len], cur[0..len]);
        self.prev_model_len = len;
        self.prev_effort_idx = self.panel.field(.effort).selected_opt;
        self.has_prev_model = true;
    }

    pub fn rollbackPrevModel(self: *TuiAppState) void {
        if (!self.has_prev_model) return;
        self.setActiveModelBuf(self.prev_model_buf[0..self.prev_model_len]);
        const ef = self.panel.fieldPtr(.effort);
        ef.selected_opt = @min(self.prev_effort_idx, ef.options.len -| 1);
        self.syncSelectionToActiveModel();
        self.has_prev_model = false;
    }

    pub fn setLastFileQuery(self: *TuiAppState, q: []const u8) void {
        const n = @min(q.len, self.last_file_query_buf.len);
        @memcpy(self.last_file_query_buf[0..n], q[0..n]);
        self.last_file_query_len = n;
    }

    pub fn lastFileQuery(self: *const TuiAppState) []const u8 {
        return self.last_file_query_buf[0..self.last_file_query_len];
    }

    pub fn setWorkspaceAbs(self: *TuiAppState, path: []const u8) void {
        const clean = std.mem.trimEnd(u8, path, "/");
        const src = if (clean.len > 0) clean else if (path.len > 0) "/" else "";
        const n = @min(src.len, self.workspace_abs_buf.len);
        if (n != self.workspace_abs_len or !std.mem.eql(u8, self.workspace_abs_buf[0..self.workspace_abs_len], src[0..n])) {
            self.path_exists_cache.clear();
        }
        @memcpy(self.workspace_abs_buf[0..n], src[0..n]);
        self.workspace_abs_len = n;
    }

    pub fn workspaceAbs(self: *const TuiAppState) []const u8 {
        return self.workspace_abs_buf[0..self.workspace_abs_len];
    }

    pub fn setLastOpenedUri(self: *TuiAppState, uri: []const u8) void {
        const n = @min(uri.len, self.last_opened_uri_buf.len);
        @memcpy(self.last_opened_uri_buf[0..n], uri[0..n]);
        self.last_opened_uri_len = n;
    }

    pub fn lastOpenedUri(self: *const TuiAppState) []const u8 {
        return self.last_opened_uri_buf[0..self.last_opened_uri_len];
    }

    pub fn effectiveTurnFold(self: *const TuiAppState) TurnFoldMode {
        return self.turn_fold_override orelse if (self.view_mode == .verbose) .off else .auto;
    }

    pub fn clearFoldOverrides(self: *TuiAppState) void {
        if (self.fold_overrides.count() > 0) {
            self.fold_overrides.clearRetainingCapacity();
            self.fold_override_gen +%= 1;
        }
    }

    pub fn toggleFoldOverride(self: *TuiAppState, alloc: std.mem.Allocator, key: u64, current_folded: bool) !void {
        try self.fold_overrides.put(alloc, key, !current_folded);
        self.fold_override_gen +%= 1;
    }

    pub fn clearAtCandidates(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.at_candidates.items) |c| {
            alloc.free(c.name);
            if (c.description.len > 0) alloc.free(c.description);
        }
        self.at_candidates.clearRetainingCapacity();
        self.at_skill_count = 0;
    }

    pub fn replaceAtCandidatesByKind(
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
            self.at_skill_count = items.len;
        } else {
            for (kept.items) |it| try self.at_candidates.append(alloc, it);
            for (items) |it| try self.at_candidates.append(alloc, it);
            self.at_skill_count = kept.items.len;
        }
        kept.deinit(alloc);
    }

    pub fn clearPastes(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.pastes.items) |p| alloc.free(p);
        self.pastes.clearRetainingCapacity();
    }

    /// 展开标记后的草稿（trim 前）。owned_transfer: 调用方释放。
    pub fn expandedComposer(self: *const TuiAppState, alloc: std.mem.Allocator) ![]u8 {
        return comp.expandPasteMarkers(alloc, self.composer.items, @ptrCast(self.pastes.items));
    }

    pub fn initPersistentPrefs(self: *TuiAppState, l0: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map) void {
        var tl_buf: [std.fs.max_path_bytes]u8 = undefined;
        const tl_p: []const u8 = if (env_map.get("ZBIT_CONFIG_DIR")) |dir| blk: {
            if (dir.len == 0) break :blk "";
            const trimmed = std.mem.trimEnd(u8, dir, "/");
            const base = if (trimmed.len > 0) trimmed else "/";
            break :blk std.fmt.bufPrint(&tl_buf, "{s}/timeline.json", .{base}) catch "";
        } else if (env_map.get("HOME")) |home| blk: {
            if (home.len == 0) break :blk "";
            const trimmed = std.mem.trimEnd(u8, home, "/");
            const base = if (trimmed.len > 0) trimmed else "";
            break :blk std.fmt.bufPrint(&tl_buf, "{s}/.config/zbit/timeline.json", .{base}) catch "";
        } else "";
        if (tl_p.len == 0) return;
        self.setTimelinePrefsPath(tl_p);
        self.loadTimelinePrefsFromDisk(l0, io);
    }

    pub fn bumpTimelinePrefs(self: *TuiAppState) void {
        self.timeline_prefs_gen +%= 1;
        self.row_cache.invalidate();
    }

    pub fn setTimelinePrefsPath(self: *TuiAppState, path: []const u8) void {
        const len = @min(path.len, self.timeline_prefs_path_buf.len);
        @memcpy(self.timeline_prefs_path_buf[0..len], path[0..len]);
        self.timeline_prefs_path_len = len;
    }

    pub fn timelinePrefsPath(self: *const TuiAppState) []const u8 {
        return self.timeline_prefs_path_buf[0..self.timeline_prefs_path_len];
    }

    fn applyCatJson(dst: *theme.TimelineCategorySetting, obj: std.json.ObjectMap) void {
        if (obj.get("placement")) |pv| {
            if (pv == .string) {
                if (theme.TimelinePlacement.fromStr(pv.string)) |pl| {
                    dst.placement = pl;
                    if (pl != .hidden) dst.last_visible = pl;
                }
            }
        }
        if (obj.get("details")) |dv| {
            if (dv == .string) {
                if (theme.TimelineExpansion.fromStr(dv.string)) |ex| dst.details = ex;
            }
        }
    }

    pub fn loadTimelinePrefsFromDisk(self: *TuiAppState, l0: std.mem.Allocator, io: std.Io) void {
        const path = self.timelinePrefsPath();
        if (path.len == 0) return;
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, l0, .limited(64 * 1024)) catch return;
        defer l0.free(data);

        const parsed = std.json.parseFromSlice(std.json.Value, l0, data, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const root = parsed.value.object;

        if (root.get("detail")) |dv| {
            if (dv == .object) {
                const do = dv.object;
                if (do.get("shell")) |v| if (v == .object) applyCatJson(&self.timeline_prefs.detail.shell, v.object);
                if (do.get("edit")) |v| if (v == .object) applyCatJson(&self.timeline_prefs.detail.edit, v.object);
                if (do.get("thinking")) |v| if (v == .object) applyCatJson(&self.timeline_prefs.detail.thinking, v.object);
                if (do.get("tools")) |v| if (v == .object) applyCatJson(&self.timeline_prefs.detail.tools, v.object);
            }
        }
        if (root.get("width")) |wv| {
            if (wv == .string) {
                if (theme.TimelineWidth.fromStr(wv.string)) |tw| self.timeline_prefs.width = tw;
            }
        }
        if (root.get("fold_long_messages")) |v| if (v == .bool) {
            self.timeline_prefs.fold_long_messages = v.bool;
        };
        if (root.get("changed_files")) |v| if (v == .bool) {
            self.timeline_prefs.changed_files = v.bool;
        };
        if (root.get("wrap_code")) |v| if (v == .bool) {
            self.timeline_prefs.wrap_code = v.bool;
        };
        if (root.get("scroll_on_submit")) |v| if (v == .bool) {
            self.timeline_prefs.scroll_on_submit = v.bool;
        };
        self.bumpTimelinePrefs();
    }

    pub fn saveTimelinePrefsToDisk(self: *const TuiAppState, alloc: std.mem.Allocator, io: std.Io) void {
        const path = self.timelinePrefsPath();
        if (path.len == 0) return;
        const parent = std.fs.path.dirname(path) orelse ".";
        if (!std.mem.eql(u8, parent, ".")) {
            std.Io.Dir.cwd().createDirPath(io, parent) catch return;
        }
        var w: std.Io.Writer.Allocating = .init(alloc);
        defer w.deinit();
        const p = self.timeline_prefs;
        w.writer.print(
            \\{{"detail":{{"shell":{{"placement":"{s}","details":"{s}"}},"edit":{{"placement":"{s}","details":"{s}"}},"thinking":{{"placement":"{s}","details":"{s}"}},"tools":{{"placement":"{s}","details":"{s}"}}}},"width":"{s}","fold_long_messages":{},"changed_files":{},"wrap_code":{},"scroll_on_submit":{}}}
            \\
        , .{
            p.detail.shell.placement.toStr(),
            p.detail.shell.details.toStr(),
            p.detail.edit.placement.toStr(),
            p.detail.edit.details.toStr(),
            p.detail.thinking.placement.toStr(),
            p.detail.thinking.details.toStr(),
            p.detail.tools.placement.toStr(),
            p.detail.tools.details.toStr(),
            p.width.toStr(),
            p.fold_long_messages,
            p.changed_files,
            p.wrap_code,
            p.scroll_on_submit,
        }) catch return;

        var dir = std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return;
        defer dir.close(io);
        const base = std.fs.path.basename(path);
        var atomic = dir.createFileAtomic(io, base, .{ .make_path = true, .replace = true }) catch return;
        defer atomic.deinit(io);
        atomic.file.writeStreamingAll(io, w.written()) catch return;
        atomic.replace(io) catch return;
    }

    pub fn flushTimelinePrefsToDisk(self: *TuiAppState, alloc: std.mem.Allocator) void {
        if (!self.timeline_prefs_dirty) return;
        self.timeline_prefs_dirty = false;
        if (self.io_opt) |io| self.saveTimelinePrefsToDisk(alloc, io);
    }

    pub fn clearHistory(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.history.items) |h| alloc.free(h);
        self.history.clearRetainingCapacity();
        self.history_idx = null;
        self.history_draft.clearRetainingCapacity();
    }

    pub fn pushHistory(self: *TuiAppState, alloc: std.mem.Allocator, text: []const u8) !void {
        if (text.len == 0) return;
        if (self.history.items.len >= Layout.prompt_history_max) {
            const oldest = self.history.orderedRemove(0);
            alloc.free(oldest);
        }
        try self.history.append(alloc, try alloc.dupe(u8, text));
        self.history_idx = null;
    }

    pub fn clearProviders(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.providers.items) |p| {
            alloc.free(p.id);
            alloc.free(p.base_url);
        }
        self.providers.clearRetainingCapacity();
    }

    pub fn setActiveProviderBuf(self: *TuiAppState, id: []const u8) void {
        const len = @min(id.len, self.active_provider_buf.len);
        @memcpy(self.active_provider_buf[0..len], id[0..len]);
        self.active_provider_len = len;
    }

    pub fn activeProvider(self: *const TuiAppState) []const u8 {
        return if (self.active_provider_len > 0) self.active_provider_buf[0..self.active_provider_len] else "default";
    }

    pub fn syncSelectionToActiveProvider(self: *TuiAppState) void {
        const cur = self.activeProvider();
        for (self.providers.items, 0..) |p, idx| {
            if (std.mem.eql(u8, p.id, cur)) {
                self.selected_provider_idx = idx;
                return;
            }
        }
        self.selected_provider_idx = 0;
    }

    pub fn clearModels(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.models.items) |m| {
            alloc.free(m.id);
            alloc.free(m.provider_id);
        }
        self.models.clearRetainingCapacity();
    }

    pub fn setActiveModelBuf(self: *TuiAppState, id: []const u8) void {
        const len = @min(id.len, self.active_model_buf.len);
        @memcpy(self.active_model_buf[0..len], id[0..len]);
        self.active_model_len = len;
    }

    pub fn activeModel(self: *const TuiAppState) []const u8 {
        return if (self.active_model_len > 0) self.active_model_buf[0..self.active_model_len] else self.panel.currentModel();
    }

    pub fn setBaseUrlBuf(self: *TuiAppState, url: []const u8) void {
        const len = @min(url.len, self.base_url_buf.len);
        @memcpy(self.base_url_buf[0..len], url[0..len]);
        self.base_url_len = len;
    }

    pub fn activeBaseUrl(self: *const TuiAppState) []const u8 {
        return if (self.base_url_len > 0) self.base_url_buf[0..self.base_url_len] else DefaultStrings.base_url;
    }

    pub fn activeEffortStr(self: *const TuiAppState) []const u8 {
        if (!self.active_supports_reasoning) return "off";
        return self.panel.currentEffort();
    }

    pub fn refreshCapsSummary(self: *TuiAppState) void {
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

    pub fn capsSummary(self: *const TuiAppState) []const u8 {
        return self.caps_buf[0..self.caps_len];
    }

    pub fn setEffortIdxByStr(self: *TuiAppState, eff: []const u8) void {
        const ef = self.panel.fieldPtr(.effort);
        for (ef.options, 0..) |opt, idx| {
            if (std.mem.eql(u8, opt, eff)) {
                ef.selected_opt = idx;
                return;
            }
        }
    }

    pub fn syncSelectionToActiveModel(self: *TuiAppState) void {
        const cur = self.activeModel();
        const cur_prov = self.activeProvider();
        var fallback_idx: ?usize = null;
        for (self.models.items, 0..) |m, idx| {
            if (std.mem.eql(u8, m.id, cur)) {
                if (m.provider_id.len == 0 or std.mem.eql(u8, m.provider_id, cur_prov)) {
                    self.selected_model_idx = idx;
                    self.active_context_window = m.context_window;
                    self.active_max_output_tokens = m.max_output_tokens;
                    self.active_supports_vision = m.supports_vision;
                    self.active_supports_reasoning = m.supports_reasoning;
                    if (!m.supports_reasoning) self.setEffortIdxByStr("off");
                    self.refreshCapsSummary();
                    return;
                }
                if (fallback_idx == null) fallback_idx = idx;
            }
        }
        if (fallback_idx) |idx| {
            const m = self.models.items[idx];
            self.selected_model_idx = idx;
            self.active_context_window = m.context_window;
            self.active_max_output_tokens = m.max_output_tokens;
            self.active_supports_vision = m.supports_vision;
            self.active_supports_reasoning = m.supports_reasoning;
            if (!m.supports_reasoning) self.setEffortIdxByStr("off");
            self.refreshCapsSummary();
            return;
        }
        self.selected_model_idx = 0;
        self.refreshCapsSummary();
    }

    pub fn refreshSystemTokensCache(self: *TuiAppState) void {
        self.cached_system_light = self.chrome.system_light;
        self.cached_system_bg = self.chrome.system_bg;
        self.cached_system_tokens = theme.systemTokens(self.chrome.system_light, self.chrome.system_bg);
    }

    pub fn systemPalette(self: *const TuiAppState) theme.ThemeTokens {
        if (self.cached_system_tokens) |tok| {
            if (self.cached_system_light == self.chrome.system_light and
                std.meta.eql(self.cached_system_bg, self.chrome.system_bg))
            {
                return tok;
            }
        }
        return theme.systemTokens(self.chrome.system_light, self.chrome.system_bg);
    }

    /// Active palette: `system` is resolved from the OSC 11 probe, other modes are static.
    pub fn tokens(self: *const TuiAppState) theme.ThemeTokens {
        if (self.theme_mode == .system) return self.systemPalette();
        return theme.themeTokens(self.theme_mode);
    }

    /// Begins or updates a live theme preview in `Ctrl+P` without persisting to config.
    pub fn previewThemeOption(self: *TuiAppState, opt_idx: usize) void {
        const tf = self.panel.fieldPtr(.theme);
        if (tf.options.len == 0) return;
        if (self.theme_preview_orig_opt == null) {
            self.theme_preview_orig_opt = tf.selected_opt;
        }
        tf.selected_opt = @min(opt_idx, tf.options.len - 1);
        syncLocalStateFromPanelField(self, .theme);
    }

    /// Reverts an active live theme preview back to the original option index.
    pub fn revertThemePreview(self: *TuiAppState) void {
        const orig = self.theme_preview_orig_opt orelse return;
        self.theme_preview_orig_opt = null;
        const tf = self.panel.fieldPtr(.theme);
        if (tf.options.len == 0) return;
        tf.selected_opt = @min(orig, tf.options.len - 1);
        syncLocalStateFromPanelField(self, .theme);
    }

    pub fn previewEffortOption(self: *TuiAppState, opt_idx: usize) void {
        const ef = self.panel.fieldPtr(.effort);
        if (ef.options.len == 0) return;
        if (self.effort_preview_orig_opt == null) {
            self.effort_preview_orig_opt = ef.selected_opt;
        }
        ef.selected_opt = @min(opt_idx, ef.options.len - 1);
    }

    pub fn revertEffortPreview(self: *TuiAppState) void {
        const orig = self.effort_preview_orig_opt orelse return;
        self.effort_preview_orig_opt = null;
        const ef = self.panel.fieldPtr(.effort);
        if (ef.options.len == 0) return;
        ef.selected_opt = @min(orig, ef.options.len - 1);
    }

    pub fn previewPermOption(self: *TuiAppState, opt_idx: usize) void {
        const pf = self.panel.fieldPtr(.permission_mode);
        if (pf.options.len == 0) return;
        if (self.perm_preview_orig_opt == null) {
            self.perm_preview_orig_opt = pf.selected_opt;
        }
        pf.selected_opt = @min(opt_idx, pf.options.len - 1);
    }

    pub fn revertPermPreview(self: *TuiAppState) void {
        const orig = self.perm_preview_orig_opt orelse return;
        self.perm_preview_orig_opt = null;
        const pf = self.panel.fieldPtr(.permission_mode);
        if (pf.options.len == 0) return;
        pf.selected_opt = @min(orig, pf.options.len - 1);
    }

    pub fn previewViewOption(self: *TuiAppState, opt_idx: usize) void {
        const vf = self.panel.fieldPtr(.view);
        if (vf.options.len == 0) return;
        if (self.view_preview_orig_opt == null) {
            self.view_preview_orig_opt = vf.selected_opt;
        }
        vf.selected_opt = @min(opt_idx, vf.options.len - 1);
        syncLocalStateFromPanelField(self, .view);
    }

    pub fn revertViewPreview(self: *TuiAppState) void {
        const orig = self.view_preview_orig_opt orelse return;
        self.view_preview_orig_opt = null;
        const vf = self.panel.fieldPtr(.view);
        if (vf.options.len == 0) return;
        vf.selected_opt = @min(orig, vf.options.len - 1);
        syncLocalStateFromPanelField(self, .view);
    }

    pub fn hasAnySlashArgPreview(self: *const TuiAppState) bool {
        return self.theme_preview_orig_opt != null or
            self.effort_preview_orig_opt != null or
            self.perm_preview_orig_opt != null;
    }

    pub fn revertSlashArgPreviews(self: *TuiAppState) void {
        self.revertThemePreview();
        self.revertEffortPreview();
        self.revertPermPreview();
    }

    pub fn commitSlashArgPreviews(self: *TuiAppState) void {
        self.theme_preview_orig_opt = null;
        self.effort_preview_orig_opt = null;
        self.perm_preview_orig_opt = null;
    }

    pub fn revertAllPreviews(self: *TuiAppState) void {
        self.revertSlashArgPreviews();
        self.revertViewPreview();
    }

    pub fn setNotice(self: *TuiAppState, msg: []const u8) void {
        const len = @min(msg.len, self.notice_buf.len);
        @memcpy(self.notice_buf[0..len], msg[0..len]);
        self.notice_len = len;
        self.notice_set_ms = if (self.io_opt) |io| nowTuiMs(io) else 0;
    }

    /// Clears the notice only if it still shows `msg` (e.g. a stale "press again" prompt).
    pub fn clearNoticeIf(self: *TuiAppState, msg: []const u8) void {
        if (std.mem.eql(u8, self.notice(), msg)) self.notice_len = 0;
    }

    /// Fresh notices (just set, or an armed Ctrl+C / Esc confirmation) may displace status telemetry.
    pub fn noticeIsFresh(self: *const TuiAppState) bool {
        if (self.ctrl_c_armed or self.esc_count > 0) return true;
        const io = self.io_opt orelse return true;
        if (self.notice_set_ms == 0) return true;
        return (nowTuiMs(io) - self.notice_set_ms) < Layout.notice_fresh_ms;
    }

    pub fn notice(self: *const TuiAppState) []const u8 {
        return self.notice_buf[0..self.notice_len];
    }

    pub fn setWorkspaceName(self: *TuiAppState, name: []const u8) void {
        const clean = std.mem.trim(u8, name, " \t\r\n");
        const n = @min(clean.len, self.workspace_name_buf.len);
        @memcpy(self.workspace_name_buf[0..n], clean[0..n]);
        self.workspace_name_len = n;
    }

    pub fn workspaceName(self: *const TuiAppState) []const u8 {
        return if (self.workspace_name_len > 0) self.workspace_name_buf[0..self.workspace_name_len] else "workspace";
    }
};

pub const CONFIG_SOURCE_LITERALS = std.StaticStringMap([]const u8).initComptime(.{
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

pub fn setFieldOptionByStr(field: *ConfigField, val: []const u8) void {
    for (field.options, 0..) |opt, idx| {
        if (std.mem.eql(u8, opt, val)) {
            field.selected_opt = idx;
            return;
        }
    }
}

pub fn syncViewSubModes(state: *TuiAppState, vm: ViewMode) void {
    state.view_mode = vm;
    state.details_expanded = false;
    state.turn_fold_override = null;
    state.clearFoldOverrides();
    state.timeline_prefs.detail = theme.TimelineDetail.fromViewMode(vm);
    state.bumpTimelinePrefs();
}

pub fn syncLocalStateFromPanelField(state: *TuiAppState, fid: ConfigFieldId) void {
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
        .mouse => {
            const mv = state.panel.field(.mouse).value();
            state.mouse_enabled = !(std.mem.eql(u8, mv, "false") or std.mem.eql(u8, mv, "off"));
        },
        .running_queue_mode => {
            const qm = state.panel.field(.running_queue_mode).value();
            state.queue.default_mode = if (std.mem.eql(u8, qm, "steer")) .steer else .follow_up;
        },
        .notify => {
            if (chrome_data.NotifyMode.fromStr(state.panel.field(.notify).value())) |nm| state.chrome.notify_mode = nm;
        },
        else => {},
    }
}

pub fn parseCanonicalPermStr(raw: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, raw, "ask")) return "ask";
    if (std.mem.eql(u8, raw, "auto")) return "auto";
    if (std.mem.eql(u8, raw, "full-access") or std.mem.eql(u8, raw, "full_access")) return "full-access";
    return null;
}

pub fn isSlashPopupOpen(state: *const TuiAppState) bool {
    if (state.panel.open or state.pending_approval != null or state.pending_question != null or state.rewind_panel_open or state.queue.focused or state.slash_popup_dismissed) return false;
    if (state.composer.items.len == 0 or state.composer.items[0] != '/') return false;
    return std.mem.indexOfScalar(u8, state.composer.items, ' ') == null;
}

pub fn isSlashArgPopupOpen(state: *const TuiAppState) bool {
    if (state.panel.open or state.pending_approval != null or state.pending_question != null or state.rewind_panel_open or state.queue.focused or state.slash_arg_dismissed) return false;
    return findActiveSlashArgContext(state.composer.items) != null;
}

pub fn isAtPopupOpen(state: *const TuiAppState) bool {
    if (state.panel.open or state.pending_approval != null or state.pending_question != null or state.rewind_panel_open or state.queue.focused or state.at_popup_dismissed) return false;
    if (isSlashPopupOpen(state)) return false;
    const q = findActiveAtQuery(state.composer.items, state.cursor) orelse return false;
    if (state.at_candidates.items.len == 0) return false;
    var tmp: [1]usize = undefined;
    return filterAtCandidates(state.at_candidates.items, q.query, &tmp) > 0;
}

pub fn filterCustomCommandIndices(cmds: []const CustomCommandItem, prefix_query: []const u8, out: []usize) usize {
    const q = std.mem.trimStart(u8, prefix_query, "/");
    var n: usize = 0;
    for (cmds, 0..) |c, idx| {
        if (n >= out.len) break;
        if (q.len == 0 or std.mem.indexOf(u8, c.name, q) != null) {
            out[n] = idx;
            n += 1;
        }
    }
    return n;
}

pub fn collectSlashArgOptions(
    alloc: std.mem.Allocator,
    state: *const TuiAppState,
    ctx: SlashArgContext,
) ![]const SlashArgOption {
    var out: std.ArrayList(SlashArgOption) = .empty;
    switch (ctx.cmd_id) {
        .provider => {
            for (state.providers.items) |p| {
                if (ctx.query.len > 0 and
                    std.mem.indexOf(u8, p.id, ctx.query) == null and
                    std.mem.indexOf(u8, p.base_url, ctx.query) == null)
                {
                    continue;
                }
                const meta = try alloc.print("{s} · {s}", .{
                    if (p.has_api_key) "key" else "no-key",
                    p.base_url,
                });
                try out.append(alloc, .{
                    .value = p.id,
                    .label = p.id,
                    .detail = p.base_url,
                    .right_meta = meta,
                    .is_active = std.mem.eql(u8, p.id, state.activeProvider()),
                });
            }
        },
        .model => {
            if (state.models.items.len > 0) {
                const act_prov = state.activeProvider();
                for (state.models.items) |m| {
                    const has_prov = m.provider_id.len > 0;
                    const qual = if (has_prov)
                        try alloc.print("{s}/{s}", .{ m.provider_id, m.id })
                    else
                        m.id;
                    if (ctx.query.len > 0 and
                        std.mem.indexOf(u8, m.id, ctx.query) == null and
                        std.mem.indexOf(u8, m.provider_id, ctx.query) == null and
                        std.mem.indexOf(u8, qual, ctx.query) == null)
                    {
                        continue;
                    }
                    const detail = try alloc.print("ctx {d}k · out {d}k", .{ m.context_window / 1000, m.max_output_tokens / 1000 });
                    const meta = if (has_prov)
                        try alloc.print("{s} · {d}k/{d}k", .{ m.provider_id, m.context_window / 1000, m.max_output_tokens / 1000 })
                    else
                        "";
                    try out.append(alloc, .{
                        .value = qual,
                        .label = m.id,
                        .detail = detail,
                        .right_meta = meta,
                        .is_active = std.mem.eql(u8, m.id, state.activeModel()) and (!has_prov or std.mem.eql(u8, m.provider_id, act_prov)),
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
            const ef = state.panel.field(.effort);
            const cur = if (!state.active_supports_reasoning)
                "off"
            else if (state.effort_preview_orig_opt) |oi|
                ef.options[@min(oi, ef.options.len -| 1)]
            else
                state.activeEffortStr();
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
            const pf = state.panel.field(.permission_mode);
            const cur = if (state.perm_preview_orig_opt) |oi|
                pf.options[@min(oi, pf.options.len -| 1)]
            else
                state.panel.currentPerm();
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
            const tf = state.panel.field(.theme);
            const cur = if (state.theme_preview_orig_opt) |oi|
                tf.options[@min(oi, tf.options.len -| 1)]
            else
                @tagName(state.panel.currentTheme());
            const themes = [_]struct { name: []const u8, desc: []const u8 }{
                .{ .name = "system", .desc = "Follow terminal background via OSC 11 (default)" },
                .{ .name = "dark", .desc = "Warm Obsidian (#141312) · terracotta & slate" },
                .{ .name = "light", .desc = "Alabaster Ink (#F5F2EB) · warm paper & cobalt" },
                .{ .name = "tokyonight", .desc = "Tokyo Night Storm (#1A1B26) indigo & cyan" },
                .{ .name = "catppuccin", .desc = "Catppuccin Mocha (#1E1E2E) mauve & sky" },
                .{ .name = "gruvbox", .desc = "Gruvbox Dark (#1D2021) warm retro contrast" },
                .{ .name = "nord", .desc = "Nord Polar Night (#2E3440) frost & aurora" },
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
                const detail_dup = if (s.turns == 0)
                    try alloc.dupe(u8, "rewound (0 active)")
                else
                    try alloc.print("{d} turns", .{s.turns});
                try out.append(alloc, .{
                    .value = s.id,
                    .label = s.title,
                    .detail = detail_dup,
                    .right_meta = ts_dup,
                    .is_active = s.is_current,
                });
            }
        },
        else => {},
    }
    return out.items;
}

pub fn flushStreamPacer(l0: std.mem.Allocator, state: *TuiAppState) !void {
    if (!state.pacer.hasPending()) return;
    try state.pacer.flushAll(l0, &state.md);
    state.paced_dirty = false;
    state.ticker_active.store(state.shimmer_active.load(.acquire), .release);
}

pub fn updateLiveStreamTps(state: *TuiAppState, delta_len: usize) void {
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

/// A5: 括号粘贴期间把按键还原为文本累积到 paste_buf（Enter→换行，Tab→制表，其余控制键忽略）。
pub fn accumulatePasteKey(l0: std.mem.Allocator, state: *TuiAppState, key: vaxis.Key) !void {
    if (key.codepoint == vaxis.Key.enter or key.codepoint == '\r' or key.codepoint == '\n') {
        try state.paste_buf.append(l0, '\n');
    } else if (key.codepoint == vaxis.Key.tab) {
        try state.paste_buf.append(l0, '\t');
    } else if (key.text) |txt| {
        try state.paste_buf.appendSlice(l0, txt);
    } else if (!key.mods.ctrl and !key.mods.alt and theme.isPrintableUnicodeScalar(key.codepoint)) {
        var u8_buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(key.codepoint, &u8_buf) catch 0;
        try state.paste_buf.appendSlice(l0, u8_buf[0..n]);
    }
}

/// A5: 粘贴事件入口。大粘贴登记并插入原子标记，小粘贴保留换行。
/// 面板/弹窗打开时退回旧的单行清洗路径。raw_txt 为 borrowed_in_cb。
pub fn insertPastedText(l0: std.mem.Allocator, state: *TuiAppState, raw_txt: []const u8) !void {
    if (state.pending_question != null or state.pending_approval != null or state.panel.open or
        state.queue.focused or state.rewind_panel_open)
    {
        return insertSanitizedText(l0, state, raw_txt);
    }
    const norm = try comp.normalizePasteText(l0, raw_txt);
    defer l0.free(norm);
    if (norm.len == 0) return;
    if (state.composer.items.len == 0) state.clearPastes(l0);
    if (comp.pasteIsLarge(norm)) {
        const owned = try l0.dupe(u8, norm);
        errdefer l0.free(owned);
        try state.pastes.append(l0, owned);
        var mb: [48]u8 = undefined;
        const marker = comp.formatPasteMarker(&mb, state.pastes.items.len, norm);
        try state.composer.insertSlice(l0, state.cursor, marker);
        state.cursor += marker.len;
    } else {
        try state.composer.insertSlice(l0, state.cursor, norm);
        state.cursor += norm.len;
    }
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

pub fn insertSanitizedText(l0: std.mem.Allocator, state: *TuiAppState, raw_txt: []const u8) !void {
    if (state.pending_question) |*pq| {
        if (pq.other_active) {
            for (raw_txt) |b| {
                const ch: u8 = if (b == '\r' or b == '\n' or b == '\t') ' ' else if (b < 0x20 or b == 0x7F) continue else b;
                if (pq.other_len >= pq.other_buf.len) break;
                pq.other_buf[pq.other_len] = ch;
                pq.other_len += 1;
            }
        }
        return;
    }
    if (state.pending_approval) |*ap| {
        if (ap.deny_note_active) {
            for (raw_txt) |b| {
                const ch: u8 = if (b == '\r' or b == '\n' or b == '\t') ' ' else if (b < 0x20 or b == 0x7F) continue else b;
                if (ap.deny_note_len >= ap.deny_note_buf.len) break;
                ap.deny_note_buf[ap.deny_note_len] = ch;
                ap.deny_note_len += 1;
            }
        }
        return;
    }
    if (state.panel.open and state.panel.tab == .config and state.inline_edit_active) {
        for (raw_txt) |b| {
            if (b < 0x20 or b == 0x7F) continue;
            try state.inline_edit_buf.append(l0, b);
        }
        return;
    }
    if (state.panel.open or state.queue.focused or state.rewind_panel_open) return;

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

pub fn parsePosixTzFixedOffsetSec(spec_raw: []const u8) ?i32 {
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

pub fn parseTzFileAlloc(l0: std.mem.Allocator, io: std.Io, path: []const u8) ?std.Tz {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var rbuf: [4096]u8 = undefined;
    var r = f.reader(io, &rbuf);
    return std.Tz.parse(l0, &r.interface) catch null;
}

pub fn loadLocalTimezone(l0: std.mem.Allocator, io: std.Io, env_map: *const std.process.Environ.Map, state: *TuiAppState) void {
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

pub fn resolveTzOffsetSeconds(tz_opt: ?*const std.Tz, fixed_offset: ?i32, epoch_sec: i64) i64 {
    if (tz_opt) |tz| {
        const trans = tz.transitions;
        if (trans.len > 0 and trans[0].ts <= epoch_sec) {
            var lo: usize = 0;
            var hi: usize = trans.len;
            while (lo + 1 < hi) {
                const mid = lo + (hi - lo) / 2;
                if (trans[mid].ts <= epoch_sec) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
            return trans[lo].timetype.offset;
        }
        if (tz.timetypes.len > 0) return tz.timetypes[0].offset;
    }
    if (fixed_offset) |off| return off;
    return 0;
}

pub fn formatEpochLocal(buf: []u8, epoch_sec: i64, tz_opt: ?*const std.Tz, fixed_offset: ?i32) []const u8 {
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

pub fn openUriWithSystemDefault(l0: std.mem.Allocator, state: *TuiAppState, uri: []const u8) void {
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

pub fn hitForMousePos(state: *const TuiAppState, row_in: i16, col_in: i16) ?*const VisibleRowHit {
    if (row_in < 0 or col_in < 0) return null;
    const row: u16 = @intCast(row_in);
    const col: u16 = @intCast(col_in);
    if (state.panel.open or state.pending_approval != null or state.pending_question != null or state.rewind_panel_open) return null;
    if (col >= state.visible_body_x1) return null;
    if (row < state.visible_hit_top_y) return null;
    const rel = row - state.visible_hit_top_y;
    if (rel >= state.visible_hit_rows or rel >= state.visible_hits.len) return null;
    return &state.visible_hits[rel];
}
