# Add the mac-use MCP adapter

<!-- Copy adapter.json to adapters/mac-use.json in PrithviSeran/mac-agent-bench.
     Fill in the versions and paste the scorecard from the dedicated test account.
     Keep only claims supported by that run. -->

This adapter runs [mac-use](https://github.com/joelhagvall/mac-use) through its six-tool C server, `mac-use-mcp`. It uses local browser and desktop CLIs. The optional Blood group tools are outside this comparison.

## Reproduce

Install mac-use from source with `WITH_BLOOD=0 INSTALL=1 ./build.sh`. Add `~/.local/bin` to PATH. From the benchmark checkout, run `python3 run.py --tool mac-use` with the same model, tasks and run count as the other adapters.

## Results

<!-- Record Mac model, macOS, Claude Code, model, adapter versions, task count,
     runs per task, tracking method, run order and any exclusions.
     Paste runs/<timestamp>/scorecard.md and link the sanitized numeric JSON. -->

## Limitations

<!-- Document any manual Reduce Motion resets, timeouts or missing costs.
     Omit transcripts, private paths and account data. -->
