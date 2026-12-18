//! tui/fsm.zig — abstract TUI state machine (the "model") plus its exhaustive model checker.
//!
//! The model is a *nondeterministic abstraction* of `TuiAppState` + `input.handleKeyPress` +
//! `rpc.handleRpcEvent`: every real step must land in the abstract successor set (see the
//! conformance tests in tests.zig). `docs/TUI_FSM.md` is the human spec, `docs/tui_fsm.json` the
//! machine-readable export; a test keeps both in sync with this file.
//!
//! Structure: `State` (interaction machine, product of orthogonal dims) × `View` (sidebar, size
//! class and detail visibility). `step` takes an event in a `State` and returns every possible successor;
//! `View` is advanced by `viewStep`, but only for events the interaction machine lets through
//! (`Succ.view == true`), mirroring the real priority chain in input.zig.
//!
//! Ownership: no pointers cross this module boundary; everything is passed and returned by value.

const std = @import("std");

// ════════════════ § 1 公共 API ════════════════

/// ZBIT_FOCUS flavour of the UI. `focus` is the production default (ZBIT_FOCUS != "0").
pub const Layout = enum(u1) { classic, focus };

/// Top-most capture layer that arrives asynchronously (SSE / RPC) and outranks `Base`.
pub const Overlay = enum(u4) {
    none,
    preview, // attachment image preview (state.preview != null)
    q_list, // ask_user_question: option list
    q_other, // ask_user_question: free-text "Other…"
    q_submit, // ask_user_question: response in flight
    ap_unseen, // approval pending but not yet presented (keys: n/Esc deny only)
    ap_list, // approval modal
    ap_note, // approval: deny-with-note editor
    ap_submit, // approval: response in flight
};

/// FIFO interaction queue behind the active approval / question modal (`TuiAppState.interaction_queue`).
pub const IQueue = enum(u2) { none, ap, q };

/// Exactly one base layer is active; it is the highest-priority non-overlay capture layer.
pub const Base = enum(u6) {
    main,
    agents, // /agents session tree switcher modal (agents_modal_open)
    review, // diff review (review_line != null)
    rewind_turns, // pick a turn
    rewind_mode, // classic: pick conversation / conversation+files
    rewind_clear, // confirm chat-only rewind / clear all (RewindStep.confirm_chat)
    rewind_scope, // focus: pick scope
    rewind_confirm, // focus: confirm file+chat rewind
    reconcile, // /reconcile unresolved-WAL-call list
    reconcile_confirm, // /reconcile two-step 'y' confirmation
    panel_config,
    panel_context,
    panel_jobs,
    panel_status,
    panel_help,
    panel_timeline,
    panel_timeline_edit, // nested timeline picker
    pick_plain, // classic model/provider picker
    pick_preview, // theme/view picker (live preview, Esc reverts) and focus option pickers
    pick_models, // focus: searchable model picker
    pick_providers, // focus: provider manager list
    prov_detail,
    prov_confirm, // remove-provider confirmation
    setup_name,
    setup_rename,
    setup_choice,
    setup_address,
    setup_key,
    setup_checking,
    setup_failed,
    setup_models,
    setup_manual,
    setup_saving,
};

pub const Phase = enum(u2) {
    welcome, // empty transcript, idle
    idle,
    running, // is_running
    interrupting, // is_running && turn_interrupt_requested
};

/// Composer content class. `s1` is "/" (full menu, first item selected), `s1o` a menu with some
/// other item selected or a filtered query, `sx` a slash word with zero matches, `arg` "/cmd " with an argument picker.
pub const Composer = enum(u3) { empty, ws, text, at, s1, s1o, sx, arg };

pub const QFocus = enum(u2) { none, list, edit };
pub const QAct = enum(u2) { follow, steer, cancel };
pub const Provider = enum(u1) { configured, deferred };

pub const State = packed struct {
    layout: Layout,
    overlay: Overlay = .none,
    iqueue: IQueue = .none, // FIFO queued follow-up interaction behind active ap_*/q_*
    base: Base = .main,
    phase: Phase = .welcome,
    composer: Composer = .empty,
    dismissed: bool = false, // popup dismissed (s1/s1o/sx/arg/at)
    unk: bool = false, // unknown "/word" awaiting a confirming second Enter
    qf: QFocus = .none,
    qact: QAct = .follow,
    queue: u2 = 0,
    qwait: bool = false, // focus: turn ended while queue was focused; resumes on Esc/Ctrl+Q
    child: bool = false, // read-only child subagent transcript view (child_view.active)
    subag: bool = false, // at least one child subagent exists in the session tree
    ucall: bool = false, // at least one unresolved WAL tool call awaits /reconcile
    block: bool = false, // transcript block focus (Alt+Up/Down)
    stash: bool = false,
    draft_saved: bool = false, // composer held text when queue editing began
    esc_armed: bool = false, // esc_count == 1
    cc_armed: bool = false, // ctrl_c_armed
    prov: Provider = .configured,
    typed: bool = false, // active connection-wizard input is non-empty (non-whitespace)
    aws: bool = false, // active wizard input has whitespace-only bytes (cleared by Ctrl+C, fails trim)
    ktyped: bool = false, // connection key buffer is non-empty across checking/models/manual/failed
    aprefill: bool = false, // connection address buffer holds a valid http(s) URL
    otyped: bool = false, // question 'Other' / approval deny-note input has non-whitespace text
    ows: bool = false, // question 'Other' / approval deny-note has whitespace-only bytes
    subnote: bool = false, // ap_submit/q_submit came from ap_note/q_other
    mode: u2 = 0, // connection form mode: 0 first-time, 1 adding, 2 editing from settings, 3 editing from manager
    origin: bool = false, // focus: panel was opened from a palette prefix (command_origin parked)
    orig_s1: bool = false, // focus: parked command_origin was "/" at index 0 (.s1)
    direct: bool = false, // focus: picker opened directly by a /command (Esc closes whole panel)
    psel: u1 = 0, // prov_detail/confirm/setup(mode=3): 0 = active provider p1, 1 = inactive p2
    qsel: u2 = 0, // q_list selected option (0..1 = options, 2 = "Other…")
    sel: u3 = 0, // list selection in rewind_turns (0..3), pick_providers (0..2), prov_detail (0..4), agents (0..1)
    row: u5 = 0, // config panel selected field (ConfigFieldId index); rewind_scope: scope (0..2)
    asel: u2 = 0, // approval modal selected option (0..3)
    pnl: bool = false, // setup_* only: the data panel is open underneath
    fromset: bool = false, // setup_choice opened from settings (Esc -> deferred, panel stays)
    preset: u2 = 0, // connection preset (0 = custom endpoint, 1..2 = built-in URLs)
    rv_under: bool = false, // review_line stays set underneath a rewind/agents modal
    rpres: bool = false, // reconcile_confirm was rendered at least once (enables 'y')
    mswitch: bool = false, // pick_models has an in-flight model/select request
    diff: bool = false, // transcript has a reviewable diff
    retry: bool = false, // a failed turn left a retry prompt
    attach: bool = false, // image request in flight (ctrl_v import, or alt_i preview when `aprev`)
    aprev: bool = false, // the in-flight request is a preview request
    apseen: bool = false, // the pending approval has been presented (a frame was drawn)
    hist: bool = false, // prompt history is non-empty (Up recalls)
    browsing: bool = false, // composer shows a recalled history entry
    quit: bool = false,
};

pub const Size = enum(u2) { narrow, normal, wide };
pub const Detail = enum(u2) { inherit, expanded, collapsed };

pub const View = packed struct {
    size: Size = .normal,
    sidebar_hidden: bool,
    details: Detail = .inherit,
};

pub const Event = enum(u8) {
    // ── keys ──
    esc,
    enter,
    alt_enter,
    tab,
    shift_tab,
    up,
    down,
    left,
    right,
    backspace,
    page_up,
    page_down,
    ctrl_c,
    ctrl_p,
    ctrl_b,
    ctrl_o,
    ctrl_t, // Unbound in the transcript. Exercise it while a step has focus.
    ctrl_q,
    ctrl_d,
    ctrl_s,
    ctrl_z,
    ctrl_r,
    ctrl_g,
    ctrl_y,
    ctrl_l,
    ctrl_v,
    alt_up,
    alt_down,
    alt_e,
    alt_i,
    space,
    ch_slash,
    ch_at,
    ch_x,
    ch_y,
    ch_n,
    ch_a,
    ch_d,
    ch_q,
    ch_r,
    ch_s,
    ch_j,
    ch_k,
    ch_f,
    ch_t,
    ch_1,
    ch_2,
    ch_3,
    ch_4,
    ch_5,
    ch_6,
    // ── paste / window ──
    paste,
    resize_narrow,
    resize_normal,
    resize_wide,
    // ── SSE / RPC ──
    sse_text,
    sse_diff,
    sse_subagent,
    sse_approval,
    sse_approval_resolved,
    sse_question,
    sse_unknown_call,
    sse_done_ok,
    sse_done_err,
    rpc_error,
    rpc_eof,
    rsp_ok,
    rsp_turns,
    rsp_preview,
    rsp_unconfigured,
    rsp_probe_ok,
    rsp_probe_fail,
    frame,
    // ── composite (typed command + Enter) ──
    cmd_config,
    cmd_model,
    cmd_provider,
    cmd_rewind,
    cmd_status,
    cmd_agents,
    cmd_reconcile,
    cmd_timeline,
    cmd_diff,
    cmd_quit,
};

pub const event_count = @typeInfo(Event).@"enum".field_names.len;

pub const Kind = enum { key, paste, window, sse, rpc, composite };

pub fn kindOf(e: Event) Kind {
    return switch (e) {
        .paste => .paste,
        .resize_narrow, .resize_normal, .resize_wide => .window,
        .sse_text, .sse_diff, .sse_subagent, .sse_approval, .sse_approval_resolved, .sse_question, .sse_unknown_call, .sse_done_ok, .sse_done_err => .sse,
        .rpc_error, .rpc_eof, .rsp_ok, .rsp_turns, .rsp_preview, .rsp_unconfigured, .rsp_probe_ok, .rsp_probe_fail, .frame => .rpc,
        .cmd_config, .cmd_model, .cmd_provider, .cmd_rewind, .cmd_status, .cmd_agents, .cmd_reconcile, .cmd_timeline, .cmd_diff, .cmd_quit => .composite,
        else => .key,
    };
}

/// Observable side effect (JSON-RPC request sent or process-level action).
pub const Fx = enum {
    none,
    interrupt, // turn/interrupt
    turn_send, // turn/send
    turn_inject, // turn/inject
    approval_allow,
    approval_deny,
    question_answer,
    question_cancel,
    session_turns,
    session_rewind,
    reconcile, // outcome/reconcile
    config_set,
    provider_probe,
    attachment,
    quit,
};

pub const Succ = struct {
    s: State,
    fx: Fx = .none,
    /// The event is also delivered to the `View` component (sidebar / fold / size).
    view: bool = false,
    /// Self-loop that is deliberately ignored by the real code (explicit-ignore accounting).
    ignored: bool = false,
    /// Outcome depends on data the model abstracts away (highlighted menu item, multi-char draft).
    pick: bool = false,
};

pub const max_succ = 84;

pub const Out = struct {
    items: [max_succ]Succ,
    n: u8,

    fn empty() Out {
        @setRuntimeSafety(false);
        var o: Out = undefined;
        o.n = 0;
        return o;
    }

    pub fn slice(self: *const Out) []const Succ {
        return self.items[0..self.n];
    }
    fn add(self: *Out, succ: Succ) void {
        @setRuntimeSafety(false);
        for (self.items[0..self.n]) |*existing| {
            if (keyOf(existing.s) == keyOf(succ.s) and existing.fx == succ.fx and existing.view == succ.view) {
                existing.ignored = existing.ignored and succ.ignored;
                existing.pick = existing.pick and succ.pick;
                return;
            }
        }
        self.items[self.n] = succ;
        self.n += 1;
    }
};

pub fn initial(layout: Layout) State {
    return .{ .layout = layout };
}

pub fn initialView(layout: Layout) View {
    return .{ .sidebar_hidden = layout == .focus };
}

/// First-run state: no provider configured, the connection wizard is shown on the welcome screen.
pub fn firstRun(layout: Layout) State {
    var s = initial(layout);
    s.base = .setup_choice;
    s.prov = .deferred;
    s.pnl = true;
    return s;
}

// ════════════════ § 2 transition function ════════════════

fn isRunning(s: State) bool {
    return s.phase == .running or s.phase == .interrupting;
}

fn isSetup(b: Base) bool {
    return @backingInt(b) >= @backingInt(Base.setup_name);
}
fn isRewind(b: Base) bool {
    return @backingInt(b) >= @backingInt(Base.rewind_turns) and @backingInt(b) <= @backingInt(Base.rewind_confirm);
}
fn isReconcile(b: Base) bool {
    return b == .reconcile or b == .reconcile_confirm;
}
fn isPanel(b: Base) bool {
    return @backingInt(b) >= @backingInt(Base.reconcile) and @backingInt(b) <= @backingInt(Base.prov_confirm);
}

fn isSetupInput(b: Base) bool {
    return switch (b) {
        .setup_name, .setup_rename, .setup_address, .setup_key, .setup_manual, .setup_models => true,
        else => false,
    };
}

fn isInteractionOverlay(ov: Overlay) bool {
    return ov != .none and ov != .preview;
}

/// Brings a state to canonical form so unreachable-by-construction variants collapse.
fn canon(in: State) State {
    @setRuntimeSafety(false);
    var s = in;
    if (s.composer == .empty or s.composer == .text or s.composer == .ws) {
        s.dismissed = false;
    }
    if (s.composer != .sx) s.unk = false;
    if (s.qf != .list) s.qact = .follow;
    if (s.qf != .edit) s.draft_saved = false;
    if (s.queue == 0) {
        s.qf = .none;
        s.qact = .follow;
        s.draft_saved = false;
        s.qwait = false;
    }
    // An active completion and a selected transcript row cannot both own Enter.
    if (s.block and !s.dismissed and s.qf == .none and s.base == .main and s.overlay == .none) {
        switch (s.composer) {
            .s1, .s1o, .sx, .arg => s.block = false,
            .at => if (s.layout == .focus) {
                s.block = false;
            },
            else => {},
        }
    }
    if (s.layout != .focus or isRunning(s)) s.qwait = false;
    switch (s.base) {
        .rewind_turns, .rewind_mode, .rewind_clear, .rewind_scope, .rewind_confirm, .pick_providers, .prov_detail, .prov_confirm, .setup_name, .agents => {},
        else => s.sel = 0,
    }
    switch (s.base) {
        .main, .agents, .review, .rewind_turns, .rewind_mode, .rewind_clear, .rewind_confirm => s.row = 0,
        else => {},
    }
    if (s.composer == .empty) s.browsing = false;
    if (!isInteractionOverlay(s.overlay)) {
        s.otyped = false;
        s.ows = false;
        s.iqueue = .none;
    }
    if (s.otyped) s.ows = false;
    if (s.overlay != .q_list and s.overlay != .q_other and s.overlay != .q_submit) s.qsel = 0;
    if (s.overlay != .q_submit and s.overlay != .ap_submit) s.subnote = false;
    if (s.overlay != .ap_list and s.overlay != .ap_note and s.overlay != .ap_submit) s.asel = 0;
    if (s.overlay != .ap_unseen and s.overlay != .ap_list and s.overlay != .ap_note and s.overlay != .ap_submit) s.apseen = false;
    if (!s.attach) s.aprev = false;
    if (!isSetup(s.base)) {
        s.typed = false;
        s.aws = false;
        s.ktyped = false;
        s.aprefill = false;
        s.mode = 0;
        s.pnl = false;
        s.fromset = false;
        s.preset = 0;
    } else if (!isSetupInput(s.base)) {
        s.typed = false;
        s.aws = false;
    }
    if (s.typed) s.aws = false;
    if (s.base != .rewind_turns and s.base != .prov_detail and s.base != .prov_confirm and !(isSetup(s.base) and s.mode == 3)) s.psel = 0;
    if (s.base != .reconcile_confirm and s.base != .setup_saving) s.rpres = false;
    if (s.base != .pick_models) s.mswitch = false;
    if (s.base == .main or s.base == .agents or s.base == .review or isRewind(s.base)) {
        s.origin = false;
        s.orig_s1 = false;
        s.direct = false;
    }
    if (!s.origin) s.orig_s1 = false;
    if (!isRewind(s.base) and s.base != .agents) s.rv_under = false;
    if (s.phase == .welcome and s.queue != 0) s.phase = .idle;
    return s;
}

fn one(s: State, fx: Fx) Out {
    var o = Out.empty();
    o.add(.{ .s = canon(s), .fx = fx });
    return o;
}

fn ignore(s: State) Out {
    var o = Out.empty();
    o.add(.{ .s = s, .ignored = true });
    return o;
}

/// Promotes the head of the FIFO interaction queue into `overlay` (matching `TuiAppState.promoteNextInteraction`).
fn promoteInteraction(n: *State) void {
    n.otyped = false;
    n.ows = false;
    n.subnote = false;
    n.asel = 0;
    n.qsel = 0;
    n.apseen = false;
    switch (n.iqueue) {
        .none => n.overlay = .none,
        .ap => {
            n.overlay = .ap_unseen;
            n.iqueue = .none;
        },
        .q => {
            n.overlay = .q_list;
            n.iqueue = .none;
        },
    }
}

/// Every possible successor of `s` under `e`. Never empty.
pub fn step(s: State, e: Event) Out {
    @setRuntimeSafety(false);
    if (s.quit) return ignore(s);
    return switch (kindOf(e)) {
        .key, .paste, .composite => stepInput(s, e),
        .window => blk: {
            var o = Out.empty();
            o.add(.{ .s = s, .view = true });
            break :blk o;
        },
        .sse, .rpc => stepAsync(s, e),
    };
}

