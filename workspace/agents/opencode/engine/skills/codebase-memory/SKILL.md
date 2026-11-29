---
name: codebase-memory
description: Query the codebase-memory-mcp code graph - structural search, call-path tracing, blast radius, architecture overviews - before unfamiliar-code work.
---

# Codebase Memory

Query the indexed code graph served by the `codebase-memory-mcp` MCP server (baked binary at `/usr/local/bin/codebase-memory-mcp`, stdio transport, configured in `config/opencode.json` under `.mcp.servers`). The graph lives in SQLite (`~/.cache/codebase-memory-mcp/`) and persists across restarts.

## When to load

- Entering an unfamiliar repository or module and you want a structural map first (`get_architecture`, `get_graph_schema`).
- Impact questions that text search answers poorly: who calls this symbol, what breaks if it changes (`trace_path`, `detect_changes`).
- Cross-service or data-flow chains (`trace_path` with `mode: cross_service` or `data_flow`).
- Architecture decision records (`manage_adr`) and snapshot comparisons (`compare_graphs`).

Do not load it for exact-symbol lookups or call graphs inside the engine itself: lean-ctx owns that surface and is live-indexed. Use codebase-memory for whole-repository graphs and languages lean-ctx does not index.

## Tool inventory (17)

Indexing and projects:

| Tool | Purpose |
|---|---|
| `index_repository` | Index a repository into the graph. Pass `async: true` for large repos, then poll with `status: true`. |
| `list_projects` | List indexed projects; `detail: "stats"` adds node/edge counts. |
| `delete_project` | Remove a project and its graph data. |
| `index_status` | Indexing status of a project. |
| `check_index_coverage` | Verify exact paths or a scope are indexed and fresh. |

Querying:

| Tool | Purpose |
|---|---|
| `get_graph_schema` | Node/edge counts, relationship patterns. Run this first. |
| `get_architecture` | Languages, packages, routes, hotspots, clusters. |
| `search_graph` | Structural, BM25, and semantic search over the graph. |
| `trace_path` | Callers, callees, data flow, cross-service, topology, deploy, run modes. |
| `detect_changes` | Map a git diff to affected symbols with blast-radius risk classes. |
| `query_graph` | Read-only openCypher-subset queries. |
| `get_code_snippet` | Source of a symbol by qualified name. |
| `get_file_outline` | Declaration outline of one file in source order. |
| `search_code` | Grep-like text search within indexed files. |
| `compare_graphs` | Node/edge additions and removals between two snapshots. |
| `manage_adr` | Read or write Architecture Decision Records. |
| `ingest_traces` | Store observed call paths under a run label. |

## Usage pattern

1. `index_repository` on the repository root (first use). Large repos: `async: true`, then poll `index_repository(repo_path=..., status: true)` until `succeeded`.
2. `get_graph_schema` to learn the labels and edges present.
3. Query: `search_graph` to locate symbols, `trace_path` for callers/callees, `detect_changes` before edits.
4. Verify graph answers against the source with lean-ctx reads before editing. The graph is an index, not the source of truth; a clean `check_index_coverage` means no recorded gap, not proof of completeness.

## Cautions

- `semantic_query` (nomic-embed-code, int8) is compiled into the binary, shipped disabled, and never downloaded at runtime. Enablement is opt-in and out of scope for this stack; use graph tools and lean-ctx reads instead.
- Never run the binary's `install` or `update` subcommands: they write agent configs, instruction files, and hooks that collide with engine-owned surfaces. This image wires the server through `config/opencode.json` only.
- The `project` argument is inferred from the working directory inside an indexed repository; pass it explicitly for paths outside the current session.
- Query tools return bounded replies; each bounded reply says how to continue.
