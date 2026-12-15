# zbit TUI performance metrics

Everything here is measured, not configured. Wall-clock numbers come from a shared 32-core host that other
agents were building and testing on, so every wall figure is a median over repeated runs with the spread kept,
and **CPU time, allocation counts and bytes written to the terminal are the primary metrics** (they are
deterministic or nearly so).

## How to reproduce

```sh
zig build -Doptimize=ReleaseFast
# 1. in-process: per-frame cost of the real event -> paint pipeline, huge markdown / diff layout (~35 s per run)
./zig-out/bin/zbit-bench --tui-metrics            # human table
./zig-out/bin/zbit-bench --tui-metrics --json     # machine readable; repeat 5x and aggregate:
python3 bench/tui_metrics_report.py summarize --label X --inproc run1.json ... --pty pty.json --json-out out.json
# 2. real PTY against a mock SSE server: cold start, keypress latency, streaming fps / dropped frames, bytes/frame,
#    CPU and peak RSS (~16 min full, `--quick` ~4 min, `--only long` for one scenario)
python3 bench/tui_pty_metrics.py --json pty.json
python3 bench/tui_metrics_report.py tables out.json
python3 bench/tui_metrics_report.py compare bench/tui_metrics_baseline.json out.json
```

Committed baseline (`main@c75ff38`, ReleaseFast): [`tui_metrics_baseline.json`](tui_metrics_baseline.json).

### What is measured

| metric | source | notes |
| :-- | :-- | :-- |
| `renderFrame` cold / hot p50 / p95 / p99 (wall + thread CPU) | `zbit-bench --tui-metrics` | focus workbench layout, sessions of 10 / 100 / 1000 turns at 80x24 and 120x40 |
| scenarios | same | `idle` (no input), `typing` (key press + paint), `scroll` (wheel + paint), `stream` (text delta + pacer drain + paint, 24 B/frame), `resize` (grid change + full repaint), `stream_big_turn` (live stream while a 256 KiB answer is already in the active turn) |
| allocations + bytes per frame | same | `arena` = frame arena, `heap` = L0 allocator calls during the paint; event column counts the handler |
| bytes written to the terminal per frame | same + PTY | in-process: `vx.render` output; PTY: bytes between `CSI ?2026 h/l` |
| layout of huge markdown / diff | same | 256 KiB and 1 MiB markdown at 80 / 200 cols (ingest, cold frame = full layout, hot frame); 26k-line diff, unified + split |
| keypress-to-screen latency | `tui_pty_metrics.py` | write one byte to the PTY master, time until the synchronized frame that contains it ends |
| frame rate / dropped frames under SSE streaming | `tui_pty_metrics.py` | mock server streams 1000 / 4000 / 8000 chars/s; dropped = missed 60 fps slots; late = gap > 25 ms |
| cold start to first frame, CPU, peak RSS | `tui_pty_metrics.py` | spawn -> first painted frame with content; rusage of the exited child |

## Baseline (`main@c75ff38`)

Host load average during the runs: 2.4-2.7 (32 CPUs).

### Per-frame cost, in process