// ---- asynchronous events ------------------------------------------------------------------

fn stepAsync(s: State, e: Event) Out {
    @setRuntimeSafety(false);
    var n = s;
    switch (e) {
        .sse_text => {
            if (s.phase != .running) return ignore(s);
            return one(s, .none);
        },
        .sse_diff => {
            if (s.phase != .running) return ignore(s);
            n.diff = true;
            return one(n, .none);
        },
        .sse_subagent => {
            if (s.phase != .running or s.subag) return ignore(s);
            n.subag = true;
            return one(n, .none);
        },
        .sse_unknown_call => {
            if (isRunning(s) or s.ucall) return ignore(s);
            n.ucall = true;
            if (n.phase == .welcome) n.phase = .idle;
            return one(n, .none);
        },
        .sse_approval => {
            if (s.phase != .running or s.overlay == .preview) return ignore(s);
            n.unk = false;
            if (s.overlay == .none) {
                n.overlay = .ap_unseen;
                n.apseen = false;
                n.otyped = false;
                return one(n, .none);
            }
            if (s.iqueue != .none) return ignore(s);
            n.iqueue = .ap;
            return one(n, .none);
        },
        .sse_approval_resolved => {
            switch (s.overlay) {
                .ap_unseen, .ap_list, .ap_note, .ap_submit => {
                    promoteInteraction(&n);
                    return one(n, .none);
                },
                else => if (s.iqueue == .ap) {
                    n.iqueue = .none;
                    return one(n, .none);
                } else return ignore(s),
            }
        },
        .sse_question => {
            if (s.phase != .running or s.overlay == .preview) return ignore(s);
            n.unk = false;
            if (s.overlay == .none) {
                n.overlay = .q_list;
                n.qsel = 0;
                n.otyped = false;
                return one(n, .none);
            }
            if (s.iqueue != .none) return ignore(s);
            n.iqueue = .q;
            return one(n, .none);
        },
        .sse_done_ok, .sse_done_err => {
            if (!isRunning(s)) return ignore(s);
            n.phase = .idle;
            n.unk = false;
            if (s.overlay != .preview) {
                n.overlay = .none;
            }
            n.iqueue = .none;
            if (e == .sse_done_err) {
                if (s.phase == .running and s.hist) n.retry = true;
                // The paused queue is handed back to the composer (unless a queued item is being edited).
                if (s.queue > 0 and s.qf != .edit) {
                    n.queue = 0;
                    n.qf = .none;
                    n.composer = .text;
                    n.dismissed = false;
                    n.unk = false;
                    n.origin = false;
                    n.orig_s1 = false;
                }
                return one(n, .none);
            }
            // A finished turn lets the queue resume unless it was paused by an interrupt.
            if (s.phase != .interrupting and s.queue > 0) {
                if (s.layout == .focus and s.qf != .none) {
                    n.qwait = true;
                    if (n.qact == .steer) n.qact = .follow;
                    return one(n, .none);
                }
                n.queue -= 1;
                n.phase = .running;
                n.hist = true;
                n.retry = false;
                return one(n, .turn_send);
            }
            return one(n, .none);
        },
        .rpc_error => {
            switch (s.overlay) {
                .q_submit => {
                    n.unk = false;
                    n.overlay = if (s.subnote) .q_other else .q_list;
                    n.subnote = false;
                    return one(n, .none);
                },
                .ap_submit => {
                    n.unk = false;
                    if (s.subnote) {
                        n.overlay = .ap_note;
                        n.asel = 3;
                    } else {
                        n.overlay = if (s.apseen) .ap_list else .ap_unseen;
                    }
                    n.subnote = false;
                    return one(n, .none);
                },
                else => {
                    if (s.attach) {
                        n.unk = false;
                        n.attach = false;
                        return one(n, .none);
                    }
                    if (s.base == .setup_saving) {
                        n.unk = false;
                        n.base = if (s.rpres) .setup_rename else .setup_failed;
                        n.rpres = false;
                        return one(n, .none);
                    }
                    if (s.base == .setup_checking) {
                        n.unk = false;
                        n.base = .setup_failed;
                        return one(n, .none);
                    }
                    if (s.base == .pick_models and s.mswitch) {
                        n.unk = false;
                        n.mswitch = false;
                        return one(n, .none);
                    }
                    return ignore(s);
                },
            }
        },
        .rsp_ok => {
            switch (s.overlay) {
                .ap_submit, .q_submit => {
                    n.unk = false;
                    promoteInteraction(&n);
                    return one(n, .none);
                },
                else => {},
            }
            if (s.base == .pick_models and s.mswitch) {
                n.unk = false;
                n.mswitch = false;
                if (n.direct) {
                    n.origin = false;
                    closePanel(&n);
                } else {
                    n.base = .panel_config;
                }
                return one(n, .none);
            }
            if (s.base == .setup_saving) {
                n.unk = false;
                n.rpres = false;
                n.prov = .configured;
                if (s.mode == 1 or s.mode == 3) {
                    n.base = .pick_providers;
                    n.sel = if (s.mode == 3) @as(u3, s.psel) else 0;
                } else {
                    n.origin = false;
                    n.direct = false;
                    n.base = .main;
                }
                return one(n, .none);
            }
            return ignore(s);
        },
        .rpc_eof => {
            // The backend connection is gone: the turn ends, in-flight model switches and notices reset,
            // and interaction modals clear, while preview and in-flight attachment correlation stay intact.
            n.phase = .idle;
            n.mswitch = false;
            n.unk = false;
            if (s.overlay != .preview) n.overlay = .none;
            n.iqueue = .none;
            return one(n, .none);
        },
        .rsp_turns => {
            if (s.base != .rewind_turns) return ignore(s);
            return one(s, .none);
        },
        .rsp_preview => {
            if (!s.attach) return ignore(s);
            n.attach = false;
            if (!s.aprev) {
                // import response: an image token lands in the composer when root composer is unobstructed
                if (s.overlay == .none and s.base == .main and !s.child and s.qf == .none) {
                    n.browsing = false;
                    n.unk = false;
                    if (s.composer == .arg) {
                        var o = Out.empty();
                        o.add(.{ .s = canon(n) });
                        n.composer = .text;
                        o.add(.{ .s = canon(n), .pick = true });
                        return o;
                    }
                    n.composer = .text;
                }
                return one(n, .none);
            }
            if (s.overlay != .none or s.base != .main or s.qf == .list) return one(n, .none);
            n.overlay = .preview;
            return one(n, .none);
        },
        .rsp_unconfigured => {
            // Startup hydration only: fires before the user opens any modal.
            if (s.base != .main or s.overlay != .none or s.prov == .deferred) return ignore(s);
            n.prov = .deferred;
            n.base = .setup_choice;
            n.pnl = true;
            return one(n, .none);
        },
        .rsp_probe_ok, .rsp_probe_fail => {
            if (s.base != .setup_checking) return ignore(s);
            if (e == .rsp_probe_ok) {
                n.typed = false; // clearModels resets query
                n.rpres = false;
                if (s.mode == 1) {
                    n.base = .setup_saving;
                    return one(n, .none);
                }
                if (s.mode == 3) {
                    var o = Out.empty();
                    n.base = if (s.psel == 1) .setup_saving else .setup_models;
                    o.add(.{ .s = canon(n) });
                    n.base = if (s.psel == 1) .setup_models else .setup_saving;
                    o.add(.{ .s = canon(n), .pick = true });
                    return o;
                }
                n.base = .setup_models;
                return one(n, .none);
            }
            var o = Out.empty();
            n.base = .setup_failed;
            o.add(.{ .s = canon(n) });
            n.base = .setup_manual;
            n.typed = false;
            o.add(.{ .s = canon(n), .pick = true });
            return o;
        },
        .frame => {
            if (s.overlay == .ap_unseen) {
                n.overlay = .ap_list;
                n.apseen = true;
                return one(n, .none);
            }
            if (s.overlay == .none and s.base == .reconcile_confirm and !s.rpres) {
                n.rpres = true;
                return one(n, .none);
            }
            return ignore(s);
        },
        else => unreachable,
    }
}

// ---- keyboard, paste and composite events -------------------------------------------------

fn isPrintable(e: Event) bool {
    return switch (e) {
        .space, .ch_slash, .ch_at, .ch_x, .ch_y, .ch_n, .ch_a, .ch_d, .ch_q, .ch_r, .ch_s, .ch_j, .ch_k, .ch_f, .ch_t, .ch_1, .ch_2, .ch_3, .ch_4, .ch_5, .ch_6 => true,
        else => false,
    };
}

fn isNonSpacePrintable(e: Event) bool {
    return isPrintable(e) and e != .space;
}

fn isProviderIdChar(e: Event) bool {
    return isPrintable(e) and e != .space and e != .ch_slash and e != .ch_at;
}

fn closePanel(n: *State) void {
    n.base = .main;
    n.pnl = false;
    n.fromset = false;
    n.direct = false;
    if (n.origin) {
        n.composer = if (n.orig_s1) .s1 else .s1o;
        n.dismissed = false;
        n.origin = false;
        n.orig_s1 = false;
    }
}

fn leaveRewind(n: *State) void {
    n.base = if (n.rv_under) .review else .main;
    n.rv_under = false;
}

///Restores a non-empty parked draft (`stash` or `queue_draft`) onto `composer`.
fn addRestoredDraft(o: *Out, base: State, fx: Fx) void {
    var t = base;
    t.dismissed = false;
    t.unk = false;
    t.browsing = false;
    t.composer = .text;
    o.add(.{ .s = canon(t), .fx = fx });
    inline for (.{ Composer.ws, Composer.s1, Composer.s1o, Composer.sx, Composer.arg }) |c| {
        var u = t;
        u.composer = c;
        o.add(.{ .s = canon(u), .fx = fx, .pick = true });
    }
    if (base.layout == .focus) {
        var u = t;
        u.composer = .at;
        o.add(.{ .s = canon(u), .fx = fx, .pick = true });
    }
}

/// config field indices in the focus-layout settings order (DataPanelState.settings_fields).
const focus_rows = [_]u5{ 3, 4, 0, 5, 6, 7, 8, 9, 16, 17, 18, 15, 11, 10, 12, 13, 14, 19, 20, 21 };
const field_count: u5 = 22;

fn nextRow(layout: Layout, row: u5, up: bool) u5 {
    if (layout == .classic) {
        return if (up) (if (row == 0) field_count - 1 else row - 1) else (if (row + 1 == field_count) 0 else row + 1);
    }
    var i: usize = 0;
    for (focus_rows, 0..) |r, k| {
        if (r == row) i = k;
    }
    const m = focus_rows.len;
    return focus_rows[if (up) (i + m - 1) % m else (i + 1) % m];
}

fn ctrlC(s0: State) Out {
    @setRuntimeSafety(false);
    var s = s0;
    s.unk = false;
    var o = Out.empty();
    const modal_open = s.overlay != .none or isPanel(s.base) or isRewind(s.base) or s.base == .agents or s.base == .review or (isSetup(s.base) and s.pnl);
    // handleKeyPress pre-step: leave queue-item editing
    if (s.qf == .edit and !modal_open) {
        s.qf = .list;
        s.cc_armed = false;
        if (!s.draft_saved) {
            s.composer = .empty;
            return one(s, .none);
        }
        addRestoredDraft(&o, s, .none);
        return o;
    }
    switch (s.overlay) {
        .q_list, .q_other, .q_submit => if (s.overlay == .q_other and (s.otyped or s.ows)) {
            s.otyped = false;
            s.ows = false;
            s.cc_armed = false;
            return one(s, .none);
        },
        .ap_list, .ap_note, .ap_submit, .ap_unseen => if (s.overlay == .ap_note and (s.otyped or s.ows)) {
            s.otyped = false;
            s.ows = false;
            s.cc_armed = false;
            return one(s, .none);
        },
        else => {
            if (isSetup(s.base) and isSetupInput(s.base) and (s.typed or s.aws)) {
                if (s.base == .setup_address) {
                    s.aprefill = false;
                    s.ktyped = false;
                }
                if (s.base == .setup_key) s.ktyped = false;
                s.typed = false;
                s.aws = false;
                s.cc_armed = false;
                return one(s, .none);
            }
            if (!modal_open and !s.child and s.qf != .list and !s.block and s.composer != .empty) {
                s.composer = .empty;
                s.cc_armed = false;
                return one(s, .none);
            }
        },
    }
    if (isRunning(s)) {
        s.phase = .interrupting;
        s.cc_armed = false;
        if (s.queue > 0) {
            s.queue = 0;
            s.composer = .text;
            s.dismissed = false;
            s.browsing = false;
            s.origin = false;
            s.orig_s1 = false;
        }
        return one(s, .interrupt);
    }
    if (s.cc_armed) {
        s.quit = true;
        return one(s, .quit);
    }
    s.cc_armed = true;
    return one(s, .none);
}

fn overlayKey(s0: State, e: Event) Out {
    @setRuntimeSafety(false);
    var s = s0;
    var o = Out.empty();
    switch (s.overlay) {
        .q_submit, .ap_submit => return ignore(s0),
        .q_list => switch (e) {
            .esc => {
                s.overlay = .q_submit;
                s.subnote = false;
                return one(s, .question_cancel);
            },
            .up, .ch_k => {
                s.qsel = if (s.qsel == 0) 2 else s.qsel - 1;
                return one(s, .none);
            },
            .down, .ch_j => {
                s.qsel = if (s.qsel == 2) 0 else s.qsel + 1;
                return one(s, .none);
            },
            .space => {
                if (s.qsel == 2) s.overlay = .q_other;
                return one(s, .none);
            },
            .enter => {
                if (s.qsel == 2) {
                    s.overlay = .q_other;
                    return one(s, .none);
                }
                s.overlay = .q_submit;
                s.subnote = false;
                return one(s, .question_answer);
            },
            else => return ignore(s0),
        },
        .q_other => switch (e) {
            .esc => {
                s.overlay = .q_list;
                return one(s, .none);
            },
            .enter => {
                if (s.otyped) {
                    s.overlay = .q_submit;
                    s.subnote = true;
                    return one(s, .question_answer);
                }
                s.overlay = .q_list;
                return one(s, .none);
            },
            .backspace => {
                if (s.otyped or s.ows) {
                    o.add(.{ .s = canon(s) });
                    var t = s;
                    t.otyped = false;
                    t.ows = false;
                    o.add(.{ .s = canon(t) });
                    if (s.otyped) {
                        t.ows = true;
                        o.add(.{ .s = canon(t), .pick = true });
                    }
                    return o;
                }
                return one(s, .none);
            },
            else => if (isPrintable(e)) {
                if (e == .space) {
                    if (!s.otyped) s.ows = true;
                } else {
                    s.otyped = true;
                    s.ows = false;
                }
                return one(s, .none);
            } else return ignore(s0),
        },
        .ap_unseen => switch (e) {
            .ch_n, .esc => {
                s.overlay = .ap_submit;
                s.subnote = false;
                return one(s, .approval_deny);
            },
            .enter, .ch_y, .ch_a => return one(s, .none),
            else => return ignore(s0),
        },
        .ap_note => switch (e) {
            .esc => {
                s.overlay = .ap_list;
                return one(s, .none);
            },
            .enter => {
                s.overlay = .ap_submit;
                s.subnote = true;
                return one(s, .approval_deny);
            },
            .backspace => {
                if (s.otyped or s.ows) {
                    o.add(.{ .s = canon(s) });
                    var t = s;
                    t.otyped = false;
                    t.ows = false;
                    o.add(.{ .s = canon(t) });
                    if (s.otyped) {
                        t.ows = true;
                        o.add(.{ .s = canon(t), .pick = true });
                    }
                    return o;
                }
                return one(s, .none);
            },
            else => if (isPrintable(e)) {
                if (e == .space) {
                    if (!s.otyped) s.ows = true;
                } else {
                    s.otyped = true;
                    s.ows = false;
                }
                return one(s, .none);
            } else return ignore(s0),
        },
        .ap_list => switch (e) {
            .up, .ch_k => {
                s.asel = if (s.asel == 0) 3 else s.asel - 1;
                return one(s, .none);
            },
            .down, .ch_j => {
                s.asel +%= 1;
                return one(s, .none);
            },
            .ch_y, .ch_a, .ch_n, .esc => {
                s.overlay = .ap_submit;
                s.subnote = false;
                return one(s, if (e == .ch_y or e == .ch_a) .approval_allow else .approval_deny);
            },
            .ch_d => {
                s.asel = 3;
                s.overlay = .ap_note;
                return one(s, .none);
            },
            .enter => {
                if (s.asel == 3) {
                    s.overlay = .ap_note;
                    return one(s, .none);
                }
                s.overlay = .ap_submit;
                s.subnote = false;
                const allow = s.asel < 2;
                return one(s, if (allow) .approval_allow else .approval_deny);
            },
            else => return ignore(s0),
        },
        else => unreachable,
    }
}

fn agentsKey(s0: State, e: Event) Out {
    @setRuntimeSafety(false);
    var s = s0;
    const count: u3 = if (s.subag) 2 else 1;
    switch (e) {
        .esc, .ch_q => {
            s.base = if (s.rv_under) .review else .main;
            s.rv_under = false;
            return one(s, .none);
        },
        .up, .ch_k => {
            s.sel = if (s.sel == 0) count - 1 else s.sel - 1;
            return one(s, .none);
        },
        .down, .ch_j => {
            s.sel = (s.sel + 1) % count;
            return one(s, .none);
        },
        .ch_r => return one(s, .none),
        .enter => {
            s.child = s.subag and s.sel == 1;
            s.base = if (s.rv_under) .review else .main;
            s.rv_under = false;
            return one(s, .none);
        },
        else => return ignore(s0),
    }
}

fn openAgents(n: *State) void {
    n.rv_under = n.base == .review;
    n.pnl = false;
    n.origin = false;
    n.direct = false;
    n.qf = .none;
    n.base = .agents;
    n.sel = if (n.subag) 1 else 0;
}

