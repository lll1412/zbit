# TUI state machine (`src/tui/fsm.zig`)

A small, exhaustive, executable model of how the terminal UI reacts to input. It exists to prove properties
that example-based tests cannot (no trap states, consistent Esc / Ctrl+C, cancel always works, …), to measure
how many key presses a task costs, and to give the end-to-end tests a map of every screen and transition.

* Model: [`src/tui/fsm.zig`](../src/tui/fsm.zig) — std-only, no pointers cross its API.
* Machine-readable export: [`docs/tui_fsm.json`](tui_fsm.json) (checked into git; a test fails when it is stale).
* Conformance tests (real `TuiAppState` + `input.handleKeyPress` vs model): `src/tui/tests.zig`, section
  *model-based conformance*.

## How to run

```sh
zig build test -Doptimize=Debug                 # model checker + JSON sync test + conformance (part of test-all)
zig test src/tui/fsm.zig                        # model checker only, ~25 s in Debug (no vaxis needed)
ZBIT_FSM_UPDATE=1 zig test src/tui/fsm.zig      # rewrite docs/tui_fsm.json after changing the model
```

## What is modelled

The model is a **nondeterministic abstraction**: every real step must land in the successor set returned by
`fsm.step`, but the model may have several successors where the real result depends on data it does not track
(for instance *which* slash-menu item is highlighted). Outcomes that depend on such data carry `pick = true`
and are never counted as a guaranteed path to the user.

`State` (interaction machine) is a product of orthogonal dimensions that mirror the priority chain in
`input.handleKeyPressInner`:

| dimension | values | real counterpart |
| --- | --- | --- |
| `layout` | `classic`, `focus` | `focus_layout` (`ZBIT_FOCUS`, **focus is the production default**) |
| `overlay` | `none`, `preview`, `q_list/q_other/q_submit`, `ap_unseen/ap_list/ap_note/ap_submit` | `state.preview`, `pending_question`, `pending_approval` (+ `presented_approval_id`, `submit_state`) |
| `base` | `main`, `review`, `rewind_*` (5), `panel_*` (6 tabs + nested timeline), `pick_*` (4), `prov_detail/confirm`, `setup_*` (10 wizard steps) | `review_line`, `rewind_panel_open`+`rewind_step`, `panel.open`+`tab`, `cfg_picker`, `provider_setup` |
| `phase` | `welcome`, `idle`, `running`, `interrupting` | `isWelcomeVisible`, `is_running`, `turn_interrupt_requested` |
| `composer` | `empty`, `ws`, `text`, `at`, `s1` ("/"), `s1o`, `sx` (zero matches), `arg` (+ `dismissed`, `unk`) | composer text + popup flags |
| queue | `queue` 0..2, `qf` none/list/edit, `qact` follow/steer/cancel, `draft_saved` | `RunningQueue`, `editing_queue`, `queue_action` |
| misc | `block`, `stash`, `esc_armed`, `cc_armed`, `link`, `prov`, `typed`, `sel`, `row`, `asel`, `pnl`, `fromset`, `preset`, `rv_under`, `diff`, `retry`, `attach`, `hist`, `browsing` | `focus_key`, `stash`, `esc_count`, `ctrl_c_armed`, … |

`View` (sidebar visibility, window size class, details fold, turn fold) is a separate small machine: it only
sees an event when the interaction machine lets it through (`Succ.view`), which mirrors where `Ctrl+B/O/T` sit in
the real priority chain. Window events always reach it.

Window size classes are `narrow` (< 80 cols), `normal`, `wide` (≥ 120 cols and ≥ 10 rows, required by the sidebar).

### Events (74)

* keys (49): `esc enter alt_enter tab shift_tab up down left right backspace page_up page_down`, `ctrl_{c,p,b,o,t,q,d,s,z,r,g,y,l,v}`, `alt_{up,down,e,i}`, `space`, characters (`ch_slash ch_at ch_x ch_y ch_n ch_a ch_d ch_q ch_r ch_s ch_j ch_k ch_f ch_t ch_1 ch_2 ch_3 ch_6`; `ch_x` is typed as `9` because no builtin command contains a digit);
* `paste` (bracketed paste);
* window: `resize_narrow` (40×20), `resize_normal` (80×24), `resize_wide` (120×40);
* SSE / backend: `sse_text sse_diff sse_approval sse_question sse_done_ok sse_done_err`;
* RPC: `rpc_error rpc_eof rsp_turns rsp_preview rsp_unconfigured rsp_probe_ok rsp_probe_fail frame` (a rendered frame presents a pending approval);
* composite commands typed in an empty composer: `cmd_config cmd_model cmd_provider cmd_rewind cmd_status cmd_diff cmd_quit`.

Out of scope (documented, covered by other tests): mouse, focus-in/out, terminal colour reports, Ctrl+G editor
round-trip, approval-preview fullscreen, `@` candidate lists, multi-select questions, history browsing beyond
one entry, provider/model fixtures beyond 2 providers / 3 models / 4 rewind turns.

## Properties proven (exhaustively, per slice)

Enumerating the full product (hundreds of millions of states) is infeasible, so each run fixes the dimensions it
does not need (cone-of-influence slices, `fsm.Slice`):

