

## Optimization 1 — Incremental closed-prefix row cache for the active turn

### Root cause
`VisualRowCache` cached completed *prior* turns (`prefix_rows`), plus the unfinished partial line (`tail_rows`),
but whenever a newline committed inside the *active* turn (`committed_generation` bumped), `rebuildVisualRowCache`
reset `row_cache.arena` (`retain_with_limit = 512 KiB`) and re-laid out the entire active turn from `turn_start_li`
to `lines.len`. Once an assistant answer exceeded `512 KiB` of visual-row arena allocations (~256 KiB of markdown),
every committed line triggered 4 multi-megabyte heap allocations (~17 MB/frame at 80x24) and O(turn) inline parsing
and wrapping (5.4–5.6 ms/frame in-process; 21–23 % of a CPU core in a real PTY).

### Change
- Track an `edit_generation` counter in `MarkdownStreamState` that bumps only on in-place edits of already-committed
  lines or thinking segments (tool completion, thinking freeze, token attachment, rewind, prepend, reset), never on
  plain line appends.
- Maintain a closed-prefix segment (`stable_rows` / `stable_focus_items` in `VisualRowCache`) covering self-contained
  finished blocks `[turn_start_li, stable_end_li)` of the active turn once it reaches 16 lines. On each committed
  newline during streaming, `advanceStableRows` lays out only newly closed blocks and `rebuildVisualRowCache` lays
  out only the open tail `[stable_end_li, end_li)`.
- Also fix an off-by-one separator retention bug in `prefix_rows` incremental turn extension caught by the new
  400-step randomized full-vs-incremental `VisualRowCache` equivalence test.
- Add `bench/tui_screen_diff.py` (18 real-PTY views across 80x24, 120x40, 50x18: 18/18 row-for-row `IDENTICAL`).

### Before → After (median of 5 ReleaseFast runs + real PTY)

- **`stream_big_turn` (80x24, 1000 turns)**: wall p50 **`5612.0 µs → 34.2 µs` (164× faster)**, CPU p50 `5611.7 → 34.1 µs`,
  heap allocs/frame **`4 → 0`**, heap bytes/frame **`17,056,604 B → 0 B`**.
- **`stream_big_turn` (120x40, 1000 turns)**: wall p50 **`5253.9 µs → 72.8 µs` (72× faster)**, CPU p50 `5252.9 → 72.7 µs`,
  heap allocs/frame **`4 → 0`**, heap bytes/frame **`11,359,350 B → 0 B`**.
- **Normal `stream` (80x24 / 120x40, 1000 turns)**: wall p50 **`50.1 → 29.5 µs` (-41 %)** / **`93.9 → 67.8 µs` (-28 %)**;
  p95 tail **`145.7 → 36.1 µs` (4.0× lower)** / **`190.4 → 84.1 µs` (2.3× lower)**.
- **Real PTY `stream_long_answer` (20 s @ 8000 chars/s, last 5 s)**: CPU **`22.5 % → 2.3 %`** of a core at 80x24
  (**9.8× lower**) and **`21.0 % → 2.2 %`** at 120x40 (**9.5× lower**); `60.4 fps`, `0` late frames, `0` dropped frames.

