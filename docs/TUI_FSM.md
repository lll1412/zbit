# TUI state machine (`src/tui/fsm.zig`)

A small, exhaustive, executable model of how the terminal UI reacts to input. It exists to prove properties
that example-based tests cannot (no trap states, consistent Esc / Ctrl+C, cancel always works, …), to measure
how many key presses a task costs, and to give the end-to-end tests a map of every screen and transition.

* Model: [`src/tui/fsm.zig`](../src/tui/fsm.zig) — std-only, no pointers cross its API.
* Machine-readable export: [`docs/tui_fsm.json`](tui_fsm.json) (checked into git; a test fails when it is stale).
* Conformance tests (real `TuiAppState` + `input.handleKeyPress` + `rpc.handleRpcEvent` vs model):
  [`src/tui/tests.zig`](../src/tui/tests.zig), section *model-based conformance* (`0` unanswered divergences in
  [`src/tui/conformance_known.txt`](../src/tui/conformance_known.txt)).

## How to run

```sh
zig build test -Doptimize=Debug                 # model checker + JSON sync test + conformance (part of test-all)
zig test src/tui/fsm.zig                        # model checker only (no vaxis needed)
ZBIT_FSM_UPDATE=1 zig test src/tui/fsm.zig      # rewrite docs/tui_fsm.json after changing the model
```

## What is modelled

The model is a **nondeterministic abstraction**: every real step must land in the successor set returned by
`fsm.step`, but the model may have several successors where the real result depends on data it does not track
(for instance *which* slash-menu item is highlighted). Outcomes that depend on such data carry `pick = true`
and are never counted as a guaranteed path to the user; witness BFS always expands deterministic (`pick = false`)
edges first so exported replay paths are reproducible on a live PTY.

`State` (interaction machine) is a product of orthogonal dimensions that mirror the priority chain in
`input.handleKeyPressInner`:

| dimension | values | real counterpart |
| --- | --- | --- |
| `layout` | `classic`, `focus` | `focus_layout` (`ZBIT_FOCUS`, **focus is the production default**) |
| `overlay` + `iqueue` | `none`, `preview`, `q_list/q_other/q_submit`, `ap_unseen/ap_list/ap_note/ap_submit` + FIFO `iqueue` (`none/ap/q`) | `state.preview`, `pending_question`, `pending_approval` (+ `presented_approval_id`, `submit_state`), `interaction_queue` |
| `base` (33) | `main`, `agents`, `review`, `rewind_*` (5), `reconcile/reconcile_confirm`, `panel_*` (6 tabs + nested timeline), `pick_*` (4), `prov_detail/confirm`, `setup_*` (10 wizard steps) | `agents_modal_open`, `review_line`, `rewind_panel_open`+`rewind_step`, `reconcile_review`, `panel.open`+`tab`, `cfg_picker`, `provider_setup` |
| `phase` | `welcome`, `idle`, `running`, `interrupting` | `isWelcomeVisible`, `is_running`, `turn_interrupt_requested` |
| `composer` | `empty`, `ws`, `text`, `at`, `s1` ("/"), `s1o`, `sx` (zero matches), `arg` (+ `dismissed`, `unk`) | composer text + popup flags + `unknown_slash_confirm_hash` |
| queue | `queue` 0..2, `qf` none/list/edit, `qact` follow/steer/cancel, `qwait`, `draft_saved` | `RunningQueue`, `editing_queue`, `queue_action`, `queue_waiting` |
| subagents & WAL | `child`, `subag`, `ucall`, `rpres` | `child_view.active`, `subagents`, `unknown_calls`, `reconcile_review.presented` |
| misc | `block`, `stash`, `esc_armed`, `cc_armed`, `prov`, `typed`, `aws`, `ktyped`, `aprefill`, `mode`, `psel`, `mswitch`, `sel`, `row`, `qsel`, `asel`, `apseen`, `subnote`, `otyped`, `ows`, `pnl`, `fromset`, `preset`, `origin`, `orig_s1`, `direct`, `rv_under`, `diff`, `retry`, `attach`, `aprev`, `hist`, `browsing` | `focus_key`, `stash`, `esc_count`, `ctrl_c_armed`, `switching_model`, `command_origin`, … |

`View` (sidebar visibility, window size class, details fold, turn fold) is a separate small machine: it only
sees an event when the interaction machine lets it through (`Succ.view`), which mirrors where `Ctrl+B/O/T` sit in
the real priority chain. Window events always reach it.

Window size classes are `narrow` (< 80 cols), `normal`, `wide` (≥ 120 cols and ≥ 10 rows, required by the sidebar).

### Events (83)

