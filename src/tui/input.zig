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
const BUILTIN_SLASH_COMMANDS = comp.BUILTIN_SLASH_COMMANDS;
const ParsedSlashCommand = comp.ParsedSlashCommand;
const resolveSlashCommand = comp.resolveSlashCommand;
const unknownSlashCommandName = comp.unknownSlashCommandName;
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
const collectSlashArgOptions = state_mod.collectSlashArgOptions;
const insertSanitizedText = state_mod.insertSanitizedText;
const openUriWithSystemDefault = state_mod.openUriWithSystemDefault;
const hitForMousePos = state_mod.hitForMousePos;
const sendSessionsListRpc = rpc.sendSessionsListRpc;
const sendSessionsListPageRpc = rpc.sendSessionsListPageRpc;
const sendSessionMessagesRpc = rpc.sendSessionMessagesRpc;
const sendContextStatsRpc = rpc.sendContextStatsRpc;
const sendWorkspaceFilesRpc = rpc.sendWorkspaceFilesRpc;
const sendConfigExplainRpc = rpc.sendConfigExplainRpc;
const sendSessionResumeRpc = rpc.sendSessionResumeRpc;
const sendSessionTurnsRpc = rpc.sendSessionTurnsRpc;
const sendSessionRewindRpc = rpc.sendSessionRewindRpc;
const sendSessionRestoreBranchRpc = rpc.sendSessionRestoreBranchRpc;
const sendPromptRpc = rpc.sendPromptRpc;
const sendOutcomeReconcileRpc = rpc.sendOutcomeReconcileRpc;
const sendConfigSetRpc = rpc.sendConfigSetRpc;
const sendModelSelectRpc = rpc.sendModelSelectRpc;
const sendEffortSelectRpc = rpc.sendEffortSelectRpc;
const sendApprovalResolveRpc = rpc.sendApprovalResolveRpc;
const sendQuestionRespondRpc = rpc.sendQuestionRespondRpc;
const sendJobsListRpc = rpc.sendJobsListRpc;
const sendJobsKillRpc = rpc.sendJobsKillRpc;
const sendProviderSelectRpc = rpc.sendProviderSelectRpc;
const stepConfigField = rpc.stepConfigField;

// Screen cells map to grapheme boundaries, including clipped and double-width text.
fn composerOffsetAt(win: vaxis.Window, state: *const TuiAppState, row: u16, col: u16) ?usize {
    const rect = state.composer_rect;
    const line = state.composer_lines[row - rect.y0];
    const draft = state.composer.items;
    if (line.end > draft.len) return null;
    const text = draft[line.start..line.end];
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    const offset = byteOffsetAt(win, text, (col - rect.x0) -| Layout.composerPromptCols(state.focus_layout));
    const pos = line.start + offset;
    if (comp.findPasteMarkerSpan(draft, pos, .delete)) |sp|
        return if (pos - sp.start <= sp.end - pos) sp.start else sp.end;
    return comp.snapOutsideAcceptedAtTokens(draft, state.accepted_at_spans.items, pos);
}

fn byteOffsetAt(win: vaxis.Window, text: []const u8, columns: usize) usize {
    var remaining = columns;
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const width = win.gwidth(g.bytes(text));
        if (remaining < width) return if (remaining * 2 >= width) g.start + g.len else g.start;
        remaining -= width;
    }
    return text.len;
}

pub fn handleMouseEvent(l0: std.mem.Allocator, vx: *vaxis.Vaxis, state: *TuiAppState, mouse: vaxis.Mouse) !void {
    try handleMouseEventWithClient(l0, vx, null, state, mouse);
}

pub fn handleMouseEventWithClient(
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    client_opt: ?*serve.Client,
    state: *TuiAppState,
    mouse: vaxis.Mouse,
) !void {
    if (state.preview != null) return;
    if (!state.mouse_enabled) {
        state.clearMousePress();
        return;
    }
    state.last_mouse_col = mouse.col;
    state.last_mouse_row = mouse.row;

    if (mouse.type == .motion) {
        if (state.mouse_press_col != null and state.mouse_press_row != null) {
            if (mouse.col != state.mouse_press_col.? or mouse.row != state.mouse_press_row.?) {
                state.mouse_drag_moved = true;
            }
        }
        // The pending frame will recompute hover at the new coordinates.
        if (state.pending_resize != null) return;
        const previous = vx.screen.mouse_shape;
        state_mod.recomputeHoverAtLastMousePos(vx, state);
        if (previous != vx.screen.mouse_shape) state.immediate_render_needed = true;
        return;
    }

    if (state.editingProviderSetup() and mouse.button != .left) return;
    const wheel = mouse.button == .wheel_up or mouse.button == .wheel_down;
    if (wheel and state.reconcile_review != null) {
        if (client_opt) |client| {
            var sink: std.Io.Writer = .fixed(&.{});
            try handleKeyPressInner(l0, vx, &sink, client, state, .{ .codepoint = if (mouse.button == .wheel_up) vaxis.Key.up else vaxis.Key.down });
            state.immediate_render_needed = true;
        }
        return;
    }
    if (wheel and state.focus_layout and state.rewind_panel_open and state.rewind_step != .pick_turn) {
        if (state.rewind_confirm) return;
        const old = state.rewind_scope;
        state.rewind_scope = if (mouse.button == .wheel_up) old -| 1 else @min(old + 1, 2);
        if (old != state.rewind_scope) state.immediate_render_needed = true;
        return;
    }
    if (wheel and state.focus_layout and state.popup_rect.active and !state.isModalOpen() and
        (isSlashPopupOpen(state) or isAtPopupOpen(state) or isSlashArgPopupOpen(state)))
    {
        if (state.completion_visible_rows == 0) return;
        const vp = if (isSlashPopupOpen(state)) &state.slash_popup_vp else if (isAtPopupOpen(state)) &state.at_popup_vp else &state.slash_arg_vp;
        const old = vp.selected;
        if (mouse.button == .wheel_up) vp.moveUp(state.completion_visible_rows) else vp.moveDown(state.completion_visible_rows);
        if (old != vp.selected) state.immediate_render_needed = true;
        return;
    }

    switch (mouse.button) {
        .left => if (mouse.type == .press) {
            state.mouse_press_col = mouse.col;
            state.mouse_press_row = mouse.row;
            state.mouse_drag_moved = false;
            if (hitForMousePos(state, mouse.row, mouse.col)) |hit| {
                const ucol: u16 = @intCast(mouse.col);
                if (mouse.mods.ctrl or mouse.mods.alt) {
                    if (hit.linkHitAt(ucol)) |lk| {
                        if (lk.truncated) {
                            state.setNotice("URI too long (>512B); cannot open");
                        } else {
                            openUriWithSystemDefault(l0, state, lk.uriSlice());
                        }
                        state.immediate_render_needed = true;
                        return;
                    }
                }
            }
        } else if (mouse.type == .release) {
            const was_drag = state.mouse_drag_moved or
                state.mouse_press_col == null or
                state.mouse_press_row == null or
                state.mouse_press_col.? != mouse.col or
                state.mouse_press_row.? != mouse.row;
            state.clearMousePress();
            if (!was_drag and !mouse.mods.ctrl and !mouse.mods.alt) {
                const target = state_mod.mouseTarget(state, mouse.row, mouse.col);
                switch (target) {
                    .none => {},
                    .reference => {
                        if (state.focus_key != null) leaveInspection(state);
                        try insertSanitizedText(l0, state, "@");
                        if (client_opt) |client| maybeRefreshAtWorkspaceFiles(l0, client, state);
                        state.immediate_render_needed = true;
                    },
                    .control => |hit| return activatePanelControl(l0, vx, client_opt, state, hit),
                    .composer, .commands => {
                        if (state.focus_key != null) leaveInspection(state);
                        if (target == .commands) {
                            try insertSanitizedText(l0, state, "/");
                        } else {
                            state.cursor = composerOffsetAt(vx.window(), state, @intCast(mouse.row), @intCast(mouse.col)) orelse return;
                            if (client_opt) |client| maybeRefreshAtWorkspaceFiles(l0, client, state);
                        }
                        state.immediate_render_needed = true;
                    },
                    .complete => |index| {
                        if (isAtPopupOpen(state)) {
                            try completeReference(l0, state, index);
                        } else if (isSlashArgPopupOpen(state)) {
                            var arena = std.heap.ArenaAllocator.init(l0);
                            defer arena.deinit();
                            const ctx = findActiveSlashArgContext(state.composer.items).?;
                            const opts = try collectSlashArgOptions(arena.allocator(), state, ctx);
                            if (index < opts.len) try completeArgument(l0, state, ctx.cmd_name, opts[index].value);
                        } else {
                            const menu = state_mod.CommandMenu.collect(state);
                            if (index < menu.len) try completeCommand(l0, client_opt, state, menu.items[index]);
                        }
                        state.immediate_render_needed = true;
                    },
                    .panel_tab => |tab| {
                        switchPanelTab(l0, client_opt, state, tab);
                        state.immediate_render_needed = true;
                    },
                    .setting => |id| {
                        state.panel.config_vp.selected = id.idx();
                        const control_start = state.modal_rect.x1 -| (1 + Layout.setting_controls_width);
                        if (client_opt != null and state.canStepSetting(id) and mouse.col >= control_start) {
                            const delta: i8 = if (mouse.col < control_start + Layout.setting_controls_width / 2) -1 else 1;
                            try stepSetting(l0, client_opt.?, state, id, delta);
                        } else try openSetting(l0, state, id);
                        state.immediate_render_needed = true;
                    },
                    .picker => |index| {
                        // Browsing a value, including a theme, never persists it.
                        if (index < state.cfg_picker.?.vp.total_items) {
                            state.confirm_remove = false;
                            state.cfg_picker.?.vp.selected = index;
                            previewConfigPicker(l0, state);
                        }
                    },
                    .settings => {
                        openSettings(state);
                        state.immediate_render_needed = true;
                    },
                    .sidebar => {
                        toggleSidebar(state);
                        state.immediate_render_needed = true;
                    },
                    .metrics => {
                        state.metric_index = null;
                        state.panel.openTab(.context);
                        if (client_opt) |c| sendContextStatsRpc(c, state);
                        state.immediate_render_needed = true;
                    },
                    .transcript => |hit| {
                        if (hit.review_turn) |turn| {
                            const starts = state.md.turn_starts.items;
                            const end = if (turn < starts.len) starts[turn] else state.md.lines.items.len;
                            if (turn > 0 and turn <= starts.len) {
                                // A click is scoped to this transcript turn, unlike /diff.
                                var line = end;
                                while (line > starts[turn - 1]) {
                                    line -= 1;
                                    if (!state.md.lines.items[line].hasReviewDiff()) continue;
                                    state.review_line = state.reviewIndex(line);
                                    state.review_offset = 0;
                                    state.immediate_render_needed = true;
                                    break;
                                }
                            }
                            return;
                        }
                        if (hit.fold_key) |fk| {
                            // A click must not leave Enter bound to a different step.
                            if (state.focus_key != fk or hit.no_focus) {
                                state.focus_key = null;
                                state.follow_before_inspect = false;
                            }
                            try layout_mod.toggleBlockAt(l0, state, fk, hit.fold_is_folded, hit.source_id);
                            state.immediate_render_needed = true;
                            return;
                        }
                        if (hit.linkHitAt(@intCast(mouse.col)) != null) {
                            state.setNotice(state.language().text("Ctrl+click to open link", "按住 Ctrl 点击打开链接"));
                            state.immediate_render_needed = true;
                        }
                    },
                }
            }
        },
        .wheel_up => {
            if (state.pending_question != null or state.pending_approval != null) return;
            if (state.agents_modal_open) {
                const prev_sel = state.agents_vp.selected;
                const prev_off = state.agents_vp.scroll_offset;
                state.agents_vp.total_items = 1 + state.subagents.items.len;
                state.agents_vp.moveUp(Layout.slash_popup_max_rows);
                if (state.agents_vp.selected != prev_sel or state.agents_vp.scroll_offset != prev_off) {
                    state.immediate_render_needed = true;
                }
                return;
            }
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
                    if (state.cfg_picker != null) return moveConfigPicker(l0, state, true, false);
                    const prev = state.panel.config_vp;
                    if (state.focus_layout) state.panel.moveSetting(true, false) else state.panel.config_vp.moveUp(state.panel.bodyRows());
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
            if (state.child_view.active) {
                if (state.child_view.timeline_vp.total_items > state.last_body_rows) {
                    const prev_auto = state.child_view.auto_scroll;
                    const prev_off = state.child_view.timeline_vp.scroll_offset;
                    state.child_view.timeline_vp.scrollBy(-Layout.mouse_scroll_step, state.last_body_rows);
                    if (state.child_view.timeline_vp.scroll_offset + state.last_body_rows < state.child_view.timeline_vp.total_items) {
                        state.child_view.auto_scroll = false;
                    }
                    if (state.child_view.auto_scroll != prev_auto or state.child_view.timeline_vp.scroll_offset != prev_off) {
                        state.immediate_render_needed = true;
                    }
                }
                return;
            }
            if (state.timeline_vp.total_items > state.last_body_rows) {
                const prev_auto = state.auto_scroll;
                const prev_off = state.timeline_vp.scroll_offset;
                state.timeline_vp.scrollBy(-Layout.mouse_scroll_step, state.last_body_rows);
                if (state.timeline_vp.scroll_offset + state.last_body_rows < state.timeline_vp.total_items) {
                    state.auto_scroll = false;
                }
                if (state.auto_scroll != prev_auto or state.timeline_vp.scroll_offset != prev_off) {
                    state.immediate_render_needed = true;
                    state_mod.recomputeHoverAtLastMousePos(vx, state);
                }
            }
            maybeTriggerOlderMessagesLoad(l0, client_opt, state);
        },
        .wheel_down => {
            if (state.pending_question != null or state.pending_approval != null) return;
            if (state.agents_modal_open) {
                const prev_sel = state.agents_vp.selected;
                const prev_off = state.agents_vp.scroll_offset;
                state.agents_vp.total_items = 1 + state.subagents.items.len;
                state.agents_vp.moveDown(Layout.slash_popup_max_rows);
                if (state.agents_vp.selected != prev_sel or state.agents_vp.scroll_offset != prev_off) {
                    state.immediate_render_needed = true;
                }
                return;
            }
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
                    if (state.cfg_picker != null) return moveConfigPicker(l0, state, false, false);
                    const prev = state.panel.config_vp;
                    if (state.focus_layout) state.panel.moveSetting(false, false) else state.panel.config_vp.moveDown(state.panel.bodyRows());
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
            if (state.child_view.active) {
                const prev_auto = state.child_view.auto_scroll;
                const prev_off = state.child_view.timeline_vp.scroll_offset;
                state.child_view.timeline_vp.scrollBy(Layout.mouse_scroll_step, state.last_body_rows);
                if (state.child_view.timeline_vp.total_items <= state.last_body_rows or
                    state.child_view.timeline_vp.scroll_offset + state.last_body_rows >= state.child_view.timeline_vp.total_items)
                {
                    state.child_view.auto_scroll = true;
                    state.child_view.scroll_anchor = null;
                }
                if (state.child_view.auto_scroll != prev_auto or state.child_view.timeline_vp.scroll_offset != prev_off) {
                    state.immediate_render_needed = true;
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
                state.scroll_anchor = null;
            }
            if (state.auto_scroll != prev_auto or state.timeline_vp.scroll_offset != prev_off) {
                state.immediate_render_needed = true;
                state_mod.recomputeHoverAtLastMousePos(vx, state);
            }
        },
        else => {},
    }
}

fn activatePanelControl(l0: std.mem.Allocator, vx: *vaxis.Vaxis, client_opt: ?*serve.Client, state: *TuiAppState, hit: state_mod.PanelHit) !void {
    if (state.pending_question != null and hit.kind != .question) return;
    if (state.pending_approval != null and state.pending_question == null and hit.kind != .approval) return;
    state.hit_count = 0;
    state.immediate_render_needed = true;
    if (hit.kind == .timeline and state.panel.open and state.panel.timeline_nested and state.reconcile_review == null) {
        if (hit.index) |index| state.panel.timeline_vp.selected = index;
        if (hit.key == vaxis.Key.escape) {
            if (state.direct_command_picker) closeDataPanel(l0, state) else {
                undoTimelinePreview(state);
                state.panel.openTab(.config);
            }
        } else try handleTimelinePanelKey(l0, state, .{ .codepoint = hit.key });
        return;
    }
    const client = client_opt orelse return;
    // No mouse selection grants permission or discards a turn.
    // Only an explicit footer action dispatches a submit key.
    switch (hit.kind) {
        .timeline => return,
        .question => {
            const pq = if (state.pending_question) |*q| q else return;
            if (hit.request != std.hash.Wyhash.hash(0, pq.questionId()) or pq.submit_state == .submitting) return;
            if (hit.index) |i| {
                if (i > pq.options.items.len or pq.other_active) return;
                pq.selected_idx = i;
                pq.vp.selected = i;
                if (pq.multi_select and i < pq.options.items.len) try pq.toggleOptionChecked(l0, i);
                return;
            }
        },
        .approval => {
            const ap = if (state.pending_approval) |*a| a else return;
            if (state.pending_question != null or ap.approval_id != hit.request or ap.submit_state == .submitting) return;
            if (hit.index) |i| {
                if (!ap.deny_note_active) ap.selected_opt = @intCast(i);
                return;
            }
        },
        else => {
            if (state.pending_question != null or state.pending_approval != null) return;
            switch (hit.kind) {
                .rewind => {
                    if (!state.rewind_panel_open or hit.request != @backingInt(state.rewind_step)) return;
                    if (hit.index) |i| {
                        if (state.rewind_step == .pick_turn and i < state.rewind_turns.items.len) state.rewind_vp.selected = i;
                        if (state.rewind_step == .pick_mode and !state.rewind_confirm) state.rewind_scope = @intCast(i);
                        return;
                    }
                },
                .review => if (state.review_line == null or state.rewind_panel_open) return,
                .reconcile => {
                    const r = if (state.reconcile_review) |*review| review else return;
                    if (hit.index) |i| {
                        if (!r.confirming and i < state.unknown_calls.items.len and r.index != i) {
                            l0.free(r.note);
                            r.note = "";
                            r.index = i;
                        }
                        return;
                    }
                },
                .picker => if (state.cfg_picker == null) return,
                .connection => {
                    if (!state.editingProviderSetup() or hit.request != @backingInt(state.provider_setup)) return;
                    if (hit.index) |i| {
                        if (state.provider_setup == .choice) state.connection.preset = i;
                        if (state.provider_setup == .models) state.connection.selected = i;
                        return;
                    }
                },
                else => unreachable,
            }
        },
    }
    // Modal keys only change UI state or issue RPCs. The outer
    // event loop handles terminal color changes for mouse input.
    var sink: std.Io.Writer = .fixed(&.{});
    try handleKeyPressInner(l0, vx, &sink, client, state, .{ .codepoint = hit.key });
}

fn undoTimelinePreview(state: *TuiAppState) void {
    if (state.timeline_before_edit) |snapshot| {
        state.timeline_prefs = snapshot.prefs;
        state.timeline_prefs_dirty = snapshot.dirty;
        state.setGlobalDetailFold(snapshot.fold);
        state.bumpTimelinePrefs();
        state.timeline_before_edit = null;
    }
}

fn validProviderAddress(address: []const u8) bool {
    if (std.mem.indexOfAny(u8, address, " \r\n\t") != null) return false;
    const uri = std.Uri.parse(address) catch return false;
    const host = uri.host orelse return false;
    return !host.isEmpty() and (std.mem.eql(u8, uri.scheme, "http") or std.mem.eql(u8, uri.scheme, "https")) and
        uri.user == null and uri.password == null and uri.query == null and uri.fragment == null;
}

fn handleConnectionKey(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, key: vaxis.Key) !void {
    const form = &state.connection;
    const step = state.provider_setup;
    const enter = key.matches(vaxis.Key.enter, .{});
    const up = key.matches(vaxis.Key.up, .{});
    const down = key.matches(vaxis.Key.down, .{});
    const tab = key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.tab, .{ .shift = true });
    if (step == .saving) return;
    if (key.matches(vaxis.Key.escape, .{})) {
        switch (step) {
            .choice => if (form.from_settings) {
                form.deinit(l0);
                state.provider_setup = .deferred;
            } else closeDataPanel(l0, state),
            .name, .rename => {
                form.deinit(l0);
                state.provider_setup = .configured;
            },
            .address, .key => {
                if (step == .key and form.preset == 0) {
                    state.connectionStep(.address);
                } else if (form.adding) {
                    form.clearKey();
                    state.connectionStep(.name);
                } else if (form.editing) {
                    form.deinit(l0);
                    state.provider_setup = .configured;
                } else {
                    form.clearKey();
                    state.connectionStep(.choice);
                }
            },
            .failed, .checking, .models, .manual => {
                state.req_provider_probe = null;
                state.connectionStep(.key);
            },
            else => {},
        }
        return;
    }
    switch (step) {
        .name => if (enter) {
            const id = form.target.items;
            form.problem = .name;
            if (id.len == 0 or id.len > 64 or std.mem.eql(u8, id, "all")) return;
            for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return;
            for (state.providers.items) |p| if (std.mem.eql(u8, p.id, id)) {
                form.problem = .duplicate;
                return;
            };
            return state.connectionStep(.address);
        },
        .rename => if (enter) {
            if (form.query.items.len > 96) {
                form.problem = .name;
                return;
            }
            try manageProvider(l0, client, state, form.target.items, null, form.query.items, false);
            state.connectionStep(.saving);
            return;
        },
        .choice => {
            const count = @TypeOf(form.*).urls.len;
            if (up or down) form.preset = (form.preset + if (up) count - 1 else 1) % count;
            if (enter) state.connectionStep(if (form.preset == 0) .address else .key);
            return;
        },
        .address => if (enter or tab or down) {
            if (form.url().len > state.base_url_buf.len or !validProviderAddress(form.url())) {
                form.problem = .url;
                return;
            }
            state.connectionStep(.key);
            return;
        },
        .key => {
            if ((tab or up) and form.preset == 0) return state.connectionStep(.address);
            if (enter) {
                if ((form.preset != 0 and !state.reuseKey() and form.secret().len == 0) or std.mem.eql(u8, form.secret(), "none")) {
                    form.problem = .key;
                    return;
                }
                return rpc.requestConnection(l0, client, state, null);
            }
        },
        .failed => {
            if (enter) return rpc.requestConnection(l0, client, state, null);
            if (tab) state.connectionStep(if (form.preset == 0 and form.problem != .auth) .address else .key);
            return;
        },
        .models => {
            if (up or down) {
                const n = form.count();
                if (n > 0) form.selected = (form.selected + if (up) n - 1 else 1) % n;
                return;
            }
            if (enter) return rpc.requestConnection(l0, client, state, form.selectedId() orelse return);
        },
        .manual => if (enter) {
            const model = std.mem.trim(u8, form.query.items, " \t\r\n");
            if (model.len == 0 or model.len > 128) {
                form.problem = .model;
                return;
            }
            return rpc.requestConnection(l0, client, state, model);
        },
        else => return,
    }
    return editPickerText(l0, state, key);
}

