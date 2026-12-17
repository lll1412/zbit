"""Check durable invariants and optionally compare two same-host ReleaseFast reports."""

import argparse
import json
import math
import statistics
from pathlib import Path


def validate(report):
    """Return lower-is-better metrics after checking that the workload actually ran."""
    def require(ok, message):
        if not ok:
            raise ValueError(message)

    require(report["suite_version"] == 2, "unsupported suite version")
    micro = report["layer1_microbench"]
    require(micro["sse_scanner"]["heap_allocs"] == 0, "SSE scanner allocated")
    require(micro["arena_1000_turns"]["post_stabilize_allocs"] == 0, "unstable arena")
    require(micro["wal_replay_bench"]["hydrated_messages"] > 0, "empty replay")
    loop = report["layer3_e2e_15step_tool_loop"]
    require((loop["tool_calls"], loop["llm_hops"]) == (15, 16) and loop["wal_bytes"] > 0,
            "incomplete tool loop")
    metrics = {
        "binary_bytes": report["binary_size_bytes"],
        "tool_loop_ms": loop["wall_ms"],
        "grep_us": micro["grep_src_literal"]["wall_p50_ns"] / 1000,
        "wal_resume_us": micro["wal_replay_bench"]["resume_wall_p50_ns"] / 1000,
        "rpc_4m_us": micro["rpc_frame_bench"]["frame_4mb"]["wall_p50_ns"] / 1000,
        "list_warm_us": micro["session_list_bench"]["warm_p50_ns"] / 1000,
    }
    commands = {row["label"]: row for row in report["layer2_cold_start"]}
    for name in ("zbit --version", "zbit config", "zbit ext list"):
        require(commands[name]["samples"] >= 10, "startup sample count too small")
        metrics[name + " p50_ms"] = commands[name]["p50_ms"]
    for layout in ("focus", "settings"):
        workload = report["tui_workbench"][layout]
        require(workload["tui_layout"] == layout, f"wrong layout for {layout}")
        cases = workload["tui_render"]
        # A legacy baseline measured all turns only in its "off" case.
        legacy = bool(cases) and "fold_mode" in cases[0]
        field, modes = ("fold_mode", ("auto", "off")) if legacy else ("details", ("inherit", "expanded"))
        require(len(cases) == 4 and {(t["turns"], t[field]) for t in cases}
                == {(n, mode) for n in (100, 1000) for mode in modes}, f"incomplete {layout}")
        for t in cases:
            require(t["samples"] > 0 and t["cache_hits"] > 0, f"{layout} not warmed")
            if legacy and t[field] == "auto":
                continue
            mode = "inherit" if legacy else t[field]
            key = f"{layout}_{t['turns']}_{mode}"
            metrics[key + "_p95_us"] = t["wall_p95_ns"] / 1000
            metrics[key + "_frame_bytes"] = t["peak_frame_bytes"]
    for key, value in metrics.items():
        require(math.isfinite(value) and value > 0, f"invalid {key}")
    return metrics


def summarize(reports):
    machine = reports[0]["machine"]
    if any(r["machine"] != machine for r in reports):
        raise ValueError("platform mismatch")
    if any(r[k] != reports[0][k] for r in reports for k in ("binary_sha256", "bench_sha256", "build_mode")):
        raise ValueError("mixed builds in one group")
    rows = [validate(r) for r in reports]
    return {k: statistics.median(row[k] for row in rows) for k in rows[0]}


def compare(before, after, tolerance):
    return [f"{key}: {prev:.3f} -> {after[key]:.3f} ({after[key] / prev - 1:+.1%})"
            for key, prev in before.items() if after[key] > prev * (1 + tolerance / 100)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("result", nargs="+", type=Path)
    parser.add_argument("--baseline", nargs="+", type=Path)
    parser.add_argument("--tolerance-percent", type=float, default=25.0)
    args = parser.parse_args()
    if not math.isfinite(args.tolerance_percent) or args.tolerance_percent < 0:
        parser.error("tolerance must be a finite non-negative percentage")
    try:
        current = [json.loads(p.read_text()) for p in args.result]
        metrics = summarize(current)
        if args.baseline:
            reference = [json.loads(p.read_text()) for p in args.baseline]
            if reference[0]["build_mode"] != current[0]["build_mode"]:
                raise ValueError("build mode mismatch")
            if reference[0]["machine"] != current[0]["machine"]:
                raise ValueError("platform mismatch")
            failures = compare(summarize(reference), metrics, args.tolerance_percent)
            if failures:
                raise SystemExit("Regression budget exceeded\n" + "\n".join(failures))
            print(f"Compared {len(metrics)} metrics with {len(args.baseline)} reference run(s)")
    except (OSError, ValueError, KeyError, TypeError, OverflowError) as error:
        parser.error(f"invalid report: {error}")
    print("Workload and allocation checks passed")


if __name__ == "__main__":
    main()
