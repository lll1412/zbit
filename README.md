# zbit

High-performance Zig `0.17.1` coding agent harness with 5-tier memory management, durable WAL + `flock`, OpenAI-compatible SSE streaming, unified `serve` JSON-RPC 2.0 hub, and `libvaxis` TUI.

Full architecture specification, protocol contracts, and post-v12 Architecture Decision Records (ADRs) live in [docs/DESIGN.md](docs/DESIGN.md); local engineering guardrails are in [AGENTS.md](AGENTS.md).

## Install & Auto-Update

### Install (`install.sh`)

```bash
# Public repo:
curl -fsSL https://raw.githubusercontent.com/lll1412/zbit/main/install.sh | sh

# Private repo (uses GITHUB_TOKEN / GH_TOKEN or `gh auth token` automatically):
gh api repos/lll1412/zbit/contents/install.sh -H "Accept: application/vnd.github.raw" | sh

# Or build from source (Zig 0.17.1):
./install.sh --from-source
```

Options: `--version TAG`, `--dir PATH` (default `~/.local/bin`), `--repo OWNER/REPO`, `--from-source`. Prebuilt binaries are published for Linux (`x86_64`, `aarch64`) and macOS (`aarch64` Apple Silicon, `x86_64` Intel).

### Self-Update (`zbit update` / `-u`)

```bash
zbit -u --check                # Check if a newer GitHub Release exists
zbit update                    # Download, verify SHA-256, and atomically update zbit
zbit update v0.5.0 --force     # Install or reinstall a specific release tag
```

### First launch

Run `zbit`. On first launch, choose **Custom** for an OpenAI-compatible base URL or select DeepSeek or OpenAI for a preset URL. Enter the API key if needed. The terminal shows when Enter will use an environment key. It tests the model list before saving. Failed checks keep the form open for retry.

A single model is selected automatically. With multiple models, type to filter, use ↑/↓ to choose, then press Enter to save. If the server has no model list, check the address or enter an unverified model ID manually. Esc goes back or skips setup. Use `/provider` to return and `/model` to change models. A prompt supplied at launch stays in the editor until you send it. Sending without a provider reopens setup with the draft intact.

There is no default server. A saved URL, `ZBIT_ENDPOINT`, `ZBIT_BASE_URL`, `OPENAI_BASE_URL` or `--base-url` bypasses setup. Headless use requires a configured endpoint. To set one without starting the TUI, use `zbit provider add` as shown below.

### Multi-Provider & CLI Overview

```bash
zbit -v                        # Print version (`zbit version --verbose` for details)
zbit provider list             # List configured providers (`*` = active)
zbit provider add deepseek --base-url https://api.deepseek.com/v1 --api-key sk-... --default
zbit model list                # Discover /v1/models across all configured providers
zbit model use deepseek/deepseek-reasoner --effort high
zbit config                    # Show grouped configuration (`config set|get|unset|explain|path`)
zbit rpc                       # Stdio JSON-RPC 2.0 host
```

Providers are stored in `~/.config/zbit/config.json` (`"provider"`, `"providers"`) with per-provider secrets isolated in `0600` `~/.config/zbit/credentials.json` (`"providers"`). For private repositories, `zbit update` automatically reads `GITHUB_TOKEN`, `GH_TOKEN`, or `gh auth token`.

### Session recovery

Use an ID from `zbit session list` with `zbit --resume <ID>` or `zbit session resume <ID> -p "continue here"`. The subcommand also accepts a WAL path. Use `session inspect <PATH> --json` for a read-only check. Recovery only repairs a torn final record after a verified prefix. It rejects a nonempty file without a complete valid record. Child logs cannot be resumed as root sessions, even if moved.

Use `zbit run --no-save` for a fresh disposable turn. Using `--no-save` interactively or with `--resume` or `--continue` is rejected before inference. The CLI rejects `--fork` until independent session copies are supported. In the TUI, `/fork` and `/rewind` open the same rewind workflow.

### RPC session boundaries

Wait for `done` before switching. Finish or stop active background jobs and delegated work, including work in child sessions. Successful `session/new` and `session/resume` invalidate previous subscriptions and clear transient state, completed jobs and retry receipts. Refresh the transcript and subscribe again. A failed switch keeps the active session.

Each session keeps all live jobs and the 64 most recently completed jobs. A job counts as complete after the process exits and both output streams drain. Expired job IDs are no longer available to `job` or `jobs/list`. Job IDs continue increasing across session switches.

