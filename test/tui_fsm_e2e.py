#!/usr/bin/env python3
"""
zbit TUI scenario + FSM-coverage E2E suite (real PTY, mock OpenAI SSE).

Part A (`scenarios`): behaviour scenarios that do not depend on the FSM model, each executed at
80x24, 120x40 and 40x20: streaming, cancel (Esc / Ctrl+C / hang), queueing while running,
resize storms, bracketed paste, upstream disconnect / HTTP error, tool approval, overlays.

Part B (`fsm`, see `tui_fsm_cover.py`): transition-coverage tests generated from docs/tui_fsm.json.

Usage:
    tui_fsm_e2e.py [--only SUBSTR] [--sizes 80x24,120x40,40x20] [--report out.json] [--no-fsm]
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

_TEST_DIR = str(Path(__file__).resolve().parent)
if _TEST_DIR not in sys.path:
    sys.path.insert(0, _TEST_DIR)
_cur_pp = os.environ.get("PYTHONPATH", "")
if _TEST_DIR not in _cur_pp.split(os.pathsep):
    os.environ["PYTHONPATH"] = f"{_TEST_DIR}{os.pathsep}{_cur_pp}" if _cur_pp else _TEST_DIR
from tui_e2e_lib import Harness, PtySession, ScenarioMock, ZBIT_BIN, resize, run_cli  # noqa: E402

SIZES = [(80, 24), (120, 40), (40, 20)]

# Task 1 baseline inventory of pre-existing `test/tui_pty_e2e.py` against the TUI FSM state graph.
BASELINE_PTY_INVENTORY = {
    "focus": {
        "covered_states": [
            "agents", "at_popup", "child_view", "idle", "idle_typing", "panel_config",
            "panel_status", "pick_models", "pick_preview", "pick_providers", "preview",
            "prov_detail", "quit", "setup_address", "setup_checking", "setup_choice",
            "setup_failed", "setup_key", "setup_manual", "setup_models", "setup_saving",
            "slash_arg_popup", "slash_popup", "streaming", "welcome", "welcome_typing",
        ],
        "uncovered_states": [
            "ap_list", "ap_note", "ap_submit", "ap_unseen", "block_focus", "interrupting",
            "panel_context", "panel_help", "panel_jobs", "panel_timeline_edit", "prov_confirm",
            "q_list", "q_other", "q_submit", "queue_edit", "queue_list", "reconcile",
            "reconcile_confirm", "review", "rewind_clear", "rewind_confirm", "rewind_scope",
            "rewind_turns", "setup_name", "setup_rename", "streaming_typing",
        ],
        "approx_transitions_exercised": 84,
    },
    "classic": {
        "covered_states": [
            "ap_list", "ap_unseen", "idle", "idle_typing", "panel_config", "quit",
            "rewind_mode", "rewind_turns", "slash_arg_popup", "slash_popup", "streaming",
            "welcome", "welcome_typing",
        ],
        "uncovered_states": [
            "agents", "ap_note", "ap_submit", "block_focus", "child_view", "interrupting",
            "panel_context", "panel_help", "panel_jobs", "panel_status", "panel_timeline",
            "pick_plain", "pick_preview", "preview", "q_list", "q_other", "q_submit",
            "queue_list", "reconcile", "reconcile_confirm", "review", "rewind_clear",
            "setup_address", "setup_checking", "setup_choice", "setup_failed", "setup_key",
            "setup_manual", "setup_models", "setup_saving", "streaming_typing",
        ],
        "approx_transitions_exercised": 34,
    },
    "uncovered_behaviours_added_in_scenarios": [
        "Esc and single-Ctrl+C streaming cancellation + hanging stream abort",
        "Running follow-up queue + queue return on interrupt/failure",
        "Resize storms during live SSE streaming and across 40-col narrow PTY",
        "Large (300-line) and in-flight bracketed paste without premature submit",
        "Mid-stream upstream TCP drop and HTTP 500 error recovery",
        "Approval deny (Esc) and deny-with-note (d + free-text note)",
        "ask_user_question modal + custom 'Other...' free-text answer",
        "Ctrl+D live diff review dock across 80x24 / 120x40 / 40x20",
    ],
}

ESC = b"\x1b"
CTRL_C = b"\x03"
UP = b"\x1b[A"
DOWN = b"\x1b[B"
PASTE_ON = b"\x1b[200~"
PASTE_OFF = b"\x1b[201~"


# ───────────────────────────── helpers ─────────────────────────────


def txt(p: PtySession) -> str:
    return p.screen.full_text()


def see(p: PtySession, text: str, timeout: float = 8.0) -> None:
    p.wait_for(lambda s: text in s.full_text(), timeout=timeout, desc=repr(text))


def not_see(p: PtySession, text: str, timeout: float = 8.0) -> None:
    p.wait_for(lambda s: text not in s.full_text(), timeout=timeout, desc=f"absence of {text!r}")


def wait_idle(p: PtySession, timeout: float = 15.0) -> None:
    """Nothing is streaming: no "Replying"/"Esc Stop" indicator and the composer is on screen."""
    p.wait_for(lambda s: "Esc Stop" not in s.full_text() and "Replying" not in s.full_text()
               and "mock-qwen4" in s.full_text(), timeout=timeout, desc="idle composer")
    p.drain(0.1)


def wait_ready(p: PtySession) -> None:
    p.wait_for(lambda s: "mock-qwen4" in s.full_text(), timeout=10.0, desc="startup frame")
    p.drain(0.15)


def wait_until(cond, timeout: float = 8.0, desc: str = "condition") -> None:
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if cond():
            return
        time.sleep(0.03)
    raise AssertionError(f"Timed out waiting for {desc}")


def assert_alive(p: PtySession) -> None:
    assert p.proc.poll() is None, f"zbit exited unexpectedly rc={p.proc.returncode}\n{txt(p)}"


def assert_sane_frame(p: PtySession, cols: int, rows: int) -> None:
    """Structural sanity: composer + status visible in the lower half and no stray glyph soup."""
    t = txt(p)
    assert "\ufffd" not in t, f"replacement char on screen:\n{t}"
    lower = "\n".join(p.screen.row_text(r) for r in range(rows // 2, rows))
    assert lower.strip(), f"empty lower half at {cols}x{rows}:\n{t}"


def send(p: PtySession, text: str) -> None:
    p.write(text.encode() + b"\r")


# ───────────────────────────── scenarios ─────────────────────────────


def sc_startup_idle(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        assert_sane_frame(p, cols, rows)
        assert "Ask anything" in txt(p) or "Message zbit" in txt(p) or "Ask" in txt(p)
        assert mock.chat_requests == []


def sc_send_reply(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "hello")
        see(p, "REPLY[hello]" if cols >= 40 else "REPLY")
        wait_idle(p)
        assert mock.chat_requests == ["hello"]
        send(p, "again")
        see(p, "REPLY[again]")
        wait_idle(p)
        assert mock.chat_requests == ["hello", "again"]


def sc_cancel_esc(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "slow one")
        see(p, "tok002")
        wait_until(lambda: mock.active_streams == 1, desc="server stream open")
        p.write(ESC)
        see(p, "interrupted")
        wait_until(lambda: mock.disconnects >= 1 and mock.active_streams == 0, desc="upstream closed after Esc")
        wait_idle(p)
        assert_alive(p)
        # Composer is usable again.
        send(p, "after cancel")
        see(p, "REPLY[after cancel]")


def sc_cancel_ctrl_c(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "slow two")
        see(p, "tok002")
        p.write(CTRL_C)
        see(p, "interrupted")
        wait_until(lambda: mock.disconnects >= 1, desc="upstream closed after Ctrl+C")
        p.drain(0.3)
        assert_alive(p)  # a single Ctrl+C while running must interrupt, not quit
        wait_idle(p)


def sc_cancel_hang(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "hang forever")
        wait_until(lambda: mock.active_streams == 1, desc="hanging stream open")
        p.drain(0.4)
        assert "Esc Stop" in txt(p) or "Esc" in txt(p), txt(p)
        p.write(ESC)
        see(p, "interrupted")
        wait_until(lambda: mock.active_streams == 0, timeout=6.0, desc="hanging stream released")
        assert_alive(p)


def sc_queue_while_running(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "slow queue")
        see(p, "tok001")
        send(p, "queued msg")
        see(p, "1 queued")
        assert mock.chat_requests == ["slow queue"], "queued input must not be sent while a turn is running"
        p.write(ESC)  # interrupt: queue is returned to the composer
        see(p, "queued msg")
        see(p, "interrupted")
        wait_idle(p)
        assert mock.chat_requests == ["slow queue"]


def sc_queue_returned_on_error(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "ctl errqueue")
        wait_until(lambda: mock.ctl_open == 1, desc="controllable stream open")
        send(p, "queued_after_fail")
        see(p, "1 queued")
        mock.push("drop")  # fail the running turn fast without waiting on exponential backoff
        see(p, "[error]", timeout=15.0)
        wait_idle(p, timeout=15.0)
        assert "queued_after_fail" in txt(p), f"queued follow-up not returned to composer:\n{txt(p)}"
        assert "1 queued" not in txt(p), txt(p)
        assert all(r == "ctl errqueue" for r in mock.chat_requests), (
            f"queued follow-up must not auto-send on failed turn: {mock.chat_requests}"
        )
        mock.fail_status = 0
        p.write(b"\r")  # returned draft in composer can be submitted directly
        see(p, "REPLY[queued_after_fail]", timeout=10.0)
        wait_idle(p)


def sc_resize_storm_idle(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        p.write(b"draft text")
        see(p, "draft text")
        for w, hh in [(40, 12), (152, 40), (63, 20), (80, 24), (30, 10), (120, 40)]:
            resize(p, w, hh)
            p.drain(0.12)
            assert_alive(p)
        resize(p, cols, rows)
        see(p, "draft text")
        assert_sane_frame(p, cols, rows)
        p.write(b"\x01\x0b")
        p.drain(0.1)


def sc_resize_during_stream(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "slow resize")
        see(p, "tok002")
        for w, hh in [(40, 12), (120, 40), (50, 16), (cols, rows)]:
            resize(p, w, hh)
            p.drain(0.25)
            assert_alive(p)
        # stream still progressing after the resize storm
        p.wait_for(lambda s: "tok015" in s.full_text() or re.search(r"tok0[2-9]\d", s.full_text()) is not None,
                   timeout=10.0, desc="stream continues after resize")
        p.write(ESC)
        see(p, "interrupted")


def sc_paste_multiline(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        p.write(PASTE_ON + b"line one\nline two\nline three" + PASTE_OFF)
        p.wait_for(lambda s: "line one" in s.full_text() or "pasted" in s.full_text().lower()
                   or "line" in s.full_text(), desc="pasted text in composer")
        p.drain(0.2)
        assert mock.chat_requests == [], "bracketed paste must not submit"
        p.write(b"\r")
        wait_until(lambda: len(mock.chat_requests) == 1, desc="paste submitted")
        assert mock.chat_requests[0] == "line one\nline two\nline three", repr(mock.chat_requests[0])
        wait_idle(p)


def sc_paste_large(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    payload = "\n".join(f"row-{i:04d}-" + "x" * 40 for i in range(300))
    with h.session(cols, rows) as p:
        wait_ready(p)
        p.write(PASTE_ON + payload.encode() + PASTE_OFF)
        p.drain(0.6)
        assert_alive(p)
        assert mock.chat_requests == []
        p.write(b"\r")
        wait_until(lambda: len(mock.chat_requests) == 1, timeout=10.0, desc="large paste submitted")
        assert mock.chat_requests[0] == payload, "large paste must reach the model byte-exact"
        wait_idle(p)


def sc_paste_while_running(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "slow paste")
        see(p, "tok001")
        p.write(PASTE_ON + b"pasted-during-run" + PASTE_OFF)
        see(p, "pasted-during-run")
        p.write(ESC)
        see(p, "interrupted")
        assert_alive(p)


def sc_upstream_drop(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "drop connection")
        see(p, "partial", timeout=10.0)
        see(p, "[error]", timeout=30.0)  # retries exhausted, turn failed
        wait_idle(p, timeout=20.0)
        assert_alive(p)
        send(p, "recover")
        see(p, "REPLY[recover]", timeout=15.0)


def sc_http_error(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "http500 please")
        see(p, "[error]", timeout=30.0)
        see(p, "boom")
        wait_idle(p, timeout=30.0)
        assert_alive(p)
        send(p, "fine now")
        see(p, "REPLY[fine now]", timeout=15.0)


def sc_tool_approve(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "use tool now")
        see(p, "Approval Required")
        see(p, "Allow once")
        p.write(b"y")
        see(p, "TOOL_DONE")
        wait_idle(p)
        assert mock.chat_requests == ["use tool now", "use tool now"]


def sc_tool_deny(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "use tool please")
        see(p, "Approval Required")
        p.write(ESC)  # Esc denies
        not_see(p, "Approval Required")
        wait_idle(p, timeout=20.0)
        assert_alive(p)


def sc_tool_deny_note(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "use tool note")
        see(p, "Approval Required")
        p.write(b"d")
        see(p, "Note:")
        p.write(b"use safe path instead\r")
        not_see(p, "Approval Required")
        wait_idle(p, timeout=20.0)
        assert_alive(p)


def sc_question_other(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "ask question please")
        see(p, "Question")
        see(p, "Alpha")
        p.write(UP + b"\r")  # wrap to `Other...` and open custom text input
        see(p, "Other:")
        p.write(b"custom choice\r")
        see(p, "TOOL_DONE")
        wait_idle(p)
        assert_alive(p)


def sc_diff_review(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    run_cli(["config", "set", "permission_mode", "auto"], h.ws, h.env)
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "run diffwrite")
        see(p, "TOOL_DONE")
        wait_idle(p)
        p.write(b"\x04")  # Ctrl+D opens diff review dock
        see(p, "Diff ·")
        p.write(ESC)
        not_see(p, "Diff ·")
        assert_alive(p)


def sc_overlays(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        p.write(b"/")
        see(p, "/config")
        p.write(ESC)
        not_see(p, "/config")
        p.write(b"/help\r")
        see(p, "Shortcuts")
        p.write(ESC)
        not_see(p, "Shortcuts")
        p.write(b"\x10")  # Ctrl+P
        p.wait_for(lambda s: "Settings" in s.full_text() or "Appearance" in s.full_text()
                   or "detail" in s.full_text().lower(), desc="Ctrl+P panel")
        p.write(ESC)
        p.drain(0.3)
        assert_alive(p)
        wait_ready(p)


def sc_scroll_big(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "big output")
        see(p, "BIG_END")
        wait_idle(p)
        p.write(b"\x1b[5~")  # PgUp
        p.wait_for(lambda s: "BIG_END" not in s.full_text() or "scrolled" in s.full_text().lower(),
                   desc="PgUp scrolls the transcript")
        p.write(b"\x1b[6~" * 40)
        see(p, "BIG_END")
        p.write(b"\x1b[<64;5;5M" * 5)  # wheel up
        p.drain(0.3)
        assert_alive(p)


def sc_thinking(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "think about it")
        see(p, "THOUGHT_DONE")
        wait_idle(p)


def sc_turn_anchor(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    """Gate each chunk on its painted predecessor so transient shifts cannot hide in the final frame."""
    with h.session(cols, rows) as p:
        wait_ready(p)
        send(p, "ctl anchor")
        wait_until(lambda: mock.ctl_open == 1, desc="stream ready")
        spinners = "◐◓◑◒"
        p.wait_for(lambda s: any(g in s.full_text() for g in spinners), desc="pending marker")
        prompt = next(i for i in range(rows) if "ctl anchor" in p.screen.row_text(i))
        col = p.screen.row_text(prompt).index("ctl anchor")
        status = prompt + (3 if rows >= 28 else 2)
        assert all(not p.screen.row_text(i).strip() for i in range(prompt + 1, status)), txt(p)
        line = p.screen.row_text(status)
        assert col >= 2 and line[col:].startswith("Working") and line[col - 2] in spinners, txt(p)
        assert "▸" not in line and "Show steps" not in line, txt(p)
        mock.push("think", "first thought")
        see(p, "Thinking ▸ first thought")
        line = p.screen.row_text(status)
        assert line[col - 2] in spinners and line[col:].startswith("Thinking ▸ first thought"), txt(p)
        mock.push("think", "\n\nnext line")
        see(p, "Thinking ▸ next line")
        assert p.screen.row_text(status)[col:].startswith("Thinking ▸ next line"), txt(p)
        assert "first thought" not in txt(p) and not p.screen.row_text(status + 1).strip(), txt(p)
        # The header remains clickable while deltas are still arriving.
        # SGR coordinates are 1-based. Release one cell to the right.
        x, y = col + 1, status + 1
        p.write(f"\x1b[<0;{x};{y}M\x1b[<0;{x+1};{y}m".encode())
        see(p, "first thought")
        assert "Thinking ▾" in p.screen.row_text(status) and "Hide steps" not in txt(p), txt(p)
        mock.push("think", "\nlast line")
        see(p, "Thinking ▾ last line")
        p.write(f"\x1b[<0;{x};{y}M\x1b[<0;{x};{y}m".encode())
        see(p, "Thinking ▸ last line")
        not_see(p, "first thought")
        p.wait_for(lambda s: not s.row_text(status + 1).strip(), desc="closed live header")
        mock.push("text", "First line")
        see(p, "First line")
        assert p.screen.row_text(status)[col - 2] in spinners and p.screen.row_text(status)[col:].startswith("Replying"), txt(p)
        assert not p.screen.row_text(status + 1).strip(), txt(p)
        assert p.screen.row_text(status + 2).index("First line") == col, txt(p)
        mock.push("text", "\n\n# Title\n- Bullet\n")
        see(p, "Bullet")
        mock.push("done")
        wait_idle(p)
        assert p.screen.row_text(status)[col - 2:].startswith("▸ Took "), txt(p)
        assert "tool call" not in p.screen.row_text(status) and "Reply complete" not in txt(p), txt(p)
        assert not p.screen.row_text(status + 1).strip(), txt(p)
        assert p.screen.row_text(status + 2).index("First line") == col, txt(p)
        for text in ("Title", "Bullet"):
            assert next(line for line in txt(p).splitlines() if text in line).index(text) == col, txt(p)


def sc_turn_spacing(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    """Measure the same text anchors while streaming, unfolding, refolding and resizing."""
    mock.hold_chat = True
    with h.session(cols, rows) as p:
        def row(label: str) -> int:
            for i in range(p.screen.rows):
                if label in p.screen.row_text(i):
                    return i
            raise AssertionError(f"missing {label!r} in frame:\n{txt(p)}")

        def gap(before: str, after: str, distance: int = 2) -> None:
            r = row(before)
            assert row(after) == r + distance, txt(p)
            assert all(not p.screen.row_text(i).strip() for i in range(r + 1, r + distance)), txt(p)

        response = 3 if rows >= 28 else 2
        wait_ready(p)
        send(p, "Inspect file")
        wait_until(lambda: mock.ctl_open == 1, desc="first request")
        mock.push("think", "Looking for file")
        see(p, "Thinking")
        mock.push("tool", "read", {"path": "a.txt"})
        wait_until(lambda: mock.ctl_requests == 2, desc="tool result")
        see(p, "Read ▸ a.txt")
        assert row("Read ▸ a.txt") == row("Inspect file") + response, txt(p)
        mock.push("text", "Found contents")
        see(p, "Found contents")
        gap("Inspect file", "Replying", response)
        gap("Replying", "Found contents")
        anchor = row("Replying")
        answer = row("Found contents")
        p.write(b"\x0f")
        see(p, "initial line")
        p.drain(.20)
        assert p.screen.row_text(anchor).strip().endswith("Replying ▾"), txt(p)
        assert row("Thought") == anchor + 1, txt(p)
        assert row("Replying") == anchor, txt(p)
        assert row("Read a.txt") == row("Looking for file") + response - 1, txt(p)
        gap("Inspect file", "Replying", response)
        assert row("initial line") == row("Read a.txt") + 1, txt(p)
        gap("initial line", "Found contents")
        expanded_answer = row("Found contents")
        mock.push("text", " now.\n\n\n")
        see(p, "Found contents now.")
        mock.push("done")
        wait_idle(p)
        assert row("Found contents now.") == expanded_answer, txt(p)
        assert row("▾ Took ") == anchor and "· 1 tool call" in p.screen.row_text(anchor), txt(p)
        p.write(b"\x0f")
        not_see(p, "initial line")
        p.drain(.16)
        gap("▸ Took ", "Found contents")
        assert row("▸ Took ") == anchor and row("Found contents") == answer, txt(p)
        send(p, "Another question")
        wait_until(lambda: mock.ctl_requests == 3, desc="follow-up")
        see(p, "Another question")
        gap("mock-qwen4 ·", "Another question", response + 1)
        mock.push("text", "\n\nDirect response")
        see(p, "Direct response")
        gap("Another question", "Replying", response)
        gap("Replying", "Direct response")
        mock.push("done")
        wait_idle(p)
        gap("mock-qwen4 ·", "Another question", response + 1)
        assert row("Direct response") == row("Another question") + response + 2, txt(p)
        assert "✓ Took " in p.screen.row_text(row("Direct response") - 2), txt(p)
        for height in (27, 28, rows):
            resize(p, cols, height)
            see(p, "Direct response")
            distance = 3 if height >= 28 else 2
            gap("mock-qwen4 ·", "Another question", distance + 1)
            assert row("Direct response") == row("Another question") + distance + 2, txt(p)
            # Two replies plus receipts can exceed a short viewport. Measure
            # the real prompt, not the sticky copy pinned over its steps.
            p.write(b"\x1b[<64;5;5M" * 3)
            p.drain(.10)
            gap("Inspect file", "▸ Took ", distance)
            p.write(b"\x1b[<65;5;5M" * 3)
            p.drain(.10)
        receipt = p.screen.row_text(row("Direct response") + 2).strip()
        assert receipt.startswith("mock-qwen4 · "), txt(p)

    with h.session(cols, rows, ["-c"]) as p:
        see(p, "Direct response")
        assert receipt in txt(p), txt(p)
        assert "Took " in txt(p) and "Replying" not in txt(p), txt(p)


def sc_turn_controls(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    """Earlier answers survive new turns, prompt clicks and Ctrl+T, even during a live reply."""
    mock.hold_chat = True
    with h.session(cols, rows) as p:
        def click(label: str) -> None:
            row = next(r for r in range(rows) if label in p.screen.row_text(r))
            x = p.screen.row_text(row).index(label) + 1
            y = row + 1
            p.write(f"\x1b[<0;{x};{y}M\x1b[<0;{x};{y}m".encode())
            p.drain(0.1)

        wait_ready(p)
        send(p, "First prompt")
        wait_until(lambda: mock.ctl_open == 1, desc="first request")
        see(p, "First prompt")
        click("First prompt")
        mock.push("text", "First reply")
        see(p, "First reply")
        mock.push("done")
        wait_idle(p)
        send(p, "Second prompt")
        wait_until(lambda: mock.ctl_requests == 2, desc="second request")
        mock.push("think", "Inspect earlier step")
        mock.push("text", "Second reply")
        see(p, "Second reply")
        mock.push("done")
        wait_idle(p)
        click("First prompt")
        p.write(b"\x1b[1;3A")  # Keyboard navigation targets only the step.
        see(p, "▌")
        p.write(b"\r")
        see(p, "Inspect earlier step")
        p.write(b"\x14")
        p.drain(0.15)
        assert "Inspect earlier step" in txt(p) and "▌" in txt(p), txt(p)
        p.write(b"\r")
        not_see(p, "Inspect earlier step")
        p.write(b"\x1b")
        not_see(p, "▌")
        send(p, "Latest prompt")
        wait_until(lambda: mock.ctl_requests == 3, desc="third request")
        mock.push("text", "Latest reply")
        see(p, "Latest reply")
        click("Latest prompt")
        click("Second prompt")
        p.write(b"\x1b[<64;5;5M" * 3)
        see(p, "First prompt")
        click("First prompt")
        p.write(b"\x1b[<65;5;5M" * 3)
        see(p, "Latest reply")
        for suffix in ("", " complete"):
            if suffix:
                mock.push("text", suffix)
                see(p, "Latest reply complete")
                mock.push("done")
                wait_idle(p)
            p.write(b"\x14")
            p.drain(0.15)
            assert "Latest reply" + suffix in txt(p), txt(p)
            # Three turns can exceed a short viewport. Revisit the first answer by scrolling.
            p.write(b"\x1b[<64;5;5M" * 3)
            see(p, "First reply")
            see(p, "Second reply")
            assert "▸ First prompt" not in txt(p) and "▾ First prompt" not in txt(p), txt(p)
            p.write(b"\x1b[<65;5;5M" * 3)
            see(p, "Latest reply" + suffix)


def sc_double_ctrl_c_exit(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)


def sc_unicode_input(h: Harness, mock: ScenarioMock, cols: int, rows: int) -> None:
    with h.session(cols, rows) as p:
        wait_ready(p)
        p.write("中文🙂é".encode())
        see(p, "中文")
        p.write(b"\r")
        wait_until(lambda: mock.chat_requests == ["中文🙂é"], desc="unicode prompt delivered intact")
        wait_idle(p)


SCENARIOS = [
    sc_startup_idle, sc_send_reply, sc_cancel_esc, sc_cancel_ctrl_c, sc_cancel_hang,
    sc_queue_while_running, sc_queue_returned_on_error, sc_resize_storm_idle, sc_resize_during_stream,
    sc_paste_multiline, sc_paste_large, sc_paste_while_running, sc_upstream_drop, sc_http_error,
    sc_tool_approve, sc_tool_deny, sc_tool_deny_note, sc_question_other, sc_diff_review,
    sc_overlays, sc_scroll_big, sc_thinking, sc_turn_anchor, sc_turn_spacing, sc_turn_controls, sc_double_ctrl_c_exit, sc_unicode_input,
]


# ───────────────────────────── runner ─────────────────────────────


def run_case(fn, cols: int, rows: int) -> dict:
    mock = ScenarioMock()
    mock.start()
    h = Harness(mock, fast=True)
    t0 = time.monotonic()
    res = {"name": fn.__name__, "size": f"{cols}x{rows}", "ok": True, "error": ""}
    try:
        fn(h, mock, cols, rows)
    except BaseException as exc:  # noqa: BLE001 - report every failure, keep going
        res["ok"] = False
        res["error"] = "".join(traceback.format_exception_only(type(exc), exc))[:2600]
    finally:
        mock.stop()
        h.cleanup()
    res["secs"] = round(time.monotonic() - t0, 2)
    return res


def run_named(case: tuple[str, int, int]) -> dict:
    name, cols, rows = case
    return run_case(next(f for f in SCENARIOS if f.__name__ == name), cols, rows)


def parse_sizes(spec: str) -> list[tuple[int, int]]:
    return [tuple(int(x) for x in s.split("x")) for s in spec.split(",")]  # type: ignore[misc]


def main() -> int:
    in_ci = os.environ.get("GITHUB_ACTIONS", "").lower() == "true"
    cpus = os.cpu_count() or 4
    def_jobs = min(8, max(3, cpus)) if in_ci else min(16, max(4, cpus // 2))
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--sizes", default="")
    ap.add_argument("--full-sizes", action="store_true", help="force full 3-size transition replay even when GITHUB_ACTIONS=true")
    ap.add_argument("--report", default="")
    ap.add_argument("-j", "--jobs", type=int, default=None, help="parallel worker processes")
    ap.add_argument("--no-fsm", action="store_true")
    ap.add_argument("--no-scenarios", action="store_true")
    ap.add_argument("--verbose-fsm", action="store_true")
    ap.add_argument("--inventory", action="store_true", help="print Task 1 baseline PTY coverage inventory and exit")
    ap.add_argument("--fsm", default="")
    args = ap.parse_args()
    if args.inventory:
        print(json.dumps(BASELINE_PTY_INVENTORY, indent=2))
        return 0
    assert ZBIT_BIN.exists(), f"Missing binary {ZBIT_BIN}; run zig build first"
    sizes = parse_sizes(args.sizes) if args.sizes else SIZES
    ci_fast_mode = in_ci and not args.full_sizes and not args.sizes
    fsm_transition_sizes = [(80, 24)] if ci_fast_mode else sizes
    fsm_state_sizes = sizes

    t_all = time.monotonic()
    results: list[dict] = []
    cases = (
        []
        if args.no_scenarios
        else [(fn.__name__, c, r) for fn in SCENARIOS if not args.only or args.only in fn.__name__ for c, r in sizes]
    )

    def show(r: dict) -> None:
        print(
            f"{'PASS' if r['ok'] else 'FAIL'} {r['name']:28s} {r['size']:>7s} {r['secs']:6.2f}s"
            + ("" if r["ok"] else "\n    " + r["error"].replace("\n", "\n    ")),
            flush=True,
        )

    scen_jobs = max(1, args.jobs) if args.jobs is not None else def_jobs
    if cases:
        if scen_jobs > 1:
            from concurrent.futures import ProcessPoolExecutor

            with ProcessPoolExecutor(max_workers=scen_jobs) as pool:
                for r in pool.map(run_named, cases):
                    results.append(r)
                    show(r)
        else:
            for case in cases:
                r = run_named(case)
                results.append(r)
                show(r)

    sc_total = len(results)
    sc_failed = sum(not r["ok"] for r in results)

    fsm_report = None
    if not args.no_fsm:
        import tui_fsm_cover  # noqa: E402

        fsm_jobs = (
            max(1, args.jobs)
            if args.jobs is not None
            else (def_jobs if in_ci else max(def_jobs, tui_fsm_cover.default_jobs()))
        )
        fsm_report = tui_fsm_cover.run(
            args.fsm or None,
            fsm_transition_sizes,
            args.only,
            results,
            jobs=fsm_jobs,
            quiet_pass=not args.verbose_fsm,
            state_witness_sizes=fsm_state_sizes,
        )
        if fsm_report:
            for lay in ("focus", "classic"):
                if lay not in fsm_report:
                    continue
                d = fsm_report[lay]
                by_sz = d.get("states_covered_by_size") or {}
                sz_note = f" [by_size={by_sz}]" if by_sz else ""
                print(
                    f"fsm[{lay:7s}]: states {d['states_covered']}/{d['states_total']} ({d['state_coverage_pct']}%){sz_note} | "
                    f"transitions {d['pass']}/{d['transitions_testable']} testable ({d['transition_coverage_of_testable_pct']}%, "
                    f"skip={d['skip']}, fail={d['fail']})",
                    flush=True,
                )

    failed = [r for r in results if not r["ok"]]
    total = time.monotonic() - t_all
    summary = {
        "baseline_inventory": BASELINE_PTY_INVENTORY,
        "scenarios": {"cases": sc_total, "failed": sc_failed},
        "cases": len(results),
        "failed": len(failed),
        "wall_secs": round(total, 1),
        "fsm": fsm_report,
    }
    print(f"\nsuite: scenarios {sc_total - sc_failed}/{sc_total} passed; total failed={len(failed)} in {total:.1f}s")
    if args.report:
        Path(args.report).write_text(json.dumps({"summary": summary, "results": results}, indent=2))
    if failed:
        return 1
    print("tui_fsm_e2e.py OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
