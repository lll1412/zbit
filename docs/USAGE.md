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

**Write to** lists the additional files or directories the command wants to modify. **Outside the OS sandbox** means the command would run without the OS sandbox for this invocation. Press `f` to inspect the command and paths in full screen, scroll with ↑↓, then press Esc to return before deciding. For file changes, `t` switches between split and unified views.

The screenshots show a sample project with scripted model replies. Zbit applied the edit and ran the tests in that project.

<a name="sessions-and-recovery"></a>

## Resume a session

From the same project directory, run `zbit -c` or `zbit --continue` to reopen the conversation you were viewing when you quit. This works even if you only reread an older conversation. Closing an empty home screen leaves that choice intact.

If Zbit has no record of your last visit or the session was deleted, it opens the most recently updated saved session. To choose a specific conversation, run `zbit session list` and then `zbit --resume <ID>`. Scripts using `zbit run -c` still use the most recently updated session.

Use `/rewind` to preview what you can restore. Check the file list before confirming. A rewind can’t undo external effects such as a Git push.

## Manage queued messages

During a reply, Enter follows your configured input mode. Alt+Enter uses the other mode. Press Ctrl+Q to review the queue, ↑ or ↓ to select, Enter to edit, and Delete then Enter to remove. Press S to steer the current turn. Reviewing holds the next follow-up until you leave the queue.

After a stop, failure or crash, reopen the same session. Pending messages stay separate from the draft. If the queue is paused, press Ctrl+Q to review it. Press F to convert a stale steer into a follow-up and R to resume. Check uncertain tool effects before using `/reconcile`. Interrupted turns never restart automatically. Unsubmitted drafts and `--no-save` sessions have no restart guarantee.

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

- Type `/` to browse commands. **Tab** completes the selected name and adds one space. **Enter** runs it. Try `/contex`, then **Tab** to complete `/context` and **Enter** to see usage.
- Type `/the` and press **Tab** to see themes. Press **↑↓** to preview, **Enter** to apply or **Esc** to cancel. **Ctrl+P** opens settings.
- New text briefly takes on the theme's accent color. In **Ctrl+P**, turn off **Motion** to remove the tint and leave **Smooth output** on to keep the same text pacing.
- Follow the latest reasoning preview, command or file path in the progress row. Click the row to inspect this turn or press **Ctrl+O** to toggle all steps.
- The line below a reply shows the model and total elapsed time. When enough data is available it also shows the generation rate, excluding time spent waiting or running tools.
- Use `/agents` to check delegated work and `/context` to inspect token usage.
- Run `zbit --help` for CLI options or `zbit update` to get a newer release.

[RPC client guide](RPC.md) · [Features and limitations](CAPABILITIES.md) · [Architecture](DESIGN.md) · [Contributing](../CONTRIBUTING.md)
