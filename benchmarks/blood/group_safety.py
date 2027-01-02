"""Run live group safety checks only on disposable local Chrome tabs."""
import argparse
import json
import os
import random
import re
import select
import signal
import subprocess
from pathlib import Path

from bench import BIN, PIPES, ROOT, chrome_fixture, encode, init, process, rpc
from group_mcp import tasks
from parallel_mcp import invoke, marker, setup_tabs
from replay import until


# CI needs only this switch. The default local run still uses the React app.
SWITCH = b"""
const sw = document.createElement('button');
sw.id = 'notify-switch';
sw.setAttribute('role', 'switch');
sw.setAttribute('aria-checked', 'false');
sw.textContent = 'Notifications';
sw.onclick = () => sw.setAttribute('aria-checked', sw.getAttribute('aria-checked') !== 'true');
document.body.appendChild(sw);
"""


def stress_workers(p, flags, cli, urls, jobs, rounds):
    """Submit two 16-slot groups together, then verify every reply by ID and tab."""
    rng = random.Random(217)
    tabs = {t["url"]: t["id"] for t in json.loads(cli("tabs"))["tabs"]}
    ids = [tabs[url] for url in urls]
    assert len(set(ids)) == 16

    def children():
        rows = subprocess.check_output(["ps", "-A", "-o", "ppid=,pid="], text=True)
        return {int(pid) for parent, pid in map(str.split, rows.splitlines()) if int(parent) == p.pid}

    def request(num, name, **args):
        return encode(dict(jsonrpc="2.0", id=num, method="tools/call", params=dict(name=name, arguments=args)))

    for step in range(rounds):
        order = rng.sample(range(16), 16)
        selected = rng.sample(range(16), 15)
        calls, _ = tasks("snapshot", flags, ["id:" + ids[i] for i in order])
        lookup = dict(tool="browser", args=flags + ["tabs", "--resolve", "--", *("id:" + ids[i] for i in selected)])
        reads = [dict(tool="browser", args=flags + ["read", "@tab", "--meta", "--max", "80"],
                      tabFrom=dict(call=0, path=f"/{pos}"),
                      expectJson=dict(path="/url", op="eq", value=urls[i])) for pos, i in enumerate(selected)]
        num = 10 + step * 2
        # Alternate each format independently of request order.
        compact = step % 4 >= 2
        options = dict(compact=True) if compact else {}
        frames = [request(num, "parallel", calls=calls, **options),
                  request(num + 1, "workflow", stages=[dict(calls=[lookup]), dict(calls=reads)], **options)]
        if step % 2:
            frames.reverse()
        replies, _ = invoke(p, b"".join(frames), 2)
        assert sorted(r["id"] for r in replies) == [num, num + 1], (jobs, step)
        for reply in replies:
            assert reply["jsonrpc"] == "2.0" and "result" in reply, (jobs, step, reply.get("error"))
            body = reply["result"]
            data = json.loads(body["content"][0]["text"])
            if body["isError"]:
                # Only fixture text is relevant. Never print the resume token.
                failures = [(i, r["text"][:180]) for i, r in enumerate(data["results"]) if r["isError"] or r["checkFailed"]]
                raise AssertionError((jobs, step, reply["id"], data.get("preflightError"), failures))
            if compact:
                assert set(data) == {"texts"}, (jobs, step)
                texts = data["texts"]
            else:
                assert data["indices"] == list(range(16)), (jobs, step)
                assert not any(r["isError"] or r["truncated"] or r["checkFailed"] for r in data["results"]), (jobs, step)
                texts = [r["text"] for r in data["results"]]
            assert len(texts) == 16, (jobs, step)
            if reply["id"] == num:
                for i, text in zip(order, texts):
                    assert marker(i) in text, (jobs, step, i)
            else:
                assert json.loads(texts[0]) == [ids[i] for i in selected], (jobs, step)
                for i, text in zip(selected, texts[1:]):
                    assert json.loads(text)["url"] == urls[i], (jobs, step, i)
        if step == 0:
            warm = children()
    final = children()
    limit = 16 if jobs == "auto" else int(jobs)
    assert warm and warm <= final and len(final) <= limit, (warm, final, jobs)
    print(f"{jobs} workers, {rounds * 32} verified results, {len(final)} live pipes, seed 217")


