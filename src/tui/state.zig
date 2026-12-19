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
    user_padding,
    user_message,
    activity_summary,
    thinking_header,
    thinking_line,
    tool_header,
    tool_output,
    subagent_card,
    subagent_detail,
    diff_row,
    turn_files,
    turn_progress,
    turn_tools,
    turn_meta,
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
    truncated: bool = false,

    pub fn uriSlice(self: *const LinkHit) []const u8 {
        return self.uri_buf[0..self.uri_len];
    }
};

pub const VisibleRowHit = struct {
    fold_key: ?u64 = null,
    source_id: u64 = 0,
    no_focus: bool = false,
    fold_is_folded: bool = false,
    review_turn: ?usize = null,
    link_count: u8 = 0,
    links: [4]LinkHit = @splat(.{}),

    pub fn clear(self: *VisibleRowHit) void {
        self.fold_key = null;
        self.source_id = 0;
        self.no_focus = false;
        self.fold_is_folded = false;
        self.review_turn = null;
        self.link_count = 0;
    }

    pub fn addLink(self: *VisibleRowHit, col_start: u16, col_end: u16, uri: []const u8) void {
        if (uri.len == 0 or col_end <= col_start or self.link_count >= self.links.len) return;
        var slot = &self.links[self.link_count];
        slot.col_start = col_start;
        slot.col_end = col_end;
        if (uri.len > slot.uri_buf.len) {
            slot.uri_len = 0;
            slot.truncated = true;
        } else {
            @memcpy(slot.uri_buf[0..uri.len], uri);
            slot.uri_len = uri.len;
            slot.truncated = false;
        }
        self.link_count += 1;
    }

    pub fn linkHitAt(self: *const VisibleRowHit, col: u16) ?*const LinkHit {
        var i: usize = 0;
        while (i < self.link_count) : (i += 1) {
            const lk = &self.links[i];
            if (col >= lk.col_start and col < lk.col_end) {
                return lk;
            }
        }
        return null;
    }

    pub fn linkAt(self: *const VisibleRowHit, col: u16) ?[]const u8 {
        const lk = self.linkHitAt(col) orelse return null;
        if (lk.truncated) return null;
        return lk.uriSlice();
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
    confirm_chat,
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

pub const SubagentStatus = chrome_data.SubagentStatus;

/// Structured subagent card metadata (slices arena-owned, immutable_shared once built).
pub const SubagentRowMeta = struct {
    session_id: []const u8 = "",
    role: []const u8 = "",
    objective: []const u8 = "",
    summary: []const u8 = "",
    isolation: []const u8 = "",
    status: SubagentStatus = .running,
    steps: u32 = 0,
    tokens: u64 = 0,
    elapsed_ms: u64 = 0,
    background: bool = false,
};

/// Owned subagent metadata stored on `TuiAppState.subagents`; fields are `copied_by_callee` and freed in `deinit`.
pub const SubagentInfo = struct {
    session_id: []u8,
    parent_session_id: []u8,
    role: []u8,
    objective: []u8,
    isolation: []u8,
    call_id: []u8,
    summary: []u8,
    status: SubagentStatus = .running,
    queued_followup_pending: bool = false,
    background: bool = false,
    steps: u32 = 0,
    tokens: u64 = 0,
    elapsed_ms: u64 = 0,
    turn_num: usize = 0,
    started_ms: i64 = 0,
    updated_ms: i64 = 0,

    pub fn deinit(self: *SubagentInfo, alloc: std.mem.Allocator) void {
        alloc.free(self.session_id);
        alloc.free(self.parent_session_id);
        alloc.free(self.role);
        alloc.free(self.objective);
        alloc.free(self.isolation);
        alloc.free(self.call_id);
        alloc.free(self.summary);
    }
};

/// Isolated read-only transcript inspection state for a child subagent; inline buffers are stack-owned and `md` is freed in `deinit`.
pub const ChildTranscriptView = struct {
    active: bool = false,
    loading: bool = false,
    session_id_buf: [128]u8 = @splat(0),
    session_id_len: usize = 0,
    role_buf: [64]u8 = @splat(0),
    role_len: usize = 0,
    objective_buf: [256]u8 = @splat(0),
    objective_len: usize = 0,
    summary_buf: [256]u8 = @splat(0),
    summary_len: usize = 0,
    err_buf: [160]u8 = @splat(0),
    err_len: usize = 0,
    status: SubagentStatus = .running,
    md: MarkdownStreamState = .init(),
    row_cache: VisualRowCache = .{},
    timeline_vp: ListViewport = .{},
    auto_scroll: bool = true,
    scroll_anchor: ?ScrollAnchor = null,
    req_id: ?u64 = null,
    refresh_on_completion: bool = false,
    saw_completion_while_loading: bool = false,
    replaying_pending: bool = false,
    pending_stream_events: std.ArrayList([]u8) = .empty,

    pub fn sessionId(self: *const ChildTranscriptView) []const u8 {
        return self.session_id_buf[0..self.session_id_len];
    }

    pub fn role(self: *const ChildTranscriptView) []const u8 {
        return self.role_buf[0..self.role_len];
    }

    pub fn objective(self: *const ChildTranscriptView) []const u8 {
        return self.objective_buf[0..self.objective_len];
    }

    pub fn summary(self: *const ChildTranscriptView) []const u8 {
        return self.summary_buf[0..self.summary_len];
    }

    pub fn errMsg(self: *const ChildTranscriptView) []const u8 {
        return self.err_buf[0..self.err_len];
    }

    pub fn setErrMsg(self: *ChildTranscriptView, msg: []const u8) void {
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.err_len = n;
    }

    pub fn clearPendingStreamEvents(self: *ChildTranscriptView, alloc: std.mem.Allocator) void {
        for (self.pending_stream_events.items) |ev| alloc.free(ev);
        self.pending_stream_events.deinit(alloc);
        self.pending_stream_events = .empty;
    }

    pub fn pendingStreamBytes(self: *const ChildTranscriptView) usize {
        var total: usize = self.pending_stream_events.capacity * @sizeOf([]u8);
        for (self.pending_stream_events.items) |ev| total += ev.len;
        return total;
    }

    pub fn recordPendingStreamEvent(self: *ChildTranscriptView, alloc: std.mem.Allocator, raw_json: []const u8) !void {
        if (self.pending_stream_events.items.len >= 512) return;
        const copy = try alloc.dupe(u8, raw_json);
        errdefer alloc.free(copy);
        try self.pending_stream_events.append(alloc, copy);
    }

    pub fn deinit(self: *ChildTranscriptView, alloc: std.mem.Allocator) void {
        self.clearPendingStreamEvents(alloc);
        self.md.deinit(alloc);
        self.row_cache.deinit();
        self.* = .{};
    }
};

pub const FoldRail = enum(u8) {
    none,
    top,
    middle,
    bottom,
    footer,
};

pub const WorkspaceFilesState = enum(u8) {
    unloaded,
    loading,
    loaded,
    failed,
};

pub const VisualRow = struct {
    vkind: VisualRowKind,
    turn_num: usize = 0,
    turn_id: u64 = 0,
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
    /// Structured tool header data or the aggregate +/- counts of a changed-files row.
    tool_meta: ?ToolRowMeta = null,
    /// Index in this transcript, never a pointer into the growable line buffer.
    /// The running tool or the last visible step in the current activity group.
    progress_line: ?usize = null,
    subagent_meta: ?SubagentRowMeta = null,
    has_review_diff: bool = false,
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
    /// Stable source line/block identifier and byte/line offset for ScrollAnchor.
    source_id: u64 = 0,
    source_offset: usize = 0,
};

pub const FocusableItem = struct {
    key: u64,
    /// Visual row offset within its owning segment (`prefix_rows` or `rows`).
    row: usize,
    folded: bool,
};

pub const TurnVisualMeta = struct {
    first_row: usize = 0,
    has_rows: bool = false,
    turn_id: u64 = 0,
    prompt_snippet: []const u8 = "",
};

pub const ScrollAnchor = struct {
    turn_id: u64 = 0,
    block_id: u64 = 0,
    source_offset: usize = 0,
    screen_row: u16 = 0,
};

pub const GlobalDetailFold = enum(u8) {
    inherit,
    collapsed,
    expanded,
};

pub const ScreenRect = struct {
    x0: u16 = 0,
    y0: u16 = 0,
    x1: u16 = 0,
    y1: u16 = 0,
    active: bool = false,

    pub fn contains(self: ScreenRect, col: u16, row: u16) bool {
        return self.active and col >= self.x0 and col < self.x1 and row >= self.y0 and row < self.y1;
    }
};

// Mouse controls are recorded while rendering, in terminal cells. They expire
// on the next frame and dispatch through the same modal handlers as the keys.
pub const PanelHit = struct {
    rect: ScreenRect = .{},
    key: u21,
    index: ?usize = null,
    kind: enum { timeline, picker, connection, rewind, question, approval, review, reconcile },
    request: ?u64 = null,
};

pub const ModalSubmitState = enum(u8) {
    pending,
    submitting,
    resolved,
    failed,
};

pub const PendingConfigTx = struct {
    req_id: u64,
    prev_opt: usize,
    new_opt: usize,
};

pub const ModelProviderSnapshot = struct {
    provider_buf: [64]u8 = @splat(0),
    provider_len: usize = 0,
    selected_provider_idx: usize = 0,
    model_buf: [512]u8 = @splat(0),
    model_len: usize = 0,
    model_spec_buf: [512]u8 = @splat(0),
    model_spec_len: usize = 0,
    selected_model_idx: usize = 0,
    base_url_buf: [256]u8 = @splat(0),
    base_url_len: usize = 0,
    has_api_key: bool = false,
    context_window: u32 = Telemetry.default_context_window,
    max_output_tokens: u32 = Telemetry.default_max_output_tokens,
    supports_vision: bool = true,
    supports_reasoning: bool = true,
    effort_idx: usize = 0,
    valid: bool = false,
};

// Ctrl+O temporarily replaces the activity view. Keep the user's original
// per-item choices intact, including across a cancelled view preview.
const FoldOverride = struct {
    base: ?bool = null,
    temporary: ?bool = null,
};

pub const ViewPreviewSnapshot = struct {
    selected_opt: usize,
    view_mode: ViewMode,
    global_detail_fold: GlobalDetailFold,
    details_expanded: bool,
    timeline_detail: theme.TimelineDetail,
    fold_overrides: std.AutoHashMapUnmanaged(u64, FoldOverride) = .empty,

    pub fn deinit(self: *ViewPreviewSnapshot, alloc: std.mem.Allocator) void {
        self.fold_overrides.deinit(alloc);
    }
};

pub const VisualRowCacheKey = struct {
    committed_generation: u64 = std.math.maxInt(u64),
    card_w: u16 = 0,
    body_text_w: usize = 0,
    view_mode: ViewMode = .compact,
    details_expanded: bool = false,
    global_detail_fold: GlobalDetailFold = .inherit,
    fold_override_gen: u64 = 0,
    timeline_prefs_gen: u64 = 0,
    path_generation: u64 = 0,
    subagents_gen: u64 = 0,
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
            a.global_detail_fold == b.global_detail_fold and
            a.fold_override_gen == b.fold_override_gen and
            a.timeline_prefs_gen == b.timeline_prefs_gen and
            a.path_generation == b.path_generation and
            a.subagents_gen == b.subagents_gen and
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
    global_detail_fold: GlobalDetailFold = .inherit,
    fold_override_gen: u64 = 0,
    timeline_prefs_gen: u64 = 0,
    path_generation: u64 = 0,
    subagents_gen: u64 = 0,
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
            a.global_detail_fold == b.global_detail_fold and
            a.fold_override_gen == b.fold_override_gen and
            a.timeline_prefs_gen == b.timeline_prefs_gen and
            a.path_generation == b.path_generation and
            a.subagents_gen == b.subagents_gen;
    }
};

/// Validity key of the closed ("stable") prefix of the active turn's rows. Reuses the prefix key fields
/// (widths, view/fold generations, `prefix_end_li` = the active turn's first line) and adds the line-edit
/// generation: any in-place edit of committed lines or segments invalidates it, plain appends do not.
pub const StableRowCacheKey = struct {
    base: PrefixRowCacheKey = .{},
    edit_generation: u64 = 0,
    is_running: bool = false,
    /// Rows ahead of the stable segment; row indices and the turn's `first_row` are relative to it.
    prefix_len: usize = 0,

    pub fn matches(a: StableRowCacheKey, b: StableRowCacheKey) bool {
        return a.base.matches(b.base) and a.edit_generation == b.edit_generation and a.is_running == b.is_running and
            a.prefix_len == b.prefix_len;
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

// Borrowed from the current turn's arena, never the short-lived tail arena.
pub const TableGeometry = struct {
    widths: []const usize = &.{},
    alignment: []const []const u8 = &.{},
    stacked: bool = false,
    next_level: u8 = 0,
};

pub const VisualRowCache = struct {
    pub const HiddenRun = struct { raw: usize, visible: usize, len: usize };

    roomy: bool = false,
    tail_table: TableGeometry = .{},
    arena: ?std.heap.ArenaAllocator = null,
    key: VisualRowCacheKey = .{},
    rows: []const VisualRow = &.{},
    footer_rows: []const VisualRow = &.{},
    turn_meta: []const TurnVisualMeta = &.{},
    focus_items: []const FocusableItem = &.{},
    total_turns: usize = 0,
    last_turn_id: u64 = 0,
    has_active_shimmer: bool = false,
    last_build_bytes: usize = 0,
    hits: usize = 0,
    misses: usize = 0,

    // Turn-incremental prefix cache (avoids re-parsing & re-wrapping completed earlier turns)
    prefix_arena: ?std.heap.ArenaAllocator = null,
    prefix_key: PrefixRowCacheKey = .{},
    prefix_rows: []const VisualRow = &.{},
    prefix_turn_meta: []const TurnVisualMeta = &.{},
    prefix_focus_items: []const FocusableItem = &.{},
    prefix_has_active_shimmer: bool = false,
    prefix_hits: usize = 0,

    // Closed prefix of the active (last) turn: rows of lines `[turn start, stable_end_li)` are final, so a streamed
    // line only lays out the lines after `stable_end_li`. Rows live in `stable_arena`; row indices follow `prefix_rows`.
    stable_arena: ?std.heap.ArenaAllocator = null,
    stable_rows: std.ArrayList(VisualRow) = .empty,
    stable_focus_items: std.ArrayList(FocusableItem) = .empty,
    stable_key: StableRowCacheKey = .{},
    stable_valid: bool = false,
    stable_end_li: usize = 0,
    stable_turn_meta: TurnVisualMeta = .{},
    stable_hits: usize = 0,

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

    // Last rendered viewport snapshot for ScrollAnchor vs user scroll disambiguation
    follow_after_fold: bool = false,
    // A single turn can interleave text and several groups of hidden rows.
    // Borrow only coordinates from the root timeline, never text or cells.
    hidden_runs: []const HiddenRun = &.{},
    hidden_rows: usize = 0,
    last_scroll_offset: usize = 0,
    last_vis_body_h: u16 = 0,
    last_total_rows: usize = 0,

    // Only crossing the breakpoint changes row geometry. All four segments
    // must agree, including a cached prefix that may be extended next turn.
    pub fn setRoomy(self: *VisualRowCache, roomy: bool) void {
        if (self.roomy == roomy) return;
        self.roomy = roomy;
        self.invalidate();
    }

    pub fn invalidate(self: *VisualRowCache) void {
        self.key.valid = false;
        self.prefix_key.valid = false;
        self.stable_valid = false;
        self.tail_valid = false;
        self.active_thinking = .{};
    }

    pub fn arenaCapacityBytes(self: *const VisualRowCache) usize {
        var total: usize = 0;
        if (self.arena) |ar| total += ar.queryCapacity();
        if (self.prefix_arena) |par| total += par.queryCapacity();
        if (self.stable_arena) |sar| total += sar.queryCapacity();
        if (self.tail_arena) |tar| total += tar.queryCapacity();
        return total;
    }

    pub fn resetForNewSession(self: *VisualRowCache) void {
        const limit: usize = 256 * 1024;
        if (self.arena) |*ar| _ = ar.reset(.{ .retain_with_limit = limit });
        if (self.prefix_arena) |*par| _ = par.reset(.{ .retain_with_limit = limit });
        if (self.tail_arena) |*tar| _ = tar.reset(.{ .retain_with_limit = limit });
        if (self.stable_arena) |*sar| _ = sar.reset(.{ .retain_with_limit = limit });
        self.stable_rows = .empty;
        self.stable_focus_items = .empty;
        self.rows = &.{};
        self.footer_rows = &.{};
        self.turn_meta = &.{};
        self.focus_items = &.{};
        self.prefix_rows = &.{};
        self.prefix_turn_meta = &.{};
        self.prefix_focus_items = &.{};
        self.tail_rows = &.{};
        self.total_turns = 0;
        self.last_turn_id = 0;
        self.hidden_runs = &.{};
        self.hidden_rows = 0;
        self.follow_after_fold = false;
        self.last_scroll_offset = 0;
        self.last_vis_body_h = 0;
        self.last_total_rows = 0;
        self.invalidate();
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
        if (self.stable_arena) |*sar| {
            sar.deinit();
            self.stable_arena = null;
        }
        self.stable_rows = .empty;
        self.stable_focus_items = .empty;
        self.stable_valid = false;
        self.rows = &.{};
        self.footer_rows = &.{};
        self.turn_meta = &.{};
        self.focus_items = &.{};
        self.prefix_rows = &.{};
        self.prefix_turn_meta = &.{};
        self.prefix_focus_items = &.{};
        self.tail_rows = &.{};
        self.follow_after_fold = false;
        self.last_scroll_offset = 0;
        self.last_vis_body_h = 0;
        self.last_total_rows = 0;
        self.key.valid = false;
        self.prefix_key.valid = false;
        self.tail_valid = false;
        self.active_thinking = .{};
    }
};

pub const PathCacheEntry = struct {
    exists: bool,
    checked_ms: i64,
    last_used_seq: u64,
};

pub const PathExistsCache = struct {
    pub const max_entries: usize = 1024;
    pub const negative_ttl_ms: i64 = 2000;
    pub const evict_batch: usize = 128;

    alloc_opt: ?std.mem.Allocator = null,
    map: std.StringHashMapUnmanaged(PathCacheEntry) = .empty,
    access_seq: u64 = 0,

    pub fn clear(self: *PathExistsCache) void {
        if (self.alloc_opt) |alloc| {
            var it = self.map.keyIterator();
            while (it.next()) |k| alloc.free(k.*);
        }
        self.map.clearRetainingCapacity();
    }

    pub fn deinit(self: *PathExistsCache, alloc: std.mem.Allocator) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        self.map.deinit(alloc);
        self.alloc_opt = null;
    }

    fn evictOldestBatch(self: *PathExistsCache, alloc: std.mem.Allocator, now_ms: i64, batch_max: usize) void {
        var victims: [evict_batch][]const u8 = undefined;
        var vcount: usize = 0;
        const cap = @min(batch_max, victims.len);

        // 1. Reclaim expired negative entries first.
        var it = self.map.iterator();
        while (it.next()) |kv| {
            if (vcount >= cap) break;
            if (!kv.value_ptr.exists and (now_ms - kv.value_ptr.checked_ms) >= negative_ttl_ms) {
                victims[vcount] = kv.key_ptr.*;
                vcount += 1;
            }
        }
        for (victims[0..vcount]) |k| {
            if (self.map.fetchRemove(k)) |removed| alloc.free(removed.key);
        }
        if (self.map.count() < max_entries) return;

        // 2. Evict oldest-accessed entries in a bounded batch without full-cache thrashing.
        var min_seq: u64 = std.math.maxInt(u64);
        var max_seq: u64 = 0;
        var sit = self.map.valueIterator();
        while (sit.next()) |v| {
            if (v.last_used_seq < min_seq) min_seq = v.last_used_seq;
            if (v.last_used_seq > max_seq) max_seq = v.last_used_seq;
        }
        const span = max_seq -| min_seq;
        const cutoff = min_seq + @max(@as(u64, 1), span / 4);
        vcount = 0;
        var cit = self.map.iterator();
        while (cit.next()) |kv| {
            if (vcount >= cap) break;
            if (kv.value_ptr.last_used_seq <= cutoff) {
                victims[vcount] = kv.key_ptr.*;
                vcount += 1;
            }
        }
        if (vcount == 0) {
            var fit = self.map.keyIterator();
            while (fit.next()) |kp| {
                if (vcount >= cap) break;
                victims[vcount] = kp.*;
                vcount += 1;
            }
        }
        for (victims[0..vcount]) |k| {
            if (self.map.fetchRemove(k)) |removed| alloc.free(removed.key);
        }
    }

    pub fn check(self: *PathExistsCache, alloc: std.mem.Allocator, io: std.Io, abs_path: []const u8) bool {
        self.alloc_opt = alloc;
        const now_ms = nowTuiMs(io);
        self.access_seq +%= 1;

        if (self.map.getPtr(abs_path)) |entry| {
            if (entry.exists or (now_ms - entry.checked_ms) < negative_ttl_ms) {
                entry.last_used_seq = self.access_seq;
                return entry.exists;
            }
            const refreshed = if (std.Io.Dir.accessAbsolute(io, abs_path, .{})) |_| true else |_| false;
            entry.exists = refreshed;
            entry.checked_ms = now_ms;
            entry.last_used_seq = self.access_seq;
            return refreshed;
        }

        if (self.map.count() >= max_entries) {
            self.evictOldestBatch(alloc, now_ms, evict_batch);
        }
        const exists = if (std.Io.Dir.accessAbsolute(io, abs_path, .{})) |_| true else |_| false;
        const k = alloc.dupe(u8, abs_path) catch return exists;
        self.map.put(alloc, k, .{
            .exists = exists,
            .checked_ms = now_ms,
            .last_used_seq = self.access_seq,
        }) catch {
            alloc.free(k);
        };
        return exists;
    }
};

/// Only continuous work is paced. Require a run of expensive frames before
/// backing off, and a longer run of cheap ones before returning to 60 Hz.
pub const FramePacing = struct {
    slow: bool = false,
    streak: u8 = 0,

    pub fn interval(self: FramePacing) i96 {
        return if (self.slow) Layout.frame_interval_ns * 2 else Layout.frame_interval_ns;
    }

    pub fn observe(self: *FramePacing, paint_ns: i96) void {
        const change = if (self.slow) paint_ns < 9 * std.time.ns_per_ms else paint_ns > 13 * std.time.ns_per_ms;
        self.streak = if (change) self.streak + 1 else 0;
        if (self.streak >= @as(u8, if (self.slow) 6 else 3)) {
            self.slow = !self.slow;
            self.streak = 0;
        }
    }
};

/// Short-lived foreground accents in transcript coordinates. They own no
/// text and are never part of the stream queue or its completion condition.
pub const StreamGlow = struct {
    pub const Band = struct { row: usize, left: u16, right: u16, at_ms: i64 };
    bands: [8]Band = undefined,
    len: usize = 0,
    edge: ?struct { row: usize, col: u16 } = null,
    fresh: bool = false,
    next_ns: i64 = 0,

    pub fn add(self: *StreamGlow, row: usize, left: u16, right: u16, now: i64) void {
        var start = left;
        if (self.edge) |prev| {
            if (prev.row == row) start = @max(start, prev.col);
        }
        self.edge = .{ .row = row, .col = right };
        if (right <= start) return;
        if (self.len == self.bands.len) {
            std.mem.copyForwards(Band, self.bands[0 .. self.len - 1], self.bands[1..]);
            self.len -= 1;
        }
        self.bands[self.len] = .{ .row = row, .left = @max(start, right -| 20), .right = right, .at_ms = now };
        self.len += 1;
    }
};

pub const StreamPacer = struct {
    pub const compact_threshold: usize = 4096;
    smooth: bool = true,
    glow: StreamGlow = .{},
    // Last measured prose width. This is a pacing hint only, never a wrap point.
    columns: usize = 80,
    // Display cells per paint, reset when the queue drains.
    stride: usize = 0,
    finish: enum { none, boundary, completed } = .none,

    text_buf: std.ArrayList(u8) = .empty,
    text_head: usize = 0,
    think_buf: std.ArrayList(u8) = .empty,
    think_head: usize = 0,

    pub fn deinit(self: *StreamPacer, alloc: std.mem.Allocator) void {
        self.text_buf.deinit(alloc);
        self.think_buf.deinit(alloc);
    }

    pub fn clearRetainingCapacity(self: *StreamPacer) void {
        self.glow = .{};
        self.stride = 0;
        self.finish = .none;
        self.text_buf.clearRetainingCapacity();
        self.text_head = 0;
        self.think_buf.clearRetainingCapacity();
        self.think_head = 0;
    }

    pub fn hasPending(self: *const StreamPacer) bool {
        return self.think_head < self.think_buf.items.len or self.text_head < self.text_buf.items.len;
    }

    fn compactIfNeeded(buf: *std.ArrayList(u8), head: *usize) void {
        if (head.* >= buf.items.len) {
            buf.clearRetainingCapacity();
            head.* = 0;
            return;
        }
        if (head.* >= compact_threshold and head.* * 2 >= buf.items.len) {
            const rem = buf.items.len - head.*;
            std.mem.copyForwards(u8, buf.items[0..rem], buf.items[head.*..]);
            buf.items.len = rem;
            head.* = 0;
        }
    }

    pub fn enqueueThinking(self: *StreamPacer, alloc: std.mem.Allocator, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        compactIfNeeded(&self.think_buf, &self.think_head);
        try self.think_buf.appendSlice(alloc, chunk);
    }

    pub fn enqueueText(self: *StreamPacer, alloc: std.mem.Allocator, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        compactIfNeeded(&self.text_buf, &self.text_head);
        try self.text_buf.appendSlice(alloc, chunk);
    }

    pub fn pendingBufferBytes(self: *const StreamPacer) usize {
        return self.think_buf.capacity + self.text_buf.capacity;
    }

    // A completed row can be committed in one paint. When there are more
    // rows than ticks left, commit the excess together once. Keep the tail
    // moving one row at a time instead of jumping several rows on every tick.
    fn sliceLen(self: *StreamPacer, remaining: []const u8, slow: bool, fast: bool) usize {
        const scale: usize = if (slow) 2 else 1;
        const ticks: usize = (if (self.finish != .none or fast) @as(usize, 6) else 12) / scale;
        // The renderer halves the frame rate under sustained load. Cover two
        // ordinary ticks then, keeping the same catch-up budget in wall time.
        const width = @max(self.columns, 1) * scale;
        // Walk only the newest rows. Include soft wraps in the budget, even
        // when the producer combines the last paragraph and done in one event.
        var head_len = remaining.len;
        var available = ticks;
        while (true) {
            const end = head_len - @as(usize, @intFromBool(remaining[head_len - 1] == '\n'));
            const nl = std.mem.lastIndexOfScalar(u8, remaining[0..end], '\n') orelse break;
            const cols = theme.utf8DisplayWidth(remaining[nl + 1 .. end]);
            available -|= @max(1, (cols + width - 1) / width);
            head_len = nl + 1;
            if (available <= 1) {
                self.stride = 0;
                return head_len;
            }
        }

        const head = remaining[0..head_len];
        const cells = theme.utf8DisplayWidth(head);
        if (head[head.len - 1] == '\n' and cells <= width and
            (head_len < remaining.len or fast or cells <= 8 * scale))
        {
            self.stride = 0;
            return head_len;
        }

        // Finish short replies quickly while allowing one paint per wrapped row.
        const frames = if (self.finish == .none) available else @min(available, (ticks + 1) / 2);
        const base: usize = if (fast) 8 else 4;
        self.stride = @min(width, @max(self.stride, base * scale, (cells + frames - 1) / frames));
        const target = @max(self.stride, cells -| width * (available - 1));
        if (cells <= target) return head_len;
        var iter = vaxis.unicode.graphemeIterator(head);
        var used: usize = 0;
        while (iter.next()) |g| {
            const end = g.start + g.len;
            used += theme.utf8DisplayWidth(head[g.start..end]);
            if (used < target) continue;
            // Avoid revealing a short fragment just before the word wraps.
            // Bound the lookahead for identifiers, paths and unbroken text.
            if (!fast and std.ascii.isAlphanumeric(head[end - 1])) {
                var start = g.start;
                while (start > 0 and end - start < 16 and std.ascii.isAlphanumeric(head[start - 1])) start -= 1;
                var stop = end;
                while (stop < head.len and stop - start < 16 and std.ascii.isAlphanumeric(head[stop])) stop += 1;
                if (used + (stop - end) <= width and
                    (stop == head.len or head[stop] == ' ' or head[stop] == '\n')) return stop;
            }
            return end;
        }
        return head_len;
    }

    pub fn stepDrain(self: *StreamPacer, alloc: std.mem.Allocator, md: *MarkdownStreamState, slow: bool) !bool {
        if (!self.hasPending()) return false;
        if (!self.smooth) {
            try self.flushAll(alloc, md);
            return true;
        }
        const thinking = self.think_head < self.think_buf.items.len;
        const buf = if (thinking) &self.think_buf else &self.text_buf;
        const head = if (thinking) &self.think_head else &self.text_head;
        const remaining = buf.items[head.*..];
        const slice = remaining[0..self.sliceLen(remaining, slow, thinking or md.in_code_fence)];
        if (thinking) try md.feedThinking(alloc, slice) else try md.feedReply(alloc, slice);
        if (!thinking) self.glow.fresh = true;
        head.* += slice.len;
        compactIfNeeded(buf, head);
        if (buf.items.len == 0) self.stride = 0;
        if (!self.hasPending()) try self.commitFinish(alloc, md);
        return true;
    }

    fn commitFinish(self: *StreamPacer, alloc: std.mem.Allocator, md: *MarkdownStreamState) !void {
        switch (self.finish) {
            .none => return,
            .boundary => try md.flushPending(alloc),
            .completed => try md.finalizeIncompleteTurn(alloc, .completed),
        }
        md.markAttemptBoundary();
        self.finish = .none;
    }

    pub fn flushThinking(self: *StreamPacer, alloc: std.mem.Allocator, md: *MarkdownStreamState) !void {
        if (self.think_head < self.think_buf.items.len) {
            try md.feedThinking(alloc, self.think_buf.items[self.think_head..]);
            self.think_buf.clearRetainingCapacity();
            self.think_head = 0;
            self.stride = 0;
        }
    }

    pub fn flushAll(self: *StreamPacer, alloc: std.mem.Allocator, md: *MarkdownStreamState) !void {
        self.glow = .{};
        try self.flushThinking(alloc, md);
        if (self.text_head < self.text_buf.items.len) {
            try md.feedReply(alloc, self.text_buf.items[self.text_head..]);
        }
        self.text_buf.clearRetainingCapacity();
        self.text_head = 0;
        self.stride = 0;
        try self.commitFinish(alloc, md);
    }
};

pub const ProviderInfo = struct {
    enabled: bool = true,
    display_name: []const u8 = "",

    id: []u8,
    base_url: []u8,
    has_api_key: bool,
    is_active: bool,
    pub fn label(self: ProviderInfo) []const u8 {
        return if (self.display_name.len != 0) self.display_name else self.id;
    }
};

pub const DiscoveredModelInfo = struct {
    manual: bool = false,
    id: []u8,
    api_model_id: []u8 = &.{},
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
    args_sha256_buf: [64]u8 = @splat(0),
    args_sha256_len: usize = 0,
    tool_name_buf: [64]u8 = @splat(0),
    tool_name_len: usize = 0,
    args_buf: [1024]u8 = @splat(0),
    args_len: usize = 0,
    reason_buf: [128]u8 = @splat(0),
    reason_len: usize = 0,
    session_id_buf: [128]u8 = @splat(0),
    session_id_len: usize = 0,
    parent_session_id_buf: [128]u8 = @splat(0),
    parent_session_id_len: usize = 0,
    role_buf: [64]u8 = @splat(0),
    role_len: usize = 0,
    branch_generation: u32 = 0,
    has_session_id: bool = false,
    has_branch_generation: bool = false,
    instance_seq: u64 = 0,
    selected_opt: u8 = 0, // 0=allow_once, 1=allow_session, 2=deny, 3=deny_with_note
    deny_note_active: bool = false,
    deny_note_buf: [160]u8 = @splat(0),
    deny_note_len: usize = 0,
    submit_state: ModalSubmitState = .pending,

    pub fn init(id: u64, name: []const u8, args_summary: []const u8, is_escalation: bool, reason: []const u8) PendingApproval {
        var pa: PendingApproval = .{
            .approval_id = id,
            .is_escalation = is_escalation,
        };
        pa.tool_name_len = copyEllipsized(&pa.tool_name_buf, name);
        pa.args_len = copyEllipsized(&pa.args_buf, args_summary);
        pa.reason_len = copyEllipsized(&pa.reason_buf, reason);
        return pa;
    }

    /// Copies `src` into `dst`. A value that does not fit is cut on a UTF-8 boundary and ends with
    /// `…`, so the user can tell the text was shortened instead of approving an invisible tail.
    fn copyEllipsized(dst: []u8, src: []const u8) usize {
        if (src.len <= dst.len) {
            @memcpy(dst[0..src.len], src);
            return src.len;
        }
        const ellipsis = "…";
        var cut = dst.len - ellipsis.len;
        while (cut > 0 and (src[cut] & 0xC0) == 0x80) cut -= 1;
        @memcpy(dst[0..cut], src[0..cut]);
        @memcpy(dst[cut .. cut + ellipsis.len], ellipsis);
        return cut + ellipsis.len;
    }

    pub fn setAttribution(self: *PendingApproval, sid: ?[]const u8, parent_sid: ?[]const u8, role_opt: ?[]const u8, gen_opt: ?u32) void {
        if (sid) |s| {
            if (s.len > 0) {
                const n = @min(s.len, self.session_id_buf.len);
                @memcpy(self.session_id_buf[0..n], s[0..n]);
                self.session_id_len = n;
                self.has_session_id = true;
            }
        }
        if (parent_sid) |ps| {
            if (ps.len > 0) {
                const n = @min(ps.len, self.parent_session_id_buf.len);
                @memcpy(self.parent_session_id_buf[0..n], ps[0..n]);
                self.parent_session_id_len = n;
            }
        }
        if (role_opt) |r| {
            if (r.len > 0) {
                const n = @min(r.len, self.role_buf.len);
                @memcpy(self.role_buf[0..n], r[0..n]);
                self.role_len = n;
            }
        }
        if (gen_opt) |g| {
            self.branch_generation = g;
            self.has_branch_generation = true;
        }
    }

    pub fn setArgsSha256(self: *PendingApproval, sha_opt: ?[]const u8) void {
        self.args_sha256_len = 0;
        if (sha_opt) |sha| {
            if (sha.len > 0) {
                const n = @min(sha.len, self.args_sha256_buf.len);
                @memcpy(self.args_sha256_buf[0..n], sha[0..n]);
                self.args_sha256_len = n;
            }
        }
    }

    pub fn argsSha256(self: *const PendingApproval) []const u8 {
        return self.args_sha256_buf[0..self.args_sha256_len];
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

    pub fn sessionId(self: *const PendingApproval) []const u8 {
        return self.session_id_buf[0..self.session_id_len];
    }

    pub fn parentSessionId(self: *const PendingApproval) []const u8 {
        return self.parent_session_id_buf[0..self.parent_session_id_len];
    }

    pub fn role(self: *const PendingApproval) []const u8 {
        return self.role_buf[0..self.role_len];
    }

    pub fn isChildSource(self: *const PendingApproval) bool {
        return self.parent_session_id_len > 0 or (self.role_len > 0 and !std.mem.eql(u8, self.role(), "root"));
    }
};

test "PendingApproval keeps long targets whole up to 1 KiB and marks the cut with an ellipsis" {
    var long: [1500]u8 = undefined;
    @memset(&long, 'a');
    const fits = PendingApproval.init(1, "bash", long[0..1000], false, "");
    try std.testing.expectEqual(@as(usize, 1000), fits.argsSummary().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(fits.argsSummary()));
    // multi-byte text cut mid-sequence must stay valid UTF-8
    var cjk: [1500]u8 = undefined;
    var n: usize = 0;
    while (n + 3 <= cjk.len) : (n += 3) @memcpy(cjk[n .. n + 3], "界");
    const cut = PendingApproval.init(2, "bash", cjk[0..n], false, "");
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut.argsSummary()));
    try std.testing.expect(std.mem.endsWith(u8, cut.argsSummary(), "…"));
    try std.testing.expect(cut.argsSummary().len <= 1024);
    const trunc = PendingApproval.init(3, "bash", long[0..1500], false, "");
    try std.testing.expect(std.mem.endsWith(u8, trunc.argsSummary(), "…"));
}

/// Preview (diff or full command) attached to the current approval request. Owns its own arena;
/// matched to a PendingApproval by `approval_id`, so stale data is ignored once the approval changes.
pub const ApprovalPreview = struct {
    pub const CommandRow = struct {
        label: []const u8 = "",
        text: []const u8,
        kind: enum { command, directory, permission, notice },
        continued: bool = false,
    };
    alloc: ?std.mem.Allocator = null,
    arena: ?std.heap.ArenaAllocator = null,
    approval_id: u64 = 0,
    preview: ?diff_mod.Preview = null,
    /// `t`: invert the automatic unified/split choice.
    split_toggled: bool = false,
    /// `f`: fullscreen preview; scroll and hscroll apply in fullscreen only.
    fullscreen: bool = false,
    scroll: usize = 0,
    hscroll: usize = 0,

    // Cached diff/command layout so shimmer/scroll frames do not recompute LCS DP
    layout_arena: ?std.heap.ArenaAllocator = null,
    layout_valid: bool = false,
    layout_lang: theme.Language = .en,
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
    layout_cmd: []const CommandRow = &.{},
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
    session_id_buf: [128]u8 = @splat(0),
    session_id_len: usize = 0,
    parent_session_id_buf: [128]u8 = @splat(0),
    parent_session_id_len: usize = 0,
    role_buf: [64]u8 = @splat(0),
    role_len: usize = 0,
    branch_generation: u32 = 0,
    has_session_id: bool = false,
    has_branch_generation: bool = false,
    options: std.ArrayList([]u8) = .empty,
    multi_select: bool = false,
    selected_idx: usize = 0,
    checked_mask: u32 = 0,
    checked: std.ArrayList(bool) = .empty,
    vp: ListViewport = .{},
    submit_state: ModalSubmitState = .pending,
    other_active: bool = false,
    other_buf: [256]u8 = @splat(0),
    other_len: usize = 0,

    pub fn setAttribution(self: *PendingQuestion, sid: ?[]const u8, parent_sid: ?[]const u8, role_opt: ?[]const u8, gen_opt: ?u32) void {
        if (sid) |s| {
            if (s.len > 0) {
                const n = @min(s.len, self.session_id_buf.len);
                @memcpy(self.session_id_buf[0..n], s[0..n]);
                self.session_id_len = n;
                self.has_session_id = true;
            }
        }
        if (parent_sid) |ps| {
            if (ps.len > 0) {
                const n = @min(ps.len, self.parent_session_id_buf.len);
                @memcpy(self.parent_session_id_buf[0..n], ps[0..n]);
                self.parent_session_id_len = n;
            }
        }
        if (role_opt) |r| {
            if (r.len > 0) {
                const n = @min(r.len, self.role_buf.len);
                @memcpy(self.role_buf[0..n], r[0..n]);
                self.role_len = n;
            }
        }
        if (gen_opt) |g| {
            self.branch_generation = g;
            self.has_branch_generation = true;
        }
    }

    pub fn deinit(self: *PendingQuestion, alloc: std.mem.Allocator) void {
        for (self.options.items) |opt| alloc.free(opt);
        self.options.deinit(alloc);
        self.checked.deinit(alloc);
    }

    pub fn isOptionChecked(self: *const PendingQuestion, idx: usize) bool {
        if (idx < self.checked.items.len) return self.checked.items[idx];
        if (idx < 32) return (self.checked_mask & (@as(u32, 1) << @intCast(idx))) != 0;
        return false;
    }

    pub fn toggleOptionChecked(self: *PendingQuestion, alloc: std.mem.Allocator, idx: usize) !void {
        if (idx >= self.options.items.len) return;
        while (self.checked.items.len <= idx) {
            const bit = if (self.checked.items.len < 32)
                (self.checked_mask & (@as(u32, 1) << @intCast(self.checked.items.len))) != 0
            else
                false;
            try self.checked.append(alloc, bit);
        }
        const next = !self.checked.items[idx];
        self.checked.items[idx] = next;
        if (idx < 32) {
            const mask = @as(u32, 1) << @intCast(idx);
            if (next) self.checked_mask |= mask else self.checked_mask &= ~mask;
        }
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

    pub fn sessionId(self: *const PendingQuestion) []const u8 {
        return self.session_id_buf[0..self.session_id_len];
    }

    pub fn parentSessionId(self: *const PendingQuestion) []const u8 {
        return self.parent_session_id_buf[0..self.parent_session_id_len];
    }

    pub fn role(self: *const PendingQuestion) []const u8 {
        return self.role_buf[0..self.role_len];
    }

    pub fn isChildSource(self: *const PendingQuestion) bool {
        return self.parent_session_id_len > 0 or (self.role_len > 0 and !std.mem.eql(u8, self.role(), "root"));
    }
};

pub const QueuedApproval = struct {
    item: PendingApproval,
    preview_json: ?[]u8 = null,
};

pub const QueuedInteraction = union(enum) {
    approval: QueuedApproval,
    question: PendingQuestion,

    pub fn deinit(self: *QueuedInteraction, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .approval => |*qa| {
                if (qa.preview_json) |pj| alloc.free(pj);
                qa.preview_json = null;
            },
            .question => |*pq| pq.deinit(alloc),
        }
    }

    pub fn sessionId(self: *const QueuedInteraction) []const u8 {
        return switch (self.*) {
            .approval => |*qa| qa.item.sessionId(),
            .question => |*pq| pq.sessionId(),
        };
    }

    pub fn isChildSource(self: *const QueuedInteraction) bool {
        return switch (self.*) {
            .approval => |*qa| qa.item.isChildSource(),
            .question => |*pq| pq.isChildSource(),
        };
    }
};

const ModelPicker = struct {
    const Keys = std.ArrayList([]const u8);
    const Choice = struct {
        index: usize,
        rank: usize,
        fn before(_: void, a: Choice, b: Choice) bool {
            return if (a.rank == b.rank) a.index < b.index else a.rank < b.rank;
        }
    };
    choices: std.ArrayList(Choice) = .empty,
    favorites: Keys = .empty,
    recent: Keys = .empty,
    filter: ?usize = null,

    fn deinit(self: *ModelPicker, alloc: std.mem.Allocator) void {
        for ([_]*Keys{ &self.favorites, &self.recent }) |keys| {
            for (keys.items) |id| alloc.free(id);
            keys.deinit(alloc);
        }
        self.choices.deinit(alloc);
    }

    fn find(keys: Keys, provider: []const u8, model: []const u8) ?usize {
        for (keys.items, 0..) |key, i| {
            if (key.len == provider.len + 1 + model.len and key[provider.len] == '/' and
                std.mem.startsWith(u8, key, provider) and std.mem.endsWith(u8, key, model)) return i;
        }
        return null;
    }
    pub fn rank(self: *const ModelPicker, m: DiscoveredModelInfo) usize {
        if (find(self.favorites, m.provider_id, m.id) != null) return 0;
        if (find(self.recent, m.provider_id, m.id)) |idx| return 1 + idx;
        return 10;
    }

    fn load(self: *ModelPicker, alloc: std.mem.Allocator, io: std.Io, dir: []const u8) void {
        const path = std.fs.path.join(alloc, &.{ dir, "model-picker.json" }) catch return;
        defer alloc.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024)) catch return;
        defer alloc.free(data);
        const parsed = std.json.parseFromSlice(struct { favorites: []const []const u8, recent: []const []const u8 }, alloc, data, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        inline for (.{ "favorites", "recent" }, .{ 32, 8 }) |field, limit| {
            const keys = &@field(self, field);
            for (@field(parsed.value, field)) |key| {
                if (keys.items.len >= limit) break;
                keys.ensureUnusedCapacity(alloc, 1) catch return;
                keys.appendAssumeCapacity(alloc.dupe(u8, key) catch return);
            }
        }
    }

    fn save(self: *const ModelPicker, alloc: std.mem.Allocator, io: std.Io, parent: []const u8) !void {
        const data = try std.json.Stringify.valueAlloc(alloc, .{ .favorites = self.favorites.items, .recent = self.recent.items }, .{});
        defer alloc.free(data);
        _ = try std.Io.Dir.createDirPathStatus(.cwd(), io, parent, .fromMode(0o700));
        var dir = try std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true });
        defer dir.close(io);
        var file = try dir.createFileAtomic(io, "model-picker.json", .{ .make_path = true, .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, data);
        try file.replace(io);
    }
};

