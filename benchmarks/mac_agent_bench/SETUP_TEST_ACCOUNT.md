# Running the full 16-task x 5 sweep in a dedicated macOS test account

Running all 16 benchmark tasks in `PrithviSeran/mac-agent-bench` mutates live macOS state:

- `05-mail-draft` requires a configured Apple Mail account.
- `06-settings-reduce-motion` toggles the system-wide Reduce Motion preference (macOS TCC blocks `defaults write` resets, so it must be toggled back off between trials).
- `09-windows-halves` quits all open TextEdit windows with `saving no`.
- `11-spotify-play` starts audio playback in Spotify.

Run the full 16x5 sweep in a dedicated macOS test account so personal files, unsaved documents, and system preferences stay untouched.

## 1. Create and sign into a dedicated test account

1. Open **System Settings -> Users & Groups -> Add User...** and create a Standard (or Admin) account named `benchuser`.
2. Switch into `benchuser` via Fast User Switching so macOS creates a real GUI Aqua session.
3. Configure the apps required by the 16 tasks inside `benchuser`:
   - **Apple Mail:** add a throwaway IMAP/iCloud account so `drafts mailbox` is available (`05-mail-draft`).
   - **Apple Calendar:** open Calendar once and grant Automation permission when prompted (`03-calendar-event`).
   - **Apple Notes & Reminders:** open each once to initialize local accounts (`02`, `12`, `13`, `16`, `17`, `18`).
   - **Spotify:** sign into Spotify and mute system volume if desired (`11-spotify-play`).
   - **Claude Code:** run `claude` once to sign in.

## 2. Grant macOS permissions (one-time per test account)

In **System Settings -> Privacy & Security**, grant your terminal app (and `mac-ax-ctld` / competitor host binaries if prompted):

- **Accessibility**
- **Automation** (System Events, Notes, Reminders, Calendar, Mail, Safari, Spotify, TextEdit)
- **Screen Recording** (required by vision tools such as Peekaboo and cua-driver, and by `mac-ax-ctl ocr`)

Confirm Reduce Motion is OFF (**System Settings -> Accessibility -> Display -> Reduce motion**).

## 3. Install `mac-use` and current competitors

```bash
# 1. mac-use (zero runtime dependencies)
git clone https://github.com/joelhagvall/mac-use.git ~/mac-use
cd ~/mac-use && INSTALL=1 ./build.sh
export PATH="$HOME/.local/bin:$PATH"

# 2. mac-agent-bench harness
git clone https://github.com/PrithviSeran/mac-agent-bench.git ~/mac-agent-bench

# 3. Hunch MCP (isolated uv venv with pyobjc-framework-quartz for Quartz cursor tracking)
git clone https://github.com/PrithviSeran/hunch-mcp.git ~/hunch-mcp
cd ~/hunch-mcp && uv sync && uv pip install pyobjc-framework-quartz
# Update ~/mac-agent-bench/adapters/hunch-main.json to use the expanded absolute Python path (never '~'):
python3 -c 'import json, os; p=os.path.expanduser("~/mac-agent-bench/adapters/hunch-main.json"); d=json.load(open(p)); d["mcp"]["mcpServers"]["hunch"]["command"]=os.path.expanduser("~/hunch-mcp/.venv/bin/python"); json.dump(d, open(p,"w"), indent=2)'

# 4. Peekaboo (npx @steipete/peekaboo mcp, already defined in adapters/peekaboo.json)
# 5. cua-driver (install latest binary and point adapters/cua-driver.json at it)
```

## 4. Dry-run and execute the 16x5 ABBA sweep

```bash
# Verify planned commands first (zero side effects)
~/mac-use/benchmarks/mac_agent_bench/run_full_16x5.sh \
  --bench-dir ~/mac-agent-bench \
  --python ~/hunch-mcp/.venv/bin/python \
  --tools mac-use,hunch-main,peekaboo,cua-driver \
  --runs 5 \
  --dry-run

# Run full 16 tasks x 5 trials per tool (80 trials/tool)
~/mac-use/benchmarks/mac_agent_bench/run_full_16x5.sh \
  --bench-dir ~/mac-agent-bench \
  --python ~/hunch-mcp/.venv/bin/python \
  --tools mac-use,hunch-main,peekaboo,cua-driver \
  --runs 5
```

Phase 1 runs all 15 automated tasks in alternating ABBA rounds (odd rounds forward, even rounds reversed) completely unattended under `caffeinate -i`. Phase 2 runs `06-settings-reduce-motion` in the same alternating ABBA order, pausing between trials until Reduce Motion is turned back off in System Settings.

When finished, sanitized JSON (`head_to_head_16x5.json`, stripped of all transcripts and personal paths) and a ready-to-paste Markdown table (`scorecard.md`) are written to `benchmarks/mac_agent_bench/runs/<timestamp>/`.
