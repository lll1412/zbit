#!/usr/bin/env python3
"""
zbit Live Local LLM PTY E2E suite (`zig build test-live`).

Drives the real `zbit` TUI binary inside a real Linux PTY strictly serially (`-j 1`) across
`80x24`, `120x40`, and `40x20` against the live local OpenAI-compatible gateway:
  - Default endpoint : `ZBIT_LIVE_URL=http://127.0.0.1:9527/v1`
  - Default model    : `ZBIT_LIVE_MODEL=qwen4-35b-a3b`

Kept separate from `zig build test-all` so CI and offline builds stay 100% GPU-free.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
import tempfile
import time
import traceback
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tui_e2e_lib import PtySession, ZBIT_BIN, run_cli  # noqa: E402

DEFAULT_LIVE_URL = "http://127.0.0.1:9527/v1"
DEFAULT_LIVE_MODEL = "qwen4-35b-a3b"
SIZES = [(80, 24), (120, 40), (40, 20)]

ESC = b"\x1b"
CTRL_O = b"\x0f"
CTRL_U = b"\x15"
DOWN = b"\x1b[B"


def probe_gateway(base_url: str, requested_model: str | None) -> tuple[str, list[str]]:
    req = urllib.request.Request(f"{base_url.rstrip('/')}/models", method="GET")
    api_key = os.environ.get("ZBIT_LIVE_API_KEY", "")
    if api_key:
        req.add_header("Authorization", f"Bearer {api_key}")
    try:
        with urllib.request.urlopen(req, timeout=10.0) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise RuntimeError(f"Live LLM gateway {base_url}/models unreachable: {exc}") from exc
    models = [m.get("id", "") for m in payload.get("data", []) if isinstance(m, dict) and m.get("id")]
    if not models:
        raise RuntimeError(f"Live LLM gateway {base_url}/models returned 0 models")
    if requested_model:
        if requested_model not in models:
            raise RuntimeError(f"Expected live model {requested_model!r} not in {base_url}/models: {models}")
        return requested_model, models
    if DEFAULT_LIVE_MODEL in models:
        return DEFAULT_LIVE_MODEL, models
    for mid in models:
        if mid.startswith(DEFAULT_LIVE_MODEL):
            return mid, models
    return models[0], models


def assert_clean_glyphs(p: PtySession, label: str) -> None:
    t = p.screen.full_text()
    assert "\ufffd" not in t, f"Replacement character U+FFFD on screen during {label}:\n{t}"
    assert p.proc.poll() is None, f"zbit exited unexpectedly (rc={p.proc.returncode}) during {label}:\n{t}"


def is_streaming(text: str) -> bool:
    return (
        "Esc Stop" in text
        or "Replying" in text
        or "Thinking" in text
        or "Waiting" in text
        or any( "\u2800" <= ch <= "\u28ff" for ch in text)
    )


def wait_turn_idle(p: PtySession, timeout: float = 90.0, desc: str = "live turn idle") -> None:
    """Wait until streaming activity finishes and the idle composer frame settles."""
    deadline = time.monotonic() + timeout
    quiet_for = 0
    while time.monotonic() < deadline:
        p.drain(0.08)
        t = p.screen.full_text()
        busy = (
            "Esc Stop" in t
            or "Replying" in t
            or "Waiting" in t
            or "Submitting" in t
            or "Approval Required" in t
            or "Escalation Required" in t
            or "? Question" in t
        )
        if not busy:
            quiet_for += 1
            if quiet_for >= 4:
                return
        else:
            quiet_for = 0
    raise AssertionError(f"Timed out after {timeout:.1f}s waiting for {desc}.\nScreen:\n{p.screen.full_text()}")


def run_live_workflow_at_size(base_url: str, live_model: str, models: list[str], cols: int, rows: int) -> dict:
    root = Path(tempfile.mkdtemp(prefix=f"zbit_live_{cols}x{rows}_"))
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
    )
    env.pop("NO_COLOR", None)
    live_key = os.environ.get("ZBIT_LIVE_API_KEY", "")
    step_times: dict[str, float] = {}
    t_start = time.monotonic()

    p = PtySession(ws, env, cols=cols, rows=rows)
    try:
        # (a) First-launch connection wizard probing `/v1/models` and saving `qwen4-35b-a3b`.
        t0 = time.monotonic()
        p.wait_for(
            lambda s: "Set up a provider" in s.full_text() and "Custom" in s.full_text(),
            timeout=10.0,
            desc="first-launch setup_choice",
        )
        p.write(b"\r")  # Custom -> Base URL
        p.wait_for(lambda s: "Base URL" in s.full_text(), timeout=5.0, desc="setup_address")
        p.write(base_url.encode("utf-8") + b"\r")
        p.wait_for(lambda s: "API key" in s.full_text(), timeout=5.0, desc="setup_key")
        p.write(live_key.encode("utf-8") + b"\r")

        if len(models) > 1:
            p.wait_for(
                lambda s: "Choose a model" in s.full_text() or "Provider ready" in s.full_text(),
                timeout=15.0,
                desc="setup_models or auto-save",
            )
            if "Choose a model" in p.screen.full_text():
                idx = models.index(live_model)
                if idx > 0:
                    p.write(DOWN * idx)
                    p.drain(0.1)
                p.write(b"\r")

        p.wait_for(
            lambda s: "Provider ready" in s.full_text() or "Ask anything" in s.full_text(),
            timeout=15.0,
            desc="wizard save complete",
        )
        p.drain(0.2)
        assert_clean_glyphs(p, "wizard complete")
        saved_url = run_cli(["config", "get", "provider.base_url"], ws, env).strip()
        saved_model = run_cli(["config", "get", "model"], ws, env).strip()
        assert saved_url == base_url, f"Expected saved base_url {base_url!r}, got {saved_url!r}"
        assert saved_model == live_model, f"Expected saved model {live_model!r}, got {saved_model!r}"
        step_times["a_wizard"] = round(time.monotonic() - t0, 2)

        # Keep default `Max` reasoning effort for (b) so `qwen4-35b-a3b` always emits a reasoning block.
        # (b) Real streaming Q&A: thinking/reasoning fold-unfold + CJK + fenced Zig code rendering.
        t0 = time.monotonic()
        prompt_b = (
            "Do not call any tools. Compute 17 * 23 + 9, then output the Chinese phrase 你好世界 "
            "followed by a 1-line ```zig code block `const ans: u32 = <number>;` with the final integer."
        )
        p.write(prompt_b.encode("utf-8") + b"\r")
        p.wait_for(
            lambda s: "╭─ zig" in s.full_text() and "400" in s.full_text(),
            timeout=60.0,
            desc="live CJK + fenced Zig code response",
        )
        wait_turn_idle(p, timeout=45.0, desc="Q&A turn completion")
        assert_clean_glyphs(p, "Q&A rendered")
        collapsed_frame = p.screen.full_text()
        assert "你好世界" in collapsed_frame, f"Expected CJK greeting in transcript:\n{collapsed_frame}"
        assert re.search(r"▸\s*(?:◇\s*)?Thought", collapsed_frame), (
            f"Expected collapsed reasoning/Thought header in transcript:\n{collapsed_frame}"
        )

        # Toggle thinking fold open (`Ctrl+O`) and back to default (`Ctrl+O` x 2).
        p.write(CTRL_O)
        p.wait_for(
            lambda s: re.search(r"▾\s*(?:◇\s*)?Thought", s.full_text()) is not None
            or "details: expanded" in s.full_text()
            or s.full_text() != collapsed_frame,
            timeout=5.0,
            desc="Ctrl+O unfold reasoning block",
        )
        assert_clean_glyphs(p, "Ctrl+O unfolded")
        p.write(CTRL_O)
        p.drain(0.15)
        p.write(CTRL_O)
        p.wait_for(
            lambda s: re.search(r"▸\s*(?:◇\s*)?Thought", s.full_text()) is not None,
            timeout=5.0,
            desc="Ctrl+O refold reasoning block",
        )
        assert_clean_glyphs(p, "Ctrl+O refolded")
        step_times["b_streaming_qa"] = round(time.monotonic() - t0, 2)

        # (c) Real tool call + permission approval modal deny & allow inside isolated temp workspace.
        t0 = time.monotonic()
        p.write(b"/thinking low\r")
        p.drain(0.3)
        wait_turn_idle(p, timeout=10.0, desc="/thinking low for fast tool turns")
        p.write(b"/permissions ask\r")
        p.drain(0.35)
        wait_turn_idle(p, timeout=10.0, desc="/permissions ask")

        deny_target = ws / "denied_should_not_exist.txt"
        prompt_deny = (
            'Call the write tool right now to create "denied_should_not_exist.txt" with content "NOPE". '
            "If denied, reply simply DENIED_OK."
        )
        p.write(prompt_deny.encode("utf-8") + b"\r")
        p.wait_for(
            lambda s: "Approval Required" in s.full_text() or "Escalation Required" in s.full_text(),
            timeout=60.0,
            desc="approval modal for deny check",
        )
        assert_clean_glyphs(p, "approval modal (deny)")
        p.write(ESC)  # Deny tool execution
        p.wait_for(
            lambda s: "Approval Required" not in s.full_text() and "Escalation Required" not in s.full_text(),
            timeout=10.0,
            desc="approval modal closed after Esc deny",
        )
        wait_turn_idle(p, timeout=60.0, desc="turn completion after tool deny")
        assert not deny_target.exists(), "Denied write tool call must not touch the workspace"
        assert_clean_glyphs(p, "post-deny idle")

        allow_target = ws / "approved_live.txt"
        prompt_allow = (
            'Call the write tool right now to create "approved_live.txt" with exact content "LIVE_TOOL_OK" '
            "and then reply TOOL_SAVED_OK."
        )
        p.write(prompt_allow.encode("utf-8") + b"\r")
        p.wait_for(
            lambda s: "Approval Required" in s.full_text() or "Escalation Required" in s.full_text(),
            timeout=60.0,
            desc="approval modal for allow check",
        )
        assert_clean_glyphs(p, "approval modal (allow)")
        p.write(b"y")  # Allow once
        p.wait_for(lambda s: allow_target.exists(), timeout=30.0, desc="approved_live.txt written on disk")
        wait_turn_idle(p, timeout=60.0, desc="turn completion after tool allow")
        assert allow_target.read_text(encoding="utf-8").strip() == "LIVE_TOOL_OK", (
            f"Unexpected approved_live.txt content: {allow_target.read_text(encoding='utf-8')!r}"
        )
        assert_clean_glyphs(p, "post-allow idle")
        step_times["c_tool_approval"] = round(time.monotonic() - t0, 2)

        # (d) Queue a follow-up mid-stream + `Esc` interrupt back to idle (queue returns to composer).
        t0 = time.monotonic()
        p.write(b"/thinking high\r")
        p.drain(0.3)
        wait_turn_idle(p, timeout=10.0, desc="/thinking high")

        prompt_long = (
            "Do not call any tools. Write a detailed 50-item numbered list explaining compiler optimizations "
            "from item 1 through item 50."
        )
        p.write(prompt_long.encode("utf-8") + b"\r")
        p.wait_for(lambda s: is_streaming(s.full_text()), timeout=30.0, desc="long turn streaming started")
        p.write(b"queued_live_followup\r")
        p.wait_for(lambda s: "1 queued" in s.full_text(), timeout=15.0, desc="follow-up queued indicator")
        assert_clean_glyphs(p, "queued mid-stream")

        p.write(ESC)  # Interrupt active stream
        p.wait_for(lambda s: "interrupted" in s.full_text().lower(), timeout=20.0, desc="stream interrupted")
        wait_turn_idle(p, timeout=20.0, desc="idle after Esc interrupt")
        after_int = p.screen.full_text()
        assert_clean_glyphs(p, "post-interrupt idle")
        assert "1 queued" not in after_int, f"Queue pill should clear after interrupt return:\n{after_int}"
        assert "queued_live_followup" in after_int, (
            f"Queued follow-up must return to composer on interrupt:\n{after_int}"
        )
        # Clear the returned composer draft so `/rewind` can run cleanly.
        p.write(CTRL_U)
        p.wait_for(lambda s: "queued_live_followup" not in s.full_text(), timeout=5.0, desc="composer cleared")
        step_times["d_queue_interrupt"] = round(time.monotonic() - t0, 2)

        # (e) Multi-turn `/rewind` across live turns + clean double-Ctrl+C teardown.
        t0 = time.monotonic()
        p.write(b"/rewind\r")
        p.wait_for(lambda s: "↺ Rewind" in s.full_text(), timeout=10.0, desc="/rewind modal open")
        p.drain(0.25)
        assert_clean_glyphs(p, "/rewind open")
        p.write(b"\r")  # Pick selected earlier turn (chat-only scope if file snapshots exist)
        p.drain(0.25)
        for _ in range(2):
            cur = p.screen.full_text()
            if "Confirm rewind" in cur or "Chat only" in cur or "↺ Rewind" in cur:
                p.write(b"\r")
                p.drain(0.25)
        p.wait_for(
            lambda s: "↺ Rewind" not in s.full_text() and "Confirm rewind" not in s.full_text(),
            timeout=10.0,
            desc="/rewind completed",
        )
        wait_turn_idle(p, timeout=10.0, desc="idle after /rewind")
        after_rewind = p.screen.full_text()
        assert_clean_glyphs(p, "post-rewind idle")
        # Rewinding truncates later turns and prefills the rewound turn's prompt in the composer.
        assert "Message zbit" not in after_rewind and "Ask anything" not in after_rewind, (
            f"Expected rewound prompt prefilled in composer after /rewind:\n{after_rewind}"
        )
        p.write(CTRL_U)
        p.drain(0.15)
        p.close_and_assert_clean()
        step_times["e_rewind_and_exit"] = round(time.monotonic() - t0, 2)
    except BaseException:
        if p.proc.poll() is None:
            p.kill()
        raise
    finally:
        shutil.rmtree(root, ignore_errors=True)

    return {
        "size": f"{cols}x{rows}",
        "ok": True,
        "secs": round(time.monotonic() - t_start, 2),
        "steps": step_times,
    }


def parse_sizes(spec: str) -> list[tuple[int, int]]:
    return [tuple(int(x) for x in s.split("x")) for s in spec.split(",")]  # type: ignore[misc]


def main() -> int:
    ap = argparse.ArgumentParser(description="Serial live local LLM PTY E2E suite for zbit")
    ap.add_argument("--url", default=os.environ.get("ZBIT_LIVE_URL", DEFAULT_LIVE_URL))
    ap.add_argument("--model", default=os.environ.get("ZBIT_LIVE_MODEL", ""))
    ap.add_argument("--sizes", default="80x24,120x40,40x20")
    ap.add_argument("--report", default="")
    args = ap.parse_args()

    assert ZBIT_BIN.exists(), f"Missing binary {ZBIT_BIN}; run `zig build` first"
    sizes = parse_sizes(args.sizes)
    active_model, models = probe_gateway(args.url, args.model or None)
    print(f"live gateway OK: {args.url} (model={active_model}, available={models}, serial -j 1)", flush=True)

    t0 = time.monotonic()
    results: list[dict] = []
    failed = 0
    # Strictly serial (`-j 1`) across sizes to respect single-GPU capacity.
    for cols, rows in sizes:
        sz = f"{cols}x{rows}"
        t_case = time.monotonic()
        try:
            res = run_live_workflow_at_size(args.url, active_model, models, cols, rows)
            results.append(res)
            print(f"PASS live_e2e {sz:>7s}  {res['secs']:6.2f}s  steps={res['steps']}", flush=True)
        except BaseException as exc:  # noqa: BLE001
            failed += 1
            err = "".join(traceback.format_exception(type(exc), exc, exc.__traceback__))[-2400:]
            res = {"size": sz, "ok": False, "secs": round(time.monotonic() - t_case, 2), "error": err}
            results.append(res)
            print(f"FAIL live_e2e {sz:>7s}  {res['secs']:6.2f}s\n{err}", flush=True)

    wall = round(time.monotonic() - t0, 2)
    summary = {
        "url": args.url,
        "model": active_model,
        "sizes": [f"{c}x{r}" for c, r in sizes],
        "passed": len(results) - failed,
        "failed": failed,
        "wall_secs": wall,
        "results": results,
    }
    if args.report:
        Path(args.report).write_text(json.dumps(summary, indent=2))
    print(f"\nlive suite: {len(results) - failed}/{len(results)} passed in {wall:.1f}s")
    if failed:
        return 1
    print("tui_live_e2e.py OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