const ProviderStep = enum { name, rename, configured, deferred, choice, address, key, checking, failed, models, manual, saving };

const ConnectionForm = struct {
    target: std.ArrayList(u8) = .empty,
    adding: bool = false,

    from_settings: bool = false,
    editing: bool = false,
    preset: usize = 0,
    address: std.ArrayList(u8) = .empty,
    key: std.ArrayList(u8) = .empty,
    query: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    problem: enum { none, name, duplicate, url, key, auth, offline, response, save, model } = .none,
    probe_id: u64 = 0,
    models: std.ArrayList([]u8) = .empty,
    selected: usize = 0,
    top: usize = 0,

    pub const urls = [_][]const u8{ "", "https://api.deepseek.com/v1", "https://api.openai.com/v1" };
    pub const names = [_][]const u8{ "OpenAI-compatible", "DeepSeek", "OpenAI" };

    pub fn clearModels(self: *ConnectionForm, alloc: std.mem.Allocator) void {
        for (self.models.items) |id| alloc.free(id);
        self.models.clearRetainingCapacity();
        self.query.clearRetainingCapacity();
        self.selected = 0;
        self.top = 0;
    }

    pub fn deinit(self: *ConnectionForm, alloc: std.mem.Allocator) void {
        self.clearModels(alloc);
        self.models.deinit(alloc);
        self.query.deinit(alloc);
        self.address.deinit(alloc);
        self.target.deinit(alloc);
        @memset(self.key.items, 0);
        self.key.deinit(alloc);
        self.* = .{};
    }

    pub fn url(self: *const ConnectionForm) []const u8 {
        return if (self.preset == 0) std.mem.trim(u8, self.address.items, " \t\r\n") else urls[self.preset];
    }

    pub fn clearKey(self: *ConnectionForm) void {
        @memset(self.key.items, 0);
        self.key.clearRetainingCapacity();
    }

    pub fn secret(self: *const ConnectionForm) []const u8 {
        return std.mem.trim(u8, self.key.items, " \t\r\n");
    }

    pub fn matches(self: *const ConnectionForm, id: []const u8) bool {
        return std.ascii.findIgnoreCase(id, self.query.items) != null;
    }

    pub fn count(self: *const ConnectionForm) usize {
        var n: usize = 0;
        for (self.models.items) |id| {
            if (self.matches(id)) n += 1;
        }
        return n;
    }

    pub fn selectedId(self: *const ConnectionForm) ?[]const u8 {
        var n: usize = 0;
        for (self.models.items) |id| {
            if (!self.matches(id)) continue;
            if (n == self.selected) return id;
            n += 1;
        }
        return null;
    }
};

/// Durable operation metadata for unresolved calls (`owned_transfer` strings in `TuiAppState.unknown_ops`).
pub const UnknownOpMeta = struct {
    call_id: []u8,
    host_op_id: [32]u8 = @splat(0),
    has_host_op_id: bool = false,
    session_id: []u8 = &.{},
    has_session_id: bool = false,
    branch_generation: u32 = 0,
    turn_id: u64 = 0,
    step_idx: u32 = 0,
};

