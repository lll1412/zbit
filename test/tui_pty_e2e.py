#!/usr/bin/env python3
"""
Permanent Real PTY + Mock OpenAI SSE E2E Test Suite for zbit TUI.

Verifies:
1. CLI (`zbit config set`, `zbit config`, `zbit ext list`) in an isolated temp HOME/ZBIT_CONFIG_DIR.
2. Real 80x24 PTY startup, DA1/XTVERSION handshake, clean top bar, composer 1-row top & bottom canvas gaps.
3. Legacy semicolon 24-bit SGR (;2;) output with zero colon SGR (:2:).
4. `@` skill & file completion popup (`demo-skill`, `sample_notes.txt`).
5. Mock OpenAI SSE turn with reasoning_content + real `bash` tool call + rich Markdown
   (H1, bold, inline code, fenced zig card, aligned table) and default-collapsed thinking/tool + Ctrl+O toggling the latest Activity group.
6. Mouse wheel scrolling, `↑ scrolled` notice, and sticky scrolled user prompt header pinned at top.
7. Multi-turn folding (`auto` folds Turn 1 across 3 turns, `Ctrl+T` -> `all` folds Turns 1 & 2).
8. `Ctrl+P` grouped Config panel (`── Appearance ──`, `detail level`, `turn fold`) & `Esc` close.
9. Light theme persistence across restart (`tui.theme = light`, light canvas RGB `48;2;250;247;242`).
10. Clean double-Ctrl+C exit (code 0) with zero SafeAllocator / memory leak reports.
"""

from __future__ import annotations

import codecs
import errno
import fcntl
import http.server
import json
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
import unicodedata
from pathlib import Path


ROOT_DIR = Path(__file__).resolve().parent.parent
ZBIT_BIN = ROOT_DIR / "zig-out" / "bin" / "zbit"


class MockOpenAIState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.chat_requests = 0
        self.first_request_text: list[str] = []
        self.reqs: list[list[tuple[str, str]]] = []


def make_handler(mock_state: MockOpenAIState):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:
            return

        def _send_json(self, code: int, payload: dict) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            if self.path.startswith("/v1/models") or self.path == "/models":
                self._send_json(
                    200,
                    {
                        "object": "list",
                        "data": [
                            {
                                "id": "mock-qwen4",
                                "object": "model",
                                "owned_by": "mock",
                                "context_window": 131072,
                                "max_output_tokens": 16384,
                                "supports_reasoning": True,
                            }
                        ],
                    },
                )
                return
            self._send_json(404, {"error": "not found"})

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            req = json.loads(raw.decode("utf-8"))
            if not (self.path.startswith("/v1/chat/completions") or self.path == "/chat/completions"):
                self._send_json(404, {"error": "not found"})
                return

            with mock_state.lock:
                mock_state.chat_requests += 1

            msgs = req.get("messages", [])
            last_role = msgs[-1].get("role") if msgs else ""
            has_recent_tool = False
            last_user = ""
            messages = []
            for m in msgs:
                r = str(m.get("role", ""))
                c = m.get("content", "")
                if isinstance(c, list):
                    c_str = "\n".join(
                        p.get("text", "") for p in c if isinstance(p, dict) and isinstance(p.get("text"), str)
                    )
                else:
                    c_str = c if isinstance(c, str) else ""
                messages.append((r, c_str))
            turn_user_parts: list[str] = []
            for m in reversed(msgs):
                r = m.get("role")
                if r == "tool":
                    has_recent_tool = True
                elif r == "assistant":
                    if turn_user_parts:
                        break
                elif r == "user":
                    c = m.get("content", "")
                    if isinstance(c, str):
                        turn_user_parts.append(c)
                    elif isinstance(c, list):
                        turn_user_parts.append(
                            "\n".join(
                                p.get("text", "") for p in c if isinstance(p, dict) and isinstance(p.get("text"), str)
                            )
                        )
            last_user = "\n".join(reversed(turn_user_parts))

            with mock_state.lock:
                # Keep full paths for assertions, even under a long TMPDIR.
                if not mock_state.reqs:
                    mock_state.first_request_text = [text for _, text in messages]
                mock_state.reqs.append([(role, text[:120]) for role, text in messages])

            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()

            def emit(obj: dict) -> None:
                chunk = f"data: {json.dumps(obj)}\n\n".encode("utf-8")
                self.wfile.write(chunk)
                self.wfile.flush()

            if "third prompt" in last_user:
                emit(
                    {
                        "id": "chatcmpl-4",
                        "object": "chat.completion.chunk",
                        "choices": [
                            {
                                "index": 0,
                                "delta": {"content": "Reply three body.\n"},
                                "finish_reason": "stop",
                            }
                        ],
                        "usage": {"prompt_tokens": 1300, "completion_tokens": 10, "total_tokens": 1310},
                    }
                )
            elif "second prompt" in last_user:
                emit(
                    {
                        "id": "chatcmpl-3",
                        "object": "chat.completion.chunk",
                        "choices": [
                            {
                                "index": 0,
                                "delta": {"content": "Reply two body.\n"},
                                "finish_reason": "stop",
                            }
                        ],
                        "usage": {"prompt_tokens": 1200, "completion_tokens": 10, "total_tokens": 1210},
                    }
                )
            elif last_role == "tool":
                # Second hop of Turn 1: rich Markdown + long scrollable lines
                extra_lines = "\n".join(f"Line {i:02d}" for i in range(1, 21))
                md = (
                    "# Mock Heading\n"
                    "Paragraph with **bold** and `code` here.\n"
                    "* 这是`test`*\n\n"
                    "```zig\n"
                    "const v = 42;\n"
                    "```\n\n"
                    "| ColA | ColB |\n"
                    "| --- | --- |\n"
                    "| 1 | 2 |\n"
                    "| **k** | *这是`v`* |\n\n"
                    f"{extra_lines}\n"
                )
                emit(
                    {
                        "id": "chatcmpl-2",
                        "object": "chat.completion.chunk",
                        "choices": [{"index": 0, "delta": {"content": md}, "finish_reason": "stop"}],
                        "usage": {
                            "prompt_tokens": 1024,
                            "completion_tokens": 120,
                            "total_tokens": 1144,
                            "prompt_tokens_details": {"cached_tokens": 768},
                        },
                    }
                )
            else:
                # First hop of Turn 1: thinking + bash tool call
                emit(
                    {
                        "id": "chatcmpl-1",
                        "object": "chat.completion.chunk",
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "role": "assistant",
                                    "reasoning_content": "secret thought line 1\nsecret thought line 2\n",
                                },
                            }
                        ],
                    }
                )
                emit(
                    {
                        "id": "chatcmpl-1",
                        "object": "chat.completion.chunk",
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "tool_calls": [
                                        {
                                            "index": 0,
                                            "id": "call_bash_1",
                                            "type": "function",
                                            "function": {
                                                "name": "bash",
                                                "arguments": '{"command":"printf \'L1\\\\nL2\\\\nL3\\\\nL4\\\\nL5\\\\n\'"}',
                                            },
                                        }
                                    ]
                                },
                                "finish_reason": "tool_calls",
                            }
                        ],
                        "usage": {
                            "prompt_tokens": 512,
                            "completion_tokens": 24,
                            "total_tokens": 536,
                        },
                    }
                )

            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()

    return Handler


class ThreadingServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


class VirtualScreen:
    """Minimal 80x24 VT100/ANSI screen state tracker with query responses."""

    def __init__(self, cols: int = 80, rows: int = 24) -> None:
        self.cols = cols
        self.rows = rows
        self.grid: list[list[str]] = [[" " for _ in range(cols)] for _ in range(rows)]
        self.r = 0
        self.c = 0
        self.last_ch = " "
        self.state = "GROUND"
        self.csi_buf = bytearray()
        self.osc_esc = False
        self.dec = codecs.getincrementaldecoder("utf-8")(errors="replace")
        self.raw_bytes = bytearray()

    def _put_char(self, ch: str) -> None:
        if ch == "\r":
            self.c = 0
            return
        if ch == "\n":
            self.r = min(self.rows - 1, self.r + 1)
            return
        if ch == "\b":
            self.c = max(0, self.c - 1)
            return
        if ch == "\t":
            self.c = min(self.cols - 1, (self.c + 8) & ~7)
            return
        if ord(ch) < 32 or ord(ch) == 127:
            return
        w = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        if self.c >= self.cols:
            return
        self.grid[self.r][self.c] = ch
        if w == 2 and self.c + 1 < self.cols:
            self.grid[self.r][self.c + 1] = ""
        self.c = min(self.cols, self.c + w)
        self.last_ch = ch

    def _handle_csi(self, params_raw: bytes, final: int, reply_fn) -> None:
        final_ch = chr(final)
        text = params_raw.decode("ascii", errors="ignore")
        private = text.startswith("?") or text.startswith(">") or text.startswith("<")
        nums_str = text[1:] if (text and text[0] in "?>=<") else text
        parts = [int(p) if p.isdigit() else 0 for p in nums_str.split(";")] if nums_str else []

        def p(idx: int, default: int = 1) -> int:
            if idx < len(parts) and parts[idx] > 0:
                return parts[idx]
            return default

        if private:
            if text == "?1049" and final_ch == "h":
                self.grid = [[" " for _ in range(self.cols)] for _ in range(self.rows)]
                self.r = 0
                self.c = 0
            elif text.startswith(">") and final_ch == "q":
                reply_fn(b"\x1bP>|zbit-pty-e2e(1.0)\x1b\\")
            return

        if final_ch in ("H", "f"):
            self.r = max(0, min(self.rows - 1, p(0, 1) - 1))
            self.c = max(0, min(self.cols - 1, p(1, 1) - 1))
        elif final_ch == "A":
            self.r = max(0, self.r - p(0, 1))
        elif final_ch == "B":
            self.r = min(self.rows - 1, self.r + p(0, 1))
        elif final_ch == "C":
            self.c = min(self.cols - 1, self.c + p(0, 1))
        elif final_ch == "D":
            self.c = max(0, self.c - p(0, 1))
        elif final_ch == "G":
            self.c = max(0, min(self.cols - 1, p(0, 1) - 1))
        elif final_ch == "d":
            self.r = max(0, min(self.rows - 1, p(0, 1) - 1))
        elif final_ch == "J":
            mode = parts[0] if parts else 0
            if mode in (2, 3):
                self.grid = [[" " for _ in range(self.cols)] for _ in range(self.rows)]
            elif mode == 0:
                for x in range(self.c, self.cols):
                    self.grid[self.r][x] = " "
                for yy in range(self.r + 1, self.rows):
                    self.grid[yy] = [" " for _ in range(self.cols)]
        elif final_ch == "K":
            mode = parts[0] if parts else 0
            if mode == 0:
                for x in range(self.c, self.cols):
                    self.grid[self.r][x] = " "
            elif mode == 1:
                for x in range(0, min(self.cols, self.c + 1)):
                    self.grid[self.r][x] = " "
            elif mode == 2:
                self.grid[self.r] = [" " for _ in range(self.cols)]
        elif final_ch == "X":
            n = p(0, 1)
            for x in range(self.c, min(self.cols, self.c + n)):
                self.grid[self.r][x] = " "
        elif final_ch == "b":
            n = p(0, 1)
            for _ in range(n):
                self._put_char(self.last_ch)
        elif final_ch == "c" and text in ("", "0"):
            reply_fn(b"\x1b[?62;c")
        elif final_ch == "n":
            if parts == [6]:
                reply_fn(f"\x1b[{self.r + 1};{self.c + 1}R".encode("ascii"))
            elif parts == [5]:
                reply_fn(b"\x1b[0n")

    def feed(self, data: bytes, reply_fn) -> None:
        self.raw_bytes.extend(data)
        text = self.dec.decode(data, final=False)
        for ch in text:
            b = ord(ch)
            if self.state == "GROUND":
                if b == 0x1B:
                    self.state = "ESC"
                else:
                    self._put_char(ch)
            elif self.state == "ESC":
                if ch == "[":
                    self.state = "CSI"
                    self.csi_buf.clear()
                elif ch == "]":
                    self.state = "OSC"
                    self.osc_esc = False
                elif ch == "P":
                    self.state = "OSC"
                    self.osc_esc = False
                elif ch in ("7", "8", "c", ">", "="):
                    self.state = "GROUND"
                else:
                    self.state = "GROUND"
            elif self.state == "CSI":
                if 0x40 <= b <= 0x7E:
                    self._handle_csi(bytes(self.csi_buf), b, reply_fn)
                    self.state = "GROUND"
                elif 0x20 <= b <= 0x3F:
                    self.csi_buf.append(b)
                else:
                    self.state = "GROUND"
            elif self.state == "OSC":
                if b == 0x07:
                    self.state = "GROUND"
                elif self.osc_esc and ch == "\\":
                    self.state = "GROUND"
                elif b == 0x1B:
                    self.osc_esc = True
                else:
                    self.osc_esc = False

    def row_text(self, r: int) -> str:
        return "".join(self.grid[r])

    def full_text(self) -> str:
        return "\n".join(self.row_text(r) for r in range(self.rows))


