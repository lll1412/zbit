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
import base64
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
import zlib
from pathlib import Path


ROOT_DIR = Path(__file__).resolve().parent.parent
ZBIT_BIN = ROOT_DIR / "zig-out" / "bin" / "zbit"


BURST_REPLY = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"


def focus_reply_chunks(number: int) -> list[str]:
    return ["1. Outer\n   - inner\n2. Finish\n\n", "| Route | Status | Info |\n|---|---:|:---:|\n",
            "| alpha | 201 | A\\|B |\n| 中文 | 42 | OK |\n\n",
            "![Chart](assets/chart.png)\n", f"END_{number}\n"]


class MockOpenAIState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.chat_requests = 0
        self.model_requests = 0
        self.used_env_key = False
        self.reject_second = False
        self.focus_requests: list[list[dict]] = []
        self.pair_requests = []
        self.first_request_text: list[str] = []
        self.reqs: list[list[tuple[str, str]]] = []
        self.subagent_release_bg = threading.Event()
        self.subagent_cancel_hold = threading.Event()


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
            if self.path == "/offline/models":
                # Accept the request but close without sending an HTTP response.
                self.close_connection = True
                return
            if self.path == "/focus/models":
                return self._send_json(200, {"data": [
                    {"id": "fixture-vision", "supports_vision": True},
                    {"id": "fixture-text", "supports_vision": False},
                ]})
            if self.path == "/subagent/models":
                return self._send_json(200, {"data": [
                    {"id": "mock-subagent", "object": "model", "context_window": 131072, "max_output_tokens": 16384, "supports_reasoning": True},
                ]})
            if self.path in ("/one/models", "/two/models"):
                service = self.path.split("/")[1]
                if self.headers.get("Authorization") != f"Bearer demo-{service}":
                    return self._send_json(401, {"error": "wrong credentials"})
                if service == "two" and mock_state.reject_second:
                    return self._send_json(503, {"error": "unavailable"})
                return self._send_json(200, {"data": [{"id": "shared"}, {"id": f"{service}/nested"}]})
            if self.path == "/locked/models":
                if self.headers.get("Authorization") != "Bearer demo-valid":
                    return self._send_json(401, {"error": "denied"})
                return self._send_json(200, {"data": [{"id": "auto/first"}, {"id": "local/second"}]})
            if self.path == "/empty/models":
                return self._send_json(200, {"data": []})
            if self.path == "/broken/models":
                return self._send_json(502, {"error": "down"})
            if self.path == "/noauth/models":
                if self.headers.get("Authorization"):
                    return self._send_json(401, {"error": "unexpected credentials"})
                return self._send_json(200, {"data": [{"id": "no-key-model"}]})
            if self.path.startswith("/v1/models") or self.path == "/models":
                with mock_state.lock:
                    mock_state.model_requests += 1
                    mock_state.used_env_key = self.headers.get("Authorization") == "Bearer demo-env-key"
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
            if self.path == "/focus/chat/completions":
                with mock_state.lock:
                    mock_state.focus_requests.append(req["messages"])
                    number = len(mock_state.focus_requests)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.end_headers()
                if "paced-burst" in str(req["messages"][-1]["content"]):
                    # One packet and immediate completion, with no trailing newline.
                    choice = {"index": 0, "delta": {"content": BURST_REPLY}, "finish_reason": "stop"}
                    self.wfile.write(("data: " + json.dumps({"choices": [choice]}) + "\n\ndata: [DONE]\n\n").encode())
                    return
                for content in focus_reply_chunks(number):
                    choice = {"index": 0, "delta": {"content": content},
                              "finish_reason": "stop" if content.startswith("END_") else None}
                    self.wfile.write(("data: " + json.dumps({"choices": [choice]}) + "\n\n").encode())
                self.wfile.write(b"data: [DONE]\n\n")
                return
            if self.path == "/subagent/chat/completions":
                msgs = req.get("messages", [])
                tool_names = [t.get("function", {}).get("name") for t in req.get("tools", []) if isinstance(t, dict)]
                is_child = "task" not in tool_names
                last_role = msgs[-1].get("role") if msgs else ""
                last_user = ""
                for m in reversed(msgs):
                    if m.get("role") == "user":
                        c = m.get("content", "")
                        last_user = c if isinstance(c, str) else ""
                        break
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()

                def emit_sub(obj: dict) -> None:
                    self.wfile.write(f"data: {json.dumps(obj)}\n\n".encode("utf-8"))
                    self.wfile.flush()

                def send_stop(txt: str) -> None:
                    emit_sub({"id": "sub", "choices": [{"index": 0, "delta": {"content": txt}, "finish_reason": "stop"}]})
                    self.wfile.write(b"data: [DONE]\n\n")
                    self.wfile.flush()

                def send_tools(calls: list[tuple[str, str, dict]]) -> None:
                    tc_list = [
                        {"index": idx, "id": cid, "type": "function", "function": {"name": fn, "arguments": json.dumps(args)}}
                        for idx, (cid, fn, args) in enumerate(calls)
                    ]
                    emit_sub({"id": "sub", "choices": [{"index": 0, "delta": {"role": "assistant", "tool_calls": tc_list}, "finish_reason": "tool_calls"}]})
                    self.wfile.write(b"data: [DONE]\n\n")
                    self.wfile.flush()

                try:
                    if is_child:
                        if "PTY_BG_INSPECT" in last_user:
                            if last_role == "tool":
                                send_stop("CHILD_REPORT_OK")
                            else:
                                mock_state.subagent_release_bg.wait(timeout=10.0)
                                send_tools([("call_bg_read", "read", {"path": "hello.txt"})])
                        elif "PTY_WT_SINGLE" in last_user:
                            if last_role == "tool":
                                send_stop("WT_SINGLE_COMPLETE")
                            else:
                                send_tools([("call_wt_bash", "bash", {"command": "printf 'wt_only' > wt_marker.txt && echo WT_CMD_DONE"})])
                        elif "PTY_DUAL_ONE" in last_user or "PTY_DUAL_TWO" in last_user:
                            if last_role == "tool":
                                send_stop("DUAL_CHILD_DONE")
                            else:
                                cid = "call_dual_1" if "PTY_DUAL_ONE" in last_user else "call_dual_2"
                                send_tools([(cid, "bash", {"command": "echo DUAL_OK"})])
                        elif "PTY_SLOW_CANCEL" in last_user:
                            emit_sub({"id": "sub", "choices": [{"index": 0, "delta": {"content": "SLOW_CHILD_STARTED\n"}}]})
                            mock_state.subagent_cancel_hold.wait(timeout=10.0)
                            send_stop("SLOW_CHILD_UNREACHED")
                        else:
                            send_stop("CHILD_FALLBACK_OK")
                    else:
                        if "spawn bg explore" in last_user:
                            if last_role == "tool":
                                send_stop("BG_SPAWNED_OK")
                            else:
                                send_tools([("call_bg_1", "task", {"role": "explore", "objective": "PTY_BG_INSPECT", "background": True})])
                        elif "spawn single wt_pty" in last_user:
                            if last_role == "tool":
                                send_stop("ROOT_WT_SINGLE_DONE")
                            else:
                                send_tools([("call_fg_wt", "task", {"role": "wt_pty", "objective": "PTY_WT_SINGLE", "background": False})])
                        elif "spawn dual concurrent" in last_user:
                            if last_role == "tool":
                                send_stop("ROOT_DUAL_DONE")
                            else:
                                send_tools([
                                    ("call_dual_t1", "task", {"role": "wt_pty", "objective": "PTY_DUAL_ONE", "background": False}),
                                    ("call_dual_t2", "task", {"role": "wt_pty", "objective": "PTY_DUAL_TWO", "background": False}),
                                ])
                        elif "spawn slow cancel" in last_user:
                            if last_role == "tool":
                                send_stop("BG_SLOW_SPAWNED")
                            else:
                                send_tools([("call_slow_1", "task", {"role": "explore", "objective": "PTY_SLOW_CANCEL", "background": True})])
                        else:
                            send_stop("ROOT_ECHO_OK")
                except (BrokenPipeError, ConnectionResetError):
                    pass
                return
            if self.path in ("/one/chat/completions", "/two/chat/completions"):
                service = self.path.split("/")[1]
                valid = self.headers.get("Authorization") == f"Bearer demo-{service}"
                mock_state.pair_requests.append((service, req.get("model"), valid))
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.end_headers()
                chunk = {"choices": [{"index": 0, "delta": {"content": "ROUTE_OK\n"}, "finish_reason": "stop"}]}
                self.wfile.write(("data: " + json.dumps(chunk) + "\n\ndata: [DONE]\n\n").encode())
                return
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
            self.wait_for(lambda s: "again to quit" in s.full_text() or "再按 Ctrl+C 退出" in s.full_text(), timeout=3.0, desc="double Ctrl+C notice")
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


