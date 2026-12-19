//! tui/rpc.zig — Outbound JSON-RPC requests and inbound event/payload hydration.

const std = @import("std");
const serve = @import("../serve.zig");
const theme = @import("theme.zig");
const chrome_data = @import("chrome_data.zig");
const md_mod = @import("markdown.zig");
const comp = @import("composer.zig");
const state_mod = @import("state.zig");

const ThemeMode = theme.ThemeMode;
const ViewMode = theme.ViewMode;
const Layout = theme.Layout;
const DefaultStrings = theme.DefaultStrings;
const Telemetry = theme.Telemetry;
const resolveTheme = theme.resolveTheme;
const nowTuiMs = theme.nowTuiMs;
const AtCandidate = comp.AtCandidate;
const ConfigFieldId = comp.ConfigFieldId;
const ConfigField = comp.ConfigField;
const TuiAppState = state_mod.TuiAppState;
const CustomCommandItem = state_mod.CustomCommandItem;
const RuleHookSummary = state_mod.RuleHookSummary;
const PendingApproval = state_mod.PendingApproval;
const PendingQuestion = state_mod.PendingQuestion;
const CONFIG_SOURCE_LITERALS = state_mod.CONFIG_SOURCE_LITERALS;
const setFieldOptionByStr = state_mod.setFieldOptionByStr;
const syncViewSubModes = state_mod.syncViewSubModes;
const syncLocalStateFromPanelField = state_mod.syncLocalStateFromPanelField;
const parseCanonicalPermStr = state_mod.parseCanonicalPermStr;
const flushStreamPacer = state_mod.flushStreamPacer;
const updateLiveStreamTps = state_mod.updateLiveStreamTps;

pub const InterruptScope = enum {
    current_turn,
    whole_tree,
};

pub const welcome_sessions_limit: usize = 6;
pub const resume_sessions_page_limit: usize = 25;
pub const transcript_older_page_turns: usize = 30;

pub const StartupOptions = struct {
    no_color: bool = false,
    initial_language: ?theme.Language = null,
    initial_theme: ?[]const u8 = null, // immutable_shared enum tag
    needs_provider: bool = false,
    initial_prompt: ?[]const u8 = null,
    initial_resume_target: ?[]const u8 = null,
    startup_notice: ?[]const u8 = null,
};

pub fn needsSessionsListRefresh(state: *const TuiAppState) bool {
    if (state.isWelcomeVisible()) return true;
    if (!state.slash_arg_dismissed) {
        if (comp.findActiveSlashArgContext(state.composer.items)) |ctx| {
            if (ctx.cmd_id == .resume_cmd) return true;
        }
    }
    return false;
}

pub fn sendSessionsListRpc(client: *serve.Client, state: *TuiAppState) void {
    sendSessionsListSimple(client, state, resume_sessions_page_limit);
}

pub fn sendWelcomeSessionsListRpc(client: *serve.Client, state: *TuiAppState) void {
    sendSessionsListSimple(client, state, welcome_sessions_limit);
}

fn sendSessionsListSimple(client: *serve.Client, state: *TuiAppState, limit: usize) void {
    state.setSessionsLatestQuery("");
    if (state.req_sessions_list != null) return;
    state.setSessionsQuery("");
    state.sessions_req_append = false;
    state.sessions_req_limit = limit;
    var pbuf: [64]u8 = undefined;
    const params = std.fmt.bufPrint(&pbuf, "{{\"limit\":{d}}}", .{limit}) catch "{}";
    state.req_sessions_list = client.request("session/list", params) catch null;
}

pub fn sendSessionsListPageRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    query: []const u8,
    cursor_opt: ?[]const u8,
    limit: usize,
    append: bool,
) !void {
    state.setSessionsLatestQuery(query);
    if (state.req_sessions_list != null) return;
    state.setSessionsQuery(query);
    state.sessions_req_append = append;
    state.sessions_req_limit = limit;

    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.print("{{\"limit\":{d}", .{limit});
    if (query.len > 0) {
        try w.writer.writeAll(",\"query\":");
        try std.json.Stringify.encodeJsonString(query, .{}, &w.writer);
    }
    if (cursor_opt) |cur| {
        if (cur.len > 0) {
            try w.writer.writeAll(",\"cursor\":");
            try std.json.Stringify.encodeJsonString(cur, .{}, &w.writer);
        }
    }
    try w.writer.writeByte('}');
    state.req_sessions_list = client.request("session/list", w.written()) catch null;
}

pub fn sendSessionMessagesRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) !void {
    if (!state.transcript_has_more_before) return;
    if (state.is_running or state.switching_session or state.req_session_messages != null) return;

    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.print("{{\"branch_generation\":{d},\"before_index\":{d},\"limit_turns\":{d}", .{
        state.branch_generation,
        state.transcript_oldest_msg_index,
        transcript_older_page_turns,
    });
    const sid = state.transcriptSessionId();
    if (sid.len > 0) {
        try w.writer.writeAll(",\"session_id\":");
        try std.json.Stringify.encodeJsonString(sid, .{}, &w.writer);
    }
    const cur = state.transcriptBeforeCursor();
    if (cur.len > 0) {
        try w.writer.writeAll(",\"cursor\":");
        try std.json.Stringify.encodeJsonString(cur, .{}, &w.writer);
    }
    try w.writer.writeByte('}');

    state.transcript_messages_req_epoch = state.session_epoch;
    state.transcript_messages_req_gen = state.branch_generation;
    state.req_session_messages = client.request("session/messages", w.written()) catch null;
}

pub fn sendContextStatsRpc(client: *serve.Client, state: *TuiAppState) void {
    state.req_context_stats = client.request("session/context_stats", "{}") catch null;
    if (state.panel.tab == .context and state.panel.open) state.panel.setStatusSlot(if (state.req_context_stats == null) "Refresh failed" else "Refreshing…");
}

pub fn attachmentMessage(state: *const TuiAppState, msg: []const u8) []const u8 {
    const lang = state.language();
    if (std.mem.eql(u8, msg, "ReferenceExcluded")) return lang.text("File excluded by workspace rules. Remove the reference.", "文件已被排除，请移除这条引用");
    if (std.mem.eql(u8, msg, "InvalidReference")) return lang.text("Cannot read the referenced file. Check its path.", "无法读取引用文件，请检查路径");
    if (std.mem.eql(u8, msg, "TooManyReferences")) return lang.text("Use at most 8 references per message.", "每条消息最多引用 8 项");
    if (std.mem.eql(u8, msg, "ImageModelUnsupported")) return lang.text("This model cannot read images. Choose a vision model.", "该模型不支持图片，请切换到视觉模型");
    if (std.mem.eql(u8, msg, "ImageUnavailable")) return lang.text("Image unavailable. Check the workspace path or paste again.", "无法读取图片，请检查工作区路径或重新粘贴");
    if (std.mem.eql(u8, msg, "InvalidImage")) return lang.text("Corrupt or unsupported image. Use PNG, JPEG, GIF or WebP.", "图片已损坏或格式不符，请用 PNG、JPEG、GIF 或 WebP");
    if (std.mem.eql(u8, msg, "ImageTooLarge")) return lang.text("Up to 4 MiB per image and 8 MiB per message.", "单张图片上限 4 MiB，每条消息合计上限 8 MiB");
    if (std.mem.eql(u8, msg, "TooManyImages")) return lang.text("Use at most 4 images per message.", "每条消息最多附加 4 张图片");
    if (std.mem.eql(u8, msg, "ImageHistoryTooLarge")) return lang.text("Image history exceeds 24 MiB. Compact or start a new chat.", "历史图片超过 24 MiB，请压缩上下文或新建会话");
    if (std.mem.eql(u8, msg, "BlobStoreDisabled")) return lang.text("Private attachment storage unavailable", "私有附件存储不可用");
    return msg;
}

pub fn sendWorkspaceFilesRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, query: []const u8) !void {
    state.setLastFileQuery(query);
    state.setAtRequestedQuery(query);
    state.at_inflight_gen = state.at_query_gen;
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"limit\":256,\"query\":");
    try std.json.Stringify.encodeJsonString(query, .{}, &w.writer);
    try w.writer.writeByte('}');
    if (client.request("workspace/files", w.written())) |req_id| {
        state.req_workspace_files = req_id;
        state.workspace_files_state = .loading;
    } else |_| {
        state.req_workspace_files = null;
        state.workspace_files_state = .failed;
    }
}

/// Sends prioritized TUI startup RPCs.
/// Defers `workspace/files` until the first `@` interaction and only fires startup
/// `session/list` when the welcome screen will be visible (no immediate resume/prompt).
pub fn sendStartupRpcs(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    opts: StartupOptions,
) !void {
    _ = try client.request("initialize", "{\"capabilities\":{\"session_tree\":true}}");
    state.req_session_subscribe = client.request("session/subscribe", "{\"from_seq\":0,\"tree_events\":true}") catch null;
    state.req_config_get = client.request("config/get", "{}") catch null;
    state.req_provider_get = client.request("provider/get", "{}") catch null;
    state.req_models_list = client.request("models/list", "{}") catch null;
    state.req_ext_list = client.request("ext/list", "{}") catch null;

    // The first frame and any immediate /theme navigation must already agree
    // with the saved theme, even if config/get is still in flight.
    if (opts.initial_theme) |name| {
        setFieldOptionByStr(state.panel.fieldPtr(.theme), name);
        syncLocalStateFromPanelField(state, .theme);
    }
    if (opts.initial_language) |lang| {
        setFieldOptionByStr(state.panel.fieldPtr(.language), @tagName(lang));
    }
    if (opts.needs_provider) {
        state.provider_setup = .deferred;
        _ = state.requireProvider();
        if (opts.initial_prompt) |draft| {
            try state.composer.appendSlice(l0, draft);
            state.cursor = state.composer.items.len;
        }
    }
    const initial_prompt = if (opts.needs_provider) null else opts.initial_prompt;
    var has_initial_resume = false;
    var has_initial_prompt = false;
    if (opts.initial_resume_target) |rt| {
        if (rt.len > 0) {
            has_initial_resume = true;
            if (initial_prompt) |p| {
                if (p.len > 0) {
                    state.deferred_initial_prompt = try l0.dupe(u8, p);
                }
            }
            try sendSessionResumeRpc(l0, client, state, rt);
        } else if (initial_prompt) |p| {
            if (p.len > 0) {
                has_initial_prompt = true;
                try sendPromptRpc(l0, client, p, state);
            }
        }
    } else if (initial_prompt) |p| {
        if (p.len > 0) {
            has_initial_prompt = true;
            try sendPromptRpc(l0, client, p, state);
        }
    }
    if (opts.startup_notice) |msg| {
        if (msg.len > 0) state.setNotice(msg);
    }
    if (!has_initial_resume and !has_initial_prompt and state.isWelcomeVisible()) {
        sendWelcomeSessionsListRpc(client, state);
    }
    if (!has_initial_resume) {
        sendContextStatsRpc(client, state);
    }
    if (!opts.needs_provider) state.req_models_refresh = client.request("models/refresh", "{}") catch null;
}

pub fn sendConfigExplainRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, key: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"key\":");
    try std.json.Stringify.encodeJsonString(key, .{}, &w.writer);
    try w.writer.writeByte('}');
    state.req_config_explain = client.request("config/explain", w.written()) catch null;
}

pub fn sendSessionResumeRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, session_id: []const u8) !void {
    if (state.switching_session) return;
    state.switching_session = true;
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    if (std.mem.indexOfScalar(u8, session_id, '/') != null or std.mem.endsWith(u8, session_id, ".wal")) {
        try w.writer.writeAll("{\"path\":");
    } else {
        try w.writer.writeAll("{\"session_id\":");
    }
    try std.json.Stringify.encodeJsonString(session_id, .{}, &w.writer);
    try w.writer.writeByte('}');
    state.req_session_resume = client.request("session/resume", w.written()) catch null;
    if (state.req_session_resume == null) {
        state.switching_session = false;
        if (state.deferred_initial_prompt) |dp| {
            l0.free(dp);
            state.deferred_initial_prompt = null;
        }
        state.setNotice("session resume failed to send");
    }
}

pub fn sendSessionTurnsRpc(client: *serve.Client, state: *TuiAppState) void {
    state.req_session_turns = client.request("session/turns", "{}") catch null;
}

pub fn requestRestorePreview(client: *serve.Client, state: *TuiAppState, turn: u32) void {
    var buf: [64]u8 = undefined;
    state.restore_preview = .{};
    state.rewind_confirm = false;
    const body = std.fmt.bufPrint(&buf, "{{\"preview_turn\":{d}}}", .{turn}) catch unreachable;
    state.req_restore_preview = client.request("session/turns", body) catch null;
}

fn applyRestorePreview(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    const n = state.rewind_vp.selected;
    if (!state.rewind_panel_open or state.rewind_step != .pick_mode or n >= state.rewind_turns.items.len) return;
    const turn = obj.get("preview_turn") orelse return;
    if (turn != .integer or turn.integer != state.rewind_turns.items[n].turn_idx) return;
    const p = &state.restore_preview;
    const conflict = obj.get("conflict") orelse return;
    if (conflict != .bool) return;
    inline for (.{ "path", "before", "after" }) |field| {
        const v = obj.get(field) orelse return;
        if (v != .string or v.string.len > 300) return;
        const clean = try theme.sanitizeTerminalText(l0, v.string);
        defer l0.free(clean);
        if (clean.len > 300) return;
        @memcpy(@field(p, field)[0..clean.len], clean);
    }
    if (obj.get("file_count")) |count| if (count == .integer and count.integer > 0) {
        p.count = @intCast(count.integer);
    };
    if (obj.get("line")) |line| if (line == .integer and line.integer > 0) {
        p.line = @intCast(line.integer);
    };
    p.conflict = conflict.bool;
    p.ready = p.count > 0;
}

pub fn sendSessionRewindRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    turn_idx: u32,
    restore_files: bool,
) !void {
    if (state.switching_session) return;
    state.switching_session = true;
    const files_only = state.focus_layout and state.rewind_panel_open and state.rewind_scope == 1 and restore_files;
    const body = if (files_only)
        try l0.print("{{\"turn_idx\":{d},\"restore_files\":true,\"files_only\":true}}", .{turn_idx})
    else
        try l0.print("{{\"turn_idx\":{d},\"restore_files\":{}}}", .{ turn_idx, restore_files });
    defer l0.free(body);
    state.req_session_rewind = client.request("session/rewind", body) catch null;
    if (state.req_session_rewind == null) {
        state.switching_session = false;
        state.setNotice("rewind failed to send");
    }
}

pub fn sendSessionRestoreBranchRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    restore_seq: u64,
) !void {
    if (state.switching_session) return;
    state.switching_session = true;
    const body = try l0.print("{{\"restore_seq\":{d}}}", .{restore_seq});
    defer l0.free(body);
    state.req_session_rewind = client.request("session/rewind", body) catch null;
    if (state.req_session_rewind == null) {
        state.switching_session = false;
        state.setNotice("branch restore failed to send");
    }
}

fn operationId(client: *serve.Client) [32]u8 {
    var bytes: [16]u8 = undefined;
    client.io.random(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

pub fn requestQueue(client: *serve.Client, state: *TuiAppState) void {
    if (!state.durable_queue or state.switching_session or state.editing_queue) return;
    state.req_queue_list = client.request("queue/list", "{}") catch null;
}

fn applyQueue(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !bool {
    const version = jsonU64(obj, "version") orelse return false;
    const items = obj.get("items") orelse return false;
    if (items != .array or state.editing_queue or version < state.queue_version) return false;
    var next: comp.RunningQueue = .{ .default_mode = state.queue.default_mode };
    var next_transferred = false;
    errdefer if (!next_transferred) next.deinit(l0);
    const old = &state.queue;
    const selected = if (old.viewport.selected < old.items.items.len) old.items.items[old.viewport.selected].server_id else 0;
    next.viewport.selected = old.viewport.selected;
    var selected_item: ?*const comp.QueueItem = null;
    for (items.array.items) |row| {
        if (row != .object) continue;
        const id = jsonU64(row.object, "id") orelse continue;
        const text = jsonStr(row.object, "text") orelse continue;
        const mode = jsonStr(row.object, "mode") orelse continue;
        try next.enqueueWithEpoch(l0, text, if (std.mem.eql(u8, mode, "steer")) .steer else .follow_up, state.session_epoch);
        const item = &next.items.items[next.items.items.len - 1];
        item.server_id = id;
        if (jsonStr(row.object, "client_op_id")) |op| {
            item.client_op_id = try l0.dupe(u8, op);
        }
        if (selected == id) next.viewport.selected = next.items.items.len - 1;
    }
    next.focused = old.focused and next.items.items.len > 0;
    next.viewport.ensureVisible(Layout.queue_visible_rows);
    if (next.focused and next.viewport.selected < next.items.items.len) {
        selected_item = &next.items.items[next.viewport.selected];
    }
    old.deinit(l0);
    state.queue = next;
    next_transferred = true;
    state.durable_queue = true;
    state.queue_from_snapshot = false;
    state.queue_version = version;
    const held = jsonU64(obj, "held_version") orelse 0;
    if (state.queue_hold != held or (!next.focused and held == 0)) {
        state.queue_hold = 0;
        state.queue_waiting = false;
    }
    const paused = jsonBool(obj, "paused") orelse false;
    state.queue_auto_paused = paused and held == 0 and !state.queue_waiting;
    state.queue_peer_held = paused and held != 0 and state.queue_hold == 0 and !state.queue_waiting;
    const paused_notice = state.language().text("Queue paused · Ctrl+Q to review", "队列已暂停 · Ctrl+Q 核对");
    if (state.queue_auto_paused or (!state.is_running and state.queue_peer_held)) {
        state.setNotice(paused_notice);
    } else if (std.mem.eql(u8, state.notice(), paused_notice)) state.setNotice("");
    const cancel_valid = if (selected_item) |sel|
        state.queue_action == .cancel and state.queue_cancel_id != 0 and sel.server_id == state.queue_cancel_id and
            state.queue_cancel_digest != null and
            std.mem.eql(u8, &TuiAppState.queueItemDigest(sel), &state.queue_cancel_digest.?)
    else
        false;
    if (!next.focused or (state.queue_action == .cancel and !cancel_valid)) {
        state.queue_action = .follow_up;
        state.queue_cancel_id = 0;
        state.queue_cancel_digest = null;
    }
    if (state.durable_queue and state.awaiting_turn_start and state.req_turn_send == null and state.preceding_turn == null and state.queue_turn_id == 0 and state.queue_auto_paused) {
        try clearStaleAwaitingTurnStart(l0, state);
    }
    return true;
}

fn clearStaleAwaitingTurnStart(l0: std.mem.Allocator, state: *TuiAppState) !void {
    if (!state.awaiting_turn_start) return;
    state.awaiting_turn_start = false;
    state.deferred_turn_stop = false;
    state.turn_interrupt_requested = false;
    state.preceding_turn = null;
    state.req_queue_receipt = null;
    state.pending_turn_prompt_sha256 = null;
    state.is_running = false;
    state.active_turn_epoch = null;
    state.shimmer_active.store(false, .release);
    state.ticker_active.store(false, .release);
    state.clearPendingTurnPrompt(l0);
    if (!state.inject_follow_up) state.req_turn_inject = null;
    try state.restoreSteerDraft(l0);
    try state.md.finalizeIncompleteTurn(l0, .interrupted);
    state.immediate_render_needed = true;
}

/// Review only blocks starting a follow-up. A successful turn can finish
/// while the draft is being edited. Another client's stop supersedes the hold.
pub fn focusQueue(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) !void {
    state.queue_resume_digest = null;
    if (state.req_queue_change != null) return;
    if (state.durable_queue and state.is_running and !state.queue_auto_paused and !state.awaiting_turn_start and state.queue_turn_id != 0) {
        changeQueue(l0, client, state, "queue/hold", 0, null, null) catch |err| {
            if (err != error.PromptWriteFailed) return err;
            state.queue_opening = false;
            state.queue.focused = true;
            state.setNotice(state.language().text("Could not hold queue", "暂停队列请求发送失败"));
            return;
        };
        state.queue_opening = true;
    } else state.queue.focused = true;
}

/// method, mode and text are borrowed_in_cb. Only the server can remove or
/// promote an accepted message. A stale edit must not become a new submission.
pub fn changeQueue(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, method: []const u8, id: u64, mode: ?[]const u8, text: ?[]const u8) !void {
    if (state.req_queue_change != null) return;
    if (state.durable_queue and std.mem.eql(u8, mode orelse "", "steer") and (state.awaiting_turn_start or state.queue_turn_id == 0)) return;
    const op = operationId(client);
    const params = try std.json.Stringify.valueAlloc(l0, .{
        .client_op_id = @as([]const u8, &op),
        .id = id,
        .mode = mode,
        .text = text,
        .expected_version = state.queue_version,
        .expected_hold = if (std.mem.eql(u8, method, "queue/resume") and state.queue_hold != 0) state.queue_hold else null,
        .expected_turn = if (state.queue_turn_id != 0 and (std.mem.eql(u8, method, "queue/hold") or std.mem.eql(u8, mode orelse "", "steer"))) state.queue_turn_id else null,
    }, .{ .emit_null_optional_fields = false });
    defer l0.free(params);
    state.req_queue_change = client.request(method, params) catch return error.PromptWriteFailed;
    state.queue_promoting = std.mem.eql(u8, mode orelse "", "steer");
}

fn finishQueueEdit(l0: std.mem.Allocator, state: *TuiAppState, keep: bool) !void {
    if (!state.editing_queue) return;
    const copy = if (keep) try state.expandedComposer(l0) else null;
    defer if (copy) |text| l0.free(text);
    state.clearComposerDraft(l0);
    state.queue_draft.exchange(state);
    state.editing_queue = false;
    if (copy) |text| {
        try comp.appendDraftBlock(&state.composer, l0, text);
        state.cursor = state.composer.items.len;
    }
}

pub fn resumeQueue(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) !void {
    if (state.req_turn_inject != null) return;
    state.queue_waiting = false;
    if (state.durable_queue) {
        if (state.queue_hold != 0) {
            if (state.req_queue_change != null or state.req_queue_list != null) {
                state.queue_waiting = true;
                return;
            }
            changeQueue(l0, client, state, "queue/resume", 0, null, null) catch |err| {
                if (err != error.PromptWriteFailed) return err;
                state.queue_hold = 0;
                state.queue_waiting = false;
                state.setNotice(state.language().text("Failed to resume queue", "恢复队列请求发送失败"));
                return;
            };
        } else {
            requestQueue(client, state);
        }
        return;
    }
    if (state.queue_auto_paused or state.is_running or state.switching_session) return;
    if (state.queue.popNextSendableForEpoch(l0, state.session_epoch)) |queued| {
        defer queued.deinit(l0);
        sendPromptRpc(l0, client, queued.text, state) catch |err| {
            if (err != error.PromptWriteFailed) return err;
            try state.appendReturnedDraft(l0, queued.text);
            try pauseAfterFailure(l0, state, true);
            state.setNotice(state.language().text("Send failed, draft restored", "发送失败，已恢复草稿"));
        };
    }
}

pub fn sendPromptRpc(l0: std.mem.Allocator, client: *serve.Client, prompt: []const u8, state: *TuiAppState) !void {
    try flushStreamPacer(l0, state);
    try state.md.flushPending(l0);
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    var nonce: [12]u8 = undefined;
    client.io.random(&nonce);
    const op = "tui-".* ++ std.fmt.bytesToHex(nonce, .lower);
    try w.writer.print("{{\"client_op_id\":\"{s}\",\"prompt\":", .{&op});
    try std.json.Stringify.encodeJsonString(prompt, .{}, &w.writer);
    try w.writer.writeByte('}');
    const rid = client.request("turn/send", w.written()) catch return error.PromptWriteFailed;
    state.req_turn_send = rid;
    state.pending_send_req_id = rid;
    state.req_queue_receipt = null;
    state.pending_op = op;
    state.preceding_turn = null;

    try state.md.appendUserMessage(l0, prompt);
    if (state.timeline_prefs.scroll_on_submit) {
        state.auto_scroll = true;
        state.scroll_anchor = null;
    }
    state.beginMetrics();
    state.turn_start_ms = if (state.io_opt) |io| nowTuiMs(io) else 0;
    state.clearRetry(l0);
    try state.setPendingTurnPrompt(l0, prompt);
    var prompt_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(prompt, &prompt_hash, .{});
    state.pending_turn_prompt_sha256 = prompt_hash;
    try state.pushHistory(l0, prompt);
    state.is_running = true;
    state.awaiting_turn_start = true;
    state.targeted_steer = false;
    state.deferred_turn_stop = false;
    state.active_turn_epoch = state.session_epoch;
    state.turn_interrupt_requested = false;
    state.queue_auto_paused = false;
    state.queue_peer_held = false;
    state.queue_recovery_pending = false;
    state.immediate_render_needed = true;
    state.ticker_active.store(true, .release);
    state.wakeTicker();
    state.setFeedback(.routine, "turn sent");
}

/// Serialize injections. The server's mailbox decides whether the current
/// turn can still accept each prompt. Nothing enters the transcript twice.
pub fn sendSteerRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, text: []const u8) !void {
    const pending = &state.pending_steers;
    try pending.enqueueWithEpoch(l0, text, .follow_up, state.session_epoch);
    if (pending.items.items.len == 1 and !state.awaiting_turn_start and state.req_turn_inject == null) {
        errdefer pending.clear(l0);
        if (state.durable_queue) {
            try requestDurableSteerFromPending(l0, client, state);
        } else {
            try requestSteer(l0, client, state);
        }
    }
    state.setFeedback(.routine, state.language().text("Submitting instruction", "正在追加指令"));
}

fn sendTurnInjectPayload(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, mode: []const u8, text: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.print("{{\"client_op_id\":\"{s}\",\"mode\":", .{operationId(client)});
    try std.json.Stringify.encodeJsonString(mode, .{}, &w.writer);
    try w.writer.writeAll(",\"text\":");
    try std.json.Stringify.encodeJsonString(text, .{}, &w.writer);
    if (state.durable_queue and state.queue_turn_id != 0) try w.writer.print(",\"expected_turn\":{d}", .{state.queue_turn_id});
    try w.writer.writeByte('}');
    const rid = client.request("turn/inject", w.written()) catch return error.PromptWriteFailed;
    state.req_turn_inject = rid;
    state.inject_follow_up = std.mem.eql(u8, mode, "follow_up");
}

fn requestDurableSteerFromPending(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) !void {
    try sendTurnInjectPayload(l0, client, state, "steer", state.pending_steers.items.items[0].text);
}

fn requestSteer(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.print("{{\"client_op_id\":\"{s}\",\"mode\":\"steer\",\"if_active\":true,", .{operationId(client)});
    if (state.md.currentMetrics()) |m| {
        if (m.server_turn) |tid| try w.writer.print("\"turn_id\":{d},", .{tid});
    }
    try w.writer.writeAll("\"text\":");
    try std.json.Stringify.encodeJsonString(state.pending_steers.items.items[0].text, .{}, &w.writer);
    try w.writer.writeByte('}');
    state.inject_follow_up = false;
    state.req_turn_inject = try client.request("turn/inject", w.written());
}

/// Durable-queue `turn/inject` (`mode` is `"steer"` or `"follow_up"`, `borrowed_in_cb`).
pub fn sendTurnInjectRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, mode: []const u8, text: []const u8) !void {
    const copy = try l0.dupe(u8, text);
    errdefer l0.free(copy);
    try sendTurnInjectPayload(l0, client, state, mode, text);
    state.clearPendingFollowUpInject(l0);
    state.pending_follow_up_inject = copy;
}

// The composer has already handed these instructions over. They can be
// dispatched only after turn_started or the previous positive reply.
fn dispatchNextSteer(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) !void {
    if (state.turn_interrupt_requested or state.steer_draft_pending or state.switching_session or
        state.req_turn_inject != null or state.pending_steers.items.items.len == 0) return;
    if (state.durable_queue) {
        if (state.awaiting_turn_start) return;
        if (state.queue_turn_id == 0) {
            try state.restoreSteerDraft(l0);
            state.setNotice(state.language().text("Delayed instruction restored. Server cannot target a turn", "服务端不支持定向追加，已恢复草稿"));
            state.immediate_render_needed = true;
            return;
        }
        requestDurableSteerFromPending(l0, client, state) catch {
            try state.restoreSteerDraft(l0);
            state.setNotice(state.language().text("Failed to send instruction", "追加指令发送失败"));
        };
        return;
    }
    // An old peer may silently ignore both if_active and turn_id. Never
    // resend across a start/ack boundary unless it can check the target.
    const turn = if (state.md.currentMetrics()) |m| m.server_turn else null;
    if (!state.targeted_steer or turn == null) {
        try state.restoreSteerDraft(l0);
        state.setNotice(state.language().text("Delayed instruction restored. Server cannot target a turn", "服务端不支持定向追加，已恢复草稿"));
        state.immediate_render_needed = true;
        return;
    }
    requestSteer(l0, client, state) catch {
        try state.restoreSteerDraft(l0);
        state.setNotice(state.language().text("Failed to send instruction", "追加指令发送失败"));
    };
}

// Finalize the answer as soon as done arrives. Only submitting the next
// prompt depends on the last injection result.
fn continueAfterDone(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) !void {
    if (state.switching_session or state.req_turn_inject != null) return;
    if (state.steer_draft_pending) try state.restoreSteerDraft(l0);
    if (state.is_running) return;
    if (state.durable_queue) {
        if (state.pending_steers.items.items.len > 0) try state.restoreSteerDraft(l0);
        if (state.queue_waiting and !state.queue.focused) try resumeQueue(l0, client, state);
        return;
    }
    if (state.queue_auto_paused or state.queue_recovery_pending) return restorePausedQueue(l0, state);
    try state.requeueSteers(l0);
    if (state.queue.focused) {
        state.queue_waiting = true;
        if (state.queue_action == .steer) state.queue_action = .follow_up;
    } else try resumeQueue(l0, client, state);
}

fn focusMovesToSteerTurn(state: *const TuiAppState) bool {
    const fk = state.focus_key orelse return true;
    const cur_turn = state.md.turn_count;
    for ([_][]const state_mod.VisualRow{
        state.row_cache.prefix_rows,
        state.row_cache.stable_rows.items,
        state.row_cache.rows,
        state.row_cache.tail_rows,
    }) |slice| {
        for (slice) |vr| {
            if (vr.fold_key == fk and !vr.no_focus) {
                return vr.vkind == .turn_progress and vr.turn_num == cur_turn;
            }
        }
    }
    return false;
}

fn resolveSteer(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, accepted: ?bool) !void {
    state.req_turn_inject = null;
    if (state.pending_steers.items.items.len == 0) return;
    if (accepted == null) {
        // A rejected RPC affects only this batch, not ordinary follow-ups.
        state.steer_draft_pending = true;
    } else if (accepted == true and !state.is_running) {
        // A gateway may deliver a successful finish before its injection
        // reply. Keep the accepted text in history without reopening a turn.
        const item = state.pending_steers.popSelected().?;
        defer item.deinit(l0);
        try state.pushHistory(l0, item.text);
        state.steer_draft_pending = true;
    } else if (accepted == true) {
        const item = state.pending_steers.popSelected().?;
        defer item.deinit(l0);
        const scroll_steer = state.timeline_prefs.scroll_on_submit and focusMovesToSteerTurn(state);
        try flushStreamPacer(l0, state);
        try state.md.appendUserMessage(l0, item.text);
        state.beginMetrics();
        try state.pushHistory(l0, item.text);
        state.setFeedback(.routine, "steer injected");
        if (scroll_steer) {
            state.auto_scroll = true;
            state.scroll_anchor = null;
        }
        try dispatchNextSteer(l0, client, state);
    }
    try continueAfterDone(l0, client, state);
    state.immediate_render_needed = true;
}

/// `call_id` and `note` are borrowed_in_cb to serialize `outcome/reconcile`.
pub fn sendOutcomeReconcileRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, call_id: []const u8, note: []const u8) !void {
    return sendOutcomeReconcileOpRpc(l0, client, state, call_id, null, null, note);
}

