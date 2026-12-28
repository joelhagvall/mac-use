# mac-use

Native browser and desktop automation for AI agents on macOS.

Built in C, Objective-C, and Swift. Control your logged-in Safari tabs in the background, drive Chrome over direct CDP WebSockets, and inspect native macOS apps via Accessibility.

340 µs React snapshots. 440 µs synchronous click-and-diff. Four parallel tab snapshots in 710 µs.

Benchmarked against 8 competing tools plus 2 raw CDP baselines on the same Apple M4 Pro: 20x faster than Vercel's `agent-browser` CLI-to-CLI on four-tab snapshots (parallel vs sequential batch; 101x in persistent `pipe` mode) and 96% fewer output tokens than Chrome DevTools MCP on click-and-diff (delta vs full snapshot; 56% `--interactive` compact snapshot vs full accessibility tree). Reproducible benchmarks, raw results, and individual losses included.

## What's included

- **`safari-ctl`** (C + Objective-C): controls your logged-in Safari tabs in the background over raw Apple Events (`AESendMessage`), with compact snapshots, delta diffs (`--diff`), multi-tab `parallel`, and explicit wait modes (`--settle immediate|adaptive`, `--wait-until <text>`).
- **`chrome-ctl`** (C): drives local or headless Chrome over CDP WebSockets with `--compact`, `--diff`, `--fast` asset blocking, `parallel`, explicit wait modes (`--settle immediate|adaptive`, `--wait-until <text>`), and zero-spawn NDJSON `pipe` mode (persistent page sockets + `Target.setDiscoverTargets` live target cache).
- **`mac-ax-ctl`** (C + Swift): inspects and controls native macOS apps through Accessibility (`AXUIElement` + `CGEvent`), with `--compact`, `--diff`, and `pipe` mode.
- **`clip-ctl`**, **`mac-files-ctl`**, **`mac-notify`** (Objective-C): clipboard HTML/images/files, Finder tags + headless iWork export, and macOS notifications.

## Quick start

Requires macOS 15+ (Apple Silicon tested; Intel x86_64 untested; CI verified on `macos-15`) with Xcode Command Line Tools (`clang`, `swiftc`).

```bash
git clone https://github.com/joelhagvall/mac-use.git
cd mac-use
INSTALL=1 ./build.sh
export PATH="$HOME/.local/bin:$PATH"
```

```bash
# Launch isolated headless Chrome and snapshot a page in one command (no macOS permissions needed):
chrome-ctl launch --headless
chrome-ctl open https://example.com --snapshot --compact
# Stop only if launch returned "alreadyRunning": false (to isolate on a separate port+profile, pass --port 9223 to all three commands):
chrome-ctl stop

# Or inspect your logged-in Safari tabs (requires one-time Safari Developer + Automation setup in SETUP.md):
safari-ctl tabs --tsv
safari-ctl snapshot active --interactive-only --compact
```

Or build from source with Homebrew (compiles locally in ~50 s cold / ~9 s warm rebuild with Xcode Command Line Tools, no Gatekeeper quarantine prompts):

```bash
brew tap joelhagvall/mac-use https://github.com/joelhagvall/mac-use
brew install --build-from-source joelhagvall/mac-use/mac-use
```

Optional Agent Skill (`skills/mac-use/SKILL.md`, compatible with Claude Code, Codex, Cursor, and `skills.sh`):

```bash
npx skills add joelhagvall/mac-use
```

Or open the repo in your AI agent and paste:

```text
Read SETUP.md and install mac-use on my Mac.
```

See [SETUP.md](SETUP.md) for the three one-time macOS permissions and optional agent setup.

## Security

Driving logged-in Safari tabs and native macOS apps gives an AI agent access to authenticated sessions. Treat every page snapshot, DOM string, and Accessibility label as untrusted data (prompt injection risk) and review actions before enabling state-changing flags. See [SECURITY.md](SECURITY.md) for the threat model and private vulnerability reporting.

