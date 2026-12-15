#!/usr/bin/env python3
"""Visual-equivalence check: run the same scripted session through two zbit binaries and compare screens.

Both binaries talk to a deterministic mock server (fixed-length streamed answer) in a real PTY; after the
session settles, the emulated screen text is captured for several views (end of stream, scrolled back, folded
turns, details toggled) and compared row by row. Used to prove a perf change does not alter what is drawn.

    python3 bench/tui_screen_diff.py --a BASELINE_BIN --b NEW_BIN [--turns 12]
"""

from __future__ import annotations

import argparse
import importlib.util
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import tui_pty_metrics as m  # noqa: E402

spec = importlib.util.spec_from_file_location("pty_e2e", HERE.parent / "test" / "tui_pty_e2e.py")
e2e = importlib.util.module_from_spec(spec)
spec.loader.exec_module(e2e)  # only defines classes; main() is guarded


def capture(p: m.Pty) -> list[str]:
    p.quiesce(0.25, 5.0)
    vs = e2e.VirtualScreen(cols=p.cols, rows=p.rows)
    vs.feed(bytes(p.buf), lambda _b: None)
    return [vs.row_text(r).rstrip() for r in range(p.rows)]


def session(bin_path: Path, port: int, ms: m.MockState, turns: int, cols: int, rows: int) -> dict[str, list[str]]:
    env = m.Env(bin_path, port)
    views: dict[str, list[str]] = {}
    try:
        p = env.start(cols, rows)
        m.first_frame_ready(p)
        p.quiesce(0.2, 5.0)
        m.build_session(p, ms, turns)
        ms.stream_chars = 3000
        ms.stream_chars_per_s = 3000
        ms.done.clear()
        p.write(b"stream please\r")
        end = time.perf_counter() + 20
        while time.perf_counter() < end and not ms.done.is_set():
            p.pump(0.005)
        views["end_of_stream"] = capture(p)
        for _ in range(4):
            p.write(b"\x1b[<64;40;10M")  # wheel up (SGR mouse)
            p.run_for(0.05)
        views["scrolled_back"] = capture(p)
        for _ in range(12):
            p.write(b"\x1b[<65;40;10M")  # wheel down
            p.run_for(0.03)
        views["scrolled_to_end"] = capture(p)
        p.write(b"\x14")  # Ctrl+T cycles turn fold
        views["turn_fold_cycled"] = capture(p)
        p.write(b"\x0f")  # Ctrl+O toggles details
        views["details_toggled"] = capture(p)
        p.write(b"\x14\x14")
        views["fold_cycled_again"] = capture(p)
        p.close()
    finally:
        env.cleanup()
    return views


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--a", required=True)
    ap.add_argument("--b", required=True)
    ap.add_argument("--turns", type=int, default=12)
    a = ap.parse_args()
    ms = m.MockState()
    srv = m.Srv(("127.0.0.1", 0), m.make_handler(ms))
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    port = srv.server_address[1]
    bad = 0
    for cols, rows in [(80, 24), (120, 40), (50, 18)]:
        va = session(Path(a.a).resolve(), port, ms, a.turns, cols, rows)
        vb = session(Path(a.b).resolve(), port, ms, a.turns, cols, rows)
        for name in va:
            same = va[name] == vb[name]
            nz = sum(1 for r in va[name] if r.strip())
            print(f"{cols}x{rows} {name:<18} rows={nz:>2} {'IDENTICAL' if same else 'DIFFERENT'}")
            if not same:
                bad += 1
                for i, (x, y) in enumerate(zip(va[name], vb[name])):
                    if x != y:
                        print(f"   row {i}:\n     A|{x}\n     B|{y}")
    srv.shutdown()
    print("screen equivalence:", "FAIL" if bad else "OK")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
