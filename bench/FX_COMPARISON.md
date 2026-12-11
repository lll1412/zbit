# zbit vs fx.sh Head-to-Head Benchmark Report

- **`zbit`**: `zbit 0.1.0 (zig 0.17.1)` (`zig build -Doptimize=ReleaseFast`)
- **`fx`**: `v0.0.19` (official Linux x86_64 release from `releases.fx.sh`)
- Same host, isolated temp `HOME` / `XDG_CONFIG_HOME` / `ZBIT_CONFIG_DIR`, `/home/l/.config/zbit/config.json` untouched

## 1. Binary Size & Linkage

| Binary | Build / Linkage | Size (Bytes) | Size (MiB) |
| :--- | :--- | ---: | ---: |
| `zbit` (default ReleaseFast) | ReleaseFast static ELF (default `-Dstrip=true`) | 3,029,888 | 2.89 |
| `zbit` (`strip`) | ReleaseFast static ELF, stripped | 3,029,888 | 2.89 |
| `fx` (`v0.0.19`) | Official release static ELF, stripped | 10,853,984 | 10.35 |

## 2. Cold-Start CLI Latency (30 runs, 5 warmups) & Peak RSS (`VmHWM`)

| Command | Mean (ms) | Stddev (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `zbit --version` | 1.14 | 0.02 | 1.13 | 1.18 | 1,372 |
| `fx --version` | 1.14 | 0.03 | 1.13 | 1.21 | 1,384 |
| `zbit --help` | 1.18 | 0.02 | 1.18 | 1.22 | 1,372 |
| `fx help` | 1.15 | 0.04 | 1.13 | 1.25 | 1,128 |
| `zbit doctor --json` | 1.14 | 0.03 | 1.13 | 1.23 | 1,752 |
| `fx status --json` | 1.12 | 0.01 | 1.12 | 1.14 | 2,152 |

## 3a. Single-Turn 0ms Mock SSE Headless Loop & Prompt Payload Footprint

| Command | Mean (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) | Req #1 Payload (Bytes) | Tools Sent |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `zbit run -p (with WAL)` | 2.69 | 2.69 | 2.81 | 2,916 | 4,912 | 9 |
| `fx ask (--no-save)` | 1.86 | 1.90 | 1.99 | 5,736 | 17,277 | 11 |
| `fx ask (session saved)` | 2.49 | 2.51 | 2.62 | 6,504 | 20,859 | 12 |

## 3b. 12-Tool Call Loop (4× `read` + 4× `grep` + 4× `bash`/`shell` on 0ms Mock SSE)

| Workload | LLM Hops | Tool Calls | Mean (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `zbit 12-tool loop (13 seq hops + WAL)` | 13 | 12 | 6.93 | 6.92 | 7.01 | 3,172 |
| `fx 12-tool loop (13 seq hops + session)` | 13 | 12 | 49.65 | 49.32 | 51.23 | 9,064 |

## 4. Interactive 80×24 PTY First Rendered Frame (5 runs)

| Binary | Mean (ms) | p50 (ms) | p95 (ms) |
| :--- | ---: | ---: | ---: |
| `zbit PTY first frame (alt-screen)` | 2.46 | 2.45 | 2.58 |
| `fx PTY first frame (inline)` | 203.91 | 203.88 | 204.09 |
