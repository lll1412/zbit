# TUI UX Audit

Scope: visual and interaction quality of the workbench TUI (`src/tui/render.zig`, `chrome.zig`, `chrome_data.zig`,
`sidebar.zig`, `theme.zig`, `composer.zig`). Branch `feat/tui-ux` (merged with `main@aa01287`). Method, metrics and
the prioritized defect list live here; each fix is one commit that lowers a ratchet budget in `src/tui/chrome_tests.zig`.

## 1. Method

| Source | What it gave us |
| --- | --- |
| Real binary in a PTY (tmux, truecolor, `zbit-mock` SSE) at 80x24, 120x40, 40x24 | look and feel of home, chat, tool fold, `/` and `@` popups, `Ctrl+P` tabs, errors |
| In-process render harness (`chrome_tests.zig` `Harness`, vaxis virtual screen) | deterministic 24 scenes x 6 sizes x 2 languages = 288 screens, no timing noise |
| Contrast matrix over theme tokens (core + soft semantic + overlay header surfaces) | WCAG 2.x ratios of 1,064 shipped fg/bg pairs across 6 named palettes + `system` on 8 terminal bgs |

Snapshots of every scanned English screen are written as text when `ZBIT_UX_SNAPSHOT_DIR=/abs/dir` is set:

```bash
ZBIT_UX_SNAPSHOT_DIR=$PWD/docs/ux/after zig build test -Doptimize=Debug --summary none
```

`docs/ux/before/` holds the initial baseline (11 scenes x 6 sizes = 66 screens); `docs/ux/after/` holds all 24 scenes x 6 sizes (144 screens) after the fixes, including the `main@aa01287` subagent, `/agents`, child transcript, FIFO approval, `/reconcile` and nested `/timeline` surfaces.

## 2. Metrics (all computed in code, all asserted by `zig build test`)

| ID | Metric | Where | Rule |
| --- | --- | --- | --- |
| M1 | WCAG contrast of 14 text tokens on canvas / input / selection / overlay surfaces + semantic soft fills (`bg_err_soft`, `bg_warn_soft`, `bg_ok_soft`, `bg_accent_soft`) + overlay `bg_card_header`, 6 named themes + `system` on 8 terminal backgrounds (1,064 pairs) | `UX metrics: contrast ...` | ratchet on pairs below 4.5:1 -> budget 0 |
| M2 | Layout scan: 24 scenes (welcome, chat with CJK + emoji + table + code, `/` popup, `@` popup, settings, usage, status, help, timeline, nested `/timeline`, approval, FIFO subagent approval, question, failed turn, model picker, sidebar with agent tree, todo pill, subagent cards, `/agents` modal, read-only `child_view`, `/reconcile`, 3 first-run setup steps) x 6 sizes (40..160 cols) x 2 languages (288 screens) | `UX metrics: layout scan ...` | ratchet per defect class (below); all 13 budgets are 0 |
| M3 | Streaming stability: composer/status row jumps, scrollback drift, whole-screen repaints, rows changed per frame while 80 chunks stream (CJK, wrapping, newlines) | `UX metrics: composer and status rows never move ...` | must stay 0 / 0 |
| M4 | Key-presses for 11 key tasks (section 5) | `UX metrics: key presses for key tasks` | executed through `input.handleKeyPress`; end state asserted; ratchet per task |

M2 defect classes (13): `wide_glyph_at_edge` (double-width glyph clipped at the last column), `hint_without_verb`
(popup/panel/modal footer drops `Esc <verb>` or leaves a bare key like `↑↓`), `label_cut_by_column` (label cut by `…`
although a value column sits beside it), `approval_target_hidden` (command tail hidden in root or subagent approval),
`raw_error_name` (failed turn shows raw Zig `@errorName` in status chrome), `primary_action_hidden` (picker footer lost
`Enter Apply`), `home_keys_unlabeled` (`Ctrl+P` without a label), `setup_message_cut` (setup failure cut with `…` or CJK
line starting with closing punctuation), `table_misaligned` (CJK/emoji markdown table `│` off `┼`), `child_banner_cut`
(read-only child view banner truncating its `Esc` return hint), `subagent_status_hidden` (subagent card dropping its
`running`/`failed` badge at 40 cols), `reconcile_warning_cut` (`/reconcile` cutting its safety explanation while spare
rows remain), and `box_edge_misaligned` (`╭…╮` card right border off column).

### Baseline vs After (Rounds 1–3, incl. `main@aa01287` surfaces)

