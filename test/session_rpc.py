"""Session boundaries must cover subscriptions, operations, state and tools."""
from contextlib import ExitStack
import sys
import time
import unittest
from pathlib import Path

from quality_e2e import Rpc, fixture


class SessionBoundaries(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.workspace, self.env, self.mock = self.stack.enter_context(fixture())

    def connect(self):
        rpc = self.stack.enter_context(Rpc(binary, self.workspace, self.env))
        rpc.call("initialize")
        return rpc

    def test_switch_clears_state_and_request_ids(self):
        r = self.connect()
        r.call("session/state_set", key="probe", value="A", client_op_id="once")
        self.assertEqual(r.call("session/state_get", key="probe")["value"], "A")
        r.call("session/new")
        with self.subTest("state"):
            self.assertFalse(r.call("session/state_get", key="probe")["found"])
        r.call("session/state_set", key="probe", value="B", client_op_id="once")
        self.assertEqual(r.call("session/state_get", key="probe")["value"], "B")

    def test_switch_scopes_replay_and_invalidates_old_subscriptions(self):
        r = self.connect()
        old = r.call("session/messages")["session_id"]
        r.turn("first", "one")
        sub = r.call("session/subscribe", from_seq=0)
        r.call("session/new")
        current = r.call("session/messages")
        self.assertNotEqual(current["session_id"], old)
        self.assertFalse(current["messages"])
        with self.subTest("old handle"):
            r.call("session/catch_up", sub_id=sub["sub_id"], expected_error=-32602)
        fresh = r.call("session/subscribe", from_seq=0)
        with self.subTest("new handle"):
            self.assertFalse(r.call("session/catch_up", sub_id=fresh["sub_id"])["events"])
        r.turn("second", "two")
        with self.mock.lock:
            self.assertEqual(len(self.mock.focus_requests), 2)
        page = r.call("session/catch_up", sub_id=fresh["sub_id"])
        answer = "".join(ev["payload"]["params"].get("text", "") for ev in page["events"])
        self.assertIn("END_2", answer)
        self.assertNotIn("END_1", answer)
        r.call("session/state_set", key="probe", value="B")
        r.call("session/resume", session_id=old)
        self.assertFalse(r.call("session/state_get", key="probe")["found"])
        resumed = r.call("session/subscribe", from_seq=0)
        self.assertFalse(r.call("session/catch_up", sub_id=resumed["sub_id"])["events"])

    def test_failed_resume_preserves_active_state(self):
        r = self.connect()
        r.call("session/state_set", key="active", value="yes")
        r.call("session/resume", session_id="unknown", expected_error=-32602)
        self.assertEqual(r.call("session/state_get", key="active")["value"], "yes")

    def test_single_session_limits_finished_jobs_and_never_reuses_ids(self):
        self.env.update(ZBIT_ENDPOINT=self.env["ZBIT_ENDPOINT"].replace("/focus", "/v1"),
                        ZBIT_PERMISSION_MODE="auto")
        r = self.connect()
        for i in range(66):
            r.turn("run local printf", f"printf-{i}")
        jobs = r.call("jobs/list")["jobs"]
        self.assertEqual([job["id"] for job in jobs], list(range(3, 67)))
        self.assertTrue(all(not job["running"] and job["exit_code"] == 0 for job in jobs))
        self.assertFalse(r.call("jobs/kill", job_id=1)["killed"])
        r.call("session/new")
        r.turn("run local printf", "fresh")
        job, = r.call("jobs/list")["jobs"]
        self.assertEqual(job["id"], 67)

    def test_finished_job_has_fixed_duration_and_stays_in_its_session(self):
        self.env.update(ZBIT_ENDPOINT=self.env["ZBIT_ENDPOINT"].replace("/focus", "/v1"),
                        ZBIT_PERMISSION_MODE="auto")
        r = self.connect()
        r.turn("run local printf", "one")
        job, = r.call("jobs/list")["jobs"]
        self.assertFalse(job["running"])
        self.assertEqual(job["exit_code"], 0)
        time.sleep(0.05)
        with self.subTest("duration"):
            self.assertEqual(job["elapsed_ms"], r.call("jobs/list")["jobs"][0]["elapsed_ms"])
        r.call("session/new")
        self.assertEqual(r.call("jobs/list")["jobs"], [])


if __name__ == "__main__":
    binary = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)