/// `call_id_opt`, `host_op_id_opt`, `session_id_opt`, and `note` are borrowed_in_cb to serialize `outcome/reconcile`.
pub fn sendOutcomeReconcileOpRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    call_id_opt: ?[]const u8,
    host_op_id_opt: ?[]const u8,
    session_id_opt: ?[]const u8,
    note: []const u8,
) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeByte('{');
    var has_field = false;
    if (call_id_opt) |cid| {
        if (cid.len > 0) {
            try w.writer.writeAll("\"call_id\":");
            try std.json.Stringify.encodeJsonString(cid, .{}, &w.writer);
            has_field = true;
        }
    }
    if (host_op_id_opt) |hop| {
        if (hop.len > 0) {
            if (has_field) try w.writer.writeByte(',');
            try w.writer.writeAll("\"host_op_id\":");
            try std.json.Stringify.encodeJsonString(hop, .{}, &w.writer);
            has_field = true;
        }
    }
    if (session_id_opt) |sid| {
        if (sid.len > 0) {
            if (has_field) try w.writer.writeByte(',');
            try w.writer.writeAll("\"session_id\":");
            try std.json.Stringify.encodeJsonString(sid, .{}, &w.writer);
            has_field = true;
        }
    }
    if (has_field) try w.writer.writeByte(',');
    try w.writer.writeAll("\"note\":");
    try std.json.Stringify.encodeJsonString(note, .{}, &w.writer);
    try w.writer.writeByte('}');
    state.req_outcome_reconcile = try client.request("outcome/reconcile", w.written());
}

pub fn sendConfigSetRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, key: []const u8, value: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"key\":");
    try std.json.Stringify.encodeJsonString(key, .{}, &w.writer);
    try w.writer.writeAll(",\"value\":");
    try std.json.Stringify.encodeJsonString(value, .{}, &w.writer);
    try w.writer.writeAll(",\"persist\":true}");
    state.req_config_set = client.request("config/set", w.written()) catch null;
}

pub fn sendConfigSetFieldRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    fid: ConfigFieldId,
    prev_opt: usize,
    new_opt: usize,
) !void {
    const f = state.panel.field(fid);
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"key\":");
    try std.json.Stringify.encodeJsonString(f.key, .{}, &w.writer);
    try w.writer.writeAll(",\"value\":");
    try std.json.Stringify.encodeJsonString(f.value(), .{}, &w.writer);
    try w.writer.writeAll(",\"persist\":true}");
    const rid_opt = client.request("config/set", w.written()) catch null;
    if (rid_opt) |rid| {
        state.req_config_set = rid;
        state.pending_config_txs[fid.idx()] = .{
            .req_id = rid,
            .prev_opt = prev_opt,
            .new_opt = new_opt,
        };
    } else {
        const cf = state.panel.fieldPtr(fid);
        if (cf.options.len > 0) cf.selected_opt = @min(prev_opt, cf.options.len - 1);
        syncLocalStateFromPanelField(state, fid);
        state.setNotice("config save failed");
        if (state.panel.open) state.panel.setStatusSlot("Config save failed (reverted)");
    }
}

/// Sends a `model/select` RPC for `provider_opt`/`model_id`/`effort_opt`.
/// `client`, `state`, `provider_opt`, `model_id`, and `effort_opt` are `borrowed_in_cb` (never retained after serialization).
pub fn sendModelSelectRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    provider_opt: ?[]const u8,
    model_id: []const u8,
    effort_opt: ?[]const u8,
) !void {
    return sendModelSelectRpcOpts(l0, client, state, provider_opt, model_id, effort_opt, false);
}

/// Sends an effort-only `model/select` RPC for the active provider and model spec.
/// `client`, `state`, and `effort` are `borrowed_in_cb` (only serialized during this call; `effort` is not retained).
pub fn sendEffortSelectRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    effort: []const u8,
) !void {
    return sendModelSelectRpcOpts(l0, client, state, state.activeProvider(), state.activeModelSpec(), effort, true);
}

fn sendModelSelectRpcOpts(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    provider_opt: ?[]const u8,
    model_id: []const u8,
    effort_opt: ?[]const u8,
    effort_only: bool,
) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"model\":");
    try std.json.Stringify.encodeJsonString(model_id, .{}, &w.writer);
    if (provider_opt) |pid| {
        if (pid.len > 0) {
            try w.writer.writeAll(",\"provider\":");
            try std.json.Stringify.encodeJsonString(pid, .{}, &w.writer);
        }
    }
    if (effort_opt) |eff| {
        try w.writer.writeAll(",\"effort\":");
        try std.json.Stringify.encodeJsonString(eff, .{}, &w.writer);
    }
    if (effort_only) {
        try w.writer.writeAll(",\"effort_only\":true");
    }
    const verify = state.focus_layout and effort_opt == null and !effort_only;
    try w.writer.print(",\"persist\":true,\"verify\":{}}}", .{verify});
    const rid_opt = client.request("model/select", w.written()) catch null;
    state.switching_model = verify and rid_opt != null;
    state.req_model_select = rid_opt;
    state.pending_model_req_id = rid_opt;
    if (rid_opt == null) {
        state.rollbackPrevModel();
        state.setNotice("model/select failed (reverted)");
        if (state.panel.open) state.panel.setStatusSlot("Model switch failed (reverted)");
    }
}

fn jsonStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

fn jsonU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else null;
}

fn jsonU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer and v.integer >= 0) std.math.cast(u32, v.integer) else null;
}

fn jsonBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn sendApprovalResolveRpc(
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
    if (state.pending_approval) |*ap| {
        if (ap.approval_id == approval_id) {
            if (ap.has_session_id and ap.sessionId().len > 0) {
                try w.writer.writeAll(",\"session_id\":");
                try std.json.Stringify.encodeJsonString(ap.sessionId(), .{}, &w.writer);
            }
            if (ap.has_branch_generation or ap.has_session_id) {
                try w.writer.print(",\"branch_generation\":{d}", .{ap.branch_generation});
            }
        }
    }
    try w.writer.writeByte('}');
    const rid_opt = client.request("approval/resolve", w.written()) catch null;
    state.req_approval_resolve = rid_opt;
    if (state.pending_approval) |*ap| {
        if (rid_opt != null) {
            ap.submit_state = .submitting;
            state.setNotice("submitting approval...");
        } else {
            ap.submit_state = .failed;
            state.setNotice("approval send failed (retry / Esc deny / Ctrl+C interrupt)");
        }
    }
}

pub fn sendQuestionRespondRpc(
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
    try w.writer.print(",\"cancelled\":{}", .{cancelled});
    if (state.pending_question) |*pq| {
        if (std.mem.eql(u8, pq.questionId(), question_id)) {
            if (pq.has_session_id and pq.sessionId().len > 0) {
                try w.writer.writeAll(",\"session_id\":");
                try std.json.Stringify.encodeJsonString(pq.sessionId(), .{}, &w.writer);
            }
            if (pq.has_branch_generation or pq.has_session_id) {
                try w.writer.print(",\"branch_generation\":{d}", .{pq.branch_generation});
            }
        }
    }
    try w.writer.writeByte('}');
    const rid_opt = client.request("question/respond", w.written()) catch null;
    state.req_question_respond = rid_opt;
    if (state.pending_question) |*pq| {
        if (rid_opt != null) {
            pq.submit_state = .submitting;
            state.setNotice("submitting answer...");
        } else {
            pq.submit_state = .failed;
            state.setNotice("question send failed (retry / Ctrl+C interrupt)");
        }
    }
}

pub fn sendSessionChildrenRpc(client: *serve.Client, state: *TuiAppState) void {
    state.req_session_children = client.request("session/children", "{}") catch null;
}

/// `child_session_id` is borrowed_in_cb to serialize the request.
pub fn sendChildMessagesRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, child_session_id: []const u8) !void {
    if (child_session_id.len == 0) return;
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"session_id\":");
    try std.json.Stringify.encodeJsonString(child_session_id, .{}, &w.writer);
    try w.writer.writeByte('}');
    state.child_view.loading = true;
    state.child_view.setErrMsg("");
    state.child_view.req_id = client.request("session/messages", w.written()) catch null;
    if (state.child_view.req_id == null) {
        state.child_view.loading = false;
        state.child_view.setErrMsg("failed to request child transcript");
    }
}

fn requestChildMessagesReconcile(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, child_session_id: []const u8) void {
    if (child_session_id.len == 0) return;
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    w.writer.writeAll("{\"session_id\":") catch return;
    std.json.Stringify.encodeJsonString(child_session_id, .{}, &w.writer) catch return;
    w.writer.writeByte('}') catch return;
    const rid = client.request("session/messages", w.written()) catch null;
    if (rid != null) {
        state.child_view.req_id = rid;
        state.child_view.loading = true;
    }
}

/// `session_id_opt` is borrowed_in_cb to serialize the optional target ID with `scope`.
pub fn sendTurnInterruptScopedRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    session_id_opt: ?[]const u8,
    scope: InterruptScope,
) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"scope\":\"");
    try w.writer.writeAll(@tagName(scope));
    try w.writer.writeByte('"');
    if (session_id_opt) |sid| {
        if (sid.len > 0) {
            try w.writer.writeAll(",\"session_id\":");
            try std.json.Stringify.encodeJsonString(sid, .{}, &w.writer);
            try w.writer.writeByte('}');
            state.req_child_interrupt = client.request("turn/interrupt", w.written()) catch null;
            return;
        }
    }
    try w.writer.print(",\"client_op_id\":\"{s}\"", .{operationId(client)});
    if (scope == .current_turn) {
        // During compaction or another client's turn, wait for our own
        // turn_started instead of stopping whatever happens to be active.
        if (state.awaiting_turn_start) {
            // A whole-tree stop may already have been sent for this prompt.
            if (!state.turn_interrupt_requested) state.deferred_turn_stop = true;
            return;
        }
        if (state.durable_queue) {
            if (state.queue_turn_id != 0) try w.writer.print(",\"expected_turn\":{d}", .{state.queue_turn_id});
        } else if (state.md.currentMetrics()) |m| {
            if (m.server_turn) |tid| try w.writer.print(",\"turn_id\":{d}", .{tid});
        }
    } else if (state.durable_queue and state.queue_turn_id != 0) {
        try w.writer.print(",\"expected_turn\":{d}", .{state.queue_turn_id});
    }
    try w.writer.writeByte('}');
    _ = try client.request("turn/interrupt", w.written());
    state.deferred_turn_stop = false;
}

/// `session_id_opt` is borrowed_in_cb to serialize the optional target ID.
pub fn sendTurnInterruptRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, session_id_opt: ?[]const u8) !void {
    return sendTurnInterruptScopedRpc(l0, client, state, session_id_opt, .whole_tree);
}

pub fn sendJobsListRpc(client: *serve.Client, state: *TuiAppState) void {
    state.req_jobs_list = client.request("jobs/list", "{}") catch null;
    if (state.panel.tab == .jobs and state.panel.open) state.panel.setStatusSlot(if (state.req_jobs_list == null) "Refresh failed" else "Refreshing…");
}

pub fn sendJobsKillRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, job_id: u64) !void {
    const body = try l0.print("{{\"job_id\":{d}}}", .{job_id});
    defer l0.free(body);
    state.req_jobs_kill = client.request("jobs/kill", body) catch null;
}

/// A probe never updates the live provider. A model choice commits the same catalog.
pub fn requestConnection(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, model: ?[]const u8) !void {
    const form = &state.connection;
    const params = try std.json.Stringify.valueAlloc(l0, .{
        .id = if (form.target.items.len == 0) null else form.target.items,
        .base_url = form.url(),
        .use_existing = state.reuseKey(),
        .api_key = if (form.secret().len > 0) form.secret() else null,
        .probe_id = if (model != null) form.probe_id else null,
        .model = model,
    }, .{});
    defer {
        @memset(params, 0);
        l0.free(params);
    }
    const rid = client.request(if (model != null) "provider/set" else "provider/probe", params) catch {
        state.connectionStep(.failed);
        form.problem = .offline;
        return;
    };
    if (model != null) {
        state.req_provider_set = rid;
        state.connectionStep(.saving);
    } else {
        state.req_provider_probe = rid;
        state.connectionStep(.checking);
    }
}

fn acceptProviderProbe(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    state.req_provider_probe = null;
    state.connectionStep(.failed);
    const form = &state.connection;
    form.problem = .response;
    const ticket = obj.get("probe_id") orelse return;
    const models = obj.get("models") orelse return;
    if (ticket != .integer or ticket.integer <= 0 or models != .array) return;
    form.probe_id = @intCast(ticket.integer);
    form.clearModels(l0);
    try form.models.ensureTotalCapacity(l0, models.array.items.len);
    for (models.array.items) |item| {
        if (item != .string or item.string.len == 0) return;
        for (item.string) |b| if (b < 0x20 or b == 0x7f) return;
        if (form.editing and std.mem.eql(u8, state.activeModel(), item.string)) form.selected = form.models.items.len;
        form.models.appendAssumeCapacity(try l0.dupe(u8, item.string));
    }
    if (form.target.items.len > 0 and !std.mem.eql(u8, form.target.items, state.activeProvider())) {
        if (form.models.items.len == 0) return state.connectionStep(.manual);
        return requestConnection(l0, client, state, form.models.items[0]);
    }
    switch (form.models.items.len) {
        0 => state.connectionStep(.manual),
        1 => try requestConnection(l0, client, state, form.models.items[0]),
        else => state.connectionStep(.models),
    }
}

pub fn sendProviderSelectRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, provider_id: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"id\":");
    try std.json.Stringify.encodeJsonString(provider_id, .{}, &w.writer);
    try w.writer.writeAll(",\"persist\":true,\"refresh\":true}");
    const rid_opt = client.request("provider/select", w.written()) catch null;
    state.req_provider_select = rid_opt;
    state.pending_provider_req_id = rid_opt;
    if (rid_opt == null) {
        state.rollbackPrevModel();
        state.setNotice("provider/select failed (reverted)");
        if (state.panel.open) state.panel.setStatusSlot("Provider switch failed (reverted)");
    }
}

/// A8: 选中第 idx 个 provider 并通知后端。
pub fn applyProviderIdx(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, idx: usize) !void {
    if (idx >= state.providers.items.len) return;
    state.savePrevModelForRollback();
    state.selected_provider_idx = idx;
    const p = state.providers.items[idx];
    state.setActiveProviderBuf(p.id);
    state.setBaseUrlBuf(p.base_url);
    state.has_api_key = p.has_api_key;
    state.panel.setStatusSlot("Switching provider & refreshing models...");
    var nb: [96]u8 = undefined;
    state.setNotice(std.fmt.bufPrint(&nb, "{s} → {s}", .{ if (state.language() == .zh) "服务商" else "provider", p.id[0..@min(p.id.len, 64)] }) catch "provider switched");
    try sendProviderSelectRpc(l0, client, state, state.activeProvider());
}

/// A8: 选中第 idx 个 model 并通知后端。
pub fn applyModelIdx(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, idx: usize) !void {
    if (idx >= state.models.items.len) return;
    const m = state.models.items[idx];
    if (state.focus_layout) {
        if (state.req_model_select != null) return;
        state.setNotice(state.language().text("Checking model…", "正在验证模型…"));
        return sendModelSelectRpc(l0, client, state, m.provider_id, m.id, null);
    }
    state.savePrevModelForRollback();
    state.selected_model_idx = idx;
    if (m.provider_id.len > 0 and !std.mem.eql(u8, m.provider_id, state.activeProvider())) {
        state.setActiveProviderBuf(m.provider_id);
        state.syncSelectionToActiveProvider();
        for (state.providers.items) |p| {
            if (std.mem.eql(u8, p.id, m.provider_id)) {
                state.setBaseUrlBuf(p.base_url);
                state.has_api_key = p.has_api_key;
                break;
            }
        }
    }
    state.setActiveModelBuf(if (m.api_model_id.len > 0) m.api_model_id else m.id);
    state.setActiveModelSpecBuf(m.id);
    const was_non_reasoning = !state.active_supports_reasoning;
    state.active_context_window = m.context_window;
    state.active_max_output_tokens = m.max_output_tokens;
    state.active_supports_vision = m.supports_vision;
    state.active_supports_reasoning = m.supports_reasoning;
    if (!m.supports_reasoning) state.setEffortIdxByStr("off") else if (was_non_reasoning and std.mem.eql(u8, state.panel.currentEffort(), "off")) state.setEffortIdxByStr("high");
    state.refreshCapsSummary();
    state.panel.setStatusSlot("Switching model...");
    const prov_opt: ?[]const u8 = if (m.provider_id.len > 0) m.provider_id else null;
    var nb: [112]u8 = undefined;
    state.setNotice(std.fmt.bufPrint(&nb, "{s} → {s}", .{ if (state.language() == .zh) "模型" else "model", m.id[0..@min(m.id.len, 96)] }) catch "switching model");
    try sendModelSelectRpc(l0, client, state, prov_opt, m.id, null);
}

pub fn applyPickedConfigOption(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, fid: ConfigFieldId, idx: usize) !void {
    switch (fid) {
        .provider => try applyProviderIdx(l0, client, state, idx),
        .model => try applyModelIdx(l0, client, state, idx),
        else => if (state.panel.config_vp.selected == fid.idx() and idx < state.panel.field(fid).options.len)
            try updateConfigField(l0, client, state, fid, 0, idx),
    }
}

pub fn stepConfigField(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    field_id: ?ConfigFieldId,
    delta: i8,
) !void {
    try updateConfigField(l0, client, state, field_id, delta, null);
}

fn updateConfigField(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    field_id: ?ConfigFieldId,
    delta: i8,
    choice: ?usize,
) !void {
    if (field_id == .provider and state.providers.items.len > 0) {
        const n = state.providers.items.len;
        const next = if (delta > 0) (state.selected_provider_idx + 1) % n else (state.selected_provider_idx + n - 1) % n;
        try applyProviderIdx(l0, client, state, next);
    } else if (field_id == .model and state.models.items.len > 0) {
        const n = state.models.items.len;
        const next = if (delta > 0) (state.selected_model_idx + 1) % n else (state.selected_model_idx + n - 1) % n;
        try applyModelIdx(l0, client, state, next);
    } else if (field_id == .effort and !state.active_supports_reasoning) {
        state.setEffortIdxByStr("off");
        state.panel.setStatusSlot("Reasoning disabled by active model capabilities");
    } else {
        if (field_id == .model or field_id == .effort) state.savePrevModelForRollback();
        const prev_opt: usize = if (field_id) |fid| blk: {
            if (fid == .permission_mode and state.pending_config_txs[fid.idx()] != null) {
                break :blk state.committed_perm_opt;
            }
            break :blk state.panel.field(fid).selected_opt;
        } else 0;
        const outcome = state.panel.updateSelectedConfig(delta, choice);
        if (outcome == .theme_changed or outcome == .updated) {
            if (field_id) |fid| {
                syncLocalStateFromPanelField(state, fid);
                switch (fid) {
                    .model => {
                        const picked = state.panel.currentModel();
                        state.setActiveModelBuf(picked);
                        state.setActiveModelSpecBuf(picked);
                        try sendModelSelectRpc(l0, client, state, state.activeProvider(), picked, null);
                    },
                    .effort => {
                        var nb: [64]u8 = undefined;
                        state.setFeedback(if (state.panel.open) .routine else .message, comp.formatConfigNotice(&nb, "effort", state.activeEffortStr()));
                        try sendEffortSelectRpc(l0, client, state, state.activeEffortStr());
                    },
                    .theme, .view, .shimmer, .language, .smooth_timeline, .code_line_numbers, .cursor_shape, .cursor_blink, .mouse, .notify, .exit_summary, .permission_mode, .running_queue_mode, .compaction_enabled, .sandbox_enforcement, .mcp_enabled, .trace_auto_enabled => {
                        const f = state.panel.field(fid);
                        var nb: [96]u8 = undefined;
                        state.setFeedback(if (state.panel.open) .routine else .message, comp.formatConfigNotice(&nb, f.key, f.value()));
                        try sendConfigSetFieldRpc(l0, client, state, fid, prev_opt, f.selected_opt);
                    },
                    else => {},
                }
            }
        }
    }
}

pub fn applyProviderPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) void {
    if (obj.get("id")) |v| if (v == .string and v.string.len > 0) state.setActiveProviderBuf(v.string);
    if (obj.get("base_url")) |v| if (v == .string) state.setBaseUrlBuf(v.string);
    if (obj.get("key_from_env")) |v| if (v == .bool) {
        state.key_from_env = v.bool;
    };
    if (obj.get("has_api_key")) |v| if (v == .bool) {
        state.has_api_key = v.bool;
    };
    if (obj.get("model")) |v| if (v == .string) state.setActiveModelBuf(v.string);
    if (obj.get("model_spec")) |v| {
        if (v == .string) state.setActiveModelSpecBuf(v.string);
    } else if (obj.get("model")) |v| if (v == .string) state.setActiveModelSpecBuf(v.string);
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
    if (obj.get("providers")) |pv| if (pv == .array) {
        state.clearProviders(l0);
        for (pv.array.items) |item| {
            if (item != .object) continue;
            const pobj = item.object;
            const pid = if (pobj.get("id")) |iv| if (iv == .string) iv.string else continue else continue;
            const burl = if (pobj.get("base_url")) |bv| if (bv == .string) bv.string else "" else "";
            const has_k = if (pobj.get("has_api_key")) |kv| if (kv == .bool) kv.bool else false else false;
            const is_act = if (pobj.get("is_active")) |av| if (av == .bool) av.bool else false else false;
            const dup_id = l0.dupe(u8, pid) catch continue;
            const dup_url = l0.dupe(u8, burl) catch {
                l0.free(dup_id);
                continue;
            };
            const label = if (pobj.get("display_name")) |v| if (v == .string) v.string else "" else "";
            const name = l0.dupe(u8, label) catch {
                l0.free(dup_id);
                l0.free(dup_url);
                continue;
            };
            state.providers.append(l0, .{
                .display_name = name,
                .enabled = if (pobj.get("enabled")) |v| v != .bool or v.bool else true,
                .id = dup_id,
                .base_url = dup_url,
                .has_api_key = has_k,
                .is_active = is_act,
            }) catch {
                l0.free(dup_id);
                l0.free(dup_url);
                l0.free(name);
            };
        }
    };
    if (!state.active_supports_reasoning) state.setEffortIdxByStr("off");
    state.syncSelectionToActiveProvider();
    // The server has just checked this endpoint. A previous discovery snapshot
    // may describe different capabilities for the same provider/model pair.
    if (state.switching_model) {
        state.refreshCapsSummary();
    } else state.syncSelectionToActiveModel();
    state.committed_effort_opt = state.panel.field(.effort).selected_opt;
    state.commitModelProviderSnapshot();
}

