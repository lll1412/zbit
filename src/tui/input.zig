//! tui/input.zig — Keyboard, mouse, slash-command, and composer interaction handlers.

const std = @import("std");
const vaxis = @import("vaxis");
const serve = @import("../serve.zig");
const theme = @import("theme.zig");
const md_mod = @import("markdown.zig");
const comp = @import("composer.zig");
const state_mod = @import("state.zig");
const rpc = @import("rpc.zig");
const layout_mod = @import("layout.zig");

const ViewMode = theme.ViewMode;
const resolveTheme = theme.resolveTheme;
const Layout = theme.Layout;
const isPrintableUnicodeScalar = theme.isPrintableUnicodeScalar;
const isAllowedInlineByte = theme.isAllowedInlineByte;
const isWhitespace = theme.isWhitespace;
const prevUtf8Boundary = theme.prevUtf8Boundary;
const nextUtf8Boundary = theme.nextUtf8Boundary;
const SlashCommandId = comp.SlashCommandId;
const SlashCommandSpec = comp.SlashCommandSpec;
const BUILTIN_SLASH_COMMANDS = comp.BUILTIN_SLASH_COMMANDS;
const ParsedSlashCommand = comp.ParsedSlashCommand;
const resolveSlashCommand = comp.resolveSlashCommand;
const unknownSlashCommandName = comp.unknownSlashCommandName;
const filterSlashCommands = comp.filterSlashCommands;
const deleteComposerAtCursor = comp.deleteComposerAtCursor;
const findActiveAtQuery = comp.findActiveAtQuery;
const filterAtCandidates = comp.filterAtCandidates;
const applyAtCandidate = comp.applyAtCandidate;
const DataPanelTab = comp.DataPanelTab;
const ConfigFieldId = comp.ConfigFieldId;
const findActiveSlashArgContext = comp.findActiveSlashArgContext;
const slashCmdHasArgPicker = comp.slashCmdHasArgPicker;
const currentLineBounds = comp.currentLineBounds;
const moveCursorVertical = comp.moveCursorVertical;
const TuiAppState = state_mod.TuiAppState;
const setFieldOptionByStr = state_mod.setFieldOptionByStr;
const syncViewSubModes = state_mod.syncViewSubModes;
const syncLocalStateFromPanelField = state_mod.syncLocalStateFromPanelField;
const parseCanonicalPermStr = state_mod.parseCanonicalPermStr;
const isSlashPopupOpen = state_mod.isSlashPopupOpen;
const isSlashArgPopupOpen = state_mod.isSlashArgPopupOpen;
const isAtPopupOpen = state_mod.isAtPopupOpen;
const filterCustomCommandIndices = state_mod.filterCustomCommandIndices;
const collectSlashArgOptions = state_mod.collectSlashArgOptions;
const insertSanitizedText = state_mod.insertSanitizedText;
const openUriWithSystemDefault = state_mod.openUriWithSystemDefault;
const hitForMousePos = state_mod.hitForMousePos;
const sendSessionsListRpc = rpc.sendSessionsListRpc;
const sendContextStatsRpc = rpc.sendContextStatsRpc;
const sendWorkspaceFilesRpc = rpc.sendWorkspaceFilesRpc;
const sendConfigExplainRpc = rpc.sendConfigExplainRpc;
const sendSessionResumeRpc = rpc.sendSessionResumeRpc;
const sendSessionTurnsRpc = rpc.sendSessionTurnsRpc;
const sendSessionRewindRpc = rpc.sendSessionRewindRpc;
const sendSessionRestoreBranchRpc = rpc.sendSessionRestoreBranchRpc;
const sendPromptRpc = rpc.sendPromptRpc;
const sendTurnInjectRpc = rpc.sendTurnInjectRpc;
const sendOutcomeReconcileRpc = rpc.sendOutcomeReconcileRpc;
const sendConfigSetRpc = rpc.sendConfigSetRpc;
const sendModelSelectRpc = rpc.sendModelSelectRpc;
const sendApprovalResolveRpc = rpc.sendApprovalResolveRpc;
const sendQuestionRespondRpc = rpc.sendQuestionRespondRpc;
const sendJobsListRpc = rpc.sendJobsListRpc;
const sendJobsKillRpc = rpc.sendJobsKillRpc;
const sendProviderSetRpc = rpc.sendProviderSetRpc;
const sendProviderSelectRpc = rpc.sendProviderSelectRpc;
const stepConfigField = rpc.stepConfigField;

pub fn handleMouseEvent(l0: std.mem.Allocator, vx: *vaxis.Vaxis, state: *TuiAppState, mouse: vaxis.Mouse) !void {
    if (mouse.type == .motion) {
        const hover = if (hitForMousePos(state, mouse.row, mouse.col)) |hit|
            (hit.linkAt(@intCast(mouse.col)) != null or hit.fold_key != null)
        else
            false;
        if (hover != state.hover_pointer) {
            state.hover_pointer = hover;
            vx.setMouseShape(if (hover) .pointer else .default);
            state.immediate_render_needed = true;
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
                        state.immediate_render_needed = true;
                        return;
                    }
                }
                if (hit.fold_key) |fk| {
                    try state.toggleFoldOverride(l0, fk, hit.fold_is_folded);
                    state.immediate_render_needed = true;
                    return;
                }
                if (hit.linkAt(ucol)) |uri| {
                    if (mouse.mods.alt) {
                        openUriWithSystemDefault(l0, state, uri);
                        state.immediate_render_needed = true;
                    }
                }
            }
        },
        .wheel_up => {
            if (state.rewind_panel_open) {
                if (state.rewind_step == .pick_turn) {
                    const prev_sel = state.rewind_vp.selected;
                    const prev_off = state.rewind_vp.scroll_offset;
                    state.rewind_vp.total_items = state.rewind_turns.items.len;
                    state.rewind_vp.moveUp(Layout.slash_popup_max_rows);
                    if (state.rewind_vp.selected != prev_sel or state.rewind_vp.scroll_offset != prev_off) {
                        state.immediate_render_needed = true;
                    }
                } else if (state.rewind_restore_files) {
                    state.rewind_restore_files = false;
                    state.immediate_render_needed = true;
                }
                return;
            }
            if (state.panel.open) {
                if (state.panel.tab == .config) {
                    const prev = state.panel.config_vp;
                    state.panel.config_vp.moveUp(state.panel.bodyRows());
                    if (!std.meta.eql(prev, state.panel.config_vp)) state.immediate_render_needed = true;
                } else if (state.panel.tab == .jobs) {
                    const prev = state.panel.jobs_vp;
                    state.panel.jobs_vp.moveUp(state.panel.bodyRows());
                    if (!std.meta.eql(prev, state.panel.jobs_vp)) state.immediate_render_needed = true;
                } else if (state.panel.tab == .timeline) {
                    const prev = state.panel.timeline_vp;
                    state.panel.timeline_vp.total_items = if (state.panel.timeline_advanced_open) 11 else 7;
                    state.panel.timeline_vp.moveUp(state.panel.bodyRows());
                    if (!std.meta.eql(prev, state.panel.timeline_vp)) state.immediate_render_needed = true;
                } else if (state.panel.tab.isReadOnly()) {
                    const prev = state.panel.readonly_vp;
                    state.panel.readonly_vp.scrollBy(-Layout.mouse_scroll_step, state.panel.bodyRows());
                    if (!std.meta.eql(prev, state.panel.readonly_vp)) state.immediate_render_needed = true;
                }
                return;
            }
            const prev_auto = state.auto_scroll;
            const prev_off = state.timeline_vp.scroll_offset;
            state.auto_scroll = false;
            state.timeline_vp.scrollBy(-Layout.mouse_scroll_step, state.last_body_rows);
            if (state.auto_scroll != prev_auto or state.timeline_vp.scroll_offset != prev_off) {
                state.immediate_render_needed = true;
            }
        },
        .wheel_down => {
            if (state.rewind_panel_open) {
                if (state.rewind_step == .pick_turn) {
                    const prev_sel = state.rewind_vp.selected;
                    const prev_off = state.rewind_vp.scroll_offset;
                    state.rewind_vp.total_items = state.rewind_turns.items.len;
                    state.rewind_vp.moveDown(Layout.slash_popup_max_rows);
                    if (state.rewind_vp.selected != prev_sel or state.rewind_vp.scroll_offset != prev_off) {
                        state.immediate_render_needed = true;
                    }
                } else if (!state.rewind_restore_files) {
                    state.rewind_restore_files = true;
                    state.immediate_render_needed = true;
                }
                return;
            }
            if (state.panel.open) {
                if (state.panel.tab == .config) {
                    const prev = state.panel.config_vp;
                    state.panel.config_vp.moveDown(state.panel.bodyRows());
                    if (!std.meta.eql(prev, state.panel.config_vp)) state.immediate_render_needed = true;
                } else if (state.panel.tab == .jobs) {
                    const prev = state.panel.jobs_vp;
                    state.panel.jobs_vp.moveDown(state.panel.bodyRows());
                    if (!std.meta.eql(prev, state.panel.jobs_vp)) state.immediate_render_needed = true;
                } else if (state.panel.tab == .timeline) {
                    const prev = state.panel.timeline_vp;
                    state.panel.timeline_vp.total_items = if (state.panel.timeline_advanced_open) 11 else 7;
                    state.panel.timeline_vp.moveDown(state.panel.bodyRows());
                    if (!std.meta.eql(prev, state.panel.timeline_vp)) state.immediate_render_needed = true;
                } else if (state.panel.tab.isReadOnly()) {
                    const prev = state.panel.readonly_vp;
                    state.panel.readonly_vp.scrollBy(Layout.mouse_scroll_step, state.panel.bodyRows());
                    if (!std.meta.eql(prev, state.panel.readonly_vp)) state.immediate_render_needed = true;
                }
                return;
            }
            const prev_auto = state.auto_scroll;
            const prev_off = state.timeline_vp.scroll_offset;
            state.timeline_vp.scrollBy(Layout.mouse_scroll_step, state.last_body_rows);
            if (state.timeline_vp.total_items <= state.last_body_rows or
                state.timeline_vp.scroll_offset + state.last_body_rows >= state.timeline_vp.total_items)
            {
                state.auto_scroll = true;
            }
            if (state.auto_scroll != prev_auto or state.timeline_vp.scroll_offset != prev_off) {
                state.immediate_render_needed = true;
            }
        },
        else => {},
    }
}

