#!/usr/bin/env python3
"""Aggregate and render TUI metrics.

  summarize:  tui_metrics_report.py summarize --label baseline --inproc r1.json r2.json ... [--pty pty.json] \
                  --json-out bench/tui_metrics_baseline.json
  tables:     tui_metrics_report.py tables bench/tui_metrics_baseline.json            (markdown to stdout)
  compare:    tui_metrics_report.py compare before.json after.json                    (markdown to stdout)

`summarize` takes the per-run `zbit-bench --tui-metrics --json` outputs (repeat the run several times) and the
optional `tui_pty_metrics.py --json` output. Per-frame figures are reduced to the median across runs; the
spread (min..max of the p50 wall time) is kept so noise stays visible. Counters (allocations, bytes) are
deterministic and identical across runs.
"""

from __future__ import annotations

import argparse
import json
import statistics
import sys
from pathlib import Path


def key(f: dict) -> str:
    return f"{f['scenario']}|{f['turns']}|{f['cols']}x{f['rows']}"


def med(xs):
    return statistics.median(xs)


def summarize(a) -> dict:
    runs = [json.loads(Path(p).read_text()) for p in a.inproc]
    out: dict = {"schema": "zbit-tui-metrics-summary/1", "label": a.label, "runs": len(runs), "frames": {}, "huge": {}}
    for f in runs[0]["frames"]:
        k = key(f)
        samples = [next(x for x in r["frames"] if key(x) == k) for r in runs]
        row = {"scenario": f["scenario"], "turns": f["turns"], "cols": f["cols"], "rows": f["rows"], "frames": f["frames"],
               "visual_rows": f["visual_rows"]}
        for fld in ("cold_wall_ns", "cold_cpu_ns", "cold_term_bytes", "cold_arena_allocs", "cold_l0_allocs", "cold_l0_bytes", "term_bytes_mean"):
            row[fld] = med([s[fld] for s in samples])
        for fld in ("wall_ns", "cpu_ns", "event_cpu_ns", "arena_allocs", "arena_bytes", "l0_allocs", "l0_bytes",
                    "event_l0_allocs", "event_l0_bytes", "term_bytes"):
            row[fld] = {p: med([s[fld][p] for s in samples]) for p in ("p50", "p95", "p99", "max")}
        row["wall_p50_spread_ns"] = [min(s["wall_ns"]["p50"] for s in samples), max(s["wall_ns"]["p50"] for s in samples)]
        row["cpu_p50_spread_ns"] = [min(s["cpu_ns"]["p50"] for s in samples), max(s["cpu_ns"]["p50"] for s in samples)]
        out["frames"][k] = row
    for i, h in enumerate(runs[0]["huge"]):
        samples = [r["huge"][i] for r in runs]
        hk = f"{h['kind']}|{h['cols']}|{h['input_bytes']}"
        row = dict(h)
        for fld in ("build_wall_ns", "build_cpu_ns", "cold_frame_wall_ns", "cold_frame_cpu_ns", "hot_frame_wall_ns"):
            row[fld] = med([s[fld] for s in samples])
            row[fld + "_spread"] = [min(s[fld] for s in samples), max(s[fld] for s in samples)]
        out["huge"][hk] = row
    if a.pty:
        merged = None
        for f in a.pty:
            d = json.loads(Path(f).read_text())
            if merged is None:
                merged = d
            else:  # later files add scenarios to the same size entries
                for tgt, src in zip(merged["runs"], d["runs"]):
                    tgt.update({k: v for k, v in src.items() if k not in ("cols", "rows")})
        out["pty"] = merged
    if a.live_pty:
        out["live_pty"] = json.loads(Path(a.live_pty).read_text())
    Path(a.json_out).write_text(json.dumps(out, indent=1))
    return out


def us(ns):
    return f"{ns / 1000:.1f}"


def ms(ns):
    return f"{ns / 1e6:.2f}"


def table_frames(d: dict) -> list[str]:
    L = ["| scenario | turns | size | rows | cold ms | wall p50 µs [spread] | p95 | p99 | cpu p50 µs | event cpu µs | arena allocs / B | heap allocs / B | term B p50 / p95 / max |",
         "| :-- | --: | :-- | --: | --: | :-- | --: | --: | --: | --: | :-- | :-- | :-- |"]
    for r in d["frames"].values():
        w = r["wall_ns"]
        L.append(
            f"| {r['scenario']} | {r['turns']} | {r['cols']}x{r['rows']} | {r['visual_rows']} | {ms(r['cold_wall_ns'])} | "
            f"{us(w['p50'])} [{us(r['wall_p50_spread_ns'][0])}–{us(r['wall_p50_spread_ns'][1])}] | {us(w['p95'])} | {us(w['p99'])} | "
            f"{us(r['cpu_ns']['p50'])} | {us(r['event_cpu_ns']['p50'])} | {int(r['arena_allocs']['p50'])} / {int(r['arena_bytes']['p50'])} | "
            f"{int(r['l0_allocs']['p50'])} / {int(r['l0_bytes']['p50'])} | {int(r['term_bytes']['p50'])} / {int(r['term_bytes']['p95'])} / {int(r['term_bytes']['max'])} |")
    return L


