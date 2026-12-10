# zbit vs fx.sh Head-to-Head Benchmark Report

- **`zbit`**: `zbit 0.1.0 (zig 0.17.1)` (`zig build -Doptimize=ReleaseFast`)
- **`fx`**: `v0.0.20` (official Linux x86_64 release from `releases.fx.sh`)
- Same host, isolated temp `HOME` / `XDG_CONFIG_HOME` / `ZBIT_CONFIG_DIR`, `/home/l/.config/zbit/config.json` untouched

## 1. Binary Size & Linkage

| Binary | Build / Linkage | Size (Bytes) | Size (MiB) |
| :--- | :--- | ---: | ---: |
| `zbit` (unstripped) | ReleaseFast static ELF (with DWARF debug_info) | 16,382,344 | 15.62 |
| `zbit` (`strip`) | ReleaseFast static ELF, stripped | 3,037,160 | 2.90 |
| `fx` (`v0.0.20`) | Official release static ELF, stripped | 10,765,200 | 10.27 |

## 2. Cold-Start CLI Latency (30 runs, 5 warmups) & Peak RSS (`VmHWM`)

| Command | Mean (ms) | Stddev (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `zbit --version` | 1.15 | 0.02 | 1.14 | 1.19 | 768 |
| `fx --version` | 1.19 | 0.06 | 1.18 | 1.31 | 1,288 |
| `zbit --help` | 1.15 | 0.02 | 1.14 | 1.20 | 1,288 |
| `fx help` | 1.15 | 0.02 | 1.14 | 1.21 | 1,064 |
| `zbit doctor --json` | 1.14 | 0.01 | 1.14 | 1.16 | 1,288 |
| `fx status --json` | 1.15 | 0.02 | 1.15 | 1.19 | 2,120 |

## 3a. Single-Turn 0ms Mock SSE Headless Loop & Prompt Payload Footprint

| Command | Mean (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) | Req #1 Payload (Bytes) | Tools Sent |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `zbit run -p (with WAL)` | 2.80 | 2.75 | 3.26 | 2,904 | 4,499 | 8 |
| `fx ask (--no-save)` | 4.04 | 4.00 | 4.37 | 5,384 | 17,634 | 11 |
| `fx ask (session saved)` | 4.44 | 4.38 | 4.85 | 6,408 | 21,216 | 12 |

## 3b. 12-Tool Call Loop (4× `read` + 4× `grep` + 4× `bash`/`shell` on 0ms Mock SSE)

| Workload | LLM Hops | Tool Calls | Mean (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `zbit 12-tool loop (13 seq hops + WAL)` | 13 | 12 | 89.81 | 89.46 | 91.53 | 3,160 |
| `fx 12-tool loop (13 seq hops + session)` | 13 | 12 | 52.90 | 52.65 | 55.00 | 9,736 |

## 4. Interactive 80×24 PTY First Rendered Frame (5 runs)

| Binary | Mean (ms) | p50 (ms) | p95 (ms) |
| :--- | ---: | ---: | ---: |
| `zbit PTY first frame (alt-screen)` | 2.27 | 2.24 | 2.63 |
| `fx PTY first frame (inline)` | 204.74 | 204.85 | 205.16 |
