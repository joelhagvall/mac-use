# mac-use in mac-agent-bench

The [adapter](adapter.json) runs the six-tool C server, `mac-use-mcp`. The trials below measure whole agent tasks. For Blood's `parallel` and `workflow`, see [MCP request timings](../../BENCHMARKS.md#blood-mcp).

## Run the 11 tasks

Use a [test account](SETUP_TEST_ACCOUNT.md). The tasks change notes, reminders, files and clipboard contents. The benchmark makes billable model calls. Install [mac-agent-bench](https://github.com/PrithviSeran/mac-agent-bench) and run these commands from the mac-use checkout. Replace the benchmark path with your checkout.

```bash
WITH_BLOOD=0 INSTALL=1 ./build.sh
export PATH="$HOME/.local/bin:$PATH"
bench_dir=/path/to/mac-agent-bench
cp benchmarks/mac_agent_bench/adapter.json "$bench_dir/adapters/mac-use.json"
cd "$bench_dir"
caffeinate -i python3 run.py --tool mac-use --model sonnet --tasks 01,02,04,12,13,14 --runs 5
caffeinate -i python3 run.py --tool mac-use --model sonnet --tasks 15,16,17,18,19 --runs 3
```

For the second comparison, use three runs for both task sets. Enable Quartz in the Python environment to track focus switches and cursor movement. In the tables, `0·0` means neither occurred.

## Test conditions

Both comparisons used an Apple M4 Pro on AC power, macOS 27.3.1, Sonnet in Claude Code 2.1.358 and the unmodified benchmark at `d5cda36`. Quartz tracked the cursor. Calendar setup timed out on task 03. We excluded Mail drafts (05), Reduce Motion (06), closing TextEdit windows (09) and Spotify playback (11) on the shared machine.

## mac-use 0.1.14 and hunch-mcp 0.8.2

The [90 trials](head_to_head_2026-12-29.json) used ABBA order. mac-use ran first in round one and last in round two.

| Metric | `mac-use 0.1.14` | `hunch-mcp 0.8.2` | Delta |
| --- | ---: | ---: | ---: |
| Passed | **45 / 45 (100.0%)** | **45 / 45 (100.0%)** | 0.0 pp |
| Median wall time (`p50`) | **10.40 s** | 14.00 s | **-25.7%** |
| Mean wall time | **14.62 s** | 23.78 s | **-38.5%** |
| Max wall time | **75.20 s** | 95.30 s | **-21.1%** |
| Total provider-billed cost | **$2.4497** | $4.6151 | **-46.9%** |
| Median cost per trial | **$0.0198** | $0.0487 | **-59.3%** |
| Total agent turns | **261** | 288 | **-9.4%** |
| Total tool calls | **216** | 243 | **-11.1%** |
| Focus switches / cursor moves / travel | **0 / 0 / 0 px** | 5 / 36 / 4,454 px | Zero disturbance |
| Upfront MCP `tools/list` schema | **6 tools / 713 tokens** | 32 tools / 4,964 tokens | **7.0x smaller** |
| Runtime dependencies | **0 (native binaries)** | 40 Python/PyObjC packages | Zero runtime deps |

### Round 1 (6 tasks x `n=5` = 30 trials each)

| Task | `mac-use 0.1.14` (pass / p50 / avg / cost / turns / focus·cursor) | `hunch-mcp 0.8.2` (pass / p50 / avg / cost / turns / focus·cursor) |
| --- | --- | --- |
| `01-files-sort` | 5/5 / **14.40 s** / **20.70 s** / $0.6126 / **40t** / `0·0` | 5/5 / 26.80 s / 24.94 s / **$0.3326** / 73t / `0·0` |
| `02-notes-list` | 5/5 / 8.30 s / 8.20 s / $0.0996 / 20t / `0·0` | 5/5 / **6.80 s** / **7.22 s** / **$0.0870** / **15t** / `0·0` |
| `04-clipboard-total` | 5/5 / **7.40 s** / **7.64 s** / **$0.0968** / **20t** / `0·0` | 5/5 / 8.40 s / 8.68 s / $0.1269 / 21t / `0·0` |
| `12-file-to-note` | 5/5 / **11.50 s** / **10.30 s** / **$0.1251** / 24t / `0·0` | 5/5 / 35.60 s / 28.26 s / $0.9193 / **18t** / `0·0` |
| `13-clipboard-to-reminder` | 5/5 / **10.40 s** / **10.26 s** / $0.1213 / 20t / `0·0` | 5/5 / 10.50 s / 10.60 s / **$0.1208** / 20t / `0·0` |
| `14-web-heading` | 5/5 / **15.20 s** / **14.86 s** / **$0.2080** / **41t** / **`0·0`** | 5/5 / 34.10 s / 36.40 s / $0.3540 / 57t / `3·27` |
| **Round 1 total (30 trials)** | **30/30 / 10.45 s / 11.99 s / $1.2634 / 165t / `0·0`** | **30/30 / 11.90 s / 19.35 s / $1.9406 / 204t / `3·27`** |

### Round 2 (5 complex multi-step tasks x `n=3` = 15 trials each)

| Task | `mac-use 0.1.14` (pass / p50 / avg / cost / turns / focus·cursor) | `hunch-mcp 0.8.2` (pass / p50 / avg / cost / turns / focus·cursor) |
| --- | --- | --- |
| `15-move-conflict` | 3/3 / **8.30 s** / **8.20 s** / **$0.0453** / **15t** / `0·0` | 3/3 / 14.40 s / 19.10 s / $0.3170 / 21t / `0·0` |
| `16-inventory-note` | 3/3 / **10.40 s** / **10.27 s** / **$0.0793** / **15t** / **`0·0`** | 3/3 / 95.10 s / 67.00 s / $0.6074 / 17t / `2·9` |
| `17-grocery-edit` | 3/3 / 51.50 s / 55.33 s / **$0.9030** / 36t / `0·0` | 3/3 / **49.20 s** / **38.60 s** / $1.0209 / **17t** / `0·0` |
| `18-reminders-per-file` | 3/3 / **16.20 s** / **16.10 s** / **$0.0977** / 18t / `0·0` | 3/3 / 30.50 s / 30.17 s / $0.6373 / **16t** / `0·0` |
| `19-dedup-clipboard` | 3/3 / 10.20 s / 9.50 s / **$0.0610** / **12t** / `0·0` | 3/3 / **8.20 s** / **8.27 s** / $0.0920 / 13t / `0·0` |
| **Round 2 total (15 trials)** | **15/15 / 10.40 s / 19.88 s / $1.1863 / 96t / `0·0`** | **15/15 / 14.40 s / 32.63 s / $2.6746 / 84t / `2·9`** |

### Where hunch-mcp led

Hunch had a lower median time for listing notes, editing groceries and deduplicating the clipboard. It also cost less in total for sorting files, listing notes and copying the clipboard to a reminder.

A cold prompt cache added about $0.25 to four mac-use trials and ten Hunch trials. Two of five mac-use file sorts hit that cost. On that task mac-use had the lower median cost ($0.031 versus $0.075) and the higher total ($0.6126 versus $0.3326).

## mac-use 0.1.15, Godspeed 2.2.3 and Faster Mac Use 1.1.0

The [99 trials](head_to_head_fmu_godspeed_2026-12-29.json) cover three runs per task and server.

| Metric | `mac-use 0.1.15` | `godspeed 2.2.3` | `faster-mac-use 1.1.0` |
| --- | ---: | ---: | ---: |
| Passed | **33 / 33 (100.0%)** | 25 / 33 (75.8%) | 22 / 33 (66.7%) |
| Median wall time (`p50`) | **12.00 s** | 35.90 s | 87.70 s |
| Mean wall time | **16.96 s** | 51.50 s | 114.23 s |
| Max wall time | **54.10 s** | 175.30 s | 395.30 s |
| Total provider-billed cost | **$1.8673** | $9.8211 | $17.2093* |
| Median cost per trial | **$0.0344** | $0.1281 | $0.3382 |
| Total agent turns / tool calls | **221 / 188** | 445 / 412 | 654 / 589 |
| Focus switches / cursor moves / travel | **0 / 0 / 0 px** | 6 / 5 / 158 px | 19 / 0 / 0 px |
| Timeouts | **0** | 0 | 1 |
| Upfront MCP `tools/list` schema | **6 tools / 738 tokens** | 17 tools / 5,662 tokens | 4 tools / 2,966 tokens |
| Runtime dependencies / license | **0 (native) / MIT** | 0 (10 MB Swift) / MIT | 12 Python pkgs / AGPL-3.0 |

\* One Faster Mac Use file sort timed out without reporting cost. The total is a lower bound. Counts include the timed-out trial's 58 turns and 25 calls.

### Per-task breakdown

Each cell gives passes, median time, total cost, focus switches and cursor moves.

| Task | Round | `mac-use 0.1.15` | `godspeed 2.2.3` | `faster-mac-use 1.1.0` |
| --- | --- | --- | --- | --- |
| `01-files-sort` | R1 | **3/3 · 11.8s · $0.12 · 0·0** | 1/3 · 55.1s · $0.89 · 1·5 | 1/3 · 122.7s · $1.24* · 5·0 |
| `02-notes-list` | R1 | **3/3 · 8.3s · $0.08 · 0·0** | 3/3 · 13.0s · $0.12 · 3·0 | 3/3 · 81.8s · $0.75 · 3·0 |
| `04-clipboard-total` | R1 | **3/3 · 7.1s · $0.07 · 0·0** | 3/3 · 57.4s · $1.22 · 1·0 | 0/3 · 171.4s · $3.23 · 0·0 |
| `12-file-to-note` | R1 | **3/3 · 12.3s · $0.10 · 0·0** | 3/3 · 20.6s · $0.21 · 1·0 | 3/3 · 30.3s · $0.24 · 0·0 |
| `13-clipboard-to-reminder` | R1 | **3/3 · 11.5s · $0.09 · 0·0** | 3/3 · 40.8s · $0.71 · 0·0 | 3/3 · 43.0s · $0.49 · 0·0 |
| `14-web-heading` | R1 | **3/3 · 35.4s · $0.20 · 0·0** | 0/3 · 163.5s · $2.39 · 0·0 | 1/3 · 27.1s · $0.48 · 0·0 |
| `15-move-conflict` | R2 | **3/3 · 10.0s · $0.10 · 0·0** | 3/3 · 69.6s · $1.95 · 0·0 | 1/3 · 170.0s · $2.93 · 3·0 |
| `16-inventory-note` | R2 | **3/3 · 15.4s · $0.12 · 0·0** | 3/3 · 21.8s · $0.26 · 0·0 | 3/3 · 43.1s · $0.64 · 3·0 |
| `17-grocery-edit` | R2 | 3/3 · 53.7s · $0.58 · 0·0 | **3/3 · 26.8s · $0.29 · 0·0** | 3/3 · 78.9s · $1.27 · 0·0 |
| `18-reminders-per-file` | R2 | **3/3 · 18.0s · $0.34 · 0·0** | 3/3 · 33.8s · $1.08 · 0·0 | 3/3 · 256.1s · $4.72 · 5·0 |
| `19-dedup-clipboard` | R2 | **3/3 · 7.8s · $0.07 · 0·0** | 0/3 · 35.9s · $0.71 · 0·0 | 1/3 · 95.0s · $1.21 · 0·0 |

### Results and limitations

Godspeed completed all three grocery edits in a median of 26.8 s against 53.7 s for mac-use. Faster Mac Use recorded a lower median on the web heading task, but two of its three runs failed. Its successful run took 89.6 s.

Godspeed used build `98f53e6` with `OPEN_COMPUTER_USE_BACKGROUND_ONLY=1`, `OPEN_COMPUTER_USE_FOCUS_BORROW=0` and `OPEN_COMPUTER_USE_ALLOW_GLOBAL_POINTER_FALLBACKS=0`. The optional Chrome extension was absent. Godspeed failed all three web heading runs and passed 25 of the other 30 trials.

The run order varied across passes. Faster Mac Use stopped accepting calls after pass one. We discarded those 22 blocked attempts, ran `fmu --resume` and repeated passes two and three last. The final clipboard trial in pass one may also have been affected. Its raw stream was unavailable for review. Excluding that trial gives 22 passes in 32 trials.

## Run all 16 tasks

Follow [test account setup](SETUP_TEST_ACCOUNT.md). Preview the schedule with [run_full_16x5.sh](run_full_16x5.sh) and `--dry-run`. After the run, [summarize_results.py](summarize_results.py) produces a scorecard for the [adapter PR template](PR_DRAFT.md).
