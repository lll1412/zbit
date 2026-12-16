# RPC client guide

Run `zbit rpc` in the project directory. It reads JSON-RPC 2.0 requests from stdin and writes responses and event notifications to stdout. Send one JSON object per line. Match responses by `id` because events can arrive before a reply.

## Connect to a session

1. Send `initialize` and save `result.snapshot_at_seq`. Request `session_tree` if your client handles subagent events and approvals.
2. Fetch `session/messages` for the current session ID and transcript.
3. Call `session/subscribe` with the saved sequence number as `from_seq`. Check `pending_approvals` on the response.

For a new session with `snapshot_at_seq` equal to zero, the requests look like this.

```jsonl
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"session_tree":true}}}
{"jsonrpc":"2.0","id":2,"method":"session/messages","params":{}}
{"jsonrpc":"2.0","id":3,"method":"session/subscribe","params":{"from_seq":0}}
```

Use `session/children` to list delegated sessions. See the [RPC method table](../src/serve.zig) and [example Python client](../test/quality_e2e.py) for details.

## Switch sessions

Wait for `done` and finish or stop background jobs and delegated work, including work in child sessions. A successful `session/new` or `session/resume` clears transient state, completed jobs, subscriptions and retry receipts. Repeat the connection steps to load the new transcript and subscribe again. A failed switch keeps the active session.

## Recover from a disconnect or retry

The event replay buffer and the retry response cache each hold up to 4,096 entries or 8 MiB of payload, whichever limit comes first. These limits apply to transient data. The conversation remains in its session log.

| Error | Next step |
| --- | --- |
| `-32010` · Event cursor expired | Repeat `initialize`, refresh `session/messages` and subscribe from the new `snapshot_at_seq`. |
| `-32012` · Receipt expired or the session reached its 65,536-ID limit | Inspect the operation's outcome before issuing another request. Use a distinct `client_op_id` for each new operation and reuse it only when retrying the same operation. |

## Track and cancel jobs

Each session retains all live jobs and the 64 most recently completed jobs. A job completes when the process exits and both output streams drain. Expired IDs disappear from `job` and `jobs/list`. Job IDs keep increasing across session switches.

`jobs/kill` returns `killed: true` only after a termination signal ends the job and both streams drain. The `job` tool reports `JOB_ALREADY_EXITED` if the process had already exited. If the 400 ms drain window expires, `JOB_CANCEL_PENDING` leaves the job available for `tail` and `wait`.

On Linux, cancellation also checks up to 64 descendants for separate process groups using procfs and temporary pidfds. Detached or inaccessible processes can survive. Other platforms signal the original process group.

[Session boundary tests](../test/session_rpc.py) · [Terminal session recovery](USAGE.md#sessions-and-recovery)
