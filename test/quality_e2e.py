"""Exercise real stdio RPC and CLI processes against the PTY suite's loopback SSE fixture."""

import argparse
import json
import os
import select
import subprocess
import tempfile
import threading
import time
from contextlib import contextmanager
from pathlib import Path

from tui_pty_e2e import MockOpenAIState, ThreadingServer, make_handler


def check(value, message):
    if not value:
        raise AssertionError(message)


@contextmanager
def fixture():
    """Give every run its own workspace, user configuration and model request log."""
    mock = MockOpenAIState()
    with tempfile.TemporaryDirectory(prefix="zbit-quality-") as tmp, \
            ThreadingServer(("127.0.0.1", 0), make_handler(mock)) as server:
        root = Path(tmp).resolve()
        workspace = root / "workspace 项目"
        workspace.mkdir()
        home = root / "home"
        home.mkdir()
        env = {
            "PATH": os.defpath,
            "HOME": str(home),
            "TMPDIR": str(root),
            "ZBIT_CONFIG_DIR": str(root / "config"),
            "ZBIT_ENDPOINT": f"http://127.0.0.1:{server.server_port}/focus",
        }
        thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
        thread.start()
        try:
            yield workspace, env, mock
        finally:
            server.shutdown()
            thread.join()


class Rpc:
    """Sequential RPC calls. Event notifications may precede their request's reply."""

    def __init__(self, binary, workspace, env, timeout=15):
        self.timeout = timeout
        self.process = subprocess.Popen(
            [str(Path(binary).resolve()), "rpc"], cwd=workspace, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        )
        self.first_delta_at = None
        self.request_id = 0
        self.buffer = bytearray()
        self.events = []

    def __enter__(self):
        return self

    def __exit__(self, exc_type, *_):
        try:
            self.process.stdin.close()
            code = self.process.wait(timeout=self.timeout)
            if exc_type is None:
                check(code == 0, f"RPC exit code {code}")
        finally:
            if self.process.poll() is None:
                self.process.kill()
                self.process.wait()
            self.process.stdout.close()

    def _read(self, deadline):
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.process.stdout], [], [], remaining)[0]:
                raise TimeoutError(f"timed out waiting for RPC request {self.request_id}")
            chunk = os.read(self.process.stdout.fileno(), 65536)
            check(chunk, f"RPC closed while waiting for request {self.request_id}")
            self.buffer.extend(chunk)
        line, _, self.buffer = self.buffer.partition(b"\n")
        frame = json.loads(line)
        check(frame.get("jsonrpc") == "2.0", f"invalid frame {frame}")
        if frame.get("method") == "event":
            event = frame["params"]
            if self.first_delta_at is None and event["type"] == "text_delta" and event.get("text"):
                self.first_delta_at = time.monotonic()
            self.events.append(event)
            return None
        return frame

    def call(self, method, *, expected_error=None, **params):
        self.request_id += 1
        request = {"jsonrpc": "2.0", "id": self.request_id, "method": method, "params": params}
        self.process.stdin.write(json.dumps(request).encode() + b"\n")
        self.process.stdin.flush()
        deadline = time.monotonic() + self.timeout
        while (frame := self._read(deadline)) is None:
            pass
        check(frame["id"] == self.request_id, f"unexpected reply to {method}: {frame}")
        if expected_error is not None:
            check(frame.get("error", {}).get("code") == expected_error, f"{method}: {frame}")
            return frame["error"]
        check("result" in frame and "error" not in frame, f"{method}: {frame}")
        return frame["result"]

    def turn(self, prompt, op_id):
        self.first_delta_at = None
        self.events = []
        reply = self.call("turn/send", prompt=prompt, client_op_id=op_id)
        check(reply.get("accepted"), f"turn/send declined: {reply}")
        deadline = time.monotonic() + self.timeout
        while not self.events or self.events[-1]["type"] != "done":
            check(self._read(deadline) is None, "unexpected reply during turn")
        check(self.events[-1]["ok"], f"turn failed: {self.events[-1]}")
        return self.events


def cli(binary, workspace, env, *args, code=0):
    result = subprocess.run(
        [str(binary), *args], cwd=workspace, env=env, timeout=15,
        stdin=subprocess.DEVNULL, capture_output=True, encoding="utf-8",
    )
    check(result.returncode == code,
          f"{args}: expected exit {code}, got {result.returncode}: {result.stderr[:500]}")
    return result.stdout


def check_setup(binary):
    with fixture() as (workspace, env, mock):
        fresh = {k: v for k, v in env.items() if k != "ZBIT_ENDPOINT"}
        doctor = json.loads(cli(binary, workspace, fresh, "doctor", "--json", code=2))
        check(doctor["error"] == "provider_not_configured" and not doctor["endpoint"], doctor)
        cli(binary, workspace, fresh, "run", "--json", "no provider", code=2)
        with Rpc(binary, workspace, fresh) as rpc:
            rpc.call("turn/send", prompt="no provider", expected_error=-32602)
        check(not mock.focus_requests, "unexpected request before setup")
        cli(binary, workspace, env, "run", "--json", "--no-save", "temporary")
        check(len(mock.focus_requests) == 1, "expected one request in --no-save mode")
        check(not list(workspace.parent.rglob("*.wal")), "unexpected WAL")
    print("[PASS] empty configuration, provider refusal and --no-save")


