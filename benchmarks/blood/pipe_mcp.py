"""Pair Chrome snapshot requests through identical Blood MCP servers with and without pipe reuse."""
import argparse
import contextlib
import difflib
import json
import math
from pathlib import Path
import platform
import re
import statistics
import subprocess
import time

from bench import BIN, PIPES, ROOT, chrome_fixture, init, process, rpc
from group_mcp import tasks, validate
from parallel_mcp import setup_tabs


def on_ac():
    return "AC Power" in subprocess.check_output(["pmset", "-g", "batt"], text=True).splitlines()[0]


def exercise(server, n):
    version = (ROOT / "VERSION").read_text().strip()
    ac = on_ac()
    results = {}
    with chrome_fixture(mcp_only=True) as (td, port, first, _), contextlib.ExitStack() as stack:
        flags, env, _, urls = setup_tabs(td, port, first, 8)
        env["MAC_USE_BIN_DIR"] = str(server.parent)
        clients = {}
        for mode, value in (("spawn", "0"), ("pipe", "1")):
            p = stack.enter_context(process([server, "--jobs", "8"], **PIPES,
                                            env=dict(env, MAC_USE_CHROME_PIPE=value)))
            init(p)
            reply = rpc(p, "tools/call", dict(name="browser", arguments=dict(args=["--version"])))
            assert json.loads(reply["content"][0]["text"])["version"] == version
            clients[mode] = p
        for width in (1, 4, 8):
            calls, _ = tasks("snapshot", flags, urls[:width])
            params = dict(name="parallel", arguments=dict(calls=calls))
            if width == 1:
                params = dict(name="browser", arguments=dict(args=calls[0]["args"]))
            samples = {mode: [] for mode in clients}
            for i in range(-12, n):
                pair = []
                for mode in (clients if i % 2 else reversed(clients)):
                    start = time.perf_counter_ns()
                    res = rpc(clients[mode], "tools/call", params)
                    ms = (time.perf_counter_ns() - start) / 1e6
                    assert not res["isError"], res["content"][0]["text"][:256]
                    raw = res["content"][0]["text"]
                    if width == 1:
                        texts = [raw]
                    else:
                        data = json.loads(raw)
                        assert data["indices"] == list(range(width))
                        assert all(not r["isError"] and not r["truncated"] for r in data["results"])
                        texts = [r["text"] for r in data["results"]]
                    assert len(texts) == width
                    validate("snapshot", mode, texts, False)
                    # Each snapshot allocates a new generation of element references.
                    pair.append([re.sub(r"(@e|gen=)\d+", r"\1#", t) for t in texts])
                    if i >= 0:
                        samples[mode].append(ms)
                for left, right in zip(*pair):
                    assert left == right, list(difflib.unified_diff(left.splitlines(), right.splitlines(), n=0))[:8]
            results[width] = {}
            for mode, times in samples.items():
                med = statistics.median(times)
                p95 = sorted(times)[math.ceil(.95 * n) - 1]
                print(f"{width} tabs {mode} median={med:.3f} p95={p95:.3f} ms", flush=True)
                results[width][mode] = dict(median_ms=med, p95_ms=p95, ms=times)
    return dict(n=n, jobs=8, warmup=12, results=results, version=version, macOS=platform.mac_ver()[0],
                chip=subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
                ac_start_end=ac and on_ac(), method="Paired Blood stdio MCP warm Chrome snapshots. "
                "Single browser or one parallel call, alternating order, milliseconds through JSON-RPC decode. "
                "No outliers excluded. Nearest-rank p95. Tab content checked except generated reference numbers.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--n", type=int, default=100)
    parser.add_argument("--server", type=Path, default=BIN / "mac-use-mcp-blood")
    parser.add_argument("--output", type=Path, default=BIN / "mcp-pipe.json")
    args = parser.parse_args()
    if not __debug__ or args.n < 2 or args.n % 2:
        parser.error("Use an even positive count and enable assertions")
    report = exercise(args.server.resolve(strict=True), args.n)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
