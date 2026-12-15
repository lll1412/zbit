# TUI UX Audit

Scope: visual and interaction quality of the workbench TUI (`src/tui/render.zig`, `chrome.zig`, `sidebar.zig`,
`theme.zig`, `composer.zig`). Branch `feat/tui-ux`. Method, metrics and the prioritized defect list live here;
each fix is one commit that lowers a ratchet budget in `src/tui/chrome_tests.zig`.

## 1. Method

| Source | What it gave us |
| --- | --- |
| Real binary in a PTY (tmux, truecolor, `zbit-mock` SSE) at 80x24, 120x40, 40x24 | look and feel of home, chat, tool fold, `/` and `@` popups, `Ctrl+P` tabs, errors |
| In-process render harness (`chrome_tests.zig` `Harness`, vaxis virtual screen) | deterministic scenes x sizes x languages, no timing noise |
| Contrast matrix over theme tokens | WCAG 2.x ratios of every shipped fg/bg pair |

Snapshots of every scanned English screen are written as text when `ZBIT_UX_SNAPSHOT_DIR=/abs/dir` is set:

```bash
ZBIT_UX_SNAPSHOT_DIR=$PWD/docs/ux/after zig build test -Doptimize=Debug --summary none
```

`docs/ux/before/` holds the baseline (11 scenes x 6 sizes), `docs/ux/after/` the result after the fixes.

## 2. Metrics (all computed in code, all asserted by `zig build test`)

| ID | Metric | Where | Rule |
| --- | --- | --- | --- |
| M1 | WCAG contrast of 14 text tokens on canvas / input / selection / overlay surfaces, 6 named themes + `system` on 5 terminal backgrounds (616 pairs) | `UX metrics: contrast ...` | ratchet on pairs below 4.5:1 -> goal 0 |
| M2 | Layout scan: 18 scenes (welcome, chat with CJK + emoji + table + code, `/` popup, `@` popup, settings, usage, status, help, timeline, approval, question, failed turn, model picker, sidebar, todo pill, three first-run setup steps) x 6 sizes (40..160 cols) x 2 languages | `UX metrics: layout scan ...` | ratchet per defect class (below); all budgets are now 0 |
| M3 | Streaming stability: composer/status row jumps, scrollback drift, whole-screen repaints, rows changed per frame while 80 chunks stream (CJK, wrapping, newlines) | `UX metrics: composer and status rows never move ...` | must stay 0 / 0 |
| M4 | Key-presses for key tasks (section 5) | `UX metrics: key presses for key tasks` | executed through `input.handleKeyPress`; end state asserted; ratchet per task |

