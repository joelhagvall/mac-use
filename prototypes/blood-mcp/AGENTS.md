# Blood MCP server

Build from the repository root with [Blood 0.0.28](../../SETUP.md). Edit sources here. The build stages them in `build/blood-src`, generates the version, checks locked dependencies, runs lint and verifies the compiled tool list.

```bash
WITH_BLOOD=1 ./build.sh
python3 -W error::ResourceWarning prototypes/blood-mcp/test_server.py -v
MAC_USE_MCP_BIN="$PWD/build/mac-use-mcp-blood" CI=1 python3 tests/test_all.py --ci
MAC_USE_MCP_BIN="$PWD/build/mac-use-mcp-blood" RUN_FOCUS_TESTS=1 python3 tests/test_all.py
```

Use disposable Chrome and AX fixtures. Keep live Safari read-only. Run the [recovery and worker checks](../../benchmarks/blood/AGENTS.md) before installing. Keep the six shared schemas identical to the C server and the [MCP examples](../../MCP.md) executable.

## Dispatch

- Match replies by request ID. Serial mode is the default. `--jobs auto` queues overflow in order, sends work to the first free worker and keeps one warm. Extra workers close idle pipes after two seconds.
- Groups reserve one slot per child until all finish. Reject overload before dispatch. Limits are 16 workers, 32 slots, 16 MiB of pending input and 2 MiB of output split equally across children.
- `--timeout SEC` defaults to 125 seconds per execution. `timeoutSec` overrides it per call. Cancellation skips queued work, interrupts running process groups and suppresses the reply. EOF drains accepted calls.
- Each worker reuses separate pipes for Chrome and Safari reads and AX `apps`, `inspect` and `get`. Always refresh Chrome tab lists and target checks. Writes, stdin, activation, daemon bypass and AX enablement use direct processes.
- Port changes, broken frames, cancellation and timeouts retire the pipe without MCP replay. Set `MAC_USE_CHROME_PIPE`, `MAC_USE_SAFARI_PIPE` or `MAC_USE_AX_PIPE` to `0` to isolate a backend.

## State and recovery

- Validate all workflow arguments up front and check targets before each stage. Pin Chrome targets in one `tabs --resolve` lookup. Preflight cannot validate selectors or arbitrary JavaScript. Bind values only to the argument positions in [MCP.md](../../MCP.md).
- Compare numbers as exact decimals with at most 128 bytes and a bounded exponent. Missing paths, ambiguous keys and type mismatches stop the stage.
- Lock pinned Chrome tabs separately. Unresolved writes lock the browser. Serialize Safari writes and file writes per tool to cover aliases and directory moves. Lock waits use the execution timeout. Keep [shared locks and key receipts](../../SECURITY.md) stable across restarts.
- Keep the latest four session tokens across both group tools. Only allowlisted reads and confirmed spawn failures can retry. Tab-specific parallel reads and unstarted writes need the original session.
- A restartable parallel receipt is an empty file. Encrypt pending workflow stages and inputs with AES-256-GCM. Keep at most 32 encrypted files per directory and sweep on new receipts. Pending Safari writes, unstarted write retries and unavailable storage require session-only recovery. Claim a receipt atomically before dispatch.
