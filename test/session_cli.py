"""Run session persistence checks against a real binary and an isolated loopback model."""

import json
import os
from pathlib import Path
import subprocess
import sys
import unittest
import zlib
from unittest.mock import patch

import quality_e2e as q
import tui_pty_e2e as terminal


class SessionCli(unittest.TestCase):
    def setUp(self):
        self.workspace, self.env, self.mock = self.enterContext(q.fixture())

    def cli(self, *args, code=0):
        return q.cli(binary, self.workspace, self.env, *args, code=code)

    def process(self, *args):
        return subprocess.run(
            [binary, *args], cwd=self.workspace, env=self.env, stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=15,
        )

    def sessions(self):
        return json.loads(self.cli("session", "list", "--json"))["sessions"]

    def source(self):
        self.cli("run", "alpha")
        record, = self.sessions()
        wal = Path(record["path"])
        self.assertIn(Path(self.env["ZBIT_CONFIG_DIR"]), wal.resolve().parents)
        self.assertEqual(record["turns"], 1)
        return record["id"], wal

    def test_plain_file_is_never_truncated(self):
        target = self.workspace / "scratch-unrelated.txt"
        original = b"ordinary text without a newline"
        target.write_bytes(original)
        result = self.process("session", "resume", target.name)
        self.assertEqual(target.read_bytes(), original)
        self.assertEqual(result.returncode, 70)

    def test_incomplete_first_record_is_not_a_repairable_tail(self):
        target = self.workspace / "partial.wal"
        original = b'deadbeef|{"schema_ver":1,"seq":'
        target.write_bytes(original)
        result = self.process("session", "resume", target)
        self.assertEqual(target.read_bytes(), original)
        self.assertEqual(result.returncode, 70)

    def test_missing_wal_is_not_healthy(self):
        self.cli("session", "inspect", "missing.wal", "--json", code=1)
        self.assertFalse(list(self.workspace.iterdir()))
        (self.workspace / "empty.wal").touch()
        audit = json.loads(self.cli("session", "inspect", "empty.wal", "--json"))
        self.assertEqual(audit["health"], "healthy")

    def test_rpc_invalid_import_preserves_bytes_and_creates_no_lock(self):
        target = self.workspace / "incomplete.wal"
        partial = b'deadbeef|{"seq":1'
        target.write_bytes(partial)
        with q.Rpc(binary, self.workspace, self.env) as rpc:
            rpc.call("initialize")
            rpc.call("session/resume", path=str(target), expected_error=-32602)
            self.assertEqual(target.read_bytes(), partial)
            self.assertFalse(Path(f"{target}.lock").exists())
            self.assertFalse(self.mock.focus_requests)

    def test_child_wal_rejection_preserves_torn_tail_and_lock_state(self):
        record = b'{"schema_ver":2,"seq":1,"kind":"session_meta","payload":{"is_child":true}}'
        original = f"{zlib.crc32(record):08x}|".encode() + record + b'\npartial'
        for name, locked in (("subagents/child.wal", False), ("moved.wal", False), ("existing.wal", True)):
            with self.subTest(name=name):
                target = self.workspace / name
                target.parent.mkdir(exist_ok=True)
                target.write_bytes(original)
                lock = Path(f"{target}.lock")
                if locked:
                    lock.touch()
                with q.Rpc(binary, self.workspace, self.env) as rpc:
                    rpc.call("initialize")
                    rpc.call("session/resume", path=str(target), expected_error=-32602)
                self.assertEqual((target.read_bytes(), lock.exists()), (original, locked))
                result = self.process("session", "resume", target)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual((target.read_bytes(), lock.exists()), (original, locked))
                self.assertFalse(self.mock.focus_requests)

    def test_missing_session_creates_neither_log_nor_lock(self):
        result = self.process("session", "resume", "missing-id")
        self.assertEqual(list(self.workspace.iterdir()), [])
        self.assertEqual(result.returncode, 1)

    def test_resume_by_listed_id_continues_the_same_conversation(self):
        sid, _ = self.source()
        self.cli("session", "resume", sid, "-p", "beta")
        self.assertEqual(len(self.mock.focus_requests), 2)
        sent = self.mock.focus_requests[-1]
        self.assertEqual([m["content"] for m in sent if m["role"] == "user"], ["alpha", "beta"])
        self.assertEqual([(s["id"], s["turns"]) for s in self.sessions()], [(sid, 2)])
        self.assertFalse(list(self.workspace.iterdir()))

    def test_resume_json_escapes_paths_and_accepts_legacy_wal_names(self):
        _, wal = self.source()
        target = self.workspace / '会话 "example".log'
        target.write_bytes(wal.read_bytes())
        output = self.cli("session", "resume", target, "--json")
        try:
            data = json.loads(output)
        except json.JSONDecodeError:
            self.fail(f"expected a JSON object, got {output!r}")
        self.assertEqual(data["path"], str(target))
        self.assertEqual(data["branch_generation"], 0)
        self.assertEqual(len(self.mock.focus_requests), 1)

    def test_resume_by_id_honors_the_list_directory(self):
        _, wal = self.source()
        directory = self.workspace / "nested"
        directory.mkdir()
        target = directory / "selected.wal"
        target.write_bytes(wal.read_bytes())
        opts = ("--dir", directory)
        selected, = json.loads(self.cli("session", "list", *opts, "--json"))["sessions"]
        output = self.cli("session", "resume", selected["id"], *opts)
        self.assertIn(selected["path"], output)
        self.assertFalse((self.workspace / selected["id"]).exists())

    def interactive(self, args):
        # Use a real TTY so failure cannot be mistaken for a missing terminal.
        env = dict(self.env, TERM="xterm-256color", LANG="en_US.UTF-8")
        with patch.object(terminal, "ZBIT_BIN", binary):
            pty = terminal.PtySession(self.workspace, env, extra_args=args)
        try:
            pty.wait_for(lambda s: pty.proc.poll() is not None or "END_" in s.full_text(),
                         timeout=6, desc="argument rejection or model reply")
        finally:
            if pty.proc.poll() is None:
                pty.close_and_assert_clean()
            else:
                os.close(pty.master)
        return pty.proc.returncode, pty.screen.raw_bytes.decode(errors="replace")

    def reject_mode(self, flag, *, resume=None, interactive=False, shorthand=False):
        args = [flag]
        if resume:
            sid, _ = self.source()
            args += ["--resume", sid] if resume == "id" else ["--continue"]
        args.append("beta")

        def logs():
            return {p: p.read_bytes() for p in self.workspace.parent.rglob("*.wal*") if p.is_file()}

        before = logs()
        requests = len(self.mock.focus_requests)
        if interactive:
            code, message = self.interactive(args)
        else:
            result = self.process("-p" if shorthand else "run", *args)
            code, message = result.returncode, result.stderr
        self.assertEqual((code, len(self.mock.focus_requests) - requests, logs() != before),
                         (2, 0, False), "expected usage error, zero requests and unchanged session files")
        self.assertIn(flag, message)

    def test_no_save_resume(self):
        self.reject_mode("--no-save", resume="id")

    def test_no_save_continue_shorthand(self):
        self.reject_mode("--no-save", resume="latest", shorthand=True)

    def test_fork_without_source(self):
        self.reject_mode("--fork")

    def test_fork_resume(self):
        self.reject_mode("--fork", resume="id")

    def test_fork_continue(self):
        self.reject_mode("--fork", resume="latest")

    def test_interactive_no_save(self):
        self.reject_mode("--no-save", interactive=True)

    def test_interactive_no_save_resume(self):
        self.reject_mode("--no-save", interactive=True, resume="id")

    def test_interactive_fork(self):
        self.reject_mode("--fork", interactive=True, resume="id")


if __name__ == "__main__":
    binary = Path(sys.argv.pop(1)).resolve(strict=True)
    unittest.main(verbosity=2)
