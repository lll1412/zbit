# zbit vs fx.sh Head-to-Head Benchmark Report

> Snapshot captured `2026-12-11 02:02 UTC` (prior to `ask_user_question`, `LoopGuard`, and unified `ZBIT_CONFIG_DIR` storage cleanup).

- **`zbit`**: `zbit 0.1.0 (zig 0.17.1)` (`zig build -Doptimize=ReleaseFast`)
- **`fx`**: `v0.0.20` (official Linux x86_64 release from `releases.fx.sh`)
- Same host, isolated temp `HOME` / `XDG_CONFIG_HOME` / `ZBIT_CONFIG_DIR`, `/home/l/.config/zbit/config.json` untouched

## 1. Binary Size & Linkage

| Binary | Build / Linkage | Size (Bytes) | Size (MiB) |
| :--- | :--- | ---: | ---: |
| `zbit` (default ReleaseFast) | ReleaseFast static ELF (default `-Dstrip=true`) | 2,818,504 | 2.69 |
| `zbit` (`strip`) | ReleaseFast static ELF, stripped | 2,818,504 | 2.69 |
| `fx` (`v0.0.20`) | Official release static ELF, stripped | 10,765,200 | 10.27 |

## 2. Cold-Start CLI Latency (30 runs, 5 warmups) & Peak RSS (`VmHWM`)

| Command | Mean (ms) | Stddev (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `zbit --version` | 1.15 | 0.02 | 1.15 | 1.19 | 1,072 |
| `fx --version` | 1.14 | 0.01 | 1.14 | 1.16 | 1,288 |
| `zbit --help` | 1.14 | 0.01 | 1.14 | 1.16 | 1,072 |
| `fx help` | 1.14 | 0.02 | 1.14 | 1.20 | 1,064 |
| `zbit doctor --json` | 1.15 | 0.02 | 1.14 | 1.19 | 1,332 |
| `fx status --json` | 1.15 | 0.02 | 1.14 | 1.21 | 2,120 |

## 3a. Single-Turn 0ms Mock SSE Headless Loop & Prompt Payload Footprint

| Command | Mean (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) | Req #1 Payload (Bytes) | Tools Sent |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `zbit run -p (with WAL)` | 2.81 | 2.79 | 2.94 | 2,716 | 4,499 | 8 |
| `fx ask (--no-save)` | 3.96 | 3.96 | 4.10 | 5,384 | 17,634 | 11 |
| `fx ask (session saved)` | 4.73 | 4.78 | 4.88 | 6,408 | 21,216 | 12 |

## 3b. 12-Tool Call Loop (4× `read` + 4× `grep` + 4× `bash`/`shell` on 0ms Mock SSE)

| Workload | LLM Hops | Tool Calls | Mean (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `zbit 12-tool loop (13 seq hops + WAL)` | 13 | 12 | 7.46 | 7.08 | 9.17 | 3,228 |
| `fx 12-tool loop (13 seq hops + session)` | 13 | 12 | 53.16 | 52.55 | 55.67 | 9,992 |

## 4. Interactive 80×24 PTY First Rendered Frame (5 runs)

| Binary | Mean (ms) | p50 (ms) | p95 (ms) |
| :--- | ---: | ---: | ---: |
| `zbit PTY first frame (alt-screen)` | 2.42 | 2.40 | 2.69 |
| `fx PTY first frame (inline)` | 203.88 | 204.19 | 204.34 |