`job(action="kill")` reports success only after a termination signal ends the job and both streams drain. An exit that already happened returns `JOB_ALREADY_EXITED`. If cancellation cannot be confirmed within the 400 ms drain window, `JOB_CANCEL_PENDING` leaves the job available for `tail` and `wait`. The `jobs/kill` RPC sets `killed` to `true` only for confirmed cancellation.

On Linux, cancellation also checks up to 64 descendants for separate process groups using procfs and temporary pidfds. A detached or inaccessible process can outlive the job. Other platforms signal the original process group.

Event replay and retry responses each retain at most 4,096 entries or 8 MiB of payload. For an expired event cursor (`-32010`), call `initialize`, refresh `session/messages` and resubscribe from `snapshot_at_seq`. Use unique `client_op_id` values. An expired response or an exhausted 65,536-ID session budget returns `-32012`. Check the result before sending another request. The limits apply to transient RPC data. The conversation remains in its WAL.

## Architecture (`src/`)

1. `mem.zig` — Pure RAM L0–L4 allocators, heap-pinned arenas, 1MB `SegmentStore`, `RingBuffer`, `BoundedOutput`, `CountingAllocator`
2. `store.zig` — `FlockGuard`, atomic `BlobStore` (`fsync -> replace -> dir fsync`), canonical IR `WalWriter`/`WalReader` + CRC32 + Group-Commit
3. `net.zig` — `ConnPool` (`std.http.Client` & socket timeouts), `UnixSocketPair` (`AF_UNIX` `socketpair`), zero-alloc `SseScanner`
4. `llm.zig` — `SendPart` request encoder, OpenAI Chat Completions streaming, `/v1/models` discovery, retry/backoff & usage tracker
5. `tools.zig` — `Registry`, `JobManager` (`pgid=0`), `Scheduler`, chunked `read` (NUL binary check + `FileReadState`), `grep`/`find`, `edit`/`write`, `todo`, `ask_user_question`
6. `ext.zig` — Policy lock & permission baseline (`ask`/`auto`/`full_access`), two-tier config merge, rule hooks, `SKILL.md` index & on-demand loader
7. `agent.zig` — Single-writer Session actor (`Io.Group.concurrent`), WAL turn state machine, context governance, `LoopGuard`
8. `serve.zig` — JSON-RPC 2.0 server & client (`UnixSocketPair`, stdio, headless)
9. `tui.zig` + `tui/*.zig` — `libvaxis` terminal client facade (`theme`, `markdown`, `composer`, `state`, `rpc`, `layout`, `input`, `render`, `diff`, `chrome`, `chrome_data`, `sidebar`, `chrome_tests`, `tests`) (`serve.Client` only; enforced across 24 modules by AST-level `zig build check-arch`)
10. `main.zig` — CLI dispatch, session setup, `UnixSocketPair` TUI launch, and `zbit update` self-updater

### TUI keys & config

Run `zig build test-pty -Doptimize=Debug` to exercise the real TUI in a pseudo-terminal against a local mock SSE server. The suite uses isolated settings and checks live language changes, Unicode drafts, saved preferences and terminal cleanup. It also compares the default screen before and after closing a panel, checks that rapid resizing preserves a wide-character draft without a separate screen erase, resizes across the sidebar threshold, and verifies the full prompt and decoded image bytes at the HTTP endpoint. Set `ZBIT_PTY_SNAPSHOTS` to a directory to save the fixture’s terminal cells for review.

The terminal sleeps when idle. Waiting animations update about nine times per second. Streaming output, wheel scrolling and resizing share a 60 Hz target. If rendering stays expensive, the target drops to 30 Hz until frame times recover. Keyboard input and clicks get immediate feedback. With **Smooth output** enabled, large text bursts appear in smaller steps, including the last line of a completed response. Turn it off in Appearance and motion to display each frame's available text together.

A new session starts with the original five-line gradient `ZBIT` wordmark above a centered first draft. The input area uses the terminal canvas between two horizontal rules. The line below shows permission mode, model and, when supported, reasoning effort in that order. With multiple providers the model includes a provider prefix when it fits. The row below shows the workspace, the Git branch detected at startup when available, and shortcuts for files, commands and settings. Press @ to reference a file, / to search or Ctrl+P to adjust settings. Esc returns to the draft.

