"""Paired, warm latency checks on disposable fixtures. Run from the repository root."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import contextlib
import json
import os
from pathlib import Path
import platform
import select
import subprocess
import time
import urllib.request

from replay import process, suite, until
import _bench_common as bc
from bench_competitors import check_cctl_switch_state

ROOT = Path(__file__).resolve().parents[2]
BIN = ROOT / "build"
CHROME = str(BIN / "chrome-ctl")
SILENT = dict(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
PIPES = dict(stdin=subprocess.PIPE, stdout=subprocess.PIPE)
WARM = 10
EXPRESSIONS = [
    "String(1+1)",
    "window.__sctl.snapshot({interactiveOnly:true,diff:false,compact:true,maxRefs:150})",
    """(async()=>{const r=JSON.parse(window.__sctl.click("#notify-switch",true,false,false,false));
    if(!r.ok)throw Error("click failed"); await Promise.resolve();
    return window.__sctl.snapshot({interactiveOnly:true,diff:true,compact:true})})()""",
]


def wire(p, data):
    p.stdin.write(data)
    p.stdin.flush()
    if not select.select([p.stdout], [], [], 10)[0]:
        raise TimeoutError(p.args[0])
    line = p.stdout.readline()
    if not line:
        raise RuntimeError(f"{p.args[0]} closed pipe: {p.poll()}")
    return line


def encode(value):
    return json.dumps(value, separators=(",", ":")).encode() + b"\n"


def rpc(p, name, params=None, *, allow_error=False):
    request = {"jsonrpc": "2.0", "id": 1, "method": name}
    if params is not None:
        request["params"] = params
    reply = json.loads(wire(p, encode(request)))
    assert reply["id"] == 1 and reply["jsonrpc"] == "2.0", reply
    if allow_error and "error" in reply:
        return reply["error"]["code"]
    return reply["result"]


def init(p, version="2025-06-18"):
    result = rpc(p, "initialize", {"protocolVersion": version, "capabilities": {},
                                  "clientInfo": {"name": "local-bench", "version": "1"}})
    p.stdin.write(encode({"jsonrpc": "2.0", "method": "notifications/initialized"}))
    p.stdin.flush()
    return result["protocolVersion"]


def versions(cmd, env):
    with process(cmd, env=env, **PIPES) as p:
        handshake = init(p, "2025-11-25")
    with process(cmd, env=env, **PIPES) as p:
        meta = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": {}}
        disc = rpc(p, "server/discover", {"_meta": meta}, allow_error=True)
        return {"initialize": handshake, "discover": disc if isinstance(disc, int) else disc["supportedVersions"]}


def measure(results, name, n, call, check, labels=("C", "Blood")):
    samples = {key: [] for key in labels}
    # Balance position and preceding implementation across successive rounds.
    orders = ((0, 1), (1, 0)) if len(labels) == 2 else (
        (0, 1, 3, 2), (1, 2, 0, 3), (2, 3, 1, 0), (3, 0, 2, 1))
    for i in range(-WARM, n):
        for k in orders[i % len(orders)]:
            start = time.perf_counter_ns()
            reply = call(k)
            elapsed = time.perf_counter_ns() - start
            check(reply)
            if i >= 0:
                samples[labels[k]].append(elapsed / 1e6)
    results[name] = {key: {"median": bc.pct(ms, 50), "p95": bc.pct(ms, 95), "ms": ms}
                     for key, ms in samples.items()}
    print(name, *(f"{k} {v['median']:.4f}/{v['p95']:.4f} ms" for k, v in results[name].items()), flush=True)


def exercise(td, lab, port, url, app, n, *, mcp_only):
    env = dict(os.environ, MAC_USE_BIN_DIR=str(BIN), SAFARI_CTL_SOCK_DIR=suite.TEST_SAFARI_SOCK_DIR,
               MAC_AX_CTL_SOCK_DIR=suite.TEST_AX_SOCK_DIR, SAFARI_CTL_RUNTIME=str(BIN / "safari-runtime.js"),
               MAC_USE_STATE_DIR=str(td))
    flags = ["--port", str(port)]
    snap = ["snapshot", url, "--compact", "--interactive"]
    click = ["click", url, "#notify-switch", "--css", "--settle", "immediate",
             "--snapshot", "--compact", "--diff", "--interactive"]
    def cli(*args):
        return subprocess.check_output([CHROME, *flags, *args], env=env, text=True, timeout=15)
    cli("wait", url, "Boolean(document.getElementById('customer-name'))", "--timeout", "10")
    def snapshot(out):
        assert all(t in out for t in ("Customer Name", "Apply Async", "Review SKU-1025")), out[:120]
    snapshot(cli(*snap))
    on = False
    def toggle(out):
        nonlocal on
        on = not on
        assert check_cctl_switch_state(out, on), (on, out[:260])
    config = td / "fixture.json"
    commands = [[BIN / "mac-use-mcp"], [lab] if mcp_only else [lab, "mcp", config]]
    results = {}
    report = {"version": (ROOT / "VERSION").read_text().strip(), "blood": "0.0.28", "macOS": platform.mac_ver()[0],
              "chip": subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
              "chrome": subprocess.check_output([bc.CHROME_APP, "--version"], text=True).strip(),
              "n": n, "warmup": WARM, "server": lab.name, "results": results}
    with contextlib.ExitStack() as stack:
        def spawn(cmd):
            return stack.enter_context(process(cmd, env=env, **PIPES))
        c = spawn(commands[0])
        assert init(c) == "2025-06-18"
        tools = rpc(c, "tools/list")["tools"]
        assert len(tools) == 6
        if not mcp_only:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=5) as r:
                ws = next(t["webSocketDebuggerUrl"] for t in json.load(r) if t["url"] == url)
            specs = [dict(name=t["name"], description=t["description"], schema=json.dumps(t["inputSchema"])) for t in tools]
            config.write_bytes(encode(dict(bin=str(BIN), app=app, port=str(port), url=url, tools=specs, snapshot=flags+snap,
                                           click=flags+click, ws=ws, expressions=EXPRESSIONS)))
        blood = spawn(commands[1])
        assert init(blood) == "2025-06-18"
        report["protocol"] = [versions(cmd, env) for cmd in commands]
        print("Protocols", report["protocol"], flush=True)
        if not mcp_only:
            # The restricted lab must never execute commands outside its fixture.
            for arguments in ({"backend": "chrome", "args": flags + ["--version"]},
                              {"backend": "safari", "args": flags + snap},
                              {"backend": "chrome", "args": flags + snap, "stdin": "extra"}):
                rejected = rpc(blood, "tools/call", {"name": "browser", "arguments": arguments})
                assert rejected["isError"], rejected
        servers = [c, blood]
        def listing(reply):
            assert sorted(reply["tools"], key=lambda t: t["name"]) == sorted(tools, key=lambda t: t["name"])
        def pong(reply):
            assert reply == {}
        measure(results, "ping", n, lambda k: rpc(servers[k], "ping"), pong)
        measure(results, "tools/list", n, lambda k: rpc(servers[k], "tools/list"), listing)
        def browser(k, args):
            reply = rpc(servers[k], "tools/call", {"name": "browser", "arguments": {"backend": "chrome", "args": args}})
            assert not reply.get("isError"), reply
            return reply["content"][0]["text"]
        for name, args, check in (("snapshot", snap, snapshot), ("click", click, toggle)):
            measure(results, "mcp."+name, n, lambda k: browser(k, flags+args), check)
        assert not on
        if mcp_only:
            assert cli("eval", url, "document.getElementById('notify-switch').getAttribute('aria-checked')").strip() == "false"
            return report
        pipes = [spawn([CHROME, *flags, "pipe"]), spawn([lab, "cdp", config])]
        def evaluate(k):
            data = json.loads(wire(pipes[k], encode(["eval", url, expression])))
            assert data["exit"] == 0, data
            return data["stdout"]
        def two(out):
            assert out.strip() == "2", out
        def compact(out):
            value = json.loads(out)
            assert value["ok"], value
            return value["compact"]
        for name, expression, check in zip(("eval", "snapshot", "click"), EXPRESSIONS,
                                           (two, lambda s: snapshot(compact(s)), lambda s: toggle(compact(s)))):
            measure(results, "cdp."+name, n, evaluate, check)
        assert not on and cli("eval", url, "document.getElementById('notify-switch').getAttribute('aria-checked')").strip() == "false"
        task = spawn([lab, "workflow", config])
        pool = stack.enter_context(ThreadPoolExecutor(max_workers=3))
        reads = [
            ([BIN / "safari-ctl", "eval", "active", "1+1"], "2"),
            ([CHROME, *flags, *snap], "Review SKU-1025"),
            ([BIN / "mac-ax-ctl", "inspect", app, "--all-panes"], "AX Test Fixture"),
        ]
        def read(item):
            cmd, expect = item
            start = time.perf_counter_ns()
            proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=5, check=True)
            assert (proc.stdout.strip() == expect if expect == "2" else expect in proc.stdout)
            return time.perf_counter_ns() - start
        labels = ("Blood serial", "Blood parallel", "Python serial", "Python parallel")
        traces = {label: [] for label in labels}
        def workflow(k):
            if k < 2:
                times = list(map(int, wire(task, bytes([k])).split()))
            else:
                times = list(map(read, reads) if k == 2 else pool.map(read, reads))
            assert len(times) == 3 and min(times) > 0, (labels[k], times)
            return labels[k], times
        def record(reply):
            label, times = reply
            traces[label].append([v / 1e6 for v in times])
        measure(results, "three_reads", n, workflow, record, labels)
        report["read_ms"] = {
            name: dict(zip(("Safari", "Chrome", "AX"), zip(*rows[WARM:])))
            for name, rows in traces.items()
        }
        def run_blood(k):
            ok, elapsed = wire(task, bytes([k])).split()
            assert ok == b"true", (k, ok)
            return int(elapsed) / 1e6
        deadlines = [run_blood(2) for _ in range(10)]
        assert all(15 < t < 500 for t in deadlines), deadlines
        print("20 ms timeout", deadlines)
        report["timeout_ms"] = deadlines
        budgets = [run_blood(3) for _ in range(10)]
        assert all(40 < t < 500 for t in budgets), budgets
        print("50 ms process budget", budgets)
        report["process_budget_ms"] = budgets
    return report


@contextlib.contextmanager
def chrome_fixture(*, mcp_only, bundle=None):
    with suite._temp_chrome_dir("blood-bench-") as directory, contextlib.ExitStack() as stack:
        td = Path(directory)
        if bundle is None:
            bundle = bc.bundle_react_app(bc.discover_bench_env("", "react"), td / "app.js")
        server, hport = bc.start_react_server(bundle)
        stack.callback(server.server_close)
        stack.callback(server.shutdown)
        url = f"http://127.0.0.1:{hport}/tab/0"
        app = None
        if not mcp_only:
            suite.ensure_ax_fixture()
            journal = td / "journal.json"
            fixture = stack.enter_context(process([suite.AX_FIXTURE_BIN, journal], **SILENT))
            until(Path(str(journal)+".pid").exists, fixture)
            app = f"pid:{fixture.pid}"
        port = bc.free_port()
        stack.enter_context(process([bc.CHROME_APP, "--headless=new", "--disable-gpu", "--no-first-run",
                                     "--no-default-browser-check", f"--remote-debugging-port={port}",
                                     f"--user-data-dir={td}/profile", url], **SILENT))
        bc.wait_cdp_ready(port)
        yield td, port, url, app


def run(lab, n, *, mcp_only):
    with chrome_fixture(mcp_only=mcp_only) as (td, port, url, app):
        return exercise(td, lab, port, url, app, n, mcp_only=mcp_only)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Run with assertions enabled")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--mcp-only", action="store_true", help="Compare a standalone MCP server against C in isolated Chrome")
    parser.add_argument("--n", type=int, default=200)
    parser.add_argument("--output", type=Path, default=BIN / "blood.json")
    args = parser.parse_args()
    if args.n < 4 or args.n % 4:
        parser.error("--n must be a positive multiple of four")
    report = run(args.binary.resolve(), args.n, mcp_only=args.mcp_only)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