def check_guide(client, flags, url, listing, read, copy):
    """Match the guide to allowlisted calls before running them on the local fixture."""
    guide = (ROOT / "MCP.md").read_text(encoding="utf-8")
    config, parallel, workflow, clipboard = [
        json.loads(block) for block in re.findall(r"^```json\n(.*?)\n```$", guide, re.M | re.S)
    ]
    assert config["mcpServers"]["mac-use"] == dict(command="mac-use-mcp-blood", args=["--jobs", "auto"])
    versions = [dict(tool=name, args=["--version"]) for name in ("apps", "files")]
    assert parallel == dict(name="parallel", arguments=dict(compact=True, calls=versions))
    result = rpc(client, "tools/call", parallel)
    assert not result["isError"]
    texts = json.loads(result["content"][0]["text"])["texts"]
    assert [json.loads(t)["tool"] for t in texts] == ["mac-apps-ctl", "mac-files-ctl"]

    # Substitute only the example URL and the port of this disposable Chrome.
    example = "https://example.com/"
    stages = workflow["arguments"]["stages"]
    assert stages[0]["calls"][0]["args"] == ["tabs", example]
    assert stages[1]["calls"][0]["expectJson"]["value"] == example
    stages[0]["calls"][0]["args"][1] = url
    stages[1]["calls"][0]["expectJson"]["value"] = url
    for stage in stages:
        stage["calls"][0]["args"][:0] = flags
    expected = [dict(calls=[c]) for c in (listing, read)]
    assert workflow == dict(name="workflow", arguments=dict(compact=True, stages=expected))
    assert clipboard == dict(calls=[copy])
    result = rpc(client, "tools/call", workflow)
    assert not result["isError"]
    first, second = json.loads(result["content"][0]["text"])["texts"]
    assert json.loads(first)["count"] == 1 and json.loads(second)["url"] == url
    print("Verified MCP.md version checks and workflow on disposable Chrome.")


def check_rich_text(client, flags, cli, target):
    """Keep the editor selection across separate MCP tool calls."""
    cli("eval", target, """(() => {
        const ed = document.createElement('div')
        ed.contentEditable = 'true'
        ed.id = 'rich-note'
        ed.setAttribute('role','textbox')
        ed.textContent = 'Old text'
        document.body.prepend(ed)
        return true
    })()""")

    def browser(op, *args):
        params = dict(name="browser", arguments=dict(args=flags + [op, target, *args]))
        reply = rpc(client, "tools/call", params)
        assert not reply["isError"], reply
        return reply["content"][0]["text"]

    refs = json.loads(browser("snapshot", "--interactive"))["refs"]
    ref = next(r["ref"] for r in refs if r.get("id") == "rich-note")
    receipt = json.loads(browser("fill", json.dumps({ref: "Keep this text"})))
    assert "--meta" in receipt["filled"][ref]["hint"]
    assert json.loads(browser("press", "a", ref, "--meta"))["defaultAction"] == "selectAll"
    result = browser("press", "b", ref, "--meta", "--snapshot", "--interactive", "--compact", "--diff")
    assert any("Keep this text" in line and " bold" in line for line in result.splitlines()), result
    assert cli("eval", target, "document.queryCommandState('bold')").strip() == "true"
    print("Selected and formatted rich text over MCP. Verified the diff and rendered editor.")


