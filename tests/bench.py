#!/usr/bin/env python3
"""Read-only latency benchmark of the installed mac-use command line tools. Takes under a minute.

Usage: python3 tests/bench.py [--runs 40] [--app NAME ...]
"""

import argparse
import os
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

DEFAULT_BIN = Path.home() / ".local" / "bin"
CASE_BUDGET_SEC = 6.0
CALL_TIMEOUT_SEC = 8.0


def resolve_bin(name: str) -> str:
    bin_env = os.environ.get("BIN_DIR")
    if bin_env:
        return str(Path(bin_env) / name)
    found = shutil.which(name)
    if found:
        return found
    return str(DEFAULT_BIN / name)


def bench(name: str, cmd: list[str], runs: int) -> None:
    times: list[float] = []
    failures = 0
    stop_at = time.monotonic() + CASE_BUDGET_SEC
    while len(times) < runs and (not times or time.monotonic() < stop_at):
        t0 = time.perf_counter()
        try:
            failures += subprocess.run(cmd, capture_output=True, timeout=CALL_TIMEOUT_SEC).returncode != 0
        except subprocess.TimeoutExpired:
            failures += 1
        times.append((time.perf_counter() - t0) * 1000)
    print(f"{name:30} first {times[0]:8.1f}  p50 {statistics.median(times):8.1f}  max {max(times):8.1f}  n {len(times):3}  fail {failures}", flush=True)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--runs", type=int, default=40)
    ap.add_argument("--app", action="append", help="app to inspect (default: Finder and Safari)")
    args = ap.parse_args()
    safari, ax, chrome = resolve_bin("safari-ctl"), resolve_bin("mac-ax-ctl"), resolve_bin("chrome-ctl")
    print(f"load {os.getloadavg()[0]:.1f}, times in ms")
    bench("spawn floor (true)", ["/usr/bin/true"], args.runs)
    bench("safari-ctl daemon status", [safari, "daemon", "status"], args.runs)
    for cmd in (["eval", "active", "1"], ["read", "active"], ["snapshot", "active"], ["tabs", "--tsv"]):
        bench("safari-ctl " + " ".join(cmd), [safari, *cmd], args.runs)
    bench("mac-ax-ctl doctor", [ax, "doctor"], args.runs)
    for app in args.app or ["Finder", "Safari"]:
        bench(f"mac-ax-ctl inspect {app}", [ax, "inspect", app, "--limit", "25"], args.runs)
    bench("chrome-ctl status, no Chrome", [chrome, "--port", "1", "status"], args.runs)
    return 0


if __name__ == "__main__":
    sys.exit(main())
