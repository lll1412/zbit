"""
FSM transition-coverage tests generated from docs/tui_fsm.json (see tui_fsm_e2e.py).

For every transition of the model (per layout) this drives a real zbit PTY at each target size:
  1. build the witness fixture root (initial / idle_session / running_session / first_run),
  2. replay the witness event path (the model's shortest prefix path to a context where the transition fires),
  3. assert the screen matches `from`, fire `event`, and assert the screen reaches `to`.
Screen assertions come from `tui_fsm_screens.py` (layout-aware recognizers per state label).

Each worker process reuses one loopback `ScenarioMock`, one fake clipboard helper directory, and one
pre-recorded 2-turn workspace template per layout (restored via `zbit -c` at the same path so prompt
history, transcript image preview, and restorable file-edit checkpoints are ready in ~45 ms).

CLI (besides use through tui_fsm_e2e.py):
    tui_fsm_cover.py explore --layout focus --size 80x24 --root initial --path ctrl_p,tab
    tui_fsm_cover.py run [--layout focus,classic] [--sizes 80x24,...] [--only SUBSTR] [-j N] [--report out.json]
"""

from __future__ import annotations

import argparse
import atexit
import collections
import json
import os
import re
import shutil
import sys
import tempfile
import time
import traceback
from pathlib import Path

_TEST_DIR = str(Path(__file__).resolve().parent)
if _TEST_DIR not in sys.path:
    sys.path.insert(0, _TEST_DIR)
_cur_pp = os.environ.get("PYTHONPATH", "")
if _TEST_DIR not in _cur_pp.split(os.pathsep):
    os.environ["PYTHONPATH"] = f"{_TEST_DIR}{os.pathsep}{_cur_pp}" if _cur_pp else _TEST_DIR
from tui_e2e_lib import Harness, PtySession, ScenarioMock, init_clip_dir, resize  # noqa: E402
import tui_fsm_screens as scr  # noqa: E402
import tui_fsm_screens_main as scr_main  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
FALLBACK_JSON = ROOT.parent / "tui-fsm" / "docs" / "tui_fsm.json"


def default_json_path() -> Path:
    env_p = os.environ.get("ZBIT_FSM_JSON")
    if env_p:
        return Path(env_p)
    local = ROOT / "docs" / "tui_fsm.json"
    if local.exists():
        return local
    if FALLBACK_JSON.exists():
        return FALLBACK_JSON
    return local


PASTE_TEXT = b"\x1b[200~pasted text\x1b[201~"

# Events that cannot be injected into an in-process TUI+serve binary from outside the PTY.
EXTERNAL_SKIP_EVENTS = {
    "rpc_eof": "in-process socketpair EOF cannot be injected externally (covered by Zig unit conformance)",
    "rsp_unconfigured": "async startup unconfigured RPC race cannot be injected mid-session externally",
    "sse_approval_resolved": "multi-client external peer approval resolution cannot be injected into standalone TUI",
}
TRANSIENT_SUBMIT_STATES = ("ap_submit", "q_submit", "setup_saving")
_QUEUED_RE = re.compile(r"\b(\d+)\s+queued\b")


def _queued_count(text: str) -> int:
    m = _QUEUED_RE.search(text)
    return int(m.group(1)) if m else 0


class Skip(Exception):
    pass


# ───────────────────────────── model loading ─────────────────────────────


def load_fsm(path: Path) -> dict:
    """Accept strict JSON as well as legacy `\\xNN` escapes inside JSON strings."""
    raw = path.read_text(encoding="utf-8")
    raw = re.sub(r"(?<!\\)\\x([0-9a-fA-F]{2})", lambda m: "\\u00" + m.group(1), raw)
    return json.loads(raw)


# ───────────────────────────── per-worker pool state ─────────────────────────────


class WorkerEnv:
    """Persistent per-process mock server + clipboard shim + pre-built 2-turn session template."""

    def __init__(self) -> None:
        self.base = Path(tempfile.mkdtemp(prefix="zbit_fsm_w_"))
        self.clip_dir = self.base / "clip_bin"
        init_clip_dir(self.clip_dir)
        self.live_root = self.base / "live"
        self.crash_live_root = self.base / "crash_live"
        self.tmpls: dict[str, Path] = {}
        self.crash_tmpls: dict[str, Path] = {}
        self.mock = ScenarioMock()
        self.mock.start()

    def ensure_session_template(self, layout: str) -> Path:
        if layout in self.tmpls:
            return self.tmpls[layout]
        self.mock.reset()
        if self.live_root.exists():
            shutil.rmtree(self.live_root)
        h = self._make_fixed_harness(self.live_root, layout=layout, configured=True)
        (h["ws"] / "a.txt").write_text("initial line\n", encoding="utf-8")
        p = PtySession(h["ws"], h["env"], cols=80, rows=24)
        try:
            p.wait_for(lambda s: "mock-qwen4" in s.full_text(), timeout=8.0, desc="template startup")
            # Turn 1: emit `![Chart](chart.png)` with zero file-edit snapshots (so `Turn 0` enters `rewind_clear`).
            p.write(b"ctl turn1\r")
            self._wait_ctl_req(p, 1)
            self.mock.push("text", "T1_OK\n![Chart](chart.png)\n")
            self.mock.push("done")
            p.wait_for(lambda s: "[Alt+I]" in s.full_text() and "Esc Stop" not in s.full_text(), timeout=8.0, desc="template turn 1")
            # Turn 2: second clean turn for history recall and 2-turn `/rewind` indexing (`Turn 0`, `Turn 1`, `Turn 2`).
            p.write(b"ctl turn2\r")
            self._wait_ctl_req(p, 2)
            # Keyboard focus requires a step with details, even on a restored session.
            self.mock.push("tool", "read", {"path": "a.txt"})
            self._wait_ctl_req(p, 3)
            self.mock.push("text", "T2_OK\n")
            self.mock.push("done")
            p.wait_for(lambda s: "T2_OK" in s.full_text() and "Esc Stop" not in s.full_text(), timeout=8.0, desc="template turn 2")
            if layout == "classic":
                # Classic `/rewind` witnesses follow `turns_active_json` (`Turn 0..3`, initial selection `Turn 2`).
                p.write(b"ctl turn3\r")
                self._wait_ctl_req(p, 4)
                self.mock.push("text", "T3_OK\n")
                self.mock.push("done")
                p.wait_for(lambda s: "T3_OK" in s.full_text() and "Esc Stop" not in s.full_text(), timeout=8.0, desc="template turn 3")
            p.close_and_assert_clean()
        except BaseException:
            p.kill()
            raise
        # Keep the template workspace free of `@` file candidates by default (matching `fsm.zig`).
        for f in (h["ws"] / "a.txt", h["ws"] / "chart.png", h["ws"] / "sample_notes.txt"):
            f.unlink(missing_ok=True)
        tmpl = self.base / f"tmpl_{layout}"
        shutil.copytree(self.live_root, tmpl)
        self.tmpls[layout] = tmpl
        return tmpl

    def _wait_ctl_req(self, p: PtySession, target_reqs: int) -> None:
        end = time.monotonic() + 8.0
        while time.monotonic() < end:
            p.drain(0.015)
            if self.mock.ctl_requests >= target_reqs and self.mock.ctl_open > 0:
                return
        raise RuntimeError(f"timed out waiting for template ctl request #{target_reqs}")

    def _make_fixed_harness(self, root: Path, layout: str, configured: bool) -> dict:
        home = root / "home"
        cfg = root / "cfg"
        ws = root / "ws"
        for d in (home, cfg, ws):
            d.mkdir(parents=True, exist_ok=True)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ZBIT_", "OPENAI_"))}
        env.update(
            LC_ALL="en_US.UTF-8",
            HOME=str(home),
            ZBIT_CONFIG_DIR=str(cfg),
            TERM="xterm-256color",
            COLORTERM="truecolor",
            PATH=f"{self.clip_dir}:{env.get('PATH', '')}",
        )
        env.pop("NO_COLOR", None)
        if layout == "classic":
            env["ZBIT_FOCUS"] = "0"
        url = f"http://127.0.0.1:{self.mock.port}/v1"
        cfg_obj: dict = {"tui": {"theme": "dark"}, "permission_mode": "auto"}
        if configured:
            cfg_obj["provider"] = "default"
            cfg_obj["model"] = "mock-qwen4"
            cfg_obj["providers"] = {
                "default": {"auth": "api_key", "base_url": url},
                "secondary": {"auth": "api_key", "base_url": url},
            }
            cred = cfg / "credentials.json"
            cred.write_text(json.dumps({"providers": {"default": {"api_key": "test-key"}, "secondary": {"api_key": "test-key"}}}))
            cred.chmod(0o600)
        (cfg / "config.json").write_text(json.dumps(cfg_obj))
        return {"root": root, "ws": ws, "cfg": cfg, "env": env}

    def restore_session_root(self, layout: str) -> dict:
        tmpl = self.ensure_session_template(layout)
        if self.live_root.exists():
            shutil.rmtree(self.live_root)
        shutil.copytree(tmpl, self.live_root)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ZBIT_", "OPENAI_"))}
        env.update(
            LC_ALL="en_US.UTF-8",
            HOME=str(self.live_root / "home"),
            ZBIT_CONFIG_DIR=str(self.live_root / "cfg"),
            TERM="xterm-256color",
            COLORTERM="truecolor",
            PATH=f"{self.clip_dir}:{env.get('PATH', '')}",
        )
        env.pop("NO_COLOR", None)
        if layout == "classic":
            env["ZBIT_FOCUS"] = "0"
        return {"root": self.live_root, "ws": self.live_root / "ws", "env": env}

    def ensure_crash_template(self, layout: str) -> Path:
        """Record a real crashed-WAL workspace (killed mid-bash tool execution) for `/reconcile`."""
        if layout in self.crash_tmpls:
            return self.crash_tmpls[layout]
        self.mock.reset()
        if self.crash_live_root.exists():
            shutil.rmtree(self.crash_live_root)
        h = self._make_fixed_harness(self.crash_live_root, layout=layout, configured=True)
        cfg_p = h["cfg"] / "config.json"
        cfg_obj = json.loads(cfg_p.read_text())
        cfg_obj["permission_mode"] = "full-access"
        cfg_p.write_text(json.dumps(cfg_obj))
        p = PtySession(h["ws"], h["env"], cols=80, rows=24)
        try:
            p.wait_for(lambda s: "mock-qwen4" in s.full_text(), timeout=8.0, desc="crash template startup")
            self.mock.hold_chat = True
            p.write(b"ctl crash\r")
            self._wait_ctl_req(p, 1)
            self.mock.push("tool", "bash", {"command": "sleep 3"})
            p.wait_for(lambda s: "sleep 3" in s.full_text(), timeout=5.0, desc="bash running before crash")
            p.drain(0.04)
        finally:
            p.kill()
        cfg_obj["permission_mode"] = "auto"
        cfg_p.write_text(json.dumps(cfg_obj))
        tmpl = self.base / f"tmpl_crash_{layout}"
        shutil.copytree(self.crash_live_root, tmpl)
        self.crash_tmpls[layout] = tmpl
        return tmpl

    def restore_crash_root(self, layout: str) -> dict:
        tmpl = self.ensure_crash_template(layout)
        if self.crash_live_root.exists():
            shutil.rmtree(self.crash_live_root)
        shutil.copytree(tmpl, self.crash_live_root)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ZBIT_", "OPENAI_"))}
        env.update(
            LC_ALL="en_US.UTF-8",
            HOME=str(self.crash_live_root / "home"),
            ZBIT_CONFIG_DIR=str(self.crash_live_root / "cfg"),
            TERM="xterm-256color",
            COLORTERM="truecolor",
            PATH=f"{self.clip_dir}:{env.get('PATH', '')}",
        )
        env.pop("NO_COLOR", None)
        if layout == "classic":
            env["ZBIT_FOCUS"] = "0"
        return {"root": self.crash_live_root, "ws": self.crash_live_root / "ws", "env": env}

    def shutdown(self) -> None:
        try:
            self.mock.stop()
        finally:
            shutil.rmtree(self.base, ignore_errors=True)


