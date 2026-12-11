# zbit Performance Baseline Report (ReleaseFast)

- Binary size (`zbit`, ReleaseFast): `3,029,888` bytes (2.89 MiB)
- Config isolation: temporary `HOME` / `ZBIT_CONFIG_DIR` (`/home/l/.config/zbit/config.json` untouched)

## Layer 1 — Core & TUI Microbenchmarks (`zbit-bench --json`)

- **SegmentStore (1 MiB, 256×4KB, 0 fsync)**: CPU p50 `0.72 us`, p95 `1.11 us`, p99 `13.96 us`
- **SSE Scanner (~1 MiB, zero alloc)**: `1134.8 MB/s`, `12268574 frames/s`, heap allocs `0`
- **Arena 1000 turns (`retain_with_limit=4MiB`)**: peak `9,452,756 B`, retained `4,194,360 B`, post-stabilize allocs `0`
- **In-process Grep (`src/`)**: `876.5 MB/s`, wall p50 `1395.84 us`
- **WAL append+fsync**: serialize+CRC32 CPU p50 `0.42 us`, total wall p50 `444.66 us`

### TUI 80x24 `renderFrame` Scaling

| Turns | `turn_fold` | Visual Rows | Frame Allocs | Frame Arena (KiB) | Cache Arena (KiB) | Cold (ms) | Hot p50 (ms) | Hot p95 (ms) | CPU p50 (ms) |
| ---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 100 | `auto` | 123 | 9 | 1.0 | 115.7 | 0.157 | 0.019 | 0.020 | 0.019 |
| 100 | `off` | 1299 | 9 | 1.0 | 1132.7 | 0.391 | 0.019 | 0.020 | 0.019 |
| 1000 | `auto` | 1023 | 9 | 1.0 | 1033.0 | 0.777 | 0.020 | 0.020 | 0.020 |
| 1000 | `off` | 12999 | 9 | 1.0 | 9983.2 | 3.257 | 0.020 | 0.020 | 0.020 |

## Layer 2 — Cold-Start Latency & Peak RSS (`VmHWM`)

| Command | Samples | Mean (ms) | Stddev (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `zbit --version` | 15 | 1.16 | 0.03 | 1.15 | 1.21 | 1,372 |
| `zbit config` | 15 | 1.14 | 0.02 | 1.14 | 1.19 | 1,628 |
| `zbit ext list` | 15 | 1.16 | 0.04 | 1.14 | 1.26 | 1,372 |
| `pi --version` | 10 | 113.79 | 0.06 | 113.81 | 113.89 | 101,784 |
| `codex --version` | 10 | 31.44 | 0.05 | 31.45 | 31.54 | 48,864 |

## Layer 3 — End-to-End 15-Step Multi-Tool Loop (0ms Mock OpenAI SSE)

- **Workload**: 15 sequential tool calls (`read`, `grep`, `bash` × 5 rounds) + 1 final stop (`16` LLM hops)
- **Total wall time**: `9.40 ms` (`0.59 ms/hop` incl. process startup & WAL)
- **Peak RSS (`VmHWM`)**: `3,428 KiB` | **WAL size**: `17,789 bytes`

## Layer 4 — OS Scheduler / Page-Fault & Hardware Counters (`zbit-bench`)

- `perf stat` exit code: `1` (`kernel.perf_event_paranoid=4`)
- Note: hardware PMU counters blocked without `CAP_PERFMON` (`perf_event_paranoid=4`); fallback `/usr/bin/time -v` rusage counters collected:
- `user_time_s`: `0.10`
- `system_time_s`: `0.00`
- `max_rss_kib`: `18096`
- `minor_page_faults`: `6672`
- `major_page_faults`: `0`
- `voluntary_ctx_switches`: `94`
- `involuntary_ctx_switches`: `1`