| Metric | Pre-fix baseline | After |
| --- | --- | --- |
| M1 core surface pairs below 4.5:1 (of 616) | 49 (min 2.74:1, nord `accent_alt` on `selection_bg`) | **0** |
| M1 soft semantic & card-header pairs below 4.5:1 (added in Round 3; 1,064 total pairs) | 42 (min 3.98:1, mid-gray `system` on `bg_warn_soft`/`bg_ok_soft`/`bg_err_soft`/`bg_accent_soft`) | **0** |
| M2 `hint_without_verb` (slash popup + `/agents` + `child_view` + `/timeline`) | 15 (7 slash + 3 `/agents` + 4 `child_view` + 1 `/timeline`) | **0** |
| M2 `label_cut_by_column` (usage & settings) | 14 | **0** |
| M2 `approval_target_hidden` (root approval + FIFO subagent approval, >= 60 cols) | 16 (12 root + 4 subagent on 24-row terminals) | **0** |
| M2 `raw_error_name` (failed turn status slot) | 12 | **0** |
| M2 `child_banner_cut` (read-only child transcript banner, incl. 80x24 `· Es…`) | 6 | **0** |
| M2 `primary_action_hidden` (model picker, 40 cols) | 2 | **0** |
| M2 `home_keys_unlabeled` (welcome footer, 40 cols) | 2 | **0** |
| M2 `setup_message_cut` (first-run setup error, 40 cols + CJK punctuation) | 2 | **0** |
| M2 `subagent_status_hidden` (subagent timeline card, 40 cols) | 2 | **0** |
| M2 `reconcile_warning_cut` (`/reconcile` safety warning, 40 cols) | 1 | **0** |
| M2 `wide_glyph_at_edge`, `box_edge_misaligned`, `table_misaligned` | 0 | **0** (guarded across 288 screens / 12 CJK tables) |
| M3 chrome jumps / scrollback drift while streaming | 0 / 0 | **0 / 0** (guarded at 40x24, 80x24, 120x40) |
| Speed readout from a < 0.25 s sample | `~10000 tok/s` | **`—`** |

Every defect class added in Rounds 2 and 3 was verified against the pre-fix renderer by stashing `render.zig`/`theme.zig`,
observing the exact failure count above, and ratcheting the budget to `0` together with the fix.

## 3. Findings, prioritized

P1 = loses information or breaks a decision; P2 = degrades legibility/learnability; P3 = polish.

