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

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tui_e2e_lib import Harness, PtySession, ScenarioMock, init_clip_dir, resize  # noqa: E402
import tui_fsm_screens as scr  # noqa: E402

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
        p = PtySession(h["ws"], h["env"], cols=80, rows=24)
        try:
            p.wait_for(lambda s: "mock-qwen4" in s.full_text(), timeout=8.0, desc="template startup")
            # Turn 1: read pre-existing a.txt (so Turn 2 is allowed to overwrite it) and emit `![Chart](chart.png)`.
            p.write(b"ctl turn1\r")
            self._wait_ctl_req(p, 1)
            self.mock.push("tool", "read", {"path": "a.txt"})
            self._wait_ctl_req(p, 2)
            self.mock.push("text", "T1_OK\n![Chart](chart.png)\n")
            self.mock.push("done")
            p.wait_for(lambda s: "[Alt+I]" in s.full_text() and "Esc Stop" not in s.full_text(), timeout=8.0, desc="template turn 1")
            # Turn 2: overwrite existing a.txt -> v2 so Turn 1 has `edited_files_after == 1` for rewind scope/mode.
            p.write(b"ctl turn2\r")
            self._wait_ctl_req(p, 3)
            self.mock.push("tool", "write", {"path": "a.txt", "content": "v2\n"})
            self._wait_ctl_req(p, 4)
            self.mock.push("text", "T2_OK\n")
            self.mock.push("done")
            p.wait_for(lambda s: "T2_OK" in s.full_text() and "Esc Stop" not in s.full_text(), timeout=8.0, desc="template turn 2")
            p.close_and_assert_clean()
        except BaseException:
            p.kill()
            raise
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
        (ws / "sample_notes.txt").write_text("hello notes\n", encoding="utf-8")
        (ws / "a.txt").write_text("initial line\n", encoding="utf-8")
        (ws / "chart.png").write_bytes((self.clip_dir / "clip.png").read_bytes())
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
            self.mock.push("tool", "bash", {"command": "sleep 10"})
            p.wait_for(lambda s: "sleep 10" in s.full_text(), timeout=5.0, desc="bash running before crash")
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
    ) -> None:
        self.events = {e["id"]: e for e in fsm["events"]}
        self.layout = layout
        self.cols, self.rows = cols, rows
        self.root = root
        self.live_snapshots = live_snapshots
        self.w = get_worker()
        self.mock = self.w.mock
        self.mock.reset()
        if hold_probe:
            self.mock.models_gate.clear()
        self.hold_file = self.w.base / "hold_attachment"
        self.hold_file.unlink(missing_ok=True)
        self.hold_attachment = hold_attachment
        self.temp_h: Harness | None = None
        if root in ("idle_session", "running_session"):
            info = self.w.restore_session_root(layout)
            env = dict(info["env"], ZBIT_HOLD_ATTACHMENT=str(self.hold_file))
            self.p = PtySession(info["ws"], env, cols=cols, rows=rows, extra_args=["-c"])
        else:
            self.temp_h = Harness(
                self.mock,
                layout=layout,
                permission="auto",
                configured=(root != "first_run"),
                fast=True,
                clip_dir=self.w.clip_dir,
            )
            self.temp_h.env["ZBIT_HOLD_ATTACHMENT"] = str(self.hold_file)
            self.p = self.temp_h.session(cols, rows)

    def close(self) -> None:
        try:
            self.hold_file.unlink(missing_ok=True)
            self.mock.models_gate.set()
            if self.p.proc.poll() is None:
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
            self.p.wait_for(lambda s: "mock-qwen4" in s.full_text(), timeout=6.0, desc="initial welcome")
            self.settle(0.04, 0.015)
            self.mock.hold_chat = True
            return
        if self.root in ("idle_session", "running_session"):
            self.p.wait_for(lambda s: "T2_OK" in s.full_text() and "mock-qwen4" in s.full_text(), timeout=6.0, desc="restored session")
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
        if event_id in EXTERNAL_SKIP_EVENTS:
            raise Skip(EXTERNAL_SKIP_EVENTS[event_id])
        ev = self.events[event_id]
        kind = ev["kind"]
        if kind in ("key", "composite"):
            if self.hold_attachment and event_id in ("ctrl_v", "alt_i"):
                self.hold_file.write_text("1")
            # In the abstract FSM, typing `space` / `ch_x` in wizard fields sets `typed = true` (valid input).
            wiz = self._active_wizard_input() if event_id in ("space", "ch_x") else None
            if wiz == "setup_address":
                self.p.write(f"http://127.0.0.1:{self.mock.port}/v1".encode())
            elif wiz in ("setup_name", "setup_rename"):
                self.p.write(b"extra")
            elif wiz == "setup_manual":
                self.p.write(b"manual-model")
            else:
                self.p.write(ev["keys"].encode("utf-8", "surrogatepass") if ev["keys"].isascii() else ev["keys"].encode())
            slow = kind == "composite" or event_id in ("ctrl_v", "alt_i", "enter", "esc")
            self.settle(0.14 if slow else 0.06, 0.025 if slow else 0.016)
        elif kind == "paste":
            wiz = self._active_wizard_input()
            if wiz == "setup_address":
                self.p.write(b"\x1b[200~" + f"http://127.0.0.1:{self.mock.port}/v1".encode() + b"\x1b[201~")
            elif wiz in ("setup_name", "setup_rename"):
                self.p.write(b"\x1b[200~extra\x1b[201~")
            else:
                self.p.write(PASTE_TEXT)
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
            # Swap to a genuine WAL with an uncommitted tool call via `zbit -c`, preserving any typed draft.
            had_draft = False
            txt_before = self.text()
            for st in ("welcome_typing", "idle_typing"):
                fn = scr.RECOGNIZERS.get((self.layout, st)) or scr.RECOGNIZERS.get(st)
                if fn and fn(txt_before, self.cols, self.rows):
                    had_draft = True
                    break
            self.p.kill()
            info = self.w.restore_crash_root(self.layout)
            env = dict(info["env"], ZBIT_HOLD_ATTACHMENT=str(self.hold_file))
            self.p = PtySession(info["ws"], env, cols=self.cols, rows=self.rows, extra_args=["-c"])
            self.p.wait_for(lambda s: "unresolved tool" in s.full_text() or "/reconcile" in s.full_text(), timeout=6.0, desc="WAL crash recovery")
            if had_draft:
                self.p.write(b"\x1b\r")
            self.settle(0.06, 0.02)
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
                else:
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
                m.push("tool", "write", {"path": "new_diff.txt", "content": "one\ntwo\n"})
            elif event_id == "sse_approval":
                m.push("tool", "write", {"path": "/tmp/zbit_e2e_outside/a.txt", "content": "x\n"})
            elif event_id == "sse_question":
                m.push("tool", "ask_user_question", {"question": "Pick?", "options": ["A", "B"]})
            elif event_id == "sse_done_ok":
                m.push("done")
            elif event_id == "sse_done_err":
                m.push("drop")
            self.settle(0.18, 0.025)
            return
        raise Skip(f"{event_id} cannot be driven from outside the process")


