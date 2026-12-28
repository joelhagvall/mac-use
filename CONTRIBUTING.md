# Contributing

Bug reports, reproducible benchmark adapter improvements, and focused bug-fix PRs are welcome. Keep PRs small and scoped to one problem.

## Local setup and checks

Requires macOS with Xcode Command Line Tools (`clang`, `swiftc`), Python 3, and Google Chrome (for CDP tests).

```bash
./build.sh
python3 -W error::ResourceWarning -m unittest tests/test_setup_build.py
/usr/bin/python3 -W error::ResourceWarning -m unittest tests/test_setup_build.py
CI=1 python3 tests/test_all.py --ci
```

For C changes in `src/chrome-ctl.c`, also run the strict ASan/UBSan suite:

```bash
clang -Wall -Wextra -Werror -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=undefined -fno-omit-frame-pointer \
  -DDEFAULT_SHARE_DIR="\"$PWD/src\"" src/chrome-ctl.c -o build/chrome-ctl-asan
CI=1 CHROME_CTL_BIN="$PWD/build/chrome-ctl-asan" python3 tests/test_all.py \
  test_chrome_hostile_replies test_chrome_pipe_push_cache_and_pool test_chrome_settle_modes_and_wait_until
```

## Rules

- Never mutate live Safari tabs in automated tests. All DOM mutation tests run in isolated headless Chrome via raw CDP; live Safari tests must remain strictly read-only.
- Serialize Safari `AESendMessage` calls on `gAEQueue` (never send concurrent AEs from the same process).
- Never use `Array.from` in `src/safari-runtime.js` (some sites monkey-patch it).
- Include a focused regression test for every bug fix. See [AGENTS.md](AGENTS.md) for repo layout and invariants.
