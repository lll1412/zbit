"""Screen recognizers for the main-surface FSM labels (welcome / idle / streaming / popups / queue / modals).

Each recognizer is `fn(text, cols, rows) -> bool` on the emulated screen (English locale, dark theme),
built per layout (`focus` is the production default, `classic` = ZBIT_FOCUS=0) following the exact
priority chain of `fsm.label(State)` in `src/tui/fsm.zig`:

  1. `quit`        : farewell / exit summary on main screen after alternate-screen teardown
  2. overlays      : `preview`, `q_list`, `q_other`, `q_submit`, `ap_unseen`, `ap_list`, `ap_note`, `ap_submit`
  3. base modals   : deferred to `tui_fsm_screens_panels` (`review`, `rewind_*`, `panel_*`, `pick_*`, `prov_*`, `setup_*`)
  4. queue / focus : `queue_list`, `queue_edit` (focus), `block_focus`
  5. editor popups : `slash_popup`, `slash_arg_popup`, `at_popup` (focus)
  6. phase x draft : `welcome`, `welcome_typing`, `idle`, `idle_typing`, `streaming`, `streaming_typing`, `interrupting`

Known real-UI nuances handled here:
  * `interrupting` resolves synchronously over in-process RPC in the E2E harness (`done` arrives before settle),
    leaving `[error] interrupted` / the `interrupted` notice on an idle frame.
  * `ap_unseen` and `ap_list` share one rendered frame (`render.zig` marks an approval presented on its first draw).
  * `ap_submit` and `q_submit` resolve synchronously over in-process RPC, so they match either the in-flight
    `Submitting …` text or the immediate resolution notice (`tool denied`, `allowed once`, `answer sent`,
    `question cancelled`, …) while the turn is still running.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path
from typing import Callable

_THIS_DIR = str(Path(__file__).resolve().parent)
if _THIS_DIR not in sys.path:
    sys.path.insert(0, _THIS_DIR)

# ───────────────────────────── screen parsing ─────────────────────────────

# Classic wide layout (120x40) appends key hints / sidebar cells to the right of the composer rules.
_RULE = re.compile(r"^\s*─{6,}(?:\s{2,}\S.*)?$")
_BRAILLE = "[\u2800-\u28ff]"
_PLACEHOLDERS = ("Message", "Ask anything", "Steer th", "问点什么", "给 zbit", "补充要求")
_SLASH_HDR = re.compile(r"^\s*(?:──|╭─|╭──) *Commands\b", re.M)
_ARG_HDR = re.compile(
    r"^\s*(?:──|╭─|╭──) *(?:Models\b|Options\b|Sessions\b|(?:Themes|Thinking|Permissions) — live )",
    re.M,
)
_AT_HDR = re.compile(r"^\s*(?:──|╭─|╭──) *References\b", re.M)

# Optional `(row, col)` hardware cursor, classic 0-match popup-dismissed bit, and live controllable-stream flag.
CURRENT_CURSOR: tuple[int, int] | None = None
CLASSIC_SX_DISMISSED: bool = False
ACTIVE_RUNNING: bool = False


def _panel_modal_open(layout: str, text: str, cols: int, rows: int) -> bool:
    """True when any base!=main modal/panel recognizer in `tui_fsm_screens_panels` matches."""
    try:
        import tui_fsm_screens_panels as panels
    except ImportError:
        panels = None
    if panels is not None:
        checked: set[str] = set()
        recs = panels.RECOGNIZERS
        for key in list(recs.keys()):
            st = key[1] if isinstance(key, tuple) else key
            if st in checked:
                continue
            checked.add(st)
            fn = recs.get((layout, st)) or recs.get(st)
            if fn is not None and fn(text, cols, rows):
                return True
    # Fallback guards when `tui_fsm_screens_panels` is not imported.
    return bool(
        re.search(
            r"↺ Rewind|(?:Confirm rewind|Rewind) · Before turn \d+|Diff · \S|"
            r"^\s*(?:Settings(?:\s+\d+/\d+)?|Settings / \S.*|Status|Set up a provider|Add provider|"
            r"Rename provider|Enter a model ID)\s*$|"
            r"(?:Tab/1-6 switch|Tab · Esc close|Esc close)|"
            r"\bBase URL\b[\s\S]*\bAPI key\b",
            text,
            re.M,
        )
    )


class Screen:
    def __init__(self, text: str, layout: str, cols: int = 80, rows: int = 24) -> None:
        self.text = text
        self.layout = layout
        self.cols = cols
        self.rows = rows
        raw_lines = text.split("\n")
        cur = CURRENT_CURSOR
        self.lines = []
        for idx, ln in enumerate(raw_lines):
            s = ln.rstrip()
            if cur is not None and idx == cur[0] and 0 < cur[1] <= len(ln) and cur[1] > len(s):
                s = ln[: cur[1]]
            self.lines.append(s)
        self.rules = [i for i, ln in enumerate(self.lines) if _RULE.match(ln)]
        self.comp_row, self.comp = self._composer()

    # composer ---------------------------------------------------------------
    def _composer(self) -> tuple[int | None, str | None]:
        """(row of first composer line, composer text) or (None, None) when no composer is on screen."""
        if self.layout == "focus":
            row = None
            for i, ln in enumerate(self.lines):
                if i and _RULE.match(self.lines[i - 1]) and re.match(r"^\s*›(?: |$)", ln):
                    row = i
            if row is None:
                return None, None
            parts = [re.sub(r"^\s*› ?", "", self.lines[row])]
            for ln in self.lines[row + 1 :]:
                if _RULE.match(ln):
                    break
                parts.append(re.sub(r"^\s*· ?", "", ln))
                if len(parts) > 8:
                    break
            if len(parts) == 1:
                return row, parts[0]
            return row, "\n".join(p.rstrip() for p in parts)
        if len(self.rules) < 2:
            return None, None
        a, b = self.rules[-2], self.rules[-1]
        if b - a < 2 or b - a > 10 or b < len(self.lines) - 3:
            return None, None
        parts = []
        for idx_off, ln in enumerate(self.lines[a + 1 : b]):
            # Strip right-sidebar cells when classic wide (120 cols) renders a sidebar past main_w (~88 cols).
            row_i = a + 1 + idx_off
            if self.cols >= 120:
                main_ln = ln[:88].rstrip()
                if CURRENT_CURSOR is not None and CURRENT_CURSOR[0] == row_i and len(main_ln) < CURRENT_CURSOR[1] <= 88:
                    main_ln = ln[: CURRENT_CURSOR[1]]
            else:
                main_ln = ln
            parts.append(re.sub(rf"^\s*(?:>|{_BRAILLE}|·)(?: |$)", "", main_ln))
        if len(parts) == 1:
            return a + 1, parts[0]
        return a + 1, "\n".join(p.rstrip() for p in parts)

    @property
    def has_composer(self) -> bool:
        return self.comp is not None

    @property
    def placeholder(self) -> bool:
        """Composer present and showing its empty-draft placeholder (`composer == empty`)."""
        if self.comp is None:
            return False
        first = self.comp.split("\n", 1)[0].strip()
        return first.startswith(_PLACEHOLDERS)

    @property
    def typed(self) -> bool:
        """Composer present with non-empty content (including whitespace/newline-only drafts or image chips)."""
        return self.comp is not None and not self.placeholder

    # session surface --------------------------------------------------------
    @property
    def header(self) -> bool:
        if self.layout == "focus":
            return bool(self.lines and re.match(r"^  zbit(?:\s|$)", self.lines[0]))
        return bool(re.search(r"◈ zbit", self.text))

    @property
    def running(self) -> bool:
        if ACTIVE_RUNNING:
            return True
        if self.layout == "classic":
            if self.comp_row is not None and re.match(rf"^\s*{_BRAILLE}", self.lines[self.comp_row]):
                return True
        if re.search(r"Esc Stop|Esc 停止", self.text):
            return True
        if self.comp is not None and self.comp.startswith(("Steer th", "补充要求")):
            return True
        if self.layout == "focus":
            # A background agent can keep spinning after the foreground turn
            # ends. Only the initial wait occupies a row by itself.
            return any(re.fullmatch(rf"\s*{_BRAILLE}\s*", ln) for ln in self.lines)
        return any(
            re.match(rf"^\s*{_BRAILLE}\s", ln) and "Refreshing" not in ln and "刷新" not in ln
            for ln in self.lines
        )

    # overlays ---------------------------------------------------------------
    @property
    def preview(self) -> bool:
        """Image preview modal (`Image preview · N KiB` / half-block bitmap + `Esc  Back`)."""
        return bool(re.search(r"Image preview · \d+ KiB|▀{6,}", self.text))

    @property
    def approval(self) -> bool:
        return bool(re.search(r"(?:Escalation|Approval) Required", self.text))

    @property
    def question(self) -> bool:
        return bool(re.search(r"\? Question", self.text)) and "Other" in self.text

    @property
    def note_input(self) -> bool:
        return bool(re.search(r"Note: \[", self.text))

    @property
    def other_input(self) -> bool:
        return bool(re.search(r"Other: \[", self.text))

    @property
    def submitting_decision(self) -> bool:
        return bool(re.search(r"Submitting decision", self.text))

    @property
    def submitting_answer(self) -> bool:
        return bool(re.search(r"Submitting answer", self.text))

    @property
    def decision_notice(self) -> bool:
        return bool(
            re.search(
                r"allowed once|allowed for session|tool denied|approval resolved|approval already resolved",
                self.text,
            )
        )

    @property
    def answer_notice(self) -> bool:
        return bool(re.search(r"answer sent|question cancelled", self.text))

    # queue / block focus / popups -------------------------------------------
    @property
    def queue_panel(self) -> bool:
        """Focused queue list (`qf == list`): card replacing composer in focus, or `Q[N] (...)` strip in classic."""
        if self.layout == "focus":
            return (
                bool(re.search(r"^\s*Queue · .*\d+/\d+\s*$", self.text, re.M))
                and bool(re.search(r"› #\d", self.text))
            ) or bool(re.search(r"^\s*Q(?:ueue)?\s+\d+/\d+\s+(?:Queue|Steer|Drop)\b", self.text, re.M))
        return bool(re.search(r"^\s*Q\[\d+\] \(", self.text, re.M))

    @property
    def queue_edit(self) -> bool:
        return self.layout == "focus" and bool(
            re.search(r"Editing queue|^\s*Q(?:ueue)?\s+\d+/\d+\s+Edit\b", self.text, re.M)
        )

    @property
    def block_focus(self) -> bool:
        return any(re.match(r"^\s*▌", ln) for ln in self.lines)

    @property
    def slash_popup(self) -> bool:
        if self.comp is None or not self.comp.startswith("/"):
            return False
        if "\n" in self.comp:
            return False
        if self.layout == "focus":
            # A failed command search can contain spaces. The Commands header
            # distinguishes it from an argument picker or a plain draft.
            return "/" not in self.comp[1:] and bool(_SLASH_HDR.search(self.text))
        if " " in self.comp:
            return False
        if _SLASH_HDR.search(self.text):
            return True
        # In classic layout, 0-match `/unknown` (`composer == .sx`) suppresses the popup box unless dismissed.
        return not CLASSIC_SX_DISMISSED and not bool(re.search(r"unknown command /", self.text))

    @property
    def slash_arg_popup(self) -> bool:
        if _ARG_HDR.search(self.text):
            return True
        # In classic layout, 0-match `/model <filter>` (`composer == .arg`) suppresses the popup box unless dismissed.
        if self.layout == "classic" and self.comp is not None and "\n" not in self.comp:
            return not CLASSIC_SX_DISMISSED and bool(re.match(r"^/(?:model|theme|thinking|permissions|resume) \S", self.comp))
        return False

    @property
    def at_popup(self) -> bool:
        # Classic also renders `References` when workspace files match, but `fsm.label` only emits `at_popup` in focus.
        return self.layout == "focus" and bool(_AT_HDR.search(self.text))

    @property
    def interrupted(self) -> bool:
        return bool(re.search(r"\[error\] interrupted|\binterrupted\b", self.text))

    @property
    def child_view(self) -> bool:
        return bool(re.search(r"(?m)^\s*READ-ONLY\b", self.text))

    @property
    def other_modal(self) -> bool:
        return _panel_modal_open(self.layout, self.text, self.cols, self.rows)

    def no_overlay(self) -> bool:
        return not self.preview and not self.approval and not self.question

    def base_main(self) -> bool:
        return self.no_overlay() and not self.other_modal


# ───────────────────────────── recognizer factory ─────────────────────────────


def _build(layout: str) -> dict[str, Callable[[str, int, int], bool]]:
    def mk(fn: Callable[[Screen], bool]) -> Callable[[str, int, int], bool]:
        def rec(text: str, cols: int, rows: int) -> bool:
            return bool(fn(Screen(text, layout, cols, rows)))

        return rec

    def submit_overlay(s: Screen) -> bool:
        """True only while a modal submit banner actively owns the frame (`Submitting decision` / `Submitting answer`)."""
        return s.submitting_decision or s.submitting_answer

    def popup(s: Screen) -> bool:
        return s.slash_popup or s.slash_arg_popup or s.at_popup

    def plain_main(s: Screen) -> bool:
        """`base == main` with composer active and no overlay, queue focus/edit, block focus, or editor popup."""
        return (
            s.base_main()
            and not submit_overlay(s)
            and s.has_composer
            and not s.queue_panel
            and not s.queue_edit
            and not s.block_focus
            and not popup(s)
        )

    def welcome_like(s: Screen) -> bool:
        return not s.header and plain_main(s) and not s.running

    def session_like(s: Screen) -> bool:
        return s.header and plain_main(s) and (s.running or not s.interrupted)

    def quit_(s: Screen) -> bool:
        return (
            not s.has_composer
            and s.no_overlay()
            and bool(re.search(r"(?:zbit|██.*?)\s+v\d+\.\d+\.\d+\s+·\s+\S", s.text))
        )

    def preview(s: Screen) -> bool:
        return s.preview

    def q_list(s: Screen) -> bool:
        return not s.preview and s.question and not s.other_input and not s.submitting_answer

    def q_other(s: Screen) -> bool:
        return not s.preview and s.question and s.other_input and not s.submitting_answer

    def q_submit(s: Screen) -> bool:
        return not s.preview and (
            s.submitting_answer or (not s.question and not s.approval and s.running and s.answer_notice)
        )

    def ap_list(s: Screen) -> bool:
        return not s.preview and s.approval and not s.note_input and not s.submitting_decision

    def ap_note(s: Screen) -> bool:
        return not s.preview and s.approval and s.note_input and not s.submitting_decision

    def ap_submit(s: Screen) -> bool:
        return not s.preview and (
            s.submitting_decision or (not s.approval and not s.question and s.running and s.decision_notice)
        )

    def queue_list(s: Screen) -> bool:
        return s.base_main() and not submit_overlay(s) and s.queue_panel

    def queue_edit(s: Screen) -> bool:
        return s.base_main() and not submit_overlay(s) and not s.queue_panel and s.queue_edit and s.has_composer

    def block_focus(s: Screen) -> bool:
        return (
            s.base_main()
            and not submit_overlay(s)
            and not s.queue_panel
            and not s.queue_edit
            and not popup(s)
            and not s.child_view
            and s.block_focus
            and s.has_composer
        )

    def editor_ready(s: Screen) -> bool:
        return (
            s.base_main()
            and not submit_overlay(s)
            and not s.queue_panel
            and not s.queue_edit
            and s.has_composer
        )

    def slash_popup(s: Screen) -> bool:
        return editor_ready(s) and s.slash_popup and not s.slash_arg_popup

    def slash_arg_popup(s: Screen) -> bool:
        return editor_ready(s) and s.slash_arg_popup

    def at_popup(s: Screen) -> bool:
        return editor_ready(s) and s.at_popup and not s.slash_popup and not s.slash_arg_popup

    def welcome(s: Screen) -> bool:
        return welcome_like(s) and s.placeholder

    def welcome_typing(s: Screen) -> bool:
        return welcome_like(s) and s.typed

    def idle(s: Screen) -> bool:
        return session_like(s) and not s.running and s.placeholder

    def idle_typing(s: Screen) -> bool:
        return session_like(s) and not s.running and s.typed

    def streaming(s: Screen) -> bool:
        return session_like(s) and s.running and s.placeholder

    def streaming_typing(s: Screen) -> bool:
        return session_like(s) and s.running and s.typed

    def interrupting(s: Screen) -> bool:
        return s.header and plain_main(s) and not s.running and s.interrupted

    def child_view(s: Screen) -> bool:
        return s.base_main() and not submit_overlay(s) and not popup(s) and not s.has_composer and s.child_view

    return {
        "welcome": mk(welcome),
        "welcome_typing": mk(welcome_typing),
        "idle": mk(idle),
        "idle_typing": mk(idle_typing),
        "streaming": mk(streaming),
        "streaming_typing": mk(streaming_typing),
        "interrupting": mk(interrupting),
        "child_view": mk(child_view),
        "slash_popup": mk(slash_popup),
        "slash_arg_popup": mk(slash_arg_popup),
        "at_popup": mk(at_popup),
        "queue_list": mk(queue_list),
        "queue_edit": mk(queue_edit),
        "block_focus": mk(block_focus),
        "preview": mk(preview),
        "q_list": mk(q_list),
        "q_other": mk(q_other),
        "q_submit": mk(q_submit),
        "ap_unseen": mk(ap_list),
        "ap_list": mk(ap_list),
        "ap_note": mk(ap_note),
        "ap_submit": mk(ap_submit),
        "quit": mk(quit_),
    }


RECOGNIZERS: dict = {}
for _layout in ("focus", "classic"):
    for _state, _fn in _build(_layout).items():
        RECOGNIZERS[(_layout, _state)] = _fn