Built-in safeguards:

- **Submit / payment / delete guard (`SUBMIT_GUARD_RE`, browser tools only):** in `safari-ctl` and `chrome-ctl`, clicking, pressing Enter on, or batching form submits or checkout/order/buy/transfer/withdraw/publish/send/subscribe/delete controls is blocked unless `--allow-submit` is passed (and in `batch` and `parallel`, both CLI `--allow-submit` and per-step/task `"allowSubmit": true` are required). `mac-ax-ctl` does not enforce this guard, `safari-ctl type-os` sends raw OS keystrokes without checking it, and `eval` and `wait <expr>` execute arbitrary JavaScript and bypass it.
- **Active tab protection:** `safari-ctl close` and `chrome-ctl close` refuse to close the active tab (whether targeted as `active`, `W:T`, or URL/title) unless `--force` is passed.
- **Secret redaction:** password inputs, payment fields, and sensitive editable regions are redacted in `read` and `snapshot` output.
- **Local-only IPC:** `safari-ctld` and `mac-ax-ctld` Unix sockets live inside `0700` per-user directories verified with `lstat`/`fstat` ownership checks; `chrome-ctl` connects only to `127.0.0.1` / `localhost` over Chrome's unauthenticated loopback CDP TCP port (any local process can reach a debug-port Chrome instance).

## Head-to-head benchmarks (100 runs, 12 runners, 95% CI)

Measured on an Apple M4 Pro (macOS, AC power, `PRI 31`, local Google Chrome via CDP plus Kitsuvo native WebKit, **100 runs per task**, warm p50 with 95% bootstrap CI and p99, **100/100 OK** across every measured cell). Each tool runs in its native interface against the same React 19.3.1 order console and live Wikipedia (`WebAssembly`, 665 KB HTML): `chrome-ctl` in persistent `pipe` and oneshot CLI modes, Raw CDP (`raw_cdp_same_js` running the same `src/safari-runtime.js` extractor and `raw_cdp` running `Accessibility.getFullAXTree`), `browser-ai` (`ef5e27fb`, pure Go + CDP), Kitsuvo (`0.2.40`, Apple-notarized native WebKit + headless stdio MCP), Puppeteer (`26.3.0`), Playwright (`1.66.1`), PinchTab (`0.15.2`, Go over HTTP keep-alive except `T6` which opens 4 concurrent connections per run), FGP Browser (`0.1.0`, Rust CLI against warm Unix-socket daemon), `agent-browser` (`0.45.1`, native ARM64 CLI with `batch`), and Chrome DevTools MCP (`1.17.0`, persistent stdio). Tokens are estimated as `ceil(utf8_bytes / 4)`.

Upfront schema/help context: `chrome-ctl --help` is **149 tokens** (the optional multi-tool [`skills/mac-use/SKILL.md`](skills/mac-use/SKILL.md) is **1,299 tokens**) vs Chrome DevTools MCP `tools/list` (**9,998 tokens** across 38 tools, 67x larger than `--help`) vs Kitsuvo `0.2.40` `tools/list` (**25,537 tokens** across 42 tools, 171x larger).