pub const TuiAppState = struct {
    pub const FoldMotion = struct {
        key: u64,
        turn: usize,
        opening: bool,
        global: bool,
        start_ms: i64,
        from: u16,

        pub fn fraction(self: FoldMotion, now: i64) u16 {
            const duration: u32 = if (self.opening) 160 else 120;
            const elapsed: u32 = @intCast(std.math.clamp(now - self.start_ms, 0, duration));
            const delta: u16 = @intCast(elapsed * 1000 / duration);
            return if (self.opening) @min(1000, self.from + delta) else self.from -| delta;
        }
    };
    focus_layout: bool = false,
    metric_index: ?usize = null,
    stash: Draft = .{},
    // Keep earlier clients' diffs in the review order without inserting
    // phantom tool calls into our optimistic prompt or its live timeline.
    shared_diffs: std.ArrayList(SharedDiff) = .empty,
    review_line: ?usize = null,
    review_offset: usize = 0,
    retry_prompt: ?[]u8 = null,
    queue_draft: Draft = .{},
    editing_queue: bool = false,
    queue_action: comp.QueueItemMode = .follow_up,
    queue_waiting: bool = false,
    removed_queue: ?comp.QueueItem = null,
    removed_index: usize = 0,
    command_origin: Draft = .{},
    command_viewport: ListViewport = .{},
    direct_command_picker: bool = false,

    no_color: bool,
    indexed_colors: bool = false,
    theme_mode: ThemeMode,
    // OSC 12 belongs to the terminal, independently of the cell under the caret.
    original_cursor_color: ?[3]u8 = null,
    applied_cursor_color: ?[3]u8 = null,
    system_cursor_needs_contrast: bool = false,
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
    presented_approval_id: ?u64 = null,
    presented_approval_seq: ?u64 = null,
    break_event_batch: bool = false,
    approval_preview: ApprovalPreview = .{},
    pending_question: ?PendingQuestion = null,
    interaction_queue: std.ArrayList(QueuedInteraction) = .empty,
    next_interaction_seq: u64 = 1,
    subagents: std.ArrayList(SubagentInfo) = .empty,
    subagents_gen: u64 = 0,
    root_session_id_buf: [128]u8 = @splat(0),
    root_session_id_len: usize = 0,
    agents_modal_open: bool = false,
    agents_vp: ListViewport = .{},
    child_view: ChildTranscriptView = .{},
    rewind_panel_open: bool = false,
    rewind_step: RewindStep = .pick_turn,
    rewind_scope: u2 = 0,
    rewind_confirm: bool = false,
    rewind_request: ?struct { turn: u32, files: bool } = null,
    req_restore_preview: ?u64 = null,
    restore_preview: struct {
        conflict: bool = true,
        ready: bool = false,
        count: usize = 0,
        line: usize = 0,
        path: [301]u8 = @splat(0),
        before: [301]u8 = @splat(0),
        after: [301]u8 = @splat(0),
    } = .{},
    rewind_turns: std.ArrayList(RewindTurnInfo) = .empty,
    rewind_vp: ListViewport = .{},
    rewind_restore_files: bool = false,
    history: std.ArrayList([]u8) = .empty,
    history_head: usize = 0,
    history_idx: ?usize = null,
    history_draft: std.ArrayList(u8) = .empty,
    pending_turn_prompt: ?[]u8 = null,
    pending_turn_prompt_sha256: ?[32]u8 = null,
    pending_follow_up_inject: ?[]u8 = null,
    local_queued_prompts: std.ArrayList(LocalQueuedPrompt) = .empty,
    pending_steers: RunningQueue = .{},
    awaiting_turn_start: bool = false,
    targeted_steer: bool = false,
    pending_op: [28]u8 = @splat(0),
    preceding_turn: ?u64 = null,
    preceding_seq: ?u64 = null,
    steer_draft_pending: bool = false,
    deferred_initial_prompt: ?[]u8 = null,
    session_epoch: u64 = 1,
    switching_session: bool = false,
    active_turn_epoch: ?u64 = null,
    turn_interrupt_requested: bool = false,
    deferred_turn_stop: bool = false,
    queue_auto_paused: bool = false,
    queue_peer_held: bool = false,
    queue_recovery_pending: bool = false,
    auto_scroll: bool = true,
    scroll_anchor: ?ScrollAnchor = null,
    is_running: bool = false,
    view_mode: ViewMode = .compact,
    details_expanded: bool = false,
    global_detail_fold: GlobalDetailFold = .inherit,
    fold_overrides: std.AutoHashMapUnmanaged(u64, FoldOverride) = .empty,
    fold_override_gen: u64 = 0,
    /// Block-focus mode (Alt+Up/Down): fold key of the focused transcript block, or null.
    focus_key: ?u64 = null,
    follow_before_inspect: bool = false,
    shimmer_enabled: bool = true,
    fold_motion: ?FoldMotion = null,
    fold_ranges: std.ArrayList(VisualRowCache.HiddenRun) = .empty,
    shimmer_phase: u32 = 0,
    branch_generation: u32 = 0,
    ctx_pct: u32 = 0,
    kv_pct: u32 = 0,
    tok_per_sec: u32 = 0,
    decode_start_ms: ?i64 = null,
    speed_estimated: bool = false,
    prompt_estimated: bool = false,
    cache_reported: bool = false,
    prompt_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    session_start_ms: i64 = 0,
    session_total_prompt_tokens: u64 = 0,
    session_total_cached_tokens: u64 = 0,
    session_cache_inputs: u64 = 0,
    session_total_completion_tokens: u64 = 0,
    exit_summary_enabled: bool = true,
    shimmer_active: std.atomic.Value(bool) = .init(false),
    ticker_active: std.atomic.Value(bool) = .init(false),
    frame_pacing: FramePacing = .{},
    frame_deadline_ns: std.atomic.Value(i64) = .init(0),
    tick_pending: std.atomic.Value(bool) = .init(false),
    ticker_wake: std.Io.Event = .unset,
    shimmer_tick_div: u8 = 0,
    last_shimmer_ms: i64 = 0,
    last_elapsed_tick_ms: i64 = 0,
    stream_pacing_enabled: bool = false,
    paced_dirty: bool = false,
    pending_resize: ?vaxis.Winsize = null,
    immediate_render_needed: bool = true,
    pacer: StreamPacer = .{},
    row_cache: VisualRowCache = .{},
    path_exists_cache: PathExistsCache = .{},
    path_generation: u64 = 0,
    visible_hits: [128]VisibleRowHit = @splat(.{}),
    visible_hit_top_y: u16 = 0,
    visible_hit_rows: usize = 0,
    visible_body_x0: u16 = 0,
    visible_body_x1: u16 = 0,
    modal_rect: ScreenRect = .{},
    popup_rect: ScreenRect = .{},
    // Populated only for the controls actually drawn in the current panel.
    panel_tabs: [5]ScreenRect = @splat(.{}),
    setting_rows: [Layout.settings_height]?ConfigFieldId = @splat(null),
    picker_rect: ScreenRect = .{},
    reference_rect: ScreenRect = .{},
    panel_hits: [96]PanelHit = undefined,
    hit_count: usize = 0,

    queue_rect: ScreenRect = .{},
    metrics_rect: ScreenRect = .{},
    composer_rect: ScreenRect = .{},
    commands_rect: ScreenRect = .{},
    settings_rect: ScreenRect = .{},
    sidebar_rect: ScreenRect = .{},
    completion_visible_rows: usize = 0,
    completion_first_row: u16 = 0,
    completion_end_col: ?u16 = null,
    composer_view_top: usize = 0,
    composer_view_left: usize = 0,
    composer_view_line: usize = 0,
    // Byte offsets only. The draft may reallocate between frames.
    composer_lines: [Layout.composer_max_rows]struct { start: usize, end: usize } = @splat(.{ .start = 0, .end = 0 }),
    composer_rows: u16 = 3,
    last_mouse_col: ?i16 = null,
    last_mouse_row: ?i16 = null,
    mouse_press_col: ?i16 = null,
    mouse_press_row: ?i16 = null,
    mouse_drag_moved: bool = false,
    last_opened_uri_buf: [256]u8 = @splat(0),
    last_opened_uri_len: usize = 0,
    suppress_system_open_for_test: bool = false,
    stub_clipboard_import_for_test: bool = false,
    open_child_pids: std.ArrayList(std.process.Child.Id) = .empty,
    io_opt: ?std.Io = null,
    local_tz: ?std.Tz = null,
    local_tz_fixed_offset: ?i32 = null,
    turn_start_ms: i64 = 0,
    stream_bytes: usize = 0,
    /// A5: 原文登记表，标记 `[paste #N ...]` 的 N = 下标 + 1（owned，每项 l0 分配）。
    pastes: std.ArrayList([]u8) = .empty,
    accepted_at_spans: std.ArrayList(comp.TokenSpan) = .empty,
    /// A6: Ctrl+G 请求；由 tui.zig 事件循环在 dispatch 后挂起终端并启动编辑器。
    editor_requested: bool = false,
    /// A10: Alt+Enter 本次提交使用的非默认队列模式（仅在 Enter 分支内有效）。
    submit_mode_override: ?comp.QueueItemMode = null,
    /// A8: model/provider/theme 选择器（Ctrl+P 配置页内）。
    cfg_picker: ?comp.ConfigPicker = null,
    model_picker: ModelPicker = .{},
    provider_detail: ?usize = null,
    confirm_remove: bool = false,
    req_provider_manage: ?u64 = null,
    switching_model: bool = false,
    service_notice: []const u8 = "",
    /// Original option indices saved while browsing live previews in pickers or slash-arg popups.
    theme_preview_orig_opt: ?usize = null,
    effort_preview_orig_opt: ?usize = null,
    perm_preview_orig_opt: ?usize = null,
    view_preview_orig_opt: ?usize = null,
    committed_perm_opt: usize = 0,
    preview_perm_opt: ?usize = null,
    committed_effort_opt: usize = 4,
    preview_effort_opt: ?usize = null,
    view_preview_snapshot: ?ViewPreviewSnapshot = null,
    notice_buf: [96]u8 = @splat(0),
    notice_len: usize = 0,
    notice_kind: NoticeKind = .message,
    /// Monotonic ms when the current notice was set (0 = unknown → treated as fresh).
    notice_set_ms: i64 = 0,
    esc_count: u8 = 0,
    /// Hash of a submitted `/unknown` draft awaiting confirmation (0 = none).
    unknown_slash_confirm_hash: u64 = 0,
    ctrl_c_armed: bool = false,
    should_quit: bool = false,
    needs_full_refresh: bool = false,
    mouse_enabled: bool = true,
    applied_mouse_enabled: ?bool = true, // null when the terminal may have lost the mode
    workspace_name_buf: [64]u8 = @splat(0),
    workspace_name_len: usize = 0,
    workspace_abs_buf: [std.fs.max_path_bytes]u8 = @splat(0),
    workspace_abs_len: usize = 0,
    workspace_branch_buf: [256]u8 = undefined,
    workspace_branch_len: usize = 0,

    // Live provider & model discovery state (updated via RPC)
    providers: std.ArrayList(ProviderInfo) = .empty,
    models: std.ArrayList(DiscoveredModelInfo) = .empty,
    jobs: std.ArrayList(TrackedJobInfo) = .empty,
    sessions: std.ArrayList(SessionInfo) = .empty,
    sessions_has_more: bool = false,
    sessions_total: usize = 0,
    sessions_next_cursor_buf: [160]u8 = @splat(0),
    sessions_next_cursor_len: usize = 0,
    sessions_query_buf: [128]u8 = @splat(0),
    sessions_query_len: usize = 0,
    sessions_latest_query_buf: [128]u8 = @splat(0),
    sessions_latest_query_len: usize = 0,
    sessions_req_append: bool = false,
    sessions_req_limit: usize = 0,
    // Bounded transcript pagination state (session/resume + session/messages)
    transcript_session_id_buf: [128]u8 = @splat(0),
    transcript_session_id_len: usize = 0,
    transcript_has_more_before: bool = false,
    transcript_oldest_msg_index: usize = 0,
    transcript_total_messages: usize = 0,
    transcript_earlier_messages: usize = 0,
    transcript_before_cursor_buf: [192]u8 = @splat(0),
    transcript_before_cursor_len: usize = 0,
    transcript_messages_req_epoch: u64 = 0,
    transcript_messages_req_gen: u32 = 0,
    preserve_scroll_anchor_once: bool = false,
    unknown_calls: std.ArrayList([]u8) = .empty,
    unknown_ops: std.ArrayList(UnknownOpMeta) = .empty,
    // Invalidated with the backing list, even when a refresh preserves its length.
    reconcile_review: ?struct {
        index: usize,
        confirming: bool = false,
        presented: bool = false,
        note: []const u8 = "",
    } = null,
    custom_commands: std.ArrayList(CustomCommandItem) = .empty,
    completed_action: ?[]const u8 = null,
    loaded_rules: std.ArrayList(RuleHookSummary) = .empty,
    ctx_telemetry: ContextTelemetry = .{},
    selected_provider_idx: usize = 0,
    active_provider_buf: [64]u8 = @splat(0),
    active_provider_len: usize = 0,
    selected_model_idx: usize = 0,
    active_model_buf: [512]u8 = @splat(0),
    active_model_len: usize = 0,
    active_model_spec_buf: [512]u8 = @splat(0),
    active_model_spec_len: usize = 0,
    prev_model_buf: [512]u8 = @splat(0),
    prev_model_len: usize = 0,
    prev_model_spec_buf: [512]u8 = @splat(0),
    prev_model_spec_len: usize = 0,
    prev_effort_idx: usize = 0,
    has_prev_model: bool = false,
    committed_model_snap: ModelProviderSnapshot = .{},
    pending_model_req_id: ?u64 = null,
    pending_provider_req_id: ?u64 = null,
    pending_config_txs: [ConfigFieldId.count]?PendingConfigTx = @splat(null),
    workspace_files_state: WorkspaceFilesState = .unloaded,
    workspace_files_capped: bool = false,
    last_file_query_buf: [128]u8 = @splat(0),
    last_file_query_len: usize = 0,
    at_requested_query_buf: [128]u8 = @splat(0),
    at_requested_query_len: usize = 0,
    at_latest_query_buf: [128]u8 = @splat(0),
    at_latest_query_len: usize = 0,
    at_query_gen: u64 = 0,
    at_inflight_gen: u64 = 0,
    base_url_buf: [256]u8 = @splat(0),
    base_url_len: usize = 0,
    has_api_key: bool = false,
    active_context_window: u32 = Telemetry.default_context_window,
    active_max_output_tokens: u32 = Telemetry.default_max_output_tokens,
    active_supports_vision: bool = true,
    active_supports_reasoning: bool = true,
    caps_buf: [96]u8 = @splat(0),
    caps_len: usize = 0,

    provider_setup: ProviderStep = .configured,
    connection: ConnectionForm = .{},
    key_from_env: bool = false,
    req_provider_probe: ?u64 = null,

    // OpenCode-style Timeline preferences + disk persistence (`timeline.json`)
    timeline_prefs: theme.TimelinePrefs = .{},
    timeline_prefs_gen: u64 = 0,
    timeline_prefs_dirty: bool = false,
    timeline_saved: ?theme.TimelinePrefs = null,
    timeline_save_failed: bool = false,
    timeline_before_edit: ?struct {
        prefs: theme.TimelinePrefs,
        fold: GlobalDetailFold,
        dirty: bool,
    } = null,
    initial_config_hydrated: bool = false,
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
    ext_reload_queued: bool = false,
    req_mcp_status: ?u64 = null,
    req_workspace_files: ?u64 = null,
    req_attachment: ?u64 = null,
    attachment_preview: bool = false,
    attachment_epoch: u64 = 0,
    preview: ?ImagePreview = null,
    native_graphics: bool = false,
    pending_png: ?[]u8 = null,
    native_image: ?vaxis.Image = null,
    req_approval_resolve: ?u64 = null,
    req_question_respond: ?u64 = null,
    req_jobs_list: ?u64 = null,
    req_jobs_kill: ?u64 = null,
    req_sessions_list: ?u64 = null,
    req_session_new: ?u64 = null,
    req_session_resume: ?u64 = null,
    req_session_messages: ?u64 = null,
    req_session_compact: ?u64 = null,
    req_session_turns: ?u64 = null,
    req_session_rewind: ?u64 = null,
    req_context_stats: ?u64 = null,
    req_outcome_reconcile: ?u64 = null,
    req_turn_send: ?u64 = null,
    req_turn_inject: ?u64 = null,
    durable_queue: bool = false,
    queue_version: u64 = 0,
    queue_turn_id: u64 = 0,
    pending_send_req_id: u64 = 0,
    req_queue_list: ?u64 = null,
    req_queue_change: ?u64 = null,
    req_queue_receipt: ?u64 = null,
    queue_hold: u64 = 0,
    queue_cancel_id: u64 = 0,
    queue_cancel_digest: ?[32]u8 = null,
    queue_opening: bool = false,
    queue_promoting: bool = false,
    queue_from_snapshot: bool = false,
    queue_resume_digest: ?[32]u8 = null,
    inject_follow_up: bool = false,
    req_session_children: ?u64 = null,
    req_child_interrupt: ?u64 = null,
    req_session_subscribe: ?u64 = null,

    pub const LocalQueuedPrompt = struct {
        sha256: [32]u8,
        text: []u8,
    };

    // Paste markers and accepted references belong to the text, not to the editor.
    pub const Draft = struct {
        text: std.ArrayList(u8) = .empty,
        completed_action: ?[]const u8 = null,
        cursor: usize = 0,
        pastes: std.ArrayList([]u8) = .empty,
        spans: std.ArrayList(comp.TokenSpan) = .empty,

        pub fn deinit(self: *Draft, alloc: std.mem.Allocator) void {
            self.text.deinit(alloc);
            for (self.pastes.items) |p| alloc.free(p);
            self.pastes.deinit(alloc);
            self.spans.deinit(alloc);
            self.* = .{};
        }

        pub fn exchange(self: *Draft, app: *TuiAppState) void {
            std.mem.swap(std.ArrayList(u8), &self.text, &app.composer);
            std.mem.swap(?[]const u8, &self.completed_action, &app.completed_action);
            std.mem.swap(usize, &self.cursor, &app.cursor);
            std.mem.swap(std.ArrayList([]u8), &self.pastes, &app.pastes);
            std.mem.swap(std.ArrayList(comp.TokenSpan), &self.spans, &app.accepted_at_spans);
            app.history_idx = null;
            app.history_draft.clearRetainingCapacity();
            app.cancelSlashConfirmation();
            app.slash_popup_vp = .{};
            app.slash_arg_vp = .{};
            app.at_popup_vp = .{};
            app.slash_popup_dismissed = false;
            app.slash_arg_dismissed = false;
            app.at_popup_dismissed = false;
        }
    };

    pub fn init(no_color: bool) TuiAppState {
        const panel = DataPanelState.init();
        var s: TuiAppState = .{
            .no_color = no_color,
            .theme_mode = resolveTheme(panel.currentTheme(), no_color),
            .panel = panel,
        };
        s.committed_perm_opt = s.panel.field(.permission_mode).selected_opt;
        s.committed_effort_opt = s.panel.field(.effort).selected_opt;
        s.setActiveProviderBuf("default");
        s.setActiveModelBuf(DefaultStrings.model);
        s.setBaseUrlBuf(DefaultStrings.base_url);
        s.refreshCapsSummary();
        s.refreshSystemTokensCache();
        s.commitModelProviderSnapshot();
        return s;
    }

    pub fn deinit(self: *TuiAppState, alloc: std.mem.Allocator) void {
        if (self.pending_png) |png| alloc.free(png);
        _ = self.flushTimelinePrefsToDisk(alloc);
        if (self.view_preview_snapshot) |*snap| {
            snap.deinit(alloc);
            self.view_preview_snapshot = null;
        }
        if (self.pending_turn_prompt) |p| {
            alloc.free(p);
            self.pending_turn_prompt = null;
        }
        self.clearPendingSteers(alloc);
        self.pending_steers.deinit(alloc);
        self.clearLocalQueuedPrompts(alloc);
        self.local_queued_prompts.deinit(alloc);
        if (self.deferred_initial_prompt) |p| {
            alloc.free(p);
            self.deferred_initial_prompt = null;
        }
        self.reapOpenChildren();
        self.open_child_pids.deinit(alloc);
        self.accepted_at_spans.deinit(alloc);
        if (self.frame_arena) |*fa| {
            fa.deinit();
            self.frame_arena = null;
        }
        if (self.local_tz) |*tz| tz.deinit();
        self.clearPastes(alloc);
        self.pastes.deinit(alloc);
        self.chrome.deinit(alloc);
        if (self.pending_question) |*pq| pq.deinit(alloc);
        self.approval_preview.clear();
        self.clearInteractionQueue(alloc);
        self.interaction_queue.deinit(alloc);
        self.clearSubagents(alloc);
        self.subagents.deinit(alloc);
        self.child_view.deinit(alloc);
        self.clearSessions(alloc);
        self.sessions.deinit(alloc);
        self.clearCustomCommands(alloc);
        self.custom_commands.deinit(alloc);
        self.clearLoadedRules(alloc);
        self.loaded_rules.deinit(alloc);
        self.clearUnknownCalls(alloc);
        self.unknown_calls.deinit(alloc);
        self.unknown_ops.deinit(alloc);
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
        self.connection.deinit(alloc);
        self.model_picker.deinit(alloc);
        self.queue.deinit(alloc);
        self.pacer.deinit(alloc);
        self.fold_ranges.deinit(alloc);
        self.row_cache.deinit();
        self.path_exists_cache.deinit(alloc);
        self.md.deinit(alloc);
        self.clearDraftMemory(alloc);
        self.composer.deinit(alloc);
    }

    pub const TuiMemoryStats = struct {
        row_cache_capacity_bytes: usize = 0,
        frame_arena_capacity_bytes: usize = 0,
        markdown_owned_bytes: usize = 0,
        pending_stream_bytes: usize = 0,
    };

    pub fn memoryStats(self: *const TuiAppState) TuiMemoryStats {
        return .{
            .row_cache_capacity_bytes = self.row_cache.arenaCapacityBytes() + self.child_view.row_cache.arenaCapacityBytes(),
            .frame_arena_capacity_bytes = if (self.frame_arena) |fa| fa.queryCapacity() else 0,
            .markdown_owned_bytes = self.md.ownedBytes() + self.child_view.md.ownedBytes(),
            .pending_stream_bytes = self.child_view.pendingStreamBytes() + self.pacer.pendingBufferBytes(),
        };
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

    pub fn bindHit(self: *TuiAppState, win: vaxis.Window, y: usize, x0: usize, x1: usize, hit: PanelHit) void {
        if (!self.focus_layout or self.hit_count >= self.panel_hits.len or y >= win.height or x0 >= @min(win.width, x1) or win.x_off < 0 or win.y_off < 0) return;
        const x: u16 = @intCast(win.x_off);
        const row: u16 = @intCast(@as(usize, @intCast(win.y_off)) + y);
        self.panel_hits[self.hit_count] = hit;
        self.panel_hits[self.hit_count].rect = .{ .active = true, .x0 = x + @as(u16, @intCast(x0)), .x1 = x + @as(u16, @intCast(@min(x1, win.width))), .y0 = row, .y1 = row + 1 };
        self.hit_count += 1;
    }

    pub fn cancelReconcile(self: *TuiAppState, alloc: std.mem.Allocator) void {
        if (self.reconcile_review) |review| alloc.free(review.note);
        self.reconcile_review = null;
    }

    pub fn clearUnknownCalls(self: *TuiAppState, alloc: std.mem.Allocator) void {
        self.cancelReconcile(alloc);
        for (self.unknown_calls.items) |cid| alloc.free(cid);
        self.unknown_calls.clearRetainingCapacity();
        for (self.unknown_ops.items) |op| {
            if (op.call_id.len > 0) alloc.free(op.call_id);
            if (op.session_id.len > 0) alloc.free(op.session_id);
        }
        self.unknown_ops.clearRetainingCapacity();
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

    pub fn wakeTicker(self: *TuiAppState) void {
        if (self.io_opt) |io| self.ticker_wake.set(io);
    }

    pub fn invalidatePathCache(self: *TuiAppState) void {
        self.path_exists_cache.clear();
        self.path_generation +%= 1;
        self.row_cache.invalidate();
    }

    pub fn isWelcomeVisible(self: *const TuiAppState) bool {
        return self.req_session_resume == null and self.md.lines.items.len == 0 and self.md.line_buf.items.len == 0 and !self.is_running;
    }

    pub fn sessionsNextCursor(self: *const TuiAppState) []const u8 {
        return self.sessions_next_cursor_buf[0..self.sessions_next_cursor_len];
    }

    pub fn setSessionsNextCursor(self: *TuiAppState, s: []const u8) void {
        const n = @min(s.len, self.sessions_next_cursor_buf.len);
        @memcpy(self.sessions_next_cursor_buf[0..n], s[0..n]);
        self.sessions_next_cursor_len = n;
    }

    pub fn sessionsQuery(self: *const TuiAppState) []const u8 {
        return self.sessions_query_buf[0..self.sessions_query_len];
    }

    pub fn setSessionsQuery(self: *TuiAppState, s: []const u8) void {
        const n = @min(s.len, self.sessions_query_buf.len);
        @memcpy(self.sessions_query_buf[0..n], s[0..n]);
        self.sessions_query_len = n;
    }

    pub fn sessionsLatestQuery(self: *const TuiAppState) []const u8 {
        return self.sessions_latest_query_buf[0..self.sessions_latest_query_len];
    }

    pub fn setSessionsLatestQuery(self: *TuiAppState, s: []const u8) void {
        const n = @min(s.len, self.sessions_latest_query_buf.len);
        @memcpy(self.sessions_latest_query_buf[0..n], s[0..n]);
        self.sessions_latest_query_len = n;
    }

    pub fn transcriptSessionId(self: *const TuiAppState) []const u8 {
        return self.transcript_session_id_buf[0..self.transcript_session_id_len];
    }

    pub fn setTranscriptSessionId(self: *TuiAppState, s: []const u8) void {
        const n = @min(s.len, self.transcript_session_id_buf.len);
        @memcpy(self.transcript_session_id_buf[0..n], s[0..n]);
        self.transcript_session_id_len = n;
    }

    pub fn transcriptBeforeCursor(self: *const TuiAppState) []const u8 {
        return self.transcript_before_cursor_buf[0..self.transcript_before_cursor_len];
    }

    pub fn setTranscriptBeforeCursor(self: *TuiAppState, s: []const u8) void {
        const n = @min(s.len, self.transcript_before_cursor_buf.len);
        @memcpy(self.transcript_before_cursor_buf[0..n], s[0..n]);
        self.transcript_before_cursor_len = n;
    }

    pub fn resetTranscriptPagination(self: *TuiAppState) void {
        self.transcript_session_id_len = 0;
        self.transcript_has_more_before = false;
        self.transcript_oldest_msg_index = 0;
        self.transcript_total_messages = 0;
        self.transcript_earlier_messages = 0;
        self.transcript_before_cursor_len = 0;
        self.req_session_messages = null;
        self.preserve_scroll_anchor_once = false;
    }

    pub fn metricsAt(self: *const TuiAppState, row: i16, col: i16) bool {
        return row >= 0 and col >= 0 and !self.isModalOpen() and !self.popup_rect.active and !self.queue.focused and
            self.metrics_rect.contains(@intCast(col), @intCast(row));
    }

    pub fn composerCursorShape(self: *const TuiAppState) vaxis.Cell.CursorShape {
        const blink = self.panel.config_fields[ConfigFieldId.cursor_blink.idx()].selected_opt == 0;
        return switch (self.panel.config_fields[ConfigFieldId.cursor_shape.idx()].selected_opt) {
            1 => if (blink) .block_blink else .block,
            2 => if (blink) .underline_blink else .underline,
            else => if (blink) .beam_blink else .beam,
        };
    }

    pub fn codeLineNumbers(self: *const TuiAppState) bool {
        return self.panel.config_fields[ConfigFieldId.code_line_numbers.idx()].selected_opt == 0;
    }

    pub inline fn language(self: *const TuiAppState) theme.Language {
        if (!self.focus_layout) return .en;
        return if (self.panel.config_fields[ConfigFieldId.language.idx()].selected_opt == 1) .en else .zh;
    }

    pub fn motion(self: *const TuiAppState) bool {
        return self.shimmer_enabled and !self.no_color and self.pending_approval == null and self.pending_question == null;
    }

    pub const TurnPhase = enum { running, waiting, stopping, ended };

    pub fn turnPhase(self: *const TuiAppState, m: *const md_mod.TurnMetrics) TurnPhase {
        if (m.outcome != null) return .ended;
        if (self.turn_interrupt_requested) return .stopping;
        if (self.pending_approval != null or self.pending_question != null) return .waiting;
        return .running;
    }

    pub fn activityMark(self: *const TuiAppState) []const u8 {
        if (self.pending_approval != null or self.pending_question != null) return theme.Glyph.question;
        if (!self.shimmer_enabled) return theme.Glyph.active;
        const frames = [_][]const u8{ "◐", "◓", "◑", "◒" };
        return frames[self.shimmer_phase % frames.len];
    }

    /// The transcript, agents list and sidebar share one immutable_shared mark.
    pub fn agentMark(self: *const TuiAppState, status: SubagentStatus) []const u8 {
        const Glyph = theme.Glyph;
        return switch (status) {
            .spawned, .running => if (self.motion()) md_mod.brailleSpinner(self.shimmer_phase) else Glyph.active,
            .waiting => Glyph.waiting,
            .completed => Glyph.done,
            .interrupted => Glyph.stopped,
            .failed => Glyph.failed,
            .needs_reconciliation => Glyph.warning,
        };
    }

    // Background telemetry polls stay silent. Only explicit user operations
    // get a progress indicator, and only while their request is outstanding.
    pub fn pendingAction(self: *const TuiAppState) ?[]const u8 {
        if (!self.focus_layout or self.is_running) return null;
        if (self.req_session_compact != null) return self.language().text("Compacting", "压缩上下文");
        if (self.req_session_rewind != null) return self.language().text("Rewinding", "回退会话");
        if (self.req_session_resume != null) return self.language().text("Resuming", "恢复会话");
        if (self.req_session_new != null) return self.language().text("New session", "新建会话");
        if (self.req_models_refresh != null) return self.language().text("Refreshing", "刷新模型");
        if (self.req_model_select != null) return self.language().text("Model", "切换模型");
        if (self.req_provider_select != null) return self.language().text("Provider", "切换服务商");
        if (self.req_mcp_status != null) return self.language().text("Reading MCP status", "读取 MCP 状态");
        if (self.req_ext_reload != null) return self.language().text("Reloading", "刷新扩展");
        if (self.req_outcome_reconcile != null) return self.language().text("Checking", "核对工具结果");
        return null;
    }

    pub fn currentAction(self: *const TuiAppState) ?[]const u8 {
        if (self.pending_approval != null) return self.language().text("Approval", "等待授权");
        if (self.pending_question != null) return self.language().text("Question", "等待回答");
        const active = self.md.active_tools.items;
        if (active.len > 0) {
            const i = active[active.len - 1].line_idx;
            if (i < self.md.lines.items.len) return md_mod.toolAction(self.language(), self.md.lines.items[i].text);
        }
        if (self.md.active_thinking_seg != null) return md_mod.thinking(self.language());
        if (!self.is_running) return self.pendingAction();
        if (self.focus_layout) return null; // The transcript already shows progress.
        if (self.decode_start_ms != null) return self.language().text("Replying", "生成回复");
        return self.language().text("Waiting", "等待响应");
    }

    pub fn settingsOverlay(self: *const TuiAppState) bool {
        return self.focus_layout and self.panel.open and self.pending_question == null and self.pending_approval == null and
            !self.agents_modal_open and self.review_line == null and !self.rewind_panel_open and
            (!self.editingProviderSetup() or self.connection.editing or self.connection.from_settings);
    }

    pub fn isModalOpen(self: *const TuiAppState) bool {
        return self.preview != null or self.review_line != null or self.pending_question != null or
            self.pending_approval != null or
            self.agents_modal_open or
            self.panel.open or
            self.rewind_panel_open;
    }

    pub fn rootSessionId(self: *const TuiAppState) []const u8 {
        return self.root_session_id_buf[0..self.root_session_id_len];
    }

    /// `sid` is copied into internal fixed storage (`copied_by_callee`).
    pub fn setRootSessionId(self: *TuiAppState, sid: []const u8) void {
        const n = @min(sid.len, self.root_session_id_buf.len);
        @memcpy(self.root_session_id_buf[0..n], sid[0..n]);
        self.root_session_id_len = n;
    }

    pub fn isChildSessionId(self: *const TuiAppState, sid: []const u8) bool {
        if (sid.len == 0) return false;
        const rsid = self.rootSessionId();
        if (rsid.len > 0 and std.mem.eql(u8, sid, rsid)) return false;
        return self.findSubagent(sid) != null;
    }

    pub fn clearSubagents(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.subagents.items) |*s| s.deinit(alloc);
        self.subagents.clearRetainingCapacity();
        self.subagents_gen +%= 1;
    }

    /// `session_id` is borrowed_in_cb; returned pointer borrows into `self.subagents` until next mutation.
    pub fn findSubagent(self: *const TuiAppState, session_id: []const u8) ?*const SubagentInfo {
        for (self.subagents.items) |*s| {
            if (std.mem.eql(u8, s.session_id, session_id)) return s;
        }
        return null;
    }

    /// `session_id` is borrowed_in_cb; returned pointer borrows into `self.subagents` until next mutation.
    pub fn findSubagentMut(self: *TuiAppState, session_id: []const u8) ?*SubagentInfo {
        for (self.subagents.items) |*s| {
            if (std.mem.eql(u8, s.session_id, session_id)) return s;
        }
        return null;
    }

    pub fn activeSubagentCount(self: *const TuiAppState) usize {
        var n: usize = 0;
        for (self.subagents.items) |s| {
            if (s.status.isActive()) n += 1;
        }
        return n;
    }

    pub const SubagentUpsert = struct {
        session_id: []const u8,
        parent_session_id: ?[]const u8 = null,
        role: ?[]const u8 = null,
        objective: ?[]const u8 = null,
        isolation: ?[]const u8 = null,
        call_id: ?[]const u8 = null,
        summary: ?[]const u8 = null,
        status: ?SubagentStatus = null,
        background: ?bool = null,
        steps: ?u32 = null,
        tokens: ?u64 = null,
        elapsed_ms: ?u64 = null,
    };

    fn replaceOwnedField(alloc: std.mem.Allocator, dst: *[]u8, val: []const u8) !void {
        if (std.mem.eql(u8, dst.*, val)) return;
        const copy = try alloc.dupe(u8, val);
        alloc.free(dst.*);
        dst.* = copy;
    }

    /// `upd` strings are `copied_by_callee` into `self.subagents` with `alloc`.
    pub fn upsertSubagent(self: *TuiAppState, alloc: std.mem.Allocator, upd: SubagentUpsert) !void {
        if (upd.session_id.len == 0) return;
        const now_ms: i64 = if (self.io_opt) |io| nowTuiMs(io) else 0;
        if (self.root_session_id_len == 0) {
            if (upd.parent_session_id) |psid| {
                if (psid.len > 0 and self.findSubagent(psid) == null) {
                    self.setRootSessionId(psid);
                }
            }
        }
        if (self.findSubagentMut(upd.session_id)) |existing| {
            if (upd.parent_session_id) |v| if (v.len > 0) try replaceOwnedField(alloc, &existing.parent_session_id, v);
            if (upd.role) |v| if (v.len > 0) try replaceOwnedField(alloc, &existing.role, v);
            if (upd.objective) |v| if (v.len > 0) try replaceOwnedField(alloc, &existing.objective, v);
            if (upd.isolation) |v| if (v.len > 0) try replaceOwnedField(alloc, &existing.isolation, v);
            if (upd.call_id) |v| if (v.len > 0) try replaceOwnedField(alloc, &existing.call_id, v);
            if (upd.summary) |v| try replaceOwnedField(alloc, &existing.summary, v);
            if (upd.status) |st| existing.status = st;
            if (upd.background) |bg| existing.background = bg;
            if (upd.steps) |stps| existing.steps = stps;
            if (upd.tokens) |tok| existing.tokens = tok;
            if (upd.elapsed_ms) |em| existing.elapsed_ms = em;
            existing.updated_ms = now_ms;
            if (self.child_view.active and std.mem.eql(u8, self.child_view.sessionId(), existing.session_id)) {
                self.child_view.status = existing.status;
                if (existing.summary.len > 0) {
                    const sn = @min(existing.summary.len, self.child_view.summary_buf.len);
                    @memcpy(self.child_view.summary_buf[0..sn], existing.summary[0..sn]);
                    self.child_view.summary_len = sn;
                }
            }
            self.subagents_gen +%= 1;
            self.row_cache.invalidate();
            return;
        }

        const sid = try alloc.dupe(u8, upd.session_id);
        errdefer alloc.free(sid);
        const psid = try alloc.dupe(u8, upd.parent_session_id orelse self.rootSessionId());
        errdefer alloc.free(psid);
        const role = try alloc.dupe(u8, upd.role orelse "agent");
        errdefer alloc.free(role);
        const obj = try alloc.dupe(u8, upd.objective orelse "");
        errdefer alloc.free(obj);
        const iso = try alloc.dupe(u8, upd.isolation orelse "");
        errdefer alloc.free(iso);
        const cid = try alloc.dupe(u8, upd.call_id orelse "");
        errdefer alloc.free(cid);
        const sum = try alloc.dupe(u8, upd.summary orelse "");
        errdefer alloc.free(sum);

        try self.subagents.append(alloc, .{
            .session_id = sid,
            .parent_session_id = psid,
            .role = role,
            .objective = obj,
            .isolation = iso,
            .call_id = cid,
            .summary = sum,
            .status = upd.status orelse .running,
            .background = upd.background orelse false,
            .steps = upd.steps orelse 0,
            .tokens = upd.tokens orelse 0,
            .elapsed_ms = upd.elapsed_ms orelse 0,
            .turn_num = self.md.turn_starts.items.len,
            .started_ms = now_ms,
            .updated_ms = now_ms,
        });
        self.subagents_gen +%= 1;
        self.row_cache.invalidate();
    }

    pub fn enterChildView(self: *TuiAppState, alloc: std.mem.Allocator, sub: SubagentInfo) void {
        self.child_view.deinit(alloc);
        self.child_view.active = true;
        self.child_view.loading = true;
        self.child_view.status = sub.status;
        self.child_view.md.io_opt = self.io_opt;
        const sn = @min(sub.session_id.len, self.child_view.session_id_buf.len);
        @memcpy(self.child_view.session_id_buf[0..sn], sub.session_id[0..sn]);
        self.child_view.session_id_len = sn;
        const rn = @min(sub.role.len, self.child_view.role_buf.len);
        @memcpy(self.child_view.role_buf[0..rn], sub.role[0..rn]);
        self.child_view.role_len = rn;
        const on = @min(sub.objective.len, self.child_view.objective_buf.len);
        @memcpy(self.child_view.objective_buf[0..on], sub.objective[0..on]);
        self.child_view.objective_len = on;
        const mn = @min(sub.summary.len, self.child_view.summary_buf.len);
        @memcpy(self.child_view.summary_buf[0..mn], sub.summary[0..mn]);
        self.child_view.summary_len = mn;
    }

    pub fn exitChildView(self: *TuiAppState, alloc: std.mem.Allocator) void {
        self.child_view.deinit(alloc);
    }

    pub fn totalPendingInteractionsCount(self: *const TuiAppState) usize {
        var n: usize = self.interaction_queue.items.len;
        if (self.pending_approval != null or self.pending_question != null) n += 1;
        return n;
    }

    pub fn clearInteractionQueue(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.interaction_queue.items) |*qi| qi.deinit(alloc);
        self.interaction_queue.clearRetainingCapacity();
    }

    pub fn clearAllInteractions(self: *TuiAppState, alloc: std.mem.Allocator) void {
        self.pending_approval = null;
        self.presented_approval_id = null;
        self.presented_approval_seq = null;
        self.req_approval_resolve = null;
        self.approval_preview.clear();
        if (self.pending_question) |*pq| {
            pq.deinit(alloc);
            self.pending_question = null;
        }
        self.req_question_respond = null;
        self.clearInteractionQueue(alloc);
    }

    fn matchesApprovalTarget(
        self: *const TuiAppState,
        ap: *const PendingApproval,
        sid_opt: ?[]const u8,
        gen_opt: ?u32,
        approval_id: u64,
    ) bool {
        if (approval_id != 0 and ap.approval_id != approval_id) return false;
        if (gen_opt) |g| {
            if (ap.has_branch_generation and ap.branch_generation != g) return false;
        }
        if (sid_opt) |sid| {
            if (sid.len > 0) {
                if (ap.has_session_id) {
                    if (!std.mem.eql(u8, ap.sessionId(), sid)) return false;
                } else {
                    const rsid = self.rootSessionId();
                    if (rsid.len == 0 or !std.mem.eql(u8, sid, rsid)) return false;
                }
            }
        }
        return true;
    }

    fn matchesInteractionSession(self: *const TuiAppState, item_sid: []const u8, is_child: bool, target_sid: ?[]const u8) bool {
        if (target_sid) |sid| {
            if (sid.len > 0) {
                if (item_sid.len > 0) return std.mem.eql(u8, item_sid, sid);
                const rsid = self.rootSessionId();
                return !is_child and rsid.len > 0 and std.mem.eql(u8, rsid, sid);
            }
        }
        // Empty target_sid => root session
        return !is_child and (item_sid.len == 0 or (self.root_session_id_len > 0 and std.mem.eql(u8, item_sid, self.rootSessionId())));
    }

    pub fn promoteNextInteraction(self: *TuiAppState, alloc: std.mem.Allocator) void {
        if (self.pending_approval != null or self.pending_question != null) return;
        if (self.interaction_queue.items.len == 0) return;
        const next = self.interaction_queue.orderedRemove(0);
        switch (next) {
            .approval => |qa| {
                var ap = qa.item;
                ap.instance_seq = self.next_interaction_seq;
                self.next_interaction_seq +%= 1;
                self.presented_approval_id = null;
                self.presented_approval_seq = null;
                self.req_approval_resolve = null;
                self.pending_approval = ap;
                if (qa.preview_json) |pj| {
                    defer alloc.free(pj);
                    const parsed = std.json.parseFromSlice(std.json.Value, alloc, pj, .{ .ignore_unknown_fields = true }) catch null;
                    if (parsed) |pv| {
                        defer pv.deinit();
                        self.approval_preview.set(alloc, ap.approval_id, pv.value);
                    } else {
                        self.approval_preview.clear();
                    }
                } else {
                    self.approval_preview.clear();
                }
            },
            .question => |pq| {
                self.req_question_respond = null;
                self.pending_question = pq;
            },
        }
    }

    pub fn enqueueApproval(
        self: *TuiAppState,
        alloc: std.mem.Allocator,
        ap_in: PendingApproval,
        preview_val: ?std.json.Value,
    ) !void {
        var ap = ap_in;
        // Deduplicate by composite key (session_id, branch_generation, kind, approval_id)
        if (self.pending_approval) |*cur| {
            if (cur.approval_id == ap.approval_id and
                cur.branch_generation == ap.branch_generation and
                std.mem.eql(u8, cur.sessionId(), ap.sessionId()))
            {
                ap.instance_seq = cur.instance_seq;
                cur.* = ap;
                self.presented_approval_id = null;
                self.presented_approval_seq = null;
                self.approval_preview.set(alloc, ap.approval_id, preview_val);
                return;
            }
        }
        for (self.interaction_queue.items) |*qi| {
            if (qi.* == .approval) {
                const cur = &qi.approval.item;
                if (cur.approval_id == ap.approval_id and
                    cur.branch_generation == ap.branch_generation and
                    std.mem.eql(u8, cur.sessionId(), ap.sessionId()))
                {
                    if (qi.approval.preview_json) |old_pj| {
                        alloc.free(old_pj);
                        qi.approval.preview_json = null;
                    }
                    if (preview_val) |pv| {
                        qi.approval.preview_json = std.json.Stringify.valueAlloc(alloc, pv, .{}) catch null;
                    }
                    qi.approval.item = ap;
                    return;
                }
            }
        }

        if (self.pending_approval == null and self.pending_question == null) {
            ap.instance_seq = self.next_interaction_seq;
            self.next_interaction_seq +%= 1;
            self.presented_approval_id = null;
            self.presented_approval_seq = null;
            self.pending_approval = ap;
            self.approval_preview.set(alloc, ap.approval_id, preview_val);
            return;
        }

        const pjson: ?[]u8 = if (preview_val) |pv|
            std.json.Stringify.valueAlloc(alloc, pv, .{}) catch null
        else
            null;
        errdefer if (pjson) |pj| alloc.free(pj);
        try self.interaction_queue.append(alloc, .{ .approval = .{
            .item = ap,
            .preview_json = pjson,
        } });
    }

    pub fn enqueueQuestion(self: *TuiAppState, alloc: std.mem.Allocator, pq_in: PendingQuestion) !void {
        var pq = pq_in;
        if (self.pending_question) |*cur| {
            if (cur.branch_generation == pq.branch_generation and
                std.mem.eql(u8, cur.sessionId(), pq.sessionId()) and
                std.mem.eql(u8, cur.questionId(), pq.questionId()))
            {
                cur.deinit(alloc);
                cur.* = pq;
                return;
            }
        }
        for (self.interaction_queue.items) |*qi| {
            if (qi.* == .question) {
                const cur = &qi.question;
                if (cur.branch_generation == pq.branch_generation and
                    std.mem.eql(u8, cur.sessionId(), pq.sessionId()) and
                    std.mem.eql(u8, cur.questionId(), pq.questionId()))
                {
                    cur.deinit(alloc);
                    cur.* = pq;
                    return;
                }
            }
        }

        if (self.pending_approval == null and self.pending_question == null) {
            self.pending_question = pq;
            return;
        }

        errdefer pq.deinit(alloc);
        try self.interaction_queue.append(alloc, .{ .question = pq });
    }

    /// `sid_opt` is borrowed_in_cb for matching only; removed queue entries are freed with `alloc`.
    pub fn resolveMatchingApproval(
        self: *TuiAppState,
        alloc: std.mem.Allocator,
        sid_opt: ?[]const u8,
        gen_opt: ?u32,
        approval_id: u64,
    ) bool {
        if (self.pending_approval) |*ap| {
            if (self.matchesApprovalTarget(ap, sid_opt, gen_opt, approval_id)) {
                self.pending_approval = null;
                self.presented_approval_id = null;
                self.presented_approval_seq = null;
                self.req_approval_resolve = null;
                self.approval_preview.clear();
                self.promoteNextInteraction(alloc);
                return true;
            }
        }
        var i: usize = 0;
        while (i < self.interaction_queue.items.len) {
            if (self.interaction_queue.items[i] == .approval) {
                const ap = &self.interaction_queue.items[i].approval.item;
                if (self.matchesApprovalTarget(ap, sid_opt, gen_opt, approval_id)) {
                    var removed = self.interaction_queue.orderedRemove(i);
                    removed.deinit(alloc);
                    return true;
                }
            }
            i += 1;
        }
        return false;
    }

    /// `target_sid` is borrowed_in_cb for matching only; removed queue entries are freed with `alloc`.
    pub fn clearSessionInteractions(self: *TuiAppState, alloc: std.mem.Allocator, target_sid: ?[]const u8) void {
        var cleared_active = false;
        if (self.pending_approval) |*ap| {
            if (self.matchesInteractionSession(ap.sessionId(), ap.isChildSource(), target_sid)) {
                self.pending_approval = null;
                self.presented_approval_id = null;
                self.presented_approval_seq = null;
                self.req_approval_resolve = null;
                self.approval_preview.clear();
                cleared_active = true;
            }
        }
        if (self.pending_question) |*pq| {
            if (self.matchesInteractionSession(pq.sessionId(), pq.isChildSource(), target_sid)) {
                pq.deinit(alloc);
                self.pending_question = null;
                self.req_question_respond = null;
                cleared_active = true;
            }
        }
        var i: usize = 0;
        while (i < self.interaction_queue.items.len) {
            const qi = &self.interaction_queue.items[i];
            if (self.matchesInteractionSession(qi.sessionId(), qi.isChildSource(), target_sid)) {
                var removed = self.interaction_queue.orderedRemove(i);
                removed.deinit(alloc);
            } else {
                i += 1;
            }
        }
        if (cleared_active) {
            self.promoteNextInteraction(alloc);
        }
    }

    pub fn clearRetry(self: *TuiAppState, alloc: std.mem.Allocator) void {
        if (self.retry_prompt) |text| alloc.free(text);
        self.retry_prompt = null;
    }

    const ReviewDiff = struct { tool_target: []const u8, display_json: []const u8 };
    const SharedDiff = struct { index: usize, diff: ReviewDiff };

    pub fn reviewLen(self: *const TuiAppState) usize {
        return self.md.lines.items.len + self.shared_diffs.items.len;
    }

    /// Path and serialized hunks are copied_by_callee.
    pub fn addSharedDiff(self: *TuiAppState, alloc: std.mem.Allocator, path: []const u8, json: []const u8) !void {
        const target = try alloc.dupe(u8, path);
        errdefer alloc.free(target);
        const display = try alloc.dupe(u8, json);
        errdefer alloc.free(display);
        try self.shared_diffs.append(alloc, .{
            .index = self.reviewLen(),
            .diff = .{ .tool_target = target, .display_json = display },
        });
    }

    /// Convert a transcript hit to its position in the merged review order.
    pub fn reviewIndex(self: *const TuiAppState, line: usize) usize {
        var index = line;
        for (self.shared_diffs.items) |entry| {
            if (entry.index > index) break;
            index += 1;
        }
        return index;
    }

    /// Result is borrowed_in_cb from the transcript or a shared diff.
    pub fn reviewAt(self: *const TuiAppState, index: usize) ?ReviewDiff {
        const shared = self.shared_diffs.items;
        var lo: usize = 0;
        var hi = shared.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (shared[mid].index == index) return shared[mid].diff;
            if (shared[mid].index < index) lo = mid + 1 else hi = mid;
        }
        const li = index - lo;
        if (li >= self.md.lines.items.len) return null;
        const line = &self.md.lines.items[li];
        if (!line.hasReviewDiff()) return null;
        return .{ .tool_target = line.tool_target, .display_json = line.display_json };
    }

    pub fn clearDraftMemory(self: *TuiAppState, alloc: std.mem.Allocator) void {
        self.clearRetry(alloc);
        for (self.shared_diffs.items) |entry| {
            alloc.free(entry.diff.tool_target);
            alloc.free(entry.diff.display_json);
        }
        self.shared_diffs.deinit(alloc);
        self.shared_diffs = .empty;
        self.review_line = null;
        self.stash.deinit(alloc);
        self.command_origin.deinit(alloc);
        self.queue_draft.deinit(alloc);
        if (self.removed_queue) |removed| removed.deinit(alloc);
        self.removed_queue = null;
        self.editing_queue = false;
        self.queue_action = .follow_up;
        self.queue_cancel_id = 0;
        self.queue_cancel_digest = null;
        self.queue_waiting = false;
        self.queue_from_snapshot = false;
        self.queue_resume_digest = null;
    }

    pub fn clearComposerDraft(self: *TuiAppState, alloc: std.mem.Allocator) void {
        self.completed_action = null;
        self.composer.clearRetainingCapacity();
        self.composer_view_top = 0;
        self.composer_view_left = 0;
        self.clearPastes(alloc);
        self.accepted_at_spans.clearRetainingCapacity();
        self.cursor = 0;
        self.history_idx = null;
        self.history_draft.clearRetainingCapacity();
        self.cancelSlashConfirmation();
        self.slash_popup_dismissed = false;
        self.slash_popup_vp = .{};
        self.slash_arg_dismissed = false;
        self.slash_arg_vp.selected = 0;
        self.slash_arg_vp.scroll_offset = 0;
        self.at_popup_dismissed = false;
        self.at_popup_vp.selected = 0;
        self.at_popup_vp.scroll_offset = 0;
    }

    pub fn setPendingTurnPrompt(self: *TuiAppState, alloc: std.mem.Allocator, prompt: []const u8) !void {
        if (self.pending_turn_prompt) |old| {
            alloc.free(old);
            self.pending_turn_prompt = null;
        }
        self.pending_turn_prompt = try alloc.dupe(u8, prompt);
    }

    fn hashQueueItem(h: *std.crypto.hash.sha2.Sha256, item: *const comp.QueueItem) void {
        const mode_byte: [1]u8 = .{@backingInt(item.mode)};
        h.update(&std.mem.toBytes(item.server_id));
        h.update(&mode_byte);
        h.update(&std.mem.toBytes(@as(u64, item.text.len)));
        h.update(item.text);
    }

    pub fn queueItemDigest(item: *const comp.QueueItem) [32]u8 {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        hashQueueItem(&h, item);
        var out: [32]u8 = undefined;
        h.final(&out);
        return out;
    }

    pub fn queueItemsDigest(queue: *const comp.RunningQueue) [32]u8 {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        const count_bytes = std.mem.toBytes(@as(u64, queue.items.items.len));
        h.update(&count_bytes);
        for (queue.items.items) |*item| hashQueueItem(&h, item);
        var out: [32]u8 = undefined;
        h.final(&out);
        return out;
    }

    pub fn clearPendingTurnPrompt(self: *TuiAppState, alloc: std.mem.Allocator) void {
        if (self.pending_turn_prompt) |old| {
            alloc.free(old);
            self.pending_turn_prompt = null;
        }
    }

    pub fn clearPendingFollowUpInject(self: *TuiAppState, alloc: std.mem.Allocator) void {
        if (self.pending_follow_up_inject) |old| {
            alloc.free(old);
            self.pending_follow_up_inject = null;
        }
    }

    pub fn clearLocalQueuedPrompts(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.local_queued_prompts.items) |entry| alloc.free(entry.text);
        self.local_queued_prompts.clearRetainingCapacity();
    }

    pub fn rememberLocalQueuedPrompt(self: *TuiAppState, alloc: std.mem.Allocator, text: []const u8) !void {
        if (text.len == 0) return;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
        for (self.local_queued_prompts.items) |entry| {
            if (std.mem.eql(u8, &entry.sha256, &digest)) return;
        }
        const owned = try alloc.dupe(u8, text);
        errdefer alloc.free(owned);
        try self.local_queued_prompts.ensureUnusedCapacity(alloc, 1);
        if (self.local_queued_prompts.items.len >= 64) {
            const evicted = self.local_queued_prompts.orderedRemove(0);
            alloc.free(evicted.text);
        }
        self.local_queued_prompts.appendAssumeCapacity(.{ .sha256 = digest, .text = owned });
    }

    pub fn sha256HexMatchesDigest(digest: [32]u8, hex: []const u8) bool {
        if (hex.len != 64) return false;
        const expected_hex = std.fmt.bytesToHex(digest, .lower);
        return std.mem.eql(u8, hex, &expected_hex);
    }

    pub fn sha256HexMatchesText(text: []const u8, hex: []const u8) bool {
        if (hex.len != 64) return false;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
        return sha256HexMatchesDigest(digest, hex);
    }

    pub fn peekLocalQueuedPrompt(self: *const TuiAppState, sha_hex_opt: ?[]const u8) ?[]const u8 {
        const sha = sha_hex_opt orelse return null;
        if (sha.len != 64) return null;
        var idx = self.local_queued_prompts.items.len;
        while (idx > 0) {
            idx -= 1;
            const entry = self.local_queued_prompts.items[idx];
            if (sha256HexMatchesDigest(entry.sha256, sha)) return entry.text;
        }
        return null;
    }

    /// Only a clean finish and explicit refusal permit automatic delivery.
    pub fn requeueSteers(state: *TuiAppState, l0: std.mem.Allocator) !void {
        const pending = &state.pending_steers;
        const count = pending.items.items.len;
        if (count == 0 or state.req_turn_inject != null) return;
        const queue = &state.queue;
        try queue.items.insertSlice(l0, 0, pending.items.items);
        if (queue.focused and queue.items.items.len > count) queue.viewport.selected += count;
        queue.viewport.total_items = queue.items.items.len;
        queue.viewport.ensureVisible(4);
        pending.items.clearRetainingCapacity(); // owned_transfer to the regular queue
        pending.clear(l0);
    }

    pub fn clearPendingSteers(self: *TuiAppState, alloc: std.mem.Allocator) void {
        self.req_turn_inject = null;
        self.inject_follow_up = false;
        self.pending_send_req_id = 0;
        self.req_queue_receipt = null;
        self.pending_turn_prompt_sha256 = null;
        self.clearPendingFollowUpInject(alloc);
        self.awaiting_turn_start = false;
        self.deferred_turn_stop = false;
        self.preceding_turn = null;
        self.steer_draft_pending = false;
        self.queue_recovery_pending = false;
        self.pending_steers.clear(alloc);
    }

    /// Failed injections go directly to the user's draft. During queue
    /// editing the composer belongs to the selected item, so use its parked
    /// counterpart. Never put an uncertain instruction in the send queue.
    pub fn restoreSteerDraft(self: *TuiAppState, alloc: std.mem.Allocator) !void {
        self.steer_draft_pending = false;
        const text = (try comp.drainFollowUps(&self.pending_steers, alloc)) orelse return;
        defer alloc.free(text);
        try self.appendReturnedDraft(alloc, text);
    }

    pub fn appendReturnedDraft(self: *TuiAppState, alloc: std.mem.Allocator, text: []const u8) !void {
        if (self.editing_queue) {
            try comp.appendDraftBlock(&self.queue_draft.text, alloc, text);
            self.queue_draft.cursor = self.queue_draft.text.items.len;
            self.queue_draft.completed_action = null;
            return;
        }
        self.command_origin.deinit(alloc);
        self.completed_action = null;
        try comp.appendDraftBlock(&self.composer, alloc, text);
        self.cursor = self.composer.items.len;
        self.history_idx = null;
        self.unknown_slash_confirm_hash = 0;
        self.slash_popup_dismissed = false;
        self.slash_arg_dismissed = false;
        self.at_popup_dismissed = false;
    }

    pub fn reapOpenChildren(self: *TuiAppState) void {
        var i = self.open_child_pids.items.len;
        while (i > 0) {
            i -= 1;
            const pid = self.open_child_pids.items[i];
            var status: if (builtin.link_libc) c_int else i32 = undefined;
            const rc = std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG);
            const eno = std.posix.errno(rc);
            if ((eno == .SUCCESS and rc > 0) or eno == .CHILD) {
                _ = self.open_child_pids.swapRemove(i);
            }
        }
    }

    pub fn captureModelProviderSnapshot(self: *const TuiAppState) ModelProviderSnapshot {
        var snap: ModelProviderSnapshot = .{
            .selected_provider_idx = self.selected_provider_idx,
            .selected_model_idx = self.selected_model_idx,
            .has_api_key = self.has_api_key,
            .context_window = self.active_context_window,
            .max_output_tokens = self.active_max_output_tokens,
            .supports_vision = self.active_supports_vision,
            .supports_reasoning = self.active_supports_reasoning,
            .effort_idx = self.panel.field(.effort).selected_opt,
            .valid = true,
        };
        const prov = self.activeProvider();
        const pn = @min(prov.len, snap.provider_buf.len);
        @memcpy(snap.provider_buf[0..pn], prov[0..pn]);
        snap.provider_len = pn;

        const mod = self.activeModel();
        const mn = @min(mod.len, snap.model_buf.len);
        @memcpy(snap.model_buf[0..mn], mod[0..mn]);
        snap.model_len = mn;

        const mspec = self.activeModelSpec();
        const msn = @min(mspec.len, snap.model_spec_buf.len);
        @memcpy(snap.model_spec_buf[0..msn], mspec[0..msn]);
        snap.model_spec_len = msn;

        const burl = self.activeBaseUrl();
        const bn = @min(burl.len, snap.base_url_buf.len);
        @memcpy(snap.base_url_buf[0..bn], burl[0..bn]);
        snap.base_url_len = bn;
        return snap;
    }

    pub fn commitModelProviderSnapshot(self: *TuiAppState) void {
        self.committed_model_snap = self.captureModelProviderSnapshot();
        self.has_prev_model = false;
    }

    pub fn restoreModelProviderSnapshot(self: *TuiAppState, snap: ModelProviderSnapshot) void {
        if (!snap.valid) return;
        self.setActiveProviderBuf(snap.provider_buf[0..snap.provider_len]);
        self.setActiveModelBuf(snap.model_buf[0..snap.model_len]);
        self.setActiveModelSpecBuf(snap.model_spec_buf[0..snap.model_spec_len]);
        self.setBaseUrlBuf(snap.base_url_buf[0..snap.base_url_len]);
        self.selected_provider_idx = snap.selected_provider_idx;
        self.selected_model_idx = snap.selected_model_idx;
        self.has_api_key = snap.has_api_key;
        self.active_context_window = snap.context_window;
        self.active_max_output_tokens = snap.max_output_tokens;
        self.active_supports_vision = snap.supports_vision;
        self.active_supports_reasoning = snap.supports_reasoning;
        const ef = self.panel.fieldPtr(.effort);
        ef.selected_opt = @min(snap.effort_idx, ef.options.len -| 1);
        self.committed_effort_opt = ef.selected_opt;
        self.refreshCapsSummary();
    }

    pub fn savePrevModelForRollback(self: *TuiAppState) void {
        if (self.pending_model_req_id == null and self.pending_provider_req_id == null) {
            self.committed_model_snap = self.captureModelProviderSnapshot();
        }
        const cur = self.activeModel();
        const len = @min(cur.len, self.prev_model_buf.len);
        @memcpy(self.prev_model_buf[0..len], cur[0..len]);
        self.prev_model_len = len;
        const cur_spec = self.activeModelSpec();
        const spec_len = @min(cur_spec.len, self.prev_model_spec_buf.len);
        @memcpy(self.prev_model_spec_buf[0..spec_len], cur_spec[0..spec_len]);
        self.prev_model_spec_len = spec_len;
        self.prev_effort_idx = self.panel.field(.effort).selected_opt;
        self.has_prev_model = true;
    }

    pub fn rollbackPrevModel(self: *TuiAppState) void {
        if (self.committed_model_snap.valid) {
            self.restoreModelProviderSnapshot(self.committed_model_snap);
            self.has_prev_model = false;
            return;
        }
        if (!self.has_prev_model) return;
        self.setActiveModelBuf(self.prev_model_buf[0..self.prev_model_len]);
        self.setActiveModelSpecBuf(self.prev_model_spec_buf[0..self.prev_model_spec_len]);
        const ef = self.panel.fieldPtr(.effort);
        ef.selected_opt = @min(self.prev_effort_idx, ef.options.len -| 1);
        self.syncSelectionToActiveModel();
        self.has_prev_model = false;
    }

    pub fn setAtRequestedQuery(self: *TuiAppState, q: []const u8) void {
        const n = @min(q.len, self.at_requested_query_buf.len);
        @memcpy(self.at_requested_query_buf[0..n], q[0..n]);
        self.at_requested_query_len = n;
    }

    pub fn atRequestedQuery(self: *const TuiAppState) []const u8 {
        return self.at_requested_query_buf[0..self.at_requested_query_len];
    }

    pub fn setAtLatestQuery(self: *TuiAppState, q: []const u8) void {
        const n = @min(q.len, self.at_latest_query_buf.len);
        @memcpy(self.at_latest_query_buf[0..n], q[0..n]);
        self.at_latest_query_len = n;
    }

    pub fn atLatestQuery(self: *const TuiAppState) []const u8 {
        return self.at_latest_query_buf[0..self.at_latest_query_len];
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
            self.invalidatePathCache();
        }
        @memcpy(self.workspace_abs_buf[0..n], src[0..n]);
        self.workspace_abs_len = n;
    }

    /// Read the checked-out branch once on entry. The view never runs Git or
    /// reads files while typing. A detached HEAD or absent repository is fine.
    pub fn loadWorkspaceBranch(self: *TuiAppState, io: std.Io, dir: std.Io.Dir) void {
        self.workspace_branch_len = 0;
        const marker = dir.statFile(io, ".git", .{ .follow_symlinks = false }) catch return;
        var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
        const gitdir = switch (marker.kind) {
            .directory => ".git",
            .file => blk: {
                const pointer = dir.readFile(io, ".git", &buf) catch return;
                const prefix = "gitdir: ";
                if (pointer.len == buf.len or !std.mem.startsWith(u8, pointer, prefix)) return;
                const path = std.mem.trimEnd(u8, pointer[prefix.len..], "\r\n");
                if (path.len == 0 or std.mem.findAny(u8, path, "\x00\r\n") != null) return;
                break :blk path;
            },
            else => return,
        };
        const meta = dir.openDir(io, gitdir, .{}) catch return;
        defer meta.close(io);
        const head = meta.statFile(io, "HEAD", .{ .follow_symlinks = false }) catch return;
        if (head.kind != .file) return;
        const data = meta.readFile(io, "HEAD", &buf) catch return;
        const prefix = "ref: refs/heads/";
        if (!std.mem.startsWith(u8, data, prefix)) return;
        const name = std.mem.trimEnd(u8, data[prefix.len..], "\r\n");
        if (name.len > self.workspace_branch_buf.len or !std.unicode.utf8ValidateSlice(name)) return;
        for (name) |ch| if (ch < 0x20 or ch == 0x7f) return;
        @memcpy(self.workspace_branch_buf[0..name.len], name);
        self.workspace_branch_len = name.len;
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

    pub fn clearFoldOverrides(self: *TuiAppState) void {
        if (self.fold_motion != null or self.fold_overrides.count() > 0) {
            self.fold_motion = null;
            self.fold_overrides.clearRetainingCapacity();
            self.fold_override_gen +%= 1;
        }
    }

    pub fn setGlobalDetailFold(self: *TuiAppState, fold: GlobalDetailFold) void {
        self.global_detail_fold = fold;
        self.details_expanded = (fold == .expanded);
        // Every layout cache keys on this generation. Keep the last frame
        // readable until Ctrl+O has located the on-screen disclosure.
        self.fold_override_gen +%= 1;
    }

    pub fn effectiveDefaultExpanded(self: *const TuiAppState, cat_details: theme.TimelineExpansion) bool {
        if (self.fold_motion) |m| {
            if (m.global and !m.opening) return true;
        }
        return switch (self.global_detail_fold) {
            .inherit => cat_details == .expanded,
            .collapsed => false,
            .expanded => true,
        };
    }

    /// Prunes fold overrides (and focus_key) belonging to lines discarded during retry/attempt rollback.
    pub fn pruneDiscardedFoldOverrides(self: *TuiAppState) void {
        if (self.md.attempt_line_mark >= self.md.lines.items.len) return;
        var changed = false;
        const tags = [_]u8{ 2, 3, 4, 5, 6 };
        for (self.md.attempt_line_mark..self.md.lines.items.len) |li| {
            const sid = self.md.lines.items[li].stable_id;
            for (tags) |tag| {
                // An index is only a fallback. Removing both keys can erase a
                // surviving prompt whose stable id happens to equal this index.
                const id = if (sid != 0) sid else @as(u64, li);
                const key = (@as(u64, tag) << 48) | (id & 0x0000_FFFF_FFFF_FFFF);
                if (self.fold_overrides.remove(key)) changed = true;
                if (self.focus_key == key) self.focus_key = null;
            }
        }
        if (changed) self.fold_override_gen +%= 1;
    }

    fn usesTemporaryFold(self: *const TuiAppState, key: u64) bool {
        // Ctrl+O covers activity groups, thoughts, tools and their output.
        // The optional long-message preview has its own limit.
        const tag = key >> 48;
        return self.focus_layout and self.global_detail_fold != .inherit and tag >= 2 and tag <= 5;
    }

    pub fn foldOverride(self: *const TuiAppState, key: u64) ?bool {
        const item = self.fold_overrides.get(key) orelse return null;
        return if (self.usesTemporaryFold(key)) item.temporary else item.base;
    }

    pub fn cycleDetailFold(self: *TuiAppState) void {
        if (self.focus_layout and self.global_detail_fold != .inherit) {
            var it = self.fold_overrides.valueIterator();
            while (it.next()) |item| item.temporary = null;
        }
        self.setGlobalDetailFold(switch (self.global_detail_fold) {
            .inherit => .expanded,
            .expanded => .collapsed,
            .collapsed => .inherit,
        });
    }

    pub fn completingDraft(self: *const TuiAppState) bool {
        return isSlashPopupOpen(self) or isSlashArgPopupOpen(self) or isAtPopupOpen(self);
    }

    pub fn clearMousePress(self: *TuiAppState) void {
        self.mouse_press_col = null;
        self.mouse_press_row = null;
        self.mouse_drag_moved = false;
    }

    pub fn toggleFoldOverride(self: *TuiAppState, alloc: std.mem.Allocator, key: u64, current_folded: bool) !void {
        const entry = try self.fold_overrides.getOrPut(alloc, key);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        if (self.usesTemporaryFold(key)) {
            entry.value_ptr.temporary = !current_folded;
        } else {
            entry.value_ptr.base = !current_folded;
        }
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
        var next_list: std.ArrayList(AtCandidate) = .empty;
        errdefer next_list.deinit(alloc);

        var kept_count: usize = 0;
        for (self.at_candidates.items) |c| {
            if (c.kind != kind) kept_count += 1;
        }
        try next_list.ensureTotalCapacity(alloc, items.len + kept_count);

        var skill_count: usize = 0;
        if (kind == .skill) {
            for (items) |it| next_list.appendAssumeCapacity(it);
            for (self.at_candidates.items) |c| {
                if (c.kind != kind) next_list.appendAssumeCapacity(c);
            }
            skill_count = items.len;
        } else {
            for (self.at_candidates.items) |c| {
                if (c.kind != kind) {
                    next_list.appendAssumeCapacity(c);
                    if (c.kind == .skill) skill_count += 1;
                }
            }
            for (items) |it| next_list.appendAssumeCapacity(it);
        }

        // Commit point: all allocations succeeded; swap before freeing old items.
        for (self.at_candidates.items) |c| {
            if (c.kind == kind) {
                alloc.free(c.name);
                if (c.description.len > 0) alloc.free(c.description);
            }
        }
        self.at_candidates.deinit(alloc);
        self.at_candidates = next_list;
        self.at_skill_count = skill_count;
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
        // Keep profiles independent so switching layouts cannot overwrite existing preferences.
        const filename = if (self.focus_layout) "timeline-focus.json" else "timeline.json";
        if (self.focus_layout) self.timeline_prefs = focus_defaults;
        var tl_buf: [std.fs.max_path_bytes]u8 = undefined;
        const tl_p: []const u8 = if (env_map.get("ZBIT_CONFIG_DIR")) |dir| blk: {
            if (dir.len == 0) break :blk "";
            const trimmed = std.mem.trimEnd(u8, dir, "/");
            const base = if (trimmed.len > 0) trimmed else "/";
            break :blk std.fmt.bufPrint(&tl_buf, "{s}/{s}", .{ base, filename }) catch "";
        } else if (env_map.get("HOME")) |home| blk: {
            if (home.len == 0) break :blk "";
            const trimmed = std.mem.trimEnd(u8, home, "/");
            const base = if (trimmed.len > 0) trimmed else "";
            break :blk std.fmt.bufPrint(&tl_buf, "{s}/.config/zbit/{s}", .{ base, filename }) catch "";
        } else "";
        if (tl_p.len == 0) return;
        self.setTimelinePrefsPath(tl_p);
        if (std.fs.path.dirname(tl_p)) |dir| self.model_picker.load(l0, io, dir);
        self.loadTimelinePrefsFromDisk(l0, io);
    }

    pub const focus_defaults: theme.TimelinePrefs = .{ .fold_long_messages = true, .changed_files = true };

    pub fn timelineSource(self: *const TuiAppState) []const u8 {
        if (self.timeline_save_failed) return "Save failed";
        if (self.timeline_prefs_dirty) return "Unsaved";
        if (self.timeline_saved) |saved| {
            if (std.meta.eql(saved, self.timeline_prefs)) return "Saved";
        }
        return "Base view";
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
        self.timeline_saved = self.timeline_prefs;
        self.bumpTimelinePrefs();
    }

    pub fn saveTimelinePrefsToDisk(self: *const TuiAppState, alloc: std.mem.Allocator, io: std.Io) !void {
        const path = self.timelinePrefsPath();
        if (path.len == 0) return error.MissingTimelinePrefsPath;
        const parent = std.fs.path.dirname(path) orelse ".";
        if (!std.mem.eql(u8, parent, ".")) {
            _ = try std.Io.Dir.createDirPathStatus(.cwd(), io, parent, .fromMode(0o700));
        }
        var w: std.Io.Writer.Allocating = .init(alloc);
        defer w.deinit();
        const p = self.timeline_prefs;
        try w.writer.print(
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
        });

        var dir = try std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true });
        defer dir.close(io);
        const base = std.fs.path.basename(path);
        var atomic = try dir.createFileAtomic(io, base, .{ .make_path = true, .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, w.written());
        try atomic.replace(io);
    }

    pub fn flushTimelinePrefsToDisk(self: *TuiAppState, alloc: std.mem.Allocator) bool {
        if (!self.timeline_prefs_dirty) return true;
        const io = self.io_opt orelse return false;
        self.saveTimelinePrefsToDisk(alloc, io) catch {
            self.timeline_save_failed = true;
            self.setNotice("failed to save timeline prefs");
            return false;
        };
        self.timeline_prefs_dirty = false;
        self.timeline_saved = self.timeline_prefs;
        if (self.timeline_save_failed) self.clearNoticeIf("failed to save timeline prefs");
        self.timeline_save_failed = false;
        return true;
    }

    pub fn clearHistory(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.history.items) |h| alloc.free(h);
        self.history.clearRetainingCapacity();
        self.history_head = 0;
        self.history_idx = null;
        self.history_draft.clearRetainingCapacity();
    }

    pub fn historyLen(self: *const TuiAppState) usize {
        return self.history.items.len;
    }

    pub fn historyAt(self: *const TuiAppState, idx: usize) []const u8 {
        const n = self.history.items.len;
        std.debug.assert(idx < n);
        return self.history.items[(self.history_head + idx) % n];
    }

    pub fn pushHistory(self: *TuiAppState, alloc: std.mem.Allocator, text: []const u8) !void {
        if (text.len == 0) return;
        const duped = try alloc.dupe(u8, text);
        if (self.history.items.len >= Layout.prompt_history_max) {
            alloc.free(self.history.items[self.history_head]);
            self.history.items[self.history_head] = duped;
            self.history_head = (self.history_head + 1) % self.history.items.len;
        } else {
            errdefer alloc.free(duped);
            try self.history.append(alloc, duped);
        }
        self.history_idx = null;
    }

    pub fn popLatestHistory(self: *TuiAppState, alloc: std.mem.Allocator) void {
        const n = self.history.items.len;
        if (n == 0) return;
        if (self.history_head == 0) {
            const last = self.history.pop().?;
            alloc.free(last);
        } else {
            const last_idx = (self.history_head + n - 1) % n;
            alloc.free(self.history.items[last_idx]);
            var i = last_idx;
            while (i + 1 < n) : (i += 1) {
                self.history.items[i] = self.history.items[i + 1];
            }
            self.history.items.len = n - 1;
            if (last_idx < self.history_head) {
                self.history_head -= 1;
            }
            if (self.history_head >= self.history.items.len) self.history_head = 0;
        }
        self.history_idx = null;
    }

    pub fn rememberModel(self: *TuiAppState, alloc: std.mem.Allocator, provider: []const u8, model: []const u8, favorite: bool) !void {
        const keys = if (favorite) &self.model_picker.favorites else &self.model_picker.recent;
        const index = ModelPicker.find(keys.*, provider, model);
        if (favorite and index != null) {
            alloc.free(keys.orderedRemove(index.?));
        } else {
            if (favorite and keys.items.len >= 32) {
                self.service_notice = self.language().text("Favorites full (32)", "收藏已满（32）");
                return;
            }
            if (index == 0) return;
            try keys.ensureUnusedCapacity(alloc, 1);
            const key = if (index) |idx| keys.orderedRemove(idx) else try alloc.print("{s}/{s}", .{ provider, model });
            keys.insertAssumeCapacity(0, key);
            if (!favorite and keys.items.len > 8) alloc.free(keys.pop().?);
        }
        const io = self.io_opt orelse return;
        const dir = std.fs.path.dirname(self.timelinePrefsPath()) orelse return;
        self.model_picker.save(alloc, io, dir) catch self.setNotice(self.language().text("Could not save model preferences", "模型偏好保存失败"));
    }

    pub fn settingLocked(self: *const TuiAppState, id: ConfigFieldId) bool {
        return (id != .view and self.panel.field(id).locked) or (id == .effort and !self.active_supports_reasoning);
    }

    // Follow discovery order, independent of recent-model sorting in the picker.
    pub fn adjacentModel(self: *const TuiAppState, backward: bool) ?usize {
        const models = self.models.items;
        const n = models.len;
        if (n == 0 or self.provider_setup != .configured) return null;
        var current = @min(self.selected_model_idx, n - 1);
        const cur_spec = self.activeModelSpec();
        const cur_wire = self.activeModel();
        const cur_prov = self.activeProvider();
        var has_spec_match = false;
        for (models) |cand| {
            const prov_ok = cand.provider_id.len == 0 or std.mem.eql(u8, cand.provider_id, cur_prov);
            if (prov_ok and modelRowMatchesSpec(cand, cur_spec, cur_wire)) {
                has_spec_match = true;
                break;
            }
        }
        const m = models[current];
        const cur_prov_ok = m.provider_id.len == 0 or std.mem.eql(u8, m.provider_id, cur_prov);
        var found = cur_prov_ok and if (has_spec_match)
            modelRowMatchesSpec(m, cur_spec, cur_wire)
        else
            modelRowMatchesWireFallback(m, cur_wire);
        if (!found) {
            for (models, 0..) |cand, i| {
                const cand_prov_ok = cand.provider_id.len == 0 or std.mem.eql(u8, cand.provider_id, cur_prov);
                const matches = cand_prov_ok and if (has_spec_match)
                    modelRowMatchesSpec(cand, cur_spec, cur_wire)
                else
                    modelRowMatchesWireFallback(cand, cur_wire);
                if (matches) {
                    current = i;
                    found = true;
                    break;
                }
            }
        }
        for (0..n) |step| {
            const offset = step + 1;
            const idx = if (!found) (if (backward) n - offset else step) else if (backward) (current + n - offset) % n else (current + offset) % n;
            const other = models[idx];
            const other_prov_ok = other.provider_id.len == 0 or std.mem.eql(u8, other.provider_id, cur_prov);
            const is_cur = other_prov_ok and if (has_spec_match)
                modelRowMatchesSpec(other, cur_spec, cur_wire)
            else
                modelRowMatchesWireFallback(other, cur_wire);
            if (is_cur) continue;
            for (self.providers.items) |p| {
                if (!p.enabled and std.mem.eql(u8, p.id, other.provider_id)) break;
            } else return idx;
        }
        return null;
    }

    pub fn canStepSetting(self: *const TuiAppState, id: ConfigFieldId) bool {
        if (!self.focus_layout or self.settingLocked(id)) return false;
        return switch (id) {
            .provider, .provider_base_url, .provider_api_key => false,
            .model => self.adjacentModel(false) != null,
            .view => self.timeline_prefs.detail.matchedPreset() != null,
            .effort => self.provider_setup == .configured and self.panel.field(id).options.len > 1,
            else => self.panel.field(id).options.len > 1,
        };
    }

    pub fn modelSearchOpen(self: *const TuiAppState) bool {
        return self.focus_layout and self.cfg_picker != null and self.cfg_picker.?.field == .model;
    }

    pub fn rebuildModelChoices(self: *TuiAppState, alloc: std.mem.Allocator, keep: ?usize) void {
        if (!self.modelSearchOpen()) return;
        const picker = &self.model_picker;
        const vp = &self.cfg_picker.?.vp;
        vp.* = .{};
        picker.choices.clearRetainingCapacity();
        picker.choices.ensureTotalCapacity(alloc, self.models.items.len) catch return;
        if (picker.filter != null and picker.filter.? >= self.providers.items.len) picker.filter = null;
        const query = std.mem.trim(u8, self.connection.query.items, " \t");
        for (self.models.items, 0..) |m, i| {
            if (picker.filter) |f| if (!std.mem.eql(u8, self.providers.items[f].id, m.provider_id)) continue;
            var match = true;
            var parts = std.mem.tokenizeAny(u8, query, " /");
            while (parts.next()) |word| {
                if (std.ascii.findIgnoreCase(m.id, word) != null or std.ascii.findIgnoreCase(m.provider_id, word) != null) continue;
                for (self.providers.items) |p| {
                    if (std.mem.eql(u8, p.id, m.provider_id) and std.ascii.findIgnoreCase(p.display_name, word) != null) break;
                } else {
                    match = false;
                    break;
                }
            }
            if (match) picker.choices.appendAssumeCapacity(.{ .index = i, .rank = picker.rank(m) });
        }
        std.mem.sortUnstable(ModelPicker.Choice, picker.choices.items, {}, ModelPicker.Choice.before);
        vp.total_items = picker.choices.items.len;
        if (keep) |idx| for (picker.choices.items, 0..) |item, i| {
            if (item.index == idx) {
                vp.selected = i;
                break;
            }
        };
    }

    pub fn clearProviders(self: *TuiAppState, alloc: std.mem.Allocator) void {
        for (self.providers.items) |p| {
            alloc.free(p.id);
            alloc.free(p.base_url);
            alloc.free(p.display_name);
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
            if (m.api_model_id.len > 0) alloc.free(m.api_model_id);
            alloc.free(m.provider_id);
        }
        self.models.clearRetainingCapacity();
    }

    pub fn setActiveModelBuf(self: *TuiAppState, id: []const u8) void {
        const len = @min(id.len, self.active_model_buf.len);
        @memcpy(self.active_model_buf[0..len], id[0..len]);
        self.active_model_len = len;
    }

    /// Copies up to `active_model_spec_buf.len` bytes from `id` (`copied_by_callee`, `self` and `id` are `borrowed_in_cb`).
    pub fn setActiveModelSpecBuf(self: *TuiAppState, id: []const u8) void {
        const len = @min(id.len, self.active_model_spec_buf.len);
        @memcpy(self.active_model_spec_buf[0..len], id[0..len]);
        self.active_model_spec_len = len;
    }

    pub fn beginMetrics(self: *TuiAppState) void {
        self.decode_start_ms = null;
        self.stream_bytes = 0;
        self.speed_estimated = false;
        self.tok_per_sec = 0;
        self.completion_tokens = 0;
        if (self.md.currentMetrics()) |m| {
            m.tracked = true;
            m.started_ms = self.md.currentMs();
            m.setModel(self.activeModel());
            if (self.is_running and self.md.turn_metrics.items.len > 1) {
                const prev = self.md.turn_metrics.items[self.md.turn_metrics.items.len - 2];
                if (prev.outcome == null and prev.started_ms != null) {
                    m.continues_previous = true;
                    m.server_turn = prev.server_turn;
                    m.last_accounted_seq = prev.last_accounted_seq;
                    m.last_unsequenced_end = prev.last_unsequenced_end;
                    m.started_ms = prev.started_ms;
                    m.tool_count = prev.tool_count;
                    if (prev.action == .tool) {
                        const start = self.md.turn_starts.items[self.md.turn_starts.items.len - 2];
                        const shift: isize = @intCast(self.md.last_turn_start_li - start);
                        if (prev.last_tool) |offset| m.last_tool = offset - shift;
                        m.action = .tool;
                    }
                    self.md.markAttemptBoundary();
                }
            }
        }
    }

    pub fn activeModel(self: *const TuiAppState) []const u8 {
        return if (self.active_model_len > 0) self.active_model_buf[0..self.active_model_len] else self.panel.currentModel();
    }

    /// Returns the active model spec slice (`borrowed_in_cb` view into `self`, valid until the next spec update).
    pub fn activeModelSpec(self: *const TuiAppState) []const u8 {
        return if (self.active_model_spec_len > 0) self.active_model_spec_buf[0..self.active_model_spec_len] else self.activeModel();
    }

    pub fn editingProviderSetup(self: *const TuiAppState) bool {
        return self.provider_setup != .configured and self.provider_setup != .deferred;
    }

    pub fn connectionInput(self: *TuiAppState) ?*std.ArrayList(u8) {
        return switch (self.provider_setup) {
            .name => &self.connection.target,
            .rename => &self.connection.query,
            .address => &self.connection.address,
            .key => &self.connection.key,
            .manual, .models => &self.connection.query,
            else => null,
        };
    }

    pub fn reuseKey(self: *const TuiAppState) bool {
        const form = &self.connection;
        if (form.secret().len > 0 or form.adding) return false;
        if (form.target.items.len > 0 and !std.mem.eql(u8, form.target.items, self.activeProvider())) {
            for (self.providers.items) |p| {
                if (std.mem.eql(u8, p.id, form.target.items)) return p.has_api_key and std.mem.eql(u8, p.base_url, form.url());
            }
            return false;
        }
        return self.has_api_key and ((self.key_from_env and self.activeBaseUrl().len == 0) or std.mem.eql(u8, self.activeBaseUrl(), form.url()));
    }

    pub fn connectionStep(self: *TuiAppState, step: ProviderStep) void {
        self.provider_setup = step;
        self.connection.problem = .none;
        self.connection.cursor = if (self.connectionInput()) |buf| buf.items.len else 0;
    }

    // Keep the composer and its cursor intact while the user connects a provider.
    pub fn requireProvider(self: *TuiAppState) bool {
        if (self.provider_setup == .configured) return false;
        if (self.provider_setup == .deferred) {
            self.revertSlashArgPreviews();
            self.panel.openTab(.config);
            self.cfg_picker = null;
            self.connectionStep(.choice);
        }
        return true;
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

    fn modelRowMatchesSpec(m: DiscoveredModelInfo, cur_spec: []const u8, cur_wire: []const u8) bool {
        if (!std.mem.eql(u8, m.id, cur_spec)) return false;
        if (std.mem.eql(u8, cur_spec, cur_wire) and m.api_model_id.len > 0 and !std.mem.eql(u8, m.api_model_id, cur_wire)) {
            return false;
        }
        return true;
    }

    fn modelRowMatchesWireFallback(m: DiscoveredModelInfo, cur_wire: []const u8) bool {
        if (!std.mem.eql(u8, m.id, cur_wire)) return false;
        if (m.api_model_id.len > 0 and !std.mem.eql(u8, m.api_model_id, cur_wire)) return false;
        return true;
    }

    /// Compute the target active model identifier (`activeModelSpec()` if present in `self.models`
    /// for `activeProvider()`, else wire-matched `activeModel()`) in one linear pass (`self` and
    /// returned slice are `borrowed_in_cb`).
    pub fn preferredActiveModelId(self: *const TuiAppState, require_exact_provider: bool) []const u8 {
        const cur_prov = self.activeProvider();
        const cur_spec = self.activeModelSpec();
        const cur_wire = self.activeModel();
        for (self.models.items) |m| {
            const prov_ok = if (require_exact_provider)
                std.mem.eql(u8, m.provider_id, cur_prov)
            else
                (m.provider_id.len == 0 or std.mem.eql(u8, m.provider_id, cur_prov));
            if (prov_ok and modelRowMatchesSpec(m, cur_spec, cur_wire)) {
                return cur_spec;
            }
        }
        for (self.models.items) |m| {
            const prov_ok = if (require_exact_provider)
                std.mem.eql(u8, m.provider_id, cur_prov)
            else
                (m.provider_id.len == 0 or std.mem.eql(u8, m.provider_id, cur_prov));
            if (prov_ok and modelRowMatchesWireFallback(m, cur_wire)) {
                return cur_wire;
            }
        }
        if (self.models.items.len == 0) {
            return if (cur_spec.len > 0) cur_spec else cur_wire;
        }
        return "";
    }

    /// O(1) comparison against a precomputed `preferredActiveModelId` target (`self`, `provider_id`, `model_id`, and `target_model_id` are `borrowed_in_cb`).
    pub fn isModelItemActiveWithTarget(
        self: *const TuiAppState,
        provider_id: []const u8,
        model_id: []const u8,
        target_model_id: []const u8,
        require_exact_provider: bool,
    ) bool {
        if (target_model_id.len == 0) return false;
        const cur_prov = self.activeProvider();
        if (require_exact_provider) {
            if (!std.mem.eql(u8, provider_id, cur_prov)) return false;
        } else if (provider_id.len > 0 and !std.mem.eql(u8, provider_id, cur_prov)) {
            return false;
        }
        return std.mem.eql(u8, model_id, target_model_id);
    }

    /// Spec-first active check matching `syncSelectionToActiveModel`, falling back to wire ID
    /// only when a catalog row matches `activeModel()` on both alias and wire `api_model_id`
    /// (`self`, `provider_id`, and `model_id` are `borrowed_in_cb`).
    pub fn isModelItemActive(self: *const TuiAppState, provider_id: []const u8, model_id: []const u8, require_exact_provider: bool) bool {
        const target = self.preferredActiveModelId(require_exact_provider);
        return self.isModelItemActiveWithTarget(provider_id, model_id, target, require_exact_provider);
    }

    /// Synchronize UI model selector index with active model/spec (`self` is `borrowed_in_cb`).
    pub fn syncSelectionToActiveModel(self: *TuiAppState) void {
        const cur_spec = self.activeModelSpec();
        const cur = self.activeModel();
        const cur_prov = self.activeProvider();
        for (self.models.items, 0..) |m, idx| {
            if (modelRowMatchesSpec(m, cur_spec, cur) and (m.provider_id.len == 0 or std.mem.eql(u8, m.provider_id, cur_prov))) {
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
        if (!std.mem.eql(u8, cur_spec, cur)) {
            for (self.models.items, 0..) |m, idx| {
                if (modelRowMatchesWireFallback(m, cur) and (m.provider_id.len == 0 or std.mem.eql(u8, m.provider_id, cur_prov))) {
                    self.selected_model_idx = idx;
                    self.refreshCapsSummary();
                    return;
                }
            }
        }
        self.selected_model_idx = 0;
        self.refreshCapsSummary();
    }

    pub fn refreshSystemTokensCache(self: *TuiAppState) void {
        self.cached_system_light = self.chrome.system_light;
        self.cached_system_bg = self.chrome.system_bg;
        self.cached_system_tokens = theme.terminalTokens(self.chrome.system_light, self.chrome.system_bg, self.indexed_colors);
    }

    pub fn systemPalette(self: *const TuiAppState) theme.ThemeTokens {
        if (self.cached_system_tokens) |tok| {
            if (tok.indexed == self.indexed_colors and self.cached_system_light == self.chrome.system_light and
                std.meta.eql(self.cached_system_bg, self.chrome.system_bg))
            {
                return tok;
            }
        }
        return theme.terminalTokens(self.chrome.system_light, self.chrome.system_bg, self.indexed_colors);
    }

    pub fn usesTerminalBackground(self: *const TuiAppState) bool {
        return !self.no_color and self.theme_mode == .system;
    }

    pub fn tokens(self: *const TuiAppState) theme.ThemeTokens {
        return self.tokensFor(self.theme_mode);
    }

    /// Live previews and the final screen share one resolved palette.
    pub fn tokensFor(self: *const TuiAppState, mode: ThemeMode) theme.ThemeTokens {
        if (self.no_color or mode == .no_color) return theme.themeTokens(.no_color);
        // Until OSC 11 answers, inherit both terminal colors. Guessing dark
        // here would paint a dark frame over a light terminal at startup.
        if (mode == .system) {
            if (self.chrome.system_bg == null) return theme.themeTokens(.no_color);
            const palette = self.systemPalette();
            return if (self.focus_layout) palette.forWorkbench() else palette;
        }
        return theme.namedTokens(mode, self.focus_layout, self.indexed_colors);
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
            self.effort_preview_orig_opt = self.committed_effort_opt;
            ef.selected_opt = @min(self.committed_effort_opt, ef.options.len - 1);
        }
        const target = @min(opt_idx, ef.options.len - 1);
        self.preview_effort_opt = target;
        ef.selected_opt = target;
    }

    pub fn revertEffortPreview(self: *TuiAppState) void {
        const orig = self.effort_preview_orig_opt orelse return;
        self.effort_preview_orig_opt = null;
        self.preview_effort_opt = null;
        const ef = self.panel.fieldPtr(.effort);
        if (ef.options.len == 0) return;
        ef.selected_opt = @min(orig, ef.options.len - 1);
    }

    pub fn previewPermOption(self: *TuiAppState, opt_idx: usize) void {
        const pf = self.panel.fieldPtr(.permission_mode);
        if (pf.options.len == 0) return;
        if (self.perm_preview_orig_opt == null) {
            self.perm_preview_orig_opt = self.committed_perm_opt;
            pf.selected_opt = @min(self.committed_perm_opt, pf.options.len - 1);
        }
        const target = @min(opt_idx, pf.options.len - 1);
        self.preview_perm_opt = target;
        pf.selected_opt = target;
    }

    pub fn revertPermPreview(self: *TuiAppState) void {
        const orig = self.perm_preview_orig_opt orelse return;
        self.perm_preview_orig_opt = null;
        self.preview_perm_opt = null;
        const pf = self.panel.fieldPtr(.permission_mode);
        if (pf.options.len == 0) return;
        pf.selected_opt = @min(orig, pf.options.len - 1);
    }

    pub fn beginViewPreview(self: *TuiAppState, alloc: std.mem.Allocator) void {
        const vf = self.panel.field(.view);
        if (self.view_preview_orig_opt == null) {
            self.view_preview_orig_opt = vf.selected_opt;
        }
        if (self.view_preview_snapshot == null) {
            var snap: ViewPreviewSnapshot = .{
                .selected_opt = vf.selected_opt,
                .view_mode = self.view_mode,
                .global_detail_fold = self.global_detail_fold,
                .details_expanded = self.details_expanded,
                .timeline_detail = self.timeline_prefs.detail,
            };
            snap.fold_overrides = self.fold_overrides.clone(alloc) catch .{};
            self.view_preview_snapshot = snap;
        }
    }

    pub fn commitViewPreview(self: *TuiAppState, alloc: std.mem.Allocator) void {
        self.view_preview_orig_opt = null;
        if (self.view_preview_snapshot) |*snap| {
            snap.deinit(alloc);
            self.view_preview_snapshot = null;
        }
    }

    pub fn previewViewOption(self: *TuiAppState, alloc: std.mem.Allocator, opt_idx: usize) void {
        const vf = self.panel.fieldPtr(.view);
        if (vf.options.len == 0) return;
        self.beginViewPreview(alloc);
        vf.selected_opt = @min(opt_idx, vf.options.len - 1);
        syncLocalStateFromPanelField(self, .view);
    }

    pub fn revertViewPreview(self: *TuiAppState, alloc: std.mem.Allocator) void {
        const orig = self.view_preview_orig_opt orelse {
            if (self.view_preview_snapshot) |*snap| {
                snap.deinit(alloc);
                self.view_preview_snapshot = null;
            }
            return;
        };
        self.view_preview_orig_opt = null;
        const vf = self.panel.fieldPtr(.view);
        if (self.view_preview_snapshot) |*snap| {
            if (vf.options.len > 0) {
                vf.selected_opt = @min(snap.selected_opt, vf.options.len - 1);
            }
            self.view_mode = snap.view_mode;
            self.global_detail_fold = snap.global_detail_fold;
            self.details_expanded = snap.details_expanded;
            self.timeline_prefs.detail = snap.timeline_detail;
            self.fold_overrides.deinit(alloc);
            self.fold_overrides = snap.fold_overrides;
            snap.fold_overrides = .{};
            self.view_preview_snapshot = null;
            self.fold_override_gen +%= 1;
            self.bumpTimelinePrefs();
            return;
        }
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
        self.preview_effort_opt = null;
        self.preview_perm_opt = null;
    }

    pub fn revertAllPreviews(self: *TuiAppState, alloc: std.mem.Allocator) void {
        self.revertSlashArgPreviews();
        self.revertViewPreview(alloc);
    }

    pub const NoticeKind = enum { message, routine, transient, preview };

    /// copied_by_callee. Untagged events include errors and confirmation prompts.
    pub fn insertImage(self: *TuiAppState, alloc: std.mem.Allocator, path: []const u8) !void {
        if (self.cursor > 0 and !std.ascii.isWhitespace(self.composer.items[self.cursor - 1]))
            try insertSanitizedText(alloc, self, " ");
        _ = try comp.applyAtCandidateTracked(alloc, &self.composer, &self.cursor, &self.accepted_at_spans, .{ .token_start = self.cursor, .query = "" }, path);
        self.imageHint();
    }

    pub const ImagePreview = struct {
        pub const width = 64;
        pub const height = 36;
        pixels: [height][width][3]u8,
        size: usize,
    };
    /// Explicit preview only. Decode the first frame using an optional local
    /// decoder. The anonymous fd avoids temporary files and external URLs.
    pub fn decodePreview(state: *TuiAppState, l0: std.mem.Allocator, io: std.Io, encoded: []const u8) !TuiAppState.ImagePreview {
        const decoder = std.base64.standard.Decoder;
        const len = try decoder.calcSizeForSlice(encoded);
        if (len < 24 or len > 4 * 1024 * 1024) return error.InvalidImage;
        const bytes = try l0.alloc(u8, len);
        errdefer l0.free(bytes);
        try decoder.decode(bytes, encoded);
        if (state.native_graphics and !state.no_color and std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) {
            state.pending_png = bytes;
            return .{ .size = len, .pixels = undefined };
        }
        if (comptime builtin.os.tag != .linux) return error.PreviewUnavailable;
        const format: []const u8 = switch (bytes[0]) {
            0x89 => "png_pipe",
            0xff => "jpeg_pipe",
            'G' => "gif",
            'R' => "webp_pipe",
            else => return error.InvalidImage,
        };
        const file: std.Io.File = .{ .handle = try std.posix.memfd_create("zbit-preview", std.posix.MFD.CLOEXEC), .flags = .{ .nonblocking = false } };
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        const name = try l0.print("/proc/{d}/fd/{d}", .{ std.os.linux.getpid(), file.handle });
        defer l0.free(name);
        var preview: TuiAppState.ImagePreview = .{ .size = len, .pixels = undefined };
        const pixels = std.mem.asBytes(&preview.pixels);
        const result = try std.process.run(l0, io, .{
            .argv = &.{ "ffmpeg", "-nostdin", "-v", "error", "-threads", "1", "-max_pixels", "40000000", "-protocol_whitelist", "file", "-f", format, "-i", name, "-frames:v", "1", "-vf", "scale=64:36:force_original_aspect_ratio=decrease,pad=64:36:(ow-iw)/2:(oh-ih)/2", "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1" },
            .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(1800) } },
            .stdout_limit = .limited(pixels.len + 1),
            .stderr_limit = .limited(4096),
        });
        defer l0.free(result.stdout);
        defer l0.free(result.stderr);
        if (result.stdout.len != pixels.len) return error.InvalidImage;
        @memcpy(pixels, result.stdout);
        l0.free(bytes);
        return preview;
    }

    pub fn imageHint(self: *TuiAppState) void {
        self.setFeedback(.transient, self.imageHintText());
    }

    pub fn imageHintText(self: *const TuiAppState) []const u8 {
        return self.language().text("Image · Alt+I preview · Backspace remove", "图片 · Alt+I 预览 · 退格移除");
    }

    pub fn setNotice(self: *TuiAppState, msg: []const u8) void {
        self.setFeedback(.message, msg);
    }

    /// copied_by_callee. Keep feedback priority independent of the translated display text.
    pub fn setFeedback(self: *TuiAppState, kind: NoticeKind, msg: []const u8) void {
        // Replacing the send-as-text prompt also disarms its second Enter.
        self.unknown_slash_confirm_hash = 0;
        self.notice_kind = kind;
        const len = @min(msg.len, self.notice_buf.len);
        @memcpy(self.notice_buf[0..len], msg[0..len]);
        self.notice_len = len;
        self.notice_set_ms = if (self.io_opt) |io| nowTuiMs(io) else 0;
    }

    pub fn confirmSlashAsText(self: *TuiAppState, hash: u64, prompt: []const u8) void {
        self.setNotice(prompt);
        self.unknown_slash_confirm_hash = hash;
    }

    pub fn cancelSlashConfirmation(self: *TuiAppState) void {
        if (self.unknown_slash_confirm_hash != 0) self.setNotice("");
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
    state.setGlobalDetailFold(.inherit);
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
        .language, .code_line_numbers => {
            // Remeasure cached headers, code wrapping and the live tail without losing the draft.
            state.row_cache.invalidate();
            state.needs_full_refresh = true;
        },
        .smooth_timeline => state.pacer.smooth = std.mem.eql(u8, state.panel.field(.smooth_timeline).value(), "true"),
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
        .exit_summary => {
            const ev = state.panel.field(.exit_summary).value();
            state.exit_summary_enabled = !(std.mem.eql(u8, ev, "false") or std.mem.eql(u8, ev, "off"));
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

/// Supplemental entries are only shown during search. Their shortcut, labels
/// and key dispatch are also used by help and the input handler.
pub const Discovery = struct {
    name: []const u8,
    en: []const u8,
    zh: []const u8,
    shortcut: []const u8,
    key: vaxis.Key,
    aliases: []const u8 = "",

    pub fn label(self: Discovery, lang: theme.Language) []const u8 {
        return if (lang == .zh) self.zh else self.en;
    }
};

pub const discoverable = [_]Discovery{
    .{ .name = "files", .en = "Reference a file or skill", .zh = "引用文件或技能", .shortcut = "@", .key = .{ .codepoint = '@' }, .aliases = "图片 image attach" },
    .{ .name = "paste-image", .en = "Attach clipboard PNG", .zh = "添加剪贴板 PNG 图片", .shortcut = "Ctrl+V", .key = .{ .codepoint = 'v', .mods = .{ .ctrl = true } } },
    .{ .name = "preview-image", .en = "Preview a local image", .zh = "预览本地图片", .shortcut = "Alt+I", .key = .{ .codepoint = 'i', .mods = .{ .alt = true } } },
    .{ .name = "editor", .en = "Edit draft in external editor", .zh = "用外部编辑器修改草稿", .shortcut = "Ctrl+G", .key = .{ .codepoint = 'g', .mods = .{ .ctrl = true } } },
    .{ .name = "sidebar", .en = "Toggle sidebar (120+ columns)", .zh = "切换侧栏（至少 120 列）", .shortcut = "Ctrl+B", .key = .{ .codepoint = 'b', .mods = .{ .ctrl = true } }, .aliases = "侧边栏" },
    .{ .name = "details", .en = "Expand, collapse or restore steps", .zh = "展开、收起或还原操作步骤", .shortcut = "Ctrl+O", .key = .{ .codepoint = 'o', .mods = .{ .ctrl = true } } },
    .{ .name = "retry", .en = "Recall a failed request", .zh = "取回失败请求并编辑", .shortcut = "Ctrl+R", .key = .{ .codepoint = 'r', .mods = .{ .ctrl = true } } },
    .{ .name = "undo-queue", .en = "Undo queue removal", .zh = "撤销移除待发消息", .shortcut = "Ctrl+Z", .key = .{ .codepoint = 'z', .mods = .{ .ctrl = true } } },
    .{ .name = "redraw", .en = "Redraw and restore mouse tracking", .zh = "重绘并恢复鼠标响应", .shortcut = "Ctrl+L", .key = .{ .codepoint = 'l', .mods = .{ .ctrl = true } } },
    .{ .name = "inspect", .en = "Select a step or output", .zh = "选择步骤或输出", .shortcut = "Alt+↑", .key = .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } } },
};