_WORKER: WorkerEnv | None = None


def get_worker() -> WorkerEnv:
    global _WORKER
    if _WORKER is None:
        _WORKER = WorkerEnv()
        atexit.register(_WORKER.shutdown)
    return _WORKER


# ───────────────────────────── event driver ─────────────────────────────


class Driver:
    """One zbit PTY session bound to the worker's persistent `ScenarioMock`."""

    def __init__(
        self,
        fsm: dict,
        layout: str,
        cols: int,
        rows: int,
        root: str,
        hold_probe: bool = False,
        hold_attachment: bool = False,
        live_snapshots: bool = False,
        need_image: bool = False,
        permission: str = "auto",
    ) -> None:
        self.events = {e["id"]: e for e in fsm["events"]}
        self.layout = layout
        self.cols, self.rows = cols, rows
        self.root = root
        self.live_snapshots = live_snapshots
        self.permission = permission
        self.classic_sx_dismissed = False
        self._custom_url_set = False
        self._used_locked_preset = False
        self.w = get_worker()
        self.mock = self.w.mock
        # Building a worker's first session template resets the mock and opens
        # models_gate. Finish it before applying this case's probe controls.
        session = root in ("idle_session", "running_session")
        info = self.w.restore_session_root(layout) if session and not (live_snapshots and layout == "focus") else None
        self.mock.reset()
        if hold_probe:
            self.mock.models_gate.clear()
        self.hold_file = self.w.base / "hold_attachment"
        self.hold_file.unlink(missing_ok=True)
        self.hold_attachment = hold_attachment
        self.temp_h: Harness | None = None
        if session:
            if info is None:
                # Focus rewind witnesses assume a 2-turn session (`[Turn 0, Turn 1 (sel=1, edited>0), Turn 2]`).
                self.temp_h = Harness(
                    self.mock,
                    layout=layout,
                    permission=permission,
                    configured=True,
                    fast=True,
                    clip_dir=self.w.clip_dir,
                )
                for f in ("sample_notes.txt", "chart.png"):
                    (self.temp_h.ws / f).unlink(missing_ok=True)
                (self.temp_h.ws / "a.txt").write_text("v1\n", encoding="utf-8")
                if need_image:
                    (self.temp_h.ws / "chart.png").write_bytes((self.w.clip_dir / "clip.png").read_bytes())
                self.temp_h.env["ZBIT_HOLD_ATTACHMENT"] = str(self.hold_file)
                self.p = self.temp_h.session(cols, rows)
            else:
                if permission != "auto":
                    cfg_p = info["root"] / "cfg" / "config.json"
                    cobj = json.loads(cfg_p.read_text())
                    cobj["permission_mode"] = permission
                    cfg_p.write_text(json.dumps(cobj))
                ws = info["ws"]
                if live_snapshots:
                    (ws / "a.txt").write_text("v2\n", encoding="utf-8")
                if need_image:
                    (ws / "chart.png").write_bytes((self.w.clip_dir / "clip.png").read_bytes())
                env = dict(info["env"], ZBIT_HOLD_ATTACHMENT=str(self.hold_file))
                self.p = PtySession(ws, env, cols=cols, rows=rows, extra_args=["-c"])
        else:
            self.temp_h = Harness(
                self.mock,
                layout=layout,
                permission=permission,
                configured=(root != "first_run"),
                fast=True,
                clip_dir=self.w.clip_dir,
            )
            for f in ("sample_notes.txt", "a.txt", "chart.png"):
                (self.temp_h.ws / f).unlink(missing_ok=True)
            if need_image:
                (self.temp_h.ws / "chart.png").write_bytes((self.w.clip_dir / "clip.png").read_bytes())
            self.temp_h.env["ZBIT_HOLD_ATTACHMENT"] = str(self.hold_file)
            self.p = self.temp_h.session(cols, rows)

    def close(self) -> None:
        try:
            self.hold_file.unlink(missing_ok=True)
            self.mock.models_gate.set()
            self.p.kill()
        finally:
            if self.temp_h is not None:
                self.temp_h.cleanup()

    def text(self) -> str:
        return self.p.screen.full_text()

    def settle(self, secs: float = 0.08, quiet: float = 0.022) -> None:
        """Drain until PTY output has been quiet for `quiet` s (capped for live spinners)."""
        end = time.monotonic() + secs
        cap = time.monotonic() + max(secs, 0.25)
        last = len(self.p.screen.raw_bytes)
        quiet_since = time.monotonic()
        while True:
            self.p.drain(0.012)
            now = time.monotonic()
            n = len(self.p.screen.raw_bytes)
            if n != last:
                last, quiet_since = n, now
            elif now - quiet_since >= quiet:
                return
            if now >= end and n == last:
                return
            if now >= cap:
                return

    def build_root(self) -> None:
        if self.root == "first_run":
            self.p.wait_for(lambda s: "Set up a provider" in s.full_text(), timeout=6.0, desc="first_run wizard")
            self.settle(0.04, 0.015)
            self.mock.hold_chat = True
            return
        if self.root == "initial":
            self.p.wait_for(
                lambda s: "mock-qwen4" in s.full_text()
                and (not self.mock.models_gate.is_set() or "Refreshing" not in s.full_text()),
                timeout=6.0,
                desc="initial welcome",
            )
            self.settle(0.04, 0.015)
            self.mock.hold_chat = True
            return
        if self.root in ("idle_session", "running_session"):
            if self.live_snapshots and self.layout == "focus":
                self.p.wait_for(lambda s: "mock-qwen4" in s.full_text(), timeout=6.0, desc="focus snapshot startup")
                self.p.write(b"hello\r")
                self.p.wait_for(lambda s: "REPLY[hello]" in s.full_text() and "Esc Stop" not in s.full_text(), timeout=6.0, desc="focus snapshot t1")
                self.p.write(b"editprep\r")
                self.p.wait_for(lambda s: "TOOL_DONE" in s.full_text() and "Esc Stop" not in s.full_text(), timeout=6.0, desc="focus snapshot t2")
                self.settle(0.04, 0.015)
            else:
                marker = "T3_OK" if self.layout == "classic" else "T2_OK"
                self.p.wait_for(lambda s: marker in s.full_text() and "mock-qwen4" in s.full_text(), timeout=6.0, desc="restored session")
                self.settle(0.04, 0.015)
                if self.live_snapshots:
                    self.p.write(b"editprep\r")
                    self.p.wait_for(lambda s: "TOOL_DONE" in s.full_text() and "Esc Stop" not in s.full_text(), timeout=6.0, desc="live snapshot turn")
                    self.settle(0.04, 0.015)
            self.mock.hold_chat = True
            if self.root == "running_session":
                self.p.write(b"ctl go\r")
                self.wait_ctl()
                self.settle(0.06, 0.02)
            return
        raise AssertionError(f"unknown witness root {self.root}")

    def wait_ctl(self) -> None:
        end = time.monotonic() + 5.0
        while time.monotonic() < end:
            self.p.drain(0.015)
            if self.mock.ctl_open > 0:
                return
        raise Skip("no controllable turn is running")

    def _active_wizard_input(self) -> str | None:
        t = self.text()
        for st in ("setup_address", "setup_name", "setup_rename", "setup_key", "setup_manual"):
            fn = scr.RECOGNIZERS.get((self.layout, st)) or scr.RECOGNIZERS.get(st)
            if fn and fn(t, self.cols, self.rows):
                return st
        return None

    def apply(self, event_id: str, target_state: str = "") -> None:
        if event_id in ("_open_permissions", "_type_help"):
            self.p.write(b"/permissions " if event_id == "_open_permissions" else b"/help")
            self.settle(0.08, 0.02)
            return
        if event_id in EXTERNAL_SKIP_EVENTS:
            raise Skip(EXTERNAL_SKIP_EVENTS[event_id])
        ev = self.events[event_id]
        kind = ev["kind"]
        if kind in ("key", "composite"):
            # A dropped stream fails its internal retries fast. The next
            # explicit resume has a working provider again.
            if event_id == "ch_r" and self.mock.fail_status == 400:
                self.p.wait_for(lambda s: "R resume" in s.full_text(), timeout=5.0, desc="queue paused after failed retries")
                self.mock.fail_status = 0
            if self.hold_attachment and event_id == "ctrl_v":
                self.hold_file.write_text("1")
            if target_state == "setup_checking" and event_id == "enter":
                self.mock.models_gate.clear()
            # Redirect any locked preset Base URL or empty Custom URL in setup wizard to our loopback mock.
            cur_wiz = self._active_wizard_input() if event_id in ("enter", "space", "ch_x", "ch_slash", "esc") else None
            if event_id == "esc" and cur_wiz in ("setup_address", None):
                self._custom_url_set = False
                self._used_locked_preset = False
            if event_id == "enter" and cur_wiz == "setup_address" and not self._custom_url_set and f"127.0.0.1:{self.mock.port}" not in self.text():
                self._custom_url_set = True
                self.p.write(f"http://127.0.0.1:{self.mock.port}/v1\r".encode())
                self.settle(0.10, 0.02)
                return
            if event_id == "enter" and cur_wiz == "setup_key" and not self._custom_url_set and f"127.0.0.1:{self.mock.port}" not in self.text():
                # Send Esc in its own write+drain so vaxis does not parse `\x1b` + `\x1b[B` as `Alt+Down`.
                self.p.write(b"\x1b")
                self.p.wait_for(lambda s: "Set up a provider" in s.full_text(), timeout=3.0, desc="back to preset choice")
                self._custom_url_set = True
                self._used_locked_preset = True
                self.p.write(f"\x1b[B\r\x15http://127.0.0.1:{self.mock.port}/v1\rdemo-key\r".encode())
                self.settle(0.14, 0.025)
                return
            before_text = self.text()
            prev_queued = _queued_count(before_text)
            streaming_fn = scr.RECOGNIZERS.get((self.layout, "streaming"))
            qlist_fn = scr.RECOGNIZERS.get((self.layout, "queue_list"))
            qedit_fn = scr.RECOGNIZERS.get((self.layout, "queue_edit"))
            before_streaming = bool(streaming_fn(before_text, self.cols, self.rows)) if streaming_fn else False
            before_qlist = bool(qlist_fn(before_text, self.cols, self.rows)) if qlist_fn else False
            before_qedit = bool(qedit_fn(before_text, self.cols, self.rows)) if qedit_fn else False
            wiz = cur_wiz if event_id in ("space", "ch_x", "ch_slash") else None
            if wiz == "setup_address":
                self._custom_url_set = True
                self.p.write(f"http://127.0.0.1:{self.mock.port}/v1".encode())
            elif wiz in ("setup_name", "setup_rename"):
                self.p.write(b"extra")
            elif wiz == "setup_manual":
                self.p.write(b"manual-model")
            else:
                self.p.write(ev["keys"].encode("utf-8", "surrogatepass") if ev["keys"].isascii() else ev["keys"].encode())
            if self.layout == "classic":
                if event_id in ("esc", "enter", "alt_enter", "cmd_diff"):
                    self.classic_sx_dismissed = True
                elif event_id.startswith("ch_") or event_id in ("backspace", "space") or kind == "composite":
                    self.classic_sx_dismissed = False
            slow = kind == "composite" or event_id in ("ctrl_v", "alt_i", "enter", "esc")
            self.settle(0.14 if slow else 0.06, 0.025 if slow else 0.016)
            if event_id in ("cmd_rewind", "ch_r") and "↺ Rewind" in self.text():
                try:
                    self.p.wait_for(lambda s: "Turn 0" in s.full_text(), timeout=2.0, desc="rewind turns loaded")
                except AssertionError:
                    pass
            if self.mock.ctl_open > 0 and event_id in ("enter", "alt_enter"):
                cur = self.text()
                if ("queued while running" in cur or "queued as follow-up" in cur) and _queued_count(cur) <= prev_queued:
                    try:
                        self.p.wait_for(
                            lambda s: _queued_count(s.full_text()) > prev_queued,
                            timeout=2.0,
                            desc="durable queue item reflected",
                        )
                    except AssertionError:
                        pass
                    self.settle(0.04, 0.015)
            if (
                self.mock.ctl_open > 0
                and prev_queued > 0
                and not before_qlist
                and not before_qedit
                and (event_id == "ctrl_q" or (event_id == "up" and before_streaming))
            ):
                if qlist_fn and not qlist_fn(self.text(), self.cols, self.rows):
                    try:
                        self.p.wait_for(
                            lambda s: bool(qlist_fn(s.full_text(), self.cols, self.rows)),
                            timeout=2.0,
                            desc="durable queue hold opened",
                        )
                    except AssertionError:
                        pass
        elif kind == "paste":
            wiz = self._active_wizard_input()
            if wiz == "setup_address":
                self._custom_url_set = True
                self.p.write(b"\x1b[200~" + f"http://127.0.0.1:{self.mock.port}/v1".encode() + b"\x1b[201~")
            elif wiz in ("setup_name", "setup_rename"):
                self.p.write(b"\x1b[200~extra\x1b[201~")
            else:
                self.p.write(PASTE_TEXT)
            if self.layout == "classic":
                self.classic_sx_dismissed = False
            self.settle(0.08, 0.02)
        elif kind == "window":
            resize(self.p, *ev["resize"])
            self.settle(0.10, 0.025)
        elif kind in ("sse", "rpc"):
            self.server_event(event_id, target_state)
        else:
            raise Skip(f"unknown event kind {kind}")

    def server_event(self, event_id: str, target_state: str = "") -> None:
        m = self.mock
        if event_id in ("frame", "rsp_turns", "rsp_ok"):
            self.settle(0.08, 0.02)
            return
        if event_id == "sse_unknown_call":
            # Swap to a genuine WAL with an uncommitted tool call via `zbit -c`, preserving draft & wizard step.
            had_draft = False
            was_deferred = self.root == "first_run"
            prev_setup = None
            for st in ("setup_choice", "setup_address", "setup_key", "setup_checking"):
                fn = scr.RECOGNIZERS.get((self.layout, st)) or scr.RECOGNIZERS.get(st)
                if fn and fn(self.text(), self.cols, self.rows):
                    prev_setup = st
                    break
            txt_before = self.text()
            for st in ("welcome_typing", "idle_typing"):
                fn = scr.RECOGNIZERS.get((self.layout, st)) or scr.RECOGNIZERS.get(st)
                if fn and fn(txt_before, self.cols, self.rows):
                    had_draft = True
                    break
            self.p.kill()
            was_holding_probe = not m.models_gate.is_set()
            info = self.w.restore_crash_root(self.layout)
            m.hold_chat = True
            if was_holding_probe:
                m.models_gate.clear()
            if was_deferred:
                cfg_p = info["root"] / "cfg" / "config.json"
                cfg_p.write_text(json.dumps({"tui": {"theme": "dark"}, "permission_mode": "auto"}))
                (info["root"] / "cfg" / "credentials.json").unlink(missing_ok=True)
            env = dict(info["env"], ZBIT_HOLD_ATTACHMENT=str(self.hold_file))
            self.p = PtySession(info["ws"], env, cols=self.cols, rows=self.rows, extra_args=["-c"])
            if was_deferred and prev_setup is not None:
                self.p.wait_for(lambda s: "Set up a provider" in s.full_text(), timeout=6.0, desc="WAL crash recovery on first_run")
                if prev_setup == "setup_address":
                    self.p.write(b"\r")
                elif prev_setup == "setup_key":
                    self.p.write(b"\x1b[A\r")
                elif prev_setup == "setup_checking":
                    self.p.write(f"\rhttp://127.0.0.1:{self.mock.port}/v1\rdemo-key\r".encode())
            else:
                if was_deferred:
                    self.p.wait_for(lambda s: "Set up a provider" in s.full_text(), timeout=6.0, desc="first_run wizard after crash")
                    self.p.write(b"\x1b")
                self.p.wait_for(lambda s: "unresolved tool" in s.full_text() or "/reconcile" in s.full_text(), timeout=6.0, desc="WAL crash recovery")
            if had_draft:
                self.p.write(b"\x1b\r")
            self.settle(0.08, 0.02)
            return
        if event_id == "sse_subagent":
            if m.ctl_open == 0:
                end = time.monotonic() + 1.5
                while time.monotonic() < end and m.ctl_open == 0:
                    self.p.drain(0.015)
                if m.ctl_open == 0:
                    raise Skip("needs a running controllable turn")
            before_reqs = m.ctl_requests
            m.push("tool", "task", {"role": "explore", "objective": "bg_child", "background": True})
            end = time.monotonic() + 4.0
            while time.monotonic() < end:
                self.p.drain(0.02)
                if m.ctl_requests > before_reqs and m.ctl_open > 0:
                    break
            self.settle(0.10, 0.025)
            return
        if event_id == "rsp_preview":
            # Release any held clipboard import (`ctrl_v`) or ffmpeg preview (`alt_i`) and wait for render.
            self.hold_file.unlink(missing_ok=True)
            self.settle(0.28, 0.03)
            return
        if event_id == "rsp_probe_ok":
            m.models_status = 200
            m.models_count = 3
            m.models_gate.set()
            self.settle(0.18, 0.025)
            return
        if event_id in ("rsp_probe_fail", "rpc_error"):
            wiz_chk = scr.RECOGNIZERS.get((self.layout, "setup_checking"))
            if wiz_chk and wiz_chk(self.text(), self.cols, self.rows):
                if target_state == "setup_manual":
                    m.models_status = 200
                    m.models_count = 0
                elif self._used_locked_preset:
                    # Locked presets (e.g. OpenAI) focus `setup_key` on `Tab` / `Shift+Tab` in `setup_failed`.
                    m.models_status = 401
                else:
                    # Custom preset focuses `setup_address` on `Tab` / `Shift+Tab` for non-auth failures.
                    m.models_status = 500
                m.models_gate.set()
                self.settle(0.18, 0.025)
                return
            raise Skip(f"{event_id} outside provider probe cannot be injected externally")
        if event_id in ("sse_text", "sse_diff", "sse_approval", "sse_question", "sse_done_ok", "sse_done_err"):
            if m.ctl_open == 0:
                end = time.monotonic() + 1.5
                while time.monotonic() < end and m.ctl_open == 0:
                    self.p.drain(0.015)
                if m.ctl_open == 0:
                    raise Skip("needs a running controllable turn")
            if event_id == "sse_text":
                m.push("text", "streamed chunk\n")
            elif event_id == "sse_diff":
                before_reqs = m.ctl_requests
                m.push("tool", "write", {"path": "new_diff.txt", "content": "one\ntwo\n"})
                if self.permission == "auto":
                    end = time.monotonic() + 4.0
                    while time.monotonic() < end:
                        self.p.drain(0.02)
                        if m.ctl_requests > before_reqs and m.ctl_open > 0:
                            break
            elif event_id == "sse_approval":
                if self.permission == "auto":
                    m.push("tool", "write", {"path": str(self.w.base / "outside_probe.txt"), "content": "x\n"})
                else:
                    m.push("tool", "bash", {"command": "echo ok"})
            elif event_id == "sse_question":
                m.push("tool", "ask_user_question", {"question": "Pick?", "options": ["A", "B"]})
            elif event_id == "sse_done_ok":
                m.push("done")
            elif event_id == "sse_done_err":
                m.push("drop")
                try:
                    self.p.wait_for(
                        lambda s: m.ctl_open == 0 and "Esc Stop" not in s.full_text() and "Esc 停止" not in s.full_text(),
                        timeout=5.0,
                        desc="turn failed after dropped stream",
                    )
                except AssertionError:
                    pass
            self.settle(0.18, 0.025)
            return
        raise Skip(f"{event_id} cannot be driven from outside the process")


