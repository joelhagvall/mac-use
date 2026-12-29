#!/usr/bin/env python3
"""Summarize and sanitize PrithviSeran/mac-agent-bench JSONL outputs.

Strips all private transcripts, agent text, frontmost app names, and personal paths,
renumbers per-(tool, task) trials sequentially, handles explicit null values on
timeouts/agent errors, separates setup-failed and skipped trials, checks expected
trial counts, and emits sanitized JSON plus a Markdown scorecard.
"""

from __future__ import annotations

import argparse
import json
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

ROUND1_TASKS = {
    "01-files-sort",
    "02-notes-list",
    "03-calendar-event",
    "04-clipboard-total",
    "05-mail-draft",
    "06-settings-reduce-motion",
    "09-windows-halves",
    "11-spotify-play",
    "12-file-to-note",
    "13-clipboard-to-reminder",
    "14-web-heading",
}
ROUND2_TASKS = {
    "15-move-conflict",
    "16-inventory-note",
    "17-grocery-edit",
    "18-reminders-per-file",
    "19-dedup-clipboard",
}
LEAK_RE = re.compile(r"/Users/(?!you\b)[A-Za-z0-9._-]+/")


def _to_float(val: object, default: float = 0.0) -> float:
    if val is None:
        return default
    return float(val)


def _to_int(val: object, default: int = 0) -> int:
    if val is None:
        return default
    return int(val)


def classify_round(task: str) -> str:
    if task in ROUND1_TASKS:
        return "R1"
    if task in ROUND2_TASKS:
        return "R2"
    m = re.match(r"^(\d+)-", task)
    if m:
        return "R2" if int(m.group(1)) >= 15 else "R1"
    return "other"


def sanitize_trial(raw: dict, tool_override: str | None = None) -> dict:
    task = str(raw["task"])
    tool = tool_override or str(raw.get("tool") or "unknown")
    status = str(raw.get("status") or "")
    raw_cost = raw.get("cost_usd")
    cost_missing = raw_cost is None
    return {
        "round": classify_round(task),
        "tool": tool,
        "task": task,
        "trial": _to_int(raw.get("trial"), 0),
        "success": bool(raw.get("success", False)),
        "status": status,
        "timed_out": status == "timeout",
        "setup_failed": status == "setup-failed",
        "skipped": status == "skipped",
        "cost_missing": cost_missing,
        "wall_s": round(_to_float(raw.get("wall_s"), 0.0), 2),
        "cost_usd": round(_to_float(raw_cost, 0.0), 6),
        "turns": _to_int(raw.get("turns"), 0),
        "tool_calls": _to_int(raw.get("tool_calls"), 0),
        "focus_switches": _to_int(raw.get("focus_switches"), 0),
        "cursor_moves": _to_int(raw.get("cursor_moves"), 0),
        "cursor_travel_px": round(_to_float(raw.get("cursor_travel_px"), 0.0), 1),
    }


def renumber_trials(trials: list[dict]) -> list[dict]:
    """Assign sequential 1..N trial numbers per (tool, task) across multi-invocation sweeps."""
    counts: dict[tuple[str, str], int] = defaultdict(int)
    for row in trials:
        key = (row["tool"], row["task"])
        counts[key] += 1
        row["trial"] = counts[key]
    return trials


def load_jsonl_files(specs: list[str]) -> list[dict]:
    """Load `path` or `tool=path` JSONL specs, skipping *.stream.jsonl files."""
    trials: list[dict] = []
    for spec in specs:
        if "=" in spec and not Path(spec).exists():
            tool_override, path_str = spec.split("=", 1)
        else:
            tool_override, path_str = None, spec
        p = Path(path_str)
        if p.is_dir():
            files = sorted(f for f in p.glob("*.jsonl") if not f.name.endswith(".stream.jsonl"))
        else:
            if p.name.endswith(".stream.jsonl"):
                continue
            files = [p]
        for fp in files:
            for line in fp.read_text(encoding="utf-8").splitlines():
                if not line.strip():
                    continue
                trials.append(sanitize_trial(json.loads(line), tool_override=tool_override))
    return renumber_trials(trials)


