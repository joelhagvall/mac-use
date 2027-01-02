#!/usr/bin/env python3
"""Exercise the compiled Blood server over real pipes. No changes to user data."""
import contextlib
import json
import os
from pathlib import Path
import random
import select
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
BIN = ROOT / "build"
SERVER = BIN / "mac-use-mcp-blood"
CONTROL = BIN / "mac-use-mcp"
TOOLS = {"browser": "chrome-ctl", "desktop": "mac-ax-ctl", "apps": "mac-apps-ctl",
         "clipboard": "clip-ctl", "files": "mac-files-ctl", "notify": "mac-notify"}
MODERN = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
          "io.modelcontextprotocol/clientCapabilities": {}}


def rpc(method, params=None, number=1):
    return {"jsonrpc": "2.0", "id": number, "method": method, "params": params or {}}


def call(name, args, **extra):
    return rpc("tools/call", {"name": name, "arguments": {"args": args, **extra}})


def group(*calls, number=1, **options):
    return rpc("tools/call", {"name": "parallel", "arguments": {"calls": list(calls), **options}}, number)


def resume(token, number=1, **extra):
    return rpc("tools/call", {"name": "parallel", "arguments": {"resume": token, **extra}}, number)


def workflow(*stages, number=1, **options):
    if stages:
        options["stages"] = [{"calls": calls} for calls in stages]
    return rpc("tools/call", {"name": "workflow", "arguments": options}, number)


def item(*args, tool="apps", **extra):
    return dict(tool=tool, args=list(args), **extra)


def request(*messages, server=SERVER, directory=None, flags=()):
    env = os.environ.copy()
    env.pop("MAC_USE_BIN_DIR", None)
    env.pop("MAC_USE_RETRY_DIR", None)
    if directory:
        env["MAC_USE_BIN_DIR"] = str(directory)
        env["MAC_USE_LOCK_DIR"] = str(directory / "locks")
    lines = [m if isinstance(m, bytes) else json.dumps(m).encode() for m in messages]
    # Exercise CRLF framing, blank lines, and the final line at EOF.
    output = subprocess.run([server, *flags], input=b"\n\r\n" + b"\r\n".join(lines), env=env,
                            capture_output=True, check=True, timeout=15)
    return [json.loads(line) for line in output.stdout.splitlines()]


def block(reply):
    return reply["result"]["content"][0]["text"]


def work(number, *args, **kwargs):
    return dict(call("apps", list(args), **kwargs), id=number)


def cancel(number):
    return {"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": number}}


def send(p, *requests):
    p.stdin.write(b"".join(json.dumps(r).encode() + b"\n" for r in requests))
    p.stdin.flush()


def recv(p):
    if not select.select([p.stdout], [], [], 4)[0]:
        raise TimeoutError("no response while stdin remains open")
    return json.loads(p.stdout.readline())


def wait_for(path):
    end = time.monotonic() + 4
    while not path.exists():
        if time.monotonic() > end:
            raise TimeoutError(path.name)
        time.sleep(0.005)


def chrome_tabs(args, transport):
    root = Path(sys.argv[0]).parent
    with (root / "tab-requests").open("a") as log:
        print(json.dumps([transport, os.getpid(), args]), file=log)
    if "--resolve" not in args:
        return json.dumps({"ok": True, "count": 2, "tabs": [{"id": "First"}, {"id": "Second"}]})
    if args[-1] == "slow":
        started = root / "probe"
        started.touch()
        wait_for(started.with_suffix(".go"))
        return '["one"]'
    with (root / "probes").open("a") as log:
        log.write("x")
    return json.dumps(args[2:])


def click_fixture(args):
    if len(args) == 2 and args[1].startswith("test-gate:"):
        started = Path(args[1].removeprefix("test-gate:"))
        assert started.parent == Path(sys.argv[0]).parent and args[0].startswith("id:")
        started.write_text(str(os.getpid()))
        wait_for(started.with_suffix(".go"))
        return "clicked"
    return json.dumps([Path(sys.argv[0]).name, args, sys.stdin.read()])


def fixture():
    # The test copies this file as a disposable sibling executable.
    mode, *args = sys.argv[1:]
    if mode == "pipe":
        cli = Path(sys.argv[0])
        with cli.with_suffix(".starts").open("a") as log:
            log.write(f"{os.getpid()}\n")
        for line in sys.stdin:
            params = json.loads(line)
            if cli.name == "chrome-ctl" and params[0] in ("tabs", "list"):
                payload = chrome_tabs(params[1:], "pipe")
            elif cli.name == "chrome-ctl" and params[0] in ("click", "fill", "press", "check", "uncheck", "select"):
                with cli.with_name("actions").open("a") as log:
                    print(json.dumps([os.getpid(), params]), file=log)
                if params[-1] == "lose-reply":
                    return 0
                if params[-1] == "slow-reply":
                    time.sleep(3)
                if params[-1].startswith("test-gate:"):
                    payload = click_fixture(params[1:])
                else:
                    payload = json.dumps([cli.name, params[1:], ""])
            else:
                payload = json.dumps([cli.name, params])
            if "broken" in params:
                print("not json", flush=True)
                continue
            print(json.dumps({"exit": 0, "stdout": payload, "stderr": ""}), flush=True)
    elif mode == "--port" and args[1:] == ["pipe"]:
        port = args[0]
        starts = Path(sys.argv[0]).with_name("pipe-starts")
        with starts.open("a") as log:
            log.write(f"{port} {os.getpid()}\n")
        for line in sys.stdin:
            op, *params = json.loads(line)
            if op in ("tabs", "list"):
                payload = chrome_tabs(params, port)
                print(json.dumps({"exit": 0, "stdout": payload, "stderr": ""}), flush=True)
                continue
            tab = params[0]
            if tab == "broken":
                with starts.with_name("broken").open("a") as log:
                    log.write("x")
                print("not json", flush=True)
                continue
            if tab == "stall":
                starts.with_name("stall").write_text(str(os.getpid()))
                time.sleep(3)
            payload = "Ö" * 80000 if tab == "large" else f"{op} {port} {tab}"
            print(json.dumps({"exit": 0, "stdout": payload, "stderr": ""}), flush=True)
    elif mode == "click":
        print(click_fixture(args))
    elif mode == "literal":
        print(args[0], end="")
    elif mode == "duplex":
        sys.stdout.buffer.write(b"!" * 131072)
        sys.stderr.buffer.write(b"*" * 131072)
        sys.stdout.buffer.write(sys.stdin.buffer.read())
    elif mode == "large":
        sys.stdout.buffer.write(b"a" * (2**21 - 1) + "Ö".encode() + b"x" * 100000)
        sys.stderr.buffer.write(b"b" * (2**19 + 1))
    elif mode == "delay":
        child = os.fork()
        if not child:
            time.sleep(0.9)
            Path(args[0]).touch()
            os._exit(0)
        print("started", flush=True)
        time.sleep(3)
    elif mode == "gate":
        started = Path(args[0])
        started.write_text(str(os.getpid()))
        wait_for(started.with_suffix(".go"))
        started.with_suffix(".finished").touch()
        print(started.name)
    elif mode == "read" and Path(sys.argv[0]).name == "safari-ctl":
        print(json.dumps([Path(sys.argv[0]).name, args, sys.stdin.read()]))
    elif mode in ("read", "write", "effect-error"):
        with Path(args[0]).open("a") as log:
            log.write("x")
        if mode == "effect-error":
            print('{"ok":false,"error":"NOT_FOUND","retryable":true}')
            return 3
        if mode == "read" and not Path(args[1]).exists():
            return 2
        print("done")
    elif mode in ("tabs", "list"):
        if Path(sys.argv[0]).name == "safari-ctl":
            print('[{"window":1,"tab":1},{"window":1,"tab":2}]')
        else:
            print(chrome_tabs(args, "direct"))
    elif mode == "mark":
        Path(args[0]).touch()
    elif mode == "fail":
        print("out", end="")
        print("err", end="", file=sys.stderr)
        return 7
    else:
        print(json.dumps([Path(sys.argv[0]).name, args, sys.stdin.read()]))
    return 0