| Tool | `T1` List 5 tabs | `T2` React 19 snap | `T3` Wiki full* | `T4` Form + 40 ms stream† | `T5` Toggle + snap† | `T6` 4 tabs parallel |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **`chrome-ctl pipe`** (C) | 0.19 ms / 217 tok | **0.37 ms / 479 tok** | **7.30 ms** / 19,848 tok | **62.87 ms / 176 tok** (1) | **0.48 ms / 40 tok** (1) | 0.74 ms / 1,938 tok (1) |
| **`chrome-ctl` CLI** (C) | 2.21 ms / 217 tok | 3.20 ms / 479 tok | 10.65 ms / 19,623 tok | 65.37 ms / **176 tok** (1) | 3.61 ms / **40 tok** (1) | 3.81 ms / 1,937 tok (1) |
| Raw CDP (`same JS`‡) | - | 0.42 ms / 489 tok | 8.29 ms / 19,848 tok | - | - | **0.53 ms / 1,937 tok** (1) |
| Raw CDP (`AXTree`) | 0.26 ms / 78 tok | 5.01 ms / 50,107 tok | 125.35 ms / 1,024,232 tok | - | 5.43 ms / 50,136 tok (2) | 10.52 ms / 200,409 tok (1) |
| `browser-ai` (Go) | **0.14 ms** / 107 tok | 1.66 ms / 4,134 tok | 13.48 ms / 12,733 tok* | - | 33.08 ms / 4,135 tok (2) | 2.76 ms / 16,539 tok (1) |
| Kitsuvo (`0.2.40`, WebKit) | 0.21 ms / 198 tok | 1.06 ms / 1,913 tok | 15.63 ms / 58,467 tok | 72.91 ms / 1,226 tok (1) | 2.76 ms / 871 tok (1) | 9.56 ms / 7,700 tok (4) |
| Puppeteer (`26.3.0`) | 0.39 ms / 78 tok | 3.69 ms / 2,668 tok | 88.50 ms / 118,814 tok | 168.93 ms / 2,692 tok (1) | 16.62 ms / 2,671 tok (1) | 7.01 ms / 10,667 tok (1) |
| Playwright (`1.66.1`) | 0.68 ms / 78 tok | 3.61 ms / 1,663 tok | 33.84 ms / 38,638 tok | 201.21 ms / 1,692 tok (1) | 33.36 ms / 1,665 tok (1) | 4.67 ms / 6,656 tok (1) |
| PinchTab (`0.15.2`, Go) | 0.28 ms / 266 tok | 7.53 ms / 905 tok | 115.17 ms / 6,702 tok | - | 105.06 ms / 186 tok (2) | 11.97 ms / 3,622 tok (4) |
| FGP Browser (`0.1.0`, Rust) | - | 8.92 ms / 2,847 tok | 112.51 ms / 120,407 tok | - | 50.22 ms / 2,862 tok (2) | - |
| `agent-browser` (`0.45.1`) | 3.91 ms / 88 tok | 10.66 ms / 1,421 tok | 109.16 ms / 15,281 tok | 530.33 ms / 541 tok (1) | 66.71 ms / 193 tok (1) | 74.98 ms / 6,162 tok (1) |
| Chrome DevTools MCP (`1.17.0`) | 0.37 ms / 87 tok | 4.37 ms / 1,099 tok | 100.14 ms / 61,953 tok | 682.09 ms / 1,153 tok (3) | 250.18 ms / 1,110 tok (1) | 8.31 ms / 4,591 tok (4) |

Numbers in parentheses are tool calls per workflow.

- **100-run `T0`, `T3b`, `T4b`, `T5b`, and `T5c` breakdown:**
  - `T0` (`eval("1")`, including worker/pipe stdio IPC): `chrome-ctl pipe` `0.20 ms` (`[0.20, 0.21]`, p99 `0.30 ms`) and `browser-ai` `0.20 ms` (`[0.19, 0.20]`, p99 `0.30 ms`) vs Node Raw CDP `0.27 ms` (`[0.26, 0.27]`, p99 `0.72 ms`) vs Kitsuvo `0.43 ms` (`[0.43, 0.45]`, p99 `2.87 ms`).
  - `T3b` capped Wikipedia (150 refs): `chrome-ctl pipe` **`1.50 ms`** (`[1.49, 1.51]`, p99 `1.92 ms`, 2,793 tok) vs `raw_cdp_same_js` `1.56 ms` (`[1.55, 1.58]`, p99 `1.83 ms`, 2,793 tok) vs `chrome-ctl` CLI `4.52 ms`.
  - `T4b` / `T5c` default `--settle adaptive` (20 ms quiet window, no explicit predicate): `chrome-ctl pipe` measures `85.59 ms / 175 tok` on `T4b` and `29.22 ms / 40 tok` on `T5c` (`100/100 OK`).
  - `T5b` zero-settle sync toggle (`chrome-ctl pipe` 1-call `--settle immediate --snapshot --compact --diff` vs 2-call `raw_cdp_same_js`): `chrome-ctl pipe` **`0.48 ms / 40 tok`** (`[0.46, 0.49]`, p99 `0.96 ms`) vs `raw_cdp_same_js` `0.73 ms / 66 tok` (`[0.70, 0.75]`, p99 `9.71 ms`).
