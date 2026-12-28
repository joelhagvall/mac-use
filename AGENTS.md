# mac-use

Native macOS browser and desktop automation CLIs installed to `~/.local/bin` and `~/.local/share/mac-use`.

## Shared files

- `src/ctl-client.c`: shared Unix-socket client compiled into both `safari-ctl` and `mac-ax-ctl`.
- `src/safari-runtime.js`: shared DOM runtime injected by both `src/safari-ctld.m` and `src/chrome-ctl.c`.
- `benchmarks/results/`: raw AC-power benchmark JSON verified against `README.md` by `tests/test_setup_build.py`.

## Verification

```bash
./build.sh
python3 -W error::ResourceWarning -m unittest tests/test_setup_build.py
CI=1 python3 tests/test_all.py --ci          # headless CI subset
python3 tests/test_all.py                    # full local suite (background-only)
RUN_FOCUS_TESTS=1 python3 tests/test_all.py  # adds live focus and cursor restoration checks
INSTALL=1 ./build.sh                         # install after green tests
```

For `src/chrome-ctl.c` changes, also run the ASan/UBSan command in `.github/workflows/ci.yml`.

## Rules

- Live Safari tests are strictly read-only; run all DOM mutation tests in isolated headless Chrome via raw CDP.
- Do not add a Safari extension for speed (per-site permission prompts block page scripts across tabs); pipeline AppleEvents through `aePipeline` instead.
- Keep `SUBMIT_GUARD_RE` enforced across click/press/batch paths without `--allow-submit`, and `close active` blocked without `--force`.
- Work on `main`; plain commit messages only (no trailers).
- Standing delivery: once all applicable verification gates pass (including ASan/UBSan for `src/chrome-ctl.c`), run `INSTALL=1 ./build.sh`, commit current-session changes, and push to `main` without asking; for user-facing fixes or features, also bump patch `VERSION` and push the `vX.Y.Z` tag (ask only for minor/major bumps).