fn addOpenRewind(o: *Out, base: State, fx: Fx, pick_base: bool) void {
    var t = base;
    t.base = .rewind_turns;
    if (base.phase == .welcome) {
        t.psel = 0;
        t.sel = 0;
        o.add(.{ .s = canon(t), .fx = fx, .pick = pick_base });
        return;
    }
    if (base.hist) {
        t.psel = 1;
        t.sel = 2;
        o.add(.{ .s = canon(t), .fx = fx, .pick = pick_base });
        t.psel = 0;
        t.sel = 0;
        o.add(.{ .s = canon(t), .fx = fx, .pick = true });
        return;
    }
    t.psel = 0;
    t.sel = 0;
    o.add(.{ .s = canon(t), .fx = fx, .pick = pick_base });
    t.psel = 1;
    t.sel = 2;
    o.add(.{ .s = canon(t), .fx = fx, .pick = true });
}

fn rewindKey(s0: State, e: Event) Out {
    @setRuntimeSafety(false);
    var s = s0;
    const focus = s.layout == .focus;
    const count: u3 = if (s.psel == 0) 1 else 4;
    switch (s.base) {
        .rewind_turns => switch (e) {
            .esc, .ch_q => {
                leaveRewind(&s);
                return one(s, .none);
            },
            .up, .ch_k => {
                if (count > 1) s.sel = if (s.sel == 0) count - 1 else s.sel - 1;
                return one(s, .none);
            },
            .down, .ch_j => {
                if (count > 1) s.sel = (s.sel + 1) % count;
                return one(s, .none);
            },
            .enter => {
                if (s.psel == 0) return one(s, .none); // Turn 0 with 0 active turns: nothing to rewind
                return switch (s.sel) {
                    // 0 = Turn 0 (clear all), 1 = plain earlier turn, 2 = turn with edited files, 3 = latest turn.
                    0 => {
                        s.base = .rewind_clear;
                        return one(s, .none);
                    },
                    1 => {
                        if (focus) {
                            s.base = .rewind_clear;
                            return one(s, .none);
                        }
                        leaveRewind(&s);
                        return one(s, .session_rewind);
                    },
                    2 => {
                        s.base = if (focus) .rewind_scope else .rewind_mode;
                        s.row = 0;
                        return one(s, .none);
                    },
                    else => one(s, .none),
                };
            },
            else => return ignore(s0),
        },
        .rewind_mode => switch (e) {
            .esc => {
                s.base = .rewind_turns;
                s.psel = 1;
                return one(s, .none);
            },
            .up, .down, .left, .right, .ch_j, .ch_k => return one(s, .none),
            .ch_1, .ch_2, .enter => {
                leaveRewind(&s);
                return one(s, .session_rewind);
            },
            else => return ignore(s0),
        },
        .rewind_clear => switch (e) {
            .esc, .ch_n, .ch_q => {
                s.base = .rewind_turns;
                s.psel = 1;
                return one(s, .none);
            },
            .enter, .ch_y => {
                leaveRewind(&s);
                return one(s, .session_rewind);
            },
            else => return ignore(s0),
        },
        .rewind_scope => switch (e) {
            .esc => {
                s.base = .rewind_turns;
                s.psel = 1;
                return one(s, .none);
            },
            .ch_r => return one(s, .none),
            .up, .ch_k => {
                s.row = if (s.row == 0) 2 else s.row - 1;
                return one(s, .none);
            },
            .down, .ch_j => {
                s.row = if (s.row == 2) 0 else s.row + 1;
                return one(s, .none);
            },
            .ch_1 => {
                s.row = 0;
                return one(s, .none);
            },
            .ch_2 => {
                s.row = 1;
                return one(s, .none);
            },
            .ch_3 => {
                s.row = 2;
                return one(s, .none);
            },
            .enter => {
                // Restoring files needs a ready, conflict-free preview (never ready in the fixture).
                if (s.row != 0) return one(s, .none);
                s.base = .rewind_confirm;
                return one(s, .none);
            },
            else => return ignore(s0),
        },
        .rewind_confirm => switch (e) {
            .esc, .ch_r => {
                s.base = .rewind_scope;
                return one(s, .none);
            },
            .enter => {
                leaveRewind(&s);
                return one(s, .session_rewind);
            },
            else => return ignore(s0),
        },
        else => unreachable,
    }
}

fn reviewKey(s0: State, e: Event) Out {
    @setRuntimeSafety(false);
    var s = s0;
    switch (e) {
        .esc, .ctrl_d => {
            s.base = .main;
            return one(s, .none);
        },
        .up, .down, .left, .right => return one(s, .none),
        .ch_r => {
            if (isRunning(s)) return one(s, .none);
            var o = Out.empty();
            s.rv_under = true;
            addOpenRewind(&o, s, .session_turns, false);
            return o;
        },
        else => return ignore(s0),
    }
}

fn reconcileKey(s0: State, e: Event) Out {
    @setRuntimeSafety(false);
    var s = s0;
    switch (e) {
        .esc, .ch_q, .ch_n => {
            closePanel(&s);
            return one(s, .none);
        },
        .up, .down => {
            if (s.base == .reconcile) return one(s, .none);
            return ignore(s0);
        },
        .enter => {
            if (s.base == .reconcile) {
                s.base = .reconcile_confirm;
                s.rpres = false;
                return one(s, .none);
            }
            return ignore(s0);
        },
        .ch_y => {
            if (s.base == .reconcile_confirm and s.rpres and !isRunning(s)) {
                s.origin = false;
                closePanel(&s);
                return one(s, .reconcile);
            }
            return ignore(s0);
        },
        else => return ignore(s0),
    }
}

fn requireProvider(n: *State, fromset: bool) bool {
    if (n.prov == .configured) return false;
    n.base = .setup_choice;
    n.pnl = true;
    n.fromset = fromset;
    n.preset = 0;
    n.typed = false;
    n.aws = false;
    n.ktyped = false;
    n.aprefill = false;
    n.mode = 0;
    return true;
}

fn setupKey(s0: State, e0: Event) Out {
    @setRuntimeSafety(false);
    var s = s0;
    var o = Out.empty();
    const e: Event = if (e0 == .shift_tab) .tab else e0; // handleConnectionKey treats both as Tab
    if (s.base == .setup_saving) return ignore(s0);
    const input = isSetupInput(s.base);
    if (e == .esc) {
        switch (s.base) {
            .setup_choice => {
                if (s.fromset) {
                    s.prov = .deferred;
                    s.base = .panel_config;
                    s.fromset = false;
                } else {
                    s.prov = .deferred;
                    closePanel(&s);
                }
            },
            .setup_name => {
                s.prov = .configured;
                s.base = .pick_providers;
                s.sel = 2;
            },
            .setup_rename => {
                s.prov = .configured;
                s.base = .prov_detail;
                s.sel = 2;
            },
            .setup_address, .setup_key => {
                if (s.base == .setup_key and s.preset == 0) {
                    s.base = .setup_address;
                    s.typed = s.aprefill;
                    s.aws = false;
                    return one(s, .none);
                }
                switch (s.mode) {
                    0 => {
                        s.ktyped = false;
                        s.base = .setup_choice;
                    },
                    1 => {
                        s.ktyped = false;
                        s.typed = true; // target id was validated on entry to setup_address
                        s.aws = false;
                        s.base = .setup_name;
                        s.sel = 2;
                    },
                    2 => {
                        s.prov = .configured;
                        s.base = .panel_config;
                    },
                    3 => {
                        s.prov = .configured;
                        s.base = .prov_detail;
                        s.sel = 0;
                    },
                }
                return one(s, .none);
            },
            .setup_failed, .setup_checking, .setup_models, .setup_manual => {
                s.base = .setup_key;
                s.typed = s.ktyped;
                s.aws = false;
                return one(s, .none);
            },
            else => {},
        }
        return one(s, .none);
    }
    switch (s.base) {
        .setup_choice => switch (e) {
            .up => {
                s.preset = if (s.preset == 0) 2 else s.preset - 1;
                return one(s, .none);
            },
            .down => {
                s.preset = if (s.preset == 2) 0 else s.preset + 1;
                return one(s, .none);
            },
            .enter => {
                if (s.preset != 0) {
                    s.base = .setup_key;
                    s.typed = s.ktyped;
                    s.aws = false;
                    return one(s, .none);
                }
                s.base = .setup_address;
                s.typed = s.aprefill;
                s.aws = false;
                o.add(.{ .s = canon(s) });
                if (!s.aprefill) {
                    var t = s;
                    t.typed = true;
                    o.add(.{ .s = canon(t), .pick = true });
                    t.typed = false;
                    t.aws = true;
                    o.add(.{ .s = canon(t), .pick = true });
                }
                return o;
            },
            else => return ignore(s0),
        },
        .setup_name => if (e == .enter) {
            if (s.typed) {
                o.add(.{ .s = canon(s), .pick = true }); // invalid / duplicate id keeps the step
                s.base = .setup_address;
                s.typed = s.aprefill;
                s.aws = false;
                o.add(.{ .s = canon(s) });
                return o;
            }
            return one(s, .none);
        },
        .setup_rename => if (e == .enter) {
            s.base = .setup_saving;
            s.rpres = true;
            return one(s, .none);
        },
        .setup_address => if (e == .enter or e == .tab or e == .down) {
            if (s.aprefill) {
                s.base = .setup_key;
                s.typed = s.ktyped;
                s.aws = false;
                return one(s, .none);
            }
            o.add(.{ .s = canon(s) }); // invalid single-char URL keeps the step
            if (s.typed) {
                s.aprefill = true;
                s.base = .setup_key;
                s.typed = s.ktyped;
                s.aws = false;
                o.add(.{ .s = canon(s), .pick = true });
            }
            return o;
        },
        .setup_key => {
            if ((e == .tab or e == .up) and s.preset == 0) {
                s.base = .setup_address;
                s.typed = s.aprefill;
                s.aws = false;
                return one(s, .none);
            }
            if (e == .enter) {
                const can_reuse = s.mode == 2 or s.mode == 3;
                if (s.preset == 0 or s.typed or can_reuse) {
                    var t = s;
                    t.base = .setup_checking;
                    o.add(.{ .s = canon(t), .fx = .provider_probe });
                    if (s.typed) o.add(.{ .s = canon(s), .pick = true }); // literal "none" is rejected
                    return o;
                }
                return one(s, .none);
            }
        },
        .setup_failed => {
            if (e == .enter) {
                s.base = .setup_checking;
                return one(s, .provider_probe);
            }
            if (e == .tab) {
                if (s.preset == 0) {
                    var t = s;
                    t.base = .setup_address;
                    t.typed = t.aprefill;
                    o.add(.{ .s = canon(t) });
                    t = s;
                    t.base = .setup_key;
                    t.typed = t.ktyped;
                    o.add(.{ .s = canon(t), .pick = true }); // auth failure jumps to key
                    return o;
                }
                s.base = .setup_key;
                s.typed = s.ktyped;
                return one(s, .none);
            }
            return ignore(s0);
        },
        .setup_models => if (e == .up or e == .down) {
            return one(s, .none);
        } else if (e == .enter) {
            // Filtering to 0 models keeps setup_models; selecting a model transitions to setup_saving.
            var t = s;
            t.base = .setup_saving;
            o.add(.{ .s = canon(t) });
            if (s.typed) o.add(.{ .s = canon(s), .pick = true });
            return o;
        },
        .setup_manual => if (e == .enter) {
            if (!s.typed) return one(s, .none);
            s.base = .setup_saving;
            return one(s, .none);
        },
        else => return ignore(s0),
    }
    if (input) {
        if (e == .backspace) {
            if (s.typed or s.aws) {
                if (s.base == .setup_address and s.aprefill) {
                    s.ktyped = false;
                    o.add(.{ .s = canon(s) }); // truncating a valid prefilled URL can keep it valid
                    var t = s;
                    t.aprefill = false;
                    o.add(.{ .s = canon(t), .pick = true });
                    t.typed = false;
                    t.aws = false;
                    o.add(.{ .s = canon(t), .pick = true });
                    t.aws = true;
                    o.add(.{ .s = canon(t), .pick = true });
                    return o;
                }
                if (s.base == .setup_address) {
                    s.ktyped = false;
                    s.aprefill = false;
                }
                o.add(.{ .s = canon(s) });
                var t = s;
                t.typed = false;
                t.aws = false;
                if (s.base == .setup_key) t.ktyped = false;
                o.add(.{ .s = canon(t) });
                if (s.typed) {
                    t.aws = true;
                    o.add(.{ .s = canon(t), .pick = true });
                }
                return o;
            }
            return one(s, .none);
        }
        if (isPrintable(e)) {
            if (s.base == .setup_address) {
                s.ktyped = false;
                if (s.aprefill) {
                    // Appending to a valid prefilled URL ("http://p1/v1" -> "http://p1/v1/") keeps it valid;
                    // inserting whitespace mid-URL after cursor movement can invalidate it.
                    o.add(.{ .s = canon(s) });
                    var t = s;
                    t.aprefill = false;
                    o.add(.{ .s = canon(t), .pick = true });
                    return o;
                }
                s.aprefill = false;
            }
            if (s.base == .setup_name) {
                // Provider IDs reject whitespace, '/' and '@' on Enter.
                if (isProviderIdChar(e)) {
                    s.typed = true;
                    s.aws = false;
                } else if (!s.typed) {
                    s.aws = true;
                }
            } else if (e == .space) {
                if (!s.typed) s.aws = true;
            } else {
                s.typed = true;
                s.aws = false;
                if (s.base == .setup_key) s.ktyped = true;
            }
            return one(s, .none);
        }
        if (e == .left or e == .right) return one(s, .none);
    }
    return ignore(s0);
}

const RowAct = enum { provider, endpoint_addr, endpoint_key, model, effort, theme, view, toggle };

fn rowAct(row: u5) RowAct {
    return switch (row) {
        0 => .provider,
        1 => .endpoint_addr,
        2 => .endpoint_key,
        3 => .model,
        4 => .effort,
        6 => .theme,
        7 => .view,
        else => .toggle,
    };
}