def table_huge(d: dict) -> list[str]:
    L = ["| workload | input | cols | rows out | build ms (cpu) | allocs | cold frame ms | hot frame µs |", "| :-- | --: | --: | --: | --: | --: | --: | --: |"]
    for r in d["huge"].values():
        L.append(f"| {r['kind']} | {r['input_bytes'] // 1024} KiB / {r['input_lines']} lines | {r['cols'] or '-'} | {r['rows']} | "
                 f"{ms(r['build_wall_ns'])} ({ms(r['build_cpu_ns'])}) | {r['build_allocs']} | "
                 f"{ms(r['cold_frame_wall_ns']) if r['cold_frame_wall_ns'] else '-'} | {us(r['hot_frame_wall_ns']) if r['hot_frame_wall_ns'] else '-'} |")
    return L


def pstat(lst, field, p="p50"):
    vals = [x[field][p] for x in lst if x.get(field, {}).get("n")]
    return (statistics.median(vals), min(vals), max(vals)) if vals else (0, 0, 0)


def table_pty(d: dict) -> list[str]:
    pt = d.get("pty")
    if not pt:
        return []
    L = []
    for sz in pt["runs"]:
        sz_s = f"{sz['cols']}x{sz['rows']}"
        c = sz["cold_start"]
        L.append(f"**{sz_s}** — cold start → first frame p50 {c['first_frame_ms']['p50']:.1f} ms (p95 {c['first_frame_ms']['p95']:.1f}, n={c['first_frame_ms']['n']}); "
                 f"startup CPU p50 {c['startup_cpu_ms']['p50']:.1f} ms; idle peak RSS p50 {c['idle_peak_rss_kib']['p50'] / 1024:.1f} MiB")
        L.append("")
        L.append("| scenario | keypress→frame p50 ms (med [min–max]) | p95 | bytes/frame | fps | gap p50 / p95 / max ms | late >25 ms | dropped (est.) | cpu % core | RSS MiB |")
        L.append("| :-- | :-- | --: | --: | --: | :-- | --: | --: | --: | --: |")
        for k, v in sz.items():
            if k.startswith("keypress_"):
                m = pstat(v, "latency_to_frame_end_ms")
                p95 = pstat(v, "latency_to_frame_end_ms", "p95")
                b = pstat(v, "bytes_per_keypress_frame")
                rss = max(x["exit"].get("peak_rss_kib", x.get("peak_rss_kib_live", 0)) for x in v) / 1024
                L.append(f"| {k} | {m[0]:.2f} [{m[1]:.2f}–{m[2]:.2f}] | {p95[0]:.2f} | {b[0]:.0f} | | | | | | {rss:.1f} |")
            elif k.startswith("stream_"):  # includes stream_long_answer
                fps = statistics.median([x["fps"] for x in v])
                g50 = statistics.median([x["frame_gap_ms"]["p50"] for x in v])
                g95 = statistics.median([x["frame_gap_ms"]["p95"] for x in v])
                gmax = max(x["frame_gap_ms"]["max"] for x in v)
                late = sum(x["late_frames_gt_25ms"] for x in v)
                drop = sum(x["dropped_frames_est"] for x in v)
                b = pstat([{"bpf": x["bytes_per_frame"]} for x in v], "bpf")
                cpu = statistics.median([x["cpu_pct_of_core"] for x in v])
                rss = max(x["exit"].get("peak_rss_kib", x.get("peak_rss_kib_live", 0)) for x in v) / 1024
                L.append(f"| {k} | | | {b[0]:.0f} | {fps:.1f} | {g50:.2f} / {g95:.2f} / {gmax:.2f} | {late} | {drop} | {cpu:.1f} | {rss:.1f} |")
            elif k.startswith("resize_"):
                r = v["resize_to_first_frame_ms"]
                L.append(f"| {k} | resize→frame p50 {r['p50']:.2f} (max {r['max']:.2f}) | | {v['bytes_per_resize']['p50']:.0f} | | | | | | {v['exit'].get('peak_rss_kib', 0) / 1024:.1f} |")
        L.append("")
    return L