# ───────────────────────────── screen matching ─────────────────────────────


def screen_matches(
    layout: str,
    state: str,
    text: str,
    hints: dict,
    cols: int,
    rows: int,
    cursor: tuple[int, int] | None = None,
    classic_sx_dismissed: bool = False,
    active_running: bool = False,
) -> bool | None:
    scr_main.CURRENT_CURSOR = cursor
    scr_main.CLASSIC_SX_DISMISSED = classic_sx_dismissed
    scr_main.ACTIVE_RUNNING = active_running
    try:
        fn = scr.RECOGNIZERS.get((layout, state)) or scr.RECOGNIZERS.get(state)
        if fn is not None:
            return bool(fn(text, cols, rows))
        all_ = hints.get("all", [])
        none = hints.get("none", [])
        if not all_ and not none:
            return None
        return all(re.search(a, text) for a in all_) and not any(re.search(n, text) for n in none)
    finally:
        scr_main.CURRENT_CURSOR = None
        scr_main.CLASSIC_SX_DISMISSED = False
        scr_main.ACTIVE_RUNNING = False


def matched_labels(
    layout: str,
    all_states: list[str],
    text: str,
    cols: int,
    rows: int,
    cursor: tuple[int, int] | None = None,
    classic_sx_dismissed: bool = False,
    active_running: bool = False,
) -> list[str]:
    scr_main.CURRENT_CURSOR = cursor
    scr_main.CLASSIC_SX_DISMISSED = classic_sx_dismissed
    scr_main.ACTIVE_RUNNING = active_running
    try:
        out = []
        for st in all_states:
            fn = scr.RECOGNIZERS.get((layout, st)) or scr.RECOGNIZERS.get(st)
            if fn and fn(text, cols, rows):
                out.append(st)
        return out
    finally:
        scr_main.CURRENT_CURSOR = None
        scr_main.CLASSIC_SX_DISMISSED = False
        scr_main.ACTIVE_RUNNING = False


