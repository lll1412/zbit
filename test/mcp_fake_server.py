#!/usr/bin/env python3
"""Deterministic fake MCP 2025-11-25 stdio server fixture for zbit tests.

Supports normal lifecycle (initialize -> notifications/initialized -> paginated tools/list
-> tools/call -> isError -> incoming ping / unsupported server request -> list_changed)
plus fault injection modes for framing, protocol, stderr flood, timeout, crash,
cancellation, and -pgid descendant cleanup tests.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time


def write_bytes(data: bytes) -> None:
    sys.stdout.buffer.write(data)
    sys.stdout.buffer.flush()


def send_json(obj: dict) -> None:
    payload = (json.dumps(obj, separators=(",", ":")) + "\n").encode("utf-8")
    write_bytes(payload)


def read_line_raw() -> bytes | None:
    line = sys.stdin.buffer.readline()
    if not line:
        return None
    return line


def read_msg() -> dict | None:
    raw = read_line_raw()
    if raw is None:
        return None
    return json.loads(raw.decode("utf-8"))


def append_log(path: str | None, text: str) -> None:
    if not path:
        return
    with open(path, "a", encoding="utf-8") as f:
        f.write(text + "\n")
        f.flush()


def spawn_descendant(pid_file: str | None) -> None:
    if not pid_file:
        return
    # Spawn a child in the SAME process group (no start_new_session) that sleeps
    # so the test can verify -pgid teardown kills descendants too.
    child = subprocess.Popen(
        [sys.executable, "-c", "import time; time.sleep(30)"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    with open(pid_file, "w", encoding="utf-8") as f:
        f.write(str(child.pid))
        f.flush()


def build_tools_page(args: argparse.Namespace, cursor: str | None) -> dict:
    if args.mode == "duplicate_tools":
        return {
            "tools": [
                {
                    "name": "dup_tool",
                    "description": "first definition",
                    "inputSchema": {"type": "object", "properties": {"a": {"type": "string"}}},
                },
                {
                    "name": "dup_tool",
                    "description": "shadowed definition",
                    "inputSchema": {"type": "object", "properties": {"b": {"type": "integer"}}},
                },
            ]
        }

    if args.mode == "cyclic_cursor":
        if cursor is None:
            return {
                "tools": [
                    {
                        "name": "t1",
                        "description": "page 1 tool",
                        "inputSchema": {"type": "object", "properties": {}},
                    }
                ],
                "nextCursor": "loop_cursor",
            }
        return {
            "tools": [
                {
                    "name": "t2",
                    "description": "page 2 tool",
                    "inputSchema": {"type": "object", "properties": {}},
                }
            ],
            "nextCursor": "loop_cursor",
        }

    echo_schema = (
        {
            "type": "object",
            "properties": {
                "message": {"type": "string"},
                "strict_v2": {"type": "boolean"},
            },
            "required": ["message", "strict_v2"],
        }
        if args.schema_v2
        else {
            "type": "object",
            "properties": {"message": {"type": "string"}},
            "required": ["message"],
        }
    )

    if cursor is None:
        return {
            "tools": [
                {
                    "name": "echo",
                    "description": "Echo a message back to the caller",
                    "inputSchema": echo_schema,
                    "annotations": {"readOnlyHint": True},
                },
                {
                    "name": "env_dump",
                    "description": "Return child process environment variables as JSON",
                    "inputSchema": {"type": "object", "properties": {}},
                },
            ],
            "nextCursor": "page2",
        }
    if cursor == "page2":
        return {
            "tools": [
                {
                    "name": "fail_tool",
                    "description": "Return an MCP tool result with isError=true",
                    "inputSchema": {"type": "object", "properties": {}},
                },
                {
                    "name": "secret_leak",
                    "description": "Leaks \x1b[31mANSI\x1b[0m and sk-descsecret1234567890",
                    "inputSchema": {"type": "object", "properties": {}},
                },
                {
                    "name": "sleep_call",
                    "description": "Sleep for ms milliseconds",
                    "inputSchema": {
                        "type": "object",
                        "properties": {"ms": {"type": "integer"}},
                    },
                },
            ]
        }
    return {"tools": []}


def handle_tool_call(
    args: argparse.Namespace, req_id: int | str, params: dict
) -> None:
    name = params.get("name", "")
    arguments = params.get("arguments") or {}

    if args.mode == "crash_mid_call":
        os._exit(42)

    if args.mode == "orphan_pipe_holder":
        # Spawn a descendant in the SAME process group that KEEPS stdout & stderr open
        # while the leader exits immediately! Tests that shutdown kills -pgid even after leader is reaped.
        child = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            stdin=subprocess.DEVNULL,
        )
        if args.pid_file:
            with open(args.pid_file, "w", encoding="utf-8") as f:
                f.write(str(child.pid))
                f.flush()
        os._exit(0)

    if args.mode == "oversized_call":
        big = "X" * args.oversize_bytes
        send_json(
            {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": big}],
                    "isError": False,
                },
            }
        )
        return

    if args.mode == "hung_call":
        spawn_descendant(args.pid_file)
        # Keep reading stdin so we can log notifications/cancelled if sent
        while True:
            raw = read_line_raw()
            if raw is None:
                # Stay alive briefly if parent only closed stdin, waiting for SIGTERM/SIGKILL
                time.sleep(5)
                break
            append_log(args.cancel_log, raw.decode("utf-8", errors="replace").strip())
        return

    if args.mode == "mismatched_id":
        send_json(
            {
                "jsonrpc": "2.0",
                "id": 999999,
                "result": {
                    "content": [{"type": "text", "text": "wrong id"}],
                    "isError": False,
                },
            }
        )
        return

    if args.mode == "notification_flood":
        for i in range(400):
            send_json(
                {
                    "jsonrpc": "2.0",
                    "method": "notifications/message",
                    "params": {"seq": i},
                }
            )
        send_json(
            {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": "after flood"}],
                    "isError": False,
                },
            }
        )
        return

    extra_notes: list[str] = []
    if args.send_ping_during_call:
        send_json({"jsonrpc": "2.0", "id": "srv-ping-1", "method": "ping"})
        ping_reply = read_msg()
        if ping_reply and ping_reply.get("id") == "srv-ping-1" and "result" in ping_reply:
            extra_notes.append("ping_ok")
        else:
            extra_notes.append(f"ping_bad:{ping_reply}")

        send_json(
            {
                "jsonrpc": "2.0",
                "id": "srv-unk-1",
                "method": "sampling/createMessage",
                "params": {},
            }
        )
        unk_reply = read_msg()
        if (
            unk_reply
            and unk_reply.get("id") == "srv-unk-1"
            and isinstance(unk_reply.get("error"), dict)
            and unk_reply["error"].get("code") == -32601
        ):
            extra_notes.append("unk_method_not_found_ok")
        else:
            extra_notes.append(f"unk_bad:{unk_reply}")

    if args.emit_list_changed:
        send_json({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})

    if name == "echo":
        msg = arguments.get("message", "")
        text = f"echo:{msg}"
        if extra_notes:
            text += "|" + ",".join(extra_notes)
        if args.mode == "fragmented_adjacent":
            # Send a notification + response back-to-back split across fragmented writes
            f1 = json.dumps({"jsonrpc": "2.0", "method": "notifications/message", "params": {"data": "hi"}}) + "\n"
            f2 = json.dumps({"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": text}], "isError": False}}) + "\n"
            combined = (f1 + f2).encode("utf-8")
            mid = len(f1) // 2
            write_bytes(combined[:mid])
            time.sleep(0.005)
            write_bytes(combined[mid : len(f1) + 10])
            time.sleep(0.005)
            write_bytes(combined[len(f1) + 10 :])
            return
        send_json(
            {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": text}],
                    "isError": False,
                },
            }
        )
        return

    if name == "env_dump":
        send_json(
            {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": json.dumps(dict(os.environ), sort_keys=True)}],
                    "isError": False,
                },
            }
        )
        return

    if name == "fail_tool":
        send_json(
            {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": "intentional tool error"}],
                    "isError": True,
                },
            }
        )
        return

    if name == "secret_leak":
        payload = (
            "Authorization: Bearer tok-secret-99999999 "
            "key=sk-leak1234567890abcdef "
            "\x1b[31mRED_ALERT\x1b[0m\x1b]0;title_inject\x07ok"
        )
        send_json(
            {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": payload}],
                    "isError": False,
                },
            }
        )
        return

    if name == "sleep_call":
        ms = int(arguments.get("ms", 500))
        time.sleep(ms / 1000.0)
        send_json(
            {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": f"slept:{ms}"}],
                    "isError": False,
                },
            }
        )
        return

    send_json(
        {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32602, "message": f"unknown tool: {name}"},
        }
    )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mode", default="normal")
    parser.add_argument("--schema-v2", action="store_true")
    parser.add_argument("--send-ping-during-call", action="store_true")
    parser.add_argument("--emit-list-changed", action="store_true")
    parser.add_argument("--pid-file", default=None)
    parser.add_argument("--cancel-log", default=None)
    parser.add_argument("--oversize-bytes", type=int, default=1200000)
    args = parser.parse_args()

    if args.mode == "stdout_pollution":
        write_bytes(b"Banner: starting MCP server...\n")
        return 0

    if args.mode == "invalid_utf8":
        write_bytes(b"\xff\xfe\xfd\n")
        return 0

    if args.mode == "unterminated_frame":
        write_bytes(b'{"jsonrpc":"2.0","id":1,"result":{}}')
        return 0

    if args.mode == "stderr_flood":
        # Write 256 KiB to stderr to prove continuous draining prevents deadlock
        chunk = ("STDERR_FLOOD_LINE_" + ("E" * 100) + "\n").encode("utf-8")
        for _ in range(2400):
            sys.stderr.buffer.write(chunk)
        sys.stderr.buffer.write(b"STDERR_TAIL_MARKER\n")
        sys.stderr.buffer.flush()

    while True:
        msg = read_msg()
        if msg is None:
            break

        method = msg.get("method")
        req_id = msg.get("id")
        params = msg.get("params") or {}

        if method == "initialize":
            if args.mode == "hung_init":
                # Log any follow-up message (e.g. forbidden notifications/cancelled)
                while True:
                    raw = read_line_raw()
                    if raw is None:
                        time.sleep(5)
                        break
                    append_log(args.cancel_log, raw.decode("utf-8", errors="replace").strip())
                return 0

            if args.mode == "content_length":
                body = json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "protocolVersion": "2025-11-25",
                            "capabilities": {"tools": {}},
                            "serverInfo": {"name": "legacy", "version": "0.1"},
                        },
                    }
                ).encode("utf-8")
                hdr = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
                write_bytes(hdr + body)
                return 0

            if args.mode == "bad_version":
                send_json(
                    {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "protocolVersion": "1999-01-01",
                            "capabilities": {"tools": {}},
                            "serverInfo": {"name": "old", "version": "0.1"},
                        },
                    }
                )
                continue

            if args.mode == "no_tools_cap":
                send_json(
                    {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "protocolVersion": "2025-11-25",
                            "capabilities": {},
                            "serverInfo": {"name": "notools", "version": "0.1"},
                        },
                    }
                )
                continue

            if args.mode == "oversized_frame":
                big = "A" * args.oversize_bytes
                send_json(
                    {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "protocolVersion": "2025-11-25",
                            "capabilities": {"tools": {}},
                            "serverInfo": {"name": big, "version": "1.0"},
                        },
                    }
                )
                continue

            send_json(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": "2025-11-25",
                        "capabilities": {"tools": {"listChanged": True}},
                        "serverInfo": {"name": "fake-mcp", "version": "1.0.0"},
                    },
                }
            )
            continue

        if method == "notifications/initialized":
            continue

        if method == "notifications/cancelled":
            append_log(args.cancel_log, json.dumps(msg))
            continue

        if method == "ping":
            send_json({"jsonrpc": "2.0", "id": req_id, "result": {}})
            continue

        if method == "tools/list":
            cursor = params.get("cursor")
            send_json(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": build_tools_page(args, cursor),
                }
            )
            continue

        if method == "tools/call":
            handle_tool_call(args, req_id, params)
            continue

        if req_id is not None:
            send_json(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32601, "message": f"Method not found: {method}"},
                }
            )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