fn panelKey(s0: State, e: Event) Out {
    @setRuntimeSafety(false);
    var s = s0;
    var o = Out.empty();
    const focus = s.layout == .focus;
    const b = s.base;
    switch (b) {
        .pick_plain, .pick_preview => switch (e) {
            .esc, .ch_q => {
                s.base = .panel_config;
                if (s.direct) closePanel(&s);
                return one(s, .none);
            },
            .enter => {
                var t = s;
                t.base = .panel_config;
                if (t.direct) {
                    t.origin = false;
                    closePanel(&t);
                }
                o.add(.{ .s = canon(t), .pick = b == .pick_plain });
                o.add(.{ .s = canon(t), .fx = .config_set, .pick = b == .pick_preview });
                return o;
            },
            .up, .down, .ch_j, .ch_k, .tab, .shift_tab, .left, .right => return one(s, .none),
            else => return ignore(s0),
        },
        .pick_models => {
            if (s.mswitch and e != .esc) return ignore(s0);
            return switch (e) {
                .esc => {
                    s.mswitch = false;
                    s.base = .panel_config;
                    if (s.direct) closePanel(&s);
                    return one(s, .none);
                },
                .enter => {
                    var t = s;
                    t.mswitch = true;
                    o.add(.{ .s = canon(t), .fx = .config_set });
                    o.add(.{ .s = canon(s), .pick = true }); // 0 matching models in search
                    return o;
                },
                .backspace, .ctrl_s, .ctrl_r, .up, .down, .tab, .left, .right => one(s, .none),
                else => if (isPrintable(e)) one(s, .none) else ignore(s0),
            };
        },
        .pick_providers => switch (e) {
            .esc, .ch_q => {
                s.base = .panel_config;
                if (s.direct) closePanel(&s);
                return one(s, .none);
            },
            .up, .down, .ch_j, .ch_k, .tab, .shift_tab => {
                s.sel = if (e == .up or e == .ch_k or e == .shift_tab) (if (s.sel == 0) 2 else s.sel - 1) else (if (s.sel == 2) 0 else s.sel + 1);
                return one(s, .none);
            },
            .enter => {
                if (s.sel == 2) {
                    s.base = .setup_name;
                    s.pnl = true;
                    s.typed = false;
                    s.mode = 1;
                    s.preset = 0;
                } else {
                    s.psel = if (s.sel == 1) 1 else 0;
                    s.base = .prov_detail;
                    s.sel = 0;
                }
                return one(s, .none);
            },
            else => return ignore(s0),
        },
        .prov_detail => switch (e) {
            .esc, .ch_q => {
                s.base = .pick_providers;
                s.sel = s.psel;
                return one(s, .none);
            },
            .up, .ch_k, .shift_tab => {
                s.sel = if (s.sel == 0) 4 else s.sel - 1;
                return one(s, .none);
            },
            .down, .ch_j, .tab => {
                s.sel = if (s.sel == 4) 0 else s.sel + 1;
                return one(s, .none);
            },
            .enter => switch (s.sel) {
                0 => {
                    s.base = .setup_address;
                    s.pnl = true;
                    s.typed = true;
                    s.aprefill = true;
                    s.preset = 0;
                    s.mode = 3;
                    return one(s, .none);
                },
                2 => {
                    s.base = .setup_rename;
                    s.pnl = true;
                    s.typed = false;
                    s.mode = 3;
                    return one(s, .none);
                },
                4 => {
                    if (s.psel == 1) s.base = .prov_confirm;
                    return one(s, .none);
                },
                else => return one(s, .none),
            },
            else => return ignore(s0),
        },
        .prov_confirm => switch (e) {
            .esc => {
                s.base = .prov_detail;
                return one(s, .none);
            },
            .ch_q => {
                s.base = .pick_providers;
                s.sel = s.psel;
                return one(s, .none);
            },
            .up, .down, .ch_j, .ch_k, .tab, .shift_tab => {
                s.base = .prov_detail;
                if (e == .up or e == .ch_k or e == .shift_tab) s.sel = 3 else s.sel = 0;
                return one(s, .none);
            },
            .enter => {
                s.base = .prov_detail;
                return one(s, .none);
            },
            else => {
                s.base = .prov_detail;
                return one(s, .none);
            },
        },
        .panel_timeline_edit => switch (e) {
            .esc => {
                if (s.direct) closePanel(&s) else s.base = .panel_config;
                return one(s, .none);
            },
            .ch_q => {
                closePanel(&s);
                return one(s, .none);
            },
            .enter => {
                if (s.direct) {
                    s.origin = false;
                    closePanel(&s);
                } else {
                    s.base = .panel_config;
                }
                o.add(.{ .s = canon(s) });
                o.add(.{ .s = canon(s0), .pick = true }); // dirty prefs without disk io_opt keeps panel open
                return o;
            },
            else => return one(s, .none),
        },
        else => {},
    }
    if (e == .esc or e == .ch_q) {
        closePanel(&s);
        return one(s, .none);
    }
    if (e == .tab or e == .shift_tab) {
        if (focus) {
            if (b == .panel_config) {
                s.row = nextRow(.focus, s.row, e == .shift_tab);
                return one(s, .none);
            }
            return one(s, .none);
        }
        const order = [_]Base{ .panel_config, .panel_context, .panel_jobs, .panel_status, .panel_help, .panel_timeline };
        var i: usize = 0;
        for (order, 0..) |ob, k| {
            if (ob == b) i = k;
        }
        const m = order.len;
        s.base = order[if (e == .shift_tab) (i + m - 1) % m else (i + 1) % m];
        return one(s, .none);
    }
    if (e == .ch_1 or e == .ch_2 or e == .ch_3 or e == .ch_4 or e == .ch_5 or e == .ch_6) {
        if (focus and b != .panel_config) return ignore(s0);
        if (focus and e == .ch_6) {
            s.base = .panel_timeline_edit;
            s.row = 7;
            return one(s, .none);
        }
        s.direct = false;
        s.base = switch (e) {
            .ch_1 => .panel_config,
            .ch_2 => .panel_context,
            .ch_3 => .panel_jobs,
            .ch_4 => .panel_status,
            .ch_5 => .panel_help,
            else => .panel_timeline,
        };
        if (s.base == .panel_config and focus) s.row = 3;
        return one(s, .none);
    }
    switch (b) {
        .panel_config => switch (e) {
            .ch_r => {
                if (focus and s.row != 3) return ignore(s0);
                if (requireProvider(&s, true)) return one(s, .none);
                return one(s, .none);
            },
            .ch_a => if (focus) {
                s.row = 6;
                return one(s, .none);
            } else return ignore(s0),
            .ch_t => if (focus) {
                s.base = .panel_timeline_edit;
                s.row = 7;
                return one(s, .none);
            } else return ignore(s0),
            .up, .ch_k => {
                s.row = nextRow(s.layout, s.row, true);
                return one(s, .none);
            },
            .down, .ch_j => {
                s.row = nextRow(s.layout, s.row, false);
                return one(s, .none);
            },
            .left, .right => {
                const act = rowAct(s.row);
                if (focus) {
                    if (act == .model and s.prov == .configured) {
                        o.add(.{ .s = canon(s), .fx = .config_set });
                        o.add(.{ .s = canon(s), .fx = .none, .pick = true }); // locked while switching_model / req_model_select is in flight
                        return o;
                    }
                    const fx: Fx = switch (act) {
                        .view, .endpoint_addr, .endpoint_key => .none,
                        .model, .effort => if (s.prov == .configured) .config_set else .none,
                        else => .config_set,
                    };
                    return one(s, fx);
                }
                const fx: Fx = switch (act) {
                    .provider, .model, .endpoint_addr, .endpoint_key => .none,
                    else => .config_set,
                };
                return one(s, fx);
            },
            .enter => {
                const act = rowAct(s.row);
                if (focus) {
                    if ((act == .provider or act == .endpoint_addr or act == .endpoint_key or act == .model or act == .effort) and requireProvider(&s, true)) return one(s, .none);
                    switch (act) {
                        .provider => s.base = .pick_providers,
                        .view => s.base = .panel_timeline_edit,
                        .endpoint_addr => {
                            s.base = .setup_address;
                            s.pnl = true;
                            s.typed = true;
                            s.aprefill = true;
                            s.mode = 2;
                            s.preset = 0;
                        },
                        .endpoint_key => {
                            s.base = .setup_key;
                            s.pnl = true;
                            s.typed = false;
                            s.aprefill = true;
                            s.mode = 2;
                            s.preset = 0;
                        },
                        .model => {
                            s.base = .pick_models;
                            o.add(.{ .s = canon(s) });
                            var sw = s;
                            sw.mswitch = true;
                            o.add(.{ .s = canon(sw), .pick = true }); // in-flight inline stepSetting(.model)
                            return o;
                        },
                        .theme, .effort, .toggle => s.base = .pick_preview,
                    }
                    return one(s, .none);
                }
                if ((act == .provider or act == .endpoint_addr or act == .endpoint_key or act == .model) and requireProvider(&s, true)) return one(s, .none);
                switch (act) {
                    .endpoint_addr => {
                        s.base = .setup_address;
                        s.pnl = true;
                        s.typed = true;
                        s.aprefill = true;
                        s.mode = 2;
                        s.preset = 0;
                    },
                    .endpoint_key => {
                        s.base = .setup_key;
                        s.pnl = true;
                        s.typed = false;
                        s.aprefill = true;
                        s.mode = 2;
                        s.preset = 0;
                    },
                    .theme, .view => s.base = .pick_preview,
                    .model, .provider => s.base = .pick_plain,
                    .effort, .toggle => return one(s, .config_set),
                }
                return one(s, .none);
            },
            else => return ignore(s0),
        },
        else => {},
    }
    switch (e) {
        .up, .down, .ch_j, .ch_k, .ch_r, .left, .right, .page_up, .page_down => return one(s, .none),
        else => return ignore(s0),
    }
}

fn mainKey(s0: State, e: Event) Out {
    @setRuntimeSafety(false);
    var s = s0;
    var o = Out.empty();
    const focus = s.layout == .focus;
    const running = isRunning(s);

    // focus layout, panel closed: review, undo-queue, queue list capture
    if (focus) {
        if (s.qf == .none and e == .ctrl_d) {
            if (s.diff) s.base = .review;
            return one(s, .none);
        }
        if (s.qf == .edit) {
            switch (e) {
                .esc => {
                    s.qf = .list;
                    if (!s.draft_saved) {
                        s.composer = .empty;
                        return one(s, .none);
                    }
                    addRestoredDraft(&o, s, .none);
                    return o;
                },
                .enter => {
                    if (s.composer == .empty or s.composer == .ws) return one(s, .none);
                    s.qf = .list;
                    if (!s.draft_saved) {
                        s.composer = .empty;
                        return one(s, .none);
                    }
                    addRestoredDraft(&o, s, .none);
                    return o;
                },
                .alt_enter, .up, .down => return ignore(s0),
                else => return composerKey(s, e, true),
            }
        }
        if (s.qf == .list) {
            switch (e) {
                .esc, .ctrl_q => {
                    if (s.qact != .follow and e == .esc) {
                        s.qact = .follow;
                        return one(s, .none);
                    }
                    s.qf = .none;
                    s.qact = .follow;
                    if (s.qwait and !running and s.queue > 0) {
                        s.qwait = false;
                        s.queue -= 1;
                        s.phase = .running;
                        s.hist = true;
                        s.retry = false;
                        return one(s, .turn_send);
                    }
                    s.qwait = false;
                    return one(s, .none);
                },
                .tab => {
                    s.qact = if (running) (switch (s.qact) {
                        .follow => QAct.steer,
                        .steer => QAct.cancel,
                        .cancel => QAct.follow,
                    }) else (if (s.qact == .cancel) QAct.follow else QAct.cancel);
                    return one(s, .none);
                },
                .alt_enter, .ch_s => {
                    if (s.phase != .running or (s.attach and !s.aprev)) return one(s, .none);
                    s.queue -= 1;
                    s.qact = .follow;
                    s.hist = true;
                    return one(s, .turn_inject);
                },
                .enter => {
                    if (s.qact == .cancel) {
                        s.queue -= 1;
                        s.qact = .follow;
                        return one(s, .none);
                    }
                    if (s.qact == .steer) {
                        if (s.phase != .running or (s.attach and !s.aprev)) return one(s, .none);
                        s.queue -= 1;
                        s.qact = .follow;
                        s.hist = true;
                        return one(s, .turn_inject);
                    }
                    s.draft_saved = s.composer != .empty;
                    s.composer = .text;
                    s.browsing = false;
                    s.qf = .edit;
                    return one(s, .none);
                },
                .up, .down => {
                    s.qact = .follow;
                    return one(s, .none);
                },
                else => {
                    s.qact = .follow;
                    return one(s, .none);
                },
            }
        }
    }

    // Ctrl+P: open the data panel (above everything below it).
    if (e == .ctrl_p) {
        s.base = .panel_config;
        s.row = if (focus) 3 else 0;
        return one(s, .none);
    }
    if (e == .ctrl_l) return one(s, .none);

    if (focus) {
        if (e == .ctrl_s and s.qf == .none) {
            const has_text = s.composer != .empty;
            if (!has_text and !s.stash) return one(s, .none);
            if (!s.stash) {
                s.stash = true;
                s.composer = .empty;
                s.browsing = false;
                return one(s, .none);
            } else if (!has_text) {
                s.stash = false;
                addRestoredDraft(&o, s, .none);
                return o;
            } else {
                addRestoredDraft(&o, s, .none);
                return o;
            }
        }
        if (e == .ctrl_r and !running and s.composer == .empty) {
            if (s.retry) s.composer = .text;
            return one(s, .none);
        }
    }
    if (e == .ctrl_b) {
        var r = one(s, .none);
        r.items[0].view = true;
        return r;
    }
    if (e == .ctrl_v or e == .alt_i) {
        if (s.attach) return one(s, .none);
        if (e == .alt_i) {
            // Preview requires an image in the transcript or under the cursor; empty welcome never has one.
            if (s.phase == .welcome and s.composer == .empty) return one(s, .none);
            o.add(.{ .s = canon(s), .pick = s.phase != .welcome and s.composer == .empty });
            s.attach = true;
            s.aprev = true;
            o.add(.{ .s = canon(s), .fx = .attachment, .pick = s.composer != .empty });
            return o;
        }
        s.attach = true;
        s.aprev = false;
        return one(s, .attachment);
    }
    if (e == .ctrl_g or e == .ctrl_y) return one(s, .none);
    if (e == .shift_tab or e == .alt_e) return one(s, .config_set);

    // Priority 5: popups (only while the queue list is not focused)
    if (s.qf == .none and !s.dismissed) {
        switch (s.composer) {
            .s1, .s1o => switch (e) {
                .up, .down => {
                    var t = s;
                    t.composer = .s1o;
                    o.add(.{ .s = canon(t) });
                    if (s.composer == .s1o) {
                        t = s;
                        t.composer = .s1;
                        o.add(.{ .s = canon(t), .pick = true });
                    }
                    return o;
                },
                .esc => {
                    if (focus) s.composer = .empty else s.dismissed = true;
                    return one(s, .none);
                },
                .tab => {
                    var t = s;
                    t.composer = .text;
                    // The first item of "/" has no inline argument list.
                    if (s.composer == .s1) return one(t, .none);
                    o.add(.{ .s = canon(t), .pick = true });
                    // Menu-only actions such as /width retain their picker
                    // after Tab inserts the space. Esc still belongs to it.
                    if (focus) o.add(.{ .s = canon(s), .pick = true });
                    t.composer = .arg;
                    t.dismissed = false;
                    o.add(.{ .s = canon(t), .pick = true });
                    return o;
                },
                .enter => {
                    var t = s;
                    t.composer = .empty;
                    if (s.composer == .s1) {
                        // Item 0 of "/": /agents when subag or child_view is active; otherwise in classic /compact;
                        // in focus /config on welcome (0 turns) and /compact once the transcript has turns.
                        if (t.subag or t.child) {
                            openAgents(&t);
                            return one(t, .none);
                        }
                        if (!focus) return one(t, .none);
                        var cfg = t;
                        cfg.base = .panel_config;
                        cfg.row = 3;
                        cfg.origin = true;
                        cfg.orig_s1 = true;
                        if (s.phase == .welcome) return one(cfg, .none);
                        if (s.hist) {
                            o.add(.{ .s = canon(t) });
                            o.add(.{ .s = canon(cfg), .pick = true });
                        } else {
                            o.add(.{ .s = canon(cfg) });
                            o.add(.{ .s = canon(t), .pick = true });
                        }
                        return o;
                    }
                    addSlashMenuOutcomes(&o, s, false);
                    return o;
                },
                else => {},
            },
            .sx => switch (e) {
                .esc => {
                    if (focus) s.composer = .empty else s.dismissed = true;
                    return one(s, .none);
                },
                .enter => return unknownSlashEnter(s, false),
                else => {},
            },
            .arg => switch (e) {
                .up, .down => return one(s, .none),
                .esc => {
                    s.dismissed = true;
                    return one(s, .none);
                },
                .tab => return one(s, .none),
                .enter => {
                    if (s.prov == .deferred) {
                        var q = s;
                        q.composer = .empty;
                        _ = requireProvider(&q, false);
                        o.add(.{ .s = canon(q), .pick = true });
                    }
                    s.composer = .empty;
                    o.add(.{ .s = canon(s), .fx = .config_set });
                    o.add(.{ .s = canon(s), .pick = true }); // e.g. /resume with 0 sessions
                    return o;
                },
                else => {},
            },
            .at => if (focus) switch (e) {
                .up, .down, .tab, .enter => return one(s, .none),
                .esc => {
                    s.dismissed = true;
                    return one(s, .none);
                },
                else => {},
            },
            else => {},
        }
    }

    // Priority 5.5: Read-only child session transcript inspection
    if (s.child) {
        switch (e) {
            .esc, .ch_q => {
                s.child = false;
                return one(s, .none);
            },
            .ch_a => {
                openAgents(&s);
                return one(s, .none);
            },
            .ch_r, .up, .down, .ch_j, .ch_k, .page_up, .page_down => return one(s, .none),
            else => return ignore(s0),
        }
    }

    // classic layout: the queue list is handled after the popups and child_view
    if (!focus and s.qf != .none) {
        switch (e) {
            .esc => {
                s.qf = .none;
                return one(s, .none);
            },
            .up, .down, .tab => return one(s, .none),
            .ch_s => {
                if (s.phase == .running) {
                    s.queue -= 1;
                    s.hist = true;
                    return one(s, .turn_inject);
                }
                return one(s, .none);
            },
            .enter => {
                if (s.composer != .empty) return one(s, .none);
                var t = s;
                t.queue -= 1;
                t.qf = .none;
                t.composer = .text;
                o.add(.{ .s = canon(t) });
                t = s;
                t.queue -= 1;
                o.add(.{ .s = canon(t), .pick = true });
                return o;
            },
            else => return one(s, .none),
        }
    }

    if ((e == .ctrl_q or (e == .up and s.composer == .empty)) and s.queue > 0) {
        s.qf = .list;
        return one(s, .none);
    }

    // transcript focus
    if (e == .ctrl_o) {
        var r = one(s, .none);
        r.items[0].view = true;
        return r;
    }
    if (e == .alt_up or e == .alt_down) {
        if (s.phase == .welcome) return one(s, .none);
        if (!s.block) o.add(.{ .s = canon(s), .pick = true }); // no foldable blocks (e.g. after rpc_eof)
        s.block = true;
        o.add(.{ .s = canon(s) });
        return o;
    }
    if (s.block) {
        switch (e) {
            .esc => {
                s.block = false;
                return one(s, .none);
            },
            .enter, .space => {
                o.add(.{ .s = canon(s) });
                s.block = false;
                o.add(.{ .s = canon(s), .pick = true });
                return o;
            },
            else => if (isPrintable(e)) {
                s.block = false;
            },
        }
    }

    if (e == .esc) {
        if (running) {
            s.phase = .interrupting;
            if (s.queue > 0) {
                s.queue = 0;
                s.composer = .text;
                s.dismissed = false;
                s.browsing = false;
            }
            return one(s, .interrupt);
        }
        if (s.esc_armed) {
            s.esc_armed = false;
            if (s.composer != .empty) {
                s.composer = .empty;
                return one(s, .none);
            }
            addOpenRewind(&o, s, .session_turns, false);
            return o;
        }
        s.esc_armed = true;
        return one(s, .none);
    }
    s.esc_armed = false;
    return composerKey(s, e, false);
}

