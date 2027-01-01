"""Measure checked local MCP requests and guard a dedicated Mac's latency history."""
import argparse
import contextlib
import fcntl
import json
import math
import os
from pathlib import Path
import platform
import plistlib
import statistics
import subprocess
import tempfile

from bench import BIN, PIPES, bc, chrome_fixture, init, measure, process, rpc
from group_safety import SWITCH
from parallel_mcp import setup_tabs
from pipe_mcp import on_ac

LABELS = ("8", "auto", "8-compact", "auto-compact")
CASES = {"tabs": LABELS[:2], "workflow4": LABELS, "parallel16": LABELS}
METRICS = {f"{case}/{mode}/{stat}" for case, modes in CASES.items()
           for mode in modes for stat in ("median", "p95")}
MIN_HISTORY = 5
WINDOW = 15


def profile(n):
    plist = Path(bc.CHROME_APP).resolve().parents[1] / "Info.plist"
    chrome = plistlib.loads(plist.read_bytes())["CFBundleShortVersionString"].split(".")[0]
    hw = subprocess.check_output(["sysctl", "-n", "hw.model", "hw.ncpu", "hw.memsize"], text=True).splitlines()
    return dict(suite=1, n=n, machine=hw, macos=platform.mac_ver()[0].split(".")[0], chrome=chrome)


def validate(row):
    if (not isinstance(row, dict) or set(row) != METRICS or
            not all(type(v) in (float, int) and math.isfinite(v) and v > 0 for v in row.values()) or
            any(row[k] > row[k[:-6] + "p95"] for k in row if k.endswith("median"))):
        raise ValueError("Invalid or incomplete latency measurements")


def regressions(history, current):
    validate(current)
    if not isinstance(history, list) or not MIN_HISTORY <= len(history) <= WINDOW:
        raise ValueError("Expected 5 to 15 prior measurements")
    for row in history:
        validate(row)
    bad = []
    for key in sorted(METRICS):
        values = [row[key] for row in history]
        center = statistics.median(values)
        mad = statistics.median(abs(v - center) for v in values)
        # Allow timer noise and normal host variation. One outlier cannot set the gate.
        fraction, floor = (0.40, 0.25) if key.endswith("p95") else (0.25, 0.08)
        limit = center + max(floor, center * fraction, 5 * mad)
        if current[key] > limit:
            bad.append(f"{key} {current[key]:.4f} ms exceeds {limit:.4f} ms (baseline {center:.4f} ms)")
    return bad


