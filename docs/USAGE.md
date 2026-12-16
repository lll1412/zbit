# Using Zbit

[Getting started](../README.md) · [Providers](#providers-and-models) · [Shortcuts](#keyboard-shortcuts) · [Sessions](#sessions-and-recovery) · [Permissions](#permissions-and-tools) · [Settings](#terminal-settings)

## Installation options

The [quick install](../README.md#install-and-update) uses a release binary. If you have a checkout, run `sh install.sh --help` to see the options. Use `--dir PATH` to choose an installation directory or `--version TAG` to select a release. For local builds, see [Build from source](../CONTRIBUTING.md).

## Providers and models

Use `/provider` to add or edit a connection. A provider has a stable ID, a display name, an API base URL and, if required, an API key. Enter the key in the setup form to keep it out of your shell history. The form shows when an environment key is available. Zbit checks the model list before saving. Press **Esc** to leave setup and keep your draft.

For a local service, substitute its actual URL in this example.

```sh
zbit provider add local --base-url http://localhost:8000/v1 --default
zbit provider list
zbit provider test local
zbit model list
```

Use `zbit model use <provider>/<model>` to select an ID from the list. In the terminal, open `/model` and type to filter. **Ctrl+F** changes the provider filter, **Ctrl+R** refreshes the list and `*` toggles a favorite. Press **Enter** to select. If a service does not list its models, check the URL or enter the model ID manually. A successful list request only verifies model discovery.

Switch away from the active provider before disabling or removing it. Disabled providers are skipped during discovery. Renaming a provider keeps its ID and credentials.

A configured URL, `--base-url`, `ZBIT_ENDPOINT`, `ZBIT_BASE_URL` or `OPENAI_BASE_URL` can bypass setup. Headless runs need an endpoint before they start. Check the active settings with `zbit config` and see which file supplied a value with `zbit config explain tui.theme`.

| File | Contents |
| --- | --- |
| `~/.config/zbit/config.json` | User settings and provider definitions |
| `~/.config/zbit/credentials.json` | Provider keys, stored separately with mode `0600` |
| `.zbit/config.json` | Project settings. Sensitive options such as providers and permissions are restricted to the user configuration. |

## Keyboard shortcuts

Type `/` in an empty draft to search by command, purpose or shortcut. Use **Tab** to complete a match, **Enter** to confirm and **Esc** to close the list.

| Key | Action |
| --- | --- |
| `Ctrl+P` | Open settings. Move with arrows or Tab. Press Enter for options or Esc to return to the draft. |
| `Ctrl+G` | Edit the draft in `$VISUAL` or `$EDITOR`, falling back to `vi`. |
| `Ctrl+S` | Stash, restore or swap a draft, including the cursor position and pasted content. |
| `Ctrl+R` in an empty draft | Recall a failed request for editing. |
| `Alt+Enter` | Insert a newline. During a running turn with a draft, switch between steering the current turn and queuing a follow-up. |
| `Ctrl+Q` | Manage queued messages. Enter edits, Alt+Enter steers, Delete then Enter removes, Ctrl+Z restores the last removal. |
| `Esc` during a turn | Interrupt and return queued follow-ups to the editor. |
| `Ctrl+B` | Toggle the session sidebar at widths of 120 columns or more. |
| `Ctrl+O` | Expand all steps, collapse them, then restore the previous folds. |
| `Alt+↑` or `Alt+↓` | Move between foldable blocks. Enter or Space toggles the block. |
| `Ctrl+D` on the changed-file summary | Review edits. Left and right select a change, up and down scroll. |
| `Ctrl+V` or `Alt+I` | Attach a clipboard PNG or preview a local image. |

## Files and images

Type `@` at a word boundary and search for a file or skill. Enter inserts the reference without sending the message. Paths with spaces are quoted, as in `@"assets/report daily.md"`. Backspace immediately after insertion removes the reference. Large pastes appear as a single placeholder and expand on submission.

File suggestions, attachments and workspace previews skip symlinks, build outputs, `.git`, `.zbit` and `node_modules`. Zbit reads `.git/info/exclude` and nested `.gitignore`, `.ignore`, `.rgignore` and `.zbitignore` files. Excluding a directory skips its contents. You can add patterns to either user or project settings.

```json
{"files": {"exclude": ["**/*.private", "generated/"]}}
```

Both lists apply even when you type the path manually. These filters govern references. Tool access has separate [permission settings](#permissions-and-tools).

Select a workspace PNG, JPEG, GIF or WebP with `@`, or paste its path. On Linux, clipboard import uses `wl-paste` or `xclip`. **Alt+I** previews a local image, **Esc** closes it. Kitty can display PNGs directly. On Linux, `ffmpeg` can generate first-frame thumbnails.

Sending a message includes image data in the request to the selected provider. Use a vision-capable model. Remove an image from the draft to exclude it. The limits are four images, 4 MiB per image, 8 MiB per message and 24 MiB across active history. Queue image follow-ups for the next turn. Clipboard imports create a private local copy immediately. The running session retains the latest 64 clipboard handles.

## Sessions and recovery

Run `zbit --continue` from the same project to reopen the most recent saved session. For a specific conversation, use `zbit session list` and pass its ID to `zbit --resume <ID>`. You can also run `zbit session resume <ID> -p "Continue the investigation"`. A saved log path is accepted in place of the ID.

- **Delegated work.** Open `/agents` to inspect a child transcript or stop a task. Press **Esc** to return to the parent. Resume the parent session to return to its children. Child logs cannot be resumed as independent root sessions.
- **Background commands.** Open `/jobs` to inspect running work. Use `/status` for session details.
- **Interrupted tools.** If a result is unknown, inspect the affected file or service first. Open `/reconcile`, select the call, press Enter to review it, then `y` to record a verified outcome. This does not rerun the tool. Writes remain blocked until pending calls are resolved.
- **Undoing a turn.** Open `/rewind`, select a turn and review the restore plan. Choose the conversation, files with saved snapshots, or both. Press `r` to recheck conflicts. A restore can stop after some files have changed. External command effects remain. The terminal command `/fork` opens the same workflow. The CLI flag `--fork` is unsupported.

Use `zbit session inspect <PATH> --json` to inspect a session log without changing it. On resume, Zbit can repair an incomplete last record after a verified prefix. It rejects a nonempty log with no valid record.

For a disposable turn, use `zbit run --no-save "Summarize the test layout"`. This option is limited to fresh headless runs and cannot be combined with `--resume` or `--continue`. It does not prevent the selected provider from receiving the request.

## Permissions and tools

The tool profile selects the built-in tools available to the model. Choose one with `--tools`.

| Profile | Built-in tools |
| --- | --- |
| `core` (default, alias `coding`) | Read, find, grep, edit, write, foreground shell commands and task delegation. Interactive sessions also support follow-ups to subagents and questions to the user. |
| `full` | Adds background jobs, job control and todos. Headless runs can also use `send_input` and `wait_agent`. |
| `minimal` | Shell commands and job control. |

Use **Ctrl+P → Approvals** or `--permission-mode` to control when Zbit asks. Selecting an approval row does not grant permission. Inspect the request, then confirm the decision. In a diff preview use `t` for unified or split view and `f` for fullscreen.

| Mode | Behavior |
| --- | --- |
| `ask` (default) | Requests approval for changes and shell commands. |
| `auto` | Allows ordinary workspace edits and confined commands. Requests outside the permitted scope can still require approval. |
| `full-access` | Allows tools to run without the normal approval prompts. Global deny rules still apply. |

**Command sandbox** controls OS isolation independently of approval prompts. Run `zbit doctor --json` to check host support. Linux uses Landlock and macOS uses Seatbelt. When isolation is unavailable, `--sandbox-enforcement strict` refuses restricted commands and `auto` requests one-time approval to proceed without isolation. The `off` setting disables OS isolation.

### MCP servers

The MCP client is disabled by default. Configure trusted servers in `~/.config/zbit/mcp.json` and keep the file private. The registry must be writable only by its owner. Project registries and inline secrets are rejected. Use `env_refs` to reference environment variables. Enable **MCP client** in **Ctrl+P** or run `zbit config set mcp.enabled true`. Restart the session if prompted. Open `/mcp` to inspect servers.

The agent discovers tools through `mcp_search` and invokes them through `mcp_call`. In `ask` and `auto`, an external call requires approval unless a trusted rule explicitly allows it.

## Terminal settings

- **Language.** Press **Ctrl+P**, then `a`, and choose **Language**. Set `zbit config set tui.language zh` or `zbit config set tui.language en`. Run `zbit config unset tui.language` to follow the system locale.
- **Appearance.** Preview themes with `/theme`. Change fonts and zoom in your terminal emulator. The optional [Kitty profile](../contrib/kitty-openmono.conf) and [launcher](../contrib/zbit-openmono) use OpenMono. For SSH, configure fonts on the client.
- **Code.** Use `zbit config set tui.code_line_numbers off` to hide line numbers in code blocks. Diff views keep both file positions.
- **Cursor.** Set `tui.cursor_shape` to `beam`, `block` or `underline` and `tui.cursor_blink` to `on` or `off`. The terminal controls which settings it can display.
- **Motion and notifications.** Turn off `tui.shimmer` for static highlights or `tui.smooth_timeline` to display incoming text immediately. Set `tui.notify` to `auto`, `osc9`, `bell` or `off`.
- **Timeline.** Open `/timeline` or press **Ctrl+P**, then `t`. Use the arrows to adjust detail, Space to expand **Tools & thinking**, `u` to undo and `r` to preview defaults. Enter saves and Esc cancels.
- **Usage.** On the bottom row, `»` shows decode speed, the circle shows context usage and `↺` shows the cache hit rate. Click the metrics or open `/context` to inspect a turn. Decode speed excludes tool and approval waits. Context reflects the latest prompt. Cache hit rate uses prompt tokens reported by the provider. A tilde marks an estimate and a dash indicates unavailable data. Run `/compact` to compress the conversation manually.
