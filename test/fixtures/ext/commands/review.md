---
name: review
description: Review staged or specified files for architecture and memory safety
---
Perform a focused code review on: $ARGUMENTS

Check:
1. Acyclic imports and `§ 1` pub boundary.
2. Proper `errdefer` / `defer` cleanup on all allocations.
3. No banned APIs or blocking I/O under locks.
