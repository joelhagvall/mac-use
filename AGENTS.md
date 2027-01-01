# mac-use

- Safari and AX share the socket client `src/ctl-client.c`. Safari and Chrome share `src/safari-runtime.js`.
- Check [benchmark claims](BENCHMARKS.md) against `benchmarks/results/`.
- Keep C and [Blood MCP](MCP.md) compatible. Run [server checks](prototypes/blood-mcp/AGENTS.md) and [worker tests](benchmarks/blood/AGENTS.md).

## Verification

```bash
./build.sh
python3 -W error::ResourceWarning -m unittest tests/test_setup_build.py
CI=1 python3 tests/test_all.py --ci
python3 tests/test_all.py  # keep the Mac unlocked for AX and Safari screenshots
RUN_FOCUS_TESTS=1 python3 tests/test_all.py  # live focus and cursor restoration
```

For `src/chrome-ctl.c`, also run [ASan/UBSan](.github/workflows/ci.yml).

## Rules

- Keep live Safari tests read-only. Test DOM mutations only in isolated headless Chrome via raw CDP.
- Pipeline Safari AppleEvents through `aePipeline`. Do not add a Safari extension for speed.
- Enforce `SUBMIT_GUARD_RE` across click, press and batch without `--allow-submit`. Block `close active` without `--force`.
- Use `main` and plain commits without trailers.

## Standing delivery

After applicable checks pass, run `INSTALL=1 ./build.sh`, commit current-session changes and push to `main` without asking. For user-facing fixes and features, bump the patch in `VERSION` and push the `vX.Y.Z` tag. Ask only for minor or major bumps.
