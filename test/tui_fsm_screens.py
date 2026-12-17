"""Screen recognizers for the FSM state labels (docs/tui_fsm.json `states[].id`).

`RECOGNIZERS[state]` (or `RECOGNIZERS[(layout, state)]`, which wins) is `fn(text, cols, rows) -> bool`
where `text` is the emulated screen joined by "\n" (`PtySession.screen.full_text()`), English locale,
dark theme. A recognizer must be true on the state's screen at 80x24, 120x40 and 40x20 for the
layouts that have that state, and false on the other states' screens (they are used both as the
witness `from` check and as the transition `to` assertion).

Per-area modules are merged below; each exports a RECOGNIZERS dict.
"""

from __future__ import annotations

import importlib
import sys
from pathlib import Path

_THIS_DIR = str(Path(__file__).resolve().parent)
if _THIS_DIR not in sys.path:
    sys.path.insert(0, _THIS_DIR)

RECOGNIZERS: dict = {}

for _mod in ("tui_fsm_screens_main", "tui_fsm_screens_panels"):
    RECOGNIZERS.update(importlib.import_module(_mod).RECOGNIZERS)