pub fn applyConfigPayload(state: *TuiAppState, obj: std.json.ObjectMap) void {
    var applied_view_from_fields: ?[]const u8 = null;
    // 1. Hydrate from self-describing `"fields"` descriptors if provided by serve.zig
    if (obj.get("fields")) |fv| if (fv == .array) {
        for (fv.array.items) |item| {
            if (item != .object) continue;
            const fobj = item.object;
            const k = if (fobj.get("key")) |kv| if (kv == .string) kv.string else continue else continue;
            for (&state.panel.config_fields, 0..) |*cf, idx| {
                if (!std.mem.eql(u8, cf.key, k)) continue;
                if (fobj.get("value")) |vv| if (vv == .string) {
                    if (std.mem.eql(u8, k, "permission_mode")) {
                        if (parseCanonicalPermStr(vv.string)) |norm| {
                            setFieldOptionByStr(cf, norm);
                            state.committed_perm_opt = cf.selected_opt;
                        }
                    } else {
                        setFieldOptionByStr(cf, vv.string);
                        if (std.mem.eql(u8, k, "tui.view")) applied_view_from_fields = vv.string;
                    }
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

    // 2. Flat key hydration (canonical keys only)
    if (obj.get("tui_cursor_shape")) |v| if (v == .string) {
        setFieldOptionByStr(state.panel.fieldPtr(.cursor_shape), v.string);
    };
    if (obj.get("tui_language")) |v| if (v == .string) {
        const previous = state.language();
        setFieldOptionByStr(state.panel.fieldPtr(.language), v.string);
        if (previous != state.language()) syncLocalStateFromPanelField(state, .language);
    };
    if (obj.get("tui_theme")) |v| if (v == .string and state.theme_preview_orig_opt == null) {
        setFieldOptionByStr(state.panel.fieldPtr(.theme), v.string);
        syncLocalStateFromPanelField(state, .theme);
    };
    if (obj.get("tui_notify")) |v| if (v == .string) {
        setFieldOptionByStr(state.panel.fieldPtr(.notify), v.string);
        syncLocalStateFromPanelField(state, .notify);
    };
    if (obj.get("version")) |v| if (v == .string) state.chrome.setVersion(v.string);
    if (obj.get("effort")) |v| if (v == .string) {
        if (state.active_supports_reasoning) state.setEffortIdxByStr(v.string) else state.setEffortIdxByStr("off");
    };
    if (obj.get("tui_view")) |v| if (v == .string) {
        if (applied_view_from_fields == null or !std.mem.eql(u8, applied_view_from_fields.?, v.string)) {
            setFieldOptionByStr(state.panel.fieldPtr(.view), v.string);
            syncLocalStateFromPanelField(state, .view);
        }
    };
    inline for (.{ ConfigFieldId.shimmer, ConfigFieldId.smooth_timeline, ConfigFieldId.code_line_numbers, ConfigFieldId.cursor_blink }, .{ "tui_shimmer", "tui_smooth_timeline", "tui_code_line_numbers", "tui_cursor_blink" }) |field, key| {
        if (obj.get(key)) |v| {
            if (v == .bool) {
                setFieldOptionByStr(state.panel.fieldPtr(field), if (v.bool) "true" else "false");
            } else if (v == .string) {
                const norm = if (std.mem.eql(u8, v.string, "off") or std.mem.eql(u8, v.string, "false")) "false" else "true";
                setFieldOptionByStr(state.panel.fieldPtr(field), norm);
            }
            syncLocalStateFromPanelField(state, field);
        }
    }
    if (obj.get("permission_mode")) |v| if (v == .string) {
        if (parseCanonicalPermStr(v.string)) |norm| {
            setFieldOptionByStr(state.panel.fieldPtr(.permission_mode), norm);
            state.committed_perm_opt = state.panel.field(.permission_mode).selected_opt;
        }
    };
    if (obj.get("running_queue_mode")) |v| if (v == .string) {
        setFieldOptionByStr(state.panel.fieldPtr(.running_queue_mode), v.string);
        syncLocalStateFromPanelField(state, .running_queue_mode);
    };
    if (obj.get("tui_mouse")) |v| {
        if (v == .bool) {
            setFieldOptionByStr(state.panel.fieldPtr(.mouse), if (v.bool) "true" else "false");
            syncLocalStateFromPanelField(state, .mouse);
        } else if (v == .string) {
            const norm = if (std.mem.eql(u8, v.string, "false") or std.mem.eql(u8, v.string, "off")) "false" else "true";
            setFieldOptionByStr(state.panel.fieldPtr(.mouse), norm);
            syncLocalStateFromPanelField(state, .mouse);
        }
    }
    if (obj.get("tui_exit_summary")) |v| {
        if (v == .bool) {
            setFieldOptionByStr(state.panel.fieldPtr(.exit_summary), if (v.bool) "true" else "false");
            syncLocalStateFromPanelField(state, .exit_summary);
        } else if (v == .string) {
            const norm = if (std.mem.eql(u8, v.string, "false") or std.mem.eql(u8, v.string, "off")) "false" else "true";
            setFieldOptionByStr(state.panel.fieldPtr(.exit_summary), norm);
            syncLocalStateFromPanelField(state, .exit_summary);
        }
    }
    if (obj.get("compaction_enabled")) |v| {
        if (v == .bool) {
            setFieldOptionByStr(state.panel.fieldPtr(.compaction_enabled), if (v.bool) "true" else "false");
        } else if (v == .string) {
            const norm = if (std.mem.eql(u8, v.string, "false") or std.mem.eql(u8, v.string, "off")) "false" else "true";
            setFieldOptionByStr(state.panel.fieldPtr(.compaction_enabled), norm);
        }
    }
    if (obj.get("trace_auto_enabled")) |v| {
        if (v == .bool) {
            setFieldOptionByStr(state.panel.fieldPtr(.trace_auto_enabled), if (v.bool) "true" else "false");
        } else if (v == .string) {
            const norm = if (std.mem.eql(u8, v.string, "false") or std.mem.eql(u8, v.string, "off")) "false" else "true";
            setFieldOptionByStr(state.panel.fieldPtr(.trace_auto_enabled), norm);
        }
    }
    if (obj.get("branch_generation")) |v| if (v == .integer and v.integer >= 0) {
        state.branch_generation = @intCast(v.integer);
    };
}

pub fn applyModelsPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    if (obj.get("active_provider")) |v| if (v == .string and v.string.len > 0) state.setActiveProviderBuf(v.string);
    if (obj.get("active_model")) |v| if (v == .string) state.setActiveModelBuf(v.string);
    if (obj.get("active_model_spec")) |v| {
        if (v == .string) state.setActiveModelSpecBuf(v.string);
    } else if (obj.get("active_model")) |v| if (v == .string) state.setActiveModelSpecBuf(v.string);
    if (obj.get("active_effort")) |v| if (v == .string) state.setEffortIdxByStr(v.string);

    if (obj.get("models")) |mv| if (mv == .array) {
        state.clearModels(l0);
        for (mv.array.items) |item| {
            if (item != .object) continue;
            const mobj = item.object;
            const id = if (mobj.get("id")) |iv| if (iv == .string) iv.string else continue else continue;
            const api_id = if (mobj.get("api_model_id")) |av| if (av == .string) av.string else "" else "";
            const prov_id = if (mobj.get("provider_id")) |pv| if (pv == .string) pv.string else "" else "";
            const ctx: u32 = if (mobj.get("context_window")) |cv| if (cv == .integer and cv.integer > 0) @intCast(cv.integer) else Telemetry.fallback_model_ctx else Telemetry.fallback_model_ctx;
            const max_out: u32 = if (mobj.get("max_output_tokens")) |ov| if (ov == .integer and ov.integer > 0) @intCast(ov.integer) else Telemetry.fallback_model_out else Telemetry.fallback_model_out;
            const vis: bool = if (mobj.get("supports_vision")) |vv| if (vv == .bool) vv.bool else false else false;
            const reas: bool = if (mobj.get("supports_reasoning")) |rv| if (rv == .bool) rv.bool else false else false;
            const disc: bool = if (mobj.get("discovered")) |dv| if (dv == .bool) dv.bool else false else false;
            const dup_id = try l0.dupe(u8, id);
            errdefer l0.free(dup_id);
            const dup_api: []u8 = if (api_id.len > 0) try l0.dupe(u8, api_id) else &.{};
            errdefer if (dup_api.len > 0) l0.free(dup_api);
            const dup_prov = try l0.dupe(u8, prov_id);
            errdefer l0.free(dup_prov);
            try state.models.append(l0, .{
                .id = dup_id,
                .api_model_id = dup_api,
                .provider_id = dup_prov,
                .context_window = ctx,
                .max_output_tokens = max_out,
                .supports_vision = vis,
                .supports_reasoning = reas,
                .discovered = disc,
                .manual = if (mobj.get("manual")) |v| v == .bool and v.bool else false,
            });
        }
    };
    state.syncSelectionToActiveProvider();
    state.syncSelectionToActiveModel();
    state.committed_effort_opt = state.panel.field(.effort).selected_opt;
    state.commitModelProviderSnapshot();
    state.rebuildModelChoices(l0, if (state.connection.query.items.len == 0) state.selected_model_idx else null);
}

pub fn applyJobsListPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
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

// A failure can precede the injection reply or a session switch result.
// Recover unconfirmed steers only when their session is known; paused
// follow-ups remain in the queue for explicit review/resume.
pub fn restorePausedQueue(l0: std.mem.Allocator, state: *TuiAppState) !void {
    if (state.switching_session or state.req_turn_inject != null) return;
    try state.restoreSteerDraft(l0);
    if (!state.queue_recovery_pending or state.editing_queue) return;
    state.queue_recovery_pending = false;
}

fn pauseAfterFailure(l0: std.mem.Allocator, state: *TuiAppState, same_session: bool) !void {
    if (!state.is_running and !state.inject_follow_up) {
        state.awaiting_turn_start = false;
        state.deferred_turn_stop = false;
        state.turn_interrupt_requested = false;
        state.preceding_turn = null;
        state.req_turn_inject = null;
        state.pending_turn_prompt_sha256 = null;
        state.steer_draft_pending = state.pending_steers.items.items.len > 0;
    }
    state.queue_auto_paused = true;
    state.queue_waiting = false;
    state.queue_hold = 0;
    if (same_session) {
        state.queue_recovery_pending = true;
        try restorePausedQueue(l0, state);
    }
}

fn captureDurableRetryPrompt(l0: std.mem.Allocator, state: *TuiAppState, p: std.json.ObjectMap) !bool {
    if (!state.durable_queue) return false;
    const sha_opt = jsonStr(p, "prompt_sha256");
    const op_id_opt = jsonStr(p, "client_op_id");
    const local_unredacted: ?[]const u8 = blk: {
        if (sha_opt) |sha| {
            if (state.pending_turn_prompt) |pending| {
                if (TuiAppState.sha256HexMatchesText(pending, sha)) break :blk pending;
            }
            if (state.historyLen() > 0) {
                const latest = state.historyAt(state.historyLen() - 1);
                if (TuiAppState.sha256HexMatchesText(latest, sha)) break :blk latest;
            }
            if (state.peekLocalQueuedPrompt(sha)) |queued_text| break :blk queued_text;
        } else if (op_id_opt) |op_id| {
            if (std.mem.eql(u8, op_id, &state.pending_op) and state.historyLen() > 0) {
                break :blk state.historyAt(state.historyLen() - 1);
            }
        }
        break :blk null;
    };
    const direct: ?[]const u8 = if (jsonStr(p, "prompt")) |pr| (if (pr.len > 0) pr else null) else null;
    const src = local_unredacted orelse direct orelse blk: {
        const op_id = op_id_opt orelse return false;
        for (state.queue.items.items) |qitem| {
            if (qitem.client_op_id) |qop| {
                if (std.mem.eql(u8, qop, op_id)) break :blk qitem.text;
            }
        }
        return false;
    };
    state.clearRetry(l0);
    state.retry_prompt = try l0.dupe(u8, src);
    return true;
}

fn rememberRetry(l0: std.mem.Allocator, state: *TuiAppState) !void {
    if (state.historyLen() == 0) return;
    const prompt = try l0.dupe(u8, state.historyAt(state.historyLen() - 1));
    state.clearRetry(l0);
    state.retry_prompt = prompt;
}

fn showTurnFailure(l0: std.mem.Allocator, state: *TuiAppState, message: []const u8) !void {
    const reason = attachmentMessage(state, if (message.len > 0) message else "turn failed");
    state.setNotice(reason);
    const err_line = try formatTranscriptErrorAlloc(l0, state.language(), null, reason, friendlyErrorLong(state.language(), message));
    defer l0.free(err_line);
    try appendLocalMessage(l0, state, err_line);
    state.immediate_render_needed = true;
}

fn appendLocalMessage(l0: std.mem.Allocator, state: *TuiAppState, text: []const u8) !void {
    try flushStreamPacer(l0, state);
    try state.md.feedText(l0, text);
    try state.md.flushPending(l0);
}

pub fn handleMcpStatusResponse(l0: std.mem.Allocator, state: *TuiAppState, robj: std.json.ObjectMap) !void {
    const enabled = if (robj.get("enabled")) |v| if (v == .bool) v.bool else false else false;
    const busy = if (robj.get("busy")) |v| if (v == .bool) v.bool else false else false;
    const load_error = if (robj.get("load_error")) |v| if (v == .string) v.string else "" else "";
    const live_servers: u64 = if (robj.get("live_servers")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;

    if (!enabled) {
        try appendLocalMessage(l0, state, "\n[mcp] disabled — enable via Ctrl+P (mcp enabled) or `zbit config set mcp.enabled true`\n");
        state.setNotice("mcp disabled");
        return;
    }
    if (load_error.len > 0) {
        const line = try l0.print("\n[mcp] load error: {s}\n", .{load_error});
        defer l0.free(line);
        try appendLocalMessage(l0, state, line);
        state.setNotice("mcp load error");
        return;
    }

    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();

    var srv_count: usize = 0;
    var total_tools: u64 = 0;
    const servers_opt: ?[]const std.json.Value = if (robj.get("servers")) |sv| if (sv == .array) sv.array.items else null else null;
    if (servers_opt) |items| {
        srv_count = items.len;
        for (items) |it| {
            if (it != .object) continue;
            if (it.object.get("cached_tools")) |tv| if (tv == .integer and tv.integer >= 0) {
                total_tools += @intCast(tv.integer);
            };
        }
    }

    try w.writer.print("\n[mcp] enabled{s} ({d} server(s), {d} live, {d} cached tool(s))\n", .{
        if (busy) " [busy]" else "",
        srv_count,
        live_servers,
        total_tools,
    });
    if (servers_opt) |items| {
        for (items) |it| {
            if (it != .object) continue;
            const sobj = it.object;
            const id = if (sobj.get("id")) |v| if (v == .string) v.string else "?" else "?";
            const srv_enabled = if (sobj.get("enabled")) |v| if (v == .bool) v.bool else false else false;
            const st = if (sobj.get("state")) |v| if (v == .string) v.string else "unknown" else "unknown";
            const proto = if (sobj.get("protocol")) |v| if (v == .string) v.string else "" else "";
            const tools_n: u64 = if (sobj.get("cached_tools")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
            const needs_disc = if (sobj.get("needs_discovery")) |v| if (v == .bool) v.bool else false else false;
            if (!srv_enabled) {
                try w.writer.print("- {s} [disabled]\n", .{id});
            } else if (needs_disc) {
                try w.writer.print("- {s} [{s}] needs discovery ({s})\n", .{ id, st, proto });
            } else {
                try w.writer.print("- {s} [{s}] tools={d} ({s})\n", .{ id, st, tools_n, proto });
            }
        }
    }
    try appendLocalMessage(l0, state, w.written());
    state.setNotice(if (busy) "mcp status cached (call in flight)" else "mcp status loaded");
}

pub fn applyExtListPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    if (obj.get("skills")) |skills_val| if (skills_val == .array) {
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
    };

    if (obj.get("commands")) |cmds_val| if (cmds_val == .array) {
        var cmds: std.ArrayList(CustomCommandItem) = .empty;
        errdefer {
            for (cmds.items) |c| {
                l0.free(c.name);
                l0.free(c.description);
                l0.free(c.template);
            }
            cmds.deinit(l0);
        }
        for (cmds_val.array.items) |item| {
            if (item != .object) continue;
            const name = if (item.object.get("name")) |nv| if (nv == .string and nv.string.len > 0) nv.string else continue else continue;
            const desc = if (item.object.get("description")) |dv| if (dv == .string) dv.string else "" else "";
            const tpl = if (item.object.get("template")) |tv| if (tv == .string) tv.string else "" else "";
            const d_name = try l0.dupe(u8, name);
            errdefer l0.free(d_name);
            const d_desc = try l0.dupe(u8, desc);
            errdefer l0.free(d_desc);
            const d_tpl = try l0.dupe(u8, tpl);
            errdefer l0.free(d_tpl);
            try cmds.append(l0, .{ .name = d_name, .description = d_desc, .template = d_tpl });
        }
        state.clearCustomCommands(l0);
        state.custom_commands.deinit(l0);
        state.custom_commands = cmds;
    };

    if (obj.get("rules")) |rules_val| if (rules_val == .array) {
        var rules: std.ArrayList(RuleHookSummary) = .empty;
        errdefer {
            for (rules.items) |r| {
                l0.free(r.id);
                l0.free(r.point);
                l0.free(r.action);
                l0.free(r.source);
            }
            rules.deinit(l0);
        }
        for (rules_val.array.items) |item| {
            if (item != .object) continue;
            const id = if (item.object.get("id")) |iv| if (iv == .string) iv.string else continue else continue;
            const pt = if (item.object.get("point")) |pv| if (pv == .string) pv.string else "" else "";
            const act = if (item.object.get("action")) |av| if (av == .string) av.string else "" else "";
            const src = if (item.object.get("source")) |sv| if (sv == .string) sv.string else "" else "";
            const d_id = try l0.dupe(u8, id);
            errdefer l0.free(d_id);
            const d_pt = try l0.dupe(u8, pt);
            errdefer l0.free(d_pt);
            const d_act = try l0.dupe(u8, act);
            errdefer l0.free(d_act);
            const d_src = try l0.dupe(u8, src);
            errdefer l0.free(d_src);
            try rules.append(l0, .{ .id = d_id, .point = d_pt, .action = d_act, .source = d_src });
        }
        state.clearLoadedRules(l0);
        state.loaded_rules.deinit(l0);
        state.loaded_rules = rules;
    };
}

pub fn applyContextStatsPayload(state: *TuiAppState, obj: std.json.ObjectMap) void {
    var ct = state.ctx_telemetry;
    ct.loaded = true;
    if (obj.get("context_window")) |v| if (v == .integer and v.integer > 0) {
        ct.context_window = @intCast(v.integer);
    };
    if (obj.get("reserve_tokens")) |v| if (v == .integer and v.integer >= 0) {
        ct.reserve_tokens = @intCast(v.integer);
    };
    if (obj.get("keep_recent_tokens")) |v| if (v == .integer and v.integer >= 0) {
        ct.keep_recent_tokens = @intCast(v.integer);
    };
    if (obj.get("l0_a_bytes")) |v| if (v == .integer and v.integer >= 0) {
        ct.l0_a_bytes = @intCast(v.integer);
    };
    if (obj.get("l0_b_bytes")) |v| if (v == .integer and v.integer >= 0) {
        ct.l0_b_bytes = @intCast(v.integer);
    };
    if (obj.get("l0_tools_json_bytes")) |v| if (v == .integer and v.integer >= 0) {
        ct.l0_tools_json_bytes = @intCast(v.integer);
    };
    if (obj.get("l0_total_bytes")) |v| if (v == .integer and v.integer >= 0) {
        ct.l0_total_bytes = @intCast(v.integer);
    };
    if (obj.get("l0_est_tokens")) |v| if (v == .integer and v.integer >= 0) {
        ct.l0_est_tokens = @intCast(v.integer);
    };
    if (obj.get("l0_prefix_sha256")) |v| if (v == .string) {
        const n = @min(v.string.len, ct.l0_prefix_hex.len);
        @memcpy(ct.l0_prefix_hex[0..n], v.string[0..n]);
        ct.l0_prefix_hex_len = n;
    };
    if (obj.get("l1_bytes")) |v| if (v == .integer and v.integer >= 0) {
        ct.l1_bytes = @intCast(v.integer);
    };
    if (obj.get("l1_est_tokens")) |v| if (v == .integer and v.integer >= 0) {
        ct.l1_est_tokens = @intCast(v.integer);
    };
    if (obj.get("l1_segments")) |v| if (v == .integer and v.integer >= 0) {
        ct.l1_segments = @intCast(v.integer);
    };
    if (obj.get("l1_message_count")) |v| if (v == .integer and v.integer >= 0) {
        ct.l1_message_count = @intCast(v.integer);
    };
    if (obj.get("total_est_tokens")) |v| if (v == .integer and v.integer >= 0) {
        ct.total_est_tokens = @intCast(v.integer);
    };
    if (obj.get("utilization_pct")) |v| if (v == .integer and v.integer >= 0) {
        ct.utilization_pct = @intCast(@min(v.integer, 100));
    };
    if (obj.get("last_prompt_tokens")) |v| if (v == .integer and v.integer >= 0) {
        ct.last_prompt_tokens = @intCast(v.integer);
    };
    if (obj.get("last_cached_tokens")) |v| if (v == .integer and v.integer >= 0) {
        ct.last_cached_tokens = @intCast(v.integer);
    };
    if (obj.get("last_cache_n")) |v| if (v == .integer and v.integer >= 0) {
        ct.last_cache_n = @intCast(v.integer);
    };
    if (obj.get("kv_hit_pct")) |v| if (v == .integer and v.integer >= 0) {
        ct.kv_hit_pct = @intCast(@min(v.integer, 100));
    };
    if (obj.get("cache_regressions")) |v| if (v == .integer and v.integer >= 0) {
        ct.cache_regressions = @intCast(v.integer);
    };
    if (obj.get("prune_count")) |v| if (v == .integer and v.integer >= 0) {
        ct.prune_count = @intCast(v.integer);
    };
    if (obj.get("compaction_count")) |v| if (v == .integer and v.integer >= 0) {
        ct.compaction_count = @intCast(v.integer);
    };
    if (obj.get("unknown_call_count")) |v| if (v == .integer and v.integer >= 0) {
        ct.unknown_call_count = @intCast(v.integer);
    };
    if (obj.get("follow_up_queued")) |v| if (v == .integer and v.integer >= 0) {
        ct.follow_up_queued = @intCast(v.integer);
    };
    if (obj.get("steer_queued")) |v| if (v == .integer and v.integer >= 0) {
        ct.steer_queued = @intCast(v.integer);
    };
    state.ctx_telemetry = ct;
    if (ct.last_prompt_tokens > 0 and state.prompt_tokens == 0) {
        state.prompt_tokens = ct.last_prompt_tokens;
        state.cached_tokens = @max(ct.last_cached_tokens, ct.last_cache_n);
        state.ctx_pct = ct.utilization_pct;
        state.kv_pct = ct.kv_hit_pct;
    } else if (state.prompt_tokens == 0 and ct.total_est_tokens > 0) {
        state.ctx_pct = ct.utilization_pct;
    }
}

pub fn applyWorkspaceFilesPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    const files_val = obj.get("files") orelse {
        state.workspace_files_state = .failed;
        return;
    };
    if (files_val != .array) {
        state.workspace_files_state = .failed;
        return;
    }
    if (state.lastFileQuery().len == 0) {
        if (obj.get("has_more")) |hm| {
            if (hm == .bool) {
                state.workspace_files_capped = hm.bool;
            } else {
                state.workspace_files_capped = (files_val.array.items.len >= 256);
            }
        } else {
            state.workspace_files_capped = (files_val.array.items.len >= 256);
        }
    }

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
    state.workspace_files_state = .loaded;
}

pub fn applySessionsListPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    try applySessionsListPagePayload(l0, state, obj, false);
}

pub fn applySessionsListPagePayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap, append: bool) !void {
    if (!append) {
        state.clearSessions(l0);
    }
    state.sessions_has_more = if (obj.get("has_more")) |v| if (v == .bool) v.bool else false else false;
    if (obj.get("next_cursor")) |v| {
        if (v == .string and v.string.len > 0) {
            state.setSessionsNextCursor(v.string);
        } else {
            state.setSessionsNextCursor("");
        }
    } else {
        state.setSessionsNextCursor("");
    }
    const arr_val = obj.get("sessions") orelse {
        if (!append) state.sessions_total = 0;
        return;
    };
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

        // ID-based deduplication across paginated/refreshed session lists
        var existing_idx: ?usize = null;
        for (state.sessions.items, 0..) |ex, idx| {
            if (std.mem.eql(u8, ex.id, id)) {
                existing_idx = idx;
                break;
            }
        }
        if (existing_idx) |eidx| {
            const path_dup = try l0.dupe(u8, path);
            errdefer l0.free(path_dup);
            const title_dup = try l0.dupe(u8, title);
            l0.free(state.sessions.items[eidx].path);
            l0.free(state.sessions.items[eidx].title);
            state.sessions.items[eidx].path = path_dup;
            state.sessions.items[eidx].title = title_dup;
            state.sessions.items[eidx].turns = turns;
            state.sessions.items[eidx].updated_sec = upd;
            state.sessions.items[eidx].is_current = is_cur;
            continue;
        }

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
    state.sessions_total = if (obj.get("total")) |v|
        if (v == .integer and v.integer >= 0) @intCast(v.integer) else state.sessions.items.len
    else
        state.sessions.items.len;
}

fn readReplySummary(m: *md_mod.TurnMetrics, obj: std.json.ObjectMap) bool {
    const v = obj.get("turn_summary") orelse return false;
    if (v != .object) return false;
    const model = jsonStr(v.object, "model") orelse return false;
    const elapsed = jsonU64(v.object, "elapsed_ms") orelse return false;
    const rate = jsonU64(v.object, "tok_per_sec") orelse return false;
    if (rate > std.math.maxInt(u32) or model.len > m.model.len) return false;
    m.setModel(model);
    m.elapsed_ms = elapsed;
    m.receipt_rate = @intCast(rate);
    return true;
}

fn feedTranscriptMessagesIntoMarkdown(
    l0: std.mem.Allocator,
    md: *md_mod.MarkdownStreamState,
    state_for_history: ?*TuiAppState,
    items: []const std.json.Value,
) !void {
    for (items) |item| {
        if (item != .object) continue;
        const mobj = item.object;
        const role = if (mobj.get("role")) |rv| if (rv == .string) rv.string else "" else "";
        const name = if (mobj.get("name")) |nv| if (nv == .string) nv.string else "tool" else "tool";
        const content = if (mobj.get("content")) |cv| if (cv == .string) cv.string else "" else "";
        const msg_turn_id: ?u64 = if (mobj.get("turn_id")) |tv|
            if (tv == .integer and tv.integer > 0) @intCast(tv.integer) else null
        else
            null;
        if (msg_turn_id) |tid| md.noteSeenTurnId(tid);
        if (std.mem.eql(u8, role, "user")) {
            if (content.len > 0) {
                try md.appendUserMessageWithTurnId(l0, content, msg_turn_id);
                if (state_for_history) |st| try st.pushHistory(l0, content);
            }
        } else if (std.mem.eql(u8, role, "assistant")) {
            if (content.len > 0) {
                try md.feedReply(l0, content);
                try md.flushPending(l0);
            }
            if (md.currentMetrics()) |m| {
                const same_turn = msg_turn_id == null or msg_turn_id.? == md.turn_ids.items[md.turn_ids.items.len - 1];
                if (same_turn and readReplySummary(m, mobj)) {
                    if (msg_turn_id) |id| md.last_done_turn = @max(md.last_done_turn, id);
                    m.outcome = .completed;
                    m.reply_end = md.lines.items.len -| md.last_turn_start_li;
                }
            } else if (msg_turn_id) |id| {
                var summary: md_mod.TurnMetrics = .{ .server_turn = id, .outcome = .completed, .reply_end = md.lines.items.len };
                if (readReplySummary(&summary, mobj)) {
                    md.last_done_turn = @max(md.last_done_turn, id);
                    md.leading_summary = summary;
                }
            }
        } else if (std.mem.eql(u8, role, "tool")) {
            const args_sum = if (mobj.get("args_summary")) |sv| if (sv == .string) sv.string else "" else "";
            const is_err = if (mobj.get("is_error")) |ev| if (ev == .bool) ev.bool else false else false;
            try md.appendToolStartWithTarget(l0, "", name, args_sum);
            try md.appendToolEndWithTarget(l0, "", name, args_sum, is_err, content);
        } else if (std.mem.eql(u8, role, "system")) {
            if (content.len > 0) {
                try md.feedText(l0, content);
                try md.feedText(l0, "\n");
                try md.flushPending(l0);
            }
        }
    }
}

fn updateTranscriptPaginationMeta(state: *TuiAppState, obj: std.json.ObjectMap) void {
    if (obj.get("session_id")) |sv| if (sv == .string and sv.string.len > 0) {
        state.setTranscriptSessionId(sv.string);
    };
    state.transcript_has_more_before = if (obj.get("has_more_before")) |v| if (v == .bool) v.bool else false else false;
    state.transcript_oldest_msg_index = if (obj.get("oldest_msg_index")) |v|
        if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0
    else
        0;
    state.transcript_earlier_messages = if (obj.get("earlier_messages")) |v|
        if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0
    else
        0;
    state.transcript_total_messages = if (obj.get("total_messages")) |v|
        if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0
    else
        0;
    if (obj.get("before_cursor")) |v| {
        if (v == .string and v.string.len > 0) {
            state.setTranscriptBeforeCursor(v.string);
        } else {
            state.setTranscriptBeforeCursor("");
        }
    } else {
        state.setTranscriptBeforeCursor("");
    }
}

pub fn hydrateTranscriptMessages(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    state.session_epoch +%= 1;
    state.metric_index = null;
    state.clearDraftMemory(l0);
    state.switching_session = false;
    state.active_turn_epoch = null;
    state.turn_interrupt_requested = false;
    state.queue_auto_paused = false;
    state.queue_peer_held = false;
    state.resetTranscriptPagination();
    state.clearPendingTurnPrompt(l0);
    state.clearPendingSteers(l0);
    state.clearLocalQueuedPrompts(l0);
    state.queue.clearOtherEpochs(l0, state.session_epoch);
    state.req_queue_list = null;
    state.req_queue_change = null;
    state.queue_turn_id = 0;
    state.queue_hold = 0;
    state.queue_cancel_id = 0;
    state.queue_cancel_digest = null;
    state.queue_opening = false;
    state.queue_promoting = false;
    state.queue_from_snapshot = false;
    state.queue_waiting = false;
    state.queue_version = 0;
    state.pacer.clearRetainingCapacity();
    state.ticker_active.store(false, .release);
    state.invalidatePathCache();
    state.md.reset(l0);
    state.clearHistory(l0);
    state.chrome.clearTodos(l0);
    state.chrome.clearModifiedFiles(l0);
    state.setGlobalDetailFold(.inherit);
    state.clearFoldOverrides();
    state.focus_key = null;
    state.clearAllInteractions(l0);
    state.clearSubagents(l0);
    state.exitChildView(l0);
    state.agents_modal_open = false;
    state.setRootSessionId("");
    state.prompt_tokens = 0;
    state.cached_tokens = 0;
    state.completion_tokens = 0;
    state.session_total_prompt_tokens = 0;
    state.session_total_cached_tokens = 0;
    state.session_cache_inputs = 0;
    state.session_total_completion_tokens = 0;
    state.session_start_ms = if (state.io_opt) |io| theme.nowTuiMs(io) else 0;
    state.ctx_pct = 0;
    state.kv_pct = 0;
    state.beginMetrics();
    state.cache_reported = false;
    state.prompt_estimated = false;

    if (jsonStr(obj, "session_id")) |sid| {
        state.setRootSessionId(sid);
    }
    if (obj.get("branch_generation")) |bg| if (bg == .integer and bg.integer >= 0) {
        state.branch_generation = @intCast(bg.integer);
    };
    updateTranscriptPaginationMeta(state, obj);

    // Prefer dedicated prompt_history array when provided so composer Up/Down stays complete even on tail-bounded resume
    var hydrated_prompt_history = false;
    if (obj.get("prompt_history")) |phv| if (phv == .array) {
        hydrated_prompt_history = true;
        for (phv.array.items) |pitem| {
            if (pitem == .string and pitem.string.len > 0) {
                try state.pushHistory(l0, pitem.string);
            }
        }
    };

    if (obj.get("messages")) |mv| if (mv == .array) {
        try feedTranscriptMessagesIntoMarkdown(
            l0,
            &state.md,
            if (hydrated_prompt_history) null else state,
            mv.array.items,
        );
    };
    state.is_running = false;
    state.req_turn_send = null;
    state.shimmer_active.store(false, .release);
    state.auto_scroll = true;
    state.scroll_anchor = null;
    state.row_cache.resetForNewSession();
}

fn extractReadableSummary(l0: std.mem.Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') {
        if (std.json.parseFromSlice(std.json.Value, l0, trimmed, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (jsonStr(parsed.value.object, "summary")) |inner| {
                    if (inner.len > 0) return theme.sanitizeTerminalText(l0, inner);
                }
            }
        } else |_| {}
    }
    return theme.sanitizeTerminalText(l0, raw);
}

