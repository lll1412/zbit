# zbit Performance Baseline Report (ReleaseFast)

> Snapshot captured `2026-12-11 02:02 UTC` (prior to `ask_user_question`, `LoopGuard`, and unified `ZBIT_CONFIG_DIR` storage cleanup).

- Binary size (`zbit`, ReleaseFast): `2,818,504` bytes (2.69 MiB)
- Config isolation: temporary `HOME` / `ZBIT_CONFIG_DIR` (`/home/l/.config/zbit/config.json` untouched)

## Layer 1 — Core & TUI Microbenchmarks (`zbit-bench --json`)

- **SegmentStore (1 MiB, 256×4KB, 0 fsync)**: CPU p50 `0.72 us`, p95 `1.09 us`, p99 `1.95 us`
- **SSE Scanner (~1 MiB, zero alloc)**: `1185.2 MB/s`, `12813036 frames/s`, heap allocs `0`
- **Arena 1000 turns (`retain_with_limit=4MiB`)**: peak `9,452,756 B`, retained `4,194,360 B`, post-stabilize allocs `0`
- **In-process Grep (`src/`)**: `685.3 MB/s`, wall p50 `1351.92 us`
- **WAL append+fsync**: serialize+CRC32 CPU p50 `0.42 us`, total wall p50 `473.43 us`

### TUI 80x24 `renderFrame` Scaling

| Turns | `turn_fold` | Visual Rows | Frame Allocs | Frame Arena (KiB) | Cache Arena (KiB) | Cold (ms) | Hot p50 (ms) | Hot p95 (ms) | CPU p50 (ms) |
| ---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 100 | `auto` | 123 | 9 | 0.7 | 96.2 | 0.167 | 0.019 | 0.019 | 0.018 |
| 100 | `off` | 1299 | 9 | 0.7 | 659.9 | 0.294 | 0.018 | 0.019 | 0.018 |
| 1000 | `auto` | 1023 | 9 | 0.7 | 913.4 | 0.751 | 0.018 | 0.019 | 0.018 |
| 1000 | `off` | 12999 | 9 | 0.7 | 5656.3 | 2.347 | 0.018 | 0.018 | 0.018 |

## Layer 2 — Cold-Start Latency & Peak RSS (`VmHWM`)

| Command | Samples | Mean (ms) | Stddev (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `zbit --version` | 15 | 1.14 | 0.02 | 1.13 | 1.19 | 1,372 |
| `zbit config` | 15 | 1.15 | 0.03 | 1.14 | 1.22 | 1,628 |
| `zbit ext list` | 15 | 1.15 | 0.02 | 1.14 | 1.20 | 1,372 |
| `pi --version` | 10 | 113.76 | 0.03 | 113.76 | 113.81 | 101,492 |
| `codex --version` | 10 | 29.80 | 4.81 | 31.41 | 31.44 | 48,548 |

## Layer 3 — End-to-End 15-Step Multi-Tool Loop (0ms Mock OpenAI SSE)

- **Workload**: 15 sequential tool calls (`read`, `grep`, `bash` × 5 rounds) + 1 final stop (`16` LLM hops)
- **Total wall time**: `9.32 ms` (`0.58 ms/hop` incl. process startup & WAL)
- **Peak RSS (`VmHWM`)**: `2,972 KiB` | **WAL size**: `5,892 bytes`

## Layer 4 — OS Scheduler / Page-Fault & Hardware Counters (`zbit-bench`)

- `perf stat` exit code: `1` (`kernel.perf_event_paranoid=4`)
- Note: hardware PMU counters blocked without `CAP_PERFMON` (`perf_event_paranoid=4`); fallback `/usr/bin/time -v` rusage counters collected:
- `user_time_s`: `0.08`
- `system_time_s`: `0.00`
- `max_rss_kib`: `10952`
- `minor_page_faults`: `4645`
- `major_page_faults`: `0`
- `voluntary_ctx_switches`: `94`
- `involuntary_ctx_switches`: `3`
