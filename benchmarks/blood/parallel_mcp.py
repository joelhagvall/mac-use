"""Pipeline independent requests through one MCP connection per server."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import platform
import select
import subprocess
import time

from bench import BIN, ROOT, CHROME, PIPES, WARM, bc, check_cctl_switch_state, chrome_fixture, encode, init, process, rpc


WIDTHS = (1, 2, 4, 8)
# Each fresh chrome-ctl uses two loopback connections to the same CDP
# port. Keep 30 seconds of TIME_WAIT well below macOS's 16,384 local ports.
# Pace entire rotations outside the timer, never the requests in a group.
MAX_CALLS_PER_SECOND = 160
SERVERS = {"C": [BIN / "mac-use-mcp"],
           **{f"Blood {w}": [BIN / "mac-use-mcp-blood", "--jobs", str(w)] for w in WIDTHS}}


def invoke(p, payload, width):
    """Time one write through the final full response, including JSON decoding."""
    raw = bytearray()
    start = time.perf_counter_ns()
    p.stdin.write(payload)
    p.stdin.flush()
    replies = []
    end = time.monotonic() + 10
    while len(replies) < width:
        timeout = end - time.monotonic()
        if timeout <= 0 or not select.select([p.stdout], [], [], timeout)[0]:
            raise TimeoutError((p.args, len(replies), width))
        chunk = os.read(p.stdout.fileno(), 65536)
        if not chunk:
            raise RuntimeError(f"server exited: {p.args} ({p.poll()})")
        raw.extend(chunk)
        while (cut := raw.find(b"\n")) >= 0:
            replies.append(json.loads(raw[:cut]))
            del raw[:cut + 1]
    elapsed = (time.perf_counter_ns() - start) / 1e6
    assert len(replies) == width and not raw
    return replies, elapsed


def marker(index):
    return f"TabMarker{index:02d}"


def setup_tabs(td, port, first, count):
    flags = ["--port", str(port)]
    env = dict(os.environ, MAC_USE_BIN_DIR=str(BIN), SAFARI_CTL_RUNTIME=str(BIN / "safari-runtime.js"),
               MAC_USE_STATE_DIR=str(td), MAC_USE_LOCK_DIR=str(td / "locks"))
    def cli(*args):
        return subprocess.check_output([CHROME, *flags, *args], env=env, text=True, timeout=15)
    urls = [first.rsplit("/", 1)[0] + f"/{i}" for i in range(count)]
    for i, url in enumerate(urls):
        if i:
            cli("open", url, "--wait")
        cli("wait", url, "Boolean(document.getElementById('notify-switch'))", "--timeout", "10")
        # Give each otherwise identical reply an observable tab identity.
        cli("eval", url, f"document.getElementById('notify-switch').setAttribute('aria-label','{marker(i)}')")
        view = cli("snapshot", url, "--compact", "--interactive")
        assert marker(i) in view and check_cctl_switch_state(view, False), view[:650]
    return flags, env, cli, urls


def exercise(td, port, first, n):
    flags, env, cli, urls = setup_tabs(td, port, first, max(WIDTHS))
    results = {}
    sequence = 10
    with contextlib.ExitStack() as stack:
        servers = {name: stack.enter_context(process(args, env=env, **PIPES)) for name, args in SERVERS.items()}
        for p in servers.values():
            assert init(p) == "2025-06-18"
        catalogs = [rpc(p, "tools/list")["tools"] for p in servers.values()]
        assert len(catalogs[0]) == 6 and catalogs[1] == catalogs[0]
        for catalog in catalogs[2:]:
            assert catalog[:6] == catalogs[0] and [t["name"] for t in catalog[6:]] == ["parallel", "workflow"]
        for op in ("snapshot", "click"):
            results[op] = {}
            for width in WIDTHS:
                samples = {k: [] for k in servers}
                reordered = dict.fromkeys(servers, 0)
                toggled = False
                requests = []
                for url in urls[:width]:
                    args = (["snapshot", url, "--compact", "--interactive"] if op == "snapshot"
                            else ["click", url, "#notify-switch", "--css", "--settle", "immediate",
                                  "--snapshot", "--compact", "--diff", "--interactive"])
                    requests.append({"jsonrpc": "2.0", "method": "tools/call", "params": {
                        "name": "browser", "arguments": {"backend": "chrome", "args": flags + args}}})
                for round_no in range(-WARM, n):
                    rotation_start = time.monotonic()
                    # Every server runs in every position, in both directions.
                    names = list(servers)
                    shift = round_no % len(names)
                    order = names[shift:] + names[:shift]
                    if (round_no // len(names)) % 2:
                        order.reverse()
                    for name in order:
                        sequence += width
                        payload = b"".join(encode(dict(r, id=sequence + i)) for i, r in enumerate(requests))
                        replies, elapsed = invoke(servers[name], payload, width)
                        ids = [r["id"] for r in replies]
                        assert sorted(ids) == list(range(sequence, sequence + width)), (name, ids)
                        if op == "click":
                            toggled = not toggled
                        for r in replies:
                            assert r["jsonrpc"] == "2.0" and not r["result"]["isError"], r
                            out = r["result"]["content"][0]["text"]
                            assert marker(r["id"] - sequence) in out and check_cctl_switch_state(out, toggled), (name, out[:600])
                            if op == "snapshot":
                                assert "Review SKU-1025" in out and "Apply Async" in out
                        if round_no >= 0:
                            samples[name].append(elapsed)
                            reordered[name] += ids != sorted(ids)
                    remaining = width * len(names) / MAX_CALLS_PER_SECOND - (time.monotonic() - rotation_start)
                    if remaining > 0:
                        time.sleep(remaining)
                assert not toggled
                row = {name: {"median_ms": bc.pct(values, 50), "p95_ms": bc.pct(values, 95),
                              "calls_per_s": n * width * 1000 / sum(values), "reordered": reordered[name],
                              "ms": values} for name, values in samples.items()}
                results[op][str(width)] = row
                print(op, width, *(f"{k} {v['median_ms']:.2f}/{v['p95_ms']:.2f}" for k, v in row.items()), flush=True)
        for url in urls:
            assert cli("eval", url, "document.getElementById('notify-switch').getAttribute('aria-checked')").strip() == "false"
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--n", type=int, default=120, help="timed groups per configuration, multiple of ten")
    parser.add_argument("--output", type=Path, default=BIN / "mcp-parallel.json")
    args = parser.parse_args()
    if args.n < 10 or args.n % 10 or not __debug__:
        parser.error("Use a positive multiple of ten and enable assertions")
    with chrome_fixture(mcp_only=True) as (td, port, url, _):
        result = exercise(td, port, url, args.n)
    report = {"version": (ROOT / "VERSION").read_text().strip(), "blood": "0.0.28", "macOS": platform.mac_ver()[0],
              "chip": subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
              "chrome": subprocess.check_output([bc.CHROME_APP, "--version"], text=True).strip(),
              "n": args.n, "warmup": WARM, "rotation_rate_limit": MAX_CALLS_PER_SECOND, "results": result}
    args.output.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