fn markChildStreamActive(state: *TuiAppState, sid: []const u8) void {
    if (state.findSubagentMut(sid)) |sub| {
        if (!sub.status.isActive()) {
            sub.status = .running;
            state.subagents_gen +%= 1;
            state.row_cache.invalidate();
        }
    }
    if (state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sid)) {
        if (!state.child_view.status.isActive()) {
            state.child_view.status = .running;
        }
    }
}

/// `obj` is borrowed_in_cb; strings inserted into `state.subagents` are copied via `copied_by_callee` with `l0`.
pub fn applySessionChildrenPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    const arr_v = obj.get("children") orelse return;
    if (arr_v != .array) return;
    for (arr_v.array.items) |item| {
        if (item != .object) continue;
        const co = item.object;
        const sid = jsonStr(co, "session_id") orelse jsonStr(co, "child_session_id") orelse continue;
        const clean_role = if (jsonStr(co, "role")) |r| try theme.sanitizeTerminalText(l0, r) else null;
        defer if (clean_role) |cr| l0.free(cr);
        const clean_obj = if (jsonStr(co, "objective")) |o| try theme.sanitizeTerminalText(l0, o) else null;
        defer if (clean_obj) |co_s| l0.free(co_s);
        const clean_sum = if (jsonStr(co, "summary")) |s| try extractReadableSummary(l0, s) else null;
        defer if (clean_sum) |cs| l0.free(cs);
        const status_opt: ?state_mod.SubagentStatus = if (jsonStr(co, "status")) |st|
            chrome_data.SubagentStatus.fromStr(st)
        else
            null;
        try state.upsertSubagent(l0, .{
            .session_id = sid,
            .parent_session_id = jsonStr(co, "parent_session_id"),
            .role = clean_role,
            .objective = clean_obj,
            .isolation = jsonStr(co, "isolation"),
            .call_id = jsonStr(co, "call_id"),
            .summary = clean_sum,
            .status = status_opt,
            .background = jsonBool(co, "background"),
            .steps = jsonU32(co, "steps"),
            .tokens = jsonU64(co, "tokens"),
            .elapsed_ms = jsonU64(co, "elapsed_ms"),
        });
        if (status_opt) |st| {
            if (!st.isActive()) {
                if (state.findSubagentMut(sid)) |sub| sub.queued_followup_pending = false;
            }
        }
    }
    state.agents_vp.total_items = state.subagents.items.len + 1;
}

/// `obj` is borrowed_in_cb; hydrated message content is `copied_by_callee` into `state.child_view.md` using `l0`.
pub fn applyChildMessagesPayload(l0: std.mem.Allocator, state: *TuiAppState, client: *serve.Client, obj: std.json.ObjectMap) anyerror!void {
    if (!state.child_view.active) return;
    if (jsonStr(obj, "session_id")) |sid| {
        if (!std.mem.eql(u8, sid, state.child_view.sessionId())) return;
    }
    var replay = state.child_view.pending_stream_events;
    state.child_view.pending_stream_events = .empty;
    defer {
        for (replay.items) |ev| l0.free(ev);
        replay.deinit(l0);
    }

    state.child_view.loading = false;
    state.child_view.setErrMsg("");
    state.child_view.md.reset(l0);
    state.child_view.md.io_opt = state.io_opt;
    if (obj.get("messages")) |mv| if (mv == .array) {
        try feedTranscriptMessagesIntoMarkdown(l0, &state.child_view.md, null, mv.array.items);
    };
    state.child_view.refresh_on_completion = state.child_view.status.isActive();
    const needs_post_load_reconcile = state.child_view.saw_completion_while_loading;
    state.child_view.saw_completion_while_loading = false;
    if (replay.items.len > 0) {
        state.child_view.replaying_pending = true;
        defer state.child_view.replaying_pending = false;
        for (replay.items) |ev_raw| {
            handleRpcEvent(l0, state, client, ev_raw) catch {};
        }
    }
    if (needs_post_load_reconcile and state.child_view.req_id == null) {
        state.child_view.refresh_on_completion = false;
        requestChildMessagesReconcile(l0, client, state, state.child_view.sessionId());
    }
    state.child_view.auto_scroll = true;
    state.child_view.scroll_anchor = null;
    state.child_view.row_cache.resetForNewSession();
}

/// Applies an older-page `session/messages` response cleanly without resetting composer history,
/// fold overrides, timeline preferences, or running queue. Keeps `tui/rpc.zig` decoupled from `tui/layout.zig`.
pub fn applySessionMessagesPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    if (state.transcript_messages_req_epoch != state.session_epoch or
        state.transcript_messages_req_gen != state.branch_generation)
    {
        return;
    }
    if (jsonStr(obj, "session_id")) |sid| {
        state.setRootSessionId(sid);
    }
    if (obj.get("branch_generation")) |bg| if (bg == .integer and bg.integer >= 0) {
        if (@as(u32, @intCast(bg.integer)) != state.branch_generation) return;
    };
    if (obj.get("session_id")) |sv| if (sv == .string and sv.string.len > 0) {
        if (state.transcriptSessionId().len > 0 and !std.mem.eql(u8, sv.string, state.transcriptSessionId())) return;
    };

    if (obj.get("messages")) |mv| if (mv == .array and mv.array.items.len > 0) {
        var older_md = md_mod.MarkdownStreamState.init();
        defer older_md.deinit(l0);
        older_md.io_opt = state.io_opt;
        older_md.next_line_id = state.md.next_line_id;
        try feedTranscriptMessagesIntoMarkdown(l0, &older_md, null, mv.array.items);
        const old_length = state.md.lines.items.len;
        try state.md.prependFrom(l0, &older_md);
        if (state.metric_index) |*idx| idx.* += older_md.turn_metrics.items.len;
        if (state.review_line) |*idx| idx.* += state.md.lines.items.len - old_length;
        for (state.shared_diffs.items) |*entry| entry.index += state.md.lines.items.len - old_length;
        state.row_cache.invalidate();
        state.preserve_scroll_anchor_once = true;
    };
    updateTranscriptPaginationMeta(state, obj);
}

fn parseNonZeroHostOpId(raw: []const u8) ?[32]u8 {
    if (raw.len != 32) return null;
    var out: [32]u8 = undefined;
    var all_zero = true;
    for (raw, 0..) |c, i| {
        const lower = std.ascii.toLower(c);
        if (!std.ascii.isHex(lower)) return null;
        if (lower != '0') all_zero = false;
        out[i] = lower;
    }
    if (all_zero) return null;
    return out;
}

fn countCallIdOccurrences(items: []const std.json.Value, target_cid: []const u8) usize {
    if (target_cid.len == 0) return 0;
    var count: usize = 0;
    for (items) |item| {
        if (item != .object) continue;
        if (jsonStr(item.object, "call_id")) |cid| {
            if (std.mem.eql(u8, cid, target_cid)) count += 1;
        }
    }
    return count;
}

fn formatUnknownOpDisplayAlloc(
    l0: std.mem.Allocator,
    raw_cid: ?[]const u8,
    hop_opt: ?[32]u8,
    sid_opt: ?[]const u8,
    ambiguous_cid: bool,
) ![]u8 {
    const cid = raw_cid orelse if (hop_opt) |hop| hop[0..] else "";
    const has_sid = (sid_opt != null and sid_opt.?.len > 0);
    if (!has_sid and !ambiguous_cid) {
        return l0.dupe(u8, cid);
    }
    var w: std.Io.Writer.Allocating = .init(l0);
    errdefer w.deinit();
    try w.writer.writeAll(cid);
    if (has_sid) {
        try w.writer.print(" [{s}]", .{sid_opt.?});
    }
    if (hop_opt) |hop| {
        if (raw_cid != null or has_sid) try w.writer.writeByte(' ');
        try w.writer.writeAll(&hop);
    }
    return w.toOwnedSlice();
}

fn appendUnknownOpItem(l0: std.mem.Allocator, state: *TuiAppState, o: std.json.ObjectMap, ambiguous_cid: bool) !void {
    const hop_opt = if (jsonStr(o, "host_op_id")) |raw| parseNonZeroHostOpId(raw) else null;
    const raw_cid = jsonStr(o, "call_id");
    if (raw_cid == null and hop_opt == null) return;
    const sid_opt = jsonStr(o, "child_session_id") orelse jsonStr(o, "session_id");

    try state.unknown_calls.ensureUnusedCapacity(l0, 1);
    try state.unknown_ops.ensureUnusedCapacity(l0, 1);

    const cid_for_list = try formatUnknownOpDisplayAlloc(l0, raw_cid, hop_opt, sid_opt, ambiguous_cid);
    errdefer l0.free(cid_for_list);
    const cid_for_op = try l0.dupe(u8, raw_cid orelse "");
    errdefer l0.free(cid_for_op);
    const sid_for_op: []u8 = if (sid_opt) |s| try l0.dupe(u8, s) else &.{};
    errdefer if (sid_for_op.len > 0) l0.free(sid_for_op);

    state.unknown_calls.appendAssumeCapacity(cid_for_list);
    state.unknown_ops.appendAssumeCapacity(.{
        .call_id = cid_for_op,
        .host_op_id = hop_opt orelse @splat(0),
        .has_host_op_id = (hop_opt != null),
        .session_id = sid_for_op,
        .has_session_id = (sid_for_op.len > 0),
        .branch_generation = jsonU32(o, "branch_generation") orelse 0,
        .turn_id = jsonU64(o, "turn_id") orelse 0,
        .step_idx = jsonU32(o, "step_idx") orelse 0,
    });
}

pub fn hydrateUnknownOpsFromPayload(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    obj: std.json.ObjectMap,
    calls_key: []const u8,
    ops_key: []const u8,
) !void {
    const ops_val = obj.get(ops_key);
    const calls_val = obj.get(calls_key);
    const has_ops_arr = (ops_val != null and ops_val.? == .array);
    const has_calls_arr = (calls_val != null and calls_val.? == .array);
    if (!has_ops_arr and !has_calls_arr) return;

    state.clearUnknownCalls(l0);

    if (has_ops_arr and ops_val.?.array.items.len > 0) {
        const items = ops_val.?.array.items;
        for (items) |item| {
            if (item != .object) continue;
            const ambig = if (jsonStr(item.object, "call_id")) |cid|
                countCallIdOccurrences(items, cid) > 1
            else
                false;
            try appendUnknownOpItem(l0, state, item.object, ambig);
        }
        return;
    }

    if (has_calls_arr) {
        const items = calls_val.?.array.items;
        for (items) |item| {
            if (item == .string and item.string.len > 0) {
                try state.unknown_calls.ensureUnusedCapacity(l0, 1);
                try state.unknown_ops.ensureUnusedCapacity(l0, 1);
                const cid_for_list = try l0.dupe(u8, item.string);
                errdefer l0.free(cid_for_list);
                const cid_for_op = try l0.dupe(u8, item.string);
                errdefer l0.free(cid_for_op);
                state.unknown_calls.appendAssumeCapacity(cid_for_list);
                state.unknown_ops.appendAssumeCapacity(.{ .call_id = cid_for_op });
            } else if (item == .object) {
                const ambig = if (jsonStr(item.object, "call_id")) |cid|
                    countCallIdOccurrences(items, cid) > 1
                else
                    false;
                try appendUnknownOpItem(l0, state, item.object, ambig);
            }
        }
    }
}

pub fn hydrateUnknownCallsFromArray(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap, key: []const u8) !void {
    const ops_key = if (std.mem.eql(u8, key, "remaining_unknown_calls")) "remaining_unknown_ops" else "unknown_ops";
    return hydrateUnknownOpsFromPayload(l0, state, obj, key, ops_key);
}

pub fn applySessionResumePayload(l0: std.mem.Allocator, state: *TuiAppState, client: *serve.Client, obj: std.json.ObjectMap) !void {
    state.clearAllInteractions(l0);
    state.clearSubagents(l0);
    state.exitChildView(l0);
    state.agents_modal_open = false;
    if (jsonStr(obj, "session_id")) |sid| {
        state.setRootSessionId(sid);
    }
    try hydrateTranscriptMessages(l0, state, obj);
    try hydrateUnknownCallsFromArray(l0, state, obj, "unknown_calls");
    state.clearRewindTurns(l0);
    state.rewind_vp = .{};
    state.rewind_panel_open = false;
    state.rewind_step = .pick_turn;
    state.rewind_restore_files = false;
    const msg_count: usize = if (obj.get("messages")) |mv| if (mv == .array) mv.array.items.len else 0 else 0;
    if (msg_count == 0) {
        try appendLocalMessage(l0, state, "\n[session resumed: 0 active messages (rewound to turn 0) · press Esc Esc or /rewind to restore a previous branch]\n");
        state.setNotice("session resumed (0 active)");
    } else {
        state.setNotice("session resumed");
    }
    if (state.unknown_calls.items.len > 0) {
        const warn = try l0.print(
            "\n[warning] {d} unresolved tool call(s) blocking writes; review each call with /reconcile\n",
            .{state.unknown_calls.items.len},
        );
        defer l0.free(warn);
        try appendLocalMessage(l0, state, warn);
        state.setNotice("unresolved tool calls (use /reconcile)");
    }
    if (needsSessionsListRefresh(state)) {
        sendSessionsListRpc(client, state);
    }
    sendContextStatsRpc(client, state);
    requestQueue(client, state);
    if (state.deferred_initial_prompt) |dp| {
        state.deferred_initial_prompt = null;
        defer l0.free(dp);
        try sendPromptRpc(l0, client, dp, state);
    }
}