| scenario | turns | size | rows | cold ms | wall p50 µs [spread] | p95 | p99 | cpu p50 µs | event cpu µs | arena allocs / B | heap allocs / B | term B p50 / p95 / max |
| :-- | --: | :-- | --: | --: | :-- | --: | --: | --: | --: | :-- | :-- | :-- |
| idle | 10 | 80x24 | 40 | 0.15 | 21.9 [21.5–27.7] | 23.1 | 25.9 | 21.8 | 0.1 | 5 / 356 | 0 / 0 | 0 / 0 / 0 |
| typing | 10 | 80x24 | 40 | 0.09 | 23.5 [22.6–28.9] | 25.5 | 32.2 | 23.4 | 0.4 | 6 / 500 | 0 / 0 | 51 / 51 / 137 |
| scroll | 10 | 80x24 | 40 | 0.09 | 23.6 [22.5–28.9] | 31.8 | 33.1 | 23.5 | 0.1 | 4 / 161 | 0 / 0 | 0 / 1737 / 1767 |
| stream | 10 | 80x24 | 350 | 0.07 | 50.9 [48.6–61.5] | 147.9 | 157.2 | 50.8 | 1.1 | 3 / 468 | 0 / 0 | 1671 / 1820 / 1838 |
| resize | 10 | 80x24 | 40 | 0.07 | 48.2 [47.4–61.3] | 62.1 | 64.7 | 48.1 | 59.7 | 5 / 356 | 0 / 0 | 3008 / 3008 / 3008 |
| stream_big_turn | 10 | 80x24 | 9908 | 0.05 | 5452.2 [5379.6–5665.7] | 6084.5 | 6715.3 | 5452.1 | 1.8 | 4 / 474 | 4 / 17056604 | 1725 / 1834 / 2114 |
| idle | 10 | 120x40 | 40 | 0.12 | 47.2 [46.8–47.3] | 49.9 | 52.3 | 47.0 | 0.1 | 4 / 164 | 0 / 0 | 0 / 0 / 0 |
| typing | 10 | 120x40 | 40 | 0.10 | 47.8 [47.6–48.6] | 50.4 | 52.6 | 47.6 | 0.5 | 5 / 308 | 0 / 0 | 51 / 51 / 140 |
| scroll | 10 | 120x40 | 40 | 0.10 | 47.9 [46.4–49.0] | 64.4 | 66.7 | 47.7 | 0.1 | 4 / 164 | 0 / 0 | 0 / 3657 / 3760 |
| stream | 10 | 120x40 | 330 | 0.10 | 87.6 [86.3–89.3] | 180.7 | 190.9 | 87.5 | 1.2 | 3 / 468 | 0 / 0 | 4044 / 4860 / 4881 |
| resize | 10 | 120x40 | 40 | 0.10 | 80.9 [80.8–81.4] | 82.6 | 84.5 | 80.8 | 144.8 | 4 / 164 | 0 / 0 | 6828 / 6828 / 6828 |
| stream_big_turn | 10 | 120x40 | 8801 | 0.11 | 5129.3 [5084.8–5167.1] | 5380.0 | 5578.1 | 5129.0 | 1.4 | 4 / 474 | 4 / 11359350 | 4090 / 4888 / 5298 |
| idle | 100 | 80x24 | 220 | 0.18 | 21.5 [20.6–22.1] | 21.9 | 23.6 | 21.3 | 0.1 | 5 / 358 | 0 / 0 | 0 / 0 / 0 |
| typing | 100 | 80x24 | 220 | 0.16 | 22.3 [21.9–23.0] | 23.3 | 25.1 | 22.1 | 0.4 | 6 / 502 | 0 / 0 | 51 / 51 / 137 |
| scroll | 100 | 80x24 | 220 | 0.16 | 32.2 [31.9–32.7] | 33.2 | 35.2 | 32.1 | 0.1 | 4 / 161 | 0 / 0 | 1601 / 1745 / 1769 |
| stream | 100 | 80x24 | 530 | 0.16 | 49.9 [49.0–50.5] | 143.0 | 152.1 | 49.7 | 1.0 | 3 / 468 | 0 / 0 | 1671 / 1820 / 1838 |
| resize | 100 | 80x24 | 220 | 0.16 | 139.4 [138.0–141.8] | 142.8 | 147.5 | 139.2 | 57.1 | 5 / 358 | 0 / 0 | 3008 / 3008 / 3008 |
| stream_big_turn | 100 | 80x24 | 10088 | 0.16 | 5535.7 [5413.3–5834.0] | 6241.5 | 6822.7 | 5535.1 | 2.4 | 4 / 474 | 4 / 17056604 | 1725 / 1835 / 2114 |
| idle | 100 | 120x40 | 220 | 0.20 | 47.1 [46.7–47.6] | 49.9 | 50.4 | 47.0 | 0.1 | 4 / 164 | 0 / 0 | 0 / 0 / 0 |
| typing | 100 | 120x40 | 220 | 0.19 | 48.0 [47.5–50.7] | 50.4 | 53.8 | 47.8 | 0.5 | 5 / 308 | 0 / 0 | 51 / 51 / 140 |
| scroll | 100 | 120x40 | 220 | 0.18 | 72.1 [70.8–75.7] | 74.3 | 76.6 | 71.9 | 0.1 | 4 / 164 | 0 / 0 | 3210 / 3675 / 3775 |
| stream | 100 | 120x40 | 510 | 0.18 | 89.1 [87.7–93.0] | 182.4 | 192.9 | 88.2 | 1.2 | 3 / 468 | 0 / 0 | 4051 / 4860 / 4881 |
| resize | 100 | 120x40 | 220 | 0.18 | 81.3 [80.8–82.7] | 84.0 | 86.7 | 81.1 | 141.9 | 4 / 164 | 0 / 0 | 6828 / 6828 / 6828 |
| stream_big_turn | 100 | 120x40 | 8981 | 0.18 | 5162.6 [5093.3–5293.9] | 6015.2 | 6303.1 | 5162.4 | 1.6 | 4 / 474 | 4 / 11359350 | 4090 / 4888 / 5298 |
| idle | 1000 | 80x24 | 2020 | 1.33 | 21.8 [21.3–22.1] | 22.3 | 24.0 | 21.7 | 0.1 | 5 / 359 | 0 / 0 | 0 / 0 / 0 |
| typing | 1000 | 80x24 | 2020 | 1.33 | 22.6 [21.8–22.7] | 23.0 | 24.9 | 22.5 | 0.4 | 6 / 503 | 0 / 0 | 51 / 51 / 137 |
| scroll | 1000 | 80x24 | 2020 | 1.31 | 32.4 [32.1–33.0] | 33.6 | 35.8 | 32.3 | 0.1 | 4 / 161 | 0 / 0 | 1601 / 1747 / 1771 |
| stream | 1000 | 80x24 | 2330 | 1.32 | 50.1 [49.2–71.5] | 145.7 | 154.1 | 50.0 | 1.1 | 3 / 468 | 0 / 0 | 1671 / 1820 / 1838 |
| resize | 1000 | 80x24 | 2020 | 1.38 | 1182.9 [1150.8–1328.5] | 1196.2 | 1243.4 | 1182.7 | 59.9 | 5 / 359 | 1 / 1583222 | 3008 / 3008 / 3008 |
| stream_big_turn | 1000 | 80x24 | 11888 | 1.33 | 5612.0 [5431.1–5960.6] | 6252.8 | 6689.0 | 5611.7 | 2.4 | 4 / 474 | 4 / 17056604 | 1725 / 1834 / 2114 |
| idle | 1000 | 120x40 | 2020 | 1.16 | 47.0 [46.6–48.9] | 50.2 | 57.4 | 46.9 | 0.1 | 4 / 164 | 0 / 0 | 0 / 0 / 0 |
| typing | 1000 | 120x40 | 2020 | 1.10 | 48.0 [47.3–49.6] | 50.7 | 54.1 | 47.8 | 0.5 | 5 / 308 | 0 / 0 | 51 / 51 / 140 |
| scroll | 1000 | 120x40 | 2020 | 1.04 | 72.8 [71.2–75.2] | 74.3 | 79.7 | 72.7 | 0.1 | 4 / 164 | 0 / 0 | 3244 / 3693 / 3790 |
| stream | 1000 | 120x40 | 2310 | 1.20 | 93.9 [86.9–101.4] | 190.4 | 199.1 | 93.8 | 1.4 | 3 / 468 | 0 / 0 | 4051 / 4860 / 4881 |
| resize | 1000 | 120x40 | 2020 | 1.19 | 81.4 [81.0–83.2] | 85.2 | 94.5 | 81.2 | 144.7 | 4 / 164 | 0 / 0 | 6828 / 6828 / 6828 |
| stream_big_turn | 1000 | 120x40 | 10781 | 1.12 | 5253.9 [5143.6–5526.0] | 5743.8 | 6017.8 | 5252.9 | 2.2 | 4 / 474 | 4 / 11359350 | 4090 / 4888 / 5291 |