M2 defect classes: `wide_glyph_at_edge` (double-width glyph clipped at the last column), `hint_without_verb`
(popup/panel footer shows `Tab  Enter  Esc` without verbs), `label_cut_by_column` (label cut by `…` although a value
column sits right next to it), `approval_target_hidden` (the tail of the command being authorised is not visible),
`raw_error_name` (a failed turn shows `ConnectionRefused` instead of words), `primary_action_hidden` (picker footer lost
`Enter Apply`), `home_keys_unlabeled` (`Ctrl+P` without a word), `setup_message_cut` (a setup error sentence cut with `…`), `box_edge_misaligned` (a `╭…╮` card with a row whose right border is off the corner's column).

### Baseline (before any fix)

| Metric | Value |
| --- | --- |
| M1 pairs below 4.5:1 | **49 of 616**, minimum **2.74:1** (nord `accent_alt` on `selection_bg`) |
| M2 `wide_glyph_at_edge` | 0 |
| M2 `hint_without_verb` | **7** (slash popup, en 40/60/80/100, zh 40/60/100) |
| M2 `label_cut_by_column` | **14** (usage `Reasoning tokens`, `Current settings` at every width >= 40; settings `Compress context`, `Code line numbers` at 40) |
| M2 `approval_target_hidden` | **12** (every size, both languages) |
| M3 chrome jumps / scrollback drift | 0 / 0 at 40x24, 80x24, 120x40 (already good, now guarded) |

### After the fixes

| Metric | Before | After |
| --- | --- | --- |
| M1 pairs below 4.5:1 (of 616) | 49 (min 2.74) | **0** |
| M2 `hint_without_verb` | 7 | **0** |
| M2 `label_cut_by_column` | 14 | **0** |
| M2 `approval_target_hidden` | 12 | **0** (tail required visible from 60 cols) |
| M2 `raw_error_name` (scene `failed`, status slot) | 12 | **0** |
| M2 `primary_action_hidden` (model picker, 40 cols) | 2 | **0** |
| M2 `home_keys_unlabeled` (welcome, 40 cols) | 2 | **0** |
| M2 `setup_message_cut` (first-run setup, 40 cols) | 2 | **0** |
| M2 `wide_glyph_at_edge`, `box_edge_misaligned`, `table_misaligned` | 0 | 0 (guarded) |
| M3 chrome jumps / scrollback drift | 0 / 0 | 0 / 0 |
| Speed readout from a < 0.25 s sample | `~10000 tok/s` | `—` |

The four classes added in the second round (`raw_error_name` .. `setup_message_cut`) were measured against the
pre-fix renderer by reverting the fix and re-running the scan, then ratcheted to 0 together with the fix.

Screens: `docs/ux/before/*.txt` vs `docs/ux/after/*.txt` (regenerate with the command in section 1).

## 3. Findings, prioritized

P1 = loses information or breaks a decision; P2 = degrades legibility/learnability; P3 = polish.

| # | Pri | Finding | Evidence | Owner | Status |
| --- | --- | --- | --- | --- | --- |
| U1 | P1 | **Approval hides the command being approved.** `Target:` is one line cut with `…`, so `rm -rf ./build && zig build test ... -Doptimize=Relea…` is authorised without seeing its tail. | `docs/ux/before/approval.*.txt`, M2 | ux | done (see limits below) |
| U2 | P1 | **Footer hints lose their verbs.** In stacked footers (< 90 cols) the fixed 34/28-col telemetry block wins over the hint, so `/` shows `↑↓  Tab  Enter  Esc` (80 cols) or nothing (40 cols). The user can no longer tell what the keys do. | `docs/ux/before/slash.80x24.txt`, `slash.40x24.txt`, M2 | ux | done |
| U3 | P1 | **Selected rows and the search field fail contrast.** `fg_muted`, `fg_subtle_text`, `link`, `accent_alt` and code colours on `selection_bg` / `bg_input` fall to 2.74-4.4:1 in light/tokyonight/catppuccin/gruvbox/nord. | M1 | ux | done |
| U4 | P2 | **Label column is a fixed 15 cols even when there is room.** `Reasoning toke…`, `Current settin…` at 80, 120 and 160 cols; `Compress conte…` at 40. | M2 | ux | done |
| U5 | P2 | **Speed shown from near-zero samples.** After a tool-only turn the bar reads `~10000 tok/s` (reported by e2e). The number is meaningless below ~0.3 s of decode. | `docs/ux/before/*` and tmux capture | ux | done |
| U6 | P2 | **Markdown paragraph hard-breaks a URL that would fit on the next line** (`URL: h` / `ttps://raw...`) while the user-message block moves it whole. | `docs/ux/before/chat.80x24.txt` | perf (`layout.zig`/`markdown.zig`) | reported on the board |
| U7 | P2 | Fold footer `… 182 more lines · Enter: show all` is cut to `Enter: sh` at 40 cols without an ellipsis. | tmux capture 40x24 | perf (`layout.zig` builds the row text) | reported, not fixed here |
| U8 | P3 | Approval panel replaces the composer's top rule, question panel keeps it. | `approval.80x24.txt` vs `question.80x24.txt` | ux | wontfix: the modal's dimmed row sits there; shrinking the card would cost a target row |
| U10 | P1 | **Failed turns speak Zig.** The status slot and the transcript show `ConnectionRefused`, `HttpBodyReadFailed`, ... (`@errorName`) with no cause or next step. | `docs/ux/before` (tmux capture), M2 `raw_error_name` | ux (status slot), fsm (`rpc.zig` transcript line) | status slot done; transcript line handed off |
| U11 | P2 | **Model picker drops `Enter Apply` at 40 cols** to make room for `* Star  ^F Filter`; the footer reads `* Star  ^…  Esc Cancel` (secondary help wins over the primary action, and is cut mid-word). | M2 `primary_action_hidden` 2 -> 0 | ux | done |
| U12 | P2 | **Home footer shows `/   Ctrl+P` with no words** below ~46 columns, on the first screen a user sees. | M2 `home_keys_unlabeled` 2 -> 0 | ux | done |
| U13 | P2 | **Provider-setup errors are cut at 40 columns** (`Cannot connect. Check the URL…`) although the panel has a spacer row; in Chinese a wrap would leave a lone `。` at the start of a line. | M2 `setup_message_cut` 2 -> 0 | ux | done |
| U9 | P3 | Telemetry glyphs `» ◔ ↺` have no label at 40-80 cols (`tok/s` is the only word). Discoverability only; the Usage tab explains them. | `home`/`chat` snapshots | ux | wontfix |

Checked and fine (no action): wide/emoji glyph clipping (M2 = 0), composer/status stability while streaming (M3 = 0),
scrollback does not drift under streaming, 40-col fallbacks for welcome, popups and panels keep their frames,
system theme passes 4.5:1 on dark, light, warm and mid-gray terminals.

## 4. Fix log

Each row links a finding to its commit and the metric movement. Filled in as commits land.

| Commit | Finding | Before -> after |
| --- | --- | --- |
| `fix(tui): clamp every workbench text colour against selection and input surfaces` | U3 | M1 below 4.5:1: 49 -> 0 (min ratio 2.74 -> >= 4.5) |
| `fix(tui): keep Esc and its verb in every popup footer tier` | U2 | M2 `hint_without_verb`: 7 -> 0. 80 cols: `↑↓  Tab  Enter  Esc` -> `↑↓ Select  Enter Open  Esc Close`; 40 cols: nothing -> `Esc Close` |
| `fix(tui): size label columns to their content` | U4 | M2 `label_cut_by_column`: 14 -> 0. Usage panel: value column starts at `longest label + 5` (capped at 60% of the panel); settings: cap raised from 50% to 60% so `Code line numbers` fits at 40 cols |
| `fix(tui): wrap the approval target instead of cutting its tail` | U1 | M2 `approval_target_hidden`: 12 -> 0 (tail required visible from 60 cols). 80x24: `Target: rm -rf ./build && zig build test --summary all -Doptimize=Relea…` -> two rows ending `-Doptimize=ReleaseSafe 中文参数`. Rows: up to 4, fewer when a 24-line terminal must keep the composer visible (centered modal dims one row below itself) |
| `fix(tui): hide decode speed measured over less than 0.25 s` | U5 | status bar and usage page: `~10000 tok/s` after a 10-token tool-call reply -> `—`. Test `speed readout ignores samples shorter than a quarter second` fails without the fix |
| `feat(tui): explain failed turns in words` | U10 | M2 `raw_error_name` 12 -> 0 (new scene `failed`); `theme.friendlyError` maps 12 transport/protocol error names to a <= 30-col status text and one sentence in en/zh. Status slot: `ConnectionRefused` -> `Can't reach the server` |
| `fix(tui): keep the picker's primary action at 40 columns` | U11 | M2 `primary_action_hidden`: 2 -> 0. Left help now reserves 6 cols (was 14) below 62 cols and drops whole trailing segments instead of cutting mid-word: `* Star  ^…  Esc Cancel` -> `* Star      Enter Apply   Esc Cancel` |
| `fix(tui): label the home footer keys on narrow terminals` | U12 | M2 `home_keys_unlabeled`: 2 -> 0. 40 cols: `workspace  /   Ctrl+P` -> `workspace  / Cmds   Ctrl+P Menu` (labels shrink from `Commands`/`Settings` instead of vanishing) |
| `fix(tui): wrap provider-setup errors instead of cutting them` | U13 | M2 `setup_message_cut`: 2 -> 0 (scenes `setup_choice`, `setup_address`, `setup_failed` added). 40 cols: `Cannot connect. Check the URL…` -> two rows `Cannot connect. Check the URL` / `and network.`; CJK lines never start with closing punctuation |

## 5. Key-press counts

Measured by `UX metrics: key presses for key tasks`, which sends the keys through the real input handler at 100x30 and
asserts the end state. Cross-checked against the fsm worker's Dijkstra lower bounds (`docs/TUI_FSM.md`, "Interaction
metrics", focus layout).

| Task | Keys | Measured | fsm lower bound (focus) |
| --- | --- | ---: | ---: |
| Open settings | `Ctrl+P` | 1 | 1 |
| Open the model picker | `Ctrl+P` `Enter` | 2 | 2 |
| Expand/collapse all details | `Ctrl+O` | 1 | - |
| Open help | `/` `h` `Enter` | 3 | - |
| Open status | `/` `s` `t` `Enter` | 4 | 8 (`/status` + Enter) |
| Open usage & speed | `/` `c` `o` `n` `t` `Enter` (`/con` matches settings first) | 6 | - |
| Close settings | `Ctrl+P` `Esc` | 2 | - |

Where they differ the model is the conservative one: it prices a composite command at every character, while the
slash popup narrows on a prefix, so `/st` + `Enter` (4) reaches the status page that the model counts as 8.
The model also confirms what the audit observed: in the focus layout the status page is reachable only through the
command line (digit tab keys are disabled except `6`), and `docs/DESIGN.md` §3.12 still describes `1`-`5`.

## 6. Limits and hand-offs

- **Approval target length (U1).** `PendingApproval.args_buf` in `state.zig` holds 256 bytes and silently drops the rest
  (possibly mid UTF-8 sequence, with no `…`). A command longer than that is still approved without its tail. Reported to
  the owner of `state.zig`; the renderer already shows every byte it is given and marks its own cuts.
- **Approval on 24-line terminals (U1).** The centered modal dims one row under itself, so it may be at most
  `rows - 2*(footer+2) - 1` tall; the reserved deny-note row is kept. That leaves two target rows at 24 lines and four
  from about 28 lines. A cut is always marked with `…`.
- **Markdown URL wrap (U6)** belongs to `layout.zig`/`markdown.zig` (perf worker).