pub fn applySessionTurnsPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    state.clearRewindTurns(l0);

    var has_active_turns = false;
    if (obj.get("turns")) |av| if (av == .array) {
        for (av.array.items) |item| {
            if (item != .object) continue;
            const turn_idx: u32 = if (item.object.get("turn_idx")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
            if (turn_idx > 0) {
                has_active_turns = true;
                break;
            }
        }
    };
    const has_branches = blk: {
        const bv = obj.get("branches") orelse break :blk false;
        break :blk bv == .array and bv.array.items.len > 0;
    };

    if (obj.get("turns")) |arr_val| if (arr_val == .array) {
        if (has_active_turns or !has_branches) {
            for (arr_val.array.items) |item| {
                if (item != .object) continue;
                const to = item.object;
                const turn_idx: u32 = if (to.get("turn_idx")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                const prompt = if (to.get("prompt")) |v| if (v == .string) v.string else "" else "";
                const edited: usize = if (to.get("edited_files_after")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                const dup_prompt = try l0.dupe(u8, prompt);
                errdefer l0.free(dup_prompt);
                try state.rewind_turns.append(l0, .{
                    .kind = .turn,
                    .turn_idx = turn_idx,
                    .prompt = dup_prompt,
                    .edited_files_after = edited,
                });
            }
        }
    };

    if (obj.get("branches")) |br_val| if (br_val == .array) {
        for (br_val.array.items) |item| {
            if (item != .object) continue;
            const bo = item.object;
            const restore_seq: u64 = if (bo.get("restore_seq")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
            if (restore_seq == 0) continue;
            const bgen: u32 = if (bo.get("branch_generation")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
            const tcount: usize = if (bo.get("turn_count")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
            const prompt = if (bo.get("prompt")) |v| if (v == .string) v.string else "" else "";
            const dup_prompt = try l0.dupe(u8, prompt);
            errdefer l0.free(dup_prompt);
            try state.rewind_turns.append(l0, .{
                .kind = .restore_branch,
                .restore_seq = restore_seq,
                .branch_generation = bgen,
                .turn_count = tcount,
                .prompt = dup_prompt,
            });
        }
    };

    const n = state.rewind_turns.items.len;
    state.rewind_vp.total_items = n;
    state.rewind_vp.scroll_offset = 0;
    if (has_active_turns) {
        var max_turn: u32 = 0;
        for (state.rewind_turns.items) |t| {
            if (t.kind == .turn and t.turn_idx > max_turn) max_turn = t.turn_idx;
        }
        var best_idx: ?usize = null;
        for (state.rewind_turns.items, 0..) |t, idx| {
            if (t.kind == .turn and t.turn_idx < max_turn) best_idx = idx;
        }
        state.rewind_vp.selected = best_idx orelse 0;
    } else {
        state.rewind_vp.selected = 0;
    }
    if (state.rewind_request) |request| {
        state.rewind_request = null;
        if (state.rewind_panel_open) {
            for (state.rewind_turns.items, 0..) |turn, i| {
                if (turn.kind == .turn and turn.turn_idx == request.turn) {
                    state.rewind_vp.selected = i;
                    state.rewind_scope = if (request.files) 2 else 0;
                    if (request.files) {
                        state.rewind_step = .pick_mode;
                        state.restore_preview = .{};
                    } else state.rewind_step = .confirm_chat;
                    break;
                }
            } else {
                state.rewind_panel_open = false;
                state.setNotice(state.language().text("Turn unavailable", "未找到该轮次"));
            }
        }
    }
    state.rewind_vp.ensureVisible(Layout.slash_popup_max_rows);
}

pub fn applySessionRewindPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    if (obj.get("files_only")) |flag| if (flag == .bool and flag.bool) {
        state.switching_session = false;
        state.rewind_panel_open = false;
        state.rewind_step = .pick_turn;
        state.setNotice(state.language().text("Files restored, conversation kept", "已恢复文件，保留当前对话"));
        return;
    };
    try hydrateTranscriptMessages(l0, state, obj);
    state.rewind_panel_open = false;
    state.rewind_step = .pick_turn;
    state.rewind_restore_files = false;
    state.panel.open = false;
    state.slash_popup_dismissed = false;
    state.slash_arg_dismissed = false;
    state.at_popup_dismissed = false;

    if (obj.get("rewound_prompt")) |rp| if (rp == .string and rp.string.len > 0) {
        state.completed_action = null;
        state.composer.clearRetainingCapacity();
        try state.composer.appendSlice(l0, rp.string);
        state.cursor = state.composer.items.len;
        state.history_idx = null;
    };

    const restored_branch = if (obj.get("restored_branch")) |rb| if (rb == .bool) rb.bool else false else false;
    const turn_idx: u64 = if (obj.get("turn_idx")) |tv| if (tv == .integer and tv.integer >= 0) @intCast(tv.integer) else 0 else 0;
    const restored_count: u64 = if (obj.get("restored_count")) |rv| if (rv == .integer and rv.integer >= 0) @intCast(rv.integer) else 0 else 0;
    const turn_count: u64 = if (obj.get("turn_count")) |tc| if (tc == .integer and tc.integer >= 0) @intCast(tc.integer) else 0 else 0;
    var nbuf: [96]u8 = undefined;
    var nw: std.Io.Writer = .fixed(&nbuf);
    if (restored_branch) {
        nw.print("restored branch (gen {d}, {d} turns)", .{ state.branch_generation, turn_count }) catch {};
    } else if (restored_count > 0) {
        nw.print("rewound to turn {d} + restored {d} file(s)", .{ turn_idx, restored_count }) catch {};
    } else {
        nw.print("rewound to turn {d} (gen {d})", .{ turn_idx, state.branch_generation }) catch {};
    }
    state.setNotice(nbuf[0..nw.end]);
}

fn hydrateAndEnqueueApproval(
    l0: std.mem.Allocator,
    state: *TuiAppState,
    obj: std.json.ObjectMap,
    aid: u64,
) !PendingApproval {
    const tname = jsonStr(obj, "tool_name") orelse "tool";
    const args_sum = jsonStr(obj, "args_summary") orelse "";
    const is_esc = jsonBool(obj, "is_escalation") orelse false;
    const reason = jsonStr(obj, "reason") orelse "";
    var ap = PendingApproval.init(aid, tname, args_sum, is_esc, reason);
    ap.setArgsSha256(jsonStr(obj, "args_sha256"));
    const ev_sid = jsonStr(obj, "session_id");
    const ev_parent_sid = jsonStr(obj, "parent_session_id");
    const ev_role = jsonStr(obj, "role");
    const ev_gen = jsonU32(obj, "generation") orelse jsonU32(obj, "branch_generation");
    const resolved_role: ?[]const u8 = ev_role orelse if (ev_sid) |sid| blk: {
        if (state.findSubagent(sid)) |sub| break :blk sub.role;
        break :blk null;
    } else null;
    ap.setAttribution(ev_sid, ev_parent_sid, resolved_role, ev_gen);

    var preview_parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (preview_parsed) |pp| pp.deinit();
    const preview_val: ?std.json.Value = blk: {
        if (obj.get("preview")) |pv| {
            if (pv != .null) break :blk pv;
        }
        if (jsonStr(obj, "preview_json")) |pj| {
            preview_parsed = std.json.parseFromSlice(std.json.Value, l0, pj, .{ .ignore_unknown_fields = true }) catch null;
            if (preview_parsed) |pp| break :blk pp.value;
        }
        break :blk null;
    };
    try state.enqueueApproval(l0, ap, preview_val);
    return ap;
}

fn completeExtReloadReply(state: *TuiAppState, client: *serve.Client, changed: bool, err_msg: ?[]const u8) void {
    state.req_ext_reload = null;
    if (changed) {
        state.invalidatePathCache();
        state.req_ext_list = client.request("ext/list", "{}") catch null;
        state.req_config_get = client.request("config/get", "{}") catch null;
        state.req_provider_get = client.request("provider/get", "{}") catch null;
    }
    if (state.ext_reload_queued) {
        state.ext_reload_queued = false;
        state.req_ext_reload = client.request("ext/reload", "{}") catch null;
        if (err_msg) |em| {
            state.setNotice(em);
        } else {
            state.setNotice(if (state.req_ext_reload != null) "reloading extensions" else if (changed) "extensions reloaded" else "extensions up to date");
        }
        return;
    }
    state.setNotice(err_msg orelse (if (changed) "extensions reloaded" else "extensions up to date"));
}

pub fn handleRpcEvent(l0: std.mem.Allocator, state: *TuiAppState, client: *serve.Client, raw_json: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, l0, raw_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const obj = parsed.value.object;

    if (obj.get("id")) |idv| {
        if (idv == .integer and idv.integer >= 0) {
            const resp_id: u64 = @intCast(idv.integer);
            if (state.req_attachment == resp_id) {
                state.req_attachment = null;
                state.immediate_render_needed = true;
                if (state.attachment_epoch != state.session_epoch or state.isModalOpen() or state.queue.focused) return;
                if (obj.get("error")) |err| {
                    if (err == .object) if (err.object.get("message")) |msg| {
                        if (msg == .string) state.setNotice(attachmentMessage(state, msg.string));
                    };
                    return;
                }
                const result = obj.get("result") orelse return;
                if (result != .object) return;
                if (state.attachment_preview) {
                    const data = result.object.get("data") orelse return;
                    if (data != .string) return;
                    state.preview = state.decodePreview(l0, state.io_opt orelse return, data.string) catch |err| {
                        state.setNotice(if (err == error.InvalidImage) attachmentMessage(state, "InvalidImage") else state.language().text("Preview needs Linux and ffmpeg. Sending still works.", "预览需要 Linux 和 ffmpeg，仍可发送图片"));
                        return;
                    };
                } else {
                    const name = result.object.get("name") orelse return;
                    if (name == .string) try state.insertImage(l0, name.string);
                }
                return;
            }
            if (obj.get("error")) |errv| {
                if (errv == .object) {
                    const msg = if (errv.object.get("message")) |mv| if (mv == .string) mv.string else "rpc error" else "rpc error";
                    const err_code: ?i64 = if (errv.object.get("code")) |cv| if (cv == .integer) cv.integer else null else null;
                    const is_busy = (err_code != null and err_code.? == serve.RpcErrorCode.session_busy);
                    const is_plugin_lock_busy = is_busy and std.mem.indexOf(u8, msg, "plugin state is locked") != null;
                    const busy_notice: []const u8 = if (is_plugin_lock_busy) msg else "session busy: turn in progress (Esc to interrupt)";

                    var handled_config_tx = false;
                    for (&state.pending_config_txs, 0..) |*slot, idx| {
                        if (slot.*) |tx| {
                            if (tx.req_id == resp_id) {
                                slot.* = null;
                                if (ConfigFieldId.fromIdx(idx)) |fid| {
                                    const cf = state.panel.fieldPtr(fid);
                                    if (cf.options.len > 0) cf.selected_opt = @min(tx.prev_opt, cf.options.len - 1);
                                    syncLocalStateFromPanelField(state, fid);
                                }
                                if (state.req_config_set != null and state.req_config_set.? == resp_id) {
                                    state.req_config_set = null;
                                }
                                if (state.panel.open) state.panel.setStatusSlot(msg);
                                state.setNotice(msg);
                                handled_config_tx = true;
                                break;
                            }
                        }
                    }

                    if (handled_config_tx) {
                        // Rolled back above
                    } else if (state.req_models_refresh != null and resp_id == state.req_models_refresh.?) {
                        state.req_models_refresh = null;
                        const lang = state.language();
                        const hint = if (std.mem.eql(u8, msg, "ModelListUnsupported"))
                            lang.text("No model list · /model to enter an ID", "服务未提供模型列表 · /model 指定模型")
                        else if (std.mem.eql(u8, msg, "Unauthorized"))
                            lang.text("Access denied · /provider to check key", "认证失败 · /provider 检查密钥")
                        else
                            lang.text("Refresh failed · /provider to reconnect", "模型刷新失败 · /provider 检查连接");
                        state.service_notice = hint;
                        state.panel.setStatusSlot(hint);
                        state.setNotice(hint);
                    } else if (state.req_provider_probe != null and resp_id == state.req_provider_probe.?) {
                        state.req_provider_probe = null;
                        state.connectionStep(.failed);
                        state.connection.problem = if (std.mem.eql(u8, msg, "Unauthorized"))
                            .auth
                        else if (std.mem.eql(u8, msg, "InvalidConfigValue"))
                            .key
                        else if (std.mem.eql(u8, msg, "InvalidModelsResponse") or std.mem.eql(u8, msg, "SyntaxError") or std.mem.eql(u8, msg, "HttpUnexpectedStatus"))
                            .response
                        else
                            .offline;
                    } else if (state.req_provider_manage == resp_id) {
                        state.req_provider_manage = null;
                        state.service_notice = state.language().text("Could not update provider", "更新服务商失败");
                        if (state.provider_setup == .saving) state.connectionStep(.rename);
                    } else if (state.req_provider_set != null and resp_id == state.req_provider_set.?) {
                        state.req_provider_set = null;
                        state.connectionStep(.failed);
                        state.connection.problem = .save;
                    } else if (state.req_provider_select != null and resp_id == state.req_provider_select.?) {
                        state.req_provider_select = null;
                        if (state.pending_provider_req_id != null and state.pending_provider_req_id.? == resp_id) {
                            state.pending_provider_req_id = null;
                            state.rollbackPrevModel();
                        }
                        state.panel.setStatusSlot(msg);
                        state.setNotice(msg);
                    } else if (state.req_model_select != null and resp_id == state.req_model_select.?) {
                        state.req_model_select = null;
                        if (state.pending_model_req_id != null and state.pending_model_req_id.? == resp_id) {
                            state.pending_model_req_id = null;
                        }
                        if (state.switching_model) {
                            state.switching_model = false;
                            state.service_notice = state.language().text("Check failed · Model unchanged", "验证失败，已保留原模型");
                            state.panel.setStatusSlot(state.service_notice);
                            state.setNotice(state.service_notice);
                            if (state.req_models_list == null) state.req_models_list = client.request("models/list", "{}") catch null;
                            if (state.req_provider_get == null) state.req_provider_get = client.request("provider/get", "{}") catch null;
                        } else {
                            state.rollbackPrevModel();
                            state.panel.setStatusSlot(msg);
                            state.setNotice(msg);
                        }
                    } else if (state.req_config_set != null and resp_id == state.req_config_set.?) {
                        state.req_config_set = null;
                        if (state.panel.open) state.panel.setStatusSlot(msg);
                        state.setNotice(msg);
                    } else if (state.req_ext_reload != null and resp_id == state.req_ext_reload.?) {
                        completeExtReloadReply(state, client, false, msg);
                    } else if (state.req_mcp_status != null and resp_id == state.req_mcp_status.?) {
                        state.req_mcp_status = null;
                        state.setNotice(msg);
                    } else if (state.req_workspace_files != null and resp_id == state.req_workspace_files.?) {
                        state.req_workspace_files = null;
                        state.workspace_files_state = .failed;
                    } else if (state.req_sessions_list != null and resp_id == state.req_sessions_list.?) {
                        state.req_sessions_list = null;
                        state.sessions_req_append = false;
                    } else if (state.child_view.req_id != null and resp_id == state.child_view.req_id.?) {
                        state.child_view.req_id = null;
                        state.child_view.loading = false;
                        state.child_view.setErrMsg(msg);
                    } else if (state.req_session_subscribe != null and resp_id == state.req_session_subscribe.?) {
                        state.req_session_subscribe = null;
                    } else if (state.req_session_children != null and resp_id == state.req_session_children.?) {
                        state.req_session_children = null;
                    } else if (state.req_child_interrupt != null and resp_id == state.req_child_interrupt.?) {
                        state.req_child_interrupt = null;
                        state.setNotice(msg);
                    } else if (state.req_session_messages != null and resp_id == state.req_session_messages.?) {
                        state.req_session_messages = null;
                        if (is_busy) {
                            state.setNotice(busy_notice);
                        } else if (err_code != null and
                            (err_code.? == serve.RpcErrorCode.stale_branch_gen or err_code.? == serve.RpcErrorCode.invalid_params))
                        {
                            state.transcript_has_more_before = false;
                            state.setTranscriptBeforeCursor("");
                            state.setNotice(msg);
                        } else {
                            state.setNotice(msg);
                        }
                    } else if (state.req_approval_resolve != null and resp_id == state.req_approval_resolve.?) {
                        state.req_approval_resolve = null;
                        if (state.pending_approval) |*ap| {
                            ap.submit_state = .failed;
                        }
                        state.setNotice(msg);
                    } else if (state.req_question_respond != null and resp_id == state.req_question_respond.?) {
                        state.req_question_respond = null;
                        if (state.pending_question) |*pq| {
                            pq.submit_state = .failed;
                        }
                        state.setNotice(msg);
                    } else if (state.req_session_compact != null and resp_id == state.req_session_compact.?) {
                        state.req_session_compact = null;
                        state.setNotice(if (is_busy) busy_notice else msg);
                        if (!is_busy) {
                            const err_line = try formatTranscriptErrorAlloc(l0, state.language(), "compact", msg, friendlyErrorLong(state.language(), msg));
                            defer l0.free(err_line);
                            try appendLocalMessage(l0, state, err_line);
                        }
                    } else if (state.req_session_new != null and resp_id == state.req_session_new.?) {
                        state.req_session_new = null;
                        state.switching_session = false;
                        try continueAfterDone(l0, client, state);
                        state.setNotice(if (is_busy) busy_notice else msg);
                    } else if (state.req_context_stats != null and resp_id == state.req_context_stats.?) {
                        state.req_context_stats = null;
                        if (state.panel.tab == .context) state.panel.setStatusSlot("Refresh failed");
                    } else if (state.req_jobs_list == resp_id or state.req_jobs_kill == resp_id) {
                        if (state.req_jobs_list == resp_id) state.req_jobs_list = null;
                        if (state.req_jobs_kill == resp_id) state.req_jobs_kill = null;
                        if (state.panel.tab == .jobs) state.panel.setStatusSlot(msg);
                    } else if (state.req_config_explain != null and resp_id == state.req_config_explain.?) {
                        state.req_config_explain = null;
                        state.setNotice(msg);
                    } else if (state.req_outcome_reconcile != null and resp_id == state.req_outcome_reconcile.?) {
                        state.req_outcome_reconcile = null;
                        state.setNotice(if (is_busy) busy_notice else msg);
                    } else if (state.req_restore_preview == resp_id) {
                        state.req_restore_preview = null;
                        state.setNotice(msg);
                    } else if (state.req_session_turns != null and resp_id == state.req_session_turns.?) {
                        state.req_session_turns = null;
                        state.rewind_panel_open = false;
                        state.setNotice(if (is_busy) busy_notice else msg);
                    } else if (state.req_session_rewind != null and resp_id == state.req_session_rewind.?) {
                        state.req_session_rewind = null;
                        state.switching_session = false;
                        state.rewind_panel_open = false;
                        try continueAfterDone(l0, client, state);
                        state.setNotice(if (is_busy) busy_notice else msg);
                    } else if (state.req_session_resume != null and resp_id == state.req_session_resume.?) {
                        state.req_session_resume = null;
                        state.switching_session = false;
                        try continueAfterDone(l0, client, state);
                        if (state.deferred_initial_prompt) |dp| {
                            l0.free(dp);
                            state.deferred_initial_prompt = null;
                        }
                        state.setNotice(if (is_busy) busy_notice else msg);
                        if (!is_busy) {
                            const err_line = try formatTranscriptErrorAlloc(l0, state.language(), "resume", msg, friendlyErrorLong(state.language(), msg));
                            defer l0.free(err_line);
                            try appendLocalMessage(l0, state, err_line);
                        }
                    } else if (state.req_queue_change == resp_id or state.req_queue_list == resp_id) {
                        state.queue_resume_digest = null;
                        if (state.req_queue_change == resp_id) {
                            state.req_queue_change = null;
                            state.queue_promoting = false;
                            if (state.queue_opening or (err_code != @as(?i64, -32010) and !state.queue.focused)) {
                                state.queue_opening = false;
                                state.queue_hold = 0;
                                state.queue_waiting = false;
                            }
                            try finishQueueEdit(l0, state, true);
                            requestQueue(client, state);
                        } else {
                            state.req_queue_list = null;
                            if (!state.queue.focused) {
                                state.queue_hold = 0;
                                state.queue_waiting = false;
                            }
                        }
                        state.setNotice(msg);
                    } else if (state.req_queue_receipt != null and resp_id == state.req_queue_receipt.?) {
                        state.req_queue_receipt = null;
                        return;
                    } else if (state.req_turn_inject != null and resp_id == state.req_turn_inject.?) {
                        if (state.durable_queue and state.inject_follow_up) {
                            state.req_turn_inject = null;
                            state.inject_follow_up = false;
                            const pending_fu = state.pending_follow_up_inject;
                            state.pending_follow_up_inject = null;
                            if (pending_fu) |text| {
                                defer l0.free(text);
                                try state.appendReturnedDraft(l0, text);
                                requestQueue(client, state);
                            }
                            try dispatchNextSteer(l0, client, state);
                        } else if (state.durable_queue and state.pending_steers.items.items.len > 0) {
                            const was_follow_up = state.inject_follow_up;
                            state.req_turn_inject = null;
                            state.inject_follow_up = false;
                            if (state.pending_steers.popSelected()) |item| {
                                defer item.deinit(l0);
                                try state.appendReturnedDraft(l0, item.text);
                                requestQueue(client, state);
                            }
                            if (!was_follow_up) try dispatchNextSteer(l0, client, state);
                        } else {
                            try resolveSteer(l0, client, state, null);
                        }
                        state.setNotice(msg);
                    } else if (state.req_turn_send != null and resp_id == state.req_turn_send.?) {
                        state.req_turn_send = null;
                        if (state.pending_turn_prompt) |pending| {
                            state.clearRetry(l0);
                            state.retry_prompt = try l0.dupe(u8, pending);
                            state.popLatestHistory(l0);
                            state.clearPendingTurnPrompt(l0);
                        }
                        state.pending_turn_prompt_sha256 = null;
                        state.is_running = false;
                        state.active_turn_epoch = null;
                        state.shimmer_active.store(false, .release);
                        try pauseAfterFailure(l0, state, true);
                        state.setNotice(msg);
                        try state.md.finalizeIncompleteTurn(l0, .failed);
                        const err_line = try formatTranscriptErrorAlloc(l0, state.language(), "send", msg, friendlyErrorLong(state.language(), msg));
                        defer l0.free(err_line);
                        try appendLocalMessage(l0, state, err_line);
                    } else if ((state.pending_model_req_id != null and resp_id < state.pending_model_req_id.?) or
                        (state.pending_provider_req_id != null and resp_id < state.pending_provider_req_id.?) or
                        (state.req_config_set != null and resp_id < state.req_config_set.?))
                    {
                        // Stale superseded config/model/provider error: do not overwrite newer local intent.
                        return;
                    } else {
                        if (state.panel.open) state.panel.setStatusSlot(if (is_busy) busy_notice else msg);
                        state.setNotice(if (is_busy) busy_notice else msg);
                    }
                }
                state.immediate_render_needed = true;
                return;
            }
            var is_bg_metadata = false;
            if (obj.get("result")) |resv| {
                if (resv == .object) {
                    const robj = resv.object;
                    var matched_config_tx: ?usize = null;
                    for (&state.pending_config_txs, 0..) |*slot, idx| {
                        if (slot.*) |tx| {
                            if (tx.req_id == resp_id) {
                                slot.* = null;
                                if (ConfigFieldId.fromIdx(idx)) |fid| {
                                    if (fid == .permission_mode) state.committed_perm_opt = tx.new_opt;
                                    state.panel.fieldPtr(fid).source = "saved";
                                }
                                matched_config_tx = idx;
                                break;
                            }
                        }
                    }
                    if (matched_config_tx) |idx| {
                        if (state.req_config_set != null and state.req_config_set.? == resp_id) {
                            state.req_config_set = null;
                        }
                        // A late acknowledgement must not replace another row's controls.
                        if (!state.focus_layout or (state.panel.open and state.panel.tab == .config and
                            state.panel.config_vp.selected == idx and state.cfg_picker == null))
                        {
                            state.panel.setStatusSlot("Config saved");
                        }
                        if (robj.get("warning")) |wv| {
                            if (wv == .string and std.mem.eql(u8, wv.string, "restart_required_for_mcp_tools")) {
                                state.setNotice("MCP enabled — restart session to activate MCP tools");
                            }
                        }
                    } else if (state.req_config_get != null and resp_id == state.req_config_get.?) {
                        state.req_config_get = null;
                        applyConfigPayload(state, robj);
                        if (!state.initial_config_hydrated) {
                            state.initial_config_hydrated = true;
                            if (!state.timeline_prefs_dirty) {
                                if (state.io_opt) |io| state.loadTimelinePrefsFromDisk(l0, io);
                            }
                        }
                        try hydrateUnknownCallsFromArray(l0, state, robj, "unknown_calls");
                        if (state.unknown_calls.items.len > 0) {
                            const warn = try l0.print(
                                "\n[warning] {d} unresolved tool call(s) blocking writes; review each call with /reconcile\n",
                                .{state.unknown_calls.items.len},
                            );
                            defer l0.free(warn);
                            try appendLocalMessage(l0, state, warn);
                            state.setNotice("unresolved tool calls (use /reconcile)");
                        }
                    } else if (state.req_outcome_reconcile != null and resp_id == state.req_outcome_reconcile.?) {
                        state.req_outcome_reconcile = null;
                        const rec_ok = if (robj.get("reconciled")) |rv| if (rv == .bool) rv.bool else false else false;
                        try hydrateUnknownCallsFromArray(l0, state, robj, "remaining_unknown_calls");
                        if (rec_ok) {
                            state.setNotice(if (state.unknown_calls.items.len == 0) "all tool calls reconciled" else "tool call reconciled");
                        } else {
                            state.setNotice("call_id not found in unknown_calls");
                        }
                    } else if (state.req_config_set != null and resp_id == state.req_config_set.?) {
                        state.req_config_set = null;
                        state.committed_perm_opt = state.panel.field(.permission_mode).selected_opt;
                        state.panel.setStatusSlot("Config saved");
                        if (robj.get("warning")) |wv| {
                            if (wv == .string and std.mem.eql(u8, wv.string, "restart_required_for_mcp_tools")) {
                                state.setNotice("MCP enabled — restart session to activate MCP tools");
                            }
                        }
                    } else if (state.req_provider_get != null and resp_id == state.req_provider_get.?) {
                        state.req_provider_get = null;
                        applyProviderPayload(l0, state, robj);
                    } else if (state.req_provider_list != null and resp_id == state.req_provider_list.?) {
                        state.req_provider_list = null;
                        applyProviderPayload(l0, state, robj);
                    } else if (state.req_provider_select != null and resp_id == state.req_provider_select.?) {
                        state.req_provider_select = null;
                        if (state.pending_provider_req_id != null and state.pending_provider_req_id.? == resp_id) {
                            state.pending_provider_req_id = null;
                        }
                        if (robj.get("provider")) |pv| if (pv == .object) applyProviderPayload(l0, state, pv.object);
                        if (robj.get("models_info")) |mv| if (mv == .object) try applyModelsPayload(l0, state, mv.object);
                        state.commitModelProviderSnapshot();
                        state.panel.setStatusSlot("Provider switched");
                        state.setNotice(state.activeProvider());
                    } else if (state.req_model_select != null and resp_id == state.req_model_select.?) {
                        state.req_model_select = null;
                        if (state.pending_model_req_id != null and state.pending_model_req_id.? == resp_id) {
                            state.pending_model_req_id = null;
                        }
                        state.has_prev_model = false;
                        applyProviderPayload(l0, state, robj);
                        for (state.models.items, 0..) |cand, mi| {
                            if (std.mem.eql(u8, cand.id, state.activeModel()) and (cand.provider_id.len == 0 or std.mem.eql(u8, cand.provider_id, state.activeProvider()))) {
                                state.selected_model_idx = mi;
                                break;
                            }
                        }
                        if (state.switching_model) {
                            state.switching_model = false;
                            try state.rememberModel(l0, state.activeProvider(), state.activeModelSpec(), false);
                            state.service_notice = "";
                            state.setNotice(state.language().text("Model switched", "模型已切换"));
                            state.req_models_list = client.request("models/list", "{}") catch null;
                            if (state.modelSearchOpen()) {
                                state.cfg_picker = null;
                                state.connection.deinit(l0);
                                if (state.direct_command_picker) {
                                    state.command_origin.deinit(l0);
                                    state.direct_command_picker = false;
                                    state.panel.open = false;
                                }
                            }
                        }
                        state.commitModelProviderSnapshot();
                        if (!state.focus_layout or (state.panel.open and state.panel.tab == .config and
                            (state.panel.config_vp.selected == ConfigFieldId.model.idx() or state.panel.config_vp.selected == ConfigFieldId.effort.idx()) and
                            state.cfg_picker == null and state.panel.statusSlot().len > 0))
                        {
                            state.panel.setStatusSlot("Model updated");
                        }
                    } else if (state.req_turn_send != null and resp_id == state.req_turn_send.?) {
                        state.req_turn_send = null;
                        state.clearPendingTurnPrompt(l0);
                    } else if (state.req_queue_change == resp_id or state.req_queue_list == resp_id) {
                        const was_queue_change = (state.req_queue_change == resp_id);
                        if (was_queue_change) {
                            state.req_queue_change = null;
                            try finishQueueEdit(l0, state, false);
                            if (state.queue_opening) {
                                state.queue_opening = false;
                                state.queue.focused = true;
                                state.queue_hold = jsonU64(robj, "held_version") orelse 0;
                                state.queue_waiting = state.queue_hold != 0;
                            }
                            state.queue_action = .follow_up;
                            requestQueue(client, state);
                        } else state.req_queue_list = null;
                        const applied = try applyQueue(l0, state, robj);
                        if (applied and state.durable_queue and state.awaiting_turn_start and state.req_turn_send == null and state.queue_turn_id == 0 and resp_id > state.pending_send_req_id) {
                            var pending_present = false;
                            for (state.queue.items.items) |qitem| {
                                if (qitem.client_op_id) |qop| {
                                    if (std.mem.eql(u8, qop, &state.pending_op)) {
                                        pending_present = true;
                                        break;
                                    }
                                }
                            }
                            if (!pending_present) {
                                if (state.queue_auto_paused) {
                                    try clearStaleAwaitingTurnStart(l0, state);
                                } else if (state.req_queue_receipt == null) {
                                    var w: std.Io.Writer.Allocating = .init(l0);
                                    defer w.deinit();
                                    try w.writer.writeAll("{\"operation_id\":");
                                    try std.json.Stringify.encodeJsonString(&state.pending_op, .{}, &w.writer);
                                    try w.writer.writeByte('}');
                                    state.req_queue_receipt = client.request("queue/receipt", w.written()) catch null;
                                }
                            }
                        }
                        if (state.queue_promoting and state.req_queue_change == null) {
                            state.queue_promoting = false;
                            state.queue.focused = false;
                            for (state.queue.items.items, 0..) |item, idx| {
                                if (item.mode != .follow_up) continue;
                                state.queue.viewport.selected = idx;
                                state.queue.viewport.ensureVisible(Layout.queue_visible_rows);
                                state.queue.focused = true;
                                break;
                            }
                            if (!state.queue.focused and state.queue_waiting) try resumeQueue(l0, client, state);
                        }
                        if (!state.queue.focused and state.queue_hold != 0 and state.req_queue_change == null) {
                            try resumeQueue(l0, client, state);
                        }
                        if (state.queue_resume_digest) |expected_digest| {
                            if (state.req_queue_list == null and state.req_queue_change == null) {
                                state.queue_resume_digest = null;
                                if (state.durable_queue and (state.queue_auto_paused or state.queue_peer_held) and !state.is_running and state.queue.items.items.len > 0) {
                                    const actual_digest = TuiAppState.queueItemsDigest(&state.queue);
                                    if (!std.mem.eql(u8, &expected_digest, &actual_digest)) {
                                        state.queue.focused = true;
                                        state.setNotice(state.language().text("Queue changed · review and press R again", "队列已更新 · 请核对后再按 R"));
                                    } else {
                                        var has_steer = false;
                                        for (state.queue.items.items) |item| {
                                            if (item.mode == .steer) {
                                                has_steer = true;
                                                break;
                                            }
                                        }
                                        if (has_steer) {
                                            state.queue.focused = true;
                                            state.setNotice(state.language().text("Select the stale Steer and press F to queue it", "选中过期插话，按 F 改为排队"));
                                        } else {
                                            changeQueue(l0, client, state, "queue/resume", 0, null, null) catch |err| {
                                                if (err != error.PromptWriteFailed) return err;
                                                state.queue.focused = true;
                                                state.setNotice(state.language().text("Failed to resume queue", "恢复队列请求发送失败"));
                                            };
                                        }
                                    }
                                }
                            }
                        }
                    } else if (state.req_queue_receipt != null and resp_id == state.req_queue_receipt.?) {
                        state.req_queue_receipt = null;
                        if (state.durable_queue and state.awaiting_turn_start and state.req_turn_send == null and state.queue_turn_id == 0) {
                            const receipt_state = jsonStr(robj, "state") orelse "";
                            const r_tid = jsonU64(robj, "turn_id") orelse 0;
                            const terminal_applied = std.mem.eql(u8, receipt_state, "applied") and r_tid != 0 and
                                (r_tid <= state.md.last_done_turn or (state.preceding_turn != null and r_tid == state.preceding_turn.?));
                            if (terminal_applied or
                                std.mem.eql(u8, receipt_state, "removed") or
                                std.mem.eql(u8, receipt_state, "rejected") or
                                std.mem.eql(u8, receipt_state, "unknown"))
                            {
                                try clearStaleAwaitingTurnStart(l0, state);
                            }
                        }
                        is_bg_metadata = state.awaiting_turn_start;
                    } else if (state.req_turn_inject != null and resp_id == state.req_turn_inject.?) {
                        if (state.durable_queue and state.inject_follow_up) {
                            state.req_turn_inject = null;
                            state.inject_follow_up = false;
                            const pending_fu = state.pending_follow_up_inject;
                            state.pending_follow_up_inject = null;
                            if (pending_fu) |text| {
                                defer l0.free(text);
                                if (jsonBool(robj, "accepted") == false) {
                                    try state.appendReturnedDraft(l0, text);
                                } else {
                                    try state.rememberLocalQueuedPrompt(l0, text);
                                }
                            }
                            requestQueue(client, state);
                            try dispatchNextSteer(l0, client, state);
                        } else if (state.durable_queue and state.pending_steers.items.items.len > 0) {
                            state.req_turn_inject = null;
                            state.inject_follow_up = false;
                            if (state.pending_steers.popSelected()) |item| {
                                defer item.deinit(l0);
                                if (jsonBool(robj, "accepted") == false) {
                                    try state.appendReturnedDraft(l0, item.text);
                                } else {
                                    try state.rememberLocalQueuedPrompt(l0, item.text);
                                }
                            }
                            requestQueue(client, state);
                            try dispatchNextSteer(l0, client, state);
                        } else {
                            try resolveSteer(l0, client, state, jsonBool(robj, "accepted"));
                        }
                    } else if (state.req_context_stats != null and resp_id == state.req_context_stats.?) {
                        state.req_context_stats = null;
                        applyContextStatsPayload(state, robj);
                        if (state.panel.tab == .context) state.panel.setStatusSlot("");
                        is_bg_metadata = !state.panel.open;
                    } else if (state.req_config_explain != null and resp_id == state.req_config_explain.?) {
                        state.req_config_explain = null;
                        const expl = if (robj.get("explanation")) |ev| if (ev == .string) ev.string else "" else "";
                        if (expl.len > 0) {
                            const line = try l0.print("\n[config] {s}\n", .{expl});
                            defer l0.free(line);
                            try appendLocalMessage(l0, state, line);
                            state.setNotice(expl);
                        }
                    } else if (state.req_session_new != null and resp_id == state.req_session_new.?) {
                        state.req_session_new = null;
                        state.switching_session = false;
                        state.ext_reload_queued = false;
                        state.session_epoch +%= 1;
                        state.active_turn_epoch = null;
                        state.clearPendingTurnPrompt(l0);
                        state.clearPendingSteers(l0);
                        state.clearLocalQueuedPrompts(l0);
                        state.turn_interrupt_requested = false;
                        state.queue_auto_paused = false;
                        state.queue_peer_held = false;
                        state.clearDraftMemory(l0);
                        state.queue.clear(l0);
                        state.is_running = false;
                        state.req_turn_send = null;
                        state.turn_start_ms = 0;
                        state.shimmer_active.store(false, .release);
                        state.pacer.clearRetainingCapacity();
                        state.ticker_active.store(false, .release);
                        state.md.reset(l0);
                        state.clearHistory(l0);
                        state.chrome.clearTodos(l0);
                        state.chrome.clearModifiedFiles(l0);
                        state.setGlobalDetailFold(.inherit);
                        state.clearFoldOverrides();
                        state.focus_key = null;
                        state.scroll_anchor = null;
                        state.clearRewindTurns(l0);
                        state.clearUnknownCalls(l0);
                        state.ctx_telemetry = .{};
                        state.branch_generation = 0;
                        state.rewind_vp = .{};
                        state.rewind_panel_open = false;
                        state.rewind_step = .pick_turn;
                        state.rewind_restore_files = false;
                        state.prompt_tokens = 0;
                        state.cached_tokens = 0;
                        state.completion_tokens = 0;
                        state.ctx_pct = 0;
                        state.kv_pct = 0;
                        state.beginMetrics();
                        state.cache_reported = false;
                        state.prompt_estimated = false;
                        state.session_total_prompt_tokens = 0;
                        state.session_total_completion_tokens = 0;
                        state.session_total_cached_tokens = 0;
                        state.session_cache_inputs = 0;
                        state.auto_scroll = true;
                        state.row_cache.resetForNewSession();
                        state.queue_version = 0;
                        state.queue_turn_id = 0;
                        state.req_queue_change = null;
                        state.req_queue_list = null;
                        state.queue_hold = 0;
                        state.queue_cancel_id = 0;
                        state.queue_cancel_digest = null;
                        state.queue_opening = false;
                        state.queue_promoting = false;
                        state.queue_from_snapshot = false;
                        requestQueue(client, state);
                        state.session_start_ms = if (state.io_opt) |io| nowTuiMs(io) else 0;
                        if (jsonStr(robj, "session_id")) |sid| {
                            state.setRootSessionId(sid);
                        }
                        if (robj.get("branch_generation")) |bg| if (bg == .integer and bg.integer >= 0) {
                            state.branch_generation = @intCast(bg.integer);
                        };
                        state.clearAllInteractions(l0);
                        state.clearSubagents(l0);
                        state.exitChildView(l0);
                        state.agents_modal_open = false;
                        state.resetTranscriptPagination();
                        state.invalidatePathCache();
                        if (needsSessionsListRefresh(state)) {
                            sendWelcomeSessionsListRpc(client, state);
                        }
                        sendContextStatsRpc(client, state);
                        if (robj.get("needs_model_refresh")) |nmr| if (nmr == .bool and nmr.bool and state.provider_setup != .deferred) {
                            state.req_models_refresh = client.request("models/refresh", "{}") catch null;
                        };
                        state.req_ext_list = client.request("ext/list", "{}") catch null;
                        state.req_config_get = client.request("config/get", "{}") catch null;
                        state.req_provider_get = client.request("provider/get", "{}") catch null;
                        state.setNotice("new session");
                    } else if (state.req_session_compact != null and resp_id == state.req_session_compact.?) {
                        state.req_session_compact = null;
                        const cseq: u64 = if (robj.get("compaction_seq")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                        const btok: u64 = if (robj.get("before_tokens")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                        const atok: u64 = if (robj.get("after_tokens")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                        var nbuf: [80]u8 = undefined;
                        var nw: std.Io.Writer = .fixed(&nbuf);
                        nw.print("compacted #{d}: {d} -> {d} tok", .{ cseq, btok, atok }) catch {};
                        const summary_line = nbuf[0..nw.end];
                        const md_note = try l0.print("\n[{s}]\n", .{summary_line});
                        defer l0.free(md_note);
                        try appendLocalMessage(l0, state, md_note);
                        state.setNotice(summary_line);
                        sendContextStatsRpc(client, state);
                    } else if (state.req_provider_probe != null and resp_id == state.req_provider_probe.?) {
                        try acceptProviderProbe(l0, client, state, robj);
                    } else if (state.req_provider_manage == resp_id) {
                        state.req_provider_manage = null;
                        const reenable = if (state.provider_detail) |idx| idx < state.providers.items.len and !state.providers.items[idx].enabled and state.cfg_picker != null and state.cfg_picker.?.vp.selected == 3 else false;
                        if (robj.get("provider")) |pv| if (pv == .object) applyProviderPayload(l0, state, pv.object);
                        if (robj.get("models_info")) |mv| if (mv == .object) try applyModelsPayload(l0, state, mv.object);
                        state.provider_setup = .configured;
                        state.connection.deinit(l0);
                        const selected = state.provider_detail orelse state.selected_provider_idx;
                        state.provider_detail = null;
                        state.service_notice = state.language().text("Provider updated", "服务商已更新");
                        if (reenable and selected < state.providers.items.len and state.providers.items[selected].enabled) {
                            const refresh = try std.json.Stringify.valueAlloc(l0, .{ .provider = state.providers.items[selected].id, .force = true }, .{});
                            defer l0.free(refresh);
                            state.req_models_refresh = client.request("models/refresh", refresh) catch null;
                        }
                        if (state.cfg_picker) |*picker| if (picker.field == .provider) {
                            picker.vp.total_items = state.providers.items.len + 1;
                            picker.vp.selected = @min(selected, state.providers.items.len);
                        };
                    } else if (state.req_provider_set != null and resp_id == state.req_provider_set.?) {
                        state.req_provider_set = null;
                        if (robj.get("provider")) |pv| if (pv == .object) applyProviderPayload(l0, state, pv.object);
                        if (robj.get("models_info")) |mv| if (mv == .object) try applyModelsPayload(l0, state, mv.object);
                        state.commitModelProviderSnapshot();
                        const ok_ref = if (robj.get("refreshed")) |rv| if (rv == .bool) rv.bool else false else false;
                        const managed = state.connection.target.items.len != 0;
                        var selected = state.selected_provider_idx;
                        for (state.providers.items, 0..) |p, i| {
                            if (std.mem.eql(u8, p.id, state.connection.target.items)) {
                                selected = i;
                                break;
                            }
                        }
                        state.connection.deinit(l0);
                        if (managed) {
                            state.provider_setup = .configured;
                            state.provider_detail = null;
                            state.service_notice = state.language().text("Saved · /model to switch", "已保存 · /model 切换模型");
                            if (state.cfg_picker) |*picker| {
                                picker.vp.total_items = state.providers.items.len + 1;
                                picker.vp.selected = selected;
                            }
                        } else {
                            state.command_origin.deinit(l0);
                            state.panel.open = false;
                            state.provider_setup = .configured;
                            state.setNotice(if (ok_ref)
                                state.language().text("Provider ready · /model to switch models", "服务商已连接 · /model 切换模型")
                            else
                                state.language().text("Model saved · Not verified", "已保存模型 · 尚未验证"));
                        }
                    } else if (state.req_models_list != null and resp_id == state.req_models_list.?) {
                        state.req_models_list = null;
                        try applyModelsPayload(l0, state, robj);
                        is_bg_metadata = !state.panel.open and !state_mod.isSlashArgPopupOpen(state);
                    } else if (state.req_models_refresh != null and resp_id == state.req_models_refresh.?) {
                        state.req_models_refresh = null;
                        try applyModelsPayload(l0, state, robj);
                        if (!state.focus_layout or state.panel.config_vp.selected == ConfigFieldId.model.idx()) {
                            var msg_buf: [64]u8 = undefined;
                            var mw: std.Io.Writer = .fixed(&msg_buf);
                            mw.print("Discovered {d} model(s)", .{state.models.items.len}) catch {};
                            state.panel.setStatusSlot(msg_buf[0..mw.end]);
                        }
                        if (state.provider_detail != null or state.modelSearchOpen()) state.service_notice = state.language().text("Model list refreshed", "模型列表已刷新");
                        state.setFeedback(.routine, "models refreshed");
                        is_bg_metadata = !state.panel.open and !state_mod.isSlashArgPopupOpen(state);
                    } else if (state.req_ext_list != null and resp_id == state.req_ext_list.?) {
                        state.req_ext_list = null;
                        try applyExtListPayload(l0, state, robj);
                        is_bg_metadata = !state.panel.open and !state_mod.isAtPopupOpen(state) and !state_mod.isSlashPopupOpen(state);
                    } else if (state.req_ext_reload != null and resp_id == state.req_ext_reload.?) {
                        const changed = if (robj.get("changed")) |cv| if (cv == .bool) cv.bool else false else false;
                        completeExtReloadReply(state, client, changed, null);
                    } else if (state.req_mcp_status != null and resp_id == state.req_mcp_status.?) {
                        state.req_mcp_status = null;
                        try handleMcpStatusResponse(l0, state, robj);
                    } else if (state.req_workspace_files != null and resp_id == state.req_workspace_files.?) {
                        state.req_workspace_files = null;
                        try applyWorkspaceFilesPayload(l0, state, robj);
                        const full_uncapped = (state.atRequestedQuery().len == 0 and !state.workspace_files_capped and state.workspace_files_state == .loaded);
                        if (!full_uncapped and
                            !std.mem.eql(u8, state.atLatestQuery(), state.atRequestedQuery()) and
                            !state.isModalOpen() and !state.queue.focused)
                        {
                            if (comp.findActiveAtQuery(state.composer.items, state.cursor)) |aq| {
                                if (std.mem.eql(u8, aq.query, state.atLatestQuery())) {
                                    sendWorkspaceFilesRpc(l0, client, state, aq.query) catch {};
                                }
                            }
                        }
                        is_bg_metadata = !state.panel.open and !state_mod.isAtPopupOpen(state);
                    } else if (state.req_approval_resolve != null and resp_id == state.req_approval_resolve.?) {
                        state.req_approval_resolve = null;
                        const sess_resolved = if (robj.get("session_resolved")) |sv| if (sv == .bool) sv.bool else true else true;
                        const already_res = if (robj.get("already_resolved")) |av| if (av == .bool) av.bool else false else false;
                        if (!sess_resolved and !already_res) {
                            if (state.pending_approval) |*ap| {
                                ap.submit_state = .failed;
                            }
                            state.setNotice("approval not resolved by session (retry / interrupt)");
                        } else {
                            state.pending_approval = null;
                            state.presented_approval_id = null;
                            state.presented_approval_seq = null;
                            state.approval_preview.clear();
                            state.promoteNextInteraction(l0);
                            if (already_res) {
                                state.setNotice("approval already resolved");
                            } else {
                                const dec = if (robj.get("status")) |sv| if (sv == .string) sv.string else "resolved" else "resolved";
                                if (std.mem.eql(u8, dec, "approved_once")) {
                                    state.setNotice("allowed once");
                                } else if (std.mem.eql(u8, dec, "approved_session")) {
                                    state.setNotice("allowed for session");
                                } else if (std.mem.eql(u8, dec, "denied")) {
                                    state.setNotice("tool denied");
                                } else {
                                    state.setNotice("approval resolved");
                                }
                            }
                        }
                    } else if (state.req_question_respond != null and resp_id == state.req_question_respond.?) {
                        state.req_question_respond = null;
                        const sess_resolved = if (robj.get("session_resolved")) |sv| if (sv == .bool) sv.bool else true else true;
                        const was_cancelled = if (robj.get("cancelled")) |cv| if (cv == .bool) cv.bool else false else false;
                        if (!sess_resolved) {
                            if (state.pending_question) |*pq| {
                                pq.submit_state = .failed;
                            }
                            state.setNotice("question not resolved by session (retry / interrupt)");
                        } else {
                            if (state.pending_question) |*pq| {
                                pq.deinit(l0);
                                state.pending_question = null;
                            }
                            state.promoteNextInteraction(l0);
                            state.setNotice(if (was_cancelled) "question cancelled" else "answer sent");
                        }
                    } else if (state.req_jobs_list != null and resp_id == state.req_jobs_list.?) {
                        state.req_jobs_list = null;
                        try applyJobsListPayload(l0, state, robj);
                        if (state.panel.tab == .jobs) state.panel.setStatusSlot("");
                    } else if (state.req_jobs_kill != null and resp_id == state.req_jobs_kill.?) {
                        state.req_jobs_kill = null;
                        sendJobsListRpc(client, state);
                    } else if (state.req_sessions_list != null and resp_id == state.req_sessions_list.?) {
                        state.req_sessions_list = null;
                        const was_append = state.sessions_req_append;
                        state.sessions_req_append = false;
                        try applySessionsListPagePayload(l0, state, robj, was_append);
                        if (!state.slash_arg_dismissed and !state.isModalOpen() and !state.queue.focused) {
                            if (comp.findActiveSlashArgContext(state.composer.items)) |ctx| {
                                if (ctx.cmd_id == .resume_cmd and !std.mem.eql(u8, ctx.query, state.sessionsQuery())) {
                                    sendSessionsListPageRpc(l0, client, state, ctx.query, null, resume_sessions_page_limit, false) catch {};
                                }
                            }
                        }
                        is_bg_metadata = !state.panel.open and !state_mod.isSlashArgPopupOpen(state);
                    } else if (state.child_view.req_id != null and resp_id == state.child_view.req_id.?) {
                        state.child_view.req_id = null;
                        try applyChildMessagesPayload(l0, state, client, robj);
                    } else if (state.req_session_subscribe != null and resp_id == state.req_session_subscribe.?) {
                        state.req_session_subscribe = null;
                        if (robj.contains("messages")) try hydrateTranscriptMessages(l0, state, robj);
                        if (robj.get("queue")) |queue| if (queue == .object) {
                            if (try applyQueue(l0, state, queue.object)) {
                                state.queue_from_snapshot = (state.queue.items.items.len > 0);
                            }
                            requestQueue(client, state);
                        };
                        if (robj.get("pending_approvals")) |pav| if (pav == .array) {
                            for (pav.array.items) |item| {
                                if (item != .object) continue;
                                const po = item.object;
                                const aid: u64 = jsonU64(po, "approval_id") orelse continue;
                                _ = try hydrateAndEnqueueApproval(l0, state, po, aid);
                            }
                        };
                        is_bg_metadata = (state.pending_approval == null);
                    } else if (state.req_session_children != null and resp_id == state.req_session_children.?) {
                        state.req_session_children = null;
                        try applySessionChildrenPayload(l0, state, robj);
                        is_bg_metadata = !state.agents_modal_open;
                    } else if (state.req_child_interrupt != null and resp_id == state.req_child_interrupt.?) {
                        state.req_child_interrupt = null;
                        state.setNotice("child interrupt requested");
                    } else if (state.req_session_messages != null and resp_id == state.req_session_messages.?) {
                        state.req_session_messages = null;
                        try applySessionMessagesPayload(l0, state, robj);
                    } else if (state.req_session_resume != null and resp_id == state.req_session_resume.?) {
                        state.req_session_resume = null;
                        try applySessionResumePayload(l0, state, client, robj);
                    } else if (state.req_restore_preview == resp_id) {
                        state.req_restore_preview = null;
                        try applyRestorePreview(l0, state, robj);
                    } else if (state.req_session_turns != null and resp_id == state.req_session_turns.?) {
                        state.req_session_turns = null;
                        try applySessionTurnsPayload(l0, state, robj);
                        if (state.rewind_panel_open and state.rewind_step == .pick_mode and state.focus_layout and state.rewind_vp.selected < state.rewind_turns.items.len)
                            requestRestorePreview(client, state, state.rewind_turns.items[state.rewind_vp.selected].turn_idx);
                    } else if (state.req_session_rewind != null and resp_id == state.req_session_rewind.?) {
                        state.req_session_rewind = null;
                        try applySessionRewindPayload(l0, state, robj);
                        if (jsonBool(robj, "files_only") == true) try continueAfterDone(l0, client, state);
                        sendContextStatsRpc(client, state);
                    }
                }
            }
            if (is_bg_metadata) {
                state.paced_dirty = true;
            } else {
                state.immediate_render_needed = true;
            }
            return;
        }
    }

    if (obj.get("method")) |mv| {
        if (mv == .string and std.mem.eql(u8, mv.string, "event")) {
            const params = obj.get("params") orelse return;
            if (params != .object) return;
            const p = params.object;
            const ev_type = if (p.get("type")) |tv| if (tv == .string) tv.string else "" else "";
            const ev_sid = jsonStr(p, "session_id");
            const ev_parent_sid = jsonStr(p, "parent_session_id");
            const ev_role = jsonStr(p, "role");
            const ev_gen = jsonU32(p, "generation") orelse jsonU32(p, "branch_generation");
            const is_child_ev = (ev_parent_sid != null) or (if (ev_sid) |s| state.isChildSessionId(s) else false);

            // A replayed finish or a late event from a previous session must
            // never change a sealed reply or finish the following prompt.
            const is_start = std.mem.eql(u8, ev_type, "turn_started");
            const is_finish = std.mem.eql(u8, ev_type, "done");
            const is_steer_applied = std.mem.eql(u8, ev_type, "steer_applied");
            const is_tool_end = std.mem.eql(u8, ev_type, "tool_end");
            const is_accounting = is_tool_end or std.mem.eql(u8, ev_type, "tool_start") or std.mem.eql(u8, ev_type, "turn_stats");
            const is_stream_ev = is_accounting or is_steer_applied or std.mem.eql(u8, ev_type, "text_delta") or
                std.mem.eql(u8, ev_type, "reasoning_delta") or std.mem.eql(u8, ev_type, "attempt_discarded");
            var session_only = false;
            if (!is_child_ev and (is_start or is_finish or is_stream_ev)) {
                // A late start must not bind an optimistic prompt to another
                // session's turn id, or change the current branch generation.
                if (ev_sid != null and state.root_session_id_len != 0 and !std.mem.eql(u8, ev_sid.?, state.rootSessionId())) return;
                if (state.active_turn_epoch != null and state.active_turn_epoch.? != state.session_epoch) return;
                if (ev_gen != null and ev_gen.? < state.branch_generation) return;
                if (jsonU64(p, "turn_id")) |tid| {
                    if (tid > 0 and tid <= state.md.last_done_turn) return;
                    if (state.awaiting_turn_start) {
                        // Multiple attached clients can send while the actor
                        // is busy. Earlier turns cannot claim our local draft
                        // or finish it with a pre-start validation error.
                        const other = if (jsonStr(p, "client_op_id")) |op| !std.mem.eql(u8, op, &state.pending_op) else false;
                        if (is_start and other) {
                            if (state.preceding_turn != tid) state.preceding_seq = null;
                            state.preceding_turn = tid;
                            return;
                        }
                        if (is_finish and (other or state.preceding_turn == tid)) {
                            state.md.last_done_turn = @max(state.md.last_done_turn, tid);
                            if (state.preceding_turn == tid) state.preceding_turn = null;
                            if (state.durable_queue) requestQueue(client, state);
                            state.clearSessionInteractions(l0, if (state.root_session_id_len > 0) state.rootSessionId() else null);
                            state.immediate_render_needed = true;
                            return;
                        }
                    }
                }
                if (is_stream_ev and state.awaiting_turn_start and state.preceding_turn != null) {
                    // File changes and token totals are shared by the whole
                    // session, even while its reply belongs to another client.
                    if (!is_tool_end and !std.mem.eql(u8, ev_type, "turn_stats")) return;
                    if (jsonU64(p, "seq")) |seq| {
                        if (state.preceding_seq != null and seq <= state.preceding_seq.?) return;
                        state.preceding_seq = seq;
                    }
                    session_only = true;
                }
            }
            if (!is_child_ev and !session_only and (is_finish or is_stream_ev)) {
                if (state.md.currentMetrics()) |m| {
                    if (m.hasProgress()) {
                        // An interrupt is a request. Until the authoritative
                        // done, queued text, tools and usage still belong here.
                        if (m.outcome != null or state.pacer.finish == .completed) {
                            // Another client can submit a request which fails
                            // validation before its first turn_started event.
                            const tid = jsonU64(p, "turn_id") orelse return;
                            if (is_finish and tid > state.md.last_done_turn and jsonBool(p, "ok") == false) {
                                if (state.durable_queue) {
                                    _ = try captureDurableRetryPrompt(l0, state, p);
                                    state.queue_turn_id = 0;
                                    requestQueue(client, state);
                                }
                                try pauseAfterFailure(l0, state, true);
                                try showTurnFailure(l0, state, jsonStr(p, "err_msg") orelse "");
                                state.md.last_done_turn = tid;
                                state.chrome.requestNotify(.turn_error);
                            }
                            return;
                        }
                        if (jsonU64(p, "turn_id")) |tid| {
                            if (m.server_turn != null and m.server_turn.? != tid) return;
                        }
                        if (state.turn_interrupt_requested and is_stream_ev and ev_gen != null and ev_gen.? != state.branch_generation) return;
                        if (is_accounting) {
                            if (jsonU64(p, "seq")) |seq| {
                                if (m.last_accounted_seq != null and seq <= m.last_accounted_seq.?) return;
                                m.last_accounted_seq = seq;
                            } else if (state.turn_interrupt_requested and is_tool_end) {
                                // Older peers can repeat a final result. Identical parallel
                                // calls still need one completion per outstanding header.
                                const signature = std.hash.Wyhash.hash(0, raw_json);
                                if (m.last_unsequenced_end == signature and !state.md.awaitingToolResult(
                                    jsonStr(p, "call_id") orelse "",
                                    jsonStr(p, "name") orelse "tool",
                                    jsonStr(p, "args_summary") orelse "",
                                    jsonU32(p, "tool_index"),
                                )) return;
                                m.last_unsequenced_end = signature;
                            } else m.last_unsequenced_end = null;
                        }
                    }
                }
            }

            if (is_child_ev and state.child_view.active and !state.child_view.replaying_pending) {
                if (ev_sid) |sid| {
                    if (std.mem.eql(u8, state.child_view.sessionId(), sid)) {
                        if (is_stream_ev) {
                            if (state.child_view.loading) {
                                try state.child_view.recordPendingStreamEvent(l0, raw_json);
                            }
                            if (state.child_view.status.isActive()) {
                                state.child_view.refresh_on_completion = true;
                            }
                        }
                    }
                }
            }

            if (!is_child_ev) {
                if (jsonU32(p, "branch_generation")) |bg| {
                    state.branch_generation = @max(state.branch_generation, bg);
                }
            }

            if (std.mem.eql(u8, ev_type, "subagent_started") or
                std.mem.eql(u8, ev_type, "subagent_updated") or
                std.mem.eql(u8, ev_type, "subagent_completed"))
            {
                const child_sid = jsonStr(p, "child_session_id") orelse ev_sid orelse "";
                if (child_sid.len > 0) {
                    const clean_role = if (ev_role) |r| try theme.sanitizeTerminalText(l0, r) else null;
                    defer if (clean_role) |cr| l0.free(cr);
                    const clean_obj = if (jsonStr(p, "objective")) |o| try theme.sanitizeTerminalText(l0, o) else null;
                    defer if (clean_obj) |co_s| l0.free(co_s);
                    const clean_sum = if (jsonStr(p, "summary")) |s| try extractReadableSummary(l0, s) else null;
                    defer if (clean_sum) |cs| l0.free(cs);
                    const default_st: state_mod.SubagentStatus = if (std.mem.eql(u8, ev_type, "subagent_completed"))
                        .completed
                    else
                        .running;
                    const st_val: state_mod.SubagentStatus = if (jsonStr(p, "status")) |st|
                        chrome_data.SubagentStatus.fromStr(st)
                    else
                        default_st;
                    try state.upsertSubagent(l0, .{
                        .session_id = child_sid,
                        .parent_session_id = ev_parent_sid,
                        .role = clean_role,
                        .objective = clean_obj,
                        .isolation = jsonStr(p, "isolation"),
                        .call_id = jsonStr(p, "call_id"),
                        .summary = clean_sum,
                        .status = st_val,
                        .background = jsonBool(p, "background"),
                        .steps = jsonU32(p, "steps"),
                        .tokens = jsonU64(p, "tokens"),
                        .elapsed_ms = jsonU64(p, "elapsed_ms"),
                    });
                    if (std.mem.eql(u8, ev_type, "subagent_completed")) {
                        if (st_val == .needs_reconciliation) {
                            state.setNotice("subagent needs reconciliation");
                        } else if (st_val == .failed) {
                            state.setNotice("subagent failed");
                        }
                        if (state.findSubagentMut(child_sid)) |sub| {
                            sub.queued_followup_pending = st_val.isActive();
                        }
                        if (st_val.isActive() and !state.child_view.replaying_pending and state.req_session_children == null) {
                            sendSessionChildrenRpc(client, state);
                        }
                        if (!st_val.isActive() and
                            state.child_view.active and
                            std.mem.eql(u8, state.child_view.sessionId(), child_sid) and
                            state.child_view.refresh_on_completion)
                        {
                            if (state.child_view.loading) {
                                state.child_view.saw_completion_while_loading = true;
                            } else {
                                state.child_view.refresh_on_completion = false;
                                requestChildMessagesReconcile(l0, client, state, child_sid);
                            }
                        }
                    } else if (!st_val.isActive()) {
                        if (state.findSubagentMut(child_sid)) |sub| {
                            sub.queued_followup_pending = false;
                        }
                    }
                    state.immediate_render_needed = true;
                }
            } else if (std.mem.eql(u8, ev_type, "queue_changed")) {
                if (!is_child_ev) {
                    if (state.durable_queue and state.awaiting_turn_start and state.req_turn_send == null and jsonBool(p, "running") == false and jsonBool(p, "paused") == true) {
                        state.queue_auto_paused = true;
                        state.setNotice(state.language().text("Queue paused · Ctrl+Q to review", "队列已暂停 · Ctrl+Q 核对"));
                        try clearStaleAwaitingTurnStart(l0, state);
                    }
                    requestQueue(client, state);
                }
            } else if (is_steer_applied) {
                if (!is_child_ev and !session_only) {
                    if (jsonStr(p, "text")) |text| {
                        const scroll_steer = state.timeline_prefs.scroll_on_submit and focusMovesToSteerTurn(state);
                        try flushStreamPacer(l0, state);
                        try state.md.flushPending(l0);
                        try state.md.appendUserMessage(l0, text);
                        state.beginMetrics();
                        if (jsonU64(p, "turn_id")) |tid| {
                            if (state.md.currentMetrics()) |m| {
                                if (m.server_turn == null and tid != 0) m.server_turn = tid;
                            }
                        }
                        try state.pushHistory(l0, text);
                        state.setFeedback(.routine, "steer injected");
                        if (scroll_steer) {
                            state.auto_scroll = true;
                            state.scroll_anchor = null;
                        }
                        requestQueue(client, state);
                        state.immediate_render_needed = true;
                    }
                }
            } else if (is_start) {
                if (!is_child_ev) {
                    state.queue_resume_digest = null;
                    state.queue_turn_id = jsonU64(p, "turn_id") orelse 0;
                    requestQueue(client, state);
                }
                // Local sends already rendered their prompt optimistically.
                if (!is_child_ev and !state.is_running) {
                    const event_prompt = jsonStr(p, "prompt") orelse return;
                    const prompt = state.peekLocalQueuedPrompt(jsonStr(p, "prompt_sha256")) orelse event_prompt;
                    // Another client may start a turn before our previous
                    // injection result arrives. Do not attach it to this turn.
                    const had_paused_queue = state.queue_auto_paused and state.queue.items.items.len > 0;
                    if (state.pending_steers.items.items.len > 0 or state.queue_auto_paused)
                        try pauseAfterFailure(l0, state, true);
                    state.turn_interrupt_requested = false;
                    if (!had_paused_queue) state.queue_auto_paused = false;
                    state.queue_peer_held = false;
                    try flushStreamPacer(l0, state);
                    try state.md.appendUserMessage(l0, prompt);
                    try state.pushHistory(l0, prompt);
                    state.beginMetrics();
                    state.active_turn_epoch = state.session_epoch;
                    state.is_running = true;
                    state.turn_start_ms = if (state.io_opt) |io| nowTuiMs(io) else 0;
                    state.ticker_active.store(true, .release);
                    state.wakeTicker();
                    state.immediate_render_needed = true;
                }
                if (!is_child_ev and state.is_running) {
                    state.targeted_steer = jsonBool(p, "targeted_steer") == true;
                    if (jsonU64(p, "turn_id")) |tid| {
                        if (state.md.currentMetrics()) |m| {
                            if (m.server_turn == null and tid != 0) {
                                m.server_turn = tid;
                                state.md.setLastTurnId(tid);
                            }
                        }
                    }
                    if (state.awaiting_turn_start) {
                        state.awaiting_turn_start = false;
                        state.preceding_turn = null;
                        state.req_queue_receipt = null;
                        const replace_with_server = blk: {
                            const hex = jsonStr(p, "prompt_sha256") orelse break :blk false;
                            if (hex.len != 64) break :blk false;
                            const expected = state.pending_turn_prompt_sha256 orelse break :blk true;
                            const expected_hex = std.fmt.bytesToHex(expected, .lower);
                            break :blk !std.mem.eql(u8, hex, &expected_hex);
                        };
                        state.pending_turn_prompt_sha256 = null;
                        if (replace_with_server) {
                            if (jsonStr(p, "prompt")) |server_prompt| {
                                if (server_prompt.len > 0 and try state.md.replaceLastUserMessage(l0, server_prompt)) {
                                    state.popLatestHistory(l0);
                                    try state.pushHistory(l0, server_prompt);
                                    if (state.pending_turn_prompt != null) try state.setPendingTurnPrompt(l0, server_prompt);
                                    state.immediate_render_needed = true;
                                }
                            }
                        }
                        if (state.turn_interrupt_requested and state.deferred_turn_stop) {
                            state.deferred_turn_stop = false;
                            // Older servers ignore turn_id. By the time they receive
                            // a deferred stop, a different turn may be running.
                            const targeted = (state.durable_queue or jsonBool(p, "targeted_interrupt") == true) and (jsonU64(p, "turn_id") orelse 0) != 0;
                            if (targeted) {
                                if (sendTurnInterruptScopedRpc(l0, client, state, null, .current_turn)) |_| return else |_| {}
                            }
                            state.turn_interrupt_requested = false;
                            state.queue_auto_paused = false;
                            try state.restoreSteerDraft(l0);
                            state.immediate_render_needed = true;
                            state.setNotice(if (targeted)
                                state.language().text("Stop request failed", "停止请求发送失败")
                            else
                                state.language().text("Turn started. Press Esc again to stop on this server", "此服务端不支持排队时停止，请再按 Esc"));
                        } else try dispatchNextSteer(l0, client, state);
                    }
                }
            } else if (std.mem.eql(u8, ev_type, "question_resolved")) {
                // The originating UI handles its own RPC reply. Other attached
                // clients must dismiss the matching question as well.
                const resolved_qid = jsonStr(p, "question_id") orelse return;
                for (state.interaction_queue.items, 0..) |*entry, index| {
                    if (entry.* != .question) continue;
                    const q = &entry.question;
                    if (std.mem.eql(u8, q.questionId(), resolved_qid) and std.mem.eql(u8, q.sessionId(), ev_sid orelse "") and
                        (!q.has_branch_generation or ev_gen == q.branch_generation))
                    {
                        var removed = state.interaction_queue.orderedRemove(index);
                        removed.deinit(l0);
                        state.immediate_render_needed = true;
                        break;
                    }
                }
                if (state.pending_question) |*q| {
                    if (state.req_question_respond == null and std.mem.eql(u8, q.questionId(), resolved_qid) and
                        std.mem.eql(u8, q.sessionId(), ev_sid orelse "") and (!q.has_branch_generation or ev_gen == q.branch_generation))
                    {
                        q.deinit(l0);
                        state.pending_question = null;
                        state.promoteNextInteraction(l0);
                        state.immediate_render_needed = true;
                    }
                }
            } else if (std.mem.eql(u8, ev_type, "text_delta")) {
                if (p.get("text")) |tv| if (tv == .string and tv.string.len > 0) {
                    if (is_child_ev) {
                        if (ev_sid) |sid| {
                            if (!state.child_view.replaying_pending) markChildStreamActive(state, sid);
                            if (state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sid)) {
                                try state.child_view.md.feedReply(l0, tv.string);
                                state.immediate_render_needed = true;
                            }
                        }
                    } else {
                        if (state.stream_pacing_enabled) {
                            if (state.pacer.finish != .none) try flushStreamPacer(l0, state);
                            try state.pacer.enqueueText(l0, tv.string);
                        } else {
                            try state.md.feedReply(l0, tv.string);
                            state.immediate_render_needed = true;
                        }
                        updateLiveStreamTps(state, tv.string.len);
                    }
                };
            } else if (std.mem.eql(u8, ev_type, "reasoning_delta")) {
                if (p.get("reasoning")) |rv| if (rv == .string and rv.string.len > 0) {
                    if (is_child_ev) {
                        if (ev_sid) |sid| {
                            if (!state.child_view.replaying_pending) markChildStreamActive(state, sid);
                            if (state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sid)) {
                                try state.child_view.md.feedThinking(l0, rv.string);
                                state.immediate_render_needed = true;
                            }
                        }
                    } else {
                        if (state.stream_pacing_enabled) {
                            if (state.pacer.text_head < state.pacer.text_buf.items.len) {
                                try flushStreamPacer(l0, state);
                            }
                            try state.pacer.enqueueThinking(l0, rv.string);
                        } else {
                            try state.md.feedThinking(l0, rv.string);
                            state.immediate_render_needed = true;
                        }
                        updateLiveStreamTps(state, rv.string.len);
                    }
                };
            } else if (std.mem.eql(u8, ev_type, "tool_start")) {
                const name = if (p.get("name")) |nv| if (nv == .string) nv.string else "tool" else "tool";
                const call_id = if (p.get("call_id")) |cv| if (cv == .string) cv.string else "" else "";
                const args_sum = if (p.get("args_summary")) |sv| if (sv == .string) sv.string else "" else "";
                if (is_child_ev) {
                    if (ev_sid) |sid| {
                        if (state.findSubagentMut(sid)) |sub| {
                            sub.steps +|= 1;
                            if (!sub.status.isActive()) sub.status = .running;
                            state.subagents_gen +%= 1;
                            state.row_cache.invalidate();
                        } else {
                            try state.upsertSubagent(l0, .{
                                .session_id = sid,
                                .parent_session_id = ev_parent_sid,
                                .role = ev_role,
                                .status = .running,
                                .steps = 1,
                            });
                        }
                        if (!state.child_view.replaying_pending) markChildStreamActive(state, sid);
                        if (state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sid)) {
                            try state.child_view.md.appendToolStartAt(l0, call_id, name, args_sum, jsonU32(p, "tool_index"));
                        }
                        state.immediate_render_needed = true;
                    }
                } else {
                    try flushStreamPacer(l0, state);
                    state.immediate_render_needed = true;
                    try state.md.appendToolStartAt(l0, call_id, name, args_sum, jsonU32(p, "tool_index"));
                    // A fast command can finish in the same event batch. Paint its
                    // actual action first, without sleeping or delaying the tool.
                    if (state.focus_layout and !state.turn_interrupt_requested) state.break_event_batch = true;
                }
            } else if (std.mem.eql(u8, ev_type, "approval_required")) {
                try flushStreamPacer(l0, state);
                state.immediate_render_needed = true;
                state.break_event_batch = true;
                const aid: u64 = jsonU64(p, "approval_id") orelse 0;
                const ap = try hydrateAndEnqueueApproval(l0, state, p, aid);
                state.chrome.requestNotify(.approval);
                state.setFeedback(if (ap.is_escalation) .message else .routine, if (ap.is_escalation) "escalation required" else "approval required");
            } else if (std.mem.eql(u8, ev_type, "question_required")) {
                try flushStreamPacer(l0, state);
                state.immediate_render_needed = true;
                const qid = if (p.get("question_id")) |qv| if (qv == .string) qv.string else "q1" else "q1";
                const qtext = if (p.get("question")) |qv| if (qv == .string) qv.string else "Please choose:" else "Please choose:";
                const multi = if (p.get("multi_select")) |mv2| if (mv2 == .bool) mv2.bool else false else false;
                var pq: PendingQuestion = .{ .multi_select = multi };
                const resolved_role: ?[]const u8 = ev_role orelse if (ev_sid) |sid| blk: {
                    if (state.findSubagent(sid)) |sub| break :blk sub.role;
                    break :blk null;
                } else null;
                pq.setAttribution(ev_sid, ev_parent_sid, resolved_role, ev_gen);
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
                            if (lbl.len > 0) {
                                try pq.options.append(l0, try l0.dupe(u8, lbl));
                                try pq.checked.append(l0, false);
                            }
                        }
                    }
                };
                pq.vp.total_items = pq.options.items.len + 1;
                try state.enqueueQuestion(l0, pq);
                state.chrome.requestNotify(.question);
                state.setFeedback(.routine, "question required");
            } else if (std.mem.eql(u8, ev_type, "attempt_discarded")) {
                if (is_child_ev) {
                    if (ev_sid) |sid| {
                        if (state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sid)) {
                            state.child_view.md.discardCurrentAttempt(l0);
                            state.immediate_render_needed = true;
                        }
                    }
                } else {
                    state.pacer.clearRetainingCapacity();
                    state.pruneDiscardedFoldOverrides();
                    state.md.discardCurrentAttempt(l0);
                    state.decode_start_ms = null;
                    state.stream_bytes = 0;
                    state.speed_estimated = false;
                    state.tok_per_sec = 0;
                    if (state.md.currentMetrics()) |m| m.live_rate = 0;
                    state.immediate_render_needed = true;
                    const reason = if (p.get("reason")) |rv| if (rv == .string) rv.string else "retryable_http" else "retryable_http";
                    state.setNotice(if (std.mem.eql(u8, reason, "truncated_length")) "output truncated" else "retrying request...");
                }
            } else if (std.mem.eql(u8, ev_type, "tool_end")) {
                const name = if (p.get("name")) |nv| if (nv == .string) nv.string else "tool" else "tool";
                const call_id = if (p.get("call_id")) |cv| if (cv == .string) cv.string else "" else "";
                const args_sum = if (p.get("args_summary")) |sv| if (sv == .string) sv.string else "" else "";
                const is_err = if (p.get("is_error")) |ev| if (ev == .bool) ev.bool else false else false;
                const content = if (p.get("content")) |cv| if (cv == .string) cv.string else "" else "";
                var end_info = parseToolEndInfo(p);
                const display_json: ?[]u8 = if (p.get("display")) |dv| (if (dv == .object) std.json.Stringify.valueAlloc(l0, dv, .{}) catch null else null) else null;
                defer if (display_json) |dj| l0.free(dj);
                if (display_json) |dj| end_info.display_json = dj;
                if (is_child_ev) {
                    if (ev_sid) |sid| {
                        if (!state.child_view.replaying_pending) markChildStreamActive(state, sid);
                        if (state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sid)) {
                            try state.child_view.md.appendToolEndInfo(l0, call_id, name, args_sum, is_err, content, end_info);
                        }
                        state.immediate_render_needed = true;
                    }
                } else {
                    state.immediate_render_needed = true;
                    if (!session_only) {
                        try flushStreamPacer(l0, state);
                        if (state.md.currentMetrics()) |m| if (end_info.duration_ms) |duration| {
                            m.tool_ms = (m.tool_ms orelse 0) +| duration;
                        };
                    }
                    if (md_mod.isShellToolName(name) or
                        (!is_err and (std.mem.eql(u8, name, "edit") or
                            std.mem.eql(u8, name, "write") or
                            std.mem.eql(u8, name, "patch") or
                            std.mem.eql(u8, name, "replace"))))
                    {
                        state.invalidatePathCache();
                    }
                    if (!is_err) {
                        if (p.get("display")) |dv| if (dv == .object) {
                            if (dv.object.get("kind")) |kv| if (kv == .string and std.mem.eql(u8, kv.string, "diff")) {
                                const path_raw: []const u8 = if (dv.object.get("path")) |pv|
                                    (if (pv == .string and pv.string.len > 0) pv.string else args_sum)
                                else
                                    args_sum;
                                if (path_raw.len > 0) {
                                    const clean_path = try theme.sanitizeTerminalText(l0, path_raw);
                                    defer l0.free(clean_path);
                                    try state.chrome.recordModifiedFile(
                                        l0,
                                        clean_path,
                                        end_info.diff_added orelse 0,
                                        end_info.diff_removed orelse 0,
                                    );
                                    if (session_only and end_info.display_json.len != 0 and
                                        (end_info.diff_added != null or end_info.diff_removed != null))
                                        try state.addSharedDiff(l0, clean_path, end_info.display_json);
                                }
                            };
                        };
                    }
                    if (!session_only) try state.md.appendToolEndInfo(l0, call_id, name, args_sum, is_err, content, end_info);
                }
            } else if (std.mem.eql(u8, ev_type, "turn_stats")) {
                const prompt_tok: u64 = if (p.get("prompt_tokens")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                const cached_tok: u64 = if (p.get("cached_tokens")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                const cache_n: u64 = if (p.get("cache_n")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                const comp_tok: u64 = if (p.get("completion_tokens")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
                const elapsed_ms: u64 = if (p.get("elapsed_ms")) |v| if (v == .integer and v.integer > 0) @intCast(v.integer) else 0 else 0;
                const tps: u64 = if (p.get("tok_per_sec")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;

                if (is_child_ev) {
                    if (ev_sid) |sid| {
                        if (state.findSubagentMut(sid)) |sub| {
                            if (prompt_tok + comp_tok > 0) {
                                sub.tokens = @max(sub.tokens, prompt_tok + comp_tok);
                            }
                            if (elapsed_ms > 0) {
                                sub.elapsed_ms = @max(sub.elapsed_ms, elapsed_ms);
                            }
                            state.subagents_gen +%= 1;
                            state.row_cache.invalidate();
                        }
                        if (state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sid)) {
                            if (state.child_view.md.in_thinking) try state.child_view.md.flushPending(l0);
                            try state.child_view.md.flushPending(l0);
                            state.child_view.md.markAttemptBoundary();
                            if (p.get("reasoning_tokens")) |rv| if (rv == .integer and rv.integer >= 0) {
                                state.child_view.md.attachTurnReasoningTokens(@intCast(rv.integer));
                            };
                        }
                        state.immediate_render_needed = true;
                    }
                    return;
                }

                const eff_cached = @min(prompt_tok, @max(cached_tok, cache_n));
                const reported = if (p.get("cache_reported")) |v| v == .bool and v.bool else p.get("cached_tokens") != null or p.get("cache_n") != null;
                state.session_total_prompt_tokens +|= prompt_tok;
                if (reported) {
                    state.session_cache_inputs +|= prompt_tok;
                    state.session_total_cached_tokens +|= eff_cached;
                }
                state.session_total_completion_tokens +|= comp_tok;
                if (session_only) {
                    state.immediate_render_needed = true;
                    return;
                }
                // Record actual usage now without dumping the final text burst.
                // Thinking must already exist when attaching its token count.
                try state.pacer.flushThinking(l0, &state.md);
                if (state.md.in_thinking) try state.md.flushPending(l0);
                if (state.pacer.hasPending() and state.pacer.smooth) {
                    state.pacer.finish = .boundary;
                } else {
                    try flushStreamPacer(l0, state);
                    try state.md.flushPending(l0);
                    state.md.markAttemptBoundary();
                }
                state.immediate_render_needed = true;
                if (p.get("reasoning_tokens")) |rv| if (rv == .integer and rv.integer >= 0) {
                    state.md.attachTurnReasoningTokens(@intCast(rv.integer));
                    if (state.md.currentMetrics()) |m| m.reasoning = (m.reasoning orelse 0) +| @as(u64, @intCast(rv.integer));
                };

                state.cache_reported = reported;
                state.prompt_estimated = if (p.get("prompt_estimated")) |v| v == .bool and v.bool else false;
                const estimated_output = if (p.get("completion_estimated")) |v| v == .bool and v.bool else false;
                if (prompt_tok > 0) {
                    state.prompt_tokens = prompt_tok;
                    state.cached_tokens = eff_cached;
                    const win_tok: u64 = @max(@as(u64, 1), @as(u64, state.active_context_window));
                    state.ctx_pct = @intCast(@min(@as(u64, 100), (prompt_tok * 100) / win_tok));
                    state.kv_pct = @intCast(@min(@as(u64, 100), (eff_cached * 100) / prompt_tok));
                }
                state.completion_tokens = comp_tok;
                state.decode_start_ms = null;
                state.stream_bytes = 0;
                const rate_estimated = if (p.get("rate_estimated")) |v| v == .bool and v.bool else false;
                state.speed_estimated = estimated_output or rate_estimated or tps == 0;
                const rate = if (tps > 0) tps else if (elapsed_ms > 0) comp_tok *| 1000 / elapsed_ms else 0;
                state.tok_per_sec = @intCast(@min(std.math.maxInt(u32), rate));
                if (state.md.currentMetrics()) |m| {
                    if (!m.tracked) state.md.committed_generation +%= 1;
                    m.record(prompt_tok, state.active_context_window, state.prompt_estimated, if (state.cache_reported) eff_cached else null, comp_tok, estimated_output, state.tok_per_sec);
                    m.rate_estimated = m.rate_estimated or state.speed_estimated;
                }
            } else if (std.mem.eql(u8, ev_type, "todo_updated")) {
                if (!is_child_ev) {
                    try applyTodoUpdated(l0, state, p);
                    state.immediate_render_needed = true;
                }
            } else if (std.mem.eql(u8, ev_type, "approval_resolved")) {
                const aid: u64 = if (p.get("approval_id")) |av| if (av == .integer and av.integer >= 0) @intCast(av.integer) else 0 else 0;
                if (state.resolveMatchingApproval(l0, ev_sid, ev_gen, aid)) {
                    state.setNotice("approval resolved");
                    state.immediate_render_needed = true;
                }
            } else if (std.mem.eql(u8, ev_type, "cache_regression")) {
                if (!is_child_ev) {
                    try flushStreamPacer(l0, state);
                    state.ctx_telemetry.cache_regressions += 1;
                    try appendLocalMessage(l0, state, "\n[warning] L0 KV prefix cache regression detected\n");
                    state.setNotice("L0 cache regression");
                    state.immediate_render_needed = true;
                }
            } else if (std.mem.eql(u8, ev_type, "context_overflow")) {
                if (!is_child_ev) {
                    try flushStreamPacer(l0, state);
                    const ctok: u64 = if (p.get("context_tokens")) |cv| if (cv == .integer and cv.integer >= 0) @intCast(cv.integer) else 0 else 0;
                    const warn_line = try l0.print("\n[warning] context window limit reached ({d} tok); run /compact\n", .{ctok});
                    defer l0.free(warn_line);
                    try appendLocalMessage(l0, state, warn_line);
                    state.setNotice("context overflow");
                    state.immediate_render_needed = true;
                }
            } else if (std.mem.eql(u8, ev_type, "done")) {
                const ok = if (p.get("ok")) |ov| if (ov == .bool) ov.bool else true else true;
                const err_msg = if (p.get("err_msg")) |ev| if (ev == .string) ev.string else "" else "";
                const outcome: md_mod.TurnOutcome = if (ok)
                    .completed
                else if (state.turn_interrupt_requested or std.mem.indexOf(u8, err_msg, "interrupt") != null)
                    .interrupted
                else
                    .failed;

                if (is_child_ev) {
                    if (ev_sid) |sid| {
                        const child_st: state_mod.SubagentStatus = if (ok)
                            .completed
                        else if (std.mem.indexOf(u8, err_msg, "interrupt") != null)
                            .interrupted
                        else
                            .failed;
                        var keep_running = false;
                        if (state.findSubagentMut(sid)) |sub| {
                            if (sub.queued_followup_pending) {
                                sub.queued_followup_pending = false;
                                sub.status = .running;
                                keep_running = true;
                            } else if (sub.status.isActive()) {
                                sub.status = child_st;
                            }
                            if (!keep_running and !ok and err_msg.len > 0 and sub.summary.len == 0) {
                                if (l0.dupe(u8, err_msg)) |dup| {
                                    l0.free(sub.summary);
                                    sub.summary = dup;
                                } else |_| {}
                            }
                            state.subagents_gen +%= 1;
                            state.row_cache.invalidate();
                        }
                        if (state.child_view.active and std.mem.eql(u8, state.child_view.sessionId(), sid)) {
                            state.child_view.status = if (keep_running) .running else child_st;
                            try state.child_view.md.finalizeIncompleteTurn(l0, outcome);
                            state.child_view.md.markAttemptBoundary();
                            if (!state.child_view.replaying_pending and state.child_view.refresh_on_completion) {
                                if (state.child_view.loading) {
                                    state.child_view.saw_completion_while_loading = true;
                                } else {
                                    state.child_view.refresh_on_completion = false;
                                    requestChildMessagesReconcile(l0, client, state, sid);
                                }
                            }
                        }
                        if (!keep_running) state.clearSessionInteractions(l0, sid);
                        if (!state.child_view.replaying_pending and state.req_session_children == null) {
                            sendSessionChildrenRpc(client, state);
                        }
                        state.immediate_render_needed = true;
                    }
                    return;
                }

                const finished_id = jsonU64(p, "turn_id") orelse
                    (if (state.md.currentMetrics()) |m| m.server_turn orelse 0 else 0);
                if (finished_id > 0) {
                    state.md.last_done_turn = @max(state.md.last_done_turn, finished_id);
                    state.md.setLastTurnId(finished_id);
                }
                const epoch_matches = (state.active_turn_epoch == null or state.active_turn_epoch.? == state.session_epoch);

                // Capture elapsed time at the event, before draining the final text.
                if (state.md.currentMetrics()) |m| {
                    if (m.started_ms) |start| if (m.outcome == null) {
                        m.elapsed_ms = @intCast(@max(0, state.md.currentMs() - start));
                        if (ok and epoch_matches) _ = readReplySummary(m, p);
                    };
                }
                if (ok and !state.turn_interrupt_requested and state.pacer.smooth and state.pacer.hasPending() and state.md.active_tool_count == 0) {
                    state.pacer.finish = .completed;
                } else {
                    try flushStreamPacer(l0, state);
                    try state.md.finalizeIncompleteTurn(l0, outcome);
                    state.md.markAttemptBoundary();
                }
                state.decode_start_ms = null;
                state.turn_interrupt_requested = false;
                state.deferred_turn_stop = false;
                state.immediate_render_needed = true;
                state.is_running = false;
                state.active_turn_epoch = null;
                state.shimmer_active.store(false, .release);
                state.ticker_active.store(false, .release);
                state.clearSessionInteractions(l0, if (state.root_session_id_len > 0) state.rootSessionId() else null);
                state.chrome.requestNotify(if (ok) .turn_done else .turn_error);
                state.queue_turn_id = 0;
                requestQueue(client, state);
                // Unconfirmed instructions from an interrupted or failed
                // turn are drafts immediately. A late RPC reply must never
                // decide the fate of input submitted after this boundary.
                if (ok and (state.awaiting_turn_start or state.queue_auto_paused)) {
                    state.awaiting_turn_start = false;
                    state.pending_turn_prompt_sha256 = null;
                    if (!state.inject_follow_up) state.req_turn_inject = null;
                    state.steer_draft_pending = state.pending_steers.items.items.len > 0;
                }
                if (!ok) try pauseAfterFailure(l0, state, epoch_matches);
                if (outcome == .failed and epoch_matches) {
                    if (!try captureDurableRetryPrompt(l0, state, p)) {
                        try rememberRetry(l0, state);
                    }
                }
                if (!ok and err_msg.len > 0) {
                    try showTurnFailure(l0, state, err_msg);
                } else if (!ok) {
                    state.setNotice("turn failed");
                } else {
                    state.setFeedback(.routine, "ready");
                }
                sendContextStatsRpc(client, state);
                if (ok and epoch_matches) try continueAfterDone(l0, client, state);
            }
        }
    }
}

fn friendlyErrorLong(lang: theme.Language, raw: []const u8) ?[]const u8 {
    if (@hasDecl(theme, "friendlyError")) {
        if (theme.friendlyError(lang, raw)) |f| {
            if (f.long.len > 0) return f.long;
        }
    }
    return null;
}

/// Formats a transcript `[error]` / `[错误]` row (`owned_transfer` returned slice; string inputs are
/// `borrowed_in_cb`). Keeps `raw` next to `[error]` so narrow 40-col wrapping never strands a bare
/// Zig error identifier on a continuation row without `[error]`.
pub fn formatTranscriptErrorAlloc(
    l0: std.mem.Allocator,
    lang: theme.Language,
    action_opt: ?[]const u8,
    raw: []const u8,
    friendly_long_opt: ?[]const u8,
) ![]u8 {
    if (action_opt) |act| {
        if (friendly_long_opt) |long| {
            if (long.len > 0) return l0.print("\n[error] {s} failed ({s}): {s}\n", .{ act, raw, long });
        }
        return l0.print("\n[error] {s} failed: {s}\n", .{ act, raw });
    }
    if (friendly_long_opt) |long| {
        if (long.len > 0) return lang.print(l0, "\n[error] {s} — {s}\n", "\n[错误] {s} — {s}\n", .{ raw, long });
    }
    return lang.print(l0, "\n[error] {s}\n", "\n[错误] {s}\n", .{raw});
}

/// Reads the optional additive `tool_end` fields (`duration_ms`, `exit_code`, `output_total_lines`,
/// `display.added/removed`). `p` is borrowed_in_cb; nothing is retained.
fn parseToolEndInfo(p: std.json.ObjectMap) md_mod.ToolEndInfo {
    var info: md_mod.ToolEndInfo = .{ .tool_index = jsonU32(p, "tool_index") };
    if (p.get("duration_ms")) |v| if (v == .integer and v.integer >= 0) {
        info.duration_ms = @intCast(v.integer);
    };
    if (p.get("exit_code")) |v| if (v == .integer) {
        info.exit_code = std.math.cast(i32, v.integer);
    };
    if (p.get("output_total_lines")) |v| if (v == .integer and v.integer >= 0) {
        info.output_total_lines = std.math.cast(u32, v.integer);
    };
    if (p.get("display")) |dv| if (dv == .object) {
        if (dv.object.get("added")) |v| if (v == .integer and v.integer >= 0) {
            info.diff_added = std.math.cast(u32, v.integer);
        };
        if (dv.object.get("removed")) |v| if (v == .integer and v.integer >= 0) {
            info.diff_removed = std.math.cast(u32, v.integer);
        };
    };
    return info;
}

/// Replaces the todo list from a `todo_updated` event (`items`: [{text,status}]); malformed entries are skipped.
/// `p` is borrowed for the call (text is copied).
fn applyTodoUpdated(l0: std.mem.Allocator, state: *TuiAppState, p: std.json.ObjectMap) !void {
    const items_v = p.get("items") orelse return;
    if (items_v != .array) return;
    state.chrome.clearTodos(l0);
    for (items_v.array.items) |it| {
        if (it != .object) continue;
        const text_v = it.object.get("text") orelse continue;
        if (text_v != .string) continue;
        const st_s = if (it.object.get("status")) |sv| if (sv == .string) sv.string else "pending" else "pending";
        const clean = try theme.sanitizeTerminalText(l0, text_v.string);
        errdefer l0.free(clean);
        try state.chrome.todos.append(l0, .{ .text = clean, .status = chrome_data.TodoStatus.fromStr(st_s) });
    }
}

test "Wave 2a rpc: P0-03/P0-04 session_busy, epoch queue isolation, done(ok=false) pause & turn finalization" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var client = serve.Client.connectFd(gpa, io, dev_null.handle);
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    // P0-04: enqueue items across epoch 1 & epoch 2; old-epoch item must not auto-send on epoch 2 done
    try state.queue.enqueueWithEpoch(gpa, "stale-epoch-1", .follow_up, 1);
    state.session_epoch = 2;
    try state.queue.enqueueWithEpoch(gpa, "fresh-epoch-2", .follow_up, 2);
    state.is_running = true;
    state.active_turn_epoch = 2;
    try state.md.appendToolStartWithTarget(gpa, "c1", "bash", "ls");
    try state.pacer.enqueueText(gpa, "buffered text");

    // P1-04 & P1-16: done(ok=false) finalizes running tool and pauses auto-dequeue without replacing the draft
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":false,\"error\":\"boom\"}}");
    try std.testing.expect(!state.is_running);
    try std.testing.expect(state.queue_auto_paused);
    try std.testing.expectEqual(@as(usize, 2), state.queue.items.items.len);
    try std.testing.expectEqualStrings("stale-epoch-1", state.queue.items.items[0].text);
    try std.testing.expectEqualStrings("fresh-epoch-2", state.queue.items.items[1].text);
    try std.testing.expectEqualStrings("", state.composer.items);
    state.clearComposerDraft(gpa);
    for (state.md.lines.items) |ln| {
        try std.testing.expect(ln.kind != .tool_running);
    }

    // Resume auto-dequeue with ok=true -> pops only matching epoch 2 item, leaving stale epoch 1 item un-sent
    state.queue_auto_paused = false;
    state.is_running = true;
    state.active_turn_epoch = 2;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");
    try std.testing.expectEqual(@as(usize, 1), state.queue.items.items.len);
    try std.testing.expectEqualStrings("stale-epoch-1", state.queue.items.items[0].text);
    try std.testing.expectEqual(@as(usize, 1), state.historyLen());
    try std.testing.expectEqualStrings("fresh-epoch-2", state.historyAt(0));

    // P0-03: -32011 session_busy surfaces clean notice
    state.req_session_compact = 77;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":77,\"error\":{\"code\":-32011,\"message\":\"turn active\"}}");
    try std.testing.expect(std.mem.indexOf(u8, state.notice(), "busy") != null);
    try std.testing.expectEqual(@as(?u64, null), state.req_session_compact);
}

