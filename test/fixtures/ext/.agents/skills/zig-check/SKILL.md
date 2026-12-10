---
name: zig-check
description: Run Zig 0.17.1 build, check-arch, and unit test verification workflow
---
# Zig Check Skill Body

This body MUST NOT be pre-inlined into the L0 `<skills>` index.
It should only be loaded on-demand via `readSkill` into L1 tail.

Steps:
1. Run `zig build check-arch`.
2. Run `zig build test -Doptimize=Debug`.
