# zbit

High-performance Zig `0.17.1` coding agent harness with 5-tier memory management, durable WAL + `flock`, OpenAI-compatible SSE streaming, unified `serve` JSON-RPC 2.0 hub, and `libvaxis` TUI.

## Architecture (`src/`)

1. `mem.zig` — Pure RAM L0–L4 allocators, heap-pinned arenas, 1MB `SegmentStore`, `RingBuffer`, `BoundedOutput`, `CountingAllocator`
2. `store.zig` — `FlockGuard`, atomic `BlobStore` (`fsync -> replace -> dir fsync`), canonical IR `WalWriter`/`WalReader` + CRC32
3. `net.zig` — `ConnPool` (`std.http.Client`), `UnixSocketPair` (`AF_UNIX` `socketpair`), zero-alloc `SseScanner`
4. `llm.zig` — `SendPart` request encoder, OpenAI Chat Completions streaming & usage tracker
5. `tools.zig` — `Registry`, `JobManager` (`pgid=0`), `Scheduler`, chunked `read` (NUL binary check + `FileReadState`), `grep`/`find`, `edit`/`write`
6. `ext.zig` — Trust/policy gate, rule hooks, `SKILL.md` index & on-demand loader
7. `agent.zig` — Single-writer Session actor (`Io.Group.concurrent`), WAL turn state machine, context governance
8. `serve.zig` — JSON-RPC 2.0 server & client (`UnixSocketPair`, stdio, headless)
9. `tui.zig` — `libvaxis` terminal client + ANSI sanitizer (`serve.Client` only)
10. `main.zig` — CLI dispatch, trust/handshake sequencing, `UnixSocketPair` TUI launch

## Build & Verify

```bash
/home/l/.local/bin/zig build check-arch
/home/l/.local/bin/zig build test -Doptimize=Debug
/home/l/.local/bin/zig build test-e2e -Doptimize=Debug
/home/l/.local/bin/zig build -Doptimize=ReleaseFast
```