test "a split reply summary follows its prompt across older transcript pages" {
    const a = std.testing.allocator;
    var current: md_mod.MarkdownStreamState = .{};
    defer current.deinit(a);
    const page = try std.json.parseFromSlice(std.json.Value, a,
        \\[{"role":"assistant","turn_id":7,"content":"reply","turn_summary":{"model":"saved","elapsed_ms":42,"tok_per_sec":31}},
        \\ {"role":"user","turn_id":9,"content":"next"}]
    , .{});
    defer page.deinit();
    try feedTranscriptMessagesIntoMarkdown(a, &current, null, page.value.array.items);
    var middle: md_mod.MarkdownStreamState = .{};
    defer middle.deinit(a);
    try middle.feedText(a, "earlier text\n");
    try current.prependFrom(a, &middle);
    var older: md_mod.MarkdownStreamState = .{};
    defer older.deinit(a);
    try older.appendUserMessageWithTurnId(a, "prompt", 7);
    try current.prependFrom(a, &older);
    const m = current.turn_metrics.items[0];
    try std.testing.expect(m.outcome == .completed and m.receipt_rate == 31 and m.elapsed_ms == 42);
    try std.testing.expectEqualStrings("saved", m.model[0..m.model_len]);
    try std.testing.expect(current.currentMetrics().?.outcome == null and current.leading_summary == null);
}