pub fn handleKeyPress(
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    tty_w: *std.Io.Writer,
    client: *serve.Client,
    state: *TuiAppState,
    key: vaxis.Key,
) !void {
    try handleKeyPressInner(l0, vx, tty_w, client, state, key);
    syncSlashArgLivePreview(l0, state);
}

fn handleKeyPressInner(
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
    if (state.ctrl_c_armed) {
        state.ctrl_c_armed = false;
        state.clearNoticeIf("Press Ctrl+C again to quit");
    }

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

        if (handleApprovalPreviewKey(state, ap.approval_id, key)) return;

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

    // Priority modal capture 3: bottom-docked Rewind panel
    if (state.rewind_panel_open) {
        if (state.rewind_step == .pick_turn) {
            if (key.matches(vaxis.Key.escape, .{}) or (key.matches('q', .{}) and !key.mods.ctrl and !key.mods.alt)) {
                state.rewind_panel_open = false;
                state.rewind_step = .pick_turn;
                state.rewind_restore_files = false;
                state.setNotice("rewind cancelled");
                return;
            }
            state.rewind_vp.total_items = state.rewind_turns.items.len;
            if (key.matches(vaxis.Key.up, .{}) or (key.matches('k', .{}) and !key.mods.ctrl and !key.mods.alt)) {
                state.rewind_vp.moveUpWrap(Layout.slash_popup_max_rows);
                return;
            }
            if (key.matches(vaxis.Key.down, .{}) or (key.matches('j', .{}) and !key.mods.ctrl and !key.mods.alt)) {
                state.rewind_vp.moveDownWrap(Layout.slash_popup_max_rows);
                return;
            }
            if (key.matches(vaxis.Key.enter, .{})) {
                if (state.rewind_turns.items.len == 0) {
                    if (state.req_session_turns != null) return;
                    state.rewind_panel_open = false;
                    return;
                }
                const sel = @min(state.rewind_vp.selected, state.rewind_turns.items.len - 1);
                const target = state.rewind_turns.items[sel];
                if (target.kind == .restore_branch) {
                    try sendSessionRestoreBranchRpc(l0, client, state, target.restore_seq);
                    state.rewind_panel_open = false;
                    state.rewind_step = .pick_turn;
                    state.setNotice("restoring branch...");
                    return;
                }
                var max_active_turn: u32 = 0;
                var active_turn_count: usize = 0;
                for (state.rewind_turns.items) |it| {
                    if (it.kind == .turn and it.turn_idx > 0) {
                        active_turn_count += 1;
                        if (it.turn_idx > max_active_turn) max_active_turn = it.turn_idx;
                    }
                }
                if (target.edited_files_after == 0 and (active_turn_count == 0 or target.turn_idx >= max_active_turn)) {
                    state.setNotice("already at latest turn (nothing to rewind)");
                    return;
                }
                if (target.edited_files_after > 0) {
                    state.rewind_step = .pick_mode;
                    state.rewind_restore_files = false;
                } else if (target.turn_idx == 0 and active_turn_count > 0) {
                    state.rewind_step = .confirm_clear_all;
                } else {
                    try sendSessionRewindRpc(l0, client, state, target.turn_idx, false);
                    state.rewind_panel_open = false;
                    state.rewind_step = .pick_turn;
                    state.setNotice("rewinding...");
                }
                return;
            }
            return;
        }

        if (state.rewind_step == .confirm_clear_all) {
            if (key.matches(vaxis.Key.escape, .{}) or
                (!key.mods.ctrl and !key.mods.alt and (key.matches('n', .{}) or key.matches('q', .{}))))
            {
                state.rewind_step = .pick_turn;
                return;
            }
            if (key.matches(vaxis.Key.enter, .{}) or
                (!key.mods.ctrl and !key.mods.alt and key.matches('y', .{})))
            {
                try sendSessionRewindRpc(l0, client, state, 0, false);
                state.rewind_panel_open = false;
                state.rewind_step = .pick_turn;
                state.rewind_restore_files = false;
                state.setNotice("rewinding...");
                return;
            }
            return;
        }

        // pick_mode: choose between Conversation only vs Conversation + restore files (N)
        if (key.matches(vaxis.Key.escape, .{})) {
            state.rewind_step = .pick_turn;
            return;
        }
        if (key.matches(vaxis.Key.up, .{}) or
            key.matches(vaxis.Key.down, .{}) or
            key.matches(vaxis.Key.left, .{}) or
            key.matches(vaxis.Key.right, .{}) or
            (!key.mods.ctrl and !key.mods.alt and (key.matches('k', .{}) or key.matches('j', .{}) or key.matches('h', .{}) or key.matches('l', .{}))))
        {
            state.rewind_restore_files = !state.rewind_restore_files;
            return;
        }
        if (!key.mods.ctrl and !key.mods.alt and (key.matches('1', .{}) or key.matches('2', .{}))) {
            const restore = key.matches('2', .{});
            if (state.rewind_turns.items.len > 0) {
                const sel = @min(state.rewind_vp.selected, state.rewind_turns.items.len - 1);
                const target = state.rewind_turns.items[sel];
                try sendSessionRewindRpc(l0, client, state, target.turn_idx, restore);
            }
            state.rewind_panel_open = false;
            state.rewind_step = .pick_turn;
            state.rewind_restore_files = false;
            state.setNotice("rewinding...");
            return;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            if (state.rewind_turns.items.len > 0) {
                const sel = @min(state.rewind_vp.selected, state.rewind_turns.items.len - 1);
                const target = state.rewind_turns.items[sel];
                try sendSessionRewindRpc(l0, client, state, target.turn_idx, state.rewind_restore_files);
            }
            state.rewind_panel_open = false;
            state.rewind_step = .pick_turn;
            state.rewind_restore_files = false;
            state.setNotice("rewinding...");
            return;
        }
        return;
    }

    // Ctrl+P: toggle Command Data Panel (revert any active live preview)
    if (key.matches('p', .{ .ctrl = true })) {
        if (state.panel.open) {
            state.revertAllPreviews();
            state.cfg_picker = null;
            state.panel.open = false;
            state.flushTimelinePrefsToDisk(l0);
        } else {
            state.revertSlashArgPreviews();
            state.panel.openTab(.config);
        }
        return;
    }

    // Ctrl+B: toggle wide-screen right sidebar
    if (key.matches('b', .{ .ctrl = true })) {
        state.chrome.sidebar_hidden = !state.chrome.sidebar_hidden;
        state.setNotice(if (state.chrome.sidebar_hidden) "sidebar: hidden" else "sidebar: shown");
        return;
    }

    // Ctrl+G: edit the draft in $VISUAL / $EDITOR (tui.zig suspends the terminal after dispatch)
    if (key.matches('g', .{ .ctrl = true })) {
        state.editor_requested = true;
        return;
    }

    // Ctrl+L: force redraw
    if (key.matches('l', .{ .ctrl = true })) {
        vx.queueRefresh();
        return;
    }

    // Ctrl+O: toggle the latest Activity group; Alt+Up/Down/Enter/Space/Esc: block-focus mode
    if (try handleTranscriptFocusKey(l0, state, key)) return;

    // Ctrl+T: cycle local turn fold mode (auto -> all -> off)
    if (key.matches('t', .{ .ctrl = true })) {
        const next_tf = state.effectiveTurnFold().next();
        state.turn_fold_override = next_tf;
        state.clearFoldOverrides();
        const tf_str = @tagName(next_tf);
        var nbuf: [32]u8 = undefined;
        var nw: std.Io.Writer = .fixed(&nbuf);
        nw.print("turns: {s}", .{tf_str}) catch {};
        state.setNotice(nbuf[0..nw.end]);
        return;
    }

    // Ctrl+Y: OSC 52 copy latest assistant reply
    if (key.matches('y', .{ .ctrl = true })) {
        if (try collectLatestAssistantReplyAlloc(l0, &state.md)) |copied_txt| {
            defer l0.free(copied_txt);
            vx.copyToSystemClipboard(tty_w, copied_txt, l0) catch {};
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
        try sendModelSelectRpc(l0, client, state, state.activeProvider(), state.activeModel(), effort_field.value());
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

        if (state.cfg_picker != null) {
            try handleConfigPickerKey(l0, client, state, key);
            return;
        }
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
            state.panel.open = false;
            state.flushTimelinePrefsToDisk(l0);
            return;
        }
        if (key.matches(vaxis.Key.tab, .{ .shift = true })) {
            state.panel.prevTab();
            if (state.panel.tab != .timeline) state.flushTimelinePrefsToDisk(l0);
            if (state.panel.tab == .jobs) sendJobsListRpc(client, state);
            if (state.panel.tab == .context) sendContextStatsRpc(client, state);
            return;
        }
        if (key.matches(vaxis.Key.tab, .{})) {
            state.panel.nextTab();
            if (state.panel.tab != .timeline) state.flushTimelinePrefsToDisk(l0);
            if (state.panel.tab == .jobs) sendJobsListRpc(client, state);
            if (state.panel.tab == .context) sendContextStatsRpc(client, state);
            return;
        }
        if (key.codepoint >= '1' and key.codepoint <= '6' and !key.mods.ctrl and !key.mods.alt) {
            const idx: u8 = @intCast(key.codepoint - '1');
            state.panel.openTab(@fromBackingInt(@intCast(idx)));
            if (state.panel.tab != .timeline) state.flushTimelinePrefsToDisk(l0);
            if (state.panel.tab == .jobs) sendJobsListRpc(client, state);
            if (state.panel.tab == .context) sendContextStatsRpc(client, state);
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
                    } else if (comp.configFieldUsesPicker(fid) or fid == .theme or fid == .view) {
                        openConfigPicker(state, fid);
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
                if (comp.configFieldUsesPicker(field_id)) {
                    state.setNotice(if (field_id == .model) "model: press Enter to pick" else "provider: press Enter to pick");
                    state.panel.setStatusSlot("Enter opens the picker · ←/→ never change this row");
                } else {
                    try stepConfigField(l0, client, state, field_id, delta);
                }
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
        } else if (state.panel.tab == .timeline) {
            try handleTimelinePanelKey(l0, state, key);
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
        if (key.matches('s', .{}) and !key.mods.ctrl and !key.mods.alt and state.is_running) {
            if (state.queue.popSelected()) |item| {
                defer l0.free(item.text);
                try state.md.appendUserMessage(l0, item.text);
                state.auto_scroll = true;
                try sendTurnInjectRpc(l0, client, state, "steer", item.text);
            }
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
        const bcount = filterSlashCommands(state.composer.items, &matches);
        var custom_matches: [32]usize = undefined;
        const ccount = filterCustomCommandIndices(state.custom_commands.items, state.composer.items, &custom_matches);
        const mcount = bcount + ccount;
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
            const sel = state.slash_popup_vp.selected;
            if (sel < bcount) {
                const picked = matches[sel];
                state.composer.clearRetainingCapacity();
                try state.composer.append(l0, '/');
                try state.composer.appendSlice(l0, picked.name);
                if (picked.args_hint.len > 0) try state.composer.append(l0, ' ');
                state.cursor = state.composer.items.len;
                state.slash_arg_dismissed = false;
                state.slash_arg_vp.selected = 0;
                state.slash_arg_vp.scroll_offset = 0;
                selectCurrentSlashArgOption(l0, state);
                if (picked.id == .resume_cmd) sendSessionsListRpc(client, state);
            } else {
                const cc = state.custom_commands.items[custom_matches[sel - bcount]];
                state.composer.clearRetainingCapacity();
                try state.composer.append(l0, '/');
                try state.composer.appendSlice(l0, cc.name);
                try state.composer.append(l0, ' ');
                state.cursor = state.composer.items.len;
                state.slash_arg_dismissed = false;
            }
            return;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            const text = std.mem.trim(u8, state.composer.items, " \t\r\n");
            if (resolveSlashCommand(text)) |s| {
                if (slashCmdHasArgPicker(s.spec.id)) {
                    state.composer.clearRetainingCapacity();
                    try state.composer.append(l0, '/');
                    try state.composer.appendSlice(l0, s.spec.name);
                    try state.composer.append(l0, ' ');
                    state.cursor = state.composer.items.len;
                    state.slash_popup_dismissed = false;
                    state.slash_arg_dismissed = false;
                    state.slash_arg_vp.selected = 0;
                    state.slash_arg_vp.scroll_offset = 0;
                    selectCurrentSlashArgOption(l0, state);
                    if (s.spec.id == .resume_cmd) sendSessionsListRpc(client, state);
                    return;
                }
                try executeSlashCommand(l0, vx, tty_w, client, state, .{ .spec = s.spec, .args = "" });
                state.composer.clearRetainingCapacity();
                state.cursor = 0;
                state.slash_popup_dismissed = false;
                return;
            }
            if (text.len > 1 and text[0] == '/') {
                if (state.findCustomCommand(text[1..])) |cc| {
                    const expanded = try expandCustomCommandTemplate(l0, cc.template, "");
                    defer l0.free(expanded);
                    try submitOrQueuePrompt(l0, client, state, expanded);
                    state.composer.clearRetainingCapacity();
                    state.cursor = 0;
                    state.slash_popup_dismissed = false;
                    return;
                }
            }
            if (mcount > 0) {
                const sel = state.slash_popup_vp.selected;
                if (sel < bcount) {
                    const sp = matches[sel];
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
                        selectCurrentSlashArgOption(l0, state);
                        if (sp.id == .resume_cmd) sendSessionsListRpc(client, state);
                        return;
                    }
                    try executeSlashCommand(l0, vx, tty_w, client, state, .{ .spec = sp, .args = "" });
                    state.composer.clearRetainingCapacity();
                    state.cursor = 0;
                    state.slash_popup_dismissed = false;
                    return;
                } else {
                    const cc = state.custom_commands.items[custom_matches[sel - bcount]];
                    const expanded = try expandCustomCommandTemplate(l0, cc.template, "");
                    defer l0.free(expanded);
                    try submitOrQueuePrompt(l0, client, state, expanded);
                    state.composer.clearRetainingCapacity();
                    state.cursor = 0;
                    state.slash_popup_dismissed = false;
                    return;
                }
            }
        }
    }

    // Slash argument option picker (`/model `, `/thinking `, `/permissions `, `/theme `, `/resume `)
    if (isSlashArgPopupOpen(state)) {
        const arg_ctx = findActiveSlashArgContext(state.composer.items).?;
        var arg_arena: std.heap.ArenaAllocator = .init(l0);
        defer arg_arena.deinit();
        const opts = try collectSlashArgOptions(arg_arena.allocator(), state, arg_ctx);
        const max_arg_vis: usize = if (arg_ctx.cmd_id == .theme) 7 else Layout.slash_popup_max_rows;
        state.slash_arg_vp.total_items = opts.len;
        state.slash_arg_vp.ensureVisible(max_arg_vis);

        if (key.matches(vaxis.Key.up, .{})) {
            state.slash_arg_vp.moveUpWrap(max_arg_vis);
            if (arg_ctx.cmd_id == .theme or arg_ctx.cmd_id == .thinking or arg_ctx.cmd_id == .permissions) {
                var nb: [64]u8 = undefined;
                if (opts.len > 0) state.setNotice(std.fmt.bufPrint(&nb, "preview: {s} · Enter apply · Esc revert", .{opts[state.slash_arg_vp.selected].label}) catch "preview");
            }
            return;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            state.slash_arg_vp.moveDownWrap(max_arg_vis);
            if (arg_ctx.cmd_id == .theme or arg_ctx.cmd_id == .thinking or arg_ctx.cmd_id == .permissions) {
                var nb: [64]u8 = undefined;
                if (opts.len > 0) state.setNotice(std.fmt.bufPrint(&nb, "preview: {s} · Enter apply · Esc revert", .{opts[state.slash_arg_vp.selected].label}) catch "preview");
            }
            return;
        }
        if (key.matches(vaxis.Key.escape, .{})) {
            if (state.hasAnySlashArgPreview()) state.setNotice("preview reverted");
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
            state.commitSlashArgPreviews();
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
            try restoreQueuedFollowUps(l0, state);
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
                openRewindPanel(l0, client, state);
            }
        } else if (state.composer.items.len == 0) {
            state.setNotice("Press Esc again to rewind");
        }
        return;
    }
    if (state.esc_count > 0) {
        state.esc_count = 0;
        state.clearNoticeIf("Press Esc again to rewind");
    }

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
            maybeRefreshAtWorkspaceFiles(l0, client, state);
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
            maybeRefreshAtWorkspaceFiles(l0, client, state);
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
        if (!(state.history_idx != null and state.cursor == state.composer.items.len)) {
            if (moveCursorVertical(state.composer.items, state.cursor, -1)) |new_cur| {
                state.cursor = new_cur;
                return;
            }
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
            state.slash_popup_dismissed = true;
            state.slash_arg_dismissed = true;
            state.at_popup_dismissed = true;
        }
        return;
    }
    if (key.matches(vaxis.Key.down, .{})) {
        if (!(state.history_idx != null and state.cursor == state.composer.items.len)) {
            if (moveCursorVertical(state.composer.items, state.cursor, 1)) |new_cur| {
                state.cursor = new_cur;
                return;
            }
        }
        if (state.history_idx) |hidx| {
            state.composer.clearRetainingCapacity();
            if (hidx + 1 < state.history.items.len) {
                state.history_idx = hidx + 1;
                try state.composer.appendSlice(l0, state.history.items[hidx + 1]);
                state.slash_popup_dismissed = true;
                state.slash_arg_dismissed = true;
                state.at_popup_dismissed = true;
            } else {
                state.history_idx = null;
                try state.composer.appendSlice(l0, state.history_draft.items);
                state.slash_popup_dismissed = true;
                state.slash_arg_dismissed = true;
                state.at_popup_dismissed = true;
            }
            state.cursor = state.composer.items.len;
        }
        return;
    }
    if (key.matches(vaxis.Key.left, .{}) and state.cursor > 0) {
        state.cursor = comp.pasteMarkerJump(state.composer.items, state.cursor, true) orelse prevUtf8Boundary(state.composer.items, state.cursor);
        return;
    }
    if (key.matches(vaxis.Key.right, .{}) and state.cursor < state.composer.items.len) {
        state.cursor = comp.pasteMarkerJump(state.composer.items, state.cursor, false) orelse nextUtf8Boundary(state.composer.items, state.cursor);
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

    const alt_send = key.matches(vaxis.Key.enter, .{ .alt = true }) and state.is_running and
        std.mem.trim(u8, state.composer.items, " \t\r\n").len > 0;
    if (alt_send) {
        state.submit_mode_override = if (state.queue.default_mode == .steer) .follow_up else .steer;
    }
    defer state.submit_mode_override = null;

    if (!alt_send and (key.matches(vaxis.Key.enter, .{ .shift = true }) or
        key.matches(vaxis.Key.enter, .{ .alt = true }) or
        key.matches('j', .{ .ctrl = true })))
    {
        try state.composer.insert(l0, state.cursor, '\n');
        state.cursor += 1;
        state.history_idx = null;
        state.slash_popup_dismissed = false;
        state.at_popup_dismissed = false;
        return;
    }

    if (key.matches(vaxis.Key.enter, .{}) or alt_send) {
        if (state.in_paste) {
            try insertSanitizedText(l0, state, " ");
            return;
        }
        const expanded_draft = try state.expandedComposer(l0);
        defer l0.free(expanded_draft);
        const text = std.mem.trim(u8, expanded_draft, " \t\r\n");
        if (text.len == 0) return;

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
                selectCurrentSlashArgOption(l0, state);
                if (slash.spec.id == .resume_cmd) sendSessionsListRpc(client, state);
                return;
            }
            state.commitSlashArgPreviews();
            try executeSlashCommand(l0, vx, tty_w, client, state, slash);
        } else if (try tryExecuteCustomSlashCommand(l0, client, state, text)) {
            try state.pushHistory(l0, text);
        } else if (unknownSlashCommandName(text)) |bad_name| {
            // Typo guard: never silently send `/typo` to the model. Second Enter on the same text sends it.
            const h = std.hash.Wyhash.hash(0x2f, text);
            if (state.unknown_slash_confirm_hash != h) {
                state.unknown_slash_confirm_hash = h;
                var nb: [96]u8 = undefined;
                const msg = std.fmt.bufPrint(&nb, "unknown command /{s} · Enter again to send as text", .{bad_name[0..@min(bad_name.len, 24)]}) catch "unknown command · Enter again to send as text";
                state.setNotice(msg);
                state.slash_popup_dismissed = true;
                return;
            }
            state.unknown_slash_confirm_hash = 0;
            try state.pushHistory(l0, text);
            try submitOrQueuePrompt(l0, client, state, text);
        } else {
            try state.pushHistory(l0, text);
            try submitOrQueuePrompt(l0, client, state, text);
        }
        state.composer.clearRetainingCapacity();
        state.clearPastes(l0);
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
            const was_arg_open = isSlashArgPopupOpen(state);
            try insertSanitizedText(l0, state, txt);
            if (!was_arg_open) selectCurrentSlashArgOption(l0, state);
            if (findActiveSlashArgContext(state.composer.items)) |ctx| {
                if (ctx.cmd_id == .resume_cmd and (ctx.query.len == 0 or state.sessions.items.len == 0)) sendSessionsListRpc(client, state);
            }
            maybeRefreshAtWorkspaceFiles(l0, client, state);
            return;
        }
    }
    if (!key.mods.ctrl and !key.mods.alt and isPrintableUnicodeScalar(key.codepoint)) {
        var u8_buf: [4]u8 = undefined;
        const u8_len = std.unicode.utf8Encode(key.codepoint, &u8_buf) catch 0;
        if (u8_len > 0) {
            const was_arg_open = isSlashArgPopupOpen(state);
            try insertSanitizedText(l0, state, u8_buf[0..u8_len]);
            if (!was_arg_open) selectCurrentSlashArgOption(l0, state);
            if (findActiveSlashArgContext(state.composer.items)) |ctx| {
                if (ctx.cmd_id == .resume_cmd and (ctx.query.len == 0 or state.sessions.items.len == 0)) sendSessionsListRpc(client, state);
            }
            maybeRefreshAtWorkspaceFiles(l0, client, state);
        }
    }
}

