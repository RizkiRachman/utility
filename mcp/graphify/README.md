# graphify-mcp

A stdio MCP sidecar that walks a source directory and extracts a code graph
(`{nodes:[{id,kind,file}], edges:[{from,to,type}]}`) by sending each file to an
OpenAI-compatible gateway running a free model (`kilo-auto/free` on the Kilo
free lane via an OFM standalone gateway).

Zero runtime dependencies. Requires Node >= 22 (global `fetch`,
`AbortSignal.timeout`). The OFM gateway itself is not bundled; it must already
be running on the host or in another container.

## Files

| File | Purpose |
|------|---------|
| `server.mjs` | stdio MCP server (JSON-RPC 2.0 over stdin/stdout), one tool: `graphify` |
| `smoke-test.mjs` | end-to-end test: spawns the server, runs initialize / tools/list / tools/call against `fixture/` |
| `fixture/` | three tiny `.js` files used by the smoke test |
| `Dockerfile` | minimal `node:22-alpine` image |
| `package.json` | private, no dependencies, `bin` + `scripts` |

## Tool: `graphify`

| Argument | Type | Default | Description |
|----------|------|---------|-------------|
| `root` | string | required | Directory to walk |
| `max_files` | number | `12` | Max files sent to the model |
| `max_chars` | number | `5000` | Truncate each file to this many chars |
| `model` | string | `kilo-auto/free` | Gateway model id |
| `endpoint` | string | env `OFM_ENDPOINT` or `http://127.0.0.1:41899/v1/chat/completions` | Chat-completions URL |

Result: one JSON text content block with exactly
`{ "files": n, "skipped": n, "nodes": [...], "edges": [...], "model": "..." }`.
Only edges whose `from` and `to` both exist in `nodes` are kept. Files not
extracted (over the limit, unreadable, upstream error, unparseable model
output) count into `skipped`; `files` counts fully extracted files.

The walker skips `node_modules`, `.git`, `vendor`, `dist`, `build`, `.cache`,
`sandbox`, `.session`, any dotfiles, and credential-carrier files
(`settings.json`, `secrets.json`, `credentials.json`, `forward-key.json`).
Only `.js .mjs .cjs .ts .py .sh .java .go .rs .rb .md .json` files are selected.

## Environment variables

| Variable | Purpose | Default |
|----------|---------|---------|
| `OFM_ENDPOINT` | Chat-completions URL | `http://127.0.0.1:41899/v1/chat/completions` |
| `OFM_MODEL` | Model id | `kilo-auto/free` |
| `OFM_KEY_FILE` | Path to a JSON file with a `forwardKey` field | unset |
| `OFM_KEY` | Raw bearer token (used only if `OFM_KEY_FILE` is unset) | unset |
| `OFM_MAX_TOKENS` | Completion budget per file (retried at 2x if reasoning consumes it) | `2000` |

If neither `OFM_KEY_FILE` nor `OFM_KEY` is set, `graphify` returns a clean MCP
tool error. The key is never logged or echoed, and server diagnostics go to
stderr (stdout carries only the MCP protocol).

## Run locally

```bash
OFM_KEY_FILE=../data/settings.json node server.mjs
```

## Run with Docker

Build:

```bash
docker build -t graphify-mcp:latest .
```

The image does NOT contain the OFM gateway; it runs separately on the host (or
another container). On Linux, add `--add-host=host.docker.internal:host-gateway`
so the container can reach a gateway bound to the host loopback, and mount the
key file instead of passing the raw token:

```bash
docker run -i --rm \
  --add-host=host.docker.internal:host-gateway \
  -v /home/node/workspace/utility/sandbox/dsh-analysis/data/settings.json:/run/secrets/settings.json:ro \
  -e OFM_KEY_FILE=/run/secrets/settings.json \
  graphify-mcp:latest
```

`-i` keeps stdin open: the MCP protocol runs over stdio.

## Add as a custom MCP in opencode (snippet, NOT applied)

Local node process:

```json
{
  "mcp": {
    "graphify-mcp": {
      "type": "local",
      "command": ["node", "/home/node/workspace/utility/sandbox/dsh-analysis/graphify-mcp/server.mjs"],
      "environment": {
        "OFM_KEY_FILE": "/home/node/workspace/utility/sandbox/dsh-analysis/data/settings.json"
      },
      "enabled": true
    }
  }
}
```

Or via Docker:

```json
{
  "mcp": {
    "graphify-mcp": {
      "type": "local",
      "command": [
        "docker", "run", "-i", "--rm",
        "--add-host=host.docker.internal:host-gateway",
        "-v", "/home/node/workspace/utility/sandbox/dsh-analysis/data/settings.json:/run/secrets/settings.json:ro",
        "-e", "OFM_KEY_FILE=/run/secrets/settings.json",
        "graphify-mcp:latest"
      ],
      "enabled": true
    }
  }
}
```

These are example snippets only. Nothing has been written to any opencode or
workflow config, and the paths above are sandbox-local.

## Test

```bash
OFM_KEY_FILE=/path/to/settings.json node smoke-test.mjs
# or
OFM_KEY_FILE=/path/to/settings.json npm test
```

`OFM_ENDPOINT` and `OFM_MODEL` may be set as well; they default to the values
in the environment table above. Without `OFM_KEY_FILE` or `OFM_KEY`, the smoke
test stops early with a clear message.

The smoke test spawns `server.mjs`, speaks MCP over stdio, calls `graphify`
against `fixture/` with the live endpoint, and prints `PASS n / FAIL m`. If the
free lane is rate limited, it prints the gateway error from server stderr and
fails; it never fakes success.

## Security warning

Every matched file's contents (up to `max_chars`) are sent as a prompt to a
THIRD-PARTY free gateway. Treat everything under `root` as public. Do not point
this tool at directories containing credentials, private keys, tokens, or
customer data. The credential-file skip list is a best-effort guardrail, not a
guarantee. The bearer key is only sent in the Authorization header to the
gateway itself and is never logged, echoed, or returned in tool output.
