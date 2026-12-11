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

Options: `--version TAG`, `--dir PATH` (default `~/.local/bin`), `--repo OWNER/REPO`, `--from-source`.

### Self-Update (`zbit update`)

```bash
zbit update --check            # Check if a newer GitHub Release exists
zbit update                    # Download, verify SHA-256, and atomically update zbit
zbit update --version v0.1.0   # Install a specific tag (--force to reinstall)
```

For private repositories, `zbit update` automatically reads `GITHUB_TOKEN`, `GH_TOKEN`, or `gh auth token`.

## Architecture (`src/`)

1. `mem.zig` — Pure RAM L0–L4 allocators, heap-pinned arenas, 1MB `SegmentStore`, `RingBuffer`, `BoundedOutput`, `CountingAllocator`
2. `store.zig` — `FlockGuard`, atomic `BlobStore` (`fsync -> replace -> dir fsync`), canonical IR `WalWriter`/`WalReader` + CRC32 + Group-Commit
3. `net.zig` — `ConnPool` (`std.http.Client` & socket timeouts), `UnixSocketPair` (`AF_UNIX` `socketpair`), zero-alloc `SseScanner`
4. `llm.zig` — `SendPart` request encoder, OpenAI Chat Completions streaming, `/v1/models` discovery, retry/backoff & usage tracker
5. `tools.zig` — `Registry`, `JobManager` (`pgid=0`), `Scheduler`, chunked `read` (NUL binary check + `FileReadState`), `grep`/`find`, `edit`/`write`, `todo`, `ask_user_question`
6. `ext.zig` — Trust/policy gate (`ask`/`auto`/`full_access`), two-tier config merge, rule hooks, `SKILL.md` index & on-demand loader
7. `agent.zig` — Single-writer Session actor (`Io.Group.concurrent`), WAL turn state machine, context governance, `LoopGuard`
8. `serve.zig` — JSON-RPC 2.0 server & client (`UnixSocketPair`, stdio, headless)
9. `tui.zig` + `tui/*.zig` — `libvaxis` terminal client facade (`theme`, `markdown`, `composer`, `state`, `rpc`, `layout`, `input`, `render`, `tests`) (`serve.Client` only; enforced across 19 modules by AST-level `zig build check-arch`)
10. `main.zig` — CLI dispatch, trust/handshake sequencing, `UnixSocketPair` TUI launch, and `zbit update` self-updater

## Documentation, Tests & Benchmarks

- [docs/DESIGN.md](docs/DESIGN.md) — Authoritative architecture spec, memory/WAL/KV contracts, ADRs, and Stage 2 roadmap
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
