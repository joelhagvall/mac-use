# Running `mac-use` in `mac-agent-bench`

[`PrithviSeran/mac-agent-bench`](https://github.com/PrithviSeran/mac-agent-bench) evaluates macOS computer-use MCP servers on a real Mac for task success, latency, provider-billed cost, and focus/cursor disturbance (`0·0` = zero focus switches and zero cursor moves).

## Setup

1. Install `mac-use` (including `mac-use-mcp`, `mac-files-ctl`, and `mac-apps-ctl`):

   ```sh
   INSTALL=1 ./build.sh
   ```

   Ensure `~/.local/bin` is on your `PATH` (or edit `command` in `adapter.json` to `~/.local/bin/mac-use-mcp`).

2. Copy [`adapter.json`](adapter.json) into your `mac-agent-bench` checkout:

   ```sh
   cp benchmarks/mac_agent_bench/adapter.json /path/to/mac-agent-bench/adapters/mac-use.json
   ```

3. Run the benchmark:

   ```sh
   cd /path/to/mac-agent-bench
   PATH="$HOME/.local/bin:$PATH" caffeinate -i python3 run.py --tool mac-use --model sonnet --tasks 01,02,04,12,13,14 --runs 5
   PATH="$HOME/.local/bin:$PATH" caffeinate -i python3 run.py --tool mac-use --model sonnet --tasks 15,16,17,18,19 --runs 3
   ```

## Head-to-head: `mac-use 0.1.14` vs `hunch-mcp 0.8.2` (90 trials, ABBA)

Measured on the same Apple M4 Pro (macOS 27.3.1, AC power, `caffeinate -i`), same model (`sonnet` via Claude Code `2.1.358`), same unmodified `PrithviSeran/mac-agent-bench` (`d5cda36`) `run.py` with active `Quartz` (`pyobjc-framework-quartz`) focus and cursor tracking, in ABBA order (`R1 mac-use -> R1 hunch-mcp -> R2 hunch-mcp -> R2 mac-use`). Raw sanitized per-trial data: [`head_to_head_2026-12-29.json`](head_to_head_2026-12-29.json).

### Overall summary (45 trials each, 90 total)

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

### Caveats and where `hunch-mcp` wins

- **Individual task wins for `hunch-mcp 0.8.2`:** lower median wall time on `02-notes-list` (`6.80 s` vs `8.30 s`), `17-grocery-edit` (`49.20 s` vs `51.50 s`, also fewer turns: `17` vs `36` due to one 17-turn `mac-use` trial), and `19-dedup-clipboard` (`8.20 s` vs `10.20 s`); lower total cost on `01-files-sort` (`$0.3326` vs `$0.6126`, where 2 of 5 `mac-use` trials hit cold prompt-cache writes at `~$0.26` while median cost was `$0.031` vs `$0.075`), `02-notes-list` (`$0.0870` vs `$0.0996`), and `13-clipboard-to-reminder` (`$0.1208` vs `$0.1213`).
- **Prompt-cache spikes:** upstream `mac-agent-bench/run.py` runs `claude -p` with default settings, so occasional 5-minute prompt-cache expirations add `~$0.25` to single trials in both arms (4 trials for `mac-use`, 10 trials for `hunch-mcp`). Median per-trial cost (`$0.0198` vs `$0.0487`, `-59.3%`) is unaffected by those spikes.
- **Excluded tasks (identical for both arms):** `03-calendar-event` hit `setup-failed` in upstream `setup.sh` (Calendar cold-start timed out before the agent ran); `05-mail-draft` (requires configured Mail.app), `06-settings-reduce-motion` (mutates live accessibility pref), `09-windows-halves` (quits open TextEdit windows with `saving no`), and `11-spotify-play` (plays live audio) were excluded to avoid altering live workstation state.

## Head-to-head: `mac-use 0.1.15` vs `Godspeed 2.2.3` vs `Faster Mac Use 1.1.0` (99 trials, `n=3`)

Measured on the same Apple M4 Pro (macOS 27.3.1, AC power, `caffeinate -i`), same model (`sonnet` via Claude Code `2.1.358`), same unmodified `PrithviSeran/mac-agent-bench` (`d5cda36`) `run.py` with active `Quartz` focus and cursor tracking across the same 11 tasks (`01,02,04,12,13,14,15,16,17,18,19`) at `n=3` (33 trials per tool, 99 valid trials total). Raw sanitized per-trial data: [`head_to_head_fmu_godspeed_2026-12-29.json`](head_to_head_fmu_godspeed_2026-12-29.json).

### Overall summary (33 trials each, 99 total)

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

*`faster-mac-use` total cost (`$17.2093`) is a floor because 1 timed-out trial (`01-files-sort` pass 1) reported `cost_usd: null` (that timeout also recorded 58 turns / 25 tool calls; excluding it, FMU logged 596 turns / 564 tool calls across its 32 completed trials).

### Per-task breakdown (11 tasks x `n=3`)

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

### Caveats and competitor wins (3-way sweep)

- **Individual task wins:** `godspeed 2.2.3` beat `mac-use` on `17-grocery-edit` (`26.8 s` / `$0.29` vs `53.7 s` / `$0.58`, both `3/3` and `0·0`). On `14-web-heading`, `faster-mac-use` had a lower all-trial median (`27.1 s` vs `35.4 s`), driven by two failed trials (`25.6 s` and `27.1 s`; its single passing trial took `89.6 s`, `1/3` pass vs `3/3`).
- **Godspeed browser setup:** `godspeed` (`98f53e6`) was built from source (`swift build -c release --product OpenComputerUse`) and launched with the exact background flags from `scripts/godspeed-mcp` (`OPEN_COMPUTER_USE_BACKGROUND_ONLY=1`, `OPEN_COMPUTER_USE_FOCUS_BORROW=0`, `OPEN_COMPUTER_USE_ALLOW_GLOBAL_POINTER_FALLBACKS=0`). Its optional third-party Chrome extension (`open-browser-use`) was not installed, which directly affects `14-web-heading` (`0/3`); excluding `14-web-heading`, Godspeed passed `25/30` (`83.3%`, `$7.43`).
- **Execution order and FMU clean re-run of passes 2 and 3:** Run across 3 passes with varied tool order (not fully counterbalanced: pass 1 `mac-use -> fmu -> godspeed`, pass 2 `godspeed -> fmu -> mac-use`, pass 3 `fmu -> godspeed -> mac-use`). FMU's menu-bar `[USER_STOPPED]` kill-switch tripped by the end of pass 1 and blocked all 22 FMU calls in passes 2-3; those blocked runs were discarded, `fmu --resume` was executed, and FMU passes 2 and 3 were cleanly re-run sequentially last (`8/11` and `7/11`, matching pass 1's `7/11`). Note: pass 1 trial 1 of `19-dedup-clipboard` (`10.4 s`, 3 turns, 2 tool calls) occurred right before the blocked passes and its raw stream was deleted during temp cleanup before review, so an early `[USER_STOPPED]` on that single trial cannot be ruled out (if excluded, FMU is `22/32 = 68.8%` with `1/2` on `19-dedup-clipboard`, leaving all conclusions unchanged).
- **Same 5 excluded tasks:** `03`, `05`, `06`, `09`, and `11` were excluded identically from all tools on this personal workstation.

## Running all 16 tasks x 5 in a dedicated macOS test account and submitting upstream

To run all 16 tasks (`01`-`06`, `09`, `11`-`19`) five times against current competitor versions (`hunch-mcp`, `@steipete/peekaboo`, `cua-driver`) without touching personal workstation state:

1. Follow [`SETUP_TEST_ACCOUNT.md`](SETUP_TEST_ACCOUNT.md) to create a clean `benchuser` account with Mail, Calendar, Spotify, Claude Code, and macOS Accessibility/Automation/Screen Recording permissions.
2. Execute [`run_full_16x5.sh`](run_full_16x5.sh) (supports `--dry-run`; runs alternating ABBA rounds for the 15 automated tasks unattended under `caffeinate -i` and guides the manual TCC reset for `06-settings-reduce-motion` in the same alternating order), which calls [`summarize_results.py`](summarize_results.py) to emit a sanitized JSON summary and Markdown scorecard.
3. Paste the resulting scorecard into [`PR_DRAFT.md`](PR_DRAFT.md) and open a PR adding `adapters/mac-use.json` to `PrithviSeran/mac-agent-bench`.