class PtySession:
    def __init__(self, cwd: Path, env: dict[str, str], cols: int = 80, rows: int = 24, extra_args: list[str] | None = None) -> None:
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

        def preexec() -> None:
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        cmd = [str(ZBIT_BIN)] + (extra_args or [])
        self.proc = subprocess.Popen(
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
        self.master = master
        os.set_blocking(self.master, False)
        self.screen = VirtualScreen(cols=cols, rows=rows)

    def write(self, data: bytes) -> None:
        os.write(self.master, data)

    def drain(self, duration: float = 0.05) -> None:
        deadline = time.monotonic() + duration
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                break
            rlist, _, _ = select.select([self.master], [], [], min(rem, 0.05))
            if not rlist:
                continue
            try:
                chunk = os.read(self.master, 65536)
            except OSError as exc:
                if exc.errno in (errno.EAGAIN, errno.EIO):
                    break
                raise
            if not chunk:
                break
            self.screen.feed(chunk, self.write)

    def wait_for(self, predicate, timeout: float = 10.0, desc: str = "condition") -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.drain(0.05)
            if predicate(self.screen):
                return
            if self.proc.poll() is not None:
                self.drain(0.05)
                if predicate(self.screen):
                    return
                raise AssertionError(
                    f"Process exited early ({self.proc.returncode}) while waiting for {desc}.\n"
                    f"Screen:\n{self.screen.full_text()}"
                )
        raise AssertionError(f"Timed out after {timeout}s waiting for {desc}.\nScreen:\n{self.screen.full_text()}")

    def close_and_assert_clean(self) -> None:
        # First Ctrl+C sets quit notice; wait then send second Ctrl+C
        self.write(b"\x03")
        try:
            self.wait_for(lambda s: "again to quit" in s.full_text(), timeout=3.0, desc="double Ctrl+C notice")
        except AssertionError:
            pass
        self.write(b"\x03")
        # Keep draining PTY master while waiting for exit: on macOS, TCSAFLUSH in
        # PosixTty.deinit() blocks until pending slave output is read by the master.
        deadline = time.monotonic() + 8.0
        rc = self.proc.poll()
        while rc is None and time.monotonic() < deadline:
            t0 = time.monotonic()
            self.drain(0.05)
            rc = self.proc.poll()
            if rc is None and (time.monotonic() - t0) < 0.01:
                time.sleep(0.01)
        self.drain(0.1)
        os.close(self.master)
        raw_str = self.screen.raw_bytes.decode("utf-8", errors="replace")
        if rc is None:
            raise AssertionError(
                f"Timed out after 8.0s waiting for zbit exit after double Ctrl+C.\n"
                f"Screen:\n{self.screen.full_text()}\nTail output: {raw_str[-600:]}"
            )
        assert rc == 0, f"Expected exit code 0, got {rc}. Tail output: {raw_str[-600:]}"
        assert "SafeAllocator" not in raw_str and "leaked" not in raw_str, f"Allocator leak detected:\n{raw_str[-800:]}"


def run_cli(args: list[str], cwd: Path, env: dict[str, str]) -> str:
    res = subprocess.run(
        [str(ZBIT_BIN)] + args,
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        timeout=10.0,
        check=True,
    )
    return res.stdout + res.stderr


def main() -> int:
    assert ZBIT_BIN.exists(), f"Missing binary {ZBIT_BIN}; run zig build first"

    mock_state = MockOpenAIState()
    server = ThreadingServer(("127.0.0.1", 0), make_handler(mock_state))
    port = server.server_address[1]
    srv_thread = threading.Thread(target=server.serve_forever, daemon=True)
    srv_thread.start()

    tmp_root = Path(tempfile.mkdtemp(prefix="zbit_pty_e2e_"))
    try:
        home_dir = tmp_root / "home"
        cfg_dir = tmp_root / "zbit_config"
        ws_dir = tmp_root / "workspace"
        (ws_dir / ".agents" / "skills" / "demo-skill").mkdir(parents=True)
        home_dir.mkdir()
        cfg_dir.mkdir()

        (ws_dir / ".agents" / "skills" / "demo-skill" / "SKILL.md").write_text(
            "---\nname: demo-skill\ndescription: Demo skill description\n---\nUse demo steps cleanly.\n",
            encoding="utf-8",
        )
        (ws_dir / "sample_notes.txt").write_text("hello notes\n", encoding="utf-8")

        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        env["ZBIT_CONFIG_DIR"] = str(cfg_dir)
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env.pop("NO_COLOR", None)

        # 1. CLI setup & checks in fresh workspace (no trust gate needed for interactive ask approval!)
        run_cli(["config", "set", "provider.base_url", f"http://127.0.0.1:{port}/v1"], ws_dir, env)
        run_cli(["config", "set", "provider.api_key", "test-key"], ws_dir, env)
        run_cli(["config", "set", "model", "mock-qwen4"], ws_dir, env)
        # Default theme is `system` (no painted canvas); the dark-canvas assertions below need an explicit `dark`.
        run_cli(["config", "set", "tui.theme", "dark"], ws_dir, env)

        cfg_out = run_cli(["config"], ws_dir, env)
        assert "tui.view" in cfg_out and "compact" in cfg_out, f"Missing tui.view in zbit config:\n{cfg_out}"
        assert "permission_mode" in cfg_out and "ask" in cfg_out, f"Missing permission_mode in zbit config:\n{cfg_out}"

        ext_out = run_cli(["ext", "list"], ws_dir, env)
        assert "demo-skill" in ext_out, f"Missing demo-skill in zbit ext list:\n{ext_out}"

        # 2. Session 1: dark theme real 80x24 PTY verification
        pty_sess = PtySession(ws_dir, env, cols=80, rows=24)
        try:
            pty_sess.wait_for(
                lambda s: "ctx " in s.row_text(23) and "cache " in s.row_text(23) and " > " in s.row_text(21),
                timeout=8.0,
                desc="initial TUI frame",
            )
            assert "zbit · " not in pty_sess.screen.row_text(0), f"Top bar should be removed: {pty_sess.screen.row_text(0)}"
            assert "────" in pty_sess.screen.row_text(20), f"Top composer border missing at row 20: {pty_sess.screen.row_text(20)!r}"
            assert " > " in pty_sess.screen.row_text(21), f"Transparent 3-row composer missing at row 21: {pty_sess.screen.row_text(21)!r}"
            assert "┃" not in pty_sess.screen.row_text(21), f"Triple vertical bars should be removed from composer: {pty_sess.screen.row_text(21)!r}"
            assert "────" in pty_sess.screen.row_text(22), f"Bottom composer border missing at row 22: {pty_sess.screen.row_text(22)!r}"
            assert "[ASK]" in pty_sess.screen.row_text(23), (
                f"Permission badge missing in unified status bar at row 23: {pty_sess.screen.row_text(23)!r}"
            )

            # Verify legacy semicolon SGR (;2;), zero colon SGR (:2:), Warm Obsidian dark canvas RGB, and thick block cursor (DECSCUSR 1)
            assert b";2;" in pty_sess.screen.raw_bytes, "Expected semicolon 24-bit SGR (;2;)"
            assert b"48;2;20;19;18m" in pty_sess.screen.raw_bytes, "Expected Warm Obsidian dark canvas RGB background"
            assert b":2:" not in pty_sess.screen.raw_bytes, "Forbidden colon SGR (:2:) emitted"
            assert b"\x1b[1 q" in pty_sess.screen.raw_bytes, "Expected DECSCUSR 1 thick blinking block cursor"

            # 3. @ skill & file autocomplete popup
            pty_sess.write(b"@demo")
            pty_sess.wait_for(lambda s: "[skill] @demo-skill" in s.full_text(), timeout=5.0, desc="@skill popup")
            pty_sess.write(b"\x01\x0b")  # Ctrl+A, Ctrl+K clear
            pty_sess.drain(0.05)

            pty_sess.write(b"@sample")
            pty_sess.wait_for(lambda s: "[file] @sample_notes.txt" in s.full_text(), timeout=5.0, desc="@file popup")
            pty_sess.write(b"\x01\x0b")
            pty_sess.drain(0.05)

            # 3b. Slash command wrap-around navigation & `/model ` argument picker
            pty_sess.write(b"/")
            pty_sess.wait_for(lambda s: "/model" in s.full_text(), timeout=5.0, desc="slash popup")
            pty_sess.write(b"\x1b[A")  # Up at index 0 wraps to last command (/quit)
            pty_sess.wait_for(lambda s: "▸ /quit" in s.full_text(), timeout=5.0, desc="slash popup wrap-around to /quit")
            pty_sess.write(b"\x01\x0b")
            pty_sess.drain(0.05)

            pty_sess.write(b"/model ")
            pty_sess.wait_for(
                lambda s: "mock-qwen4" in s.full_text() and "refresh" in s.full_text(),
                timeout=5.0,
                desc="/model argument picker",
            )
            pty_sess.write(b"\x01\x0b")
            pty_sess.drain(0.05)

            # 4. Submit Turn 1 -> bash triggers interactive Approval modal in ask mode -> 'y' approves -> completion
            pty_sess.write(b"check @demo-skill please\r")
            pty_sess.wait_for(
                lambda s: "Approval Required" in s.full_text() and "bash" in s.full_text(),
                timeout=8.0,
                desc="Turn 1 Approval modal",
            )
            pty_sess.write(b"y")
            pty_sess.wait_for(lambda s: "Line 20" in s.full_text(), timeout=10.0, desc="Turn 1 completion")
            assert any(str(ws_dir.resolve()) in msg for msg in mock_state.first_request_text), (
                f"Expected canonical workspace {ws_dir.resolve()} in Turn 1 request: {mock_state.reqs[0]}"
            )

            # Scroll up with SGR mouse wheel to inspect Markdown, default collapsed thinking/tool, and sticky prompt!
            for _ in range(5):
                pty_sess.write(b"\x1b[<64;20;10M")
            pty_sess.wait_for(
                lambda s: "↑ scrolled" in s.row_text(23) and "◈ zbit" in s.row_text(0) and "Turn #1" in s.row_text(1),
                timeout=5.0,
                desc="sticky scrolled Turn #1 header and scroll indicator",
            )
            assert "▎ ▸ check" in pty_sess.screen.row_text(1), f"Sticky row 1 missing prompt: {pty_sess.screen.row_text(1)}"

            # Scroll slightly more up to see top of Turn 1 reply (Markdown + OpenCode grouped activity block)
            for _ in range(7):
                pty_sess.write(b"\x1b[<64;20;10M")
            pty_sess.wait_for(lambda s: "▸ Used 2 Thought, Shell" in s.full_text() and "Mock Heading" in s.full_text(), timeout=5.0, desc="Mock Heading and grouped Thought/Shell activity visible")
            screen_t1 = pty_sess.screen.full_text()
            assert "▌ Mock Heading" in screen_t1
            assert "Paragraph with bold and code here." in screen_t1
            assert "这是test" in screen_t1
            assert "**bold**" not in screen_t1 and "**k**" not in screen_t1 and "`v`" not in screen_t1
            assert "╭─ zig" in screen_t1 and "1 line" in screen_t1
            assert "╰───" in screen_t1
            assert "ColA │ ColB" in screen_t1
            assert "这是v" in screen_t1
            assert "─┼─" in screen_t1
            assert "▸ Used 2 Thought, Shell" in screen_t1
            assert "Activity" not in screen_t1 and "ran 1 cmd" not in screen_t1 and "[Ctrl+O]" not in screen_t1
            assert "secret thought line 1" not in screen_t1
            assert "L1" not in screen_t1

            # 5. Ctrl+O cycles global detail fold expanding group + nested children with continuous outer & inner rails
            pty_sess.write(b"\x0f")
            pty_sess.wait_for(
                lambda s: "╭ ▾ Used 2 Thought, Shell" in s.full_text()
                and "▾ ◇ Thought" in s.full_text()
                and "secret thought line 1" in s.full_text()
                and "▾ ⌘ bash" in s.full_text()
                and "│   │   L1" in s.full_text(),
                timeout=5.0,
                desc="Ctrl+O expands grouped activity & nested children with continuous rails",
            )
            pty_sess.write(b"\x0f")
            pty_sess.wait_for(
                lambda s: "▸ Used 2 Thought, Shell" in s.full_text()
                and "secret thought line 1" not in s.full_text()
                and "│   │   L1" not in s.full_text(),
                timeout=5.0,
                desc="Ctrl+O collapses grouped details",
            )

            grp_row = next(r for r in range(24) if "▸ Used 2 Thought, Shell" in pty_sess.screen.row_text(r))
            pty_sess.write(f"\x1b[<0;6;{grp_row + 1}M\x1b[<0;6;{grp_row + 1}m".encode("ascii"))
            pty_sess.wait_for(
                lambda s: "╭ ▾ Used 2 Thought, Shell" in s.full_text() and "▸ ◇ Thought" in s.full_text() and "▸ ⌘ bash" in s.full_text(),
                timeout=5.0,
                desc="Click expands group revealing child Thinking & bash headers",
            )

            think_row = next(r for r in range(24) if "▸ ◇ Thought" in pty_sess.screen.row_text(r))
            pty_sess.write(f"\x1b[<0;8;{think_row + 1}M\x1b[<0;8;{think_row + 1}m".encode("ascii"))
            pty_sess.wait_for(
                lambda s: "▾ ◇ Thought" in s.full_text()
                and "secret thought line 1" in s.full_text()
                and "▎" not in s.row_text(think_row + 1),
                timeout=5.0,
                desc="Click expands ◇ Thought inside group in 1 click",
            )
            pty_sess.write(f"\x1b[<0;8;{think_row + 1}M\x1b[<0;8;{think_row + 1}m".encode("ascii"))
            pty_sess.wait_for(
                lambda s: "▸ ◇ Thought" in s.full_text() and "secret thought line 1" not in s.full_text(),
                timeout=5.0,
                desc="Second click collapses ◇ Thought symmetrically",
            )

            tool_row = next(r for r in range(24) if "▸ ⌘ bash" in pty_sess.screen.row_text(r))
            pty_sess.write(f"\x1b[<0;8;{tool_row + 1}M\x1b[<0;8;{tool_row + 1}m".encode("ascii"))
            pty_sess.wait_for(
                lambda s: "▾ ⌘ bash" in s.full_text() and "│   │   L1" in s.full_text() and "╰   ╰   L5" in s.full_text(),
                timeout=5.0,
                desc="Click expands tool output inside group with continuous outer+inner rails",
            )
            pty_sess.write(f"\x1b[<0;8;{tool_row + 1}M\x1b[<0;8;{tool_row + 1}m".encode("ascii"))
            pty_sess.wait_for(
                lambda s: "▸ ⌘ bash" in s.full_text() and "│   │   L1" not in s.full_text(),
                timeout=5.0,
                desc="Second click collapses tool output symmetrically",
            )
            pty_sess.write(f"\x1b[<0;6;{grp_row + 1}M\x1b[<0;6;{grp_row + 1}m".encode("ascii"))
            pty_sess.wait_for(
                lambda s: "▸ Used 2 Thought, Shell" in s.full_text(),
                timeout=5.0,
                desc="Click collapses group header symmetrically",
            )

            # Scroll back to bottom, submit Turn 2 & Turn 3 -> verify multi-turn fold & Ctrl+T
            for _ in range(12):
                pty_sess.write(b"\x1b[<65;20;10M")
            pty_sess.drain(0.05)
            pty_sess.write(b"second prompt\r")
            pty_sess.wait_for(lambda s: "Reply two body" in s.full_text(), timeout=8.0, desc="Turn 2 reply")
            pty_sess.write(b"third prompt\r")
            pty_sess.wait_for(lambda s: "Reply three body" in s.full_text(), timeout=8.0, desc="Turn 3 reply")

            # In auto fold mode, Turn 1 is folded
            assert "▸ Turn 1:" in pty_sess.screen.full_text(), f"Turn 1 should auto-fold:\n{pty_sess.screen.full_text()}"

            # Ctrl+T -> all: Turn 2 also folds
            pty_sess.write(b"\x14")
            pty_sess.wait_for(lambda s: "▸ Turn 2:" in s.full_text(), timeout=5.0, desc="Ctrl+T fold all")

            # 6. Ctrl+P Config panel (fixed tabs, single footer, composer hidden while panel open)
            pty_sess.write(b"\x10")
            pty_sess.wait_for(
                lambda s: "1 config" in s.full_text() and "r refresh" in s.full_text() and "Message zbit" not in s.full_text(),
                timeout=5.0,
                desc="Config panel open with composer hidden",
            )
            for _ in range(7):
                pty_sess.write(b"\x1b[B")
            pty_sess.wait_for(
                lambda s: "▎ Appearance" in s.full_text() and "view" in s.full_text() and "compact (" in s.full_text(),
                timeout=5.0,
                desc="Appearance group in Config panel",
            )
            pty_sess.write(b"\x1b")  # Esc close
            pty_sess.wait_for(lambda s: "1 config" not in s.full_text() and "Message zbit" in s.full_text(), timeout=5.0, desc="Config panel closed")

            pty_sess.close_and_assert_clean()
            exit1_raw = pty_sess.screen.raw_bytes.decode("utf-8", errors="replace")
            exit1_plain = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", exit1_raw)
            assert "███████  ██████▄  ██  ██████" in exit1_plain, f"Expected full 5-line ZBIT exit logo:\n{exit1_plain[-800:]}"
            assert "3 turns" in exit1_plain and "Resume: zbit --resume s_" in exit1_plain, (
                f"Expected session resume line and turns in exit summary:\n{exit1_plain[-800:]}"
            )
            assert "check @demo-skill please" in exit1_plain, f"Expected first-turn title in exit summary:\n{exit1_plain[-800:]}"
            m_sid = re.search(r"zbit --resume (s_[A-Za-z0-9_]+)", exit1_plain)
            assert m_sid is not None, f"Could not extract saved session ID from exit summary:\n{exit1_plain[-800:]}"
            saved_sid = m_sid.group(1)
        except Exception as exc:
            if pty_sess.proc.poll() is None:
                pty_sess.proc.kill()
            raise RuntimeError(f"PTY Session 1 failed ({exc}); mock reqs={mock_state.reqs}") from exc

        # 7. `/theme ` live unconfirmed preview (with code block preview + Esc revert) + Light theme persistence across restart
        pty_theme_prev = PtySession(ws_dir, env, cols=80, rows=24)
        try:
            pty_theme_prev.wait_for(
                lambda s: "ctx " in s.row_text(23) and " > " in s.row_text(21),
                timeout=8.0,
                desc="dark theme ready for /theme live preview",
            )
            pty_theme_prev.screen.raw_bytes.clear()
            pty_theme_prev.write(b"/theme ")
            pty_theme_prev.wait_for(
                lambda s: "Themes" in s.full_text() and "const theme" in s.full_text(),
                timeout=5.0,
                desc="/theme popup with code preview",
            )
            pty_theme_prev.write(b"\x1b[B")  # Down -> preview `light` live
            pty_theme_prev.wait_for(
                lambda s: b"48;2;245;242;235m" in s.raw_bytes,
                timeout=5.0,
                desc="/theme live preview switches to light RGB",
            )
            pty_theme_prev.screen.raw_bytes.clear()
            pty_theme_prev.write(b"\x1b")  # Esc -> revert without saving
            pty_theme_prev.wait_for(
                lambda s: b"48;2;20;19;18m" in s.raw_bytes and "const theme" not in s.full_text(),
                timeout=5.0,
                desc="Esc reverts theme preview back to dark",
            )
            pty_theme_prev.write(b"\x01\x0b")
            pty_theme_prev.close_and_assert_clean()
            exit_empty_raw = pty_theme_prev.screen.raw_bytes.decode("utf-8", errors="replace")
            exit_empty_plain = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", exit_empty_raw)
            assert "exited (no messages sent)" in exit_empty_plain, f"Expected compact empty-session exit line:\n{exit_empty_plain[-400:]}"
            assert "zbit --resume" not in exit_empty_plain, f"Empty session should not print dead --resume:\n{exit_empty_plain[-400:]}"
        except Exception:
            if pty_theme_prev.proc.poll() is None:
                pty_theme_prev.proc.kill()
            raise

        run_cli(["config", "set", "tui.theme", "light"], ws_dir, env)
        run_cli(["config", "set", "tui.exit_summary", "false"], ws_dir, env)
        pty_light = PtySession(ws_dir, env, cols=80, rows=24)
        try:
            pty_light.wait_for(
                lambda s: "ctx " in s.row_text(23) and " > " in s.row_text(21),
                timeout=8.0,
                desc="light theme TUI frame",
            )
            assert "zbit · " not in pty_light.screen.row_text(0), f"Top bar should be removed in light theme: {pty_light.screen.row_text(0)}"
            assert b"48;2;245;242;235m" in pty_light.screen.raw_bytes, "Expected Alabaster Ink light canvas RGB background"
            assert b":2:" not in pty_light.screen.raw_bytes, "Forbidden colon SGR (:2:) emitted in light mode"
            pty_light.close_and_assert_clean()
            exit_off_raw = pty_light.screen.raw_bytes.decode("utf-8", errors="replace")
            exit_off_plain = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", exit_off_raw)
            assert "exited (no messages sent)" not in exit_off_plain and "Resume:" not in exit_off_plain, (
                f"tui.exit_summary=false should suppress exit output:\n{exit_off_plain[-400:]}"
            )
        except Exception:
            if pty_light.proc.poll() is None:
                pty_light.proc.kill()
            raise
        finally:
            run_cli(["config", "unset", "tui.exit_summary"], ws_dir, env)

        # 8. CLI `-c` / `--continue`, CLI `--resume <id>`, missing `--resume` error, and `session list`
        sess_out = run_cli(["session", "list"], ws_dir, env)
        assert "check @demo-skill please" in sess_out and "3 turns" in sess_out, f"Missing Session 1 in zbit session list:\n{sess_out}"

        pty_cont = PtySession(ws_dir, env, cols=80, rows=24, extra_args=["-c"])
        try:
            pty_cont.wait_for(
                lambda s: "Reply three body" in s.full_text() and "check @demo-skill please" in s.full_text(),
                timeout=8.0,
                desc="zbit -c auto-restores latest workspace transcript",
            )
            pty_cont.write(b"\x1b[A")
            pty_cont.wait_for(
                lambda s: "third prompt" in s.row_text(21),
                timeout=5.0,
                desc="zbit -c restores Up-arrow prompt history",
            )
            pty_cont.write(b"\x01\x0b")
            pty_cont.drain(0.05)
            pty_cont.close_and_assert_clean()
        except Exception:
            if pty_cont.proc.poll() is None:
                pty_cont.proc.kill()
            raise

        pty_cli_res = PtySession(ws_dir, env, cols=80, rows=24, extra_args=["--resume", saved_sid])
        try:
            pty_cli_res.wait_for(
                lambda s: "Reply three body" in s.full_text() and "check @demo-skill please" in s.full_text(),
                timeout=8.0,
                desc="zbit --resume <id> auto-restores targeted session transcript",
            )
            pty_cli_res.close_and_assert_clean()
        except Exception:
            if pty_cli_res.proc.poll() is None:
                pty_cli_res.proc.kill()
            raise

        miss_res = subprocess.run(
            [str(ZBIT_BIN), "--resume", "nonexistent_xyz_999"],
            cwd=str(ws_dir),
            env=env,
            capture_output=True,
            text=True,
            timeout=10.0,
        )
        assert miss_res.returncode != 0 and "not found" in miss_res.stderr, (
            f"Expected missing --resume error, got rc={miss_res.returncode}, stderr={miss_res.stderr!r}"
        )

        # 9. Session cross-restart `/resume ` picker restoration

        pty_resume = PtySession(ws_dir, env, cols=80, rows=24)
        try:
            pty_resume.wait_for(
                lambda s: "ctx " in s.row_text(23) and " > " in s.row_text(21),
                timeout=8.0,
                desc="Session 3 initial TUI frame",
            )
            # Fresh session starts with empty session-scoped Up-arrow history (no cross-session bleed)
            pty_resume.write(b"\x1b[A")
            pty_resume.drain(0.1)
            assert "third prompt" not in pty_resume.screen.row_text(21), (
                f"Fresh session must not inherit unrelated previous session history: {pty_resume.screen.row_text(21)!r}"
            )

            pty_resume.write(b"/resume ")
            pty_resume.wait_for(
                lambda s: "check @demo-skill please" in s.full_text()
                and "1/1" in s.full_text()
                and "s_" not in s.row_text(18)
                and re.search(r"\d{4}-\d{2}-\d{2} \d{2}:\d{2}", s.row_text(18)) is not None,
                timeout=5.0,
                desc="/resume workspace history picker",
            )
            pty_resume.write(b"\r")
            pty_resume.wait_for(
                lambda s: "Reply three body" in s.full_text() and "check @demo-skill please" in s.full_text(),
                timeout=8.0,
                desc="/resume transcript restored",
            )

            # After /resume, Up arrow recalls every turn of the resumed session in reverse chronological order
            pty_resume.write(b"\x1b[A")
            pty_resume.wait_for(
                lambda s: "third prompt" in s.row_text(21),
                timeout=5.0,
                desc="/resume restores Turn 3 prompt into Up history",
            )
            pty_resume.write(b"\x1b[A")
            pty_resume.wait_for(
                lambda s: "second prompt" in s.row_text(21),
                timeout=5.0,
                desc="/resume restores Turn 2 prompt into Up history",
            )
            pty_resume.write(b"\x1b[A")
            pty_resume.wait_for(
                lambda s: "check @demo-skill please" in s.row_text(21),
                timeout=5.0,
                desc="/resume restores Turn 1 prompt into Up history",
            )
            pty_resume.write(b"\x01\x0b")
            pty_resume.drain(0.05)

            # 9. End-to-end Rewind panel via /rewind: pick Turn 2, truncate Turn 3, prefill composer
            pty_resume.write(b"/rewind\r")
            pty_resume.wait_for(
                lambda s: "Rewind" in s.full_text()
                and "3/4" in s.full_text()
                and "Turn 2" in s.full_text()
                and "Message zbit" not in s.full_text(),
                timeout=5.0,
                desc="Rewind panel open with 3/4 counter badge",
            )
            pty_resume.write(b"\r")
            pty_resume.wait_for(
                lambda s: "rewound to turn 2" in s.full_text()
                and "third prompt" in s.row_text(21)
                and "Reply three body" not in s.full_text()
                and "Reply two body" in s.full_text(),
                timeout=8.0,
                desc="Rewind to turn 2 truncates timeline and prefills composer",
            )
            pty_resume.write(b"\x03")  # clear prefilled composer, then verify Up arrow now recalls Turn 2 (Turn 3 trimmed!)
            pty_resume.drain(0.05)
            pty_resume.write(b"\x1b[A")
            pty_resume.wait_for(
                lambda s: "second prompt" in s.row_text(21),
                timeout=5.0,
                desc="After /rewind to turn 2, Up recalls Turn 2 prompt cleanly",
            )
            pty_resume.write(b"\x03")
            pty_resume.drain(0.1)
            pty_resume.close_and_assert_clean()
        except Exception:
            if pty_resume.proc.poll() is None:
                pty_resume.proc.kill()
            raise

        print("tui_pty_e2e.py OK: all PTY, SGR, Markdown, folding, sticky-header, and leak checks passed")
        return 0
    finally:
        server.shutdown()
        server.server_close()
        shutil.rmtree(tmp_root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
