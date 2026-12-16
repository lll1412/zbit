"""Screen recognizers for the modal/panel FSM states (review, rewind_*, panel_*, pick_*, prov_*, setup_*).

Every recognizer is `fn(text, cols, rows) -> bool` on the emulated screen (English locale, dark theme).
They anchor on stable panel titles / body headings / field focus markers / footer hints, never on volatile
data (ports, paths, timings, spinners). Anchors survive the 40x20 layout (ellipsised lines, compact tab bar,
shortened key hints) and are mutually exclusive across all states of the same layout:
  * blocking overlays (`preview`, `q_*`, `ap_*`) are excluded up front so an image preview or prompt drawn
    over/instead of a panel never triggers a panel recognizer;
  * focus floating cards (`renderCenteredPanel`, width `min(82, cols - 4)` centred in `cols`) are inspected
    inside their exact column slice so dimmed transcript / right-sidebar cells at 120x40 cannot pollute title
    anchors;
  * classic boxed panels (`╭…╮` / `│…│` / `╰…╯` starting at column 0) strip any wide-layout right sidebar
    past the panel's closing `│`.
"""

from __future__ import annotations

import re
import unicodedata
from typing import Callable

Rec = Callable[[str, int, int], bool]


def _re(pattern: str, flags: int = 0) -> "re.Pattern[str]":
    return re.compile(pattern, flags | re.MULTILINE)


def _has(pattern: str, flags: int = 0) -> Callable[[str], bool]:
    rx = _re(pattern, flags)
    return lambda t: rx.search(t) is not None


def _all(*fns: Callable[[str], bool]) -> Callable[[str], bool]:
    return lambda t: all(f(t) for f in fns)


def _any(*fns: Callable[[str], bool]) -> Callable[[str], bool]:
    return lambda t: any(f(t) for f in fns)


def _not(fn: Callable[[str], bool]) -> Callable[[str], bool]:
    return lambda t: not fn(t)


def _slice_cols(line: str, x0: int, x1: int) -> str:
    col = 0
    out: list[str] = []
    for ch in line:
        w = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        if col >= x1:
            break
        if col >= x0:
            out.append(ch)
        col += w
    return "".join(out)


def _focus_card(text: str, cols: int) -> str:
    """Extract the centred floating-card column band (`modalWidth(cols, 82)`), stripping 120-col side bleed."""
    width = min(82, max(0, cols - (4 if cols >= 44 else 0)))
    if width <= 0 or width >= cols:
        return text
    x0 = (cols - width) // 2
    x1 = x0 + width
    return "\n".join(_slice_cols(ln, x0, x1) for ln in text.split("\n"))


_CLASSIC_BOX_ROW = _re(r"^│(.*)│")


def _classic_panel(text: str) -> str:
    """Extract rows of the column-0 rounded panel box, stripping any 120-col right sidebar."""
    rows = [m.group(1) for m in _CLASSIC_BOX_ROW.finditer(text)]
    return "\n".join(rows) if rows else text


# Blocking overlays (`preview`, `ap_*`, `q_*`) take precedence over every base panel/wizard/rewind/review.
_HAS_OVERLAY = _any(
    _has(r"▀{6,}|Image preview · \d+ KiB"),
    _has(r"(Escalation|Approval) Required"),
    _all(_has(r"\? Question"), _has(r"Other")),
)


def _full_rec(fn: Callable[[str], bool]) -> Rec:
    return lambda t, c, r: not _HAS_OVERLAY(t) and bool(fn(t))


def _focus_card_rec(fn: Callable[[str], bool]) -> Rec:
    return lambda t, c, r: not _HAS_OVERLAY(t) and bool(fn(_focus_card(t, c)))


def _classic_box_rec(fn: Callable[[str], bool]) -> Rec:
    return lambda t, c, r: not _HAS_OVERLAY(t) and bool(fn(_classic_panel(t)))


def _card_rec(fn: Callable[[str], bool]) -> dict[str, Rec]:
    """Build `(focus, classic)` recognizers for a card rendered centered on welcome or as an inline dock in session."""
    return {
        "focus": lambda t, c, r: not _HAS_OVERLAY(t) and bool(fn(_focus_card(t, c)) or fn(t)),
        "classic": _classic_box_rec(fn),
    }


def _title(label: str) -> Callable[[str], bool]:
    return _has(r"^\s*" + label + r"\s*$")


# ───────────────────────────── review / rewind ─────────────────────────────

# `Diff · a.txt` bottom dock with `←→ Change` footer (focus layout).
REVIEW = _full_rec(_all(_has(r"Diff · \S"), _has(r"←→ Change")))

# `aa01287` subagent session tree switcher (`/agents`) & `/reconcile` (list + confirm).
AGENTS_MODAL = _full_rec(_has(r"^[│ ]*Agents · Session Tree"))
RECONCILE = _full_rec(
    _all(
        _has(r"Review unresolved calls|1/\d+\s+\S"),
        _has(r"Check the result before"),
        _not(_has(r"Verified the outcome")),
    )
)
RECONCILE_CONFIRM = _full_rec(_has(r"Verified the outcome"))

