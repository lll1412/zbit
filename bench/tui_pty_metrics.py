#!/usr/bin/env python3
"""Real-PTY TUI metrics for zbit: cold start, keypress latency, streaming smoothness, bytes/frame, RSS.

Everything runs against a local mock OpenAI SSE server, an isolated HOME/ZBIT_CONFIG_DIR and a real
pseudo-terminal that answers the startup capability queries (DA1/XTVERSION) like a terminal would.
Frames are delimited by the synchronized-output markers vaxis wraps every painted frame in
(CSI ?2026 h ... CSI ?2026 l), so "frame" == one flushed repaint, and bytes/frame == bytes written
to the terminal for it.

Wall-clock numbers are noisy on a shared host; every timing scenario is repeated and reported with
min/p50/p95/max and the CPU time (utime+stime from /proc) is the primary cost metric.

Usage: python3 bench/tui_pty_metrics.py [--json out.json] [--quick] [--bin PATH] [--repeats N]
"""

from __future__ import annotations

import argparse
import fcntl
import http.server
import json
import os
import pty
import re
import select
import shutil
import socketserver
import statistics
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SYNC_SET = b"\x1b[?2026h"
SYNC_RESET = b"\x1b[?2026l"
CLK_TCK = os.sysconf("SC_CLK_TCK")

STREAM_DOC = (
    "## Streaming answer\nThe quick brown fox jumps over the lazy dog while **bold text** and `inline code` "
    "flow in token by token.\n- bullet one with some words\n- bullet two with `code`\n\n"
    "```zig\nconst answer = 42;\nfn f(x: u32) u32 { return x + answer; }\n```\n"
    "| Col A | Col B |\n| --- | --- |\n| 1 | two |\n\n"
    "A closing paragraph that ends the block with a few more words to wrap around the terminal.\n\n"
)
TURN_REPLY = (
    "## Summary\nParagraph with **bold** and `inline` spans that is long enough to wrap onto a second row in a narrow terminal.\n"
    "```zig\nconst x = 42;\n```\n| K | V |\n| - | - |\n| a | b |\n"
)


class MockState:
    def __init__(self) -> None:
        self.done = threading.Event()
        self.chat_requests = 0
        self.stream_chars_per_s = 1000
        self.stream_seconds = 4.0
        self.stream_chunk = 8
        self.stream_chars: int | None = None  # fixed length instead of fixed duration (deterministic output)