Settings open in the same centered overlay on the home screen and in a conversation. Settings, image previews, approval prompts and questions use a solid panel over a muted backdrop. The theme supplies both colors, so the effect works even when the terminal ignores dim text. With colors disabled or while waiting for the terminal background color, a thin border outlines the panel. Press Esc to leave settings and return to the same draft and cursor position. Command and file suggestions stay attached to the draft and leave the rest of the screen at normal contrast.

After the first message the composer spans the full width. Sent prompts have a tinted background. Click the model line to open settings. On narrow screens the model stays on its own line above the metrics, so typing and temporary notices keep both in place. The sidebar shares only the transcript area. The conversation column is centered and capped at 104 cells in comfortable mode. The workbench follows the terminal locale (`LC_ALL`, `LC_MESSAGES`, `LANGUAGE`, then `LANG`). Chinese locales use Simplified Chinese. Other locales default to English. Press Ctrl+P, then a, then move down to **Language**. Press ← or → to switch between 简体中文 and English. An explicit choice persists across restarts. Run `zbit config unset tui.language` to follow the system again. The CLI equivalents are `zbit config set tui.language en` and `zbit config set tui.language zh`. Commands, identifiers, user messages, model responses and raw tool output keep their original text. The sidebar starts hidden. Use `ZBIT_FOCUS=0 zbit` to start the previous layout. The new layout saves timeline preferences in `timeline-focus.json` alongside the previous `timeline.json`.

The bottom row uses » for decode speed in tok/s, a filling circle (○ ◔ ◑ ◕ ●) for context use, and ↺ for the percentage of prompt tokens reused from cache. Click the metrics or run `/context` for a labeled breakdown. Press Ctrl+P then a to toggle **Code line numbers** in Appearance. They default to on. The CLI equivalent is `zbit config set tui.code_line_numbers off` (or `on`). Hiding them reflows fenced code and keeps the frame. Diff reviews always retain the old and new file positions.

**Input cursor.** Press Ctrl+P then a. Select **Cursor shape** or **Blink cursor** and use ←→ to change it. The sample in the selected settings row shows the cursor inside the word `zbit`. The default is a blinking beam. For a steady underline, run `zbit config set tui.cursor_shape underline` and `zbit config set tui.cursor_blink off`. Shapes are `beam`, `block` and `underline`. On terminals that support OSC 12 the cursor uses the selected theme's primary text color. In System mode ZBIT keeps the terminal cursor unless its reported color is hard to see against the background. ZBIT restores the reported color, or requests the terminal default, when it exits or opens an external editor. The terminal controls blinking.

With mouse input enabled, click in the draft to move the caret. Click **@ Files** or **/ Commands** to open a list. Clicking a command completes it just like Tab. Press Enter to confirm. Click a row to select a provider, answer, approval decision or rewind target. Click Enter in the footer or press Enter to continue. Selecting an approval row alone never grants permission. Use Ctrl+click to open a link. Click a changed-file summary to review the diff when one is available. On supporting terminals the pointer changes to an I-beam over text and a hand over actions.

**Settings.** Ctrl+P opens a single list divided into Models and context, Appearance and motion, Input and notifications, and Permissions and extensions. Use ↑↓ or Tab to move between settings. Section headings are skipped. Press a to jump to Theme, or t to preview the timeline. Esc closes the list.

**Changing a value.** On rows marked ‹  › use ←→ or click an arrow to change and save the value in place. This includes Approvals, Command sandbox and MCP client. Enter or a click on the label still opens the full list. Use ↑↓ or click an option to preview, Enter to apply and Esc to cancel. A timeline preview shows the same example conversation with different levels of detail, even before the first message. Custom timeline options remain in effect until a preset is applied.

**Models and context.** Use ←→ on Model to switch between discovered provider/model pairs in discovery order. The service checks the selection before saving it. Press Enter to search, or r to refresh. Context compression can run automatically near the context limit or manually with /compact.

Type `/` in an empty draft to search by name, purpose or shortcut. Type `@` at a word boundary to reference a file or skill. The list opens immediately above the same composer, with up to nine matches. The first draft stays centered as you filter, and the composer stays full-width after the first message. Press Tab or click to complete a name. Enter inserts a reference without sending your message. Esc dismisses references and keeps the draft.

**Find an action.** Type `/` to browse common commands. Search by name, shortcut or purpose in either language. Try `/width`, `/全宽`, `/语言`, `/图片`, `/Ctrl+B` or `/cache`. Results stay in ASCII order. The best match gets initial focus. Use ↑↓ or the wheel to change the selection. Closing a page opened from a keyword restores the query. Closing a complete command such as `/help` clears it. Unrecognized command searches require a second Enter before sending the text to a model. Esc cancels.

