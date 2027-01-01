"""Paired warm Safari and Accessibility reads via Blood. Keep timings only."""
import argparse
import contextlib
import json
import math
import os
from pathlib import Path
import platform
import statistics
import subprocess
import tempfile
import time

from bench import BIN, ROOT, PIPES, SILENT, init, process, suite, until
from pipe_mcp import on_ac
from workers import invoke


def exercise(server, n):
    version = (ROOT / "VERSION").read_text().strip()
    ac = on_ac()
    results = {}
    suite.ensure_ax_fixture()
    listed, _ = suite.run([suite.SAFARI_BIN, "tabs", "--urls"])
    assert not listed.returncode
    target, url = suite.verified_safari_web_tab(json.loads(listed.stdout))
    with tempfile.TemporaryDirectory() as td, contextlib.ExitStack() as stack:
        journal = Path(td) / "journal.json"
        fixture = stack.enter_context(process([suite.AX_FIXTURE_BIN, journal], **SILENT))
        until(Path(str(journal) + ".pid").exists, fixture)
        safari = dict(tool="browser", backend="safari", args=["read", target, "--max", "300", "--meta"])
        inspect = dict(tool="desktop", args=["inspect", f"pid:{fixture.pid}", "--all-panes"])
        finder = dict(tool="desktop", args=["apps", "Finder", "--compact"])
        servers = {}
        for mode, value in (("spawn", "0"), ("pipe", "1")):
            env = dict(os.environ, MAC_USE_BIN_DIR=str(server.parent), MAC_USE_STATE_DIR=td,
                       MAC_USE_LOCK_DIR=str(Path(td) / "locks"), SAFARI_CTL_RUNTIME=suite.RUNTIME_JS,
                       SAFARI_CTL_SOCK_DIR=suite.TEST_SAFARI_SOCK_DIR, MAC_AX_CTL_SOCK_DIR=suite.TEST_AX_SOCK_DIR,
                       MAC_USE_AX_PIPE=value, MAC_USE_SAFARI_PIPE=value,
                       MAC_AX_CTL_NO_DAEMON="0", SAFARI_CTL_NO_DAEMON="0")
            p = stack.enter_context(process([server, "--jobs", "8"], **PIPES, env=env))
            init(p)
            _, versions = invoke(p, [dict(safari, args=["--version"]), dict(inspect, args=["--version"])], False)
            assert all(json.loads(v)["version"] == version for v in versions)
            servers[mode] = p

        def validate(call, text):
            if call is finder:
                assert "Finder" in text
                return text
            data = json.loads(text)
            if call is safari:
                if not (data["ok"] and data["url"] == url and data["readyState"] == "complete" and data["text"].strip()):
                    raise RuntimeError("Safari document changed")
                return data["text"]
            assert data["window"] == "AX Test Fixture" and len(data["controls"]) >= 6
            return data["controls"]

        for name, calls in (("safari", [safari]), ("finder", [finder]), ("ax", [inspect]),
                            ("parallel", [safari, finder, inspect])):
            samples = {mode: [] for mode in servers}
            for i in range(-12, n):
                pair = []
                for mode in (servers if i % 2 else reversed(servers)):
                    ms, texts = invoke(servers[mode], calls, len(calls) == 1)
                    pair.append([validate(c, t) for c, t in zip(calls, texts)])
                    if i >= 0:
                        samples[mode].append(ms)
                if pair[0] != pair[1]:
                    raise RuntimeError(f"Different content from {name} on pair {i}")
            results[name] = {}
            for mode, times in samples.items():
                med = statistics.median(times)
                p95 = sorted(times)[math.ceil(.95 * n) - 1]
                print(f"{name} {mode} median={med:.3f} p95={p95:.3f} ms", flush=True)
                results[name][mode] = dict(median_ms=med, p95_ms=p95, ms=times)
    return dict(n=n, jobs=8, warmup=12, results=results, version=version, macOS=platform.mac_ver()[0],
                chip=subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
                ac_start_end=ac and on_ac(), method="Paired Blood stdio MCP warm reads, alternating order, "
                "milliseconds through JSON-RPC decode. No outliers excluded. Nearest-rank p95. Compared Safari "
                "document URL and text, Finder lookup and AX fixture controls for every pair.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--n", type=int, default=100)
    parser.add_argument("--server", type=Path, default=BIN / "mac-use-mcp-blood")
    parser.add_argument("--output", type=Path, default=BIN / "mcp-native-pipe.json")
    args = parser.parse_args()
    if not __debug__ or args.n < 2 or args.n % 2:
        parser.error("Use an even positive count and enable assertions")
    report = exercise(args.server.resolve(strict=True), args.n)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