- **‡ Separating extraction from transport:** Running our same `src/safari-runtime.js` extractor over a bare Node CDP WebSocket (`raw_cdp_same_js`) drops Raw CDP from `5.01 ms / 50,107 tok` (`Accessibility.getFullAXTree`) to `0.42 ms / 489 tok`. On the exact same extractor, `chrome-ctl pipe` beats Node Raw CDP with non-overlapping 95% CIs on `T0`, `T2`, `T3`, `T3b`, `T5b` (1-RTT combined vs 2-RTT Node), and `H1`, ties at 95% CI on `H2` (lower p50 `1.24` vs `1.27 ms`) and `H3` (lower p50 `1.44` vs `1.50 ms`), and trails on `T6` p50 (due to authoritative `/json/list` ordering).
- **Headline derivation:** 1,000-run AC warm p50s give `340 µs` (`T2`), `440 µs` (`T5b`), and `710 µs` (`T6`). In the 100-run AC matrix, `T6` gives `74.98 / 3.81 = 19.7x` CLI-to-CLI (`74.98 / 0.74 = 101.3x` in `pipe` mode; `T5` gives `66.71 / 0.48 = 139.0x` pipe `--settle immediate` vs oneshot CLI; single-tab `T2` is `28.8x` pipe / `3.3x` CLI). `T5` gives `40` vs `1,110` tokens (`96.4%`, delta vs full snapshot) and `T2` gives `479` vs `1,099` (`56.4%`, `--interactive` compact snapshot vs full accessibility tree) against Chrome DevTools MCP.
- **`*` `T3` scope parity:** Every full-page tool spans top (`Jump to content`) to footer (`Cookie statement`). `chrome-ctl --interactive --max-refs 5000`, `agent-browser -i -c`, and PinchTab (`format=compact&filter=interactive`, IDPI disabled, `en.wikipedia.org` allowed) return interactive elements, while Raw CDP (`AXTree`), Kitsuvo (`output="full", max_chars=400000`), Puppeteer, Playwright, FGP Browser, and Chrome DevTools MCP include static text. `browser-ai`'s `snapshot.js` filters strictly to viewport-visible controls (`T3c_wiki_viewport`, `13.48 ms / 12,733 tok`), so it does not reach the footer; `chrome-ctl pipe` snapshots the full 665 KB page faster (`7.30 ms`) than `browser-ai` snapshots the viewport.
- **`†` Input semantics and wait modes (`--settle immediate|adaptive`, `--wait-until`):** `chrome-ctl click` and `fill` dispatch synthetic DOM events (`isTrusted=false`, bulk value assignment) inside the page runtime (for OS-level trusted pointer clicks in Safari, use `safari-ctl click-os`), whereas Puppeteer `page.click`/`page.type` uses CDP input dispatch (character-by-character typing in `T4`). On `T4`, every tool verifies the exact same end-state predicate (`submitted:ORD-`): `chrome-ctl` uses `--wait-until submitted:ORD-` (`62.87 ms / 176 tok`, p99 `70.96 ms`, CLI `65.37 ms`), beating Kitsuvo `browser_batch` + `wait_until` (`72.91 ms / 1,226 tok`, p99 `104.54 ms`) on both latency and 7.0x fewer tokens. On `T5`, `chrome-ctl` uses `--settle immediate` (1 single CDP RTT: click + microtask flush + diff snapshot, `0.48 ms / 40 tok`), beating Kitsuvo (`2.76 ms / 871 tok`) by 5.8x and 21.8x fewer tokens. Default `--settle adaptive` remains the safe default when the caller has no explicit end-state predicate (`T4b` `85.59 ms`, `T5c` `29.22 ms`). On the 100-run (99 warm samples) and 50-run (49 warm samples) tables, reported `p99` equals the warm sample maximum.