pub const TimelineOption = struct {
    name: []const u8,
    en: []const u8,
    zh: []const u8,
    aliases: []const u8 = "",

    pub fn label(self: TimelineOption, lang: theme.Language) []const u8 {
        return if (lang == .zh) self.zh else self.en;
    }
};

pub const timeline_options = [_]TimelineOption{
    .{ .name = "tool-display", .en = "Tool grouping and folding", .zh = "工具与思考的显示、分组、折叠", .aliases = "高级设置 advanced" },
    .{ .name = "width", .en = "Timeline width", .zh = "时间线宽度", .aliases = "全宽 宽屏 紧凑 适中 wide full width Ctrl+P 6" },
    .{ .name = "long-messages", .en = "Fold long messages (>12 lines)", .zh = "折叠超过 12 行的消息", .aliases = "长消息" },
    .{ .name = "changed-files", .en = "Changed files per turn", .zh = "每轮文件改动" },
    .{ .name = "wrap-code", .en = "Code block word wrap", .zh = "代码自动换行" },
    .{ .name = "auto-scroll", .en = "Scroll to bottom on submit", .zh = "发送后滚到底部", .aliases = "自动滚动" },
};

/// A borrowed_in_cb snapshot. Drawing, mouse completion and keyboard activation
/// must use the same filtered order, including installed workspace commands.
pub const CommandMenu = struct {
    pub const Action = union(enum) { builtin: SlashCommandId, custom: usize, setting: ConfigFieldId, timeline_option: usize, shortcut: usize, diff, queue, stash };
    pub const Item = struct {
        action: Action,
        name: []const u8,
        label: []const u8,
        shortcut: []const u8 = "",
    };
    items: [BUILTIN_SLASH_COMMANDS.len + 32 + 3 + comp.ConfigFieldId.count + discoverable.len + timeline_options.len]Item = undefined,
    len: usize = 0,

    // Palette-only actions such as /files still need an exact match on Enter
    // after Tab has written the separator. Leave multi-word searches intact.
    fn matchesName(item: Item, q: []const u8) bool {
        return std.mem.eql(u8, item.name, std.mem.trimEnd(u8, q, " "));
    }

    fn rank(item: Item, q: []const u8) u8 {
        if (matchesName(item, q)) return 0;
        if (std.ascii.eqlIgnoreCase(item.name, q)) return 1;
        if (item.action == .builtin) {
            const spec = BUILTIN_SLASH_COMMANDS[@backingInt(item.action.builtin)];
            if (std.ascii.eqlIgnoreCase(spec.name, q) or std.ascii.eqlIgnoreCase(spec.alias orelse "", q)) return 1;
        }
        if (std.ascii.eqlIgnoreCase(item.shortcut, q)) return 2;
        if (item.action == .shortcut) {
            const entry = discoverable[item.action.shortcut];
            if (entry.key.codepoint == '@' and std.mem.eql(u8, q, "文件")) return 2;
            if (entry.key.codepoint == 'v' and (std.mem.eql(u8, q, "图片") or std.ascii.eqlIgnoreCase(q, "image"))) return 2;
        }
        if (item.name.len >= q.len and std.ascii.eqlIgnoreCase(item.name[0..q.len], q)) return 3;
        return 4;
    }

    /// Search relevance sets initial focus only. Keep manual selection and scroll on redraw.
    pub fn syncViewport(self: *const CommandMenu, state: *TuiAppState, rows: usize) void {
        const vp = &state.slash_popup_vp;
        if (vp.total_items == 0 and self.len > 0) {
            const q = std.mem.trimStart(u8, state.composer.items, "/");
            vp.selected = 0;
            if (q.len > 0) {
                var best: u8 = 4;
                for (self.items[0..self.len], 0..) |item, i| {
                    const score = rank(item, q);
                    if (score < best) {
                        best = score;
                        vp.selected = i;
                        if (best == 0) break;
                    }
                }
            }
        }
        vp.total_items = self.len;
        vp.ensureVisible(rows);
    }

    fn add(self: *CommandMenu, item: Item, q: []const u8, extra: []const u8) void {
        if (q.len > 0 and !matchesName(item, q) and !containsAsciiIgnoreCase(item.name, q) and !containsAsciiIgnoreCase(item.label, q) and
            !containsAsciiIgnoreCase(item.shortcut, q) and !containsAsciiIgnoreCase(extra, q))
        {
            if (item.action != .builtin) return;
            const spec = BUILTIN_SLASH_COMMANDS[@backingInt(item.action.builtin)];
            if (!containsAsciiIgnoreCase(spec.alias orelse "", q)) return;
        }
        // Compare displayed names byte for byte. Keep native actions first on a tie.
        var pos = self.len;
        while (pos > 0 and std.mem.order(u8, item.name, self.items[pos - 1].name) == .lt) : (pos -= 1)
            self.items[pos] = self.items[pos - 1];
        self.items[pos] = item;
        self.len += 1;
    }

    pub fn collect(state: *const TuiAppState) CommandMenu {
        const lang = state.language();
        const q = std.mem.trimStart(u8, state.composer.items, "/");
        var menu = CommandMenu{};
        if (state.focus_layout) {
            if (q.len > 0 or state.chrome.modified_files.items.len > 0)
                menu.add(.{ .action = .diff, .name = "diff", .label = lang.text("Review file changes", "审阅文件变更"), .shortcut = "Ctrl+D" }, q, "差异");
            if (q.len > 0 or state.queue.items.items.len > 0)
                menu.add(.{ .action = .queue, .name = "queue", .label = lang.text("Edit or remove queued messages", "编辑或移除排队消息"), .shortcut = "Ctrl+Q" }, q, "");
            if (q.len > 0 or state.stash.text.items.len > 0)
                menu.add(.{ .action = .stash, .name = "stash", .label = lang.text("Stash or restore draft", "暂存或取回草稿"), .shortcut = "Ctrl+S" }, q, "");
            const has_turns = state.md.turn_starts.items.len > 0;
            const other_lang: theme.Language = if (lang == .zh) .en else .zh;
            if (q.len != 0) {
                for (discoverable, 0..) |entry, index| {
                    if (state.findCustomCommand(entry.name) != null) continue;
                    menu.add(.{ .action = .{ .shortcut = index }, .name = entry.name, .label = entry.label(lang), .shortcut = entry.shortcut }, if (containsAsciiIgnoreCase(entry.aliases, q)) "" else q, entry.label(other_lang));
                }
                for (timeline_options, 0..) |opt, i| {
                    if (state.findCustomCommand(opt.name) != null) continue;
                    menu.add(.{ .action = .{ .timeline_option = i }, .name = opt.name, .label = opt.label(lang), .shortcut = lang.text("Timeline", "时间线") }, if (containsAsciiIgnoreCase(opt.aliases, q)) "" else q, opt.label(other_lang));
                }
                for (comp.DataPanelState.settings_fields) |id| {
                    switch (id) {
                        .model, .provider, .theme, .effort, .permission_mode, .view => continue,
                        else => {},
                    }
                    const name = @tagName(id);
                    if (state.findCustomCommand(name) != null) continue;
                    menu.add(.{ .action = .{ .setting = id }, .name = name, .label = comp.settingLabel(lang, id), .shortcut = lang.text("Settings", "设置") }, if (containsAsciiIgnoreCase(state.panel.field(id).key, q)) "" else q, comp.settingLabel(other_lang, id));
                }
            }
            for (BUILTIN_SLASH_COMMANDS) |spec| {
                if (q.len == 0) switch (spec.id) {
                    .fork => if (state.is_running or !has_turns) continue,
                    .reconcile => if (state.unknown_calls.items.len == 0) continue,
                    .agents => if (state.subagents.items.len == 0 and !state.child_view.active) continue,
                    .copy, .compact => if (!has_turns) continue,
                    else => {},
                };
                menu.add(.{
                    .action = .{ .builtin = spec.id },
                    .name = if (spec.id == .fork) "rewind" else spec.name,
                    .label = comp.commandDescription(lang, spec),
                    .shortcut = comp.commandShortcut(spec.id),
                }, if (q.len > 0 and containsAsciiIgnoreCase(switch (spec.id) {
                    .help => "快捷键 帮助 shortcuts keybindings Ctrl+P 5 Ctrl+U Ctrl+K Ctrl+W Alt+Enter Shift+Enter Ctrl+C",
                    .provider => "服务地址 密钥 base_url api_key providers",
                    .permissions => "操作审批 approvals",
                    .config => "配置来源 修改配置 explain config set",
                    .context => "Ctrl+P 2",
                    .jobs => "Ctrl+P 3",
                    .status => "Ctrl+P 4",
                    else => "",
                }, q)) "" else q, comp.commandDescription(other_lang, spec));
            }
        } else {
            var matches: [BUILTIN_SLASH_COMMANDS.len]SlashCommandSpec = undefined;
            const n = filterSlashCommands(state.composer.items, &matches);
            for (matches[0..n]) |spec| {
                if (q.len == 0 and spec.id == .agents and state.subagents.items.len == 0 and !state.child_view.active) continue;
                menu.add(.{ .action = .{ .builtin = spec.id }, .name = spec.name, .label = spec.summary }, "", "");
            }
        }
        const limit = menu.len + 32;
        for (state.custom_commands.items, 0..) |cc, index| {
            if (menu.len == limit) break;
            if (completedAction(state, cc.name)) continue;
            if (!state.focus_layout and q.len > 0 and std.mem.indexOf(u8, cc.name, q) == null) continue;
            menu.add(.{ .action = .{ .custom = index }, .name = cc.name, .label = if (cc.description.len > 0) cc.description else lang.text("Custom command", "自定义命令") }, q, "");
        }
        return menu;
    }
};