fn editPickerText(l0: std.mem.Allocator, state: *TuiAppState, key: vaxis.Key) !void {
    const form = &state.connection;
    const step = state.provider_setup;
    const buf = if (state.modelSearchOpen()) &form.query else state.connectionInput() orelse return;
    const pos = form.cursor;
    if (key.matches(vaxis.Key.left, .{})) {
        form.cursor = prevUtf8Boundary(buf.items, pos);
    } else if (key.matches(vaxis.Key.right, .{})) {
        form.cursor = nextUtf8Boundary(buf.items, pos);
    } else if (key.matches(vaxis.Key.home, .{}) or key.matches('a', .{ .ctrl = true })) {
        form.cursor = 0;
    } else if (key.matches(vaxis.Key.end, .{}) or key.matches('e', .{ .ctrl = true })) {
        form.cursor = buf.items.len;
    } else if (key.matches(vaxis.Key.backspace, .{}) or key.matches(vaxis.Key.delete, .{}) or key.matches('u', .{ .ctrl = true })) {
        const all = key.mods.ctrl;
        const start = if (all) 0 else if (key.codepoint == vaxis.Key.backspace) prevUtf8Boundary(buf.items, pos) else pos;
        const end = if (all) buf.items.len else if (key.codepoint == vaxis.Key.delete) nextUtf8Boundary(buf.items, pos) else pos;
        if (step == .address and start != end) form.clearKey();
        const len = buf.items.len - (end - start);
        std.mem.copyForwards(u8, buf.items[start..len], buf.items[end..]);
        @memset(buf.items[len..], 0);
        buf.items.len = len;
        form.cursor = start;
        form.problem = .none;
        form.selected = 0;
        if (state.modelSearchOpen()) state.rebuildModelChoices(l0, null);
    } else if (!key.mods.ctrl and !key.mods.alt) {
        if (key.text) |txt| {
            if (txt.len > 0 and isAllowedInlineByte(txt[0])) return insertSanitizedText(l0, state, txt);
        }
        if (isPrintableUnicodeScalar(key.codepoint)) {
            var bytes: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(key.codepoint, &bytes) catch return;
            try insertSanitizedText(l0, state, bytes[0..len]);
        }
    }
}

fn closeDataPanel(l0: std.mem.Allocator, state: *TuiAppState) void {
    state.cancelReconcile(l0);
    if (state.panel.timeline_nested) undoTimelinePreview(state);
    if (state.editingProviderSetup()) {
        if (state.provider_setup == .saving) return;
        state.req_provider_probe = null;
        state.provider_setup = if (state.connection.editing) .configured else .deferred;
        state.connection.deinit(l0);
    }
    if (state.modelSearchOpen()) state.connection.deinit(l0);
    state.provider_detail = null;
    state.confirm_remove = false;
    state.cfg_picker = null;
    state.direct_command_picker = false;
    state.revertAllPreviews(l0);
    state.panel.open = false;
    state.metric_index = null;
    if (state.command_origin.text.items.len > 0) {
        if (state.composer.items.len == 0) {
            state.command_origin.exchange(state);
            state.slash_popup_vp = state.command_viewport;
        }
        state.command_origin.deinit(l0);
    }
    finishTimelineEdit(l0, state);
}

fn finishTimelineEdit(l0: std.mem.Allocator, state: *TuiAppState) void {
    if (state.timeline_before_edit) |snapshot| {
        if (!std.meta.eql(snapshot.prefs.detail, state.timeline_prefs.detail) or
            snapshot.fold != state.global_detail_fold) state.clearFoldOverrides();
        state.timeline_before_edit = null;
    }
    if (!state.timeline_prefs_dirty) return;
    if (state.flushTimelinePrefsToDisk(l0) and state.focus_layout) state.setFeedback(.transient, "Timeline saved");
}

pub fn handleKeyPress(
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    tty_w: *std.Io.Writer,
    client: *serve.Client,
    state: *TuiAppState,
    key: vaxis.Key,
) !void {
    state.hit_count = 0;
    const cancelling_text_send = state.unknown_slash_confirm_hash != 0 and key.matches(vaxis.Key.escape, .{});
    // Keep an unedited completion through navigation or a draft exchange,
    // but never resurrect it when the same bytes are typed again.
    defer if (state.completed_action) |name| {
        const text = state.composer.items;
        if (text.len != name.len + 2 or text[0] != '/' or text[text.len - 1] != ' ' or
            !std.mem.eql(u8, text[1 .. text.len - 1], name)) state.completed_action = null;
    };
    if (!key.matches(vaxis.Key.enter, .{})) state.cancelSlashConfirmation();
    if (state.preview != null) {
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('i', .{ .alt = true }) or key.matches('q', .{})) state.preview = null;
        return;
    }
    if (state.focus_layout and cancelling_text_send and !state.isModalOpen()) {
        state.clearComposerDraft(l0);
        return;
    }
    if (state.req_attachment != null and key.matches(vaxis.Key.escape, .{})) {
        state.req_attachment = null;
        return;
    }
    if (!key.matches('i', .{ .alt = true })) state.clearNoticeIf(state.imageHintText());
    const followed_background = state.usesTerminalBackground();
    if (state.editing_queue and key.matches('c', .{ .ctrl = true }) and !state.isModalOpen()) {
        state.clearComposerDraft(l0);
        state.queue_draft.exchange(state);
        state.editing_queue = false;
        if (state.queue_recovery_pending and !state.queue_auto_paused) try rpc.restorePausedQueue(l0, state);
        rpc.requestQueue(client, state);
        return;
    }
    try handleKeyPressInner(l0, vx, tty_w, client, state, key);
    if (state.focus_key != null and state.completingDraft()) leaveInspection(state);
    syncSlashArgLivePreview(l0, state);
    if (!followed_background and state.usesTerminalBackground()) {
        vx.queryColor(tty_w, .bg) catch {};
    }
}

