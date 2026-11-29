# Workspace Index Routing - code graph, lean-ctx, ast-grep

Three retrieval layers serve agents in this environment. codebase-memory-mcp is
the repository code graph for discovery; lean-ctx is the precision layer;
ast-grep adds structural AST search. No embedding model runs in this stack:
codebase-memory-mcp is SQLite (structural, BM25, and semantic graph search),
lean-ctx is lexical/symbol/callgraph, ast-grep is syntax pattern matching.

## Layer comparison

| | codebase-memory-mcp | lean-ctx | ast-grep |
| --- | --- | --- | --- |
| scope | per-repository code graph (indexed once, then queried) | project code intelligence | code syntax patterns |
| strength | architecture overviews, call tracing, blast radius across many files | exact symbols, callers, blast radius in the live tree | matches a shape no regex can express |
| refresh | index_repository (async for large repositories) | live index | none: patterns run on the tree |
| failure mode | silently stale; stale hits look authoritative | misses content outside the indexed project | verbose patterns on odd formatting |

## Routing

- Concept questions, architecture overviews, unfamiliar-repository discovery:
  the graph first (get_architecture, search_graph), then verify hits against
  the source with ctx_read.
- Engine-internal symbols, callers, blast radius: lean-ctx ctx_search and
  ctx_callgraph are authoritative; the graph is a discovery aid, not a
  precision tool.
- Syntax-shaped questions (every call site matching a shape, a JSX prop, a
  function signature): ast-grep with a structural pattern, not grep. ast-grep
  is a CLI baked into the image and pinned in pre-install/versions.lock; run
  patterns with `ast-grep run -p '<pattern>' -l <lang>` or a YAML rule file.

## Refresh discipline

After heavy churn in an indexed repository, re-run index_repository (async for
large repositories) and confirm coverage with check_index_coverage before
trusting structural answers.

## Observed failure history (why this doc exists)

- A retrieval layer ran for days without a refresh; thousands of stale files
  made answers authoritative-sounding and wrong. Treat graph hits as discovery
  anchors, never as verified facts: open the cited file region before quoting
  or editing.
- An earlier embedding-backed AST index was removed from the stack: it pulled
  torch and transformers into the image for local embeddings. The three layers
  above answer the same questions without an embedding model.
- A workspace-wide retrieval MCP was removed with the same lesson applied:
  repository-scoped indexes with explicit refresh beat one broad, silently
  stale index.