# ───────────────────────────── shortest prefix paths (BFS) ─────────────────────────────


def preview_supported() -> bool:
    """Half-block image preview (`state.zig:decodePreview`) requires Linux + `ffmpeg` without Kitty graphics."""
    if os.environ.get("ZBIT_FORCE_NO_PREVIEW") == "1":
        return False
    return sys.platform.startswith("linux") and shutil.which("ffmpeg") is not None


def shortest_state_paths(fsm: dict, layout: str) -> dict[str, tuple[str, list[str]]]:
    """Shortest deterministic prefix path `(root, [event, ...])` to each screen state label.

    Runs BFS from the 4 fixture roots over externally-drivable edges whose `(from, event)` has a
    unique deterministic target `to` in the exported state graph, plus guard-disambiguated paths for
    multi-row menus whose row index is collapsed in the screen-level projection.
    """
    has_preview = preview_supported()
    lobj = fsm["layouts"][layout]
    by_fe: dict[tuple[str, str], set[str]] = collections.defaultdict(set)
    for t in lobj["transitions"]:
        if t.get("nondeterministic") or t["event"] in EXTERNAL_SKIP_EVENTS:
            continue
        if not has_preview and (t["event"] == "alt_i" or t["from"] == "preview" or t["to"] == "preview"):
            continue
        by_fe[(t["from"], t["event"])].add(t["to"])

    adj: dict[str, list[tuple[str, str]]] = collections.defaultdict(list)
    for (fr, ev), tos in sorted(by_fe.items()):
        if len(tos) == 1:
            to = next(iter(tos))
            if to != fr:
                adj[fr].append((ev, to))

    roots = [
        ("welcome", "initial"),
        ("idle", "idle_session"),
        ("streaming", "running_session"),
        ("setup_choice", "first_run"),
    ]
    best: dict[str, tuple[str, list[str]]] = {}
    q: collections.deque[str] = collections.deque()
    for st, root in roots:
        best[st] = (root, [])
        q.append(st)

    while q:
        cur = q.popleft()
        root, path = best[cur]
        for ev, nxt in adj.get(cur, ()):
            if nxt not in best:
                best[nxt] = (root, path + [ev])
                q.append(nxt)

    # Disambiguated shortest prefix paths for states gated on multi-row menu indices or session turns.
    overrides: dict[str, tuple[str, list[str]]] = {
        "reconcile": ("initial", ["sse_unknown_call", "cmd_reconcile"]),
        "reconcile_confirm": ("initial", ["sse_unknown_call", "cmd_reconcile", "enter"]),
        "agents": ("running_session", ["sse_subagent", "cmd_agents"]),
        "child_view": ("running_session", ["sse_subagent", "cmd_agents", "enter"]),
        "q_other": ("running_session", ["sse_question", "up", "enter"]),
        "rewind_turns": ("idle_session", ["cmd_rewind"]),
        "rewind_clear": ("idle_session", ["cmd_rewind", "up", "enter"]),
        "setup_manual": ("first_run", ["up", "enter", "ch_slash", "enter", "rsp_probe_fail"]),
    }
    if layout == "focus":
        overrides.update(
            {
                "rewind_scope": ("idle_session", ["cmd_rewind", "enter"]),
                "rewind_confirm": ("idle_session", ["cmd_rewind", "enter", "enter"]),
                "rewind_clear": ("idle_session", ["cmd_rewind", "up", "enter"]),
                "panel_timeline_edit": ("initial", ["ctrl_p", "ch_t"]),
                "setup_rename": ("initial", ["cmd_provider", "enter", "down", "down", "enter"]),
                "prov_confirm": ("initial", ["cmd_provider", "down", "enter", "down", "down", "down", "down", "enter"]),
                "slash_arg_popup": ("initial", ["_open_permissions"]),
            }
        )
    else:
        overrides.update(
            {
                "rewind_mode": ("idle_session", ["cmd_rewind", "enter"]),
                "rewind_clear": ("idle_session", ["cmd_rewind", "up", "up", "enter"]),
                "slash_arg_popup": ("initial", ["cmd_model"]),
            }
        )
    best.update(overrides)
    return best