| slice | states | what varies |
| --- | ---: | --- |
| `main` | 44,730 | base = main, full composer / queue / focus context, all auxiliary flags |
| `bases` | 40,385 | every non-overlay base entered from a quiet main context, `diff`, `rewind-under-review` |
| `overlays` | 11,426 | every overlay over a main base |

Slices are justified by the *freeze lemma* test: while an overlay or modal base is active, no key event may touch
composer, queue, focus or stash (it fails the build on any leak). 6.9 M transitions are evaluated per run
(3.5 M handled, 3.7 M explicit ignores).

1. **All states reachable**: every value of `Base`, `Overlay`, `Phase`, `Composer`, `QFocus`, `QAct` is reached and every event is handled (non-ignored) in at least one state.
2. **Every event is explicitly handled in every state**: `step` is total, never empty, and an *ignore* leaves the state unchanged (apart from disarming the Ctrl+C / Esc prefixes). Counts are printed by the test.
3. **No deadlock / no trap**: every non-terminal state has a non-ignored exit, and from every state Esc, Ctrl+C and environment events alone lead back to the home state (idle editing, empty composer) or quit.
4. **Modal mutual exclusion**: only one layer reacts to a key (overlay > rewind > review > setup > panel > main); everything below it is frozen.
5. **Cancel always ends idle**: from every running state at most 5 Ctrl+C presses (Esc first when an image preview swallows Ctrl+C) reach `interrupting`; from `interrupting` the backend's `done` (ok or error) or a disconnect lands in `idle` with no overlay.
6. **Resize never changes logical state**: all three resize events are identity on the interaction machine and only change `View.size`.
7. **View independence**: all 54 view states are reachable in both layouts; non-view events never change the view.

## Interaction metrics: shortest key path per task

`fsm.shortestPath` (Dijkstra over user events; composite commands cost the characters of the command plus Enter,
text fields count as one key, so figures are *lower bounds*). Machine-readable copy: `layouts.*.tasks` in
`docs/tui_fsm.json`.

| task | classic | focus |
| --- | ---: | ---: |
| send a message | 2 (`9`, Enter) | 2 |
| interrupt a running turn | 1 (Esc) | 1 |
| quit | 2 (Ctrl+C ×2) | 2 |
| open settings | 1 (Ctrl+P) | 1 |
| open the model picker | 2 (Ctrl+P, Enter) | 2 |
| open the provider manager | 2 | 4 (Ctrl+P, Tab, Tab, Enter) |
| switch model | 3 | 3 |
| open the rewind panel | 2 (Esc Esc) | 2 |
| approve a tool call once | 1 (Enter) | 1 |
| answer a question | 1 (Enter) | 1 |
| queue a follow-up while running | 2 | 2 |
| edit a queued message | 2 (Up, Enter) | 2 |
| review the latest diff | 6 (`/diff` + Enter) | 1 (Ctrl+D) |
| open the status panel | 3 (Ctrl+P, `3`, Tab) | **8** (`/status` + Enter only) |
| connect a provider (first run) | 4 | 4 |
| close an image preview | 1 | 1 |
| clear the draft | 1 (Ctrl+C) | 1 |

Observations a designer can act on: in the focus layout the status panel is only reachable by typing `/status`
(digit tab switching is disabled there except `6`), and the provider manager is two Tabs deeper than in classic.

## Findings from the model (real behaviour, confirmed by conformance tests unless marked)

* `esc_count` is only reset by keys that reach the composer branch: `Esc, Ctrl+B, Esc` or `Esc, Ctrl+C, Esc` still opens the rewind panel; so does a double Esc on the empty welcome screen.
* While the queue list is focused in the focus layout, every key except Esc / Ctrl+Q / Tab / Enter / s / arrows is swallowed — including Ctrl+P and Ctrl+B.
* The image preview swallows Ctrl+C; cancelling a turn while it is open needs Esc (or `q`) first.
* Focus layout: typing `@` opens the `@` popup even with no candidates, and Enter/Tab are then consumed by the popup, so such a draft cannot be submitted until Esc/space.
* `PendingApproval` cut approval targets silently at 256 bytes; it now keeps 1 KiB and marks any cut with `…` on a UTF-8 boundary (reported by the UX worker).
* A failed turn (`done` with `ok=false`) pauses the queue and leaves queued follow-ups invisible in an idle session (reported by the e2e worker); the model keeps this behaviour and flags it for a product decision.

## `docs/tui_fsm.json`

```
{ "version": 1,
  "events": [ {id, kind, keys (python-escaped bytes | null), server (mock marker | null), resize?, key_cost} ],
  "layouts": { "focus" | "classic": {
      "initial": "welcome", "first_run": "setup_choice",
      "states": [ {id, screen: {all:[regex], none:[regex]}} ],        // screen anchors are best-effort hints
      "transitions": [ {id, from, event, to, fx, mode: input|server|resize, nondeterministic, guard,
                        witness: {root: initial|idle_session|running_session|first_run, path: [event…]}} ],
      "tasks": [ {name, keys, path} ] } } }
```

* `from`/`to` are screen-level labels (`fsm.Label`), not full states; `guard` describes the witness context in which the transition was observed and `witness.path` is a shortest event path from a named fixture root to that context.
* `nondeterministic: true` marks outcomes that depend on which menu item is highlighted.
* `mode: server` events must be produced by the mock backend (`server` marker), `resize` by resizing the PTY.
* Self-loops without an effect are not listed (only counted in `state_independent_self_loops`).
