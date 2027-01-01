"""Pair two Blood servers against the same CLI and four disposable Chrome tabs."""
import argparse
import contextlib
import json
from pathlib import Path
import subprocess
import urllib.request
import uuid

from bench import BIN, PIPES, WARM, chrome_fixture, init, measure, process, rpc
from group_mcp import tasks, validate
from parallel_mcp import marker, setup_tabs
from pipe_mcp import on_ac


def exercise(baseline, server, n):
    results = {}
    versions = {}
    clients = []
    ac = on_ac()
    with chrome_fixture(mcp_only=True) as (td, port, first, _), contextlib.ExitStack() as stack:
        flags, env, cli, urls = setup_tabs(td, port, first, 4)
        env.update(MAC_USE_BIN_DIR=str(server.parent), MAC_USE_CHROME_PIPE="1")
        for label, binary in (("before", baseline), ("after", server)):
            versions[label] = json.loads(subprocess.check_output([binary, "--version"]))["version"]
            p = stack.enter_context(process([binary, "--jobs", "8"], env=env, **PIPES))
            init(p)
            clients.append(p)
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=5) as response:
            ids = {tab["url"]: tab["id"] for tab in json.load(response) if tab["type"] == "page"}
        expected = [ids[url] for url in urls]
        assert len(set(expected)) == 4
        lookup = dict(tool="browser", args=flags + ["tabs", "--resolve", "--", *urls])
        shots = [dict(tool="browser", args=flags + ["snapshot", "@tab", "--compact", "--interactive"],
                      tabFrom=dict(call=0, path=f"/{i}"), expectContains=marker(i)) for i in range(4)]
        clicks, _ = tasks("click", flags, urls)
        pinned, _ = tasks("snapshot", flags, ["id:" + key for key in expected])
        on = False

        def case(name, tool, **args):
            def invoke(k):
                if name == "click":
                    args["idempotencyKey"] = uuid.uuid4().hex
                reply = rpc(clients[k], "tools/call", dict(name=tool, arguments=args))
                assert not reply["isError"]
                return json.loads(reply["content"][0]["text"])

            def check(data):
                nonlocal on
                if name == "tabs":
                    assert data["count"] == 4 and {t["url"]: t["id"] for t in data["tabs"]} == ids
                    return
                if name == "resolve":
                    assert data == expected
                    return
                assert data["indices"] == list(range(5 if name == "workflow" else 4))
                assert not any(r["isError"] or r["truncated"] or r["checkFailed"] for r in data["results"])
                texts = [r["text"] for r in data["results"]]
                if name == "workflow":
                    assert json.loads(texts.pop(0)) == expected
                assert len(texts) == 4
                if name == "click":
                    on = not on
                validate("click" if name == "click" else "snapshot", "parallel", texts, on)

            measure(results, name, n, invoke, check, labels=("before", "after"))

        case("tabs", "browser", args=flags + ["tabs"])
        case("resolve", "browser", args=lookup["args"])
        case("workflow", "workflow", stages=[dict(calls=[lookup]), dict(calls=shots)])
        case("pinned", "parallel", calls=pinned)
        case("click", "parallel", calls=clicks)
        assert not on
        for url in urls:
            assert cli("eval", url, "document.getElementById('notify-switch').getAttribute('aria-checked')").strip() == "false"
    return dict(versions=versions, jobs=8, n=n, warmup=WARM, ac_start_end=ac and on_ac(), results=results,
                method="Paired warm stdio MCP. Alternating order, milliseconds through JSON decode. "
                       "Nearest-rank median and p95. Same native CLIs, no outliers removed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--server", type=Path, default=BIN / "mac-use-mcp-blood")
    parser.add_argument("--n", type=int, default=96)
    parser.add_argument("--output", type=Path, default=BIN / "mcp-tab-lookups.json")
    args = parser.parse_args()
    if not __debug__ or args.n < 2 or args.n % 2:
        parser.error("Use an even positive count with assertions enabled")
    report = exercise(args.baseline.resolve(strict=True), args.server.resolve(strict=True), args.n)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
