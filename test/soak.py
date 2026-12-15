"""Run repeated mock SSE turns and session switches through one real zbit rpc process."""

import argparse
import hashlib
import json
import math
import os
import statistics
import time
from pathlib import Path

from quality_e2e import Rpc, check, fixture
from tui_pty_e2e import focus_reply_chunks


def sample(pid):
    """Sample the child only. Non-Linux hosts still run the behavioral checks."""
    proc = Path("/proc") / str(pid)
    if not (proc / "status").is_file():
        return {}
    status = dict(line.split(":", 1) for line in (proc / "status").read_text().splitlines())
    return {"rss_kib": int(status["VmRSS"].split()[0]),
            "threads": int(status["Threads"]), "fds": len(os.listdir(proc / "fd"))}


def latency(samples):
    ordered = sorted(samples)
    return {"count": len(ordered), "p50_ms": round(statistics.median(ordered), 3),
            "p95_ms": round(ordered[math.ceil(len(ordered) * 0.95) - 1], 3),
            "max_ms": round(ordered[-1], 3)}


def exercise(args):
    start = time.monotonic()
    turns, deltas, readings = [], [], []
    sessions = set()
    with fixture() as (workspace, env, mock), Rpc(args.binary, workspace, env) as rpc:
        rpc.call("initialize")
        while len(sessions) < args.sessions or time.monotonic() - start < args.seconds:
            if sessions:
                check(rpc.call("session/new")["session_ready"], "session/new rejected")
            view = rpc.call("session/messages")
            sid = view["session_id"]
            check(sid and sid not in sessions and not view["messages"], "new session reused history")
            sessions.add(sid)
            for _ in range(args.turns):
                prompt = f"soak {len(sessions)} / {len(turns)} 你好"
                t0 = time.monotonic()
                events = rpc.turn(prompt, f"soak-{len(turns)}")
                turns.append((time.monotonic() - t0) * 1000)
                check(rpc.first_delta_at is not None, "missing streamed text")
                deltas.append((rpc.first_delta_at - t0) * 1000)
                answer = "".join(e["text"] for e in events if e["type"] == "text_delta")
                check(answer == "".join(focus_reply_chunks(1)), "truncated or duplicate SSE reply")
                with mock.lock:
                    check(len(mock.focus_requests) == 1, "unexpected extra inference request")
                    mock.focus_requests.clear()  # Do not benchmark an ever-growing fixture.
            recent = rpc.call("session/messages", limit_turns=1)
            msgs = recent["messages"]
            check(recent["session_id"] == sid and len(msgs) >= 2
                  and msgs[-2]["content"] == prompt and msgs[-1]["content"] == answer,
                  "session history does not match the completed turn")
            readings.append(sample(rpc.process.pid))
            if len(readings) == 1 or len(readings) % 100 == 0:
                print(f"sessions={len(readings)} turns={len(turns)} {readings[-1]}", flush=True)

    # Use median windows after warmup; individual thread/allocator samples can fluctuate.
    window = max(1, min(len(readings) // 4, 20))
    resources = {}
    for key in readings[0]:
        series = [r[key] for r in readings]
        first = statistics.median(series[:window])
        last = statistics.median(series[-window:])
        resources[key] = dict(first=first, last=last, peak=max(series), growth=last - first)
    return {"elapsed_seconds": round(time.monotonic() - start, 3), "sessions": len(sessions),
            "turns_per_session": args.turns, "mock_ttft": latency(deltas),
            "mock_turn": latency(turns), "sample_window": window, "resources": resources,
            "binary_sha256": hashlib.sha256(args.binary.read_bytes()).hexdigest()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--sessions", type=int, default=20)
    parser.add_argument("--turns", type=int, default=10, help="turns per session")
    parser.add_argument("--seconds", type=int, default=0, help="minimum duration, finish the current session")
    parser.add_argument("--max-fd-growth", type=int)
    parser.add_argument("--max-rss-growth-mib", type=int)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    args.binary = args.binary.resolve(strict=True)
    if min(args.sessions, args.turns) < 1 or args.seconds < 0:
        parser.error("sessions and turns must be positive, seconds non-negative")
    for limit in (args.max_fd_growth, args.max_rss_growth_mib):
        if limit is not None and (args.sessions < 2 or limit < 0):
            parser.error("growth budgets need at least two sessions and a non-negative limit")
    if args.output and args.output.exists():
        parser.error("choose a new output file")
    result = exercise(args)
    data = json.dumps(result, indent=2)
    print(data)
    if args.output:
        with args.output.open("x") as out:
            out.write(data + "\n")
    for key, limit, scale in (("fds", args.max_fd_growth, 1), ("rss_kib", args.max_rss_growth_mib, 1024)):
        if limit is not None:
            measurement = result["resources"].get(key)
            check(measurement is not None, f"{key} unavailable on this host")
            check(measurement["growth"] <= limit * scale, f"{key} growth exceeded budget")


if __name__ == "__main__":
    main()
