# zbit Local Engineering Handbook (AGENTS.md)

Zbit is a terminal coding agent. See [CONTRIBUTING.md](CONTRIBUTING.md) for build instructions and toolchain requirements.
All changes MUST obey the architectural invariants below, enforced mechanically by `zig build check-arch`.
See [docs/DESIGN.md](docs/DESIGN.md) for the full architecture specification, protocol contracts, and confirmed ADRs.

## 1. Strictly Acyclic 10-File Core Architecture & TUI Facade (`src/`)

Allowed internal imports (reverse imports and cycles are forbidden):
- `mem.zig` -> `(none; std / builtin only)`
- `store.zig` -> `mem.zig`
- `net.zig` -> `mem.zig`
- `llm.zig` -> `net.zig`, `mem.zig`
- `tools.zig` -> `store.zig`, `mem.zig`
- `ext.zig` -> `net.zig`, `mem.zig`
- `agent.zig` -> `llm.zig`, `tools.zig`, `ext.zig`, `store.zig`, `mem.zig`
- `serve.zig` -> `agent.zig`, `store.zig`, `net.zig`, `mem.zig`
- `tui.zig` -> `serve.zig`, `mem.zig`, `vaxis`, and internal `tui/*.zig` (**NEVER** `agent.zig`, `llm.zig`, `tools.zig`, `ext.zig`, `store.zig`, `net.zig`)
- `main.zig` -> `tui.zig`, `serve.zig`, `agent.zig`, `ext.zig`, `tools.zig`, `llm.zig`, `store.zig`, `net.zig`, `mem.zig`, `vaxis`

Encapsulated `src/tui/*.zig` submodules (behind the `src/tui.zig` facade; external modules must NEVER import `tui/*.zig` directly):
- `tui/theme.zig` -> `(std, vaxis only)`
- `tui/markdown.zig` -> `theme.zig`
- `tui/composer.zig` -> `theme.zig`
- `tui/chrome_data.zig` -> `(std only)` (notify modes/escape bytes, focus, system-theme probe result, todo list, version)
- `tui/chrome.zig` -> `vaxis`, `theme.zig`, `state.zig`, `chrome_data.zig` (welcome screen, todo/queue pill row, status-tab Plan section)
- `tui/sidebar.zig` -> `vaxis`, `theme.zig`, `state.zig`, `chrome_data.zig` (collapsible wide-screen right sidebar, top session header)
- `tui/diff.zig` -> `vaxis`, `theme.zig`
- `tui/state.zig` -> `theme.zig`, `markdown.zig`, `composer.zig`, `diff.zig`, `chrome_data.zig`, `vaxis`
- `tui/rpc.zig` -> `../serve.zig`, `theme.zig`, `markdown.zig`, `composer.zig`, `state.zig`, `chrome_data.zig`
- `tui/layout.zig` -> `../mem.zig`, `theme.zig`, `markdown.zig`, `composer.zig`, `state.zig`, `diff.zig`
- `tui/input.zig` -> `vaxis`, `../serve.zig`, `theme.zig`, `markdown.zig`, `composer.zig`, `state.zig`, `rpc.zig`, `layout.zig`
- `tui/render.zig` -> `vaxis`, `theme.zig`, `markdown.zig`, `composer.zig`, `state.zig`, `layout.zig`, `diff.zig`, `chrome.zig`, `sidebar.zig`
- `tui/chrome_tests.zig` -> `vaxis`, `../serve.zig`, `theme.zig`, `state.zig`, `rpc.zig`, `input.zig`, `render.zig`, `chrome_data.zig`, `chrome.zig`, `sidebar.zig`
- `tui/fsm.zig` -> `(std only)` (abstract TUI state machine + exhaustive model checker; spec in `docs/TUI_FSM.md`, export `docs/tui_fsm.json`)
- `tui/tests.zig` -> `vaxis`, `../mem.zig`, `../serve.zig`, `fsm.zig`, and `tui/*` implementation submodules (no dependency on `../tui.zig`)

## 2. File Layout, AST Arch Gate & `pub` Boundary