def make_handler(ms: MockState):
    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a) -> None:  # noqa: D102
            return

        def _json(self, code: int, obj: dict) -> None:
            body = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:  # noqa: N802
            if self.path.endswith("/models"):
                self._json(200, {"data": [{"id": "mock-qwen4"}]})
            else:
                self._json(404, {"error": "nf"})

        def _emit(self, delta: dict, finish=None, usage=None) -> None:
            ch = {"id": "c1", "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
            if usage:
                ch["usage"] = usage
            self.wfile.write(b"data: " + json.dumps(ch).encode() + b"\n\n")
            self.wfile.flush()

        def do_POST(self) -> None:  # noqa: N802
            n = int(self.headers.get("Content-Length", "0"))
            req = json.loads(self.rfile.read(n) or b"{}")
            if not self.path.endswith("/chat/completions"):
                return self._json(404, {"error": "nf"})
            ms.chat_requests += 1
            msgs = req.get("messages", [])
            last = ""
            for m in reversed(msgs):
                if m.get("role") == "user":
                    c = m.get("content", "")
                    last = c if isinstance(c, str) else " ".join(p.get("text", "") for p in c if isinstance(p, dict))
                    break
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            usage = {"prompt_tokens": 100, "completion_tokens": 50, "total_tokens": 150}
            try:
                if "stream" in last:
                    self._emit({"role": "assistant", "reasoning_content": "thinking about the answer\n"})
                    t0 = time.perf_counter()
                    sent = 0
                    i = 0
                    step = ms.stream_chunk
                    while (sent < ms.stream_chars) if ms.stream_chars is not None else (time.perf_counter() - t0 < ms.stream_seconds):
                        off = (i * step) % len(STREAM_DOC)
                        self._emit({"content": STREAM_DOC[off:off + step]})
                        i += 1
                        sent += step
                        due = t0 + sent / ms.stream_chars_per_s
                        dt = due - time.perf_counter()
                        if dt > 0:
                            time.sleep(dt)
                    self._emit({"content": "\nDONE\n"}, finish="stop", usage=usage)
                else:
                    self._emit({"role": "assistant", "content": TURN_REPLY}, finish="stop", usage=usage)
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                ms.done.set()

    return H


class Srv(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def pct(vals: list[float], p: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    return s[min(len(s) - 1, int(len(s) * p / 100.0))]


def stats(vals: list[float]) -> dict:
    if not vals:
        return {"n": 0}
    return {
        "n": len(vals),
        "min": min(vals),
        "p50": pct(vals, 50),
        "p95": pct(vals, 95),
        "p99": pct(vals, 99),
        "max": max(vals),
        "mean": statistics.fmean(vals),
        "stdev": statistics.pstdev(vals) if len(vals) > 1 else 0.0,
    }


def proc_cpu_s(pid: int) -> float:
    try:
        f = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
        return (int(f[11]) + int(f[12])) / CLK_TCK
    except Exception:
        return 0.0


def proc_rss_kib(pid: int) -> int:
    try:
        for ln in Path(f"/proc/{pid}/status").read_text().splitlines():
            if ln.startswith("VmHWM:"):
                return int(ln.split()[1])
    except Exception:
        pass
    return 0


class Pty:
    def __init__(self, bin_path: Path, cwd: Path, env: dict[str, str], cols: int, rows: int) -> None:
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

        def preexec() -> None:
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        self.t_spawn = time.perf_counter()
        self.proc = subprocess.Popen([str(bin_path)], cwd=str(cwd), env=env, stdin=slave, stdout=slave, stderr=slave,
                                     preexec_fn=preexec, close_fds=True)
        os.close(slave)
        self.master = master
        os.set_blocking(master, False)
        self.buf = bytearray()
        self.frames: list[tuple[float, int]] = []  # (timestamp of frame end, bytes since frame start)
        self.total_bytes = 0
        self._frame_start_off = 0
        self._scan_from = 0
        self.last_byte_t = self.t_spawn
        self.cols, self.rows = cols, rows

    def write(self, data: bytes) -> None:
        os.write(self.master, data)

    def pump(self, timeout: float = 0.005) -> int:
        r, _, _ = select.select([self.master], [], [], timeout)
        if not r:
            return 0
        got = 0
        while True:
            try:
                chunk = os.read(self.master, 262144)
            except BlockingIOError:
                break
            except OSError:
                break
            if not chunk:
                break
            now = time.perf_counter()
            self.last_byte_t = now
            got += len(chunk)
            self.total_bytes += len(chunk)
            self.buf += chunk
            self._respond(chunk)
            self._scan(now)
            if len(chunk) < 262144:
                break
        return got

    def _respond(self, chunk: bytes) -> None:
        if b"\x1b[c" in chunk:
            self.write(b"\x1b[?62;c")
        if b"\x1b[>0q" in chunk:
            self.write(b"\x1bP>|zbit-pty-metrics(1.0)\x1b\\")
        if b"\x1b[6n" in chunk:
            self.write(b"\x1b[1;1R")

    def _scan(self, now: float) -> None:
        b = self.buf
        while True:
            i = b.find(SYNC_RESET, self._scan_from)
            if i < 0:
                break
            end = i + len(SYNC_RESET)
            self.frames.append((now, end - self._frame_start_off))
            self._frame_start_off = end
            self._scan_from = end
        if len(b) > 8 * 1024 * 1024:  # keep memory bounded; offsets rebased
            cut = self._frame_start_off
            del b[:cut]
            self._scan_from -= cut
            self._frame_start_off = 0

    def run_for(self, seconds: float) -> None:
        end = time.perf_counter() + seconds
        while time.perf_counter() < end:
            self.pump(min(0.01, max(0.0, end - time.perf_counter())))

    def quiesce(self, quiet: float = 0.08, timeout: float = 10.0) -> None:
        end = time.perf_counter() + timeout
        while time.perf_counter() < end:
            self.pump(0.01)
            if time.perf_counter() - self.last_byte_t >= quiet:
                return

    def wait_frames(self, n_more: int, timeout: float = 5.0) -> bool:
        target = len(self.frames) + n_more
        end = time.perf_counter() + timeout
        while time.perf_counter() < end:
            self.pump(0.005)
            if len(self.frames) >= target:
                return True
        return False

    def close(self) -> dict:
        """Double Ctrl+C, wait for exit, return rusage (cpu_s) and the live peak RSS.

        ru_maxrss of a forked child inherits the (large) Python parent's RSS, so the peak is read from
        /proc/<pid>/status (VmHWM) before shutdown instead."""
        peak_rss = proc_rss_kib(self.proc.pid)
        try:
            self.write(b"\x03")
            self.run_for(0.15)
            self.write(b"\x03")
        except OSError:
            pass
        end = time.perf_counter() + 6.0
        res = None
        while time.perf_counter() < end:
            self.pump(0.01)
            try:
                pid, status, ru = os.wait4(self.proc.pid, os.WNOHANG)
            except ChildProcessError:
                break
            if pid:
                res = {"cpu_s": ru.ru_utime + ru.ru_stime, "peak_rss_kib": peak_rss, "exit": os.waitstatus_to_exitcode(status)}
                break
        if res is None:
            self.proc.kill()
            self.proc.wait()
            res = {"cpu_s": 0.0, "peak_rss_kib": peak_rss, "exit": -9}
        try:
            os.close(self.master)
        except OSError:
            pass
        return res


class Env:
    def __init__(self, bin_path: Path, port: int) -> None:
        self.bin = bin_path = bin_path.resolve()
        self.tmp = Path(tempfile.mkdtemp(prefix="zbit_tui_metrics_"))
        home, cfg, ws = self.tmp / "home", self.tmp / "cfg", self.tmp / "ws"
        for d in (home, cfg, ws):
            d.mkdir()
        self.ws = ws
        self.env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(home),
            "ZBIT_CONFIG_DIR": str(cfg),
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
            "LC_ALL": "en_US.UTF-8",
            "LANG": "en_US.UTF-8",
        }
        for k, v in [("provider.base_url", f"http://127.0.0.1:{port}/v1"), ("provider.api_key", "test-key"),
                     ("model", "mock-qwen4"), ("tui.theme", "dark"), ("tui.exit_summary", "false"),
                     ("tui.language", "en")]:
            subprocess.run([str(bin_path), "config", "set", k, v], cwd=ws, env=self.env, check=True,
                           capture_output=True, timeout=20)

    def start(self, cols: int, rows: int) -> Pty:
        return Pty(self.bin, self.ws, self.env, cols, rows)

    def cleanup(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)


def first_frame_ready(p: Pty, timeout: float = 15.0) -> float:
    """Seconds from spawn until the first painted frame that carries real content ends."""
    end = time.perf_counter() + timeout
    while time.perf_counter() < end:
        p.pump(0.002)
        for (t, nbytes) in p.frames:
            if nbytes > 400:
                return t - p.t_spawn
    raise RuntimeError("no first frame")


def run_turn(p: Pty, ms: MockState, text: str, timeout: float = 20.0) -> None:
    ms.done.clear()
    p.write(text.encode() + b"\r")
    end = time.perf_counter() + timeout
    while time.perf_counter() < end:
        p.pump(0.01)
        if ms.done.is_set():
            break
    p.quiesce(0.05, 5.0)


def build_session(p: Pty, ms: MockState, turns: int) -> None:
    for i in range(turns):
        run_turn(p, ms, f"turn {i}")


# ── scenarios ──

def scenario_cold_start(env: Env, repeats: int, cols: int, rows: int) -> dict:
    ready, cpu, rss = [], [], []
    for _ in range(repeats):
        p = env.start(cols, rows)
        ready.append(first_frame_ready(p) * 1000)
        p.quiesce(0.15, 5.0)
        r = p.close()
        cpu.append(r["cpu_s"] * 1000)
        rss.append(r["peak_rss_kib"])
    return {"first_frame_ms": stats(ready), "startup_cpu_ms": stats(cpu), "idle_peak_rss_kib": stats([float(x) for x in rss])}


def scenario_keypress(env: Env, ms: MockState, turns: int, keys: int, cols: int, rows: int) -> dict:
    p = env.start(cols, rows)
    first_frame_ready(p)
    p.quiesce(0.2, 5.0)
    build_session(p, ms, turns)
    p.quiesce(0.2, 5.0)
    lat_frame, lat_first, bytes_per = [], [], []
    letters = b"abcdefghijklmnopqrstuvwxyz"
    for i in range(keys):
        p.quiesce(0.03, 2.0)
        ch = letters[i % 26: i % 26 + 1]
        nf = len(p.frames)
        t0 = time.perf_counter()
        p.write(ch)
        first = None
        got = None
        end = t0 + 2.0
        while time.perf_counter() < end:
            p.pump(0.0005)
            if first is None and p.total_bytes and p.last_byte_t >= t0:
                first = p.last_byte_t
            if len(p.frames) > nf:
                t, nb = p.frames[nf]
                if got is None:
                    got = (t, nb)
                break
        if got:
            lat_frame.append((got[0] - t0) * 1000)
            bytes_per.append(got[1])
        if first:
            lat_first.append((first - t0) * 1000)
        # remove the char so the draft stays short
        p.write(b"\x7f")
        p.quiesce(0.03, 1.0)
    r = p.close()
    return {"turns": turns, "keys": keys, "latency_to_frame_end_ms": stats(lat_frame), "latency_first_byte_ms": stats(lat_first),
            "bytes_per_keypress_frame": stats([float(x) for x in bytes_per]), "exit": r}


def scenario_stream(env: Env, ms: MockState, turns: int, cps: int, seconds: float, cols: int, rows: int,
                    tail_window: float | None = None) -> dict:
    """`tail_window`: measure only the last N seconds of the stream (a long single answer is already on screen)."""
    ms.stream_chars_per_s = cps
    ms.stream_seconds = seconds
    p = env.start(cols, rows)
    first_frame_ready(p)
    p.quiesce(0.2, 5.0)
    build_session(p, ms, turns)
    p.quiesce(0.2, 5.0)
    ms.done.clear()
    nf0 = len(p.frames)
    bytes0 = p.total_bytes
    cpu0 = proc_cpu_s(p.proc.pid)
    t0 = time.perf_counter()
    p.write(b"stream please\r")
    end = t0 + seconds + 8.0
    win_start = t0
    if tail_window is not None:
        win_start = t0 + max(0.0, seconds - tail_window)
    marked = tail_window is None
    while time.perf_counter() < end:
        p.pump(0.002)
        if not marked and time.perf_counter() >= win_start:
            marked = True
            win_start = time.perf_counter()
            nf0 = len(p.frames)
            bytes0 = p.total_bytes
            cpu0 = proc_cpu_s(p.proc.pid)
        if ms.done.is_set():
            break
    t0 = win_start
    t1 = time.perf_counter()
    p.quiesce(0.1, 3.0)
    cpu1 = proc_cpu_s(p.proc.pid)
    frames = p.frames[nf0:]
    # the stream window ends when the server finished
    win = [(t, b) for (t, b) in frames if t <= t1 + 0.05]
    ts = [t for t, _ in win]
    gaps = [(b - a) * 1000 for a, b in zip(ts, ts[1:])]
    nominal = 1000.0 / 60.0
    dropped = sum(max(0, round(g / nominal) - 1) for g in gaps if g > nominal * 1.5)
    dur = max(1e-6, (ts[-1] - ts[0]) if len(ts) > 1 else (t1 - t0))
    out = {
        "turns": turns, "chars_per_s": cps, "stream_s": seconds, "tail_window_s": tail_window,
        "frames": len(win), "fps": len(win) / dur,
        "frame_gap_ms": stats(gaps),
        "late_frames_gt_25ms": sum(1 for g in gaps if g > 25.0),
        "dropped_frames_est": dropped,
        "bytes_per_frame": stats([float(b) for _, b in win]),
        "term_bytes_total": p.total_bytes - bytes0,
        "term_bytes_per_s": (p.total_bytes - bytes0) / max(1e-6, t1 - t0),
        "cpu_s": cpu1 - cpu0,
        "cpu_pct_of_core": 100.0 * (cpu1 - cpu0) / max(1e-6, t1 - t0),
    }
    # scroll-back while idle: frames/CPU when nothing happens
    idle_cpu0 = proc_cpu_s(p.proc.pid)
    nf = len(p.frames)
    p.run_for(3.0)
    out["idle_3s_frames"] = len(p.frames) - nf
    out["idle_3s_cpu_ms"] = (proc_cpu_s(p.proc.pid) - idle_cpu0) * 1000
    out["peak_rss_kib_live"] = proc_rss_kib(p.proc.pid)
    r = p.close()
    out["exit"] = r
    return out


def scenario_resize_burst(env: Env, ms: MockState, turns: int, cols: int, rows: int) -> dict:
    p = env.start(cols, rows)
    first_frame_ready(p)
    p.quiesce(0.2, 5.0)
    build_session(p, ms, turns)
    p.quiesce(0.2, 5.0)
    sizes = [(cols - 20, rows - 6), (cols + 10, rows + 4), (cols - 5, rows - 2), (cols, rows)]
    lat = []
    byts = []
    for w, h in sizes * 3:
        nf = len(p.frames)
        b0 = p.total_bytes
        t0 = time.perf_counter()
        fcntl.ioctl(p.master, termios.TIOCSWINSZ, struct.pack("HHHH", h, w, 0, 0))
        p.wait_frames(1, 2.0)
        p.quiesce(0.05, 1.0)
        if len(p.frames) > nf:
            lat.append((p.frames[nf][0] - t0) * 1000)
        byts.append(p.total_bytes - b0)
    r = p.close()
    return {"turns": turns, "resize_to_first_frame_ms": stats(lat), "bytes_per_resize": stats([float(x) for x in byts]), "exit": r}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--json", help="write JSON here")
    ap.add_argument("--bin", default=str(ROOT / "zig-out" / "bin" / "zbit"))
    ap.add_argument("--quick", action="store_true")
    ap.add_argument("--repeats", type=int, default=0)
    ap.add_argument("--only", default="", help="comma list of: cold,keypress,stream,fast,long,resize (default all)")
    a = ap.parse_args()
    bin_path = Path(a.bin).resolve()
    if not bin_path.exists():
        print(f"missing {bin_path}; zig build -Doptimize=ReleaseFast first", file=sys.stderr)
        return 2
    rep = a.repeats or (3 if a.quick else 5)
    cold_n = 5 if a.quick else 12
    keys = 40 if a.quick else 120
    big = 30 if a.quick else 100
    stream_s = 2.0 if a.quick else 4.0

    only = {x for x in a.only.split(",") if x}

    def want(name: str) -> bool:
        return not only or name in only

    ms = MockState()
    srv = Srv(("127.0.0.1", 0), make_handler(ms))
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    env = Env(bin_path, srv.server_address[1])
    result: dict = {"schema": "zbit-tui-pty-metrics/1", "bin": str(bin_path), "repeats": rep,
                    "host_loadavg": os.getloadavg(), "cpus": os.cpu_count(), "runs": []}
    try:
        for cols, rows in [(80, 24), (120, 40)]:
            size: dict = {"cols": cols, "rows": rows}
            if want("cold"):
                print(f"== {cols}x{rows}: cold start", flush=True)
                size["cold_start"] = scenario_cold_start(env, cold_n, cols, rows)
            for turns in (0, big):
                if want("keypress"):
                    print(f"== {cols}x{rows}: keypress latency, {turns} turns (x{rep})", flush=True)
                    size[f"keypress_{turns}turns"] = [scenario_keypress(env, ms, turns, keys, cols, rows) for _ in range(rep)]
            for turns in (0, big):
                if want("stream"):
                    print(f"== {cols}x{rows}: stream 1000 c/s, {turns} turns (x{rep})", flush=True)
                    size[f"stream_{turns}turns"] = [scenario_stream(env, ms, turns, 1000, stream_s, cols, rows) for _ in range(rep)]
            if want("fast"):
                print(f"== {cols}x{rows}: stream 4000 c/s (fast burst), {big} turns", flush=True)
                size[f"stream_fast_{big}turns"] = [scenario_stream(env, ms, big, 4000, stream_s, cols, rows) for _ in range(max(1, rep // 2))]
            if want("long"):
                long_s = 8.0 if a.quick else 20.0
                print(f"== {cols}x{rows}: one very long answer ({long_s:.0f}s @ 8000 c/s, last 5s measured)", flush=True)
                size["stream_long_answer"] = [scenario_stream(env, ms, 0, 8000, long_s, cols, rows, tail_window=5.0) for _ in range(max(1, rep // 2))]
            if want("resize"):
                print(f"== {cols}x{rows}: resize burst, {big} turns", flush=True)
                size[f"resize_{big}turns"] = scenario_resize_burst(env, ms, big, cols, rows)
            result["runs"].append(size)
    finally:
        srv.shutdown()
        env.cleanup()
    text = json.dumps(result, indent=1)
    if a.json:
        Path(a.json).write_text(text)
    else:
        print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