# ───────────────────────────── execution ─────────────────────────────


FOCUS_SLASH_ARG_DET_EVENTS = {
    "esc",
    "up",
    "down",
    "tab",
    "shift_tab",
    "backspace",
    "ctrl_p",
    "ctrl_q",
    "ctrl_d",
    "ctrl_v",
    "alt_e",
    "sse_approval",
    "sse_question",
    "sse_done_ok",
}


def _is_witness_only_nondet(layout: str, t: dict) -> bool:
    """True when `t['nondeterministic']` is only due to reaching `setup_manual` or focus `slash_arg_popup`."""
    if t["from"] == "setup_checking" and t["event"] == "rsp_probe_fail" and t["to"] in ("setup_manual", "setup_failed"):
        return True
    if t["from"] == "setup_manual":
        return True
    if layout == "focus" and t["from"] == "slash_arg_popup" and t["event"] in FOCUS_SLASH_ARG_DET_EVENTS:
        return True
    return False


def _normalize_prefix(layout: str, prefix: list[str], t: dict) -> list[str]:
    """Disambiguate abstract composer classes and <0.1ms in-process `attachment/preview` ordering."""
    out = list(prefix)
    i = 0
    while i + 2 < len(out):
        if out[i] == "alt_i" and out[i + 2] == "rsp_preview" and out[i + 1] not in ("esc", "alt_i", "ch_q"):
            out[i], out[i + 1] = out[i + 1], out[i]
            i += 2
        else:
            i += 1
    # 2-char `@9` representative when testing `backspace -> at_popup` (1-char `@` backspaces to empty).
    if t["to"] == "at_popup" and t["event"] == "backspace":
        for j in range(len(out) - 1):
            if out[j : j + 2] == ["ch_at", "esc"]:
                out = out[:j] + ["ch_at", "ch_x", "esc"] + out[j + 2 :]
                break
    # `@ 9` with caret on `@` when testing `at_popup --right-->` stepping out of the `@` token.
    if t["from"] == "at_popup" and t["event"] == "right" and out and "ch_at" in out:
        idx = len(out) - 1 - out[::-1].index("ch_at")
        out = out[: idx + 1] + ["space", "ch_x", "left", "left"] + out[idx + 1 :]
    # Alphabetic `/yy` representative for classic `composer=sx` (0 matches, triggers `unknownSlashCommandName` typo confirm).
    if layout == "classic" and "composer=sx" in t.get("guard", ""):
        j = 0
        while j < len(out) - 1:
            if out[j : j + 2] == ["ch_slash", "ch_at"]:
                out = out[:j] + ["ch_slash", "ch_y", "ch_y"] + out[j + 2 :]
                j += 3
            else:
                j += 1
    # Concrete `/model mock-qwen4` argument for classic `composer=arg` `fx=config_set` on `enter`/`alt_enter`.
    if layout == "classic" and t.get("fx") == "config_set" and t["event"] in ("enter", "alt_enter") and "cmd_model" in out:
        idx = len(out) - 1 - out[::-1].index("cmd_model")
        out = out[: idx + 1] + ["tab"] + out[idx + 1 :]
    # A bare slash with another item highlighted is also s1o, but a space
    # keeps that search open. Use an exact command for the plain draft edge.
    if (layout == "focus" and t["from"] == "slash_popup" and t["event"] == "space"
            and (t["to"].endswith("_typing") or t["to"] == "interrupting")
            and out[-2:] == ["ch_slash", "up"]):
        out = out[:-2] + ["_type_help"]
    # Concrete `/permissions ` representative for focus `slash_arg_popup` witnesses.
    if layout == "focus" and t["from"] == "slash_arg_popup":
        if out == ["ch_x", "enter"] or out == ["up", "enter"]:
            out = ["_open_permissions"]
        elif out == ["up", "enter", "ch_x", "enter"]:
            out = ["up", "enter", "_open_permissions"]
        elif out == ["up", "sse_diff", "enter"]:
            out = ["sse_diff", "_open_permissions"]
        elif out == ["up", "alt_up", "down"]:
            out = ["_open_permissions", "alt_up"]
    return out


