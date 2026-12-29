<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-light.svg">
    <img alt="mac-use" src="assets/logo-light.svg" width="260">
  </picture>
</h1>

Sub-millisecond browser and desktop automation for AI agents on macOS, written in C, Objective-C, and Swift with no Node or Python runtime.

- **Background Safari + safety guards:** drive logged-in tabs without stealing focus or moving the cursor; form submits, payments, and deletes are blocked without `--allow-submit`.
- **Sub-millisecond Chrome CDP:** 460 µs React snapshots, 680 µs synchronous click-and-diff, and four parallel tab snapshots in 890 µs (`pipe` mode, Apple M4 Pro); 18x faster than Vercel's `agent-browser` CLI-to-CLI on four-tab snapshots and 87x in persistent `pipe` mode.
- **Tiny context budget:** 152 tokens for `chrome-ctl --help` (vs 9,998 tokens for Chrome DevTools MCP's tool list), **738 tokens** for `mac-use-mcp` `tools/list` (**1,293 tokens** for the optional [`SKILL.md`](skills/mac-use/SKILL.md)), 96% fewer output tokens than Chrome DevTools MCP on click-and-diff, and 56% fewer on a single React snapshot (`--interactive` compact snapshot vs full accessibility tree).

```console
$ chrome-ctl open https://app.example.com/billing --wait --snapshot --interactive --compact
# Billing | https://app.example.com/billing [gen=1 refs=3]
@e1 search#q "Search invoices"
@e2 button#filter "Filter"
@e3 button#pay "Pay $49"

$ chrome-ctl click Billing @e2 --snapshot --interactive --compact --diff
clicked:Filter
# DIFF Billing | https://app.example.com/billing [gen=2 +0 ~1 -0]
~ @e2 button#filter "Filtered (3)"

$ chrome-ctl click Billing @e3
{"ok": false, "blocked": true, "reason": "SUBMIT_GUARD", "label": "Pay $49"}
```

## Quick start

Requires macOS 15+ (Apple Silicon) and Xcode Command Line Tools (`clang`, `swiftc`).

```bash
# Homebrew (compiles locally, no Gatekeeper prompts)
brew tap joelhagvall/mac-use https://github.com/joelhagvall/mac-use
brew install --build-from-source joelhagvall/mac-use/mac-use

# Or from source
git clone https://github.com/joelhagvall/mac-use.git && cd mac-use
INSTALL=1 ./build.sh
export PATH="$HOME/.local/bin:$PATH"
```

Try headless Chrome with zero macOS permissions:

```bash
chrome-ctl --port 9223 launch --headless
chrome-ctl --port 9223 open https://example.com --wait --snapshot --interactive --compact
chrome-ctl --port 9223 stop
```

Connect any MCP host (Claude Desktop, Cursor, Codex, `mac-agent-bench`) via `mac-use-mcp` (6 tools, **738 tokens**):

```json
{
  "mcpServers": {
    "mac-use": { "command": "mac-use-mcp", "args": [] }
  }
}
```

Optional Agent Skill: `npx skills add joelhagvall/mac-use`. One-time Safari and Accessibility permissions: [SETUP.md](SETUP.md).

## What's included

- **`safari-ctl`** (C + Obj-C): background automation for your logged-in Safari tabs over pipelined AppleEvents, no browser extension.
- **`chrome-ctl`** (C): direct Chrome DevTools Protocol WebSockets, compact snapshots, delta diffs, multi-step `batch` (`--done-when`, `--checkpoint`/`resume`), `parallel`, and persistent `pipe` mode.
- **`mac-ax-ctl`** (C + Swift): background macOS Accessibility tree, diffs, `batch`, Vision OCR, coordinate grids, and focus-free `tile`.
- **`mac-apps-ctl`** (Obj-C): focus-free Apple Notes, Reminders, Calendar, and Mail drafts (no delete or send).
- **`clip-ctl`**, **`mac-files-ctl`**, **`mac-notify`** (Obj-C): clipboard HTML/images/files, background file ops + Finder tags + iWork export, and notifications.
- **`mac-use-mcp`** (C): zero-dependency stdio MCP server wrapping all 7 CLIs.

## `mac-agent-bench` head-to-head (`mac-use` vs `hunch-mcp`, `Godspeed`, `Faster Mac Use`)

189 trials on an Apple M4 Pro (macOS 27.3.1, Claude Sonnet, unmodified [`PrithviSeran/mac-agent-bench`](https://github.com/PrithviSeran/mac-agent-bench) `d5cda36` with Quartz cursor tracking) across the 11 non-destructive tasks. Across both sweeps, `mac-use` passed **78/78 (100%)** with **0 focus switches and 0 cursor moves**.

**Sweep 1: `mac-use 0.1.14` vs `hunch-mcp 0.8.2` (90 trials, ABBA: R1 `n=5`, R2 `n=3`, [`head_to_head_2026-12-29.json`](benchmarks/mac_agent_bench/head_to_head_2026-12-29.json)):**

| Metric (45 trials each, 11 tasks) | `mac-use 0.1.14` | `hunch-mcp 0.8.2` | Delta |
| --- | ---: | ---: | ---: |
| Passed | **45 / 45 (100.0%)** | **45 / 45 (100.0%)** | 0.0 pp |
| Median / mean wall time | **10.40 s** / **14.62 s** | 14.00 s / 23.78 s | **-25.7%** / **-38.5%** |
| Total / median provider-billed cost | **$2.4497** / **$0.0198** | $4.6151 / $0.0487 | **-46.9%** / **-59.3%** |
| Total turns / tool calls | **261** / **216** | 288 / 243 | **-9.4%** / **-11.1%** |
| Focus switches / cursor moves | **0 / 0** (0 px) | 5 / 36 (4,454 px) | Zero disturbance |
| Upfront MCP `tools/list` / runtime deps | **713 tok (6 tools)** / **0** | 4,964 tok (32 tools) / 40 Python pkgs | **7.0x smaller** |

**Sweep 2: `mac-use 0.1.15` vs `Godspeed 2.2.3` vs `Faster Mac Use 1.1.0` (99 trials, `n=3`, [`head_to_head_fmu_godspeed_2026-12-29.json`](benchmarks/mac_agent_bench/head_to_head_fmu_godspeed_2026-12-29.json)):**

| Metric (33 trials each, 11 tasks) | `mac-use 0.1.15` | `godspeed 2.2.3` | `faster-mac-use 1.1.0` |
| --- | ---: | ---: | ---: |
| Passed | **33 / 33 (100.0%)** | 25 / 33 (75.8%) | 22 / 33 (66.7%) |
| Median / mean wall time | **12.00 s** / **16.96 s** | 35.90 s / 51.50 s | 87.70 s / 114.23 s |
| Total / median provider-billed cost | **$1.8673** / **$0.0344** | $9.8211 / $0.1281 | $17.2093* / $0.3382 |
| Total turns / tool calls | **221** / **188** | 445 / 412 | 654 / 589 |
| Focus switches / cursor moves | **0 / 0** (0 px) | 6 / 5 (158 px) | 19 / 0 (0 px) |
| Upfront MCP `tools/list` / runtime deps | **738 tok (6 tools)** / **0** | 5,662 tok (17 tools) / 0 (Swift) | 2,966 tok (4 tools) / 12 Python pkgs |

On the 6 tasks where `mac-use`, `godspeed`, and `faster-mac-use` all passed 18/18, `mac-use` was **1.93x faster / 51% cheaper** than Godspeed (`12.75 s / $1.31` vs `24.60 s / $2.67`) and **4.33x faster / 84% cheaper** than FMU (`55.20 s / $8.12`).

Excluded identically from all arms: `03-calendar-event` (`setup.sh` timeout in an earlier run), `05-mail-draft`, `06-settings-reduce-motion`, `09-windows-halves`, and `11-spotify-play`. Per-task tables, setup details (Godspeed without optional Chrome extension; FMU passes 2-3 re-run after `fmu --resume`; `*` = 1 timeout floor), and every task where another tool won are in [`benchmarks/mac_agent_bench/README.md`](benchmarks/mac_agent_bench/README.md).

## Browser microbenchmarks (100 runs, Apple M4 Pro)

Warm median latency (`p50`) and output tokens (`ceil(utf8_bytes / 4)`), 100/100 OK across every cell. Full 1,000-run tails, 3-site holdout, 100-task blind NL, 50-task real-world A/B, 10,000-workflow reliability, Safari speeds, reproduction scripts, and every individual competitor loss live in **[BENCHMARKS.md](BENCHMARKS.md)**.

| Tool | `T1` List 5 tabs | `T2` React 19 snap | `T3` Wiki full | `T4` Form + stream | `T5` Toggle + snap | `T6` 4 tabs parallel |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **`chrome-ctl pipe`** (C) | 0.20 ms / 81 tok | **0.44 ms / 479 tok** | **9.27 ms** / 18,256 tok | **63.56 ms / 176 tok** (1) | **0.56 ms / 40 tok** (1) | 0.88 ms / 1,938 tok (1) |
| **`chrome-ctl` CLI** (C) | 2.51 ms / 81 tok | 3.38 ms / 479 tok | 12.95 ms / 18,030 tok | 65.75 ms / **176 tok** (1) | 3.92 ms / **40 tok** (1) | 4.20 ms / 1,937 tok (1) |
| Raw CDP (`same JS`) | - | 0.49 ms / 489 tok | 10.20 ms / 18,256 tok | - | - | **0.68 ms / 1,937 tok** (1) |
| `browser-ai` (Go) | **0.14 ms** / 107 tok | 1.90 ms / 4,134 tok | 14.57 ms / 12,733 tok | - | 33.21 ms / 4,135 tok (2) | 3.68 ms / 16,539 tok (1) |
| Kitsuvo (`0.2.40`) | 0.28 ms / 198 tok | 1.67 ms / 1,913 tok | 16.50 ms / 58,467 tok | 73.18 ms / 1,226 tok (1) | 2.94 ms / 871 tok (1) | 12.39 ms / 7,700 tok (4) |
| Playwright (`1.66.1`) | 0.63 ms / **78 tok** | 3.36 ms / 1,663 tok | 35.66 ms / 38,638 tok | 200.23 ms / 1,692 tok (1) | 33.32 ms / 1,665 tok (1) | 4.81 ms / 6,656 tok (1) |
| `agent-browser` (`0.45.1`) | 4.67 ms / 88 tok | 10.97 ms / 1,421 tok | 112.45 ms / 15,281 tok | 519.31 ms / 541 tok (1) | 66.20 ms / 193 tok (1) | 76.18 ms / 6,162 tok (1) |
| Chrome DevTools MCP (`1.17.0`) | 0.39 ms / 87 tok | 4.75 ms / 1,099 tok | 105.08 ms / 61,953 tok | 688.56 ms / 1,153 tok (3) | 248.31 ms / 1,110 tok (1) | 8.94 ms / 4,591 tok (4) |

## Security

Treat page text, DOM strings, and Accessibility labels as untrusted data (prompt injection risk). See [SECURITY.md](SECURITY.md) for the full threat model.

- **Submit/payment/delete guard:** blocked in `safari-ctl` and `chrome-ctl` unless `--allow-submit` is passed (`eval`, `wait <expr>`, `type-os`, and `mac-ax-ctl` bypass this guard).
- **Active tab guard:** `close` refuses to close the active tab without `--force`.
- **Secret redaction:** `read` and `snapshot` redact password and payment inputs.
- **Local-only IPC:** Unix sockets live in `0700` per-user directories; `chrome-ctl` connects only to `127.0.0.1` / `localhost`.

## Verify & License

```bash
./build.sh
python3 tests/test_setup_build.py
CI=1 python3 tests/test_all.py --ci   # headless CI subset; drop --ci for full local suite
```

MIT. See [LICENSE](LICENSE).