def check_first_launch(ws: Path, env: dict[str, str], port: int, mock: MockOpenAIState) -> None:
    cfg = ws.parent / "first-run"
    fresh = dict(env, ZBIT_CONFIG_DIR=str(cfg), LC_ALL="en_US.UTF-8")
    fresh.pop("ZBIT_FOCUS", None)
    url = f"http://127.0.0.1:{port}/v1"
    assert not run_cli(["config", "get", "provider.base_url"], ws, fresh).strip()
    assert json.loads(run_cli(["provider", "list", "--json"], ws, fresh))["providers"] == []
    assert run_cli(["config", "get", "tui.language"], ws, fresh).strip() == "en"
    run_cli(["config", "set", "tui.language", "zh"], ws, fresh)
    assert run_cli(["config", "get", "tui.language"], ws, fresh).strip() == "zh"
    run_cli(["config", "unset", "tui.language"], ws, fresh)
    assert run_cli(["config", "get", "tui.language"], ws, fresh).strip() == "en"

    first = PtySession(ws, fresh, cols=80, rows=24, extra_args=["keep this draft"])
    try:
        first.wait_for(lambda s: "Set up a provider" in s.full_text() and "Esc Skip" in s.full_text())
        assert "8083" not in first.screen.full_text()
        first.write(b"\x1b")
        first.wait_for(lambda s: "keep this draft" in s.full_text() and "Esc Skip" not in s.full_text())
        first.write(b"\r")
        first.wait_for(lambda s: "Esc Skip" in s.full_text())
        first.write(b"\rinvalid\r")
        first.wait_for(lambda s: "valid http" in s.full_text())
        first.write(b"\x15\x1b[200~" + url.encode() + b"\x1b[201~\r")
        first.wait_for(lambda s: "Enter Test" in s.full_text())
        first.write(b"discard")
        first.wait_for(lambda s: "*******" in s.full_text())
        first.write(b"\x1b")
        first.wait_for(lambda s: "Enter Next" in s.full_text() and url in s.full_text())
        assert mock.model_requests == mock.chat_requests == 0
        assert not (cfg / "credentials.json").exists()
        first.write(b"\r")
        first.wait_for(lambda s: "Enter Test" in s.full_text())
        first.write(b"\x15\x1b[200~demo-first-key\x1b[201~\r")
        first.wait_for(lambda s: "mock-qwen4" in s.full_text() and "keep this draft" in s.full_text())
        assert not any(word in first.screen.raw_bytes for word in (b"demo-first-key", b"discard"))
        assert mock.model_requests == 1 and mock.chat_requests == 0
        first.write(b"\x01\x0b")
        first.drain(.15)
    finally:
        first.close_and_assert_clean()
    saved = (cfg / "config.json").read_text()
    assert "demo-first-key" not in saved and "language" not in saved
    assert (cfg / "credentials.json").stat().st_mode & 0o777 == 0o600
    assert run_cli(["config", "get", "provider.base_url"], ws, fresh).strip() == url
    assert run_cli(["config", "get", "model"], ws, fresh).strip() == "mock-qwen4"

    # The saved provider bypasses setup. An unset preference follows the new locale.
    again = PtySession(ws, dict(fresh, LC_ALL="zh_CN.UTF-8"), cols=80, rows=24)
    try:
        again.wait_for(lambda s: "问点什么" in s.full_text() and "mock-qwen4" in s.full_text())
        assert "配置模型服务" not in again.screen.full_text()
    finally:
        again.close_and_assert_clean()

    # An environment key alone is not a configured provider. Retain it only in memory.
    key_dir = ws.parent / "key-only"
    key_env = dict(fresh, ZBIT_CONFIG_DIR=str(key_dir), OPENAI_API_KEY="demo-env-key")
    key_only = PtySession(ws, key_env, cols=40, rows=12)
    try:
        key_only.wait_for(lambda s: "Set up a provider" in s.full_text() and "Enter Next" in s.full_text())
        key_only.write(b"\r" + url.encode() + b"\r")
        key_only.wait_for(lambda s: "Environment key" in s.full_text() and "Enter Test" in s.full_text())
        key_only.write(b"\r")
        # At 40 columns the model name is ellipsized, so verify its ID in config.
        key_only.wait_for(lambda s: "Provider ready" in s.full_text())
        assert run_cli(["config", "get", "model"], ws, key_env).strip() == "mock-qwen4"
        assert mock.used_env_key
        assert not (key_dir / "credentials.json").exists()
        assert "demo-env-key" not in (key_dir / "config.json").read_text()
    finally:
        key_only.close_and_assert_clean()


def check_connection_dialog(ws: Path, env: dict[str, str], port: int, mock: MockOpenAIState) -> None:
    cfg = ws.parent / "connect"
    fresh = dict(env, ZBIT_CONFIG_DIR=str(cfg), LC_ALL="en_US.UTF-8")
    fresh.pop("ZBIT_FOCUS", None)
    root = f"http://127.0.0.1:{port}/".encode()
    p = PtySession(ws, fresh, cols=80, rows=24)

    def see(text: str) -> None:
        p.wait_for(lambda s: text in s.full_text(), timeout=4, desc=text)

    def untouched() -> None:
        assert not run_cli(["config", "get", "provider.base_url"], ws, fresh).strip()
        assert not (cfg / "credentials.json").exists()
        assert mock.chat_requests == 0

    try:
        see("Esc Skip")
        p.write(b"\x1b[B\r")
        see("https://api.deepseek.com/v1")
        p.write(b"\r")
        see("Enter a valid API key")
        p.write(b"\x1b")
        see("Esc Skip")
        p.write(b"\x1b")
        see("/provider to connect")
        p.write(b"/provider\r")
        see("Esc Skip")
        untouched()
        # A bound, non-listening socket may silently drop connections on macOS.
        # Have the local fixture close the connection before the response instead.
        offline = root + b"offline"
        p.write(b"\r" + offline + b"\rtest-offline\r")
        see("Cannot connect")
        assert offline.decode() in p.screen.full_text()
        untouched()
        p.write(b"\t\x15")
        see("Enter Next")
        assert "********" not in p.screen.full_text()
        # Insert the missing letter with the caret, then exercise 401 and retry.
        p.write(root + b"lockd\x1b[De\rwrong-key\r")
        see("Access denied")
        assert "qwen-35b" not in p.screen.full_text()
        assert "*********" in p.screen.full_text()
        untouched()
        p.write(b"\r")
        p.drain(.25)
        see("Access denied")
        p.write(b"\t\x15demo-valid\r")
        see("Choose a model")
        assert "1/2" in p.screen.full_text()
        untouched()
        p.write(b"\x1b[B")
        see("2/2")
        p.write(b"absent\r")
        see("No matching models")
        p.write(b"\x15LOCAL")
        see("1/1")
        untouched()
        p.write(b"\r")
        see("Provider ready")
        see("local/second")
        assert b"wrong-key" not in p.screen.raw_bytes and b"demo-valid" not in p.screen.raw_bytes
        assert run_cli(["config", "get", "model"], ws, fresh).strip() == "local/second"
        assert mock.chat_requests == 0
        # An unsuccessful edit cannot replace a working connection.
        p.write(b"/provider\r")
        see("Settings / Providers")
        p.write(b"\r")
        see("Edit connection")
        p.write(b"\r\x15" + root + b"broken\r\r")
        see("Cannot read models")
        assert run_cli(["config", "get", "provider.base_url"], ws, fresh).strip() == root.decode() + "locked"
        p.write(b"\t\x15" + root + b"noauth\r\r")
        see("Saved · /model")
        assert run_cli(["config", "get", "model"], ws, fresh).strip() == "no-key-model"
    finally:
        p.close_and_assert_clean()

    # The new credential-free endpoint must remain credential-free after restart.
    again = PtySession(ws, fresh, cols=80, rows=24)
    try:
        again.wait_for(lambda s: "no-key-model" in s.full_text())
        assert "demo-valid" not in (cfg / "credentials.json").read_text()
    finally:
        again.close_and_assert_clean()

    for route in ("missing", "empty"):
        manual = dict(fresh, ZBIT_CONFIG_DIR=str(ws.parent / route))
        p = PtySession(ws, manual, cols=60, rows=16)
        try:
            see("Esc Skip")
            p.write(b"\r" + root + route.encode() + b"\r\r")
            see("Enter a model ID")
            assert not run_cli(["config", "get", "provider.base_url"], ws, manual).strip()
            p.write(b"local/manual\r")
            see("Not verified")
            assert run_cli(["config", "get", "model"], ws, manual).strip() == "local/manual"
            assert mock.chat_requests == 0
        finally:
            p.close_and_assert_clean()


