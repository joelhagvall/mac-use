"""Compare separate and grouped calls through an isolated local Codex MCP client."""
import argparse
import json
import math
import os
from pathlib import Path
import re
import signal
import statistics
import subprocess
import time

from bench import BIN, ROOT, PIPES, check_cctl_switch_state, chrome_fixture, encode, process
from parallel_mcp import MAX_CALLS_PER_SECOND, marker, setup_tabs

WARM = 6
WIDTH = 4
CLIS = {"apps": "mac-apps-ctl", "desktop": "mac-ax-ctl", "clipboard": "clip-ctl", "files": "mac-files-ctl"}
VERSION = (ROOT / "VERSION").read_text().strip()


class Client:
    """Local app-server only. No turn/start, model requests or changes to the user's config."""

    def __init__(self, proc, directory):
        self.proc = proc
        self.sequence = 0
        self.request("initialize", clientInfo={"name": "mac_use_bench", "version": "1"},
                     capabilities={"experimentalApi": True})
        proc.stdin.write(encode({"method": "initialized"}))
        self.thread = self.request("thread/start", ephemeral=True, cwd=str(directory),
                                   approvalPolicy="never", sandbox="read-only")["thread"]["id"]
        servers = self.request("mcpServerStatus/list", threadId=self.thread, serverName="mac-use")["data"]
        assert len(servers) == 1, "Expected one local mac-use server"
        tools = set(servers[0]["tools"])
        assert tools == {*CLIS, "browser", "notify", "parallel", "workflow"}, (
            f"Unexpected mac-use catalog {sorted(tools)}. Check the binary and --jobs (auto or 2 to 16)."
        )

        # Exercise the actual Codex discovery and call path before timing.
        stages = [{"calls": [{"tool": name, "args": ["--version"], "expectJson": {"path": "/version", "op": "eq", "value": VERSION}}
                             for name in CLIS]},
                  {"calls": [{"tool": "files", "args": ["read", str(ROOT / "VERSION"), "--compact"],
                              "expectEquals": (ROOT / "VERSION").read_text()}]}]
        response = self.request("mcpServer/tool/call", threadId=self.thread, server="mac-use",
                                tool="workflow", arguments={"stages": stages, "idempotencyKey": "codex-workflow-smoke"})
        assert not response.get("isError")
        result = json.loads(response["content"][0]["text"])
        assert result["indices"] == list(range(5)) and not result["skippedIndices"]
        assert result["results"][-1]["text"].strip() == VERSION
        print("Codex client: 8 tools, 5 calls in a verified 2-stage workflow", flush=True)
        expected = [r["text"] for r in result["results"]]
        for tool, args in (
            ("parallel", {"calls": [{"tool": name, "args": ["--version"]} for name in CLIS]}),
            ("workflow", {"stages": stages}),
        ):
            reply = self.request("mcpServer/tool/call", threadId=self.thread, server="mac-use",
                                 tool=tool, arguments=dict(args, compact=True))
            assert not reply.get("isError"), tool
            texts = expected if tool == "workflow" else expected[:-1]
            assert json.loads(reply["content"][0]["text"]) == {"texts": texts}, tool
            print(f"Codex client: {tool} returned {len(texts)} identical compact texts", flush=True)

    def exchange(self, requests):
        ids = range(self.sequence + 1, self.sequence + 1 + len(requests))
        self.sequence += len(requests)
        self.proc.stdin.write(b"".join(encode(dict(req, id=i)) for i, req in zip(ids, requests)))
        self.proc.stdin.flush()
        replies = {}
        signal.alarm(20)
        try:
            while len(replies) < len(ids):
                line = self.proc.stdout.readline()
                if not line:
                    raise RuntimeError("Codex closed the connection")
                msg = json.loads(line)
                if "id" not in msg:
                    continue
                assert msg["id"] in ids and msg["id"] not in replies and "result" in msg, msg.get("error")
                replies[msg["id"]] = msg["result"]
        finally:
            signal.alarm(0)
        return [replies[i] for i in ids]

    def request(self, method, **params):
        return self.exchange([dict(method=method, params=params)])[0]

    def run(self, mode, calls):
        requests = [dict(method="mcpServer/tool/call",
                         params=dict(threadId=self.thread, server="mac-use", tool=call["tool"],
                                     arguments={k: v for k, v in call.items() if k != "tool"}))
                    for call in calls]
        start = time.perf_counter_ns()
        if mode == "serial":
            responses = [self.exchange([req])[0] for req in requests]
        else:
            responses = self.exchange(requests)
        assert all(not r.get("isError") and len(r["content"]) == 1 for r in responses)
        outputs = [r["content"][0]["text"] for r in responses]
        if mode == "parallel":
            results = json.loads(outputs[0])["results"]
            assert all(not r["isError"] and not r["truncated"] for r in results)
            outputs = [r["text"] for r in results]
        if mode == "chrome":
            outputs = re.split(r"^=== \[\d+\] [a-z]+ \(\d+ms\) ===\s*$", outputs[0], flags=re.M)[1:]
        elapsed = (time.perf_counter_ns() - start) / 1e6
        assert len(outputs) == WIDTH
        return elapsed, outputs