### Huge content layout

| workload | input | cols | rows out | build ms (cpu) | allocs | cold frame ms | hot frame µs |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| markdown | 256 KiB / 10452 lines | 80 | 12062 | 0.86 (0.86) | 7100 | 6.26 | 34.5 |
| markdown | 256 KiB / 10452 lines | 200 | 11057 | 0.78 (0.78) | 7100 | 6.03 | 70.6 |
| markdown | 1024 KiB / 41661 lines | 80 | 48076 | 3.80 (3.80) | 28273 | 28.00 | 37.1 |
| markdown | 1024 KiB / 41661 lines | 200 | 44069 | 3.61 (3.61) | 28273 | 25.23 | 75.0 |
| diff_unified | 1530 KiB / 26000 lines | - | 27000 | 8.33 (8.33) | 23022 | - | - |
| diff_split | 1530 KiB / 26000 lines | - | 17000 | 7.98 (7.98) | 23022 | - | - |

### Real PTY

**80x24** — cold start → first frame p50 2.9 ms (p95 3.5, n=12); startup CPU p50 4.9 ms; idle peak RSS p50 17.9 MiB

| scenario | keypress→frame p50 ms (med [min–max]) | p95 | bytes/frame | fps | gap p50 / p95 / max ms | late >25 ms | dropped (est.) | cpu % core | RSS MiB |
| :-- | :-- | --: | --: | --: | :-- | --: | --: | --: | --: |
| keypress_0turns | 0.11 [0.11–0.17] | 0.28 | 167 | | | | | | 18.0 |
| keypress_100turns | 0.12 [0.10–0.15] | 0.19 | 175 | | | | | | 20.8 |
| stream_0turns | | | 312 | 60.7 | 16.74 / 16.85 / 16.95 | 0 | 0 | 1.0 | 21.1 |
| stream_100turns | | | 1861 | 60.8 | 16.74 / 16.85 / 17.82 | 0 | 0 | 1.0 | 21.4 |
| stream_fast_100turns | | | 2099 | 60.7 | 16.73 / 17.01 / 17.31 | 0 | 0 | 3.4 | 21.3 |
| resize_100turns | resize→frame p50 0.41 (max 0.55) | | 4220 | | | | | | 21.3 |
| stream_long_answer | | | 2206 | 60.3 | 16.71 / 17.32 / 18.53 | 0 | 0 | 22.5 | 26.6 |

