# RPC client guide

For WebSocket authentication, browser connections and shared terminal access, see the [gateway guide](../gateway/README.md).

Run `zbit rpc [-C DIR] [--tools core|full|minimal]` in the project directory. It reads JSON-RPC 2.0 requests from stdin and writes responses and event notifications to stdout. Send one JSON object per line. Match responses by `id` because events can arrive before a reply.

## Connect to a session

1. Send `initialize` and save `result.snapshot_at_seq`. Request `session_tree` if your client handles subagent events and approvals.
2. Fetch `session/snapshot` and use its newer `snapshot_at_seq` as the boundary for rendering and replay.
3. Call `session/subscribe` with the saved sequence number as `from_seq`. Check `pending_approvals` and `pending_questions` on the response.

For a new session with `snapshot_at_seq` equal to zero, the requests look like this.

```jsonl
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"session_tree":true}}}
{"jsonrpc":"2.0","id":2,"method":"session/snapshot","params":{}}
{"jsonrpc":"2.0","id":3,"method":"session/subscribe","params":{"from_seq":0}}
```

Use `session/children` to list delegated sessions. See the [RPC method table](../src/serve.zig) and [example Python client](../test/quality_e2e.py) for details.

## Refresh a live conversation

A snapshot does not create a subscription. It includes the session ID, branch generation, completed transcript window, queue, running flag, current turn ID, live root events and pending interactions. Load earlier pages with `session/messages {cursor: before_cursor}`. The default busy guard remains in place. Explicit `allow_active: true` reads a bounded history copy that may include the current user message.

Apply `live_events` once, in order. They have the same shape as notification `params`. A root `turn_started` identifies the prompt, turn and original operation. Use the two pending arrays as the authority for interaction cards. Match resolutions by session, generation and approval or question ID. Root events can omit the session ID. A cancelled question emits `question_resolved` with `cancelled: true`. If `live_truncated` is true, the live prefix exceeded 4 MiB. Show a partial state and fetch a fresh snapshot at completion.

Read `session/catch_up {sub_id, limit}` until `has_more` is false. Replay `events[].payload.params` and deduplicate against live notifications by sequence within the same process and session. An expired cursor requires a fresh snapshot. Release unused subscriptions with `session/unsubscribe {sub_id}`. The browser gateway already buffers notifications during open and sends the snapshot first. Use the [browser SDK](../sdk/typescript/client.ts) with the [WebSocket schema](../sdk/protocol.schema.json).

### Write targets

Supply `root_session_id` and `root_generation` to guard writes, including retries. These fields are optional on stdio. The gateway also requires its process `handle`. For child interactions supply the child's `session_id` and `branch_generation` separately. A stale target returns `-32010` before a receipt can be reused. A guarded answer to a resolved question returns `-32602`. Refresh after rewinding. Preserve unsent drafts on failure.

| Method | Contract |
| --- | --- |
| `turn/send` | Nonblank `prompt`. Pass a unique `client_op_id` for retry correlation and to match a `turn_started` event or a validation failure that emits only `done`. Optional `expected_turn` and `expected_version` guard the enqueue. |
| `turn/interrupt` | With scope `current_turn` on the root session, an optional `turn_id` limits cancellation to the matching active turn. The root `session_id` may be explicit or omitted. A stale target returns `interrupted: false`. Only send a deferred stop if the matching `turn_started` advertises `targeted_interrupt: true`. Older servers may ignore `turn_id`. Without `turn_id`, durable interrupts also accept `expected_turn` and `expected_version`. |
| `turn/inject` | Nonblank `text` and optional `mode` of `steer` or `follow_up`. Pass `expected_turn` (and optional `expected_version`) on durable injections to bind the input to an active turn; `steer` requires an active turn. Alternatively, for `steer`, set `if_active` to true (with optional `turn_id` pinning that turn): a closed or mismatched turn returns `accepted: false` without enqueueing anything, and clients should only defer such a steer across start or acknowledgement events when `turn_started` advertises `targeted_steer: true` with the matching `turn_id`. |
| `queue/list`, `queue/edit`, `queue/remove` | Edit an item by stable `id` with new `text`, `mode` or both. Supply `expected_version` on edits and removals. An already consumed ID returns `-32602`. A change exceeding the 4 MiB queue budget, including JSON escaping and item overhead, returns `-32011` and leaves the existing items intact. |
| `queue/hold` | While a turn runs, use `expected_turn` and `expected_version` to defer the next follow-up during review. A hold lets the current turn finish. |
| `queue/resume` | Check `expected_version` before explicitly resuming. To release your review automatically, also pass the original `held_version` as `expected_hold`. A stop or restart invalidates that release. |
| `queue/receipt` | Look up the original `client_op_id` as `operation_id`. The WebSocket gateway also needs the original `method`. |
| `session/fork` | Copy a verified idle, nonempty root WAL with no delegation records, incomplete turns or unresolved calls. Returns an independent session ID in the same workspace. |
| `workspace/tree`, `workspace/read` | Relative `path`, optional for the root listing. Reuse file reference exclusions. Limits are 4,096 entries or 256 KiB of text. Check `truncated`. |
| `jobs/tail` | Poll by `job_id`. Returns `running`, `total_bytes`, `truncated` and the last 32 KiB of output as text. |
| `session/close` | Use `if_idle: true` to reject closure while work remains. Disconnecting a browser only detaches that peer. Closing the RPC transport interrupts active work and stops dispatch. Saved user input remains in the session log. |

