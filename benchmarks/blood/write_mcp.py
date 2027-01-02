"""Pair warm Blood MCP actions, including each release's CLI and browser runtime."""
import argparse
import contextlib
import json
from pathlib import Path
import statistics
import subprocess

from bench import BIN, PIPES, WARM, check_cctl_switch_state, chrome_fixture, init, measure, process, rpc
from parallel_mcp import setup_tabs
from pipe_mcp import on_ac


def exercise(before, after, n, tokenizer):
    labels = ("before", "after")
    clients, versions, results = [], {}, {}
    flags_out = ["--settle", "immediate", "--snapshot", "--compact", "--diff", "--interactive"]
    ac = on_ac()
    with chrome_fixture(mcp_only=True) as (td, port, first, _), contextlib.ExitStack() as stack:
        # Keep distinct tabs so alternating runtime builds cannot invalidate the other diff.
        flags, env, cli, urls = setup_tabs(td, port, first, 2)
        for label, binary in zip(labels, (before, after)):
            root = binary.parent
            runtime = root / "safari-runtime.js"
            if not runtime.is_file():
                runtime = root.parent / "share/mac-use/safari-runtime.js"
            opts = dict(env, MAC_USE_BIN_DIR=str(root), MAC_USE_CHROME_PIPE="1",
                        SAFARI_CTL_RUNTIME=str(runtime.resolve(strict=True)))
            versions[label] = json.loads(subprocess.check_output([binary, "--version"]))["version"]
            server = stack.enter_context(process([binary, "--jobs", "auto"], env=opts, **PIPES))
            init(server)
            clients.append(server)

        def browser(k, op, *args):
            params = dict(name="browser", arguments=dict(args=flags + [op, urls[k], *args]))
            response = rpc(clients[k], "tools/call", params)
            text = response["content"][0]["text"]
            assert not response["isError"], text[:220]
            return text

        for k in range(2):
            assert "Customer Name" in browser(k, "snapshot", "--compact", "--interactive")
        for case in ("unchanged", "click", "fill"):
            counts = [0, 0]
            sizes = [[], []]
            values = ("Alice", "Robin")

            def invoke(k):
                if case == "unchanged":
                    text = browser(k, "snapshot", "--compact", "--diff", "--interactive")
                elif case == "click":
                    text = browser(k, "click", "#notify-switch", "--css", *flags_out)
                else:
                    value = values[counts[k] % 2]
                    text = browser(k, "fill", json.dumps({"#customer-name": value}), "--css", *flags_out)
                return k, text

            def check(reply):
                k, text = reply
                assert "# DIFF " in text, text[:260]
                if case == "unchanged":
                    assert "unchanged" in text
                elif case == "click":
                    assert check_cctl_switch_state(text, counts[k] % 2 == 0), text[:260]
                else:
                    assert 'val="' + values[counts[k] % 2] + '"' in text, text[:260]
                if counts[k] >= WARM:
                    sizes[k].append(text)
                counts[k] += 1

            measure(results, case, n, invoke, check, labels=labels)
            for label, texts in zip(labels, sizes):
                assert len(texts) == n
                row = results[case][label]
                row["bytes"] = statistics.median(len(t.encode()) for t in texts)
                if tokenizer:
                    row["tokens"] = statistics.median(len(tokenizer.encode_ordinary(t)) for t in texts)
                print(label, case, row["bytes"], "bytes", row.get("tokens", "unmeasured"), "tokens")
        for url in urls:
            assert cli("eval", url, "document.getElementById('notify-switch').getAttribute('aria-checked')").strip() == "false"
            assert cli("eval", url, "document.getElementById('customer-name').value").strip() == "Robin"
    return dict(versions=versions, jobs="auto", warmup=WARM, n=n, results=results, ac_start_end=ac and on_ac(),
                tokenizer=tokenizer.name if tokenizer else None,
                method="Paired warm stdio, separate identical React tabs. Times in ms through JSON-RPC decode. "
                       "Each click and fill uses immediate settle and a compact interactive diff. "
                       "Response lengths are medians of the MCP text block.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True, help="Older server with its CLI and runtime")
    parser.add_argument("--server", type=Path, default=BIN / "mac-use-mcp-blood")
    parser.add_argument("--n", type=int, default=128)
    parser.add_argument("--tokens", action="store_true", help="Count o200k_base with tiktoken")
    parser.add_argument("--output", type=Path, default=BIN / "mcp-writes.json")
    args = parser.parse_args()
    if not __debug__ or args.n < 2 or args.n % 2:
        parser.error("Use an even sample count and enable assertions")
    tokenizer = None
    if args.tokens:
        import tiktoken
        tokenizer = tiktoken.get_encoding("o200k_base")
    report = exercise(args.baseline.resolve(strict=True), args.server.resolve(strict=True), args.n, tokenizer)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