fn handleKeyPressInner(
    l0: std.mem.Allocator,
    vx: *vaxis.Vaxis,
    tty_w: *std.Io.Writer,
    client: *serve.Client,
    state: *TuiAppState,
    key: vaxis.Key,
) !void {
    // Ctrl+C: clear focused input first -> interrupt if running -> double Ctrl+C exits
    if (key.matches('c', .{ .ctrl = true })) {
        if (state.pending_question) |*pq| {
            if (pq.other_active and pq.submit_state != .submitting and pq.other_len > 0) {
                @memset(&pq.other_buf, 0);
                pq.other_len = 0;
                state.ctrl_c_armed = false;
                state.setNotice("input cleared");
                return;
            }
        } else if (state.pending_approval) |*ap| {
            if (ap.deny_note_active and ap.submit_state != .submitting and ap.deny_note_len > 0) {
                @memset(&ap.deny_note_buf, 0);
                ap.deny_note_len = 0;
                state.ctrl_c_armed = false;
                state.setNotice("note cleared");
                return;
            }
        } else if (state.connectionInput()) |buf| {
            if (buf.items.len > 0) {
                if (state.provider_setup == .address) state.connection.clearKey();
                @memset(buf.items, 0);
                buf.clearRetainingCapacity();
                state.connection.cursor = 0;
                state.connection.selected = 0;
                state.connection.problem = .none;
                state.ctrl_c_armed = false;
                return;
            }
        } else if (!state.isModalOpen() and !state.queue.focused and state.focus_key == null and state.composer.items.len > 0) {
            state.clearComposerDraft(l0);
            state.ctrl_c_armed = false;
            state.setNotice("input cleared");
            return;
        }
        if (state.is_running) {
            rpc.sendTurnInterruptScopedRpc(l0, client, state, null, .whole_tree) catch {
                state.setNotice(state.language().text("Stop request failed", "停止请求发送失败"));
                return;
            };
            state.turn_interrupt_requested = true;
            state.queue_auto_paused = true;
            state.ctrl_c_armed = false;
            try restoreUnconfirmedSteers(l0, state);
            try state_mod.flushStreamPacer(l0, state);
            state.immediate_render_needed = true;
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
        if (pq.submit_state == .submitting) {
            state.setNotice("answer submitting...");
            return;
        }
        if (pq.submit_state == .failed) pq.submit_state = .pending;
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
                        if (pq.isOptionChecked(idx)) {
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
            return;
        }
        if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
            pq.vp.total_items = total_q_opts;
            pq.vp.selected = @min(pq.selected_idx, total_q_opts - 1);
            pq.vp.moveUpWrap(Layout.slash_popup_max_rows);
            pq.selected_idx = pq.vp.selected;
            return;
        }
        if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
            pq.vp.total_items = total_q_opts;
            pq.vp.selected = @min(pq.selected_idx, total_q_opts - 1);
            pq.vp.moveDownWrap(Layout.slash_popup_max_rows);
            pq.selected_idx = pq.vp.selected;
            return;
        }
        if (key.matches(' ', .{}) and !key.mods.ctrl and !key.mods.alt) {
            if (pq.selected_idx < pq.options.items.len) {
                if (pq.multi_select) {
                    try pq.toggleOptionChecked(l0, pq.selected_idx);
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
                    if (pq.isOptionChecked(idx)) {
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
            return;
        }
        return;
    }

    // Priority modal capture 2: tool Approval / Escalation modal
    if (state.pending_approval != null) {
        var ap = &state.pending_approval.?;
        if (ap.submit_state == .submitting) {
            state.setNotice("approval submitting...");
            return;
        }
        if (ap.submit_state == .failed) ap.submit_state = .pending;

        const is_presented = (state.presented_approval_id != null and state.presented_approval_id.? == ap.approval_id and
            (state.presented_approval_seq == null or state.presented_approval_seq.? == ap.instance_seq));
        if (!is_presented) {
            if (!key.mods.ctrl and !key.mods.alt) {
                if (key.matches('n', .{}) or key.matches(vaxis.Key.escape, .{})) {
                    try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "deny", null);
                    return;
                }
                if (key.matches(vaxis.Key.enter, .{}) or key.matches('y', .{}) or key.matches('a', .{})) {
                    state.setNotice("approval pending display (n/Esc deny)");
                    return;
                }
            }
            return;
        }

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
                return;
            }
            if (key.matches('a', .{}) and !ap.is_escalation) {
                try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "allow_session", null);
                return;
            }
            if (key.matches('n', .{}) or key.matches(vaxis.Key.escape, .{})) {
                try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "deny", null);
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
                        0 => try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "allow_once", null),
                        1 => try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "deny", null),
                        else => ap.deny_note_active = true,
                    }
                } else {
                    switch (ap.selected_opt) {
                        0 => try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "allow_once", null),
                        1 => try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "allow_session", null),
                        2 => try sendApprovalResolveRpc(l0, client, state, ap.approval_id, "deny", null),
                        else => ap.deny_note_active = true,
                    }
                }
                return;
            }
        }
        return;
    }

    // Priority modal capture 3: bottom-docked /agents session tree modal
    if (state.agents_modal_open) {
        if (key.matches(vaxis.Key.escape, .{}) or (key.matches('q', .{}) and !key.mods.ctrl and !key.mods.alt)) {
            state.agents_modal_open = false;
            return;
        }
        state.agents_vp.total_items = 1 + state.subagents.items.len;
        if (key.matches(vaxis.Key.up, .{}) or (key.matches('k', .{}) and !key.mods.ctrl and !key.mods.alt)) {
            state.agents_vp.moveUpWrap(Layout.slash_popup_max_rows);
            return;
        }
        if (key.matches(vaxis.Key.down, .{}) or (key.matches('j', .{}) and !key.mods.ctrl and !key.mods.alt)) {
            state.agents_vp.moveDownWrap(Layout.slash_popup_max_rows);
            return;
        }
        if (key.matches('r', .{}) and !key.mods.ctrl and !key.mods.alt) {
            rpc.sendSessionChildrenRpc(client, state);
            state.setNotice("refreshing agents...");
            return;
        }
        if ((key.matches('x', .{}) or key.matches('c', .{})) and !key.mods.ctrl and !key.mods.alt) {
            if (state.agents_vp.selected > 0 and state.agents_vp.selected <= state.subagents.items.len) {
                const sub = state.subagents.items[state.agents_vp.selected - 1];
                if (sub.status.isActive()) {
                    try rpc.sendTurnInterruptRpc(l0, client, state, sub.session_id);
                    state.setNotice("interrupting child agent...");
                } else {
                    state.setNotice("selected agent is not active");
                }
            }
            return;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            if (state.agents_vp.selected == 0) {
                state.exitChildView(l0);
                state.agents_modal_open = false;
                state.setNotice("returned to root session");
            } else if (state.agents_vp.selected <= state.subagents.items.len) {
                const sub = state.subagents.items[state.agents_vp.selected - 1];
                state.enterChildView(l0, sub);
                try rpc.sendChildMessagesRpc(l0, client, state, sub.session_id);
                state.agents_modal_open = false;
                state.setNotice("inspecting child session (read-only)");
            }
            return;
        }
        return;
    }

    // Priority modal capture 4: bottom-docked Rewind panel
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
                    state.rewind_scope = 0;
                    if (state.focus_layout) rpc.requestRestorePreview(client, state, target.turn_idx);
                } else if (state.focus_layout or (target.turn_idx == 0 and active_turn_count > 0)) {
                    state.rewind_step = .confirm_chat;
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

        if (state.rewind_step == .confirm_chat) {
            if (key.matches(vaxis.Key.escape, .{}) or
                (!key.mods.ctrl and !key.mods.alt and (key.matches('n', .{}) or key.matches('q', .{}))))
            {
                state.rewind_step = .pick_turn;
                return;
            }
            if (key.matches(vaxis.Key.enter, .{}) or
                (!key.mods.ctrl and !key.mods.alt and key.matches('y', .{})))
            {
                if (state.rewind_vp.selected >= state.rewind_turns.items.len) return;
                const target = state.rewind_turns.items[state.rewind_vp.selected];
                if (target.kind != .turn) return;
                try sendSessionRewindRpc(l0, client, state, target.turn_idx, false);
                state.rewind_panel_open = false;
                state.rewind_step = .pick_turn;
                state.rewind_restore_files = false;
                state.setNotice("rewinding...");
                return;
            }
            return;
        }

        if (state.focus_layout) {
            const n = state.rewind_vp.selected;
            if (n >= state.rewind_turns.items.len) return;
            const target = state.rewind_turns.items[n];
            if (key.matches(vaxis.Key.escape, .{})) {
                if (state.rewind_confirm) state.rewind_confirm = false else state.rewind_step = .pick_turn;
                return;
            }
            if (key.matches('r', .{})) {
                rpc.requestRestorePreview(client, state, target.turn_idx);
                return;
            }
            if (!state.rewind_confirm) {
                if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{}))
                    state.rewind_scope = if (state.rewind_scope == 0) 2 else state.rewind_scope - 1;
                if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{}))
                    state.rewind_scope = if (state.rewind_scope == 2) 0 else state.rewind_scope + 1;
                if (!key.mods.ctrl and !key.mods.alt and key.codepoint >= '1' and key.codepoint <= '3')
                    state.rewind_scope = @intCast(key.codepoint - '1');
            }
            if (!key.matches(vaxis.Key.enter, .{})) return;
            const files = state.rewind_scope != 0;
            if (files and (!state.restore_preview.ready or state.restore_preview.conflict)) return;
            if (!state.rewind_confirm) {
                state.rewind_confirm = true;
                return;
            }
            try sendSessionRewindRpc(l0, client, state, target.turn_idx, files);
            state.rewind_panel_open = false;
            state.rewind_step = .pick_turn;
            if (state.req_session_rewind != null) state.setNotice(state.language().text("Rewinding…", "正在回退…"));
            return;
        }
        // Classic two-option picker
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

    if (state.review_line) |i| {
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('d', .{ .ctrl = true })) state.review_line = null;
        if (key.matches(vaxis.Key.up, .{})) state.review_offset -|= 1;
        if (key.matches(vaxis.Key.down, .{})) state.review_offset +|= 1;
        if (key.matches(vaxis.Key.left, .{})) selectReview(state, 0, i, false);
        if (key.matches(vaxis.Key.right, .{})) selectReview(state, i + 1, state.reviewLen(), true);
        if (key.matches('r', .{}) and !state.is_running) openRewindPanel(l0, client, state);
        return;
    }
    if ((state.focus_layout or (state.queue.focused and !state.isModalOpen())) and !state.panel.open) {
        if (!state.queue.focused and key.matches('d', .{ .ctrl = true })) {
            selectReview(state, 0, state.reviewLen(), false);
            return;
        }
        if (!state.editing_queue and key.matches('z', .{ .ctrl = true }) and state.removed_queue != null) {
            const item = state.removed_queue.?;
            if (!state.durable_queue and (state.is_running or state.queue_waiting)) {
                const idx = @min(state.removed_index, state.queue.items.items.len);
                try state.queue.items.insert(l0, idx, item);
                state.queue.viewport.total_items = state.queue.items.items.len;
                state.queue.viewport.selected = idx;
                state.queue.viewport.ensureVisible(Layout.queue_visible_rows);
                state.queue.focused = true;
                state.queue_action = .follow_up;
            } else {
                try comp.appendDraftBlock(&state.composer, l0, item.text);
                state.cursor = state.composer.items.len;
                item.deinit(l0);
            }
            state.removed_queue = null;
            return;
        }
        if (state.queue.focused and state.queue.items.items.len > 0) {
            const q = &state.queue;
            const idx = @min(q.viewport.selected, q.items.items.len - 1);
            const selected = &q.items.items[idx];
            const esc = key.matches(vaxis.Key.escape, .{});
            const enter = key.matches(vaxis.Key.enter, .{});
            if (state.req_queue_change != null) return;
            if (state.editing_queue) {
                if (esc or enter) {
                    if (enter) {
                        const replacement = try state.expandedComposer(l0);
                        if (std.mem.trim(u8, replacement, " \t\r\n").len == 0) {
                            l0.free(replacement);
                            return;
                        }
                        if (state.durable_queue) {
                            defer l0.free(replacement);
                            rpc.changeQueue(l0, client, state, "queue/edit", selected.server_id, null, replacement) catch |err| {
                                if (err != error.PromptWriteFailed) return err;
                                state.setNotice(state.language().text("Queue update failed, draft preserved", "队列更新失败，已保留草稿"));
                                return;
                            };
                            try state.rememberLocalQueuedPrompt(l0, replacement);
                            return;
                        }
                        l0.free(selected.text);
                        selected.text = replacement;
                    }
                    state.clearComposerDraft(l0);
                    state.queue_draft.exchange(state);
                    state.editing_queue = false;
                    if (state.queue_recovery_pending and !state.queue_auto_paused) try rpc.restorePausedQueue(l0, state);
                    rpc.requestQueue(client, state);
                    return;
                }
                if (key.mods.alt or key.codepoint == vaxis.Key.enter or key.codepoint == vaxis.Key.up or key.codepoint == vaxis.Key.down) return;
                return handleComposerKey(l0, vx, tty_w, client, state, key);
            }
            if (esc or key.matches('q', .{ .ctrl = true })) {
                if (state.queue_action != .follow_up and esc) {
                    state.queue_action = .follow_up;
                    state.queue_cancel_id = 0;
                    state.queue_cancel_digest = null;
                    return;
                }
                q.focused = false;
                state.queue_action = .follow_up;
                state.queue_cancel_id = 0;
                state.queue_cancel_digest = null;
                if (state.queue_waiting) try rpc.resumeQueue(l0, client, state);
                return;
            }
            if (key.matches(vaxis.Key.tab, .{})) {
                const can_steer = state.is_running and !(state.durable_queue and (state.awaiting_turn_start or state.queue_turn_id == 0));
                state.queue_action = if (can_steer) state.queue_action.next() else if (state.queue_action == .cancel) .follow_up else .cancel;
                state.queue_cancel_id = if (state.queue_action == .cancel) selected.server_id else 0;
                state.queue_cancel_digest = if (state.queue_action == .cancel) state_mod.TuiAppState.queueItemDigest(selected) else null;
                return;
            }
            if (key.matches(vaxis.Key.delete, .{})) {
                state.queue_action = .cancel;
                state.queue_cancel_id = selected.server_id;
                state.queue_cancel_digest = state_mod.TuiAppState.queueItemDigest(selected);
                return;
            }
            if (key.matches('r', .{}) and (state.queue_auto_paused or state.queue_peer_held) and !state.is_running) {
                if (!state.durable_queue) {
                    state.queue_auto_paused = false;
                    q.focused = false;
                    try rpc.resumeQueue(l0, client, state);
                    return;
                }
                for (q.items.items) |item| if (item.mode == .steer) {
                    state.setNotice(state.language().text("Select the stale Steer and press F to queue it", "选中过期插话，按 F 改为排队"));
                    return;
                };
                if (state.req_queue_list != null or state.req_queue_change != null) {
                    state.queue_resume_digest = state_mod.TuiAppState.queueItemsDigest(q);
                } else {
                    state.queue_resume_digest = null;
                    rpc.changeQueue(l0, client, state, "queue/resume", 0, null, null) catch |err| {
                        if (err != error.PromptWriteFailed) return err;
                        state.setNotice(state.language().text("Failed to resume queue", "恢复队列请求发送失败"));
                        return;
                    };
                }
                q.focused = false;
                return;
            }
            if (state.durable_queue and key.matches('f', .{}) and selected.mode == .steer) {
                rpc.changeQueue(l0, client, state, "queue/edit", selected.server_id, "follow_up", null) catch |err| {
                    if (err != error.PromptWriteFailed) return err;
                    state.setNotice(state.language().text("Failed to switch item to follow-up", "改为排队失败"));
                    return;
                };
                return;
            }
            if (enter and state.queue_action == .cancel) {
                if (state.durable_queue) {
                    const digest_ok = if (state.queue_cancel_digest) |d|
                        std.mem.eql(u8, &state_mod.TuiAppState.queueItemDigest(selected), &d)
                    else
                        false;
                    if (state.queue_cancel_id == 0 or selected.server_id != state.queue_cancel_id or !digest_ok) {
                        state.queue_action = .follow_up;
                        state.queue_cancel_id = 0;
                        state.queue_cancel_digest = null;
                        return;
                    }
                    const cancel_id = state.queue_cancel_id;
                    state.queue_cancel_id = 0;
                    state.queue_cancel_digest = null;
                    rpc.changeQueue(l0, client, state, "queue/remove", cancel_id, null, null) catch |err| {
                        if (err != error.PromptWriteFailed) return err;
                        state.queue_action = .follow_up;
                        state.setNotice(state.language().text("Failed to remove queued item", "移除排队消息失败"));
                        return;
                    };
                    return;
                }
                if (state.removed_queue) |removed| removed.deinit(l0);
                state.removed_queue = q.popSelected();
                state.removed_index = idx;
                state.queue_action = .follow_up;
                state.queue_cancel_id = 0;
                state.queue_cancel_digest = null;
                if (!q.focused) state.queue_waiting = false;
                state.setFeedback(.transient, "queued item removed");
                return;
            }
            if (key.matches(vaxis.Key.enter, .{ .alt = true }) or key.matches('s', .{}) or (enter and state.queue_action == .steer)) {
                if (!state.is_running) return;
                if (state.durable_queue) {
                    if (state.awaiting_turn_start or state.queue_turn_id == 0) {
                        state.setNotice(state.language().text("Waiting for current turn to start", "等待当前轮次启动"));
                        return;
                    }
                    if (cannotSteerImage(state, selected.text)) return;
                    state.queue_cancel_id = 0;
                    state.queue_cancel_digest = null;
                    rpc.changeQueue(l0, client, state, "queue/edit", selected.server_id, "steer", null) catch |err| {
                        if (err != error.PromptWriteFailed) return err;
                        state.setNotice(state.language().text("Failed to promote item to steer", "转为插话失败"));
                        return;
                    };
                    return;
                }
                state.submit_mode_override = .steer;
                defer state.submit_mode_override = null;
                if (!try submitOrQueuePrompt(l0, client, state, selected.text)) return;
                const sent = q.popSelected().?;
                sent.deinit(l0);
                state.queue_action = .follow_up;
                state.queue_cancel_id = 0;
                state.queue_cancel_digest = null;
                return;
            }
            if (enter) {
                if (state.durable_queue and state.queue_from_snapshot) {
                    rpc.requestQueue(client, state);
                    state.setNotice(state.language().text("Refreshing queue text...", "正在同步队列原文..."));
                    return;
                }
                state.queue_cancel_id = 0;
                state.queue_cancel_digest = null;
                try state.queue_draft.text.appendSlice(l0, selected.text);
                state.queue_draft.cursor = selected.text.len;
                state.queue_draft.exchange(state);
                try comp.restoreImageSpans(l0, state.composer.items, &state.accepted_at_spans);
                state.editing_queue = true;
                return;
            }
            if (key.matches(vaxis.Key.up, .{})) q.viewport.moveUpWrap(Layout.queue_visible_rows);
            if (key.matches(vaxis.Key.down, .{})) q.viewport.moveDownWrap(Layout.queue_visible_rows);
            state.queue_action = .follow_up;
            state.queue_cancel_id = 0;
            state.queue_cancel_digest = null;
            return;
        }
    }

    // Ctrl+P: toggle Command Data Panel (revert any active live preview & clear inline edit)
    if (key.matches('p', .{ .ctrl = true })) {
        if (state.panel.open) {
            closeDataPanel(l0, state);
        } else {
            openSettings(state);
        }
        return;
    }

    // Ctrl+L also recovers terminals that stopped sending focus reports.
    if (key.matches('l', .{ .ctrl = true })) {
        if (state.mouse_enabled) state.applied_mouse_enabled = null;
        state.invalidatePathCache();
        vx.queueRefresh();
        return;
    }

    if (state.editingProviderSetup()) return handleConnectionKey(l0, client, state, key);

    if (state.reconcile_review) |*review| {
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{}) or key.matches('n', .{})) {
            closeDataPanel(l0, state);
        } else if (review.confirming) {
            if (key.matches('y', .{}) and review.presented and !state.is_running and state.req_outcome_reconcile == null) {
                const note_txt = if (review.note.len > 0) review.note else "verified by user";
                const send_res = if (review.index < state.unknown_ops.items.len) blk: {
                    const op = state.unknown_ops.items[review.index];
                    const hop: ?[]const u8 = if (op.has_host_op_id) &op.host_op_id else null;
                    const sid: ?[]const u8 = if (op.has_session_id) op.session_id else null;
                    break :blk rpc.sendOutcomeReconcileOpRpc(
                        l0,
                        client,
                        state,
                        if (op.call_id.len > 0) op.call_id else null,
                        hop,
                        sid,
                        note_txt,
                    );
                } else blk: {
                    const id = state.unknown_calls.items[review.index];
                    break :blk sendOutcomeReconcileRpc(l0, client, state, id, note_txt);
                };
                send_res catch {
                    review.confirming = false;
                    return state.setNotice(state.language().text("Cannot submit review", "无法提交核对结果"));
                };
                state.command_origin.deinit(l0);
                closeDataPanel(l0, state);
                state.setNotice(state.language().text("Recording review…", "正在记录核对结果…"));
            }
        } else if (key.matches(vaxis.Key.enter, .{})) {
            review.confirming = true;
            review.presented = false;
        } else if (key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.down, .{})) {
            const n = state.unknown_calls.items.len;
            const next = (review.index + if (key.codepoint == vaxis.Key.up) n - 1 else @as(usize, 1)) % n;
            if (next != review.index) {
                // A note supplied for one call must never be applied to another.
                l0.free(review.note);
                review.note = "";
                review.index = next;
            }
        }
        return;
    }

    // Priority modal capture 4: Command Data Panel
    if (state.panel.open) {
        if (state.cfg_picker != null) {
            try handleConfigPickerKey(l0, client, state, key);
            return;
        }
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
            if (state.panel.timeline_nested and !state.direct_command_picker and key.matches(vaxis.Key.escape, .{})) {
                undoTimelinePreview(state);
                finishTimelineEdit(l0, state);
                state.panel.openTab(.config);
            } else closeDataPanel(l0, state);
            return;
        }
        const backwards = key.matches(vaxis.Key.tab, .{ .shift = true });
        if (state.focus_layout and state.panel.tab == .config and (backwards or key.matches(vaxis.Key.tab, .{}))) {
            state.panel.moveSetting(backwards, true);
            return;
        }
        if (state.panel.timeline_nested and (backwards or key.matches(vaxis.Key.tab, .{}))) {
            return handleTimelinePanelKey(l0, state, .{ .codepoint = if (backwards) vaxis.Key.up else vaxis.Key.down });
        }
        if (backwards or key.matches(vaxis.Key.tab, .{})) {
            if (state.focus_layout) return;
            if (backwards) state.panel.prevTab() else state.panel.nextTab();
            if (state.panel.tab != .timeline) finishTimelineEdit(l0, state);
            if (state.panel.tab == .jobs) sendJobsListRpc(client, state);
            if (state.panel.tab == .context) sendContextStatsRpc(client, state);
            return;
        }
        if (key.codepoint >= '1' and key.codepoint <= '6' and !key.mods.ctrl and !key.mods.alt) {
            if (state.focus_layout) {
                if (state.panel.tab != .config) return;
                // Compatibility shortcuts enter the same pages as /context,
                // /jobs, /status, /help and /timeline. No second set of tabs.
                if (key.codepoint == '6') return openTimelinePicker(state);
            }
            const idx: u8 = @intCast(key.codepoint - '1');
            switchPanelTab(l0, client, state, @fromBackingInt(@intCast(idx)));
            return;
        }
        if (state.panel.tab == .config) {
            if (key.matches('r', .{}) and !key.mods.ctrl and !key.mods.alt and
                (!state.focus_layout or state.panel.config_vp.selected == ConfigFieldId.model.idx()))
            {
                if (state.requireProvider()) {
                    state.connection.from_settings = true;
                    return;
                }
                state.req_models_refresh = client.request("models/refresh", "{}") catch null;
                state.panel.setStatusSlot("Refreshing /v1/models...");
                state.setNotice("refreshing models");
                return;
            }
            if (state.focus_layout and key.matches('a', .{})) {
                state.panel.selectConfig(.theme);
                return;
            }
            const field_id = ConfigFieldId.fromIdx(state.panel.config_vp.selected);
            if (state.focus_layout and key.matches('t', .{})) {
                openTimelinePicker(state);
                return;
            }
            if (key.matches(vaxis.Key.enter, .{})) {
                if (field_id) |fid| {
                    if (state.focus_layout or fid == .provider_base_url or fid == .provider_api_key or
                        comp.configFieldUsesPicker(fid) or fid == .theme or fid == .view)
                    {
                        try openSetting(l0, state, fid);
                    } else try stepConfigField(l0, client, state, field_id, 1);
                }
                return;
            }
            if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
                if (state.focus_layout) state.panel.moveSetting(true, true) else state.panel.config_vp.moveUpWrap(state.panel.bodyRows());
            } else if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
                if (state.focus_layout) state.panel.moveSetting(false, true) else state.panel.config_vp.moveDownWrap(state.panel.bodyRows());
            } else if (key.matches(vaxis.Key.left, .{}) or key.matches(vaxis.Key.right, .{})) {
                const delta: i8 = if (key.matches(vaxis.Key.right, .{})) 1 else -1;
                if (state.focus_layout) {
                    if (field_id) |id| try stepSetting(l0, client, state, id, delta);
                } else if (comp.configFieldUsesPicker(field_id)) {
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
            } else if (key.matches('x', .{}) and !key.mods.ctrl and !key.mods.alt and state.jobs.items.len > 0) {
                const jidx = @min(state.panel.jobs_vp.selected, state.jobs.items.len - 1);
                const job = state.jobs.items[jidx];
                if (!job.running or state.req_jobs_kill != null) return;
                try sendJobsKillRpc(l0, client, state, job.id);
                state.panel.setStatusSlot(if (state.req_jobs_kill == null) "Stop request failed" else "Requesting stop…");
            } else if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
                state.panel.jobs_vp.moveUpWrap(state.panel.bodyRows());
            } else if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
                state.panel.jobs_vp.moveDownWrap(state.panel.bodyRows());
            }
        } else if (state.panel.tab == .timeline) {
            try handleTimelinePanelKey(l0, state, key);
        } else if (state.panel.tab.isReadOnly()) {
            if (state.focus_layout and state.panel.tab == .context and state.md.turn_metrics.items.len > 1 and
                (key.matches(vaxis.Key.left, .{}) or key.matches(vaxis.Key.right, .{})))
            {
                const last = state.md.turn_metrics.items.len - 1;
                const current = @min(state.metric_index orelse last, last);
                state.metric_index = if (key.matches(vaxis.Key.left, .{})) current -| 1 else @min(current + 1, last);
                state.panel.readonly_vp.scroll_offset = 0;
                return;
            }
            if (state.panel.tab == .context and key.matches('r', .{})) {
                sendContextStatsRpc(client, state);
            } else if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
                state.panel.readonly_vp.scrollBy(-1, state.panel.bodyRows());
            } else if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
                state.panel.readonly_vp.scrollBy(1, state.panel.bodyRows());
            }
        }
        return;
    }

    if (state.focus_layout and !state.queue.focused and key.matches('s', .{ .ctrl = true })) {
        const has_text = state.composer.items.len > 0;
        const saved = state.stash.text.items.len > 0;
        if (!has_text and !saved) return;
        state.revertAllPreviews(l0);
        state.stash.exchange(state);
        state.setFeedback(.transient, if (!saved) state.language().text("Draft stashed", "已暂存草稿") else if (has_text) state.language().text("Draft swapped", "已交换草稿") else state.language().text("Draft restored", "已取回草稿"));
        return;
    }

    if (state.focus_layout and key.matches('r', .{ .ctrl = true }) and !state.is_running and state.composer.items.len == 0) {
        if (state.retry_prompt) |prompt| {
            try state.composer.appendSlice(l0, prompt);
            state.cursor = prompt.len;
            try comp.restoreImageSpans(l0, state.composer.items, &state.accepted_at_spans);
            state.setFeedback(.transient, state.language().text("Enter to retry", "检查后按 Enter 重试"));
        }
        return;
    }
    // Global non-modal shortcuts
    // Ctrl+B: toggle wide-screen right sidebar
    if (key.matches('b', .{ .ctrl = true })) {
        const cols = if (state.pending_resize) |ws| ws.cols else vx.screen.width;
        const rows = if (state.pending_resize) |ws| ws.rows else vx.screen.height;
        if (state.focus_layout and (cols < Layout.sidebar_min_cols or rows < Layout.sidebar_min_rows)) {
            state.setFeedback(.transient, "Sidebar needs 120 cols and 10 rows");
            return;
        }
        toggleSidebar(state);
        return;
    }

    if (key.matches('v', .{ .ctrl = true }) or key.matches('i', .{ .alt = true })) {
        if (state.req_attachment == null) requestImage(l0, client, state, key.mods.alt) catch |err| {
            state.setNotice(rpc.attachmentMessage(state, @errorName(err)));
        };
        return;
    }

    // Ctrl+G: edit the draft in $VISUAL / $EDITOR (tui.zig suspends the terminal after dispatch)
    if (key.matches('g', .{ .ctrl = true })) {
        state.editor_requested = true;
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

    // Shift+Tab: cycle permission mode (never mutate committed backend config during /permissions preview)
    if (key.matches(vaxis.Key.tab, .{ .shift = true })) {
        if (state.preview_perm_opt != null or state.perm_preview_orig_opt != null) {
            state.setNotice("permissions preview active · Enter apply · Esc revert");
            return;
        }
        const perm_field = state.panel.fieldPtr(.permission_mode);
        const prev_opt = if (state.pending_config_txs[ConfigFieldId.permission_mode.idx()] != null)
            state.committed_perm_opt
        else
            perm_field.selected_opt;
        const next_opt = (perm_field.selected_opt + 1) % perm_field.options.len;
        perm_field.selected_opt = next_opt;
        if (state.focus_layout) state.setFeedback(.routine, "") else state.setNotice(perm_field.value());
        try rpc.sendConfigSetFieldRpc(l0, client, state, .permission_mode, prev_opt, next_opt);
        return;
    }

    // Alt+E: cycle effort (locked to off when active model doesn't support reasoning; never mutate during /thinking preview)
    if (key.matches('e', .{ .alt = true })) {
        if (state.preview_effort_opt != null or state.effort_preview_orig_opt != null) {
            state.setNotice("thinking preview active · Enter apply · Esc revert");
            return;
        }
        if (!state.active_supports_reasoning) {
            state.setEffortIdxByStr("off");
            state.setNotice("effort locked: off (no reasoning)");
            return;
        }
        state.savePrevModelForRollback();
        const effort_field = state.panel.fieldPtr(.effort);
        effort_field.selected_opt = (effort_field.selected_opt + 1) % effort_field.options.len;
        if (state.focus_layout) state.setFeedback(.routine, "") else state.setNotice(effort_field.value());
        try sendEffortSelectRpc(l0, client, state, effort_field.value());
        return;
    }

    // Priority 5: Slash / @ popups (before Queue and Transcript Focus)
    if (isSlashPopupOpen(state)) {
        const menu = state_mod.CommandMenu.collect(state);
        const vp = &state.slash_popup_vp;
        const rows = if (state.focus_layout) @max(1, state.completion_visible_rows) else Layout.slash_popup_max_rows;
        menu.syncViewport(state, rows);
        if (key.matches(vaxis.Key.up, .{})) {
            vp.moveUpWrap(rows);
            return;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            vp.moveDownWrap(rows);
            return;
        }
        if (key.matches(vaxis.Key.escape, .{})) {
            if (state.focus_layout) state.clearComposerDraft(l0) else state.slash_popup_dismissed = true;
            return;
        }
        if (key.matches(vaxis.Key.tab, .{}) and menu.len > 0) {
            try completeCommand(l0, client, state, menu.items[vp.selected]);
            return;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            if (menu.len > 0) {
                const item = menu.items[vp.selected];
                switch (item.action) {
                    .builtin => |id| {
                        const spec = BUILTIN_SLASH_COMMANDS[@backingInt(id)];
                        if ((id == .provider or id == .model) and state.requireProvider()) {
                            state.clearComposerDraft(l0);
                            return;
                        }
                        if (state.focus_layout and id == .thinking and state.settingLocked(.effort)) {
                            state.clearComposerDraft(l0);
                            return state.setNotice(state.language().text("Reasoning unavailable for this model", "当前模型的思考强度不可调整"));
                        }
                        if (state.focus_layout and (id == .theme or id == .model or id == .provider)) {
                            openSettings(state);
                            const field: ConfigFieldId = switch (id) {
                                .model => .model,
                                .provider => .provider,
                                else => .theme,
                            };
                            state.panel.selectConfig(field);
                            openConfigPicker(l0, state, field);
                            state.direct_command_picker = state.cfg_picker != null;
                        } else if (state.focus_layout and id == .timeline) {
                            openTimelinePicker(state);
                            state.direct_command_picker = true;
                        } else if (slashCmdHasArgPicker(id) and id != .provider) {
                            try completeCommand(l0, client, state, item);
                            return;
                        } else try executeSlashCommand(l0, vx, tty_w, client, state, .{ .spec = spec, .args = "" });
                        finishPaletteCommand(l0, state);
                    },
                    .custom => |index| {
                        const cc = state.custom_commands.items[index];
                        const expanded = try expandCustomCommandTemplate(l0, cc.template, "");
                        defer l0.free(expanded);
                        if (!try submitOrQueuePrompt(l0, client, state, expanded)) return;
                        state.clearComposerDraft(l0);
                    },
                    .setting => |id| {
                        openSettings(state);
                        state.panel.selectConfig(id);
                        finishPaletteCommand(l0, state);
                    },
                    .timeline_option => |i| {
                        openTimelinePicker(state);
                        state.direct_command_picker = true;
                        state.panel.timeline_advanced_open = i == 0;
                        state.panel.timeline_vp.selected = i + 1;
                        finishPaletteCommand(l0, state);
                    },
                    .shortcut => |i| {
                        state.clearComposerDraft(l0);
                        const action_key = state_mod.discoverable[i].key;
                        if (action_key.codepoint == '@') {
                            try insertSanitizedText(l0, state, "@");
                            maybeRefreshAtWorkspaceFiles(l0, client, state);
                        } else if (action_key.codepoint == 'r' and (state.retry_prompt == null or state.is_running)) {
                            state.setNotice(state.language().text("No failed request to recall", "暂无可取回的失败请求"));
                        } else if (action_key.codepoint == 'z' and state.removed_queue == null) {
                            state.setNotice(state.language().text("No removal to undo", "暂无可撤销的移除操作"));
                        } else try handleKeyPressInner(l0, vx, tty_w, client, state, action_key);
                    },
                    .diff => {
                        state.clearComposerDraft(l0);
                        if (state.chrome.modified_files.items.len == 0) return state.setNotice(state.language().text("No file changes yet", "暂无文件改动"));
                        selectReview(state, 0, state.reviewLen(), false);
                    },
                    .queue => {
                        state.clearComposerDraft(l0);
                        if (state.queue.items.items.len == 0) return state.setNotice(state.language().text("Send while running to queue a message", "生成时发送消息即可加入队列"));
                        try rpc.focusQueue(l0, client, state);
                    },
                    .stash => {
                        state.clearComposerDraft(l0);
                        if (state.stash.text.items.len == 0) return state.setNotice(state.language().text("Type a draft and press Ctrl+S to stash it", "输入草稿后按 Ctrl+S 暂存，再按一次取回"));
                        state.stash.exchange(state);
                    },
                }
                return;
            }
            if (state.focus_layout and state.composer.items.len == 1) return;
        }
    }

    // Slash argument option picker (`/model `, `/thinking `, `/permissions `, `/theme `, `/resume `)
    if (isSlashArgPopupOpen(state)) {
        const arg_ctx = findActiveSlashArgContext(state.composer.items).?;
        if (key.matches(vaxis.Key.enter, .{}) and (arg_ctx.cmd_id == .provider or arg_ctx.cmd_id == .model) and state.requireProvider()) {
            state.clearComposerDraft(l0);
            return;
        }
        var arg_arena: std.heap.ArenaAllocator = .init(l0);
        defer arg_arena.deinit();
        const opts = try collectSlashArgOptions(arg_arena.allocator(), state, arg_ctx);
        const max_arg_vis: usize = if (arg_ctx.cmd_id == .theme) state.panel.field(.theme).options.len else Layout.slash_popup_max_rows;
        state.slash_arg_vp.total_items = opts.len;
        state.slash_arg_vp.ensureVisible(max_arg_vis);

        if (key.matches(vaxis.Key.up, .{})) {
            state.slash_arg_vp.moveUpWrap(max_arg_vis);
            if (arg_ctx.cmd_id == .theme or arg_ctx.cmd_id == .thinking or arg_ctx.cmd_id == .permissions) {
                var nb: [64]u8 = undefined;
                if (opts.len > 0) state.setFeedback(.preview, std.fmt.bufPrint(&nb, "preview: {s} · Enter apply · Esc revert", .{opts[state.slash_arg_vp.selected].label}) catch "preview");
            }
            return;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            state.slash_arg_vp.moveDownWrap(max_arg_vis);
            if (arg_ctx.cmd_id == .resume_cmd and
                state.sessions_has_more and
                state.req_sessions_list == null and
                state.sessionsNextCursor().len > 0 and
                opts.len > 0 and
                state.slash_arg_vp.selected + 3 >= opts.len)
            {
                sendSessionsListPageRpc(
                    l0,
                    client,
                    state,
                    arg_ctx.query,
                    state.sessionsNextCursor(),
                    rpc.resume_sessions_page_limit,
                    true,
                ) catch {};
            }
            if (arg_ctx.cmd_id == .theme or arg_ctx.cmd_id == .thinking or arg_ctx.cmd_id == .permissions) {
                var nb: [64]u8 = undefined;
                if (opts.len > 0) state.setFeedback(.preview, std.fmt.bufPrint(&nb, "preview: {s} · Enter apply · Esc revert", .{opts[state.slash_arg_vp.selected].label}) catch "preview");
            }
            return;
        }
        if (key.matches(vaxis.Key.escape, .{})) {
            if (state.hasAnySlashArgPreview()) state.setFeedback(.transient, "preview reverted");
            state.slash_arg_dismissed = true;
            return;
        }
        if (key.matches(vaxis.Key.tab, .{}) and opts.len > 0) {
            try completeArgument(l0, state, arg_ctx.cmd_name, opts[state.slash_arg_vp.selected].value);
            return;
        }
        if (key.matches(vaxis.Key.enter, .{}) and opts.len > 0) {
            const picked = opts[state.slash_arg_vp.selected];
            const val_dup = try l0.dupe(u8, picked.value);
            defer l0.free(val_dup);
            const cmd_spec = resolveSlashCommand(try arg_arena.allocator().print("/{s}", .{arg_ctx.cmd_name})).?.spec;
            state.commitSlashArgPreviews();
            try executeSlashCommand(l0, vx, tty_w, client, state, .{ .spec = cmd_spec, .args = val_dup });
            state.clearComposerDraft(l0);
            return;
        }
    }

    // `@` reference popup navigation & completion
    if (isAtPopupOpen(state)) {
        const at_q = findActiveAtQuery(state.composer.items, state.cursor).?;
        var matches: [Layout.at_popup_candidates_cap]usize = undefined;
        const mcount = filterAtCandidates(state.at_candidates.items, at_q.query, &matches);
        state.at_popup_vp.total_items = mcount;
        const rows = if (state.focus_layout) @max(1, state.completion_visible_rows) else Layout.at_popup_max_rows;
        state.at_popup_vp.ensureVisible(rows);
        if (key.matches(vaxis.Key.up, .{})) {
            state.at_popup_vp.moveUpWrap(rows);
            return;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            state.at_popup_vp.moveDownWrap(rows);
            return;
        }
        if (key.matches(vaxis.Key.escape, .{})) {
            state.at_popup_dismissed = true;
            return;
        }
        if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.enter, .{})) {
            if (mcount > 0) try completeReference(l0, state, state.at_popup_vp.selected);
            return;
        }
    }

    // Priority 5.5: Read-only child session transcript inspection (ahead of root queue shortcuts)
    if (state.child_view.active) {
        if (key.matches(vaxis.Key.escape, .{}) or (key.matches('q', .{}) and !key.mods.ctrl and !key.mods.alt)) {
            state.exitChildView(l0);
            state.setNotice("returned to root session");
            return;
        }
        if (key.matches('r', .{}) and !key.mods.ctrl and !key.mods.alt) {
            try rpc.sendChildMessagesRpc(l0, client, state, state.child_view.sessionId());
            state.setNotice("refreshing child transcript...");
            return;
        }
        if (key.matches('a', .{}) and !key.mods.ctrl and !key.mods.alt) {
            openAgentsModal(client, state);
            return;
        }
        if (((key.matches('x', .{}) or key.matches('c', .{})) and !key.mods.ctrl and !key.mods.alt) or
            key.matches('x', .{ .ctrl = true }))
        {
            const sid = state.child_view.sessionId();
            const active = if (state.findSubagent(sid)) |s| s.status.isActive() else state.child_view.status.isActive();
            if (active) {
                try rpc.sendTurnInterruptRpc(l0, client, state, sid);
                state.setNotice("interrupting child agent...");
            } else {
                state.setNotice("child agent is not active");
            }
            return;
        }
        const page = @max(@as(usize, 1), state.last_body_rows);
        if (key.matches(vaxis.Key.up, .{}) or (key.matches('k', .{}) and !key.mods.ctrl and !key.mods.alt)) {
            state.child_view.timeline_vp.scrollBy(-1, page);
            if (state.child_view.timeline_vp.scroll_offset + page < state.child_view.timeline_vp.total_items) {
                state.child_view.auto_scroll = false;
            }
            state.immediate_render_needed = true;
            return;
        }
        if (key.matches(vaxis.Key.down, .{}) or (key.matches('j', .{}) and !key.mods.ctrl and !key.mods.alt)) {
            state.child_view.timeline_vp.scrollBy(1, page);
            if (state.child_view.timeline_vp.total_items <= page or
                state.child_view.timeline_vp.scroll_offset + page >= state.child_view.timeline_vp.total_items)
            {
                state.child_view.auto_scroll = true;
                state.child_view.scroll_anchor = null;
            }
            state.immediate_render_needed = true;
            return;
        }
        if (key.matches(vaxis.Key.page_up, .{})) {
            state.child_view.timeline_vp.scrollBy(-@as(isize, @intCast(page)), page);
            if (state.child_view.timeline_vp.scroll_offset + page < state.child_view.timeline_vp.total_items) {
                state.child_view.auto_scroll = false;
            }
            state.immediate_render_needed = true;
            return;
        }
        if (key.matches(vaxis.Key.page_down, .{})) {
            state.child_view.timeline_vp.scrollBy(@as(isize, @intCast(page)), page);
            if (state.child_view.timeline_vp.total_items <= page or
                state.child_view.timeline_vp.scroll_offset + page >= state.child_view.timeline_vp.total_items)
            {
                state.child_view.auto_scroll = true;
                state.child_view.scroll_anchor = null;
            }
            state.immediate_render_needed = true;
            return;
        }
        if (key.matches(vaxis.Key.home, .{})) {
            state.child_view.timeline_vp.scroll_offset = 0;
            state.child_view.auto_scroll = (state.child_view.timeline_vp.total_items <= page);
            state.immediate_render_needed = true;
            return;
        }
        if (key.matches(vaxis.Key.end, .{})) {
            state.child_view.timeline_vp.scroll_offset = state.child_view.timeline_vp.total_items -| page;
            state.child_view.auto_scroll = true;
            state.child_view.scroll_anchor = null;
            state.immediate_render_needed = true;
            return;
        }
        return;
    }

    // Priority 6: Running queue focus (Ctrl+Q or Up on empty composer)
    if ((key.matches('q', .{ .ctrl = true }) or (key.matches(vaxis.Key.up, .{}) and state.composer.items.len == 0)) and
        state.queue.items.items.len > 0)
    {
        try rpc.focusQueue(l0, client, state);
        return;
    }

    // Priority 7: Transcript Focus (Ctrl+O, Alt+Up/Down, Enter/Space/Esc when block-focused)
    if (try handleTranscriptFocusKey(l0, state, key)) return;

    // Priority 8: Composer
    if (key.matches(vaxis.Key.escape, .{})) {
        if (state.is_running) {
            rpc.sendTurnInterruptScopedRpc(l0, client, state, null, .current_turn) catch {
                state.setNotice(state.language().text("Stop request failed", "停止请求发送失败"));
                return;
            };
            state.turn_interrupt_requested = true;
            state.queue_auto_paused = true;
            state.immediate_render_needed = true;
            state.setNotice("interrupted");
            try restoreUnconfirmedSteers(l0, state);
            try state_mod.flushStreamPacer(l0, state);
            return;
        }
        state.esc_count += 1;
        if (state.esc_count >= 2) {
            state.esc_count = 0;
            if (state.composer.items.len > 0) {
                state.clearComposerDraft(l0);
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

    try handleComposerKey(l0, vx, tty_w, client, state, key);
}

fn selectReview(state: *TuiAppState, start: usize, end: usize, forward: bool) void {
    if (end <= start or end > state.reviewLen()) return;
    state.immediate_render_needed = true;
    for (0..end - start) |off| {
        const i = if (forward) start + off else end - 1 - off;
        if (state.reviewAt(i) != null) {
            state.review_line = i;
            state.review_offset = 0;
            return;
        }
    }
    if (state.review_line == null) state.setFeedback(.transient, state.language().text("No changes to review", "没有可审阅的文件变更"));
}

fn finishPaletteCommand(l0: std.mem.Allocator, state: *TuiAppState) void {
    if (state.focus_layout and state.panel.open and state.composer.items.len > 0 and
        resolveSlashCommand(state.composer.items) == null)
    {
        state.command_viewport = state.slash_popup_vp;
        state.command_origin.exchange(state);
    } else state.clearComposerDraft(l0);
}

// Guard failed intent searches as well as ASCII command names. Keep literal
// paths such as /tmp/a.txt available as prompts without a second Enter.
fn unrecognizedCommand(focus: bool, text: []const u8) ?[]const u8 {
    if (unknownSlashCommandName(text)) |name| return name;
    if (!focus or text.len < 2 or text[0] != '/') return null;
    if (std.mem.indexOfScalar(u8, text[1..], '/')) |end| {
        if (resolveSlashCommand(text[0 .. end + 1]) == null) return null;
    }
    return text[1..];
}

fn handleComposerKey(l0: std.mem.Allocator, vx: *vaxis.Vaxis, tty_w: *std.Io.Writer, client: *serve.Client, state: *TuiAppState, key: vaxis.Key) !void {
    if (key.matches(vaxis.Key.backspace, .{})) {
        const at_open = isAtPopupOpen(state);
        if (comp.deleteComposerAtCursorTracked(&state.composer, &state.cursor, &state.accepted_at_spans, .backspace, at_open)) {
            state.history_idx = null;
            state.slash_popup_dismissed = false;
            state.slash_popup_vp = .{};
            state.slash_arg_dismissed = false;
            state.slash_arg_vp.selected = 0;
            state.slash_arg_vp.scroll_offset = 0;
            state.at_popup_dismissed = false;
            state.at_popup_vp.selected = 0;
            state.at_popup_vp.scroll_offset = 0;
            maybeRefreshResumeSessionsList(l0, client, state);
            maybeRefreshAtWorkspaceFiles(l0, client, state);
        }
        return;
    }
    if (key.matches(vaxis.Key.delete, .{})) {
        const at_open = isAtPopupOpen(state);
        if (comp.deleteComposerAtCursorTracked(&state.composer, &state.cursor, &state.accepted_at_spans, .delete, at_open)) {
            state.history_idx = null;
            state.slash_popup_dismissed = false;
            state.slash_popup_vp = .{};
            state.slash_arg_dismissed = false;
            state.slash_arg_vp.selected = 0;
            state.slash_arg_vp.scroll_offset = 0;
            state.at_popup_dismissed = false;
            state.at_popup_vp.selected = 0;
            state.at_popup_vp.scroll_offset = 0;
            maybeRefreshResumeSessionsList(l0, client, state);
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
            const del_len = state.cursor - bounds.start;
            try state.composer.replaceRange(l0, bounds.start, del_len, "");
            comp.adjustAcceptedAtSpans(&state.accepted_at_spans, bounds.start, del_len, 0);
            state.cursor = bounds.start;
            state.history_idx = null;
        }
        return;
    }
    if (key.matches('k', .{ .ctrl = true })) {
        const bounds = currentLineBounds(state.composer.items, state.cursor);
        if (bounds.end > state.cursor) {
            const del_len = bounds.end - state.cursor;
            try state.composer.replaceRange(l0, state.cursor, del_len, "");
            comp.adjustAcceptedAtSpans(&state.accepted_at_spans, state.cursor, del_len, 0);
            state.history_idx = null;
        }
        return;
    }
    if (key.matches('w', .{ .ctrl = true })) {
        const old_len = state.composer.items.len;
        if (comp.deleteWordBeforeCursor(&state.composer, &state.cursor)) {
            const removed_len = old_len - state.composer.items.len;
            comp.adjustAcceptedAtSpans(&state.accepted_at_spans, state.cursor, removed_len, 0);
            state.history_idx = null;
            state.at_popup_dismissed = false;
            maybeRefreshAtWorkspaceFiles(l0, client, state);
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
        const hlen = state.historyLen();
        if (hlen > 0) {
            if (state.history_idx == null) {
                state.history_draft.clearRetainingCapacity();
                try state.history_draft.appendSlice(l0, state.composer.items);
                state.history_idx = hlen - 1;
            } else if (state.history_idx.? > 0) {
                state.history_idx.? -= 1;
            }
            state.composer.clearRetainingCapacity();
            state.accepted_at_spans.clearRetainingCapacity();
            try state.composer.appendSlice(l0, state.historyAt(state.history_idx.?));
            try comp.restoreImageSpans(l0, state.composer.items, &state.accepted_at_spans);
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
        const hlen = state.historyLen();
        if (state.history_idx) |hidx| {
            state.composer.clearRetainingCapacity();
            state.accepted_at_spans.clearRetainingCapacity();
            if (hidx + 1 < hlen) {
                state.history_idx = hidx + 1;
                try state.composer.appendSlice(l0, state.historyAt(hidx + 1));
                try comp.restoreImageSpans(l0, state.composer.items, &state.accepted_at_spans);
                state.slash_popup_dismissed = true;
                state.slash_arg_dismissed = true;
                state.at_popup_dismissed = true;
            } else {
                state.history_idx = null;
                try state.composer.appendSlice(l0, state.history_draft.items);
                try comp.restoreImageSpans(l0, state.composer.items, &state.accepted_at_spans);
                state.slash_popup_dismissed = true;
                state.slash_arg_dismissed = true;
                state.at_popup_dismissed = true;
            }
            state.cursor = state.composer.items.len;
        }
        return;
    }
    if (key.matches(vaxis.Key.left, .{}) and state.cursor > 0) {
        const prev_p = prevUtf8Boundary(state.composer.items, state.cursor);
        var next_p = comp.snapOutsideAcceptedAtTokens(state.composer.items, state.accepted_at_spans.items, prev_p);
        if (next_p >= state.cursor) {
            for (state.accepted_at_spans.items) |sp| {
                if (sp.start < sp.end and sp.end <= state.composer.items.len and prev_p > sp.start and prev_p < sp.end) {
                    next_p = sp.start;
                    break;
                }
            }
        }
        state.cursor = comp.pasteMarkerJump(state.composer.items, state.cursor, true) orelse next_p;
        maybeRefreshAtWorkspaceFiles(l0, client, state);
        return;
    }
    if (key.matches(vaxis.Key.right, .{}) and state.cursor < state.composer.items.len) {
        const fwd_p = nextUtf8Boundary(state.composer.items, state.cursor);
        var next_p = comp.snapOutsideAcceptedAtTokens(state.composer.items, state.accepted_at_spans.items, fwd_p);
        if (next_p <= state.cursor) {
            for (state.accepted_at_spans.items) |sp| {
                if (sp.start < sp.end and sp.end <= state.composer.items.len and fwd_p > sp.start and fwd_p < sp.end) {
                    next_p = sp.end;
                    break;
                }
            }
        }
        state.cursor = comp.pasteMarkerJump(state.composer.items, state.cursor, false) orelse next_p;
        maybeRefreshAtWorkspaceFiles(l0, client, state);
        return;
    }
    if (key.matches(vaxis.Key.page_up, .{})) {
        if (state.timeline_vp.total_items > state.last_body_rows) {
            state.timeline_vp.scrollBy(-Layout.page_scroll_step, state.last_body_rows);
            if (state.timeline_vp.scroll_offset + state.last_body_rows < state.timeline_vp.total_items) {
                state.auto_scroll = false;
            }
        }
        maybeTriggerOlderMessagesLoad(l0, client, state);
        return;
    }
    if (key.matches(vaxis.Key.page_down, .{})) {
        state.timeline_vp.scrollBy(Layout.page_scroll_step, state.last_body_rows);
        if (state.timeline_vp.total_items <= state.last_body_rows or
            state.timeline_vp.scroll_offset + state.last_body_rows >= state.timeline_vp.total_items)
        {
            state.auto_scroll = true;
            state.scroll_anchor = null;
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
        comp.adjustAcceptedAtSpans(&state.accepted_at_spans, state.cursor, 0, 1);
        state.cursor += 1;
        state.history_idx = null;
        state.slash_popup_dismissed = false;
        state.at_popup_dismissed = false;
        return;
    }

    if (key.matches(vaxis.Key.enter, .{}) or alt_send) {
        const expanded_draft = try state.expandedComposer(l0);
        defer l0.free(expanded_draft);
        const text = std.mem.trim(u8, expanded_draft, " \t\r\n");
        if (text.len == 0) return;

        if (resolveSlashCommand(text)) |slash| {
            if (state.focus_layout and slash.spec.id == .thinking and state.settingLocked(.effort)) {
                state.clearComposerDraft(l0);
                return state.setNotice(state.language().text("Reasoning unavailable for this model", "当前模型的思考强度不可调整"));
            }
            if (slash.args.len == 0 and slash.spec.id != .provider and slashCmdHasArgPicker(slash.spec.id)) {
                state.clearComposerDraft(l0);
                try state.composer.append(l0, '/');
                try state.composer.appendSlice(l0, slash.spec.name);
                try state.composer.append(l0, ' ');
                state.cursor = state.composer.items.len;
                selectCurrentSlashArgOption(l0, state);
                if (slash.spec.id == .resume_cmd) sendSessionsListRpc(client, state);
                return;
            }
            state.commitSlashArgPreviews();
            try executeSlashCommand(l0, vx, tty_w, client, state, slash);
        } else if (try tryExecuteCustomSlashCommand(l0, client, state, text)) |submitted| {
            if (!submitted) return;
        } else if (unrecognizedCommand(state.focus_layout, text)) |bad_name| {
            // Typo guard: never silently send `/typo` to the model. Second Enter on the same text sends it.
            const h = std.hash.Wyhash.hash(0x2f, text);
            if (state.unknown_slash_confirm_hash != h) {
                var nb: [96]u8 = undefined;
                const msg = if (state.language() == .zh)
                    "未知命令 · 再按 Enter 作为文本发送"
                else if (bad_name.len > 20) "unknown command · Enter again to send as text" else std.fmt.bufPrint(&nb, "unknown command /{s} · Enter again to send as text", .{bad_name}) catch "unknown command · Enter again to send as text";
                state.confirmSlashAsText(h, msg);
                state.slash_popup_dismissed = true;
                return;
            }
            state.cancelSlashConfirmation();
            if (!try submitOrQueuePrompt(l0, client, state, text)) return;
        } else {
            if (!try submitOrQueuePrompt(l0, client, state, text)) return;
        }
        state.clearComposerDraft(l0);
        return;
    }

    if (key.text) |txt| {
        if (txt.len > 0 and !key.mods.ctrl and !key.mods.alt and isAllowedInlineByte(txt[0])) {
            const was_arg_open = isSlashArgPopupOpen(state);
            try insertSanitizedText(l0, state, txt);
            if (!was_arg_open) selectCurrentSlashArgOption(l0, state);
            maybeRefreshResumeSessionsList(l0, client, state);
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
            maybeRefreshResumeSessionsList(l0, client, state);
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

fn applyTimelinePreset(l0: std.mem.Allocator, state: *TuiAppState, preset: theme.TimelinePreset) bool {
    state.timeline_prefs.detail = theme.TimelineDetail.fromPreset(preset);
    state.setGlobalDetailFold(.inherit);
    state.clearFoldOverrides();
    state.bumpTimelinePrefs();
    state.timeline_prefs_dirty = true;
    return state.flushTimelinePrefsToDisk(l0);
}

fn stepSetting(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, id: ConfigFieldId, delta: i8) !void {
    if (!state.canStepSetting(id)) return;
    if (id == .model) {
        if (state.adjacentModel(delta < 0)) |next| try rpc.applyModelIdx(l0, client, state, next);
        return;
    }
    if (id == .view) {
        // Timeline presets live in timeline-focus.json, independently of the legacy tui.view.
        const current = state.timeline_prefs.detail.matchedPreset() orelse return;
        const next = current.step(delta < 0, true);
        state.panel.setStatusSlot(if (applyTimelinePreset(l0, state, next)) "Config saved" else "failed to save timeline prefs");
        return;
    }
    try stepConfigField(l0, client, state, id, delta);
}

fn openSetting(l0: std.mem.Allocator, state: *TuiAppState, fid: ConfigFieldId) !void {
    if ((fid == .provider or fid == .provider_base_url or fid == .provider_api_key or fid == .model or fid == .effort) and state.requireProvider()) {
        state.connection.from_settings = true;
        return;
    }
    if (state.focus_layout) {
        if (fid == .provider) return openConfigPicker(l0, state, .provider);
        if (fid == .view) {
            openTimelinePicker(state);
            return;
        }
        if (state.settingLocked(fid)) return;
    }
    if (fid == .provider_base_url or fid == .provider_api_key) {
        state.connection.editing = true;
        try state.connection.address.appendSlice(l0, state.activeBaseUrl());
        state.connectionStep(if (fid == .provider_api_key) .key else .address);
    } else openConfigPicker(l0, state, fid);
}

fn openConfigPicker(l0: std.mem.Allocator, state: *TuiAppState, fid: ConfigFieldId) void {
    if (fid == .theme or fid == .view or (state.focus_layout and !comp.configFieldUsesPicker(fid))) {
        const cf = state.panel.field(fid);
        if (cf.locked) {
            state.panel.setStatusSlot("-32003 Policy locked: field cannot be modified interactively");
            state.setNotice(if (fid == .theme) "theme locked" else "view locked");
            return;
        }
        if (cf.options.len == 0) return;
        if (fid == .theme) {
            state.theme_preview_orig_opt = cf.selected_opt;
        } else if (fid == .view) {
            state.beginViewPreview(l0);
        }
        var picker: comp.ConfigPicker = .{ .field = fid };
        picker.vp.total_items = cf.options.len;
        picker.vp.selected = @min(cf.selected_opt, cf.options.len - 1);
        state.cfg_picker = picker;
        state.panel.setStatusSlot("↑/↓ preview · Enter save · Esc revert");
        return;
    }
    if (state.focus_layout) {
        state.service_notice = "";
        state.provider_detail = null;
        state.confirm_remove = false;
        state.cfg_picker = .{ .field = fid };
        if (fid == .model) {
            state.connection.deinit(l0);
            state.model_picker.filter = null;
            state.rebuildModelChoices(l0, state.selected_model_idx);
        } else {
            state.cfg_picker.?.vp.total_items = state.providers.items.len + 1;
            state.cfg_picker.?.vp.selected = state.selected_provider_idx;
        }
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

fn moveConfigPicker(l0: std.mem.Allocator, state: *TuiAppState, up: bool, wrap: bool) void {
    const pk = &state.cfg_picker.?;
    const rows = state.panel.bodyRows();
    state.confirm_remove = false;
    const before = pk.vp.selected;
    if (up) {
        if (wrap) pk.vp.moveUpWrap(rows) else pk.vp.moveUp(rows);
    } else {
        if (wrap) pk.vp.moveDownWrap(rows) else pk.vp.moveDown(rows);
    }
    if (before != pk.vp.selected) previewConfigPicker(l0, state);
}

fn previewConfigPicker(l0: std.mem.Allocator, state: *TuiAppState) void {
    const pk = &state.cfg_picker.?;
    state.immediate_render_needed = true;
    switch (pk.field) {
        .theme => state.previewThemeOption(pk.vp.selected),
        .view => state.previewViewOption(l0, pk.vp.selected),
        else => return,
    }
    var nb: [48]u8 = undefined;
    state.setFeedback(if (state.focus_layout) .routine else .message, std.fmt.bufPrint(&nb, "preview: {s}", .{state.panel.field(pk.field).value()}) catch "preview");
}

fn manageProvider(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, id: []const u8, enabled: ?bool, name: ?[]const u8, remove: bool) !void {
    const data = try std.json.Stringify.valueAlloc(l0, .{ .manage = true, .id = id, .enabled = enabled, .display_name = name, .remove = remove }, .{});
    defer l0.free(data);
    state.req_provider_manage = try client.request("provider/set", data);
}

fn providerAction(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) !void {
    const vp = &state.cfg_picker.?.vp;
    const form = &state.connection;
    state.service_notice = "";
    const index = state.provider_detail orelse {
        if (vp.selected >= state.providers.items.len) {
            form.deinit(l0);
            form.editing = true;
            form.adding = true;
            state.connectionStep(.name);
            return;
        }
        state.provider_detail = vp.selected;
        vp.* = .{ .total_items = 5 };
        return;
    };
    if (index >= state.providers.items.len) return;
    const p = state.providers.items[index];
    const active = std.mem.eql(u8, p.id, state.activeProvider());
    switch (vp.selected) {
        0, 2 => {
            form.deinit(l0);
            form.editing = true;
            try form.target.appendSlice(l0, p.id);
            if (vp.selected == 2) {
                try form.query.appendSlice(l0, p.display_name);
                state.connectionStep(.rename);
            } else {
                try form.address.appendSlice(l0, if (active) state.activeBaseUrl() else p.base_url);
                state.connectionStep(.address);
            }
        },
        1 => {
            if (!p.enabled) {
                state.service_notice = state.language().text("Enable this provider first", "请先启用服务商");
                return;
            }
            const data = try std.json.Stringify.valueAlloc(l0, .{ .provider = p.id, .force = true }, .{});
            defer l0.free(data);
            state.service_notice = state.language().text("Testing connection…", "正在测试连接…");
            state.req_models_refresh = try client.request("models/refresh", data);
        },
        3, 4 => {
            if (active) {
                state.service_notice = state.language().text("Switch models first", "请先切换到其他服务商的模型");
                return;
            }
            const remove = vp.selected == 4;
            if (remove and !state.confirm_remove) {
                state.confirm_remove = true;
                return;
            }
            state.confirm_remove = false;
            try manageProvider(l0, client, state, p.id, if (remove) null else !p.enabled, null, remove);
        },
        else => {},
    }
}

fn handleConfigPickerKey(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, key: vaxis.Key) !void {
    const pk = &state.cfg_picker.?;
    const search = state.modelSearchOpen();
    const manager = state.focus_layout and pk.field == .provider;
    if (manager and state.req_provider_manage != null) return;
    if (search and state.switching_model) return;
    if ((search or manager) and !key.matches(vaxis.Key.escape, .{})) {
        state.service_notice = "";
        if (key.matches(vaxis.Key.enter, .{})) {
            if (manager) return providerAction(l0, client, state);
            if (pk.vp.selected >= state.model_picker.choices.items.len) return;
            const idx = state.model_picker.choices.items[pk.vp.selected].index;
            return rpc.applyModelIdx(l0, client, state, idx);
        }
        state.confirm_remove = false;
        if (search and key.matches('f', .{ .ctrl = true })) {
            const picker = &state.model_picker;
            const start = if (picker.filter) |f| f + 1 else 0;
            picker.filter = null;
            var i = start;
            while (i < state.providers.items.len) : (i += 1) {
                if (state.providers.items[i].enabled) {
                    picker.filter = i;
                    break;
                }
            }
            return state.rebuildModelChoices(l0, null);
        }
        if (search and (key.matches('*', .{}) or key.matches('s', .{ .ctrl = true }))) {
            if (pk.vp.selected >= state.model_picker.choices.items.len) return;
            const idx = state.model_picker.choices.items[pk.vp.selected].index;
            const m = state.models.items[idx];
            try state.rememberModel(l0, m.provider_id, m.id, true);
            return state.rebuildModelChoices(l0, idx);
        }
        if (search and key.matches('r', .{ .ctrl = true })) {
            state.req_models_refresh = client.request("models/refresh", "{}") catch null;
            state.service_notice = state.language().text("Refreshing…", "正在刷新…");
            return;
        }
        if (search and key.codepoint != vaxis.Key.up and key.codepoint != vaxis.Key.down and key.codepoint != vaxis.Key.tab) return editPickerText(l0, state, key);
    }
    const is_theme = (pk.field == .theme);
    const is_view = (pk.field == .view);
    const is_preview = is_theme or is_view;
    if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
        if (manager and state.confirm_remove) {
            state.confirm_remove = false;
            return;
        }
        if (manager and state.provider_detail != null) {
            pk.vp = .{ .total_items = state.providers.items.len + 1, .selected = state.provider_detail.? };
            state.provider_detail = null;
            state.service_notice = "";
            return;
        }
        if (search) state.connection.deinit(l0);
        if (is_theme) state.revertThemePreview() else if (is_view) state.revertViewPreview(l0);
        if (state.direct_command_picker) {
            closeDataPanel(l0, state);
            return;
        }
        state.cfg_picker = null;
        state.panel.openTab(.config);
        state.setFeedback(if (state.focus_layout) .routine else .message, if (is_theme) "theme preview reverted" else if (is_view) "view preview reverted" else "picker cancelled");
        return;
    }
    if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{}) or key.matches(vaxis.Key.tab, .{ .shift = true }) or (!state.focus_layout and is_preview and key.matches(vaxis.Key.left, .{}))) {
        moveConfigPicker(l0, state, true, true);
    } else if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{}) or key.matches(vaxis.Key.tab, .{}) or (!state.focus_layout and is_preview and key.matches(vaxis.Key.right, .{}))) {
        moveConfigPicker(l0, state, false, true);
    } else if (key.matches(vaxis.Key.enter, .{})) {
        const fid = pk.field;
        const idx = pk.vp.selected;
        if (is_preview) {
            const cf = state.panel.fieldPtr(fid);
            const committed_prev_opt = if (is_theme)
                (state.theme_preview_orig_opt orelse cf.selected_opt)
            else
                (state.view_preview_orig_opt orelse cf.selected_opt);
            if (is_theme) state.theme_preview_orig_opt = null else state.commitViewPreview(l0);
            state.cfg_picker = null;
            state.panel.openTab(.config);
            if (cf.options.len > 0) {
                const next_opt = @min(idx, cf.options.len - 1);
                cf.selected_opt = next_opt;
                state_mod.syncLocalStateFromPanelField(state, fid);
                var nb: [96]u8 = undefined;
                state.setFeedback(if (state.focus_layout) .routine else .message, comp.formatConfigNotice(&nb, cf.key, cf.value()));
                try rpc.sendConfigSetFieldRpc(l0, client, state, fid, committed_prev_opt, next_opt);
                state.panel.setStatusSlot("Config updated");
            }
            if (state.direct_command_picker) {
                state.command_origin.deinit(l0);
                closeDataPanel(l0, state);
            }
            return;
        }
        state.cfg_picker = null;
        state.panel.openTab(.config);
        if (!comp.configFieldUsesPicker(fid) and idx == state.panel.field(fid).selected_opt) return;
        try rpc.applyPickedConfigOption(l0, client, state, fid, idx);
    }
}

fn handleTimelinePanelKey(l0: std.mem.Allocator, state: *TuiAppState, key: vaxis.Key) !void {
    if (state.panel.timeline_nested and key.matches(vaxis.Key.enter, .{})) {
        const changed = state.timeline_prefs_dirty;
        if (changed and !state.flushTimelinePrefsToDisk(l0)) {
            state.setNotice("failed to save timeline prefs");
            return;
        }
        finishTimelineEdit(l0, state);
        if (changed) state.setFeedback(.transient, "Timeline saved");
        if (state.direct_command_picker) {
            state.command_origin.deinit(l0);
            closeDataPanel(l0, state);
        } else state.panel.openTab(.config);
        return;
    }
    const item_count: usize = if (state.panel.timeline_advanced_open) 11 else 7;
    state.panel.timeline_vp.total_items = item_count;
    const up = key.matches(vaxis.Key.up, .{}) or key.matches('k', .{});
    const down = key.matches(vaxis.Key.down, .{}) or key.matches('j', .{});
    if (up) {
        state.panel.timeline_vp.moveUpWrap(state.panel.bodyRows());
        return;
    }
    if (down) {
        state.panel.timeline_vp.moveDownWrap(state.panel.bodyRows());
        return;
    }

    const sel = @min(state.panel.timeline_vp.selected, item_count - 1);
    const is_left = key.matches(vaxis.Key.left, .{});
    const is_right = key.matches(vaxis.Key.right, .{});
    const is_enter = key.matches(vaxis.Key.enter, .{});
    const is_space = (key.codepoint == ' ' and !key.mods.ctrl and !key.mods.alt);
    var changed = false;

    const before = state.timeline_prefs;
    if (state.focus_layout and key.matches('u', .{})) {
        undoTimelinePreview(state);
        return;
    }
    if (state.focus_layout and key.matches('r', .{})) {
        state.timeline_prefs = TuiAppState.focus_defaults;
        changed = true;
    } else if (sel == 0) {
        if (is_left or is_right or is_enter or is_space) {
            const current = state.timeline_prefs.detail.matchedPreset() orelse theme.TimelinePreset.compact;
            const wrap = state.focus_layout or is_enter or is_space;
            const new_p = current.step(is_left, wrap);
            state.timeline_prefs.detail = theme.TimelineDetail.fromPreset(new_p);
            if (!state.focus_layout) state.clearFoldOverrides();
            var nb: [48]u8 = undefined;
            state.setFeedback(.transient, std.fmt.bufPrint(&nb, "timeline: {s}", .{new_p.toStr()}) catch "timeline updated");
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
        } else if (state.panel.timeline_nested and cs.placement == .hidden) {
            return;
        } else if (key.matches('g', .{}) or is_left or is_right) {
            cs.placement = if (cs.placement == .grouped) .separate else .grouped;
            cs.last_visible = cs.placement;
            changed = true;
        } else if (key.matches('f', .{}) or is_enter) {
            if (theme.TimelineDetail.hasDetailsToggle(cat)) {
                cs.details = if (cs.details == .collapsed) .expanded else .collapsed;
                if (!state.focus_layout) state.clearFoldOverrides();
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

    if (changed) recordTimelineChange(state, before, key.matches('r', .{}));
}

fn recordTimelineChange(state: *TuiAppState, before: @TypeOf(state.timeline_prefs), reset: bool) void {
    if (state.focus_layout) {
        if (state.timeline_before_edit == null) state.timeline_before_edit = .{
            .prefs = before,
            .fold = state.global_detail_fold,
            .dirty = state.timeline_prefs_dirty,
        };
        if (!std.meta.eql(before.detail, state.timeline_prefs.detail) or reset) {
            state.setGlobalDetailFold(.inherit);
        }
    }
    state.bumpTimelinePrefs();
    state.timeline_prefs_dirty = true;
    state.panel.setStatusSlot("Timeline updated");
}

fn findPanelOptionIdx(options: []const []const u8, val: []const u8) ?usize {
    for (options, 0..) |opt, idx| {
        if (std.mem.eql(u8, opt, val)) return idx;
    }
    return null;
}

fn openTimelinePicker(state: *TuiAppState) void {
    state.panel.selectConfig(.view);
    state.panel.openTab(.timeline);
    state.panel.timeline_nested = true;
    state.panel.timeline_top = 0;
    state.panel.timeline_advanced_open = false;
    state.panel.timeline_vp.selected = 0;
}

fn switchPanelTab(l0: std.mem.Allocator, client: ?*serve.Client, state: *TuiAppState, tab: DataPanelTab) void {
    if (state.panel.timeline_nested) undoTimelinePreview(state);
    state.direct_command_picker = false;
    state.panel.openTab(tab);
    if (state.focus_layout and tab == .config) state.panel.selectConfig(.model);
    if (tab != .timeline) finishTimelineEdit(l0, state);
    if (client) |c| switch (tab) {
        .jobs => sendJobsListRpc(c, state),
        .context => sendContextStatsRpc(c, state),
        else => {},
    };
}

fn openSettings(state: *TuiAppState) void {
    state.revertSlashArgPreviews();
    state.panel.openTab(.config);
    if (state.focus_layout) state.panel.selectConfig(.model);
}

fn toggleSidebar(state: *TuiAppState) void {
    state.chrome.sidebar_hidden = !state.chrome.sidebar_hidden;
    // The pane itself reports visibility, which can also change on resize.
    if (!state.focus_layout) state.setFeedback(.transient, if (state.chrome.sidebar_hidden) "sidebar: hidden" else "sidebar: shown");
}

// Mouse completion has the same effect as Tab. Execution still requires Enter.
fn completeReference(l0: std.mem.Allocator, state: *TuiAppState, index: usize) !void {
    const q = findActiveAtQuery(state.composer.items, state.cursor) orelse return;
    var matches: [Layout.at_popup_candidates_cap]usize = undefined;
    if (index >= filterAtCandidates(state.at_candidates.items, q.query, &matches)) return;
    const picked = state.at_candidates.items[matches[index]];
    _ = try comp.applyAtCandidateTracked(l0, &state.composer, &state.cursor, &state.accepted_at_spans, q, picked.name);
    if (picked.kind == .file and comp.imageExtension(picked.name)) state.imageHint();
    state.at_popup_vp = .{};
    state.at_popup_dismissed = false;
}

fn completeArgument(l0: std.mem.Allocator, state: *TuiAppState, name: []const u8, value: []const u8) !void {
    // The name may point into the composer buffer.
    const line = try l0.print("/{s} {s}", .{ name, value });
    defer l0.free(line);
    state.composer.clearRetainingCapacity();
    state.accepted_at_spans.clearRetainingCapacity();
    try state.composer.appendSlice(l0, line);
    state.cursor = line.len;
}

fn completeCommand(l0: std.mem.Allocator, client_opt: ?*serve.Client, state: *TuiAppState, item: state_mod.CommandMenu.Item) !void {
    // Finish the name exactly as if the user had typed the space.
    state.clearComposerDraft(l0);
    try state.composer.append(l0, '/');
    try state.composer.appendSlice(l0, item.name);
    try state.composer.append(l0, ' ');
    // These palette actions use static names and can coexist with a project
    // command. Preserve which entry Tab completed until the draft changes.
    switch (item.action) {
        .diff, .queue, .stash => state.completed_action = item.name,
        else => {},
    }
    state.cursor = state.composer.items.len;
    selectCurrentSlashArgOption(l0, state);
    if (item.action == .builtin and item.action.builtin == .resume_cmd) if (client_opt) |client| sendSessionsListRpc(client, state);
}

fn selectCurrentSlashArgOption(l0: std.mem.Allocator, state: *TuiAppState) void {
    const arg_ctx = findActiveSlashArgContext(state.composer.items) orelse return;
    if (arg_ctx.query.len > 0) return;
    if (arg_ctx.cmd_id != .theme and arg_ctx.cmd_id != .thinking and arg_ctx.cmd_id != .permissions) return;
    var arena: std.heap.ArenaAllocator = .init(l0);
    defer arena.deinit();
    const opts = collectSlashArgOptions(arena.allocator(), state, arg_ctx) catch return;
    const max_vis: usize = if (arg_ctx.cmd_id == .theme) state.panel.field(.theme).options.len else Layout.slash_popup_max_rows;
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
    const max_vis: usize = if (arg_ctx.cmd_id == .theme) state.panel.field(.theme).options.len else Layout.slash_popup_max_rows;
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

fn restoreUnconfirmedSteers(l0: std.mem.Allocator, state: *TuiAppState) !void {
    if (state.req_turn_inject != null and state.pending_steers.items.items.len > 0) return;
    try state.restoreSteerDraft(l0);
}
fn cannotSteerImage(state: *TuiAppState, text: []const u8) bool {
    if (comp.draftImage(text, text.len) == null) return false;
    state.setNotice(state.language().text("Queue images as a follow-up instead of steering", "图片需要排队发送，无法插入进行中的回复"));
    return true;
}

fn submitSteer(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, text: []const u8) bool {
    if (state.turn_interrupt_requested or state.switching_session) {
        state.setNotice(state.language().text("Turn stopping, instruction not sent", "正在停止，本次追加未发送"));
        return false;
    }
    if (cannotSteerImage(state, text)) return false;
    rpc.sendSteerRpc(l0, client, state, text) catch {
        state.setNotice(state.language().text("Failed to send instruction", "追加指令发送失败"));
        return false;
    };
    return true;
}

fn submitOrQueuePrompt(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, text: []const u8) !bool {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        state.setNotice(state.language().text("Enter a message first", "请先输入消息"));
        return false;
    }
    if (state.requireProvider()) return false;
    if (state.req_attachment != null and !state.attachment_preview) {
        state.setNotice(state.language().text("Importing image, try again shortly", "图片正在导入，请稍后发送"));
        return false;
    }
    if (state.switching_session) {
        state.setNotice("session switch in progress");
        return false;
    }
    if (state.durable_queue and state.queue_auto_paused and state.queue.items.items.len > 0) {
        state.setNotice(state.language().text("Queue paused · Ctrl+Q to review", "队列已暂停 · Ctrl+Q 核对"));
        return false;
    }
    if (!state.is_running and state.req_turn_inject != null) {
        if (state.durable_queue) {
            state.setNotice(state.language().text("Waiting for queue confirmation", "正在等待入队确认"));
            return false;
        }
        try state.queue.enqueueWithEpoch(l0, text, .follow_up, state.session_epoch);
    } else if (state.is_running) {
        if (state.durable_queue and state.req_turn_inject != null) {
            state.setNotice(state.language().text("Waiting for queue confirmation", "正在等待入队确认"));
            return false;
        }
        const mode = state.submit_mode_override orelse state.queue.default_mode;
        if (mode == .steer) return submitSteer(l0, client, state, text);
        if (state.durable_queue) {
            rpc.sendTurnInjectRpc(l0, client, state, "follow_up", text) catch |err| {
                if (err != error.PromptWriteFailed) return err;
                state.setNotice(state.language().text("Message not sent", "消息发送失败，已保留草稿"));
                return false;
            };
        } else {
            try state.queue.enqueueWithEpoch(l0, text, .follow_up, state.session_epoch);
        }
        state.setFeedback(.transient, if (state.submit_mode_override != null) "queued as follow-up (Alt+Enter)" else "queued while running");
    } else {
        sendPromptRpc(l0, client, text, state) catch |err| {
            if (err != error.PromptWriteFailed) return err;
            state.setNotice(state.language().text("Message not sent", "消息发送失败，已保留草稿"));
            return false;
        };
    }
    return true;
}

// null means this was not a custom command. A failed submission keeps the draft.
fn tryExecuteCustomSlashCommand(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, text: []const u8) !?bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return null;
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
    const cc = state.findCustomCommand(name) orelse return null;
    const expanded = try expandCustomCommandTemplate(l0, cc.template, args);
    defer l0.free(expanded);
    return try submitOrQueuePrompt(l0, client, state, expanded);
}

fn maybeTriggerOlderMessagesLoad(l0: std.mem.Allocator, client_opt: ?*serve.Client, state: *TuiAppState) void {
    const client = client_opt orelse return;
    if (!state.transcript_has_more_before) return;
    if (state.is_running or state.switching_session or state.req_session_messages != null) return;
    if (state.timeline_vp.total_items > state.last_body_rows and state.timeline_vp.scroll_offset > 0) return;
    state.auto_scroll = false;
    layout_mod.captureScrollAnchor(state);
    sendSessionMessagesRpc(l0, client, state) catch {};
    state.immediate_render_needed = true;
}

fn maybeRefreshResumeSessionsList(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) void {
    if (state.slash_arg_dismissed or state.isModalOpen() or state.queue.focused) return;
    const ctx = findActiveSlashArgContext(state.composer.items) orelse return;
    if (ctx.cmd_id != .resume_cmd) return;
    const query_changed = !std.mem.eql(u8, ctx.query, state.sessionsQuery());
    const needs_upgrade = (state.sessions_req_limit < rpc.resume_sessions_page_limit and state.sessions_has_more);
    if (ctx.query.len == 0) {
        if (query_changed or state.sessions.items.len == 0 or needs_upgrade) {
            sendSessionsListPageRpc(l0, client, state, "", null, rpc.resume_sessions_page_limit, false) catch {};
        }
        return;
    }
    if (query_changed or state.sessions.items.len == 0) {
        sendSessionsListPageRpc(l0, client, state, ctx.query, null, rpc.resume_sessions_page_limit, false) catch {};
    }
}

fn lastMarkdownImage(state: *const TuiAppState) ?[]const u8 {
    var i = state.md.lines.items.len;
    while (i > 0) {
        i -= 1;
        const ln = state.md.lines.items[i];
        if (ln.kind == .code_line or ln.kind == .thinking) continue;
        const start = std.mem.lastIndexOf(u8, ln.text, "![") orelse continue;
        const mid = std.mem.indexOfPos(u8, ln.text, start + 2, "](") orelse continue;
        const end = std.mem.indexOfScalarPos(u8, ln.text, mid + 2, ')') orelse continue;
        const path = ln.text[mid + 2 .. end];
        if (comp.imageExtension(path) and !std.fs.path.isAbsolute(path) and std.mem.indexOf(u8, path, "://") == null) return path;
    }
    return null;
}

fn requestImage(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, preview: bool) !void {
    const io = state.io_opt orelse return;
    state.attachment_preview = preview;
    state.attachment_epoch = state.session_epoch;
    if (preview) {
        const token = comp.draftImage(state.composer.items, state.cursor);
        const path = token orelse lastMarkdownImage(state) orelse {
            state.setNotice(state.language().text("Select a workspace image with @ first", "请先用 @ 选择工作区图片"));
            return;
        };
        var decoded: ?std.json.Parsed([]const u8) = null;
        defer if (decoded) |*v| v.deinit();
        if (token != null and path[0] == '"') decoded = std.json.parseFromSlice([]const u8, l0, path, .{}) catch return error.InvalidReference;
        const params = try l0.print("{{\"path\":{f}}}", .{std.json.fmt(if (decoded) |v| v.value else path, .{})});
        defer l0.free(params);
        state.req_attachment = try client.request("attachment/preview", params);
        return;
    }

    if (state.stub_clipboard_import_for_test) {
        state.req_attachment = try client.request("attachment/import", "{}");
        return;
    }

    // Only an explicit Ctrl+V may query the local graphical clipboard.
    const readers = [_][]const []const u8{
        &.{ "wl-paste", "--no-newline", "--type", "image/png" },
        &.{ "xclip", "-selection", "clipboard", "-t", "image/png", "-o" },
    };
    for (readers) |argv| {
        const res = std.process.run(l0, io, .{
            .argv = argv,
            .stdout_limit = .limited(4 * 1024 * 1024 + 1),
            .stderr_limit = .limited(4096),
            .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(1200) } },
        }) catch |err| switch (err) {
            error.StreamTooLong => return error.ImageTooLarge,
            else => continue,
        };
        defer l0.free(res.stdout);
        defer l0.free(res.stderr);
        if (res.term != .exited or res.term.exited != 0 or res.stdout.len == 0) continue;
        if (res.stdout.len > 4 * 1024 * 1024) return error.ImageTooLarge;
        const enc = std.base64.standard.Encoder;
        const encoded = try l0.alloc(u8, enc.calcSize(res.stdout.len));
        defer l0.free(encoded);
        const params = try l0.print("{{\"png\":\"{s}\"}}", .{enc.encode(encoded, res.stdout)});
        defer l0.free(params);
        state.req_attachment = try client.request("attachment/import", params);
        return;
    }
    state.setNotice(state.language().text("No clipboard PNG (wl-paste / xclip). Use @ for a file.", "未读取到剪贴板 PNG（wl-paste / xclip），可用 @ 选文件"));
}

// Only convert a single existing workspace image, never an arbitrary path in prose.
fn pastedImagePath(state: *const TuiAppState, raw: []const u8) ?[]const u8 {
    const io = state.io_opt orelse return null;
    const root = state.workspaceAbs();
    var path = std.mem.trim(u8, raw, " \t\r\n");
    if (path.len >= 2 and (path[0] == '\'' or path[0] == '"') and path[0] == path[path.len - 1]) path = path[1 .. path.len - 1];
    if (std.mem.startsWith(u8, path, "file://")) path = path[7..];
    if (std.fs.path.isAbsolute(path)) {
        if (root.len == 0 or !std.mem.startsWith(u8, path, root) or path.len <= root.len or path[root.len] != '/') return null;
        path = path[root.len + 1 ..];
    }
    if (!comp.imageExtension(path) or std.mem.indexOfAny(u8, path, "\r\n\x00") != null) return null;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
    const dir = std.Io.Dir.cwd().openDir(io, if (root.len > 0) root else ".", .{}) catch return null;
    defer dir.close(io);
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return if (stat.kind == .file) path else null;
}

pub fn handlePastedText(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState, raw_txt: []const u8) !void {
    if (state.preview != null) return;
    if (!state.isModalOpen() and !state.queue.focused) {
        if (pastedImagePath(state, raw_txt)) |path| return state.insertImage(l0, path);
    }
    try state_mod.insertPastedText(l0, state, raw_txt);
    if (state.focus_key != null and state.completingDraft()) leaveInspection(state);
    maybeRefreshResumeSessionsList(l0, client, state);
    maybeRefreshAtWorkspaceFiles(l0, client, state);
}

pub fn maybeRefreshAtWorkspaceFiles(l0: std.mem.Allocator, client: *serve.Client, state: *TuiAppState) void {
    if (isSlashPopupOpen(state) or state.isModalOpen() or state.queue.focused) return;
    const at_q = findActiveAtQuery(state.composer.items, state.cursor) orelse return;
    if (!std.mem.eql(u8, at_q.query, state.atLatestQuery())) {
        state.setAtLatestQuery(at_q.query);
        state.at_query_gen +%= 1;
    }
    if (state.req_workspace_files != null or state.workspace_files_state == .loading) return;

    // Initial lazy load or retry after failure always fires regardless of local skill hits.
    if (state.workspace_files_state != .loaded) {
        sendWorkspaceFilesRpc(l0, client, state, at_q.query) catch {};
        return;
    }

    if (at_q.query.len == 0) {
        // Each new @ gets a fresh snapshot. Keep skill completions, and
        // continue to filter locally as the user types the rest of the name.
        state.replaceAtCandidatesByKind(l0, .file, &.{}) catch return;
        sendWorkspaceFilesRpc(l0, client, state, "") catch {};
        return;
    }
    if (std.mem.eql(u8, at_q.query, state.lastFileQuery())) return;
    if (state.lastFileQuery().len == 0 and !state.workspace_files_capped) return;
    var tmp: [1]usize = undefined;
    const local_hits = filterAtCandidates(state.at_candidates.items, at_q.query, &tmp);
    if (state.workspace_files_capped or state.lastFileQuery().len > 0 or local_hits == 0) {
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
    if ((slash.spec.id == .provider or slash.spec.id == .model) and state.requireProvider()) return;
    switch (slash.spec.id) {
        .quit => state.should_quit = true,
        .provider => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
                state.panel.selectConfig(.provider);
                if (state.focus_layout) openConfigPicker(l0, state, .provider);
            } else if (state.focus_layout) {
                openSettings(state);
                state.panel.selectConfig(.model);
                openConfigPicker(l0, state, .model);
                for (state.providers.items, 0..) |p, i| {
                    if (std.mem.eql(u8, p.id, arg)) {
                        state.model_picker.filter = i;
                        state.rebuildModelChoices(l0, null);
                        break;
                    }
                }
                state.direct_command_picker = true;
            } else {
                state.savePrevModelForRollback();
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
                state.panel.selectConfig(.model);
                if (state.focus_layout) openConfigPicker(l0, state, .model);
            } else if (std.mem.eql(u8, arg, "refresh")) {
                state.req_models_refresh = client.request("models/refresh", "{}") catch null;
                state.setNotice("refreshing models");
            } else {
                if (state.focus_layout and state.req_model_select != null) return;
                if (!state.focus_layout) state.savePrevModelForRollback();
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
                if (state.focus_layout) {
                    try sendModelSelectRpc(l0, client, state, target_prov, target_model, null);
                    state.setNotice(state.language().text("Checking model…", "正在验证模型…"));
                    return;
                }
                if (target_prov) |pid| {
                    state.setActiveProviderBuf(pid);
                    state.syncSelectionToActiveProvider();
                }
                state.setActiveModelBuf(target_model);
                state.setActiveModelSpecBuf(target_model);
                state.syncSelectionToActiveModel();
                try sendModelSelectRpc(l0, client, state, target_prov, target_model, null);
                state.setNotice("model selected");
            }
        },
        .thinking => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
                state.panel.selectConfig(.effort);
            } else if (parseCanonicalEffortStr(arg)) |norm_eff| {
                if (!state.active_supports_reasoning) {
                    state.setEffortIdxByStr("off");
                    state.setNotice("effort locked: off");
                } else {
                    state.savePrevModelForRollback();
                    state.setEffortIdxByStr(norm_eff);
                    try sendEffortSelectRpc(l0, client, state, state.activeEffortStr());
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
                state.panel.selectConfig(.permission_mode);
            } else if (parseCanonicalPermStr(arg)) |norm| {
                const pf = state.panel.fieldPtr(.permission_mode);
                const prev_opt = if (state.pending_config_txs[ConfigFieldId.permission_mode.idx()] != null)
                    state.committed_perm_opt
                else if (state.perm_preview_orig_opt) |orig|
                    orig
                else
                    pf.selected_opt;
                state.perm_preview_orig_opt = null;
                state.preview_perm_opt = null;
                setFieldOptionByStr(pf, norm);
                const next_opt = pf.selected_opt;
                state.committed_perm_opt = next_opt;
                state.setNotice(norm);
                try rpc.sendConfigSetFieldRpc(l0, client, state, .permission_mode, prev_opt, next_opt);
            } else {
                state.setNotice("invalid permission mode (ask|auto|full-access)");
            }
        },
        .config => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                state.panel.openTab(.config);
                if (state.focus_layout) state.panel.selectConfig(.model);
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
            if (state.is_running) {
                state.setNotice("cannot reconcile while running (Esc to interrupt)");
                return;
            }
            const lang = state.language();
            if (state.req_outcome_reconcile != null) return state.setNotice(lang.text("Review in progress", "正在核对，请稍候"));
            if (state.unknown_calls.items.len == 0) return state.setNotice(lang.text("No unresolved calls", "没有待核对的工具调用"));
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            const end = std.mem.indexOfAny(u8, arg, " \t") orelse arg.len;
            const index: usize = if (end == 0) 0 else blk: {
                const target = arg[0..end];
                for (state.unknown_ops.items, 0..) |op, i| {
                    if (op.has_host_op_id and std.ascii.eqlIgnoreCase(&op.host_op_id, target)) break :blk i;
                }
                if (state.unknown_ops.items.len > 0) {
                    var cid_match: ?usize = null;
                    for (state.unknown_ops.items, 0..) |op, i| {
                        if (std.mem.eql(u8, op.call_id, target)) {
                            if (cid_match != null) {
                                return state.setNotice(lang.text("Ambiguous call ID; specify host_op_id", "调用 ID 不唯一，请指定 host_op_id"));
                            }
                            cid_match = i;
                        }
                    }
                    if (cid_match) |idx| break :blk idx;
                }
                for (state.unknown_calls.items, 0..) |id, i| {
                    if (std.mem.eql(u8, id, target)) break :blk i;
                }
                return state.setNotice(lang.text("Unknown call ID", "找不到该调用 ID"));
            };
            state.cancelReconcile(l0);
            state.reconcile_review = .{ .index = index, .note = try l0.dupe(u8, std.mem.trim(u8, arg[end..], " \t")) };
            state.panel.openTab(.status);
        },
        .help => state.panel.openTab(.help),
        .theme => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            const tf = state.panel.fieldPtr(.theme);
            const committed_prev_opt = if (state.pending_config_txs[ConfigFieldId.theme.idx()] != null)
                state.pending_config_txs[ConfigFieldId.theme.idx()].?.prev_opt
            else if (state.theme_preview_orig_opt) |orig|
                orig
            else
                tf.selected_opt;
            const was_system = tf.options.len > 0 and
                std.mem.eql(u8, tf.options[@min(committed_prev_opt, tf.options.len - 1)], "system");
            if (arg.len == 0) {
                tf.selected_opt = (tf.selected_opt + 1) % tf.options.len;
            } else if (findPanelOptionIdx(tf.options, arg)) |oi| {
                tf.selected_opt = oi;
            } else {
                state.setNotice("Unknown theme. Use /theme");
                return;
            }
            state.theme_preview_orig_opt = null;
            const next_opt = tf.selected_opt;
            state.theme_mode = resolveTheme(state.panel.currentTheme(), state.no_color);
            if (!was_system and std.mem.eql(u8, tf.value(), "system")) {
                vx.queryColor(tty_w, .bg) catch {};
            }
            state.needs_full_refresh = true;
            state.setNotice(if (state.focus_layout) comp.optionLabel(state.language(), .theme, tf.value()) else tf.value());
            try rpc.sendConfigSetFieldRpc(l0, client, state, .theme, committed_prev_opt, next_opt);
        },
        .timeline => {
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len > 0) {
                if (theme.TimelinePreset.fromStr(arg)) |preset| {
                    if (applyTimelinePreset(l0, state, preset)) {
                        var nb: [48]u8 = undefined;
                        state.setFeedback(.transient, std.fmt.bufPrint(&nb, "timeline: {s}", .{preset.toStr()}) catch "timeline updated");
                    }
                    return;
                }
            }
            if (state.focus_layout) {
                if (arg.len > 0) return state.setNotice(state.language().text("Unknown preset. Use /timeline", "未知预设，请使用 /timeline 选择"));
                openTimelinePicker(state);
                state.direct_command_picker = true;
            } else state.panel.openTab(.timeline);
            state.setFeedback(.routine, "timeline settings");
        },
        .compact => {
            if (state.is_running) {
                state.setNotice("cannot compact while running (Esc to interrupt)");
                return;
            }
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
                if (state.focus_layout) {
                    openRewindPanel(l0, client, state);
                    state.rewind_request = .{ .turn = parsed.turn_idx, .files = parsed.restore_files };
                    return;
                }
                try sendSessionRewindRpc(l0, client, state, parsed.turn_idx, parsed.restore_files);
                state.setNotice("rewinding...");
            } else {
                state.setNotice("usage: /rewind [turn] [--files]");
            }
        },
        .new => {
            if (state.switching_session or state.req_session_new != null) {
                state.setNotice("session switch already in progress");
                return;
            }
            if (state.durable_queue and state.queue.items.items.len > 0) {
                state.setNotice(state.language().text("Review pending messages first · Ctrl+Q", "请先用 Ctrl+Q 处理排队消息"));
                return;
            }
            if (state.is_running) {
                rpc.sendTurnInterruptScopedRpc(l0, client, state, null, .whole_tree) catch {};
            }
            state.revertAllPreviews(l0);
            state.switching_session = true;
            state.req_session_new = client.request("session/new", "{}") catch |err| {
                state.switching_session = false;
                return err;
            };
            // /new interrupts the current turn. A busy reply must not
            // promote an unresolved instruction to a fresh turn.
            if (state.pending_steers.items.items.len != 0) state.steer_draft_pending = true;
            state.setNotice("starting new session...");
        },
        .resume_cmd => {
            if (state.switching_session) {
                state.setNotice("session switch already in progress");
                return;
            }
            if (state.is_running) {
                state.setNotice("cannot resume while running (Esc to interrupt)");
                return;
            }
            const arg = std.mem.trim(u8, slash.args, " \t\r\n");
            if (arg.len == 0) {
                sendSessionsListRpc(client, state);
                state.clearComposerDraft(l0);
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
        .mcp => {
            state.req_mcp_status = client.request("mcp/status", "{}") catch null;
            state.setNotice("loading mcp status");
        },
        .agents => openAgentsModal(client, state),
        .reload => {
            state.invalidatePathCache();
            if (state.req_ext_reload == null) {
                state.req_ext_reload = client.request("ext/reload", "{}") catch null;
            } else {
                state.ext_reload_queued = true;
            }
            sendWorkspaceFilesRpc(l0, client, state, "") catch {};
            state.setNotice("reloading extensions");
        },
    }
}

pub fn openAgentsModal(client: *serve.Client, state: *TuiAppState) void {
    state.panel.open = false;
    state.rewind_panel_open = false;
    state.queue.focused = false;
    state.agents_modal_open = true;
    var sel: usize = if (state.subagents.items.len > 0 and !state.child_view.active) 1 else 0;
    if (state.child_view.active) {
        for (state.subagents.items, 0..) |sub, i| {
            if (std.mem.eql(u8, sub.session_id, state.child_view.sessionId())) {
                sel = i + 1;
                break;
            }
        }
    }
    state.agents_vp = .{
        .total_items = 1 + state.subagents.items.len,
        .selected = sel,
    };
    rpc.sendSessionChildrenRpc(client, state);
    state.immediate_render_needed = true;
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
    _ = state.flushTimelinePrefsToDisk(l0);
    state.queue.focused = false;
    state.clearRewindTurns(l0);
    state.rewind_request = null;
    state.rewind_confirm = false;
    state.rewind_vp = .{};
    state.rewind_panel_open = true;
    state.rewind_step = .pick_turn;
    state.rewind_restore_files = false;
    sendSessionTurnsRpc(client, state);
    state.setNotice(if (state.focus_layout) "" else "rewind: select turn");
}

/// Ctrl+O and block-focus keys. Returns true when the key was consumed.
/// `key` is borrowed_in_cb. Focus mode ends on Esc or any printable key (which then reaches the composer).
fn handleTranscriptFocusKey(l0: std.mem.Allocator, state: *TuiAppState, key: vaxis.Key) !bool {
    if (key.matches('o', .{ .ctrl = true })) {
        _ = try layout_mod.toggleLatestActivity(l0, state);
        const msg = switch (state.global_detail_fold) {
            .inherit => "details: default",
            .expanded => "details: expanded",
            .collapsed => "details: collapsed",
        };
        state.setFeedback(if (state.focus_layout) .routine else .transient, msg);
        return true;
    }
    const go_up = key.matches(vaxis.Key.up, .{ .alt = true });
    if (go_up or key.matches(vaxis.Key.down, .{ .alt = true })) {
        if (state.completingDraft()) return true;
        if (state.focus_key == null) state.follow_before_inspect = state.auto_scroll;
        if (!layout_mod.focusStep(state, if (go_up) -1 else 1)) state.setFeedback(.transient, state.language().text("No foldable blocks", "没有可折叠的内容"));
        return true;
    }
    if (state.focus_key == null) return false;
    if (key.matches(vaxis.Key.escape, .{})) {
        leaveInspection(state);
        return true;
    }
    if (key.matches(vaxis.Key.enter, .{}) or (key.matches(' ', .{}) and !key.mods.ctrl and !key.mods.alt)) {
        if (!try layout_mod.focusToggle(l0, state)) leaveInspection(state);
        return true;
    }
    if (!key.mods.ctrl and !key.mods.alt and (key.text != null or isPrintableUnicodeScalar(key.codepoint))) {
        leaveInspection(state); // fall through to composer
    }
    return false;
}

fn leaveInspection(state: *TuiAppState) void {
    state.focus_key = null;
    if (state.focus_layout and state.follow_before_inspect) {
        state.auto_scroll = true;
        state.scroll_anchor = null;
    }
    state.follow_before_inspect = false;
}

/// Approval preview keys: `t` unified/split, `f` fullscreen; in fullscreen Up/Down/Left/Right/PgUp/PgDn/Home/End/h/j/k/l scroll,
/// Esc or `f` leaves, and all non-ctrl/non-alt keys are consumed exclusively so Enter/y/a never leak through.
pub fn handleApprovalPreviewKey(state: *TuiAppState, approval_id: u64, key: vaxis.Key) bool {
    if (key.mods.ctrl or key.mods.alt) return false;
    const pv = &state.approval_preview;
    const preview = pv.forApproval(approval_id) orelse return false;
    if (pv.fullscreen) {
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('f', .{})) {
            pv.fullscreen = false;
            return true;
        }
        if (preview.* == .diff and key.matches('t', .{})) {
            pv.split_toggled = !pv.split_toggled;
            pv.hscroll = 0;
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
        if (key.matches(vaxis.Key.left, .{}) or key.matches(vaxis.Key.left, .{ .shift = true }) or key.matches('h', .{}) or key.matches('H', .{ .shift = true })) {
            if (preview.* == .diff) pv.hscroll -|= if (key.mods.shift) 16 else 4;
            return true;
        }
        if (key.matches(vaxis.Key.right, .{}) or key.matches(vaxis.Key.right, .{ .shift = true }) or key.matches('l', .{}) or key.matches('L', .{ .shift = true })) {
            if (preview.* == .diff) pv.hscroll +|= if (key.mods.shift) 16 else 4;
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
            pv.hscroll = 0;
            return true;
        }
        if (key.matches(vaxis.Key.end, .{})) {
            pv.scroll = std.math.maxInt(usize);
            return true;
        }
        // Exclusive fullscreen modal capture: never leak Enter/y/a/etc. to approval confirmation.
        return true;
    }
    if (preview.* == .diff and key.matches('t', .{})) {
        pv.split_toggled = !pv.split_toggled;
        pv.hscroll = 0;
        return true;
    }
    if (key.matches('f', .{})) {
        pv.fullscreen = true;
        pv.scroll = 0;
        pv.hscroll = 0;
        return true;
    }
    return false;
}

test "Wave 2a input: P0-01 approval barrier & fullscreen hscroll exclusive capture" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var client = serve.Client.connectFd(gpa, io, dev_null.handle);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    state.pending_approval = state_mod.PendingApproval.fromTool(77, "edit");
    state.approval_preview.approval_id = 77;
    state.approval_preview.preview = .{ .diff = .{} };

    // Unrendered approval (presented_approval_id == null) blocks 'y' and Enter, allows Esc
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'y' });
    try std.testing.expectEqual(state_mod.ModalSubmitState.pending, state.pending_approval.?.submit_state);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(state_mod.ModalSubmitState.pending, state.pending_approval.?.submit_state);

    // Presented approval allows fullscreen preview; fullscreen consumes Enter without confirming and updates hscroll
    state.presented_approval_id = 77;
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'f' });
    try std.testing.expect(state.approval_preview.fullscreen);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'l' });
    try std.testing.expectEqual(@as(usize, 4), state.approval_preview.hscroll);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.right, .mods = .{ .shift = true } });
    try std.testing.expectEqual(@as(usize, 20), state.approval_preview.hscroll);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'h' });
    try std.testing.expectEqual(@as(usize, 16), state.approval_preview.hscroll);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(state_mod.ModalSubmitState.pending, state.pending_approval.?.submit_state);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.home });
    try std.testing.expectEqual(@as(usize, 0), state.approval_preview.hscroll);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!state.approval_preview.fullscreen);
}

