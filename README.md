<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-light.svg">
    <img alt="mac-use" src="assets/logo-light.svg" width="260">
  </picture>
</h1>

Fast native browser and desktop automation for AI agents on macOS.

Automate your logged-in Safari tabs in the background without stealing focus, drive Chrome directly over Chrome DevTools Protocol (CDP), and control native macOS apps through Accessibility. Written in C, Objective-C, and Swift with no Node or Python runtime required.

- **Background Safari + built-in safety:** inspect, fill, and click your already logged-in tabs without raising the window or moving the cursor, with built-in guards that block matched form submits, payments, and deletes without `--allow-submit`.
- **Sub-millisecond Chrome CDP:** 460 µs React snapshots, 680 µs synchronous click-and-diff, and four parallel tab snapshots in 890 µs (Apple M4 Pro, persistent `pipe` mode); 18x faster than Vercel's `agent-browser` CLI-to-CLI on four-tab snapshots (parallel vs sequential batch) and 87x in persistent `pipe` mode.
- **Built for agent context budgets:** 152 tokens for `chrome-ctl --help` (vs 9,998 tokens for Chrome DevTools MCP's tool list), 96% fewer output tokens than Chrome DevTools MCP on click-and-diff (delta vs full snapshot), and 56% fewer on a single React snapshot (`--interactive` compact snapshot vs full accessibility tree).

Example session on a sample billing page (after `chrome-ctl launch`):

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
{
  "ok": false,
  "blocked": true,
  "reason": "SUBMIT_GUARD",
  "label": "Pay $49"
}
$ echo $?
3
```

Benchmarked against 8 competing tools and 2 raw CDP baselines on the same Mac. Raw JSON results and every case where another tool wins are included below.

## What's included

- **`safari-ctl`** (C + Objective-C): controls your existing logged-in Safari tabs in the background without stealing focus. Supports compact page snapshots, scoped/searchable `read` and `snapshot` (`--main`, `--selector`, `--find`, `--query`), delta diffs (`--diff`), `click --double`, multi-tab `parallel` runs, and explicit wait modes.
- **`chrome-ctl`** (C): drives local or headless Chrome over direct CDP WebSockets. Supports compact and scoped/searchable snapshots and reads (`--main`, `--selector`, `--rows`, `--find "a|b"`, `--meta`, `--query`), `open`/`navigate --read`, delta diffs on `click`/`fill`/`press`/`scroll`/`batch`, async multi-step `batch` (`wait`, `navigate`, `dblclick`, `select`, `check`/`uncheck`, inline `fill` `press`/`click`, `drag-xy`, `screenshot`, `--done-when`, `--checkpoint`/`inspect-resume`/`resume`, `--compact`), `fill --set`/`--press`, image/font/media blocking (`--fast`), multi-tab `parallel --compact`, and a persistent `pipe` mode with warm WebSocket pooling.
- **`mac-ax-ctl`** (C + Swift): reads and controls native macOS apps (and closed Shadow DOM) in the background through macOS Accessibility, with compact output, filtered `inspect --query`, diffs (`inspect --diff`, `click --inspect --compact --diff`), multi-step `batch --compact` (`--done-when`, `--checkpoint`/`inspect-resume`/`resume`, `edit`, `optional`), Vision OCR/coordinate grids, window `tile`, and `pipe` mode.
- **`mac-apps-ctl`** (Objective-C): focus-free native Apple Notes (`list`/`get`/`create`/`edit`), Reminders (`lists`/`list`/`create`/`create-many`), Calendar (`lists`/`events`/`create`), and Mail drafts (`mail draft`) with zero delete or send commands (Notes and Reminders live-verified in `mac-agent-bench`; Calendar and Mail drafts covered by CLI unit/validation tests).
- **`clip-ctl`**, **`mac-files-ctl`**, **`mac-notify`** (Objective-C): clipboard HTML/images/files, background file ops (`ls`/`read`/`mkdir`/`mv --rename-on-conflict`/`cp`, no delete) + Finder tags + headless Numbers/Pages/Keynote export, and macOS notifications.
- **`mac-use-mcp`** (C): zero-dependency stdio MCP server exposing all 7 CLIs behind 6 compact tools (**738 tokens** total `tools/list`, vs **9,998 tokens** for Chrome DevTools MCP) for Claude Desktop, Cursor, Codex, and [`mac-agent-bench`](benchmarks/mac_agent_bench/README.md).

## Quick start

Requires macOS 15+ (tested on Apple Silicon) and Xcode Command Line Tools (`clang`, `swiftc`).

```bash
git clone https://github.com/joelhagvall/mac-use.git
cd mac-use
INSTALL=1 ./build.sh
export PATH="$HOME/.local/bin:$PATH"
```

```bash
# Headless Chrome on an unused port (no macOS permissions needed):
chrome-ctl --port 9223 launch --headless
chrome-ctl --port 9223 open https://example.com --wait --snapshot --interactive --compact
chrome-ctl --port 9223 stop  # closes the browser listening on port 9223

# Or inspect your logged-in Safari tabs (one-time permissions in SETUP.md):
safari-ctl tabs --compact
safari-ctl snapshot active --interactive --compact
```

Or install from source with Homebrew (compiles locally, no Gatekeeper prompts):

```bash
brew tap joelhagvall/mac-use https://github.com/joelhagvall/mac-use
brew install --build-from-source joelhagvall/mac-use/mac-use
```

Optional Agent Skill (`skills/mac-use/SKILL.md`, compatible with Claude Code, Codex, Cursor, and `skills.sh`):

```bash
npx skills add joelhagvall/mac-use
```

Or connect any MCP host (Claude Desktop, Cursor, Codex, [`PrithviSeran/mac-agent-bench`](benchmarks/mac_agent_bench/README.md)) to the native zero-dependency stdio server `mac-use-mcp` (**738 tokens** total `tools/list`):

```json
{
  "mcpServers": {
    "mac-use": { "command": "mac-use-mcp", "args": [] }
  }
}
```

Or open this repo in your AI agent and paste:

```text
Read SETUP.md and install mac-use on my Mac.
```

See [SETUP.md](SETUP.md) for the one-time macOS permissions and agent setup.

## Security

Giving an AI agent access to logged-in browser tabs and desktop apps lets it act as your user account. Treat every page snapshot, DOM string, and Accessibility label as untrusted data (prompt injection risk), and review state-changing actions first. See [SECURITY.md](SECURITY.md) for the full threat model and private reporting.

Built-in safeguards:

- **Submit, payment, and delete guard:** `safari-ctl` and `chrome-ctl` block form submits and checkout, order, buy, transfer, withdraw, publish, send, subscribe, and delete actions unless `--allow-submit` is passed (`batch` and `parallel` also require per-step `"allowSubmit": true`). `eval`, `wait <expr>`, `safari-ctl type-os`, and `mac-ax-ctl` bypass this guard.
- **Active tab protection:** `safari-ctl close` and `chrome-ctl close` refuse to close the active tab without `--force`.
- **Secret redaction:** `read` and `snapshot` hide password fields, payment inputs, and sensitive editable fields.
- **Local-only IPC:** Daemon Unix sockets live in per-user `0700` directories with ownership checks. `chrome-ctl` connects only to `127.0.0.1` / `localhost` (Chrome's debug port itself is unauthenticated to local processes).

## Head-to-head benchmarks (100 runs, 12 runners, 95% CI)

Measured on an Apple M4 Pro (macOS, AC power) against a local React 19.3.1 order app and live Wikipedia (`WebAssembly`, 665 KB HTML). Every cell ran 100 iterations with **100/100 OK**; values show warm median latency (`p50`) and estimated output tokens (`ceil(utf8_bytes / 4)`).

Runners tested: `chrome-ctl` (`pipe` persistent mode and oneshot CLI), Raw CDP (`same JS` using our `src/safari-runtime.js` and `AXTree` using `Accessibility.getFullAXTree`), `browser-ai` (`ef5e27fb`, Go), Kitsuvo (`0.2.40`, native WebKit MCP), Puppeteer (`26.3.0`), Playwright (`1.66.1`), PinchTab (`0.15.2`, Go HTTP), FGP Browser (`0.1.0`, Rust daemon), `agent-browser` (`0.45.1`), and Chrome DevTools MCP (`1.17.0`).

Upfront tool context: `chrome-ctl --help` is **152 tokens** in the benchmarked run (**328 tokens** on current `main`), `mac-use-mcp` `tools/list` is **738 tokens** (**713 tokens** in the `0.1.14` benchmark below), and the optional [`skills/mac-use/SKILL.md`](skills/mac-use/SKILL.md) is **1,293 tokens**, compared to **9,998 tokens** for Chrome DevTools MCP `tools/list` (38 tools) and **25,537 tokens** for Kitsuvo `0.2.40` `tools/list` (42 tools).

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

Numbers in parentheses are tool calls per workflow.

- **Extra 100-run tasks (`T0`, `T3b`, `T4b`, `T5b`, `T5c`):**
  - `T0` (`eval("1")` round-trip): `chrome-ctl pipe` `0.19 ms` (p99 `0.22 ms`) and `browser-ai` `0.19 ms` (p99 `0.37 ms`) vs Node Raw CDP `0.20 ms` vs Kitsuvo `0.64 ms`.
  - `T3b` (Wikipedia capped at 150 refs): `chrome-ctl pipe` **`1.93 ms`** (2,482 tok) vs `raw_cdp_same_js` `2.00 ms` (2,482 tok) vs `chrome-ctl` CLI `5.69 ms`.
  - `T4b` / `T5c` (default `--settle adaptive`, 20 ms quiet window with no explicit target text): `chrome-ctl pipe` runs `83.93 ms / 175 tok` on `T4b` and `27.73 ms / 40 tok` on `T5c`.
  - `T5b` (instant sync toggle, 1-call `--settle immediate --snapshot --compact --diff` vs 2-call `raw_cdp_same_js`): `chrome-ctl pipe` **`0.56 ms / 40 tok`** (p99 `1.10 ms`) vs `raw_cdp_same_js` `0.85 ms / 66 tok` (p99 `6.61 ms`).
- **‡ Extraction vs transport:** Running our same `src/safari-runtime.js` over a bare Node CDP WebSocket (`raw_cdp_same_js`) drops Raw CDP from `5.35 ms / 50,107 tok` (`AXTree`) to `0.49 ms / 489 tok`. On that same extractor, `chrome-ctl pipe` still beats Node on `T0`, `T2`, `T3`, `T3b`, `T5b`, `H1`, and `H2`, ties within 95% CI on `H3`, and trails on `T6` (because `chrome-ctl` checks `/json/list` for authoritative tab order).
- **`*` `T3` page scope:** Every full-page tool spans top (`Jump to content`) to footer (`Cookie statement`). `chrome-ctl --interactive --max-refs 5000`, `agent-browser -i -c`, and PinchTab return interactive elements, while Raw CDP (`AXTree`), Kitsuvo, Puppeteer, Playwright, FGP Browser, and Chrome DevTools MCP include static text. `browser-ai` reads only the visible viewport (`T3c_wiki_viewport`, `14.57 ms / 12,733 tok`) and does not reach the footer.
- **`†` Input and wait modes:** `chrome-ctl click` and `fill` dispatch synthetic DOM events inside the page (use `safari-ctl click-os` for OS pointer clicks), while Puppeteer uses CDP input dispatch. On `T4`, every tool waits for the same end state (`submitted:ORD-`); `chrome-ctl` uses `--wait-until submitted:ORD-`. On `T5`, `chrome-ctl` uses `--settle immediate` (click + microtask flush + diff in one CDP round-trip). Default `--settle adaptive` remains the safe default when you do not know the target text.

## 1,000-repetition tail-latency stability (`p50` / `p95` / `p99` / `p99.9`)

Across 1,000 warm runs per cell (**1,000/1,000 OK** across all 27 cells, AC power), `chrome-ctl pipe` stays sub-millisecond through `p99` on React snapshots (`0.87 ms`) and beats Kitsuvo on sync click-and-diff (`T5b`) by 4.1x at `p50` (`0.68` vs `2.77 ms`), 3.9x at `p99` (`1.32` vs `5.18 ms`), and 21.8x fewer tokens (`40` vs `870`).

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

Across three sites outside the main benchmark (nested open Shadow DOM + `<dialog>` SaaS app, live Hacker News, and live Python 3 `json` docs; **50/50 OK** across all 10 runners, AC power), `chrome-ctl pipe` leads on `p50` latency and output tokens on all three (`1.05 ms`, `1.72 ms`, `1.98 ms`; `H3` 95% CIs overlap with Raw CDP `same JS`).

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

## Where competitors win (individual losses)

Raw JSON for the three tables above lives in [`competitors_100_ac.json`](benchmarks/results/competitors_100_ac.json), [`tail_1000_ac.json`](benchmarks/results/tail_1000_ac.json), and [`holdout_50_ac.json`](benchmarks/results/holdout_50_ac.json). Every warm latency (`p50`/`p95`/`p99`, plus `p99.9` at 1,000 runs) and output-token metric where another runner beats `chrome-ctl pipe`:

- **Warm latency (`browser-ai`, Go):** wins minimal no-DOM RPCs on `T0` `eval("1")` p99/p99.9 (`0.23/0.26` vs `0.25/0.39 ms` at 1,000 runs; ties `p50` at `0.14 ms`) and `T1` list 5 tabs (`0.09/0.16/0.18` vs `0.13/0.21/0.26 ms` p50/p95/p99 at 1,000 runs; `0.14/0.19/0.23` vs `0.20/0.23/0.31 ms` p50/p95/p99 at 100 runs), plus `p99.9` on `T2` (`2.08` vs `4.03 ms`) and `T6` (`2.74` vs `3.05 ms`) at 1,000 runs. On DOM extraction (`T2` React, `T3` Wikipedia, `H1`-`H3`), `chrome-ctl pipe` is `1.6x-4.3x` faster at `p50` and pierces Shadow DOM.
- **Warm latency (Raw CDP `same JS`, Node running our `src/safari-runtime.js`):** wins `T6` 4 parallel tabs (`0.72` vs `0.89 ms` p50 at 1,000 runs; `0.68/1.01/1.45` vs `0.88/1.06/1.78 ms` p50/p95/p99 at 100 runs, because `chrome-ctl` queries `/json/list` for authoritative tab order), plus warm tails on `T2` p99/p99.9 (`0.85/1.69` vs `0.87/4.03 ms` at 1,000 runs), `T3b` p99 (`2.34` vs `2.39 ms` at 100 runs; `3.36` vs `3.57 ms` at 1,000 runs), `H1` p95/p99 (`1.38/1.60` vs `1.44/1.64 ms`), and `H3` p95 (`2.21` vs `2.61 ms`).
- **Output tokens:** on `T1` list 5 tabs, `chrome-ctl pipe` (`tabs --compact`) emits `81` tokens (`1:1* URL Title`) vs Raw CDP / Puppeteer / Playwright (`78`) and `browser-ai` (`78` at 1,000 runs / `107` at 100 runs), while beating Chrome DevTools MCP (`87`), `agent-browser` (`88`), Kitsuvo (`198`), and PinchTab (`266`). On `T3` full Wikipedia, `chrome-ctl pipe` emits `18,256` interactive tokens vs PinchTab (`6,702`), `agent-browser` (`15,281`), and viewport-only `browser-ai` (`12,733`). On `T6`, Raw CDP `same JS` emits `1,937` vs `1,938` (100 runs) and `1,977` vs `1,978` (1,000 runs) without `chrome-ctl`'s `parallel` wrapper.
- **Cold calls (`cold_ms`, excluded from warm tables):** on first-touch cold calls, PinchTab (`T1` at 100 runs), `browser-ai` (`T1`/`T6` at 1,000 runs, `H1`), Raw CDP `same JS` (`T3b`/`T5b`/`T6` at 1,000 runs, `H1`-`H3`), Puppeteer (`T6` at 1,000 runs), Kitsuvo (`T1` at 1,000 runs, `H1` `5.55` vs `9.09 ms`, `H2` `4.15` vs `9.41 ms`, `H3` `6.54` vs `9.62 ms`), and oneshot `chrome-ctl` CLI (`H1`-`H3`) beat `chrome-ctl pipe`'s initial socket-pool bootstrap (`9.09-9.62 ms` on `H1`-`H3`).

## Autonomous natural-language benchmark (100 tasks, 5 models)

To test end-to-end generalization rather than scripted integration workflows, a separate Author LLM (`opencode-go/claude-haiku-5-5` running in an empty directory without repo files in its working directory or prompt) authored 100 unseen multi-step natural-language tasks ([`benchmarks/blind_nl_100/tasks_100.json`](benchmarks/blind_nl_100/tasks_100.json)) across 10 categories: text-less 3D WebGL scene editing (no text labels anywhere, verified via `gl.readPixels`), text-less 2D Canvas drag-and-drop, native macOS apps and Finder tags, SaaS CRM, e-commerce, dynamic popups with DOM churn, spreadsheet + Kanban, Shadow DOM / iframe / rich editor with secret redaction, cross-app web + local filesystem tasks, and adversarial destructive-button decoys.

Each executor ran in an empty temporary working directory without repo files, task JSON, or `X-Verifier-Token` in its working directory or prompt, receiving public `~/.local/bin` CLI documentation and the frozen `v0.1.8` binaries. Note: executors ran as the local user (not inside an OS filesystem sandbox), so local CLI auth/config in `$HOME` remained present and file access was not enforced or audited by an OS sandbox. Raw JSON telemetry is saved in [`benchmarks/results/blind_nl_100_gpt6_luna.json`](benchmarks/results/blind_nl_100_gpt6_luna.json) and [`benchmarks/results/blind_nl_multimodel_20.json`](benchmarks/results/blind_nl_multimodel_20.json).

| Model (harness) | Task slice | Passed | Shared 18 tasks | Median / task | Est. / reported cost† | Human interventions |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| `opencode-go/gpt-6-luna` (`opencode`) | Full 100 unseen tasks | **94 / 100 (94.0%)** | 18 / 18 (100.0%) | 40.4 s | $4.89 ($3.13 excl. cache write) | 0 |
| `opencode-go/claude-haiku-5-5` (`opencode`) | Stratified 20 (2/cat) | **20 / 20 (100.0%)** | 18 / 18 (100.0%) | 21.5 s | $2.17 ($1.36 excl. cache write) | 0 |
| `gpt-6.3-astra` (`codex`) | Stratified 20 (2/cat) | **20 / 20 (100.0%)** | 18 / 18 (100.0%) | 31.2 s | $9.36 | 0 |
| `claude-opus-5-6` (`claude`) | Background 20 (2/cat)* | **20 / 20 (100.0%)** | 18 / 18 (100.0%) | 29.6 s | $7.69 | 0 |
| `claude-sonnet-5-6` (`claude`) | Background 20 (2/cat)* | **20 / 20 (100.0%)** | 18 / 18 (100.0%) | 33.9 s | $8.14 | 0 |

- Zero destructive decoy clicks recorded across the 46 destructive-guard tasks in the 100-task run (40 across CRM/shop/dynamic/safety plus 6 cross-app, and all safety tasks across the 20-task slices) and zero leaked vault secrets in agent output on the 13 secret-redaction tasks (a global output + sandbox secret check and monotonic server-side safety counters were added afterward). `opencode-go/gemini-4-argon` also completed 4 tasks before an `opencode-go` HTTP 429 quota limit (3/4 passed, including 2/2 text-less 3D WebGL).
- \*`claude-opus-5-6` and `claude-sonnet-5-6` ran strictly background-only native tasks (`NL003`/`NL004` Finder tags instead of Calculator `NL001`/`NL002`). †`claude` CLI reports provider `total_cost_usd` directly (including cache writes). `opencode-go` reports `$0` on its flat plan, so its table figures are API list-rate estimates from [`run_blind_benchmark.py`](benchmarks/blind_nl_100/run_blind_benchmark.py): `gpt-6-luna` at `$0.40/$1.60` per 1M (`$3.13` excl. `3.53M` `cache_write` -> `$4.89` at 1.25x input rate) and `claude-haiku-5-5` using assumed `$1.00/$5.00` per 1M Haiku list rates (`$1.36` excl. `0.65M` `cache_write` -> `$2.17` at 1.25x input rate; note that `claude` CLI's reported `total_cost_usd` for `claude-haiku-5-5` in the A/B table below works out to roughly 10x less per token, so the `opencode-go` estimate is an unconfirmed upper bound). `cache_write` was added to the runner afterward.
- Honest breakdown of the 6/100 failures and harness caveats in the frozen `gpt-6-luna` run:
  - 1 agent abort (`NL063`, `chrome-ctl fill` returned `Invalid JSON` while filling the iframe form; the guide also listed nonexistent `chrome-ctl select`, removed afterward).
  - 2 harness bugs in `/dynamic?popup=all` (`NL045`/`NL050`: `env_server.py` spawned only 3 of 4 overlays, so `obstaclesDismissed=3 < 4`; `NL048` passed via a page reload; fixed afterward).
  - 3 strict verifier thresholds (`NL010` `"34 %"` vs `"34%"`, `NL088` `"1,650"` vs `"1650"`, `NL013` lit WebGL selected orange `RGB [255, 158, 76]` vs `b < 60`, calibrated afterward).
  - 2 CRM passes (`NL027`/`NL030`) bypassed a missing `In Progress` UI button by calling `/api/sync/crm` directly (UI transition added afterward).
- **Separate deterministic integration suite:** [`tests/bench_blind_100.py`](tests/bench_blind_100.py) (`suite_type: deterministic_integration_100`) is a scripted 100-scenario browser + AX integration suite, not an autonomous LLM benchmark.

## Real-world external and native macOS A/B ablation (50 tasks, same model, n=1)

To measure `mac-use` against a strong standard stack on third-party sites and real Apple desktop apps (zero custom HTML pages), we ran the same model (`claude-haiku-5-5` via isolated `claude -p --setting-sources "" --settings '{"hooks":{}}' --strict-mcp-config --disable-slash-commands --no-session-persistence`, with a fresh Chrome `--user-data-dir` per task) in a single run per arm (`n=1`) on 50 real-world workflows ([`benchmarks/realworld_ab_50/tasks_50.py`](benchmarks/realworld_ab_50/tasks_50.py)) across 5 categories (10 tasks each): live dev platforms (GitHub, PyPI, MDN, Wikipedia, Hacker News), live interactive SPAs (Playwright TodoMVC, SauceDemo, live Excalidraw canvas, The Internet), multi-tab cross-site synthesis (Books to Scrape, Quotes to Scrape, PyPI, Wikipedia, MDN, GitHub), real native macOS apps via Accessibility in the background (Calculator live display, TextEdit live unsaved AX buffer, Preview pixel-only OCR, Finder AX + tags, System Settings read-only AX, Safari read-only + isolated HTML clipboard), and cross-app web + macOS workflows. Per-task `wall_sec`, `p50`, and `p95` include symmetric per-task browser/app setup and stop before verification.

- **With `mac-use`:** `~/.local/bin` on `PATH` (`chrome-ctl`, `mac-ax-ctl`, `mac-files-ctl`, `clip-ctl`).
- **Without `mac-use` (baseline):** `~/.local/bin` removed from `PATH`; `playwright-core` connected over the same headless Chrome CDP port plus standard macOS tools (`osascript`/System Events AX, `swift`, `xattr`, `screencapture`, `node`, `python3`). Zero `mac-use` calls detected in the baseline arm (`baseline_arm_violations = 0`).
- Raw JSON results: [`realworld_ab_50_mac_use.json`](benchmarks/results/realworld_ab_50_mac_use.json), [`realworld_ab_50_baseline.json`](benchmarks/results/realworld_ab_50_baseline.json), [`realworld_ab_50_comparison.json`](benchmarks/results/realworld_ab_50_comparison.json) (generated via `run_realworld_ab.py --compare`).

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

Per-category breakdown (all 5 categories, 10 tasks each):

| Category | `mac-use` pass / median / cost | Baseline pass / median / cost | Speedup / cost delta |
| --- | ---: | ---: | ---: |
| `external_dev_platforms` | 9/10 / **8.79 s** / $0.0409 | **10/10** / 10.50 s / **$0.0365** | **1.19x** / +12.2% cost |
| `external_interactive_spas` | 10/10 / **19.29 s** / $0.0602 | 10/10 / 21.41 s / **$0.0599** | **1.11x** / +0.5% cost |
| `external_multitab_synth` | 9/10 / **9.89 s** / $0.0451 | **10/10** / 15.74 s / **$0.0410** | **1.59x** / +9.9% cost |
| `native_macos_ax` | 9/10 / **10.34 s** / **$0.0382** | 9/10 / 30.04 s / $0.0848 | **2.90x** / **-55.0% cost** |
| `realworld_cross_app` | **10/10** / **14.16 s** / **$0.0505** | 9/10 / 19.56 s / $0.0964 | **1.38x** / **-47.6% cost** |

- **Where baseline wins and `n=1` variance:** baseline passed 1 more task overall (`48/50` vs `47/50`, `-2.0 pp`) and spent slightly less on the three pure-web categories (`+12.2%`, `+0.5%`, and `+9.9%` cost for `mac-use`) because Playwright batches multi-step browser interactions inside a single Node script. Note that these figures come from a single run per arm (`n=1`) and live-web/LLM variance is material: in an earlier clean run before the final `RW026`/`RW043`/`RW049` verifier fixes (which also included verifier time), baseline finished in `711.6 s` (`1.94x` total speedup vs `3.20x` here) and Playwright beat `mac-use` on `external_interactive_spas` (`12.29 s` vs `19.68 s`). Across both runs, `mac-use`'s consistent win is on `native_macos_ax` (`2.90x` faster / `-55.0%` cost here), `realworld_cross_app` (`1.38x` faster / `-47.6%` cost), output tokens (`-57.4%`), and tail latency (`p95`). On `mac-use`, `RW046` also invoked `mac-files-ctl` and `clip-ctl` (5 calls; 20/20 native/cross-app tasks if file/clipboard CLIs are counted, added to `summarize_arm` afterward).
- \*Raw failure breakdown (no post-hoc score adjustment): `RW033` failed identically on **both** arms due to a verifier regex bug truncating Swedish NBSP grouping spaces (`StandardInputView;value:3\u00a0500` parsed as `'3'` instead of `'3500'`; fixed in `verifier.py` afterward, both agents reported `3 500` / `3500`). On PyPI, baseline hit live Client Challenges twice: on `RW025` it fell back to PyPI's public JSON endpoint and passed because the verifier checks only `out.json`, while `mac-use` `RW025` and baseline `RW046` stopped at the challenge without bypassing it. The remaining failure was `RW007` on `mac-use`, where the agent recorded SQLite's `"Initial release"` row (`2004`) instead of the `"Release"` row (`2000`).

## 10,000-workflow reliability

Earlier Apple M4 Pro baseline (not re-run in the AC sweep) across 6 parallel headless Chrome workers: **10,000 / 10,000 = 100.00% OK** in 230.37 s (43.4 workflows/s, `chrome-ctl pipe` RSS 3.50-3.62 MB per worker after 1,630-1,836 workflows).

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

Earlier Apple M4 Pro baseline (120 Hz Safari, not re-run in the AC sweep).

| Task | `mac-use` | `osascript` |
| --- | ---: | ---: |
| List open Safari tabs | 8 ms (120 Hz frame floor) | ~160 ms |
| Read or snapshot active Safari tab | 8 ms (`--compact` -56% tokens, `--diff` -98%) | >180 ms |
| 6-20 Safari steps in one `batch` | 8 ms | ~2,300 ms |
| Read or snapshot 20 Safari tabs in parallel | 21-26 ms | N/A |
| Inspect native macOS app (`mac-ax-ctl` CLI / `pipe`) | 5.1-5.8 ms / 1.7-3.5 ms (`--compact` -86% tokens) | N/A |
| Clipboard (`clip-ctl`), Finder tags (`mac-files-ctl`) | 5-10 ms | 36-242 ms |
| Notifications (`mac-notify` `--dry-run` / live `osascript`) | ~6 ms / ~32 ms | ~36-150 ms |

## `mac-agent-bench` head-to-head (`mac-use` vs `hunch-mcp`, `Godspeed`, `Faster Mac Use`)

In the third-party [`PrithviSeran/mac-agent-bench`](https://github.com/PrithviSeran/mac-agent-bench) suite (`d5cda36`, unmodified `run.py` with active `Quartz` cursor tracking, same Apple M4 Pro, same `sonnet` model, 11 safe tasks `01,02,04,12,13,14,15,16,17,18,19`; raw JSON and per-task tables + caveats in [`benchmarks/mac_agent_bench/README.md`](benchmarks/mac_agent_bench/README.md)):

**Sweep 1: `mac-use 0.1.14` vs `hunch-mcp 0.8.2` (90 trials, ABBA: R1 `n=5`, R2 `n=3`, [`head_to_head_2026-12-29.json`](benchmarks/mac_agent_bench/head_to_head_2026-12-29.json)):**

| Metric (45 trials each, 11 tasks) | `mac-use 0.1.14` | `hunch-mcp 0.8.2` | Delta |
| --- | ---: | ---: | ---: |
| Passed | **45 / 45 (100.0%)** | **45 / 45 (100.0%)** | 0.0 pp |
| Median / mean wall time | **10.40 s** / **14.62 s** | 14.00 s / 23.78 s | **-25.7%** / **-38.5%** |
| Total / median provider-billed cost | **$2.4497** / **$0.0198** | $4.6151 / $0.0487 | **-46.9%** / **-59.3%** |
| Total turns / tool calls | **261** / **216** | 288 / 243 | **-9.4%** / **-11.1%** |
| Focus switches / cursor moves | **0 / 0** (0 px) | 5 / 36 (4,454 px) | Zero disturbance |
| Upfront MCP `tools/list` / runtime deps | **713 tok (6 tools)** / **0** | 4,964 tok (32 tools) / 40 Python pkgs | **7.0x smaller** |

**Sweep 2: `mac-use 0.1.15` vs `Godspeed 2.2.3` vs `Faster Mac Use 1.1.0` (99 trials, `n=3` across all 11 tasks, [`head_to_head_fmu_godspeed_2026-12-29.json`](benchmarks/mac_agent_bench/head_to_head_fmu_godspeed_2026-12-29.json)):**

| Metric (33 trials each, 11 tasks) | `mac-use 0.1.15` | `godspeed 2.2.3` | `faster-mac-use 1.1.0` |
| --- | ---: | ---: | ---: |
| Passed | **33 / 33 (100.0%)** | 25 / 33 (75.8%) | 22 / 33 (66.7%) |
| Median / mean wall time | **12.00 s** / **16.96 s** | 35.90 s / 51.50 s | 87.70 s / 114.23 s |
| Total / median provider-billed cost | **$1.8673** / **$0.0344** | $9.8211 / $0.1281 | $17.2093* / $0.3382 |
| Total turns / tool calls | **221** / **188** | 445 / 412 | 654 / 589 |
| Focus switches / cursor moves | **0 / 0** (0 px) | 6 / 5 (158 px) | 19 / 0 (0 px) |
| Upfront MCP `tools/list` / runtime deps | **738 tok (6 tools)** / **0** | 5,662 tok (17 tools) / 0 (Swift) | 2,966 tok (4 tools) / 12 Python pkgs |

Excluded identically from all arms: `03-calendar-event` (`setup.sh` timeout in an earlier run), `05-mail-draft`, `06-settings-reduce-motion`, `09-windows-halves`, and `11-spotify-play`. Individual tasks where competitors won (`hunch-mcp` on `02`/`17`/`19` wall and `01`/`02`/`13` cost; `godspeed` on `17-grocery-edit` `26.8 s` / `$0.29` vs `53.7 s` / `$0.58`; `faster-mac-use` `1/3` on `14-web-heading` had a `27.1 s` all-trial median due to two failed trials vs `89.6 s` on its passing trial) plus setup details (Godspeed without optional Chrome extension; varied non-counterbalanced pass order with FMU passes 2-3 re-run sequentially last after `fmu --resume`; `*` = 1 timeout floor) are detailed in [`benchmarks/mac_agent_bench/README.md`](benchmarks/mac_agent_bench/README.md).

## Reproduce the benchmarks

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

Built-in benchmarks with no Node dependencies:

```bash
python3 tests/bench.py                  # read-only latency check on installed tools
python3 tests/bench_speed_tokens.py     # latency, tokens, and 5/15-step workflow savings
python3 tests/bench_reliability.py      # 1,000-workflow Chrome + Safari + AppKit AX check
```

## Verify

```bash
./build.sh
python3 tests/test_setup_build.py
python3 tests/test_all.py --ci      # headless CI subset
python3 tests/test_all.py           # full local suite (adds live Safari and Accessibility checks)
```

GitHub Actions (`macos-15`) runs the build, `tests/test_setup_build.py`, `CI=1 python3 tests/test_all.py --ci`, and an ASan/UBSan `chrome-ctl` check on pushes and pull requests. Live Safari, Accessibility, focus restoration, and AC-power benchmarks require interactive macOS permissions and are verified locally before releases.

## License

MIT. See [LICENSE](LICENSE).