def tasks(op, flags, urls):
    if op == "versions":
        return [dict(tool=name, args=["--version"]) for name in CLIS], []
    if op == "mixed":
        return [dict(tool="browser", backend="chrome", args=flags + ["snapshot", urls[0], "--compact", "--interactive"]),
                dict(tool="files", args=["read", str(ROOT / "VERSION")]),
                dict(tool="clipboard", args=["info"]),
                dict(tool="notify", args=["--dry-run", "Group benchmark"])], []
    singles, native = [], []
    for i, url in enumerate(urls):
        if op == "search":
            js = ("(async()=>{const t=Date.now();const r=await fetch('/api/search?q=Widget%20"
                  + str(20 + i) + "',{cache:'no-store'});const d=await r.json();"
                  "return JSON.stringify([location.pathname,d.rows[0].sku,t,Date.now()])})()")
            args = ["eval", url, js]
            task = dict(op="eval", js=js)
        elif op == "click":
            args = ["click", url, "#notify-switch", "--css", "--settle", "immediate",
                    "--snapshot", "--compact", "--diff", "--interactive"]
            task = dict(op="click", selector="#notify-switch", settle="immediate", snapshot=True,
                        interactive=True, diff=True)
        else:
            args = ["snapshot", url, "--compact", "--interactive"]
            task = dict(op="snapshot", interactive=True)
        native.append(dict(task, target=url))
        singles.append(dict(tool="browser", backend="chrome", args=flags + args))
    return singles, native


def validate(op, mode, outputs, on):
    if op == "mixed":
        assert marker(0) in outputs[0] and check_cctl_switch_state(outputs[0], False)
        version, clipboard, notice = map(json.loads, outputs[1:])
        assert version["ok"] and version["content"].strip() == VERSION
        assert clipboard["ok"] and not clipboard["types"]
        assert notice["ok"] and notice["dryRun"] and notice["message"] == "Group benchmark"
        return False
    windows = []
    for i, out in enumerate(outputs):
        if op == "search":
            if mode == "chrome":
                task = json.loads(out)
                assert task["ok"] and task["index"] == i
                out = task["value"]
            tab, sku, start, end = json.loads(out)
            assert tab == f"/tab/{i}" and sku == f"SKU-{1020+i}" and end > start
            windows.append((start, end))
        elif op == "versions":
            version = json.loads(out)
            assert version["ok"] and version["tool"] == list(CLIS.values())[i] and version["version"] == VERSION
        else:
            assert marker(i) in out and check_cctl_switch_state(out, on)
            if op == "click":
                assert "# DIFF" in out
            else:
                assert "Review SKU-1025" in out and "Apply Async" in out
    return bool(windows) and max(a for a, _ in windows) < min(b for _, b in windows)


def check_overlap(overlaps, n):
    # Concurrent submission alone does not demonstrate concurrent execution.
    if overlaps["serial"]:
        raise RuntimeError("Serial searches overlapped. Check the per-tab timestamps.")
    if not overlaps["pipelined"]:
        raise RuntimeError(f"Direct requests on four independent tabs never overlapped in {n} rounds")
    if not overlaps["parallel"]:
        raise RuntimeError(f"Blood parallel never ran all four searches concurrently in {n} rounds")