pub fn expandCustomCommandTemplate(alloc: std.mem.Allocator, template: []const u8, args: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    var replaced = false;
    var i: usize = 0;
    while (i < template.len) {
        if (std.mem.startsWith(u8, template[i..], "$ARGUMENTS")) {
            try w.writer.writeAll(args);
            i += "$ARGUMENTS".len;
            replaced = true;
        } else if (std.mem.startsWith(u8, template[i..], "{{args}}")) {
            try w.writer.writeAll(args);
            i += "{{args}}".len;
            replaced = true;
        } else {
            try w.writer.writeByte(template[i]);
            i += 1;
        }
    }
    if (!replaced and args.len > 0) {
        if (w.written().len > 0 and w.written()[w.written().len - 1] != '\n') {
            try w.writer.writeByte('\n');
        }
        try w.writer.writeByte('\n');
        try w.writer.writeAll(args);
    }
    return w.toOwnedSlice();
}

pub fn collectLatestAssistantReplyAlloc(alloc: std.mem.Allocator, md: *const md_mod.MarkdownStreamState) !?[]u8 {
    const lines = md.lines.items;
    if (lines.len == 0) return null;

    var start: usize = 0;
    var idx = lines.len;
    while (idx > 0) {
        idx -= 1;
        if (lines[idx].kind == .user_message) {
            start = idx + 1;
            break;
        }
    }

    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(alloc);
    for (lines[start..]) |ln| {
        const is_reply = switch (ln.kind) {
            .paragraph,
            .heading1,
            .heading2,
            .heading3,
            .heading4,
            .bullet_list,
            .ordered_list,
            .code_fence_open,
            .code_line,
            .code_fence_close,
            .blockquote,
            .hr,
            .table_row,
            => true,
            .thinking, .tool_running, .tool_ok, .tool_err, .tool_output, .user_message => false,
        };
        if (is_reply) try kept.append(alloc, ln.text);
    }

    var lo: usize = 0;
    var hi: usize = kept.items.len;
    while (lo < hi and std.mem.trim(u8, kept.items[lo], " \t\r\n").len == 0) : (lo += 1) {}
    while (hi > lo and std.mem.trim(u8, kept.items[hi - 1], " \t\r\n").len == 0) : (hi -= 1) {}

    if (hi > lo) {
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        for (kept.items[lo..hi], 0..) |line, li| {
            if (li > 0) try w.writer.writeByte('\n');
            try w.writer.writeAll(line);
        }
        return try w.toOwnedSlice();
    }

    var fb = lines.len;
    while (fb > start) {
        fb -= 1;
        if (lines[fb].kind != .user_message and lines[fb].text.len > 0) {
            return try alloc.dupe(u8, lines[fb].text);
        }
    }
    return null;
}

