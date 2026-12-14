#!/usr/bin/env python3
"""
ZBIT performance measurements against a loopback model.

Measures:
  Layer 1: Core Zig microbenchmarks (`zbit-bench --json`), including 80x24 Vaxis TUI renderFrame scaling
  Layer 2: Cold-start latency (mean/stddev/p50/p95/max) & peak RSS (VmHWM) + comparison with `pi` and `codex`
  Layer 3: 15-step multi-tool headless agent loop (`read` / `grep` / `bash`) against a 0ms mock OpenAI SSE server
  Layer 4: Hardware & kernel counters via `perf stat` on `zbit-bench`

Strict isolation: all `zbit` invocations run inside a temporary `HOME`, `ZBIT_CONFIG_DIR`, and workspace.
No live model is required. External CLI version probes are opt-in.
"""

from __future__ import annotations

import argparse
import hashlib
import http.server
import platform
import json
import math
import os
import re
import shutil
import signal
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path


ROOT_DIR = Path(__file__).resolve().parent.parent


class BenchMockState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.step = 0
        self.receipts = []


def make_mock_handler(state: BenchMockState):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:
            return

        def do_GET(self) -> None:
            if self.path.startswith("/v1/models") or self.path == "/models":
                body = json.dumps(
                    {
                        "object": "list",
                        "data": [{"id": "mock-bench", "object": "model", "context_window": 131072}],
                    }
                ).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            self.send_response(404)
            self.end_headers()

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            request = json.loads(self.rfile.read(length))
            with state.lock:
                cur_step = state.step
                if cur_step:
                    last = request["messages"][-1]
                    state.receipts.append((last.get("role"), last.get("tool_call_id"), last.get("content")))
                state.step += 1

            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()

            if cur_step < 15:
                round_idx = cur_step // 3
                kind = cur_step % 3
                if kind == 0:
                    tool_name = "read"
                    args = json.dumps({"path": "target.txt", "offset": 1 + round_idx * 35, "limit": 35})
                elif kind == 1:
                    tool_name = "grep"
                    args = json.dumps({"pattern": f"line {1 + round_idx * 35:03d}", "path": ".", "glob": "target.txt"})
                else:
                    tool_name = "bash"
                    args = json.dumps({"command": f"echo bench_round_{round_idx}"})
                payload = {
                    "id": f"bench-{cur_step}",
                    "object": "chat.completion.chunk",
                    "choices": [
                        {
                            "index": 0,
                            "delta": {
                                "tool_calls": [
                                    {
                                        "index": 0,
                                        "id": f"call_{cur_step}",
                                        "type": "function",
                                        "function": {"name": tool_name, "arguments": args},
                                    }
                                ]
                            },
                            "finish_reason": "tool_calls",
                        }
                    ],
                    "usage": {"prompt_tokens": 600 + cur_step * 40, "completion_tokens": 12},
                }
            else:
                payload = {
                    "id": "bench-final",
                    "object": "chat.completion.chunk",
                    "choices": [{"index": 0, "delta": {"content": "Benchmark 15-step loop complete.\n"}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 1200, "completion_tokens": 8},
                }

            self.wfile.write(f"data: {json.dumps(payload)}\n\n".encode("utf-8"))
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()

    return Handler


class ThreadingServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def compute_stats_ms(samples_ns: list[int]) -> dict:
    s_ms = sorted(x / 1_000_000.0 for x in samples_ns)
    n = len(s_ms)
    mean = sum(s_ms) / n
    var = sum((x - mean) ** 2 for x in s_ms) / n
    return {
        "samples": n,
        "min_ms": round(s_ms[0], 3),
        "p50_ms": round(s_ms[math.ceil(n * .50) - 1], 3),
        "p95_ms": round(s_ms[math.ceil(n * .95) - 1], 3),
        "max_ms": round(s_ms[-1], 3),
        "mean_ms": round(mean, 3),
        "stddev_ms": round(math.sqrt(var), 3),
    }


def measure_rss_kib(cmd: list[str], cwd: Path, env: dict[str, str]) -> int:
    res = subprocess.run(
        ["/usr/bin/time", "-v"] + cmd,
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        timeout=30.0,
    )
    res.check_returncode()
    m = re.search(r"Maximum resident set size \(kbytes\):\s*(\d+)", res.stderr)
    if not m:
        raise RuntimeError("GNU time did not report RSS")
    return int(m.group(1))


def bench_cold_start(label: str, cmd: list[str], cwd: Path, env: dict[str, str], warmup: int = 3, iters: int = 15) -> dict:
    # Popen.wait(timeout=...) polls and rounds sub-ms runs up to the polling interval.
    # Use blocking waits with a Linux watchdog outside the measured interval.
    def expire(*_):
        raise TimeoutError(f"startup timed out: {label}")

    samples_ns = []
    previous = signal.signal(signal.SIGALRM, expire)
    try:
        for index in range(warmup + iters):
            signal.alarm(15)
            start = time.perf_counter_ns()
            subprocess.run(cmd, cwd=cwd, env=env, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, check=True)
            elapsed = time.perf_counter_ns() - start
            signal.alarm(0)
            if index >= warmup:
                samples_ns.append(elapsed)
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)
    stats = compute_stats_ms(samples_ns)
    stats["label"] = label
    stats["rss_kib"] = measure_rss_kib(cmd, cwd, env)
    return stats