| # | Pri | Finding | Evidence | Owner | Status |
| --- | --- | --- | --- | --- | --- |
| U1 | P1 | **Approval hides the command being approved.** `Target:` was one line cut with `…`, so `rm -rf ./build && zig build test ... -Doptimize=Relea…` was authorised without seeing its tail. | `docs/ux/before/approval.*.txt`, M2 | ux | done (see limits) |
| U2 | P1 | **Footer hints lose their verbs.** In stacked footers (< 90 cols) the fixed 34/28-col telemetry block won over the hint, so `/` showed `↑↓  Tab  Enter  Esc` (80 cols) or nothing (40 cols). | `docs/ux/before/slash.80x24.txt`, M2 | ux | done |
| U3 | P1 | **Selected rows and the search field fail contrast.** `fg_muted`, `fg_subtle_text`, `link`, `accent_alt` and code colours on `selection_bg` / `bg_input` fell to 2.74-4.4:1 in 5 named themes. | M1 (49/616) | ux | done |
| U10 | P1 | **Failed turns speak Zig.** Status slot showed raw `@errorName` (`ConnectionRefused`, `HttpBodyReadFailed`) with no cause or next step. | M2 `raw_error_name` (12) | ux (status), fsm (`rpc.zig`) | status done; `rpc.zig` handed off |
| U14 | P1 | **Soft semantic surfaces fail WCAG 4.5:1 on mid-gray system terminals.** `aa01287` paints text on `bg_err_soft` (failed subagent cards), `bg_warn_soft` (`[READ-ONLY]` & queue pills), `bg_ok_soft` and `bg_accent_soft`; on `#707070..#808080` 1/8 semantic tinting dropped contrast to 3.98-4.47:1. | M1 (42/1064) | ux | done |
| U15 | P1 | **`/agents` modal cuts off `Esc close` and skips `forOverlay()`.** Single 73-col footer string truncated `Esc close` off at 40 and 60 cols; raw workbench canvas tokens flattened modal surface contrast. | M2 `hint_without_verb` (3) | ux | done |
| U16 | P1 | **Read-only `child_view` banner cuts off `Esc Return to root` up to 80 cols.** At 80x24 the banner ended in `· Es…`; at 40x24 and 60x24 `Esc` disappeared from the entire screen while the composer was hidden. | M2 `hint_without_verb` (4), `child_banner_cut` (6) | ux | done |
| U17 | P1 | **Subagent approval (`Agent:` row) drops back to 1 target row on 24-line terminals** while keeping an unused blank deny-note spacer row, hiding the command tail at 60x24 and 80x24. | M2 `approval_target_hidden` (4) | ux | done |
| U4 | P2 | **Label column fixed at 15 cols even when there is room.** `Reasoning toke…`, `Current settin…` at 80-160 cols; `Compress conte…` at 40. | M2 `label_cut_by_column` (14) | ux | done |
| U5 | P2 | **Speed shown from near-zero samples.** After a 10-token tool-only reply the bar read `~10000 tok/s`. | `chrome_tests.zig` | ux | done |
| U11 | P2 | **Model picker drops `Enter Apply` at 40 cols** for `* Star  ^…  Esc Cancel`. | M2 `primary_action_hidden` (2) | ux | done |
| U12 | P2 | **Home footer shows bare `/   Ctrl+P` below 46 cols** on the first screen a user sees. | M2 `home_keys_unlabeled` (2) | ux | done |
| U13 | P2 | **Provider-setup errors cut at 40 cols** (`Cannot connect. Check the URL…`) despite a spare row; CJK wrap left `。` at line start. | M2 `setup_message_cut` (2) | ux | done |
| U18 | P2 | **Subagent card drops `failed` badge at 40 cols.** Secondary `2s·0.9s` telemetry crowded out `failed` by 1 col, leaving 8 blank spaces (`▸ ✕ ◈  verifier          2s·0.9s`). | M2 `subagent_status_hidden` (2) | ux | done |
| U19 | P2 | **`/reconcile` cuts safety warning at 40 cols** (`Records the result without rerunning…`) while 4 blank rows sit unused above the call list. | M2 `reconcile_warning_cut` (1) | ux | done |
| U20 | P2 | **Nested `/timeline` footer leaves a bare `↑↓` with no verb at 40 cols** (`│ ↑↓          Enter Apply   Esc Cancel │`). | M2 `hint_without_verb` (1) | ux | done |
| U21 | P2 | **Classic slash filter ranks substring matches alphabetically ahead of prefixes** (`/m` -> `/compact` before `/mcp` & `/model`; `/p` -> `/compact` before `/permissions` & `/provider`; `/t` -> `/agents` before `/theme`). | `composer.zig` unit test | ux | done |
| U6 | P2 | **Markdown paragraph hard-breaks a URL that would fit on the next line** (`URL: h` / `ttps://raw...`). | `docs/ux/before/chat.80x24.txt` | perf (`layout.zig`/`markdown.zig`) | reported on board |
| U7 | P2 | Fold footer `… 182 more lines · Enter: show all` is cut to `Enter: sh` at 40 cols without an ellipsis. | tmux capture 40x24 | perf (`layout.zig`) | reported on board |
| U8 | P3 | Approval panel dims the composer's top rule, question panel keeps it. | `approval.80x24.txt` | ux | wontfix: shrinking costs a target row |
| U9 | P3 | Telemetry glyphs `» ◔ ↺` have no word label at 40-80 cols (`tok/s` is the only word); Usage tab explains them. | `home`/`chat` snapshots | ux | wontfix |

## 4. Fix log