def aggregate(rows: list[dict]) -> dict:
    setup_failed = sum(1 for r in rows if r["setup_failed"])
    skipped = sum(1 for r in rows if r["skipped"])
    valid = [r for r in rows if not r["setup_failed"] and not r["skipped"]]
    if not valid:
        return {
            "n": 0,
            "setup_failed": setup_failed,
            "skipped": skipped,
            "passed": 0,
            "timeouts": 0,
            "cost_missing": 0,
            "wall_median_s": 0.0,
            "wall_mean_s": 0.0,
            "wall_max_s": 0.0,
            "cost_total_usd": 0.0,
            "cost_median_usd": None,
            "turns_total": 0,
            "turns_median": 0.0,
            "tool_calls_total": 0,
            "focus_switches": 0,
            "cursor_moves": 0,
            "cursor_travel_px": 0.0,
        }
    walls = [r["wall_s"] for r in valid]
    known_costs = [r["cost_usd"] for r in valid if not r["cost_missing"]]
    cost_missing = sum(1 for r in valid if r["cost_missing"])
    turns = [r["turns"] for r in valid]
    tcs = [r["tool_calls"] for r in valid]
    return {
        "n": len(valid),
        "setup_failed": setup_failed,
        "skipped": skipped,
        "passed": sum(1 for r in valid if r["success"]),
        "timeouts": sum(1 for r in valid if r["timed_out"]),
        "cost_missing": cost_missing,
        "wall_median_s": round(statistics.median(walls), 2),
        "wall_mean_s": round(statistics.mean(walls), 2),
        "wall_max_s": round(max(walls), 2),
        "cost_total_usd": round(sum(known_costs), 4),
        "cost_median_usd": round(statistics.median(known_costs), 4) if known_costs else None,
        "turns_total": sum(turns),
        "turns_median": round(statistics.median(turns), 1),
        "tool_calls_total": sum(tcs),
        "focus_switches": sum(r["focus_switches"] for r in valid),
        "cursor_moves": sum(r["cursor_moves"] for r in valid),
        "cursor_travel_px": round(sum(r["cursor_travel_px"] for r in valid), 1),
    }


def build_report(
    trials: list[dict],
    meta: dict | None = None,
    expected_runs: int | None = None,
    expected_tasks: list[str] | None = None,
    expected_tools: list[str] | None = None,
) -> dict:
    tools = sorted(set(expected_tools or []) | {r["tool"] for r in trials})
    tasks = sorted(set(expected_tasks or []) | {r["task"] for r in trials})

    summary: dict[str, dict[str, dict]] = {}
    for scope, pred in (
        ("round1", lambda r: r["round"] == "R1"),
        ("round2", lambda r: r["round"] == "R2"),
        ("overall", lambda r: True),
    ):
        summary[scope] = {
            t: aggregate([r for r in trials if pred(r) and r["tool"] == t])
            for t in tools
        }

    by_task: dict[str, dict] = {}
    missing_trials: list[dict] = []
    for task in tasks:
        entry: dict = {"round": classify_round(task)}
        for t in tools:
            subset = [r for r in trials if r["task"] == task and r["tool"] == t]
            agg = aggregate(subset)
            entry[t] = agg
            if expected_runs is not None and agg["n"] < expected_runs:
                missing_trials.append({
                    "tool": t,
                    "task": task,
                    "observed_valid": agg["n"],
                    "observed_total": len(subset),
                    "expected": expected_runs,
                })
        by_task[task] = entry

    valid_total = sum(1 for r in trials if not r["setup_failed"] and not r["skipped"])
    report = {
        "benchmark": "PrithviSeran/mac-agent-bench",
        "tools": tools,
        "task_count": len(tasks),
        "trial_count": len(trials),
        "valid_trial_count": valid_total,
        "complete": (len(missing_trials) == 0) if expected_runs is not None else None,
        "missing_trials": missing_trials,
        "summary": summary,
        "by_task": by_task,
        "trials": trials,
    }
    if meta:
        report["meta"] = meta
    return report


