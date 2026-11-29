# codebase-memory-mcp Usage

<!-- omit from toc -->
How the code-graph MCP server is wired in this container, when agents should reach for it, and how it is pinned and verified.

<a id="readme-top"></a>

## What ships in the image

- Binary: `/usr/local/bin/codebase-memory-mcp` (static `-portable` build, baked at image build; store-first from the populate package store, network fallback pinned by `CODEBASE_MEMORY_MCP_VERSION`).
- MCP entry: `.mcp.servers["codebase-memory-mcp"]` in `config/opencode.json`, stdio transport.
- Plugin: `/opt/engine/plugins/opencode-cbmcp` (arms session hooks and writes `cbmcp_armed` / `cbmcp_tools_verified` heartbeats to `session/tool-audit.jsonl`).
- Storage: SQLite under `~/.cache/codebase-memory-mcp/` (WAL mode, persists across restarts). Reset with `rm -rf ~/.cache/codebase-memory-mcp/`.

Upstream: DeusData/codebase-memory-mcp, version pinned in `agents/opencode/pre-install/versions.lock`.

## Tool routing

Retrieval in this container. Pick one layer per question:

| Question | Use |
|---|---|
| Whole-repository structure, architecture, hotspots | `codebase-memory-mcp` (`get_architecture`, `get_graph_schema`) |
| Callers/callees/blast radius in repositories indexed by the graph | `codebase-memory-mcp` (`trace_path`, `detect_changes`) |
| Exact symbol, callers, blast radius inside the engine workspace | lean-ctx (`ctx_search action=symbol`, `ctx_callgraph`) - live index, always current |
| Syntax-shaped pattern search | ast-grep CLI - runs on the tree, no index |
| Plain keyword or exact text search across the tree | rg CLI - raw text match, no index |
| Library/framework API questions | context7 |

Graph answers are advisory: verify against source with lean-ctx reads before editing. The graph is an index; a clean coverage check is not proof of completeness.

## First use

1. Index the repository: `index_repository` on the absolute repo path. For large repositories pass `async: true` and poll `index_repository(repo_path=..., status: true)` until the state is `succeeded`.
2. Learn the schema: `get_graph_schema`.
3. Query with `search_graph`, `trace_path`, `detect_changes`, `query_graph` (read-only openCypher subset).
4. Full tool list: see the `codebase-memory` skill or run `codebase-memory-mcp --help`.

## Boot expectations

- The boot preflight (`scripts/boot/mcp-check.sh`) lists `codebase-memory-mcp` among the built-in servers and fails the boot (strict mode is the default) when its handshake dies.
- `check-plugin-registration.sh` verifies the cbmcp plugin directory is registered in `plugins[]` and reports the heartbeat markers: `cbmcp_armed` is written at setup time (plugin armed), `cbmcp_tools_verified` once the first tool action ran. A ledger without `cbmcp_armed` surfaces as the distinct `registered_heartbeat_missing` status (informational, rc 0); with no ledger at all the scan is skipped with a notice and the status stays `registered`.
- A missing binary at `/usr/local/bin/codebase-memory-mcp` produces an entrypoint warning before OpenCode starts.

## Embeddings

- Bundled `semantic_query` (nomic-embed-code, int8) is compiled into the binary, shipped disabled, and never downloaded at runtime. Enablement is opt-in and out of scope for this stack; code-graph queries and lean-ctx reads are the supported path.

## Maintenance (maintainer host)

- Version pin: `agents/opencode/pre-install/versions.lock` (`codebase-memory-mcp=`). Populate resolves the latest GitHub release when the env var is unset.
- Digests: after a populate run on the maintainer host, re-pin with `populate-preinstall.sh --update-digests`, then verify with `--verify-digests`. Never hand-edit `pre-install/digests.sha256`.
- Version bump: delete `bin/codebase-memory-mcp` from the store, re-run populate, re-pin digests.
- The upstream `install` / `update` subcommands are never run in this image: they write agent configs, instruction files, and hooks that collide with engine-owned surfaces. The server is wired through `config/opencode.json` only.