def table_live_pty(d: dict) -> list[str]:
    lp = d if d.get("schema") == "zbit-tui-pty-live-metrics/1" else d.get("live_pty")
    if not lp:
        return []
    L = [
        f"Live model: `{lp['model']}` @ `{lp['live_url']}` (`-j {lp.get('jobs', 1)}`, `max_tokens={lp['max_tokens']}`, `n={lp['repeats']}` serial runs/size)",
        "",
        "| size | TTFT→screen p50 ms [min–max] | upstream TTFT p50 ms | TUI SSE→screen p50 ms | tok/s p50 | tokens p50 (think / ans) | fps p50 | gap p50 / p95 / max ms | late >25 ms | dropped | term B/tok p50 | term B/frame p50 | TUI CPU % core | CPU µs/tok | peak RSS (VmHWM) MiB |",
        "| :-- | :-- | --: | --: | --: | :-- | --: | :-- | --: | --: | --: | --: | --: | --: | --: |",
    ]
    for r in lp["runs"]:
        s = r["summary"]
        tt = s["ttft_to_screen_ms"]
        ans_med = statistics.median([float(x["answer_tokens"]) for x in r["samples"]])
        L.append(
            f"| {r['cols']}x{r['rows']} | {tt['p50']:.1f} [{tt['min']:.1f}–{tt['max']:.1f}] | "
            f"{s['upstream_ttft_ms']['p50']:.1f} | {s['tui_token_to_screen_ms']['p50']:.2f} | "
            f"{s['llm_tokens_per_s']['p50']:.0f} | {s['completion_tokens']['p50']:.0f} ({s['reasoning_tokens']['p50']:.0f} / {ans_med:.0f}) | "
            f"{s['fps']['p50']:.1f} | {s['frame_gap_p50_ms']['p50']:.2f} / {s['frame_gap_p95_ms']['p50']:.2f} / {s['frame_gap_max_ms']:.2f} | "
            f"{s['late_frames_gt_25ms_total']} | {s['dropped_frames_total']} | "
            f"{s['term_bytes_per_token']['p50']:.1f} | {s['bytes_per_frame_p50']['p50']:.0f} | "
            f"{s['cpu_pct_of_core']['p50']:.2f}% | {s['cpu_us_per_token']['p50']:.1f} | "
            f"{s['peak_rss_kib']['max'] / 1024.0:.1f} |"
        )
    return L


def tables(a) -> None:
    d = json.loads(Path(a.file).read_text())
    if d.get("schema") == "zbit-tui-pty-live-metrics/1":
        print("\n".join(table_live_pty(d)))
        return
    print("\n".join(table_frames(d)))
    print()
    print("\n".join(table_huge(d)))
    print()
    print("\n".join(table_pty(d)))
    if d.get("live_pty"):
        print("\n".join(table_live_pty(d)))


def compare(a) -> None:
    b = json.loads(Path(a.before).read_text())
    n = json.loads(Path(a.after).read_text())
    print("| scenario | turns | size | wall p50 µs before → after | cpu p50 µs | heap allocs/frame | heap B/frame | term B p50 | cold ms |")
    print("| :-- | --: | :-- | :-- | :-- | :-- | :-- | :-- | :-- |")
    for k, r in n["frames"].items():
        o = b["frames"].get(k)
        if not o:
            continue
        def pair(f, fmt, sub=None):
            x = o[f][sub] if sub else o[f]
            y = r[f][sub] if sub else r[f]
            return f"{fmt(x)} → {fmt(y)}"
        print(f"| {r['scenario']} | {r['turns']} | {r['cols']}x{r['rows']} | {pair('wall_ns', us, 'p50')} | {pair('cpu_ns', us, 'p50')} | "
              f"{pair('l0_allocs', lambda v: str(int(v)), 'p50')} | {pair('l0_bytes', lambda v: str(int(v)), 'p50')} | "
              f"{pair('term_bytes', lambda v: str(int(v)), 'p50')} | {pair('cold_wall_ns', ms)} |")
    print()
    print("| huge workload | cols | build ms before → after | cold frame ms before → after | hot µs before → after |")
    print("| :-- | --: | :-- | :-- | :-- |")
    for k, r in n["huge"].items():
        o = b["huge"].get(k)
        if o:
            print(f"| {r['kind']} {r['input_bytes'] // 1024} KiB | {r['cols'] or '-'} | {ms(o['build_wall_ns'])} → {ms(r['build_wall_ns'])} | "
                  f"{ms(o['cold_frame_wall_ns'])} → {ms(r['cold_frame_wall_ns'])} | {us(o['hot_frame_wall_ns'])} → {us(r['hot_frame_wall_ns'])} |")


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("summarize")
    s.add_argument("--label", required=True)
    s.add_argument("--inproc", nargs="+", required=True)
    s.add_argument("--pty", nargs="*")
    s.add_argument("--live-pty", default="")
    s.add_argument("--json-out", required=True)
    t = sub.add_parser("tables")
    t.add_argument("file")
    c = sub.add_parser("compare")
    c.add_argument("before")
    c.add_argument("after")
    a = ap.parse_args()
    if a.cmd == "summarize":
        summarize(a)
    elif a.cmd == "tables":
        tables(a)
    else:
        compare(a)
    return 0


if __name__ == "__main__":
    sys.exit(main())
