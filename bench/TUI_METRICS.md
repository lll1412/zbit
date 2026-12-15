

## Optimization 2 — Fast Markdown ingest, SIMD inline/link scanning, ASCII span wrapping & arena pre-sizing

### Root causes
1. **Cold-frame layout of large Markdown turns (`27.05 ms` on 1 MiB / 41,661 lines)**:
   - `parseInlineRecursive` stepped character-by-character testing 10 delimiter branches and `utf8ByteSequenceLength`
     even across long plain runs with none of `\\` `` ` `` `[` `*` `_` `~`.
   - `enrichSpansWithAutoLinksCached` allocated a new `ArrayList(InlineSpan)` on every prose/heading/list/table line
     and ran `stripLineColSuffix` + 21 linear `endsWith` extension checks (`hasPathLikeExt`) on *every English word*
     even when the word contained neither `/` nor `.`.
   - `wrapSpansToWidth` ran `utf8ByteSequenceLength` + `utf8Decode` + `codepointDisplayWidth` per ASCII byte and
     allocated two growing `ArrayList`s even for single-row printable-ASCII spans.
   - `stable_rows` and `visual_rows` grew by doubling inside bump-pointer `ArenaAllocator`s (`15 -> 4` L0 slab
     allocations on a 1 MiB turn).
2. **1000-turn `resize` heap churn (`1,583,222 B` / frame at 80x24, `1152.8 µs`)**:
   - `p_rows: ArrayList(VisualRow)` grew by power-of-two doubling (`8..2048` = 4,088 slots) inside `prefix_arena`,
     pushing arena usage past its `1 MiB` `retain_with_limit` cap so every resize freed and re-allocated 1.58 MB on
     `l0`, and each of the 996 folded turns performed 4 intermediate arena formatting allocations.
3. **Markdown ingest (`3.10 ms`, `28,273` allocs on 1 MiB)**:
   - `feedRaw` unconditionally allocated/freed a `sanitizeTerminalText` copy even on clean printable chunks and
     appended to `line_buf` one byte at a time before `commitLine` copied out of `line_buf`.

### Change
- `src/tui/markdown.zig`:
  - `feedRaw`: zero-alloc passthrough on already-clean chunks (`isCleanTerminalChunk`) + slice-based newline scan
    committing complete lines directly via `commitLineSlice` without copying through `line_buf`.
  - `parseInlineMarkdown` / `parseInlineRecursive`: single-span fast path when no `\\` `` ` `` `[` `*` `_` `~`
    bytes exist, and `indexOfAnyPos` fast-forward across plain runs (with a 3-byte non-ASCII tail guard so behavior
    is identical even on malformed UTF-8).
  - `wrapSpansToWidth`: exact 2-alloc single-row fast path for printable-ASCII spans fitting within `max_cols`, plus
    a tight inner loop for printable-ASCII runs (`0x20..0x7E`, width 1).
  - `isCodeKeyword`: dispatch on `word.len` (`2..8`) instead of 24 sequential string comparisons.
- `src/tui/layout.zig`:
  - `enrichSpansWithAutoLinksCached` / `detectLinksInTextCached` / `hasPathLikeExt`: zero-alloc lazy passthrough when
    no span contains `/` or `.`, skip words without `/` or `.`, and dispatch `hasPathLikeExt` on `lastIndexOfScalar('.')`
    + extension length (`2..5`).
  - Pre-size `p_rows`, `p_focus`, `rc.stable_rows`, and `visual_rows` inside their arenas, and format folded-turn
    details in stack buffers.

### Before → After (Opt 1 → Opt 2, median of 5 ReleaseFast runs)

- **1 MiB Markdown cold frame (48,076 rows)**: **`27.05 → 10.58 ms` at 80 cols (2.56× faster; 2.65× vs baseline `28.00 ms`, now well inside the 16.7 ms 60 fps frame budget)** and **`24.48 → 10.25 ms` at 200 cols (2.39× faster)**; cold L0 slab allocs **`15 → 4`**.
- **256 KiB Markdown cold frame (12,062 rows)**: **`5.70 → 2.48 ms`** (80 cols, **2.30× faster**) and **`5.56 → 2.38 ms`** (200 cols, **2.34× faster**).
- **1 MiB Markdown ingest**: **`3.10 → 2.51 ms`** (-19 %; **-34 %** vs baseline `3.80 ms`), allocs `28,273 → 27,246`.
- **1000-turn `resize` (80x24)**: **`1152.8 → 863.4 µs` (-25 %)**, heap allocs/frame **`1 → 0`**, heap bytes/frame **`1,583,222 B → 0 B`** (every scenario in the 36-case matrix now runs with **0 heap allocations per frame**).
- **1000-turn cold first frame**: **`1.29 → 0.95 ms`** (80x24) and **`1.06 → 0.77 ms`** (120x40).
- **Visual fidelity**: `tui_screen_diff.py` 18/18 real-PTY views across `80x24`, `120x40`, `50x18` `IDENTICAL`.

| scenario | turns | size | wall p50 µs before → after | cpu p50 µs | heap allocs/frame | heap B/frame | term B p50 | cold ms |
| :-- | --: | :-- | :-- | :-- | :-- | :-- | :-- | :-- |
| idle | 10 | 80x24 | 20.7 → 21.3 | 20.6 → 21.1 | 0 → 0 | 0 → 0 | 0 → 0 | 0.12 → 0.13 |
| typing | 10 | 80x24 | 21.5 → 22.2 | 21.4 → 22.1 | 0 → 0 | 0 → 0 | 51 → 51 | 0.08 → 0.08 |
| scroll | 10 | 80x24 | 22.0 → 22.2 | 21.9 → 22.1 | 0 → 0 | 0 → 0 | 0 → 0 | 0.06 → 0.08 |
| stream | 10 | 80x24 | 29.4 → 29.4 | 29.2 → 29.3 | 0 → 0 | 0 → 0 | 1671 → 1671 | 0.07 → 0.07 |
| resize | 10 | 80x24 | 47.5 → 44.7 | 47.4 → 44.5 | 0 → 0 | 0 → 0 | 3008 → 3008 | 0.06 → 0.06 |
| stream_big_turn | 10 | 80x24 | 34.1 → 34.3 | 33.9 → 34.2 | 0 → 0 | 0 → 0 | 1714 → 1714 | 0.05 → 0.06 |
| idle | 10 | 120x40 | 48.9 → 47.9 | 48.8 → 47.8 | 0 → 0 | 0 → 0 | 0 → 0 | 0.11 → 0.10 |
| typing | 10 | 120x40 | 49.8 → 48.8 | 49.6 → 48.6 | 0 → 0 | 0 → 0 | 51 → 51 | 0.11 → 0.11 |
| scroll | 10 | 120x40 | 49.1 → 48.3 | 49.0 → 48.2 | 0 → 0 | 0 → 0 | 0 → 0 | 0.10 → 0.10 |
| stream | 10 | 120x40 | 67.9 → 68.8 | 67.7 → 68.6 | 0 → 0 | 0 → 0 | 4044 → 4044 | 0.12 → 0.11 |
| resize | 10 | 120x40 | 81.9 → 82.6 | 81.8 → 82.4 | 0 → 0 | 0 → 0 | 6828 → 6828 | 0.10 → 0.11 |
| stream_big_turn | 10 | 120x40 | 73.1 → 73.9 | 73.0 → 73.8 | 0 → 0 | 0 → 0 | 4080 → 4080 | 0.10 → 0.11 |
| idle | 100 | 80x24 | 21.6 → 21.3 | 21.5 → 21.1 | 0 → 0 | 0 → 0 | 0 → 0 | 0.18 → 0.14 |
| typing | 100 | 80x24 | 22.3 → 22.1 | 22.1 → 22.0 | 0 → 0 | 0 → 0 | 51 → 51 | 0.16 → 0.14 |
| scroll | 100 | 80x24 | 32.5 → 33.2 | 32.3 → 33.1 | 0 → 0 | 0 → 0 | 1601 → 1601 | 0.17 → 0.15 |
| stream | 100 | 80x24 | 29.6 → 29.6 | 29.5 → 29.5 | 0 → 0 | 0 → 0 | 1671 → 1671 | 0.16 → 0.14 |
| resize | 100 | 80x24 | 138.5 → 118.0 | 138.4 → 117.9 | 0 → 0 | 0 → 0 | 3008 → 3008 | 0.17 → 0.14 |
| stream_big_turn | 100 | 80x24 | 34.0 → 34.6 | 33.8 → 34.5 | 0 → 0 | 0 → 0 | 1714 → 1714 | 0.15 → 0.13 |
| idle | 100 | 120x40 | 48.9 → 48.0 | 48.7 → 47.9 | 0 → 0 | 0 → 0 | 0 → 0 | 0.18 → 0.16 |
| typing | 100 | 120x40 | 50.0 → 48.9 | 49.8 → 48.8 | 0 → 0 | 0 → 0 | 51 → 51 | 0.18 → 0.16 |
| scroll | 100 | 120x40 | 72.9 → 74.2 | 72.8 → 74.0 | 0 → 0 | 0 → 0 | 3210 → 3210 | 0.18 → 0.18 |
| stream | 100 | 120x40 | 68.0 → 69.1 | 67.9 → 68.9 | 0 → 0 | 0 → 0 | 4051 → 4051 | 0.18 → 0.18 |
| resize | 100 | 120x40 | 81.5 → 95.9 | 81.4 → 95.7 | 0 → 0 | 0 → 0 | 6828 → 6828 | 0.18 → 0.18 |
| stream_big_turn | 100 | 120x40 | 73.0 → 75.9 | 72.8 → 75.7 | 0 → 0 | 0 → 0 | 4080 → 4080 | 0.18 → 0.18 |
| idle | 1000 | 80x24 | 21.6 → 21.4 | 21.5 → 21.3 | 0 → 0 | 0 → 0 | 0 → 0 | 1.29 → 0.98 |
| typing | 1000 | 80x24 | 22.4 → 22.7 | 22.3 → 22.6 | 0 → 0 | 0 → 0 | 51 → 51 | 1.27 → 0.95 |
| scroll | 1000 | 80x24 | 32.5 → 33.4 | 32.4 → 33.3 | 0 → 0 | 0 → 0 | 1601 → 1601 | 1.26 → 0.95 |
| stream | 1000 | 80x24 | 29.5 → 29.8 | 29.4 → 29.6 | 0 → 0 | 0 → 0 | 1671 → 1671 | 1.27 → 0.95 |
| resize | 1000 | 80x24 | 1152.8 → 863.4 | 1152.6 → 863.2 | 1 → 0 | 1583222 → 0 | 3008 → 3008 | 1.32 → 0.95 |
| stream_big_turn | 1000 | 80x24 | 34.2 → 34.7 | 34.1 → 34.5 | 0 → 0 | 0 → 0 | 1714 → 1714 | 1.28 → 0.96 |
| idle | 1000 | 120x40 | 49.1 → 48.6 | 49.0 → 48.5 | 0 → 0 | 0 → 0 | 0 → 0 | 1.06 → 0.77 |
| typing | 1000 | 120x40 | 50.2 → 49.4 | 50.0 → 49.2 | 0 → 0 | 0 → 0 | 51 → 51 | 1.07 → 0.89 |
| scroll | 1000 | 120x40 | 73.4 → 75.3 | 73.3 → 75.2 | 0 → 0 | 0 → 0 | 3244 → 3244 | 1.09 → 0.78 |
| stream | 1000 | 120x40 | 67.8 → 69.7 | 67.7 → 69.5 | 0 → 0 | 0 → 0 | 4051 → 4051 | 1.11 → 0.83 |
| resize | 1000 | 120x40 | 82.5 → 84.3 | 82.4 → 84.1 | 0 → 0 | 0 → 0 | 6828 → 6828 | 1.11 → 0.75 |
| stream_big_turn | 1000 | 120x40 | 72.8 → 76.9 | 72.7 → 76.7 | 0 → 0 | 0 → 0 | 4080 → 4080 | 1.13 → 0.73 |

| huge workload | cols | build ms before → after | cold frame ms before → after | hot µs before → after |
| :-- | --: | :-- | :-- | :-- |
| markdown 256 KiB | 80 | 0.70 → 0.59 | 5.70 → 2.48 | 35.1 → 35.2 |
| markdown 256 KiB | 200 | 0.68 → 0.58 | 5.56 → 2.38 | 72.6 → 72.6 |
| markdown 1024 KiB | 80 | 3.10 → 2.51 | 27.05 → 10.58 | 37.7 → 38.2 |
| markdown 1024 KiB | 200 | 3.16 → 2.57 | 24.48 → 10.25 | 74.9 → 74.1 |
| diff_unified 1530 KiB | - | 8.34 → 8.40 | 0.00 → 0.00 | 0.0 → 0.0 |
| diff_split 1530 KiB | - | 7.99 → 8.10 | 0.00 → 0.00 | 0.0 → 0.0 |