def check_model_picker(ws: Path, env: dict[str, str], port: int, mock: MockOpenAIState) -> None:
    cfg = ws.parent / "model-picker"
    cfg.mkdir()
    fresh = dict(env, ZBIT_CONFIG_DIR=str(cfg), LC_ALL="en_US.UTF-8", ZBIT_FOCUS="1")
    providers = {name: {"base_url": f"http://127.0.0.1:{port}/{name}"} for name in ("one", "two")}
    config = cfg / "config.json"
    config.write_text(json.dumps({"provider": "one", "model": "shared", "providers": providers}))
    credentials = cfg / "credentials.json"
    credentials.write_text(json.dumps({"providers": {n: {"api_key": f"demo-{n}"} for n in providers}}))
    credentials.chmod(0o600)
    down = b"\x1b[B"

    def see(label: str) -> None:
        p.wait_for(lambda s: label in s.full_text(), timeout=4, desc=label)

    p = PtySession(ws, fresh, cols=110, rows=32)
    try:
        see("shared")
        assert "Reasoning " not in p.screen.full_text()
        p.write(b"/model\r")
        see("two/nested")
        p.write(b"shared")
        p.wait_for(lambda s: s.full_text().count("shared") == 3, desc="two providers with the same ID")
        p.write(down + b"*")
        see("★")
        assert json.loads((cfg / "model-picker.json").read_text())["favorites"] == ["two/shared"]
        before = config.read_bytes(), credentials.read_bytes()
        mock.reject_second = True
        p.write(b"\r")
        see("Model unchanged")
        assert (config.read_bytes(), credentials.read_bytes()) == before
        mock.reject_second = False
        p.write(b"\r")
        p.wait_for(lambda s: "two/shared" in s.row_text(19) and "╭" not in s.full_text(), desc="active model on home")
        assert json.loads(config.read_text())["provider"] == "two"
        assert json.loads((cfg / "model-picker.json").read_text())["recent"] == ["two/shared"]
        # Left/right on the model row uses the full discovered list, including
        # providers sharing a model ID. Failed checks must keep the old pair.
        p.write(b"\x10")
        see("▸ Model")
        p.write(b"\x1b[D")
        p.wait_for(lambda s: "one/shared" in s.row_text(11), desc="previous provider/model")
        assert json.loads(config.read_text())["provider"] == "one"
        before = config.read_bytes(), credentials.read_bytes()
        mock.reject_second = True
        p.write(b"\x1b[C")
        see("Model unchanged")
        assert "one/shared" in p.screen.row_text(11)
        assert (config.read_bytes(), credentials.read_bytes()) == before
        mock.reject_second = False
        p.write(b"\x1b[C")
        p.wait_for(lambda s: "two/shared" in s.row_text(11), desc="verified quick switch")
        assert json.loads(config.read_text())["provider"] == "two"
        p.write(b"\x1b")
        p.wait_for(lambda s: "two/shared" in s.row_text(19) and "╭" not in s.full_text())
        p.write(b"check routing\r")
        see("ROUTE_OK")
        assert mock.pair_requests == [("two", "shared", True)]
    finally:
        mock.reject_second = False
        p.close_and_assert_clean()

    p = PtySession(ws, fresh, cols=100, rows=28)
    try:
        see("two/shared")
        p.write(b"\x10\r")
        see("★")
        p.write(b"\x06")
        p.wait_for(lambda s: "one/nested" in s.full_text() and "two/nested" not in s.full_text(), desc="filter by provider")
        p.write(b"nested\r")
        see("one/one/nested")
        p.write(b"\x1b")
        see("· one/one/nested")
        p.write(b"/provider\r")
        see("+ Add provider")
        p.write(down + b"\r" + down * 3 + b"\r")
        see("Provider updated")
        saved = json.loads(config.read_text())
        assert saved["provider"] == "one" and saved["providers"]["two"]["enabled"] is False
        assert "demo-" not in config.read_text() and "demo-" not in p.screen.full_text()
        p.write(b"\x1b")
        p.drain(.1)
        p.write(b"\x01\x0b")
        p.drain(.1)
    finally:
        p.close_and_assert_clean()

    p = PtySession(ws, fresh, cols=80, rows=24)
    try:
        see("· one/one/nested")
        p.write(b"/model\r")
        see("one/nested")
        assert "two/nested" not in p.screen.full_text() and "★" not in p.screen.full_text()
    finally:
        p.close_and_assert_clean()