test "Wave 2a input: P0-02 preview isolation, P0-03 busy slash, P1-08 3-state fold, P1-16/P2-08/P2-10" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer dev_null.close(io);
    var client = serve.Client.connectFd(gpa, io, dev_null.handle);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var vx = try vaxis.init(io, gpa, &env_map, .{});
    var null_buf: [64]u8 = undefined;
    var null_w: std.Io.Writer = .fixed(&null_buf);
    defer vx.deinit(gpa, &null_w);
    var state = TuiAppState.init(false);
    defer state.deinit(gpa);

    // P0-02: /permissions preview blocks Shift+Tab mutation and reverts cleanly on Esc
    const orig_perm = state.panel.field(.permission_mode).selected_opt;
    try state.composer.appendSlice(gpa, "/permissions ");
    state.cursor = state.composer.items.len;
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.down });
    try std.testing.expect(state.perm_preview_orig_opt != null);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } });
    try std.testing.expectEqual(@as(?u64, null), state.req_config_set);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(orig_perm, state.panel.field(.permission_mode).selected_opt);
    state.clearComposerDraft(gpa);

    // P0-03: /compact, /resume, /reconcile rejected while running
    state.is_running = true;
    for ([_][]const u8{ "/compact", "/resume s1", "/reconcile c1 ok" }) |cmd_s| {
        const sp = comp.resolveSlashCommand(cmd_s).?;
        try executeSlashCommand(gpa, &vx, &null_w, &client, &state, sp);
        try std.testing.expectEqual(@as(?u64, null), state.req_session_compact);
        try std.testing.expectEqual(@as(?u64, null), state.req_session_resume);
    }

    // Ctrl+C preserves paused items and keeps any new draft separate.
    try state.queue.enqueueWithEpoch(gpa, "queued-follow-up", .follow_up, state.session_epoch);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'c', .mods = .{ .ctrl = true } });
    try std.testing.expect(state.queue_auto_paused);
    try std.testing.expectEqualStrings("queued-follow-up", state.queue.items.items[0].text);
    try std.testing.expectEqualStrings("", state.composer.items);
    state.is_running = false;
    state.queue.clear(gpa);

    // P2-10: Ctrl+W deletes word before cursor; P1-08: Ctrl+O preserves manual fold_overrides across 3-state cycle
    try state.toggleFoldOverride(gpa, 999, false);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(state_mod.GlobalDetailFold.expanded, state.global_detail_fold);
    try std.testing.expect(state.fold_overrides.get(999) != null);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(state_mod.GlobalDetailFold.collapsed, state.global_detail_fold);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(state_mod.GlobalDetailFold.inherit, state.global_detail_fold);

    state.clearComposerDraft(gpa);
    try state.composer.appendSlice(gpa, "hello world");
    state.cursor = state.composer.items.len;
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'w', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("hello ", state.composer.items);

    // Ctrl+P cancels setup and clears the credential buffer.
    state.panel.openTab(.config);
    try state.connection.key.appendSlice(gpa, "sk-secret");
    state.connectionStep(.key);
    try handleKeyPress(gpa, &vx, &null_w, &client, &state, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(!state.panel.open);
    try std.testing.expect(!state.editingProviderSetup());
    try std.testing.expectEqual(@as(usize, 0), state.connection.key.items.len);

    // Pass 26: overlapping /new preserves first req_session_new while switching_session is active.
    state.switching_session = false;
    state.req_session_new = null;
    const new_cmd = comp.resolveSlashCommand("/new").?;
    try executeSlashCommand(gpa, &vx, &null_w, &client, &state, new_cmd);
    const first_new_req = state.req_session_new;
    try std.testing.expect(state.switching_session);
    try std.testing.expect(first_new_req != null);
    try executeSlashCommand(gpa, &vx, &null_w, &client, &state, new_cmd);
    try std.testing.expectEqual(first_new_req, state.req_session_new);
    state.switching_session = false;
    state.req_session_new = null;
}