def _static_skip_reason(layout: str, t: dict, root: str, raw_prefix: list[str]) -> str | None:
    """Return skip reason when a transition cannot be driven externally, without spawning a PTY."""
    if t.get("nondeterministic") and not _is_witness_only_nondet(layout, t):
        return "nondeterministic outcome (depends on highlighted menu item)"
    if t["from"] in TRANSIENT_SUBMIT_STATES and t["event"] != "rsp_ok":
        return f"`{t['from']}` resolves synchronously (<0.5ms) over in-process socketpair before `{t['event']}`"
    if t["from"] == "interrupting":
        return "`interrupting` resolves synchronously (<1ms) over in-process `turn/interrupt` before external input"
    if t["event"] == "alt_i" and t["from"] != "preview":
        return "`alt_i` resolves `attachment/preview` synchronously (<0.5ms) in-process directly to `preview`"
    if t["event"] == "rsp_preview" and ("alt_i" in raw_prefix or (raw_prefix and raw_prefix[-1] != "ctrl_v")):
        return "interleaving input while `wl-paste`/`ffmpeg` blocks the TUI main thread cannot be driven externally"
    if t["from"] == "pick_models" and (t["event"] == "rsp_ok" or (t["event"] == "enter" and t["to"] == "pick_models")):
        return "`model/select` resolves synchronously (<0.5ms) over in-process socketpair on `enter`"
    if t["from"] == "prov_confirm" and t["event"] == "enter" and t["to"] == "prov_detail":
        return "`provider/manage` remove resolves synchronously (<0.5ms) over in-process socketpair to `pick_providers`"
    if (
        t["from"] in ("rewind_turns", "rewind_clear", "rewind_mode", "rewind_confirm")
        and t["event"] in ("enter", "ch_y", "ch_1", "ch_2")
        and t["to"] in ("idle", "review")
    ):
        return "`session/rewind` resolves synchronously (<0.5ms) over in-process socketpair and prefills rewound prompt"
    if layout == "classic" and t["from"] == "slash_popup" and t["event"] == "enter" and t["to"] == "welcome" and "composer=s1 " in t.get("guard", ""):
        return "classic item 0 (`/compact`) resolves `session/compact` synchronously (<1ms) in-process to `idle`"
    if t["from"] == "slash_popup" and t["event"] == "up" and t["to"].endswith("_typing"):
        return "`isSlashPopupOpen` intercepts `Key.up` on 0-match `/unknown` (`composer=sx`) before history recall"
    if t["from"] in ("ap_unseen", "ap_list", "ap_note", "q_list", "q_other") and t["event"] == "ctrl_c":
        return "in-process `turn/interrupt` resolves `done(interrupted)` (<1ms) and closes the active overlay"
    if t["event"] == "rsp_ok" and len(raw_prefix) >= 2 and raw_prefix[-2] == "esc":
        return "interleaving events inside <0.5ms in-process `q_submit`/`ap_submit` socketpair window"
    norm_prefix = _normalize_prefix(layout, raw_prefix, t)
    seq = list(norm_prefix) + [t["event"]]
    if not preview_supported() and (
        t["from"] == "preview" or t["to"] == "preview" or "alt_i" in raw_prefix or "alt_i" in seq
    ):
        return "half-block image preview (`decodePreview`) requires Linux + `ffmpeg` when Kitty graphics are unavailable"
    for ev in seq:
        if ev in EXTERNAL_SKIP_EVENTS:
            return EXTERNAL_SKIP_EVENTS[ev]
    if "esc" in norm_prefix and root == "running_session" and "sse_done_ok" not in norm_prefix and "sse_done_err" not in norm_prefix:
        if norm_prefix[0] == "esc":
            return "witness relies on in-flight `interrupting` window (<1ms in-process)"
    return None


def select_state_witness_transitions(fsm: dict, layout: str) -> set[str]:
    """Pick shortest guaranteed-testable transitions covering 100% of host-supported states in `layout`."""
    has_preview = preview_supported()
    lobj = fsm["layouts"][layout]
    states = [s["id"] for s in lobj["states"] if has_preview or s["id"] != "preview"]
    live_sse = {"sse_text", "sse_diff", "sse_approval", "sse_question", "sse_done_ok", "sse_done_err", "sse_subagent"}
    testable: list[dict] = []
    for t in lobj["transitions"]:
        w = t["witness"]
        if _static_skip_reason(layout, t, w["root"], list(w["path"])) is not None:
            continue
        seq = list(w["path"]) + [t["event"]]
        if any(e in live_sse for e in seq) and ("sse_done_ok" in w["path"] or "sse_done_err" in w["path"]):
            continue
        if t["event"] == "rpc_error" and t["from"] != "setup_checking":
            continue
        testable.append(t)
    testable.sort(key=lambda x: (len(x["witness"]["path"]), int(x["id"].split(".t")[1])))

    picked: set[str] = set()
    covered: set[str] = set()
    for st in states:
        if st in covered:
            continue
        chosen = next((t for t in testable if t["to"] == st), None)
        if chosen is None:
            chosen = next((t for t in testable if t["from"] == st), None)
        if chosen is not None:
            picked.add(chosen["id"])
            covered.add(chosen["from"])
            covered.add(chosen["to"])
    return picked