**Timeline.** Select Timeline in Ctrl+P, press Ctrl+P then t, or run `/timeline`. All three open the same editor. Use ↑↓ to move, ←→ to change a value and Space to expand Tools & thinking. On those rows, v toggles visibility, g toggles grouping and f toggles folding when available. Click a displayed toggle to change it. On wide terminals the right side previews the result. Press u to undo changes, r to preview defaults, Enter to save or Esc to cancel. To use the full conversation column, search `/width`, select Wide and press Enter.

**Theme.** Press Enter on `/theme` for a preview or add a space for argument completion. Theme names follow the interface language. Command arguments such as `/theme dark` retain their stable names. Use `/config explain tui.theme` to inspect the current value and its source.

**Interrupted tools.** If a tool's outcome is unknown, check the actual file or external system. Open `/reconcile` to inspect calls one at a time. Use ↑↓ to select a call, Enter to review it and y to record a verified result. Esc cancels. `/reconcile <call_id> [note]` preselects a call and still requires confirmation. Verification never reruns the tool. Writes remain blocked until all pending calls have been checked.

Choose a path with @ and press Enter once to insert it. A path containing spaces becomes `@"assets/report daily.md"`, so the selection stays intact when you edit, queue or recall a draft. Use Backspace immediately after an inserted reference to remove it. Bracketed paste preserves lines, normalizing CRLF and CR to LF.

**Reference exclusions.** Completion, file attachment and workspace image preview share the same filter. ZBIT checks the path again before reading a file. It skips symlinks and built-in exclusions such as .git, .zbit, node_modules and build outputs. Starting at the workspace root it reads .git/info/exclude and nested .gitignore, .ignore, .rgignore and .zbitignore files. Common patterns include directory names with a trailing slash, rooted paths, *, ?, character ranges, ** and ! exceptions. An excluded directory is skipped entirely.

Add a files.exclude array to the global config.json or the project's .zbit/config.json to exclude additional paths from references. Both lists apply, including to manually typed paths. For example, this configuration excludes local secrets and generated files.

```json
{"files":{"exclude":["**/*.private","generated/"]}}
```

These settings affect @ references. Configure tool permissions separately.

### Image attachments

Select a workspace PNG, JPEG, GIF or WebP with @, or paste a single existing workspace image path. Ctrl+V imports PNG bytes from a graphical clipboard through `wl-paste` or `xclip`. Your terminal's usual paste shortcut still handles text. Use Alt+I to preview the image at the cursor, the last image in the draft or the latest local Markdown image. Esc closes the preview. Kitty graphics displays PNGs directly. Linux terminals can also show a first-frame thumbnail with @ffmpeg`. No remote image is fetched.

Images are sent to the selected provider as embedded data when you send the message. Use a vision-capable model. The limits are 4 images, 4 MiB each, 8 MiB per message and 24 MiB across active history. Queue image follow-ups instead of steering a running reply. Private blobs back accepted messages even if the originals change. Removing a draft reference prevents it from being sent. Clipboard import writes a private blob immediately and its draft handle lasts for the latest 64 imports in the running session.

### Terminal appearance

To match the browser prototype, use OpenMono Regular with SemiBold for bold, a double-width CJK fallback, zero letter spacing, ligatures off and a line height near 1.45 times the font size (about 20 px at 14 px). The terminal emulator controls these settings. Select `/theme dark` for a repeatable comparison at 120 × 32. System mode uses the reported background and falls back to dark when the terminal does not answer OSC 11.