pub fn isSlashPopupOpen(state: *const TuiAppState) bool {
    if (state.isModalOpen() or state.queue.focused or state.slash_popup_dismissed) return false;
    return isSlashMenuDraft(state);
}

fn completedAction(state: *const TuiAppState, name: []const u8) bool {
    const selected = state.completed_action orelse return false;
    const text = state.composer.items;
    return state.focus_layout and std.mem.eql(u8, name, selected) and text.len == name.len + 2 and
        text[0] == '/' and text[text.len - 1] == ' ' and std.mem.eql(u8, name, text[1 .. text.len - 1]);
}

pub fn isSlashMenuDraft(state: *const TuiAppState) bool {
    if (state.composer.items.len == 0 or state.composer.items[0] != '/') return false;
    const text = state.composer.items;
    if (std.mem.indexOfScalar(u8, text, '\n') != null) return false;
    if (state.focus_layout and std.mem.indexOfScalar(u8, text[1..], '/') != null) return false;
    if (std.mem.indexOfScalar(u8, text, ' ')) |space| {
        if (completedAction(state, text[1..space])) return true;
        if (!state.focus_layout or comp.resolveSlashCommand(text) != null or state.findCustomCommand(text[1..space]) != null) return false;
        // Keep failed shortcut searches local even when they contain spaces.
    }
    return true;
}

