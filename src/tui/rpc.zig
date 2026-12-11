//! tui/rpc.zig — Outbound JSON-RPC requests and inbound event/payload hydration.

const std = @import("std");
const serve = @import("../serve.zig");
const theme = @import("theme.zig");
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
const PendingApproval = state_mod.PendingApproval;
const PendingQuestion = state_mod.PendingQuestion;
const CONFIG_SOURCE_LITERALS = state_mod.CONFIG_SOURCE_LITERALS;
const setFieldOptionByStr = state_mod.setFieldOptionByStr;
const syncViewSubModes = state_mod.syncViewSubModes;
const syncLocalStateFromPanelField = state_mod.syncLocalStateFromPanelField;
const parseCanonicalPermStr = state_mod.parseCanonicalPermStr;
const flushStreamPacer = state_mod.flushStreamPacer;
const updateLiveStreamTps = state_mod.updateLiveStreamTps;

pub fn sendSessionsListRpc(client: *serve.Client, state: *TuiAppState) void {
    state.req_sessions_list = client.request("session/list", "{}") catch null;
}

pub fn sendSessionResumeRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, session_id: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.writeAll("{\"session_id\":");
    try std.json.Stringify.encodeJsonString(session_id, .{}, &w.writer);
    try w.writer.writeByte('}');
    state.req_session_resume = client.request("session/resume", w.written()) catch null;
}

pub fn sendSessionTurnsRpc(client: *serve.Client, state: *TuiAppState) void {
    state.req_session_turns = client.request("session/turns", "{}") catch null;
}

pub fn sendSessionRewindRpc(
    l0: std.mem.Allocator,
    client: *serve.Client,
    state: *TuiAppState,
    turn_idx: u32,
    restore_files: bool,
) !void {
    const body = try l0.print("{{\"turn_idx\":{d},\"restore_files\":{}}}", .{ turn_idx, restore_files });
    defer l0.free(body);
    state.req_session_rewind = client.request("session/rewind", body) catch null;
}

pub fn sendPromptRpc(l0: std.mem.Allocator, client: *serve.Client, prompt: []const u8, state: *TuiAppState) !void {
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

pub fn sendModelSelectRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, model_id: []const u8, effort_opt: ?[]const u8) !void {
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
    try w.writer.writeByte('}');
    state.req_approval_resolve = client.request("approval/resolve", w.written()) catch null;
    state.pending_approval = null;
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
    try w.writer.print(",\"cancelled\":{}}}", .{cancelled});
    state.req_question_respond = client.request("question/respond", w.written()) catch null;
    if (state.pending_question) |*pq| {
        pq.deinit(l0);
        state.pending_question = null;
    }
}

pub fn sendJobsListRpc(client: *serve.Client, state: *TuiAppState) void {
    state.req_jobs_list = client.request("jobs/list", "{}") catch null;
}

pub fn sendJobsKillRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, job_id: u64) !void {
    const body = try l0.print("{{\"job_id\":{d}}}", .{job_id});
    defer l0.free(body);
    state.req_jobs_kill = client.request("jobs/kill", body) catch null;
}

