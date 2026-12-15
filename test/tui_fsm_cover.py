"""
FSM transition-coverage tests generated from docs/tui_fsm.json (see tui_fsm_e2e.py).

For every transition of the model (per layout) this drives a real zbit PTY:
  1. build the witness fixture root (initial / idle_session / running_session / first_run),
  2. replay the witness event path (the model's shortest path to a context where the transition fires),
  3. assert the screen is the transition's `from` state, fire its event, assert the `to` state.
Screen assertions come from tui_fsm_screens.py (regex recognizers per state label).

Transitions that cannot be driven from outside the process (internal RPC responses, nondeterministic
menu-dependent outcomes) are reported as "skipped" with a reason and counted against coverage.

CLI (besides use through tui_fsm_e2e.py):
    tui_fsm_cover.py explore --layout focus --size 80x24 --root initial --path ctrl_p,tab
        prints the screen after executing the path (for writing recognizers)
    tui_fsm_cover.py run [--layout focus,classic] [--sizes 80x24,...] [--only SUBSTR] [-j N]
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
import traceback
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tui_e2e_lib import Harness, PtySession, ScenarioMock, resize  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_JSON = Path(os.environ.get("ZBIT_FSM_JSON") or ROOT / "docs" / "tui_fsm.json")
PASTE_TEXT = b"\x1b[200~pasted text\x1b[201~"


# ───────────────────────────── model loading ─────────────────────────────


def load_fsm(path: Path) -> dict:
    """The model export uses python-style `\\xNN` escapes inside JSON strings; accept both forms."""
    raw = path.read_text(encoding="utf-8")
    raw = re.sub(r"(?<!\\)\\x([0-9a-fA-F]{2})", lambda m: "\\u00" + m.group(1), raw)
    return json.loads(raw)


# ───────────────────────────── event drivers ─────────────────────────────


class Driver:
    """One zbit PTY session plus the controllable mock, executing model events."""

    def __init__(self, fsm: dict, layout: str, cols: int, rows: int, root: str) -> None:
        self.events = {e["id"]: e for e in fsm["events"]}
        self.layout = layout
        self.cols, self.rows = cols, rows
        self.root = root
        self.mock = ScenarioMock()
        self.mock.start()
        first_run = root == "first_run"
        self.h = Harness(self.mock, layout=layout, permission="auto", configured=not first_run)
        if first_run:
            self.mock.models_delay = 1.2  # keep the provider probe in flight so `setup_checking` is observable
        args = None
        self.p = self.h.session(cols, rows, args)
        self.skip_reason = ""

    # lifecycle -------------------------------------------------------------
    def close(self, ok: bool) -> None:
        try:
            if self.p.proc.poll() is None:
                self.p.kill()
        finally:
            self.mock.stop()
            self.h.cleanup()

    # screen ----------------------------------------------------------------
    def text(self) -> str:
        return self.p.screen.full_text()

    def settle(self, secs: float = 0.2, quiet: float = 0.09) -> None:
        """Drain until the terminal output has been quiet for `quiet` s (at most `secs` + quiet)."""
        end = time.monotonic() + secs
        last = len(self.p.screen.raw_bytes)
        quiet_since = time.monotonic()
        while True:
            self.p.drain(0.02)
            now = time.monotonic()
            n = len(self.p.screen.raw_bytes)
            if n != last:
                last, quiet_since = n, now
            elif now - quiet_since >= quiet:
                return
            if now >= end and n == last:
                return
            if now > end + 1.0:
                return  # busy animation (spinner): give up waiting for silence

    def wait_start(self) -> None:
        self.p.wait_for(lambda s: "mock-qwen4" in s.full_text() or "Set up a provider" in s.full_text()
                        or "provider" in s.full_text().lower(), timeout=10.0, desc="startup frame")
        self.p.drain(0.2)

    # roots -----------------------------------------------------------------
    def build_root(self) -> None:
        self.wait_start()
        if self.root == "initial" or self.root == "first_run":
            return
        if self.root == "idle_session":
            self.p.write(b"hello\r")
            self.p.wait_for(lambda s: "REPLY[hello]" in s.full_text(), timeout=10.0, desc="first turn reply")
            self.p.wait_for(lambda s: "Esc Stop" not in s.full_text(), timeout=10.0, desc="turn finished")
            self.settle(0.3)
        elif self.root == "running_session":
            self.p.write(b"ctl go\r")
            self.wait_ctl()
            self.settle(0.3)
        else:
            raise AssertionError(f"unknown witness root {self.root}")

    def wait_ctl(self) -> None:
        end = time.monotonic() + 8.0
        while time.monotonic() < end:
            self.p.drain(0.05)
            if self.mock.ctl_open > 0:
                return
        raise Skip("no controllable turn is running")

    # events ----------------------------------------------------------------
    def apply(self, event_id: str) -> None:
        ev = self.events[event_id]
        kind = ev["kind"]
        if kind in ("key", "composite"):
            self.p.write(ev["keys"].encode("utf-8", "surrogatepass") if ev["keys"].isascii() else ev["keys"].encode())
        elif kind == "paste":
            self.p.write(PASTE_TEXT)
        elif kind == "window":
            resize(self.p, *ev["resize"])
        elif kind in ("sse", "rpc"):
            self.server_event(event_id)
        else:
            raise Skip(f"unknown event kind {kind}")
        self.settle(0.15)

    def server_event(self, event_id: str) -> None:
        m = self.mock
        if event_id in ("frame", "rsp_turns", "rsp_preview"):
            return  # produced by the TUI itself (render / its own request); settle() lets it happen
        if event_id == "rsp_probe_ok":
            m.models_status = 200
            return self.settle(1.6)
        if event_id == "rsp_probe_fail":
            m.models_status = 500
            return self.settle(1.6)
        if event_id in ("sse_text", "sse_diff", "sse_approval", "sse_question", "sse_done_ok", "sse_done_err"):
            if m.ctl_open == 0:
                raise Skip("needs a running controllable turn")
            if event_id == "sse_text":
                m.push("text", "streamed chunk\n")
            elif event_id == "sse_diff":
                m.push("tool", "write", {"path": "a.txt", "content": "one\ntwo\n"})
            elif event_id == "sse_approval":
                m.push("tool", "write", {"path": "/tmp/zbit_e2e_outside/a.txt", "content": "x\n"})
            elif event_id == "sse_question":
                m.push("tool", "ask_user_question", {"question": "Pick?", "options": ["A", "B"]})
            elif event_id == "sse_done_ok":
                m.push("done")
            elif event_id == "sse_done_err":
                m.push("drop")
            return
        raise Skip(f"{event_id} cannot be driven from outside the process")


class Skip(Exception):
    pass


# ───────────────────────────── screen recognizers ─────────────────────────────


def screen_matches(layout: str, state: str, text: str, hints: dict, cols: int, rows: int) -> bool | None:
    """True/False, or None when no recognizer exists for the state."""
    try:
        import tui_fsm_screens as scr
    except ImportError:  # pragma: no cover
        scr = None
    fn = getattr(scr, "RECOGNIZERS", {}).get((layout, state)) or getattr(scr, "RECOGNIZERS", {}).get(state) if scr else None
    if fn is not None:
        return bool(fn(text, cols, rows))
    all_ = hints.get("all", [])
    none = hints.get("none", [])
    if not all_ and not none:
        return None
    return all(re.search(a, text) for a in all_) and not any(re.search(n, text) for n in none)


# ───────────────────────────── execution ─────────────────────────────


def run_transition(fsm: dict, layout: str, t: dict, cols: int, rows: int, timeout: float = 5.0) -> dict:
    res = {"id": t["id"], "layout": layout, "size": f"{cols}x{rows}", "from": t["from"], "to": t["to"],
           "event": t["event"], "status": "pass", "detail": ""}
    if t.get("nondeterministic"):
        res.update(status="skip", detail="nondeterministic outcome (depends on highlighted menu item)")
        return res
    states = {s["id"]: s["screen"] for s in fsm["layouts"][layout]["states"]}
    w = t["witness"]
    drv = None
    t0 = time.monotonic()
    try:
        drv = Driver(fsm, layout, cols, rows, w["root"])
        drv.build_root()
        for ev in w["path"]:
            drv.apply(ev)
        ok = screen_matches(layout, t["from"], drv.text(), states.get(t["from"], {}), cols, rows)
        if ok is False:
            raise AssertionError(f"witness context is not `{t['from']}`")
        drv.apply(t["event"])
        end = time.monotonic() + timeout
        ok = None
        while time.monotonic() < end:
            drv.p.drain(0.05)
            ok = screen_matches(layout, t["to"], drv.text(), states.get(t["to"], {}), cols, rows)
            if ok is not False:
                break
        if ok is None:
            res.update(status="skip", detail=f"no screen recognizer for `{t['to']}`")
        elif not ok:
            raise AssertionError(f"expected state `{t['to']}` after `{t['event']}`")
        if drv.p.proc.poll() is not None and t["to"] != "quit":
            raise AssertionError(f"zbit exited (rc={drv.p.proc.returncode})")
    except Skip as s:
        res.update(status="skip", detail=str(s))
    except BaseException as exc:  # noqa: BLE001
        res.update(status="fail", detail="".join(traceback.format_exception_only(type(exc), exc)).strip()[:300])
        if drv is not None:
            res["screen"] = drv.text()
    finally:
        if drv is not None:
            drv.close(res["status"] == "pass")
    res["secs"] = round(time.monotonic() - t0, 2)
    return res


def _run_job(job):
    path, layout, tid, cols, rows = job
    fsm = _fsm_cache(path)
    t = next(x for x in fsm["layouts"][layout]["transitions"] if x["id"] == tid)
    return run_transition(fsm, layout, t, cols, rows)


_CACHE: dict = {}


def _fsm_cache(path: str) -> dict:
    if path not in _CACHE:
        _CACHE[path] = load_fsm(Path(path))
    return _CACHE[path]


def run(path: str | None, sizes, only: str, results: list[dict], layouts=("focus", "classic"), jobs: int = 4) -> dict | None:
    fsm_path = Path(path) if path else DEFAULT_JSON
    if not fsm_path.exists():
        print(f"fsm: {fsm_path} not present, transition coverage skipped")
        return None
    fsm = load_fsm(fsm_path)
    work = []
    for layout in layouts:
        for t in fsm["layouts"][layout]["transitions"]:
            if only and only not in t["id"] and only not in t["event"] and only not in t["from"] and only not in t["to"]:
                continue
            for cols, rows in sizes:
                work.append((str(fsm_path), layout, t["id"], cols, rows))
    outs = []
    from concurrent.futures import ProcessPoolExecutor

    with ProcessPoolExecutor(max_workers=jobs) as pool:
        for r in pool.map(_run_job, work):
            outs.append(r)
            print(f"{r['status'].upper():4s} {r['layout']:7s} {r['size']:>7s} {r['id']:16s} {r['from']}--{r['event']}-->{r['to']}"
                  + (f"  [{r['detail']}]" if r["detail"] else ""), flush=True)
    return summarize(fsm, outs, layouts)


def summarize(fsm: dict, outs: list[dict], layouts) -> dict:
    rep = {}
    for layout in layouts:
        rs = [o for o in outs if o["layout"] == layout]
        total = len(rs)
        passed = sum(o["status"] == "pass" for o in rs)
        states = {s["id"] for s in fsm["layouts"][layout]["states"]}
        seen = {o["to"] for o in rs if o["status"] == "pass"} | {o["from"] for o in rs if o["status"] == "pass"}
        rep[layout] = {"transitions": total, "pass": passed, "skip": sum(o["status"] == "skip" for o in rs),
                       "fail": sum(o["status"] == "fail" for o in rs),
                       "transition_coverage_pct": round(100.0 * passed / total, 1) if total else 0.0,
                       "states": len(states), "states_covered": len(states & seen),
                       "state_coverage_pct": round(100.0 * len(states & seen) / len(states), 1) if states else 0.0}
    return rep


# ───────────────────────────── explore CLI ─────────────────────────────


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    ex = sub.add_parser("explore")
    ex.add_argument("--layout", default="focus")
    ex.add_argument("--size", default="80x24")
    ex.add_argument("--root", default="initial")
    ex.add_argument("--path", default="")
    ex.add_argument("--json", default=str(DEFAULT_JSON))
    rn = sub.add_parser("run")
    rn.add_argument("--layout", default="focus,classic")
    rn.add_argument("--sizes", default="80x24,120x40,40x20")
    rn.add_argument("--only", default="")
    rn.add_argument("--json", default=str(DEFAULT_JSON))
    rn.add_argument("-j", "--jobs", type=int, default=4)
    rn.add_argument("--report", default="")
    a = ap.parse_args()
    if a.cmd == "explore":
        fsm = load_fsm(Path(a.json))
        cols, rows = (int(x) for x in a.size.split("x"))
        drv = Driver(fsm, a.layout, cols, rows, a.root)
        try:
            drv.build_root()
            for ev in [e for e in a.path.split(",") if e]:
                drv.apply(ev)
                print(f"--- after {ev}")
            drv.settle(0.3)
            print(drv.text())
        finally:
            drv.close(True)
        return 0
    sizes = [tuple(int(x) for x in s.split("x")) for s in a.sizes.split(",")]
    results: list[dict] = []
    rep = run(a.json, sizes, a.only, results, tuple(a.layout.split(",")), a.jobs)
    print(json.dumps(rep, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
