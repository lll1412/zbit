# zbit

Zbit is a coding agent for the terminal. Connect a local or hosted OpenAI-compatible model, ask it to trace a bug, and review the edits and test results in the same session. Delegate work to subagents or resume a saved session later.

[Install](#install-and-update) · [First session](#first-session) · [Terminal guide](docs/USAGE.md) · [Examples for scripts](#run-a-single-task)

<a name="install--auto-update"></a>

## Install and update

The [latest release](https://github.com/lll1412/zbit/releases/latest) includes binaries for Linux and macOS on x86_64 and ARM64. The installer selects the right binary, verifies its SHA-256 checksum and puts it in `~/.local/bin`.

```sh
curl -fsSL https://raw.githubusercontent.com/lll1412/zbit/main/install.sh | sh
zbit -v
```

If your shell cannot find `zbit`, add `~/.local/bin` to your `PATH`. To check for a newer release, run `zbit update --check`. Run `zbit update` to install it. You can also select a release by tag with `zbit update v0.5.0`.

## First session

1. Run `zbit` in the directory you want to work on.
2. Choose a provider preset or **Custom**. For a local server, enter its OpenAI-compatible API base URL, such as `http://localhost:8000/v1`. Supply a key if the service requires one.
3. Choose a model that supports Chat Completions and tool calls. If the server lists only one model, Zbit selects it automatically. Type a task and press **Enter**.

For example, try this in a repository that has a CLI and a test suite.

> Trace how the CLI handles an unknown flag. Show me the relevant code and tests, then propose a regression test. Wait for my approval before editing files.

With the default `ask` setting, Zbit asks for approval before editing files or running shell commands. Review each request in the terminal. To change providers or models later, use `/provider` or `/model`.

## Working in the terminal

| Goal | How |
| --- | --- |
| Include a file or image | Type `@` and search by path. Images require a vision-capable model. |
| Check a proposed edit | Press `t` in the approval panel to switch diff views, or `f` for the full preview. |
| Follow delegated work | Open `/agents` to inspect a child session or stop a task. |
| See context and token usage | Open `/context` and move between turns with the arrow keys. |
| Resume work | Run `zbit --continue` in the same project, or use `zbit session list` followed by `zbit --resume <ID>`. |
| Revisit an earlier turn | Use `/rewind` to preview which messages and files can be restored. |
| Find commands and settings | Type `/` to search commands or press **Ctrl+P** for settings. |

See the [terminal guide](docs/USAGE.md) for keyboard shortcuts, image limits, approvals and tool profiles.

## Run a single task

After [setting up a provider](docs/USAGE.md#providers-and-models), use `zbit run` to send a prompt without opening the terminal UI. Pass `-` to read from standard input.

```sh
zbit run "Find where this project parses command-line arguments."
{
  printf '%s\n' 'Review this staged diff for missing tests.'
  git diff --staged
} | zbit run --no-save -
```

The second command sends the prompt and staged diff to the selected provider. Use `--no-save` for a fresh run without saving a session. Check the diff for sensitive data before sending it.

## Documentation

- [Usage and configuration](docs/USAGE.md) · [RPC client guide](docs/RPC.md)
- [Feature inventory](docs/CAPABILITIES.md) · [Test coverage](test/ACCEPTANCE.md) · [Benchmarks](bench/README.md)
- [Build from source and contribute](CONTRIBUTING.md) · [Architecture](docs/DESIGN.md)
