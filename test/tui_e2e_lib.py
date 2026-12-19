#!/usr/bin/env python3
"""
Shared helpers for zbit's real-PTY end-to-end suites.

Contains the PTY driver (`PtySession`), a minimal VT screen emulator
(`VirtualScreen`) and the mock OpenAI-compatible SSE server
(`MockOpenAIState` / `make_handler` / `ThreadingServer`).
Used by `tui_pty_e2e.py` and `tui_fsm_e2e.py`.
"""

from __future__ import annotations

import atexit
import codecs
import errno
import base64
import fcntl
import http.server
import queue
import json
import os
import pty
import re
import select
import shutil
import signal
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
    block_on_close = False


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
        self.in_sync_frame = False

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
            elif text == "?2026" and final_ch == "h":
                self.in_sync_frame = True
            elif text == "?2026" and final_ch == "l":
                self.in_sync_frame = False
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


_CTTY_LOCK = threading.Lock()
_CTTY_BIN: str | None = None
_CTTY_TRIED = False


def _get_ctty_helper() -> str | None:
    """Compile a tiny C `setsid`+`TIOCSCTTY`+`execv` shim so `Popen` uses `posix_spawn` (avoids multi-threaded `fork` deadlocks on macOS)."""
    global _CTTY_BIN, _CTTY_TRIED
    if _CTTY_TRIED:
        return _CTTY_BIN
    with _CTTY_LOCK:
        if _CTTY_TRIED:
            return _CTTY_BIN
        _CTTY_TRIED = True
        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        if not cc:
            return None
        d = tempfile.mkdtemp(prefix="zbit_ctty_")
        atexit.register(shutil.rmtree, d, True)
        src = os.path.join(d, "ctty_exec.c")
        out = os.path.join(d, "ctty_exec")
        with open(src, "w", encoding="utf-8") as f:
            f.write(
                "#include <dirent.h>\n"
                "#include <stdlib.h>\n"
                "#include <sys/ioctl.h>\n"
                "#include <termios.h>\n"
                "#include <unistd.h>\n"
                "int main(int argc, char **argv) {\n"
                "    if (argc < 3) return 127;\n"
                "    if (chdir(argv[1]) != 0) return 126;\n"
                "    setsid();\n"
                "    ioctl(0, TIOCSCTTY, 0);\n"
                "    DIR *d = opendir(\"/dev/fd\");\n"
                "    if (d) {\n"
                "        int dfd = dirfd(d);\n"
                "        int fds[256];\n"
                "        int n = 0;\n"
                "        struct dirent *e;\n"
                "        while ((e = readdir(d)) != NULL) {\n"
                "            int fd = atoi(e->d_name);\n"
                "            if (fd >= 3 && fd != dfd) {\n"
                "                if (n < 256) fds[n++] = fd;\n"
                "                else close(fd);\n"
                "            }\n"
                "        }\n"
                "        closedir(d);\n"
                "        for (int i = 0; i < n; ++i) close(fds[i]);\n"
                "    } else {\n"
                "        for (int fd = 3; fd < 1024; ++fd) close(fd);\n"
                "    }\n"
                "    execv(argv[2], &argv[2]);\n"
                "    return 127;\n"
                "}\n"
            )
        try:
            subprocess.run([cc, "-O2", "-o", out, src], check=True, capture_output=True, timeout=15.0)
            _CTTY_BIN = out
        except Exception:  # noqa: BLE001
            shutil.rmtree(d, ignore_errors=True)
            _CTTY_BIN = None
        return _CTTY_BIN