fn addSlashMenuOutcomes(o: *Out, s: State, from_text: bool) void {
    @setRuntimeSafety(false);
    const focus = s.layout == .focus;
    const running = isRunning(s);
    const keep_origin = focus and !from_text;
    var t = s;
    t.composer = .empty;
    o.add(.{ .s = canon(t), .pick = true });
    if (from_text) o.add(.{ .s = canon(t), .fx = .config_set, .pick = true });
    inline for (.{ Base.panel_config, Base.panel_status, Base.panel_context, Base.panel_jobs, Base.panel_help, Base.panel_timeline }) |pb| {
        if (!focus or pb != .panel_timeline) {
            var u = t;
            u.base = pb;
            u.row = if (focus and pb == .panel_config) 3 else 0;
            u.origin = keep_origin;
            o.add(.{ .s = canon(u), .pick = true });
            if (keep_origin) {
                u.origin = false; // exact /command match clears command_origin
                o.add(.{ .s = canon(u), .pick = true });
            }
        }
    }
    if (focus) {
        if (!from_text) {
            for (focus_rows) |r| if (r != 3) {
                var sr = t;
                sr.base = .panel_config;
                sr.row = r;
                sr.origin = true;
                o.add(.{ .s = canon(sr), .pick = true });
                sr.origin = false;
                o.add(.{ .s = canon(sr), .pick = true });
            };
            var at_s = t;
            at_s.composer = .at;
            at_s.dismissed = false;
            o.add(.{ .s = canon(at_s), .pick = true });
        }
        inline for (.{ Base.pick_models, Base.pick_providers, Base.pick_preview, Base.panel_timeline_edit }) |pb| {
            var u = t;
            u.base = pb;
            u.row = switch (pb) {
                .pick_models => 3,
                .pick_preview => 6,
                .panel_timeline_edit => 7,
                else => 0,
            };
            u.origin = keep_origin;
            u.direct = true;
            o.add(.{ .s = canon(u), .pick = true });
            if (keep_origin) {
                u.origin = false;
                o.add(.{ .s = canon(u), .pick = true });
            }
        }
    }
    var u = s; // argument picker (/model , /thinking , /permissions , /theme , /resume )
    u.composer = .arg;
    u.dismissed = false;
    o.add(.{ .s = canon(u), .pick = true });
    u = t; // /new: fresh welcome screen, interrupting a running turn and clearing history/subagents
    u.phase = .welcome;
    u.queue = 0;
    u.diff = false;
    u.retry = false;
    u.hist = false;
    u.browsing = false;
    u.child = false;
    u.subag = false;
    o.add(.{ .s = canon(u), .fx = if (running) .interrupt else .none, .pick = true });
    if (!running) {
        addOpenRewind(o, t, .session_turns, true);
    }
    if (!running and s.ucall) {
        var rc = t;
        rc.base = .reconcile;
        rc.origin = false;
        o.add(.{ .s = canon(rc), .pick = true });
    }
    var ag = t;
    openAgents(&ag);
    o.add(.{ .s = canon(ag), .pick = true });
    if (s.diff and focus) {
        var rv = t;
        rv.base = .review;
        o.add(.{ .s = canon(rv), .pick = true });
    }
    if (focus and s.queue > 0) {
        var qf_s = t;
        qf_s.qf = .list;
        o.add(.{ .s = canon(qf_s), .pick = true });
    }
    if (focus and s.stash) {
        var st = t;
        st.stash = false;
        addRestoredDraft(o, st, .none);
        // mark stash palette outcomes as pick
        for (o.items[0..o.n]) |*it| if (!it.s.stash) {
            it.pick = true;
        };
    }
    var q = t;
    q.quit = true;
    o.add(.{ .s = canon(q), .fx = .quit, .pick = true });
    if (s.prov == .deferred) {
        var pr = t;
        _ = requireProvider(&pr, false);
        o.add(.{ .s = canon(pr), .pick = true });
    }
}

fn unknownSlashEnter(s0: State, steer_override: bool) Out {
    @setRuntimeSafety(false);
    var s = s0;
    var o = Out.empty();
    if (!s.unk) {
        var t = s;
        t.unk = true;
        t.dismissed = true;
        o.add(.{ .s = canon(t) });
        if (s.layout == .classic) {
            // Non-alphabetic "/9", "/@" skips unknownSlashCommandName in classic and submits directly.
            const sub = submitMode(s, steer_override);
            for (sub.slice()) |sc| o.add(.{ .s = sc.s, .fx = sc.fx, .pick = true });
        }
        return o;
    }
    s.unk = false;
    return submitMode(s, steer_override);
}

fn submitMode(s0: State, steer_override: bool) Out {
    @setRuntimeSafety(false);
    var s = s0;
    if (requireProvider(&s, false)) return one(s, .none);
    if (s.attach and !s.aprev) return one(s, .none); // "Importing image, try again shortly"
    if (isRunning(s)) {
        if (steer_override) {
            if (s.phase == .interrupting) return one(s, .none);
            var o = Out.empty();
            var t = s;
            t.composer = .empty;
            t.hist = true;
            o.add(.{ .s = canon(t), .fx = .turn_inject });
            o.add(.{ .s = canon(s), .pick = true }); // cannotSteerImage rejects image drafts
            return o;
        }
        s.composer = .empty;
        if (s.queue < 2) s.queue += 1;
        return one(s, .none);
    }
    s.composer = .empty;
    s.hist = true;
    s.phase = .running;
    s.retry = false;
    s.esc_armed = false;
    return one(s, .turn_send);
}

fn typed(s0: State, e: Event) Out {
    @setRuntimeSafety(false);
    var s = s0;
    var o = Out.empty();
    const focus = s.layout == .focus;
    s.browsing = false;
    s.dismissed = false;
    s.unk = false;
    switch (s.composer) {
        .empty => s.composer = if (e == .ch_slash) .s1 else if (e == .ch_at and focus) .at else if (e == .space) .ws else .text,
        .ws => s.composer = if (e == .space) .ws else if (e == .ch_at and focus) .at else .text,
        .text => {
            if (e == .ch_at and focus) {
                var t = s;
                t.composer = .at;
                o.add(.{ .s = canon(t) });
                o.add(.{ .s = canon(s), .pick = true }); // '@' directly attached to a word is not an @-query
                return o;
            }
            if (e == .space) {
                o.add(.{ .s = canon(s) });
                var t = s;
                t.composer = .arg;
                o.add(.{ .s = canon(t), .pick = true });
                return o;
            }
        },
        .at => if (e == .space) {
            s.composer = .text;
        } else if (e == .ch_at) {
            var t = s;
            t.composer = .text;
            o.add(.{ .s = canon(t) });
            o.add(.{ .s = canon(s), .pick = true });
            return o;
        },
        .s1 => {
            if (e == .ch_slash) {
                s.composer = if (focus) .text else .s1;
                return one(s, .none);
            }
            if (e == .space) {
                // In the workbench a space after the slash is an empty menu search.
                s.composer = if (focus) .s1o else .text;
                o.add(.{ .s = canon(s) });
                if (focus) {
                    s.composer = .text;
                    o.add(.{ .s = canon(s), .pick = true }); // inserted before slash
                }
                return o;
            }
            if (e == .ch_at) {
                var t = s;
                t.composer = if (focus) .s1o else .sx;
                o.add(.{ .s = canon(t) });
                t.composer = if (focus) .at else .text;
                o.add(.{ .s = canon(t), .pick = true }); // cursor at 0 before '/' -> "@/"
                return o;
            }
            if (e == .ch_x) {
                var t = s;
                t.composer = .sx;
                o.add(.{ .s = canon(t) });
                t.composer = .text;
                o.add(.{ .s = canon(t), .pick = true }); // cursor at 0 before '/' -> "9/"
                return o;
            }
            var t = s;
            t.composer = .s1o;
            o.add(.{ .s = canon(t) });
            t.composer = .sx;
            o.add(.{ .s = canon(t), .pick = true });
            t.composer = .text;
            o.add(.{ .s = canon(t), .pick = true }); // cursor at 0 before '/'
            return o;
        },
        .s1o => {
            if (e == .ch_slash) {
                if (focus) {
                    s.composer = .text;
                } else {
                    var t = s;
                    t.composer = .sx;
                    o.add(.{ .s = canon(t) });
                    t.composer = .s1;
                    o.add(.{ .s = canon(t), .pick = true }); // "/" (selected > 0) + "/" -> "//" (selected == 0)
                    t.composer = .s1o;
                    o.add(.{ .s = canon(t), .pick = true });
                    t.composer = .text;
                    o.add(.{ .s = canon(t), .pick = true });
                    return o;
                }
            } else if (e == .space) {
                var t = s;
                t.composer = .text;
                o.add(.{ .s = canon(t) });
                t.composer = .arg;
                o.add(.{ .s = canon(t), .pick = true }); // "/model" + space -> argument picker
                if (focus) o.add(.{ .s = canon(s), .pick = true }); // "/width " stays in the menu
                return o;
            } else if (e == .ch_at) {
                var t = s;
                t.composer = .sx;
                o.add(.{ .s = canon(t) });
                if (focus) {
                    t.composer = .s1o;
                    o.add(.{ .s = canon(t), .pick = true });
                    t.composer = .at;
                    o.add(.{ .s = canon(t), .pick = true });
                }
                t.composer = .text;
                o.add(.{ .s = canon(t), .pick = true });
                return o;
            } else if (e == .ch_x) {
                var t = s;
                t.composer = .sx;
                o.add(.{ .s = canon(t) });
                t.composer = .text;
                o.add(.{ .s = canon(t), .pick = true });
                return o;
            } else {
                var t = s;
                t.composer = .sx;
                o.add(.{ .s = canon(t) });
                t.composer = .s1o;
                o.add(.{ .s = canon(t), .pick = true });
                t.composer = .text;
                o.add(.{ .s = canon(t), .pick = true });
                return o;
            }
        },
        .sx => {
            if ((e == .space and !focus) or (e == .ch_slash and focus)) {
                s.composer = .text;
                return one(s, .none);
            }
            if (e != .ch_slash) {
                o.add(.{ .s = canon(s) });
                var t = s;
                t.composer = if (e == .ch_at and focus) .at else .text;
                o.add(.{ .s = canon(t), .pick = true }); // cursor at 0 before '/'
                return o;
            }
        },
        .arg => {},
    }
    return one(s, .none);
}

fn composerKey(s0: State, e: Event, in_edit: bool) Out {
    @setRuntimeSafety(false);
    var s = s0;
    var o = Out.empty();
    switch (e) {
        .backspace => {
            s.dismissed = false;
            s.unk = false;
            s.browsing = false;
            switch (s.composer) {
                .empty => {},
                .ws => {
                    o.add(.{ .s = canon(s) });
                    var t = s;
                    t.composer = .empty;
                    o.add(.{ .s = canon(t), .pick = true });
                    return o;
                },
                .text, .at => {
                    o.add(.{ .s = canon(s) });
                    var t = s;
                    t.composer = .empty;
                    o.add(.{ .s = canon(t), .pick = true });
                    t.composer = .ws;
                    o.add(.{ .s = canon(t), .pick = true });
                    inline for (.{ Composer.s1, Composer.s1o, Composer.sx }) |c| {
                        t.composer = c;
                        o.add(.{ .s = canon(t), .pick = true });
                    }
                    if (s.layout == .focus and s.composer == .text) {
                        t.composer = .at;
                        o.add(.{ .s = canon(t), .pick = true });
                    }
                    if (s.composer == .at) {
                        t.composer = .text;
                        o.add(.{ .s = canon(t), .pick = true });
                    }
                    return o;
                },
                .s1 => s.composer = .empty,
                .s1o => {
                    var t = s;
                    t.composer = .s1;
                    o.add(.{ .s = canon(t) });
                    t.composer = .empty;
                    o.add(.{ .s = canon(t), .pick = true });
                    t.composer = .s1o;
                    o.add(.{ .s = canon(t), .pick = true });
                    return o;
                },
                .sx => {
                    o.add(.{ .s = canon(s), .pick = true });
                    var t = s;
                    t.composer = .s1;
                    o.add(.{ .s = canon(t) });
                    t.composer = .s1o;
                    o.add(.{ .s = canon(t), .pick = true });
                    return o;
                },
                .arg => {
                    var t = s;
                    t.composer = .s1o;
                    o.add(.{ .s = canon(t) });
                    t.composer = .arg;
                    o.add(.{ .s = canon(t), .pick = true });
                    return o;
                },
            }
            return one(s, .none);
        },
        .left, .right => {
            if (s.composer == .at) {
                o.add(.{ .s = canon(s) });
                s.composer = .text;
                o.add(.{ .s = canon(s) });
                return o;
            }
            if (s.composer == .text and s.layout == .focus) {
                o.add(.{ .s = canon(s) });
                var t = s;
                t.composer = .at;
                o.add(.{ .s = canon(t), .pick = true });
                return o;
            }
            return one(s, .none);
        },
        .page_up, .page_down => return one(s, .none),
        .up => {
            if (!in_edit and s.hist) {
                if (s.composer != .empty and !s.browsing) {
                    o.add(.{ .s = canon(s), .pick = true }); // multi-line draft moves cursor vertically
                }
                s.composer = .text;
                s.browsing = true;
                s.dismissed = false;
                s.unk = false;
                o.add(.{ .s = canon(s) });
                return o;
            }
            return one(s, .none);
        },
        .down => {
            if (!in_edit and !s.browsing and s.composer == .text and s.layout == .focus) {
                // Vertical movement in a multi-line draft can land in an @ query.
                o.add(.{ .s = canon(s) });
                s.composer = .at;
                o.add(.{ .s = canon(s), .pick = true });
                return o;
            }
            if (!in_edit and s.browsing) {
                o.add(.{ .s = canon(s), .pick = true }); // multi-line history entry
                s.browsing = false;
                var t = s;
                t.composer = .empty;
                o.add(.{ .s = canon(t) });
                addRestoredDraft(&o, s, .none);
                for (o.items[0..o.n]) |*it| if (it.s.composer != .empty) {
                    it.pick = true;
                };
                return o;
            }
            return one(s, .none);
        },
        .enter => return composerSubmit(s, false),
        .alt_enter => {
            if (isRunning(s) and s.composer != .empty and s.composer != .ws) {
                return composerSubmit(s, true);
            }
            s.browsing = false;
            s.dismissed = false;
            s.unk = false;
            if (s.composer == .empty or s.composer == .ws) {
                s.composer = .ws;
            } else {
                s.composer = .text;
            }
            return one(s, .none);
        },
        .cmd_config, .cmd_model, .cmd_provider, .cmd_rewind, .cmd_status, .cmd_agents, .cmd_reconcile, .cmd_timeline, .cmd_diff, .cmd_quit => {
            if (s.composer != .empty or s.qf != .none or s.block or s.child) return ignore(s0);
            const focus = s.layout == .focus;
            switch (e) {
                .cmd_config => {
                    s.base = .panel_config;
                    s.row = if (focus) 3 else 0;
                    return one(s, .none);
                },
                .cmd_status => {
                    s.base = .panel_status;
                    return one(s, .none);
                },
                .cmd_agents => {
                    openAgents(&s);
                    return one(s, .none);
                },
                .cmd_reconcile => {
                    if (!isRunning(s) and s.ucall) s.base = .reconcile;
                    return one(s, .none);
                },
                .cmd_timeline => {
                    if (focus) {
                        s.base = .panel_timeline_edit;
                        s.row = 7;
                        s.direct = true;
                    } else {
                        s.base = .panel_timeline;
                    }
                    return one(s, .none);
                },
                .cmd_diff => {
                    if (!focus) {
                        s.composer = .sx;
                        s.unk = true;
                        s.dismissed = true;
                        return one(s, .none);
                    }
                    if (s.diff) s.base = .review;
                    return one(s, .none);
                },
                .cmd_model, .cmd_provider => {
                    if (requireProvider(&s, false)) return one(s, .none);
                    if (focus) {
                        s.base = if (e == .cmd_model) .pick_models else .pick_providers;
                        s.row = if (e == .cmd_model) 3 else 0;
                        s.direct = true;
                        return one(s, .none);
                    }
                    if (e == .cmd_model) {
                        s.composer = .arg;
                        s.dismissed = false;
                        return one(s, .none);
                    }
                    s.base = .panel_config;
                    s.row = 0;
                    return one(s, .none);
                },
                .cmd_rewind => {
                    if (isRunning(s)) return one(s, .none);
                    addOpenRewind(&o, s, .session_turns, false);
                    return o;
                },
                else => {
                    s.quit = true;
                    return one(s, .quit);
                },
            }
        },
        else => {},
    }
    if (isPrintable(e)) return typed(s, e);
    return ignore(s0);
}

fn composerSubmit(s: State, steer_override: bool) Out {
    @setRuntimeSafety(false);
    var o = Out.empty();
    switch (s.composer) {
        .empty, .ws => return one(s, .none),
        .sx => return unknownSlashEnter(s, steer_override),
        .s1 => return submitMode(s, steer_override),
        .s1o => {
            addSlashMenuOutcomes(&o, s, true);
            const u = unknownSlashEnter(s, steer_override);
            for (u.slice()) |sc| o.add(.{ .s = sc.s, .fx = sc.fx, .pick = true });
            // Moving the highlight on a bare "/" also projects to s1o. During
            // a turn, Alt+Enter submits that unchanged draft just as in s1.
            if (steer_override) {
                const sub = submitMode(s, true);
                for (sub.slice()) |sc| o.add(.{ .s = sc.s, .fx = sc.fx, .pick = true });
            }
            return o;
        },
        .arg => {
            addSlashMenuOutcomes(&o, s, true);
            var t = s;
            t.composer = .empty;
            o.add(.{ .s = canon(t), .fx = .config_set });
            return o;
        },
        .at => return submitMode(s, steer_override),
        .text => {
            o = submitMode(s, steer_override);
            addSlashMenuOutcomes(&o, s, true);
            var u = s;
            u.unk = true;
            u.dismissed = true;
            // Multi-line "/typo\nrest" is .text and hits unrecognizedCommand
            o.add(.{ .s = canon(u), .pick = true });
            return o;
        },
    }
}

