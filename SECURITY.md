# Security

Report vulnerabilities privately through [GitHub Security Advisories](https://github.com/joelhagvall/mac-use/security/advisories/new). Omit personal data, private URLs, page contents, credentials and resume tokens.

## Access

mac-use runs with your macOS permissions. It is **not a sandbox**. Any agent with CLI or MCP access can act in your logged-in tabs and desktop apps. Treat page text, DOM strings and Accessibility labels as untrusted input.

## Browser and desktop safeguards

- `SUBMIT_GUARD_RE` checks Safari and Chrome actions such as `click`, `fill`, `select` and `press`. Matched controls for submission, payment, transfers, publishing, sending, subscriptions and deletion require `--allow-submit`. Browser CLI `batch` and `parallel` also require `"allowSubmit": true` per guarded step.
- Custom labels can escape detection. `eval` and `wait <expr>` run arbitrary JavaScript. `safari-ctl type-os` sends raw keystrokes.
- `mac-ax-ctl` checks destructive labels on batch clicks, `click-ocr`, `dismiss` and app-targeted `click-xy` and `drag-xy`. A guarded batch click requires both `--allow-submit` and `"allowSubmit": true`. If a target lacks a usable Accessibility label, point checks may require [Screen Recording](SETUP.md#screen-recording).
- Standalone AX `click`, raw keyboard input and coordinates without `--app` lack those checks. Verify the target before using them.
- Closing the active tab requires `--force`, even when matched by position, title or URL.
- `read` and `snapshot` redact password, payment and sensitive editable fields. Explicit `eval` reads bypass redaction.

## MCP writes and retries

Both servers launch sibling CLIs. Point `MAC_USE_BIN_DIR` only at trusted executables. Blood's [group tools](MCP.md) can finish some writes before another call fails. Check actual state after cancellation, a timeout or a lost reply.

- Give every new group that writes a unique `idempotencyKey`. Blood records a digest before dispatch. A duplicate cannot start again, even if the first attempt failed. Receipts persist without expiry.
- All Blood servers for a user must share a stable, private `MAC_USE_LOCK_DIR` (default `~/.mac-use-mcp-locks`). Moving or clearing it loses duplicate protection. Other programs and orphaned CLI processes can act outside these locks.
- Use dedicated absolute directories with mode `0700` for lock and retry storage. With `MAC_USE_RETRY_DIR` set, Blood can persist failed read receipts and encrypted workflow plans. A `w1.` token contains the decryption key. Keep tokens out of logs, issues and chat.

## Local connections

Safari and AX use Unix sockets and input locks in per-user `0700` directories. The daemons check ownership and peer UID. Chrome connects only through loopback. Any local process can access Chrome's unauthenticated debug port.

The threat model excludes privilege escalation from an authorized shell and deliberate guard bypass through JavaScript.