| scenario | turns | size | wall p50 µs before → after | cpu p50 µs | heap allocs/frame | heap B/frame | term B p50 | cold ms |
| :-- | --: | :-- | :-- | :-- | :-- | :-- | :-- | :-- |
| idle | 10 | 80x24 | 21.9 → 20.7 | 21.8 → 20.6 | 0 → 0 | 0 → 0 | 0 → 0 | 0.15 → 0.12 |
| typing | 10 | 80x24 | 23.5 → 21.5 | 23.4 → 21.4 | 0 → 0 | 0 → 0 | 51 → 51 | 0.09 → 0.08 |
| scroll | 10 | 80x24 | 23.6 → 22.0 | 23.5 → 21.9 | 0 → 0 | 0 → 0 | 0 → 0 | 0.09 → 0.06 |
| stream | 10 | 80x24 | 50.9 → 29.4 | 50.8 → 29.2 | 0 → 0 | 0 → 0 | 1671 → 1671 | 0.07 → 0.07 |
| resize | 10 | 80x24 | 48.2 → 47.5 | 48.1 → 47.4 | 0 → 0 | 0 → 0 | 3008 → 3008 | 0.07 → 0.06 |
| stream_big_turn | 10 | 80x24 | 5452.2 → 34.1 | 5452.1 → 33.9 | 4 → 0 | 17056604 → 0 | 1725 → 1714 | 0.05 → 0.05 |
| idle | 10 | 120x40 | 47.2 → 48.9 | 47.0 → 48.8 | 0 → 0 | 0 → 0 | 0 → 0 | 0.12 → 0.11 |
| typing | 10 | 120x40 | 47.8 → 49.8 | 47.6 → 49.6 | 0 → 0 | 0 → 0 | 51 → 51 | 0.10 → 0.11 |
| scroll | 10 | 120x40 | 47.9 → 49.1 | 47.7 → 49.0 | 0 → 0 | 0 → 0 | 0 → 0 | 0.10 → 0.10 |
| stream | 10 | 120x40 | 87.6 → 67.9 | 87.5 → 67.7 | 0 → 0 | 0 → 0 | 4044 → 4044 | 0.10 → 0.12 |
| resize | 10 | 120x40 | 80.9 → 81.9 | 80.8 → 81.8 | 0 → 0 | 0 → 0 | 6828 → 6828 | 0.10 → 0.10 |
| stream_big_turn | 10 | 120x40 | 5129.3 → 73.1 | 5129.0 → 73.0 | 4 → 0 | 11359350 → 0 | 4090 → 4080 | 0.11 → 0.10 |
| idle | 100 | 80x24 | 21.5 → 21.6 | 21.3 → 21.5 | 0 → 0 | 0 → 0 | 0 → 0 | 0.18 → 0.18 |
| typing | 100 | 80x24 | 22.3 → 22.3 | 22.1 → 22.1 | 0 → 0 | 0 → 0 | 51 → 51 | 0.16 → 0.16 |
| scroll | 100 | 80x24 | 32.2 → 32.5 | 32.1 → 32.3 | 0 → 0 | 0 → 0 | 1601 → 1601 | 0.16 → 0.17 |
| stream | 100 | 80x24 | 49.9 → 29.6 | 49.7 → 29.5 | 0 → 0 | 0 → 0 | 1671 → 1671 | 0.16 → 0.16 |
| resize | 100 | 80x24 | 139.4 → 138.5 | 139.2 → 138.4 | 0 → 0 | 0 → 0 | 3008 → 3008 | 0.16 → 0.17 |
| stream_big_turn | 100 | 80x24 | 5535.7 → 34.0 | 5535.1 → 33.8 | 4 → 0 | 17056604 → 0 | 1725 → 1714 | 0.16 → 0.15 |
| idle | 100 | 120x40 | 47.1 → 48.9 | 47.0 → 48.7 | 0 → 0 | 0 → 0 | 0 → 0 | 0.20 → 0.18 |
| typing | 100 | 120x40 | 48.0 → 50.0 | 47.8 → 49.8 | 0 → 0 | 0 → 0 | 51 → 51 | 0.19 → 0.18 |
| scroll | 100 | 120x40 | 72.1 → 72.9 | 71.9 → 72.8 | 0 → 0 | 0 → 0 | 3210 → 3210 | 0.18 → 0.18 |
| stream | 100 | 120x40 | 89.1 → 68.0 | 88.2 → 67.9 | 0 → 0 | 0 → 0 | 4051 → 4051 | 0.18 → 0.18 |
| resize | 100 | 120x40 | 81.3 → 81.5 | 81.1 → 81.4 | 0 → 0 | 0 → 0 | 6828 → 6828 | 0.18 → 0.18 |
| stream_big_turn | 100 | 120x40 | 5162.6 → 73.0 | 5162.4 → 72.8 | 4 → 0 | 11359350 → 0 | 4090 → 4080 | 0.18 → 0.18 |
| idle | 1000 | 80x24 | 21.8 → 21.6 | 21.7 → 21.5 | 0 → 0 | 0 → 0 | 0 → 0 | 1.33 → 1.29 |
| typing | 1000 | 80x24 | 22.6 → 22.4 | 22.5 → 22.3 | 0 → 0 | 0 → 0 | 51 → 51 | 1.33 → 1.27 |
| scroll | 1000 | 80x24 | 32.4 → 32.5 | 32.3 → 32.4 | 0 → 0 | 0 → 0 | 1601 → 1601 | 1.31 → 1.26 |
| stream | 1000 | 80x24 | 50.1 → 29.5 | 50.0 → 29.4 | 0 → 0 | 0 → 0 | 1671 → 1671 | 1.32 → 1.27 |
| resize | 1000 | 80x24 | 1182.9 → 1152.8 | 1182.7 → 1152.6 | 1 → 1 | 1583222 → 1583222 | 3008 → 3008 | 1.38 → 1.32 |
| stream_big_turn | 1000 | 80x24 | 5612.0 → 34.2 | 5611.7 → 34.1 | 4 → 0 | 17056604 → 0 | 1725 → 1714 | 1.33 → 1.28 |
| idle | 1000 | 120x40 | 47.0 → 49.1 | 46.9 → 49.0 | 0 → 0 | 0 → 0 | 0 → 0 | 1.16 → 1.06 |
| typing | 1000 | 120x40 | 48.0 → 50.2 | 47.8 → 50.0 | 0 → 0 | 0 → 0 | 51 → 51 | 1.10 → 1.07 |
| scroll | 1000 | 120x40 | 72.8 → 73.4 | 72.7 → 73.3 | 0 → 0 | 0 → 0 | 3244 → 3244 | 1.04 → 1.09 |
| stream | 1000 | 120x40 | 93.9 → 67.8 | 93.8 → 67.7 | 0 → 0 | 0 → 0 | 4051 → 4051 | 1.20 → 1.11 |
| resize | 1000 | 120x40 | 81.4 → 82.5 | 81.2 → 82.4 | 0 → 0 | 0 → 0 | 6828 → 6828 | 1.19 → 1.11 |
| stream_big_turn | 1000 | 120x40 | 5253.9 → 72.8 | 5252.9 → 72.7 | 4 → 0 | 11359350 → 0 | 4090 → 4080 | 1.12 → 1.13 |

| huge workload | cols | build ms before → after | cold frame ms before → after | hot µs before → after |
| :-- | --: | :-- | :-- | :-- |
| markdown 256 KiB | 80 | 0.86 → 0.70 | 6.26 → 5.70 | 34.5 → 35.1 |
| markdown 256 KiB | 200 | 0.78 → 0.68 | 6.03 → 5.56 | 70.6 → 72.6 |
| markdown 1024 KiB | 80 | 3.80 → 3.10 | 28.00 → 27.05 | 37.1 → 37.7 |
| markdown 1024 KiB | 200 | 3.61 → 3.16 | 25.23 → 24.48 | 75.0 → 74.9 |
| diff_unified 1530 KiB | - | 8.33 → 8.34 | 0.00 → 0.00 | 0.0 → 0.0 |
| diff_split 1530 KiB | - | 7.98 → 7.99 | 0.00 → 0.00 | 0.0 → 0.0 |

