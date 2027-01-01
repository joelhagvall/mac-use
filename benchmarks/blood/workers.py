"""Compare four and eight Blood workers through real stdio MCP. No live writes."""
import argparse
import contextlib
import itertools
import json
import math
from pathlib import Path
import platform
import statistics
import subprocess
import time
import urllib.request

from bench import BIN, ROOT, PIPES, chrome_fixture, init, process, rpc, suite
from group_mcp import tasks, validate
from parallel_mcp import MAX_CALLS_PER_SECOND, setup_tabs

WARM = 6
ORDER = list(itertools.permutations(["serial", "4", "8"]))
CASES = [("mixed", 4), ("mixed", 8), ("mixed", 16), ("search", 8), ("search", 16),
         ("click", 4), ("click", 8)]


def invoke(p, calls, serial):
    def call(tool, **params):
        reply = rpc(p, "tools/call", {"name": tool, "arguments": params})
        if reply.get("isError") or len(reply["content"]) != 1:
            raise RuntimeError(f"MCP failure in {tool}")
        return reply["content"][0]["text"]

    start = time.perf_counter_ns()
    if serial:
        outputs = [call(**r) for r in calls]
    else:
        body = json.loads(call("parallel", calls=calls))
        outputs = [r["text"] for r in body["results"]]
    elapsed = (time.perf_counter_ns() - start) / 1e6
    if not serial:
        assert body["indices"] == list(range(len(calls)))
        assert all(not r["isError"] and not r["truncated"] for r in body["results"])
    assert len(outputs) == len(calls)
    return elapsed, outputs


def check(kind, outputs, on, expected_url):
    if kind == "click":
        validate("click", "parallel", outputs, on)
        return 0
    if kind == "mixed":
        safari, finder, fixture, *outputs = outputs
        info = json.loads(safari)
        if not (info["ok"] and info["text"].strip() and info["readyState"] == "complete"
                and info["url"] == expected_url):
            raise RuntimeError("Safari document changed during measurement")
        assert "Finder" in finder and "AX Test Fixture" in fixture
    validate("search", "parallel", outputs, False)
    events = []
    for output in outputs:
        _, _, start, end = json.loads(output)
        events.extend([(start, 1), (end, -1)])
    active = peak = 0
    for _, delta in sorted(events):
        active += delta
        peak = max(active, peak)
    return peak


def measure(binary, n):
    results = {}
    with chrome_fixture(mcp_only=False) as (td, port, first, app), contextlib.ExitStack() as stack:
        flags, env, cli, urls = setup_tabs(td, port, first, 16)
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=5) as response:
            ids = {tab["url"]: "id:" + tab["id"] for tab in json.load(response) if tab["type"] == "page"}
        targets = [ids[url] for url in urls]
        assert len(set(targets)) == 16
        listed, _ = suite.run([suite.SAFARI_BIN, "tabs", "--urls"])
        assert not listed.returncode
        safari_tab, expected_url = suite.verified_safari_web_tab(json.loads(listed.stdout))
        mixed = [dict(tool="browser", backend="safari", args=["read", safari_tab, "--max", "300", "--meta"]),
                 dict(tool="desktop", args=["apps", "Finder", "--compact"]),
                 dict(tool="desktop", args=["inspect", app, "--all-panes"])]
        env["MAC_USE_BIN_DIR"] = str(binary.parent)
        servers = {}
        for jobs in ("4", "8"):
            p = stack.enter_context(process([binary, "--jobs", jobs], env=env, **PIPES))
            assert init(p) == "2025-06-18"
            assert any(t["name"] == "parallel" for t in rpc(p, "tools/list")["tools"])
            servers[jobs] = p
        servers["serial"] = servers["4"]
        for kind, width in CASES:
            prefix = mixed if kind == "mixed" else []
            chrome, _ = tasks("click" if kind == "click" else "search", flags, targets[:width - len(prefix)])
            calls = prefix + chrome
            on = False
            rows = {m: {"ms": [], "chrome_peak": []} for m in servers}
            for r in range(-WARM, n):
                before = time.monotonic()
                for mode in ORDER[r % len(ORDER)]:
                    elapsed, outputs = invoke(servers[mode], calls, mode == "serial")
                    if kind == "click":
                        on = not on
                    peak = check(kind, outputs, on, expected_url)
                    if kind != "click":
                        assert 1 <= peak <= (1 if mode == "serial" else int(mode))
                    if r >= 0:
                        rows[mode]["ms"].append(elapsed)
                        if peak:
                            rows[mode]["chrome_peak"].append(peak)
                time.sleep(max(0, 3 * len(chrome) / MAX_CALLS_PER_SECOND - (time.monotonic() - before)))
            assert not on
            for mode, row in rows.items():
                series = row["ms"]
                row["median_ms"] = statistics.median(series)
                row["p95_ms"] = sorted(series)[math.ceil(.95 * n) - 1]
            print(kind, width, *(f"{m} {z['median_ms']:.2f}/{z['p95_ms']:.2f}" for m, z in rows.items()), flush=True)
            results[f"{kind}_{width}"] = rows
        for target in targets:
            assert cli("eval", target, "document.getElementById('notify-switch').getAttribute('aria-checked')").strip() == "false"
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--n", type=int, default=48, help="timed rotations per case, multiple of 6")
    parser.add_argument("--server", type=Path, default=BIN / "mac-use-mcp-blood")
    parser.add_argument("--output", type=Path, default=BIN / "mcp-workers.json")
    args = parser.parse_args()
    if args.n < 6 or args.n % 6 or not __debug__:
        parser.error("Use a positive multiple of six with assertions enabled")
    def power():
        return "AC Power" in subprocess.check_output(["pmset", "-g", "batt"], text=True).splitlines()[0]
    ac = power()
    results = measure(args.server.resolve(strict=True), args.n)
    report = dict(n=args.n, warmup=WARM, order=ORDER, results=results, ac_start_end=ac and power(),
                  version=(ROOT / "VERSION").read_text().strip(), macOS=platform.mac_ver()[0],
                  chip=subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
                  method="Local stdio MCP, serial direct calls on jobs 4 or one parallel call on jobs 4/8. "
                         "Milliseconds through complete reply decoding. All six orders rotate. Warmups excluded. "
                         "Nearest rank p95, no outliers removed. Mixed = verified Safari web tab read "
                         "(document URL checked for every sample), Finder app lookup, "
                         "AX test app inspection, remaining tasks Chrome searches. Search = local 20 ms delay, "
                         "chrome_peak counts overlapping fetch+decode intervals. Click = isolated toggles with diff, "
                         "including target preflight for grouped calls. No live page or app contents recorded.")
    args.output.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