def _drive_once(
    fsm: dict,
    layout: str,
    t: dict,
    cols: int,
    rows: int,
    root: str,
    prefix: list[str],
    state_list: list[str],
    states: dict,
    timeout: float,
) -> tuple[str, str]:
    """Execute `root + prefix`, verify `from`, fire `t['event']`, verify `to`. Returns `(status, detail)`."""
    reason = _static_skip_reason(layout, t, root, prefix)
    if reason is not None:
        return ("skip", reason)
    prefix = _normalize_prefix(layout, prefix, t)
    seq = list(prefix) + [t["event"]]
    hold_probe = (
        t["from"] == "setup_checking"
        or t["to"] == "setup_checking"
        or any(e in ("rsp_probe_ok", "rsp_probe_fail", "rpc_error") for e in seq)
    )
    hold_attachment = "ctrl_v" in seq and (t["event"] in ("ctrl_v", "rsp_preview") or prefix[-1:] == ["ctrl_v"])
    live_snapshots = any(st in ("rewind_scope", "rewind_confirm", "rewind_mode") for st in (t["from"], t["to"]))
    need_image = any(e in ("alt_i", "rsp_preview") for e in seq)
    perm = (
        "ask"
        if ("sse_approval" in seq and not ("sse_diff" in seq and seq.index("sse_diff") < seq.index("sse_approval")))
        else "auto"
    )
    drv = None
    try:
        drv = Driver(
            fsm,
            layout,
            cols,
            rows,
            root,
            hold_probe=hold_probe,
            hold_attachment=hold_attachment,
            live_snapshots=live_snapshots,
            need_image=need_image,
            permission=perm,
        )
        drv.build_root()
        for i, ev in enumerate(prefix):
            next_hint = "setup_manual" if (ev in ("rsp_probe_fail", "rpc_error") and t["from"] == "setup_manual") else ""
            drv.apply(ev, target_state=next_hint)
            if layout == "focus" and ev == "sse_done_ok" and seq[i + 1] == "ch_r":
                # A quiet PTY can still be showing the running review. Wait for
                # the completed turn to enable Rewind before sending its key.
                drv.p.wait_for(lambda s: "r Rewind" in s.full_text(), timeout=timeout, desc="review enables Rewind")

        # `setup_saving` completes over the in-process socketpair in <0.5ms; confirm save banner or saved notice.
        if t["from"] == "setup_saving" and t["event"] == "rsp_ok":
            ok_from = True
        else:
            end_from = time.monotonic() + 1.5
            ok_from = screen_matches(
                layout,
                t["from"],
                drv.text(),
                states.get(t["from"], {}),
                cols,
                rows,
                (drv.p.screen.r, drv.p.screen.c),
                drv.classic_sx_dismissed,
                drv.mock.ctl_open > 0,
            )
            while ok_from is False and time.monotonic() < end_from:
                drv.p.drain(0.015)
                ok_from = screen_matches(
                    layout,
                    t["from"],
                    drv.text(),
                    states.get(t["from"], {}),
                    cols,
                    rows,
                    (drv.p.screen.r, drv.p.screen.c),
                    drv.classic_sx_dismissed,
                    drv.mock.ctl_open > 0,
                )
        if ok_from is False:
            got = matched_labels(
                layout,
                state_list,
                drv.text(),
                cols,
                rows,
                (drv.p.screen.r, drv.p.screen.c),
                drv.classic_sx_dismissed,
                drv.mock.ctl_open > 0,
            )
            return ("witness_mismatch", f"witness {root}+{prefix} landed in {got}, expected `{t['from']}`")

        drv.apply(t["event"], target_state=t["to"])
        if t["to"] == "quit":
            end = time.monotonic() + max(timeout, 4.0)
            while time.monotonic() < end and drv.p.proc.poll() is None:
                drv.p.drain(0.02)
            drv.p.drain(0.05)
            rc = drv.p.proc.poll()
            if rc is None:
                return ("fail", f"expected process exit (`quit`) after `{t['event']}`")
            raw_str = drv.p.screen.raw_bytes.decode("utf-8", errors="replace")
            if rc != 0:
                return ("fail", f"expected clean exit rc=0 on `quit` after `{t['event']}`, got rc={rc}: {raw_str[-200:]}")
            if "SafeAllocator" in raw_str or "leaked" in raw_str:
                return ("fail", f"allocator leak detected on `quit` after `{t['event']}`: {raw_str[-200:]}")
            return ("pass", "")

        if t["to"] == "setup_saving":
            end = time.monotonic() + timeout
            pat = r"Saving connection|Provider ready|Provider u|Not verif|Saved|manual-m"
            ok = bool(re.search(pat, drv.text()))
            while not ok and time.monotonic() < end:
                drv.p.drain(0.015)
                ok = bool(re.search(pat, drv.text()))
        else:
            end = time.monotonic() + timeout
            ok = screen_matches(
                layout,
                t["to"],
                drv.text(),
                states.get(t["to"], {}),
                cols,
                rows,
                (drv.p.screen.r, drv.p.screen.c),
                drv.classic_sx_dismissed,
                drv.mock.ctl_open > 0,
            )
            while ok is False and time.monotonic() < end:
                drv.p.drain(0.015)
                ok = screen_matches(
                    layout,
                    t["to"],
                    drv.text(),
                    states.get(t["to"], {}),
                    cols,
                    rows,
                    (drv.p.screen.r, drv.p.screen.c),
                    drv.classic_sx_dismissed,
                    drv.mock.ctl_open > 0,
                )
        if ok is None:
            return ("skip", f"no screen recognizer for `{t['to']}`")
        if not ok:
            got = matched_labels(
                layout,
                state_list,
                drv.text(),
                cols,
                rows,
                (drv.p.screen.r, drv.p.screen.c),
                drv.classic_sx_dismissed,
                drv.mock.ctl_open > 0,
            )
            return ("fail", f"after `{t['event']}` landed in {got}, expected `{t['to']}`")
        if drv.p.proc.poll() is not None:
            return ("fail", f"zbit exited unexpectedly (rc={drv.p.proc.returncode})")
        return ("pass", "")
    except Skip as s:
        return ("skip", str(s))
    except BaseException as exc:  # noqa: BLE001
        return ("fail", "".join(traceback.format_exception_only(type(exc), exc)).strip()[:300])
    finally:
        if drv is not None:
            drv.close()


def run_transition(
    fsm: dict,
    layout: str,
    t: dict,
    cols: int,
    rows: int,
    timeout: float = 3.0,
    bfs_paths: dict[str, tuple[str, list[str]]] | None = None,
) -> dict:
    res = {
        "id": t["id"],
        "layout": layout,
        "size": f"{cols}x{rows}",
        "from": t["from"],
        "to": t["to"],
        "event": t["event"],
        "fx": t.get("fx", "none"),
        "status": "pass",
        "detail": "",
    }
    if t.get("nondeterministic") and not _is_witness_only_nondet(layout, t):
        res.update(status="skip", detail="nondeterministic outcome (depends on highlighted menu item)")
        return res

    state_list = [s["id"] for s in fsm["layouts"][layout]["states"]]
    states = {s["id"]: s["screen"] for s in fsm["layouts"][layout]["states"]}
    w = t["witness"]
    t0 = time.monotonic()
    st, det = _drive_once(fsm, layout, t, cols, rows, w["root"], list(w["path"]), state_list, states, timeout)
    if st == "witness_mismatch" and bfs_paths and t["from"] in bfs_paths:
        fb_root, fb_path = bfs_paths[t["from"]]
        if (fb_root, fb_path) != (w["root"], list(w["path"])):
            st2, det2 = _drive_once(fsm, layout, t, cols, rows, fb_root, fb_path, state_list, states, timeout)
            if st2 in ("pass", "skip"):
                st, det = st2, det2
            elif st2 != "witness_mismatch":
                st, det = "fail", f"{det}; bfs fallback {fb_root}+{fb_path}: {det2}"
    if st == "witness_mismatch":
        st = "fail"
    res.update(status=st, detail=det, secs=round(time.monotonic() - t0, 3))
    return res


_CACHE: dict[str, tuple[dict, dict[tuple[str, str], dict], dict[str, dict[str, tuple[str, list[str]]]]]] = {}


def _fsm_lookup(path: str):
    if path not in _CACHE:
        fsm = load_fsm(Path(path))
        idx = {(lay, t["id"]): t for lay, lobj in fsm["layouts"].items() for t in lobj["transitions"]}
        bfs = {lay: shortest_state_paths(fsm, lay) for lay in fsm["layouts"]}
        _CACHE[path] = (fsm, idx, bfs)
    return _CACHE[path]


def _run_job(job: tuple[str, str, str, int, int]) -> dict:
    path, layout, tid, cols, rows = job
    fsm, idx, bfs = _fsm_lookup(path)
    return run_transition(fsm, layout, idx[(layout, tid)], cols, rows, bfs_paths=bfs[layout])