def check_focus_content(root: Path, env: dict[str, str], port: int, mock: MockOpenAIState) -> None:
    """Real default-layout operations, comparing both screen cells and HTTP content."""
    ws = root / "focus"
    assets = ws / "assets"
    cfg = root / "focus-config"
    assets.mkdir(parents=True)
    cfg.mkdir()
    local = dict(env, ZBIT_CONFIG_DIR=str(cfg), HOME=str(ws))
    local.pop("ZBIT_FOCUS", None)
    (cfg / "config.json").write_text(json.dumps({
        "provider": "fixture", "model": "fixture-vision",
        "providers": {"fixture": {"base_url": f"http://127.0.0.1:{port}/focus"}},
        "tui": {"theme": "dark"},
    }))
    # A portable PNG fixture crossing multiple base64 chunks.
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    pixels = b"".join(b"\0" + bytes([i, 50, 100]) * 64 for i in range(64))
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 64, 64, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(pixels, 0)) + chunk(b"IEND", b""))
    (assets / "chart.png").write_bytes(png)
    (assets / "other image.png").write_bytes(png)
    (assets / "bad.png").write_bytes(png[:-7])
    (ws / ".gitignore").write_text("*.private\nassets/hidden*.png\n!keep.private\n")
    (ws / ".zbit").mkdir()
    (ws / ".zbit" / "config.json").write_text(json.dumps({"files": {"exclude": ["assets/never*.txt"]}}))
    (ws / "blocked.private").write_text("DO_NOT_FORWARD")
    (ws / "keep.private").write_text("PUBLIC_FILE")
    (assets / "hidden.png").write_bytes(png)
    (assets / "never send.txt").write_text("DO_NOT_FORWARD")
    (assets / "large.png").write_bytes(b"0" * (4 * 1024 * 1024 + 1))
    (assets / "report").write_text("WRONG_PREFIX")
    (assets / "report daily.md").write_text("RIGHT_CONTENT")
    (assets / '数据 "说明".md').write_text("RIGHT_CJK")
    (assets / "escape").symlink_to(root, target_is_directory=True)
    (root / "secret.png").write_bytes(png)
    # Never access the developer's clipboard, even when DISPLAY is set.
    reader = root / "wl-paste"
    reader.write_text("#!/bin/sh\ncat assets/chart.png\n")
    reader.chmod(0o700)
    local["PATH"] = str(root) + os.pathsep + local["PATH"]
    for name in ("DISPLAY", "WAYLAND_DISPLAY"):
        local.pop(name, None)
    esc, clear = b"\x1b", b"\x01\x0b"
    session = PtySession(ws, local, 120, 32)

    def wait(label: str) -> str:
        session.wait_for(lambda screen: label in screen.full_text(), timeout=6, desc=label)
        session.drain(.06)
        return session.screen.full_text()

    def send(data: bytes) -> list:
        n = len(mock.focus_requests) + 1
        session.write(data + b"\r")
        wait(f"END_{n}")
        assert len(mock.focus_requests) == n
        return [m["content"] for m in mock.focus_requests[-1] if m["role"] == "user"]

    def snapshot(name: str) -> str:
        screen = session.screen.full_text()
        # Optional CI artifacts contain only the isolated fixture's visible cells.
        directory = os.environ.get("ZBIT_PTY_SNAPSHOTS")
        if directory:
            target = Path(directory)
            target.mkdir(parents=True, exist_ok=True)
            (target / (name + ".txt")).write_text(screen.replace(str(root), "<fixture>"))
        return screen

    def images(messages: list) -> list[bytes]:
        data = []
        for content in messages:
            if isinstance(content, list):
                for part in content:
                    if part["type"] == "image_url":
                        prefix, payload = part["image_url"]["url"].split(",", 1)
                        assert prefix == "data:image/png;base64"
                        data.append(base64.b64decode(payload, validate=True))
        return data

    try:
        wait("问点什么")
        session.write(b"stable")
        wait("stable")
        before = snapshot("home")
        assert "询问 · fixture-vision" in session.screen.row_text(19)
        for row in (16, 18):
            assert session.screen.row_text(row).strip() == "─" * 76
        session.write(b"\x10")
        wait("设置")
        session.wait_for(lambda s: "▸ 模型" in s.row_text(11), desc="active settings row")
        def check_settings_geometry():
            # The transcript beside the overlay can contain double-width glyphs.
            # Inspect terminal cells, not indices in the resulting Unicode string.
            grid = session.screen.grid
            assert "".join(grid[9][23:27]) == "设置"
            assert "".join(grid[11][21:27]) == "▸ 模型"
            assert grid[8][19:101] == grid[23][19:101] == [" "] * 82

        check_settings_geometry()
        snapshot("settings")
        session.write(esc)
        session.wait_for(lambda screen: screen.full_text() == before, desc="exact home restoration")
        session.write(clear + b"/status\r")
        wait("每次询问")
        snapshot("status")
        session.write(esc)
        wait("问点什么")
        assert "/status" not in session.screen.full_text()
        # Keyword and shortcut searches are local, even when the query contains spaces.
        requests_before = len(mock.focus_requests)
        for query in ("/Ctrl+P 6", "/宽度"):
            session.write(query.encode() + b"\r")
            wait("▸ 时间线宽度")
            if query == "/宽度":
                snapshot("timeline-width")
            session.write(b"\x1b[C")
            wait("宽屏")
            session.write(esc)
            wait("── 命令")
            session.write(esc)
            wait("问点什么")
        session.write(b"/Ctrl+P 9\r")
        wait("作为文本发送")
        snapshot("local-command-guard")
        session.write(esc)
        wait("问点什么")
        assert "作为文本发送" not in session.screen.full_text()
        assert len(mock.focus_requests) == requests_before
        session.write(b"/timeline \r")
        wait("时间线宽度")
        assert "适中" in session.screen.full_text()
        session.write(esc)
        wait("问点什么")
        # Excluded names must not appear even before the query is narrowed.
        session.write(b"@")
        all_refs = wait("@keep.private")
        for name in ("blocked.private", ".gitignore", "assets/never send.txt", "assets/hidden.png"):
            assert name not in all_refs
        assert "▸ @" not in all_refs
        session.write(b"daily")
        wait("@assets/report daily.md")
        assert "▸ @assets/report daily.md" not in session.screen.full_text()
        session.write(b"\r")
        wait('@"assets/report daily.md"')
        assert not mock.focus_requests
        session.write(b"\x13")
        wait("已暂存")
        session.write(b"\x13")
        wait('@"assets/report daily.md"')
        users = send('@"assets/数据 \\"说明\\".md"'.encode())
        assert "RIGHT_CONTENT" in str(users) and "RIGHT_CJK" in str(users) and "WRONG_PREFIX" not in str(users)
        md = snapshot("markdown")
        assert "▧ Chart [Alt+I]" in md and "│         42 │" in md and "A|B" in md
        lines = md.splitlines()
        indent = lambda needle: next(row.index(needle) for row in lines if needle in row)
        assert indent("• inner") - indent("1. Outer") == 3
        session.write(b"\x10")
        wait("▸ 模型")
        check_settings_geometry()
        snapshot("chat-settings")
        session.write(esc)
        session.wait_for(lambda s: s.full_text() == md, desc="exact chat restoration")
        session.write(b"\x02")
        wait("累计用量")
        for width in (119, 90, 89, 42, 120):
            session.screen = VirtualScreen(width, 32)
            fcntl.ioctl(session.master, termios.TIOCSWINSZ, struct.pack("HHHH", 32, width, 0, 0))
            wait("END_1")
            view = snapshot(f"resize-{width}")
            assert ("累计用量" in view) == (width >= 120) and "侧栏已展开" not in view
            assert "Ctrl+P" not in session.screen.row_text(0)
            assert "Ctrl+O" not in view and "第 1 轮" not in view
            info_row = 30 if width < 90 else 31
            assert "询问 · fixture-vision" in session.screen.row_text(info_row)
            if width == 42:
                assert "@ 文件" in view and "/ 命令" in view
                # Real input, a transient notice, overlays and Esc must all
                # preserve the editor rules, model row and telemetry columns.
                identity = session.screen.row_text(30)
                speed_col = session.screen.grid[31].index("»")
                for keys, label in ((b"draft", "draft"), (b"\x13", "已暂存"), (b"\x10", "▸ 模型"),
                                    (b"\x1b[B" * 4, "Enter 预览"), (b"\x1b[B", "Enter 布局"),
                                    (b"\r", "时间线宽度"), (esc, "Enter 布局"),
                                    (esc, "END_1"), (b"/", "── 命令"), (esc, "END_1"),
                                    (clear + b"@chart", "@assets/chart.png"), (esc, "END_1")):
                    session.write(keys)
                    wait(label)
                    assert session.screen.row_text(30) == identity
                    assert session.screen.grid[31].index("»") == speed_col
                    assert session.screen.row_text(27) == session.screen.row_text(29) == "─" * width
                session.write(clear)
                session.drain(.1)
                # At 60x18 the left padding overlaps a wide permission label.
                # Check physical cells for either half of a stale glyph.
                session.screen = VirtualScreen(60, 18)
                fcntl.ioctl(session.master, termios.TIOCSWINSZ, struct.pack("HHHH", 18, 60, 0, 0))
                wait("询问 · fixture-vision")
                session.write(b"\x10")
                wait("设置")
                assert session.screen.grid[16] == [" "] * 60
                assert session.screen.grid[2][6] == "设"
                session.write(esc)
                wait("询问 · fixture-vision")
        session.write(b"\x02")
        session.drain(.1)

        for separator in (b"\n", b"\r\n", b"\r"):
            rows = [f"row-{i}" for i in range(13)]
            text = separator.join(s.encode() for s in rows)
            session.write(b"\x1b[200~" + text[:6])
            session.drain(.04)  # split the CR/LF pair across PTY reads
            session.write(text[6:] + b"\x1b[201~")
            wait("+13 行")
            assert send(b"")[-1] == "\n".join(rows)

        session.write(b"@chart")
        wait("@assets/chart.png")
        session.write(b"\r")
        wait("Alt+I 预览")
        draft = snapshot("image")
        if sys.platform.startswith("linux") and shutil.which("ffmpeg"):
            session.write(esc + b"i")
            wait("图片预览")
            snapshot("image-preview")
            session.write(esc)
            session.wait_for(lambda s: s.full_text() == draft, desc="image preview restoration")
        session.write(b"\x7f")
        session.wait_for(lambda s: "❯ @assets" not in s.full_text())
        assert images(send(b"removed")) == []
        for ref in ("@blocked.private", '@"assets/never send.txt"', "@assets/hidden.png"):
            count = len(mock.focus_requests)
            session.write((ref + " test\r").encode())
            session.wait_for(lambda s: ref in s.full_text() and "文件已被排除" in s.full_text(), desc="refuse excluded reference")
            session.drain(.15)
            assert len(mock.focus_requests) == count
        for name, reason in [("bad.png", "已损坏"), ("large.png", "单张图片上限"),
                             ("escape/secret.png", "无法读取图片")]:
            count = len(mock.focus_requests)
            session.write(f"@assets/{name} test\r".encode())
            wait(reason)
            assert len(mock.focus_requests) == count
            session.write(b"\x12")
            wait(f"❯ @assets/{name}")
            session.write(clear)
            session.drain(.06)
        session.write(b"\x16")
        wait("❯ @paste-")
        assert images(send(b"clipboard")) == [png]
        session.write(b"\x1b[200~assets/other image.png\x1b[201~")
        wait('❯ @"assets/other image.png"')
        assert images(send(b"plus @assets/chart.png inspect")) == [png, png, png]
        (assets / "chart.png").unlink()
        (assets / "other image.png").unlink()
        # Image replay uses private blobs, including across --continue.
        assert images(send(b"after delete")) == [png, png, png]
        session.close_and_assert_clean()
        session = PtySession(ws, local, 120, 32, extra_args=["--continue"])
        wait("after delete")
        assert images(send(b"resumed")) == [png, png, png]
        session.close_and_assert_clean()

        session = PtySession(ws, local, 120, 32)
        wait("fixture-vision")
        session.write(b"paced-burst\r")
        wait(BURST_REPLY)
        # Replay complete synchronized frames independently of PTY read sizes.
        # Catch a one-shot dump on done, disappearing text or a jump on commit.
        replay = VirtualScreen(120, 32)
        prefixes = []
        row = None
        for frame in session.screen.raw_bytes.split(b"\x1b[?2026l")[:-1]:
            replay.feed(frame + b"\x1b[?2026l", lambda _: None)
            if row is None:
                row = next((i for i in range(32) if replay.row_text(i).strip().startswith("ABC")), None)
            if row is not None:
                text = replay.row_text(row).strip()
                assert text and BURST_REPLY.startswith(text) and (not prefixes or text.startswith(prefixes[-1]))
                if not prefixes or text != prefixes[-1]:
                    prefixes.append(text)
        assert len(prefixes) >= 3 and prefixes[-1] == BURST_REPLY, prefixes
        session.close_and_assert_clean()

        settings = json.loads((cfg / "config.json").read_text())
        settings["model"] = "fixture-text"
        (cfg / "config.json").write_text(json.dumps(settings))
        (assets / "chart.png").write_bytes(png)
        session = PtySession(ws, local, 120, 32)
        wait("fixture-text")
        count = len(mock.focus_requests)
        session.write(b"@assets/chart.png check\r")
        wait("不支持图片")
        assert len(mock.focus_requests) == count
        session.close_and_assert_clean()
    finally:
        if session.proc.poll() is None:
            session.proc.kill()
            session.proc.wait(timeout=5)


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

        env = {k: v for k, v in os.environ.items() if not k.startswith(("ZBIT_", "OPENAI_"))}
        env["LC_ALL"] = "zh_CN.UTF-8"
        env["HOME"] = str(home_dir)
        env["ZBIT_CONFIG_DIR"] = str(cfg_dir)
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env.pop("NO_COLOR", None)
        # Preserve the original layout's geometry checks alongside the default dock below.
        env["ZBIT_FOCUS"] = "0"

        check_first_launch(ws_dir, env, port, mock_state)
        check_connection_dialog(ws_dir, env, port, mock_state)
        check_model_picker(ws_dir, env, port, mock_state)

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

        # Exercise the production default (no layout override) on all Web reference sizes.
        workbench_env = env.copy()
        workbench_env.pop("ZBIT_FOCUS")
        next_option = b"\x1b[C"
        previous_option = b"\x1b[D"
        for cols, rows in [(80, 24), (120, 32), (152, 36)]:
            dock = PtySession(ws_dir, workbench_env, cols=cols, rows=rows)
            try:
                entry_row = rows // 2 + 1
                entry_col = (cols - 76) // 2 + 2
                dock.wait_for(lambda s: "问点什么" in s.row_text(entry_row) and "mock-qwen4" in s.row_text(entry_row+2),
                              timeout=8, desc="default composer")
                assert "MODEL & CONTEXT" not in dock.screen.full_text()
                assert "Ctrl+P" in dock.screen.row_text(entry_row+4)
                assert "»" not in dock.screen.full_text()
                assert dock.screen.row_text(entry_row).index("❯") == dock.screen.row_text(entry_row - 1).index("─") == entry_col - 2
                # Both completion lists grow above the centered card. Its model, path
                # and editable line stay in their original cells even for a single result.
                def home_query(screen, query):
                    return (screen.row_text(entry_row).startswith(" " * (entry_col - 2) + "❯ " + query)
                            and "mock-qwen4" in screen.row_text(entry_row + 2)
                            and "Ctrl+P" in screen.row_text(entry_row + 4))

                if cols == 120:
                    # A burst can truncate the terminal before the last resize arrives.
                    # The final frame must stand alone, even with no subsequent input.
                    dock.write("中文abc".encode())
                    dock.wait_for(lambda s: home_query(s, "中文abc"), desc="draft before resize")
                    for width, height in ((92, 26), (cols, rows)):
                        # Keep the terminal's byte history (including startup OSC replies).
                        history = dock.screen.raw_bytes
                        start = len(history)
                        dock.screen = VirtualScreen(width, height)
                        dock.screen.raw_bytes = history
                        for w, h in [(40, 12), (152, 40), (63, 20)] * 6 + [(width, height)]:
                            fcntl.ioctl(dock.master, termios.TIOCSWINSZ, struct.pack("HHHH", h, w, w * 8, h * 20))
                        row, col = height // 2 + 1, (width - 76) // 2
                        dock.wait_for(lambda s: s.row_text(row).startswith(" " * col + "❯ 中文abc")
                                      and "mock-qwen4" in s.row_text(row + 2), desc="last resize settles")
                        dock.drain(.08)
                        raw = dock.screen.raw_bytes[start:]
                        assert raw.count(b"\x1b[?2026h") == raw.count(b"\x1b[?2026l") > 0
                        assert b"\x1b[J" not in raw
                        assert dock.screen.row_text(row - 1).strip() == "─" * 76
                    assert home_query(dock.screen, "中文abc")
                    dock.write(b"\x01\x0b")
                    dock.wait_for(lambda s: "问点什么" in s.row_text(entry_row), desc="clear resized draft")

                dock.write(b"/")
                dock.wait_for(lambda s: home_query(s, "/") and "命令" in s.row_text(entry_row-12), timeout=4, desc="command search")
                first_page = ("config", "context", "help", "jobs", "mcp", "model", "new", "permissions", "provider")
                for i, name in enumerate(first_page):
                    assert ("/" + name) in dock.screen.row_text(entry_row - 11 + i), dock.screen.full_text()
                assert "输入命令" not in dock.screen.full_text()
                dock.write(b"\x1b[A")
                dock.wait_for(lambda s: "/timeline" in s.row_text(entry_row - 3) and "▸ /" not in s.full_text(), timeout=4, desc="wrap to last command")
                dock.write(b"\x1b[B")
                dock.wait_for(lambda s: "/config" in s.row_text(entry_row - 11) and "▸ /" not in s.full_text(), timeout=4, desc="wrap to first command")
                dock.write("缓存".encode())
                dock.wait_for(lambda s: "1/1" in s.row_text(entry_row-4) and home_query(s, "/缓存") and "/context" in s.row_text(entry_row-3),
                              timeout=4, desc="search by purpose")
                dock.write(b"\r")
                dock.wait_for(lambda s: "用量与速度" in s.full_text(), timeout=4, desc="open usage")
                dock.write(b"\x1b")
                dock.wait_for(lambda s: home_query(s, "/缓存"), timeout=4, desc="restore search")
                dock.write(b"\x1b")
                dock.wait_for(lambda s: "问点什么" in s.row_text(entry_row), timeout=4, desc="close search")
                dock.write(b"@demo")
                # A skill and its source file can both match after file discovery.
                dock.wait_for(lambda s: home_query(s, "@demo") and any(
                    "引用" in s.row_text(entry_row-n) and "@demo-skill" in s.row_text(entry_row-n+1)
                    for n in (4, 5)), timeout=4, desc="reference in same dock")
                dock.write(b"\r")
                dock.wait_for(lambda s: "@demo-skill" in s.row_text(entry_row),timeout=4,desc="insert reference")
                dock.write(b"\x01\x0b/theme\r")
                dock.wait_for(lambda s: "设置 / 主题" in s.full_text(), timeout=4, desc="direct theme picker")
                assert "深色" in dock.screen.full_text() and "dark" not in dock.screen.full_text()
                dock.write(b"\x1b")
                dock.wait_for(lambda s: "问点什么" in s.row_text(entry_row), timeout=4, desc="close theme search")
                dock.write(b"/theme ")
                dock.wait_for(lambda s: home_query(s, "/theme ") and "fn retry" in s.full_text()
                              and "Enter 应用" in s.full_text(), timeout=4, desc="anchored theme preview")
                dock.write(b"\x01\x0b")
                dock.wait_for(lambda s: "问点什么" in s.row_text(entry_row), timeout=4, desc="clear theme")
                # SGR mouse positions are one-based. Click after two wide characters.
                mouse_x, mouse_y = entry_col + 5, entry_row + 1
                dock.write("中文abc".encode())
                dock.wait_for(lambda s: "中文abc" in s.row_text(entry_row), timeout=4, desc="wide draft")
                dock.write(f"\x1b[<35;{mouse_x};{mouse_y}M".encode())
                dock.wait_for(lambda s: b"\x1b]22;text" in s.raw_bytes, timeout=4, desc="input I-beam")
                dock.write(f"\x1b[<0;{mouse_x};{mouse_y}M\x1b[<0;{mouse_x};{mouse_y}m!".encode())
                dock.wait_for(lambda s: "中文!abc" in s.row_text(entry_row), timeout=4, desc="mouse insertion point")
                dock.write(b"\x01\x0bkeep-draft\x13")
                dock.wait_for(lambda s: "Ctrl+S" in s.row_text(entry_row+4) and "keep-draft" not in s.row_text(entry_row),
                              timeout=4, desc="stash")
                dock.write(b"\x13")
                dock.wait_for(lambda s: "keep-draft" in s.row_text(entry_row),timeout=4,desc="restore draft")
                dock.write(b"\x01\x0b\x10")
                top = (rows - 16) // 2
                left = (cols - min(cols - 4, 82)) // 2
                def anchored(s):
                    right = left + min(cols - 4, 82)
                    title = "".join(s.grid[top + 1][left + 4:right])
                    return (title.startswith(("设置", "Settings"))
                            and all(s.grid[y][left:right] == [" "] * (right-left) for y in (top, top + 15)))
                dock.wait_for(lambda s: anchored(s) and "设置" in s.row_text(top + 1), timeout=4, desc="centered settings")
                assert not any(t in dock.screen.full_text() for t in ("1 config", "base_url", "API 密钥", "5 帮助"))
                assert all(t in dock.screen.full_text() for t in ("思考强度", "主题", "时间线", "上下文压缩", "外观与动效"))
                dock.write(b"\x1b[B" * 3 + next_option)
                dock.wait_for(lambda s: "▸ 上下文压缩" in s.row_text(top+6) and "手动" in s.row_text(top+6)
                              and "已保存" in s.full_text(), desc="manual compaction")
                dock.write(b"\r")
                dock.wait_for(lambda s: "/compact" in s.full_text() and "手动" in s.full_text(),desc="manual hint")
                dock.write(b"\x1b")
                dock.wait_for(lambda s: "▸ 上下文压缩" in s.full_text(), desc="return to compaction")
                dock.write(previous_option)
                dock.wait_for(lambda s: "自动" in s.row_text(top+6) and "已保存" in s.full_text(), desc="automatic compaction")
                page_x, page_y = left + 6, top + 6
                dock.write(f"\x1b[<0;{page_x};{page_y}M\x1b[<0;{page_x};{page_y}m".encode())
                dock.wait_for(lambda s: anchored(s) and "+ 添加服务商" in s.full_text(),timeout=4,desc="click provider")
                assert "test-key" not in dock.screen.full_text()
                dock.write(b"\x1b")
                dock.wait_for(lambda s: anchored(s) and "▸ 模型服务" in s.full_text(),timeout=4,desc="return to provider")
                dock.write(b"\x1b[A" * 3)
                dock.wait_for(lambda s: anchored(s) and "▸ 自动追踪" in s.full_text(), timeout=4, desc="wrap to permissions")
                assert "命令沙箱" in dock.screen.full_text() and "操作审批" in dock.screen.full_text()
                # Each safety row switches in place and persists both directions.
                for label, before, after, path, value, restored in (
                    ("自动追踪", "关闭", "开启", ("trace", "auto_enabled"), True, False),
                    ("MCP 客户端", "关闭", "开启", ("mcp", "enabled"), True, False),
                    ("命令沙箱", "自动", "严格", ("sandbox", "enforcement"), "strict", "auto"),
                    ("操作审批", "每次询问", "自动", ("permission_mode",), "auto", "ask"),
                ):
                    if label != "自动追踪":
                        dock.write(b"\x1b[A")
                    dock.wait_for(lambda s: "▸ " + label in s.full_text(), desc=label)
                    row = next(i for i in range(rows) if "▸ " + label in dock.screen.row_text(i))
                    for key, expected, persisted in ((next_option, after, value), (previous_option, before, restored)):
                        dock.write(key)
                        dock.wait_for(lambda s: anchored(s) and "已保存" in s.full_text()
                                      and all(part in s.row_text(row) for part in ("▸ " + label, "‹  ›", expected)),
                                      desc="inline change " + label + " " + expected)
                        saved = json.loads((cfg_dir / "config.json").read_text())
                        for part in path:
                            saved = saved[part]
                        assert saved == persisted, (path, saved, persisted)
                dock.write(b"\x1b[B\r")
                dock.wait_for(lambda s: "无法隔离时拒绝执行" in s.full_text(), desc="sandbox explanations")
                dock.write(b"\x1b")
                dock.wait_for(lambda s: "▸ 命令沙箱" in s.full_text(),desc="cancel sandbox options")
                dock.write(b"\x1b[B")
                dock.write(b"\x1b[A" * 6)
                dock.wait_for(lambda s: anchored(s) and "▸ 生成时发送" in s.full_text(), timeout=4, desc="behavior on same page")
                dock.write(b"a")
                dock.wait_for(lambda s: "平滑输出" in s.full_text() and "▸ 主题" in s.full_text(),
                              timeout=4, desc="appearance group")
                assert "明暗模式" not in dock.screen.full_text()
                # Theme, preview, cancellation and the caret all follow one palette.
                def selected_theme(s, value):
                    return (anchored(s) and "▸ 主题" in s.row_text(top + 8)
                            and "‹  ›" in s.row_text(top + 8) and value in s.row_text(top + 8)
                            and "平滑输出" in s.full_text() and "←→ 切换" in s.row_text(top + 14))
                assert selected_theme(dock.screen, "深色")
                hint_col = dock.screen.row_text(top + 14).index("←→ 切换")
                arrow_x, arrow_y = left + min(cols - 4, 82) - 2, top + 9
                dark_cursor = b"\x1b]12;rgb:ecec/e8e8/e1e1\x1b\\"
                light_cursor = b"\x1b]12;rgb:1e1e/1b1b/1818\x1b\\"
                assert dark_cursor in dock.screen.raw_bytes
                original_cursor = b"\x1b]12;rgb:1212/3434/5656\x1b\\"
                dock.write(original_cursor)  # Terminal reply to the startup OSC 12 query.
                start = len(dock.screen.raw_bytes)
                dock.write(f"\x1b[<0;{arrow_x};{arrow_y}M\x1b[<0;{arrow_x};{arrow_y}m".encode())
                dock.wait_for(lambda s: selected_theme(s, "浅色") and "已保存" in s.full_text()
                              and light_cursor in s.raw_bytes[start:], timeout=4, desc="light palette and cursor")
                assert dock.screen.row_text(top + 14).index("←→ 切换") == hint_col
                start = len(dock.screen.raw_bytes)
                dock.write(previous_option)
                dock.wait_for(lambda s: selected_theme(s, "深色") and "已保存" in s.full_text()
                              and dark_cursor in s.raw_bytes[start:], timeout=4, desc="dark palette and cursor")
                start = len(dock.screen.raw_bytes)
                dock.write(b"\r\x1b[B")
                dock.wait_for(lambda s: "设置 / 主题" in s.full_text() and light_cursor in s.raw_bytes[start:],
                              timeout=4, desc="preview light cursor")
                start = len(dock.screen.raw_bytes)
                dock.write(b"\x1b")
                dock.wait_for(lambda s: selected_theme(s, "深色") and dark_cursor in s.raw_bytes[start:],
                              timeout=4, desc="cancel preview restores dark cursor")
                dock.write(b"\x1b[B" * 3 + next_option)
                dock.wait_for(lambda s: "关闭" in s.full_text() and "已保存" in s.full_text(),
                              timeout=4, desc="pacing off")
                dock.write(previous_option)
                dock.wait_for(lambda s: "开启" in s.full_text() and "已保存" in s.full_text(),
                              timeout=4, desc="pacing restored")
                dock.write(b"\x1b[B" + next_option)
                dock.wait_for(lambda s: any("代码块行号" in line and "关闭" in line for line in s.full_text().splitlines()) and "已保存" in s.full_text(),
                              timeout=4, desc="code line numbers off")
                dock.write(previous_option)
                dock.wait_for(lambda s: any("代码块行号" in line and "开启" in line for line in s.full_text().splitlines()) and "已保存" in s.full_text(),
                              timeout=4, desc="code line numbers restored")
                # Exercise all six DECSCUSR styles in the live sample, without closing settings.
                assert b"\x1b[5 q" in dock.screen.raw_bytes
                for keys, shape, label in [
                    (b"\x1b[B" + next_option, 1, "方块"), (next_option, 3, "下划线"),
                    (b"\x1b[B" + next_option, 4, "关闭"), (b"\x1b[A" + previous_option, 2, "方块"),
                    (previous_option, 6, "竖线"), (b"\x1b[B" + previous_option, 5, "开启"),
                ]:
                    start = len(dock.screen.raw_bytes)
                    dock.write(keys)
                    dock.wait_for(lambda s: f"\x1b[{shape} q".encode() in s.raw_bytes[start:]
                                  and any("zbit" in line and label in line for line in s.full_text().splitlines())
                                  and "已保存" in s.full_text(), timeout=4, desc=f"preview cursor style {shape}")
                # Switching the UI language is independent from the layout and model.
                dock.write(b"\x1b[B" + next_option)
                dock.wait_for(lambda s: anchored(s) and "Settings" in s.row_text(top + 1) and
                              "English" in s.full_text() and "Saved" in s.full_text(),
                              timeout=4, desc="live English settings")
                assert anchored(dock.screen) and "»" not in dock.screen.row_text(rows-1)
                assert "中文" not in dock.screen.full_text()
                dock.write(previous_option)
                dock.wait_for(lambda s: "界面语言" in s.full_text() and "简体中文" in s.full_text()
                              and "已保存" in s.full_text(), timeout=4, desc="live Chinese settings")
                dock.write(b"t")
                dock.wait_for(lambda s: "设置 / 时间线" in s.full_text() and "修复测试" in s.full_text(),
                              timeout=4, desc="timeline preview")
                assert "时间线宽度" in dock.screen.full_text()
                dock.write(b"\x1b[C" * 2)
                dock.wait_for(lambda s: "zig build test" in s.full_text() and "+ expect(n == 3)" in s.full_text(),
                              timeout=4, desc="expanded timeline preview")
                dock.write(b"\x1b")
                dock.wait_for(lambda s: "▸ 时间线" in s.full_text(),timeout=4,desc="return to config")
                dock.write(b"\x1b")
                dock.wait_for(lambda s: "问点什么" in s.row_text(entry_row),timeout=4,desc="return to input")
                dock.close_and_assert_clean()
                assert original_cursor in dock.screen.raw_bytes
                assert b"\x1b]112" not in dock.screen.raw_bytes.split(original_cursor)[-1]
            finally:
                if dock.proc.poll() is None:
                    dock.proc.kill()
                    dock.proc.wait(timeout=4)

        # Verify persistence across process boundaries, preserving Unicode input.
        run_cli(["config", "set", "tui.language", "en"], ws_dir, env)
        for language in ("en", "zh"):
            session = PtySession(ws_dir, workbench_env, cols=120, rows=32)
            try:
                label = "Ask  ·" if language == "en" else "询问 ·"
                session.wait_for(lambda s: label in s.row_text(19) and "mock-qwen4" in s.full_text(),
                                 timeout=8, desc="persisted UI language " + language)
                if language == "en":
                    session.write("保留这个 draft".encode())
                    session.wait_for(lambda s: "保留这个 draft" in s.row_text(17),timeout=4,desc="Unicode draft")
                    session.write(b"\x10a")
                    session.wait_for(lambda s: "Appearance and motion" in s.full_text(),timeout=4,desc="English panel")
                    session.write(b"\x1b[B" * 4 + next_option)
                    session.wait_for(lambda s: any("Code line numbers" in line and "Off" in line for line in s.full_text().splitlines())
                                     and "Saved" in s.full_text(), timeout=4, desc="save hidden line numbers")
                    session.write(b"\x1b[B" + previous_option)
                    session.wait_for(lambda s: "Underline" in s.full_text() and "Saved" in s.full_text(), timeout=4, desc="save underline")
                    session.write(b"\x1b[B" + next_option)
                    session.wait_for(lambda s: b"\x1b[4 q" in s.raw_bytes and "Saved" in s.full_text(), timeout=4, desc="save steady cursor")
                    session.write(b"\x1b[B" + next_option)
                    session.wait_for(lambda s: "简体中文" in s.full_text() and "已保存" in s.full_text(),timeout=4,desc="persist Chinese")
                    session.write(b"\x1b")
                    session.wait_for(lambda s: "保留这个 draft" in s.full_text() and "▸ 界面语言" not in s.full_text(),timeout=4,desc="restore draft")
                    session.write(b"\x01\x0b")
                    session.drain(.15)
                else:
                    session.write(b"\x10a" + b"\x1b[B" * 5)
                    session.wait_for(lambda s: "▸ 输入光标" in s.full_text() and any("代码块行号" in line and "关闭" in line for line in s.full_text().splitlines()),
                                     timeout=4, desc="line number preference after restart")
                    assert b"\x1b[4 q" in session.screen.raw_bytes and "下划线" in session.screen.full_text()
                    session.write(b"\x1b[B" + previous_option)
                    session.wait_for(lambda s: b"\x1b[3 q" in s.raw_bytes and "已保存" in s.full_text(), timeout=4, desc="restore blink")
                    session.write(b"\x1b[A" + next_option)
                    session.wait_for(lambda s: "竖线" in s.full_text() and "已保存" in s.full_text(), timeout=4, desc="restore beam")
                    session.write(b"\x1b[A" + previous_option)
                    session.wait_for(lambda s: any("代码块行号" in line and "开启" in line for line in s.full_text().splitlines())
                                     and "已保存" in s.full_text(), timeout=4, desc="restore visible line numbers")
                    session.write(b"\x1b")
                    session.drain(.18)
                session.close_and_assert_clean()
            finally:
                if session.proc.poll() is None:
                    session.proc.kill()
                    session.proc.wait(timeout=4)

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

            # Verify legacy semicolon SGR (;2;), zero colon SGR (:2:), Warm Obsidian dark canvas RGB, and blinking beam (DECSCUSR 5)
            assert b";2;" in pty_sess.screen.raw_bytes, "Expected semicolon 24-bit SGR (;2;)"
            assert b"48;2;20;19;18m" in pty_sess.screen.raw_bytes, "Expected Warm Obsidian dark canvas RGB background"
            assert b":2:" not in pty_sess.screen.raw_bytes, "Forbidden colon SGR (:2:) emitted"
            assert b"\x1b[5 q" in pty_sess.screen.raw_bytes, "Expected DECSCUSR 5 blinking beam"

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
            pty_sess.wait_for(lambda s: "▸ /compact" in s.full_text(), timeout=5.0, desc="classic slash popup")
            pty_sess.write(b"\x1b[A")
            pty_sess.wait_for(lambda s: "▸ /timeline" in s.full_text(), timeout=5.0, desc="classic slash wrap to /timeline")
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
                lambda s: "Themes" in s.full_text() and "const theme" in s.full_text()
                and "▸* ■■■ dark" in s.full_text(),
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

        check_focus_content(tmp_root, env, port, mock_state)
        check_subagent_e2e(tmp_root, env, port, mock_state)
        print("tui_pty_e2e.py OK: all PTY, SGR, Markdown, folding, sticky-header, and leak checks passed")
        return 0
    finally:
        server.shutdown()
        server.server_close()
        shutil.rmtree(tmp_root, ignore_errors=True)


