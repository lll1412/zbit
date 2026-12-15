

## Optimization 3 — Stack-only intra-line diff LCS, common-suffix trimming & pooled hunk spans

### Root causes
Laying out a 26,000-line unified/split diff (`1,000` hunks × 10 removed + 10 added + 6 context lines) took
`8.40 ms` / `8.10 ms`, `23,022` arena allocations, and `10.95 MB` / `7.67 MB`:
- `layoutRows` started `rows: ArrayList(Row)` empty, doubling 15 times (`~5 MB` of dead intermediate arrays in `arena`).
- `intraSpans` dynamically allocated `ta`, `tb`, `dp`, `ma`, `mb`, `sa_tmp`, `sb_tmp` inside a nested `scratch_arena`
  and invoked `memcmp` across the full `(n + 1) × (m + 1)` matrix even across identical token suffixes and 1–7 byte
  punctuation/identifier tokens.
- Every hunk allocated `dspans` and `aspans` pointer slices on `arena`, formatted `hunkHeader` via `Writer.Allocating`,
  and performed up to 20 separate `arena.dupe(Span, ...)` calls per hunk.

### Change
- Pre-size `rows` in `layoutRows` using the hunk line count upper bound (bounded by `opts.max_rows + 2` when capped).
- Remove `scratch_arena` completely: `intraSpansStack` tokenizes into `[max_intra_tokens]Span` stack buffers (short-circuiting
  immediately past `256` tokens), trims the exact common token suffix (mathematically identical to the right-to-left
  greedy diagonal backtrack), encodes `<=7`-byte tokens inline into a single `u64` key (and `>=8`-byte tokens as a
  63-bit Wyhash with bit 63 set), and runs LCS DP in a stack `[4609]u16` buffer zeroing only row 0 and column 0.
- Pool each change block's output `Span`s on the stack (`[512]Span`) into a single `arena.dupe` per hunk, keep
  `dspans`/`aspans` on the stack for blocks up to 64 rows, and format `hunkHeader` via `arena.print`.
- Verify bit-for-bit `Span` equality against a reference full-matrix LCS DP across 400 randomized cases (ASCII,
  repeated tokens, `>=8`-byte identifiers, CJK, emoji, and `>256`-token overflow lines).

### Before → After (Opt 2 → Opt 3, median of 5 ReleaseFast runs)

- **26k-line `diff_unified`**: **`8.40 → 3.91 ms` (2.15× faster)**, allocations **`23,022 → 2,000` (11.5× fewer)**,
  arena bytes **`10,952,765 → 3,579,185 B` (3.06× smaller)**.
- **26k-line `diff_split`**: **`8.10 → 3.82 ms` (2.12× faster)**, allocations **`23,022 → 2,000` (11.5× fewer)**,
  arena bytes **`7,666,781 → 3,579,185 B` (2.14× smaller)**.