fn openConfigPicker(state: *TuiAppState, fid: ConfigFieldId) void {
    if (fid == .theme or fid == .view) {
        const cf = state.panel.field(fid);
        if (cf.locked) {
            state.panel.setStatusSlot("-32003 Policy locked: field cannot be modified interactively");
            state.setNotice(if (fid == .theme) "theme locked" else "view locked");
            return;
        }
        if (cf.options.len == 0) return;
        if (fid == .theme) {
            state.theme_preview_orig_opt = cf.selected_opt;
        } else {
            state.view_preview_orig_opt = cf.selected_opt;
        }
        var picker: comp.ConfigPicker = .{ .field = fid };
        picker.vp.total_items = cf.options.len;
        picker.vp.selected = @min(cf.selected_opt, cf.options.len - 1);
        state.cfg_picker = picker;
        state.panel.setStatusSlot("↑/↓ preview · Enter save · Esc revert");
        return;
    }
    const total = if (fid == .model) state.models.items.len else state.providers.items.len;
    if (total == 0) {
        state.setNotice(if (fid == .model) "no models loaded · press r to refresh" else "no providers available");
        return;
    }
    var picker: comp.ConfigPicker = .{ .field = fid };
    picker.vp.total_items = total;
    picker.vp.selected = @min(total - 1, if (fid == .model) state.selected_model_idx else state.selected_provider_idx);
    state.cfg_picker = picker;
    state.panel.setStatusSlot("↑/↓ select · Enter apply · Esc cancel");
}

