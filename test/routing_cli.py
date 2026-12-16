"""Exercise CLI/RPC provider routing and terminal color switches in isolated processes."""

import argparse
import json
import re
import unittest
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import patch

import quality_e2e as q
import tui_e2e_lib as pty


class Routing(unittest.TestCase):
    def setUp(self):
        # A disabled service must receive no HTTP request, even if its rows are hidden.
        self.routes = []
        original = q.make_handler

        def record_routes(mock):
            class Handler(original(mock)):
                def do_GET(handler):
                    self.routes.append(handler.path)
                    super().do_GET()
            return Handler

        stack = ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(patch.object(q, "make_handler", record_routes))
        self.ws, self.env, self.mock = stack.enter_context(q.fixture())

    def cli(self, *args, code=0):
        return q.cli(binary, self.ws, self.env, *args, code=code)

    def providers(self, enabled=True):
        base = self.env.pop("ZBIT_ENDPOINT").rsplit("/", 1)[0]
        cfg = Path(self.env["ZBIT_CONFIG_DIR"])
        cfg.mkdir()
        services = {n: {"base_url": f"{base}/{n}", "enabled": n == "one" or enabled}
                    for n in ("one", "two")}
        (cfg / "config.json").write_text(json.dumps(
            {"provider": "one", "model": "shared", "providers": services}))
        keys = cfg / "credentials.json"
        keys.touch(mode=0o600)
        keys.write_text(json.dumps({"providers": {n: {"api_key": f"demo-{n}"} for n in services}}))

    def test_disabled_rpc_discovery(self):
        self.providers(enabled=False)
        with q.Rpc(binary, self.ws, self.env) as rpc:
            rpc.call("initialize")
            rows = rpc.call("models/refresh")["models"]
        self.assertEqual({m["provider_id"] for m in rows}, {"one"})
        self.assertEqual(set(self.routes), {"/one/models"})

    def test_disabled_cli_discovery(self):
        self.providers(enabled=False)
        for action in ("list", "refresh"):
            with self.subTest(action=action):
                self.routes.clear()
                rows = json.loads(self.cli("model", action, "--json"))["providers"]
                self.assertEqual(self.routes, ["/one/models"])
                self.assertEqual([p["id"] for p in rows if p.get("models")], ["one"])

    def test_disabled_explicit_discovery(self):
        self.providers(enabled=False)
        for args in (("list", "--provider", "two"), ("refresh", "two")):
            with self.subTest(args=args):
                self.routes.clear()
                self.cli("model", *args, "--json", code=2)
                self.assertEqual(self.routes, [])

    def nested_model(self):
        self.providers()
        providers = json.loads(self.cli("model", "list", "--json"))["providers"]
        row, = [m for p in providers if p["id"] == "two"
                for m in p["models"] if m["id"] == "two/nested"]
        self.assertEqual(row["qualified_id"], "two/two/nested")
        return row

    def test_rpc_selection_survives_restart(self):
        row = self.nested_model()
        with q.Rpc(binary, self.ws, self.env) as rpc:
            rpc.call("initialize")
            rpc.call("models/refresh")
            rpc.call("model/select", provider="two", model=row["id"])
        self.cli("run", "--no-save", "hello")
        self.assertEqual(self.mock.pair_requests, [("two", row["id"], True)])

    def test_model_use_survives_restart(self):
        row = self.nested_model()
        selected = json.loads(self.cli("model", "use", row["qualified_id"], "--json"))
        self.cli("run", "--no-save", "hello")
        self.assertEqual(self.mock.pair_requests, [("two", row["id"], True)])
        self.assertEqual((selected["provider"], selected["model"]), ("two", row["id"]))

    def test_model_override_is_transient(self):
        row = self.nested_model()
        self.cli("run", "--model", row["qualified_id"], "--no-save", "hello")
        self.cli("run", "--no-save", "again")
        self.assertEqual(self.mock.pair_requests, [("two", row["id"], True), ("one", "shared", True)])

    def test_explicit_provider_preserves_other_prefix(self):
        self.providers()
        for mode in ("override", "persist"):
            with self.subTest(mode=mode):
                self.mock.pair_requests.clear()
                if mode == "persist":
                    self.cli("model", "use", "--provider", "two", "one/nested")
                    self.cli("run", "--no-save", "hello")
                else:
                    self.cli("run", "--provider", "two", "--model", "one/nested", "--no-save", "hello")
                self.assertEqual(self.mock.pair_requests, [("two", "one/nested", True)])

    def color_count(self, *args):
        self.env.update(TERM="xterm-256color", COLORTERM="truecolor", LC_ALL="en_US.UTF-8")
        self.cli("config", "set", "model", "fixture-text")
        self.cli("config", "set", "tui.theme", "dark")
        # Patch the module where PtySession resolves ZBIT_BIN, even before zig-out exists.
        with patch.object(pty, "ZBIT_BIN", binary):
            session = pty.PtySession(self.ws, self.env, cols=110, rows=32, extra_args=list(args))
        try:
            session.wait_for(lambda s: "fixture-text" in s.full_text(), desc="home")
            session.write(b"\x10")
            session.wait_for(lambda s: "Models and context" in s.full_text(), desc="settings")
            session.write(b"\x1b")
            session.wait_for(lambda s: "Ask anything" in s.full_text(), desc="home after settings")
        finally:
            session.close_and_assert_clean()
        # Ignore resets and typography. Count indexed/RGB and standard/bright ANSI colors.
        return sum(bool(re.search(rb"(?:^|;)(?:[34][0-8]|9[0-7]|10[0-7])(?:[:;]|$)", params))
                   for params in re.findall(rb"\x1b\[([0-9;:]*)m", session.screen.raw_bytes))

    def test_default_terminal_has_colors(self):
        self.assertGreater(self.color_count(), 0)

    def test_no_color_environment(self):
        self.env["NO_COLOR"] = "1"
        self.assertEqual(self.color_count(), 0)

    def test_no_color_flag(self):
        self.assertEqual(self.color_count("--no-color"), 0)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    binary = parser.parse_args().binary.resolve(strict=True)
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(Routing)
    raise SystemExit(not unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful())
