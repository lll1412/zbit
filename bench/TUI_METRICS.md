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
# 3. real PTY against the live local LLM gateway (strictly serial -j 1, default http://127.0.0.1:9527/v1 qwen4-35b-a3b)
python3 bench/tui_pty_metrics.py --live --json bench/tui_metrics_live.json
python3 bench/tui_metrics_report.py tables bench/tui_metrics_live.json
```

Committed artifacts (ReleaseFast): baseline [`tui_metrics_baseline.json`](tui_metrics_baseline.json) (`main@c75ff38`), post-merge final [`tui_metrics_after.json`](tui_metrics_after.json) (`perf/tui-metrics` merged with `main@aa01287`, including `live_pty`), and standalone live LLM capture [`tui_metrics_live.json`](tui_metrics_live.json).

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
| cold start to first frame, CPU, peak RSS | `tui_pty_metrics.py` | spawn -> first painted frame with content; `/proc/<pid>/status` `VmHWM` |
| live local LLM streaming (`qwen4-35b-a3b`) | `tui_pty_metrics.py --live` | serial `-j 1` real PTY against `http://127.0.0.1:9527/v1`: TTFT->screen, SSE->screen, FPS / dropped frames, terminal bytes/token, CPU% & `VmHWM` |

## Cumulative Summary (`Baseline → Opt 1 → Opt 2 → Opt 3 → Post-merge`)

| Metric | Baseline (`c75ff38`) | Opt 1 (`2a75f22`) | Opt 2 (`4683f0f`) | Opt 3 (`dcc3be9`) | Post-merge (`aa01287`) | Net speedup / delta |
| :-- | --: | --: | --: | --: | --: | :-- |
| `stream_big_turn` 1000t 80x24 CPU p50 | 5611.7 µs | 34.1 µs | 34.5 µs | 33.3 µs | 34.0 µs | **165× faster** |
| `stream_big_turn` 1000t 80x24 heap / frame | 4 / 17,056,604 B | 0 / 0 B | 0 / 0 B | 0 / 0 B | 0 / 0 B | **-17.06 MB/frame → 0** |
| `stream_big_turn` 1000t 120x40 CPU p50 | 5252.9 µs | 72.7 µs | 76.7 µs | 71.5 µs | 73.1 µs | **71.9× faster** |
| `stream_big_turn` 1000t 120x40 heap / frame | 4 / 11,359,350 B | 0 / 0 B | 0 / 0 B | 0 / 0 B | 0 / 0 B | **-11.36 MB/frame → 0** |
| `stream` 1000t 80x24 / 120x40 CPU p50 | 50.0 / 93.8 µs | 29.4 / 67.7 µs | 29.6 / 69.5 µs | 29.0 / 66.4 µs | 29.5 / 68.0 µs | **-41% / -28%** |
| `resize` 1000t 80x24 CPU p50 | 1182.7 µs | 1152.6 µs | 863.2 µs | 835.8 µs | 842.5 µs | **1.40× faster (-29%)** |
| `resize` 1000t 80x24 heap / frame | 1 / 1,583,222 B | 1 / 1,583,222 B | 0 / 0 B | 0 / 0 B | 0 / 0 B | **-1.58 MB/frame → 0** |
| 1000-turn cold 1st frame 80x24 / 120x40 | 1.33 / 1.16 ms | 1.29 / 1.06 ms | 0.98 / 0.77 ms | 0.96 / 0.70 ms | 0.96 / 0.73 ms | **-28% / -37%** |
| 1 MiB Markdown ingest (80 cols) | 3.80 ms | 3.10 ms | 2.51 ms | 2.30 ms | 2.20 ms | **1.73× faster (-42%)** |
| 1 MiB Markdown cold frame (80 / 200 cols) | 28.00 / 25.23 ms | 27.05 / 24.48 ms | 10.58 / 10.25 ms | 10.18 / 9.20 ms | 11.09 / 10.00 ms | **2.52× / 2.52× faster** |
| 26k-line `diff_unified` build time | 8.33 ms | 8.34 ms | 8.40 ms | 3.91 ms | 4.02 ms | **2.07× faster** |
| 26k-line `diff_unified` allocs / bytes | 23,022 / 10.95 MB | 23,022 / 10.95 MB | 23,022 / 10.95 MB | 2,000 / 3.58 MB | 2,000 / 3.58 MB | **11.5× fewer / 3.06× smaller** |
| 26k-line `diff_split` build time | 7.98 ms | 7.99 ms | 8.10 ms | 3.82 ms | 3.91 ms | **2.04× faster** |
| 26k-line `diff_split` allocs / bytes | 23,022 / 7.67 MB | 23,022 / 7.67 MB | 23,022 / 7.67 MB | 2,000 / 3.58 MB | 2,000 / 3.58 MB | **11.5× fewer / 2.14× smaller** |
| PTY cold start → 1st frame 80x24 / 120x40 | 2.9 / 2.8 ms | 2.2 / 3.3 ms | — | — | 2.0 / 3.3 ms | **2.0 / 3.3 ms p50** |
| PTY keypress → screen p50 (100t, 80x24 / 120x40) | 0.12 / 0.16 ms | 0.11 / 0.29 ms | — | — | 0.11 / 0.29 ms | **0.11 / 0.29 ms p50** |
| PTY `stream_long_answer` CPU% (80x24 / 120x40) | 22.5% / 21.0% | 2.3% / 2.2% | — | — | 3.6% / 3.8% | **6.3× / 5.5× lower CPU** |
| PTY streaming fps / dropped frames (all runs) | 60.3 fps / 0 dropped | 60.4 fps / 0 dropped | — | — | 60.4 fps / 0 dropped | **60.4–60.8 fps / 0 dropped** |
| PTY peak RSS idle / long stream (80x24) | 17.9 / 26.6 MiB\* | 17.9 / 26.7 MiB\* | — | — | 8.6 / 38.0 MiB (VmHWM) | **8.6 / 38.0 MiB VmHWM** |