class Server(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        for binary in (*TOOLS.values(), "safari-ctl"):
            target = self.directory / binary
            shutil.copyfile(__file__, target)
            target.chmod(0o700)

    @contextlib.contextmanager
    def parallel(self, retry_dir=None, jobs=2, chrome_pipe=True):
        env = dict(os.environ, MAC_USE_BIN_DIR=str(self.directory), MAC_USE_LOCK_DIR=str(self.directory / "locks"))
        env["MAC_USE_CHROME_PIPE"] = "1" if chrome_pipe else "0"
        env.pop("MAC_USE_RETRY_DIR", None)
        if retry_dir is not None:
            env["MAC_USE_RETRY_DIR"] = str(retry_dir)
        with subprocess.Popen([SERVER, "--jobs", str(jobs)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              bufsize=0, env=env) as p:
            try:
                yield p
                p.stdin.close()
                self.assertEqual(p.wait(timeout=5), 0)
                self.assertEqual(p.stdout.read(), b"")
            finally:
                if p.poll() is None:
                    p.kill()
                    p.wait()

    def test_pipe_reuses_processes_scopes_ports_and_drops_bad_frames(self):
        def read(tab, port=9123, **opts):
            return call("browser", ["--port", str(port), "snapshot", tab], **opts)
        starts = self.directory / "pipe-starts"
        with self.parallel() as p:
            for i in range(10):
                send(p, read(str(i)))
                self.assertEqual(block(recv(p)), f"snapshot 9123 {i}")
            self.assertLessEqual(len(starts.read_text().splitlines()), 2)
            send(p, read("large"))
            self.assertEqual(block(recv(p)), "Ö" * 80000)
            send(p, read("broken"))
            self.assertTrue(recv(p)["result"]["isError"])
            self.assertEqual((self.directory / "broken").read_text(), "x")
            send(p, read("stall", timeoutSec=0.5))
            self.assertIn("Timed out", block(recv(p)))
            with self.assertRaises(ProcessLookupError):
                os.kill(int((self.directory / "stall").read_text()), 0)
            for port in (9222, 9123, 9123, 9222):
                send(p, read("ok", port))
                self.assertEqual(block(recv(p)), f"snapshot {port} ok")
        for line in starts.read_text().splitlines():
            with self.assertRaises(ProcessLookupError):
                os.kill(int(line.split()[1]), 0)

    def test_chrome_writes_reuse_pinned_pipe_with_no_extra_lookups(self):
        actions = self.directory / "actions"
        ops = ["click", "fill", "press", "select", "check", "uncheck"]
        with self.parallel(jobs="auto") as p:
            for op in ops:
                send(p, call("browser", [op, "one", "value"]))
                self.assertEqual(json.loads(block(recv(p)))[1], ["id:one", "value"])
            send(p, call("browser", ["fill", "id:one", "-"], stdin="input"))
            self.assertEqual(json.loads(block(recv(p)))[2], "input")
        rows = [json.loads(x) for x in actions.read_text().splitlines()]
        self.assertEqual([x[1][0] for x in rows], ops)
        self.assertEqual(len({x[0] for x in rows}), 1)
        probes = (self.directory / "tab-requests").read_text().splitlines()
        self.assertEqual([json.loads(x)[1] for x in probes], [rows[0][0]] * len(ops))

    def test_interrupted_write_never_retries_or_reuses_damaged_pipe(self):
        actions = self.directory / "actions"
        for i, effect in enumerate(("lose-reply", "slow-reply")):
            job = group(item("click", "one", effect, tool="browser", timeoutSec=0.5),
                        idempotencyKey=f"interrupted-click-{i}")
            with self.parallel(jobs="auto") as p:
                send(p, job)
                data = json.loads(block(recv(p)))
                self.assertEqual((data["manualIndices"], data["retryIndices"], data["resume"]), ([0], [], ""))
                send(p, call("browser", ["click", "id:one", "next"]))
                self.assertFalse(recv(p)["result"]["isError"])
            with self.parallel() as other:
                send(other, job)
                self.assertEqual(recv(other)["error"]["code"], -32001)
        rows = [json.loads(x) for x in actions.read_text().splitlines()]
        self.assertEqual([x[1][-1] for x in rows], ["lose-reply", "next", "slow-reply", "next"])
        self.assertEqual(len({x[0] for x in rows}), 4)

    def test_cancelled_chrome_write_releases_tab_but_retains_key(self):
        started = self.directory / "in-flight"
        skipped = self.directory / "skipped"
        flow = workflow([item("click", "one", f"test-gate:{started}", tool="browser")],
                        [item("mark", str(skipped))], idempotencyKey="cancel-chrome-in-flight")
        with self.parallel(jobs="auto") as p:
            send(p, flow)
            wait_for(started)
            send(p, cancel(1), dict(call("browser", ["click", "id:one", "next"]), id=2))
            fresh = recv(p)
            self.assertEqual(fresh["id"], 2)
            self.assertFalse(fresh["result"]["isError"])
            with self.assertRaises(ProcessLookupError):
                os.kill(int(started.read_text()), 0)
            send(p, flow)
            self.assertEqual(recv(p)["error"]["code"], -32001)
        self.assertFalse(skipped.exists())
        actions = (self.directory / "actions").read_text().splitlines()
        self.assertEqual([json.loads(x)[1][-1] for x in actions], [f"test-gate:{started}", "next"])

    def test_tab_lookups_share_workers_but_not_answers(self):
        requests = self.directory / "tab-requests"
        with self.parallel() as p:
            for op in ("tabs", "list"):
                send(p, call("browser", [op]))
                self.assertEqual(json.loads(block(recv(p)))["count"], 2)
            for i in range(4):
                tab = f"tab{i}"
                send(p, call("browser", ["tabs", "--resolve", "--", tab]))
                self.assertEqual(json.loads(block(recv(p))), [tab])
                send(p, call("browser", ["click", tab, "#x"]))
                self.assertEqual(json.loads(block(recv(p)))[1][0], "id:" + tab)
                send(p, group(*(item("click", t, "#x", tool="browser") for t in (tab, "other"))))
                rows = json.loads(block(recv(p)))["results"]
                self.assertEqual([json.loads(r["text"])[1][0] for r in rows], ["id:" + tab, "id:other"])
            logs = [json.loads(line) for line in requests.read_text().splitlines()]
            self.assertEqual(len(logs), 14)  # One fresh lookup per call or group.
            self.assertEqual({kind for kind, _, _ in logs}, {"pipe"})
            self.assertIn(len({pid for _, pid, _ in logs}), (1, 2))
            for port in ("9123", "9234", "9123"):
                send(p, call("browser", ["--port", port, "tabs", "--resolve", "--", "A"]))
                self.assertEqual(json.loads(block(recv(p))), ["A"])
                self.assertEqual(json.loads(requests.read_text().splitlines()[-1])[0], port)

    def test_tab_pipe_failure_stops_group_without_direct_replay(self):
        mark = self.directory / "never"
        with self.parallel() as p:
            send(p, group(item("click", "broken", "#x", tool="browser"), item("mark", str(mark))))
            bad = recv(p)
            self.assertTrue(bad["result"]["isError"])
            self.assertIn("No actions started", block(bad))
            self.assertFalse(mark.exists())
            send(p, call("browser", ["tabs", "--resolve", "--", "next"]))
            self.assertEqual(json.loads(block(recv(p))), ["next"])
        self.assertEqual((self.directory / "probes").read_text(), "xx")

    def test_tab_lookup_respects_serial_mode_and_pipe_opt_out(self):
        for jobs, enabled in ((1, True), (2, False)):
            with self.parallel(jobs=jobs, chrome_pipe=enabled) as p:
                send(p, call("browser", ["tabs"]))
                self.assertEqual(json.loads(block(recv(p)))["count"], 2)
                send(p, call("browser", ["click", "one", "#x"]))
                self.assertEqual(json.loads(block(recv(p)))[1][0], "id:one")
                if jobs > 1:
                    send(p, group(item("click", "two", "#x", tool="browser")))
                    self.assertFalse(recv(p)["result"]["isError"])
        rows = (self.directory / "tab-requests").read_text().splitlines()
        self.assertEqual([json.loads(line)[0] for line in rows], ["direct"] * 5)

    def test_native_pipes_are_separate_and_only_for_eligible_reads(self):
        for tool, cli, args, opts in (
                ("browser", "safari-ctl", ["read", "1:1"], {"backend": "safari"}),
                ("desktop", "mac-ax-ctl", ["apps", "Finder"], {})):
            starts = self.directory / (cli + ".starts")
            with self.parallel() as p:
                for _ in range(10):
                    send(p, call(tool, args, **opts))
                    result = json.loads(block(recv(p)))
                    self.assertEqual(result, [cli, args])
                self.assertIn(len(starts.read_text().splitlines()), (1, 2))
                send(p, call(tool, [args[0], "broken"], **opts))
                self.assertTrue(recv(p)["result"]["isError"])
                for direct in (["--no-daemon", *args], ["write", str(self.directory / "written")],
                               [*args, "--activate"]):
                    send(p, call(tool, direct, **opts))
                    self.assertFalse(recv(p)["result"]["isError"])
                send(p, call(tool, args, stdin="payload", **opts))
                self.assertEqual(json.loads(block(recv(p)))[-1], "payload")
                send(p, call(tool, args, **opts))
                self.assertEqual(json.loads(block(recv(p))), [cli, args])
            for pid in starts.read_text().splitlines():
                with self.assertRaises(ProcessLookupError):
                    os.kill(int(pid), 0)
        self.assertEqual((self.directory / "written").read_text(), "xx")

    def test_empty_port_never_falls_back_to_default_chrome(self):
        reply, = request(call("browser", ["--port", "", "snapshot", "id:never"]), flags=("--jobs", "8"))
        self.assertTrue(reply["result"]["isError"])
        self.assertIn("Port must be", block(reply))

    def test_cancelled_workflow_and_waiting_writer_do_not_start_later_work(self):
        gate, done = self.directory / "busy", self.directory / "done"
        key = "cancel-with-lost-reply"
        flow = workflow([item("gate", str(gate), tool="files")], [item("mark", str(done))],
                        idempotencyKey=key)
        with self.parallel() as p, self.parallel() as q:
            send(p, flow)
            wait_for(gate)
            send(q, call("files", ["mark", str(done)]), cancel(1), rpc("ping", number=2))
            self.assertEqual(recv(q)["id"], 2)
            send(p, cancel(1), rpc("ping", number=2))
            self.assertEqual(recv(p)["id"], 2)
            # If cancellation failed, neither pipe would drain cleanly at EOF.
        self.assertFalse(done.exists())
        self.assertFalse(gate.with_suffix(".finished").exists())
        refused, = request(flow, directory=self.directory, flags=("--jobs", "2"))
        self.assertEqual(refused["error"]["code"], -32001)

    def test_idempotency_after_lost_reply_and_between_servers(self):
        target = self.directory / "effect"
        key = "test-lost-reply-001"
        job = group(item("write", str(target)))
        job["params"]["arguments"]["idempotencyKey"] = key
        env = dict(os.environ, MAC_USE_BIN_DIR=str(self.directory), MAC_USE_LOCK_DIR=str(self.directory / "locks"))
        with subprocess.Popen([SERVER, "--jobs", "8"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as p:
            try:
                send(p, job)
                wait_for(target)
            finally:
                p.kill()
                p.wait()
        with self.parallel() as first, self.parallel() as second:
            send(first, job)
            self.assertEqual(recv(first)["error"]["code"], -32001)
            send(second, workflow([item("write", str(target))], idempotencyKey=key))
            self.assertEqual(recv(second)["error"]["code"], -32001)
            job["params"]["arguments"]["idempotencyKey"] = "test-simultaneous-002"
            send(first, job)
            send(second, job)
            both = [recv(first), recv(second)]
            self.assertEqual([x["error"]["code"] for x in both if "error" in x], [-32001])
            self.assertEqual(sum("result" in x and not x["result"]["isError"] for x in both), 1)
        self.assertEqual(target.read_text(), "xx")
        keys = list((self.directory / "locks").glob("once.*"))
        self.assertEqual(len(keys), 2)
        for receipt in keys:
            self.assertEqual(receipt.read_bytes(), b"")
            self.assertRegex(receipt.name, r"^once\.[0-9a-f]{64}$")

    def test_two_servers_exclude_same_tab_but_distinct_tabs_overlap(self):
        a, b, c = [self.directory / name for name in ("gate1", "gate2", "gate3")]
        def click(tab, path, number):
            return group(item("click", tab, f"test-gate:{path}", tool="browser"), number=number)
        with self.parallel() as p, self.parallel() as q:
            send(p, click("one", a, 1))
            wait_for(a)
            send(q, click("one", b, 2), click("two", c, 3))
            wait_for(c)
            c.with_suffix(".go").touch()
            self.assertEqual(recv(q)["id"], 3)
            self.assertFalse(b.exists())
            a.with_suffix(".go").touch()
            wait_for(b)
            b.with_suffix(".go").touch()
            for proc in (p, q):
                self.assertFalse(recv(proc)["result"]["isError"])

    def test_direct_and_group_share_lock_without_repeating_target_lookup(self):
        a, b, c = [self.directory / name for name in ("gate1", "gate2", "gate3")]
        with self.parallel() as p, self.parallel() as q:
            send(p, group(item("click", "one", f"test-gate:{a}", tool="browser")))
            wait_for(a)
            send(q, call("browser", ["click", "id:one", f"test-gate:{b}"]),
                 dict(call("browser", ["click", "two", f"test-gate:{c}"]), id=2))
            wait_for(c)
            c.with_suffix(".go").touch()
            self.assertEqual(recv(q)["id"], 2)
            self.assertFalse(b.exists())
            a.with_suffix(".go").touch()
            wait_for(b)
            b.with_suffix(".go").touch()
            self.assertFalse(recv(p)["result"]["isError"])
            self.assertFalse(recv(q)["result"]["isError"])
        # One lookup for a whole stage, one for the direct alias, none for id:one.
        self.assertEqual((self.directory / "probes").read_text(), "xx")

    def test_file_writer_deadline_and_release(self):
        a, b = self.directory / "held", self.directory / "next"
        with self.parallel() as p, self.parallel() as q:
            send(p, call("files", ["gate", str(a)]))
            wait_for(a)
            send(q, call("files", ["mark", str(b)], timeoutSec=0.5))
            self.assertIn("No command started", block(recv(q)))
            self.assertFalse(b.exists())
            a.with_suffix(".go").touch()
            self.assertFalse(recv(p)["result"]["isError"])
            send(q, call("files", ["mark", str(b)]))
            self.assertFalse(recv(q)["result"]["isError"])
            self.assertTrue(b.exists())

    def test_exact_conditions_and_seeded_numbers(self):
        target = self.directory / "marker"
        later = [item("mark", str(target))]
        with self.parallel(jobs=8) as p:
            def check(text, ok, **condition):
                target.unlink(missing_ok=True)
                send(p, workflow([item("literal", text, **condition)], later))
                reply = recv(p)
                data = json.loads(block(reply))
                self.assertEqual((reply["result"]["isError"], data["results"][0]["checkFailed"], target.exists()),
                                 (not ok, not ok, ok), (text, condition))
                self.assertEqual(data["skippedIndices"], [] if ok else [1])
            check("0.1.18\n", False, expectEquals="0.1.1")
            check("0.1.18\n", False, expectEquals="0.1.18")
            check("0.1.18\n", True, expectEquals="0.1.18\n")
            check("0.1.18\n", True, expectContains="0.1.1")
            for raw, value, ok in [("false", False, True), ("false", 0, False), ("null", None, True),
                                   ('"1"', 1, False), ('"\\u00e5"', "å", True), ("{}", None, False),
                                   ("9007199254740993", 9007199254740992, False), ("-0.00", 0, True),
                                   ("1.234e+3", 1234, True), ("-1.20", -1.2, True)]:
                check('{"a/b":[{"~":' + raw + '}]}', ok, expectJson=dict(path="/a~1b/0/~0", op="eq", value=value))
            for bad in ['{"ok":false,"ok":true}', '{"ok":false,"o\\u006b":true}', '{}', '{"ok":true}bad']:
                check(bad, False, expectJson=dict(path="/ok", op="eq", value=True))
            rng = random.Random(8427)
            for i in range(32):
                a, b = [rng.randint(-1000, 1000) / 100 for _ in range(2)]
                if i % 4 == 0:
                    b = a
                possibilities = dict(eq=a == b, lt=a < b, lte=a <= b, gt=a > b, gte=a >= b)
                op = rng.choice(list(possibilities))
                check(json.dumps(a), possibilities[op], expectJson=dict(path="", op=op, value=b))

    def test_bindings_copy_only_to_value_positions(self):
        source = item("tabs", "--resolve", "--", "TabABC", tool="browser")
        read = item("screenshot", "@tab", tool="browser", tabFrom={"call": 0, "path": "/0"})
        paste = item("set-text", "-", tool="clipboard", stdinFrom={"call": 1, "path": "/note"})
        with self.parallel() as p:
            send(p, workflow([source, item("literal", '{"note":"--allow-submit\\n@file"}')], [read, paste]))
            data = json.loads(block(recv(p)))
            self.assertEqual(data["indices"], [0, 1, 2, 3])
            self.assertEqual(json.loads(data["results"][2]["text"])[1], ["id:TabABC"])
            self.assertEqual(json.loads(data["results"][3]["text"])[1:], [["-"], "--allow-submit\n@file"])
            send(p, workflow([source, item("literal", "{}")], [read, paste]))
            bad = json.loads(block(recv(p)))
            self.assertTrue(bad["results"][1]["checkFailed"])
            self.assertEqual(bad["skippedIndices"], [2, 3])

    def test_tab_from_list_uses_id_not_position(self):
        source = item("tabs", tool="browser")
        def target(path):
            return item("screenshot", "@tab", tool="browser", tabFrom={"call": 0, "path": path})
        with self.parallel() as p:
            send(p, workflow([source], [target("/1/id"), target("/tabs/0/id")]))
            reply = recv(p)
            self.assertNotIn("error", reply)
            data = json.loads(block(reply))
            self.assertEqual(data["indices"], [0, 1, 2])
            self.assertEqual([json.loads(r["text"])[1] for r in data["results"][1:]],
                             [["id:Second"], ["id:First"]])
            send(p, workflow([source], [target("/2/id")]))
            missing = json.loads(block(recv(p)))
            self.assertTrue(missing["results"][0]["checkFailed"])
            self.assertEqual(missing["skippedIndices"], [1])
            for path in ("/0", "/0/title", "/tabs/0/url", "/01/id", "/-1/id", "/other/0/id"):
                send(p, workflow([source], [target(path)]))
                self.assertEqual(recv(p)["error"]["code"], -32602, path)
            for flag in ("--compact", "--tsv", "--urls"):
                send(p, workflow([item("tabs", flag, tool="browser")], [target("/0/id")]))
                self.assertEqual(recv(p)["error"]["code"], -32602, flag)

    def test_bad_checks_and_sources_rejected_before_stage_one(self):
        mark = self.directory / "never"
        first = [item("mark", str(mark))]
        src = {"call": 0, "path": "/0"}
        checks = [dict(expectEquals=None), dict(expectEquals="", expectContains="x"),
                  dict(expectJson=dict(path="/n", op="gt", value="1")),
                  dict(expectJson=dict(path="", op="contains", value=1)),
                  dict(expectJson=dict(path="/~x", op="eq", value=1)),
                  dict(expectJson=dict(path="", op="eq", value={}))]
        bad = [workflow(first, [item("echo", **c)]) for c in checks]
        for op in [item("eval", "@tab", tool="browser", tabFrom=src),
                   item("set-text", "-", tool="clipboard", stdinFrom={"call": 1}),
                   item("set-text", "-", tool="clipboard", stdinFrom=src, stdin=""),
                   item("batch", "-", tool="desktop", stdinFrom=src),
                   item("set-text", "-", tool="clipboard", stdinFrom=dict(src, path=False))]:
            bad.append(workflow(first, [op]))
        replies = request(*bad, directory=self.directory, flags=("--jobs", "8"))
        self.assertEqual([r["error"]["code"] for r in replies], [-32602] * len(bad))
        self.assertFalse(mark.exists())

    def test_workflow_restart_restores_bound_values_once_and_rejects_tampering(self):
        receipts = self.directory / "receipts"
        receipts.mkdir(mode=0o700)
        done, log, ready, later = [self.directory / name for name in ("before", "log", "ready", "after")]
        private = "private typed result 8251"
        src = item("literal", json.dumps({"label": private}))
        read = item("read", str(log), str(ready), tool="files", expectEquals="done\n")
        copy = item("set-text", "-", tool="clipboard", stdinFrom={"call": 0, "path": "/label"})
        plan = workflow([src, item("write", str(done)), read], [copy, item("write", str(later))],
                        idempotencyKey="one-restart-workflow")
        with self.parallel(receipts) as p:
            send(p, plan)
            state = json.loads(block(recv(p)))
            self.assertEqual((state["retryIndices"], state["skippedIndices"]), ([2], [3, 4]))
            token = state["resume"]
            self.assertTrue(token.startswith("w1."))
        path, = receipts.iterdir()
        contents = path.read_bytes()
        self.assertNotIn(private.encode(), contents)
        self.assertNotIn(os.fsencode(self.directory), contents)
        self.assertNotIn(token.encode(), contents)
        other = self.directory / "another-store"
        other.mkdir(mode=0o700)
        shutil.copyfile(path, other / path.name)
        with self.parallel(other) as wrong:
            send(wrong, workflow(resume=token))
            self.assertEqual(recv(wrong)["error"]["code"], -32602)
        with self.parallel(receipts) as p, self.parallel(receipts) as q:
            send(p, plan)
            self.assertEqual(recv(p)["error"]["code"], -32001)
            rng = random.Random(1902)
            for i in range(12):
                at = rng.randrange(3, len(token))
                mutated = token[:at] + ("e" if token[at] != "e" else "0") + token[at+1:]
                send(p, workflow(resume=mutated))
                self.assertEqual(recv(p)["error"]["code"], -32602)
            for payload in [contents[:31], contents[:-1] + bytes([contents[-1] ^ 1])]:
                path.write_bytes(payload)
                send(q, workflow(resume=token))
                self.assertEqual(recv(q)["error"]["code"], -32602)
            path.write_bytes(contents)
            self.assertFalse(later.exists())
            ready.touch()
            send(p, workflow(resume=token))
            send(q, workflow(resume=token))
            replies = [recv(p), recv(q)]
            self.assertEqual([r["error"]["code"] for r in replies if "error" in r], [-32602])
            winner, = [r for r in replies if "result" in r]
            self.assertFalse(winner["result"]["isError"])
            outputs = json.loads(block(winner))
            self.assertEqual(outputs["indices"], [2, 3, 4])
            self.assertEqual(json.loads(outputs["results"][1]["text"])[2], private)
            send(p, workflow(resume=token))
            self.assertEqual(recv(p)["error"]["code"], -32602)
        self.assertEqual([f.read_text() for f in (done, log, later)], ["x", "xx", "x"])
        self.assertEqual(list(receipts.iterdir()), [])

    def test_restart_requires_private_directory_and_no_uncertain_effects(self):
        receipts = self.directory / "receipts"
        receipts.mkdir(mode=0o755)
        log, ready = self.directory / "log", self.directory / "ready"
        read = item("read", str(log), str(ready), tool="files")
        with self.parallel(receipts) as p:
            send(p, workflow([read]))
            self.assertFalse(json.loads(block(recv(p)))["resume"].startswith("w1."))
            receipts.chmod(0o700)
            send(p, workflow([read, item("effect-error", str(log))]))
            self.assertEqual(json.loads(block(recv(p)))["resume"], "")
            send(p, workflow([read], [item("click", "1:1", "#action", backend="safari", tool="browser")]))
            self.assertFalse(json.loads(block(recv(p)))["resume"].startswith("w1."))
            self.assertEqual(list(receipts.iterdir()), [])

    def test_workflow_barrier_resume_and_order(self):
        a, b, effect, log, ready, last = [self.directory / x for x in ("a", "b", "effect", "log", "ready", "last")]
        job = workflow([item("gate", str(a)), item("gate", str(b))],
                       [item("write", str(effect)), item("read", str(log), str(ready), tool="files", expectContains="done")],
                       [item("mark", str(last))], [item("echo", "finish", expectContains="finish")],
                       idempotencyKey="workflow-unique-test")
        with self.parallel() as p:
            send(p, job)
            wait_for(a)
            wait_for(b)
            b.with_suffix(".go").touch()
            wait_for(b.with_suffix(".finished"))
            self.assertFalse(effect.exists())
            a.with_suffix(".go").touch()
            data = json.loads(block(recv(p)))
            self.assertEqual((data["indices"], data["retryIndices"], data["skippedIndices"]),
                             ([0, 1, 2, 3], [3], [4, 5]))
            self.assertFalse(last.exists())
            ready.touch()
            send(p, resume(data["resume"]))
            self.assertEqual(recv(p)["error"]["code"], -32602)
            send(p, workflow(resume=data["resume"]))
            reply = recv(p)
            self.assertFalse(reply["result"]["isError"])
            self.assertEqual(json.loads(block(reply))["indices"], [3, 4, 5])
            self.assertTrue(last.exists())
            self.assertEqual(effect.read_text(), "x")
            self.assertEqual(log.read_text(), "xx")
            send(p, workflow(resume=data["resume"]))
            self.assertEqual(recv(p)["error"]["code"], -32602)

    def test_workflow_checks_and_preflight_block_later_writes(self):
        mark = self.directory / "mark"
        effect = self.directory / "effect"
        later = [item("mark", str(mark))]
        job = workflow([item("write", str(effect), expectContains="missing")], later)
        invalid = workflow([item("echo", "ok")], [item("click", "bad", tool="browser", backend="safari")], later)
        with self.parallel() as p:
            send(p, job)
            data = json.loads(block(recv(p)))
            self.assertTrue(data["results"][0]["checkFailed"])
            self.assertEqual((data["manualIndices"], data["skippedIndices"], data["resume"]), ([0], [1], ""))
            send(p, invalid)
            result = json.loads(block(recv(p)))
            self.assertEqual(result["indices"], [0])
            self.assertEqual(result["skippedIndices"], [1, 2])
            self.assertTrue(result["preflightError"])
        self.assertFalse(mark.exists())
        self.assertEqual(effect.read_text(), "x")

    def test_workflow_fails_closed_on_truncated_check_and_releases_capacity(self):
        mark = self.directory / "never"
        full = workflow([item("large", expectContains="aaa")], [item("mark", str(mark))] * 15)
        with self.parallel() as p:
            for i in range(3):
                send(p, full)
                result = json.loads(block(recv(p)))
                self.assertEqual(result["skippedIndices"], list(range(1, 16)))
                self.assertTrue(result["results"][0]["checkFailed"])
                self.assertTrue(result["results"][0]["truncated"])
        self.assertFalse(mark.exists())

    def test_workflow_validates_all_stages_before_any_dispatch(self):
        mark = self.directory / "never"
        first = [item("mark", str(mark))]
        bad = [workflow(first, []), workflow(*([first] * 17)), workflow(first, [item("echo")] * 16),
               workflow(first, resume="unknown"), workflow(first, extra=True),
               group(item("echo", expectContains="no"))]
        rng = random.Random(5623)
        for _ in range(32):
            malformed = rng.choice([None, 42, False, [], "", {}, "x" * 1025])
            bad.append(workflow(first, [item("echo", expectContains=malformed)]))
            bad.append(workflow(first, idempotencyKey=malformed))
        replies = request(*bad, directory=self.directory, flags=("--jobs", "8"))
        self.assertEqual(len(replies), len(bad))
        self.assertTrue(all(r.get("error", {}).get("code") == -32602 for r in replies))
        self.assertFalse(mark.exists())

    def test_slow_first_call_does_not_block_second_or_ping(self):
        gate = self.directory / "slow"
        with self.parallel() as p:
            send(p, work(1, "gate", str(gate)))
            wait_for(gate)
            send(p, work("1", "echo", "second"))
            second = recv(p)
            self.assertEqual(second["id"], "1")
            self.assertEqual(json.loads(block(second))[1], ["second"])
            send(p, rpc("ping", number=3))
            self.assertEqual(recv(p)["result"], {})
            gate.with_suffix(".go").touch()
            first = recv(p)
            self.assertEqual((first["id"], block(first).strip()), (1, "slow"))

    def test_parallel_bound_cancel_and_reuse(self):
        a, b, c = (self.directory / label for label in ("first", "second", "queued"))
        with self.parallel() as p:
            send(p, work(1, "gate", str(a), stdin="x" * 250000), work(2, "gate", str(b)))
            wait_for(a)
            wait_for(b)
            send(p, work(3, "mark", str(c)), work(2, "mark", str(c)), rpc("ping", number=9))
            self.assertEqual(recv(p)["error"]["code"], -32600)
            self.assertEqual(recv(p)["id"], 9)
            self.assertFalse(c.exists())
            send(p, cancel(3), cancel(1), work(1, "echo", "new"))
            fresh = recv(p)
            self.assertEqual((fresh["id"], json.loads(block(fresh))[1]), (1, ["new"]))
            self.assertFalse(c.exists())
            with self.assertRaises(ProcessLookupError):
                os.kill(int(a.read_text()), 0)
            b.with_suffix(".go").touch()
            self.assertEqual(recv(p)["id"], 2)
        self.assertFalse(a.with_suffix(".finished").exists())
        self.assertTrue(b.with_suffix(".finished").exists())

    def test_backpressure_and_timeout_are_local(self):
        gates = [self.directory / str(i) for i in range(2)]
        marker = self.directory / "overflow"
        with self.parallel() as p:
            send(p, *(work(i, "gate", str(g)) for i, g in enumerate(gates)))
            for g in gates:
                wait_for(g)
            send(p, *(work(i, "mark", str(marker)) for i in range(2, 33)))
            refusal = recv(p)
            self.assertEqual((refusal["id"], refusal["error"]["code"]), (32, -32000))
            send(p, *(cancel(i) for i in range(2, 32)), cancel(0), cancel(1), rpc("ping", number=90))
            self.assertEqual(recv(p)["id"], 90)
        self.assertFalse(marker.exists())
        replies = request(work(1, "gate", str(gates[0]), timeoutSec=0.5), work(2, "echo", "ok"),
                          flags=("--jobs", "2"), directory=self.directory)
        self.assertEqual([r["id"] for r in replies], [2, 1])
        self.assertIn("Timed out", block(replies[1]))
        self.assertFalse(replies[0]["result"]["isError"])

    def test_parallel_eof_and_large_frames(self):
        calls = [work(i, "duplex", stdin="AB" * 60000 + str(i)) for i in range(8)]
        for r in calls:
            r["params"]["_meta"] = MODERN
        answers = request(*calls, flags=("--jobs", "4"), directory=self.directory)
        self.assertEqual(sorted(r["id"] for r in answers), list(range(8)))
        for r in answers:
            self.assertEqual(r["result"]["resultType"], "complete")
            self.assertEqual(block(r), "!" * 131072 + "AB" * 60000 + str(r["id"]) + "\n[stderr]\n" + "*" * 131072)

    def test_queue_byte_limit_before_process_launch(self):
        gates = [self.directory / str(i) for i in range(2)]
        marker = self.directory / "overflow"
        with self.parallel() as p:
            send(p, *(work(i, "gate", str(g)) for i, g in enumerate(gates)))
            for g in gates:
                wait_for(g)
            # Five 3.5 MiB requests exceed 16 MiB even with spare job slots.
            for i in range(2, 7):
                send(p, work(i, "mark", str(marker), stdin="x" * 3_670_016))
            refusal = recv(p)
            self.assertEqual((refusal["id"], refusal["error"]["code"]), (6, -32000))
            send(p, *(cancel(i) for i in reversed(range(6))))
        self.assertFalse(marker.exists())

    def test_jobs_bounds(self):
        for arg in ("0", "17", "-2", "2.5", "abc"):
            p = subprocess.run([SERVER, "--jobs", arg], capture_output=True, input=b"", timeout=3)
            self.assertEqual(p.returncode, 1)
            self.assertIn("--jobs", json.loads(p.stderr)["error"])

    def test_auto_reuses_one_pipe_scales_and_retires_idle_excess(self):
        starts = self.directory / "mac-ax-ctl.starts"
        def live():
            return {int(pid) for pid in starts.read_text().splitlines() if alive(int(pid))}
        def alive(pid):
            try:
                os.kill(pid, 0)
                return True
            except ProcessLookupError:
                return False
        read = call("desktop", ["apps"])
        with self.parallel(jobs="auto") as p:
            for _ in range(20):
                send(p, read)
                self.assertFalse(recv(p)["result"]["isError"])
            self.assertEqual(len(starts.read_text().splitlines()), 1)
            warm = live()
            self.assertEqual(len(warm), 1)
            for count in (4, 16):
                send(p, *(dict(read, id=i) for i in range(count)))
                self.assertEqual(sorted(recv(p)["id"] for _ in range(count)), list(range(count)))
                self.assertEqual(len(live()), count)
            end = time.monotonic() + 6
            while live() != warm and time.monotonic() < end:
                time.sleep(0.03)
            self.assertEqual(live(), warm)
            send(p, read)
            self.assertFalse(recv(p)["result"]["isError"])
            self.assertEqual(live(), warm)

    def test_auto_overload_cancel_and_queue(self):
        gates = [self.directory / str(i) for i in range(16)]
        marker = self.directory / "must-not-run"
        with self.parallel(jobs="auto") as p:
            send(p, *(work(i, "gate", str(g)) for i, g in enumerate(gates)))
            for g in gates:
                wait_for(g)
            send(p, group(*(item("mark", str(marker)) for _ in range(16)), number=16),
                 work(17, "mark", str(marker)), cancel(16), cancel(0), rpc("ping", number=19))
            self.assertEqual(recv(p)["error"]["code"], -32000)
            self.assertEqual(recv(p)["id"], 19)
            for g in gates[1:]:
                g.with_suffix(".go").touch()
            self.assertEqual(sorted(recv(p)["id"] for _ in range(15)), list(range(1, 16)))
            send(p, work(16, "echo", "reused"))
            self.assertEqual(json.loads(block(recv(p)))[1], ["reused"])
        self.assertFalse(marker.exists())

    def test_compact_preserves_text_and_full_failure_metadata(self):
        rng = random.Random(217)
        with self.parallel(jobs=8) as p:
            for n in (1, 2, 8, 16):
                calls = [item("echo", "".join(rng.choices('aå✓"\\\n', k=15))) for _ in range(n)]
                for make in (lambda: group(*calls), lambda: workflow(*[[c] for c in calls])):
                    action = make()
                    send(p, action)
                    original = block(recv(p))
                    action["params"]["arguments"]["compact"] = True
                    send(p, action)
                    short = block(recv(p))
                    self.assertEqual(json.loads(short), {"texts": [r["text"] for r in json.loads(original)["results"]]})
                    self.assertLess(len(short), len(original))
            send(p, group(item("large"), item("echo"), compact=True))
            self.assertTrue(json.loads(block(recv(p)))["results"][0]["truncated"])
            mark = self.directory / "skipped"
            for bad in (0, "true", [], {}, None):
                send(p, group(item("mark", str(mark)), compact=bad))
                self.assertEqual(recv(p)["error"]["code"], -32602)
            send(p, workflow([item("echo", expectEquals="no")], [item("mark", str(mark))], compact=True))
            data = json.loads(block(recv(p)))
            self.assertTrue(data["results"][0]["checkFailed"])
            self.assertEqual((data["skippedIndices"], data["manualIndices"]), ([1], [0]))
            self.assertFalse(mark.exists())
            send(p, group(item("read", str(mark), str(mark.with_suffix(".go")), tool="files"), compact=True))
            failed = json.loads(block(recv(p)))
            self.assertEqual(failed["retryIndices"], [0])
            mark.with_suffix(".go").touch()
            send(p, resume(failed["resume"], compact=True))
            self.assertEqual(recv(p)["error"]["code"], -32602)
            send(p, resume(failed["resume"]))
            self.assertEqual(json.loads(block(recv(p)))["results"][0]["text"].strip(), "done")
            self.assertEqual(mark.read_text(), "xx")

    def test_parallel_default_matches_available_tools(self):
        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        connection = readme.split("## Connect an MCP client", 1)[1].split("\n## ", 1)[0]
        sessions = [
            rpc("initialize", {"protocolVersion": "2025-03-26"}),
            rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                               "clientInfo": {"name": "local", "version": "1"}}),
            rpc("server/discover", {"_meta": MODERN}),
        ]
        for jobs in (1, 2, 4, 8, "auto"):
            flags = ("--jobs", str(jobs))
            result = request(rpc("tools/list"), flags=flags)[0]["result"]
            # Use the same four-byte estimate as the direct-tool integration test.
            tokens = (len(json.dumps(result).encode()) + 3) // 4
            self.assertLessEqual(tokens, 671 if jobs == 1 else 1829)
            command = "mac-use-mcp" if jobs == 1 else "mac-use-mcp-blood --jobs auto"
            row = next(line for line in connection.splitlines() if line.startswith(f"| `{command}` |"))
            self.assertTrue(row.endswith(f"| {tokens:,} |"), row)
            catalog = result["tools"]
            tools = {t["name"]: t["description"] for t in catalog}
            for term in ("--allow-submit", "one fresh @ref", "explicitly requested"):
                self.assertIn(term, tools["browser"])
            self.assertEqual("parallel" in tools, jobs != 1)
            for entry in catalog[6:]:
                self.assertEqual(entry["inputSchema"]["properties"]["compact"]["type"], "boolean")
            for start in sessions:
                with self.subTest(jobs=jobs, start=start["method"], version=start["params"].get("protocolVersion")):
                    guide = request(start, flags=flags)[0]["result"]["instructions"]
                    if jobs == 1:
                        self.assertNotIn("parallel", guide)
                        continue
                    self.assertIn("Default to one parallel call", guide)
                    self.assertIn("dependent steps in order", guide)
                    parallel = tools["parallel"]
                    self.assertIn("independent calls by default", parallel)
                    self.assertIn("workflow for dependent steps", parallel)
                    # Hosts can append server instructions to each description.
                    self.assertNotIn(guide.split(". ")[0], parallel)
                    for text in (guide, parallel):
                        self.assertIn("independent", text)
                        self.assertIn("2 to 16", text)
                        self.assertIn("compact:true", text)
                        self.assertIn("idempotencyKey", text)

    def test_group_discovery_and_dispatch(self):
        names = [*TOOLS, "browser"]
        action = group(*(item("--version", tool=t) for t in TOOLS),
                       item("--version", tool="browser", backend="safari"),
                       item("read", str(ROOT / "VERSION"), "--compact", tool="files"), number="all")
        # Serial mode must not silently run just the first child.
        self.assertEqual(request(action)[0]["error"]["code"], -32602)
        for modern in (False, True):
            listing = rpc("tools/list")
            if modern:
                listing["params"]["_meta"] = MODERN
                action["params"]["_meta"] = MODERN
            info, result = request(listing, action, flags=("--jobs", "8"))
            catalog = info["result"]["tools"]
            self.assertEqual(catalog[:6], request(rpc("tools/list"), server=CONTROL)[0]["result"]["tools"])
            self.assertEqual([t["name"] for t in catalog[6:]], ["parallel", "workflow"])
            self.assertIn("r1.", catalog[6]["description"])
            self.assertIn("resume", catalog[6]["inputSchema"]["properties"])
            schema = catalog[6]["inputSchema"]["properties"]["calls"]
            self.assertEqual(schema["items"]["properties"]["tool"]["enum"], names[:-1])
            self.assertEqual((schema["minItems"], schema["maxItems"]), (1, 16))
            self.assertEqual(result["id"], "all")
            self.assertFalse(result["result"]["isError"])
            data = json.loads(block(result))
            self.assertEqual(data["indices"], list(range(8)))
            parts = data["results"]
            versions = [json.loads(r["text"]) for r in parts[:-1]]
            self.assertEqual([v["tool"] for v in versions], [*TOOLS.values(), "safari-ctl"])
            # files read --compact returns the file itself, without a JSON wrapper.
            self.assertEqual(parts[-1]["text"], (ROOT / "VERSION").read_text())
            self.assertEqual({v["version"] for v in versions}, {parts[-1]["text"].strip()})
            self.assertFalse(any(r["isError"] or r["truncated"] for r in parts))

    def test_preflight_guards_the_entire_group(self):
        mark = self.directory / "never"
        def action(*args, backend="chrome"):
            return item(*args, backend=backend, tool="browser")
        safari = action("click", "1:2", "#q", backend="safari")
        chrome = action("click", "resolved", "#q")
        invalid = [action("click", "--css", "tab", "q"), action("click"), action("--port"),
                   action("batch", "resolved", "[]"), action("parallel", "[]"), action("pipe"),
                   action("click", "1:1", "#q", "--tab", "2", backend="safari"),
                   action("--no-daemon", "click", "ambiguous", "#q", backend="safari"),
                   action("click", "1:9", "#q", backend="safari"), safari, chrome]
        for bad in invalid:
            reply, = request(group(chrome, item("mark", str(mark)), safari, bad),
                             directory=self.directory, flags=("--jobs", "4"))
            self.assertTrue(reply["result"]["isError"])
            self.assertIn("No actions started", block(reply))
            self.assertFalse(mark.exists())
        valid, = request(group(chrome, safari, item("mark", str(mark))),
                         directory=self.directory, flags=("--jobs", "4"))
        parts = json.loads(block(valid))["results"]
        self.assertEqual(json.loads(parts[0]["text"])[1][0], "id:resolved")
        self.assertEqual(json.loads(parts[1]["text"])[1][0], "1:2")
        self.assertTrue(mark.exists())

    def test_preflight_cancel_does_not_block_control_plane(self):
        mark = self.directory / "never"
        with self.parallel() as p:
            send(p, group(item("click", "slow", "x", tool="browser"), item("mark", str(mark))))
            wait_for(self.directory / "probe")
            send(p, cancel(1), rpc("ping", number=2))
            self.assertEqual(recv(p)["id"], 2)
        self.assertFalse(mark.exists())

    def test_resume_race_and_unknown_write(self):
        ok, failed, uncertain, ready = [self.directory / k for k in ("ok", "failed", "uncertain", "ready")]
        calls = [item("write", str(ok)), item("read", str(failed), str(ready), tool="files"),
                 item("effect-error", str(uncertain))]
        with self.parallel() as p:
            send(p, group(*calls))
            data = json.loads(block(recv(p)))
            self.assertEqual((data["indices"], data["retryIndices"], data["manualIndices"]),
                             ([0, 1, 2], [1], [2]))
            token = data["resume"]
            self.assertTrue(token)
            send(p, resume(token, calls=calls), resume(token + "x", 2))
            self.assertEqual([recv(p)["error"]["code"] for _ in range(2)], [-32602, -32602])
            send(p, resume(token, 3), resume(token, 4))
            replies = {r["id"]: r for r in (recv(p), recv(p))}
            self.assertEqual(replies[4]["error"]["code"], -32602)
            again = json.loads(block(replies[3]))
            self.assertEqual(again["indices"], [1])
            self.assertEqual(again["retryIndices"], [1])
            self.assertNotEqual(token, again["resume"])
            ready.touch()
            send(p, resume(again["resume"], 5))
            final = json.loads(block(recv(p)))
            self.assertEqual((final["indices"], final["resume"]), ([1], ""))
            self.assertFalse(final["results"][0]["isError"])
        self.assertEqual([x.read_text() for x in (ok, failed, uncertain)], ["x", "xxx", "x"])

    def test_resume_unstarted_write_only_once_and_only_in_session(self):
        exe = self.directory / TOOLS["apps"]
        mark = self.directory / "writes"
        exe.chmod(0o600)
        receipts = self.directory / "receipts"
        receipts.mkdir(mode=0o700)
        with self.parallel(receipts) as p:
            send(p, group(item("write", str(mark))))
            data = json.loads(block(recv(p)))
            self.assertEqual(data["retryIndices"], [0])
            self.assertFalse(data["resume"].startswith("r1."))
            self.assertEqual(list(receipts.iterdir()), [])
            exe.chmod(0o700)
            self.assertFalse(mark.exists())
            wrong, = request(resume(data["resume"]), directory=self.directory, flags=("--jobs", "4"))
            self.assertEqual(wrong["error"]["code"], -32602)
            send(p, resume(data["resume"], 2), resume(data["resume"], 3))
            replies = {r["id"]: r for r in (recv(p), recv(p))}
            self.assertEqual(replies[3]["error"]["code"], -32602)
            self.assertFalse(replies[2]["result"]["isError"])
        self.assertEqual(mark.read_text(), "x")

    def test_restart_two_consumers_and_changed_calls(self):
        receipts = self.directory / "receipts"
        receipts.mkdir(mode=0o700)
        ok, a, manual, b, ready = [self.directory / k for k in ("ok", "a", "manual", "b", "ready")]
        reads = [item("read", str(path), str(ready), tool="files") for path in (a, b)]
        original = [item("write", str(ok)), reads[0], item("effect-error", str(manual)), reads[1]]
        with self.parallel(receipts, jobs=8) as p:
            send(p, group(*original))
            data = json.loads(block(recv(p)))
        self.assertEqual((data["retryIndices"], data["manualIndices"]), ([1, 3], [2]))
        token = data["resume"]
        self.assertTrue(token.startswith("r1."))
        marker, = receipts.iterdir()
        self.assertRegex(marker.name, r"^r1\.[a-f0-9]{64}$")
        self.assertEqual(marker.read_bytes(), b"")
        self.assertNotIn(token.split(".")[1], marker.name)
        ready.touch()
        with self.parallel(receipts, jobs=8) as p, self.parallel(receipts, jobs=8) as q:
            bad = [resume(token), resume(token, calls=original), resume(token, calls=reads[::-1]),
                   resume(token, calls=reads[:1]), resume(token, calls=[original[0], reads[1]]),
                   resume(token, calls=[dict(reads[0], timeoutSec=1), reads[1]]),
                   resume(token, calls=[reads[0], reads[0]]), resume(token, calls=reads, extra=1)]
            rng = random.Random(4902)
            for _ in range(24):
                i = rng.randrange(len(token))
                bad.append(resume(token[:i] + "z" + token[i+1:], calls=reads))
            send(q, *bad)
            for _ in bad:
                self.assertEqual(recv(q)["error"]["code"], -32602)
            self.assertTrue(marker.exists())
            send(p, resume(token, calls=reads))
            send(q, resume(token, calls=reads))
            replies = [recv(p), recv(q)]
            winner, = [r for r in replies if "result" in r]
            loser, = [r for r in replies if "error" in r]
            self.assertEqual(loser["error"]["code"], -32602)
            self.assertFalse(winner["result"]["isError"])
            self.assertEqual(json.loads(block(winner))["indices"], [1, 3])
        self.assertEqual(list(receipts.iterdir()), [])
        self.assertEqual([x.read_text() for x in (ok, a, manual, b)], ["x", "xx", "x", "xx"])

    def test_external_claim_invalidates_in_memory_ticket(self):
        receipts = self.directory / "receipts"
        receipts.mkdir(mode=0o700)
        log, ready = self.directory / "reads", self.directory / "ready"
        read = item("read", str(log), str(ready), tool="files")
        with self.parallel(receipts) as p, self.parallel(receipts) as q:
            send(p, group(read))
            token = json.loads(block(recv(p)))["resume"]
            ready.touch()
            send(q, resume(token, calls=[read]))
            self.assertFalse(recv(q)["result"]["isError"])
            send(p, resume(token))
            self.assertEqual(recv(p)["error"]["code"], -32602)
        self.assertEqual(log.read_text(), "xx")

    def test_receipt_contention_has_one_winner_every_round(self):
        receipts = self.directory / "receipts"
        receipts.mkdir(mode=0o700)
        path, ready = self.directory / "calls", self.directory / "ready"
        read = item("read", str(path), str(ready), tool="files")
        with self.parallel(receipts, jobs=8) as issuer, self.parallel(receipts, jobs=8) as other:
            for i in range(20):
                ready.unlink(missing_ok=True)
                send(issuer, group(read))
                token = json.loads(block(recv(issuer)))["resume"]
                ready.touch()
                contenders = [(issuer, resume(token)), (other, resume(token, calls=[read]))]
                for p, msg in contenders[::1 if i % 2 else -1]:
                    send(p, msg)
                replies = [recv(p) for p, _ in contenders]
                self.assertEqual(sum("result" in r and not r["result"]["isError"] for r in replies), 1)
                self.assertEqual([r["error"]["code"] for r in replies if "error" in r], [-32602])
                self.assertEqual(path.stat().st_size, 2 * (i + 1))
                self.assertEqual(list(receipts.iterdir()), [])

    def test_receipt_permissions_expiry_and_eviction(self):
        receipts = self.directory / "receipts"
        receipts.mkdir(mode=0o700)
        link = self.directory / "link"
        link.symlink_to(receipts)
        log, ready = self.directory / "log", self.directory / "ready"
        read = item("read", str(log), str(ready), tool="files")
        for path, mode in ((link, 0o700), (receipts, 0o755)):
            receipts.chmod(mode)
            with self.parallel(path) as p:
                send(p, group(read))
                self.assertFalse(json.loads(block(recv(p)))["resume"].startswith("r1."))
            self.assertEqual(list(receipts.iterdir()), [])
        receipts.chmod(0o700)
        with self.parallel(receipts) as p:
            for i in range(5):
                send(p, group(read))
                token = json.loads(block(recv(p)))["resume"]
                if i == 0:
                    first = token
            self.assertEqual(len(list(receipts.iterdir())), 4)
            send(p, resume(first, calls=[read]))
            self.assertEqual(recv(p)["error"]["code"], -32602)
            unrelated = receipts / ("r1." + "z" * 64)
            unrelated.touch()
            for path in receipts.iterdir():
                os.utime(path, (1, 1))
            send(p, resume(token))
            self.assertEqual(recv(p)["error"]["code"], -32602)
        with self.parallel(receipts) as q:
            send(q, resume(token, calls=[read]))
            self.assertEqual(recv(q)["error"]["code"], -32602)
            send(q, group(read))
            self.assertTrue(json.loads(block(recv(q)))["resume"].startswith("r1."))
            self.assertTrue(unrelated.exists())
            self.assertEqual(len(list(receipts.iterdir())), 2)
        self.assertEqual(log.read_text(), "x" * 8)

    def test_resume_is_bounded_and_rejects_malformed_input(self):
        rng = random.Random(4901)
        path, ready = self.directory / "reads", self.directory / "ready"
        failed = group(item("read", str(path), str(ready), tool="files"))
        with self.parallel() as p:
            tokens = []
            for _ in range(5):
                send(p, failed)
                tokens.append(json.loads(block(recv(p)))["resume"])
            self.assertEqual(len(set(tokens)), 5)
            valid = tokens[-1]
            bad = [resume(t) for t in (tokens[0], "", None, True, 1, [], {}, valid + "\x00")]
            for _ in range(16):
                i = rng.randrange(len(valid))
                bad.append(resume(valid[:i] + "z" + valid[i+1:]))
            send(p, *bad)
            for _ in bad:
                self.assertEqual(recv(p)["error"]["code"], -32602)
            ready.touch()
            send(p, resume(valid))
            self.assertFalse(recv(p)["result"]["isError"])
        self.assertEqual(path.read_text(), "x" * 6)

    def test_group_validates_all_before_dispatch(self):
        marker = self.directory / "unexpected"
        mark = item("mark", str(marker))
        rng = random.Random(631)
        malformed = [None, "bad", 19, [], {}, {"args": ["echo"]}, item("echo", tool="parallel"),
                     item("echo", tool="../apps"), item("echo", tool="files", stdin=""),
                     item("echo", tool="notify", backend="chrome"), item("echo", timeoutSec=0),
                     item("echo", tool="browser", backend="edge"), item("echo", unknown=True)]
        malformed += [item("echo", rng.choice([None, {}, [1], True, 0, "x\x00"]),
                          tool=rng.choice(list(TOOLS))) for _ in range(48)]
        bad = [group(), group(*([mark] * 17)), *(group(mark, x) for x in malformed)]
        raw = json.dumps(group(mark))
        for key in ("tool", "args", "calls"):
            bad.append(raw.replace(f'"{key}":', f'"{key}": null, "\\u{ord(key[0]):04x}{key[1:]}":').encode())
        bad.append(raw.replace('"calls":', '"extra":true, "calls":').encode())
        replies = request(*bad, directory=self.directory, flags=("--jobs", "4"))
        self.assertEqual(len(replies), len(bad))
        for req, result in zip(bad, replies):
            self.assertEqual(result.get("error", {}).get("code"), -32602, req)
        self.assertFalse(marker.exists())
        ok, = request(group(mark), directory=self.directory, flags=("--jobs", "2"))
        self.assertFalse(ok["result"]["isError"])
        self.assertTrue(marker.exists())

    def test_group_order_shared_workers_and_partial_errors(self):
        a, b, outside = [self.directory / k for k in ("a", "b", "outside")]
        with self.parallel() as p:
            send(p, group(item("gate", str(a)), item("gate", str(b)), number=5))
            wait_for(a)
            wait_for(b)
            send(p, work(6, "mark", str(outside)), rpc("ping", number=7))
            self.assertEqual(recv(p)["id"], 7)
            self.assertFalse(outside.exists())
            b.with_suffix(".go").touch()
            self.assertEqual(recv(p)["id"], 6)
            self.assertTrue(outside.exists())
            a.with_suffix(".go").touch()
            result = recv(p)
            self.assertEqual(result["id"], 5)
            self.assertEqual([r["text"].strip() for r in json.loads(block(result))["results"]], ["a", "b"])
        payload = "Ä\x00🙂\n"
        partial, = request(group(item("gate", str(self.directory / "timeout"), timeoutSec=0.5),
                                 item("fail"), item("echo", "two words", stdin=payload, tool="desktop")),
                           directory=self.directory, flags=("--jobs", "2"))
        self.assertTrue(partial["result"]["isError"])
        parts = json.loads(block(partial))["results"]
        self.assertEqual([r["isError"] for r in parts], [True, True, False])
        self.assertIn("Timed out", parts[0]["text"])
        self.assertIn("[stderr]", parts[1]["text"])
        self.assertEqual(json.loads(parts[2]["text"]), ["mac-ax-ctl", ["two words"], payload])

    def test_group_cancel_queued_and_running_then_reuse_id(self):
        a, b, marker = [self.directory / k for k in ("a", "b", "queued")]
        with self.parallel() as p:
            send(p, group(item("gate", str(a)), item("gate", str(b)), item("mark", str(marker))))
            wait_for(a)
            wait_for(b)
            send(p, cancel(1), group(item("echo", "fresh")))
            result = recv(p)
            self.assertEqual(result["id"], 1)
            self.assertIn("fresh", block(result))
        self.assertFalse(marker.exists())
        for gate in (a, b):
            self.assertFalse(gate.with_suffix(".finished").exists())
            with self.assertRaises(ProcessLookupError):
                os.kill(int(gate.read_text()), 0)

    def test_group_capacity_rejects_all_children(self):
        a, b, marker = [self.directory / k for k in ("a", "b", "rejected")]
        with self.parallel() as p:
            send(p, group(item("gate", str(a)), item("gate", str(b)), *([item("echo")] * 14)),
                 group(*([item("echo")] * 15), number=2))
            wait_for(a)
            wait_for(b)
            send(p, group(item("mark", str(marker)), item("echo"), number=3))
            refused = recv(p)
            self.assertEqual((refused["id"], refused["error"]["code"]), (3, -32000))
            send(p, cancel(2), cancel(1))
        self.assertFalse(marker.exists())

    def test_group_output_budget(self):
        response, = request(group(item("large"), item("echo", "end")), directory=self.directory,
                            flags=("--jobs", "2"))
        first, second = json.loads(block(response))["results"]
        self.assertTrue(first["truncated"])
        self.assertLessEqual(len(first["text"].encode()), 1024 * 1024)
        self.assertNotIn("\ufffd", first["text"])
        self.assertFalse(second["truncated"])
        self.assertIn("end", second["text"])

    def test_sibling_dispatch_and_catalog(self):
        actual = request(rpc("tools/list"), *(call(t, ["--version"]) for t in TOOLS),
                         call("browser", ["--version"], backend="safari"))
        self.assertEqual(len(actual), 8)
        self.assertEqual(actual[0], request(rpc("tools/list"), server=CONTROL)[0])
        for reply, name in zip(actual[1:], [*TOOLS.values(), "safari-ctl"]):
            self.assertFalse(reply["result"]["isError"])
            self.assertEqual(json.loads(block(reply))["tool"], name)

    def test_legacy_and_current_sessions(self):
        for version in ("2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"):
            with self.subTest(version=version):
                params = {"protocolVersion": version, "capabilities": {}, "clientInfo": {"name": "local", "version": "1"}}
                init, ping, tools, result = request(
                    rpc("initialize", params, 'line"\nβ'),
                    {"jsonrpc": "2.0", "method": "notifications/initialized"},
                    rpc("ping"), rpc("tools/list"), call("files", ["--version"]))
                self.assertEqual(init["id"], 'line"\nβ')
                self.assertEqual(init["result"]["protocolVersion"], version)
                self.assertEqual(init["result"]["serverInfo"]["version"], (ROOT / "VERSION").read_text().strip())
                self.assertEqual(ping["result"], {})
                self.assertEqual(len(tools["result"]["tools"]), 6)
                self.assertFalse(result["result"]["isError"])

    def test_discovery_and_stateless_call(self):
        action = call("desktop", ["--version"])
        action["params"]["_meta"] = MODERN
        info, tools, result = request(rpc("server/discover", {"_meta": MODERN}),
                                      rpc("tools/list", {"_meta": MODERN}), action)
        self.assertIn("2026-07-28", info["result"]["supportedVersions"])
        self.assertEqual(len(tools["result"]["tools"]), 6)
        self.assertEqual(result["result"]["resultType"], "complete")
        self.assertEqual(json.loads(block(result))["tool"], "mac-ax-ctl")

    def test_minimal_handshakes_and_legacy_metadata(self):
        for version in ("2025-03-26", "2025-06-18", "2025-11-25"):
            reply, = request(rpc("initialize", {"protocolVersion": version}))
            self.assertEqual(reply["result"]["protocolVersion"], version)
        action = call("desktop", ["--version"])
        action["params"]["_meta"] = {"progressToken": 1}
        reply, = request(action)
        self.assertEqual(json.loads(block(reply))["tool"], "mac-ax-ctl")

    def test_ambiguous_envelopes_never_dispatch(self):
        marker = self.directory / "unexpected"
        command = json.dumps(["mark", str(marker)])
        params = '{"name":"apps","arguments":{"args":' + command + '}}'
        envelope = '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":'
        bad = [
            envelope + params + ',"params":' + params + '}',
            envelope + '{"name":"browser","na\\u006de":"apps","arguments":{"args":' + command + '}}}',
            envelope + '{"name":"apps","arguments":{},"arguments":{"args":' + command + '}}}',
        ]
        replies = request(*(line.encode() for line in bad), directory=self.directory)
        self.assertFalse(marker.exists())
        self.assertEqual([r["error"]["code"] for r in replies], [-32600, -32602, -32602])
        request(call("apps", ["mark", str(marker)]), directory=self.directory)
        self.assertTrue(marker.exists())

    def test_argument_boundaries(self):
        rng = random.Random(2731)
        requests = [call("browser", ["--version"], backend=bad) for bad in ("", "edge", None, 1, "chrome\x00")]
        for _ in range(120):
            key = rng.choice(list(TOOLS))
            arg = rng.choice((None, 42, False, {}, [], "no\x00byte"))
            requests.append(call(key, ["echo", arg]))
        requests.extend([call("files", []), call("files", ["echo"] * 129), call("apps", ["echo"], stdin=None),
                         call("notify", ["echo"], stdin=""), call("desktop", ["echo"], backend="safari"),
                         call("apps", ["echo"], timeoutSec=0.49), call("apps", ["echo"], timeoutSec=180.01),
                         call("apps", ["echo"], timeoutSec="4"), call("browser", ["echo"], **{"界" * 40: "x"}),
                         b'{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"apps","arguments":{"args":["echo"],"args":["echo"]}}}'])
        replies = request(*requests, directory=self.directory)
        self.assertEqual(len(replies), len(requests))
        for req, result in zip(requests, replies):
            self.assertEqual(result.get("error", {}).get("code"), -32602, req)
        accepted, = request(call("desktop", ["echo"] * 128, timeoutSec=180), directory=self.directory)
        self.assertEqual(len(json.loads(block(accepted))[1]), 127)

    def test_literal_args_and_binary_stdin(self):
        args = ["$(echo literal)", "", "one two", "a\nb", "'quoted'", "Ä😀"]
        payload = "one\0two\n🚀"
        for key in ("browser", "desktop", "apps", "clipboard"):
            reply, = request(call(key, ["echo", *args], stdin=payload), directory=self.directory)
            self.assertEqual(json.loads(block(reply)), [TOOLS[key], args, payload])

    def test_limits_and_duplex(self):
        data = "IN" * 200000
        reply, large, failed = request(call("apps", ["duplex"], stdin=data), call("apps", ["large"]),
                                       call("apps", ["fail"]), directory=self.directory)
        self.assertEqual(block(reply), "!" * 131072 + data + "\n[stderr]\n" + "*" * 131072)
        text = block(large)
        self.assertEqual(text.count("a"), 2**21 - 1 + "output truncated".count("a"))
        self.assertEqual(text.count("b"), 2**19)
        self.assertTrue(text.endswith("\n[output truncated]"))
        self.assertNotIn("\ufffd", text)
        self.assertTrue(failed["result"]["isError"])
        self.assertEqual(block(failed), "out\n[stderr]\nerr")

    def test_kills_process_group_and_recovers(self):
        marker = self.directory / "unexpected"
        reply, pong = request(call("apps", ["delay", str(marker)]), rpc("ping"), directory=self.directory,
                              flags=("--timeout", "0.5"))
        self.assertTrue(reply["result"]["isError"])
        self.assertIn("Timed out after 0.5s", block(reply))
        self.assertIn("started", block(reply))
        self.assertEqual(pong["result"], {})
        time.sleep(0.6)
        self.assertFalse(marker.exists())

    def test_frame_recovery_and_missing_executable(self):
        (self.directory / "mac-notify").unlink()
        error, malformed, missing, ok = request(b"x" * (4 * 1024 * 1024 + 1), b"{oops", call("notify", ["--version"]),
                                                rpc("ping"), directory=self.directory)
        self.assertEqual(error["error"]["code"], -32600)
        self.assertEqual(malformed["error"]["code"], -32700)
        self.assertTrue(missing["result"]["isError"])
        self.assertIn("not executable", block(missing))
        self.assertEqual(ok["result"], {})


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run with assertions enabled")
    if Path(sys.argv[0]).name in (*TOOLS.values(), "safari-ctl"):
        raise SystemExit(fixture())
    unittest.main()