class PtySession:
    def __init__(self, cwd: Path, env: dict[str, str], cols: int = 80, rows: int = 24, extra_args: list[str] | None = None) -> None:
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

        helper = _get_ctty_helper()
        if helper:
            # Pass cwd=None, preexec_fn=None, close_fds=False so Python Popen uses os.posix_spawn
            # on both macOS and Linux instead of forking a multi-threaded Python process.
            cmd = [helper, str(cwd), str(ZBIT_BIN)] + (extra_args or [])
            popen_cwd = None
            preexec = None
            close_fds = False
        else:
            cmd = [str(ZBIT_BIN)] + (extra_args or [])
            popen_cwd = str(cwd)
            close_fds = True

            def preexec() -> None:
                os.setsid()
                fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        self.proc = subprocess.Popen(
            cmd,
            cwd=popen_cwd,
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            preexec_fn=preexec,
            close_fds=close_fds,
        )
        os.close(slave)
        self.master = master
        os.set_blocking(self.master, False)
        self.screen = VirtualScreen(cols=cols, rows=rows)

    def write(self, data: bytes) -> None:
        """Write all of `data`, tolerating partial writes on the non-blocking master.

        While the kernel input queue is full the child's output is drained, so a child that is
        blocked on writing its own output cannot deadlock against us.
        """
        if self.master < 0:
            return
        view = memoryview(data)
        while view and self.master >= 0:
            try:
                n = os.write(self.master, view)
                view = view[n:]
            except BlockingIOError:
                if self.master < 0:
                    return
                r, w, _ = select.select([self.master], [self.master], [], 0.05)
                if r:
                    self._pump()
            except OSError as exc:
                if exc.errno in (errno.EIO, errno.EBADF):
                    return
                raise

    def _pump(self) -> None:
        if self.master < 0:
            return
        try:
            chunk = os.read(self.master, 65536)
        except OSError as exc:
            if exc.errno in (errno.EAGAIN, errno.EIO, errno.EBADF):
                return
            raise
        if chunk:
            self.screen.feed(chunk, self._reply)

    def _reply(self, data: bytes) -> None:
        self.write(data)

    def drain(self, duration: float = 0.05) -> None:
        if self.master < 0:
            return
        deadline = time.monotonic() + duration
        while self.master >= 0:
            rem = deadline - time.monotonic()
            if rem <= 0:
                break
            rlist, _, _ = select.select([self.master], [], [], min(rem, 0.05))
            if not rlist:
                continue
            try:
                chunk = os.read(self.master, 65536)
            except OSError as exc:
                if exc.errno in (errno.EAGAIN, errno.EIO, errno.EBADF):
                    break
                raise
            if not chunk:
                break
            self.screen.feed(chunk, self.write)

    def wait_for(self, predicate, timeout: float = 10.0, desc: str = "condition") -> None:
        if not self.screen.in_sync_frame and predicate(self.screen):
            return
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            rem = deadline - time.monotonic()
            if rem <= 0:
                break
            rlist = []
            if self.master >= 0:
                rlist, _, _ = select.select([self.master], [], [], min(rem, 0.02))
            else:
                time.sleep(min(rem, 0.02))
            if rlist:
                while self.master >= 0:
                    try:
                        chunk = os.read(self.master, 65536)
                    except OSError as exc:
                        if exc.errno in (errno.EAGAIN, errno.EIO, errno.EBADF):
                            break
                        raise
                    if not chunk:
                        break
                    self.screen.feed(chunk, self._reply)
                if not self.screen.in_sync_frame and predicate(self.screen):
                    return
            if self.proc.poll() is not None:
                self.drain(0.03)
                if predicate(self.screen):
                    return
                raise AssertionError(
                    f"Process exited early ({self.proc.returncode}) while waiting for {desc}.\n"
                    f"Screen:\n{self.screen.full_text()}"
                )
        raise AssertionError(f"Timed out after {timeout}s waiting for {desc}.\nScreen:\n{self.screen.full_text()}")

    def __enter__(self) -> "PtySession":
        return self

    def __exit__(self, exc_type, exc, tb) -> bool:
        """Clean double-Ctrl+C exit on success; on failure kill the child and keep the original error."""
        if exc_type is not None:
            self.kill()
            return False
        self.close_and_assert_clean()
        return False

    def kill(self) -> None:
        # Close master PTY fd BEFORE waiting on child: on macOS XNU (`ttyclose -> ttywait`),
        # an exiting child with unread slave output blocks in the kernel until master closes.
        if self.master >= 0:
            try:
                os.close(self.master)
            except OSError:
                pass
            self.master = -1
        if self.proc.poll() is None:
            try:
                pgid = os.getpgid(self.proc.pid)
                if pgid == self.proc.pid and pgid != os.getpgrp():
                    os.killpg(pgid, signal.SIGKILL)
            except OSError:
                pass
            try:
                self.proc.kill()
            except OSError:
                pass
            self.proc.wait(timeout=5.0)

    def close_and_assert_clean(self) -> None:
        # Ctrl+C is "clear draft -> interrupt -> twice to quit": repeat until the quit notice
        # shows, then send the confirming Ctrl+C.
        def notice(s) -> bool:
            t = s.full_text()
            return "again to quit" in t or "再按 Ctrl+C 退出" in t

        for attempt in range(4):
            self.write(b"\x03")
            try:
                self.wait_for(notice, timeout=3.0 if attempt == 0 else 0.8, desc="double Ctrl+C notice")
                break
            except AssertionError:
                if self.proc.poll() is not None:
                    break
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
        if self.master >= 0:
            os.close(self.master)
            self.master = -1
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