# Pick-a-turn step: header `↺ Rewind` (not `· Clear all turns` / `· Turn N`), plus turn rows or loading/choose hint.
_REWIND_TURNS_BODY = _all(
    _has(r"^\s*↺ Rewind\s*$"),
    _any(
        _has(r"Turn \d+"),
        _has(r"Restore gen \d+"),
        _has(r"Loading turn checkpoints|No turn checkpoints"),
        _has(r"Enter choose"),
    ),
)
REWIND_TURNS_FOCUS = _full_rec(_REWIND_TURNS_BODY)
REWIND_TURNS_CLASSIC = _classic_box_rec(_REWIND_TURNS_BODY)

# Clear-all / chat-only confirmation (`RewindStep.confirm_chat`): `↺ Rewind · Clear all turns` or `↺ Confirm rewind`.
REWIND_CLEAR = _full_rec(
    _any(
        _has(r"↺ Rewind · Clear all turns"),
        _has(r"Discard all \d+ active turn"),
        _all(_has(r"^\s*↺ Confirm rewind\s*$"), _not(_has(r"Before turn \d+"))),
    )
)

# classic pick_mode: `↺ Rewind · Turn N` + `Target: Turn …` / `[1] Conversation only`.
REWIND_MODE = _classic_box_rec(
    _all(_has(r"↺ Rewind · Turn \d+"), _any(_has(r"Target: Turn"), _has(r"\[1\] Conversation")))
)

# focus scope step (`Rewind · Before turn N`) and its file-restore confirmation (`Confirm rewind · Before turn N`).
REWIND_SCOPE = _full_rec(_all(_has(r"^\s*Rewind · Before turn \d+"), _not(_has(r"Confirm rewind"))))
REWIND_CONFIRM = _full_rec(_has(r"^\s*Confirm rewind · Before turn \d+"))

# ───────────────────────────── focus: settings card ─────────────────────────────

# `Settings` carries an `n/19` counter on the title row; sub-pages use `Settings / X`.
F_CONFIG = _focus_card_rec(_all(_has(r"^\s*Settings\s+\d+/\d+\s*$"), _has(r"Esc (?:Close|Back)")))
F_CONTEXT = _focus_card_rec(_title(r"Usage & speed"))
F_JOBS = _focus_card_rec(_title(r"Jobs"))
F_STATUS = _focus_card_rec(
    _all(_title(r"Status"), _any(_has(r"Current session"), _has(r"Workspace"), _has(r"Esc (?:Back|Close)")))
)
F_HELP = _focus_card_rec(_title(r"Shortcuts & commands"))
F_TIMELINE_TITLE = _title(r"Settings / Timeline")
F_TIMELINE_EDIT = _focus_card_rec(_all(F_TIMELINE_TITLE, _has(r"Enter(?: Apply|  Esc)")))
F_TIMELINE = _focus_card_rec(_all(F_TIMELINE_TITLE, _not(_has(r"Enter(?: Apply|  Esc)"))))
F_PICK_MODELS = _focus_card_rec(_title(r"Settings / Model"))
F_PROVIDERS_TITLE = _title(r"Settings / Providers")
F_PICK_PREVIEW = _focus_card_rec(
    _all(
        _title(
            r"(?:Settings / Theme|Reasoning|Language|While running|Motion|Smooth output|Code line numbers|"
            r"Cursor shape|Blink cursor|Mouse|Notifications|Exit summary|Approvals|Command sandbox|"
            r"MCP client|Auto trace|Compress context)"
        ),
        _has(r"Esc Cancel"),
    )
)

# ───────────────────────────── classic: tabbed data panel ─────────────────────────────

C_IN_PANEL = _has(r"(?:Tab/1-6 switch|Tab · Esc close|Esc close)")
C_SELECT_ROW = _has(r"▎ Select ")
C_NOT_PICKER = _not(C_SELECT_ROW)
C_CONFIG = _classic_box_rec(
    _all(
        C_IN_PANEL,
        C_NOT_PICKER,
        _has(
            r"(?:▎ (?:Provider|Model|Appearance|Interaction)\b|"
            r"\b(?:base_url|api_key|active model|reasoning effort|auto compact|shimmer|smooth timeline)\b)"
        ),
        _not(_has(r"Timeline detail|Context & Cache|▎ Runtime|▎ Compose")),
    )
)
C_CONTEXT = _classic_box_rec(_all(C_IN_PANEL, C_NOT_PICKER, _has(r"Context & Cache Telemetry|▎ Governance|\bL0 Pfx\b")))
C_JOBS = _classic_box_rec(_all(C_IN_PANEL, C_NOT_PICKER, _has(r"STATUS\s+ELAPSED|No active background|-pgid jobs")))
C_STATUS = _classic_box_rec(
    _all(
        C_IN_PANEL,
        C_NOT_PICKER,
        _has(r"▎ Runtime|▎ Safety & Storage|▎ Renderer|^\s*Engine +zbit"),
        _not(_has(r"Check the result before|Verified the outcome")),
    )
)
C_HELP = _classic_box_rec(_all(C_IN_PANEL, C_NOT_PICKER, _has(r"▎ Compose|▎ Keybindings|Toggle Config / Data panel")))
C_TIMELINE = _classic_box_rec(_all(C_IN_PANEL, C_NOT_PICKER, _has(r"Timeline detail|▎ Layout & Behavior|Timeline width")))
C_PICK_PREVIEW = _classic_box_rec(_all(C_IN_PANEL, _has(r"▎ Select \S+ — live preview|code theme preview|live preview")))
C_PICK_PLAIN = _classic_box_rec(_all(C_IN_PANEL, C_SELECT_ROW, _not(_has(r"live preview|code theme preview"))))