fn handleConfigPickerKey(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, key: vaxis.Key) !void {
    const pk = &state.cfg_picker.?;
    const is_theme = (pk.field == .theme);
    const is_view = (pk.field == .view);
    const is_preview = is_theme or is_view;
    const rows = state.panel.bodyRows();
    if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
        if (is_theme) state.revertThemePreview() else if (is_view) state.revertViewPreview();
        state.cfg_picker = null;
        state.panel.openTab(.config);
        state.setNotice(if (is_theme) "theme preview reverted" else if (is_view) "view preview reverted" else "picker cancelled");
        return;
    }
    if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{}) or (is_preview and key.matches(vaxis.Key.left, .{}))) {
        pk.vp.moveUpWrap(rows);
        if (is_theme) {
            state.previewThemeOption(pk.vp.selected);
            var nb: [48]u8 = undefined;
            state.setNotice(std.fmt.bufPrint(&nb, "preview: {s}", .{state.panel.field(.theme).value()}) catch "theme preview");
        } else if (is_view) {
            state.previewViewOption(pk.vp.selected);
            var nb: [48]u8 = undefined;
            state.setNotice(std.fmt.bufPrint(&nb, "preview: {s}", .{state.panel.field(.view).value()}) catch "view preview");
        }
    } else if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{}) or (is_preview and key.matches(vaxis.Key.right, .{}))) {
        pk.vp.moveDownWrap(rows);
        if (is_theme) {
            state.previewThemeOption(pk.vp.selected);
            var nb: [48]u8 = undefined;
            state.setNotice(std.fmt.bufPrint(&nb, "preview: {s}", .{state.panel.field(.theme).value()}) catch "theme preview");
        } else if (is_view) {
            state.previewViewOption(pk.vp.selected);
            var nb: [48]u8 = undefined;
            state.setNotice(std.fmt.bufPrint(&nb, "preview: {s}", .{state.panel.field(.view).value()}) catch "view preview");
        }
    } else if (key.matches(vaxis.Key.enter, .{})) {
        const fid = pk.field;
        const idx = pk.vp.selected;
        if (is_preview) {
            if (is_theme) state.theme_preview_orig_opt = null else state.view_preview_orig_opt = null;
            state.cfg_picker = null;
            state.panel.openTab(.config);
            const cf = state.panel.fieldPtr(fid);
            if (cf.options.len > 0) {
                cf.selected_opt = @min(idx, cf.options.len - 1);
                state_mod.syncLocalStateFromPanelField(state, fid);
                var nb: [96]u8 = undefined;
                state.setNotice(comp.formatConfigNotice(&nb, cf.key, cf.value()));
                try sendConfigSetRpc(l0, client, state, cf.key, cf.value());
                state.panel.setStatusSlot("Config updated");
            }
            return;
        }
        state.cfg_picker = null;
        state.panel.openTab(.config);
        try rpc.applyPickedConfigOption(l0, client, state, fid, idx);
    }
}

