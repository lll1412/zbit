# zbit Local Engineering Handbook (AGENTS.md)

This directory contains `zbit`, a high-performance Zig `0.17.1` coding agent harness.
All changes MUST obey the architectural invariants below, enforced mechanically by `zig build check-arch`.
See [docs/DESIGN.md](docs/DESIGN.md) for the full architecture specification, protocol contracts, and confirmed ADRs.

## 1. Strictly Acyclic 10-File Architecture (`src/`)

Allowed internal imports (reverse imports and cycles are forbidden):
- `mem.zig` -> `(none; std / builtin only)`
- `store.zig` -> `mem.zig`
- `net.zig` -> `mem.zig`
- `llm.zig` -> `net.zig`, `mem.zig`
- `tools.zig` -> `store.zig`, `mem.zig`
- `ext.zig` -> `net.zig`, `mem.zig`
- `agent.zig` -> `llm.zig`, `tools.zig`, `ext.zig`, `store.zig`, `mem.zig`
- `serve.zig` -> `agent.zig`, `store.zig`, `net.zig`, `mem.zig`
- `tui.zig` -> `serve.zig`, `mem.zig`, `vaxis` (**NEVER** `agent.zig`, `llm.zig`, `tools.zig`, `ext.zig`, `store.zig`, `net.zig`)
- `main.zig` -> `tui.zig`, `serve.zig`, `agent.zig`, `ext.zig`, `tools.zig`, `llm.zig`, `store.zig`, `net.zig`, `mem.zig`, `vaxis`

## 2. File Layout & `pub` Boundary

- Every file in `src/` starts with a module boundary header and organizes sections with:
  `// ════════════════ § 1 公共 API ════════════════`
  `// ════════════════ § 2 ... ════════════════`
- Top-level `pub ` declarations are **ONLY** allowed in `§ 1 公共 API`. No top-level `pub ` may appear after `§ 2` begins.
- Every cross-module slice or pointer parameter/return must document ownership (`borrowed_in_cb`, `copied_by_callee`, `owned_transfer`, or `immutable_shared`).

## 3. Zig 0.17.1 & 5-Tier Memory Rules

- Entry point: `pub fn main(init: std.process.Init) !void`. Pass `io: std.Io` and `std.mem.Allocator` explicitly.
- Containers: `std.ArrayList(T) = .empty`; allocation formatting via `gpa.print(...)`; leak checks via `std.heap.SafeAllocator` / `std.testing.allocator`.
- Linux syscalls (`flock`, `socketpair`, `pidfd_open`, `pidfd_send_signal`) come from `std.os.linux` and decode errno via `std.os.linux.errno`.
- L0 (`smp_allocator`/`SafeAllocator`) -> L1 (`SegmentStore` 1MB append-only, immutable pointers) -> L2 (heap-pinned `ArenaAllocator`, `retain_with_limit`) -> L3 (worker arena + `BoundedOutput`) -> L4 (fixed buffers, zero allocation in SSE hot loop).
- **Banned APIs** (rejected by `check-arch`): `Io.Group.async` (use `Io.Group.concurrent`), `Threaded.Child.kill` (use `JobManager` `-pgid`), `DebugAllocator`, `fmt.allocPrint`, and `.mmap(` in `tools.zig` (chunked reads avoid `SIGBUS` on active workspace files).

## 4. Mandatory Verification Commands

Run before concluding any milestone:
```bash
/home/l/.local/bin/zig build check-arch
/home/l/.local/bin/zig build test -Doptimize=Debug
/home/l/.local/bin/zig build test-dst -Doptimize=Debug
/home/l/.local/bin/zig build test-golden -Doptimize=Debug
/home/l/.local/bin/zig build test-e2e -Doptimize=Debug
/home/l/.local/bin/zig build test-pty
/home/l/.local/bin/zig build test-all -Doptimize=Debug
```