**120x40** — cold start → first frame p50 2.8 ms (p95 3.3, n=12); startup CPU p50 4.6 ms; idle peak RSS p50 21.3 MiB

| scenario | keypress→frame p50 ms (med [min–max]) | p95 | bytes/frame | fps | gap p50 / p95 / max ms | late >25 ms | dropped (est.) | cpu % core | RSS MiB |
| :-- | :-- | --: | --: | --: | :-- | --: | --: | --: | --: |
| keypress_0turns | 0.14 [0.13–0.18] | 0.21 | 211 | | | | | | 21.3 |
| keypress_100turns | 0.16 [0.15–0.16] | 0.20 | 177 | | | | | | 25.2 |
| stream_0turns | | | 155 | 60.7 | 16.74 / 16.90 / 17.61 | 0 | 0 | 1.5 | 25.2 |
| stream_100turns | | | 163 | 60.7 | 16.73 / 16.89 / 17.23 | 0 | 0 | 1.5 | 25.7 |
| stream_fast_100turns | | | 5616 | 60.6 | 16.73 / 17.03 / 17.57 | 0 | 0 | 3.6 | 26.2 |
| resize_100turns | resize→frame p50 0.76 (max 1.16) | | 8669 | | | | | | 26.2 |
| stream_long_answer | | | 5674 | 60.4 | 16.72 / 17.20 / 18.42 | 0 | 0 | 21.0 | 25.7 |


### Reading the baseline

* The steady-state paint path is already cheap: 22 µs (80x24) to 48 µs (120x40) for an unchanged frame, 0 heap
  allocations per frame, a typed key costs 51 B of terminal output, and the PTY shows ~0.1 ms keypress-to-screen,
  60.7 fps with no dropped frame while streaming, 1 % of a core, 18-26 MiB RSS, 2.9 ms to the first frame.
* **The one real cliff is streaming into a long active turn** (`stream_big_turn`, and `stream_long_answer` in the
  PTY): every committed line re-lays out the whole active turn, so a 256 KiB answer costs 5.4 ms per frame with
  17 MB of heap churn, and a 160 KB answer streamed in a real terminal burns 21-23 % of a core instead of 1 %.
  Cost is linear in the turn length, so a 1 MiB turn would miss the 16.7 ms frame budget.
* Smaller costs: relayout on resize with 1000 turns (1.2 ms, 1.6 MB), the cold frame of a 1 MiB markdown turn
  (28 ms once), diff layout of 26k lines (8 ms, 23k allocations).
* Scroll-like streaming frames rewrite the whole viewport (1.7-5.6 KB per frame versus ~170 B when nothing shifts):
  vaxis diffs cell by cell and has no scroll-region primitive, so this is bounded by the library, not by us.