* keys (51): `esc enter alt_enter tab shift_tab up down left right backspace page_up page_down`, `ctrl_{c,p,b,o,t,q,d,s,z,r,g,y,l,v}`, `alt_{up,down,e,i}`, `space`, characters (`ch_slash ch_at ch_x ch_y ch_n ch_a ch_d ch_q ch_r ch_s ch_j ch_k ch_f ch_t ch_1 ch_2 ch_3 ch_4 ch_5 ch_6`; `ch_x` is typed as `9` because no builtin command contains a digit);
* `paste` (bracketed paste);
* window: `resize_narrow` (40×20), `resize_normal` (80×24), `resize_wide` (120×40);
* SSE / backend (9): `sse_text sse_diff sse_subagent sse_unknown_call sse_approval sse_approval_resolved sse_question sse_done_ok sse_done_err`;
* RPC (9): `rpc_error rsp_ok rpc_eof rsp_turns rsp_preview rsp_unconfigured rsp_probe_ok rsp_probe_fail frame` (a rendered frame presents a pending approval or `/reconcile` confirmation);
* composite commands typed in an empty composer (10): `cmd_config cmd_model cmd_provider cmd_rewind cmd_status cmd_agents cmd_reconcile cmd_timeline cmd_diff cmd_quit`.

Out of scope (documented, covered by other tests): mouse, focus-in/out, terminal colour reports, Ctrl+G editor
round-trip, approval-preview fullscreen, `@` candidate lists, multi-select questions, history browsing beyond
one entry, provider/model fixtures beyond 2 providers / 3 models / 4 rewind turns.

## Properties proven (exhaustively, per slice)

Enumerating the full product (> 10⁹ states) is infeasible, so each run fixes the dimensions it does not need
(cone-of-influence slices, `fsm.Slice`):

| slice | states | what varies |
| --- | ---: | --- |
| `main` | 56,004 | base = main (+ `child_view`), full composer / queue / focus context, all auxiliary flags |
| `bases` | 79,025 | every non-overlay base (`/agents`, `/rewind`, `/reconcile`, panels, pickers, wizard) entered from main |
| `overlays` | 17,724 | every overlay + FIFO `iqueue` (`approval` / `question` queueing & promotion) over a main base |

Slices are justified by the *freeze lemma* test: while an overlay or modal base is active, no key event may touch
composer, queue, focus or stash (it fails the build on any leak). 13.3 M transitions are evaluated per run
(5.70 M handled, 7.61 M explicit ignores across 152,753 slice states).

1. **All states reachable**: every value of `Base` (33), `Overlay` (8), `IQueue` (3), `Phase` (4), `Composer` (8), `QFocus` (3), `QAct` (3) is reached and every event is handled (non-ignored) in at least one state.
2. **Every event is explicitly handled in every state**: `step` is total, never empty, and an *ignore* leaves the state unchanged (apart from disarming the Ctrl+C / Esc prefixes). Counts are printed by the test.
3. **No deadlock / no trap**: every non-terminal state has a non-ignored exit, and from every state Esc, Ctrl+C and environment events alone lead back to the home state (idle editing, empty composer, root view) or quit.
4. **Modal mutual exclusion**: only one layer reacts to a key (overlay > agents > rewind > review > setup > reconcile > panel > child_view > main); everything below it is frozen.
5. **Cancel always ends idle**: from every running state at most 5 Ctrl+C presses (Esc first when an image preview swallows Ctrl+C) reach `interrupting`; from `interrupting` the backend's `done` (ok or error) or a disconnect lands in `idle` with no interaction overlay.
6. **Resize never changes logical state**: all three resize events are identity on the interaction machine and only change `View.size`.
7. **View independence**: all 54 view states are reachable in both layouts; non-view events never change the view.

## Interaction metrics: shortest key path per task

`fsm.shortestPath` (Dijkstra over user events; composite commands cost the characters of the command plus Enter,
text fields count as one key, so figures are *lower bounds*). Machine-readable copy: `layouts.*.tasks` in
[`docs/tui_fsm.json`](tui_fsm.json).

