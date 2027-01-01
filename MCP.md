# mac-use over MCP

[Install the tools](SETUP.md) and choose one stdio server. Both run the same local CLIs with your macOS permissions.

| Start command | When to use it |
| --- | --- |
| `mac-use-mcp-blood --jobs auto` | Run independent calls together or pass results between stages. Blood scales from 1 to 16 workers. |
| `mac-use-mcp-blood --jobs 4` | Limit concurrency to four workers. Any fixed limit from 2 to 16 enables both group tools. |
| `mac-use-mcp` | Use the six direct tools with the C server. Blood also serves just these six by default (`--jobs 1`). |

## Connect a client

For clients that read `mcpServers`, add this entry. If the client cannot find the command on its PATH, use the absolute path from `command -v mac-use-mcp-blood`.

```json
{
  "mcpServers": {
    "mac-use": {
      "command": "mac-use-mcp-blood",
      "args": ["--jobs", "auto"]
    }
  }
}
```

For the C server, set `command` to `mac-use-mcp` and `args` to `[]`. Reconnect after changing the command or arguments. Check `tools/list` in the client.

- Both servers expose `browser`, `desktop`, `apps`, `clipboard`, `files` and `notify`. Pass CLI arguments as a string array in `args`. The browser defaults to Chrome. Set `"backend": "safari"` for Safari.
- Blood with multiple workers adds `parallel` and `workflow`. If you see only six tools, check the executable and `--jobs` on the active connection.

## Run independent calls

Use a direct tool for one read. For 2 to 16 independent calls on separate resources, send one `parallel` request. These `tools/call` parameters check two installed versions without opening an app.

```json
{
  "name": "parallel",
  "arguments": {
    "compact": true,
    "calls": [
      {"tool": "apps", "args": ["--version"]},
      {"tool": "files", "args": ["--version"]}
    ]
  }
}
```

On success, parse the first text block as JSON. Its `texts` array contains the unchanged CLI outputs in request order. The first names `mac-apps-ctl`, the second `mac-files-ctl`. The MCP option `compact` shortens the wrapper. A CLI flag such as `--compact` changes the output itself.

For browser calls, put the target immediately after the command. Use distinct Chrome tabs on one port. Before a grouped click, Blood resolves the Chrome targets to IDs and rejects duplicates. For Safari, use existing `W:T` positions and keep tab order stable. Use `batch` for several steps on one tab. Call browser `parallel`, `pipe` or `resume` directly.

## Pass a result to the next stage

Use `workflow` for up to 16 calls total. Calls in one stage run independently. A failed call or check stops later stages. Earlier changes stay in place.

Open `https://example.com/` once in a Chrome session managed by `chrome-ctl` on its default port. This workflow checks for exactly one match, reads that tab by ID and verifies its URL.

```json
{
  "name": "workflow",
  "arguments": {
    "compact": true,
    "stages": [
      {"calls": [{
        "tool": "browser",
        "args": ["tabs", "https://example.com/"],
        "expectJson": {"path": "/count", "op": "eq", "value": 1}
      }]},
      {"calls": [{
        "tool": "browser",
        "args": ["read", "@tab", "--meta"],
        "tabFrom": {"call": 0, "path": "/tabs/0/id"},
        "expectJson": {"path": "/url", "op": "eq", "value": "https://example.com/"}
      }]}
    ]
  }
}
```

Count calls from zero across all stages. Bindings read only earlier stages.

- `tabFrom` replaces `@tab` with a Chrome ID on the same port. Use `/tabs/0/id` for a JSON tab list or `/0` for `tabs --resolve`. Compact, TSV and URL-only lists omit IDs.
- Each call accepts one check. `expectJson` compares a scalar at a JSON Pointer. Use `eq` for typed equality or `lt`, `lte`, `gt`, `gte` for numbers. `expectContains` matches literal text. `expectEquals` includes whitespace and final newlines.

To **replace the clipboard** with the verified URL, add a fresh `idempotencyKey` to `arguments` and append this stage. Only `clipboard set-text -` accepts `stdinFrom`. Omit `path` to copy the whole output. The limit is 64 KiB.

```json
{"calls": [{
  "tool": "clipboard",
  "args": ["set-text", "-"],
  "stdinFrom": {"call": 1, "path": "/url"}
}]}
```

## Recover after a failure

Before a write, generate a random `idempotencyKey` (16 to 128 bytes, for example with `uuidgen`). Put it next to `calls` or `stages`. A single write can use a one-call group. Blood reserves the key before checking targets. A duplicate returns `-32001` even if the first attempt never finished. After a lost reply, inspect the target before deciding whether another write is needed.

1. Check the MCP error and the response shape before reading `texts`. Failed or truncated groups can return full `results` with original `indices`. Inspect `isError`, `truncated`, `checkFailed` and any `preflightError`.
2. Check `manualIndices` against actual state. A failed target check starts no calls in that stage. A running stage can finish partially. `skippedIndices` identifies later calls that never ran.
3. If a token is available, call the same tool with only `{"resume":"<token>"}` as its arguments. Omit `compact` and the key. Blood retries eligible `retryIndices` and continues pending workflow stages. Never resend a partial group. Tokens expire after five minutes and work once.

### Resume after a server restart

Before starting the server, set `MAC_USE_RETRY_DIR` to a private, absolute directory with mode `0700`. Keep the working directory, CLI directory, server version, timeout and [lock directory](SECURITY.md) stable.

| Token | Arguments after restart |
| --- | --- |
| `w1.` | Send only `resume` to `workflow`. Keep the token secret. It contains the key to the encrypted plan. |
| `r1.` | Send `resume` and `calls` to `parallel`. Include only the original failed reads in `retryIndices` order. |
| Other | Valid only in the original session. Inspect the target after a restart. |

Only the first server to claim a token can resume. A crash after that claim consumes the token. See the [server limits](prototypes/blood-mcp/AGENTS.md) and [recovery tests](benchmarks/blood/AGENTS.md).