def run_perf_stat(bench_bin: Path, cwd: Path, env: dict[str, str]) -> dict:
    events = "task-clock,context-switches,page-faults,cycles,instructions,branches,branch-misses"
    paranoid_path = Path("/proc/sys/kernel/perf_event_paranoid")
    paranoid = paranoid_path.read_text(encoding="utf-8").strip() if paranoid_path.exists() else "unknown"
    res = subprocess.run(
        ["perf", "stat", "-x,", "-e", events, str(bench_bin)],
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        timeout=60.0,
    ) if shutil.which("perf", path=env["PATH"]) else None
    counters: dict[str, str] = {}
    if res is not None and res.returncode == 0:
        for line in res.stderr.splitlines():
            parts = [p.strip() for p in line.split(",")]
            if len(parts) >= 3 and parts[2]:
                counters[parts[2]] = parts[0]

    # Always collect unprivileged kernel scheduler & page-fault counters via /usr/bin/time -v
    t_res = subprocess.run(
        ["/usr/bin/time", "-v", str(bench_bin)],
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        timeout=60.0,
    )
    t_res.check_returncode()
    os_counters: dict[str, str] = {}
    for label, pat in [
        ("user_time_s", r"User time \(seconds\):\s*([0-9.]+)"),
        ("system_time_s", r"System time \(seconds\):\s*([0-9.]+)"),
        ("max_rss_kib", r"Maximum resident set size \(kbytes\):\s*(\d+)"),
        ("minor_page_faults", r"Minor \(reclaiming a frame\) page faults:\s*(\d+)"),
        ("major_page_faults", r"Major \(requiring I/O\) page faults:\s*(\d+)"),
        ("voluntary_ctx_switches", r"Voluntary context switches:\s*(\d+)"),
        ("involuntary_ctx_switches", r"Involuntary context switches:\s*(\d+)"),
    ]:
        m = re.search(pat, t_res.stderr)
        if m:
            os_counters[label] = m.group(1)

    return {
        "perf_exit_code": res.returncode if res else None,
        "perf_event_paranoid": paranoid,
        "counters": counters,
        "os_rusage": os_counters,
        "raw_stderr": res.stderr.strip() if res else "perf unavailable",
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Run the Linux ReleaseFast benchmark with a loopback fixture.")
    parser.add_argument("--output-dir", type=Path, default=ROOT_DIR / "zig-out" / "bench")
    parser.add_argument("--compare-cli", action="store_true", help="also time installed pi and codex")
    parser.add_argument("--zbit", type=Path, default=ROOT_DIR / "zig-out/bin/zbit")
    parser.add_argument("--bench", type=Path, default=ROOT_DIR / "zig-out/bin/zbit-bench")
    parser.add_argument("--build-mode", default="unspecified", choices=("fast", "small", "safe", "Debug", "unspecified"))
    args = parser.parse_args()
    zbit_bin, bench_bin = args.zbit.resolve(), args.bench.resolve()
    args.output_dir.mkdir(parents=True, exist_ok=True)
    results_json = args.output_dir / "baseline_results.json"
    report_md = args.output_dir / "BASELINE_REPORT.md"
    if not sys.platform.startswith("linux") or not Path("/usr/bin/time").exists():
        parser.error("the full suite needs Linux and GNU time; use zbit-bench --json elsewhere")
    if not zbit_bin.is_file() or not bench_bin.is_file():
        parser.error("build zbit and zbit-bench with zig build -Doptimize=ReleaseFast first")

    tmp_root = Path(tempfile.mkdtemp(prefix="zbit_bench_"))
    try:
        home_dir = tmp_root / "home"
        cfg_dir = tmp_root / "zbit_config"
        ws_dir = tmp_root / "workspace"
        home_dir.mkdir()
        cfg_dir.mkdir()
        ws_dir.mkdir()

        target_lines = [f"line {i:03d}: BENCH_TOKEN payload value={i}\n" for i in range(1, 201)]
        (ws_dir / "target.txt").write_text("".join(target_lines), encoding="utf-8")

        env = {"PATH": os.environ.get("PATH", os.defpath), "LC_ALL": "C",
               "HOME": str(home_dir), "XDG_CONFIG_HOME": str(cfg_dir),
               "ZBIT_CONFIG_DIR": str(cfg_dir), "TMPDIR": str(tmp_root)}

        # Layer 1: Zig core & TUI microbenchmarks
        bench_res = subprocess.run(
            [str(bench_bin), "--json"],
            cwd=str(ROOT_DIR),
            env=env,
            capture_output=True,
            text=True,
            check=True,
            timeout=60.0,
        )
        layer1 = json.loads(bench_res.stdout.strip())
        layouts = {}
        for layout in ("focus", "settings"):
            result = subprocess.run([str(bench_bin), "--json", "--tui-" + layout],
                                    cwd=ROOT_DIR, env=env, capture_output=True, check=True, timeout=60)
            layouts[layout] = json.loads(result.stdout)
            if layouts[layout].get("tui_layout") != layout:
                raise RuntimeError(f"wrong TUI workload: {layout}")

        # Prepare isolated config for cold-start & E2E loop
        subprocess.run([str(zbit_bin), "config", "set", "model", "mock-bench"], cwd=str(ws_dir), env=env, capture_output=True, check=True, timeout=15)

        # Layer 2: Cold-start & Peak RSS + comparison vs installed CLI tools
        cold_starts = [
            bench_cold_start("zbit --version", [str(zbit_bin), "--version"], ws_dir, env),
            bench_cold_start("zbit config", [str(zbit_bin), "config"], ws_dir, env),
            bench_cold_start("zbit ext list", [str(zbit_bin), "ext", "list"], ws_dir, env),
        ]

        for name in (("pi", "codex") if args.compare_cli else ()):
            bin_path = shutil.which(name)
            if bin_path:
                resolved = Path(bin_path).resolve()
                cs = bench_cold_start(f"{name} --version", [str(resolved), "--version"], ws_dir, env, warmup=2, iters=10)
                cs["path"] = str(resolved)
                cold_starts.append(cs)

        # Layer 3: 15-step multi-tool E2E harness overhead
        mock_state = BenchMockState()
        server = ThreadingServer(("127.0.0.1", 0), make_mock_handler(mock_state))
        port = server.server_address[1]
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            env["ZBIT_ENDPOINT"] = f"http://127.0.0.1:{port}/v1"
            e2e_cmd = [
                str(zbit_bin),
                "run",
                "-p",
                "Run 15 step harness benchmark",
                "--permission-mode",
                "auto",
            ]
            t0 = time.perf_counter_ns()
            e2e_res = subprocess.run(
                ["/usr/bin/time", "-v"] + e2e_cmd,
                cwd=str(ws_dir),
                env=env,
                capture_output=True,
                text=True,
                timeout=30.0,
            )
            t1 = time.perf_counter_ns()
            if e2e_res.returncode != 0:
                raise RuntimeError(f"E2E bench exited {e2e_res.returncode}:\n{e2e_res.stdout}\n{e2e_res.stderr}")
            if mock_state.step != 16:
                raise RuntimeError(f"Expected 16 LLM hops (15 tool calls + 1 stop), got {mock_state.step}")
            for i, (role, call_id, content) in enumerate(mock_state.receipts):
                expected = f"bench_round_{i // 3}" if i % 3 == 2 else f"line {1 + i // 3 * 35:03d}"
                if role != "tool" or call_id != f"call_{i}" or not content or expected not in content:
                    raise RuntimeError(f"Incorrect tool receipt {i}: {role}, {call_id}, {str(content)[:200]}")
            if len(mock_state.receipts) != 15 or "Benchmark 15-step loop complete" not in e2e_res.stdout:
                raise RuntimeError("Missing receipts or final model response")
            m_rss = re.search(r"Maximum resident set size \(kbytes\):\s*(\d+)", e2e_res.stderr)
            if not m_rss:
                raise RuntimeError("GNU time did not report tool loop RSS")
            e2e_rss_kib = int(m_rss.group(1))
            e2e_wall_ms = (t1 - t0) / 1_000_000.0
            wal_files = sorted((cfg_dir / "sessions").rglob("*.wal"))
            wal_bytes = wal_files[-1].stat().st_size if wal_files else 0
            if not wal_bytes:
                raise RuntimeError("No persisted turn")
            layer3 = {
                "tool_calls": 15,
                "llm_hops": mock_state.step,
                "wall_ms": round(e2e_wall_ms, 3),
                "ms_per_step": round(e2e_wall_ms / max(1, mock_state.step), 3),
                "rss_kib": e2e_rss_kib,
                "wal_bytes": wal_bytes,
            }
        finally:
            server.shutdown()
            server.server_close()

        # Layer 4: perf stat on zbit-bench
        layer4 = run_perf_stat(bench_bin, ROOT_DIR, env)

        results = {
            "suite_version": 2,
            "build_mode": args.build_mode,
            "bench_sha256": hashlib.sha256(bench_bin.read_bytes()).hexdigest(),
            "machine": {"system": platform.system(), "arch": platform.machine()},
            "binary_sha256": hashlib.sha256(zbit_bin.read_bytes()).hexdigest(),
            "tui_workbench": layouts,
            "binary_size_bytes": zbit_bin.stat().st_size,
            "bench_binary_size_bytes": bench_bin.stat().st_size,
            "layer1_microbench": layer1,
            "layer2_cold_start": cold_starts,
            "layer3_e2e_15step_tool_loop": layer3,
            "layer4_perf_stat": layer4,
        }
        results_json.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")

        # Write concise Markdown baseline report
        lines: list[str] = [
            f"# zbit Performance Baseline Report ({args.build_mode})",
            f"- Binary SHA-256 `{results['binary_sha256']}`",
            "",
            f"- Binary size (`zbit`): `{results['binary_size_bytes']:,}` bytes ({results['binary_size_bytes'] / (1024 * 1024):.2f} MiB)",
            "- Config isolation: temporary `HOME` / `ZBIT_CONFIG_DIR`",
            "",
            "## Layer 1 — Core & TUI Microbenchmarks (`zbit-bench --json`)",
            "",
            f"- **SegmentStore ({layer1['segment_store_1mb']['logical_bytes']:,} logical bytes, 0 fsync)**: CPU p50 `{layer1['segment_store_1mb']['cpu_p50_ns']/1000:.2f} us`, p95 `{layer1['segment_store_1mb']['cpu_p95_ns']/1000:.2f} us`, p99 `{layer1['segment_store_1mb']['cpu_p99_ns']/1000:.2f} us`",
            f"- **SSE Scanner (~1 MiB, zero alloc)**: `{layer1['sse_scanner']['mb_per_sec']:.1f} MB/s`, `{layer1['sse_scanner']['frames_per_sec']:.0f} frames/s`, heap allocs `{layer1['sse_scanner']['heap_allocs']}`",
            f"- **Arena 1000 turns (`retain_with_limit=4MiB`)**: peak `{layer1['arena_1000_turns']['peak_backing_bytes']:,} B`, retained `{layer1['arena_1000_turns']['retained_capacity_bytes']:,} B`, post-stabilize allocs `{layer1['arena_1000_turns']['post_stabilize_allocs']}`",
            f"- **In-process Grep (`src/`)**: `{layer1['grep_src_literal']['mb_per_sec']:.1f} MB/s`, wall p50 `{layer1['grep_src_literal']['wall_p50_ns']/1000:.2f} us`",
            f"- **WAL append+fsync**: serialize+CRC32 CPU p50 `{layer1['wal_append_fsync']['serialize_cpu_p50_ns']/1000:.2f} us`, total wall p50 `{layer1['wal_append_fsync']['append_fsync_wall_p50_ns']/1000:.2f} us`",
            "",
            "### TUI 80x24 `renderFrame` Scaling",
            "",
            "| Turns | `turn_fold` | Visual Rows | Frame Allocs | Frame Arena (KiB) | Cache Arena (KiB) | Cold (ms) | Hot p50 (ms) | Hot p95 (ms) | CPU p50 (ms) |",
            "| ---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
        ]
        for tc in layer1["tui_render"]:
            lines.append(
                f"| {tc['turns']} | `{tc['fold_mode']}` | {tc['visual_rows']} | {tc['frame_allocs']} | "
                f"{tc['peak_frame_bytes']/1024:.1f} | {tc.get('peak_cache_bytes', 0)/1024:.1f} | "
                f"{tc.get('cold_wall_ns', 0)/1e6:.3f} | {tc['wall_p50_ns']/1e6:.3f} | {tc['wall_p95_ns']/1e6:.3f} | {tc['cpu_p50_ns']/1e6:.3f} |"
            )

        for layout, workload in layouts.items():
            lines.extend(["", f"### TUI 120x32 {layout}", "",
                          "| Turns | Fold | Cold (ms) | Hot p50 (ms) | Hot p95 (ms) |",
                          "| ---: | --- | ---: | ---: | ---: |"])
            for tc in workload["tui_render"]:
                lines.append(f"| {tc['turns']} | {tc['fold_mode']} | {tc['cold_wall_ns']/1e6:.3f} | "
                             f"{tc['wall_p50_ns']/1e6:.3f} | {tc['wall_p95_ns']/1e6:.3f} |")

        lines.extend(
            [
                "",
                "## Layer 2 — Cold-Start Latency & Peak RSS (`VmHWM`)",
                "",
                "| Command | Samples | Mean (ms) | Stddev (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |",
                "| :--- | ---: | ---: | ---: | ---: | ---: | ---: |",
            ]
        )
        for cs in cold_starts:
            lines.append(
                f"| `{cs['label']}` | {cs['samples']} | {cs['mean_ms']:.2f} | {cs['stddev_ms']:.2f} | "
                f"{cs['p50_ms']:.2f} | {cs['p95_ms']:.2f} | {cs['rss_kib']:,} |"
            )

        lines.extend(
            [
                "",
                "## Layer 3 — End-to-End 15-Step Multi-Tool Loop (0ms Mock OpenAI SSE)",
                "",
                f"- **Workload**: 15 sequential tool calls (`read`, `grep`, `bash` × 5 rounds) + 1 final stop (`{layer3['llm_hops']}` LLM hops)",
                f"- **Total wall time**: `{layer3['wall_ms']:.2f} ms` (`{layer3['ms_per_step']:.2f} ms/hop` incl. process startup & WAL)",
                f"- **Peak RSS (`VmHWM`)**: `{layer3['rss_kib']:,} KiB` | **WAL size**: `{layer3['wal_bytes']:,} bytes`",
                "",
                "## Layer 4 — OS Scheduler / Page-Fault & Hardware Counters (`zbit-bench`)",
                "",
                f"- `perf stat` exit code: `{layer4['perf_exit_code']}` (`kernel.perf_event_paranoid={layer4['perf_event_paranoid']}`)",
            ]
        )
        if layer4["counters"]:
            for k, v in layer4["counters"].items():
                lines.append(f"- perf `{k}`: `{v}`")
        else:
            lines.append("- Note: hardware counters unavailable. See the JSON diagnostics. GNU time provided the following measurements.")
        for k, v in layer4["os_rusage"].items():
            lines.append(f"- `{k}`: `{v}`")

        report_md.write_text("\n".join(lines) + "\n", encoding="utf-8")
        print(f"Benchmarks complete: {results_json} and {report_md}")
        return 0
    finally:
        shutil.rmtree(tmp_root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