def check_subagent_e2e(tmp_root: Path, base_env: dict[str, str], port: int, mock_state: MockOpenAIState) -> None:
    """10 end-to-end PTY checks for Wave 4 subagent tree, cards, /agents switcher, FIFO queue & worktree isolation."""
    sub_root = tmp_root / "subagent_pty"
    sub_home = sub_root / "home"
    sub_cfg = sub_root / "cfg"
    sub_ws = sub_root / "repo"
    sub_ws.mkdir(parents=True, exist_ok=True)
    sub_home.mkdir(parents=True, exist_ok=True)
    (sub_cfg / "agents").mkdir(parents=True, exist_ok=True)

    subprocess.run(["git", "init"], cwd=sub_ws, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    (sub_ws / "hello.txt").write_text("root_v1\n", encoding="utf-8")
    subprocess.run(["git", "add", "hello.txt"], cwd=sub_ws, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.run(
        ["git", "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-m", "init"],
        cwd=sub_ws,
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    (sub_cfg / "agents" / "wt_pty.md").write_text(
        "---\nname: wt_pty\ntools: read, bash\nisolation: worktree\npermission_mode: ask\n---\nIsolated worker.\n",
        encoding="utf-8",
    )

    s_env = dict(base_env)
    s_env["HOME"] = str(sub_home)
    s_env["ZBIT_CONFIG_DIR"] = str(sub_cfg)
    s_env["LC_ALL"] = "C.UTF-8"
    s_env["ZBIT_FOCUS"] = "0"
    s_env.pop("OPENAI_API_KEY", None)
    for var in ("DISPLAY", "WAYLAND_DISPLAY"):
        s_env.pop(var, None)

    run_cli(["config", "set", "provider.base_url", f"http://127.0.0.1:{port}/subagent"], sub_ws, s_env)
    run_cli(["config", "set", "provider.api_key", "demo-subagent-key"], sub_ws, s_env)
    run_cli(["config", "set", "model", "mock-subagent"], sub_ws, s_env)
    run_cli(["config", "set", "tui.theme", "dark"], sub_ws, s_env)
    run_cli(["config", "set", "tui.language", "en"], sub_ws, s_env)

    sess_a = PtySession(sub_ws, s_env, cols=128, rows=32, extra_args=["--permission-mode", "ask"])
    try:
        sess_a.wait_for(lambda s: "Message zbit" in s.full_text() or " > " in s.full_text(), timeout=8.0, desc="subagent PTY A boot")

        # 1 & 2: Background explore spawn -> AGENTS sidebar tree + collapsible subagent card live
        mock_state.subagent_release_bg.clear()
        sess_a.write(b"spawn bg explore\r")
        sess_a.wait_for(
            lambda s: "AGENTS" in s.full_text() and "root" in s.full_text() and "explore" in s.full_text() and "PTY_BG_INSPECT" in s.full_text(),
            timeout=8.0,
            desc="1-2: AGENTS sidebar tree + live subagent card render",
        )
        # Release background child -> 3: completion summary updates card cleanly without leaking child tool call into root
        mock_state.subagent_release_bg.set()
        sess_a.wait_for(
            lambda s: "CHILD_REPORT_OK" in s.full_text() and "BG_SPAWNED_OK" in s.full_text(),
            timeout=8.0,
            desc="3: subagent completion summary renders cleanly without leaking child tool into root",
        )
        assert "hello.txt" not in sess_a.screen.full_text(), f"Child tool target leaked to root:\n{sess_a.screen.full_text()}"

        # Toggle fold via mouse click on the subagent card row to expand detail row ("session sub_"), then collapse
        card_row = next(
            r for r in range(sess_a.screen.rows)
            if "CHILD_REPORT_OK" in sess_a.screen.row_text(r)
        )
        sess_a.write(f"\x1b[<0;5;{card_row + 1}M\x1b[<0;5;{card_row + 1}m".encode("ascii"))
        sess_a.wait_for(lambda s: "session sub_" in s.full_text(), timeout=5.0, desc="2b: click expands subagent card detail row")
        sess_a.write(f"\x1b[<0;5;{card_row + 1}M\x1b[<0;5;{card_row + 1}m".encode("ascii"))
        sess_a.wait_for(lambda s: "session sub_" not in s.full_text(), timeout=5.0, desc="2c: second click collapses subagent card detail row")

        # 4: /agents picker opens real session/children modal
        sess_a.write(b"/agents\r")
        sess_a.wait_for(
            lambda s: "Agents" in s.full_text() and "root" in s.full_text() and "explore" in s.full_text() and "sub_" in s.full_text(),
            timeout=5.0,
            desc="4: /agents picker modal lists root + child",
        )

        # 5: Enter inspects child transcript read-only via session/messages(session_id)
        sess_a.write(b"\r")
        sess_a.wait_for(
            lambda s: "READ-ONLY" in s.full_text() and "CHILD_REPORT_OK" in s.full_text() and "hello.txt" in s.full_text() and "BG_SPAWNED_OK" not in s.full_text(),
            timeout=8.0,
            desc="5: read-only child transcript hydrated and isolated from root",
        )

        # 6: Esc returns cleanly to root view without mutating root state
        sess_a.write(b"\x1b")
        sess_a.wait_for(
            lambda s: "READ-ONLY" not in s.full_text() and "BG_SPAWNED_OK" in s.full_text() and "hello.txt" not in s.full_text(),
            timeout=5.0,
            desc="6: Esc returns cleanly to root transcript",
        )

        # 7 & 10a: Single foreground worktree subagent runs bash in ask mode -> composite approval modal -> isolated dirty file
        sess_a.write(b"spawn single wt_pty\r")
        sess_a.wait_for(
            lambda s: "Approval Required" in s.full_text() and "[wt_pty] sub_" in s.full_text(),
            timeout=8.0,
            desc="7: child bash approval displays source Agent: [wt_pty] sub_...",
        )
        sess_a.write(b"y")
        sess_a.wait_for(lambda s: "ROOT_WT_SINGLE_DONE" in s.full_text(), timeout=10.0, desc="7b: single worktree child completes after y")
        assert not (sub_ws / "wt_marker.txt").exists(), "Worktree write leaked into parent repository cwd!"
        parent_st = subprocess.check_output(["git", "status", "--porcelain"], cwd=sub_ws, text=True).strip()
        assert parent_st == "", f"Expected clean parent repo status, got: {parent_st!r}"

        # 8: Dual concurrent foreground subagents raise concurrent bash approvals -> FIFO queue [1/2 queued] without overwrite
        sess_a.write(b"spawn dual concurrent\r")
        sess_a.wait_for(
            lambda s: "Approval Required" in s.full_text() and "[1/2 queued]" in s.full_text() and "[wt_pty] sub_" in s.full_text(),
            timeout=10.0,
            desc="8: concurrent subagent approvals queued FIFO ([1/2 queued])",
        )
        sess_a.write(b"y")
        sess_a.wait_for(
            lambda s: "Approval Required" in s.full_text() and "[1/2 queued]" not in s.full_text() and "[wt_pty] sub_" in s.full_text(),
            timeout=8.0,
            desc="8b: second queued approval promoted cleanly",
        )
        sess_a.write(b"y")
        sess_a.wait_for(lambda s: "ROOT_DUAL_DONE" in s.full_text(), timeout=10.0, desc="8c: both concurrent subagents finish cleanly")

        sess_a.close_and_assert_clean()
    finally:
        if sess_a.proc.poll() is None:
            sess_a.proc.kill()
            sess_a.proc.wait(timeout=5)
        mock_state.subagent_release_bg.set()

    # Check clean worktrees were auto-removed while dirty single worktree was preserved
    wt_entries = subprocess.check_output(["git", "worktree", "list", "--porcelain"], cwd=sub_ws, text=True)
    wt_paths = [line[len("worktree "):] for line in wt_entries.splitlines() if line.startswith("worktree ")]
    assert len(wt_paths) == 2, f"Expected parent + 1 preserved dirty worktree (clean dual worktrees removed), got: {wt_paths}"

    # 9 & 10b: Targeted cancel via /agents 'x' on slow child + clean double-Ctrl+C exit (0 leaks)
    mock_state.subagent_cancel_hold.clear()
    sess_b = PtySession(sub_ws, s_env, cols=128, rows=32, extra_args=["--permission-mode", "ask"])
    try:
        sess_b.wait_for(lambda s: "Message zbit" in s.full_text() or " > " in s.full_text(), timeout=8.0, desc="subagent PTY B boot")
        sess_b.write(b"spawn slow cancel\r")
        sess_b.wait_for(
            lambda s: "BG_SLOW_SPAWNED" in s.full_text() and "PTY_SLOW_CANCEL" in s.full_text(),
            timeout=8.0,
            desc="9a: slow child spawned in background",
        )
        sess_b.write(b"/agents\r")
        sess_b.wait_for(
            lambda s: "Agents" in s.full_text() and "PTY_SLOW_CANCEL" in s.full_text(),
            timeout=5.0,
            desc="9b: /agents opens with active slow child selected",
        )
        sess_b.write(b"x")
        sess_b.wait_for(
            lambda s: "interrupted" in s.full_text() or "interrupting child" in s.full_text(),
            timeout=8.0,
            desc="9c: targeted 'x' cancels slow child via turn/interrupt(session_id)",
        )
        sess_b.write(b"\x1b")
        sess_b.wait_for(lambda s: "Agents" not in s.full_text(), timeout=5.0, desc="9d: Esc closes /agents cleanly")
        sess_b.close_and_assert_clean()
    finally:
        mock_state.subagent_cancel_hold.set()
        if sess_b.proc.poll() is None:
            sess_b.proc.kill()
            sess_b.proc.wait(timeout=5)


if __name__ == "__main__":
    sys.exit(main())