## 1,000-repetition tail-latency stability (`p50` / `p95` / `p99` / `p99.9`)

Run via `tests/bench_tail_1000.py --runs 1000` (1 warmup call + **1,000 measured warm iterations per cell**, **1,000/1,000 OK** across all 27 cells, AC power, `PRI 31`) so `p95` (rank 950), `p99` (rank 990), `p99.9` (rank 999, inherently sensitive at `n=1,000`), and `max` (rank 1,000) are distinct order statistics. Format below: `p50 / p95 / p99 / p99.9 ms`.

| Task | `chrome-ctl pipe` (C) | Raw CDP (`same JS` / `AX`) | `browser-ai` (Go) | Kitsuvo (`0.2.40`) | Playwright (`1.66.1`) | Puppeteer (`26.3.0`) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `T0` `eval("1")` | 0.15 / 0.20 / 0.24 / 0.29 | 0.17 / 0.25 / 0.31 / 3.03 | **0.14** / **0.18** / **0.21** / **0.25** | 0.36 / 0.61 / 0.81 / 1.43 | - | - |
| `T1` List 5 tabs | 0.15 / 0.22 / 0.28 / 0.35 | 0.21 / 0.73 / 1.68 / 2.29 | **0.10** / **0.14** / **0.17** / **0.22** | 0.18 / 0.24 / 0.30 / 0.43 | 0.53 / 0.70 / 0.98 / 1.40 | 0.29 / 0.36 / 0.43 / 0.59 |
| `T2` React 19 snap | **0.34** / 0.48 / **0.58** / **0.75** | 0.36 / **0.43** / 0.65 / 1.18 | 1.25 / 1.41 / 1.64 / 1.96 | 1.13 / 1.54 / 1.86 / 5.45 | 2.88 / 3.41 / 4.31 / 4.67 | 3.47 / 3.85 / 4.29 / 5.38 |
| `T3b` Wiki 150-ref | **1.47** / **1.73** / **1.96** / **3.14** | 1.51 / 1.76 / 2.00 / 3.42 | - | - | - | - |
| `T5b` Sync click+diff | **0.44** / **0.61** / **0.94** / **1.67** | 0.66 / 0.83 / 1.14 / 1.86 | - | 2.85 / 3.70 / 4.66 / 7.62 | - | - |
| `T6` 4 tabs parallel | 0.71 / 0.85 / 1.11 / 2.06 | **0.49** / **0.64** / **0.81** / **1.84** | 2.19 / 2.36 / 2.46 / 2.54 | 8.83 / 13.09 / 14.66 / 16.37 | 4.06 / 4.78 / 5.33 / 6.54 | 7.24 / 7.72 / 8.28 / 10.16 |

Across 1,000 repetitions on AC power, even `chrome-ctl pipe`'s `max` React snapshot (`0.97 ms`) stays sub-millisecond (faster than Kitsuvo's `p50` of `1.13 ms`), and 1-call `--settle immediate` click+diff (`T5b`) beats Kitsuvo by `6.5x` on p50 (`0.44` vs `2.85 ms`), `5.0x` on p99 (`0.94` vs `4.66 ms`), and `21.8x` fewer output tokens (`40` vs `870`).

## Additional 3-site holdout (50 runs, 10 runners)