fn handleTimelinePanelKey(l0: std.mem.Allocator, state: *TuiAppState, key: vaxis.Key) !void {
    _ = l0;
    const item_count: usize = if (state.panel.timeline_advanced_open) 11 else 7;
    state.panel.timeline_vp.total_items = item_count;
    if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
        state.panel.timeline_vp.moveUpWrap(state.panel.bodyRows());
        return;
    }
    if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
        state.panel.timeline_vp.moveDownWrap(state.panel.bodyRows());
        return;
    }

    const sel = @min(state.panel.timeline_vp.selected, item_count - 1);
    const is_left = key.matches(vaxis.Key.left, .{});
    const is_right = key.matches(vaxis.Key.right, .{});
    const is_enter = key.matches(vaxis.Key.enter, .{});
    const is_space = (key.codepoint == ' ' and !key.mods.ctrl and !key.mods.alt);
    var changed = false;

    if (sel == 0) {
        if (is_left or is_right or is_enter or is_space) {
            const cur_idx: isize = if (state.timeline_prefs.detail.matchedPreset()) |mp| @intCast(@backingInt(mp)) else 2;
            const next_idx: usize = if (is_left)
                @intCast(@max(@as(isize, 0), cur_idx - 1))
            else if (is_right)
                @intCast(@min(@as(isize, 4), cur_idx + 1))
            else
                @intCast(@mod(cur_idx + 1, 5));
            const new_p: theme.TimelinePreset = @fromBackingInt(@intCast(@as(u8, @intCast(next_idx))));
            state.timeline_prefs.detail = theme.TimelineDetail.fromPreset(new_p);
            state.clearFoldOverrides();
            var nb: [48]u8 = undefined;
            state.setNotice(std.fmt.bufPrint(&nb, "timeline: {s}", .{new_p.toStr()}) catch "timeline updated");
            changed = true;
        }
    } else if (sel == 1) {
        if (is_enter or is_space or is_left or is_right) {
            state.panel.timeline_advanced_open = !state.panel.timeline_advanced_open;
            state.panel.timeline_vp.total_items = if (state.panel.timeline_advanced_open) 11 else 7;
        }
    } else if (state.panel.timeline_advanced_open and sel >= 2 and sel <= 5) {
        const cat: theme.TimelineCategory = @fromBackingInt(@intCast(@as(u8, @intCast(sel - 2))));
        const cs = state.timeline_prefs.detail.categoryPtr(cat);
        if (key.matches('v', .{}) or is_space) {
            if (cs.placement == .hidden) {
                cs.placement = cs.last_visible;
            } else {
                cs.last_visible = cs.placement;
                cs.placement = .hidden;
            }
            changed = true;
        } else if (key.matches('g', .{}) or is_left or is_right) {
            cs.placement = if (cs.placement == .grouped) .separate else .grouped;
            cs.last_visible = cs.placement;
            changed = true;
        } else if (key.matches('f', .{}) or is_enter) {
            if (theme.TimelineDetail.hasDetailsToggle(cat)) {
                cs.details = if (cs.details == .collapsed) .expanded else .collapsed;
                state.clearFoldOverrides();
                changed = true;
            }
        }
    } else {
        const opt_idx: usize = if (state.panel.timeline_advanced_open) sel - 6 else sel - 2;
        if (is_left or is_right or is_enter or is_space) {
            switch (opt_idx) {
                0 => {
                    state.timeline_prefs.width = if (is_left) state.timeline_prefs.width.prev() else state.timeline_prefs.width.next();
                    changed = true;
                },
                1 => {
                    state.timeline_prefs.fold_long_messages = !state.timeline_prefs.fold_long_messages;
                    changed = true;
                },
                2 => {
                    state.timeline_prefs.changed_files = !state.timeline_prefs.changed_files;
                    changed = true;
                },
                3 => {
                    state.timeline_prefs.wrap_code = !state.timeline_prefs.wrap_code;
                    changed = true;
                },
                4 => {
                    state.timeline_prefs.scroll_on_submit = !state.timeline_prefs.scroll_on_submit;
                    changed = true;
                },
                else => {},
            }
        }
    }

    if (changed) {
        state.bumpTimelinePrefs();
        state.timeline_prefs_dirty = true;
        state.panel.setStatusSlot("Timeline updated");
    }
}

fn findPanelOptionIdx(options: []const []const u8, val: []const u8) ?usize {
    for (options, 0..) |opt, idx| {
        if (std.mem.eql(u8, opt, val)) return idx;
    }
    return null;
}

fn selectCurrentSlashArgOption(l0: std.mem.Allocator, state: *TuiAppState) void {
    const arg_ctx = findActiveSlashArgContext(state.composer.items) orelse return;
    if (arg_ctx.query.len > 0) return;
    if (arg_ctx.cmd_id != .theme and arg_ctx.cmd_id != .thinking and arg_ctx.cmd_id != .permissions) return;
    var arena: std.heap.ArenaAllocator = .init(l0);
    defer arena.deinit();
    const opts = collectSlashArgOptions(arena.allocator(), state, arg_ctx) catch return;
    const max_vis: usize = if (arg_ctx.cmd_id == .theme) 7 else Layout.slash_popup_max_rows;
    state.slash_arg_vp.total_items = opts.len;
    for (opts, 0..) |opt, idx| {
        if (opt.is_active) {
            state.slash_arg_vp.selected = idx;
            state.slash_arg_vp.ensureVisible(max_vis);
            return;
        }
    }
}

fn syncSlashArgLivePreview(l0: std.mem.Allocator, state: *TuiAppState) void {
    if (state.cfg_picker != null or state.panel.open) return;
    if (!isSlashArgPopupOpen(state)) {
        state.revertSlashArgPreviews();
        return;
    }
    const arg_ctx = findActiveSlashArgContext(state.composer.items) orelse {
        state.revertSlashArgPreviews();
        return;
    };
    if (arg_ctx.cmd_id != .theme) state.revertThemePreview();
    if (arg_ctx.cmd_id != .thinking) state.revertEffortPreview();
    if (arg_ctx.cmd_id != .permissions) state.revertPermPreview();

    if (arg_ctx.cmd_id != .theme and arg_ctx.cmd_id != .thinking and arg_ctx.cmd_id != .permissions) return;
    var arena: std.heap.ArenaAllocator = .init(l0);
    defer arena.deinit();
    const opts = collectSlashArgOptions(arena.allocator(), state, arg_ctx) catch return;
    if (opts.len == 0) {
        state.revertSlashArgPreviews();
        return;
    }
    const max_vis: usize = if (arg_ctx.cmd_id == .theme) 7 else Layout.slash_popup_max_rows;
    state.slash_arg_vp.total_items = opts.len;
    state.slash_arg_vp.ensureVisible(max_vis);
    const val = opts[state.slash_arg_vp.selected].value;
    switch (arg_ctx.cmd_id) {
        .theme => {
            const tf = state.panel.field(.theme);
            if (findPanelOptionIdx(tf.options, val)) |oi| {
                const prev_tm = state.theme_mode;
                state.previewThemeOption(oi);
                if (state.theme_mode != prev_tm) state.needs_full_refresh = true;
            }
        },
        .thinking => {
            if (!state.active_supports_reasoning) return;
            const ef = state.panel.field(.effort);
            if (findPanelOptionIdx(ef.options, val)) |oi| state.previewEffortOption(oi);
        },
        .permissions => {
            const pf = state.panel.field(.permission_mode);
            if (findPanelOptionIdx(pf.options, val)) |oi| state.previewPermOption(oi);
        },
        else => {},
    }
}

