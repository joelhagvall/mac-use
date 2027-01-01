# Blood verification and benchmarks

From the repository root, put [Blood 0.0.28](../../SETUP.md#blood-mcp) on PATH. Build both servers with `WITH_BLOOD=1 ./build.sh`. Read only from Safari and Finder. Limit writes to disposable Chrome tabs, the AX fixture and private pasteboards.

## Check concurrent calls and recovery

```bash
(cd benchmarks/blood && blood pkg fetch --frozen && blood test --frozen --show-output)
CI=1 python3 benchmarks/blood/replay.py chrome
CI=1 python3 benchmarks/blood/group_safety.py --ci --jobs auto --rounds 32
```

The models check competing checkpoint callers, key ownership across two servers, cancellation, timeouts and workflow prerequisites. The replay test interrupts real commands. The group test checks ambiguous and duplicate targets, restart recovery, `tabFrom`, `stdinFrom` and the [MCP examples](../../MCP.md).

Each stress round sends two groups of 16 calls over one connection. Check both reply IDs, input order and bound values in full and compact replies. [CI](../../.github/workflows/ci.yml) runs with 2, 8, 16 and auto workers. Omit `--ci` for the local React fixture.

## Measure read performance

```bash
python3 benchmarks/blood/test_performance.py
python3 benchmarks/blood/performance.py --n 64
python3 benchmarks/blood/performance.py --history build/performance-history-v1.json
```

Use `--history` on AC power to calibrate or check a persistent baseline. Omit it for a report only. Add `--tokens` with `tiktoken` installed for `o200k_base` counts. See [measurements](../../BENCHMARKS.md#blood-mcp) and [runner setup](../../CONTRIBUTING.md#dedicated-performance-runner).

## Compare servers and workers

Use AC power and install the React fixture with `./tests/setup_bench_env.sh`. Keep reports in `build/`.

```bash
python3 benchmarks/blood/bench.py build/mac-use-mcp-blood --mcp-only --n 1000 --output build/blood-mcp.json
python3 benchmarks/blood/parallel_mcp.py --n 120 --output build/mcp-parallel.json
python3 benchmarks/blood/group_mcp.py --jobs auto --n 48 --output build/mcp-group.json
python3 benchmarks/blood/pipe_mcp.py --n 100 --output build/mcp-pipe.json
python3 benchmarks/blood/tab_lookups.py --baseline "$HOME/.local/bin/mac-use-mcp-blood"
```

- `bench.py --mcp-only` compares the C and Blood servers with their own catalogs.
- `parallel_mcp.py` pipelines requests on one connection per server. It checks IDs, markers and switch states. Pacing stays outside the timer.
- `group_mcp.py` compares serial, pipelined, Blood `parallel` and native Chrome calls. It uses Codex CLI with an ephemeral home, no model turns, a private pasteboard and dry-run notifications. Tab timestamps verify overlap.
- `pipe_mcp.py` compares warm snapshots with and without process reuse. Only generation and element numbers may differ.
- Run `tab_lookups.py` before installing. It checks tab IDs and clicks on four temporary tabs with the same Chrome CLI for both servers.

## Safari and native apps

Open a readable Safari page, enable JavaScript from Apple Events and grant Accessibility to the test app. Record only timings and counts. Use `--server "$HOME/.local/bin/mac-use-mcp-blood"` for the installed server.

```bash
python3 benchmarks/blood/replay.py
python3 benchmarks/blood/native_pipe.py --n 100 --output build/mcp-native-pipe.json
python3 benchmarks/blood/workers.py --n 48 --output build/mcp-workers.json
```

Compare Safari reads, AX fixture inspections, Finder lookups and groups. Each pair must agree. The worker test checks serial and grouped calls at 4 and 8 workers. The Safari URL must match the tab list on every read.

## Experimental drivers

Never install the lab. It pins paths and inputs to a trusted fixture. CDP uses the same JavaScript, runtime and tab. Both three-read drivers time the same CLIs including IPC and decoding.

```bash
(cd benchmarks/blood && blood lint --frozen && blood build lab.main --release --frozen -o ../../build/blood-lab)
python3 benchmarks/blood/bench.py build/blood-lab --n 500
```