Run via `tests/bench_holdout.py --runs 50` (**50/50 OK** across all 10 runners, AC power; at `n=49` warm samples `p99` equals the warm sample max) on three sites outside the primary benchmark fixture: a nested open Shadow DOM + `<dialog>` + 80-row SaaS workspace (`H1_shadow_spa`), live Hacker News (`H2_hn_live`, also sampled in the 10k reliability suite), and live Python 3 `json` docs (`H3_pydocs_live`).

| Tool | `H1` Shadow DOM SPA (p50 [95% CI], p99) | `H2` Live Hacker News (p50 [95% CI], p99) | `H3` Live Python docs (p50 [95% CI], p99) |
| --- | ---: | ---: | ---: |
| **`chrome-ctl pipe`** (C) | **0.77 ms** `[0.76,0.78]` p99 1.10 / **1,707 tok** | **1.24 ms** `[1.21,1.27]` p99 2.77 / **2,913 tok** | **1.44 ms** `[1.43,1.48]` p99 2.06 / **2,832 tok** |
| **`chrome-ctl` CLI** (C) | 3.50 ms `[3.40,3.59]` p99 3.92 / 1,748 tok | 3.96 ms `[3.87,4.04]` p99 5.11 / 2,962 tok | 4.29 ms `[4.21,4.36]` p99 4.94 / 2,872 tok |
| Raw CDP (`same JS`) | 0.84 ms `[0.82,0.89]` p99 2.74 / 1,748 tok | 1.27 ms `[1.26,1.29]` p99 3.79 / 2,963 tok | 1.50 ms `[1.46,1.53]` p99 1.75 / 2,873 tok |
| Kitsuvo (`0.2.40`, WebKit) | 2.18 ms `[2.01,2.45]` p99 3.07 / 6,825 tok | 2.61 ms `[2.47,2.69]` p99 3.45 / 6,984 tok | 5.35 ms `[5.26,5.53]` p99 7.18 / 14,771 tok |
| `browser-ai` (Go)* | 2.28 ms `[2.25,2.31]` p99 3.32 / 5,246 tok | 4.75 ms `[4.68,4.81]` p99 5.93 / 17,034 tok | 6.15 ms `[6.09,6.24]` p99 8.41 / 8,830 tok |
| Playwright (`1.66.1`) | 8.91 ms `[8.57,9.26]` p99 12.19 / 6,649 tok | 10.29 ms `[10.17,10.64]` p99 13.26 / 9,106 tok | 16.93 ms `[16.63,17.12]` p99 21.62 / 15,173 tok |
| Puppeteer (`26.3.0`) | 11.70 ms `[11.37,11.95]` p99 14.55 / 10,701 tok | 11.99 ms `[11.82,12.25]` p99 14.30 / 15,882 tok | 39.70 ms `[39.26,40.81]` p99 42.70 / 49,169 tok |
| Chrome DevTools MCP | 13.83 ms `[13.41,14.31]` p99 16.93 / 4,060 tok | 13.94 ms `[13.54,14.42]` p99 16.42 / 6,115 tok | 46.05 ms `[45.81,46.48]` p99 54.36 / 20,304 tok |
| Raw CDP (`AXTree`) | 15.60 ms `[15.37,16.11]` p99 19.96 / 151,962 tok | 17.04 ms `[16.91,17.15]` p99 19.54 / 143,090 tok | 58.51 ms `[58.06,59.43]` p99 61.95 / 472,272 tok |
| `agent-browser` (`0.45.1`) | 19.48 ms `[19.30,19.55]` p99 20.71 / 4,838 tok | 20.45 ms `[20.34,20.60]` p99 22.65 / 4,205 tok | 50.71 ms `[50.54,50.92]` p99 54.56 / 2,921 tok |

\*`browser-ai` reads viewport-visible light DOM only (it does not pierce nested Shadow DOM in `H1` or below-the-fold footer markers in `H2`/`H3`). All other tools (including Kitsuvo `0.2.40`) verify full-page markers including nested Shadow DOM buttons in `H1`.