| Commit | Finding | Before -> after |
| --- | --- | --- |
| `fix(tui): clamp every workbench text colour against selection and input surfaces` | U3 | M1 below 4.5:1: 49/616 -> 0 (min ratio 2.74 -> >= 4.5) |
| `fix(tui): keep Esc and its verb in every popup footer tier` | U2 | M2 `hint_without_verb`: 7 -> 0 (`↑↓ Select  Enter Open  Esc Close` at 80 cols; `Esc Close` at 40 cols) |
| `fix(tui): size label columns to their content in usage and settings` | U4 | M2 `label_cut_by_column`: 14 -> 0 |
| `fix(tui): wrap the approval target instead of cutting its tail` | U1 | M2 `approval_target_hidden`: 12 -> 0 (wraps 2-4 rows, cut marked with `…`) |
| `fix(tui): hide decode speed measured over less than 0.25 s` | U5 | `~10000 tok/s` on 1 ms tool-call reply -> `—` |
| `feat(tui): explain failed turns in words in the status slot` | U10 | M2 `raw_error_name`: 12 -> 0 (`ConnectionRefused` -> `Can't reach the server`) |
| `fix(tui): keep the picker's primary action at 40 columns` | U11 | M2 `primary_action_hidden`: 2 -> 0 (`* Star      Enter Apply   Esc Cancel`) |
| `fix(tui): label the home footer keys on narrow terminals` | U12 | M2 `home_keys_unlabeled`: 2 -> 0 (`/ Cmds   Ctrl+P Menu` at 40 cols) |
| `fix(tui): wrap provider-setup errors instead of cutting them` | U13 | M2 `setup_message_cut`: 2 -> 0 (2-row wrap + CJK no-line-start closing punctuation) |
| `fix(tui): ensure 4.5:1 WCAG contrast on soft semantic surfaces` | U14 | M1 soft+header expanded matrix: 42/1064 below 4.5:1 (min 3.98) -> 0/1064 |
| `fix(tui): keep Esc exit hints visible in /agents and read-only child view` | U15, U16 | M2 `hint_without_verb` 7 -> 0, `child_banner_cut` 6 -> 0 (`Enter inspect · Esc close` & `👁 READ-ONLY · Esc Return` at 40 cols; full clean banner at 80 cols) |
| `fix(tui): yield idle deny-note spacer so subagent approvals show 2-row targets` | U17 | M2 `approval_target_hidden` on FIFO `subagent_approval`: 4 -> 0 |
| `fix(tui): preserve 40-col subagent status badges, reconcile warnings and timeline verbs` | U18, U19, U20 | M2 `subagent_status_hidden` 2 -> 0 (`verifier   failed    0.9s`), `reconcile_warning_cut` 1 -> 0, `hint_without_verb` 1 -> 0 (`←→ Set` at 40 cols) |
| `fix(tui): rank slash command prefixes before interior substrings` | U21 | `/m` -> `/mcp`, `/model` first; `/p` -> `/permissions`, `/provider` first; `/t` -> `/theme`, `/thinking`, `/timeline` first; M4 expanded to 11 tasks |

## 5. Key-press counts

Measured by `UX metrics: key presses for key tasks`, which sends keys through `input.handleKeyPress` at 100x30 and
asserts the target state. Cross-checked against the fsm worker's Dijkstra lower bounds (`docs/TUI_FSM.md`).

| Task | Keys | Measured | fsm lower bound (focus) |
| --- | --- | ---: | ---: |
| Open settings | `Ctrl+P` | 1 | 1 |
| Open the model picker | `Ctrl+P` `Enter` | 2 | 2 |
| Open usage & speed (direct tab key, `aa01287`) | `Ctrl+P` `2` | 2 | - |
| Open status (direct tab key, `aa01287`) | `Ctrl+P` `4` | 2 | 8 (pre-`aa01287` `/status` + Enter) |
| Open help (direct tab key, `aa01287`) | `Ctrl+P` `5` | 2 | - |
| Open `/agents` session tree switcher (`aa01287`) | `/` `a` `g` `Enter` | 4 | - |
| Expand/collapse all tool and thinking details | `Ctrl+O` | 1 | - |
| Open help via slash search | `/` `h` `Enter` | 3 | - |
| Open usage & speed via slash search | `/` `c` `o` `n` `t` `Enter` | 6 | - |
| Open status via slash search (`/sta` matches `/stash` first on `aa01287`) | `/` `s` `t` `a` `t` `Enter` | 6 | 8 (`/status` + Enter) |
| Close settings | `Ctrl+P` `Esc` | 2 | - |

Note: `main@aa01287` enabled `1`–`6` tab keys inside `Ctrl+P` in focus layout (`Ctrl+P` `2`/`4`/`5`), cutting Usage
and Status access from 6 keys down to **2 keys** and realigning the workbench with `docs/DESIGN.md` §3.12.

## 6. Limits and hand-offs

- **Approval target length (U1).** `PendingApproval.args_buf` in `state.zig` was 256 bytes; `@fsm` raised it to 1 KiB with UTF-8 boundary `…` truncation on `feat/tui-fsm` (#20).
- **Approval on 24-line terminals (U1, U17).** A centered modal dims one row below itself, capping height at `rows - 2*(footer+2) - 1` (15 rows on a 24-line terminal) so the composer stays visible. Yielding the idle deny-note spacer gives both root and subagent approvals at least 2 target rows on 24-line terminals and up to 4 rows from ~28 lines; longer commands end in `…`.
- **Failed-turn transcript line (U10).** `theme.friendlyError` provides both `.short` (already wired into the status slot) and `.long` (one actionable sentence for `[error] ...` in `rpc.zig`, handed to `@fsm` per coordinator #22(3)).
- **Markdown URL wrap & 40-col fold footer (U6, U7).** Belong to `layout.zig`/`markdown.zig` (`@perf`).
