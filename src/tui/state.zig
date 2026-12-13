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
    truncated: bool = false,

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
    model_buf: [128]u8 = @splat(0),
    model_len: usize = 0,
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

pub const ViewPreviewSnapshot = struct {
    selected_opt: usize,
    view_mode: ViewMode,
    global_detail_fold: GlobalDetailFold,
    details_expanded: bool,
    turn_fold_override: ?TurnFoldMode,
    timeline_detail: theme.TimelineDetail,
    fold_overrides: std.AutoHashMapUnmanaged(u64, bool) = .empty,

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
    effective_turn_fold: TurnFoldMode = .auto,
    fold_override_gen: u64 = 0,
    timeline_prefs_gen: u64 = 0,
    path_generation: u64 = 0,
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
            a.effective_turn_fold == b.effective_turn_fold and
            a.fold_override_gen == b.fold_override_gen and
            a.timeline_prefs_gen == b.timeline_prefs_gen and
            a.path_generation == b.path_generation and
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
    effective_turn_fold: TurnFoldMode = .auto,
    fold_override_gen: u64 = 0,
    timeline_prefs_gen: u64 = 0,
    path_generation: u64 = 0,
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
            a.effective_turn_fold == b.effective_turn_fold and
            a.fold_override_gen == b.fold_override_gen and
            a.timeline_prefs_gen == b.timeline_prefs_gen and
            a.path_generation == b.path_generation;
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
    footer_rows: []const VisualRow = &.{},
    turn_meta: []const TurnVisualMeta = &.{},
    focus_items: []const FocusableItem = &.{},
    total_turns: usize = 0,
    last_turn_id: u64 = 0,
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
    prefix_focus_items: []const FocusableItem = &.{},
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

    // Last rendered viewport snapshot for ScrollAnchor vs user scroll disambiguation
    last_scroll_offset: usize = 0,
    last_vis_body_h: u16 = 0,
    last_total_rows: usize = 0,

    pub fn invalidate(self: *VisualRowCache) void {
        self.key.valid = false;
        self.prefix_key.valid = false;
        self.tail_valid = false;
        self.active_thinking = .{};
    }

    pub fn resetForNewSession(self: *VisualRowCache) void {
        const limit: usize = 256 * 1024;
        if (self.arena) |*ar| _ = ar.reset(.{ .retain_with_limit = limit });
        if (self.prefix_arena) |*par| _ = par.reset(.{ .retain_with_limit = limit });
        if (self.tail_arena) |*tar| _ = tar.reset(.{ .retain_with_limit = limit });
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
        self.rows = &.{};
        self.footer_rows = &.{};
        self.turn_meta = &.{};
        self.focus_items = &.{};
        self.prefix_rows = &.{};
        self.prefix_turn_meta = &.{};
        self.prefix_focus_items = &.{};
        self.tail_rows = &.{};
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

pub const StreamPacer = struct {
    pub const compact_threshold: usize = 4096;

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
            compactIfNeeded(&self.think_buf, &self.think_head);
            return wrote;
        }
        if (self.text_head < self.text_buf.items.len) {
            const s = nextUtf8Slice(self.text_buf.items, &self.text_head);
            var wrote = false;
            if (s.len > 0) {
                try md.feedText(alloc, s);
                wrote = true;
            }
            compactIfNeeded(&self.text_buf, &self.text_head);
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
    submit_state: ModalSubmitState = .pending,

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
    /// `f`: fullscreen preview; scroll and hscroll apply in fullscreen only.
    fullscreen: bool = false,
    scroll: usize = 0,
    hscroll: usize = 0,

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
    checked: std.ArrayList(bool) = .empty,
    vp: ListViewport = .{},
    submit_state: ModalSubmitState = .pending,
    other_active: bool = false,
    other_buf: [256]u8 = @splat(0),
    other_len: usize = 0,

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
    presented_approval_id: ?u64 = null,
    break_event_batch: bool = false,
    approval_preview: ApprovalPreview = .{},
    pending_question: ?PendingQuestion = null,
    rewind_panel_open: bool = false,
    rewind_step: RewindStep = .pick_turn,
    rewind_turns: std.ArrayList(RewindTurnInfo) = .empty,
    rewind_vp: ListViewport = .{},
    rewind_restore_files: bool = false,
    history: std.ArrayList([]u8) = .empty,
    history_head: usize = 0,
    history_idx: ?usize = null,
    history_draft: std.ArrayList(u8) = .empty,
    pending_turn_prompt: ?[]u8 = null,
    pending_steer_prompt: ?[]u8 = null,
    deferred_initial_prompt: ?[]u8 = null,
    session_epoch: u64 = 1,
    switching_session: bool = false,
    active_turn_epoch: ?u64 = null,
    turn_interrupt_requested: bool = false,
    queue_auto_paused: bool = false,
    auto_scroll: bool = true,
    scroll_anchor: ?ScrollAnchor = null,
    is_running: bool = false,
    view_mode: ViewMode = .compact,
    details_expanded: bool = false,
    global_detail_fold: GlobalDetailFold = .inherit,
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
    session_start_ms: i64 = 0,
    session_total_prompt_tokens: u64 = 0,
    session_total_cached_tokens: u64 = 0,
    session_total_completion_tokens: u64 = 0,
    exit_summary_enabled: bool = true,
    shimmer_active: std.atomic.Value(bool) = .init(false),
    ticker_active: std.atomic.Value(bool) = .init(false),
    ticker_fast: std.atomic.Value(bool) = .init(false),
    tick_pending: std.atomic.Value(bool) = .init(false),
    ticker_wake: std.Io.Event = .unset,
    shimmer_tick_div: u8 = 0,
    last_shimmer_ms: i64 = 0,
    last_elapsed_tick_ms: i64 = 0,
    stream_pacing_enabled: bool = false,
    paced_dirty: bool = false,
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
    queue_rect: ScreenRect = .{},
    last_mouse_col: ?i16 = null,
    last_mouse_row: ?i16 = null,
    mouse_press_col: ?i16 = null,
    mouse_press_row: ?i16 = null,
    mouse_drag_moved: bool = false,
    hover_pointer: bool = false,
    last_opened_uri_buf: [256]u8 = @splat(0),
    last_opened_uri_len: usize = 0,
    suppress_system_open_for_test: bool = false,
    open_child_pids: std.ArrayList(std.process.Child.Id) = .empty,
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
    accepted_at_spans: std.ArrayList(comp.TokenSpan) = .empty,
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
    committed_perm_opt: usize = 0,
    preview_perm_opt: ?usize = null,
    committed_effort_opt: usize = 4,
    preview_effort_opt: ?usize = null,
    view_preview_snapshot: ?ViewPreviewSnapshot = null,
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
    committed_model_snap: ModelProviderSnapshot = .{},
    pending_model_req_id: ?u64 = null,
    pending_provider_req_id: ?u64 = null,
    pending_config_txs: [comp.ConfigFieldId.count]?PendingConfigTx = @splat(null),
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

    // Inline editor inside Config panel (for provider.base_url / provider.api_key)
    inline_edit_active: bool = false,
    inline_edit_field: ?ConfigFieldId = null,
    inline_edit_buf: std.ArrayList(u8) = .empty,

    // OpenCode-style Timeline preferences + disk persistence (`timeline.json`)
    timeline_prefs: theme.TimelinePrefs = .{},
    timeline_prefs_gen: u64 = 0,
    timeline_prefs_dirty: bool = false,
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
    req_mcp_status: ?u64 = null,
    req_workspace_files: ?u64 = null,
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
        _ = self.flushTimelinePrefsToDisk(alloc);
        if (self.view_preview_snapshot) |*snap| {
            snap.deinit(alloc);
            self.view_preview_snapshot = null;
        }
        if (self.pending_turn_prompt) |p| {
            alloc.free(p);
            self.pending_turn_prompt = null;
        }
        if (self.pending_steer_prompt) |p| {
            alloc.free(p);
            self.pending_steer_prompt = null;
        }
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

    pub fn wakeTicker(self: *TuiAppState) void {
        if (self.io_opt) |io| self.ticker_wake.set(io);
    }

    pub fn invalidatePathCache(self: *TuiAppState) void {
        self.path_exists_cache.clear();
        self.path_generation +%= 1;
        self.row_cache.invalidate();
    }

    pub fn isWelcomeVisible(self: *const TuiAppState) bool {
        return self.md.lines.items.len == 0 and self.md.line_buf.items.len == 0 and !self.is_running;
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

    pub fn isModalOpen(self: *const TuiAppState) bool {
        return self.pending_question != null or
            self.pending_approval != null or
            self.panel.open or
            self.rewind_panel_open;
    }

    pub fn clearComposerDraft(self: *TuiAppState, alloc: std.mem.Allocator) void {
        self.composer.clearRetainingCapacity();
        self.clearPastes(alloc);
        self.accepted_at_spans.clearRetainingCapacity();
        self.cursor = 0;
        self.history_idx = null;
        self.history_draft.clearRetainingCapacity();
        self.unknown_slash_confirm_hash = 0;
        self.slash_popup_dismissed = false;
        self.slash_popup_vp.selected = 0;
        self.slash_popup_vp.scroll_offset = 0;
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

    pub fn clearPendingTurnPrompt(self: *TuiAppState, alloc: std.mem.Allocator) void {
        if (self.pending_turn_prompt) |old| {
            alloc.free(old);
            self.pending_turn_prompt = null;
        }
    }

    pub fn setPendingSteerPrompt(self: *TuiAppState, alloc: std.mem.Allocator, prompt: []const u8) !void {
        if (self.pending_steer_prompt) |old| {
            alloc.free(old);
            self.pending_steer_prompt = null;
        }
        self.pending_steer_prompt = try alloc.dupe(u8, prompt);
    }

    pub fn clearPendingSteerPrompt(self: *TuiAppState, alloc: std.mem.Allocator) void {
        if (self.pending_steer_prompt) |old| {
            alloc.free(old);
            self.pending_steer_prompt = null;
        }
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

    pub fn setGlobalDetailFold(self: *TuiAppState, fold: GlobalDetailFold) void {
        self.global_detail_fold = fold;
        self.details_expanded = (fold == .expanded);
        self.row_cache.invalidate();
    }

    pub fn effectiveDefaultExpanded(self: *const TuiAppState, cat_details: theme.TimelineExpansion) bool {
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
                const k_li = (@as(u64, tag) << 48) | (@as(u64, li) & 0x0000_FFFF_FFFF_FFFF);
                if (self.fold_overrides.remove(k_li)) changed = true;
                if (self.focus_key != null and self.focus_key.? == k_li) self.focus_key = null;
                if (sid != 0) {
                    const k_sid = (@as(u64, tag) << 48) | (sid & 0x0000_FFFF_FFFF_FFFF);
                    if (self.fold_overrides.remove(k_sid)) changed = true;
                    if (self.focus_key != null and self.focus_key.? == k_sid) self.focus_key = null;
                }
            }
        }
        if (changed) self.fold_override_gen +%= 1;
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

    pub fn saveTimelinePrefsToDisk(self: *const TuiAppState, alloc: std.mem.Allocator, io: std.Io) !void {
        const path = self.timelinePrefsPath();
        if (path.len == 0) return error.MissingTimelinePrefsPath;
        const parent = std.fs.path.dirname(path) orelse ".";
        if (!std.mem.eql(u8, parent, ".")) {
            try std.Io.Dir.cwd().createDirPath(io, parent);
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
            self.setNotice("failed to save timeline prefs");
            return false;
        };
        self.timeline_prefs_dirty = false;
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
                .turn_fold_override = self.turn_fold_override,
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
            self.turn_fold_override = snap.turn_fold_override;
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
    state.setGlobalDetailFold(.inherit);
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
        errdefer _ = state.pastes.pop();
        var mb: [48]u8 = undefined;
        const marker = comp.formatPasteMarker(&mb, state.pastes.items.len, norm);
        try state.composer.insertSlice(l0, state.cursor, marker);
        comp.adjustAcceptedAtSpans(&state.accepted_at_spans, state.cursor, 0, marker.len);
        state.cursor += marker.len;
    } else {
        try state.composer.insertSlice(l0, state.cursor, norm);
        comp.adjustAcceptedAtSpans(&state.accepted_at_spans, state.cursor, 0, norm.len);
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
    comp.adjustAcceptedAtSpans(&state.accepted_at_spans, state.cursor, 0, clean_buf.items.len);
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

pub fn recomputeHoverAtLastMousePos(vx: *vaxis.Vaxis, state: *TuiAppState) void {
    const r = state.last_mouse_row orelse return;
    const c = state.last_mouse_col orelse return;
    const hover = if (hitForMousePos(state, r, c)) |hit|
        (hit.linkHitAt(@intCast(c)) != null or hit.fold_key != null)
    else
        false;
    if (hover != state.hover_pointer) {
        state.hover_pointer = hover;
        vx.setMouseShape(if (hover) .pointer else .default);
    }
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
    // Step 1 (~1/3) stays at head=compact_threshold; Step 2 passes 50% and triggers mid-stream compaction (head -> 0).
    try std.testing.expect(try state.pacer.stepDrain(gpa, &md));
    try std.testing.expect(state.pacer.text_head >= StreamPacer.compact_threshold);
    try std.testing.expect(try state.pacer.stepDrain(gpa, &md));
    try std.testing.expectEqual(@as(usize, 0), state.pacer.text_head);
    try std.testing.expect(state.pacer.text_buf.items.len < big_chunk.len);
    while (try state.pacer.stepDrain(gpa, &md)) {}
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
