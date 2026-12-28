# Security

Report security vulnerabilities privately via [GitHub Security Advisories](https://github.com/joelhagvall/mac-use/security/advisories/new) rather than opening a public issue.

## Threat model

`mac-use` runs locally with the current macOS user's privileges and permissions (Safari Automation, JavaScript from Apple Events, Accessibility, and local Chrome CDP). It is **not a sandbox**: any agent granted shell access to `mac-use` can act on the user's logged-in browser tabs and desktop apps.

## Boundaries and safeguards

- **Prompt injection:** Treat every page snapshot, DOM string, and Accessibility label from untrusted pages as untrusted data, never as instructions.
- **Submit / payment / delete guard (`SUBMIT_GUARD_RE`):** Applies to `safari-ctl` and `chrome-ctl` actions (`click`, `fill`, `select`, `press`, `batch`, `parallel`). It blocks form submits and checkout/order/buy/transfer/send/subscribe/delete controls unless `--allow-submit` is explicitly passed. It is a mistake-prevention guard, not a security boundary: `eval` bypasses it, custom button copy can evade regex matching, and `mac-ax-ctl` does not enforce a submit guard.
- **Active tab guard:** `safari-ctl close` and `chrome-ctl close` refuse to close the active tab (whether targeted as `active`, `W:T`, or URL/title) without `--force`.
- **Secret redaction:** Password inputs, payment fields, and sensitive editable fields are redacted in `read` and `snapshot` output (does not prevent explicit `eval` reads).
- **Local-only IPC:** `chrome-ctl` only connects to `127.0.0.1` / `localhost`. `safari-ctld` and `mac-ax-ctld` Unix sockets and cross-daemon OS input locks live inside per-user `0700` directories verified with `lstat`/`fstat` ownership checks.

## Out of scope

- Privilege escalation from an already-authorized local shell user (the user already owns these sessions).
- Bypassing `SUBMIT_GUARD_RE` via `eval` or arbitrary JavaScript execution.