def interrupted_write(command, env, flags, cli, target):
    """Kill the warmed CLI after Chrome commits a click but before the reply."""
    cli("eval", target, """(() => {
        window.effects = 0
        const box = document.createElement('div')
        box.style.cssText='position:fixed;top:0;left:0;z-index:2147483647;background:white'
        box.innerHTML='<input id="note"><button id="effect">Count</button><button id="guard">Delete</button>'
        box.addEventListener('click', e => { if (e.target.tagName === 'BUTTON') window.effects++ })
        document.body.appendChild(box)
        return true
    })()""")

    def children(p):
        rows = subprocess.check_output(["ps", "-A", "-o", "ppid=,pid=,ucomm="], text=True)
        return {int(pid) for parent, pid, name in (row.split(None, 2) for row in rows.splitlines())
                if int(parent) == p.pid and name.strip() == "chrome-ctl"}

    with process(command, env=env, **PIPES) as p:
        init(p)
        def direct(op, *args):
            return rpc(p, "tools/call", dict(name="browser", arguments=dict(args=flags + [op, target, *args])))
        assert not direct("snapshot", "--interactive", "--compact")["isError"]
        warm, = children(p)
        assert not direct("fill", '{"#note":"ready"}', "--css")["isError"]
        assert cli("eval", target, "document.querySelector('#note').value").strip() == "ready"
        for op, args in [("click", ["#guard", "--css"]), ("press", ["Enter", "#guard"])]:
            blocked = direct(op, *args)
            assert blocked["isError"] and "SUBMIT_GUARD" in blocked["content"][0]["text"], blocked
        assert cli("eval", target, "window.effects").strip() == "0"
        call = dict(tool="browser", args=flags + ["click", target, "#effect", "--css",
                    "--wait-until", "unreachable-after-click", "--timeout", "15"])
        job = dict(name="parallel", arguments=dict(calls=[call], idempotencyKey="lost-chrome-pipe-reply"))
        p.stdin.write(encode(dict(jsonrpc="2.0", id=37, method="tools/call", params=job)))
        p.stdin.flush()
        until(lambda: cli("eval", target, "window.effects").strip() == "1", p)
        assert children(p) == {warm}, "Click must use the original worker and tab lock"
        os.kill(warm, signal.SIGKILL)
        assert select.select([p.stdout], [], [], 5)[0]
        reply = json.loads(p.stdout.readline())
        assert reply["id"] == 37 and reply["result"]["isError"]
        data = json.loads(reply["result"]["content"][0]["text"])
        assert data["manualIndices"] == [0] and not data["retryIndices"] and not data["resume"]
        assert not direct("snapshot", "--interactive", "--compact")["isError"]
        new, = children(p)
        assert new != warm
    with process(command, env=env, **PIPES) as other:
        init(other)
        assert rpc(other, "tools/call", job, allow_error=True) == -32001
    assert cli("eval", target, "window.effects").strip() == "1"
    print("Lost the warm Chrome pipe after one click. No replay, even across a server restart.")