def render_markdown(report: dict) -> str:
    tools = report["tools"]
    lines: list[str] = []
    lines.append(
        f"## mac-agent-bench summary ({report['task_count']} tasks, "
        f"{report['valid_trial_count']} valid / {report['trial_count']} recorded trials)"
    )
    lines.append("")
    if report.get("complete") is False:
        lines.append(
            f"Note: sweep is INCOMPLETE ({len(report['missing_trials'])} tool/task cells have fewer trials than expected)."
        )
        lines.append("")
    lines.append(
        "| Scope | Tool | Pass | Setup failed | Skipped | Median wall | Mean wall | Total cost | Median cost | Turns | Focus·Cursor | Timeouts |"
    )
    lines.append("| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    any_missing_cost = False
    for scope, label in (("round1", "Round 1"), ("round2", "Round 2"), ("overall", "Overall")):
        for t in tools:
            st = report["summary"][scope][t]
            if st["n"] == 0 and st["setup_failed"] == 0 and st["skipped"] == 0:
                continue
            pct = (100.0 * st["passed"] / st["n"]) if st["n"] else 0.0
            cost_suffix = "*" if st["cost_missing"] > 0 else ""
            if st["cost_missing"] > 0:
                any_missing_cost = True
            med_cost_s = f"${st['cost_median_usd']:.4f}" if st["cost_median_usd"] is not None else "N/A"
            lines.append(
                f"| {label} | `{t}` | {st['passed']}/{st['n']} ({pct:.1f}%) | "
                f"{st['setup_failed']} | {st['skipped']} | "
                f"{st['wall_median_s']:.2f} s | {st['wall_mean_s']:.2f} s | "
                f"${st['cost_total_usd']:.4f}{cost_suffix} | {med_cost_s} | "
                f"{st['turns_total']} | {st['focus_switches']}·{st['cursor_moves']} | {st['timeouts']} |"
            )

    if any_missing_cost:
        lines.append("")
        lines.append("*Total cost is a floor: one or more timed-out or errored trials reported `cost_usd: null`.")

    lines.append("")
    lines.append("### Per-task breakdown")
    lines.append("")
    header = "| Task | Round | " + " | ".join(f"`{t}`" for t in tools) + " |"
    sep = "| --- | --- | " + " | ".join("---" for _ in tools) + " |"
    lines.append(header)
    lines.append(sep)
    for task, entry in report["by_task"].items():
        cells = []
        for t in tools:
            st = entry[t]
            if st["n"] == 0:
                if st["setup_failed"] or st["skipped"]:
                    cells.append(f"0/0 (setup:{st['setup_failed']}, skip:{st['skipped']})")
                else:
                    cells.append("-")
            else:
                cost_suffix = "*" if st["cost_missing"] > 0 else ""
                extra = []
                if st["setup_failed"]:
                    extra.append(f"setup:{st['setup_failed']}")
                if st["skipped"]:
                    extra.append(f"skip:{st['skipped']}")
                ext_s = f" ({', '.join(extra)})" if extra else ""
                cells.append(
                    f"{st['passed']}/{st['n']} · {st['wall_median_s']:.1f}s · "
                    f"${st['cost_total_usd']:.2f}{cost_suffix} · {st['focus_switches']}·{st['cursor_moves']}{ext_s}"
                )
        lines.append(f"| `{task}` | {entry['round']} | " + " | ".join(cells) + " |")
    lines.append("")
    return "\n".join(lines)


def assert_no_leaks(text: str, label: str) -> None:
    m = LEAK_RE.search(text)
    if m is not None:
        raise ValueError(f"Personal path leak {m.group(0)!r} in {label}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Sanitize and summarize mac-agent-bench JSONL results.")
    ap.add_argument("inputs", nargs="+", help="JSONL files, directories, or tool=path specs")
    ap.add_argument("--json-out", type=Path, help="Write sanitized JSON summary to this path")
    ap.add_argument("--md-out", type=Path, help="Write Markdown scorecard to this path")
    ap.add_argument("--machine", default="", help="Optional hardware label (e.g. Apple M4 Pro)")
    ap.add_argument("--model", default="", help="Optional model label (e.g. sonnet)")
    ap.add_argument("--bench-commit", default="", help="Optional mac-agent-bench commit SHA")
    ap.add_argument("--expected-runs", type=int, default=None, help="Expected valid trial count per (tool, task)")
    ap.add_argument("--expected-tools", default="", help="Comma-separated expected tool names")
    ap.add_argument("--expected-tasks", default="", help="Comma-separated expected task IDs (full names)")
    ap.add_argument("--strict-complete", action="store_true", help="Exit 2 if any expected (tool, task) cell is incomplete")
    args = ap.parse_args(argv)

    trials = load_jsonl_files(args.inputs)
    if not trials:
        print("No trial rows found in inputs.", file=sys.stderr)
        return 1

    expected_tools = [t.strip() for t in args.expected_tools.split(",") if t.strip()] or None
    expected_tasks = [t.strip() for t in args.expected_tasks.split(",") if t.strip()] or None
    meta = {k: v for k, v in {
        "machine": args.machine,
        "model": args.model,
        "benchmark_commit": args.bench_commit,
    }.items() if v}
    report = build_report(
        trials,
        meta=meta or None,
        expected_runs=args.expected_runs,
        expected_tasks=expected_tasks,
        expected_tools=expected_tools,
    )

    json_text = json.dumps(report, indent=2) + "\n"
    md_text = render_markdown(report)
    assert_no_leaks(json_text, "json")
    assert_no_leaks(md_text, "markdown")

    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json_text, encoding="utf-8")
    if args.md_out:
        args.md_out.parent.mkdir(parents=True, exist_ok=True)
        args.md_out.write_text(md_text, encoding="utf-8")
    if not args.md_out:
        sys.stdout.write(md_text)
    if args.strict_complete and report.get("complete") is False:
        print(f"Incomplete sweep: {len(report['missing_trials'])} missing cells", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