/// A10: Esc 中断后，把仍在队列里的 follow_up 条目取回输入框（草稿在前，空行连接）。
fn restoreQueuedFollowUps(l0: std.mem.Allocator, state: *TuiAppState) !void {
    const joined = (try comp.drainFollowUps(&state.queue, l0)) orelse return;
    defer l0.free(joined);
    try comp.appendDraftBlock(&state.composer, l0, joined);
    state.cursor = state.composer.items.len;
    state.history_idx = null;
    state.setNotice("interrupted · queued follow-ups returned to composer");
}

fn submitOrQueuePrompt(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, text: []const u8) !void {
    if (state.is_running) {
        const mode = state.submit_mode_override orelse state.queue.default_mode;
        if (mode == .steer) {
            try state.md.appendUserMessage(l0, text);
            if (state.timeline_prefs.scroll_on_submit) state.auto_scroll = true;
            try sendTurnInjectRpc(l0, client, state, "steer", text);
        } else {
            try state.queue.enqueue(l0, text, .follow_up);
            state.setNotice(if (state.submit_mode_override != null) "queued as follow-up (Alt+Enter)" else "queued while running");
        }
    } else {
        try sendPromptRpc(l0, client, text, state);
    }
}

fn tryExecuteCustomSlashCommand(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, text: []const u8) !bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return false;
    const body = trimmed[1..];
    var split_idx: usize = body.len;
    for (body, 0..) |c, i| {
        if (c == ' ' or c == '\t') {
            split_idx = i;
            break;
        }
    }
    const name = body[0..split_idx];
    const args = std.mem.trim(u8, body[split_idx..], " \t");
    const cc = state.findCustomCommand(name) orelse return false;
    const expanded = try expandCustomCommandTemplate(l0, cc.template, args);
    defer l0.free(expanded);
    try submitOrQueuePrompt(l0, client, state, expanded);
    return true;
}

fn maybeRefreshAtWorkspaceFiles(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) void {
    if (state.req_workspace_files != null) return;
    if (isSlashPopupOpen(state) or state.panel.open or state.pending_approval != null or state.pending_question != null or state.rewind_panel_open or state.queue.focused) return;
    const at_q = findActiveAtQuery(state.composer.items, state.cursor) orelse return;
    if (at_q.query.len == 0) {
        if (state.lastFileQuery().len > 0) {
            sendWorkspaceFilesRpc(l0, client, state, "") catch {};
        }
        return;
    }
    if (std.mem.eql(u8, at_q.query, state.lastFileQuery())) return;
    var tmp: [1]usize = undefined;
    const local_hits = filterAtCandidates(state.at_candidates.items, at_q.query, &tmp);
    if (state.workspace_files_capped or local_hits == 0) {
        sendWorkspaceFilesRpc(l0, client, state, at_q.query) catch {};
    }
}

fn parseCanonicalEffortStr(raw: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, raw, "off")) return "off";
    if (std.mem.eql(u8, raw, "low")) return "low";
    if (std.mem.eql(u8, raw, "medium")) return "medium";
    if (std.mem.eql(u8, raw, "high")) return "high";
    if (std.mem.eql(u8, raw, "xhigh")) return "xhigh";
    return null;
}

pub fn executeSlashCommand(
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    tty_w: *std.Io.Writer,
    client: *serve.Client,
    state: *TuiAppState,
    slash: ParsedSlashCommand,
) !void {
    switch (slash.spec.id) {
        .quit => state.should_quit = true,
        .provider => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
                state.panel.config_vp.selected = ConfigFieldId.provider.idx();
            } else {
                state.setActiveProviderBuf(arg);
                state.syncSelectionToActiveProvider();
                try sendProviderSelectRpc(l0, client, state, arg);
                state.setNotice("provider selected");
            }
        },
        .model => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
                state.panel.config_vp.selected = ConfigFieldId.model.idx();
            } else if (std.mem.eql(u8, arg, "refresh")) {
                state.req_models_refresh = client.request("models/refresh", "{}") catch null;
                state.setNotice("refreshing models");
            } else {
                state.savePrevModelForRollback();
                var target_prov: ?[]const u8 = null;
                var target_model: []const u8 = arg;
                if (std.mem.indexOfScalar(u8, arg, '/')) |slash_idx| {
                    if (slash_idx > 0 and slash_idx + 1 < arg.len) {
                        const cand_p = arg[0..slash_idx];
                        for (state.providers.items) |p| {
                            if (std.mem.eql(u8, p.id, cand_p)) {
                                target_prov = p.id;
                                target_model = arg[slash_idx + 1 ..];
                                break;
                            }
                        }
                    }
                }
                if (target_prov) |pid| {
                    state.setActiveProviderBuf(pid);
                    state.syncSelectionToActiveProvider();
                }
                state.setActiveModelBuf(target_model);
                state.syncSelectionToActiveModel();
                try sendModelSelectRpc(l0, client, state, target_prov, target_model, null);
                state.setNotice("model selected");
            }
        },
        .thinking => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
                state.panel.config_vp.selected = ConfigFieldId.effort.idx();
            } else if (parseCanonicalEffortStr(arg)) |norm_eff| {
                if (!state.active_supports_reasoning) {
                    state.setEffortIdxByStr("off");
                    state.setNotice("effort locked: off");
                } else {
                    state.savePrevModelForRollback();
                    state.setEffortIdxByStr(norm_eff);
                    try sendModelSelectRpc(l0, client, state, state.activeProvider(), state.activeModel(), state.activeEffortStr());
                    state.setNotice(state.activeEffortStr());
                }
            } else {
                state.setNotice("invalid effort (off|low|medium|high|xhigh)");
            }
        },
        .permissions => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
                state.panel.config_vp.selected = ConfigFieldId.permission_mode.idx();
            } else if (parseCanonicalPermStr(arg)) |norm| {
                setFieldOptionByStr(state.panel.fieldPtr(.permission_mode), norm);
                state.setNotice(norm);
                try sendConfigSetRpc(l0, client, state, "permission_mode", norm);
            } else {
                state.setNotice("invalid permission mode (ask|auto|full-access)");
            }
        },
        .config => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
            } else if (std.mem.startsWith(u8, arg, "explain ")) {
                const key = std.mem.trim(u8, arg["explain ".len..], " \t");
                if (key.len == 0) {
                    state.setNotice("usage: /config [set <k> <v> | explain <k>]");
                    return;
                }
                try sendConfigExplainRpc(l0, client, state, key);
                state.setNotice("explaining config");
            } else if (std.mem.startsWith(u8, arg, "set ")) {
                const rest = std.mem.trim(u8, arg["set ".len..], " \t");
                var sp_opt: ?usize = null;
                for (rest, 0..) |c, i| {
                    if (c == ' ' or c == '\t') {
                        sp_opt = i;
                        break;
                    }
                }
                if (sp_opt) |sp| {
                    const key = rest[0..sp];
                    const val = std.mem.trim(u8, rest[sp + 1 ..], " \t");
                    if (key.len > 0 and val.len > 0) {
                        try sendConfigSetRpc(l0, client, state, key, val);
                        state.req_config_get = client.request("config/get", "{}") catch null;
                        state.setNotice("config set requested");
                        return;
                    }
                }
                state.setNotice("usage: /config [set <k> <v> | explain <k>]");
            } else {
                state.setNotice("usage: /config [set <k> <v> | explain <k>]");
            }
        },
        .context => {
            state.panel.openTab(.context);
            sendContextStatsRpc(client, state);
        },
        .jobs => {
            state.panel.openTab(.jobs);
            sendJobsListRpc(client, state);
        },
        .status => state.panel.openTab(.status),
        .reconcile => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                if (state.unknown_calls.items.len == 0) {
                    state.setNotice("no unresolved tool calls");
                } else {
                    try sendOutcomeReconcileRpc(l0, client, state, state.unknown_calls.items[0], "verified by user");
                    state.setNotice("reconciling tool call...");
                }
            } else {
                var split_idx = arg.len;
                for (arg, 0..) |c, idx| {
                    if (c == ' ' or c == '\t') {
                        split_idx = idx;
                        break;
                    }
                }
                const cid = arg[0..split_idx];
                const note = std.mem.trim(u8, arg[split_idx..], " \t");
                try sendOutcomeReconcileRpc(l0, client, state, cid, note);
                state.setNotice("reconciling tool call...");
            }
        },
        .help => state.panel.openTab(.help),
        .theme => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            const tf = state.panel.fieldPtr(.theme);
            if (arg.len == 0) {
                tf.selected_opt = (tf.selected_opt + 1) % tf.options.len;
            } else if (themeOptionIndex(tf.options, arg)) |oi| {
                tf.selected_opt = oi;
            } else {
                state.setNotice("invalid theme (system|dark|light|tokyonight|catppuccin|gruvbox|nord)");
                return;
            }
            state.theme_mode = resolveTheme(state.panel.currentTheme(), state.no_color);
            state.needs_full_refresh = true;
            state.setNotice(tf.value());
            try sendConfigSetRpc(l0, client, state, "tui.theme", tf.value());
        },
        .timeline => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len > 0) {
                if (theme.TimelinePreset.fromStr(arg)) |preset| {
                    state.timeline_prefs.detail = theme.TimelineDetail.fromPreset(preset);
                    state.clearFoldOverrides();
                    state.bumpTimelinePrefs();
                    if (state.io_opt) |io| state.saveTimelinePrefsToDisk(l0, io);
                    var nb: [48]u8 = undefined;
                    state.setNotice(std.fmt.bufPrint(&nb, "timeline: {s}", .{preset.toStr()}) catch "timeline updated");
                    return;
                }
            }
            state.panel.openTab(.timeline);
            state.setNotice("timeline settings");
        },
        .compact => {
            var w: std.Io.Writer.Allocating = .init(l0);
            defer w.deinit();
            try w.writer.writeAll("{\"focus\":");
            try std.json.Stringify.encodeJsonString(slash.args, .{}, &w.writer);
            try w.writer.writeByte('}');
            state.req_session_compact = try client.request("session/compact", w.written());
            state.setNotice("compacting...");
        },
        .fork => {
            if (state.is_running) {
                state.setNotice("cannot rewind while running (Esc to interrupt)");
                return;
            }
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                openRewindPanel(l0, client, state);
            } else if (parseRewindArgs(arg)) |parsed| {
                try sendSessionRewindRpc(l0, client, state, parsed.turn_idx, parsed.restore_files);
                state.setNotice("rewinding...");
            } else {
                state.setNotice("usage: /rewind [turn] [--files]");
            }
        },
        .new => {
            if (state.is_running) {
                _ = client.request("turn/interrupt", "{}") catch null;
            }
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
            state.details_expanded = false;
            state.clearFoldOverrides();
            state.clearRewindTurns(l0);
            state.clearUnknownCalls(l0);
            state.ctx_telemetry = .{};
            state.branch_generation = 0;
            state.rewind_vp = .{};
            state.rewind_panel_open = false;
            state.rewind_step = .pick_turn;
            state.rewind_restore_files = false;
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
            state.auto_scroll = true;
            state.row_cache.invalidate();
            state.req_session_new = try client.request("session/new", "{}");
            state.setNotice("starting new session...");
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
            if (try collectLatestAssistantReplyAlloc(l0, &state.md)) |copied_txt| {
                defer l0.free(copied_txt);
                vx.copyToSystemClipboard(tty_w, copied_txt, l0) catch {};
                state.setNotice("copied");
            }
        },
        .reload => {
            state.req_ext_reload = client.request("ext/reload", "{}") catch null;
            state.req_ext_list = client.request("ext/list", "{}") catch null;
            sendWorkspaceFilesRpc(l0, client, state, "") catch {};
            state.setNotice("reloading extensions");
        },
    }
}

