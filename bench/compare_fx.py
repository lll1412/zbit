#!/usr/bin/env python3
"""
Apples-to-apples performance comparison: `zbit` (ReleaseFast) vs Vercel Labs' `fx` (fx.sh).

Measures strictly on the same machine under isolated temporary HOME/XDG/ZBIT_CONFIG_DIR:
  Dim 1: Binary footprint (ReleaseFast unstripped & stripped vs `fx` stripped)
  Dim 2: Cold-start CLI latency (5 warmups + 30 runs) & Peak RSS (VmHWM via /usr/bin/time -v)
  Dim 3a: 0ms Mock SSE single-turn streaming + Request #1 JSON payload bytes (system+tools)
  Dim 3b: 0ms Mock SSE 12-step tool-calling loop (`read`, `grep`, `bash`/`shell` x 4 rounds + stop)
  Dim 4: 80x24 PTY first interactive frame latency (spawn + terminal handshake -> rendered frame)
"""

from __future__ import annotations

import argparse
import fcntl
import http.server
import json
import math
import os
import pty
import re
import select
import shutil
import socketserver
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import urllib.request
from pathlib import Path


ROOT_DIR = Path(__file__).resolve().parent.parent
ZBIT_BIN = ROOT_DIR / "zig-out" / "bin" / "zbit"
OUT_JSON = ROOT_DIR / "bench" / "fx_comparison.json"
OUT_MD = ROOT_DIR / "bench" / "FX_COMPARISON.md"


