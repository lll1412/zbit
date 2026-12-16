# Working with Zbit

[Home](../README.md) · [简体中文](USAGE.zh-CN.md)

## Connect a model

Start `zbit` in the folder you want to work on. You can use a cloud service or a model running on your own machine.

- **Cloud service** — Pick your provider and enter its API key in the setup form. If your provider is missing, choose **Custom** and enter the API base URL from its documentation.
- **Local server** — Start the server, choose **Custom** and enter its API base URL. For example, a server on port 8000 might use `http://localhost:8000/v1`.

Use a service that supports the OpenAI Chat Completions API and a model that can call tools. To switch later, type `/model`. To change the connection, use `/provider`.

If your shell can’t find `zbit` after installation, try `~/.local/bin/zbit`. If that works, add `~/.local/bin` to your `PATH`.

## Point to the right file

Type `@` and choose a file. You can ask a question before making a change.

> In `@search.py`, why does a search for `readme` miss `README.md`?

For a visual bug, attach a screenshot and use a model that can read images. The files and images you share go to the selected provider.

## Review an edit

In the [file search example](../README.md#what-changed), the old line compares the strings as typed. The new line calls `casefold()` on both strings before comparing them.

![Zbit asks for permission to change search.py and highlights the two calls to casefold()](images/approve.png)

Choose **Allow once** to apply just this change. If the scope looks wrong, choose **Deny with note** and explain what you want. Review the test command separately when prompted.

The screenshots show a sample project with scripted model replies. Zbit applied the edit and ran the tests in that project.

<a name="sessions-and-recovery"></a>

## Resume a session

From the same project directory, run `zbit --continue`. To pick an older conversation, run `zbit session list` and then `zbit --resume <ID>`.

Use `/rewind` to preview what you can restore. Check the file list before confirming. A rewind can’t undo external effects such as a Git push.

## Ask from a script

Once you’ve connected a model, pass a prompt on the command line or pipe one in.

```sh
zbit run "Which command runs the tests in this project?"
{
  printf '%s\n' 'Review this staged diff for missing tests.'
  git diff --staged
} | zbit run --no-save -
```

The second example sends the staged diff to your provider. Check it for secrets first. `--no-save` keeps this task out of the local session list.

## Find more

- Type `/` to browse commands or press **Ctrl+P** to open settings.
- Use `/agents` to check delegated work and `/context` to inspect token usage.
- Run `zbit --help` for CLI options or `zbit update` to get a newer release.

[RPC client guide](RPC.md) · [Features and limitations](CAPABILITIES.md) · [Architecture](DESIGN.md) · [Contributing](../CONTRIBUTING.md)