## Where competitors win (individual losses)

Raw AC Power (`PRI 31`) JSON results for the three benchmark tables above (excluding the separate prior 10,000-workflow and Safari/AX tables below) are committed in [`benchmarks/results/competitors_100_ac.json`](benchmarks/results/competitors_100_ac.json), [`benchmarks/results/tail_1000_ac.json`](benchmarks/results/tail_1000_ac.json), and [`benchmarks/results/holdout_50_ac.json`](benchmarks/results/holdout_50_ac.json). Every warm `p50`/`p95`/`p99` (and `p99.9` at 1,000 runs) latency and output-token metric where another competing runner beats `chrome-ctl pipe`:

- **Warm latency (`browser-ai`, Go):** wins minimal no-DOM RPCs on `T0` `eval("1")` (`0.14/0.18/0.21/0.25` vs `0.15/0.20/0.24/0.29 ms` at 1,000 runs) and `T1` list 5 tabs (`0.10/0.14/0.17/0.22` vs `0.15/0.22/0.28/0.35 ms` at 1,000 runs; `0.14/0.16/0.18` vs `0.19/0.23/0.25 ms` p50/p95/p99 at 100 runs). On DOM extraction (`T2` React, `T3` Wikipedia, `H1`-`H3`), `chrome-ctl pipe` is `1.8x-4.5x` faster (100-run `T2` `4.5x`, 1,000-run `T2` `3.7x`) and pierces Shadow DOM.
- **Warm latency (Raw CDP `same JS`, Node running our `src/safari-runtime.js`):** wins `T6` 4 parallel tabs (`0.49/0.64/0.81/1.84` vs `0.71/0.85/1.11/2.06 ms` p50/p95/p99/p99.9 at 1,000 runs; `0.53/0.61/0.68` vs `0.74/0.86/1.00 ms` p50/p95/p99 at 100 runs, because `chrome-ctl` queries authoritative `/json/list` tab order), plus warm tails on `T2` p95 (`0.43` vs `0.48 ms` at 1,000 runs), `T3` p99 (`9.15` vs `11.15 ms` at 100 runs), `T3b` p99 (`1.83` vs `1.92 ms` at 100 runs), `H2` p95 (`1.55` vs `1.93 ms`), and `H3` p95/p99 (`1.67/1.75` vs `1.80/2.06 ms`).
- **Output tokens:** on `T1` list 5 tabs, `chrome-ctl pipe` emits `217` tokens (JSON with `window`, `tab`, `active`, `url`, `title`) vs Raw CDP / Puppeteer / Playwright (`78`), Chrome DevTools MCP (`87`), `agent-browser` (`88`), `browser-ai` (`107` at 100 runs / `78` at 1,000 runs), and Kitsuvo (`198`). On `T3` full Wikipedia, `chrome-ctl pipe` emits `19,848` interactive tokens vs PinchTab (`6,702`), `agent-browser` (`15,281`), and viewport-only `browser-ai` (`12,733`). On `T6`, Raw CDP `same JS` emits `1,937` vs `1,938` (100 runs) and `1,977` vs `1,978` (1,000 runs) without `chrome-ctl`'s `parallel` wrapper.
- **Cold calls (`cold_ms`, excluded from warm tables):** on first-touch cold calls, `browser-ai` (`T1` at 100/1,000 runs, `T6` at 1,000 runs, `H2`), Raw CDP `same JS` (`T3b`/`T5b`/`T6` at 1,000 runs, `H1`-`H3`), Kitsuvo (`H1` `5.36` vs `6.91 ms`, `H2` `3.97` vs `10.40 ms`), and oneshot `chrome-ctl` CLI (`H1`-`H3`) beat `chrome-ctl pipe`'s initial socket-pool bootstrap (`6.91-10.40 ms` on `H1`-`H3`).

