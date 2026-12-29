# Draft PR for `PrithviSeran/mac-agent-bench`

> Fill in the 16x5 table below from `benchmarks/mac_agent_bench/runs/<timestamp>/scorecard.md` after running `run_full_16x5.sh` in the dedicated macOS test account, then open the PR against `PrithviSeran/mac-agent-bench` adding `adapters/mac-use.json` (copied from `benchmarks/mac_agent_bench/adapter.json`).

## Suggested PR title

`Add mac-use MCP adapter`

## Suggested PR body

### Problem

`mac-agent-bench` currently compares `hunch-main`, `peekaboo`, and `cua-driver`. Adding an adapter for [`mac-use`](https://github.com/joelhagvall/mac-use) lets anyone benchmark a compiled native macOS toolset (C, Objective-C, Swift, zero Python or Node runtime dependencies, 6 MCP tools) on the same unmodified harness.

### Change

Add `adapters/mac-use.json` pointing at the `mac-use-mcp` stdio server (`allowedTools: ["mcp__mac-use"]`). Install `mac-use` locally with `INSTALL=1 ./build.sh` (or `brew tap joelhagvall/mac-use && brew install --build-from-source joelhagvall/mac-use/mac-use`) so `mac-use-mcp` is on `PATH`, then run `python run.py --tool mac-use ...`.

### Results (same Mac, dedicated test account, `n=5` across all 16 tasks)

Run on `<machine>` (`macOS <version>`, Claude Code `<version>`, model `sonnet`, active `Quartz` cursor tracking, ABBA order) comparing `mac-use <version>`, `hunch-mcp <version>`, `@steipete/peekaboo <version>`, and `cua-driver <version>`:

```markdown
<!-- Paste benchmarks/mac_agent_bench/runs/<timestamp>/scorecard.md here -->
```

### Notes and caveats

- Same-machine directional run (`n=5`, one model). Raw transcripts are withheld so personal/test-account state is not exposed; every trial can be reproduced with `run.py --tool mac-use`.
- `06-settings-reduce-motion` was reset manually in System Settings between trials because macOS TCC blocks `defaults write com.apple.universalaccess reduceMotion`.
- Full sanitized per-trial numeric JSON is linked in `joelhagvall/mac-use`.
