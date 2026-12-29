# Running `mac-use` in `mac-agent-bench`

[`PrithviSeran/mac-agent-bench`](https://github.com/PrithviSeran/mac-agent-bench) evaluates macOS computer-use MCP servers on a real Mac for task success, cost, and focus/cursor disturbance (`0` = zero focus switches).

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
   PATH="$HOME/.local/bin:$PATH" caffeinate -i python3 run.py --tool mac-use --model sonnet --tasks 01,02,04,12,13,14,15,16,17,18,19 --runs 1
   ```

## Local live verification (`n=1`, Claude Sonnet, Apple M4 Pro)

Run against `PrithviSeran/mac-agent-bench` `main` using `run.py --tool mac-use --model sonnet --runs 1` (same strict `--strict-mcp-config` isolation and deterministic `check.sh` checkers):

| Task | Suite | Result | Wall | Turns | Cost | Focus switches |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| `01-files-sort` | Round 1 | PASS | 13.9 s | 8 | $0.074 | 0 |
| `02-notes-list` | Round 1 | PASS | 9.6 s | 4 | $0.052 | 0 |
| `04-clipboard-total` | Round 1 | PASS | 8.1 s | 4 | $0.052 | 0 |
| `12-file-to-note` | Round 1 | PASS | 11.5 s | 4 | $0.052 | 0 |
| `13-clipboard-to-reminder` | Round 1 | PASS | 11.1 s | 4 | $0.057 | 0 |
| `14-web-heading` | Round 1 | PASS | 20.8 s | 8 | $0.075 | 0 |
| `15-move-conflict` | Round 2 | PASS | 9.4 s | 5 | $0.057 | 0 |
| `16-inventory-note` | Round 2 | PASS | 14.0 s | 6 | $0.067 | 0 |
| `17-grocery-edit` | Round 2 | PASS | 13.1 s | 6 | $0.059 | 0 |
| `18-reminders-per-file` | Round 2 | PASS | 39.6 s | 9 | $0.308 | 0 |
| `19-dedup-clipboard` | Round 2 | PASS | 7.8 s | 4 | $0.052 | 0 |
| **Total (11 valid runs)** | | **11/11 (100%)** | **11.5 s med** | **5 med** | **$0.905** | **0** |

Notes:
- `03-calendar-event` hit `setup-failed` in upstream `setup.sh` (Calendar cold-start timed out before the agent ran) and is excluded from the valid-run denominator, matching upstream `RESULTS.md` methodology.
- `05-mail-draft`, `06-settings-reduce-motion`, `09-windows-halves` (quits open TextEdit windows without saving), and `11-spotify-play` were not run on this workstation to avoid mutating live personal state or playing audio.
- `n=1` on one machine; treat these numbers as a verified local integration check rather than an `n=5` leaderboard sweep.
