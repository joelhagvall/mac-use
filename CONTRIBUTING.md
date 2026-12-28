# Contributing

Bug reports, reproducible benchmark adapter improvements, and focused bug-fix PRs are welcome. Scope each PR to one problem and include a regression test for every bug fix.

## Local checks

Requires macOS with Xcode Command Line Tools (`clang`, `swiftc`), Python 3, and Google Chrome.

```bash
./build.sh
python3 -W error::ResourceWarning -m unittest tests/test_setup_build.py
/usr/bin/python3 -W error::ResourceWarning -m unittest tests/test_setup_build.py
CI=1 python3 tests/test_all.py --ci
```

For changes in `src/chrome-ctl.c`, also run the ASan/UBSan check:

```bash
MAC_USE_VERSION="$(tr -d '[:space:]' < VERSION)"
clang -Wall -Wextra -Werror -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=undefined -fno-omit-frame-pointer \
  -DDEFAULT_SHARE_DIR="\"$PWD/src\"" -DMAC_USE_VERSION="\"$MAC_USE_VERSION\"" \
  src/chrome-ctl.c -o build/chrome-ctl-asan
CI=1 CHROME_CTL_BIN="$PWD/build/chrome-ctl-asan" python3 tests/test_all.py \
  test_chrome_hostile_replies test_chrome_pipe_push_cache_and_pool \
  test_chrome_settle_modes_and_wait_until test_v011_adversarial_regressions \
  test_messy_realworld_sites_and_compact_tokens
```

See [AGENTS.md](AGENTS.md) for repository rules and invariants.