| task | classic | focus |
| --- | ---: | ---: |
| send a message | 2 (`@`, Enter) | 2 (`9`, Enter) |
| interrupt a running turn | 1 (Esc) | 1 (Esc) |
| quit | 2 (Ctrl+C ×2) | 2 (Ctrl+C ×2) |
| open settings | 1 (Ctrl+P) | 1 (Ctrl+P) |
| open the model picker | 2 (Ctrl+P, Enter) | 2 (Ctrl+P, Enter) |
| open the provider manager | 2 (Ctrl+P, Enter) | 4 (Ctrl+P, Tab, Tab, Enter) |
| switch model | 3 (Ctrl+P, Enter, Enter) | 2 (Ctrl+P, Left) |
| open the rewind panel | 2 (Esc, Esc) | 2 (Esc, Esc) |
| approve a tool call once | 1 (Enter) | 1 (Enter) |
| answer a question | 1 (Enter) | 1 (Enter) |
| queue a follow-up while running | 2 (`@`, Enter) | 2 (`9`, Enter) |
| edit a queued message | 2 (Up, Enter) | 2 (Up, Enter) |
| review the latest diff | unreachable by keys (`Ctrl+D` is focus-only) | 1 (Ctrl+D) |
| open the status panel | 2 (Ctrl+P, `4`) | 2 (Ctrl+P, `4`) |
| open the agents switcher (subagent active) | 2 (`/`, Enter) | 2 (`/`, Enter) |
| inspect a child subagent (subagent active) | 3 (`/`, Enter, Enter) | 3 (`/`, Enter, Enter) |
| reconcile an unresolved tool call | 13 (`/reconcile`, Enter, Enter, `y`) | 13 (`/reconcile`, Enter, Enter, `y`) |
| connect a provider (first run) | 4 (Up, Enter, `/`, Enter) | 4 (Up, Enter, `/`, Enter) |
| close an image preview | 1 (Esc) | 1 (Esc) |
| clear the draft | 1 (Ctrl+C) | 1 (Ctrl+C) |

Observations a designer can act on:
* Focus settings allows `1`–`6` compatibility shortcuts (`Ctrl+P`, `4` reaches Status in 2 keys in both layouts) and inline `Left`/`Right` model stepping (`Ctrl+P`, `Left` switches models in 2 keys vs 3 in classic), while the provider manager sits two Tabs below Model (`4` keys vs `2`).
* When at least one subagent is active, `/agents` sorts to index 0 of the `/` popup in both layouts (`2` keys to open, `3` to enter read-only `child_view`).
* `/reconcile` requires two-step confirmation with a rendered frame between `Enter` and `y` (`13` keys total) so buffered keystrokes cannot accidentally mark an unresolved WAL call verified.

## Findings & fixes uncovered by model-based conformance

* **Failed turn stranded queued follow-ups** (`rpc.zig`): `done` with `ok=false` paused the queue and left current-epoch follow-ups invisible in an idle session; fixed to return matching-epoch queued follow-ups to the composer (matching `Esc` interrupt) and reset `unknown_slash_confirm_hash` / popup dismissal flags.
* **Backend disconnect froze `/model` picker** (`state.zig`): `applyDisconnect` left `switching_model = true` when a model switch was in flight at EOF, causing `handleConfigPickerKey` to drop all keys except `Esc`; fixed in `applyDisconnect` with a TDD regression test.
* **`/diff` palette command left `/diff` in draft** (`input.zig`): selecting `diff` from the focus command palette entered diff review without clearing `/diff` from the composer; fixed via `clearComposerDraft`.
* **Bracketed paste bypassed modal/child_view guards** (`state.zig`): `insertPastedText` wrote into the root composer during diff review, image preview, and read-only `child_view`; fixed to respect `preview`, `isModalOpen()`, and `child_view.active`.
* **Multiline drafts kept classic `/` popup open** (`state.zig`): `isSlashPopupOpen` now checks for `\n` in classic layout so multiline drafts starting with `/` submit on `Enter` instead of triggering slash completion.
* **Silent 256-byte truncation on approval summaries** (`state.zig`): `PendingApproval.args_buf` raised from 256 B to 1024 B and truncated cleanly on a UTF-8 codepoint boundary with trailing `…`.

## `docs/tui_fsm.json`

```
{ "version": 1,
  "events": [ {id, kind, keys (RFC 8259 \uXXXX JSON string | null), server (mock marker | null), resize?, key_cost} ],
  "layouts": { "focus" | "classic": {
      "initial": "welcome", "first_run": "setup_choice",
      "states": [ {id, screen: {all:[regex], none:[regex]}} ],        // screen anchors are best-effort hints
      "transitions": [ {id, from, event, to, fx, mode: input|server|resize, nondeterministic, guard,
                        witness: {root: initial|idle_session|running_session|first_run, path: [event…]}} ],
      "tasks": [ {name, keys, path} ] } } }
```

* `from`/`to` are screen-level labels (`fsm.Label`: 52 in `focus`, 43 in `classic`), not full states; `guard` describes the witness context in which the transition was observed and `witness.path` is a shortest deterministic-first event path from a named fixture root to that context.
* `nondeterministic: true` marks outcomes that depend on which menu item or cursor position is active.
* `mode: server` events must be produced by the mock backend (`server` marker), `resize` by resizing the PTY.
* Self-loops without an effect are not listed (only counted in `state_independent_self_loops`).