pub fn isSlashArgPopupOpen(state: *const TuiAppState) bool {
    if (state.isModalOpen() or state.queue.focused or state.slash_arg_dismissed) return false;
    const ctx = findActiveSlashArgContext(state.composer.items) orelse return false;
    return !(state.focus_layout and ctx.cmd_id == .thinking and state.settingLocked(.effort));
}

pub fn isAtPopupOpen(state: *const TuiAppState) bool {
    if (state.isModalOpen() or state.queue.focused or state.at_popup_dismissed) return false;
    if (isSlashPopupOpen(state)) return false;
    const q = findActiveAtQuery(state.composer.items, state.cursor) orelse return false;
    // Keep the workbench dock in place during asynchronous file discovery.
    if (state.focus_layout) return !isSlashArgPopupOpen(state);
    if (state.at_candidates.items.len == 0) return false;
    var tmp: [1]usize = undefined;
    return filterAtCandidates(state.at_candidates.items, q.query, &tmp) > 0;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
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
                const active_target = state.preferredActiveModelId(false);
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
                        .is_active = state.isModelItemActiveWithTarget(m.provider_id, m.id, active_target, false),
                    });
                }
            } else {
                const mf = state.panel.field(.model);
                const cur_spec = state.activeModelSpec();
                var has_spec_opt = false;
                for (mf.options) |opt| {
                    if (std.mem.eql(u8, opt, cur_spec)) {
                        has_spec_opt = true;
                        break;
                    }
                }
                const target_opt = if (has_spec_opt) cur_spec else state.activeModel();
                for (mf.options) |opt| {
                    if (ctx.query.len > 0 and std.mem.indexOf(u8, opt, ctx.query) == null) continue;
                    try out.append(alloc, .{
                        .value = opt,
                        .label = opt,
                        .detail = state.language().text("profile", "模型配置"),
                        .is_active = std.mem.eql(u8, opt, target_opt),
                    });
                }
            }
            if (ctx.query.len == 0 or std.mem.indexOf(u8, "refresh", ctx.query) != null) {
                try out.append(alloc, .{
                    .value = "refresh",
                    .label = state.language().text("refresh", "刷新模型列表"),
                    .detail = state.language().text("Reload models from provider /v1/models", "从模型服务重新获取模型列表"),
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
                .{ .name = "off", .desc = state.language().text("Disable extended reasoning", "关闭扩展思考") },
                .{ .name = "low", .desc = state.language().text("Fast lightweight reasoning", "快速响应") },
                .{ .name = "medium", .desc = state.language().text("Balanced reasoning budget", "平衡思考深度与速度") },
                .{ .name = "high", .desc = state.language().text("Deep step-by-step reasoning", "深入思考") },
                .{ .name = "xhigh", .desc = state.language().text("Maximum reasoning budget", "使用最大思考预算") },
            };
            for (levels) |lv| {
                const label = if (state.focus_layout) comp.optionLabel(state.language(), .effort, lv.name) else lv.name;
                if (!containsAsciiIgnoreCase(lv.name, ctx.query) and !containsAsciiIgnoreCase(label, ctx.query)) continue;
                try out.append(alloc, .{
                    .value = lv.name,
                    .label = label,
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
                .{ .name = "ask", .desc = state.language().text("Read-only allowed; writes/bash require approval", "读取无需确认，写入和执行命令需确认") },
                .{ .name = "auto", .desc = state.language().text("Workspace writes/bash allowed; outside prompts", "允许工作区内写入和执行，越界需确认") },
                .{ .name = "full-access", .desc = state.language().text("Allow all except deny rules & hooks", "允许所有未被规则或钩子拦截的操作") },
            };
            for (perms) |pm| {
                const label = if (state.focus_layout) comp.optionLabel(state.language(), .permission_mode, pm.name) else pm.name;
                if (!containsAsciiIgnoreCase(pm.name, ctx.query) and !containsAsciiIgnoreCase(label, ctx.query)) continue;
                try out.append(alloc, .{
                    .value = pm.name,
                    .label = label,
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
            const lang = state.language();
            for (tf.options) |name| {
                const mode = ThemeMode.fromStr(name) orelse continue;
                const label = mode.label(lang);
                if (!containsAsciiIgnoreCase(name, ctx.query) and !containsAsciiIgnoreCase(label, ctx.query)) continue;
                try out.append(alloc, .{
                    .value = name,
                    .label = if (state.focus_layout) label else name,
                    .detail = switch (mode) {
                        .system => lang.text("Follow terminal background via OSC 11 (default)", "跟随终端背景"),
                        .dark => lang.text("Warm Obsidian (#141312) · terracotta & slate", "暖黑与陶橙"),
                        .light => lang.text("Alabaster Ink (#F5F2EB) · warm paper & cobalt", "暖白与钴蓝"),
                        .tokyonight => lang.text("Tokyo Night Storm (#1A1B26) indigo & cyan", "靛蓝与青色"),
                        .catppuccin => lang.text("Catppuccin Mocha (#1E1E2E) mauve & sky", "淡紫与天蓝"),
                        .atom_one_light => lang.text("Cool white (#FAFAFA) · blue & magenta", "冷白与蓝紫"),
                        .atom_one_dark => lang.text("Blue grey (#282C34) · blue & violet", "蓝灰与紫罗兰"),
                        .no_color => unreachable,
                    },
                    .is_active = std.mem.eql(u8, name, cur),
                });
            }
        },
        .resume_cmd => {
            const tz_ptr: ?*const std.Tz = if (state.local_tz) |*tz| tz else null;
            for (state.sessions.items) |s| {
                if (ctx.query.len > 0 and
                    !containsAsciiIgnoreCase(s.title, ctx.query) and
                    !containsAsciiIgnoreCase(s.id, ctx.query))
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

/// Backend connection closed (the `.rpc_eof` branch of tui.zig's dispatch): ends the running turn,
/// drops pending modals and appends the disconnect notice to the transcript. `state` is mutated in place.
pub fn applyDisconnect(l0: std.mem.Allocator, state: *TuiAppState) !void {
    state.is_running = false;
    state.turn_interrupt_requested = false;
    state.req_session_resume = null;
    state.switching_session = false;
    state.active_turn_epoch = null;
    state.req_turn_send = null;
    state.req_turn_inject = null;
    state.req_queue_change = null;
    state.req_queue_list = null;
    state.req_queue_receipt = null;
    state.queue_opening = false;
    state.queue_promoting = false;
    state.queue_from_snapshot = false;
    state.queue_hold = 0;
    if (state.durable_queue) state.queue_waiting = false;
    state.queue_resume_digest = null;
    state.switching_model = false;
    state.req_model_select = null;
    state.ext_reload_queued = false;
    state.pending_model_req_id = null;
    state.pending_provider_req_id = null;
    state.clearPendingTurnPrompt(l0);
    // An interrupted transport cannot confirm the last injection. Retain
    // the input for manual inspection, without automatically resending it.
    if (state.pending_follow_up_inject) |fu| {
        state.pending_follow_up_inject = null;
        defer l0.free(fu);
        state.queue_auto_paused = true;
        try state.appendReturnedDraft(l0, fu);
    }
    state.inject_follow_up = false;
    if (state.pending_steers.items.items.len > 0) {
        state.queue_auto_paused = true;
        try state.restoreSteerDraft(l0);
    }
    state.clearPendingSteers(l0);
    state.clearAllInteractions(l0);
    state.shimmer_active.store(false, .release);
    try flushStreamPacer(l0, state);
    try state.md.finalizeIncompleteTurn(l0, .failed);
    state.setNotice("disconnected");
    try state.md.feedText(l0, "\n[error] backend connection closed\n");
    try state.md.flushPending(l0);
    state.immediate_render_needed = true;
}

pub fn flushStreamPacer(l0: std.mem.Allocator, state: *TuiAppState) !void {
    if (!state.pacer.hasPending()) return;
    try state.pacer.flushAll(l0, &state.md);
    state.paced_dirty = false;
}

pub fn updateLiveStreamTps(state: *TuiAppState, delta_len: usize) void {
    const now = state.md.clock_override_ms orelse nowTuiMs(state.io_opt orelse return);
    // A fresh clock for each model call excludes prompt processing, approval
    // waits and tools. The first chunk predates the measurement interval.
    const start = state.decode_start_ms orelse {
        state.decode_start_ms = now;
        if (state.md.currentMetrics()) |m| {
            if (m.first_delta_ms == null and m.started_ms != null and now >= m.started_ms.?)
                m.first_delta_ms = @intCast(now - m.started_ms.?);
        }
        state.stream_bytes = 0;
        return;
    };
    state.stream_bytes +|= delta_len;
    const dt = now - start;
    if (dt < Telemetry.live_tps_min_ms) return;
    const est_tok = @max(@as(u64, 1), (state.stream_bytes + (Telemetry.bytes_per_token - 1)) / Telemetry.bytes_per_token);
    state.tok_per_sec = @intCast(@min(std.math.maxInt(u32), (est_tok * 1000) / @as(u64, @intCast(dt))));
    state.speed_estimated = true;
    if (state.md.currentMetrics()) |m| m.live_rate = state.tok_per_sec;
}

/// A5: 粘贴事件入口。大粘贴登记并插入原子标记，小粘贴保留换行。
/// 面板/弹窗打开时退回旧的单行清洗路径。raw_txt 为 borrowed_in_cb。
pub fn insertPastedText(l0: std.mem.Allocator, state: *TuiAppState, raw_txt: []const u8) !void {
    if (state.preview != null) return;
    if (state.isModalOpen() or state.editingProviderSetup() or state.child_view.active or (state.queue.focused and !state.editing_queue)) {
        return insertSanitizedText(l0, state, raw_txt);
    }
    const norm = try comp.normalizePasteText(l0, raw_txt);
    defer l0.free(norm);
    if (norm.len == 0) return;
    // Bracketed paste is its own event, outside keyboard dispatch. A later
    // backspace must not silently restore a prior palette selection.
    state.completed_action = null;
    if (state.composer.items.len == 0) state.clearPastes(l0);
    if (comp.pasteIsLarge(norm)) {
        const owned = try l0.dupe(u8, norm);
        errdefer l0.free(owned);
        try state.pastes.append(l0, owned);
        errdefer _ = state.pastes.pop();
        var mb: [48]u8 = undefined;
        const marker = if (state.language() == .zh) comp.formatPasteMarkerZh(&mb, state.pastes.items.len, norm) else comp.formatPasteMarker(&mb, state.pastes.items.len, norm);
        try state.composer.insertSlice(l0, state.cursor, marker);
        comp.adjustAcceptedAtSpans(&state.accepted_at_spans, state.cursor, 0, marker.len);
        state.cursor += marker.len;
    } else {
        try state.composer.insertSlice(l0, state.cursor, norm);
        comp.adjustAcceptedAtSpans(&state.accepted_at_spans, state.cursor, 0, norm.len);
        state.cursor += norm.len;
    }
    state.cancelSlashConfirmation();
    state.history_idx = null;
    state.unknown_slash_confirm_hash = 0;
    state.slash_popup_dismissed = false;
    state.slash_popup_vp = .{};
    state.slash_arg_dismissed = false;
    state.slash_arg_vp.selected = 0;
    state.slash_arg_vp.scroll_offset = 0;
    state.at_popup_dismissed = false;
    state.at_popup_vp.selected = 0;
    state.at_popup_vp.scroll_offset = 0;
}

pub fn insertSanitizedText(l0: std.mem.Allocator, state: *TuiAppState, raw_txt: []const u8) !void {
    if (state.pending_question) |*pq| {
        if (pq.other_active and pq.submit_state != .submitting) {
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
        if (ap.deny_note_active and ap.submit_state != .submitting) {
            for (raw_txt) |b| {
                const ch: u8 = if (b == '\r' or b == '\n' or b == '\t') ' ' else if (b < 0x20 or b == 0x7F) continue else b;
                if (ap.deny_note_len >= ap.deny_note_buf.len) break;
                ap.deny_note_buf[ap.deny_note_len] = ch;
                ap.deny_note_len += 1;
            }
        }
        return;
    }
    if (state.editingProviderSetup() or state.modelSearchOpen()) {
        const buf = if (state.modelSearchOpen()) &state.connection.query else state.connectionInput() orelse return;
        const form = &state.connection;
        if (state.provider_setup == .address) form.clearKey();
        for (raw_txt) |b| {
            if (b < 0x20 or b == 0x7F) continue;
            try buf.insert(l0, form.cursor, b);
            form.cursor += 1;
        }
        form.problem = .none;
        form.selected = 0;
        if (state.modelSearchOpen()) state.rebuildModelChoices(l0, null);
        return;
    }
    if (state.panel.open or state.agents_modal_open or state.child_view.active or state.review_line != null or (state.queue.focused and !state.editing_queue) or state.rewind_panel_open) return;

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
    state.completed_action = null;
    comp.adjustAcceptedAtSpans(&state.accepted_at_spans, state.cursor, 0, clean_buf.items.len);
    state.cursor += clean_buf.items.len;
    state.cancelSlashConfirmation();
    state.history_idx = null;
    state.unknown_slash_confirm_hash = 0;
    state.slash_popup_dismissed = false;
    state.slash_popup_vp = .{};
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
    if (uri.len == 0) return;
    if (uri.len > 512) {
        state.setNotice("URI too long (>512B); refused");
        return;
    }
    if (std.mem.startsWith(u8, uri, "file://")) {
        const fpath = uri["file://".len..];
        if (fpath.len == 0 or fpath[0] != '/') {
            state.setNotice("invalid file link");
            return;
        }
        if (state.io_opt) |io| {
            std.Io.Dir.accessAbsolute(io, fpath, .{}) catch {
                state.invalidatePathCache();
                state.setNotice("file no longer exists");
                return;
            };
        }
    }
    state.setLastOpenedUri(uri);
    state.setNotice(uri);
    if (state.suppress_system_open_for_test) return;
    const io = state.io_opt orelse return;
    state.reapOpenChildren();
    const opener: []const u8 = if (builtin.os.tag == .macos) "open" else "xdg-open";
    const child = std.process.spawn(io, .{
        .argv = &.{ opener, uri },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch {
        state.setNotice("open failed");
        return;
    };
    if (child.id) |pid| {
        if (state.open_child_pids.items.len >= 16) state.reapOpenChildren();
        state.open_child_pids.append(l0, pid) catch {};
    }
}

pub fn hitForMousePos(state: *const TuiAppState, row_in: i16, col_in: i16) ?*const VisibleRowHit {
    if (row_in < 0 or col_in < 0) return null;
    const row: u16 = @intCast(row_in);
    const col: u16 = @intCast(col_in);
    if (state.isModalOpen()) return null;
    if (state.modal_rect.contains(col, row)) return null;
    if (state.popup_rect.contains(col, row)) return null;
    if (state.queue_rect.contains(col, row)) return null;
    if (col < state.visible_body_x0 or col >= state.visible_body_x1) return null;
    if (row < state.visible_hit_top_y) return null;
    const rel = row - state.visible_hit_top_y;
    if (rel >= state.visible_hit_rows or rel >= state.visible_hits.len) return null;
    return &state.visible_hits[rel];
}

pub const MouseTarget = union(enum) {
    none,
    composer,
    commands,
    reference,
    control: PanelHit,
    complete: usize,
    panel_tab: comp.DataPanelTab,
    setting: ConfigFieldId,
    picker: usize,
    settings,
    sidebar,
    metrics,
    transcript: *const VisibleRowHit,
};

pub fn mouseTarget(state: *const TuiAppState, row: i16, col: i16) MouseTarget {
    if (!state.mouse_enabled or row < 0 or col < 0) return .none;
    const x: u16 = @intCast(col);
    const y: u16 = @intCast(row);
    if (state.isModalOpen()) {
        for (state.panel_hits[0..state.hit_count]) |hit| if (hit.rect.contains(x, y)) return .{ .control = hit };
        if (!state.panel.open or !state.focus_layout or state.reconcile_review != null or state.editingProviderSetup() or
            state.pending_question != null or state.pending_approval != null or state.agents_modal_open or state.review_line != null or
            state.rewind_panel_open or !state.modal_rect.contains(x, y)) return .none;
        if (state.cfg_picker) |pk| {
            if (state.picker_rect.contains(x, y)) return .{ .picker = pk.vp.scroll_offset + (y - state.picker_rect.y0) };
            return .none;
        }
        for (state.panel_tabs, 0..) |rect, i| {
            if (rect.contains(x, y)) return .{ .panel_tab = @fromBackingInt(@intCast(i)) };
        }
        const offset = y - state.modal_rect.y0;
        if (state.panel.tab == .config and offset < state.setting_rows.len and x > state.modal_rect.x0 and x + 1 < state.modal_rect.x1) {
            if (state.setting_rows[offset]) |id| return .{ .setting = id };
        }
        return .none;
    }
    if (state.popup_rect.contains(x, y)) {
        const popup = state.popup_rect;
        if (y >= state.completion_first_row and x > popup.x0 and x + 1 < (state.completion_end_col orelse popup.x1) and y - state.completion_first_row < state.completion_visible_rows) {
            const offset = if (isSlashPopupOpen(state)) state.slash_popup_vp.scroll_offset else if (isAtPopupOpen(state)) state.at_popup_vp.scroll_offset else if (isSlashArgPopupOpen(state)) state.slash_arg_vp.scroll_offset else return .none;
            return .{ .complete = offset + (y - state.completion_first_row) };
        }
        return .none;
    }
    if (!state.queue.focused and !state.editing_queue) {
        if (state.settings_rect.contains(x, y)) return .settings;
        if (state.sidebar_rect.contains(x, y)) return .sidebar;
    }
    if (!state.queue.focused and state.composer.items.len == 0 and state.reference_rect.contains(x, y)) return .reference;
    if (!state.queue.focused and state.composer.items.len == 0 and state.commands_rect.contains(x, y)) return .commands;
    if (!state.queue.focused and state.composer_rect.contains(x, y)) {
        return .composer;
    }
    if (state.metricsAt(row, col)) return .metrics;
    const hit = hitForMousePos(state, row, col) orelse return .none;
    if (hit.linkHitAt(x) != null or hit.fold_key != null or hit.review_turn != null) return .{ .transcript = hit };
    return .none;
}

pub fn recomputeHoverAtLastMousePos(vx: *vaxis.Vaxis, state: *const TuiAppState) void {
    const row = state.last_mouse_row orelse return;
    const col = state.last_mouse_col orelse return;
    vx.setMouseShape(switch (mouseTarget(state, row, col)) {
        .none => .default,
        .composer => .text,
        .reference, .control, .commands, .complete, .panel_tab, .setting, .picker, .settings, .sidebar, .metrics, .transcript => .pointer,
    });
}

test "Wave 2a state: O(1) history ring wraps above max and StreamPacer compacts head" {
    const gpa = std.testing.allocator;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    const total = Layout.prompt_history_max + 5;
    var buf: [24]u8 = undefined;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const s = try std.fmt.bufPrint(&buf, "p-{d}", .{i});
        try state.pushHistory(gpa, s);
    }
    try std.testing.expectEqual(Layout.prompt_history_max, state.historyLen());
    try std.testing.expectEqualStrings("p-5", state.historyAt(0));
    try std.testing.expectEqualStrings("p-2052", state.historyAt(state.historyLen() - 1));
    state.popLatestHistory(gpa);
    try std.testing.expectEqual(Layout.prompt_history_max - 1, state.historyLen());
    try std.testing.expectEqualStrings("p-2051", state.historyAt(state.historyLen() - 1));

    var md = md_mod.MarkdownStreamState.init();
    defer md.deinit(gpa);
    const big_chunk = try gpa.alloc(u8, StreamPacer.compact_threshold * 3);
    defer gpa.free(big_chunk);
    @memset(big_chunk, 'x');
    try state.pacer.enqueueText(gpa, big_chunk);
    // Check the compaction threshold independently of how many rows fit a frame.
    state.pacer.text_head = StreamPacer.compact_threshold;
    StreamPacer.compactIfNeeded(&state.pacer.text_buf, &state.pacer.text_head);
    try std.testing.expectEqual(StreamPacer.compact_threshold, state.pacer.text_head);
    state.pacer.text_head = big_chunk.len / 2;
    StreamPacer.compactIfNeeded(&state.pacer.text_buf, &state.pacer.text_head);
    try std.testing.expectEqual(big_chunk.len / 2, state.pacer.text_buf.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.pacer.text_head);
    try std.testing.expect(try state.pacer.stepDrain(gpa, &md, false));
    try std.testing.expectEqual(@as(usize, 0), state.pacer.text_head);
    try std.testing.expect(state.pacer.text_buf.items.len <= 11 * state.pacer.columns);
    while (try state.pacer.stepDrain(gpa, &md, false)) {}
    try std.testing.expectEqualStrings(big_chunk[big_chunk.len / 2 ..], md.line_buf.items);
    try std.testing.expectEqual(@as(usize, 0), state.pacer.text_head);
}

test "Wave 2a state: PathExistsCache negative TTL, batched eviction, link >512B cap, and file check" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var cache: PathExistsCache = .{};
    defer cache.deinit(gpa);
    cache.alloc_opt = gpa;

    const now = nowTuiMs(io);
    const miss_key = try gpa.dupe(u8, "/tmp/missing-wave2a");
    try cache.map.put(gpa, miss_key, .{ .exists = false, .checked_ms = now, .last_used_seq = 1 });
    try std.testing.expect(!cache.check(gpa, io, "/tmp/missing-wave2a"));
    // Advance checked_ms past negative_ttl_ms -> negative entry is expired and reclaimed by eviction
    cache.map.getPtr("/tmp/missing-wave2a").?.checked_ms = now - PathExistsCache.negative_ttl_ms - 10;

    var idx: usize = 0;
    var kbuf: [48]u8 = undefined;
    while (idx < PathExistsCache.max_entries + 10) : (idx += 1) {
        const k = try std.fmt.bufPrint(&kbuf, "/tmp/entry-{d}", .{idx});
        const dup = try gpa.dupe(u8, k);
        try cache.map.put(gpa, dup, .{ .exists = true, .checked_ms = now, .last_used_seq = @intCast(idx + 2) });
        if (cache.map.count() >= PathExistsCache.max_entries) {
            cache.evictOldestBatch(gpa, now, PathExistsCache.evict_batch);
        }
    }
    try std.testing.expect(cache.map.count() < PathExistsCache.max_entries);
    try std.testing.expect(cache.map.get("/tmp/missing-wave2a") == null);

    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    state.io_opt = io;
    state.suppress_system_open_for_test = true;
    var long_uri: [600]u8 = undefined;
    @memcpy(long_uri[0.."https://example.com/".len], "https://example.com/");
    @memset(long_uri["https://example.com/".len..], 'a');
    var row_hit: VisibleRowHit = .{};
    row_hit.addLink(0, 600, &long_uri);
    try std.testing.expect(row_hit.links[0].truncated);
    try std.testing.expectEqual(@as(?[]const u8, null), row_hit.linkAt(5));

    openUriWithSystemDefault(gpa, &state, &long_uri);
    try std.testing.expectEqualStrings("URI too long (>512B); refused", state.notice());

    const prev_gen = state.path_generation;
    openUriWithSystemDefault(gpa, &state, "file:///definitely/not/here/wave2a_missing.zig");
    try std.testing.expect(state.path_generation > prev_gen);
    try std.testing.expectEqualStrings("file no longer exists", state.notice());
}

test "Wave 2a state: OOM rollback on large paste and replaceAtCandidatesByKind" {
    const gpa = std.testing.allocator;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    var big_paste: [512]u8 = undefined;
    @memset(&big_paste, 'z');
    big_paste[100] = '\n';
    big_paste[200] = '\n';
    big_paste[300] = '\n';
    big_paste[400] = '\n';
    big_paste[450] = '\n';

    const existing_cand = AtCandidate{
        .kind = .file,
        .name = try gpa.dupe(u8, "keep.zig"),
    };
    try state.at_candidates.append(gpa, existing_cand);

    // Trigger OOM during second allocation of insertPastedText / replaceAtCandidatesByKind
    var fail_alloc = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 1 });
    const fa = fail_alloc.allocator();
    try std.testing.expectError(error.OutOfMemory, insertPastedText(fa, &state, &big_paste));
    try std.testing.expectEqual(@as(usize, 0), state.pastes.items.len);

    const new_cand = AtCandidate{
        .kind = .file,
        .name = try gpa.dupe(u8, "a.zig"),
    };
    var freed_on_err = true;
    defer if (freed_on_err) {
        gpa.free(new_cand.name);
    };
    var f2 = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, state.replaceAtCandidatesByKind(f2.allocator(), .file, &.{new_cand}));
    _ = &freed_on_err;
    try std.testing.expectEqual(@as(usize, 1), state.at_candidates.items.len);
    try std.testing.expectEqualStrings("keep.zig", state.at_candidates.items[0].name);
}

test "Wave 2a state: flushTimelinePrefsToDisk dirty on error, PendingQuestion >32 options, hitForMousePos occlusion" {
    const gpa = std.testing.allocator;
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    state.timeline_prefs_dirty = true;
    try std.testing.expect(!state.flushTimelinePrefsToDisk(gpa));
    try std.testing.expect(state.timeline_prefs_dirty);

    var pq: PendingQuestion = .{ .multi_select = true };
    defer pq.deinit(gpa);
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        try pq.options.append(gpa, try gpa.dupe(u8, "opt"));
    }
    try pq.toggleOptionChecked(gpa, 37);
    try std.testing.expect(pq.isOptionChecked(37));
    try std.testing.expect(!pq.isOptionChecked(36));

    state.visible_hits[0] = .{ .fold_key = 123 };
    state.visible_hit_top_y = 5;
    state.visible_hit_rows = 1;
    state.visible_body_x0 = 2;
    state.visible_body_x1 = 80;
    state.popup_rect = .{ .x0 = 10, .y0 = 5, .x1 = 30, .y1 = 8, .active = true };
    try std.testing.expect(hitForMousePos(&state, 5, 1) == null);
    try std.testing.expect(hitForMousePos(&state, 5, 15) == null);
    try std.testing.expect(hitForMousePos(&state, 5, 5) != null);
}

test "frame pacing backs off only under sustained load and recovers without oscillation" {
    var pacing = FramePacing{};
    const ms = std.time.ns_per_ms;
    for (0..2) |_| pacing.observe(19 * ms);
    pacing.observe(11 * ms);
    try std.testing.expectEqual(Layout.frame_interval_ns, pacing.interval());
    for (0..3) |_| pacing.observe(15 * ms);
    try std.testing.expectEqual(Layout.frame_interval_ns * 2, pacing.interval());
    for (0..5) |_| pacing.observe(4 * ms);
    try std.testing.expect(pacing.slow);
    pacing.observe(4 * ms);
    try std.testing.expect(!pacing.slow);
}

test "a burst drains at a steady rate in grapheme clusters with bounded catch-up time" {
    const alloc = std.testing.allocator;
    var pacer = StreamPacer{};
    defer pacer.deinit(alloc);
    var md = MarkdownStreamState.init();
    defer md.deinit(alloc);
    const graphemes = "a\u{301}👩‍💻";
    try pacer.enqueueText(alloc, graphemes ++ "尾声");
    try std.testing.expect(try pacer.stepDrain(alloc, &md, false));
    try std.testing.expectEqualStrings(graphemes, md.line_buf.items);
    try pacer.flushAll(alloc, &md);
    try std.testing.expectEqualStrings(graphemes ++ "尾声", md.line_buf.items);
    const burst: [960]u8 = @splat('a');
    for ([_]bool{ false, true }) |slow| {
        try md.flushPending(alloc);
        try pacer.enqueueText(alloc, &burst);
        var frames: usize = 0;
        while (try pacer.stepDrain(alloc, &md, slow)) {
            frames += 1;
            try std.testing.expectEqual(frames * @as(usize, if (slow) 160 else 80), md.line_buf.items.len);
        }
        try std.testing.expectEqual(@as(usize, if (slow) 6 else 12), frames);
        try std.testing.expectEqualStrings(&burst, md.line_buf.items);
    }
}

test "stream pacing keeps available words intact, never waits for input and shortens the final tail" {
    const alloc = std.testing.allocator;
    var pacer = StreamPacer{};
    defer pacer.deinit(alloc);
    var md = MarkdownStreamState.init();
    defer md.deinit(alloc);
    try pacer.enqueueText(alloc, "甲");
    try std.testing.expect(try pacer.stepDrain(alloc, &md, false));
    try std.testing.expectEqualStrings("甲", md.line_buf.items);
    try pacer.enqueueText(alloc, " configuration ok");
    try std.testing.expect(try pacer.stepDrain(alloc, &md, false));
    try std.testing.expectEqualStrings("甲 configuration", md.line_buf.items);
    try pacer.flushAll(alloc, &md);
    try md.flushPending(alloc);

    // The provider has signalled completion. A moderate tail still gets
    // intermediate paints without making the user wait a full live burst.
    const final: [120]u8 = @splat('x');
    try pacer.enqueueText(alloc, &final);
    pacer.finish = .completed;
    for (0..3) |_| try std.testing.expect(try pacer.stepDrain(alloc, &md, false));
    try std.testing.expect(!pacer.hasPending());
    try std.testing.expectEqualStrings(&final, md.lines.items[md.lines.items.len - 1].text);
}

test "a flood of newlines catches up once then reveals stable rows without losing any" {
    const alloc = std.testing.allocator;
    var pacer = StreamPacer{};
    defer pacer.deinit(alloc);
    var md = MarkdownStreamState.init();
    defer md.deinit(alloc);
    for (0..48) |_| try pacer.enqueueText(alloc, "行\n");
    try std.testing.expect(try pacer.stepDrain(alloc, &md, false));
    var n = md.lines.items.len;
    try std.testing.expect(n > 1 and n < 48);
    var paints: usize = 1;
    while (try pacer.stepDrain(alloc, &md, false)) {
        paints += 1;
        n += 1;
        try std.testing.expectEqual(n, md.lines.items.len);
    }
    try std.testing.expect(paints <= 12);
    try std.testing.expectEqual(@as(usize, 48), n);
    for (md.lines.items) |line| try std.testing.expectEqualStrings("行", line.text);
}

test "appearance: disabling pacing drains buffered UTF-8 without dropping a chunk" {
    const alloc = std.testing.allocator;
    var state = TuiAppState.init(false);
    defer state.deinit(alloc);
    const text = "中文 token 你好，世界";
    try state.pacer.enqueueText(alloc, text);
    try std.testing.expect(try state.pacer.stepDrain(alloc, &state.md, false));
    try std.testing.expect(state.pacer.hasPending());
    state.panel.fieldPtr(.smooth_timeline).selected_opt = 1;
    syncLocalStateFromPanelField(&state, .smooth_timeline);
    try std.testing.expect(try state.pacer.stepDrain(alloc, &state.md, false));
    try std.testing.expect(!state.pacer.hasPending());
    try std.testing.expectEqualStrings(text, state.md.line_buf.items);
}