/// Bracketed paste does not travel the key path: it never disarms Esc / Ctrl+C, and respects
/// modal/overlay/child_view guards in `insertPastedText` + `insertSanitizedText`.
fn pasteStep(s0: State) Out {
    @setRuntimeSafety(false);
    var s = s0;
    var o = Out.empty();
    switch (s.overlay) {
        .preview, .q_list, .q_submit, .ap_unseen, .ap_list, .ap_submit => return ignore(s0),
        .q_other, .ap_note => {
            s.otyped = true;
            s.ows = false;
            return one(s, .none);
        },
        .none => {},
    }
    if (isSetup(s.base)) {
        if (isSetupInput(s.base)) {
            if (s.base == .setup_name) {
                // "pasted text" contains whitespace -> invalid provider ID (aws); a valid pasted ID sets typed.
                s.typed = false;
                s.aws = true;
                o.add(.{ .s = canon(s) });
                var t = s;
                t.typed = true;
                t.aws = false;
                o.add(.{ .s = canon(t), .pick = true });
                return o;
            }
            if (s.base == .setup_address) {
                s.ktyped = false;
                s.aprefill = false;
            }
            s.typed = true;
            s.aws = false;
            if (s.base == .setup_key) s.ktyped = true;
            return one(s, .none);
        }
        return ignore(s0);
    }
    if (s.base == .pick_models) {
        if (s.mswitch) return ignore(s0);
        return one(s, .none);
    }
    if (s.base != .main or s.child or s.qf == .list) return ignore(s0);
    s.unk = false;
    s.dismissed = false;
    s.browsing = false;
    switch (s.composer) {
        .empty, .ws, .at, .text => {
            s.composer = .text;
            return one(s, .none);
        },
        .s1, .s1o, .sx => {
            // "pasted text" contains a space: "/modelpasted text" vs "/model pasted text"
            if (s.layout == .focus) {
                var search = s;
                search.composer = .sx;
                o.add(.{ .s = canon(search) });
            }
            s.composer = .text;
            o.add(.{ .s = canon(s), .pick = s.layout == .focus });
            if (s0.composer == .s1o) {
                var t = s;
                t.composer = .arg;
                o.add(.{ .s = canon(t), .pick = true });
            }
            return o;
        },
        .arg => return one(s, .none),
    }
}

fn stepInput(s0: State, e: Event) Out {
    @setRuntimeSafety(false);
    var s = s0;
    if (e == .paste) return pasteStep(s);
    if (kindOf(e) == .composite) {
        if (s.overlay != .none or s.base != .main or s.composer != .empty or s.qf != .none or s.block or s.child) return ignore(s0);
        s.cc_armed = false;
        s.esc_armed = false;
        s.unk = false;
        return mainKey(s, e);
    }
    // handleKeyPress top-of-function: any key other than plain Enter cancels unknown-slash confirmation;
    // in focus layout, Esc while cancelling clears the draft outside modals.
    const cancelling_unk = s.unk and e == .esc;
    if (e != .enter) s.unk = false;
    if (s.overlay == .preview) {
        if (e == .esc or e == .alt_i or e == .ch_q) {
            s.overlay = .none;
            return one(s, .none);
        }
        return ignore(s0);
    }
    const modal_open = s.overlay != .none or isPanel(s.base) or isRewind(s.base) or s.base == .agents or s.base == .review or (isSetup(s.base) and s.pnl);
    if (s.layout == .focus and cancelling_unk and !modal_open) {
        s.composer = .empty;
        return one(s, .none);
    }
    if (s.attach and e == .esc) {
        s.attach = false;
        return one(s, .none);
    }
    if (e == .ctrl_c) return ctrlC(s);
    s.cc_armed = false;
    if (s.overlay != .none) return overlayKey(s, e);
    if (s.base == .agents) return agentsKey(s, e);
    if (isRewind(s.base)) return rewindKey(s, e);
    if (s.base == .review) return reviewKey(s, e);
    if (s.base == .main) return mainKey(s, e);
    if (e == .ctrl_p) {
        if (isSetup(s.base) and !s.pnl) {
            s.pnl = true;
            return one(s, .none);
        }
        if (isSetup(s.base)) {
            if (s.base == .setup_saving) return one(s, .none);
            s.prov = if (s.mode != 0) .configured else .deferred;
        }
        closePanel(&s);
        return one(s, .none);
    }
    if (e == .ctrl_l) return one(s, .none);
    if (isSetup(s.base)) return setupKey(s, e);
    if (isReconcile(s.base)) return reconcileKey(s, e);
    return panelKey(s, e);
}

// ════════════════ § 3 exhaustive exploration ════════════════

pub const StateKey = @Int(.unsigned, @bitSizeOf(State));

pub fn keyOf(s: State) StateKey {
    return @bitCast(s);
}

pub fn fromKey(k: StateKey) State {
    return @bitCast(k);
}

const FastStateCtx = struct {
    pub fn hash(_: FastStateCtx, k: StateKey) u64 {
        @setRuntimeSafety(false);
        const u: u128 = k;
        var h: u64 = @as(u64, @truncate(u)) ^ (@as(u64, @truncate(u >> 64)) *% 0x9e3779b97f4a7c15);
        h = (h ^ (h >> 30)) *% 0xbf58476d1ce4e5b9;
        return (h ^ (h >> 27)) *% 0x94d049bb133111eb;
    }
    pub fn eql(_: FastStateCtx, a: StateKey, b: StateKey) bool {
        return a == b;
    }
};

/// Reachable-state graph discovered by BFS. `parent`/`via` give a shortest event path from a root.
pub const Graph = struct {
    gpa: std.mem.Allocator,
    states: std.ArrayList(State) = .empty,
    parent: std.ArrayList(u32) = .empty,
    via: std.ArrayList(Event) = .empty,
    picked: std.ArrayList(bool) = .empty,
    index: std.HashMapUnmanaged(StateKey, u32, FastStateCtx, 80) = .empty,
    transitions: u64 = 0,
    ignored: u64 = 0,

    pub fn deinit(self: *Graph) void {
        self.states.deinit(self.gpa);
        self.parent.deinit(self.gpa);
        self.via.deinit(self.gpa);
        self.picked.deinit(self.gpa);
        self.index.deinit(self.gpa);
    }

    fn visit(self: *Graph, s: State, parent: u32, via: Event, is_pick: bool) !bool {
        @setRuntimeSafety(false);
        const gop = try self.index.getOrPut(self.gpa, keyOf(s));
        if (gop.found_existing) return false;
        gop.value_ptr.* = @intCast(self.states.items.len);
        try self.states.append(self.gpa, s);
        try self.parent.append(self.gpa, parent);
        try self.via.append(self.gpa, via);
        try self.picked.append(self.gpa, is_pick);
        return true;
    }

    /// Events of the shortest path root -> state `i`, oldest first, written to `out`.
    pub fn pathTo(self: *const Graph, i: u32, out: *std.ArrayList(Event), gpa: std.mem.Allocator) !void {
        out.clearRetainingCapacity();
        var cur = i;
        while (self.parent.items[cur] != std.math.maxInt(u32)) : (cur = self.parent.items[cur]) {
            try out.append(gpa, self.via.items[cur]);
        }
        std.mem.reverse(Event, out.items);
    }
};

/// Cone-of-influence slice. The full product of all dimensions is far too large to enumerate at once,
/// so every exhaustive run fixes the dimensions orthogonal to it:
///  * `main`: base == main, full composer / queue / focus context.
///  * `bases`: every non-overlay base + child_view / /agents / /reconcile, entered from a quiet composer.
///  * `overlays`: every overlay (approval, question, FIFO interaction queue, preview) over a main base.
pub const Slice = struct {
    kind: enum { main, bases, overlays, any } = .main,
    aux: u16 = 0,

    pub const Aux = struct {
        pub const stash: u16 = 1;
        pub const retry: u16 = 2;
        pub const diff: u16 = 4;
        pub const attach: u16 = 8;
        pub const esc: u16 = 16;
        pub const cc: u16 = 32;
        pub const block: u16 = 64;
        pub const rv: u16 = 128;
        pub const hist: u16 = 256;
        pub const browse: u16 = 512;
        pub const subag: u16 = 1024;
        pub const child: u16 = 2048;
        pub const ucall: u16 = 4096;
        pub const main_all: u16 = stash | retry | diff | attach | esc | cc | block | rv | hist | browse;
        pub const all: u16 = 8191;
    };

    fn quiet(s: State) bool {
        return s.composer == .empty and s.queue == 0 and s.qf == .none and !s.block and !s.stash;
    }

    pub fn admits(self: Slice, s: State) bool {
        @setRuntimeSafety(false);
        switch (self.kind) {
            .main => if (s.overlay != .none or s.base != .main) return false,
            .bases => if (s.overlay != .none or !quiet(s)) return false,
            .any => {},
            .overlays => if (s.base != .main or s.qf != .none or s.block or s.stash or s.child or (s.composer != .empty and s.composer != .text)) return false,
        }
        if (self.aux & Aux.stash == 0 and s.stash) return false;
        if (self.aux & Aux.retry == 0 and s.retry) return false;
        if (self.aux & Aux.diff == 0 and s.diff) return false;
        if (self.aux & Aux.attach == 0 and s.attach) return false;
        if (self.aux & Aux.esc == 0 and s.esc_armed) return false;
        if (self.aux & Aux.cc == 0 and s.cc_armed) return false;
        if (self.aux & Aux.block == 0 and s.block) return false;
        if (self.aux & Aux.rv == 0 and s.rv_under) return false;
        if (self.aux & Aux.hist == 0 and s.hist) return false;
        if (self.aux & Aux.browse == 0 and s.browsing) return false;
        if (self.aux & Aux.subag == 0 and s.subag) return false;
        if (self.aux & Aux.child == 0 and s.child) return false;
        if (self.aux & Aux.ucall == 0 and s.ucall) return false;
        return true;
    }
};

/// BFS over the abstract machine from `roots`, restricted to `slice`.
/// Expands deterministic (`pick == false`) successors before nondeterministic (`pick == true`) ones
/// at every state so `Graph.pathTo` prefers deterministic witnesses for PTY replay.
pub fn explore(gpa: std.mem.Allocator, roots: []const State, slice: Slice, max_states: usize) !Graph {
    @setRuntimeSafety(false);
    var g: Graph = .{ .gpa = gpa };
    errdefer g.deinit();
    try g.states.ensureTotalCapacity(gpa, 8192);
    try g.parent.ensureTotalCapacity(gpa, 8192);
    try g.via.ensureTotalCapacity(gpa, 8192);
    try g.picked.ensureTotalCapacity(gpa, 8192);
    try g.index.ensureTotalCapacity(gpa, 8192);
    for (roots) |r| if (slice.admits(r)) {
        _ = try g.visit(r, std.math.maxInt(u32), .esc, false);
    };
    const Deferred = struct { s: State, e: Event };
    var deferred: std.ArrayList(Deferred) = .empty;
    defer deferred.deinit(gpa);
    var head: usize = 0;
    while (head < g.states.items.len) : (head += 1) {
        const s = g.states.items[head];
        const parent_pick = g.picked.items[head];
        deferred.clearRetainingCapacity();
        for (std.enums.values(Event)) |e| {
            const out = step(s, e);
            for (out.slice()) |succ| {
                if (!slice.admits(succ.s)) continue;
                g.transitions += 1;
                if (succ.ignored) g.ignored += 1;
                if (succ.pick) {
                    try deferred.append(gpa, .{ .s = succ.s, .e = e });
                } else {
                    _ = try g.visit(succ.s, @intCast(head), e, parent_pick);
                    if (g.states.items.len > max_states) return error.StateSpaceTooLarge;
                }
            }
        }
        for (deferred.items) |d| {
            _ = try g.visit(d.s, @intCast(head), d.e, true);
            if (g.states.items.len > max_states) return error.StateSpaceTooLarge;
        }
    }
    return g;
}

// ════════════════ § 4 interaction metrics ════════════════

/// Number of physical key presses a user needs for `e` (composite commands type their name + Enter).
pub fn keyCost(e: Event) u8 {
    return switch (e) {
        .cmd_config => 8, // "/config" + Enter
        .cmd_model => 7,
        .cmd_provider => 10,
        .cmd_rewind => 8,
        .cmd_status => 8,
        .cmd_agents => 8,
        .cmd_reconcile => 11,
        .cmd_timeline => 10,
        .cmd_diff => 6,
        .cmd_quit => 6,
        else => switch (kindOf(e)) {
            .key, .paste => 1,
            else => 0,
        },
    };
}

/// Events a user can produce (the rest belongs to the environment).
pub fn isUserEvent(e: Event) bool {
    return switch (kindOf(e)) {
        .key, .paste, .composite => true,
        else => false,
    };
}

pub const Task = struct {
    name: []const u8,
    layout: Layout,
    start: State,
    slice: Slice,
    goal: *const fn (State, Fx) bool,
};

pub const PathResult = struct {
    cost: u32,
    len: usize,
    events: [32]Event,
    states: [32]State,
};

fn nodeKey(s: State, fx: Fx) @Int(.unsigned, @bitSizeOf(State) + 8) {
    return (@as(@Int(.unsigned, @bitSizeOf(State) + 8), @backingInt(fx)) << @bitSizeOf(State)) | keyOf(s);
}

/// Dijkstra over user events (cost = key presses; `frame` is free because the screen redraws on its own).
pub fn shortestPath(gpa: std.mem.Allocator, t: Task) !?PathResult {
    @setRuntimeSafety(false);
    const Node = struct { s: State, cost: u32, parent: u32, via: Event, fx: Fx };
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(gpa);
    const NodeKey = @Int(.unsigned, @bitSizeOf(State) + 8);
    const FastNodeCtx = struct {
        pub fn hash(_: @This(), k: NodeKey) u64 {
            var x: u64 = @as(u64, @truncate(k)) ^ (@as(u64, @truncate(k >> 64)) *% 0x9e3779b97f4a7c15);
            x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
            x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
            return x ^ (x >> 31);
        }
        pub fn eql(_: @This(), a: NodeKey, b: NodeKey) bool {
            return a == b;
        }
    };
    var best: std.HashMapUnmanaged(NodeKey, u32, FastNodeCtx, 75) = .empty;
    defer best.deinit(gpa);
    const buckets = 48;
    var queue: [buckets]std.ArrayList(u32) = @splat(.empty);
    defer for (&queue) |*q| q.deinit(gpa);
    try nodes.append(gpa, .{ .s = t.start, .cost = 0, .parent = std.math.maxInt(u32), .via = .esc, .fx = .none });
    try queue[0].append(gpa, 0);
    try best.put(gpa, nodeKey(t.start, .none), 0);
    var c: usize = 0;
    while (c < buckets) : (c += 1) {
        var qi: usize = 0;
        while (qi < queue[c].items.len) : (qi += 1) {
            const ni = queue[c].items[qi];
            const node = nodes.items[ni];
            if (node.cost != c) continue;
            if (best.get(nodeKey(node.s, node.fx))) |bc| {
                if (bc < c) continue;
            }
            if (c > 0 and t.goal(node.s, node.fx)) {
                var res: PathResult = .{ .cost = node.cost, .len = 0, .events = undefined, .states = undefined };
                var cur = ni;
                var tmp: [32]Event = undefined;
                var tmps: [32]State = undefined;
                var n: usize = 0;
                while (nodes.items[cur].parent != std.math.maxInt(u32)) : (cur = nodes.items[cur].parent) {
                    if (n == 32) return null;
                    tmp[n] = nodes.items[cur].via;
                    tmps[n] = nodes.items[cur].s;
                    n += 1;
                }
                for (0..n) |k| {
                    res.events[k] = tmp[n - 1 - k];
                    res.states[k] = tmps[n - 1 - k];
                }
                res.len = n;
                return res;
            }
            if (node.s.quit) continue;
            for (std.enums.values(Event)) |e| {
                const free = e == .frame;
                if (!isUserEvent(e) and !free) continue;
                const out = step(node.s, e);
                for (out.slice()) |succ| {
                    if (succ.ignored or succ.pick or !t.slice.admits(succ.s)) continue;
                    const nc = node.cost + keyCost(e);
                    if (nc >= buckets) continue;
                    const gop = try best.getOrPut(gpa, nodeKey(succ.s, succ.fx));
                    if (gop.found_existing and gop.value_ptr.* <= nc) continue;
                    gop.value_ptr.* = nc;
                    try nodes.append(gpa, .{ .s = succ.s, .cost = nc, .parent = ni, .via = e, .fx = succ.fx });
                    try queue[nc].append(gpa, @intCast(nodes.items.len - 1));
                }
            }
        }
    }
    return null;
}

// ════════════════ § 5 model-checker tests ════════════════

pub const test_slices = [_]Slice{
    .{ .kind = .main, .aux = Slice.Aux.main_all },
    .{ .kind = .bases, .aux = Slice.Aux.diff | Slice.Aux.rv | Slice.Aux.hist | Slice.Aux.subag | Slice.Aux.child | Slice.Aux.ucall },
    .{ .kind = .overlays, .aux = Slice.Aux.main_all },
};

fn exploreSlice(gpa: std.mem.Allocator, sl: Slice) !Graph {
    return explore(gpa, &test_roots, sl, 2_000_000);
}

pub const test_roots = [_]State{
    initial(.classic),
    initial(.focus),
    firstRun(.classic),
    firstRun(.focus),
    idleSession(.classic),
    idleSession(.focus),
    runningSession(.classic),
    runningSession(.focus),
};

fn homeState(s: State) bool {
    return s.base == .main and s.overlay == .none and !s.child and s.qf == .none and !s.block and s.composer == .empty;
}

fn isExitEvent(e: Event) bool {
    return e == .esc or e == .ctrl_c or kindOf(e) == .sse or kindOf(e) == .rpc;
}