def check_session(binary):
    with fixture() as (workspace, env, mock):
        def run(*args, code=0):
            return cli(binary, workspace, env, *args, code=code)

        first, second, replacement = "initial 输入", "discarded request", "replacement request"
        output = run("run", "--json", first)
        events = [json.loads(line)["params"] for line in output.splitlines()]
        check(events[-1]["type"] == "done" and events[-1]["ok"], events[-1])
        check("END_1" in "".join(e.get("text", "") for e in events), "incomplete CLI stream")
        sessions = json.loads(run("session", "list", "--json"))["sessions"]
        check(len(sessions) == 1 and sessions[0]["turns"] == 1, sessions)
        sid, wal = sessions[0]["id"], Path(sessions[0]["path"])
        # Only inject a torn tail into this fixture's own WAL.
        check(Path(env["ZBIT_CONFIG_DIR"]) in wal.resolve().parents, "unexpected WAL location")
        with Rpc(binary, workspace, env) as rpc:
            check(rpc.call("initialize")["protocol_version"] == 1, "unexpected RPC version")
            rpc.call("session/resume", session_id="missing-session-id", expected_error=-32602)
            restored = rpc.call("session/resume", session_id=sid)
            check(restored["session_id"] == sid and restored["messages"][0]["content"] == first,
                  "first prompt did not survive restart")
            run("session", "resume", wal, code=75)
            second_events = rpc.turn(second, "send-2")
            check(second_events[-1]["turn_id"] == 2, second_events[-1])
            # A transport retry must return the accepted result without starting another turn.
            retry = rpc.call("turn/send", prompt=second, client_op_id="send-2")
            check(retry["accepted"], retry)
            tail = rpc.call("session/messages", limit_turns=1)
            cursor = tail["before_cursor"]
            check(cursor and tail["total_messages"] == 4 and tail["messages"][0]["content"] == second,
                  "incorrect page after repeated turn/send")
            older = rpc.call("session/messages", cursor=cursor, limit_turns=1)
            check(older["messages"] == restored["messages"] and not older["before_cursor"],
                  "older page duplicated or lost messages")
            rewind = rpc.call("session/rewind", turn_idx=1, restore_files=False)
            check(rewind["rewound_prompt"] == second and rewind["branch_generation"] == 1,
                  "wrong rewind target or generation")
            rpc.call("session/messages", cursor=cursor, expected_error=-32010)
            rpc.turn(replacement, "send-3")
            current = rpc.call("session/messages")["messages"]
            check([m["content"] for m in current if m["role"] == "user"] == [first, replacement],
                  "abandoned prompt visible in active transcript")
        check(len(mock.focus_requests) == 3, "unexpected inference on retry or rewind")
        sent = json.dumps(mock.focus_requests[-1], ensure_ascii=False)
        check(first in sent and replacement in sent and "END_1" in sent
              and second not in sent and "END_2" not in sent, "wrong model history after rewind")
        print("[PASS] CLI to RPC, exclusive writer, retry, pagination and rewind")

        before = wal.read_bytes()
        partial = b'{"seq":'
        with wal.open("ab") as out:
            out.write(partial)
        audit = json.loads(run("session", "inspect", wal, "--json"))
        check(audit["health"] == "torn_tail" and wal.read_bytes() == before + partial,
              "inspect must report the incomplete record without repairing it")
        with Rpc(binary, workspace, env) as rpc:
            recovered = rpc.call("session/resume", session_id=sid)
            check(recovered["messages"] == current and recovered["branch_generation"] == 1,
                  "replay changed the active branch")
        audit = json.loads(run("session", "inspect", wal, "--json"))
        check(audit["health"] == "healthy" and wal.read_bytes() == before,
              "resume must repair only the torn tail")

        corrupt = workspace / "mid_corrupt.wal"
        golden = Path(__file__).parent / "golden" / "v1" / corrupt.name
        corrupt.write_bytes(golden.read_bytes())
        audit = json.loads(run("session", "inspect", corrupt, "--json", code=70))
        check(audit["health"] == "halted_corrupt", audit)
        run("session", "resume", corrupt, code=70)
        check(corrupt.read_bytes() == golden.read_bytes(), "corrupt WAL was silently modified")
        check(len(mock.focus_requests) == 3, "recovery triggered an inference")
    print("[PASS] read-only WAL inspection, torn tail repair and corrupt WAL rejection")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    binary = parser.parse_args().binary.resolve(strict=True)
    check_setup(binary)
    check_session(binary)