_\* Baseline and Opt 1 PTY runs recorded `os.wait4` `ru_maxrss` on idle exit (inflated by the forked Python parent's ~18 MiB high-water mark before `exec`) and end-of-stream live `VmRSS` on `stream_long_answer`; the post-merge PTY suite reads the child's own `/proc/<pid>/status` `VmHWM` peak high-water mark prior to exit (`8.6 MiB` idle, `14.6–21.3 MiB` normal 100-turn sessions, `38.0 MiB` 256 KiB long-answer burst)._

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

## Post-merge Re-verification on `main@aa01287` & Narrow/URL Polish

### Merge & UX polish notes
- Merged `main@aa01287` (`68c199a`), threading subagent view selection (`md`, `row_cache`, `is_root`, `has_pre_turn`, `subagents_gen`) through `advanceStableRows` so root and child subagent timelines maintain isolated O(1) incremental active-turn prefix caches.
- Added cross-span unbreakable word wrap in `wrapSpansToWidth` (so auto-linked URLs after `"URL: "` move whole onto the next row instead of stranding `"URL: h"` + `"ttps://..."`) and width-responsive narrow 40-column tool-output fold hints (`" · Enter"` / `" · Enter 展开"`) (`8895a28`).
- Verified `18/18` real-PTY views (`80x24`, `120x40`, `50x18`) `IDENTICAL` via `bench/tui_screen_diff.py`, `0` heap allocations per frame across all `36` in-process frame scenarios, and `python3 -B bench/check_regression.py` passing cleanly.

### End-to-end Comparison (`Baseline c75ff38 → Post-merge aa01287`, median of 5 ReleaseFast runs)

| scenario | turns | size | wall p50 µs before → after | cpu p50 µs | heap allocs/frame | heap B/frame | term B p50 | cold ms |
| :-- | --: | :-- | :-- | :-- | :-- | :-- | :-- | :-- |
| idle | 10 | 80x24 | 21.9 → 21.9 | 21.8 → 21.7 | 0 → 0 | 0 → 0 | 0 → 0 | 0.15 → 0.10 |
| typing | 10 | 80x24 | 23.5 → 22.6 | 23.4 → 22.5 | 0 → 0 | 0 → 0 | 51 → 51 | 0.09 → 0.06 |
| scroll | 10 | 80x24 | 23.6 → 23.0 | 23.5 → 22.9 | 0 → 0 | 0 → 0 | 0 → 0 | 0.09 → 0.06 |
| stream | 10 | 80x24 | 50.9 → 29.4 | 50.8 → 29.3 | 0 → 0 | 0 → 0 | 1671 → 1671 | 0.07 → 0.06 |
| resize | 10 | 80x24 | 48.2 → 45.2 | 48.1 → 45.1 | 0 → 0 | 0 → 0 | 3008 → 3010 | 0.07 → 0.05 |
| stream_big_turn | 10 | 80x24 | 5452.2 → 34.2 | 5452.1 → 34.0 | 4 → 0 | 17056604 → 0 | 1725 → 1714 | 0.05 → 0.05 |
| idle | 10 | 120x40 | 47.2 → 49.5 | 47.0 → 49.3 | 0 → 0 | 0 → 0 | 0 → 0 | 0.12 → 0.10 |
| typing | 10 | 120x40 | 47.8 → 49.4 | 47.6 → 49.2 | 0 → 0 | 0 → 0 | 51 → 51 | 0.10 → 0.10 |
| scroll | 10 | 120x40 | 47.9 → 49.0 | 47.7 → 48.8 | 0 → 0 | 0 → 0 | 0 → 0 | 0.10 → 0.10 |
| stream | 10 | 120x40 | 87.6 → 67.7 | 87.5 → 67.6 | 0 → 0 | 0 → 0 | 4044 → 4044 | 0.10 → 0.10 |
| resize | 10 | 120x40 | 80.9 → 83.7 | 80.8 → 83.6 | 0 → 0 | 0 → 0 | 6828 → 6830 | 0.10 → 0.10 |
| stream_big_turn | 10 | 120x40 | 5129.3 → 73.2 | 5129.0 → 73.0 | 4 → 0 | 11359350 → 0 | 4090 → 4080 | 0.11 → 0.10 |
| idle | 100 | 80x24 | 21.5 → 22.4 | 21.3 → 22.3 | 0 → 0 | 0 → 0 | 0 → 0 | 0.18 → 0.13 |
| typing | 100 | 80x24 | 22.3 → 23.1 | 22.1 → 22.9 | 0 → 0 | 0 → 0 | 51 → 51 | 0.16 → 0.13 |
| scroll | 100 | 80x24 | 32.2 → 33.7 | 32.1 → 33.5 | 0 → 0 | 0 → 0 | 1601 → 1601 | 0.16 → 0.13 |
| stream | 100 | 80x24 | 49.9 → 29.6 | 49.7 → 29.5 | 0 → 0 | 0 → 0 | 1671 → 1671 | 0.16 → 0.13 |
| resize | 100 | 80x24 | 139.4 → 117.4 | 139.2 → 117.3 | 0 → 0 | 0 → 0 | 3008 → 3010 | 0.16 → 0.13 |
| stream_big_turn | 100 | 80x24 | 5535.7 → 34.3 | 5535.1 → 34.2 | 4 → 0 | 17056604 → 0 | 1725 → 1714 | 0.16 → 0.13 |
| idle | 100 | 120x40 | 47.1 → 49.9 | 47.0 → 49.8 | 0 → 0 | 0 → 0 | 0 → 0 | 0.20 → 0.16 |
| typing | 100 | 120x40 | 48.0 → 49.6 | 47.8 → 49.4 | 0 → 0 | 0 → 0 | 51 → 51 | 0.19 → 0.15 |
| scroll | 100 | 120x40 | 72.1 → 74.4 | 71.9 → 74.2 | 0 → 0 | 0 → 0 | 3210 → 3210 | 0.18 → 0.15 |
| stream | 100 | 120x40 | 89.1 → 68.0 | 88.2 → 67.9 | 0 → 0 | 0 → 0 | 4051 → 4051 | 0.18 → 0.15 |
| resize | 100 | 120x40 | 81.3 → 83.9 | 81.1 → 83.8 | 0 → 0 | 0 → 0 | 6828 → 6830 | 0.18 → 0.16 |
| stream_big_turn | 100 | 120x40 | 5162.6 → 73.3 | 5162.4 → 73.1 | 4 → 0 | 11359350 → 0 | 4090 → 4080 | 0.18 → 0.16 |
| idle | 1000 | 80x24 | 21.8 → 22.2 | 21.7 → 22.1 | 0 → 0 | 0 → 0 | 0 → 0 | 1.33 → 0.96 |
| typing | 1000 | 80x24 | 22.6 → 23.0 | 22.5 → 22.9 | 0 → 0 | 0 → 0 | 51 → 51 | 1.33 → 0.96 |
| scroll | 1000 | 80x24 | 32.4 → 33.5 | 32.3 → 33.4 | 0 → 0 | 0 → 0 | 1601 → 1601 | 1.31 → 0.95 |
| stream | 1000 | 80x24 | 50.1 → 29.6 | 50.0 → 29.5 | 0 → 0 | 0 → 0 | 1671 → 1671 | 1.32 → 0.95 |
| resize | 1000 | 80x24 | 1182.9 → 842.7 | 1182.7 → 842.5 | 1 → 0 | 1583222 → 0 | 3008 → 3010 | 1.38 → 0.95 |
| stream_big_turn | 1000 | 80x24 | 5612.0 → 34.1 | 5611.7 → 34.0 | 4 → 0 | 17056604 → 0 | 1725 → 1714 | 1.33 → 0.94 |
| idle | 1000 | 120x40 | 47.0 → 49.1 | 46.9 → 48.9 | 0 → 0 | 0 → 0 | 0 → 0 | 1.16 → 0.73 |
| typing | 1000 | 120x40 | 48.0 → 49.7 | 47.8 → 49.6 | 0 → 0 | 0 → 0 | 51 → 51 | 1.10 → 0.72 |
| scroll | 1000 | 120x40 | 72.8 → 75.0 | 72.7 → 74.8 | 0 → 0 | 0 → 0 | 3244 → 3244 | 1.04 → 0.71 |
| stream | 1000 | 120x40 | 93.9 → 68.2 | 93.8 → 68.0 | 0 → 0 | 0 → 0 | 4051 → 4051 | 1.20 → 0.71 |
| resize | 1000 | 120x40 | 81.4 → 84.0 | 81.2 → 83.8 | 0 → 0 | 0 → 0 | 6828 → 6830 | 1.19 → 0.72 |
| stream_big_turn | 1000 | 120x40 | 5253.9 → 73.3 | 5252.9 → 73.1 | 4 → 0 | 11359350 → 0 | 4090 → 4080 | 1.12 → 0.71 |

| huge workload | cols | build ms before → after | cold frame ms before → after | hot µs before → after |
| :-- | --: | :-- | :-- | :-- |
| markdown 256 KiB | 80 | 0.86 → 0.54 | 6.26 → 2.46 | 34.5 → 35.4 |
| markdown 256 KiB | 200 | 0.78 → 0.51 | 6.03 → 2.34 | 70.6 → 72.4 |
| markdown 1024 KiB | 80 | 3.80 → 2.20 | 28.00 → 11.09 | 37.1 → 37.3 |
| markdown 1024 KiB | 200 | 3.61 → 2.19 | 25.23 → 10.00 | 75.0 → 73.4 |
| diff_unified 1530 KiB | - | 8.33 → 4.02 | 0.00 → 0.00 | 0.0 → 0.0 |
| diff_split 1530 KiB | - | 7.98 → 3.91 | 0.00 → 0.00 | 0.0 → 0.0 |

### Full Post-merge In-process & Real-PTY Tables (`bench/tui_metrics_after.json`)

| scenario | turns | size | rows | cold ms | wall p50 µs [spread] | p95 | p99 | cpu p50 µs | event cpu µs | arena allocs / B | heap allocs / B | term B p50 / p95 / max |
| :-- | --: | :-- | --: | --: | :-- | --: | --: | --: | --: | :-- | :-- | :-- |
| idle | 10 | 80x24 | 40 | 0.10 | 21.9 [21.4–21.9] | 22.1 | 24.0 | 21.7 | 0.1 | 5 / 356 | 0 / 0 | 0 / 0 / 0 |
| typing | 10 | 80x24 | 40 | 0.06 | 22.6 [22.2–22.8] | 23.0 | 25.1 | 22.5 | 0.4 | 6 / 500 | 0 / 0 | 51 / 51 / 160 |
| scroll | 10 | 80x24 | 40 | 0.06 | 23.0 [22.5–23.2] | 31.8 | 32.7 | 22.9 | 0.1 | 4 / 161 | 0 / 0 | 0 / 1737 / 1767 |
| stream | 10 | 80x24 | 349 | 0.06 | 29.4 [29.3–29.6] | 32.2 | 35.8 | 29.3 | 0.9 | 3 / 468 | 0 / 0 | 1671 / 1820 / 1838 |
| resize | 10 | 80x24 | 40 | 0.05 | 45.2 [45.0–45.5] | 46.0 | 48.5 | 45.1 | 58.0 | 5 / 356 | 0 / 0 | 3010 / 3010 / 3010 |
| stream_big_turn | 10 | 80x24 | 9907 | 0.05 | 34.2 [34.0–34.6] | 37.3 | 41.2 | 34.0 | 1.1 | 3 / 468 | 0 / 0 | 1714 / 1825 / 2114 |
| idle | 10 | 120x40 | 40 | 0.10 | 49.5 [48.1–50.6] | 52.3 | 54.0 | 49.3 | 0.1 | 4 / 164 | 0 / 0 | 0 / 0 / 0 |
| typing | 10 | 120x40 | 40 | 0.10 | 49.4 [49.2–50.8] | 52.5 | 53.5 | 49.2 | 0.5 | 5 / 308 | 0 / 0 | 51 / 51 / 165 |
| scroll | 10 | 120x40 | 40 | 0.10 | 49.0 [48.3–49.7] | 66.6 | 68.2 | 48.8 | 0.1 | 4 / 164 | 0 / 0 | 0 / 3657 / 3760 |
| stream | 10 | 120x40 | 329 | 0.10 | 67.7 [67.5–68.9] | 72.4 | 77.2 | 67.6 | 1.2 | 3 / 468 | 0 / 0 | 4044 / 4860 / 4881 |
| resize | 10 | 120x40 | 40 | 0.10 | 83.7 [83.5–84.7] | 85.6 | 87.8 | 83.6 | 142.3 | 4 / 164 | 0 / 0 | 6830 / 6830 / 6830 |
| stream_big_turn | 10 | 120x40 | 8800 | 0.10 | 73.2 [72.8–74.0] | 79.4 | 82.0 | 73.0 | 1.2 | 3 / 468 | 0 / 0 | 4080 / 4879 / 5280 |
| idle | 100 | 80x24 | 220 | 0.13 | 22.4 [21.8–22.6] | 22.8 | 24.8 | 22.3 | 0.1 | 5 / 358 | 0 / 0 | 0 / 0 / 0 |
| typing | 100 | 80x24 | 220 | 0.13 | 23.1 [22.7–23.2] | 23.4 | 24.7 | 22.9 | 0.4 | 6 / 502 | 0 / 0 | 51 / 51 / 160 |
| scroll | 100 | 80x24 | 220 | 0.13 | 33.7 [33.2–33.8] | 34.6 | 37.0 | 33.5 | 0.1 | 4 / 161 | 0 / 0 | 1601 / 1745 / 1769 |
| stream | 100 | 80x24 | 529 | 0.13 | 29.6 [29.5–29.9] | 32.3 | 36.0 | 29.5 | 0.9 | 3 / 468 | 0 / 0 | 1671 / 1820 / 1838 |
| resize | 100 | 80x24 | 220 | 0.13 | 117.4 [117.0–117.6] | 120.0 | 126.8 | 117.3 | 56.7 | 5 / 358 | 0 / 0 | 3010 / 3010 / 3010 |
| stream_big_turn | 100 | 80x24 | 10087 | 0.13 | 34.3 [34.1–34.6] | 37.1 | 40.5 | 34.2 | 1.1 | 3 / 468 | 0 / 0 | 1714 / 1825 / 2114 |
| idle | 100 | 120x40 | 220 | 0.16 | 49.9 [48.9–50.5] | 51.9 | 54.3 | 49.8 | 0.1 | 4 / 164 | 0 / 0 | 0 / 0 / 0 |
| typing | 100 | 120x40 | 220 | 0.15 | 49.6 [49.5–51.2] | 52.6 | 53.5 | 49.4 | 0.5 | 5 / 308 | 0 / 0 | 51 / 51 / 165 |
| scroll | 100 | 120x40 | 220 | 0.15 | 74.4 [73.6–74.6] | 76.3 | 77.3 | 74.2 | 0.1 | 4 / 164 | 0 / 0 | 3210 / 3675 / 3775 |
| stream | 100 | 120x40 | 509 | 0.15 | 68.0 [67.6–68.2] | 72.2 | 76.4 | 67.9 | 1.1 | 3 / 468 | 0 / 0 | 4051 / 4860 / 4881 |
| resize | 100 | 120x40 | 220 | 0.16 | 83.9 [83.6–84.5] | 86.0 | 87.7 | 83.8 | 140.0 | 4 / 164 | 0 / 0 | 6830 / 6830 / 6830 |
| stream_big_turn | 100 | 120x40 | 8980 | 0.16 | 73.3 [72.6–73.5] | 79.6 | 82.8 | 73.1 | 1.2 | 3 / 468 | 0 / 0 | 4080 / 4879 / 5280 |
| idle | 1000 | 80x24 | 2020 | 0.96 | 22.2 [21.6–22.5] | 22.8 | 25.0 | 22.1 | 0.1 | 5 / 359 | 0 / 0 | 0 / 0 / 0 |
| typing | 1000 | 80x24 | 2020 | 0.96 | 23.0 [22.8–23.3] | 23.6 | 25.4 | 22.9 | 0.4 | 6 / 503 | 0 / 0 | 51 / 51 / 160 |
| scroll | 1000 | 80x24 | 2020 | 0.95 | 33.5 [33.4–34.0] | 34.4 | 36.4 | 33.4 | 0.1 | 4 / 161 | 0 / 0 | 1601 / 1747 / 1771 |
| stream | 1000 | 80x24 | 2329 | 0.95 | 29.6 [29.2–29.9] | 32.1 | 37.0 | 29.5 | 0.9 | 3 / 468 | 0 / 0 | 1671 / 1820 / 1838 |
| resize | 1000 | 80x24 | 2020 | 0.95 | 842.7 [839.3–845.8] | 851.0 | 860.4 | 842.5 | 57.0 | 5 / 359 | 0 / 0 | 3010 / 3010 / 3010 |
| stream_big_turn | 1000 | 80x24 | 11887 | 0.94 | 34.1 [33.6–34.5] | 36.9 | 39.5 | 34.0 | 1.0 | 3 / 468 | 0 / 0 | 1714 / 1825 / 2114 |
| idle | 1000 | 120x40 | 2020 | 0.73 | 49.1 [48.5–50.1] | 52.2 | 53.1 | 48.9 | 0.1 | 4 / 164 | 0 / 0 | 0 / 0 / 0 |
| typing | 1000 | 120x40 | 2020 | 0.72 | 49.7 [49.4–51.3] | 52.7 | 53.9 | 49.6 | 0.5 | 5 / 308 | 0 / 0 | 51 / 51 / 165 |
| scroll | 1000 | 120x40 | 2020 | 0.71 | 75.0 [74.2–75.4] | 76.9 | 78.4 | 74.8 | 0.1 | 4 / 164 | 0 / 0 | 3244 / 3693 / 3790 |
| stream | 1000 | 120x40 | 2309 | 0.71 | 68.2 [67.0–68.8] | 72.5 | 77.7 | 68.0 | 1.2 | 3 / 468 | 0 / 0 | 4051 / 4860 / 4881 |
| resize | 1000 | 120x40 | 2020 | 0.72 | 84.0 [83.2–84.4] | 85.6 | 88.5 | 83.8 | 140.6 | 4 / 164 | 0 / 0 | 6830 / 6830 / 6830 |
| stream_big_turn | 1000 | 120x40 | 10780 | 0.71 | 73.3 [72.8–74.0] | 79.2 | 83.6 | 73.1 | 1.1 | 3 / 468 | 0 / 0 | 4080 / 4879 / 5280 |

| workload | input | cols | rows out | build ms (cpu) | allocs | cold frame ms | hot frame µs |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| markdown | 256 KiB / 10452 lines | 80 | 12062 | 0.54 (0.54) | 6841 | 2.46 | 35.4 |
| markdown | 256 KiB / 10452 lines | 200 | 11057 | 0.51 (0.51) | 6841 | 2.34 | 72.4 |
| markdown | 1024 KiB / 41661 lines | 80 | 48076 | 2.20 (2.20) | 27246 | 11.09 | 37.3 |
| markdown | 1024 KiB / 41661 lines | 200 | 44069 | 2.19 (2.19) | 27246 | 10.00 | 73.4 |
| diff_unified | 1530 KiB / 26000 lines | - | 27000 | 4.02 (4.02) | 2000 | - | - |
| diff_split | 1530 KiB / 26000 lines | - | 17000 | 3.91 (3.91) | 2000 | - | - |

**80x24** — cold start → first frame p50 2.0 ms (p95 2.6, n=12); startup CPU p50 3.8 ms; idle peak RSS p50 8.6 MiB

| scenario | keypress→frame p50 ms (med [min–max]) | p95 | bytes/frame | fps | gap p50 / p95 / max ms | late >25 ms | dropped (est.) | cpu % core | RSS MiB |
| :-- | :-- | --: | --: | --: | :-- | --: | --: | --: | --: |
| keypress_0turns | 0.08 [0.07–0.12] | 0.13 | 182 | | | | | | 8.6 |
| keypress_100turns | 0.11 [0.08–0.12] | 0.14 | 190 | | | | | | 17.5 |
| stream_0turns | | | 312 | 60.7 | 16.74 / 16.78 / 16.84 | 0 | 0 | 1.0 | 11.1 |
| stream_100turns | | | 1859 | 60.7 | 16.74 / 16.79 / 16.86 | 0 | 0 | 1.2 | 19.1 |
| stream_fast_100turns | | | 2099 | 60.8 | 16.73 / 16.77 / 16.85 | 0 | 0 | 2.5 | 21.1 |
| stream_long_answer | | | 2206 | 60.4 | 16.73 / 16.75 / 17.25 | 0 | 0 | 3.6 | 38.0 |
| resize_100turns | resize→frame p50 0.59 (max 0.90) | | 4258 | | | | | | 14.6 |

**120x40** — cold start → first frame p50 3.3 ms (p95 3.5, n=12); startup CPU p50 6.5 ms; idle peak RSS p50 9.2 MiB

| scenario | keypress→frame p50 ms (med [min–max]) | p95 | bytes/frame | fps | gap p50 / p95 / max ms | late >25 ms | dropped (est.) | cpu % core | RSS MiB |
| :-- | :-- | --: | --: | --: | :-- | --: | --: | --: | --: |
| keypress_0turns | 0.23 [0.21–0.27] | 0.36 | 226 | | | | | | 9.3 |
| keypress_100turns | 0.29 [0.18–0.31] | 0.36 | 193 | | | | | | 18.2 |
| stream_0turns | | | 156 | 60.7 | 16.74 / 16.84 / 16.92 | 0 | 0 | 1.6 | 11.8 |
| stream_100turns | | | 163 | 60.8 | 16.72 / 16.82 / 17.29 | 0 | 0 | 1.4 | 19.7 |
| stream_fast_100turns | | | 5614 | 60.8 | 16.72 / 16.82 / 16.89 | 0 | 0 | 2.7 | 21.3 |
| stream_long_answer | | | 5662 | 60.4 | 16.72 / 16.77 / 17.14 | 0 | 0 | 3.8 | 37.8 |
| resize_100turns | resize→frame p50 0.93 (max 1.16) | | 8707 | | | | | | 15.5 |

## Live Local LLM PTY Streaming (`qwen4-35b-a3b` @ `127.0.0.1:9527/v1`)

Measured strictly serially (`-j 1`) against the unified local Basalt gateway (`ZBIT_LIVE_URL=http://127.0.0.1:9527/v1`,
auto-discovered model `qwen4-35b-a3b`, 262,144-token context on RTX 5090). This check is gated behind `--live` and
never runs during offline `zig build test-all`.

### Methodology
- `bench/tui_pty_metrics.py --live` configures an isolated `zbit` session (`tui.view=verbose`, `effort=low`,
  `max_tokens=900`) so **every** streamed token — both `reasoning_content` thinking tokens and mixed Chinese (`中文`) /
  English Markdown prose, `**bold**` / `` `inline code` ``, a 22-line ```` ```zig ```` code block, a 4-row Markdown
  table, and a bulleted list — visibly mutates and scrolls the terminal grid on screen.
- A single-threaded `TCP_NODELAY` loopback SSE observer forwards `zbit`'s unmodified agent prompt + tool schema (`2,280`
  prompt tokens) to `127.0.0.1:9527/v1/chat/completions` line-by-line with immediate flush, recording exact upstream
  first-token arrival (`upstream_ttft_ms`), exact `usage.completion_tokens` / `reasoning_tokens`, and the exact
  synchronized `CSI ?2026h ... CSI ?2026l` frame timestamps on the PTY master.
- **Cold-prefill vs warm-KV TTFT**: Run 1 of `80x24` prefills `zbit`'s 2,280-token agent system prompt + tool
  definitions (`144.6–150.6 ms` end-to-end TTFT-to-screen); subsequent runs hit Basalt's prefix KV cache (`18.0–23.4 ms`
  end-to-end TTFT-to-screen). Pure TUI latency from first SSE token arrival to the first flushed screen frame
  (`TUI SSE→screen`) is **`0.20–0.23 ms` p50 (`200–230 µs`)**.

### Live Baseline (`main@c75ff38`, ReleaseFast, `n=5` serial runs/size)

| size | TTFT→screen p50 ms [min–max] | upstream TTFT p50 ms | TUI SSE→screen p50 ms | tok/s p50 | tokens p50 (think / ans) | fps p50 | gap p50 / p95 / max ms | late >25 ms | dropped | term B/tok p50 | term B/frame p50 | TUI CPU % core | CPU µs/tok | peak RSS (VmHWM) MiB |
| :-- | :-- | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| 80x24 | 19.3 [17.7–144.6] | 18.0 | 0.23 | 476 | 900 (452 / 448) | 61.0 | 16.74 / 16.80 / 16.88 | 0 | 0 | 76.9 | 175 | 1.98% | 44.4 | 10.0 |
| 120x40 | 20.0 [18.4–20.4] | 18.3 | 0.23 | 450 | 900 (450 / 450) | 61.0 | 16.73 / 16.83 / 16.93 | 0 | 0 | 102.8 | 157 | 1.88% | 44.4 | 10.7 |

### Live Post-merge Results (`perf/tui-metrics` on `main@aa01287`, ReleaseFast, `n=5` serial runs/size, [`tui_metrics_live.json`](tui_metrics_live.json))

| size | TTFT→screen p50 ms [min–max] | upstream TTFT p50 ms | TUI SSE→screen p50 ms | tok/s p50 | tokens p50 (think / ans) | fps p50 | gap p50 / p95 / max ms | late >25 ms | dropped | term B/tok p50 | term B/frame p50 | TUI CPU % core | CPU µs/tok | peak RSS (VmHWM) MiB |
| :-- | :-- | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| 80x24 | 20.5 [19.2–150.6] | 18.9 | 0.23 | 445 | 900 (451 / 449) | 60.6 | 16.73 / 16.77 / 16.88 | 0 | 0 | 78.5 | 166 | 2.33% | 55.6 | 11.0 |
| 120x40 | 19.0 [18.0–19.6] | 17.0 | 0.20 | 437 | 900 (450 / 450) | 60.4 | 16.73 / 16.82 / 16.98 | 0 | 0 | 96.3 | 158 | 2.75% | 66.7 | 11.7 |

- **Zero dropped or late frames** across all `10` live `qwen4-35b-a3b` runs (`~1,000` frames at `437–445 tok/s`): max
  inter-frame gap was **`16.88 ms`** (`80x24`) and **`16.98 ms`** (`120x40`), well under the `25.0 ms` late threshold.
- **Sub-millisecond TUI first-token paint**: `zbit` turns the first arriving SSE token into a flushed synchronized
  terminal frame in **`0.23 ms` (`80x24`) / `0.20 ms` (`120x40`)** (`prompt_ack_ms` on pressing `Enter` is `0.14–0.16 ms`).
- **Diff-output & resource efficiency**: `vaxis` cell diffing + 60 Hz stream coalescing (~7.4 tokens coalesced per frame
  at ~445 tok/s) writes only **`78.5 B/tok`** (`166 B/frame` p50 at `80x24`) and **`96.3 B/tok`** (`158 B/frame` p50 at
  `120x40`, down from `102.8 B/tok` on baseline), using **`2.33%–2.75%`** of a single CPU core and **`11.0–11.7 MiB`**
  peak RSS (`VmHWM`).