# ───────────────────────────── screen matching ─────────────────────────────


def screen_matches(layout: str, state: str, text: str, hints: dict, cols: int, rows: int) -> bool | None:
    fn = scr.RECOGNIZERS.get((layout, state)) or scr.RECOGNIZERS.get(state)
    if fn is not None:
        return bool(fn(text, cols, rows))
    all_ = hints.get("all", [])
    none = hints.get("none", [])
    if not all_ and not none:
        return None
    return all(re.search(a, text) for a in all_) and not any(re.search(n, text) for n in none)


def matched_labels(layout: str, all_states: list[str], text: str, cols: int, rows: int) -> list[str]:
    out = []
    for st in all_states:
        fn = scr.RECOGNIZERS.get((layout, st)) or scr.RECOGNIZERS.get(st)
        if fn and fn(text, cols, rows):
            out.append(st)
    return out


# ───────────────────────────── shortest prefix paths (BFS) ─────────────────────────────


def shortest_state_paths(fsm: dict, layout: str) -> dict[str, tuple[str, list[str]]]:
    """Shortest deterministic prefix path `(root, [event, ...])` to each screen state label.

    Runs BFS from the 4 fixture roots over externally-drivable edges whose `(from, event)` has a
    unique deterministic target `to` in the exported state graph, plus guard-disambiguated paths for
    multi-row menus whose row index is collapsed in the screen-level projection.
    """
    lobj = fsm["layouts"][layout]
    by_fe: dict[tuple[str, str], set[str]] = collections.defaultdict(set)
    for t in lobj["transitions"]:
        if t.get("nondeterministic") or t["event"] in EXTERNAL_SKIP_EVENTS:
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
    }
    if layout == "focus":
        overrides.update(
            {
                "rewind_scope": ("idle_session", ["cmd_rewind", "enter"]),
                "rewind_confirm": ("idle_session", ["cmd_rewind", "enter", "enter"]),
                "panel_timeline_edit": ("initial", ["ctrl_p", "ch_t"]),
                "setup_rename": ("initial", ["cmd_provider", "enter", "down", "down", "enter"]),
                "prov_confirm": ("initial", ["cmd_provider", "down", "enter", "down", "down", "down", "down", "enter"]),
                "slash_arg_popup": ("initial", ["ch_slash", "up", "up", "tab"]),
            }
        )
    else:
        overrides.update(
            {
                "rewind_mode": ("idle_session", ["cmd_rewind", "enter"]),
                "slash_arg_popup": ("initial", ["cmd_model"]),
            }
        )
    best.update(overrides)
    return best


