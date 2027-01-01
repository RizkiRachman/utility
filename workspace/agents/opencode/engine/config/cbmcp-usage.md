# codebase-memory-mcp Usage

<!-- omit from toc -->
How the code-graph MCP server is wired in this container, when agents reach for it, and how the version is pinned.

<a id="readme-top"></a>

<p>
  <img alt="transport: stdio" src="https://img.shields.io/badge/transport-stdio-2d3142">
  <img alt="storage: sqlite" src="https://img.shields.io/badge/storage-sqlite-0969DA">
  <img alt="status: baked in image" src="https://img.shields.io/badge/status-baked%20in%20image-1F883D">
</p>

The code graph sits beside lean-ctx as an advisory discovery layer. It indexes a repository into a local SQLite graph so agents can look up structure, call paths, and blast radius before opening files; it never gates a phase and every hit is verified against source. This page covers the wiring, the routing table, first use, and maintenance.

## Table of Contents

1. [What Ships in the Image](#what-ships-in-the-image)
2. [Quick Start](#quick-start)
3. [Tool Routing](#tool-routing)
4. [Boot Expectations](#boot-expectations)
5. [Embeddings](#embeddings)
6. [Maintenance (maintainer host)](#maintenance-maintainer-host)

<a id="what-ships-in-the-image"></a>
## What Ships in the Image

| Piece | Where | Notes |
|---|---|---|
| Binary | `/usr/local/bin/codebase-memory-mcp` | static `-portable` build, baked at image build from the populate store; network fallback pinned by `CODEBASE_MEMORY_MCP_VERSION` |
| MCP entry | `.mcp.servers["codebase-memory-mcp"]` in `config/opencode.json` | stdio transport |
| Plugin | `/opt/engine/plugins/opencode-cbmcp` | arms session hooks and writes `cbmcp_armed` / `cbmcp_tools_verified` heartbeats to `session/tool-audit.jsonl` |
| Storage | `~/.cache/codebase-memory-mcp/` | SQLite, WAL mode, persists across restarts; reset with `rm -rf ~/.cache/codebase-memory-mcp/` |

Upstream: DeusData/codebase-memory-mcp, version pinned in `agents/opencode/pre-install/versions.lock`.

<a id="quick-start"></a>
## Quick Start

1. Index the repository: call `index_repository` on the absolute repo path. For large repositories pass `async: true` and poll `index_repository(repo_path=..., status: true)` until the state is `succeeded`.
2. Learn the schema: call `get_graph_schema`.
3. Query with `search_graph`, `trace_path`, `detect_changes`, or `query_graph` (read-only openCypher subset).
4. Full tool list: load the `codebase-memory` skill or run `codebase-memory-mcp --help`.

<a id="tool-routing"></a>
## Tool Routing

Pick one retrieval layer per question:

| Question | Use |
|---|---|
| Whole-repository structure, architecture, hotspots | `codebase-memory-mcp` (`get_architecture`, `get_graph_schema`) |
| Callers/callees/blast radius in repositories indexed by the graph | `codebase-memory-mcp` (`trace_path`, `detect_changes`) |
| Exact symbol, callers, blast radius inside the engine workspace | lean-ctx (`ctx_search action=symbol`, `ctx_callgraph`) - live index, always current |
| Syntax-shaped pattern search | ast-grep CLI - runs on the tree, no index |
| Plain keyword or exact text search across the tree | rg CLI - raw text match, no index |
| Library/framework API questions | context7 |

Graph answers are advisory: verify against source with lean-ctx reads before editing. The graph is an index; a clean coverage check is not proof of completeness.

<a id="boot-expectations"></a>
## Boot Expectations

- The boot preflight (`scripts/boot/mcp-check.sh`) lists `codebase-memory-mcp` among the four built-in servers and fails the boot (strict mode is the default) when its handshake dies.
- `check-plugin-registration.sh` verifies the cbmcp plugin directory is registered in `plugins[]` and reports the heartbeat markers: `cbmcp_armed` is written at setup time (plugin armed), `cbmcp_tools_verified` once the first tool action ran. A ledger without `cbmcp_armed` surfaces as the distinct `registered_heartbeat_missing` status (informational, rc 0); with no ledger at all the scan is skipped with a notice and the status stays `registered`.
- A missing binary at `/usr/local/bin/codebase-memory-mcp` produces an entrypoint warning before OpenCode starts.

<a id="embeddings"></a>
## Embeddings

Bundled `semantic_query` (nomic-embed-code, int8) is compiled into the binary, shipped disabled, and never downloaded at runtime. Enablement is opt-in and out of scope for this stack; code-graph queries and lean-ctx reads are the supported path.

<a id="maintenance-maintainer-host"></a>
## Maintenance (maintainer host)

- Version pin: `agents/opencode/pre-install/versions.lock` (`codebase-memory-mcp=`). Populate resolves the latest GitHub release when the env var is unset.
- Version bump: delete `bin/codebase-memory-mcp` from the store, re-run populate.
- The upstream `install` / `update` subcommands are never run in this image: they write agent configs, instruction files, and hooks that collide with engine-owned surfaces. The server is wired through `config/opencode.json` only.
