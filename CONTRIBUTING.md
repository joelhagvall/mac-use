# Contributing

Keep each change focused on one problem. Include a regression test for each fix. Remove private data and resume tokens from reports. Send vulnerabilities through [security advisories](SECURITY.md).

## Local checks

Use macOS on Apple Silicon, Xcode Command Line Tools, Google Chrome and Python 3. For both servers, put [Blood 0.0.28](SETUP.md#blood-mcp) on PATH and run the [Blood build](#blood-mcp) first. A native-only checkout can use `WITH_BLOOD=0 ./build.sh`.

```bash
python3 -W error::ResourceWarning -m unittest tests/test_setup_build.py
/usr/bin/python3 -W error::ResourceWarning -m unittest tests/test_setup_build.py
CI=1 python3 tests/test_all.py --ci
```

For changes to `src/chrome-ctl.c` or `src/mac-use-mcp.c`, also run the ASan and UBSan step in [CI](.github/workflows/ci.yml). Keep live Safari read-only. Use isolated headless Chrome for DOM mutations.

For a test install, set `BUILD_DIR`, `BIN_DIR` and `SHARE_DIR` to separate temporary directories. The compiler embeds `SHARE_DIR` in the binaries.

## Blood MCP

The [server tests](prototypes/blood-mcp/AGENTS.md) cover the protocol, cancellation and recovery. The [Blood models](benchmarks/blood/AGENTS.md) check competing checkpoint and workflow requests. Headless checks use a disposable Chrome profile and need no React installation.

```bash
WITH_BLOOD=1 ./build.sh
python3 -W error::ResourceWarning prototypes/blood-mcp/test_server.py
(cd benchmarks/blood && blood pkg fetch --frozen && blood test --frozen)
CI=1 python3 -W error::ResourceWarning benchmarks/blood/replay.py chrome
python3 benchmarks/blood/test_performance.py
CI=1 python3 benchmarks/blood/performance.py --n 64
for jobs in 2 8 16 auto; do
  CI=1 python3 -W error::ResourceWarning benchmarks/blood/group_safety.py --ci --jobs "$jobs" --rounds 32 || exit 1
done
CI=1 MAC_USE_MCP_BIN="$PWD/build/mac-use-mcp-blood" python3 tests/test_all.py --ci
```

The auto run also checks the [MCP guide](MCP.md) against the server. For 38,400 results, use 1,200 rounds at 16 workers. For local OCR, daemon recovery and resource checks, run `python3 tests/test_soak_reliability.py --cycles 5000`. It isolates the daemons and only reads live Safari tabs.

## Dedicated performance runner

Hosted CI checks response order, identical output and a minimum 15% reduction in response bytes on both grouped read fixtures. It reports timings. The [dedicated workflow](.github/workflows/performance.yml) also checks latency against previous runs.

1. Reserve a persistent Apple Silicon Mac on AC power for trusted `main` builds. Install the dependencies above.
2. Give the runner the `mac-use-perf` label. Set the repository variable `MAC_USE_PERF_ENABLED=true` when the runner is ready.
3. Run the workflow manually on `main` or push to `main`. The first run measures five independent Chrome sessions and checks a sixth. Each session alternates fixed and auto workers for 128 timed requests per mode and case after warmup.

The baseline is the median of the last 5 to 15 accepted runs. Add the largest allowance in each row to get the upper limit.

| Metric | Baseline share | Minimum | Variation |
| --- | ---: | ---: | --- |
| Median | 25% | 0.08 ms | 5 median absolute deviations |
| p95 | 40% | 0.25 ms | 5 median absolute deviations |

Only passing runs update `~/Library/Application Support/mac-use/ci/performance-v1.json`. Archive the old history before changing hardware, macOS or Chrome major version, suite version or sample count.

See [AGENTS.md](AGENTS.md) for the full local checks and delivery rules.