An optional `tool_index` on `tool_start` and `tool_end` identifies a call within its model step. Match outstanding calls by this index even when a provider repeats a `call_id` and a later call finishes first. Indices can be reused in the next step.

Tool transcript entries can carry `call_id`, `duration_ms` and `display` with structured diffs. Older logs, oversized displays and sensitive previews can omit display data. Use the text result as a fallback.

For a shell command with an explicit working directory, the approval preview can include both the requested `cwd` and the execution plan’s `resolved_cwd`. Use these fields to show where the command will run. The argument summary can be truncated.

Successful root turns can include `turn_summary` on the final `done` event and the corresponding assistant transcript entry. Its `model` identifies the model used for the reply. The `elapsed_ms` field includes tool execution and waiting. The `tok_per_sec` field counts output tokens over combined decode time. Zero means the sample was too short or unreliable. Older sessions can omit the entire summary.

## Recover the root queue

Read `queue` from `session/snapshot` or `session/subscribe`. Refresh with `queue/list` on `queue_changed`, `turn_started` and `done`. Each item carries `id`, `client_op_id`, `text` and `mode`. The view includes `version`, `paused`, `held_version` and `interrupted_turn_id`. Zero means no active review or interrupted turn respectively. A stale guard returns `-32010`. Refresh and preserve any unsaved edit.

With a writable WAL the server syncs each change before acknowledging it. Operation IDs are optional on stdio. Supply a unique one of up to 256 bytes for each root send, injection, interrupt, edit, removal, hold or resume. Keep the ID and original arguments until the outcome is known. Identical retries survive a restart and return the acceptance or current queue view. Reusing the ID with different arguments returns `-32602`. The session holds up to 262,144 queue operation IDs within the 128 MiB WAL limit. A fork starts an independent ID namespace. After a rewind, old operations cannot run on the new branch. A session without a WAL only keeps in-memory state.

| Receipt state | Meaning |
| --- | --- |
| `unknown` | No receipt was found in this scope. Verify the session, identity and method before retrying. |
| `queued` | The input is pending or being prepared. |
| `applied` | A turn or a steering note consumed the input. Check the transcript for completion. |
| `removed`, `rejected` | A user removed the input or attachment validation failed. Submit corrections under a fresh ID. |
| `committed` | A queue control change was recorded. |

Reopen the original session to recover. Pending follow-ups can run automatically if the previous turn ended safely. An unclosed turn, failure, stop, unfinished review or stale steering message pauses remaining work. Resolve unknown tool outcomes with `outcome/reconcile` after checking their effects. A resume while outcomes remain unknown returns `-32005`. Convert stale steering messages to `follow_up` or remove them before resuming. A blocked queue returns `-32011`. The server never reruns an interrupted turn automatically. External effects, live streams and approvals cannot be reconstructed from a queue receipt.

The WAL retains message text and edit history, including removed inputs. This version reads older logs. Older binaries may reject WALs containing `queue_change` or `queue_steer`. Back up saved sessions before downgrading.

## Switch sessions

Wait for `done` and finish or stop background jobs and delegated work, including work in child sessions. A successful `session/new` or `session/resume` clears transient state, completed jobs, subscriptions and process-local receipts. The target WAL restores its own queue and durable receipts. Repeat the connection steps to load the new transcript and subscribe again. A failed switch keeps the active session.

## Handle expired events and retries

Events and process-local receipts for other RPC methods can expire while the conversation remains in the session log.

| Error | Next step |
| --- | --- |
| `-32010` · Event cursor expired | Refresh `session/snapshot` and subscribe from the new `snapshot_at_seq`. |
| `-32012` · Receipt expired or the session reached its operation ID or WAL limit | Inspect the operation's outcome before issuing another request. Use a distinct `client_op_id` for each new operation and reuse it only when retrying the same operation. |

## Track and cancel jobs

Each session keeps live jobs and a limited history of completed jobs. A job completes when the process exits and both output streams drain. Expired IDs disappear from `job` and `jobs/list`. Job IDs keep increasing across session switches.

`jobs/kill` returns `killed: true` only after a termination signal ends the job and both streams drain. The `job` tool reports `JOB_ALREADY_EXITED` if the process had already exited. If cancellation cannot be confirmed in time, `JOB_CANCEL_PENDING` leaves the job available for `tail` and `wait`.

On Linux, cancellation also checks for descendants in separate process groups. Detached or inaccessible processes can survive. Other platforms signal the original process group.

[Session boundary tests](../test/session_rpc.py) · [Terminal session recovery](USAGE.md#resume-a-session)
