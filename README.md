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
zbit update v0.4.0 --force     # Install or reinstall a specific release tag
```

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

| Key | Action |
| --- | --- |
| `Ctrl+B` | Toggle the wide-screen (`>= 120` cols) right session sidebar (Model/Context/Plan/Files Changed/Queue) |
| `Ctrl+O` | Toggle the latest Activity group (tools + thinking) |
| `Alt+Up` / `Alt+Down` | Block-focus mode: move between foldable blocks; `Enter`/`Space` toggles, `Esc` or any printable key exits |
| `Ctrl+G` | Edit the draft in `$VISUAL` / `$EDITOR` (fallback `vi`) |
| `Alt+Enter` | While a turn runs with a non-empty draft: send with the other queue mode (steer ↔ follow_up); otherwise newline |
| `Esc` (running) | Interrupt and move queued follow-ups back into the composer |
| `Ctrl+Q` | Queue focus/edit |
| `Ctrl+P` | Tabbed panel (`model`/`provider` pickers on `Enter`; live theme preview with `Esc` revert in theme picker) |
| Approval panel | `t` unified/split diff, `f` fullscreen preview, plus `y`/`a`/`n`/`d`/`Enter`/`Esc` |

Large pastes (>10 lines or >1000 bytes) show as `[paste #N +L lines]` (highlighted as inline pills) and expand on submit.

Config: `zbit config set tui.theme system|dark|light|tokyonight|catppuccin|gruvbox|nord` (default `system`: follows the terminal background via OSC 11 without painting a canvas; also supports `NO_COLOR=1`); `zbit config set tui.notify auto|osc9|bell|off` (default `auto`; notifies only while the terminal is unfocused, on turn finished / approval / question / error). View modes: `compact`, `normal`, `verbose`.

### OS Sandbox & Permissions

- **Permission modes** (`--permission-mode` / `permission_mode`):
  - `ask` — Mutating calls ask first; approved `bash` runs inside the OS workspace sandbox (`workspace_write`).
  - `auto` (default) — Workspace reads/writes and workspace-confined `bash` run directly inside the OS kernel sandbox without brittle shell-string heuristics; outside writes/truncation/symlinks hit kernel `EACCES`/`EPERM` unless explicitly approved via a one-shot `extra_write_roots` or `sandbox_unrestricted` grant.
  - `full_access` — Runs unrestricted (still respecting global `deny` rules and secret env scrubbing).
- **OS Sandbox enforcement** (`--sandbox-enforcement` / `zbit config set sandbox.enforcement auto|strict|off`, default `auto`):
  - Linux enforces Landlock ABI ≥ 3 (`zbit --internal-sandbox`) + `PR_SET_NO_NEW_PRIVS` + private `0700` `$TMPDIR`/`$XDG_CACHE_HOME` + credential env stripping; macOS enforces fixed parameterized Seatbelt profiles via `/usr/bin/sandbox-exec`.
  - Both `auto` and `strict` fail closed (`[SANDBOX_UNAVAILABLE]`) when kernel support is missing—never silently downgrading to unsandboxed execution. Run `zbit doctor --json` to probe host sandbox support.

### Trusted MCP Client (`mcp.enabled`)

- Disabled by default (`zbit config set mcp.enabled true` or toggle `mcp enabled` in `Ctrl+P -> Config`).
- Reads **only** the absolute user-level registry (`~/.config/zbit/mcp.json`, required file mode without `0o022` group/other write bits); project `.mcp.json` / `.zbit/mcp.json` and raw inline `env` secrets are rejected fail-closed (use `env_refs`).
- Exposes frozen L0 meta-tools `mcp_search` (local `0600` 9-tuple disk cache; `refresh=true` to re-discover) and `mcp_call` (checks `schema_hash` pre-spawn, ignores external `readOnlyHint` for authorization, writes WAL `outcome_unknown` on ambiguous crashes, reaps `-pgid` descendants). Run `/mcp` or `/reload` inside TUI.

## Documentation, Tests & Benchmarks

- [docs/DESIGN.md](docs/DESIGN.md) — Authoritative architecture spec, memory/WAL/KV contracts, ADRs, and Stage 2 roadmap
- [CONTRIBUTING.md](CONTRIBUTING.md) — Branching model, Conventional Commits, SemVer policy, local git hooks, and GitHub Actions CI/CD ([ci.yml](.github/workflows/ci.yml), [release.yml](.github/workflows/release.yml))
- [test/](test/) — Cross-module DST (`dst_suite.zig`), Golden Traces (`golden_suite.zig`), tracer (`e2e_tracer.zig`), and real PTY E2E (`tui_pty_e2e.py`)
- [bench/](bench/) — Microbenchmarks and comparison reports ([BASELINE_REPORT.md](bench/BASELINE_REPORT.md), [FX_COMPARISON.md](bench/FX_COMPARISON.md))

## Build & Verify

```bash
zig build check-arch
zig build test -Doptimize=Debug
zig build test-e2e -Doptimize=Debug
zig build test-all -Doptimize=Debug
zig build -Doptimize=ReleaseFast
```