def exercise(server, jobs, *, ci=False, rounds=0):
    with chrome_fixture(mcp_only=True, bundle=SWITCH if ci else None) as (td, port, first, _):
        flags, env, cli, urls = setup_tabs(td, port, first, 16 if rounds else 11)
        if rounds:
            env["MAC_USE_CHROME_PIPE"] = "1"
        env["MAC_USE_BIN_DIR"] = str(server.parent)
        env["MAC_USE_LOCK_DIR"] = str(td / "locks")
        env["CLIP_CTL_PASTEBOARD"] = "mac-use-bindings-" + td.name
        receipts = td / "receipts"
        receipts.mkdir(mode=0o700)
        env["MAC_USE_RETRY_DIR"] = str(receipts)
        command = [server, "--jobs", str(jobs)]
        if str(jobs) == "auto" and env.get("MAC_USE_CHROME_PIPE", "1") != "0":
            interrupted_write(command, env, flags, cli, urls[5])
        # /tab/1 matches both /tab/1 and /tab/10.
        controls = [urls[0], urls[2], urls[3], urls[1]]
        counts = "window.__clickCount"
        for url in controls[:3]:
            cli("eval", url, f"{counts}=0;document.addEventListener('mousedown',()=>{counts}++,true);true")

        def received():
            return [int(cli("eval", url, counts)) for url in controls[:3]]

        with process(command, env=env, **PIPES) as p:
            init(p)
            if rounds:
                stress_workers(p, flags, cli, urls, jobs, rounds)
            if jobs == "auto":
                check_rich_text(p, flags, cli, urls[6])

            def run(**arguments):
                return rpc(p, "tools/call", {"name": "parallel", "arguments": arguments})

            clicks, _ = tasks("click", flags, controls)
            result = run(calls=clicks)
            assert result["isError"]
            observed = received()
            print("Ambiguous target, mousedown counts", observed, flush=True)
            assert observed == [0, 0, 0]
            assert "Multiple tabs match" in result["content"][0]["text"]
            snapshot = dict(tool="browser", args=flags + ["snapshot", urls[1], "--compact"])
            assert run(calls=[clicks[0], snapshot])["isError"]
            same = dict(clicks[0], args=flags + ["click", "/tab/0", "#notify-switch", "--css"])
            assert run(calls=[clicks[0], same])["isError"]
            assert received() == [0, 0, 0]

            missing = td / "missing.txt"
            bad_read = dict(tool="files", args=["read", str(missing)])
            result = run(calls=[clicks[0], bad_read, *clicks[1:3]])
            assert result["isError"] and received() == [1, 1, 1]
            data = json.loads(result["content"][0]["text"])
            assert data["retryIndices"] == [1] and data["resume"]
            missing.write_text("ready")
            retried = run(resume=data["resume"])
            assert not retried["isError"]
            done = json.loads(retried["content"][0]["text"])
            assert done["indices"] == [1] and len(done["results"]) == 1
            assert json.loads(done["results"][0]["text"])["content"] == "ready"
            assert received() == [1, 1, 1]
            print("Recovered only the missing file, mousedown counts [1, 1, 1]")

            # This handler changes the page before the click can finish.
            # Its nonzero exit must never be treated like an unsent click.
            cli("eval", controls[0], """(() => {
                const b = document.createElement('button')
                b.id='replace'
                b.textContent='Count'
                b.onmousedown=()=>b.replaceWith(b.cloneNode(true))
                document.body.appendChild(b)
                return true
            })()""")
            partial = dict(tool="browser", args=flags + ["click", controls[0], "#replace", "--css"])
            late_file = td / "late.txt"
            late_read = dict(tool="files", args=["read", str(late_file)])
            disputed = dict(calls=[partial, late_read], idempotencyKey="lost-chrome-mousedown")
            failed = run(**disputed)
            assert failed["isError"]
            state = json.loads(failed["content"][0]["text"])
            assert state["retryIndices"] == [1] and state["manualIndices"] == [0]
            assert "DETACHED" in state["results"][0]["text"]
            assert state["resume"].startswith("r1.")
            assert received() == [2, 1, 1]
        # A new MCP process has no access to the first process's in-memory requests.
        with process(command, env=env, **PIPES) as restarted:
            init(restarted)
            duplicate = dict(name="parallel", arguments=disputed)
            assert rpc(restarted, "tools/call", duplicate, allow_error=True) == -32001
            assert received() == [2, 1, 1]
            late_file.write_text("ready")
            args = dict(name="parallel", arguments=dict(resume=state["resume"], calls=[late_read]))
            reply = rpc(restarted, "tools/call", args)
            assert not reply["isError"]
            done = json.loads(reply["content"][0]["text"])
            assert done["indices"] == [1] and json.loads(done["results"][0]["text"])["content"] == "ready"
            assert rpc(restarted, "tools/call", args, allow_error=True) == -32602
            assert not list(receipts.iterdir())
            assert received() == [2, 1, 1]
            print("Restart recovered only the missing read. No repeat of the interrupted click.")
            # Two pages must pass their own checks before a second-stage click.
            def workflow(**opts):
                return rpc(restarted, "tools/call", dict(name="workflow", arguments=opts))

            shots, _ = tasks("snapshot", flags, controls[:2])
            for shot, i in zip(shots, (0, 2)):
                shot["expectContains"] = f"TabMarker{i:02d}"
            verify = dict(tool="browser", args=flags + ["eval", controls[1],
                          "document.getElementById('notify-switch').getAttribute('aria-checked')"],
                          expectContains="false")
            check = dict(late_read, expectJson={"path": "/content", "op": "eq", "value": "release"})
            plan = [dict(calls=shots), dict(calls=[clicks[1], check]), dict(calls=[verify])]
            waiting = workflow(stages=plan, idempotencyKey="workflow-click-once")
            state = json.loads(waiting["content"][0]["text"])
            assert waiting["isError"] and state["results"][3]["checkFailed"]
            assert state["retryIndices"] == [3] and state["skippedIndices"] == [4]
            assert received() == [2, 2, 1]
            late_file.write_text("release")
            assert state["resume"].startswith("w1.")
            # Killing the issuer discards all in-memory state, including bound targets.
            restarted.kill()
            restarted.wait()

        with process(command, env=env, **PIPES) as recovered:
            init(recovered)

            def resume_flow(**options):
                return rpc(recovered, "tools/call", dict(name="workflow", arguments=options))

            complete = resume_flow(resume=state["resume"])
            assert not complete["isError"], complete
            assert json.loads(complete["content"][0]["text"])["indices"] == [3, 4]
            assert received() == [2, 2, 1]
            assert not list(receipts.iterdir())
            print("Workflow resumed after a server kill. No duplicate click.")
            resolve = dict(tool="browser", args=flags + ["tabs", "--resolve", "--", controls[2]])
            ref = {"call": 0, "path": "/0"}
            shot = dict(tool="browser", args=flags + ["snapshot", "@tab", "--compact", "--interactive"],
                        tabFrom=ref, expectContains="TabMarker03")
            bound = dict(clicks[2], args=["@tab" if a == controls[2] else a for a in clicks[2]["args"]],
                         tabFrom=ref)
            plan = [dict(calls=[resolve]), dict(calls=[shot]), dict(calls=[bound])]
            applied = resume_flow(stages=plan, idempotencyKey="resolved-once-chrome")
            assert not applied["isError"] and json.loads(applied["content"][0]["text"])["indices"] == [0, 1, 2]
            assert received() == [2, 2, 2]
            print("Resolved a real tab, checked its snapshot, clicked the same tab once.")
            # Cover the actual tabs envelope as well as --resolve. Copy only
            # a local fixture URL to this run's private pasteboard.
            listing = dict(tool="browser", args=flags + ["tabs", controls[2]],
                           expectJson=dict(path="/count", op="eq", value=1))
            read = dict(tool="browser", args=flags + ["read", "@tab", "--meta"],
                        tabFrom=dict(call=0, path="/tabs/0/id" if jobs == "auto" else "/0/id"),
                        expectJson=dict(path="/url", op="eq", value=controls[2]))
            copy = dict(tool="clipboard", args=["set-text", "-"], stdinFrom=dict(call=1, path="/url"))
            if jobs == "auto":
                check_guide(recovered, flags, controls[2], listing, read, copy)
            verify = dict(tool="clipboard", args=["get", "--text"], expectEquals=controls[2])
            result = resume_flow(stages=[dict(calls=[c]) for c in (listing, read, copy, verify)],
                                 idempotencyKey="tab-to-private-pasteboard")
            data = json.loads(result["content"][0]["text"])
            assert not result["isError"] and data["indices"] == [0, 1, 2, 3]
            assert not any(r["truncated"] or r["checkFailed"] or r["isError"] for r in data["results"])
            assert data["results"][3]["text"] == controls[2] and received() == [2, 2, 2]
            print("Selected by listed tab ID and verified stdinFrom on a private pasteboard.")

            # A warm worker must check the live list again before any dispatch.
            cli("close", controls[2])
            missing = resume_flow(stages=[dict(calls=[resolve]), dict(calls=[shot])])
            stopped = json.loads(missing["content"][0]["text"])
            assert missing["isError"] and stopped["indices"] == [0] and stopped["skippedIndices"] == [1]
            blocked = resume_flow(stages=[dict(calls=[clicks[0], clicks[2]])],
                                  idempotencyKey="closed-tab-preflight")
            failure = json.loads(blocked["content"][0]["text"])
            assert blocked["isError"] and failure["preflightError"] and not failure["results"]
            assert int(cli("eval", controls[0], counts)) == 2
            print("Closing a tab invalidated the lookup and blocked its sibling click.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jobs", choices=["auto", *map(str, range(2, 17))], default="8")
    parser.add_argument("--ci", action="store_true", help="Use a local switch without Node or React")
    parser.add_argument("--rounds", type=int, default=0, help="Paired parallel and workflow stress rounds")
    parser.add_argument("--server", type=Path, default=BIN / "mac-use-mcp-blood")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Enable assertions")
    if args.rounds < 0:
        parser.error("--rounds cannot be negative")
    exercise(args.server.resolve(strict=True), args.jobs, ci=args.ci, rounds=args.rounds)