test "exhaustive model checker: reachability, totality, no deadlock/trap, resize invariance, cancel->idle, modal freeze" {
    @setRuntimeSafety(false);
    const gpa = std.testing.allocator;
    var seen_base: [64]bool = @splat(false);
    var seen_overlay: [16]bool = @splat(false);
    var seen_iqueue: [4]bool = @splat(false);
    var seen_phase: [4]bool = @splat(false);
    var seen_composer: [8]bool = @splat(false);
    var seen_qf: [4]bool = @splat(false);
    var seen_qact: [4]bool = @splat(false);
    var seen_label: [64]bool = @splat(false);
    var seen_event: [256]bool = @splat(false);
    var ignores: [event_count]u64 = @splat(0);
    var total: u64 = 0;

    var graphs: [test_slices.len]Graph = undefined;
    var built: usize = 0;
    defer for (graphs[0..built]) |*gp| gp.deinit();

    for (test_slices, 0..) |sl, gi| {
        graphs[gi] = try exploreSlice(gpa, sl);
        built = gi + 1;
        const g = &graphs[gi];
        std.debug.print("slice {s}: {d} states, {d} transitions ({d} explicit ignores)\n", .{ @tagName(sl.kind), g.states.items.len, g.transitions, g.ignored });
        try std.testing.expect(g.states.items.len > 100);

        const n = g.states.items.len;
        const home = try gpa.alloc(bool, n);
        defer gpa.free(home);
        for (g.states.items, 0..) |st, i| home[i] = homeState(st) or st.quit;

        var exit_offs = try gpa.alloc(u32, n + 1);
        defer gpa.free(exit_offs);
        var exit_targets: std.ArrayList(u32) = .empty;
        defer exit_targets.deinit(gpa);
        try exit_targets.ensureTotalCapacity(gpa, n * 4);

        for (g.states.items, 0..) |st, si| {
            exit_offs[si] = @intCast(exit_targets.items.len);
            seen_base[@backingInt(st.base)] = true;
            seen_overlay[@backingInt(st.overlay)] = true;
            seen_iqueue[@backingInt(st.iqueue)] = true;
            seen_phase[@backingInt(st.phase)] = true;
            seen_composer[@backingInt(st.composer)] = true;
            seen_qf[@backingInt(st.qf)] = true;
            seen_qact[@backingInt(st.qact)] = true;
            seen_label[@backingInt(label(st))] = true;

            var exits = false;
            const captured = st.overlay != .none or st.base != .main;
            const track_exit = !home[si];
            for (std.enums.values(Event)) |e| {
                const out = step(st, e);
                try std.testing.expect(out.n >= 1 and out.n <= max_succ);
                if (!st.quit and (e == .resize_narrow or e == .resize_normal or e == .resize_wide)) {
                    try std.testing.expectEqual(@as(u8, 1), out.n);
                    try std.testing.expect(keyOf(out.items[0].s) == keyOf(st));
                    try std.testing.expect(out.items[0].view);
                }
                const check_freeze = captured and isUserEvent(e) and e != .ctrl_c;
                const is_exit_ev = track_exit and isExitEvent(e);
                for (out.slice()) |succ| {
                    total += 1;
                    if (!succ.ignored) {
                        seen_event[@backingInt(e)] = true;
                        if (keyOf(succ.s) != keyOf(st)) exits = true;
                    } else {
                        ignores[@backingInt(e)] += 1;
                        var a_st = succ.s;
                        a_st.cc_armed = st.cc_armed;
                        a_st.esc_armed = st.esc_armed;
                        a_st.unk = st.unk;
                        try std.testing.expect(keyOf(a_st) == keyOf(st));
                    }
                    if (is_exit_ev and !home[si]) {
                        if (g.index.get(keyOf(succ.s))) |j| {
                            if (home[j]) home[si] = true else if (j != si) try exit_targets.append(gpa, j);
                        } else if (succ.s.base == .main and succ.s.overlay == .none and !succ.s.child) {
                            home[si] = true;
                        }
                    }
                    if (check_freeze) {
                        const nx = succ.s;
                        if (nx.composer != st.composer or nx.queue != st.queue or nx.qf != st.qf or nx.stash != st.stash or nx.block != st.block) {
                            if (!(st.overlay == .none and st.base == .setup_choice) and !st.origin and !(st.unk and e == .esc and st.layout == .focus)) {
                                std.debug.print("LEAK {s} in {s}/{s}: composer {s}->{s}\n", .{ @tagName(e), @tagName(st.overlay), @tagName(st.base), @tagName(st.composer), @tagName(nx.composer) });
                                return error.ContextLeak;
                            }
                        }
                    }
                }
            }
            if (!st.quit and !exits) {
                std.debug.print("DEADLOCK: {any}\n", .{st});
                return error.Deadlock;
            }
            // Cancel during streaming always reaches interrupting within <=5 presses and then lands in idle/welcome.
            if (isRunning(st) and !st.quit) {
                var cur = st;
                var presses: u8 = 0;
                while (cur.phase == .running and presses < 5) : (presses += 1) {
                    const out = step(cur, if (cur.overlay == .preview) .esc else .ctrl_c);
                    cur = out.items[0].s;
                    if (cur.quit) break;
                }
                if (!cur.quit and cur.phase != .interrupting) {
                    std.debug.print("CANCEL FAILS: {any}\n", .{st});
                    return error.CancelFails;
                }
                if (!cur.quit) {
                    for ([_]Event{ .sse_done_ok, .sse_done_err, .rpc_eof }) |de| {
                        for (step(cur, de).slice()) |succ| {
                            try std.testing.expect(succ.s.phase == .idle or succ.s.phase == .welcome);
                            try std.testing.expect(!isInteractionOverlay(succ.s.overlay));
                            try std.testing.expectEqual(IQueue.none, succ.s.iqueue);
                        }
                    }
                }
            }
        }
        exit_offs[n] = @intCast(exit_targets.items.len);

        // Backward fixpoint: Esc / Ctrl+C / async events always lead back home or quit (no trap states).
        var changed = true;
        while (changed) {
            changed = false;
            for (0..n) |i| {
                if (home[i]) continue;
                for (exit_targets.items[exit_offs[i]..exit_offs[i + 1]]) |j| {
                    if (home[j]) {
                        home[i] = true;
                        changed = true;
                        break;
                    }
                }
            }
        }
        var trapped: usize = 0;
        for (g.states.items, 0..) |st, i| {
            if (!home[i]) {
                if (trapped < 5) std.debug.print("TRAP {s}: {any}\n", .{ @tagName(sl.kind), st });
                trapped += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 0), trapped);
    }

    inline for (.{
        .{ "base", Base, &seen_base },
        .{ "overlay", Overlay, &seen_overlay },
        .{ "iqueue", IQueue, &seen_iqueue },
        .{ "phase", Phase, &seen_phase },
        .{ "composer", Composer, &seen_composer },
        .{ "qf", QFocus, &seen_qf },
        .{ "qact", QAct, &seen_qact },
        .{ "label", Label, &seen_label },
    }) |d| {
        for (std.enums.values(d[1])) |v| {
            if (!d[2][@backingInt(v)]) {
                std.debug.print("UNREACHABLE {s}.{s}\n", .{ d[0], @tagName(v) });
                return error.UnreachableState;
            }
        }
    }
    for (std.enums.values(Event)) |e| {
        if (!seen_event[@backingInt(e)]) {
            std.debug.print("DEAD EVENT (never handled anywhere): {s}\n", .{@tagName(e)});
            return error.DeadEvent;
        }
    }
    var n_ignored: u64 = 0;
    for (ignores) |c| n_ignored += c;
    std.debug.print("handled transitions: {d}, explicit ignores: {d}\n", .{ total - n_ignored, n_ignored });
    try assertJsonInSync(gpa, &graphs);
}

fn goalRunning(s: State, _: Fx) bool {
    return s.phase == .running;
}
fn goalInterrupting(s: State, _: Fx) bool {
    return s.phase == .interrupting;
}
fn goalSettings(s: State, _: Fx) bool {
    return s.base == .panel_config and s.overlay == .none;
}
fn goalModelPicker(s: State, _: Fx) bool {
    return s.base == .pick_models or s.base == .pick_plain or s.composer == .arg;
}
fn goalProviderMgr(s: State, _: Fx) bool {
    return s.base == .pick_providers or s.base == .pick_plain;
}
fn goalRewind(s: State, _: Fx) bool {
    return s.base == .rewind_turns;
}
fn goalQuit(s: State, _: Fx) bool {
    return s.quit;
}
fn goalClearDraft(s: State, _: Fx) bool {
    return s.composer == .empty and s.base == .main and s.phase == .idle and s.queue == 0;
}
fn goalApprove(s: State, fx: Fx) bool {
    return s.overlay == .ap_submit and fx == .approval_allow;
}
fn goalAnswer(s: State, fx: Fx) bool {
    return s.overlay == .q_submit and fx == .question_answer;
}
fn goalQueued(s: State, _: Fx) bool {
    return s.queue == 1;
}
fn goalReview(s: State, _: Fx) bool {
    return s.base == .review;
}
fn goalClosePreview(s: State, _: Fx) bool {
    return s.overlay == .none;
}
fn goalConnect(s: State, _: Fx) bool {
    return s.base == .setup_checking;
}
fn goalSwitchModel(s: State, fx: Fx) bool {
    return fx == .config_set and (s.base == .panel_config or s.base == .pick_models);
}
fn goalEditQueue(s: State, _: Fx) bool {
    return s.qf == .edit or (s.queue == 0 and s.composer == .text and s.phase == .running);
}
fn goalStatus(s: State, _: Fx) bool {
    return s.base == .panel_status;
}
fn goalAgents(s: State, _: Fx) bool {
    return s.base == .agents;
}
fn goalChildView(s: State, _: Fx) bool {
    return s.child and s.base == .main;
}
fn goalReconcile(s: State, fx: Fx) bool {
    return fx == .reconcile and s.base == .main;
}

fn with(s: State, comptime f: anytype) State {
    var t = s;
    f(&t);
    return t;
}

pub fn idleSession(l: Layout) State {
    var s = initial(l);
    s.phase = .idle;
    s.hist = true;
    return s;
}

pub fn runningSession(l: Layout) State {
    var s = idleSession(l);
    s.phase = .running;
    return s;
}

fn fresh(s: State) State {
    var t = s;
    t.hist = false;
    return t;
}

pub fn tasks(l: Layout) [20]Task {
    const m: Slice = .{ .kind = .any, .aux = Slice.Aux.all };
    const typed_draft = with(fresh(idleSession(l)), struct {
        fn f(t: *State) void {
            t.composer = .text;
        }
    }.f);
    const approval = with(fresh(runningSession(l)), struct {
        fn f(t: *State) void {
            t.overlay = .ap_list;
            t.apseen = true;
        }
    }.f);
    const question = with(fresh(runningSession(l)), struct {
        fn f(t: *State) void {
            t.overlay = .q_list;
        }
    }.f);
    const preview = with(fresh(idleSession(l)), struct {
        fn f(t: *State) void {
            t.overlay = .preview;
        }
    }.f);
    const diff = with(fresh(idleSession(l)), struct {
        fn f(t: *State) void {
            t.diff = true;
        }
    }.f);
    const queued = with(fresh(runningSession(l)), struct {
        fn f(t: *State) void {
            t.queue = 1;
        }
    }.f);
    const with_subag = with(fresh(runningSession(l)), struct {
        fn f(t: *State) void {
            t.subag = true;
        }
    }.f);
    const with_ucall = with(fresh(idleSession(l)), struct {
        fn f(t: *State) void {
            t.ucall = true;
        }
    }.f);
    return .{
        .{ .name = "send a message", .layout = l, .start = initial(l), .slice = m, .goal = goalRunning },
        .{ .name = "interrupt a running turn", .layout = l, .start = fresh(runningSession(l)), .slice = m, .goal = goalInterrupting },
        .{ .name = "open settings", .layout = l, .start = fresh(idleSession(l)), .slice = m, .goal = goalSettings },
        .{ .name = "open the model picker", .layout = l, .start = fresh(idleSession(l)), .slice = m, .goal = goalModelPicker },
        .{ .name = "open the provider manager", .layout = l, .start = fresh(idleSession(l)), .slice = m, .goal = goalProviderMgr },
        .{ .name = "open the rewind panel", .layout = l, .start = fresh(idleSession(l)), .slice = m, .goal = goalRewind },
        .{ .name = "quit", .layout = l, .start = fresh(idleSession(l)), .slice = m, .goal = goalQuit },
        .{ .name = "clear the draft", .layout = l, .start = typed_draft, .slice = m, .goal = goalClearDraft },
        .{ .name = "approve a tool call once", .layout = l, .start = approval, .slice = m, .goal = goalApprove },
        .{ .name = "answer a question", .layout = l, .start = question, .slice = m, .goal = goalAnswer },
        .{ .name = "queue a follow-up while running", .layout = l, .start = fresh(runningSession(l)), .slice = m, .goal = goalQueued },
        .{ .name = "review the latest diff", .layout = l, .start = diff, .slice = m, .goal = goalReview },
        .{ .name = "close an image preview", .layout = l, .start = preview, .slice = m, .goal = goalClosePreview },
        .{ .name = "connect a provider (first run)", .layout = l, .start = firstRun(l), .slice = m, .goal = goalConnect },
        .{ .name = "switch model", .layout = l, .start = fresh(idleSession(l)), .slice = m, .goal = goalSwitchModel },
        .{ .name = "edit a queued message", .layout = l, .start = queued, .slice = m, .goal = goalEditQueue },
        .{ .name = "open the status panel", .layout = l, .start = fresh(idleSession(l)), .slice = m, .goal = goalStatus },
        .{ .name = "open the agents switcher", .layout = l, .start = with_subag, .slice = m, .goal = goalAgents },
        .{ .name = "inspect a child subagent", .layout = l, .start = with_subag, .slice = m, .goal = goalChildView },
        .{ .name = "reconcile an unresolved tool call", .layout = l, .start = with_ucall, .slice = m, .goal = goalReconcile },
    };
}

test "shortest key path per user task" {
    const gpa = std.testing.allocator;
    for ([_]Layout{ .classic, .focus }) |l| {
        for (tasks(l)) |t| {
            const r = try shortestPath(gpa, t);
            if (r) |res| {
                std.debug.print("[{s}] {s}: {d} keys:", .{ @tagName(l), t.name, res.cost });
                for (res.events[0..res.len]) |e| std.debug.print(" {s}", .{@tagName(e)});
                std.debug.print("\n", .{});
            } else {
                std.debug.print("[{s}] {s}: UNREACHABLE by keys\n", .{ @tagName(l), t.name });
                if (!(l == .classic and std.mem.eql(u8, t.name, "review the latest diff"))) return error.TaskUnreachable;
            }
        }
    }
}

// ════════════════ § 6 view component ════════════════

/// Advances the view component. It only sees events the interaction machine let through
/// (`Succ.view`), plus window events which always arrive.
pub fn viewStep(v: View, e: Event, l: Layout) View {
    var n = v;
    switch (e) {
        .resize_narrow => n.size = .narrow,
        .resize_normal => n.size = .normal,
        .resize_wide => n.size = .wide,
        // Focus layout refuses to toggle a sidebar that cannot be shown (needs 120 cols x 10 rows).
        .ctrl_b => if (l == .classic or v.size == .wide) {
            n.sidebar_hidden = !v.sidebar_hidden;
        },
        .ctrl_o => n.details = switch (v.details) {
            .inherit => .expanded,
            .expanded => .collapsed,
            .collapsed => .inherit,
        },
        else => {},
    }
    return n;
}

pub fn sidebarVisible(v: View) bool {
    return !v.sidebar_hidden and v.size == .wide;
}

pub fn isViewEvent(e: Event) bool {
    return switch (e) {
        .ctrl_b, .ctrl_o, .resize_narrow, .resize_normal, .resize_wide => true,
        else => false,
    };
}

test "view component: exhaustive reachability and independence" {
    const gpa = std.testing.allocator;
    for ([_]Layout{ .classic, .focus }) |l| {
        var seen: std.AutoHashMapUnmanaged(u16, void) = .empty;
        defer seen.deinit(gpa);
        var queue: std.ArrayList(View) = .empty;
        defer queue.deinit(gpa);
        try queue.append(gpa, initialView(l));
        try seen.put(gpa, @as(u16, @as(@Int(.unsigned, @bitSizeOf(View)), @bitCast(initialView(l)))), {});
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const v = queue.items[head];
            for (std.enums.values(Event)) |e| {
                const n = viewStep(v, e, l);
                if (!isViewEvent(e)) try std.testing.expectEqual(v, n);
                const k: u16 = @as(@Int(.unsigned, @bitSizeOf(View)), @bitCast(n));
                if ((try seen.getOrPut(gpa, k)).found_existing) continue;
                try queue.append(gpa, n);
            }
        }
        try std.testing.expectEqual(@as(usize, 3 * 2 * 3), queue.items.len);
        for (queue.items) |v| {
            for ([_]Event{ .resize_narrow, .resize_normal, .resize_wide }) |e| {
                var a = viewStep(v, e, l);
                a.size = v.size;
                try std.testing.expectEqual(v, a);
            }
        }
    }
    const v = viewStep(initialView(.focus), .ctrl_b, .focus);
    try std.testing.expectEqual(initialView(.focus), v);
    try std.testing.expect(!sidebarVisible(viewStep(initialView(.focus), .resize_wide, .focus)));
    try std.testing.expect(sidebarVisible(viewStep(viewStep(initialView(.focus), .resize_wide, .focus), .ctrl_b, .focus)));
}

// ════════════════ § 7 export (docs/tui_fsm.json) ════════════════

/// Stable, screen-level name of a state (the quotient used by the JSON export and by e2e tests).
pub const Label = enum(u8) {
    quit,
    welcome,
    welcome_typing,
    idle,
    idle_typing,
    streaming,
    streaming_typing,
    interrupting,
    slash_popup,
    slash_arg_popup,
    at_popup,
    child_view,
    queue_list,
    queue_edit,
    block_focus,
    preview,
    q_list,
    q_other,
    q_submit,
    ap_unseen,
    ap_list,
    ap_note,
    ap_submit,
    agents,
    review,
    rewind_turns,
    rewind_mode,
    rewind_clear,
    rewind_scope,
    rewind_confirm,
    reconcile,
    reconcile_confirm,
    panel_config,
    panel_context,
    panel_jobs,
    panel_status,
    panel_help,
    panel_timeline,
    panel_timeline_edit,
    pick_plain,
    pick_preview,
    pick_models,
    pick_providers,
    prov_detail,
    prov_confirm,
    setup_name,
    setup_rename,
    setup_choice,
    setup_address,
    setup_key,
    setup_checking,
    setup_failed,
    setup_models,
    setup_manual,
    setup_saving,
};

