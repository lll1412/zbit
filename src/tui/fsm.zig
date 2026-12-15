//! tui/fsm.zig — abstract TUI state machine (the "model") plus its exhaustive model checker.
//!
//! The model is a *nondeterministic abstraction* of `TuiAppState` + `input.handleKeyPress` +
//! `rpc.handleRpcEvent`: every real step must land in the abstract successor set (see the
//! conformance tests in tests.zig). `docs/TUI_FSM.md` is the human spec, `docs/tui_fsm.json` the
//! machine-readable export; a test keeps both in sync with this file.
//!
//! Structure: `State` (interaction machine, product of orthogonal dims) × `View` (sidebar, size
//! class and fold modes). `step` takes an event in a `State` and returns every possible successor;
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

/// Exactly one base layer is active; it is the highest-priority non-overlay capture layer.
pub const Base = enum(u6) {
    main,
    review, // diff review (review_line != null)
    rewind_turns, // pick a turn
    rewind_mode, // classic: pick conversation / conversation+files
    rewind_clear, // confirm "clear all"
    rewind_scope, // focus: pick scope
    rewind_confirm, // focus: confirm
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
/// other item selected, `sx` a slash word with zero matches, `arg` "/cmd " with an argument picker.
pub const Composer = enum(u3) { empty, ws, text, at, s1, s1o, sx, arg };

pub const QFocus = enum(u2) { none, list, edit };
pub const QAct = enum(u2) { follow, steer, cancel };
pub const Provider = enum(u1) { configured, deferred };

pub const State = packed struct {
    layout: Layout,
    overlay: Overlay = .none,
    base: Base = .main,
    phase: Phase = .welcome,
    composer: Composer = .empty,
    dismissed: bool = false, // popup dismissed (s1/s1o/sx/arg only)
    unk: bool = false, // unknown "/word" awaiting a confirming second Enter
    qf: QFocus = .none,
    qact: QAct = .follow,
    queue: u2 = 0,
    block: bool = false, // transcript block focus (Alt+Up/Down)
    stash: bool = false,
    draft_saved: bool = false, // composer held text when queue editing began
    esc_armed: bool = false, // esc_count == 1
    cc_armed: bool = false, // ctrl_c_armed
    link: bool = true, // always true: a dead backend is not distinguished from a live one (see rpc_eof)
    prov: Provider = .configured,
    typed: bool = false, // connection-wizard text input is non-empty
    otyped: bool = false, // question 'Other' / approval deny-note input is non-empty
    mode: u2 = 0, // connection form mode: 0 first-time, 1 adding, 2 editing from settings, 3 editing from the provider manager
    origin: bool = false, // focus: panel was opened by a typed /command (composer text parked, restored as popup on close)
    direct: bool = false, // focus: picker opened by a /command (Esc closes the whole panel)
    sel: u2 = 0, // rewind list selection (fixture of 4 turns)
    row: u5 = 0, // config panel selected field (ConfigFieldId index); rewind_scope: scope
    asel: u2 = 0, // approval modal selected option
    pnl: bool = false, // setup_* only: the data panel is open underneath
    fromset: bool = false, // setup_choice opened from settings (Esc -> deferred, panel stays)
    preset: u2 = 0, // connection preset (0 = custom endpoint)
    rv_under: bool = false, // review_line stays set underneath a rewind opened from review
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
pub const TurnFold = enum(u2) { auto, all, off };

pub const View = packed struct {
    size: Size = .normal,
    sidebar_hidden: bool,
    details: Detail = .inherit,
    turns: TurnFold = .auto,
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
    ctrl_t,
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
    ch_6,
    // ── paste / window ──
    paste,
    resize_narrow,
    resize_normal,
    resize_wide,
    // ── SSE / RPC ──
    sse_text,
    sse_diff,
    sse_approval,
    sse_question,
    sse_done_ok,
    sse_done_err,
    rpc_error,
    rpc_eof,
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
    cmd_diff,
    cmd_quit,
};

pub const event_count = @typeInfo(Event).@"enum".field_names.len;

pub const Kind = enum { key, paste, window, sse, rpc, composite };

pub fn kindOf(e: Event) Kind {
    return switch (e) {
        .paste => .paste,
        .resize_narrow, .resize_normal, .resize_wide => .window,
        .sse_text, .sse_diff, .sse_approval, .sse_question, .sse_done_ok, .sse_done_err => .sse,
        .rpc_error, .rpc_eof, .rsp_turns, .rsp_preview, .rsp_unconfigured, .rsp_probe_ok, .rsp_probe_fail, .frame => .rpc,
        .cmd_config, .cmd_model, .cmd_provider, .cmd_rewind, .cmd_status, .cmd_diff, .cmd_quit => .composite,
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
    /// Outcome depends on which menu item is highlighted; not a guaranteed path for users.
    pick: bool = false,
};

pub const max_succ = 24;

pub const Out = struct {
    items: [max_succ]Succ = undefined,
    n: u8 = 0,

    pub fn slice(self: *const Out) []const Succ {
        return self.items[0..self.n];
    }
    fn add(self: *Out, succ: Succ) void {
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
fn isPanel(b: Base) bool {
    return @backingInt(b) >= @backingInt(Base.panel_config) and @backingInt(b) <= @backingInt(Base.prov_confirm);
}

fn isNone(b: Base) bool {
    return b == .main;
}

/// Brings a state to canonical form so unreachable-by-construction variants collapse.
fn canon(in: State) State {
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
    }
    if (!isRewind(s.base) and s.base != .pick_providers) s.sel = 0;
    switch (s.base) {
        .main, .review, .rewind_turns, .rewind_mode, .rewind_clear, .rewind_confirm => s.row = 0,
        else => {},
    }
    if (s.composer == .empty) s.browsing = false;
    if (s.overlay == .none) s.otyped = false;
    if (s.overlay != .ap_list and s.overlay != .ap_note) s.asel = 0;
    if (s.overlay != .ap_unseen and s.overlay != .ap_list and s.overlay != .ap_note and s.overlay != .ap_submit) s.apseen = false;
    if (!s.attach) s.aprev = false;
    if (!isSetupInput(s.base) and !isSetup(s.base)) s.typed = false;
    if (!isSetup(s.base)) s.mode = 0;
    if (s.base == .main) {
        s.origin = false;
        s.direct = false;
    }
    if (s.phase == .welcome and s.queue != 0) s.phase = .idle;
    return s;
}

fn isSetupInput(b: Base) bool {
    return switch (b) {
        .setup_name, .setup_rename, .setup_address, .setup_key, .setup_manual, .setup_models => true,
        else => false,
    };
}

fn one(s: State, fx: Fx) Out {
    var o: Out = .{};
    o.add(.{ .s = canon(s), .fx = fx });
    return o;
}

fn ignore(s: State) Out {
    var o: Out = .{};
    o.add(.{ .s = s, .ignored = true });
    return o;
}

/// Every possible successor of `s` under `e`. Never empty.
pub fn step(s: State, e: Event) Out {
    if (s.quit) return ignore(s);
    return switch (kindOf(e)) {
        .key, .paste, .composite => stepInput(s, e),
        .window => blk: {
            var o: Out = .{};
            o.add(.{ .s = s, .view = true });
            break :blk o;
        },
        .sse, .rpc => stepAsync(s, e),
    };
}

// ---- asynchronous events ------------------------------------------------------------------

fn stepAsync(s: State, e: Event) Out {
    var n = s;
    switch (e) {
        .sse_text => {
            // Streaming text only matters while a turn is running; otherwise it is dropped.
            if (!isRunning(s)) return ignore(s);
            return one(s, .none);
        },
        .sse_diff => {
            if (!isRunning(s)) return ignore(s);
            n.diff = true;
            return one(n, .none);
        },
        .sse_approval => {
            if (!isRunning(s) or s.overlay != .none) return ignore(s);
            n.overlay = .ap_unseen;
            n.apseen = false;
            n.otyped = false;
            return one(n, .none);
        },
        .sse_question => {
            if (!isRunning(s) or s.overlay != .none) return ignore(s);
            n.overlay = .q_list;
            n.otyped = false;
            return one(n, .none);
        },
        .sse_done_ok, .sse_done_err => {
            if (!isRunning(s)) return ignore(s);
            n.phase = .idle;
            n.overlay = .none;
            if (e == .sse_done_err) {
                if (s.phase == .running and s.hist) n.retry = true;
                // The paused queue is handed back to the composer (unless a queued item is being edited).
                if (s.queue > 0 and s.qf != .edit) {
                    n.queue = 0;
                    n.qf = .none;
                    n.composer = .text;
                    n.dismissed = false;
                    n.hist = true;
                }
            }
            // A finished turn lets the queue resume unless it was paused by an interrupt or error.
            const paused = e == .sse_done_err or s.phase == .interrupting;
            if (!paused and s.queue > 0 and !(s.layout == .focus and s.qf != .none)) {
                n.queue -= 1;
                n.phase = .running;
                var o: Out = .{};
                o.add(.{ .s = canon(n), .fx = .turn_send });
                return o;
            }
            return one(n, .none);
        },
        .rpc_error => {
            // An error answering an in-flight request.
            switch (s.overlay) {
                .q_submit => n.overlay = .q_list,
                .ap_submit => n.overlay = if (s.apseen) .ap_list else .ap_unseen,
                else => {
                    if (s.attach) {
                        n.attach = false;
                        return one(n, .none);
                    }
                    if (s.base == .setup_saving) {
                        n.base = .setup_failed;
                        return one(n, .none);
                    }
                    if (s.base == .setup_checking) {
                        n.base = .setup_failed;
                        return one(n, .none);
                    }
                    return ignore(s);
                },
            }
            return one(n, .none);
        },
        .rpc_eof => {
            // The backend connection is gone: the turn ends, but the draft stays and the attachment
            // request is never answered. (`[error] backend connection closed` ends the welcome screen.)
            n.phase = .idle;
            n.overlay = .none;
            return one(n, .none);
        },
        .rsp_turns => {
            // Fills the (fixture) turn list; only visible while the rewind panel waits for it.
            if (s.base != .rewind_turns) return ignore(s);
            return one(s, .none);
        },
        .rsp_preview => {
            if (!s.attach) return ignore(s);
            n.attach = false;
            if (!s.aprev) {
                // import response: an image token lands in the composer
                if (s.overlay == .none and s.base == .main and s.qf == .none) n.composer = if (s.composer == .empty or s.composer == .ws) .text else s.composer;
                return one(n, .none);
            }
            if (s.overlay != .none or s.base != .main or s.qf == .list) return one(n, .none);
            n.overlay = .preview;
            return one(n, .none);
        },
        .rsp_unconfigured => {
            if (s.prov == .deferred or isSetup(s.base)) return ignore(s);
            n.prov = .deferred;
            n.base = .setup_choice;
            n.pnl = true;
            return one(n, .none);
        },
        .rsp_probe_ok, .rsp_probe_fail => {
            if (s.base != .setup_checking) return ignore(s);
            if (e == .rsp_probe_ok) {
                n.base = .setup_models;
                return one(n, .none);
            }
            var o: Out = .{};
            n.base = .setup_failed;
            o.add(.{ .s = canon(n) });
            n.base = .setup_manual;
            n.typed = false;
            o.add(.{ .s = canon(n) });
            return o;
        },
        .frame => {
            if (s.overlay != .ap_unseen) return ignore(s);
            n.overlay = .ap_list;
            n.apseen = true;
            return one(n, .none);
        },
        else => unreachable,
    }
}

// ---- keyboard, paste and composite events -------------------------------------------------

fn isPrintable(e: Event) bool {
    return switch (e) {
        .space, .ch_slash, .ch_at, .ch_x, .ch_y, .ch_n, .ch_a, .ch_d, .ch_q, .ch_r, .ch_s, .ch_j, .ch_k, .ch_f, .ch_t, .ch_1, .ch_2, .ch_3, .ch_6 => true,
        else => false,
    };
}

fn closePanel(n: *State) void {
    n.base = .main;
    n.pnl = false;
    n.fromset = false;
    n.direct = false;
    if (n.origin) {
        // the typed /command comes back as a popup word (command_origin restored)
        n.composer = .s1o;
        n.dismissed = false;
        n.origin = false;
    }
}

fn closePanelState(n: *State) void {
    closePanel(n);
}

fn leaveRewind(n: *State) void {
    n.base = if (n.rv_under) .review else .main;
    n.rv_under = false;
}

/// config field indices in the focus-layout settings order (DataPanelState.settings_fields).
const focus_rows = [_]u5{ 3, 4, 0, 5, 6, 7, 8, 9, 16, 17, 18, 15, 11, 10, 12, 13, 14, 19, 20 };
const field_count: u5 = 21;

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
    var s = s0;
    const modal_open = s.overlay != .none or isPanel(s.base) or isRewind(s.base) or s.base == .review or (isSetup(s.base) and s.pnl);
    // handleKeyPress pre-step: leave queue-item editing
    if (s.qf == .edit and !modal_open) {
        s.composer = if (s.draft_saved) .text else .empty;
        s.qf = .list;
        s.cc_armed = false;
        return one(s, .none);
    }
    switch (s.overlay) {
        .q_list, .q_other, .q_submit => if (s.overlay == .q_other and s.otyped) {
            s.otyped = false;
            s.cc_armed = false;
            return one(s, .none);
        },
        .ap_list, .ap_note, .ap_submit, .ap_unseen => if (s.overlay == .ap_note and s.otyped) {
            s.otyped = false;
            s.cc_armed = false;
            return one(s, .none);
        },
        else => {
            if (isSetup(s.base) and isSetupInput(s.base) and s.typed) {
                s.typed = false;
                s.cc_armed = false;
                return one(s, .none);
            }
            if (!modal_open and s.qf != .list and !s.block and s.composer != .empty) {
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
            if (s.composer == .empty or s.composer == .at) s.composer = .text;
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
    var s = s0;
    var o: Out = .{};
    switch (s.overlay) {
        .q_submit, .ap_submit => return ignore(s0),
        .q_list => switch (e) {
            .esc => {
                s.overlay = .q_submit;
                return one(s, .question_cancel);
            },
            .up, .down, .ch_j, .ch_k => return one(s, .none),
            .space => {
                o.add(.{ .s = canon(s) });
                s.overlay = .q_other;
                o.add(.{ .s = canon(s) });
                return o;
            },
            .enter => {
                var t = s;
                t.overlay = .q_submit;
                o.add(.{ .s = canon(t), .fx = .question_answer });
                s.overlay = .q_other;
                o.add(.{ .s = canon(s) });
                return o;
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
                    return one(s, .question_answer);
                }
                s.overlay = .q_list;
                return one(s, .none);
            },
            .backspace => {
                if (s.otyped) {
                    o.add(.{ .s = canon(s) });
                    s.otyped = false;
                    o.add(.{ .s = canon(s) });
                    return o;
                }
                return one(s, .none);
            },
            else => if (isPrintable(e)) {
                s.otyped = true;
                return one(s, .none);
            } else return ignore(s0),
        },
        .ap_unseen => switch (e) {
            .ch_n, .esc => {
                s.overlay = .ap_submit;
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
                return one(s, .approval_deny);
            },
            .backspace => {
                if (s.otyped) {
                    o.add(.{ .s = canon(s) });
                    s.otyped = false;
                    o.add(.{ .s = canon(s) });
                    return o;
                }
                return one(s, .none);
            },
            else => if (isPrintable(e)) {
                s.otyped = true;
                return one(s, .none);
            } else return ignore(s0),
        },
        .ap_list => switch (e) {
            .up => {
                s.asel = if (s.asel == 0) 3 else s.asel - 1;
                return one(s, .none);
            },
            .down => {
                s.asel +%= 1;
                return one(s, .none);
            },
            .ch_k => {
                s.asel = if (s.asel == 0) 3 else s.asel - 1;
                return one(s, .none);
            },
            .ch_j => {
                s.asel +%= 1;
                return one(s, .none);
            },
            .ch_y, .ch_a, .ch_n, .esc => {
                s.overlay = .ap_submit;
                s.asel = 0;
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
                const allow = s.asel < 2;
                s.asel = 0;
                return one(s, if (allow) .approval_allow else .approval_deny);
            },
            else => return ignore(s0),
        },
        else => unreachable,
    }
}

fn rewindKey(s0: State, e: Event) Out {
    var s = s0;
    const focus = s.layout == .focus;
    switch (s.base) {
        .rewind_turns => switch (e) {
            .esc, .ch_q => {
                leaveRewind(&s);
                return one(s, .none);
            },
            .up, .ch_k => {
                s.sel = s.sel -% 1;
                return one(s, .none);
            },
            .down, .ch_j => {
                s.sel +%= 1;
                return one(s, .none);
            },
            .enter => switch (s.sel) {
                // Fixture turns: 0 = has edited files, 1 = restore point 0 (clear all),
                // 2 = plain earlier turn, 3 = latest turn.
                0 => {
                    s.base = if (focus) .rewind_scope else .rewind_mode;
                    s.row = 0;
                    return one(s, .none);
                },
                1 => {
                    s.base = .rewind_clear;
                    return one(s, .none);
                },
                2 => {
                    leaveRewind(&s);
                    return one(s, .session_rewind);
                },
                3 => return one(s, .none),
            },
            else => return ignore(s0),
        },
        .rewind_mode => switch (e) {
            .esc => {
                s.base = .rewind_turns;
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
    var s = s0;
    switch (e) {
        .esc, .ctrl_d => {
            s.base = .main;
            return one(s, .none);
        },
        .up, .down, .left, .right => return one(s, .none),
        .ch_r => {
            if (isRunning(s)) return one(s, .none);
            s.base = .rewind_turns;
            s.rv_under = true;
            return one(s, .session_turns);
        },
        else => return ignore(s0),
    }
}

fn openRewind(n: *State) void {
    n.base = .rewind_turns;
    n.sel = 0;
}

fn requireProvider(n: *State, fromset: bool) bool {
    if (n.prov == .configured) return false;
    n.base = .setup_choice;
    n.pnl = true;
    n.fromset = fromset;
    n.preset = 0;
    n.typed = false;
    n.mode = 0;
    return true;
}

fn setupKey(s0: State, e0: Event) Out {
    var s = s0;
    var o: Out = .{};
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
                    s.base = .main;
                    s.pnl = false;
                    s.prov = .deferred;
                }
            },
            .setup_name => {
                s.prov = .configured;
                s.base = .pick_providers;
            },
            .setup_rename => {
                s.prov = .configured;
                s.base = .prov_detail;
            },
            .setup_address, .setup_key => {
                if (s.base == .setup_key and s.preset == 0) {
                    s.base = .setup_address;
                    s.typed = true; // the address text is kept
                    return one(s, .none);
                }
                switch (s.mode) {
                    0 => s.base = .setup_choice,
                    1 => s.base = .setup_name,
                    2 => s.base = .panel_config,
                    3 => s.base = .prov_detail,
                }
                if (s.mode != 0) s.prov = .configured;
            },
            .setup_failed, .setup_checking, .setup_models, .setup_manual => s.base = .setup_key,
            else => {},
        }
        s.typed = false;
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
                s.base = if (s.preset == 0) .setup_address else .setup_key;
                s.typed = false;
                return one(s, .none);
            },
            else => return ignore(s0),
        },
        .setup_name => if (e == .enter) {
            if (s.typed) {
                o.add(.{ .s = canon(s) }); // invalid / duplicate id keeps the step
                s.base = .setup_address;
                s.typed = false;
                o.add(.{ .s = canon(s) });
                return o;
            }
            return one(s, .none);
        },
        .setup_rename => if (e == .enter) {
            s.base = .setup_saving;
            return one(s, .none);
        },
        .setup_address => if (e == .enter or e == .tab or e == .down) {
            o.add(.{ .s = canon(s) }); // invalid URL keeps the step
            if (s.typed) {
                s.base = .setup_key;
                s.typed = false;
                o.add(.{ .s = canon(s) });
            }
            return o;
        },
        .setup_key => {
            if ((e == .tab or e == .up) and s.preset == 0) {
                s.base = .setup_address;
                s.typed = false;
                return one(s, .none);
            }
            if (e == .enter) {
                o.add(.{ .s = canon(s) }); // "none" key keeps the step
                if (s.preset == 0 or s.typed) {
                    s.base = .setup_checking;
                    o.add(.{ .s = canon(s), .fx = .provider_probe });
                }
                return o;
            }
        },
        .setup_failed => {
            if (e == .enter) {
                s.base = .setup_checking;
                return one(s, .provider_probe);
            }
            if (e == .tab) {
                s.base = if (s.preset == 0) .setup_address else .setup_key;
                return one(s, .none);
            }
            return ignore(s0);
        },
        .setup_models => if (e == .up or e == .down) {
            return one(s, .none);
        } else if (e == .enter) {
            o.add(.{ .s = canon(s) });
            s.base = .setup_checking;
            o.add(.{ .s = canon(s), .fx = .provider_probe });
            return o;
        },
        .setup_manual => if (e == .enter) {
            o.add(.{ .s = canon(s) });
            s.base = .setup_checking;
            o.add(.{ .s = canon(s), .fx = .provider_probe });
            return o;
        },
        else => return ignore(s0),
    }
    if (input) {
        if (e == .backspace) {
            if (s.typed) {
                o.add(.{ .s = canon(s) });
                s.typed = false;
                o.add(.{ .s = canon(s) });
                return o;
            }
            return one(s, .none);
        }
        if (isPrintable(e)) {
            s.typed = true;
            return one(s, .none);
        }
        if (e == .left or e == .right) return one(s, .none);
    }
    return ignore(s0);
}

const RowAct = enum { provider, endpoint_addr, endpoint_key, model, theme, view, toggle };

fn rowAct(row: u5) RowAct {
    return switch (row) {
        0 => .provider,
        1 => .endpoint_addr,
        2 => .endpoint_key,
        3 => .model,
        6 => .theme,
        7 => .view,
        else => .toggle,
    };
}

fn panelKey(s0: State, e: Event) Out {
    var s = s0;
    var o: Out = .{};
    const focus = s.layout == .focus;
    const b = s.base;
    // Pickers and provider management capture their own keys.
    switch (b) {
        .pick_plain, .pick_preview => switch (e) {
            .esc, .ch_q => {
                s.base = .panel_config;
                if (s.direct) closePanelState(&s);
                return one(s, .none);
            },
            .enter => {
                // Enter applies the highlighted option; nothing is sent when it is the current one.
                var t = s;
                t.base = .panel_config;
                if (t.direct) closePanelState(&t);
                o.add(.{ .s = canon(t), .pick = true });
                o.add(.{ .s = canon(t), .fx = .config_set, .pick = true });
                return o;
            },
            .up, .down, .ch_j, .ch_k, .tab, .shift_tab, .left, .right => return one(s, .none),
            else => return ignore(s0),
        },
        .pick_models => switch (e) {
            .esc => {
                s.base = .panel_config;
                if (s.direct) closePanelState(&s);
                return one(s, .none);
            },
            .enter => {
                // Applying a model keeps the picker open until the backend answers.
                o.add(.{ .s = canon(s), .fx = .config_set });
                o.add(.{ .s = canon(s), .pick = true });
                return o;
            },
            .backspace, .ctrl_s, .ctrl_r, .up, .down, .tab, .left, .right => return one(s, .none),
            else => if (isPrintable(e)) return one(s, .none) else return ignore(s0),
        },
        .pick_providers => switch (e) {
            .esc, .ch_q => {
                s.base = .panel_config;
                if (s.direct) closePanelState(&s);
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
                    s.base = .prov_detail;
                }
                return one(s, .none);
            },
            else => return ignore(s0),
        },
        .prov_detail => switch (e) {
            .esc, .ch_q => {
                s.base = .pick_providers;
                return one(s, .none);
            },
            .up, .down, .ch_j, .ch_k, .tab, .shift_tab => return one(s, .none),
            .enter => {
                // edit address / test / rename / enable-disable / remove (asks to confirm)
                o.add(.{ .s = canon(s) });
                var t = s;
                t.base = .setup_address;
                t.pnl = true;
                t.typed = true;
                t.preset = 0;
                t.mode = 3;
                o.add(.{ .s = canon(t) });
                t = s;
                t.base = .setup_rename;
                t.pnl = true;
                t.typed = true;
                t.mode = 3;
                o.add(.{ .s = canon(t) });
                t = s;
                t.base = .prov_confirm;
                o.add(.{ .s = canon(t) });
                return o;
            },
            else => return ignore(s0),
        },
        .prov_confirm => switch (e) {
            .esc, .ch_q => {
                s.base = .prov_detail;
                return one(s, .none);
            },
            .up, .down, .ch_j, .ch_k, .tab, .shift_tab => {
                s.base = .prov_detail;
                return one(s, .none);
            },
            .enter => {
                s.base = .prov_detail;
                return one(s, .none);
            },
            else => return ignore(s0),
        },
        .panel_timeline_edit => switch (e) {
            .esc => {
                s.base = .panel_config;
                return one(s, .none);
            },
            .ch_q => {
                closePanel(&s);
                return one(s, .none);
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
        s.row = 0;
        return one(s, .none);
    }
    if (e == .ch_1 or e == .ch_2 or e == .ch_3 or e == .ch_6) {
        if (focus and e != .ch_6) return one(s, .none);
        s.base = switch (e) {
            .ch_1 => .panel_config,
            .ch_2 => .panel_context,
            .ch_3 => .panel_jobs,
            else => .panel_timeline,
        };
        if (s.base == .panel_config) s.row = if (focus) 3 else s.row;
        return one(s, if (false) .none else .none);
    }
    switch (b) {
        .panel_config => switch (e) {
            .ch_r => {
                if (requireProvider(&s, true)) return one(s, .none);
                return one(s, .none);
            },
            .ch_a => if (focus) {
                s.row = 6;
                return one(s, .none);
            },
            .ch_t => if (focus) {
                s.base = .panel_timeline_edit;
                s.row = 7;
                return one(s, .none);
            },
            .up, .ch_k => {
                s.row = nextRow(s.layout, s.row, true);
                return one(s, .none);
            },
            .down, .ch_j => {
                s.row = nextRow(s.layout, s.row, false);
                return one(s, .none);
            },
            .left, .right => return one(s, if (rowAct(s.row) == .toggle or (focus and rowAct(s.row) == .model)) .config_set else .none),
            .enter => {
                const act = rowAct(s.row);
                if (focus) {
                    if ((act == .provider or act == .endpoint_addr or act == .endpoint_key or act == .model or s.row == 4) and requireProvider(&s, true)) return one(s, .none);
                    switch (act) {
                        .provider => s.base = .pick_providers,
                        .view => s.base = .panel_timeline_edit,
                        .endpoint_addr => {
                            s.base = .setup_address;
                            s.pnl = true;
                            s.typed = true;
                            s.mode = 2;
                            s.preset = 0;
                        },
                        .endpoint_key => {
                            s.base = .setup_key;
                            s.pnl = true;
                            s.typed = false;
                            s.mode = 2;
                            s.preset = 0;
                        },
                        .model => s.base = .pick_models,
                        .theme => s.base = .pick_preview,
                        .toggle => s.base = .pick_preview,
                    }
                    return one(s, .none);
                }
                if ((act == .provider or act == .endpoint_addr or act == .endpoint_key or act == .model or s.row == 4) and requireProvider(&s, true)) return one(s, .none);
                switch (act) {
                    .endpoint_addr => {
                        s.base = .setup_address;
                        s.pnl = true;
                        s.typed = true;
                        s.mode = 2;
                        s.preset = 0;
                    },
                    .endpoint_key => {
                        s.base = .setup_key;
                        s.pnl = true;
                        s.typed = false;
                        s.mode = 2;
                        s.preset = 0;
                    },
                    .theme, .view => s.base = .pick_preview,
                    .model, .provider => {
                        o.add(.{ .s = canon(s) }); // empty list: only a notice
                        s.base = .pick_plain;
                        o.add(.{ .s = canon(s) });
                        return o;
                    },
                    .toggle => return one(s, .config_set),
                }
                return one(s, .none);
            },
            else => return ignore(s0),
        },
        else => {},
    }
    // read-only tabs and the rest of the tabs: scrolling / refresh only
    switch (e) {
        .up, .down, .ch_j, .ch_k, .ch_r, .left, .right, .page_up, .page_down => return one(s, .none),
        else => return ignore(s0),
    }
}

fn mainKey(s0: State, e: Event) Out {
    var s = s0;
    var o: Out = .{};
    const focus = s.layout == .focus;
    const running = isRunning(s);

    // Image request cancel (handleKeyPress): Esc while an attachment request is in flight.
    // (handled by the caller before the chain)

    // focus layout, panel closed: review, queue list capture
    if (focus) {
        if (s.qf == .none and e == .ctrl_d) {
            if (s.diff) {
                s.base = .review;
                return one(s, .none);
            }
            return one(s, .none);
        }
        if (s.qf == .edit) {
            switch (e) {
                .esc => {
                    s.composer = if (s.draft_saved) .text else .empty;
                    s.qf = .list;
                    return one(s, .none);
                },
                .enter => {
                    if (s.composer == .empty) return one(s, .none);
                    s.composer = if (s.draft_saved) .text else .empty;
                    s.qf = .list;
                    return one(s, .none);
                },
                .alt_enter, .up, .down => return ignore(s0),
                else => {},
            }
            // everything else is edited like the normal composer
            return composerKey(s, e, true);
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
                    if (!running) return one(s, .none);
                    s.queue -= 1;
                    s.qact = .follow;
                    return one(s, .turn_inject);
                },
                .enter => {
                    if (s.qact == .cancel) {
                        s.queue -= 1;
                        s.qact = .follow;
                        return one(s, .none);
                    }
                    if (s.qact == .steer) {
                        if (!running) return one(s, .none);
                        s.queue -= 1;
                        s.qact = .follow;
                        return one(s, .turn_inject);
                    }
                    s.draft_saved = s.composer != .empty;
                    s.composer = .text;
                    s.qf = .edit;
                    return one(s, .none);
                },
                .up, .down => {
                    s.qact = .follow;
                    return one(s, .none);
                },
                else => {
                    // Every other key (even Ctrl+P / Ctrl+B) is swallowed after resetting the action.
                    s.qact = .follow;
                    if (e == .ctrl_l or e == .ctrl_p) {}
                    return one(s, .none);
                },
            }
        }
    }

    // Ctrl+P: open / close the data panel (above everything below it).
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
            } else if (!has_text) {
                s.stash = false;
                s.composer = .text;
            } else {
                s.composer = .text;
            }
            s.dismissed = false;
            return one(s, .none);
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
            // Preview only exists when an image is under the cursor / in the transcript.
            o.add(.{ .s = canon(s) });
            s.attach = true;
            s.aprev = true;
            o.add(.{ .s = canon(s), .fx = .attachment, .pick = true });
            return o;
        }
        s.attach = true;
        s.aprev = false;
        return one(s, .attachment);
    }
    if (e == .ctrl_g or e == .ctrl_y) return one(s, .none);
    if (e == .ctrl_t) {
        var r = one(s, .none);
        r.items[0].view = true;
        return r;
    }
    if (e == .shift_tab or e == .alt_e) return one(s, .config_set);

    // popups (only while the queue list is not focused)
    if (s.qf == .none and !s.dismissed) {
        switch (s.composer) {
            .s1, .s1o => switch (e) {
                .up, .down => {
                    o.add(.{ .s = canon(blk: {
                        var t = s;
                        t.composer = .s1o;
                        break :blk t;
                    }) });
                    if (s.composer == .s1o) {
                        var t = s;
                        t.composer = .s1;
                        o.add(.{ .s = canon(t) });
                    }
                    return o;
                },
                .esc => {
                    if (focus) s.composer = .empty else s.dismissed = true;
                    return one(s, .none);
                },
                .tab => {
                    // Completes the highlighted command: "/name" (popup stays), "/name " (arguments) or text.
                    var t = s;
                    t.composer = .s1o;
                    o.add(.{ .s = canon(t), .pick = true });
                    t.composer = .text;
                    o.add(.{ .s = canon(t), .pick = true });
                    t.composer = .arg;
                    t.dismissed = false;
                    o.add(.{ .s = canon(t), .pick = true });
                    return o;
                },
                .enter => {
                    // Runs the highlighted command. Which one depends on the highlight, so every outcome is `pick`.
                    var t = s;
                    t.composer = .empty;
                    o.add(.{ .s = canon(t), .pick = true });
                    inline for (.{ Base.panel_config, Base.panel_status, Base.panel_context, Base.panel_jobs, Base.panel_help, Base.panel_timeline }) |pb| {
                        var u = t;
                        u.base = pb;
                        u.row = if (focus and pb == .panel_config) 3 else 0;
                        u.origin = focus;
                        o.add(.{ .s = canon(u), .pick = true });
                    }
                    if (focus) {
                        inline for (.{ Base.pick_models, Base.pick_providers, Base.pick_preview, Base.panel_timeline_edit }) |pb| {
                            var u = t;
                            u.base = pb;
                            u.row = switch (pb) {
                                .pick_models => 3,
                                .pick_preview => 6,
                                .panel_timeline_edit => 7,
                                else => 0,
                            };
                            u.origin = true;
                            u.direct = true;
                            o.add(.{ .s = canon(u), .pick = true });
                        }
                    }
                    var u = s; // model / thinking / permissions / theme / resume: argument picker
                    u.composer = .arg;
                    u.dismissed = false;
                    o.add(.{ .s = canon(u), .pick = true });
                    u = t; // /new: a fresh welcome screen, interrupting a running turn
                    u.phase = .welcome;
                    u.queue = 0;
                    u.diff = false;
                    u.retry = false;
                    o.add(.{ .s = canon(u), .fx = if (running) .interrupt else .none, .pick = true });
                    t.base = .rewind_turns;
                    if (!running) o.add(.{ .s = canon(t), .fx = .session_turns, .pick = true });
                    if (s.diff and focus) {
                        t.base = .review;
                        o.add(.{ .s = canon(t), .pick = true });
                    }
                    var q = s;
                    q.composer = .empty;
                    q.quit = true;
                    o.add(.{ .s = canon(q), .fx = .quit, .pick = true });
                    if (s.prov == .deferred) {
                        q = s;
                        q.composer = .empty;
                        _ = requireProvider(&q, false);
                        o.add(.{ .s = canon(q), .pick = true });
                    }
                    return o;
                },
                else => {},
            },
            .sx => switch (e) {
                .esc => {
                    if (focus) s.composer = .empty else s.dismissed = true;
                    return one(s, .none);
                },
                .enter => {
                    // Unknown "/word": the first Enter only arms a confirmation.
                    if (!s.unk) {
                        s.unk = true;
                        s.dismissed = true;
                        return one(s, .none);
                    }
                    return submit(s);
                },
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
                    s.composer = .empty;
                    return one(s, .config_set);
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

    // classic layout: the queue list is handled after the popups
    if (!focus and s.qf != .none) {
        switch (e) {
            .esc => {
                s.qf = .none;
                return one(s, .none);
            },
            .up, .down, .tab => return one(s, .none),
            .ch_s => {
                if (running) {
                    s.queue -= 1;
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
                o.add(.{ .s = canon(t) });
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
        if (s.phase != .welcome) s.block = true;
        return one(s, .none);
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
                o.add(.{ .s = canon(s) });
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
                if (s.composer == .empty) s.composer = .text;
            }
            return one(s, .interrupt);
        }
        if (s.esc_armed) {
            s.esc_armed = false;
            if (s.composer != .empty) {
                s.composer = .empty;
                return one(s, .none);
            }
            openRewind(&s);
            return one(s, .session_turns);
        }
        s.esc_armed = true;
        return one(s, .none);
    }
    s.esc_armed = false;
    return composerKey(s, e, false);
}

fn submit(s0: State) Out {
    var s = s0;
    if (requireProvider(&s, false)) return one(s, .none);
    if (s.attach and !s.aprev) return one(s, .none); // "Importing image, try again shortly"
    if (isRunning(s)) {
        var o: Out = .{};
        s.composer = .empty;
        if (s.queue < 2) s.queue += 1;
        o.add(.{ .s = canon(s) });
        return o;
    }
    s.composer = .empty;
    s.hist = true;
    s.phase = .running;
    s.retry = false;
    s.esc_armed = false;
    return one(s, .turn_send);
}

fn typed(s0: State, e: Event) Out {
    var s = s0;
    s.browsing = false;
    s.dismissed = false;
    s.unk = false;
    switch (s.composer) {
        .empty => s.composer = if (e == .ch_slash) .s1 else if (e == .ch_at and s.layout == .focus) .at else if (e == .space) .ws else .text,
        .ws => s.composer = if (e == .space) .ws else .text,
        .text => if (e == .ch_at and s.layout == .focus) {
            s.composer = .at;
        },
        .at => if (e == .space) {
            s.composer = .text;
        },
        .s1, .s1o => s.composer = if (e == .ch_slash) (if (s.layout == .focus) .text else .s1) else if (e == .space) .text else if (e == .ch_at) (if (s.layout == .focus) .at else .sx) else .sx,
        .sx => if (e == .space or (e == .ch_slash and s.layout == .focus)) {
            s.composer = .text;
        },
        .arg => {},
    }
    return one(s, .none);
}

fn composerKey(s0: State, e: Event, in_edit: bool) Out {
    var s = s0;
    var o: Out = .{};
    _ = in_edit;
    switch (e) {
        .backspace => {
            s.dismissed = false;
            s.unk = false;
            s.browsing = false;
            switch (s.composer) {
                .empty => {},
                .text, .at, .ws => {
                    o.add(.{ .s = canon(s) });
                    var t = s;
                    t.composer = .empty;
                    o.add(.{ .s = canon(t) });
                    if (s.composer != .ws) {
                        t.composer = .ws;
                        o.add(.{ .s = canon(t) });
                    }
                    return o;
                },
                .s1, .s1o => s.composer = .empty,
                .sx => {
                    o.add(.{ .s = canon(s) });
                    s.composer = .s1;
                    o.add(.{ .s = canon(s) });
                    return o;
                },
                .arg => s.composer = .s1o,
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
            return one(s, .none);
        },
        .page_up, .page_down => return one(s, .none),
        .up => {
            if (s.hist and (s.composer == .empty or s.browsing)) {
                s.composer = .text;
                s.browsing = true;
                s.dismissed = true;
            }
            return one(s, .none);
        },
        .down => {
            if (s.browsing) {
                o.add(.{ .s = canon(s) });
                s.composer = .empty;
                s.browsing = false;
                o.add(.{ .s = canon(s) });
                return o;
            }
            return one(s, .none);
        },
        .enter => {
            switch (s.composer) {
                .empty, .ws => return one(s, .none),
                .text, .at, .sx => {
                    var r = submit(s);
                    if (s.composer == .text) {
                        var t = s;
                        t.composer = .empty;
                        r.add(.{ .s = canon(t) }); // the text was a completed slash command
                    }
                    return r;
                },
                .s1, .s1o, .arg => return submit(s),
            }
        },
        .alt_enter => {
            if (isRunning(s) and s.composer != .empty and s.composer != .ws) {
                s.composer = .empty;
                s.hist = true;
                return one(s, .turn_inject);
            }
            if (s.composer == .empty or s.composer == .ws) {
                s.composer = .ws;
            } else if (s.composer == .s1 or s.composer == .s1o or s.composer == .sx) {
                s.composer = .sx;
            } else s.composer = .text;
            return one(s, .none);
        },

        .cmd_config, .cmd_model, .cmd_provider, .cmd_rewind, .cmd_status, .cmd_diff, .cmd_quit => {
            if (s.composer != .empty or s.qf != .none or s.block) return ignore(s0);
            const focus = s.layout == .focus;
            switch (e) {
                .cmd_config => {
                    s.base = .panel_config;
                    s.row = if (focus) 3 else 0;
                    s.origin = focus;
                    return one(s, .none);
                },
                .cmd_status => {
                    s.base = .panel_status;
                    s.origin = focus;
                    return one(s, .none);
                },
                .cmd_diff => {
                    if (!focus) {
                        // classic has no /diff: an unknown "/word" arms its confirmation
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
                        s.origin = true;
                        s.direct = true;
                        return one(s, .none);
                    }
                    if (e == .cmd_model) {
                        // classic completes "/model " and shows the argument picker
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
                    openRewind(&s);
                    return one(s, .session_turns);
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

/// Bracketed paste does not travel the key path: it never disarms Esc / Ctrl+C, and it is inserted
/// wherever text goes (connection-wizard inputs, or the composer even under a review / rewind layer).
fn pasteStep(s0: State) Out {
    var s = s0;
    if (s.overlay != .none) return ignore(s0);
    if (isSetup(s.base)) {
        if (isSetupInput(s.base)) {
            s.typed = true;
            return one(s, .none);
        }
        return ignore(s0);
    }
    if (s.qf == .edit or s.qf == .none) {
        switch (s.composer) {
            .empty, .ws, .at, .text, .sx, .s1, .s1o => s.composer = .text,
            .arg => {},
        }
        s.dismissed = false;
        s.browsing = false;
    } else return ignore(s0);
    return one(s, .none);
}

fn stepInput(s0: State, e: Event) Out {
    var s = s0;
    if (e == .paste) return pasteStep(s);
    // paste and composite commands only act in the composer
    if (s.overlay == .preview) {
        if (e == .esc or e == .alt_i or e == .ch_q) {
            s.overlay = .none;
            return one(s, .none);
        }
        return ignore(s0);
    }
    if (s.attach and e == .esc) {
        s.attach = false;
        return one(s, .none);
    }
    if (e == .ctrl_c) return ctrlC(s);
    s.cc_armed = false;
    if (s.overlay != .none) return overlayKey(s, e);
    if (kindOf(e) == .composite and (s.base != .main or s.composer != .empty or s.qf != .none or s.block)) return ignore(s0);
    if (s.base == .main) return mainKey(s, e);
    if (isRewind(s.base)) return rewindKey(s, e);
    if (s.base == .review) return reviewKey(s, e);
    if (e == .ctrl_p) {
        if (isSetup(s.base) and !s.pnl) {
            s.pnl = true;
            return one(s, .none);
        }
        if (isSetup(s.base)) s.base = .main;
        closePanel(&s);
        return one(s, .none);
    }
    if (e == .ctrl_l) return one(s, .none);
    if (isSetup(s.base)) return setupKey(s, e);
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

/// Reachable-state graph discovered by BFS. `parent`/`via` give a shortest event path from a root.
pub const Graph = struct {
    gpa: std.mem.Allocator,
    states: std.ArrayList(State) = .empty,
    parent: std.ArrayList(u32) = .empty,
    via: std.ArrayList(Event) = .empty,
    index: std.AutoHashMapUnmanaged(StateKey, u32) = .empty,
    transitions: u64 = 0,
    ignored: u64 = 0,

    pub fn deinit(self: *Graph) void {
        self.states.deinit(self.gpa);
        self.parent.deinit(self.gpa);
        self.via.deinit(self.gpa);
        self.index.deinit(self.gpa);
    }

    fn visit(self: *Graph, s: State, parent: u32, via: Event) !bool {
        const gop = try self.index.getOrPut(self.gpa, keyOf(s));
        if (gop.found_existing) return false;
        gop.value_ptr.* = @intCast(self.states.items.len);
        try self.states.append(self.gpa, s);
        try self.parent.append(self.gpa, parent);
        try self.via.append(self.gpa, via);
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

/// Cone-of-influence slice. The full product of all dimensions (hundreds of millions of states) is
/// far too large to enumerate, so every exhaustive run fixes the dimensions it does not need:
///  * `main`: base == main, full composer / queue / focus context.
///  * `bases`: every non-overlay base, entered from a quiet main context (empty composer, no queue).
///  * `overlays`: every overlay (approval, question, preview) over a main base.
/// Independence between the slices is enforced by the freeze-lemma tests (overlays and modal bases
/// never read or change the main context except through the documented shared variables).
pub const Slice = struct {
    kind: enum { main, bases, overlays, any } = .main,
    /// Auxiliary flags that may vary (bit set = free): see `Aux`.
    aux: u16 = 0,

    pub const Aux = struct {
        pub const stash: u16 = 1;
        pub const retry: u16 = 2;
        pub const diff: u16 = 4;
        pub const attach: u16 = 8;
        pub const link: u16 = 16;
        pub const esc: u16 = 32;
        pub const cc: u16 = 64;
        pub const block: u16 = 128;
        pub const rv: u16 = 256;
        pub const hist: u16 = 512;
        pub const browse: u16 = 1024;
        pub const all: u16 = 2047;
    };

    fn quiet(s: State) bool {
        return s.composer == .empty and s.queue == 0 and s.qf == .none and !s.block and !s.stash;
    }

    pub fn admits(self: Slice, s: State) bool {
        switch (self.kind) {
            .main => if (s.overlay != .none or s.base != .main) return false,
            .bases => if (s.overlay != .none or !(quiet(s) or false)) return false,
            .any => {},
            .overlays => if (s.base != .main or s.qf != .none or s.block or s.stash or (s.composer != .empty and s.composer != .text)) return false,
        }
        if (self.aux & Aux.stash == 0 and s.stash) return false;
        if (self.aux & Aux.retry == 0 and s.retry) return false;
        if (self.aux & Aux.diff == 0 and s.diff) return false;
        if (self.aux & Aux.attach == 0 and s.attach) return false;
        if (self.aux & Aux.link == 0 and !s.link) return false;
        if (self.aux & Aux.esc == 0 and s.esc_armed) return false;
        if (self.aux & Aux.cc == 0 and s.cc_armed) return false;
        if (self.aux & Aux.block == 0 and s.block) return false;
        if (self.aux & Aux.rv == 0 and s.rv_under) return false;
        if (self.aux & Aux.hist == 0 and s.hist) return false;
        if (self.aux & Aux.browse == 0 and s.browsing) return false;
        return true;
    }
};

/// BFS over the abstract machine from `roots`, restricted to `slice`. `max_states` bounds runaway models.
pub fn explore(gpa: std.mem.Allocator, roots: []const State, slice: Slice, max_states: usize) !Graph {
    var g: Graph = .{ .gpa = gpa };
    errdefer g.deinit();
    for (roots) |r| _ = try g.visit(r, std.math.maxInt(u32), .esc);
    var head: usize = 0;
    while (head < g.states.items.len) : (head += 1) {
        const s = g.states.items[head];
        for (std.enums.values(Event)) |e| {
            const out = step(s, e);
            for (out.slice()) |succ| {
                if (!slice.admits(succ.s)) continue;
                g.transitions += 1;
                if (succ.ignored) g.ignored += 1;
                _ = try g.visit(succ.s, @intCast(head), e);
                if (g.states.items.len > max_states) {
                    dump(&g);
                    return error.StateSpaceTooLarge;
                }
            }
        }
    }
    return g;
}

fn dump(g: *const Graph) void {
    const ti = @typeInfo(State).@"struct";
    inline for (ti.field_names, ti.field_types) |fname, ftype| {
        var counts: [64]u32 = @splat(0);
        for (g.states.items) |st| {
            const v = @field(st, fname);
            const idx: usize = switch (@typeInfo(ftype)) {
                .@"enum" => @backingInt(v),
                .bool => @intFromBool(v),
                else => @intCast(v),
            };
            counts[idx] += 1;
        }
        std.debug.print("{s}:", .{fname});
        for (counts, 0..) |c, i| if (c > 0) std.debug.print(" {d}={d}", .{ i, c });
        std.debug.print("\n", .{});
    }
}

// ════════════════ § 4 interaction metrics ════════════════

/// Number of physical key presses a user needs for `e` (composite commands type their name).
pub fn keyCost(e: Event) u8 {
    return switch (e) {
        .cmd_config => 8, // "/config" + Enter
        .cmd_model => 7,
        .cmd_provider => 10,
        .cmd_rewind => 8,
        .cmd_status => 8,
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
    const Node = struct { s: State, cost: u32, parent: u32, via: Event, fx: Fx };
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(gpa);
    const NodeKey = @Int(.unsigned, @bitSizeOf(State) + 8);
    var best: std.AutoHashMapUnmanaged(NodeKey, u32) = .empty;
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

const test_slices = [_]Slice{
    .{ .kind = .main, .aux = Slice.Aux.all },
    .{ .kind = .bases, .aux = Slice.Aux.diff | Slice.Aux.rv | Slice.Aux.hist },
    .{ .kind = .overlays, .aux = Slice.Aux.all },
};

fn exploreSlice(gpa: std.mem.Allocator, layout_roots: bool, sl: Slice) !Graph {
    _ = layout_roots;
    return explore(gpa, &test_roots, sl, 2_000_000);
}

const test_roots = [_]State{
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
    return s.base == .main and s.overlay == .none and s.qf == .none and !s.block and s.composer == .empty;
}

fn isExitEvent(e: Event) bool {
    return e == .esc or e == .ctrl_c or kindOf(e) == .sse or kindOf(e) == .rpc;
}

test "explore: sizes of the exhaustive slices" {
    const gpa = std.testing.allocator;
    for (test_slices) |sl| {
        var g = try exploreSlice(gpa, true, sl);
        defer g.deinit();
        std.debug.print("slice {s}: {d} states, {d} transitions ({d} explicit ignores)\n", .{ @tagName(sl.kind), g.states.items.len, g.transitions, g.ignored });
        try std.testing.expect(g.states.items.len > 100);
    }
}

test "every enum value of every dimension is reachable" {
    const gpa = std.testing.allocator;
    var seen_base: [64]bool = @splat(false);
    var seen_overlay: [16]bool = @splat(false);
    var seen_phase: [4]bool = @splat(false);
    var seen_composer: [8]bool = @splat(false);
    var seen_qf: [4]bool = @splat(false);
    var seen_qact: [4]bool = @splat(false);
    var seen_event: [256]bool = @splat(false); // event produced a non-ignored successor somewhere
    for (test_slices) |sl| {
        var g = try exploreSlice(gpa, true, sl);
        defer g.deinit();
        for (g.states.items) |s| {
            seen_base[@backingInt(s.base)] = true;
            seen_overlay[@backingInt(s.overlay)] = true;
            seen_phase[@backingInt(s.phase)] = true;
            seen_composer[@backingInt(s.composer)] = true;
            seen_qf[@backingInt(s.qf)] = true;
            seen_qact[@backingInt(s.qact)] = true;
            for (std.enums.values(Event)) |e| {
                for (step(s, e).slice()) |succ| {
                    if (!succ.ignored) seen_event[@backingInt(e)] = true;
                }
            }
        }
    }
    inline for (.{
        .{ "base", Base, &seen_base },
        .{ "overlay", Overlay, &seen_overlay },
        .{ "phase", Phase, &seen_phase },
        .{ "composer", Composer, &seen_composer },
        .{ "qf", QFocus, &seen_qf },
        .{ "qact", QAct, &seen_qact },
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
}

test "totality: every event is explicitly handled in every reachable state" {
    const gpa = std.testing.allocator;
    var ignores: [event_count]u64 = @splat(0);
    var total: u64 = 0;
    for (test_slices) |sl| {
        var g = try exploreSlice(gpa, true, sl);
        defer g.deinit();
        for (g.states.items) |s| {
            for (std.enums.values(Event)) |e| {
                const out = step(s, e);
                try std.testing.expect(out.n >= 1 and out.n <= max_succ);
                for (out.slice()) |succ| {
                    total += 1;
                    if (succ.ignored) {
                        ignores[@backingInt(e)] += 1;
                        // An ignore changes nothing except the "armed" prefixes that any other key disarms.
                        var a = succ.s;
                        a.cc_armed = s.cc_armed;
                        a.esc_armed = s.esc_armed;
                        try std.testing.expect(keyOf(a) == keyOf(s));
                    }
                }
            }
        }
    }
    var n_ignored: u64 = 0;
    for (ignores) |c| n_ignored += c;
    std.debug.print("handled transitions: {d}, explicit ignores: {d}\n", .{ total - n_ignored, n_ignored });
}

test "no deadlock and no trap: Esc / Ctrl+C / environment events always lead back home or out" {
    const gpa = std.testing.allocator;
    for (test_slices) |sl| {
        var g = try exploreSlice(gpa, true, sl);
        defer g.deinit();
        const n = g.states.items.len;
        const home = try gpa.alloc(bool, n);
        defer gpa.free(home);
        for (g.states.items, 0..) |s, i| home[i] = homeState(s) or s.quit;
        // 1. every non-terminal state has at least one non-ignored exit
        for (g.states.items) |s| {
            if (s.quit) continue;
            var exits = false;
            for (std.enums.values(Event)) |e| {
                for (step(s, e).slice()) |succ| {
                    if (!succ.ignored and keyOf(succ.s) != keyOf(s)) exits = true;
                }
            }
            if (!exits) {
                std.debug.print("DEADLOCK: {any}\n", .{s});
                return error.Deadlock;
            }
        }
        // 2. backward fixpoint: only Esc / Ctrl+C / async events used
        var changed = true;
        while (changed) {
            changed = false;
            for (g.states.items, 0..) |s, i| {
                if (home[i]) continue;
                for (std.enums.values(Event)) |e| {
                    if (!isExitEvent(e)) continue;
                    for (step(s, e).slice()) |succ| {
                        // A successor outside this slice that is a plain main state is covered by the
                        // `main` slice (where every state is proven to reach home).
                        const ok = if (g.index.get(keyOf(succ.s))) |j| home[j] else succ.s.base == .main and succ.s.overlay == .none;
                        if (ok) {
                            home[i] = true;
                            changed = true;
                        }
                    }
                    if (home[i]) break;
                }
            }
        }
        var trapped: usize = 0;
        for (g.states.items, 0..) |s, i| {
            if (!home[i]) {
                if (trapped < 5) std.debug.print("TRAP {s}: {any}\n", .{ @tagName(sl.kind), s });
                trapped += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 0), trapped);
    }
}

test "resize never changes logical state" {
    const gpa = std.testing.allocator;
    for (test_slices) |sl| {
        var g = try exploreSlice(gpa, true, sl);
        defer g.deinit();
        for (g.states.items) |s| {
            if (s.quit) continue;
            for ([_]Event{ .resize_narrow, .resize_normal, .resize_wide }) |e| {
                const out = step(s, e);
                try std.testing.expectEqual(@as(u8, 1), out.n);
                try std.testing.expect(keyOf(out.items[0].s) == keyOf(s));
                try std.testing.expect(out.items[0].view);
            }
        }
    }
    // the view component changes only its size class
    for ([_]Layout{ .classic, .focus }) |l| {
        var v = initialView(l);
        const before = v;
        v = viewStep(v, .resize_wide, l);
        try std.testing.expect(v.size == .wide);
        v.size = before.size;
        try std.testing.expectEqual(before, v);
    }
}

test "cancel during streaming always returns to idle" {
    const gpa = std.testing.allocator;
    for (test_slices) |sl| {
        var g = try exploreSlice(gpa, true, sl);
        defer g.deinit();
        for (g.states.items) |s| {
            if (!isRunning(s) or s.quit) continue;
            // (1) at most three Ctrl+C presses interrupt the turn (the first ones may clear input)
            var cur = [_]State{s};
            var presses: u8 = 0;
            while (cur[0].phase == .running and presses < 5) : (presses += 1) {
                // the image preview swallows Ctrl+C, so it is closed with Esc first
                const out = step(cur[0], if (cur[0].overlay == .preview) .esc else .ctrl_c);
                cur[0] = out.items[0].s;
                if (cur[0].quit) break;
            }
            if (!cur[0].quit and cur[0].phase != .interrupting) {
                std.debug.print("CANCEL FAILS: {any}\n", .{s});
                return error.CancelFails;
            }
            // (2) after the interrupt, the backend's `done` (or a disconnect) lands in idle
            if (!cur[0].quit) {
                for ([_]Event{ .sse_done_ok, .sse_done_err, .rpc_eof }) |e| {
                    const out = step(cur[0], e);
                    for (out.slice()) |succ| {
                        try std.testing.expect(succ.s.phase == .idle or succ.s.phase == .welcome);
                        try std.testing.expect(succ.s.overlay == .none);
                    }
                }
            }
        }
    }
}

test "overlay and modal base freeze the main context" {
    const gpa = std.testing.allocator;
    for (test_slices) |sl| {
        var g = try exploreSlice(gpa, true, sl);
        defer g.deinit();
        for (g.states.items) |s| {
            const captured = s.overlay != .none or s.base != .main;
            if (!captured) continue;
            for (std.enums.values(Event)) |e| {
                if (!isUserEvent(e) or e == .ctrl_c or e == .paste) continue; // paste is inserted under any layer
                for (step(s, e).slice()) |succ| {
                    const n = succ.s;
                    // Ctrl+P / Esc may close the layer; nothing may touch the composer or queue.
                    if (n.composer != s.composer or n.queue != s.queue or n.qf != s.qf or n.stash != s.stash or n.block != s.block) {
                        if (s.overlay == .none and s.base == .setup_choice) continue; // requireProvider keeps composer
                        if (s.origin) continue; // closing a /command panel restores the parked command text
                        std.debug.print("LEAK {s} in {s}/{s}: composer {s}->{s}\n", .{ @tagName(e), @tagName(s.overlay), @tagName(s.base), @tagName(s.composer), @tagName(n.composer) });
                        return error.ContextLeak;
                    }
                }
            }
        }
    }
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
    return s.base == .pick_models or s.base == .pick_plain;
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
    return fx == .config_set and s.base == .panel_config;
}
fn goalEditQueue(s: State, _: Fx) bool {
    return s.qf == .edit or (s.queue == 0 and s.composer == .text and s.phase == .running);
}
fn goalStatus(s: State, _: Fx) bool {
    return s.base == .panel_status;
}

fn with(s: State, comptime f: anytype) State {
    var t = s;
    f(&t);
    return t;
}

fn idleSession(l: Layout) State {
    var s = initial(l);
    s.phase = .idle;
    s.hist = true; // a prompt was sent before
    return s;
}

fn runningSession(l: Layout) State {
    var s = idleSession(l);
    s.phase = .running;
    return s;
}

/// A session whose prompt history is empty, so `Up` cannot recall text: the start of "type a new message" tasks.
fn fresh(s: State) State {
    var t = s;
    t.hist = false;
    return t;
}

pub fn tasks(l: Layout) [17]Task {
    const m: Slice = .{ .kind = .any, .aux = Slice.Aux.all };
    const b = m;
    const o = m;
    const typed_draft = with(fresh(idleSession(l)), struct {
        fn f(t: *State) void {
            t.composer = .text;
        }
    }.f);
    const approval = with(fresh(runningSession(l)), struct {
        fn f(t: *State) void {
            t.overlay = .ap_list;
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
    return .{
        .{ .name = "send a message", .layout = l, .start = initial(l), .slice = m, .goal = goalRunning },
        .{ .name = "interrupt a running turn", .layout = l, .start = fresh(runningSession(l)), .slice = m, .goal = goalInterrupting },
        .{ .name = "open settings", .layout = l, .start = fresh(idleSession(l)), .slice = b, .goal = goalSettings },
        .{ .name = "open the model picker", .layout = l, .start = fresh(idleSession(l)), .slice = b, .goal = goalModelPicker },
        .{ .name = "open the provider manager", .layout = l, .start = fresh(idleSession(l)), .slice = b, .goal = goalProviderMgr },
        .{ .name = "open the rewind panel", .layout = l, .start = fresh(idleSession(l)), .slice = b, .goal = goalRewind },
        .{ .name = "quit", .layout = l, .start = fresh(idleSession(l)), .slice = m, .goal = goalQuit },
        .{ .name = "clear the draft", .layout = l, .start = typed_draft, .slice = m, .goal = goalClearDraft },
        .{ .name = "approve a tool call once", .layout = l, .start = approval, .slice = o, .goal = goalApprove },
        .{ .name = "answer a question", .layout = l, .start = question, .slice = o, .goal = goalAnswer },
        .{ .name = "queue a follow-up while running", .layout = l, .start = fresh(runningSession(l)), .slice = m, .goal = goalQueued },
        .{ .name = "review the latest diff", .layout = l, .start = diff, .slice = b, .goal = goalReview },
        .{ .name = "close an image preview", .layout = l, .start = preview, .slice = o, .goal = goalClosePreview },
        .{ .name = "connect a provider (first run)", .layout = l, .start = firstRun(l), .slice = b, .goal = goalConnect },
        .{ .name = "switch model", .layout = l, .start = fresh(idleSession(l)), .slice = b, .goal = goalSwitchModel },
        .{ .name = "edit a queued message", .layout = l, .start = queued, .slice = m, .goal = goalEditQueue },
        .{ .name = "open the status panel", .layout = l, .start = fresh(idleSession(l)), .slice = b, .goal = goalStatus },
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
            } else std.debug.print("[{s}] {s}: UNREACHABLE by keys\n", .{ @tagName(l), t.name });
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
        .ctrl_t => n.turns = switch (v.turns) {
            .auto => .all,
            .all => .off,
            .off => .auto,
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
        .ctrl_b, .ctrl_o, .ctrl_t, .resize_narrow, .resize_normal, .resize_wide => true,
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
                if (!isViewEvent(e)) try std.testing.expectEqual(v, n); // everything else is invisible to the view
                const k: u16 = @as(@Int(.unsigned, @bitSizeOf(View)), @bitCast(n));
                if ((try seen.getOrPut(gpa, k)).found_existing) continue;
                try queue.append(gpa, n);
            }
        }
        // 3 sizes x sidebar x 3 detail x 3 turn-fold modes, all reachable in both layouts
        try std.testing.expectEqual(@as(usize, 3 * 2 * 3 * 3), queue.items.len);
        for (queue.items) |v| {
            // resize never touches the logical (non-size) view state
            for ([_]Event{ .resize_narrow, .resize_normal, .resize_wide }) |e| {
                var a = viewStep(v, e, l);
                a.size = v.size;
                try std.testing.expectEqual(v, a);
            }
        }
    }
    // the focus layout cannot toggle a sidebar on a narrow terminal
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
    review,
    rewind_turns,
    rewind_mode,
    rewind_clear,
    rewind_scope,
    rewind_confirm,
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
    if (s.block) return .block_focus;
    const popup = !s.dismissed;
    switch (s.composer) {
        .s1, .s1o, .sx => if (popup) return .slash_popup,
        .arg => if (popup) return .slash_arg_popup,
        .at => if (popup and s.layout == .focus) return .at_popup,
        else => {},
    }
    const typing = s.composer != .empty;
    return switch (s.phase) {
        .welcome => if (typing) .welcome_typing else .welcome,
        .idle => if (typing) .idle_typing else .idle,
        .running => if (typing) .streaming_typing else .streaming,
        .interrupting => .interrupting,
    };
}

/// Bytes the terminal sends for an event, as the body of a JSON string (JSON escapes), or null for environment events.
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
        .ch_6 => "6",
        .paste => "\\u001b[200~pasted text\\u001b[201~",
        .cmd_config => "/config\\r",
        .cmd_model => "/model\\r",
        .cmd_provider => "/provider\\r",
        .cmd_rewind => "/rewind\\r",
        .cmd_status => "/status\\r",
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
        .sse_approval => "approval",
        .sse_question => "question",
        .sse_done_ok => "echo",
        .sse_done_err => "http500",
        .rpc_error => "http500",
        .rpc_eof => "drop",
        .rsp_turns, .rsp_preview, .rsp_unconfigured, .rsp_probe_ok, .rsp_probe_fail, .frame => "internal",
        else => null,
    };
}

fn rootName(g: *const Graph, i: u32) []const u8 {
    var cur = i;
    while (g.parent.items[cur] != std.math.maxInt(u32)) cur = g.parent.items[cur];
    const r = g.states.items[cur];
    const rl = if (r.layout == .focus) "" else "";
    _ = rl;
    if (r.base == .setup_choice) return "first_run";
    return switch (r.phase) {
        .welcome => "initial",
        .idle => "idle_session",
        else => "running_session",
    };
}

fn describe(w: *std.Io.Writer, s: State) !void {
    try w.print("phase={s} composer={s} queue={d} qf={s}", .{ @tagName(s.phase), @tagName(s.composer), s.queue, @tagName(s.qf) });
    if (s.prov == .deferred) try w.writeAll(" provider=deferred");
    if (s.diff) try w.writeAll(" diff");
    if (s.stash) try w.writeAll(" stash");
    if (s.retry) try w.writeAll(" retry");
    if (!s.link) try w.writeAll(" disconnected");
    if (s.esc_armed) try w.writeAll(" esc_armed");
    if (s.cc_armed) try w.writeAll(" ctrl_c_armed");
}

const Trans = struct { from: Label, ev: Event, to: Label, fx: Fx, witness: State, path: std.ArrayList(Event), root: []const u8, pick: bool };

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
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen.deinit(gpa);
        var self_loops: u64 = 0;
        for (test_slices) |sl| {
            var g = try explore(gpa, &test_roots, sl, 2_000_000);
            defer g.deinit();
            for (g.states.items, 0..) |s, si| {
                if (s.layout != layout) continue;
                const from = label(s);
                present[@backingInt(from)] = true;
                for (std.enums.values(Event)) |e| {
                    for (step(s, e).slice()) |succ| {
                        if (succ.ignored or succ.s.layout != layout) continue;
                        const to = label(succ.s);
                        if (from == to and succ.fx == .none) {
                            self_loops += 1;
                            continue;
                        }
                        const k: u32 = (@as(u32, @backingInt(from)) << 24) | (@as(u32, @backingInt(e)) << 16) | (@as(u32, @backingInt(to)) << 8) | @backingInt(succ.fx);
                        if ((try seen.getOrPut(gpa, k)).found_existing) continue;
                        var path: std.ArrayList(Event) = .empty;
                        try g.pathTo(@intCast(si), &path, gpa);
                        try trans.append(gpa, .{ .from = from, .ev = e, .to = to, .fx = succ.fx, .witness = s, .path = path, .root = rootName(&g, @intCast(si)), .pick = succ.pick });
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
                @tagName(layout),                                                                        i,                               @tagName(t.from), @tagName(t.ev), @tagName(t.to), @tagName(t.fx),
                if (isUserEvent(t.ev)) "input" else if (kindOf(t.ev) == .window) "resize" else "server", if (t.pick) "true" else "false",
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

/// Best-effort anchors on the emulated screen (regexes, English or Chinese UI). `all` must match, `none` must not.
fn screenHint(l: Label) []const u8 {
    return switch (l) {
        .welcome, .welcome_typing => "{\"all\": [\"Ask anything|问点什么\"], \"none\": []}",
        .idle, .idle_typing => "{\"all\": [], \"none\": [\"Approval Required|等待授权\"]}",
        .ap_unseen, .ap_list, .ap_note, .ap_submit => "{\"all\": [\"Approval Required|等待授权\"], \"none\": []}",
        .rewind_turns, .rewind_mode, .rewind_clear, .rewind_scope, .rewind_confirm => "{\"all\": [\"Rewind|回退\"], \"none\": []}",
        .setup_choice, .setup_address, .setup_key, .setup_name, .setup_rename, .setup_checking, .setup_failed, .setup_models, .setup_manual, .setup_saving => "{\"all\": [\"/provider|Connect|连接\"], \"none\": []}",
        else => "{\"all\": [], \"none\": []}",
    };
}

test "docs/tui_fsm.json is in sync with fsm.zig" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeJson(gpa, &aw.writer);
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