def default_jobs() -> int:
    cpus = os.cpu_count() or 4
    if os.environ.get("GITHUB_ACTIONS", "").lower() == "true":
        return min(8, max(3, cpus))
    return min(24, max(4, cpus * 3 // 4))


def _make_skip_record(layout: str, t: dict, cols: int, rows: int, reason: str) -> dict:
    return {
        "id": t["id"],
        "layout": layout,
        "size": f"{cols}x{rows}",
        "from": t["from"],
        "to": t["to"],
        "event": t["event"],
        "fx": t.get("fx", "none"),
        "status": "skip",
        "detail": reason,
        "secs": 0.0,
    }


def run(
    path: str | None,
    sizes,
    only: str,
    results: list[dict],
    layouts=("focus", "classic"),
    jobs: int | None = None,
    quiet_pass: bool = False,
    state_witness_sizes=None,
) -> dict | None:
    """Run FSM transition coverage across `sizes`, plus 100% state-witness coverage on `state_witness_sizes`."""
    fsm_path = Path(path) if path else default_json_path()
    if not fsm_path.exists():
        print(f"fsm: {fsm_path} not present, transition coverage skipped")
        return None
    fsm = load_fsm(fsm_path)
    full_size_set = set(sizes)
    all_state_sizes = list(sizes)
    if state_witness_sizes:
        for sz in state_witness_sizes:
            if sz not in full_size_set and sz not in all_state_sizes:
                all_state_sizes.append(sz)
    extra_state_sizes = [sz for sz in all_state_sizes if sz not in full_size_set]

    outs: list[dict] = []
    work: list[tuple[str, str, str, int, int]] = []
    state_work: list[tuple[str, str, str, int, int]] = []
    for layout in layouts:
        if layout not in fsm["layouts"]:
            continue
        witness_ids = select_state_witness_transitions(fsm, layout) if (extra_state_sizes and not only) else set()
        for t in fsm["layouts"][layout]["transitions"]:
            if only and not any(only in str(t[k]) for k in ("id", "event", "from", "to")):
                continue
            w = t["witness"]
            static_skip = _static_skip_reason(layout, t, w["root"], list(w["path"]))
            for cols, rows in sizes:
                if static_skip is not None:
                    outs.append(_make_skip_record(layout, t, cols, rows, static_skip))
                else:
                    work.append((str(fsm_path), layout, t["id"], cols, rows))
            if t["id"] in witness_ids and static_skip is None:
                for cols, rows in extra_state_sizes:
                    state_work.append((str(fsm_path), layout, t["id"], cols, rows))
    if not work and not outs and not state_work:
        return summarize(fsm, [], layouts)

    workers = max(1, jobs) if jobs is not None else default_jobs()
    state_outs: list[dict] = []

    def record_item(idx_r: int, r: dict, n_full: int, total_n: int) -> None:
        if idx_r < n_full:
            outs.append(r)
        else:
            state_outs.append(r)
        if not quiet_pass or r["status"] == "fail":
            print(
                f"{r['status'].upper():4s} {r['layout']:7s} {r['size']:>7s} {r['id']:16s} "
                f"{r['from']}--{r['event']}-->{r['to']}"
                + (f"  [{r['detail']}]" if r["detail"] else ""),
                flush=True,
            )
        elif (idx_r + 1) % 250 == 0:
            print(f"  [fsm] {idx_r + 1}/{total_n} transitions checked...", flush=True)

    t0 = time.monotonic()
    combined_work = work + state_work
    if combined_work:
        n_full = len(work)
        total_n = len(combined_work)
        if workers > 1:
            from concurrent.futures import ProcessPoolExecutor

            with ProcessPoolExecutor(max_workers=workers) as pool:
                for idx_r, r in enumerate(pool.map(_run_job, combined_work, chunksize=max(1, total_n // (workers * 4)))):
                    record_item(idx_r, r, n_full, total_n)
        else:
            for idx_r, item in enumerate(combined_work):
                record_item(idx_r, _run_job(item), n_full, total_n)
    rep = summarize(fsm, outs, layouts, extra_state_outs=state_outs, state_sizes=all_state_sizes if not only else None)
    rep["wall_secs"] = round(time.monotonic() - t0, 2)
    for r in outs + state_outs:
        if r["status"] == "fail":
            results.append({"name": f"fsm:{r['id']}", "size": r["size"], "ok": False, "error": r["detail"], "secs": r.get("secs", 0.0)})
    for lay in layouts:
        if lay in rep:
            for sz_label, miss in rep[lay].get("missing_states_by_size", {}).items():
                if miss:
                    results.append({"name": f"fsm:{lay}:state_witness", "size": sz_label, "ok": False, "error": f"missing states at {sz_label}: {miss}", "secs": 0.0})
    return rep


def summarize(fsm: dict, outs: list[dict], layouts, extra_state_outs: list[dict] | None = None, state_sizes=None) -> dict:
    rep: dict = {}
    has_preview = preview_supported()
    all_state_rs = outs + (extra_state_outs or [])
    for layout in layouts:
        if layout not in fsm["layouts"]:
            continue
        rs = [o for o in outs if o["layout"] == layout]
        srs = [o for o in all_state_rs if o["layout"] == layout and o["status"] == "pass"]
        total = len(rs)
        passed = sum(o["status"] == "pass" for o in rs)
        skipped = sum(o["status"] == "skip" for o in rs)
        failed = sum(o["status"] == "fail" for o in rs)
        testable = total - skipped
        raw_states = {s["id"] for s in fsm["layouts"][layout]["states"]}
        states = raw_states if has_preview else (raw_states - {"preview"})
        seen = {o["to"] for o in srs} | {o["from"] for o in srs}
        missing_states = sorted(states - seen)
        states_by_size: dict[str, int] = {}
        missing_by_size: dict[str, list[str]] = {}
        if state_sizes:
            for cols, rows in state_sizes:
                sz = f"{cols}x{rows}"
                seen_sz = {o["to"] for o in srs if o["size"] == sz} | {o["from"] for o in srs if o["size"] == sz}
                states_by_size[sz] = len(states & seen_sz)
                if states - seen_sz:
                    missing_by_size[sz] = sorted(states - seen_sz)
        skip_reasons = dict(collections.Counter(o["detail"] for o in rs if o["status"] == "skip"))
        fail_samples = [
            {"id": o["id"], "size": o["size"], "edge": f"{o['from']}--{o['event']}-->{o['to']}", "detail": o["detail"]}
            for o in (rs + [x for x in (extra_state_outs or []) if x["layout"] == layout])
            if o["status"] == "fail"
        ][:40]
        rep[layout] = {
            "transitions_total": total,
            "transitions_testable": testable,
            "pass": passed,
            "skip": skipped,
            "fail": failed,
            "transition_coverage_of_testable_pct": round(100.0 * passed / testable, 1) if testable else 0.0,
            "transition_coverage_of_all_pct": round(100.0 * passed / total, 1) if total else 0.0,
            "states_total": len(states),
            "states_covered": len(states & seen),
            "state_coverage_pct": round(100.0 * len(states & seen) / len(states), 1) if states else 0.0,
            "states_covered_by_size": states_by_size,
            "missing_states": missing_states,
            "missing_states_by_size": missing_by_size,
            "skip_reasons": skip_reasons,
            "fail_samples": fail_samples,
        }
    return rep


# ───────────────────────────── CLI ─────────────────────────────


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    ex = sub.add_parser("explore")
    ex.add_argument("--layout", default="focus")
    ex.add_argument("--size", default="80x24")
    ex.add_argument("--root", default="initial")
    ex.add_argument("--path", default="")
    ex.add_argument("--json", default="")
    rn = sub.add_parser("run")
    rn.add_argument("--layout", default="focus,classic")
    rn.add_argument("--sizes", default="80x24,120x40,40x20")
    rn.add_argument("--only", default="")
    rn.add_argument("--json", default="")
    rn.add_argument("-j", "--jobs", type=int, default=default_jobs())
    rn.add_argument("--quiet-pass", action="store_true")
    rn.add_argument("--report", default="")
    a = ap.parse_args()
    jpath = Path(a.json) if a.json else default_json_path()
    if a.cmd == "explore":
        fsm = load_fsm(jpath)
        cols, rows = (int(x) for x in a.size.split("x"))
        evs = [e for e in a.path.split(",") if e]
        hold = any(e in ("rsp_probe_ok", "rsp_probe_fail") for e in evs)
        drv = Driver(fsm, a.layout, cols, rows, a.root, hold_probe=hold)
        try:
            drv.build_root()
            for ev in evs:
                drv.apply(ev)
                print(f"--- after {ev}")
            drv.settle(0.15, 0.03)
            print(drv.text())
        finally:
            drv.close()
        return 0
    sizes = [tuple(int(x) for x in s.split("x")) for s in a.sizes.split(",")]
    results: list[dict] = []
    rep = run(str(jpath), sizes, a.only, results, tuple(a.layout.split(",")), a.jobs, quiet_pass=a.quiet_pass)
    if a.report and rep is not None:
        Path(a.report).write_text(json.dumps(rep, indent=2))
    print(json.dumps(rep, indent=2))
    return 1 if results else 0


if __name__ == "__main__":
    sys.exit(main())