# ───────────────────────────── provider manager (focus) ─────────────────────────────

F_PROV_CONFIRM = _focus_card_rec(_all(F_PROVIDERS_TITLE, _has(r"Enter to remove · Esc to cancel")))
F_PROV_DETAIL = _focus_card_rec(_all(F_PROVIDERS_TITLE, _has(r"Test & refresh models"), _not(_has(r"Enter to remove"))))
F_PICK_PROVIDERS = _focus_card_rec(_all(F_PROVIDERS_TITLE, _not(_has(r"Test & refresh models"))))

# ───────────────────────────── provider setup wizard (both layouts) ─────────────────────────────

_FIELDS = _all(_has(r"\bBase URL\b"), _has(r"\bAPI key\b"))
_FOCUSED_URL = _has(r"›\s+Base URL\b")
_FOCUSED_KEY = _has(r"›\s+API key\b")
_UNFOCUSED_FIELDS = _all(_FIELDS, _not(_FOCUSED_URL), _not(_FOCUSED_KEY))

_SETUP_CARDS: dict[str, Callable[[str], bool]] = {
    "setup_choice": _all(_title(r"Set up a provider"), _has(r"\bCustom\b|\bOpenAI\b")),
    "setup_name": _title(r"Add provider"),
    "setup_rename": _title(r"Rename provider"),
    "setup_models": _has(r"^\s*Choose a model(?! in )(?:\s|$)"),
    "setup_manual": _title(r"Enter a model ID"),
    "setup_address": _all(_FIELDS, _FOCUSED_URL),
    "setup_key": _all(_FIELDS, _FOCUSED_KEY),
    "setup_checking": _all(_UNFOCUSED_FIELDS, _has(r"Checking connection")),
    "setup_failed": _all(
        _UNFOCUSED_FIELDS,
        _has(r"(?:Cannot connect|Access denied|Cannot read models|Save failed|Enter Retry)"),
    ),
    "setup_saving": _all(_UNFOCUSED_FIELDS, _has(r"Saving connection")),
}

RECOGNIZERS: dict = {
    "review": REVIEW,
    "agents": AGENTS_MODAL,
    "agents_modal": AGENTS_MODAL,
    "reconcile": RECONCILE,
    "reconcile_review": RECONCILE,
    "reconcile_confirm": RECONCILE_CONFIRM,
    "rewind_clear": REWIND_CLEAR,
    "rewind_mode": REWIND_MODE,
    "rewind_scope": REWIND_SCOPE,
    "rewind_confirm": REWIND_CONFIRM,
    ("focus", "rewind_turns"): REWIND_TURNS_FOCUS,
    ("classic", "rewind_turns"): REWIND_TURNS_CLASSIC,
    ("focus", "panel_config"): F_CONFIG,
    ("focus", "panel_context"): F_CONTEXT,
    ("focus", "panel_jobs"): F_JOBS,
    ("focus", "panel_status"): F_STATUS,
    ("focus", "panel_help"): F_HELP,
    ("focus", "panel_timeline"): F_TIMELINE,
    ("focus", "panel_timeline_edit"): F_TIMELINE_EDIT,
    ("focus", "pick_models"): F_PICK_MODELS,
    ("focus", "pick_providers"): F_PICK_PROVIDERS,
    ("focus", "prov_detail"): F_PROV_DETAIL,
    ("focus", "prov_confirm"): F_PROV_CONFIRM,
    ("focus", "pick_preview"): F_PICK_PREVIEW,
    ("classic", "panel_config"): C_CONFIG,
    ("classic", "panel_context"): C_CONTEXT,
    ("classic", "panel_jobs"): C_JOBS,
    ("classic", "panel_status"): C_STATUS,
    ("classic", "panel_help"): C_HELP,
    ("classic", "panel_timeline"): C_TIMELINE,
    ("classic", "pick_plain"): C_PICK_PLAIN,
    ("classic", "pick_preview"): C_PICK_PREVIEW,
}

for _state, _pred in _SETUP_CARDS.items():
    _pair = _card_rec(_pred)
    for _layout, _fn in _pair.items():
        RECOGNIZERS[(_layout, _state)] = _fn
    RECOGNIZERS[_state] = _pair["focus"]