pub fn sendProviderSetRpc(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, base_url: []const u8, api_key: ?[]const u8) !void {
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

pub fn stepConfigField(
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

pub fn applyProviderPayload(state: *TuiAppState, obj: std.json.ObjectMap) void {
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

pub fn applyConfigPayload(state: *TuiAppState, obj: std.json.ObjectMap) void {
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
                        if (parseCanonicalPermStr(vv.string)) |norm| setFieldOptionByStr(cf, norm);
                    } else {
                        setFieldOptionByStr(cf, vv.string);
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
    if (obj.get("tui_theme")) |v| if (v == .string) {
        setFieldOptionByStr(state.panel.fieldPtr(.theme), v.string);
        syncLocalStateFromPanelField(state, .theme);
    };
    if (obj.get("tui_view")) |v| if (v == .string) {
        setFieldOptionByStr(state.panel.fieldPtr(.view), v.string);
        syncLocalStateFromPanelField(state, .view);
    };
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
        if (parseCanonicalPermStr(v.string)) |norm| {
            setFieldOptionByStr(state.panel.fieldPtr(.permission_mode), norm);
        }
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

pub fn applyModelsPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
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

pub fn applyExtListPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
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

pub fn applyWorkspaceFilesPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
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

pub fn applySessionsListPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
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

pub fn hydrateTranscriptMessages(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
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
    state.row_cache.invalidate();
}

pub fn applySessionResumePayload(l0: std.mem.Allocator, state: *TuiAppState, client: *serve.Client, obj: std.json.ObjectMap) !void {
    try hydrateTranscriptMessages(l0, state, obj);
    state.clearRewindTurns(l0);
    state.rewind_vp = .{};
    state.rewind_panel_open = false;
    state.rewind_step = .pick_turn;
    state.rewind_restore_files = false;
    state.setNotice("session resumed");
    sendSessionsListRpc(client, state);
}

pub fn applySessionTurnsPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    state.clearRewindTurns(l0);
    const arr_val = obj.get("turns") orelse {
        state.rewind_vp = .{};
        return;
    };
    if (arr_val != .array) {
        state.rewind_vp = .{};
        return;
    }
    for (arr_val.array.items) |item| {
        if (item != .object) continue;
        const to = item.object;
        const turn_idx: u32 = if (to.get("turn_idx")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
        const prompt = if (to.get("prompt")) |v| if (v == .string) v.string else "" else "";
        const edited: usize = if (to.get("edited_files_after")) |v| if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0 else 0;
        const dup_prompt = try l0.dupe(u8, prompt);
        errdefer l0.free(dup_prompt);
        try state.rewind_turns.append(l0, .{
            .turn_idx = turn_idx,
            .prompt = dup_prompt,
            .edited_files_after = edited,
        });
    }
    const n = state.rewind_turns.items.len;
    state.rewind_vp.total_items = n;
    state.rewind_vp.scroll_offset = 0;
    if (n >= 2) {
        var max_turn: u32 = 0;
        for (state.rewind_turns.items) |t| {
            if (t.turn_idx > max_turn) max_turn = t.turn_idx;
        }
        var best_idx: ?usize = null;
        for (state.rewind_turns.items, 0..) |t, idx| {
            if (t.turn_idx < max_turn) best_idx = idx;
        }
        state.rewind_vp.selected = best_idx orelse (n - 1);
    } else {
        state.rewind_vp.selected = 0;
    }
    state.rewind_vp.ensureVisible(Layout.slash_popup_max_rows);
}

pub fn applySessionRewindPayload(l0: std.mem.Allocator, state: *TuiAppState, obj: std.json.ObjectMap) !void {
    try hydrateTranscriptMessages(l0, state, obj);
    state.rewind_panel_open = false;
    state.rewind_step = .pick_turn;
    state.rewind_restore_files = false;
    state.panel.open = false;
    state.slash_popup_dismissed = false;
    state.slash_arg_dismissed = false;
    state.at_popup_dismissed = false;

    if (obj.get("rewound_prompt")) |rp| if (rp == .string and rp.string.len > 0) {
        state.composer.clearRetainingCapacity();
        try state.composer.appendSlice(l0, rp.string);
        state.cursor = state.composer.items.len;
        state.history_idx = null;
    };

    const turn_idx: u64 = if (obj.get("turn_idx")) |tv| if (tv == .integer and tv.integer >= 0) @intCast(tv.integer) else 0 else 0;
    const restored_count: u64 = if (obj.get("restored_count")) |rv| if (rv == .integer and rv.integer >= 0) @intCast(rv.integer) else 0 else 0;
    var nbuf: [96]u8 = undefined;
    var nw: std.Io.Writer = .fixed(&nbuf);
    if (restored_count > 0) {
        nw.print("rewound to turn {d} + restored {d} file(s)", .{ turn_idx, restored_count }) catch {};
    } else {
        nw.print("rewound to turn {d} (gen {d})", .{ turn_idx, state.branch_generation }) catch {};
    }
    state.setNotice(nbuf[0..nw.end]);
}

pub fn handleRpcEvent(l0: std.mem.Allocator, state: *TuiAppState, client: *serve.Client, raw_json: []const u8) !void {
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
                    } else if (state.req_session_turns != null and resp_id == state.req_session_turns.?) {
                        state.req_session_turns = null;
                        state.rewind_panel_open = false;
                        state.setNotice(msg);
                    } else if (state.req_session_rewind != null and resp_id == state.req_session_rewind.?) {
                        state.req_session_rewind = null;
                        state.rewind_panel_open = false;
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
                    } else if (state.req_session_turns != null and resp_id == state.req_session_turns.?) {
                        state.req_session_turns = null;
                        try applySessionTurnsPayload(l0, state, robj);
                    } else if (state.req_session_rewind != null and resp_id == state.req_session_rewind.?) {
                        state.req_session_rewind = null;
                        try applySessionRewindPayload(l0, state, robj);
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
