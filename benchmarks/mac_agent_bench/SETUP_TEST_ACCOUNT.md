# Run 16 tasks in a test account

Use a separate macOS account named `benchuser`. The full benchmark closes TextEdit windows **without saving**, changes Reduce Motion, creates Mail drafts and starts Spotify playback. Four tools at five runs per task make 320 billable agent trials.

## Prepare the account

Create a standard user under **System Settings -> Users & Groups -> Add User**. Sign in to the desktop as `benchuser`.

1. Set up a test mailbox with a Drafts folder. Open Calendar, Notes and Reminders once.
2. Sign in to Spotify and Claude Code. Close any unsaved TextEdit documents.
3. Under **System Settings -> Privacy & Security**, grant your terminal and the relevant tool hosts Accessibility, Automation and Screen Recording as needed. Automation targets include System Events, Notes, Reminders, Calendar, Mail, Safari, Spotify and TextEdit.
4. Turn off **System Settings -> Accessibility -> Display -> Reduce Motion**.

## Install the tools

The [adapter](adapter.json) uses the C server. The [Blood benchmarks](../../BENCHMARKS.md#blood-mcp) run separately. Install Xcode Command Line Tools, Python 3, `uv`, Node.js and Claude Code before continuing.

```bash
git clone https://github.com/joelhagvall/mac-use.git ~/mac-use
cd ~/mac-use && WITH_BLOOD=0 INSTALL=1 ./build.sh
export PATH="$HOME/.local/bin:$PATH"

git clone https://github.com/PrithviSeran/mac-agent-bench.git ~/mac-agent-bench
git clone https://github.com/PrithviSeran/hunch-mcp.git ~/hunch-mcp
cd ~/hunch-mcp && uv sync && uv pip install pyobjc-framework-quartz
```

In `~/mac-agent-bench/adapters/`, set the Hunch command in `hunch-main.json` to the absolute path printed by `echo "$HOME/hunch-mcp/.venv/bin/python"`. Install `cua-driver` and set its path in `cua-driver.json`. Check that `peekaboo.json` runs `npx @steipete/peekaboo mcp`. The runner copies the mac-use adapter automatically.

## Check the schedule

```bash
~/mac-use/benchmarks/mac_agent_bench/run_full_16x5.sh \
  --bench-dir ~/mac-agent-bench \
  --python ~/hunch-mcp/.venv/bin/python \
  --tools mac-use,hunch-main,peekaboo,cua-driver \
  --runs 5 --dry-run
```

Remove `--dry-run` to start. The runner reverses tool order every other round. It runs 15 tasks automatically, then pauses between trials of task 06 so you can switch Reduce Motion off again.

Find the numeric summary (`head_to_head_16x5.json`) and Markdown table (`scorecard.md`) in `benchmarks/mac_agent_bench/runs/<timestamp>/`. Check both for private data before sharing.