## 10,000-workflow reliability

Prior Apple M4 Pro baseline run via `tests/bench_10k_realworld.py --workflows 10000 --workers 6` (not re-run in the AC `PRI 31` explicit-wait sweep; 6 parallel headless Chrome instances, **10,000 / 10,000 = 100.00% OK** in 230.37 s, 43.4 wf/s, pipe RSS 3.50-3.62 MB after 1,630-1,836 workflows per worker; each worker loads the four live public sites once into warm tabs and runs repeated snapshot/read/interaction cycles).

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

## Safari and native macOS speeds

Prior Apple M4 Pro baseline measurements (120 Hz Safari; not re-run in the AC `PRI 31` explicit-wait sweep).

| Task | `mac-use` | `osascript` |
| --- | ---: | ---: |
| List open Safari tabs | 8 ms (120 Hz frame floor) | ~160 ms |
| Read or snapshot active Safari tab | 8 ms (`--compact` -56% tokens, `--diff` -98%) | >180 ms |
| 6-20 Safari steps in one `batch` | 8 ms | ~2,300 ms |
| Read or snapshot 20 Safari tabs in parallel | 21-26 ms | N/A |
| Inspect native macOS app (`mac-ax-ctl` CLI / `pipe`) | 5.1-5.8 ms / 1.7-3.5 ms (`--compact` -86% tokens) | N/A |
| Clipboard (`clip-ctl`), Finder tags (`mac-files-ctl`) | 5-10 ms | 36-242 ms |
| Notifications (`mac-notify` `--dry-run` / live `osascript`) | ~6 ms / ~32 ms | ~36-150 ms |

## Reproduce the benchmarks

Requires macOS with Xcode Command Line Tools, Python 3, Node.js 22.12+, and Google Chrome (the `--all` and `--kitsuvo` competitor downloads target Apple Silicon ARM64).

```bash
./build.sh
./tests/setup_bench_env.sh              # Playwright, Puppeteer, agent-browser, Chrome DevTools MCP, React 19
./tests/setup_bench_env.sh --all        # also fetches FGP Browser v0.1.0, PinchTab v0.15.2, and builds browser-ai (Go 1.27.5)
./tests/setup_bench_env.sh --kitsuvo    # also extracts pinned Kitsuvo 0.2.40 ARM64 into $BENCH_ENV_DIR/apps/Kitsuvo.app
python3 tests/bench_competitors.py --runs 100
python3 tests/bench_holdout.py --runs 50
python3 tests/bench_tail_1000.py --runs 1000
python3 tests/bench_10k_realworld.py --workflows 10000 --workers 6
```

`tests/setup_bench_env.sh` installs into `~/.cache/mac-use-bench` without downloading extra Chromium binaries.

Built-in benchmarks without Node dependencies:

```bash
python3 tests/bench.py                  # read-only latency check on installed tools
python3 tests/bench_speed_tokens.py     # latency, tokens, and 5/15-step workflow savings
python3 tests/bench_reliability.py      # 1,000-workflow Chrome + Safari + AppKit AX check
```

## Verify

```bash
./build.sh
python3 tests/test_setup_build.py
python3 tests/test_all.py --ci      # headless CI subset (Chrome CDP, runtime v7, protocol fuzz, wait modes)
python3 tests/test_all.py           # full local suite (also tests live Safari AppleEvents and Accessibility)
```

GitHub Actions (`macos-15`) runs `./build.sh`, `tests/test_setup_build.py`, `CI=1 python3 tests/test_all.py --ci`, and a separate ASan/UBSan `chrome-ctl` build on pushes to `main` and pull requests. Live Safari AppleEvents, live `mac-ax-ctl` Accessibility, focus/cursor restoration, and AC Power benchmarks require interactive macOS privacy permissions and are verified locally before each release tag rather than mocked in CI.

## License

MIT. See [LICENSE](LICENSE).