test "Wave 2a rpc: P1-01 tool_end path_gen, P1-12 has_more+reissue, P1-14 full model rollback, P1-15 modal retry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var client = serve.Client.connectFd(gpa, io, dev_null.handle);
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    // P1-01: write & failed bash tool_end bump path_generation
    const gen0 = state.path_generation;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"name\":\"bash\",\"is_error\":true,\"content\":\"fail\"}}");
    try std.testing.expect(state.path_generation > gen0);
    const gen1 = state.path_generation;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"name\":\"write\",\"is_error\":false,\"content\":\"ok\"}}");
    try std.testing.expect(state.path_generation > gen1);

    // P1-14: Full ModelProviderSnapshot rollback on model/select error + ignore stale older response
    state.setActiveProviderBuf("openai");
    state.setBaseUrlBuf("https://a.example/v1");
    state.has_api_key = true;
    state.setActiveModelBuf("m1");
    state.active_context_window = 128_000;
    state.active_supports_vision = true;
    state.active_supports_reasoning = true;
    state.setEffortIdxByStr("high");
    state.committed_model_snap = state.captureModelProviderSnapshot();

    state.savePrevModelForRollback();
    state.setActiveProviderBuf("anthropic");
    state.setBaseUrlBuf("https://b.example/v1");
    state.has_api_key = false;
    state.setActiveModelBuf("m2");
    state.active_context_window = 64_000;
    state.active_supports_vision = false;
    state.setEffortIdxByStr("low");
    state.req_model_select = 20;
    state.pending_model_req_id = 20;
    // Older superseded id=19 must be ignored
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":19,\"error\":{\"code\":-32602,\"message\":\"stale\"}}");
    try std.testing.expectEqualStrings("m2", state.activeModel());
    // Matching id=20 rolls back full snapshot
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":20,\"error\":{\"code\":-32602,\"message\":\"bad model\"}}");
    try std.testing.expectEqualStrings("m1", state.activeModel());
    try std.testing.expectEqualStrings("openai", state.activeProvider());
    try std.testing.expectEqualStrings("https://a.example/v1", state.activeBaseUrl());
    try std.testing.expect(state.has_api_key);
    try std.testing.expectEqual(@as(usize, 128_000), state.active_context_window);
    try std.testing.expectEqualStrings("high", state.activeEffortStr());

    // P1-12: workspace/files reads has_more and re-issues atLatestQuery on completion
    try state.composer.appendSlice(gpa, "@zig");
    state.cursor = state.composer.items.len;
    state.setAtRequestedQuery("z");
    state.setAtLatestQuery("zig");
    state.req_workspace_files = 31;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":31,\"result\":{\"files\":[\"a.zig\"],\"has_more\":true}}");
    try std.testing.expect(state.workspace_files_capped);
    try std.testing.expect(state.req_workspace_files != null);
    try std.testing.expectEqualStrings("zig", state.atRequestedQuery());

    // P1-15: session_resolved=false keeps approval alive in .failed for retry
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":501,\"tool_name\":\"bash\"}}");
    state.pending_approval.?.submit_state = .submitting;
    state.req_approval_resolve = 41;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":41,\"result\":{\"ok\":false,\"session_resolved\":false}}");
    try std.testing.expect(state.pending_approval != null);
    try std.testing.expectEqual(state_mod.ModalSubmitState.failed, state.pending_approval.?.submit_state);
}