const ParsedRewindArgs = struct {
    turn_idx: u32,
    restore_files: bool,
};

fn parseRewindArgs(raw: []const u8) ?ParsedRewindArgs {
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    var turn_idx: ?u32 = null;
    var restore_files = false;
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "--files")) {
            if (restore_files) return null;
            restore_files = true;
        } else if (turn_idx == null) {
            turn_idx = std.fmt.parseInt(u32, tok, 10) catch return null;
        } else {
            return null;
        }
    }
    const tid = turn_idx orelse return null;
    return .{ .turn_idx = tid, .restore_files = restore_files };
}

fn openRewindPanel(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) void {
    state.panel.open = false;
    state.flushTimelinePrefsToDisk(l0);
    state.queue.focused = false;
    state.clearRewindTurns(l0);
    state.rewind_vp = .{};
    state.rewind_panel_open = true;
    state.rewind_step = .pick_turn;
    state.rewind_restore_files = false;
    sendSessionTurnsRpc(client, state);
    state.setNotice("rewind: select turn");
}

/// Ctrl+O and block-focus keys. Returns true when the key was consumed.
/// `key` is borrowed_in_cb. Focus mode ends on Esc or any printable key (which then reaches the composer).
fn handleTranscriptFocusKey(l0: std.mem.Allocator, state: *TuiAppState, key: vaxis.Key) !bool {
    if (key.matches('o', .{ .ctrl = true })) {
        _ = try layout_mod.toggleLatestActivity(l0, state);
        state.setNotice(if (state.details_expanded) "details: expanded" else "details: collapsed");
        return true;
    }
    if (key.matches(vaxis.Key.up, .{ .alt = true })) {
        if (!layout_mod.focusStep(state, -1)) state.setNotice("nothing to focus");
        return true;
    }
    if (key.matches(vaxis.Key.down, .{ .alt = true })) {
        if (!layout_mod.focusStep(state, 1)) state.setNotice("nothing to focus");
        return true;
    }
    if (state.focus_key == null) return false;
    if (key.matches(vaxis.Key.escape, .{})) {
        state.focus_key = null;
        return true;
    }
    if (key.matches(vaxis.Key.enter, .{}) or (key.matches(' ', .{}) and !key.mods.ctrl and !key.mods.alt)) {
        if (!try layout_mod.focusToggle(l0, state)) state.focus_key = null;
        return true;
    }
    if (!key.mods.ctrl and !key.mods.alt and (key.text != null or isPrintableUnicodeScalar(key.codepoint))) {
        state.focus_key = null; // fall through to composer
    }
    return false;
}

fn themeOptionIndex(options: []const []const u8, name: []const u8) ?usize {
    for (options, 0..) |o, i| {
        if (std.mem.eql(u8, o, name)) return i;
    }
    return null;
}

/// Approval preview keys: `t` unified/split, `f` fullscreen; in fullscreen Up/Down/PgUp/PgDn/Home/End/j/k scroll,
/// Esc or `f` leaves. Returns true when the key was consumed. Other keys (y/a/n/d/Enter) keep their meaning.
pub fn handleApprovalPreviewKey(state: *TuiAppState, approval_id: u64, key: vaxis.Key) bool {
    if (key.mods.ctrl or key.mods.alt) return false;
    const pv = &state.approval_preview;
    if (pv.forApproval(approval_id) == null) return false;
    if (pv.fullscreen) {
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('f', .{})) {
            pv.fullscreen = false;
            return true;
        }
        if (key.matches('t', .{})) {
            pv.split_toggled = !pv.split_toggled;
            return true;
        }
        if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
            pv.scroll -|= 1;
            return true;
        }
        if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
            pv.scroll +|= 1;
            return true;
        }
        if (key.matches(vaxis.Key.page_up, .{})) {
            pv.scroll -|= 10;
            return true;
        }
        if (key.matches(vaxis.Key.page_down, .{})) {
            pv.scroll +|= 10;
            return true;
        }
        if (key.matches(vaxis.Key.home, .{})) {
            pv.scroll = 0;
            return true;
        }
        if (key.matches(vaxis.Key.end, .{})) {
            pv.scroll = std.math.maxInt(usize);
            return true;
        }
        return false;
    }
    if (key.matches('t', .{})) {
        pv.split_toggled = !pv.split_toggled;
        return true;
    }
    if (key.matches('f', .{})) {
        pv.fullscreen = true;
        pv.scroll = 0;
        return true;
    }
    return false;
}
