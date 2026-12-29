# Running `mac-use` in `mac-agent-bench`

[`PrithviSeran/mac-agent-bench`](https://github.com/PrithviSeran/mac-agent-bench) evaluates macOS computer-use MCP servers on a real Mac for task success, cost, and focus/cursor disturbance (`0·0` = zero focus switches, zero cursor moves).

## Setup

1. Install `mac-use` (including `mac-use-mcp`):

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
   python run.py --tool mac-use --tasks 01,02,03,04,05,06,09,11,12,13,14 --runs 5
   ```
