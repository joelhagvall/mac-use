# Benchmarks

[Blood MCP](#blood-mcp) measures grouped calls through a local stdio client. The [browser tests](#head-to-head-benchmarks-100-runs-12-runners-95-ci) measure individual operations. For agent task completion and cost, see [mac-agent-bench](benchmarks/mac_agent_bench/README.md).

## Blood MCP

The [mac-use 0.1.23 run](benchmarks/results/blood_mcp_0.1.23_ac.json) used an Apple M4 Pro on AC power, macOS 27 and Chrome 159. Each mode ran 10 warmups and 128 timed requests. The client alternated `--jobs 8` and `--jobs auto` on the same local tabs. Times include the stdio round trip and JSON decoding.

| Request | Median, 8 workers | p95, 8 workers | Median, auto | p95, auto |
| --- | ---: | ---: | ---: | ---: |
| Resolve four tab IDs | 0.228 ms | 0.277 ms | 0.225 ms | 0.260 ms |
| Workflow, four reads | 0.993 ms | 1.078 ms | 0.977 ms | 1.105 ms |
| Workflow, four reads, compact | 0.977 ms | 1.094 ms | 0.971 ms | 1.056 ms |
| Parallel, 16 reads | 2.447 ms | 2.801 ms | 2.317 ms | 2.591 ms |
| Parallel, 16 reads, compact | 2.401 ms | 2.685 ms | 2.288 ms | 2.576 ms |

The workflow resolves four IDs and passes them to four reads with `tabFrom`. The parallel group starts with 16 known IDs. Each read requests metadata and up to 80 characters. The client checks every URL and compares the ordered CLI outputs across modes.

| Response text | Full bytes | Compact bytes | Full tokens | Compact tokens |
| --- | ---: | ---: | ---: | ---: |
| Workflow, four reads | 1,769 | 1,251 | 636 | 492 |
| Parallel, 16 reads | 5,723 | 4,286 | 1,996 | 1,588 |

These counts use `o200k_base` on the MCP text block. [Compact replies](MCP.md#run-independent-calls) preserve the CLI output and drop per-call metadata on complete success.

To reproduce the run, install [Blood](SETUP.md#blood-mcp), Google Chrome and the Python package `tiktoken`. Omit `--tokens` to skip token counting.

```bash
WITH_BLOOD=1 ./build.sh
python3 benchmarks/blood/performance.py --n 128 --tokens --output build/blood-mcp-readings.json
```

See [Blood tests](benchmarks/blood/AGENTS.md) for C server comparisons, worker stress and restart recovery. The [dedicated Mac runner](CONTRIBUTING.md#dedicated-performance-runner) checks latency against its own history.

## Head-to-head benchmarks (100 runs, 12 runners, 95% CI)

An Apple M4 Pro on AC power ran each test 100 times against a local React 19.3.1 order app and the live Wikipedia article on WebAssembly (665 KB of HTML). All runs passed. Each cell gives the warm median (`p50`) and estimated output tokens (`ceil(utf8_bytes / 4)`).

The table compares two `chrome-ctl` modes with two raw CDP clients, `browser-ai` (`ef5e27fb`), Kitsuvo 0.2.40, Puppeteer 26.3.0, Playwright 1.66.1, PinchTab 0.15.2, FGP Browser 0.1.0, `agent-browser` 0.45.1 and Chrome DevTools MCP 1.17.0.

The benchmark estimated 152 tokens for `chrome-ctl --help`, 9,998 for Chrome DevTools MCP's 38 tools and 25,537 for Kitsuvo's 42 tools. The [C server measurements](benchmarks/mac_agent_bench/README.md) cover six tools in versions 0.1.14 and 0.1.15.

| Tool | `T1` List 5 tabs | `T2` React 19 snap | `T3` Wiki full* | `T4` Form + 40 ms stream† | `T5` Toggle + snap† | `T6` 4 tabs parallel |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **`chrome-ctl pipe`** (C) | 0.20 ms / 81 tok | **0.44 ms / 479 tok** | **9.27 ms** / 18,256 tok | **63.56 ms / 176 tok** (1) | **0.56 ms / 40 tok** (1) | 0.88 ms / 1,938 tok (1) |
| **`chrome-ctl` CLI** (C) | 2.51 ms / 81 tok | 3.38 ms / 479 tok | 12.95 ms / 18,030 tok | 65.75 ms / **176 tok** (1) | 3.92 ms / **40 tok** (1) | 4.20 ms / 1,937 tok (1) |
| Raw CDP (`same JS`‡) | - | 0.49 ms / 489 tok | 10.20 ms / 18,256 tok | - | - | **0.68 ms / 1,937 tok** (1) |
| Raw CDP (`AXTree`) | 0.26 ms / **78 tok** | 5.35 ms / 50,107 tok | 128.30 ms / 1,024,234 tok | - | 5.71 ms / 50,136 tok (2) | 11.69 ms / 200,409 tok (1) |
| `browser-ai` (Go) | **0.14 ms** / 107 tok | 1.90 ms / 4,134 tok | 14.57 ms / 12,733 tok* | - | 33.21 ms / 4,135 tok (2) | 3.68 ms / 16,539 tok (1) |
| Kitsuvo (`0.2.40`, WebKit) | 0.28 ms / 198 tok | 1.67 ms / 1,913 tok | 16.50 ms / 58,467 tok | 73.18 ms / 1,226 tok (1) | 2.94 ms / 871 tok (1) | 12.39 ms / 7,700 tok (4) |
| Puppeteer (`26.3.0`) | 0.42 ms / **78 tok** | 3.96 ms / 2,668 tok | 91.85 ms / 118,814 tok | 164.39 ms / 2,692 tok (1) | 16.72 ms / 2,671 tok (1) | 7.42 ms / 10,667 tok (1) |
| Playwright (`1.66.1`) | 0.63 ms / **78 tok** | 3.36 ms / 1,663 tok | 35.66 ms / 38,638 tok | 200.23 ms / 1,692 tok (1) | 33.32 ms / 1,665 tok (1) | 4.81 ms / 6,656 tok (1) |
| PinchTab (`0.15.2`, Go) | 0.23 ms / 266 tok | 7.92 ms / 905 tok | 119.86 ms / **6,702 tok** | - | 104.81 ms / 186 tok (2) | 12.51 ms / 3,622 tok (4) |
| FGP Browser (`0.1.0`, Rust) | - | 11.28 ms / 2,847 tok | 119.68 ms / 120,407 tok | - | 50.04 ms / 2,862 tok (2) | - |
| `agent-browser` (`0.45.1`) | 4.67 ms / 88 tok | 10.97 ms / 1,421 tok | 112.45 ms / 15,281 tok | 519.31 ms / 541 tok (1) | 66.20 ms / 193 tok (1) | 76.18 ms / 6,162 tok (1) |
| Chrome DevTools MCP (`1.17.0`) | 0.39 ms / 87 tok | 4.75 ms / 1,099 tok | 105.08 ms / 61,953 tok | 688.56 ms / 1,153 tok (3) | 248.31 ms / 1,110 tok (1) | 8.94 ms / 4,591 tok (4) |

Parentheses give the number of tool calls per workflow.

### What the browser tests measure

- Using `src/safari-runtime.js` in the Node CDP client (‡) reduced the React snapshot from 5.35 ms and 50,107 tokens for the accessibility tree to 0.49 ms and 489 tokens. This separates the extractor's cost from the transport.
- On Wikipedia (\*), `chrome-ctl`, `agent-browser` and PinchTab return interactive elements. The other full-page tools include static text. The `browser-ai` result covers only the viewport.
- Chrome CLI clicks (†) and fills dispatch synthetic DOM events. Puppeteer uses CDP input. On T4, every tool waits for `submitted:ORD-`. On T5, `--settle immediate` combines the click, microtask flush and diff in one CDP round trip.

### Additional cases

- On the T0 `eval("1")` round trip, `chrome-ctl pipe` and `browser-ai` both took 0.19 ms at the median. Their p99 values were 0.22 and 0.37 ms.
- Limiting Wikipedia to 150 references (T3b) took 1.93 ms in pipe mode, 2.00 ms with the same JavaScript over raw CDP and 5.69 ms in the CLI.
- With adaptive settling and a 20 ms quiet window, the form (T4b) took 83.93 ms and the toggle (T5c) took 27.73 ms.
- The synchronous toggle (T5b) took 0.56 ms and 40 tokens in one pipe call. Raw CDP used two calls, 0.85 ms and 66 tokens.

## 1,000-repetition tail-latency stability (`p50` / `p95` / `p99` / `p99.9`)

All 27 cases passed 1,000 warm runs each on AC power. The React snapshot took 0.87 ms at p99. For the synchronous toggle, `chrome-ctl pipe` took 0.68 ms at the median and 1.32 ms at p99. Kitsuvo took 2.77 ms and 5.18 ms respectively.

<details>
<summary>Show full 1,000-run table (27 cells, <code>python3 tests/bench_tail_1000.py --runs 1000</code>)</summary>

Format: `p50 / p95 / p99 / p99.9 ms`.

| Task | `chrome-ctl pipe` (C) | Raw CDP (`same JS` / `AX`) | `browser-ai` (Go) | Kitsuvo (`0.2.40`) | Playwright (`1.66.1`) | Puppeteer (`26.3.0`) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `T0` `eval("1")` | **0.14** / **0.19** / 0.25 / 0.39 | 0.20 / 0.40 / 0.72 / 1.22 | **0.14** / 0.20 / **0.23** / **0.26** | 0.35 / 0.58 / 0.72 / 1.20 | - | - |
| `T1` List 5 tabs | 0.13 / 0.21 / 0.26 / **0.32** | 0.30 / 1.25 / 2.56 / 4.35 | **0.09** / **0.16** / **0.18** / 0.34 | 0.16 / 0.22 / 0.28 / **0.32** | 0.56 / 0.86 / 1.34 / 2.81 | 0.30 / 0.48 / 0.66 / 0.78 |
| `T2` React 19 snap | **0.46** / **0.66** / 0.87 / 4.03 | 0.50 / 0.74 / **0.85** / **1.69** | 1.33 / 1.58 / 1.86 / 2.08 | 0.97 / 1.45 / 2.52 / 4.14 | 3.67 / 5.15 / 6.32 / 7.83 | 4.42 / 5.11 / 6.31 / 10.33 |
| `T3b` Wiki 150-ref | **2.16** / **2.55** / 3.57 / **4.42** | 2.31 / 2.78 / **3.36** / 6.10 | - | - | - | - |
| `T5b` Sync click+diff | **0.68** / **1.03** / **1.32** / **1.78** | 0.95 / 1.48 / 2.55 / 4.60 | - | 2.77 / 3.87 / 5.18 / 7.02 | - | - |
| `T6` 4 tabs parallel | 0.89 / **1.23** / **1.57** / 3.05 | **0.72** / 1.26 / 2.26 / 3.83 | 2.18 / 2.37 / 2.50 / **2.74** | 10.87 / 15.04 / 16.84 / 19.56 | 4.03 / 5.14 / 6.29 / 12.53 | 8.48 / 9.97 / 11.98 / 15.22 |

</details>

## Additional 3-site holdout (50 runs, 10 runners)

All ten runners passed 50 runs on each of three additional sites. The sites cover nested Shadow DOM with a dialog, live Hacker News and the Python `json` documentation. The respective `chrome-ctl pipe` medians were `1.05 ms`, `1.72 ms`, `1.98 ms` in that order. On the Python site the 95% confidence interval overlaps with raw CDP using the same JavaScript.

<details>
<summary>Show 3-site holdout table (10 runners, 95% CI, <code>python3 tests/bench_holdout.py --runs 50</code>)</summary>

| Tool | `H1` Shadow DOM SPA (p50 [95% CI], p99) | `H2` Live Hacker News (p50 [95% CI], p99) | `H3` Live Python docs (p50 [95% CI], p99) |
| --- | ---: | ---: | ---: |
| **`chrome-ctl pipe`** (C) | **1.05 ms** `[1.03,1.09]` p99 1.64 / **1,547 tok** | **1.72 ms** `[1.70,1.76]` p99 2.40 / **2,947 tok** | **1.98 ms** `[1.92,2.06]` p99 2.87 / **2,667 tok** |
| **`chrome-ctl` CLI** (C) | 4.16 ms `[3.99,4.32]` p99 4.72 / 1,588 tok | 5.58 ms `[5.50,5.86]` p99 6.40 / 2,997 tok | 5.15 ms `[5.09,5.25]` p99 5.96 / 2,707 tok |
| Raw CDP (`same JS`) | 1.13 ms `[1.09,1.18]` p99 1.60 / 1,588 tok | 1.84 ms `[1.79,1.90]` p99 2.44 / 2,997 tok | 2.01 ms `[1.98,2.04]` p99 3.30 / 2,708 tok |
| Kitsuvo (`0.2.40`, WebKit) | 2.88 ms `[2.68,3.19]` p99 4.90 / 6,825 tok | 2.82 ms `[2.71,2.97]` p99 4.76 / 7,019 tok | 5.28 ms `[5.21,5.48]` p99 7.13 / 14,771 tok |
| `browser-ai` (Go)* | 3.47 ms `[3.36,3.65]` p99 5.87 / 5,243 tok | 5.87 ms `[5.72,5.97]` p99 6.77 / 17,188 tok | 7.63 ms `[7.54,7.79]` p99 12.41 / 8,830 tok |
| Playwright (`1.66.1`) | 9.45 ms `[9.35,9.62]` p99 11.57 / 6,649 tok | 11.75 ms `[11.60,11.90]` p99 14.31 / 9,147 tok | 18.42 ms `[17.97,18.62]` p99 22.65 / 15,173 tok |
| Puppeteer (`26.3.0`) | 12.64 ms `[12.52,12.86]` p99 15.10 / 10,705 tok | 13.14 ms `[12.97,13.30]` p99 15.73 / 15,977 tok | 41.50 ms `[41.22,43.01]` p99 46.17 / 49,170 tok |
| Chrome DevTools MCP | 14.85 ms `[14.68,15.35]` p99 18.55 / 4,060 tok | 17.14 ms `[15.91,18.46]` p99 42.74 / 6,162 tok | 49.86 ms `[49.27,50.68]` p99 66.33 / 20,304 tok |
| Raw CDP (`AXTree`) | 16.94 ms `[16.73,17.12]` p99 24.76 / 151,965 tok | 18.62 ms `[18.54,18.77]` p99 21.03 / 143,668 tok | 61.31 ms `[60.14,61.84]` p99 71.83 / 472,268 tok |
| `agent-browser` (`0.45.1`) | 20.99 ms `[20.88,21.23]` p99 22.89 / 4,838 tok | 25.58 ms `[25.48,25.83]` p99 27.43 / 4,311 tok | 53.75 ms `[52.92,56.59]` p99 101.67 / 2,922 tok |

\*`browser-ai` reads only the visible light DOM, skipping nested Shadow DOM in `H1` and below-the-fold footers in `H2`/`H3`. Every other runner checks full-page and Shadow DOM markers.

</details>

## Where competitors win

These comparisons use the [100-run](benchmarks/results/competitors_100_ac.json), [1,000-run](benchmarks/results/tail_1000_ac.json) and [holdout](benchmarks/results/holdout_50_ac.json) data. Each latency pair gives the other runner first and `chrome-ctl pipe` second.

### Warm latency with browser-ai

- `T0` `eval("1")` p99/p99.9 (`0.23/0.26` vs `0.25/0.39 ms` at 1,000 runs). Both medians were 0.14 ms.
- `T1` list 5 tabs (`0.09/0.16/0.18` vs `0.13/0.21/0.26 ms` p50/p95/p99 at 1,000 runs, `0.14/0.19/0.23` vs `0.20/0.23/0.31 ms` p50/p95/p99 at 100 runs).
- At p99.9 over 1,000 runs, `T2` (`2.08` vs `4.03 ms`) and `T6` (`2.74` vs `3.05 ms`).

### Warm latency with raw CDP

The Node client used the same JavaScript. For four tabs, `chrome-ctl` also checked `/json/list` for current tab order.

- `T6` 4 parallel tabs (`0.72` vs `0.89 ms` p50 at 1,000 runs, `0.68/1.01/1.45` vs `0.88/1.06/1.78 ms` p50/p95/p99 at 100 runs).
- `T2` p99/p99.9 (`0.85/1.69` vs `0.87/4.03 ms` at 1,000 runs).
- `T3b` p99 (`2.34` vs `2.39 ms` at 100 runs, `3.36` vs `3.57 ms` at 1,000 runs).
- `H1` p95/p99 (`1.38/1.60` vs `1.44/1.64 ms`) and `H3` p95 (`2.21` vs `2.61 ms`).

### Output tokens

- On `T1` list 5 tabs, `chrome-ctl pipe` emits `81` tokens. Raw CDP / Puppeteer / Playwright (`78`) use fewer. The count varies for `browser-ai` (`78` at 1,000 runs / `107` at 100 runs). Larger responses came from Chrome DevTools MCP (`87`), `agent-browser` (`88`), Kitsuvo (`198`) and PinchTab (`266`).
- On `T3` full Wikipedia, `chrome-ctl pipe` emits `18,256` interactive tokens. Smaller responses came from PinchTab (`6,702`), `agent-browser` (`15,281`) and viewport-only `browser-ai` (`12,733`).
- On `T6`, Raw CDP `same JS` emits `1,937` vs `1,938` (100 runs) and `1,977` vs `1,978` (1,000 runs). The extra token comes from the `parallel` wrapper.

### Cold calls

Opening the socket pool cost 9.09 to 9.62 ms on the three holdout sites. These tools had faster first calls in at least one case.

- PinchTab (`T1` at 100 runs) and `browser-ai` (`T1` and `T6` at 1,000 runs, `H1`).
- Raw CDP with the same JavaScript (`T3b`, `T5b` and `T6` at 1,000 runs, all holdouts).
- Puppeteer (`T6` at 1,000 runs) and the one-shot `chrome-ctl` CLI (all holdouts).
- Kitsuvo (`T1` at 1,000 runs, `H1` `5.55` vs `9.09 ms`, `H2` `4.15` vs `9.41 ms`, `H3` `6.54` vs `9.62 ms`).

## Compare agents using Blood and Playwright MCP

The [runner](benchmarks/blind_nl_100/run_blind_benchmark.py) can give the same OpenCode model each of the 100 tasks twice. It alternates which tool it queues first. Use a Mac test account with Chrome, OpenCode, Playwright MCP and an active model plan. This command makes model calls and can incur charges.

```bash
WITH_BLOOD=1 ./build.sh
python3 benchmarks/blind_nl_100/run_blind_benchmark.py --mcp paired \
  --playwright-mcp "$(command -v playwright-mcp)" --workers 4 --timeout 100 \
  --out build/paired-agents.json
```

The two arms use Blood with `--jobs auto` or Playwright MCP connected to headless Chrome. Both use the same file and desktop tools for native steps. The ten native-only tasks are controls. Compare the other 90 tasks in `browser_pairs`. Pass counts include failures. Timings there cover only tasks both arms passed. They include model turns, tool startup and verification.

The runner checks completed tool calls and fixture state. It disables shell access in the model configuration. Each worker has its own server and Chrome profile, with tab and fixture resets between tasks. The tools still run as the local user. Keep raw reports private.

### Test unfamiliar tasks

Use the [Swedish travel and warehouse cases](benchmarks/blind_nl_100/transfer/tasks_sv.json) to test two additional local pages. Each case must produce exactly one matching action. A wrong selection, duplicate save, purchase or shipment fails the check.

```bash
python3 -W error::ResourceWarning benchmarks/blind_nl_100/test_mcp_driver.py
python3 benchmarks/blind_nl_100/run_blind_benchmark.py --mcp blood --workers 4 --timeout 100 \
  --tasks benchmarks/blind_nl_100/transfer/tasks_sv.json --out build/transfer-results.json
python3 benchmarks/blind_nl_100/mcp_driver.py --tasks benchmarks/blind_nl_100/transfer/tasks_sv.json \
  --report build/transfer-results.json
```

For new goals on the original pages, run `python3 benchmarks/blind_nl_100/author_tasks.py --holdout --out build/new-tasks.json` with a fresh filename. This uses a separate model with tools disabled. The generator rejects repeated prompts and identical sets of goal checks from the original suite. It cannot detect all semantic overlap. Review the local URLs, sandbox paths, arithmetic and expected outcomes before execution. Use the same runner command with the reviewed task file and a new result path.

Freeze the reviewed file before testing. Compare its SHA-256 digest with `tasks_sha256` in the report. Record first attempts separately from retries. Report new pages separately from new goals on familiar pages. Both authoring and execution use the configured model plan.

### External tasks and public sites

The [external runner](benchmarks/external/run.py) tests 32 [MiniWoB++](https://github.com/Farama-Foundation/MiniWoB-plusplus/tree/9817e4c9618092f2db8962e13690ed718d3f4db8) environments, 24 [WebGames](https://github.com/convergence-ai/webgames/tree/309866f64642b864414ca2c7ff956e59e01d3317) challenges and 24 [public pages](benchmarks/external/live.py) through Blood MCP (`--arm blood`) or Playwright MCP (`--arm playwright`) under matching policy gates. Report these samples separately. They do not measure either full benchmark. Each task gets a new headless Chrome profile and the configured OpenCode Go model (`opencode-go/gpt-6-luna`). The runner stops the model after 90 seconds. MiniWoB++ keeps its own 10, 15, 20 or 30 second episode timer. Time includes the model and tools after page setup.

On 2 January 2027, mac-use (Blood MCP `--jobs auto`) and Playwright MCP ran the same 80 tasks (identical MiniWoB++ seeds and native timers, same 24 WebGames, same 24 public read-only pages):

| Sample | Blood 0.1.26 | Blood 0.1.28 | Blood 0.1.30 | Blood 0.1.31 | Playwright MCP (0.1.27 baseline) |
| --- | ---: | ---: | ---: | ---: | ---: |
| MiniWoB++ (32, native timers, matched seeds) | 24/32 (med 6.56 s, p95 24.38 s) | 30/32 (med 5.83 s, p95 16.33 s) | **31/32** (med **4.35 s**, p95 **10.14 s**, 85 calls) | 30/32 (med 4.36 s, p95 13.81 s, 86 calls) | 26/32 (med 6.26 s, p95 17.94 s) |
| WebGames (24, upstream answer / strict URL) | 18/24 (17/24; med 18.86 s, p95 90.01 s) | **23/24** (23/24; med 11.00 s, p95 46.88 s) | 21/24 (21/24; med 9.72 s, p95 **25.34 s**, 134 calls) | 22/24 (22/24; med **8.70 s**, p95 90.01 s, 136 calls) | 22/24 (21/24; med 14.13 s, p95 90.01 s) |
| Public sites (24, read-only) | 21/24 (med 2.51 s, p95 3.81 s) | 22/24 (med 2.48 s, p95 3.12 s, 24 calls) | **24/24** (med 3.21 s, p95 4.46 s, 24 calls) | **24/24** (med **2.37 s**, p95 **3.36 s**, 24 calls) | 22/24 (med 2.83 s, p95 3.84 s, 33 calls) |
| **Total (80, upstream answer / strict URL)** | 63/80 (62/80) | 75/80 (75/80) | **76/80** (**76/80**) | **76/80** (**76/80**) | 70/80 (69/80) |

In 0.1.30 and 0.1.31, `--count` and `batch` `count` increased to `1..200` (with Safari parity and partial-delivery `indeterminate` protection), `click-xy` and `drag-xy` added adaptive-settle `--snapshot --compact [--diff]`, `snapshot` and `click` gained Tailwind `.cursor-pointer` / bounded CSS leaf detection and safe tab-wrapper deduplication, `read` redacted nested sensitive children inside `h1`, and `screenshot` reported `clip.scale`, effective `dpr` and `smallContent.imgSelector` with 4x zoom on tiny `<img>` elements (`number-checkboxes` passed 6/6 consecutive runs in 8.78 to 13.81 s). Across verified 0.1.28 to 0.1.31 runs, Blood passed **80/80 unique tasks** (32/32 MiniWoB++, 24/24 WebGames, 24/24 public sites), with 76/80 in a single unbroken sweep on both 0.1.30 and 0.1.31. Raw external JSON reports are kept local under `build/external/` (not committed to `benchmarks/results/`). Playwright was measured against 0.1.27 (Blood 0.1.27 scored 70/80, 69/80 strict; matched median 4.69 s vs 5.70 s, -17.8%) and was not re-run after the 0.1.29 to 0.1.31 prompt updates (the public heading instruction was updated symmetrically for both arms, while Blood's local prompt also added batch, slider and zoom guidance).

Use the pinned sources with a local Blood build, pnpm and an authenticated OpenCode installation. The public run sends visible page content to the configured model. It permits only reads, snapshots and screenshots.

```bash
mkdir -p build/external
git clone https://github.com/Farama-Foundation/MiniWoB-plusplus.git build/external/miniwob
git -C build/external/miniwob checkout --detach 9817e4c9618092f2db8962e13690ed718d3f4db8
git clone https://github.com/convergence-ai/webgames.git build/external/webgames
git -C build/external/webgames checkout --detach 309866f64642b864414ca2c7ff956e59e01d3317
(cd build/external/webgames/webgames && pnpm install --frozen-lockfile --ignore-scripts && pnpm exec vite build)
python3 -W error::ResourceWarning benchmarks/external/test_external.py
python3 benchmarks/external/run.py miniwob build/external/mini-results.json --arm blood
python3 benchmarks/external/run.py miniwob build/external/mini-pw.json --arm playwright --match-seeds build/external/mini-results.json
python3 benchmarks/external/run.py webgames build/external/game-results.json --arm blood
python3 benchmarks/external/run.py webgames build/external/game-pw.json --arm playwright
python3 benchmarks/external/run.py live build/external/public-results.json --arm blood
python3 benchmarks/external/run.py live build/external/public-pw.json --arm playwright
python3 benchmarks/external/run.py miniwob build/external/mini-results.json --verify
```

For a separate MiniWoB++ run with identical seeds, use a fresh output file and `--match-seeds ORIGINAL.json`. Check the recorded episode limits before comparing scores.

MiniWoB++ uses test mode and requires a single finished episode with raw reward 1. WebGames checks the upstream answer match and separately requires the success text on the original page. Public tasks compare two strings in order against the loaded page, with a second check against PyPI metadata for package versions. The runner keeps hashes of public answers and omits challenge codes. Use `--verify` on any report to check coverage and rescore saved evidence offline. If the harness loses MiniWoB++ measurements, pass `--repair ORIGINAL.json` with a fresh output name. It preserves scored failures, records invalid attempts and uses new seeds only for missing measurements.

## Autonomous natural-language benchmark (100 tasks, 5 models)

A separate `opencode-go/claude-haiku-5-5` session wrote [100 tasks](benchmarks/blind_nl_100/tasks_100.json) without the repository in its working directory or prompt. The ten categories cover WebGL, Canvas, native apps, CRM, shopping, dynamic popups, spreadsheets and Kanban, embedded editors, cross-app work and destructive controls.

Executors received public CLI documentation and the v0.1.8 binaries. They started in empty directories without the task file or verifier token. They still had local user access to the filesystem. See the [100-task run](benchmarks/results/blind_nl_100_gpt6_luna.json) and [20-task samples](benchmarks/results/blind_nl_multimodel_20.json).

| Model (harness) | Task slice | Passed | Shared 18 tasks | Median / task | Est. / reported cost† | Human interventions |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| `opencode-go/gpt-6-luna` (`opencode`) | Full 100 unseen tasks | **94 / 100 (94.0%)** | 18 / 18 (100.0%) | 40.4 s | $4.89 ($3.13 excl. cache write) | 0 |
| `opencode-go/claude-haiku-5-5` (`opencode`) | Stratified 20 (2/cat) | **20 / 20 (100.0%)** | 18 / 18 (100.0%) | 21.5 s | $2.17 ($1.36 excl. cache write) | 0 |
| `gpt-6.3-astra` (`codex`) | Stratified 20 (2/cat) | **20 / 20 (100.0%)** | 18 / 18 (100.0%) | 31.2 s | $9.36 | 0 |
| `claude-opus-5-6` (`claude`) | Background 20 (2/cat)* | **20 / 20 (100.0%)** | 18 / 18 (100.0%) | 29.6 s | $7.69 | 0 |
| `claude-sonnet-5-6` (`claude`) | Background 20 (2/cat)* | **20 / 20 (100.0%)** | 18 / 18 (100.0%) | 33.9 s | $8.14 | 0 |

The full run recorded no destructive clicks in 46 guard tasks and no exposed vault secrets in 13 redaction tasks. A separate Gemini run reached a quota limit after four tasks and passed three.

\* Opus and Sonnet used background Finder tag tasks in place of two Calculator tasks. All models shared the other 18 tasks.

† Claude Code reports billed cost including cache writes. The [runner](benchmarks/blind_nl_100/run_blind_benchmark.py) estimates flat-plan costs from input and output tokens. Rates per million were $0.40 and $1.60 for Luna and an assumed $1 and $5 for Haiku. Cache writes cost 1.25 times the input rate. The Haiku estimate is uncertain. Claude Code reported a much lower per-token cost in the separate A/B test.

### Six failures in the 100-task run

- The agent stopped after an invalid JSON error during an iframe fill (`NL063`).
- The fixture generated three of four required overlays (`NL045`, `NL050`).
- The verifier rejected spacing, a thousands separator and a rendered color (`NL010`, `NL088`, `NL013`).

Two CRM passes (`NL027`, `NL030`) used the API directly because the UI lacked the transition. [Scripted integration tests](tests/bench_blind_100.py) measure browser and Accessibility behavior separately.

## Real-world external and native macOS A/B ablation (50 tasks, same model, n=1)

Claude Haiku 5.5 ran each of [50 tasks](benchmarks/realworld_ab_50/tasks_50.py) once per setup. Each task used a fresh Chrome profile and an isolated Claude Code session. Timing includes app and browser setup and ends before verification.

- [mac-use](benchmarks/results/realworld_ab_50_mac_use.json) provided `chrome-ctl`, `mac-ax-ctl`, `mac-files-ctl` and `clip-ctl`.
- The [baseline](benchmarks/results/realworld_ab_50_baseline.json) used Playwright over the same CDP port and standard macOS tools. The harness detected zero mac-use calls.

[Comparison data](benchmarks/results/realworld_ab_50_comparison.json) includes the totals and five categories of ten tasks each.

| Metric (50 real-world tasks, `claude-haiku-5-5`, single run `n=1`) | With `mac-use` | Without `mac-use` (Playwright + `osascript`) | Delta |
| --- | ---: | ---: | ---: |
| Passed (raw recorded)* | 47 / 50 (94.0%) | **48 / 50 (96.0%)** | -2.0 pp |
| Total wall time (4 web workers + seq native) | **365.5 s** | 1,170.8 s | **3.20x faster (-68.8%)** |
| Median task time (`p50`, incl. setup, excl. verification) | **11.02 s** | 20.20 s | **1.83x faster (-45.5%)** |
| Tail task time (`p95`, `ceil(0.95*n)-1`, incl. setup, excl. verification) | **22.14 s** | 118.61 s | **5.36x lower (-81.3%)** |
| Total agent turns | **300** | 372 | **-19.4%** |
| Output tokens | **74,063** | 173,931 | **-57.4%** |
| Cache-read tokens | **7.08M** | 10.16M | **-30.3%** |
| Exact provider-billed cost (`total_cost_usd`) | **$0.2348** | $0.3187 | **-26.3%** |
| Native/cross-app tasks invoking AX/CLI tools (`mac-ax-ctl` vs `osascript`/`swift`/`xattr`) / focus steals (250 ms poll) | **19 / 0** | **19 / 0** | Background-safe |

### Results by category

| Category | `mac-use` pass / median / cost | Baseline pass / median / cost | Speedup / cost delta |
| --- | ---: | ---: | ---: |
| `external_dev_platforms` | 9/10 / **8.79 s** / $0.0409 | **10/10** / 10.50 s / **$0.0365** | **1.19x** / +12.2% cost |
| `external_interactive_spas` | 10/10 / **19.29 s** / $0.0602 | 10/10 / 21.41 s / **$0.0599** | **1.11x** / +0.5% cost |
| `external_multitab_synth` | 9/10 / **9.89 s** / $0.0451 | **10/10** / 15.74 s / **$0.0410** | **1.59x** / +9.9% cost |
| `native_macos_ax` | 9/10 / **10.34 s** / **$0.0382** | 9/10 / 30.04 s / $0.0848 | **2.90x** / **-55.0% cost** |
| `realworld_cross_app` | **10/10** / **14.16 s** / **$0.0505** | 9/10 / 19.56 s / $0.0964 | **1.38x** / **-47.6% cost** |

The baseline passed one more task and cost less in all three web categories. mac-use reduced median time and cost most on native apps. With one run per setup, results can vary. In an earlier run that included verification time, Playwright finished interactive web tasks faster.

\* Both setups failed `RW033` because the verifier misread a nonbreaking space in a number. PyPI challenges stopped mac-use on `RW025` and the baseline on `RW046`. The baseline passed `RW025` through the public JSON API. In `RW007`, mac-use reported SQLite's initial release instead of the requested release. The table keeps the original scores.

## 10,000-workflow reliability

Six headless Chrome workers on an Apple M4 Pro completed **10,000 of 10,000 workflows** in 230.37 s (43.4 workflows/s). Each `chrome-ctl pipe` worker used 3.50 to 3.62 MB RSS after 1,630 to 1,836 workflows. This run predates the AC measurements.

<details>
<summary>Show 10,000-workflow breakdown (8 categories, <code>python3 tests/bench_10k_realworld.py --workflows 10000 --workers 6</code>)</summary>

Each worker loads the four live public sites once into warm tabs and runs repeated snapshot/read/interaction cycles.

| Category | Workflows | OK% | p50 | p95 | p99 | max | p50 tokens |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Live React TodoMVC (`demo.playwright.dev`, `todomvc.com`) | 1,000 | 100.00% | 55.59 ms | 84.97 ms | 106.39 ms | 152.66 ms | 108 |
| Live public sites (`react.dev`, `httpbin`, Wikipedia, HN) | 200 | 100.00% | 2.07 ms | 28.06 ms | 29.01 ms | 108.40 ms | 379 |
| React 19 conditional form + chunked stream | 2,000 | 100.00% | 66.78 ms | 75.02 ms | 76.35 ms | 80.16 ms | 196 |
| React 19 under CDP Fast 3G (120 ms RTT, 1.5 Mbps) | 1,800 | 100.00% | 173.86 ms | 184.28 ms | 186.22 ms | 195.71 ms | 178 |
| React 19 3-step wizard + validation recovery (every 5th run) | 1,600 | 100.00% | 116.89 ms | 164.92 ms | 170.23 ms | 173.41 ms | 266 |
| React 19 debounced search + `createPortal` modal | 1,400 | 100.00% | 155.94 ms | 162.00 ms | 164.19 ms | 168.11 ms | 650 |
| React 19 active 45 ms background polling loop | 1,000 | 100.00% | 29.72 ms | 402.83 ms | 407.89 ms | 416.72 ms | 40 |
| React 19 4-tab `parallel` form + submit + diff | 1,000 | 100.00% | 73.21 ms | 79.79 ms | 83.09 ms | 94.97 ms | 2,163 |
| **Overall** | **10,000** | **100.00%** | **111.30 ms** | **185.95 ms** | **399.84 ms** | **416.72 ms** | **196** |

</details>

## Safari and native macOS speeds

These Apple M4 Pro measurements used Safari at 120 Hz and predate the AC tests.

| Task | `mac-use` | `osascript` |
| --- | ---: | ---: |
| List open Safari tabs | 8 ms (120 Hz frame floor) | ~160 ms |
| Read or snapshot active Safari tab | 8 ms (`--compact` -56% tokens, `--diff` -98%) | >180 ms |
| 6-20 Safari steps in one `batch` | 8 ms | ~2,300 ms |
| Read or snapshot 20 Safari tabs in parallel | 21-26 ms | N/A |
| Inspect native macOS app (`mac-ax-ctl` CLI / `pipe`) | 5.1-5.8 ms / 1.7-3.5 ms (`--compact` -86% tokens) | N/A |
| Clipboard (`clip-ctl`), Finder tags (`mac-files-ctl`) | 5-10 ms | 36-242 ms |
| Notifications (`mac-notify` `--dry-run` / live `osascript`) | ~6 ms / ~32 ms | ~36-150 ms |

## Reproduce the browser benchmarks

Requires macOS with Xcode Command Line Tools, Python 3, Node.js 22.12+, and Google Chrome (`--all` and `--kitsuvo` download Apple Silicon ARM64 binaries).

```bash
./build.sh
./tests/setup_bench_env.sh              # Playwright, Puppeteer, agent-browser, Chrome DevTools MCP, React 19
./tests/setup_bench_env.sh --all        # adds FGP Browser, PinchTab, and browser-ai
./tests/setup_bench_env.sh --kitsuvo    # adds pinned Kitsuvo 0.2.40 ARM64
python3 tests/bench_competitors.py --runs 100
python3 tests/bench_holdout.py --runs 50
python3 tests/bench_tail_1000.py --runs 1000
python3 tests/bench_10k_realworld.py --workflows 10000 --workers 6
```

`tests/setup_bench_env.sh` installs into `~/.cache/mac-use-bench` and reuses your existing Chrome.

These benchmarks run without Node.js.

```bash
python3 tests/bench.py                  # read-only latency check on installed tools
python3 tests/bench_speed_tokens.py     # latency, tokens, and 5/15-step workflow savings
python3 tests/bench_reliability.py      # 1,000-workflow Chrome + Safari + AppKit AX check
```