def run_gate(path, machine, sample):
    """Serialize baseline creation and updates. Never learn from a failed run."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if path.exists():
            previous = json.loads(path.read_text())
            if previous["profile"] != machine:
                raise ValueError("Different machine, sample count or suite. Select a separate history file.")
            history = previous["history"]
        else:
            print("Calibrating five independent Chrome sessions on AC power")
            history = [sample()["latency_ms"] for _ in range(MIN_HISTORY)]
        result = sample()
        current = result["latency_ms"]
        errors = regressions(history, current)
        if errors:
            raise RuntimeError("Latency regression\n" + "\n".join(errors))
        kept = (history + [current])[-WINDOW:]
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False, mode="w") as tmp:
            json.dump(dict(profile=machine, history=kept), tmp, allow_nan=False)
        os.replace(tmp.name, path)
        print(f"Passed {len(current)} latency checks against {len(history)} prior sessions")
        return result


def exercise(server, n, tokenizer=None):
    metrics, sizes = {}, {}
    with chrome_fixture(mcp_only=True, bundle=SWITCH) as (td, port, first, _), contextlib.ExitStack() as stack:
        flags, env, cli, urls = setup_tabs(td, port, first, 16)
        env.update(MAC_USE_BIN_DIR=str(server.parent), MAC_USE_CHROME_PIPE="1")
        clients = []
        for jobs in LABELS[:2]:
            p = stack.enter_context(process([server, "--jobs", jobs], env=env, **PIPES))
            init(p)
            clients.append(p)
        tabs = {t["url"]: t["id"] for t in json.loads(cli("tabs"))["tabs"]}
        ids = [tabs[url] for url in urls]
        assert len(set(ids)) == 16

        def browser(*args, **kwargs):
            return dict(tool="browser", args=flags + list(args), **kwargs)

        def read(target, **extra):
            return browser("read", target, "--meta", "--max", "80", **extra)

        lookup = browser("tabs", "--resolve", "--", *("id:" + i for i in ids[:4]))
        reads = [read("@tab", tabFrom=dict(call=0, path=f"/{i}")) for i in range(4)]
        inputs = {
            "tabs": ("browser", dict(args=lookup["args"])),
            "workflow4": ("workflow", dict(stages=[dict(calls=[lookup]), dict(calls=reads)])),
            "parallel16": ("parallel", dict(calls=[read("id:" + i) for i in ids])),
        }
        for case, modes in CASES.items():
            name, args = inputs[case]
            params = [dict(name=name, arguments=dict(args, compact=True) if k >= 2 else args)
                      for k in range(len(modes))]
            samples, strings = {}, {}
            expected = None

            def invoke(k):
                body = rpc(clients[k % 2], "tools/call", params[k])
                assert body["isError"] is False
                text = body["content"][0]["text"]
                return k, text, json.loads(text)

            def check(reply):
                nonlocal expected
                k, text, data = reply
                if case == "tabs":
                    assert data == ids[:4]
                    return
                count = 5 if case == "workflow4" else 16
                if k >= 2:
                    assert set(data) == {"texts"}
                    texts = data["texts"]
                else:
                    assert data["indices"] == list(range(count))
                    assert all(not (r["isError"] or r["truncated"] or r["checkFailed"]) for r in data["results"])
                    texts = [r["text"] for r in data["results"]]
                assert len(texts) == count
                if count == 5:
                    assert json.loads(texts[0]) == ids[:4]
                pages = texts[1:] if count == 5 else texts
                assert [json.loads(t)["url"] for t in pages] == urls[:len(pages)]
                if expected is None:
                    expected = texts
                assert texts == expected, "Response payload changed"
                strings.setdefault("compact" if k >= 2 else "full", text)

            measure(samples, case, n, invoke, check, labels=modes)
            for mode, stats in samples[case].items():
                assert len(stats["ms"]) == n
                for stat in ("median", "p95"):
                    metrics[f"{case}/{mode}/{stat}"] = stats[stat]
            if strings:
                size = {key: len(value.encode()) for key, value in strings.items()}
                assert size["compact"] <= 0.85 * size["full"], (case, size)
                sizes[case] = {"bytes": size}
                if tokenizer:
                    sizes[case]["tokens"] = {key: len(tokenizer.encode_ordinary(text)) for key, text in strings.items()}
    validate(metrics)
    return dict(latency_ms=metrics, response_sizes=sizes)


def powered(sample):
    if not on_ac():
        raise RuntimeError("Connect AC power before measuring")
    result = sample()
    if not on_ac():
        raise RuntimeError("Lost AC power during measurement")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--history", type=Path, help="Persistent JSON file on this Mac, seeded on first run")
    parser.add_argument("--output", type=Path, help="Local summary JSON without raw responses")
    parser.add_argument("--server", type=Path, default=BIN / "mac-use-mcp-blood")
    parser.add_argument("--n", type=int, default=128, help="Samples per case and mode, multiple of 4 (minimum 64)")
    parser.add_argument("--tokens", action="store_true", help="Count o200k_base tokens with optional tiktoken")
    args = parser.parse_args()
    if not __debug__ or args.n < 64 or args.n % 4:
        parser.error("Use assertions and at least 64 samples in multiples of four")
    if args.history and args.output and args.history.resolve() == args.output.resolve():
        parser.error("Keep the report and history in separate files")
    tokenizer = None
    if args.tokens:
        import tiktoken
        tokenizer = tiktoken.get_encoding("o200k_base")
    machine = profile(args.n)
    server = args.server.resolve(strict=True)
    def sample():
        return exercise(server, args.n, tokenizer)
    if args.history:
        result = run_gate(args.history, machine, lambda: powered(sample))
    else:
        print("Report only. Payload and correctness checks apply, timings do not update a baseline.")
        result = sample()
    print("MCP response sizes", result["response_sizes"])
    if args.output:
        args.output.write_text(json.dumps(dict(profile=machine, **result), indent=2) + "\n")


if __name__ == "__main__":
    main()