def exercise(client, flags, urls, n):
    report = {}
    for op in ("versions", "mixed", "snapshot", "click", "search"):
        calls, native = tasks(op, flags, urls)
        variants = dict(serial=calls, pipelined=calls, parallel=[dict(tool="parallel", calls=calls)])
        if native:
            variants["chrome"] = [dict(tool="browser", backend="chrome",
                                       args=flags + ["parallel", json.dumps(native), "--compact"])]
        samples = {mode: [] for mode in variants}
        overlaps = dict.fromkeys(variants, 0)
        on = False
        for r in range(-WARM, n):
            order = list(variants)
            shift = r % len(order)
            order = order[shift:] + order[:shift]
            if (r // len(order)) % 2:
                order.reverse()
            started = time.monotonic()
            for mode in order:
                ms, outputs = client.run(mode, variants[mode])
                if op == "click":
                    on = not on
                overlap = validate(op, mode, outputs, on)
                if r >= 0:
                    samples[mode].append(ms)
                    overlaps[mode] += overlap
            if native:
                # Pace between groups, outside timing, to avoid local TCP port exhaustion.
                time.sleep(max(0, WIDTH * len(order) / MAX_CALLS_PER_SECOND - (time.monotonic() - started)))
        assert not on
        if op == "search":
            check_overlap(overlaps, n)
        report[op] = {}
        for mode, ms in samples.items():
            row = dict(median_ms=statistics.median(ms), p95_ms=sorted(ms)[math.ceil(.95 * n) - 1],
                       calls=n * len(variants[mode]), ms=ms)
            if op == "search":
                row["all_four_overlapped"] = overlaps[mode]
            report[op][mode] = row
            print(op, mode, f"{row['median_ms']:.2f} / {row['p95_ms']:.2f} ms",
                  f"overlap {overlaps[mode]}/{n}" if op == "search" else "", flush=True)
    return report


def timed_out(*_):
    raise TimeoutError("no response from local Codex client")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--n", type=int, default=48)
    parser.add_argument("--jobs", choices=["auto", *map(str, range(2, 17))], default="4")
    parser.add_argument("--server", type=Path, default=BIN / "mac-use-mcp-blood")
    parser.add_argument("--output", type=Path, default=BIN / "mcp-group.json")
    args = parser.parse_args()
    if args.n < 12 or args.n % 12 or not __debug__:
        parser.error("Use a positive multiple of 12 and enable assertions")
    signal.signal(signal.SIGALRM, timed_out)
    server = args.server.resolve(strict=True)
    with chrome_fixture(mcp_only=True) as (td, port, first, _):
        flags, _, cli, urls = setup_tabs(td, port, first, WIDTH)
        home = td / "codex"
        home.mkdir()
        (home / "config.toml").write_text(
            f'[mcp_servers.mac-use]\ncommand = {json.dumps(str(server))}\nargs = ["--jobs", "{args.jobs}"]\n'
            f'[mcp_servers.mac-use.env]\nMAC_USE_BIN_DIR = {json.dumps(str(server.parent))}\n'
            f'MAC_USE_STATE_DIR = {json.dumps(str(td))}\n'
            f'MAC_USE_LOCK_DIR = {json.dumps(str(td / "locks"))}\n'
            f'CLIP_CTL_PASTEBOARD = "mac-use-bench-{td.name}"\n')
        env = dict(os.environ, CODEX_HOME=str(home), CODEX_DISABLE_UPDATE_CHECK="1")
        with process(["codex", "app-server", "--listen", "stdio://"], cwd=home, env=env,
                     stderr=subprocess.DEVNULL, **PIPES) as proc:
            client = Client(proc, home)
            report = exercise(client, flags, urls, args.n)
            # The benchmark above asserts an empty private board. Only exercise
            # this write after the last timed call, never on the general board.
            transfer = [
                {"calls": [{"tool": "apps", "args": ["--version"]}]},
                {"calls": [{"tool": "clipboard", "args": ["set-text", "-"],
                            "stdinFrom": {"call": 0, "path": "/version"}}]},
                {"calls": [{"tool": "clipboard", "args": ["get", "--text"], "expectEquals": VERSION}]}]
            response = client.request("mcpServer/tool/call", threadId=client.thread, server="mac-use",
                                      tool="workflow", arguments={"stages": transfer,
                                                                  "idempotencyKey": "private-board-copy"})
            assert not response.get("isError")
            result = json.loads(response["content"][0]["text"])
            assert result["indices"] == [0, 1, 2] and result["results"][2]["text"] == VERSION
            print("Codex client: JSON value transferred to a private pasteboard and read back")
        for url in urls:
            assert cli("eval", url, "document.getElementById('notify-switch').getAttribute('aria-checked')").strip() == "false"
    args.output.write_text(json.dumps(dict(version=VERSION,
                                           client=subprocess.check_output(["codex", "--version"], text=True).strip(),
                                           n=args.n, warmup=WARM, jobs="auto" if args.jobs == "auto" else int(args.jobs),
                                           results=report), indent=2) + "\n")


if __name__ == "__main__":
    main()