test "new session resets elapsed time only on a matching successful reply" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var client = serve.Client.connectFd(gpa, io, dev_null.handle);
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);
    state.io_opt = io;
    state.session_start_ms = 1;
    state.branch_generation = 3;
    try state.md.feedText(gpa, "existing transcript\n");
    try state.md.flushPending(gpa);
    try state.history.append(gpa, try gpa.dupe(u8, "turn one"));
    state.req_session_new = 81;
    state.switching_session = true;

    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":80,\"result\":{}}");
    try std.testing.expect(state.session_start_ms == 1);
    try std.testing.expect(state.req_session_new == 81);

    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":81,\"error\":{\"code\":-32011,\"message\":\"busy\"}}");
    try std.testing.expect(state.session_start_ms == 1);
    try std.testing.expect(state.req_session_new == null);
    try std.testing.expect(!state.switching_session);
    try std.testing.expectEqual(@as(u32, 3), state.branch_generation);
    try std.testing.expectEqual(@as(usize, 1), state.history.items.len);
    try std.testing.expect(state.md.lines.items.len > 0);

    // No-op ext/reload (changed: false) does not send duplicate ext/list
    state.req_ext_reload = 90;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":90,\"result\":{\"changed\":false}}");
    try std.testing.expect(state.req_ext_list == null);

    // Coalesced overlapping reload preserves changed:true refresh and dispatches follow-up ext/reload
    state.req_ext_reload = 91;
    state.ext_reload_queued = true;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":91,\"result\":{\"changed\":true}}");
    try std.testing.expect(state.req_ext_list != null);
    try std.testing.expect(state.req_config_get != null);
    try std.testing.expect(state.req_provider_get != null);
    state.req_provider_get = null;
    try std.testing.expect(!state.ext_reload_queued);
    try std.testing.expect(state.req_ext_reload != null);
    const followup_reload_id = state.req_ext_reload.?;
    const followup_reply = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"changed\":false}}}}", .{followup_reload_id});
    defer gpa.free(followup_reply);
    try handleRpcEvent(gpa, &state, &client, followup_reply);
    try std.testing.expect(state.req_ext_reload == null);
    try std.testing.expect(state.req_ext_list != null);
    state.req_ext_list = null;
    state.req_config_get = null;

    state.req_session_new = 82;
    state.switching_session = true;
    const before = nowTuiMs(io);
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":82,\"result\":{\"branch_generation\":1}}");
    const after = nowTuiMs(io);
    try std.testing.expect(state.session_start_ms >= before);
    try std.testing.expect(state.session_start_ms <= after);
    try std.testing.expect(state.req_session_new == null);
    try std.testing.expect(!state.switching_session);
    try std.testing.expectEqual(@as(u32, 1), state.branch_generation);
    try std.testing.expectEqual(@as(usize, 0), state.history.items.len);
    try std.testing.expect(state.req_ext_list != null);
    try std.testing.expect(state.req_config_get != null);
    try std.testing.expect(state.req_provider_get != null);
    state.req_ext_list = null;
    state.req_config_get = null;
    state.req_provider_get = null;

    // Interrupted done arriving before session/new success does NOT leak follow-ups into the new session's composer
    state.composer.clearRetainingCapacity();
    state.cursor = 0;
    state.is_running = true;
    state.active_turn_epoch = state.session_epoch;
    state.switching_session = true;
    state.req_session_new = 95;
    try state.queue.enqueueWithEpoch(gpa, "stale follow-up", .follow_up, state.session_epoch);
    try handleRpcEvent(gpa, &state, &client, "{\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":false,\"err_msg\":\"interrupted\"}}");
    try std.testing.expectEqual(@as(usize, 0), state.composer.items.len);
    try std.testing.expectEqual(@as(usize, 1), state.queue.items.items.len);
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":95,\"result\":{\"branch_generation\":0}}");
    try std.testing.expectEqual(@as(usize, 0), state.composer.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.queue.items.items.len);

    // If session/new fails after interrupted done, paused follow-ups remain paused in the queue
    state.is_running = true;
    state.active_turn_epoch = state.session_epoch;
    state.switching_session = true;
    state.req_session_new = 96;
    try state.queue.enqueueWithEpoch(gpa, "recover me", .follow_up, state.session_epoch);
    try handleRpcEvent(gpa, &state, &client, "{\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":false,\"err_msg\":\"interrupted\"}}");
    try std.testing.expectEqual(@as(usize, 0), state.composer.items.len);
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":96,\"error\":{\"code\":-32011,\"message\":\"busy\"}}");
    try std.testing.expect(state.queue_auto_paused);
    try std.testing.expectEqual(@as(usize, 1), state.queue.items.items.len);
    try std.testing.expectEqualStrings("recover me", state.queue.items.items[0].text);
    try std.testing.expectEqual(@as(usize, 0), state.composer.items.len);
    state.queue.clear(gpa);

    // Pass 19: model_spec / active_model_spec hydration + rollback + live top-level effort override + done(ok=true) queue recovery on session/new failure
    var p19_prov_parsed = try std.json.parseFromSlice(std.json.Value, gpa, "{\"id\":\"one\",\"model\":\"b\",\"model_spec\":\"a\",\"supports_reasoning\":true,\"effort\":\"high\"}", .{});
    defer p19_prov_parsed.deinit();
    applyProviderPayload(gpa, &state, p19_prov_parsed.value.object);
    try std.testing.expectEqualStrings("b", state.activeModel());
    try std.testing.expectEqualStrings("a", state.activeModelSpec());

    state.savePrevModelForRollback();
    state.setActiveModelBuf("other");
    state.setActiveModelSpecBuf("other");
    state.rollbackPrevModel();
    try std.testing.expectEqualStrings("b", state.activeModel());
    try std.testing.expectEqualStrings("a", state.activeModelSpec());

    var p19_models_parsed = try std.json.parseFromSlice(std.json.Value, gpa, "{\"active_provider\":\"one\",\"active_model\":\"b\",\"active_model_spec\":\"a\",\"models\":[]}", .{});
    defer p19_models_parsed.deinit();
    try applyModelsPayload(gpa, &state, p19_models_parsed.value.object);
    try std.testing.expectEqualStrings("a", state.activeModelSpec());

    var p19_cfg_parsed = try std.json.parseFromSlice(std.json.Value, gpa, "{\"effort\":\"low\",\"fields\":[{\"key\":\"effort\",\"value\":\"high\"}]}", .{});
    defer p19_cfg_parsed.deinit();
    applyConfigPayload(&state, p19_cfg_parsed.value.object);
    try std.testing.expectEqualStrings("low", state.activeEffortStr());

    state.composer.clearRetainingCapacity();
    state.cursor = 0;
    state.queue_waiting = false;
    state.queue_auto_paused = false;
    state.is_running = true;
    state.active_turn_epoch = state.session_epoch;
    state.switching_session = true;
    state.req_session_new = 97;
    try state.queue.enqueueWithEpoch(gpa, "resume after busy", .follow_up, state.session_epoch);
    try handleRpcEvent(gpa, &state, &client, "{\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");
    try std.testing.expect(!state.is_running);
    try std.testing.expectEqual(@as(usize, 1), state.queue.items.items.len);
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":97,\"error\":{\"code\":-32011,\"message\":\"busy\"}}");
    try std.testing.expect(!state.switching_session);
    try std.testing.expect(state.is_running);
    try std.testing.expect(state.req_turn_send != null);
    try std.testing.expectEqual(@as(usize, 0), state.queue.items.items.len);

    // Pass 20a: syncSelectionToActiveModel matches activeModelSpec ("fast") before wire ID ("m1"), preserving capabilities.
    state.setEffortIdxByStr("high");
    var p20_m_parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"active_provider\":\"one\",\"active_model\":\"m1\",\"active_model_spec\":\"fast\",\"models\":[{\"id\":\"m1\",\"provider_id\":\"one\",\"context_window\":16000,\"supports_reasoning\":false},{\"id\":\"fast\",\"provider_id\":\"one\",\"context_window\":64000,\"supports_reasoning\":true}]}",
        .{},
    );
    defer p20_m_parsed.deinit();
    try applyModelsPayload(gpa, &state, p20_m_parsed.value.object);
    try std.testing.expectEqual(@as(usize, 1), state.selected_model_idx);
    try std.testing.expectEqual(@as(u32, 64000), state.active_context_window);
    try std.testing.expect(state.active_supports_reasoning);
    try std.testing.expectEqualStrings("high", state.activeEffortStr());

    // Pass 20b: failed req_ext_reload clears and dispatches queued reload even when a newer config/model/provider request exists.
    state.req_ext_reload = 10;
    state.ext_reload_queued = true;
    state.req_config_set = 15;
    state.pending_model_req_id = 16;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":10,\"error\":{\"code\":-32011,\"message\":\"plugin lock timeout\"}}");
    try std.testing.expect(!state.ext_reload_queued);
    try std.testing.expect(state.req_ext_reload != null);
    try std.testing.expect(state.req_ext_reload.? != 10);
    state.req_ext_reload = null;
    state.req_config_set = null;
    state.pending_model_req_id = null;

    // Pass 20c: PluginLockTimeout on session/new preserves server lock-contention message instead of "turn in progress".
    state.req_session_new = 98;
    state.switching_session = true;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":98,\"error\":{\"code\":-32011,\"message\":\"plugin state is locked by another operation; retry shortly\"}}");
    try std.testing.expect(!state.switching_session);
    try std.testing.expect(std.mem.indexOf(u8, state.notice(), "plugin state is locked") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.notice(), "turn in progress") == null);

    // Pass 21: adjacentModel cycles spec-first ("fast" -> "m1") instead of repeating "fast" and skipping "m1".
    var p21_m_parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"active_provider\":\"one\",\"active_model\":\"m1\",\"active_model_spec\":\"fast\",\"models\":[{\"id\":\"fast\",\"provider_id\":\"one\",\"context_window\":64000,\"supports_reasoning\":true},{\"id\":\"m1\",\"provider_id\":\"one\",\"context_window\":16000,\"supports_reasoning\":true}]}",
        .{},
    );
    defer p21_m_parsed.deinit();
    try applyModelsPayload(gpa, &state, p21_m_parsed.value.object);
    try std.testing.expectEqual(@as(usize, 0), state.selected_model_idx);
    try std.testing.expectEqual(@as(?usize, 1), state.adjacentModel(false));
    try std.testing.expectEqual(@as(?usize, 1), state.adjacentModel(true));

    // Pass 23: rememberModel records activeModelSpec() ("@discovered:shared") instead of bare wire activeModel().
    state.req_model_select = 77;
    state.switching_model = true;
    try handleRpcEvent(
        gpa,
        &state,
        &client,
        "{\"jsonrpc\":\"2.0\",\"id\":77,\"result\":{\"id\":\"one\",\"model\":\"shared\",\"model_spec\":\"@discovered:shared\",\"effort\":\"high\"}}",
    );
    try std.testing.expect(!state.switching_model);
    try std.testing.expectEqualStrings("@discovered:shared", state.activeModelSpec());
    try std.testing.expect(state.model_picker.recent.items.len > 0);
    try std.testing.expectEqualStrings("one/@discovered:shared", state.model_picker.recent.items[0]);

    // Pass 24: spec-first active indicators keep configured alias `fast -> m1` active instead of wire `m1`,
    // and fall back to wire `m1` only when no row matches `activeModelSpec()`.
    var p24_m_parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"active_provider\":\"one\",\"active_model\":\"m1\",\"active_model_spec\":\"fast\",\"models\":[{\"id\":\"fast\",\"provider_id\":\"one\",\"context_window\":64000,\"supports_reasoning\":true},{\"id\":\"m1\",\"provider_id\":\"one\",\"context_window\":16000,\"supports_reasoning\":true}]}",
        .{},
    );
    defer p24_m_parsed.deinit();
    try applyModelsPayload(gpa, &state, p24_m_parsed.value.object);
    try std.testing.expect(state.isModelItemActive("one", "fast", true));
    try std.testing.expect(!state.isModelItemActive("one", "m1", true));

    var arg_arena = std.heap.ArenaAllocator.init(gpa);
    defer arg_arena.deinit();
    const slash_items = try state_mod.collectSlashArgOptions(arg_arena.allocator(), &state, .{
        .cmd_id = .model,
        .cmd_name = "model",
        .query = "",
    });
    var fast_active = false;
    var wire_active = true;
    for (slash_items) |it| {
        if (std.mem.eql(u8, it.label, "fast")) fast_active = it.is_active;
        if (std.mem.eql(u8, it.label, "m1")) wire_active = it.is_active;
    }
    try std.testing.expect(fast_active);
    try std.testing.expect(!wire_active);

    state.setActiveModelSpecBuf("missing-alias");
    try std.testing.expect(!state.isModelItemActive("one", "fast", true));
    try std.testing.expect(state.isModelItemActive("one", "m1", true));

    // Pass 26: classic picker applyModelIdx preserves 140-byte @discovered:~L:... IDs without 128-byte truncation.
    var long_buf: [140]u8 = undefined;
    const lpfx = "@discovered:~L:";
    @memcpy(long_buf[0..lpfx.len], lpfx);
    @memset(long_buf[lpfx.len..], 'x');
    const long_json = try gpa.print(
        "{{\"active_provider\":\"one\",\"active_model\":\"m1\",\"active_model_spec\":\"fast\",\"models\":[{{\"id\":\"{s}\",\"provider_id\":\"one\",\"context_window\":32000,\"supports_reasoning\":false}}]}}",
        .{long_buf[0..]},
    );
    defer gpa.free(long_json);
    var p26_m_parsed = try std.json.parseFromSlice(std.json.Value, gpa, long_json, .{});
    defer p26_m_parsed.deinit();
    try applyModelsPayload(gpa, &state, p26_m_parsed.value.object);
    try applyModelIdx(gpa, &client, &state, 0);
    try std.testing.expectEqual(@as(usize, 140), state.activeModel().len);
    try std.testing.expectEqualStrings(long_buf[0..], state.activeModel());
    try std.testing.expectEqualStrings(long_buf[0..], state.activeModelSpec());
    state.req_model_select = null;
    state.pending_model_req_id = null;
    state.switching_model = false;

    // Pass 29: session/new with needs_model_refresh:true dispatches req_models_refresh ahead of req_provider_get.
    state.switching_session = true;
    state.req_session_new = 99;
    state.req_models_refresh = null;
    state.req_provider_get = null;
    state.provider_setup = .configured;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"session_ready\":true,\"branch_generation\":0,\"needs_model_refresh\":true}}");
    try std.testing.expect(state.req_models_refresh != null);
    try std.testing.expect(state.req_provider_get != null);
    try std.testing.expect(state.req_models_refresh.? < state.req_provider_get.?);
    state.req_models_refresh = null;
    state.req_ext_list = null;
    state.req_config_get = null;
    state.req_provider_get = null;

    // Pass 30: fallback active matching requires matching wire api_model_id, and failed verified select refreshes models & provider.
    state.setActiveProviderBuf("one");
    state.setActiveModelBuf("shared");
    state.setActiveModelSpecBuf("@discovered:shared");
    var p30_m_parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"active_provider\":\"one\",\"active_model\":\"shared\",\"active_model_spec\":\"@discovered:shared\",\"models\":[{\"id\":\"shared\",\"api_model_id\":\"shared-wire\",\"provider_id\":\"one\",\"context_window\":64000,\"supports_reasoning\":true}]}",
        .{},
    );
    defer p30_m_parsed.deinit();
    try applyModelsPayload(gpa, &state, p30_m_parsed.value.object);
    try std.testing.expect(!state.isModelItemActive("one", "shared", true));
    try std.testing.expectEqual(@as(?usize, 0), state.adjacentModel(false));

    state.switching_model = true;
    state.req_model_select = 101;
    state.req_models_list = null;
    state.req_provider_get = null;
    try handleRpcEvent(gpa, &state, &client, "{\"jsonrpc\":\"2.0\",\"id\":101,\"error\":{\"code\":-32602,\"message\":\"ModelNotFound\"}}");
    try std.testing.expect(!state.switching_model);
    try std.testing.expect(state.req_models_list != null);
    try std.testing.expect(state.req_provider_get != null);
    state.req_models_list = null;
    state.req_provider_get = null;
}
