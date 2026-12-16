"""Exercise the real terminal through the gateway's private Unix socket."""
import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "test"))
from tui_e2e_lib import PtySession

with PtySession(Path.cwd(), dict(os.environ, TERM="xterm-256color", LANG="en_US.UTF-8"),
                extra_args=["session", "attach", "--socket", sys.argv[1]]) as pty:
    pty.wait_for(lambda screen: "web-prompt" in screen.full_text(), timeout=5, desc="web transcript")
    pty.write(b"terminal-prompt\r")
    pty.wait_for(lambda screen: "terminal-reply" in screen.full_text(), timeout=5, desc="terminal reply")
