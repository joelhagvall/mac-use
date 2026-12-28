# mac-use

Native macOS browser and desktop automation CLIs installed to `~/.local/bin` (C + Objective-C + Swift + Python).

## Layout
- `src/ctl-client.c` - shared pure-C binary-framed Unix socket client (~2 ms spawn + zero-spawn NDJSON `pipe` mode) for `safari-ctl` and `mac-ax-ctl`.
- `src/safari-ctld.m` + `src/safari-runtime.js` - native raw-`AESendMessage` Safari daemon (zero JXA/osascript) with keep-alive Unix socket loop, pipelined AppleEvents (`aePipeline`), speculative 1-AE tab cache (`gTabCache` + `gKnownTabs`), 1-AE cold runtime injection, zero-injection 1-AE inline `read` & `read-all`, pipelined `snapshot-all` and multi-tab `parallel`, active-tab index cache, single-pass `TreeWalker` v7 runtime (`checkVisibility` fast path, `--compact` token-minimal output, `--diff` delta snapshots), compound 1-turn primitives (`open`/`navigate`/`click`/`fill`/`batch --snapshot` with `--settle immediate|adaptive` and `--wait-until <text>`), flag-order-independent CLI, `CGEvent` OS input, `wait-download`, native `ScreenCaptureKit` screenshots (`--full-page` with `screencapture` fallback), cooperative AE scheduler, and 1-AE DOM batch coalescing.
- `lib/safari_ctl_client.py` - zero-dependency persistent keep-alive Python Unix-socket client for `safari-ctld` (0-spawn reuse).
- `src/chrome-ctl.c` - pure-C Chrome DevTools Protocol CLI (loopback only, ~2.8 ms oneshot CLI + zero-spawn persistent-WS `pipe` mode with `Target.setDiscoverTargets` live target cache and pooled multi-tab sockets at ~0.15-0.74 ms) sharing `src/safari-runtime.js` + 1-RTT runtime exec, `--fast` asset blocking (`Network.setBlockedURLs`), `--compact`/`--diff`, compound 1-turn `--snapshot` with `--settle immediate|adaptive` (1-RTT click+diff at ~0.44 ms) and `--wait-until <text>` (nav-resilient `MutationObserver`), and pthread-parallel `read-all`/`snapshot-all`/`parallel`.
- `src/mac-ax-ctl.swift` - warm native Swift Accessibility daemon (`mac-ax-ctld`) with keep-alive Unix socket loop, cached non-AppKit PID resolution, pre-bridged `CFArray` attribute batching, `--compact`/`--diff` output, Chromium/Electron `AXManualAccessibility`/`AXEnhancedUserInterface` fallback, and `CGEvent` OS input (`click-xy`/`move-xy`/`drag-xy`/`type`).
- `src/clip-ctl.m`, `src/mac-files-ctl.m`, `src/mac-notify.m` - standalone native macOS CLIs.
- `build.sh` - compiles all native binaries into `build/`; pass `INSTALL=1` to install atomically to `~/.local/bin` and `~/.local/share/mac-use`.
- `Formula/mac-use.rb` - source-built Homebrew formula (compiles locally via `build.sh` with zero Gatekeeper quarantine).
- `.github/workflows/ci.yml` + `release.yml` - single-job `macos-15` CI (build, setup/README parity, `--ci` headless tests, ASan/UBSan) and tag-triggered `v*` release CD verifying Homebrew source install + SHA-256.
- `skills/mac-use/SKILL.md` - optional Agent Skill for `skills.sh`, Claude Code, Codex, and Cursor.
- `SECURITY.md`, `CONTRIBUTING.md`, `.github/ISSUE_TEMPLATE/bug_report.yml`, `.github/pull_request_template.md` - security policy, contribution rules, and issue/PR templates.
- `benchmarks/results/` - committed AC Power (`PRI 31`) raw JSON benchmark outputs verified against `README.md` by `tests/test_setup_build.py`.
- `tests/` - self-contained E2E, raw-CDP headless Chrome DOM, persistent keep-alive/pipe, live AppKit AX, speed/token/workflow, head-to-head competitor, independent holdout, 1,000-rep tail-latency, and 1k/10k real-world reliability benchmarks and fuzz tests.

## Verification
```bash
./build.sh
python3 tests/test_setup_build.py
python3 tests/test_all.py --ci               # headless CI subset (runs on GitHub Actions macos-15)
python3 tests/test_all.py                    # full local suite (background-only, no window focus/cursor steal)
RUN_FOCUS_TESTS=1 python3 tests/test_all.py  # also runs live OS focus + cursor restoration subtests
```
Sanitizer build for `chrome-ctl`:
```bash
clang -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=undefined -DDEFAULT_SHARE_DIR="\"$PWD/build\"" src/chrome-ctl.c -o build/chrome-ctl-asan
CHROME_CTL_BIN=build/chrome-ctl-asan python3 tests/test_all.py test_chrome_hostile_replies test_chrome_settle_modes_and_wait_until
```
Latency of installed tools (read-only, under a minute):
```bash
python3 tests/bench.py
```
Install after green tests:
```bash
INSTALL=1 ./build.sh
```

## Rules
- Never send concurrent `AESendMessage` calls to Safari from the same process (triggers Apple's 500 ms `AE.framework` reply-port lock); always serialize individual AEs on `gAEQueue` and sleep off-queue.
- Never mutate live Safari tabs in automated tests; DOM mutation tests run in isolated headless Chrome via raw CDP, and live Safari tests are strictly read-only.
- Do not reintroduce a Safari extension for speed: its per-site permission prompt blocks page scripts in every tab until answered. Send several AppleEvents through `aePipeline` instead.
- Never use `Array.from` inside `src/safari-runtime.js` (sites like Goodreads monkey-patch it); use indexed loops.
- Keep `SUBMIT_GUARD_RE` enforced across all click/press/coalesced-batch paths unless `--allow-submit` is passed, and `close active` blocked unless `--force` is passed.
- Work on `main`; plain commit messages only (no trailers).