def stats_ms(samples_ns: list[int]) -> dict:
    vals = sorted(x / 1_000_000.0 for x in samples_ns)
    n = len(vals)
    mean = sum(vals) / n
    var = sum((x - mean) ** 2 for x in vals) / n
    return {
        "samples": n,
        "min_ms": round(vals[0], 3),
        "p50_ms": round(vals[min(n - 1, (n * 50) // 100)], 3),
        "p95_ms": round(vals[min(n - 1, (n * 95) // 100)], 3),
        "max_ms": round(vals[-1], 3),
        "mean_ms": round(mean, 3),
        "stddev_ms": round(math.sqrt(var), 3),
    }


def measure_rss_kib(cmd: list[str], cwd: Path, env: dict[str, str], stdin_devnull: bool = True) -> int:
    res = subprocess.run(
        ["/usr/bin/time", "-v"] + cmd,
        cwd=str(cwd),
        env=env,
        stdin=subprocess.DEVNULL if stdin_devnull else None,
        capture_output=True,
        text=True,
        timeout=30.0,
    )
    if res.returncode != 0:
        raise RuntimeError(f"Command failed ({res.returncode}): {cmd}\n{res.stderr}")
    m = re.search(r"Maximum resident set size \(kbytes\):\s*(\d+)", res.stderr)
    return int(m.group(1)) if m else 0


def bench_cli(label: str, cmd: list[str], cwd: Path, env: dict[str, str], warmup: int = 5, iters: int = 30) -> dict:
    for _ in range(warmup):
        res = subprocess.run(
            cmd,
            cwd=str(cwd),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=15.0,
        )
        if res.returncode != 0:
            raise RuntimeError(f"Warmup failed ({res.returncode}): {cmd}")

    samples_ns: list[int] = []
    for _ in range(iters):
        t0 = time.perf_counter_ns()
        res = subprocess.run(
            cmd,
            cwd=str(cwd),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=15.0,
        )
        t1 = time.perf_counter_ns()
        if res.returncode != 0:
            raise RuntimeError(f"Run failed ({res.returncode}): {cmd}")
        samples_ns.append(t1 - t0)

    res = stats_ms(samples_ns)
    res["label"] = label
    res["rss_kib"] = measure_rss_kib(cmd, cwd, env)
    return res


class MockServerState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.mode = "single"  # "single" or "tools"
        self.tool_rounds = 4  # 4 rounds x 3 tools = 12 tool calls
        self.step = 0
        self.first_req_bytes = 0
        self.tool_count = 0

    def reset(self, mode: str) -> None:
        with self.lock:
            self.mode = mode
            self.step = 0
            self.first_req_bytes = 0
            self.tool_count = 0


def make_dual_handler(state: MockServerState):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:
            return

        def do_GET(self) -> None:
            body = json.dumps({"object": "list", "data": [{"id": "mock-model", "object": "model"}]}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            self.close_connection = True

        def do_POST(self) -> None:
            n = int(self.headers.get("Content-Length", "0"))
            raw_req = self.rfile.read(n) if n > 0 else b"{}"
            req_json = json.loads(raw_req.decode("utf-8", errors="replace"))
            is_v4 = "ai-language-model-specification-version" in self.headers

            if is_v4 and self.headers.get("x-ai-trace-kind") != "main":
                # Auxiliary request (e.g. session title generator) — respond immediately without touching main turn state
                events = [
                    {"type": "stream-start", "warnings": []},
                    {"type": "text-start", "id": "t0"},
                    {"type": "text-delta", "id": "t0", "delta": "bench-title"},
                    {"type": "text-end", "id": "t0"},
                    {
                        "type": "finish",
                        "finishReason": {"unified": "stop", "raw": "stop"},
                        "usage": {"inputTokens": {"total": 20}, "outputTokens": {"total": 2}},
                    },
                ]
                raw_aux = ("".join(f"data: {json.dumps(e)}\n\n" for e in events) + "data: [DONE]\n\n").encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(raw_aux)
                self.wfile.flush()
                self.close_connection = True
                return

            with state.lock:
                cur = state.step
                if cur == 0:
                    state.first_req_bytes = len(raw_req)
                    state.tool_count = len(req_json.get("tools", []))
                state.step += 1
                mode = state.mode
                rounds = state.tool_rounds

            if is_v4:
                if mode == "tools" and cur < rounds * 3:
                    kind = cur % 3
                    if kind == 0:
                        tname = "read_file"
                        targs = json.dumps({"path": "target.txt", "start_line": 1, "line_count": 40})
                    elif kind == 1:
                        tname = "grep_files"
                        targs = json.dumps({"pattern": "BENCH_TOKEN", "path": "target.txt"})
                    else:
                        tname = "shell"
                        targs = json.dumps({"action": "run", "command": "echo ok"})
                    events = [
                        {"type": "stream-start", "warnings": []},
                        {
                            "type": "tool-call",
                            "toolCallId": f"fx_tc_{cur}",
                            "toolName": tname,
                            "input": targs,
                        },
                        {
                            "type": "finish",
                            "finishReason": {"unified": "tool-calls", "raw": "tool_calls"},
                            "usage": {"inputTokens": {"total": 400}, "outputTokens": {"total": 12}},
                        },
                    ]
                else:
                    events = [
                        {"type": "stream-start", "warnings": []},
                        {"type": "text-start", "id": "t1"},
                        {"type": "text-delta", "id": "t1", "delta": "benchmark done\n"},
                        {"type": "text-end", "id": "t1"},
                        {
                            "type": "finish",
                            "finishReason": {"unified": "stop", "raw": "stop"},
                            "usage": {"inputTokens": {"total": 500}, "outputTokens": {"total": 6}},
                        },
                    ]
                sse = "".join(f"data: {json.dumps(e)}\n\n" for e in events) + "data: [DONE]\n\n"
            else:
                if mode == "tools" and cur < rounds * 3:
                    kind = cur % 3
                    if kind == 0:
                        tname, targs = "read", '{"path":"target.txt","offset":1,"limit":40}'
                    elif kind == 1:
                        tname, targs = "grep", '{"pattern":"BENCH_TOKEN","path":"target.txt"}'
                    else:
                        tname, targs = "bash", '{"command":"echo ok"}'
                    payload = {
                        "id": f"zb-{cur}",
                        "object": "chat.completion.chunk",
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "tool_calls": [
                                        {
                                            "index": 0,
                                            "id": f"zb_tc_{cur}",
                                            "type": "function",
                                            "function": {"name": tname, "arguments": targs},
                                        }
                                    ]
                                },
                                "finish_reason": "tool_calls",
                            }
                        ],
                        "usage": {"prompt_tokens": 400, "completion_tokens": 12},
                    }
                else:
                    payload = {
                        "id": "zb-done",
                        "object": "chat.completion.chunk",
                        "choices": [{"index": 0, "delta": {"content": "benchmark done\n"}, "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 500, "completion_tokens": 6},
                    }
                sse = f"data: {json.dumps(payload)}\n\ndata: [DONE]\n\n"

            raw_out = sse.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(raw_out)
            self.wfile.flush()
            self.close_connection = True

    return Handler


class ThreadingServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def bench_pty_first_frame(label: str, cmd: list[str], cwd: Path, env: dict[str, str], ready_token: bytes, is_zbit: bool, iters: int = 5) -> dict:
    # Warm up 1 run
    samples_ns: list[int] = []
    for i in range(iters + 1):
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))

        def preexec() -> None:
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        t0 = time.perf_counter_ns()
        proc = subprocess.Popen(
            cmd,
            cwd=str(cwd),
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            preexec_fn=preexec,
            close_fds=True,
        )
        os.close(slave)
        os.set_blocking(master, False)

        buf = bytearray()
        cpr_replied = 0
        replied_osc11 = False
        replied_da1 = False
        replied_dsr996 = False
        ready_ns = None
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            rlist, _, _ = select.select([master], [], [], 0.01)
            if not rlist:
                continue
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            buf.extend(chunk)
            cpr_count = buf.count(b"\x1b[6n")
            while cpr_replied < cpr_count:
                cpr_replied += 1
                os.write(master, f"\x1b[1;{cpr_replied}R".encode("ascii"))
            if not replied_osc11 and b"\x1b]11;?" in buf:
                replied_osc11 = True
                os.write(master, b"\x1b]11;rgb:1717/1616/1414\x1b\\")
            if not replied_da1 and b"\x1b[c" in buf:
                replied_da1 = True
                os.write(master, b"\x1b[?62;c")
            if not replied_dsr996 and b"\x1b[?996n" in buf:
                replied_dsr996 = True
                os.write(master, b"\x1b[?997;1n")
            if ready_token in buf:
                ready_ns = time.perf_counter_ns()
                break

        if ready_ns is None:
            proc.kill()
            os.close(master)
            raise RuntimeError(f"PTY timeout for {label}; tail={bytes(buf[-300:])!r}")

        if is_zbit:
            os.write(master, b"\x03")
            time.sleep(0.08)
            os.write(master, b"\x03")
        else:
            os.write(master, b"\x04")
        try:
            proc.wait(timeout=3.0)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        os.close(master)
        if i >= 1:
            samples_ns.append(ready_ns - t0)

    res = stats_ms(samples_ns)
    res["label"] = label
    return res


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--fx-bin", default="", help="Path to existing fx binary (optional; downloads latest into temp dir if omitted)")
    args = ap.parse_args()

    assert ZBIT_BIN.exists(), f"Missing {ZBIT_BIN}; run zig build -Doptimize=ReleaseFast first"

    tmp_root = Path(tempfile.mkdtemp(prefix="zbit_vs_fx_"))
    try:
        # Prepare stripped zbit copy in temp dir for apples-to-apples ELF comparison
        zbit_stripped = tmp_root / "zbit.stripped"
        shutil.copy2(ZBIT_BIN, zbit_stripped)
        subprocess.run(["strip", str(zbit_stripped)], check=True)

        if args.fx_bin:
            fx_bin = Path(args.fx_bin)
        else:
            ver = urllib.request.urlopen("https://releases.fx.sh/latest.txt", timeout=15).read().decode().strip()
            fx_tgz = tmp_root / "fx.tar.gz"
            urllib.request.urlretrieve(f"https://releases.fx.sh/{ver}/fx-linux-x86_64.tar.gz", fx_tgz)
            subprocess.run(["tar", "-xzf", str(fx_tgz), "-C", str(tmp_root)], check=True)
            fx_bin = tmp_root / "fx"
            fx_bin.chmod(0o755)

        fx_ver = subprocess.run([str(fx_bin), "--version"], capture_output=True, text=True, check=True).stdout.strip()
        zbit_ver = subprocess.run([str(ZBIT_BIN), "--version"], capture_output=True, text=True, check=True).stdout.strip()

        home_zb = tmp_root / "home_zb"
        cfg_zb = tmp_root / "cfg_zb"
        home_fx = tmp_root / "home_fx"
        ws_dir = tmp_root / "workspace"
        home_zb.mkdir()
        cfg_zb.mkdir()
        home_fx.mkdir()
        ws_dir.mkdir()
        (ws_dir / "target.txt").write_text(
            "".join(f"line {i:03d}: BENCH_TOKEN payload value={i}\n" for i in range(1, 201)),
            encoding="utf-8",
        )

        env_zb = os.environ.copy()
        for pk in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "all_proxy"):
            env_zb.pop(pk, None)
        env_zb["HOME"] = str(home_zb)
        env_zb["ZBIT_CONFIG_DIR"] = str(cfg_zb)
        env_zb["TERM"] = "xterm-256color"
        env_zb["COLORTERM"] = "truecolor"
        env_fx = os.environ.copy()
        for pk in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "all_proxy"):
            env_fx.pop(pk, None)
        env_fx["HOME"] = str(home_fx)
        env_fx["XDG_CONFIG_HOME"] = str(home_fx / ".config")
        env_fx["TERM"] = "xterm-256color"
        env_fx["COLORTERM"] = "truecolor"
        env_fx["FX_AUTO_UPGRADE"] = "0"

        # Dimension 1: Binary Footprint
        dim1 = {
            "zbit_version": zbit_ver,
            "zbit_releasefast_bytes": ZBIT_BIN.stat().st_size,
            "zbit_stripped_bytes": zbit_stripped.stat().st_size,
            "fx_version": fx_ver,
            "fx_stripped_bytes": fx_bin.stat().st_size,
        }

        # Pre-seed zbit trust & model
        subprocess.run([str(ZBIT_BIN), "auth", "trust", "."], cwd=str(ws_dir), env=env_zb, capture_output=True, check=True)
        subprocess.run([str(ZBIT_BIN), "config", "set", "model", "mock-model"], cwd=str(ws_dir), env=env_zb, capture_output=True, check=True)

        # Dimension 2: Cold-Start Latency & Peak RSS
        dim2 = [
            bench_cli("zbit --version", [str(ZBIT_BIN), "--version"], ws_dir, env_zb),
            bench_cli("fx --version", [str(fx_bin), "--version"], ws_dir, env_fx),
            bench_cli("zbit --help", [str(ZBIT_BIN), "--help"], ws_dir, env_zb),
            bench_cli("fx help", [str(fx_bin), "help"], ws_dir, env_fx),
            bench_cli("zbit doctor --json", [str(ZBIT_BIN), "doctor", "--json"], ws_dir, env_zb),
            bench_cli("fx status --json", [str(fx_bin), "status", "--json"], ws_dir, env_fx),
        ]

        # Dimension 3: 0ms Mock SSE Headless Benchmarks
        srv_state = MockServerState()
        server = ThreadingServer(("127.0.0.1", 0), make_dual_handler(srv_state))
        port = server.server_address[1]
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run(
                [str(ZBIT_BIN), "config", "set", "provider.base_url", f"http://127.0.0.1:{port}/v1"],
                cwd=str(ws_dir),
                env=env_zb,
                capture_output=True,
                check=True,
            )
            subprocess.run(
                [str(ZBIT_BIN), "config", "set", "provider.api_key", "test-key"],
                cwd=str(ws_dir),
                env=env_zb,
                capture_output=True,
                check=True,
            )
            env_fx["AI_GATEWAY_API_KEY"] = "test-key"
            env_fx["FX_GATEWAY_BASE_URL"] = f"http://127.0.0.1:{port}"
            env_fx["FX_GATEWAY_CHAT_URL"] = f"http://127.0.0.1:{port}/v1/chat/completions"

            wal_single = tmp_root / "zb_single.wal"
            cmd_zb_single = [
                str(ZBIT_BIN),
                "run",
                "-p",
                "say ok",
                "--trust",
                "--permission-mode",
                "auto",
                "--wal",
                str(wal_single),
            ]
            cmd_fx_single = [
                str(fx_bin),
                "ask",
                "--full-access",
                "--model",
                "openai/gpt-4o",
                "--no-save",
                "say ok",
            ]
            cmd_fx_single_save = [
                str(fx_bin),
                "ask",
                "--full-access",
                "--model",
                "openai/gpt-4o",
                "say ok",
            ]

            def cmd_with_fresh_wal(cmd: list[str], wal_stem: str, seq_holder: list[int]) -> list[str]:
                if "--wal" not in cmd:
                    return cmd
                idx = cmd.index("--wal")
                seq_holder[0] += 1
                updated = list(cmd)
                updated[idx + 1] = str(tmp_root / f"{wal_stem}_{seq_holder[0]}.wal")
                return updated

            def run_single_timed(label: str, cmd: list[str], env: dict[str, str]) -> dict:
                seq = [0]
                for _ in range(2):
                    srv_state.reset("single")
                    subprocess.run(cmd_with_fresh_wal(cmd, "zb_single_warm", seq), cwd=str(ws_dir), env=env, stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=15)
                times: list[int] = []
                req_bytes = 0
                tool_count = 0
                for _ in range(10):
                    srv_state.reset("single")
                    run_cmd = cmd_with_fresh_wal(cmd, "zb_single_s", seq)
                    t0 = time.perf_counter_ns()
                    subprocess.run(run_cmd, cwd=str(ws_dir), env=env, stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=15)
                    t1 = time.perf_counter_ns()
                    times.append(t1 - t0)
                    req_bytes = srv_state.first_req_bytes
                    tool_count = srv_state.tool_count
                srv_state.reset("single")
                rss = measure_rss_kib(cmd_with_fresh_wal(cmd, "zb_single_rss", seq), ws_dir, env)
                d = stats_ms(times)
                d["label"] = label
                d["rss_kib"] = rss
                d["req1_payload_bytes"] = req_bytes
                d["tool_schemas_sent"] = tool_count
                return d

            dim3a = [
                run_single_timed("zbit run -p (with WAL)", cmd_zb_single, env_zb),
                run_single_timed("fx ask (--no-save)", cmd_fx_single, env_fx),
                run_single_timed("fx ask (session saved)", cmd_fx_single_save, env_fx),
            ]

            # Dimension 3b: 12 tool calls (`read`, `grep`, `bash`/`shell` x 4 rounds + final stop)
            wal_tools = tmp_root / "zb_tools.wal"
            cmd_zb_tools = [
                str(ZBIT_BIN),
                "run",
                "-p",
                "run 12 tools",
                "--trust",
                "--permission-mode",
                "auto",
                "--wal",
                str(wal_tools),
            ]
            cmd_fx_tools = [
                str(fx_bin),
                "ask",
                "--full-access",
                "--model",
                "openai/gpt-4o",
                "run 12 tools",
            ]

            def run_tools_timed(label: str, cmd: list[str], env: dict[str, str]) -> dict:
                seq = [0]
                srv_state.reset("tools")
                subprocess.run(cmd_with_fresh_wal(cmd, "zb_tools_warm", seq), cwd=str(ws_dir), env=env, stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=20)
                times: list[int] = []
                hops = 0
                for _ in range(5):
                    srv_state.reset("tools")
                    run_cmd = cmd_with_fresh_wal(cmd, "zb_tools_s", seq)
                    t0 = time.perf_counter_ns()
                    subprocess.run(run_cmd, cwd=str(ws_dir), env=env, stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=20)
                    t1 = time.perf_counter_ns()
                    times.append(t1 - t0)
                    hops = srv_state.step
                srv_state.reset("tools")
                rss = measure_rss_kib(cmd_with_fresh_wal(cmd, "zb_tools_rss", seq), ws_dir, env)
                d = stats_ms(times)
                d["label"] = label
                d["tool_calls"] = 12
                d["llm_hops"] = hops
                d["rss_kib"] = rss
                return d

            dim3b = [
                run_tools_timed("zbit 12-tool loop (13 seq hops + WAL)", cmd_zb_tools, env_zb),
                run_tools_timed("fx 12-tool loop (13 seq hops + session)", cmd_fx_tools, env_fx),
            ]
        finally:
            server.shutdown()
            server.server_close()

        # Dimension 4: PTY first rendered frame
        dim4 = [
            bench_pty_first_frame("zbit PTY first frame (alt-screen)", [str(ZBIT_BIN)], ws_dir, env_zb, b"ctx ", True, iters=5),
            bench_pty_first_frame("fx PTY first frame (inline)", [str(fx_bin)], ws_dir, env_fx, b"Run /help", False, iters=5),
        ]

        results = {
            "dim1_binary": dim1,
            "dim2_cold_start": dim2,
            "dim3a_single_turn": dim3a,
            "dim3b_tool_loop": dim3b,
            "dim4_pty_first_frame": dim4,
        }
        OUT_JSON.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")

        md: list[str] = [
            "# zbit vs fx.sh Head-to-Head Benchmark Report",
            "",
            f"- **`zbit`**: `{dim1['zbit_version']}` (`zig build -Doptimize=ReleaseFast`)",
            f"- **`fx`**: `v{dim1['fx_version']}` (official Linux x86_64 release from `releases.fx.sh`)",
            "- Same host, isolated temp `HOME` / `XDG_CONFIG_HOME` / `ZBIT_CONFIG_DIR`, `/home/l/.config/zbit/config.json` untouched",
            "",
            "## 1. Binary Size & Linkage",
            "",
            "| Binary | Build / Linkage | Size (Bytes) | Size (MiB) |",
            "| :--- | :--- | ---: | ---: |",
            f"| `zbit` (default ReleaseFast) | ReleaseFast static ELF (default `-Dstrip=true`) | {dim1['zbit_releasefast_bytes']:,} | {dim1['zbit_releasefast_bytes']/(1024*1024):.2f} |" if dim1['zbit_releasefast_bytes'] == dim1['zbit_stripped_bytes'] else f"| `zbit` (unstripped) | ReleaseFast static ELF (with DWARF debug_info) | {dim1['zbit_releasefast_bytes']:,} | {dim1['zbit_releasefast_bytes']/(1024*1024):.2f} |",
            f"| `zbit` (`strip`) | ReleaseFast static ELF, stripped | {dim1['zbit_stripped_bytes']:,} | {dim1['zbit_stripped_bytes']/(1024*1024):.2f} |",
            f"| `fx` (`v{dim1['fx_version']}`) | Official release static ELF, stripped | {dim1['fx_stripped_bytes']:,} | {dim1['fx_stripped_bytes']/(1024*1024):.2f} |",
            "",
            "## 2. Cold-Start CLI Latency (30 runs, 5 warmups) & Peak RSS (`VmHWM`)",
            "",
            "| Command | Mean (ms) | Stddev (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |",
            "| :--- | ---: | ---: | ---: | ---: | ---: |",
        ]
        for row in dim2:
            md.append(
                f"| `{row['label']}` | {row['mean_ms']:.2f} | {row['stddev_ms']:.2f} | "
                f"{row['p50_ms']:.2f} | {row['p95_ms']:.2f} | {row['rss_kib']:,} |"
            )

        md.extend(
            [
                "",
                "## 3a. Single-Turn 0ms Mock SSE Headless Loop & Prompt Payload Footprint",
                "",
                "| Command | Mean (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) | Req #1 Payload (Bytes) | Tools Sent |",
                "| :--- | ---: | ---: | ---: | ---: | ---: | ---: |",
            ]
        )
        for row in dim3a:
            md.append(
                f"| `{row['label']}` | {row['mean_ms']:.2f} | {row['p50_ms']:.2f} | {row['p95_ms']:.2f} | "
                f"{row['rss_kib']:,} | {row['req1_payload_bytes']:,} | {row['tool_schemas_sent']} |"
            )

        md.extend(
            [
                "",
                "## 3b. 12-Tool Call Loop (4× `read` + 4× `grep` + 4× `bash`/`shell` on 0ms Mock SSE)",
                "",
                "| Workload | LLM Hops | Tool Calls | Mean (ms) | p50 (ms) | p95 (ms) | Peak RSS (KiB) |",
                "| :--- | ---: | ---: | ---: | ---: | ---: | ---: |",
            ]
        )
        for row in dim3b:
            md.append(
                f"| `{row['label']}` | {row['llm_hops']} | {row['tool_calls']} | {row['mean_ms']:.2f} | "
                f"{row['p50_ms']:.2f} | {row['p95_ms']:.2f} | {row['rss_kib']:,} |"
            )

        md.extend(
            [
                "",
                "## 4. Interactive 80×24 PTY First Rendered Frame (5 runs)",
                "",
                "| Binary | Mean (ms) | p50 (ms) | p95 (ms) |",
                "| :--- | ---: | ---: | ---: |",
            ]
        )
        for row in dim4:
            md.append(f"| `{row['label']}` | {row['mean_ms']:.2f} | {row['p50_ms']:.2f} | {row['p95_ms']:.2f} |")

        OUT_MD.write_text("\n".join(md) + "\n", encoding="utf-8")
        print(f"Comparison complete: {OUT_JSON} and {OUT_MD}")
        return 0
    finally:
        shutil.rmtree(tmp_root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