- `check_arch.zig` parses all `.zig` files recursively under `src/` with `std.zig.Ast` against its module registry, failing on any unregistered `.zig` file, forbidden `@import`, top-level `pub` after `§ 2`, or banned API token sequences.
- Every top-level file in `src/` starts with a module boundary header and organizes sections with:
  `// ════════════════ § 1 公共 API ════════════════`
  `// ════════════════ § 2 ... ════════════════`
- In top-level `src/*.zig` files, top-level `pub ` declarations are **ONLY** allowed in `§ 1 公共 API`. No top-level `pub ` may appear after `§ 2` begins.
- Every cross-module slice or pointer parameter/return must document ownership (`borrowed_in_cb`, `copied_by_callee`, `owned_transfer`, or `immutable_shared`).

## 3. Memory ownership, I/O and resource lifetimes

- Entry point: `pub fn main(init: std.process.Init) !void`. Pass `io: std.Io` and `std.mem.Allocator` explicitly.
- Containers: `std.ArrayList(T) = .empty`; allocation formatting via `gpa.print(...)`; leak checks via `std.heap.SafeAllocator` / `std.testing.allocator`.
- Cross-platform POSIX syscalls (`flock`, `fsync`, `socketpair`, `fcntl`, `kill`) use `std.posix` / `std.posix.system` and `std.posix.errno` (Linux-only features such as `/proc/{pid}/stat` MUST be guarded at `comptime` with `builtin.os.tag == .linux`).
- L0 (`smp_allocator`/`SafeAllocator`) -> L1 (`SegmentStore` 1MB append-only, immutable pointers) -> L2 (heap-pinned `ArenaAllocator`, `retain_with_limit`) -> L3 (worker arena + `BoundedOutput`) -> L4 (fixed buffers, zero allocation in SSE hot loop).
- **Banned APIs** (rejected by `check-arch`): `Io.Group.async` (use `Io.Group.concurrent`), `Threaded.Child.kill` (use `JobManager` `-pgid`), `DebugAllocator`, `fmt.allocPrint`, and `.mmap(` in `tools.zig` (chunked reads avoid `SIGBUS` on active workspace files).

## 4. Mandatory Verification Commands

Run the unified check once before concluding a milestone.

```bash
zig build test-all -Doptimize=Debug
```

`build.zig` includes `check-arch`, `test`, `test-dst`, `test-golden`, `test-e2e`, and `test-pty` in `test-all`.
Use `zig build <step> -Doptimize=Debug` to run a specific check during development or diagnose a failure.

## 5. Git Branching, PR & Release Discipline

- Never develop features or fixes directly on `main`; use short-lived branches (`feat/<topic>`, `fix/<topic>`, `refactor/<topic>`, `ci/<topic>`, `docs/<topic>`, `release/vX.Y.Z`) and merge via PR after CI **and** automated review pass.
- Before merging ANY PR into `main`, MUST run `sh scripts/check-pr-ready.sh <PR_NUMBER>` and observe exit code `0` (confirms all CI checks are green, Codex review completed on the latest `HEAD` commit, and 0 unresolved findings/threads remain). After merge, verify the resulting `main` push CI run passes cleanly.
- Follow Conventional Commits (`<type>(<scope>)[!]: <summary>`) and SemVer `0.y.z` versioning.
- Keep Git Author/Committer strictly set to the current human developer (e.g. `lll1412 <920595557ljz@gmail.com>`; never set AI/agent/placeholder names like `zbit-integrator` or `*@local` as `user.name`/`user.email`). When crediting AI collaboration via `Co-authored-by:`, attribute the actual collaborating tool/agent (never unify all tools to a single name) and prefer each tool's native/default trailer format when supported.
- Keep versions synchronized across `build.zig.zon`, `src/main.zig`, `src/ext.zig`, and `src/tui/render.zig` (checked by `./scripts/check-version.sh`). Link the [README](README.md) to the latest release. If an example requires a specific release tag, check it during release preparation.
- Merge PRs per logical change; only cut a `release/vX.Y.Z` tag for user-facing milestones or hotfixes (never for docs/tests/CI/refactor-only PRs, and never without user approval).
- Full branching, hooks, CI, PR-vs-release policy, and automated release workflow rules live in [CONTRIBUTING.md](CONTRIBUTING.md).
