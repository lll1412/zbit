# zbit Performance Baseline Report (ReleaseFast)

- Binary size (`zbit`, ReleaseFast): `16,382,344` bytes (15.62 MiB)
- Config isolation: temporary `HOME` / `ZBIT_CONFIG_DIR` (`/home/l/.config/zbit/config.json` untouched)

## Layer 1 — Core & TUI Microbenchmarks (`zbit-bench --json`)

- **SegmentStore (1 MiB, 256×4KB, 0 fsync)**: CPU p50 `0.59 us`, p95 `0.95 us`, p99 `5.48 us`
- **SSE Scanner (~1 MiB, zero alloc)**: `1500.0 MB/s`, `16215843 frames/s`, heap allocs `0`
- **Arena 1000 turns (`retain_with_limit=4MiB`)**: peak `9,452,756 B`, retained `4,194,360 B`, post-stabilize allocs `0`
- **In-process Grep (`src/`)**: `873.7 MB/s`, wall p50 `993.60 us`
- **WAL append+fsync**: serialize+CRC32 CPU p50 `0.42 us`, total wall p50 `506.61 us`

### TUI 80x24 `renderFrame` Scaling

| Turns | `turn_fold` | Visual Rows | Frame Allocs | Peak Frame Arena (KiB) | Wall p50 (ms) | Wall p95 (ms) | CPU p50 (ms) |
| ---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| 100 | `auto` | 125 | 259 | 87.4 | 0.081 | 0.084 | 0.081 |
| 100 | `off` | 1399 | 1528 | 638.6 | 0.181 | 0.184 | 0.181 |
| 1000 | `auto` | 1025 | 2058 | 797.2 | 0.653 | 0.658 | 0.653 |
| 1000 | `off` | 13999 | 15035 | 5407.6 | 1.577 | 1.610 | 1.577 |

## Layer 2 — Cold-Start Latency & Peak RSS (`VmHWM`)

| Command | Samples | Mean (ms) | Stddev (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `zbit --version` | 15 | 1.17 | 0.03 | 1.15 | 1.25 | 1,368 |
| `zbit config` | 15 | 1.17 | 0.04 | 1.16 | 1.32 | 1,944 |
| `zbit ext list` | 15 | 1.14 | 0.02 | 1.13 | 1.21 | 1,688 |
| `pi --version` | 10 | 113.78 | 0.08 | 113.81 | 113.91 | 103,756 |
| `codex --version` | 10 | 29.82 | 4.83 | 31.43 | 31.47 | 49,024 |

## Layer 3 — End-to-End 15-Step Multi-Tool Loop (0ms Mock OpenAI SSE)

- **Workload**: 15 sequential tool calls (`read`, `grep`, `bash` × 5 rounds) + 1 final stop (`16` LLM hops)
- **Total wall time**: `110.16 ms` (`6.88 ms/hop` incl. process startup & WAL)
- **Peak RSS (`VmHWM`)**: `3,860 KiB` | **WAL size**: `7,282 bytes`

## Layer 4 — OS Scheduler / Page-Fault & Hardware Counters (`zbit-bench`)

- `perf stat` exit code: `1` (`kernel.perf_event_paranoid=4`)
- Note: hardware PMU counters blocked without `CAP_PERFMON` (`perf_event_paranoid=4`); fallback `/usr/bin/time -v` rusage counters collected:
- `user_time_s`: `0.11`
- `system_time_s`: `0.01`
- `max_rss_kib`: `9184`
- `minor_page_faults`: `26489`
- `major_page_faults`: `0`
- `voluntary_ctx_switches`: `93`
- `involuntary_ctx_switches`: `3`
