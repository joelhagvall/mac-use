## Problem

<!-- What bug or gap does this PR fix? -->

## Change

<!-- Brief summary of the changes and why. -->

## Verification

- [ ] `./build.sh`
- [ ] `python3 -W error::ResourceWarning -m unittest tests/test_setup_build.py`
- [ ] `CI=1 python3 tests/test_all.py --ci`
- [ ] ASan/UBSan run (if C code changed)
