"""Real stdio sessions with isolated state and a controllable loopback model."""
from contextlib import ExitStack
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest

from quality_e2e import Rpc
from tui_e2e_lib import ScenarioMock


class WebRpc(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="zbit-web-")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.work = root / "project"
        self.work.mkdir()
        (root / "home").mkdir()
        self.mock = ScenarioMock()
        self.mock.start()
        self.addCleanup(self.mock.stop)
        self.env = dict(PATH=os.defpath, HOME=str(root / "home"), TMPDIR=str(root),
                        ZBIT_CONFIG_DIR=str(root / "config"), ZBIT_PERMISSION_MODE="ask",
                        ZBIT_ENDPOINT=f"http://127.0.0.1:{self.mock.port}/v1")
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.rpc = self.connect()

    def connect(self):
        rpc = self.stack.enter_context(Rpc(binary, self.work, self.env, timeout=6))
        rpc.call("initialize", capabilities={"session_tree": True})
        return rpc

    def wait(self, kind):
        r = self.rpc
        deadline = time.monotonic() + 6
        while not r.events or r.events[-1]["type"] != kind:
            if r.events:
                self.assertNotEqual(r.events[-1]["type"], "done", r.events)
            r._read(deadline)
        return r.events[-1]

    def send(self, text):
        self.rpc.events.clear()
        return self.rpc.call("turn/send", prompt=text, client_op_id=text)

    def test_refresh_queue_and_replay(self):
        r = self.rpc
        r.turn("first", "initial")
        self.send("ctl")
        self.mock.push("text", "early")
        self.wait("text_delta")
        r.call("session/close", if_idle=True, expected_error=-32011)
        r.call("session/messages", expected_error=-32011)
        self.assertEqual(r.call("session/messages", allow_active=True)["messages"][-1]["content"], "ctl")
        r.call("turn/inject", text="later", client_op_id="queue-one")
        snap = r.call("session/snapshot")
        self.assertTrue(snap["running"])
        self.assertEqual(snap["messages"][0]["content"], "first")
        self.assertEqual(snap["live_events"][0]["client_op_id"], "ctl")
        self.assertEqual(snap["live_events"][-1]["text"], "early")
        item, = snap["queue"]["items"]
        self.assertEqual(r.call("queue/edit", id=item["id"], text="edited")["items"][0]["text"], "edited")
        self.assertEqual(r.call("queue/remove", id=item["id"])["items"], [])
        r.call("queue/remove", id=item["id"], expected_error=-32602)
        sub = r.call("session/subscribe", from_seq=snap["snapshot_at_seq"])
        self.mock.push("text", "late")
        self.mock.push("done")
        self.wait("done")
        page = r.call("session/catch_up", sub_id=sub["sub_id"])
        self.assertEqual(page["events"][0]["payload"]["params"]["text"], "late")
        self.assertTrue(all(e["seq"] > snap["snapshot_at_seq"] for e in page["events"]))
        r.call("session/unsubscribe", sub_id=sub["sub_id"])
        r.call("session/catch_up", sub_id=sub["sub_id"], expected_error=-32602)
        self.assertFalse(r.call("session/snapshot")["live_events"])
        self.assertEqual(self.mock.chat_requests, ["first", "ctl"])

    def test_question(self):
        r = self.rpc
        self.send("question")
        q = self.wait("question_required")
        snap = r.call("session/snapshot")
        self.assertEqual(snap["pending_questions"], [q])
        sub = r.call("session/subscribe", from_seq=snap["snapshot_at_seq"])
        self.assertEqual(sub["pending_questions"], [q])
        r.call("question/respond", question_id=q["question_id"], answer="Alpha")
        self.wait("done")
        self.assertIn("question_resolved", [e["type"] for e in r.events])
        self.assertFalse(r.call("session/snapshot")["pending_questions"])
        r.call("question/respond", question_id=q["question_id"], answer="Beta",
               root_session_id=snap["session_id"], root_generation=snap["branch_generation"],
               expected_error=-32602)

    def test_interrupt_approval(self):
        r = self.rpc
        for scope in ("whole_tree", "current_turn"):
            self.send("tool " + scope)
            a = self.wait("approval_required")
            self.assertEqual(r.call("session/snapshot")["pending_approvals"][0]["approval_id"], a["approval_id"])
            r.call("turn/interrupt", scope=scope)
            self.assertFalse(self.wait("done")["ok"])
            self.assertFalse(r.call("session/subscribe")["pending_approvals"])
            self.assertIn("approval_resolved", [e["type"] for e in r.events])

    def test_guard(self):
        r = self.rpc
        old = r.call("session/snapshot")["session_id"]
        r.call("session/new")
        for action in ("turn/send", "turn/inject", "turn/interrupt", "session/rewind", "session/compact"):
            r.call(action, branch_generation=99, expected_error=-32010)
        for action in ("turn/send", "turn/inject", "session/rewind", "session/compact"):
            r.call(action, session_id=old, expected_error=-32010)
        r.call("turn/send", prompt="stale", root_session_id=old, expected_error=-32010)
        r.call("session/rewind", turn_idx=2**42, expected_error=-32602)
        r.call("turn/send", text="wrong field", expected_error=-32602)
        r.call("turn/inject", text="hello", mode="typo", expected_error=-32602)
        self.assertFalse(self.mock.chat_requests)
        self.assertEqual(r.call("session/messages")["messages"], [])

    def test_oversized_queue_does_not_break_snapshot(self):
        self.send("question")
        q = self.wait("question_required")
        self.rpc.call("turn/inject", text="keep")
        item, = self.rpc.call("queue/list")["items"]
        too_large = "\x01" * 700000
        self.rpc.call("queue/edit", id=item["id"], text=too_large, expected_error=-32011)
        self.rpc.call("turn/inject", text=too_large, expected_error=-32011)
        view = self.rpc.call("session/snapshot")
        self.assertEqual(view["queue"]["items"], [item])
        self.assertEqual(view["pending_questions"], [q])
        self.rpc.call("queue/remove", id=item["id"])
        self.rpc.call("turn/interrupt")
        self.wait("done")

    def test_async_target(self):
        self.rpc.call("models/refresh", root_session_id="stale", expected_error=-32010)
        self.rpc.call("models/refresh", root_generation=42, expected_error=-32010)

    def test_eof_while_waiting_discards_queued_turns(self):
        self.send("question")
        self.wait("question_required")
        self.rpc.call("turn/inject", text="question again")
        self.rpc.process.stdin.close()
        self.assertEqual(self.rpc.process.wait(timeout=3), 0)
        self.assertEqual(self.mock.chat_requests, ["question"])
        self.assertEqual(self.connect().call("session/list")["sessions"][0]["turns"], 1)

    def test_history_and_fork(self):
        r = self.rpc
        self.send("diffwrite")
        aid = self.wait("approval_required")["approval_id"]
        r.call("approval/respond", approval_id=aid, decision="allow_once")
        self.assertTrue(self.wait("done")["ok"])
        source = r.call("session/messages")
        tool, = [m for m in source["messages"] if m["role"] == "tool"]
        self.assertEqual(tool["display"]["kind"], "diff")
        self.assertIn("duration_ms", tool)
        sid = r.call("session/fork", client_op_id="fork")["session_id"]
        self.assertEqual(r.call("session/fork", client_op_id="fork")["session_id"], sid)
        other = self.connect()
        other.call("session/resume", session_id=source["session_id"], expected_error=-32008)
        history = other.call("session/resume", session_id=sid)
        self.assertEqual(history["messages"], source["messages"])
        other.turn("independent", "other")
        self.assertEqual(r.call("session/messages"), source)
        r.call("session/new")
        resumed = r.call("session/resume", session_id=source["session_id"])
        self.assertEqual(resumed["messages"], source["messages"])

    def test_workspace(self):
        r = self.rpc
        (self.work / "src").mkdir()
        (self.work / "src" / "note.md").write_text("你好")
        (self.work / ".zbitignore").write_text("private.txt\n")
        (self.work / "private.txt").write_text("private")
        (self.work / "shortcut").symlink_to(self.work.parent, target_is_directory=True)
        self.assertEqual(r.call("workspace/tree")["entries"], [{"name": "src", "directory": True}])
        self.assertEqual(r.call("workspace/tree", path="src")["entries"][0]["name"], "note.md")
        self.assertEqual(r.call("workspace/read", path="src/note.md")["text"], "你好")
        for path in ("private.txt", "../project/private.txt", "shortcut/project/private.txt", "/tmp/anything"):
            r.call("workspace/read", path=path, expected_error=-32602)
        r.call("workspace/tree", path="shortcut", expected_error=-32602)

    def test_jobs_tail(self):
        self.send("tool")
        ev = self.wait("approval_required")
        self.rpc.call("approval/respond", approval_id=ev["approval_id"], decision="allow_once")
        self.assertTrue(self.wait("done")["ok"])
        job, = self.rpc.call("jobs/list")["jobs"]
        tail = self.rpc.call("jobs/tail", job_id=job["id"])
        self.assertIn("TOOLRAN", tail["text"])
        self.assertFalse(tail["running"])


if __name__ == "__main__":
    binary = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)