| scenario | turns | size | wall p50 µs before → after | cpu p50 µs | heap allocs/frame | heap B/frame | term B p50 | cold ms |
| :-- | --: | :-- | :-- | :-- | :-- | :-- | :-- | :-- |
| idle | 10 | 80x24 | 21.3 → 21.0 | 21.1 → 20.9 | 0 → 0 | 0 → 0 | 0 → 0 | 0.13 → 0.10 |
| typing | 10 | 80x24 | 22.2 → 22.0 | 22.1 → 21.9 | 0 → 0 | 0 → 0 | 51 → 51 | 0.08 → 0.07 |
| scroll | 10 | 80x24 | 22.2 → 21.7 | 22.1 → 21.6 | 0 → 0 | 0 → 0 | 0 → 0 | 0.08 → 0.05 |
| stream | 10 | 80x24 | 29.4 → 28.8 | 29.3 → 28.7 | 0 → 0 | 0 → 0 | 1671 → 1671 | 0.07 → 0.06 |
| resize | 10 | 80x24 | 44.7 → 43.9 | 44.5 → 43.8 | 0 → 0 | 0 → 0 | 3008 → 3008 | 0.06 → 0.05 |
| stream_big_turn | 10 | 80x24 | 34.3 → 33.6 | 34.2 → 33.5 | 0 → 0 | 0 → 0 | 1714 → 1714 | 0.06 → 0.05 |
| idle | 10 | 120x40 | 47.9 → 48.1 | 47.8 → 47.9 | 0 → 0 | 0 → 0 | 0 → 0 | 0.10 → 0.10 |
| typing | 10 | 120x40 | 48.8 → 49.0 | 48.6 → 48.8 | 0 → 0 | 0 → 0 | 51 → 51 | 0.11 → 0.10 |
| scroll | 10 | 120x40 | 48.3 → 48.3 | 48.2 → 48.1 | 0 → 0 | 0 → 0 | 0 → 0 | 0.10 → 0.10 |
| stream | 10 | 120x40 | 68.8 → 66.8 | 68.6 → 66.6 | 0 → 0 | 0 → 0 | 4044 → 4044 | 0.11 → 0.10 |
| resize | 10 | 120x40 | 82.6 → 81.1 | 82.4 → 81.0 | 0 → 0 | 0 → 0 | 6828 → 6828 | 0.11 → 0.09 |
| stream_big_turn | 10 | 120x40 | 73.9 → 72.2 | 73.8 → 72.0 | 0 → 0 | 0 → 0 | 4080 → 4080 | 0.11 → 0.09 |
| idle | 100 | 80x24 | 21.3 → 21.5 | 21.1 → 21.4 | 0 → 0 | 0 → 0 | 0 → 0 | 0.14 → 0.13 |
| typing | 100 | 80x24 | 22.1 → 22.5 | 22.0 → 22.3 | 0 → 0 | 0 → 0 | 51 → 51 | 0.14 → 0.13 |
| scroll | 100 | 80x24 | 33.2 → 32.4 | 33.1 → 32.3 | 0 → 0 | 0 → 0 | 1601 → 1601 | 0.15 → 0.13 |
| stream | 100 | 80x24 | 29.6 → 28.8 | 29.5 → 28.7 | 0 → 0 | 0 → 0 | 1671 → 1671 | 0.14 → 0.13 |
| resize | 100 | 80x24 | 118.0 → 115.7 | 117.9 → 115.5 | 0 → 0 | 0 → 0 | 3008 → 3008 | 0.14 → 0.13 |
| stream_big_turn | 100 | 80x24 | 34.6 → 33.5 | 34.5 → 33.3 | 0 → 0 | 0 → 0 | 1714 → 1714 | 0.13 → 0.12 |
| idle | 100 | 120x40 | 48.0 → 47.9 | 47.9 → 47.8 | 0 → 0 | 0 → 0 | 0 → 0 | 0.16 → 0.15 |
| typing | 100 | 120x40 | 48.9 → 48.4 | 48.8 → 48.2 | 0 → 0 | 0 → 0 | 51 → 51 | 0.16 → 0.15 |
| scroll | 100 | 120x40 | 74.2 → 72.4 | 74.0 → 72.2 | 0 → 0 | 0 → 0 | 3210 → 3210 | 0.18 → 0.15 |
| stream | 100 | 120x40 | 69.1 → 66.7 | 68.9 → 66.6 | 0 → 0 | 0 → 0 | 4051 → 4051 | 0.18 → 0.15 |
| resize | 100 | 120x40 | 95.9 → 81.2 | 95.7 → 81.1 | 0 → 0 | 0 → 0 | 6828 → 6828 | 0.18 → 0.15 |
| stream_big_turn | 100 | 120x40 | 75.9 → 72.2 | 75.7 → 72.0 | 0 → 0 | 0 → 0 | 4080 → 4080 | 0.18 → 0.15 |
| idle | 1000 | 80x24 | 21.4 → 21.7 | 21.3 → 21.6 | 0 → 0 | 0 → 0 | 0 → 0 | 0.98 → 0.96 |
| typing | 1000 | 80x24 | 22.7 → 22.2 | 22.6 → 22.1 | 0 → 0 | 0 → 0 | 51 → 51 | 0.95 → 0.93 |
| scroll | 1000 | 80x24 | 33.4 → 32.5 | 33.3 → 32.4 | 0 → 0 | 0 → 0 | 1601 → 1601 | 0.95 → 0.92 |
| stream | 1000 | 80x24 | 29.8 → 29.2 | 29.6 → 29.0 | 0 → 0 | 0 → 0 | 1671 → 1671 | 0.95 → 0.93 |
| resize | 1000 | 80x24 | 863.4 → 836.0 | 863.2 → 835.8 | 0 → 0 | 0 → 0 | 3008 → 3008 | 0.95 → 0.92 |
| stream_big_turn | 1000 | 80x24 | 34.7 → 33.4 | 34.5 → 33.3 | 0 → 0 | 0 → 0 | 1714 → 1714 | 0.96 → 0.92 |
| idle | 1000 | 120x40 | 48.6 → 47.5 | 48.5 → 47.3 | 0 → 0 | 0 → 0 | 0 → 0 | 0.77 → 0.70 |
| typing | 1000 | 120x40 | 49.4 → 48.4 | 49.2 → 48.2 | 0 → 0 | 0 → 0 | 51 → 51 | 0.89 → 0.71 |
| scroll | 1000 | 120x40 | 75.3 → 72.5 | 75.2 → 72.3 | 0 → 0 | 0 → 0 | 3244 → 3244 | 0.78 → 0.70 |
| stream | 1000 | 120x40 | 69.7 → 66.6 | 69.5 → 66.4 | 0 → 0 | 0 → 0 | 4051 → 4051 | 0.83 → 0.72 |
| resize | 1000 | 120x40 | 84.3 → 81.2 | 84.1 → 81.1 | 0 → 0 | 0 → 0 | 6828 → 6828 | 0.75 → 0.69 |
| stream_big_turn | 1000 | 120x40 | 76.9 → 71.7 | 76.7 → 71.5 | 0 → 0 | 0 → 0 | 4080 → 4080 | 0.73 → 0.68 |

| huge workload | cols | build ms before → after | cold frame ms before → after | hot µs before → after |
| :-- | --: | :-- | :-- | :-- |
| markdown 256 KiB | 80 | 0.59 → 0.53 | 2.48 → 2.29 | 35.2 → 34.4 |
| markdown 256 KiB | 200 | 0.58 → 0.52 | 2.38 → 2.21 | 72.6 → 70.5 |
| markdown 1024 KiB | 80 | 2.51 → 2.30 | 10.58 → 10.18 | 38.2 → 36.2 |
| markdown 1024 KiB | 200 | 2.57 → 2.15 | 10.25 → 9.20 | 74.1 → 73.2 |
| diff_unified 1530 KiB | - | 8.40 → 3.91 | 0.00 → 0.00 | 0.0 → 0.0 |
| diff_split 1530 KiB | - | 8.10 → 3.82 | 0.00 → 0.00 | 0.0 → 0.0 |