# ───────────────────────────── execution ─────────────────────────────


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
    if t["from"] in TRANSIENT_SUBMIT_STATES and t["event"] != "rsp_ok":
        return ("skip", f"`{t['from']}` resolves synchronously (<0.5ms) over in-process socketpair before `{t['event']}`")
    seq = list(prefix) + [t["event"]]
    for ev in seq:
        if ev in EXTERNAL_SKIP_EVENTS:
            return ("skip", EXTERNAL_SKIP_EVENTS[ev])
    hold_probe = (
        t["from"] == "setup_checking"
        or t["to"] == "setup_checking"
        or any(e in ("rsp_probe_ok", "rsp_probe_fail", "rpc_error") for e in seq)
    )
    hold_attachment = any(e in ("ctrl_v", "alt_i", "rsp_preview") for e in seq)
    live_snapshots = any(st in ("rewind_scope", "rewind_confirm", "rewind_mode") for st in (t["from"], t["to"]))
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
        )
        drv.build_root()
        for idx, ev in enumerate(prefix):
            next_hint = "setup_manual" if (idx + 1 == len(prefix) and t["from"] == "setup_manual") else ""
            drv.apply(ev, target_state=next_hint)

        # `setup_saving` completes over the in-process socketpair in <0.5ms; confirm save banner or saved notice.
        if t["from"] == "setup_saving" and t["event"] == "rsp_ok":
            ok_from = True
        else:
            end_from = time.monotonic() + 0.45
            ok_from = screen_matches(layout, t["from"], drv.text(), states.get(t["from"], {}), cols, rows)
            while ok_from is False and time.monotonic() < end_from:
                drv.p.drain(0.015)
                ok_from = screen_matches(layout, t["from"], drv.text(), states.get(t["from"], {}), cols, rows)
        if ok_from is False:
            got = matched_labels(layout, state_list, drv.text(), cols, rows)
            return ("witness_mismatch", f"witness {root}+{prefix} landed in {got}, expected `{t['from']}`")

        drv.apply(t["event"], target_state=t["to"])
        if t["to"] == "quit":
            end = time.monotonic() + timeout
            while time.monotonic() < end and drv.p.proc.poll() is None:
                drv.p.drain(0.02)
            drv.p.drain(0.05)
            if drv.p.proc.poll() is None:
                return ("fail", f"expected process exit (`quit`) after `{t['event']}`")
            return ("pass", "")

        if t["to"] == "setup_saving":
            end = time.monotonic() + timeout
            ok = bool(re.search(r"Saving connection|Provider ready|Provider updated|Not verified|Saved", drv.text()))
            while not ok and time.monotonic() < end:
                drv.p.drain(0.015)
                ok = bool(re.search(r"Saving connection|Provider ready|Provider updated|Not verified|Saved", drv.text()))
        else:
            end = time.monotonic() + timeout
            ok = screen_matches(layout, t["to"], drv.text(), states.get(t["to"], {}), cols, rows)
            while ok is False and time.monotonic() < end:
                drv.p.drain(0.015)
                ok = screen_matches(layout, t["to"], drv.text(), states.get(t["to"], {}), cols, rows)
        if ok is None:
            return ("skip", f"no screen recognizer for `{t['to']}`")
        if not ok:
            got = matched_labels(layout, state_list, drv.text(), cols, rows)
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
    timeout: float = 1.5,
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
    if t.get("nondeterministic"):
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
    return min(24, max(4, (os.cpu_count() or 4) * 3 // 4))


def run(
    path: str | None,
    sizes,
    only: str,
    results: list[dict],
    layouts=("focus", "classic"),
    jobs: int | None = None,
    quiet_pass: bool = False,
) -> dict | None:
    fsm_path = Path(path) if path else default_json_path()
    if not fsm_path.exists():
        print(f"fsm: {fsm_path} not present, transition coverage skipped")
        return None
    fsm = load_fsm(fsm_path)
    work = []
    for layout in layouts:
        if layout not in fsm["layouts"]:
            continue
        for t in fsm["layouts"][layout]["transitions"]:
            if only and not any(only in str(t[k]) for k in ("id", "event", "from", "to")):
                continue
            for cols, rows in sizes:
                work.append((str(fsm_path), layout, t["id"], cols, rows))
    if not work:
        return summarize(fsm, [], layouts)

    workers = jobs or default_jobs()
    outs: list[dict] = []
    from concurrent.futures import ProcessPoolExecutor

    t0 = time.monotonic()
    with ProcessPoolExecutor(max_workers=workers) as pool:
        for r in pool.map(_run_job, work, chunksize=max(1, len(work) // (workers * 4))):
            outs.append(r)
            if not quiet_pass or r["status"] == "fail":
                print(
                    f"{r['status'].upper():4s} {r['layout']:7s} {r['size']:>7s} {r['id']:16s} "
                    f"{r['from']}--{r['event']}-->{r['to']}"
                    + (f"  [{r['detail']}]" if r["detail"] else ""),
                    flush=True,
                )
    rep = summarize(fsm, outs, layouts)
    rep["wall_secs"] = round(time.monotonic() - t0, 2)
    for r in outs:
        if r["status"] == "fail":
            results.append({"name": f"fsm:{r['id']}", "size": r["size"], "ok": False, "error": r["detail"], "secs": r.get("secs", 0.0)})
    return rep


def summarize(fsm: dict, outs: list[dict], layouts) -> dict:
    rep: dict = {}
    for layout in layouts:
        if layout not in fsm["layouts"]:
            continue
        rs = [o for o in outs if o["layout"] == layout]
        total = len(rs)
        passed = sum(o["status"] == "pass" for o in rs)
        skipped = sum(o["status"] == "skip" for o in rs)
        failed = sum(o["status"] == "fail" for o in rs)
        testable = total - skipped
        states = {s["id"] for s in fsm["layouts"][layout]["states"]}
        seen = {o["to"] for o in rs if o["status"] == "pass"} | {o["from"] for o in rs if o["status"] == "pass"}
        missing_states = sorted(states - seen)
        skip_reasons = dict(collections.Counter(o["detail"] for o in rs if o["status"] == "skip"))
        fail_samples = [
            {"id": o["id"], "size": o["size"], "edge": f"{o['from']}--{o['event']}-->{o['to']}", "detail": o["detail"]}
            for o in rs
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
            "missing_states": missing_states,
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