The optional [Kitty profile](contrib/kitty-openmono.conf) uses OpenMono for the whole terminal, including code and controls. Install the OpenMono faces on the machine displaying the window, build with `zig build -Doptimize=ReleaseFast` and run `./contrib/zbit-openmono` from a graphical session. The launcher uses [Kitty's per-launch configuration](https://sw.kovidgoyal.net/kitty/invocation/#cmdoption-kitty-config) and leaves your normal terminal preferences intact. For SSH, use the profile on the client or select OpenMono there. Keep a double-width CJK font installed for Chinese.

In Ctrl+P use the wheel to browse a picker, Enter to confirm and Esc to restore the previous selection. The keyboard arrows wrap at the ends of the theme list. The wheel stops at either end.

To measure the current workbench at 120 × 32, run `zig build bench -Doptimize=ReleaseFast -- --tui-focus --json` or use `--tui-settings` to move the selection on every frame. Both exercise 100 and 1,000 turns with metrics and a warm row cache. `--tui-only` retains the original 80 × 24 workload. These benchmarks time rendering into memory, excluding the terminal emulator and model.

| Key | Action |
| --- | --- |
| `Ctrl+B` | Toggle the wide-screen (`>= 120` cols) right session sidebar with the current plan, changed files, queued messages, running jobs and usage |
| `Ctrl+O` | Expand all steps, collapse all, then restore previous folds |
| `Alt+Up` / `Alt+Down` | Block-focus mode: move between foldable blocks; `Enter`/`Space` toggles, `Esc` or any printable key exits |
| `Ctrl+V` | Attach a clipboard PNG |
| `Alt+I` | Preview a local image, then Esc to return |
| `Ctrl+G` | Edit the draft in `$VISUAL` / `$EDITOR` (fallback `vi`) |
| `Alt+Enter` | While a turn runs with a non-empty draft: send with the other queue mode (steer ↔ follow_up); otherwise newline |
| `Esc` (running) | Interrupt and move queued follow-ups back into the composer |
| `Ctrl+S` | Stash, retrieve or swap a draft, including its cursor and paste references |
| `Ctrl+R` | Recall a failed request into an empty composer for editing |
| `Ctrl+Q` | Select queued messages with the arrows. Enter edits, Alt+Enter steers a running turn, Del then Enter removes, Ctrl+Z undoes the last removal |
| `Ctrl+D` | Open the diff from the changed-file summary. Left/right selects a change and up/down scrolls |
| `/rewind` | Choose a turn. Where file snapshots exist, choose conversation, files, or both. Review and confirm. Press r to recheck conflicts |
| `Ctrl+P` | Use ↑↓ or Tab to choose a row, ←→ to change it, Enter to open it and Esc to go back. Press t to edit the timeline |
| `Ctrl+P`, `a` | Jump to Appearance. Use ↑↓ to select a setting and ←→ to change it |
| `/context` | Inspect context, cache and decoding per turn. Left/right switches turns |
| Approval panel | `t` unified/split diff, `f` fullscreen preview, plus `y`/`a`/`n`/`d`/`Enter`/`Esc` |

The settings menu groups model, reasoning and providers together. Theme, timeline and appearance follow, then behavior and permissions. Use /jobs for background work, /status for runtime details and /help for shortcuts.

**Selecting a model.** Press Enter on `/model` or choose **Model** in Ctrl+P. Search by provider or model name. Ctrl+F cycles through enabled providers and the full list. Press * to toggle a favorite or Ctrl+R to refresh. The list places favorites and recently used models first. ZBIT saves these preferences per provider and model in `model-picker.json`. Enter checks the selected service's model list before switching. If that check fails, the previous selection stays active. Services without a model list can use a manually confirmed ID. A successful list check does not test chat generation.

**Managing connections.** Open `/provider` or choose **Providers** in Ctrl+P. Add a provider with a unique ID or open an existing entry to edit its URL and key, test and refresh its models, or change its display name. Renaming keeps the ID used by commands and credentials. Adding another service keeps the current selection. Switch to another provider's model before disabling or removing the active provider. Disabled providers are skipped during discovery.

Theme is the only palette setting in Appearance and motion. System follows the terminal's background (OSC 11). Without a reply it inherits the terminal foreground and background. All other themes use their own colors. Existing `tui.color_scheme` entries are ignored and can be removed. Set `tui.shimmer` to `false` to disable animated highlights and spinner motion. Set `tui.smooth_timeline` to `false` to show incoming text immediately. Both default to `true`. These options only affect display. Configure fonts, zoom and rendering in your terminal emulator.

The bottom line keeps the current decode rate, context use and cache hit rate in fixed columns. Open settings without shifting the conversation. Click the bottom metrics or run `/context` for a labeled breakdown by turn. A tilde marks estimates. A dash means the value is unavailable. The decode rate aggregates model calls within the turn, excluding tool and approval waits. Context reflects the most recent prompt, while cache hit rate is weighted by reported prompt tokens. Older sessions may lack per-turn timing. The action icon identifies each task. The adjacent spinner stops during approval and questions. Turn off animated highlights under Ctrl+P then a, or set NO_COLOR for a static display.

File restoration only covers existing files with recorded pre-edit snapshots. The preview shows a sample changed line and prioritizes conflicting files. Restoring checks the edit chain, snapshot integrity and the current file digest. Each replacement is atomic. A late failure can leave a multi-file restore partially applied.

Large pastes (>10 lines or >1000 bytes) show as `[paste #N +L lines]` (highlighted as inline pills) and expand on submit.

Config: `zbit config set tui.theme system|dark|light|tokyonight|catppuccin|gruvbox|nord` (default `system`: follows the terminal background via OSC 11 without painting a canvas; also supports `NO_COLOR=1`); `zbit config set tui.notify auto|osc9|bell|off` (default `auto`; notifies only while the terminal is unfocused, on turn finished / approval / question / error). View modes: `compact`, `normal`, `verbose`.

### OS Sandbox & Permissions

- **Permission modes** (`--permission-mode` / `permission_mode`):
  - `ask` — Mutating calls ask first; approved `bash` runs inside the OS workspace sandbox (`workspace_write`).
  - `auto` (default) — Workspace reads/writes and workspace-confined `bash` run directly inside the OS kernel sandbox without brittle shell-string heuristics; outside writes/truncation/symlinks hit kernel `EACCES`/`EPERM` unless explicitly approved via a one-shot `extra_write_roots` or `sandbox_unrestricted` grant.
  - `full_access` — Runs unrestricted (still respecting global `deny` rules and secret env scrubbing).
- **OS Sandbox enforcement** (`--sandbox-enforcement` / `zbit config set sandbox.enforcement auto|strict|off`, default `auto`):
  - Linux enforces Landlock ABI ≥ 3 (`zbit --internal-sandbox`) + `PR_SET_NO_NEW_PRIVS` + private `0700` `$TMPDIR`/`$XDG_CACHE_HOME` + credential env stripping; macOS enforces fixed parameterized Seatbelt profiles via `/usr/bin/sandbox-exec`.
  - Approvals determine when ZBIT asks before an action. Command sandbox controls OS isolation for restricted shell commands. When isolation is unavailable, strict refuses the command and auto requires explicit one-time approval to run without isolation. Off disables OS isolation. Run `zbit doctor --json` to probe host sandbox support.

### Trusted MCP Client (`mcp.enabled`)

- Disabled by default (`zbit config set mcp.enabled true` or toggle **MCP client** in Ctrl+P).
- Reads **only** the absolute user-level registry (`~/.config/zbit/mcp.json`, required file mode without `0o022` group/other write bits); project `.mcp.json` / `.zbit/mcp.json` and raw inline `env` secrets are rejected fail-closed (use `env_refs`).
- Exposes frozen L0 meta-tools `mcp_search` (local `0600` 9-tuple disk cache; `refresh=true` to re-discover) and `mcp_call` (checks `schema_hash` pre-spawn, ignores external `readOnlyHint` for authorization, writes WAL `outcome_unknown` on ambiguous crashes, reaps `-pgid` descendants). Run `/mcp` or `/reload` inside TUI.

## Documentation, Tests & Benchmarks

- [Capability inventory](docs/CAPABILITIES.md) — available features, partial implementations and roadmap
- [Acceptance matrix](test/ACCEPTANCE.md) — covered flows, gaps and multi-agent scenarios
- [Performance and soak tests](bench/README.md) — isolated mock runs, comparison and limits
- [docs/DESIGN.md](docs/DESIGN.md) — Authoritative architecture spec, memory/WAL/KV contracts, ADRs, and Stage 2 roadmap
- [CONTRIBUTING.md](CONTRIBUTING.md) — Branching model, Conventional Commits, SemVer policy, local git hooks, and GitHub Actions CI/CD ([ci.yml](.github/workflows/ci.yml), [release.yml](.github/workflows/release.yml))
- [test/](test/) — Cross-module DST (`dst_suite.zig`), Golden Traces (`golden_suite.zig`), tracer (`e2e_tracer.zig`), and real PTY E2E (`tui_pty_e2e.py`)
- [bench/](bench/) — Historical reports ([BASELINE_REPORT.md](bench/BASELINE_REPORT.md), [FX_COMPARISON.md](bench/FX_COMPARISON.md))

## Build & Verify

```bash
zig build check-arch
zig build test -Doptimize=Debug
zig build test-e2e -Doptimize=Debug
zig build test-quality -Doptimize=Debug
zig build test-all -Doptimize=Debug
zig build -Doptimize=ReleaseFast
```
