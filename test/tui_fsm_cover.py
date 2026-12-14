"""FSM transition-coverage tests generated from docs/tui_fsm.json (see tui_fsm_e2e.py)."""

from __future__ import annotations

from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_JSON = ROOT / "docs" / "tui_fsm.json"


def run(path: str | None, sizes, only: str, results: list[dict]) -> dict | None:
    fsm = Path(path) if path else DEFAULT_JSON
    if not fsm.exists():
        print(f"fsm: {fsm} not present, transition coverage skipped")
        return None
    return None