pub fn label(s: State) Label {
    if (s.quit) return .quit;
    switch (s.overlay) {
        .none => {},
        .preview => return .preview,
        .q_list => return .q_list,
        .q_other => return .q_other,
        .q_submit => return .q_submit,
        .ap_unseen => return .ap_unseen,
        .ap_list => return .ap_list,
        .ap_note => return .ap_note,
        .ap_submit => return .ap_submit,
    }
    if (s.base != .main) return std.meta.stringToEnum(Label, @tagName(s.base)).?;
    if (s.qf == .list) return .queue_list;
    if (s.qf == .edit) return .queue_edit;
    const popup = !s.dismissed;
    switch (s.composer) {
        .s1, .s1o, .sx => if (popup) return .slash_popup,
        .arg => if (popup) return .slash_arg_popup,
        .at => if (popup and s.layout == .focus) return .at_popup,
        else => {},
    }
    if (s.child) return .child_view;
    if (s.block) return .block_focus;
    const typing = s.composer != .empty;
    return switch (s.phase) {
        .welcome => if (typing) .welcome_typing else .welcome,
        .idle => if (typing) .idle_typing else .idle,
        .running => if (typing) .streaming_typing else .streaming,
        .interrupting => .interrupting,
    };
}

/// Bytes the terminal sends for an event, as the body of a JSON string (strict RFC 8259 escapes),
/// or null for environment events.
pub fn keyBytes(e: Event) ?[]const u8 {
    return switch (e) {
        .esc => "\\u001b",
        .enter => "\\r",
        .alt_enter => "\\u001b\\r",
        .tab => "\\t",
        .shift_tab => "\\u001b[Z",
        .up => "\\u001b[A",
        .down => "\\u001b[B",
        .right => "\\u001b[C",
        .left => "\\u001b[D",
        .backspace => "\\u007f",
        .page_up => "\\u001b[5~",
        .page_down => "\\u001b[6~",
        .ctrl_c => "\\u0003",
        .ctrl_p => "\\u0010",
        .ctrl_b => "\\u0002",
        .ctrl_o => "\\u000f",
        .ctrl_t => "\\u0014",
        .ctrl_q => "\\u0011",
        .ctrl_d => "\\u0004",
        .ctrl_s => "\\u0013",
        .ctrl_z => "\\u001a",
        .ctrl_r => "\\u0012",
        .ctrl_g => "\\u0007",
        .ctrl_y => "\\u0019",
        .ctrl_l => "\\u000c",
        .ctrl_v => "\\u0016",
        .alt_up => "\\u001b[1;3A",
        .alt_down => "\\u001b[1;3B",
        .alt_e => "\\u001be",
        .alt_i => "\\u001bi",
        .space => " ",
        .ch_slash => "/",
        .ch_at => "@",
        .ch_x => "9",
        .ch_y => "y",
        .ch_n => "n",
        .ch_a => "a",
        .ch_d => "d",
        .ch_q => "q",
        .ch_r => "r",
        .ch_s => "s",
        .ch_j => "j",
        .ch_k => "k",
        .ch_f => "f",
        .ch_t => "t",
        .ch_1 => "1",
        .ch_2 => "2",
        .ch_3 => "3",
        .ch_4 => "4",
        .ch_5 => "5",
        .ch_6 => "6",
        .paste => "\\u001b[200~pasted text\\u001b[201~",
        .cmd_config => "/config\\r",
        .cmd_model => "/model\\r",
        .cmd_provider => "/provider\\r",
        .cmd_rewind => "/rewind\\r",
        .cmd_status => "/status\\r",
        .cmd_agents => "/agents\\r",
        .cmd_reconcile => "/reconcile\\r",
        .cmd_timeline => "/timeline\\r",
        .cmd_diff => "/diff\\r",
        .cmd_quit => "/quit\\r",
        else => null,
    };
}

/// How an end-to-end test drives a non-key event.
pub fn serverMarker(e: Event) ?[]const u8 {
    return switch (e) {
        .sse_text => "echo",
        .sse_diff => "tool",
        .sse_subagent => "subagent",
        .sse_approval => "approval",
        .sse_approval_resolved => "approval_resolved",
        .sse_question => "question",
        .sse_unknown_call => "unknown_call",
        .sse_done_ok => "echo",
        .sse_done_err => "http500",
        .rpc_error => "http500",
        .rpc_eof => "drop",
        .rsp_ok, .rsp_turns, .rsp_preview, .rsp_unconfigured, .rsp_probe_ok, .rsp_probe_fail, .frame => "internal",
        else => null,
    };
}

fn rootName(g: *const Graph, i: u32) []const u8 {
    var cur = i;
    while (g.parent.items[cur] != std.math.maxInt(u32)) cur = g.parent.items[cur];
    const r = g.states.items[cur];
    if (r.base == .setup_choice) return "first_run";
    return switch (r.phase) {
        .welcome => "initial",
        .idle => "idle_session",
        else => "running_session",
    };
}

fn describe(w: *std.Io.Writer, s: State) !void {
    try w.print("phase={s} composer={s} queue={d} qf={s}", .{ @tagName(s.phase), @tagName(s.composer), s.queue, @tagName(s.qf) });
    if (s.iqueue != .none) try w.print(" iqueue={s}", .{@tagName(s.iqueue)});
    if (s.child) try w.writeAll(" child_view");
    if (s.subag) try w.writeAll(" subag");
    if (s.ucall) try w.writeAll(" ucall");
    if (s.prov == .deferred) try w.writeAll(" provider=deferred");
    if (s.diff) try w.writeAll(" diff");
    if (s.stash) try w.writeAll(" stash");
    if (s.retry) try w.writeAll(" retry");
    if (s.esc_armed) try w.writeAll(" esc_armed");
    if (s.cc_armed) try w.writeAll(" ctrl_c_armed");
}

const Trans = struct {
    from: Label,
    ev: Event,
    to: Label,
    fx: Fx,
    witness: State,
    path: std.ArrayList(Event),
    root: []const u8,
    pick: bool,
    witness_pick: bool,
};

fn transLess(_: void, a: Trans, b: Trans) bool {
    if (a.from != b.from) return @backingInt(a.from) < @backingInt(b.from);
    if (a.ev != b.ev) return @backingInt(a.ev) < @backingInt(b.ev);
    if (a.to != b.to) return @backingInt(a.to) < @backingInt(b.to);
    return @backingInt(a.fx) < @backingInt(b.fx);
}

fn writePath(w: *std.Io.Writer, events: []const Event) !void {
    try w.writeAll("[");
    for (events, 0..) |pe, k| try w.print("{s}\"{s}\"", .{ if (k > 0) ", " else "", @tagName(pe) });
    try w.writeAll("]");
}

/// Writes the machine-readable spec. Deterministic: the same model always yields the same bytes.
pub fn writeJson(gpa: std.mem.Allocator, w: *std.Io.Writer) !void {
    @setRuntimeSafety(false);
    var graphs: [test_slices.len]Graph = undefined;
    var built: usize = 0;
    defer for (graphs[0..built]) |*g| g.deinit();
    for (test_slices, 0..) |sl, gi| {
        graphs[gi] = try explore(gpa, &test_roots, sl, 2_000_000);
        built = gi + 1;
    }
    return writeJsonFromGraphs(gpa, &graphs, w);
}

fn writeJsonFromGraphs(gpa: std.mem.Allocator, graphs: *const [test_slices.len]Graph, w: *std.Io.Writer) !void {
    @setRuntimeSafety(false);
    try w.writeAll("{\n  \"version\": 1,\n  \"generated_by\": \"src/tui/fsm.zig; regenerate with ZBIT_FSM_UPDATE=1 zig build test -Doptimize=Debug (see docs/TUI_FSM.md)\",\n");
    try w.writeAll("  \"events\": [\n");
    var first = true;
    for (std.enums.values(Event)) |e| {
        if (!first) try w.writeAll(",\n");
        first = false;
        try w.print("    {{\"id\": \"{s}\", \"kind\": \"{s}\", \"keys\": ", .{ @tagName(e), @tagName(kindOf(e)) });
        if (keyBytes(e)) |k| try w.print("\"{s}\"", .{k}) else try w.writeAll("null");
        try w.writeAll(", \"server\": ");
        if (serverMarker(e)) |m| try w.print("\"{s}\"", .{m}) else try w.writeAll("null");
        if (e == .resize_narrow) try w.writeAll(", \"resize\": [40, 20]");
        if (e == .resize_normal) try w.writeAll(", \"resize\": [80, 24]");
        if (e == .resize_wide) try w.writeAll(", \"resize\": [120, 40]");
        try w.print(", \"key_cost\": {d}}}", .{keyCost(e)});
    }
    try w.writeAll("\n  ],\n  \"layouts\": {\n");
    for ([_]Layout{ .focus, .classic }) |layout| {
        var present: [64]bool = @splat(false);
        var trans: std.ArrayList(Trans) = .empty;
        defer {
            for (trans.items) |*t| t.path.deinit(gpa);
            trans.deinit(gpa);
        }
        var seen: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        defer seen.deinit(gpa);
        var self_loops: u64 = 0;
        for (graphs) |*gp| {
            const g = gp.*;
            for (g.states.items, 0..) |s, si| {
                if (s.layout != layout) continue;
                const from = label(s);
                present[@backingInt(from)] = true;
                const wp = g.picked.items[si];
                for (std.enums.values(Event)) |e| {
                    for (step(s, e).slice()) |succ| {
                        if (succ.ignored or succ.s.layout != layout) continue;
                        const to = label(succ.s);
                        if (from == to and succ.fx == .none) {
                            self_loops += 1;
                            continue;
                        }
                        const k: u32 = (@as(u32, @backingInt(from)) << 24) | (@as(u32, @backingInt(e)) << 16) | (@as(u32, @backingInt(to)) << 8) | @backingInt(succ.fx);
                        const gop = try seen.getOrPut(gpa, k);
                        if (gop.found_existing) {
                            // Upgrade to a cleaner witness if the old one relied on a `pick` edge or was longer.
                            const cur = &trans.items[gop.value_ptr.*];
                            const old_bad = (if (cur.pick) @as(u8, 2) else 0) + (if (cur.witness_pick) @as(u8, 1) else 0);
                            const new_bad = (if (succ.pick) @as(u8, 2) else 0) + (if (wp) @as(u8, 1) else 0);
                            if (new_bad < old_bad) {
                                cur.path.clearRetainingCapacity();
                                try g.pathTo(@intCast(si), &cur.path, gpa);
                                cur.witness = s;
                                cur.root = rootName(&g, @intCast(si));
                                cur.pick = succ.pick;
                                cur.witness_pick = wp;
                            }
                            continue;
                        }
                        var path: std.ArrayList(Event) = .empty;
                        try g.pathTo(@intCast(si), &path, gpa);
                        gop.value_ptr.* = trans.items.len;
                        try trans.append(gpa, .{
                            .from = from,
                            .ev = e,
                            .to = to,
                            .fx = succ.fx,
                            .witness = s,
                            .path = path,
                            .root = rootName(&g, @intCast(si)),
                            .pick = succ.pick,
                            .witness_pick = wp,
                        });
                    }
                }
            }
        }
        try w.print("    \"{s}\": {{\n      \"initial\": \"welcome\",\n      \"first_run\": \"setup_choice\",\n      \"states\": [\n", .{@tagName(layout)});
        var wrote = false;
        for (std.enums.values(Label)) |lb| {
            if (!present[@backingInt(lb)]) continue;
            if (wrote) try w.writeAll(",\n");
            wrote = true;
            try w.print("        {{\"id\": \"{s}\", \"screen\": {s}}}", .{ @tagName(lb), screenHint(lb) });
        }
        try w.writeAll("\n      ],\n");
        try w.print("      \"state_independent_self_loops\": {d},\n      \"transitions\": [\n", .{self_loops});
        std.mem.sort(Trans, trans.items, {}, transLess);
        for (trans.items, 0..) |t, i| {
            try w.print("        {{\"id\": \"{s}.t{d}\", \"from\": \"{s}\", \"event\": \"{s}\", \"to\": \"{s}\", \"fx\": \"{s}\", \"mode\": \"{s}\", \"nondeterministic\": {s}, \"guard\": \"", .{
                @tagName(layout),                                                                        i,                                                 @tagName(t.from), @tagName(t.ev), @tagName(t.to), @tagName(t.fx),
                if (isUserEvent(t.ev)) "input" else if (kindOf(t.ev) == .window) "resize" else "server", if (t.pick or t.witness_pick) "true" else "false",
            });
            try describe(w, t.witness);
            try w.print("\", \"witness\": {{\"root\": \"{s}\", \"path\": ", .{t.root});
            try writePath(w, t.path.items);
            try w.print("}}}}{s}\n", .{if (i + 1 < trans.items.len) "," else ""});
        }
        try w.writeAll("      ],\n      \"tasks\": [\n");
        const ts = tasks(layout);
        for (ts, 0..) |t, i| {
            try w.print("        {{\"name\": \"{s}\", \"keys\": ", .{t.name});
            if (try shortestPath(gpa, t)) |r| {
                try w.print("{d}, \"path\": ", .{r.cost});
                try writePath(w, r.events[0..r.len]);
            } else try w.writeAll("null, \"path\": null");
            try w.print("}}{s}\n", .{if (i + 1 < ts.len) "," else ""});
        }
        try w.print("      ]\n    }}{s}\n", .{if (layout == .focus) "," else ""});
    }
    try w.writeAll("  }\n}\n");
}

/// Anchors on the emulated screen (regexes, English or Chinese UI). `all` must match, `none` must not.
fn screenHint(l: Label) []const u8 {
    return switch (l) {
        .welcome, .welcome_typing => "{\"all\": [\"Ask anything|问点什么|ZBIT\"], \"none\": [\"Approval Required|等待授权\"]}",
        .idle, .idle_typing => "{\"all\": [], \"none\": [\"Approval Required|等待授权\"]}",
        .streaming, .streaming_typing => "{\"all\": [\"Esc|Stop|停止\"], \"none\": []}",
        .slash_popup => "{\"all\": [\"/config|/compact|/help\"], \"none\": []}",
        .slash_arg_popup => "{\"all\": [\"/model |/thinking |/permissions |/theme |/resume \"], \"none\": []}",
        .at_popup => "{\"all\": [\"@\"], \"none\": []}",
        .agents => "{\"all\": [\"Agents|子代理|root\"], \"none\": []}",
        .child_view => "{\"all\": [\"read-only|只读|Child|子会话|Esc\"], \"none\": []}",
        .reconcile, .reconcile_confirm => "{\"all\": [\"unresolved|reconcile|核对\"], \"none\": []}",
        .q_list, .q_other, .q_submit => "{\"all\": [\"Other|其他|Question\"], \"none\": []}",
        .ap_unseen, .ap_list, .ap_note, .ap_submit => "{\"all\": [\"Approval Required|等待授权|Escalation\"], \"none\": []}",
        .review => "{\"all\": [\"Esc Back|Esc 返回\"], \"none\": []}",
        .rewind_turns, .rewind_mode, .rewind_clear, .rewind_scope, .rewind_confirm => "{\"all\": [\"Rewind|回退\"], \"none\": []}",
        .panel_config => "{\"all\": [\"Settings|config|设置\"], \"none\": []}",
        .panel_context => "{\"all\": [\"Context|Usage|上下文\"], \"none\": []}",
        .panel_jobs => "{\"all\": [\"Jobs|后台任务\"], \"none\": []}",
        .panel_status => "{\"all\": [\"Status|运行状态\"], \"none\": []}",
        .panel_help => "{\"all\": [\"Help|Shortcuts|帮助|快捷键\"], \"none\": []}",
        .panel_timeline, .panel_timeline_edit => "{\"all\": [\"Timeline|时间线\"], \"none\": []}",
        .pick_plain, .pick_preview, .pick_models, .pick_providers, .prov_detail, .prov_confirm => "{\"all\": [\"Esc\"], \"none\": []}",
        .setup_choice, .setup_address, .setup_key, .setup_name, .setup_rename, .setup_checking, .setup_failed, .setup_models, .setup_manual, .setup_saving => "{\"all\": [\"/provider|Connect|Provider|连接|服务商\"], \"none\": []}",
        else => "{\"all\": [], \"none\": []}",
    };
}

var json_verified_in_proc = false;

fn assertJsonInSync(gpa: std.mem.Allocator, graphs: *const [test_slices.len]Graph) !void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeJsonFromGraphs(gpa, graphs, &aw.writer);
    const io = std.testing.io;
    const dir = std.Io.Dir.cwd();
    const path = "docs/tui_fsm.json";
    const on_disk = dir.readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024)) catch |err| {
        std.debug.print("cannot read {s}: {}; run `ZBIT_FSM_UPDATE=1 zig build test -Doptimize=Debug` once\n", .{ path, err });
        return error.JsonMissing;
    };
    defer gpa.free(on_disk);
    if (!std.mem.eql(u8, on_disk, aw.written())) {
        std.debug.print("docs/tui_fsm.json is stale; regenerate it with the update test (see docs/TUI_FSM.md)\n", .{});
        return error.JsonStale;
    }
    json_verified_in_proc = true;
}

test "docs/tui_fsm.json is in sync with fsm.zig" {
    if (json_verified_in_proc) return;
    const gpa = std.testing.allocator;
    var graphs: [test_slices.len]Graph = undefined;
    var built: usize = 0;
    defer for (graphs[0..built]) |*g| g.deinit();
    for (test_slices, 0..) |sl, gi| {
        graphs[gi] = try explore(gpa, &test_roots, sl, 2_000_000);
        built = gi + 1;
    }
    try assertJsonInSync(gpa, &graphs);
}

test "update docs/tui_fsm.json (only when ZBIT_FSM_UPDATE=1)" {
    const gpa = std.testing.allocator;
    const flag = std.testing.environ.getPosix("ZBIT_FSM_UPDATE") orelse return;
    if (!std.mem.eql(u8, flag, "1")) return;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeJson(gpa, &aw.writer);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = "docs/tui_fsm.json", .data = aw.written() });
}