# ───────────────────────── Scenario mock + harness ─────────────────────────


class ScenarioMock:
    """OpenAI-compatible mock whose chat behaviour is picked by a marker in the last user message.

    Markers: `slow` (200 paced tokens, ~50 ms apart), `hang` (headers only, never any body),
    `drop` (partial stream, then the socket closes without [DONE]), `http500`, `tool` (bash tool
    call, then a final reply), `think` (reasoning then reply), `big` (200 lines), anything else
    answers `REPLY[<marker>]` at once.
    """

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.chat_requests: list[str] = []  # last-user text of every chat request
        self.last_messages: list[dict] = []
        self.active_streams = 0
        self.disconnects = 0  # streams the client closed on us
        self.completed = 0
        self.server: ThreadingServer | None = None
        self.port = 0
        # Controllable ("ctl") streams: the chat request is held open and the test pushes actions.
        self.ctl: "queue.Queue[tuple]" = queue.Queue()
        self.ctl_open = 0  # ctl streams currently held open
        self.ctl_requests = 0  # ctl chat requests ever received
        self.fail_status = 0  # when non-zero every chat request is answered with this HTTP status
        self.models_status = 200  # status of GET /models (provider probes)
        self.models_delay = 0.0
        self.models_count = 3
        self.models_gate = threading.Event()
        self.models_gate.set()
        self.hold_chat = False  # when True, every chat request enters _ctl_stream
        self.stopped = False

    def reset(self) -> None:
        deadline = time.monotonic() + 0.3
        while time.monotonic() < deadline and (self.active_streams > 0 or self.ctl_open > 0):
            time.sleep(0.005)
        while True:
            try:
                self.ctl.get_nowait()
            except queue.Empty:
                break
        with self.lock:
            self.chat_requests.clear()
            self.disconnects = 0
            self.completed = 0
            self.ctl_requests = 0
            self.fail_status = 0
            self.models_status = 200
            self.models_delay = 0.0
            self.models_count = 3
            self.hold_chat = False
        self.models_gate.set()

    def push(self, *action) -> None:
        """Queue an action for the held-open ctl stream: ("think", s) | ("text", s) | ("tool", name, args) | ("done",) | ("drop",)."""
        self.ctl.put(action)

    def start(self) -> None:
        mock = self

        class H(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *a) -> None:
                return

            def _json(self, code: int, payload: dict) -> None:
                body = json.dumps(payload).encode()
                try:
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                except (BrokenPipeError, ConnectionResetError, OSError):
                    pass

            def do_GET(self) -> None:
                if "models" in self.path:
                    mock.models_gate.wait(timeout=3.0)
                    if mock.models_delay:
                        time.sleep(mock.models_delay)
                    if mock.models_status != 200:
                        return self._json(mock.models_status, {"error": "probe failed"})
                    all_models = [
                        {"id": "mock-qwen4", "object": "model", "context_window": 131072, "max_output_tokens": 16384, "supports_vision": True},
                        {"id": "mock-coder", "object": "model", "context_window": 131072, "max_output_tokens": 16384, "supports_vision": False},
                        {"id": "mock-vision", "object": "model", "context_window": 131072, "max_output_tokens": 16384, "supports_vision": True},
                    ]
                    return self._json(200, {"object": "list", "data": all_models[: mock.models_count]})
                self._json(404, {"error": "nf"})

            def do_POST(self) -> None:
                n = int(self.headers.get("Content-Length", "0"))
                req = json.loads(self.rfile.read(n) or b"{}")
                if "chat/completions" not in self.path:
                    return self._json(404, {"error": "nf"})
                msgs = req.get("messages", [])
                tool_names = [t.get("function", {}).get("name") for t in req.get("tools", []) if isinstance(t, dict)]
                is_child = bool(tool_names) and "task" not in tool_names
                last = msgs[-1] if msgs else {}
                user = ""
                for m in reversed(msgs):
                    if m.get("role") == "user":
                        c = m.get("content", "")
                        user = c if isinstance(c, str) else "\n".join(p.get("text", "") for p in c if isinstance(p, dict))
                        break
                with mock.lock:
                    mock.chat_requests.append(user)
                    mock.last_messages = msgs
                if mock.fail_status:
                    return self._json(mock.fail_status, {"error": {"message": "refused"}})
                if "http500" in user:
                    return self._json(500, {"error": {"message": "boom"}})
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                with mock.lock:
                    mock.active_streams += 1
                try:
                    if is_child and "bg_child" in user:
                        self._emit({"role": "assistant", "content": "child inspecting...\n"})
                        for _ in range(300):
                            if mock.stopped:
                                break
                            time.sleep(0.05)
                            self.wfile.write(b": keepalive\n\n")
                            self.wfile.flush()
                    else:
                        self._stream(user, last.get("role") == "tool", msgs)
                    with mock.lock:
                        mock.completed += 1
                except (BrokenPipeError, ConnectionResetError, OSError):
                    with mock.lock:
                        mock.disconnects += 1
                finally:
                    with mock.lock:
                        mock.active_streams -= 1

            def _emit(self, delta: dict, finish: str | None = None, usage: dict | None = None) -> None:
                obj = {"id": "c1", "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
                if usage:
                    obj["usage"] = usage
                self.wfile.write(f"data: {json.dumps(obj)}\n\n".encode())
                self.wfile.flush()

            def _done(self) -> None:
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()

            def _ctl_stream(self, usage: dict) -> None:
                with mock.lock:
                    mock.ctl_open += 1
                    mock.ctl_requests += 1
                try:
                    self._emit({"role": "assistant", "content": ""})
                    while not mock.stopped:
                        try:
                            act = mock.ctl.get(timeout=0.1)
                        except queue.Empty:
                            if mock.stopped:
                                return
                            self.wfile.write(b": keepalive\n\n")  # raises once the client is gone
                            self.wfile.flush()
                            continue
                        kind = act[0]
                        if kind == "text":
                            self._emit({"content": act[1]})
                        elif kind == "think":
                            self._emit({"reasoning_content": act[1]})
                        elif kind == "tool":
                            self._emit({"tool_calls": [{"index": 0, "id": f"call_{mock.ctl_requests}", "type": "function",
                                                        "function": {"name": act[1], "arguments": json.dumps(act[2])}}]},
                                       "tool_calls", usage)
                            return self._done()
                        elif kind == "done":
                            self._emit({}, "stop", usage)
                            return self._done()
                        elif kind == "drop":
                            mock.fail_status = 400  # retries fail fast
                            return
                finally:
                    with mock.lock:
                        mock.ctl_open -= 1

            def _stream(self, user: str, after_tool: bool, msgs: list[dict] | None = None) -> None:
                usage = {"prompt_tokens": 100, "completion_tokens": 10, "total_tokens": 110}
                is_compact = any(
                    "summarize" in str(m.get("content", "")).lower() or "compaction" in str(m.get("content", "")).lower()
                    for m in msgs[:2]
                )
                if not is_compact and (mock.hold_chat or "ctl" in user):
                    return self._ctl_stream(usage)
                if is_compact:
                    self._emit({"content": "<summary>Compacted context summary.</summary>\n"}, "stop", usage)
                    return self._done()
                if "hang" in user:
                    # Hold the connection open until the client goes away.
                    for _ in range(600):
                        if mock.stopped:
                            return
                        time.sleep(0.05)
                        self.wfile.write(b": keepalive\n\n")
                        self.wfile.flush()
                    return
                if "slow" in user:
                    for i in range(200):
                        self._emit({"content": f"tok{i:03d} "})
                        time.sleep(0.05)
                    self._emit({}, "stop", usage)
                    return self._done()
                if "drop" in user:
                    self._emit({"content": "partial-"})
                    time.sleep(0.2)
                    self._emit({"content": "reply "})
                    self.wfile.flush()
                    return  # connection closes without [DONE]
                if "question" in user and not after_tool:
                    self._emit({"tool_calls": [{"index": 0, "id": "call_q1", "type": "function", "function": {"name": "ask_user_question", "arguments": json.dumps({"question": "Which target?", "options": ["Alpha", "Beta"]})}}]}, "tool_calls", usage)
                    return self._done()
                if "diffwrite" in user and not after_tool:
                    self._emit({"tool_calls": [{"index": 0, "id": "call_dw1", "type": "function", "function": {"name": "write", "arguments": json.dumps({"path": "fresh_diff.txt", "content": "alpha\nbeta\n"})}}]}, "tool_calls", usage)
                    return self._done()
                if "tool" in user and not after_tool:
                    self._emit({"tool_calls": [{"index": 0, "id": "call_1", "type": "function", "function": {"name": "bash", "arguments": json.dumps({"command": "echo TOOLRAN"})}}]}, "tool_calls", usage)
                    return self._done()
                if "think" in user:
                    self._emit({"role": "assistant", "reasoning_content": "pondering deeply\n"})
                    self._emit({"content": "THOUGHT_DONE\n"}, "stop", usage)
                    return self._done()
                if "big" in user:
                    self._emit({"content": "\n".join(f"bigline {i:03d}" for i in range(200)) + "\nBIG_END\n"}, "stop", usage)
                    return self._done()
                if "editprep" in user:
                    if not after_tool:
                        self._emit({"tool_calls": [{"index": 0, "id": "call_r", "type": "function", "function": {"name": "read", "arguments": json.dumps({"path": "a.txt"})}}]}, "tool_calls", usage)
                        return self._done()
                    trailing_tools = 0
                    for m in reversed(msgs or []):
                        if m.get("role") == "tool":
                            trailing_tools += 1
                        elif m.get("role") == "user":
                            break
                    if trailing_tools < 2:
                        self._emit({"tool_calls": [{"index": 0, "id": "call_w", "type": "function", "function": {"name": "write", "arguments": json.dumps({"path": "a.txt", "content": "edited line 1\nedited line 2\n"})}}]}, "tool_calls", usage)
                        return self._done()
                tag = "TOOL_DONE" if after_tool else f"REPLY[{user.strip()[:30]}]"
                extra = "\n![Chart](chart.png)\n" if "withimg" in user else "\n"
                self._emit({"content": tag + extra}, "stop", usage)
                self._done()

        self.server = ThreadingServer(("127.0.0.1", 0), H)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()

    def stop(self) -> None:
        self.stopped = True
        self.models_gate.set()
        if self.server:
            self.server.shutdown()
            self.server.server_close()


def _tiny_png(w: int = 16, h: int = 16) -> bytes:
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    raw = b"".join(b"\x00" + bytes([200, 60, 60]) * w for _ in range(h))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


_TINY_PNG = _tiny_png()


def init_clip_dir(bindir: Path) -> None:
    bindir.mkdir(parents=True, exist_ok=True)
    png = bindir / "clip.png"
    png.write_bytes(_TINY_PNG)
    wait_hold = (
        'if [ -n "$ZBIT_HOLD_ATTACHMENT" ]; then\n'
        '  i=0\n'
        '  while [ -e "$ZBIT_HOLD_ATTACHMENT" ] && [ "$i" -lt 150 ]; do\n'
        '    sleep 0.01\n'
        '    i=$((i+1))\n'
        '  done\n'
        'fi\n'
    )
    for tool in ("wl-paste", "xclip"):
        exe = bindir / tool
        exe.write_text(f"#!/bin/sh\n{wait_hold}cat '{png}'\n")
        exe.chmod(0o755)


class Harness:
    """Temp HOME / config / workspace with a configured provider pointing at `ScenarioMock`."""

    def __init__(self, mock: ScenarioMock, theme: str = "dark", lang: str = "en_US.UTF-8",
                 layout: str = "focus", permission: str = "", configured: bool = True,
                 fast: bool = False, clip_dir: Path | None = None) -> None:
        self.mock = mock
        self.root = Path(tempfile.mkdtemp(prefix="zbit_e2e_"))
        self.home = self.root / "home"
        self.cfg = self.root / "cfg"
        self.ws = self.root / "ws"
        for d in (self.home, self.cfg, self.ws):
            d.mkdir()
        (self.ws / "sample_notes.txt").write_text("hello notes\n", encoding="utf-8")
        (self.ws / "a.txt").write_text("initial line\n", encoding="utf-8")
        (self.ws / "chart.png").write_bytes(_TINY_PNG)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ZBIT_", "OPENAI_"))}
        env.update(LC_ALL=lang, HOME=str(self.home), ZBIT_CONFIG_DIR=str(self.cfg), TERM="xterm-256color", COLORTERM="truecolor")
        env.pop("NO_COLOR", None)
        self.env = env
        if layout == "classic":
            env["ZBIT_FOCUS"] = "0"
        # Fake clipboard reader so Ctrl+V yields a PNG (the TUI shells out to wl-paste / xclip).
        if clip_dir is not None:
            bindir = clip_dir
        else:
            bindir = self.root / "bin"
            init_clip_dir(bindir)
        env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
        if fast:
            url = f"http://127.0.0.1:{mock.port}/v1"
            cfg_obj: dict = {"tui": {"theme": theme}}
            if permission:
                cfg_obj["permission_mode"] = permission
            if configured:
                cfg_obj["provider"] = "default"
                cfg_obj["model"] = "mock-qwen4"
                cfg_obj["providers"] = {
                    "default": {"auth": "api_key", "base_url": url},
                    "secondary": {"auth": "api_key", "base_url": url},
                }
                cred = self.cfg / "credentials.json"
                cred.write_text(json.dumps({"providers": {"default": {"api_key": "test-key"}, "secondary": {"api_key": "test-key"}}}))
                cred.chmod(0o600)
            (self.cfg / "config.json").write_text(json.dumps(cfg_obj))
        else:
            if configured:
                run_cli(["config", "set", "provider.base_url", f"http://127.0.0.1:{mock.port}/v1"], self.ws, env)
                run_cli(["config", "set", "provider.api_key", "test-key"], self.ws, env)
                run_cli(["config", "set", "model", "mock-qwen4"], self.ws, env)
            run_cli(["config", "set", "tui.theme", theme], self.ws, env)
            if permission:
                run_cli(["config", "set", "permission_mode", permission], self.ws, env)

    def session(self, cols: int = 80, rows: int = 24, args: list[str] | None = None) -> PtySession:
        return PtySession(self.ws, self.env, cols=cols, rows=rows, extra_args=args)

    def cleanup(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)


def resize(p: PtySession, cols: int, rows: int) -> None:
    """Resize the PTY (the kernel raises SIGWINCH when the size really changes) and the emulator.

    A no-op when the size is unchanged: no SIGWINCH is delivered then, so the app does not repaint
    and a fresh emulator grid would stay blank.
    """
    if p.master < 0 or (p.screen.cols, p.screen.rows) == (cols, rows):
        return
    history = p.screen.raw_bytes
    p.screen = VirtualScreen(cols, rows)
    p.screen.raw_bytes = history
    fcntl.ioctl(p.master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, cols * 8, rows * 20))
