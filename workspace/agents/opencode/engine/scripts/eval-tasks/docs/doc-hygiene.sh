#!/usr/bin/env bash
# doc-hygiene.sh - engine docs carry no em dashes, advertised inventory
# counts match the tree and config they describe, and the removed retrieval
# stack stays removed from shipped docs and configs.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"          # .../workspace/agents/opencode/engine
ROOT="$(cd "$ENGINE/.." && pwd)"                   # .../workspace/agents/opencode
pass=0; fail=0; na=0
DEPLOYED=0
[[ -f "$ROOT/config/opencode.json" ]] || DEPLOYED=1
na() { na=$((na+1)); echo "N/A $1: engine deployment layout"; }
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected $3, got $2"; }; }

# Removed-stack names are assembled from fragments: the zero-hit sweep covers
# this file too, so the literals may not appear contiguously in test sources.
FK='falkor''db'
RG='r''ag'
OUI='open''ui'
FK_SVC="^  ${FK}:"
RG_UP='RA''G_EMBEDDINGS'
RAG_PAT="${RG}_search|${RG}_index|${RG}_status|${RG}_get|${RG_UP}|/opt/${RG}|${RG}-memo|${RG}-reindex|${RG} MCP"
PIPE_PAT='governance-''event\.sh|governance-''graph-ingest\.sh|GRAPH''.QUERY'

# 1. No U+2014 anywhere in engine markdown. Vendored plugin skills are
#    third-party content and are out of scope.
em_files=$(grep -rl $'\u2014' "$ENGINE" --include='*.md' 2>/dev/null | grep -v '/plugins/' || true)
dashes=$(printf '%s\n' "$em_files" | grep -c . || true)
if [ "$dashes" -eq 0 ]; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  files=$(printf '%s\n' "$em_files" | grep . | tr '\n' ' ' | sed 's/ $//')
  echo "FAIL no em dashes in engine md: expected 0, got $dashes; files: $files"
fi

# 2. Advertised counts match reality (agents, skills, MCP servers).
agents=$(ls "$ENGINE"/agents/*.md 2>/dev/null | wc -l | tr -d ' ')
skills=$(find "$ENGINE/skills" -mindepth 2 -maxdepth 2 -name 'SKILL.md' 2>/dev/null | wc -l | tr -d ' ')
mcps=$(jq -r '.mcp.servers | keys | length' "$ROOT/config/opencode.json" 2>/dev/null)
claimed_agents=$(grep -oE '[0-9]+ agents' "$ENGINE/README.md" 2>/dev/null | head -1 | grep -oE '[0-9]+')
claimed_skills=$(grep -oE '[0-9]+ skills' "$ENGINE/README.md" 2>/dev/null | head -1 | grep -oE '[0-9]+')
ok "agents advertised" "${claimed_agents:-unset}" "$agents"
ok "skills advertised" "${claimed_skills:-unset}" "$skills"
if (( DEPLOYED )); then
  na "mcp servers configured"
  for srv in context7 fetch lean-ctx codebase-memory-mcp workflow-guard; do na "mcp name in root README: $srv"; done
  na "removed servers stay unregistered"
else
  ok "mcp servers configured" "$mcps" "5"
  for srv in context7 fetch lean-ctx codebase-memory-mcp workflow-guard; do
    grep -q "$srv" "$ROOT/README.md" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL mcp name in root README: $srv"; }
  done
  gone=$(jq -r --arg fk "$FK" --arg rg "$RG" --arg oui "$OUI" '.mcp.servers | has($fk) or has($rg) or has($oui) or has("cocoindex-code")' "$ROOT/config/opencode.json" 2>/dev/null)
  ok "removed servers stay unregistered" "$gone" "false"
fi
if (( DEPLOYED )); then
  na "template matches server set"
else
  tpl_gone=$(jq -r --arg fk "$FK" --arg rg "$RG" --arg oui "$OUI" '.mcp.servers | has($fk) or has($rg) or has($oui) or has("cocoindex-code")' "$ROOT/engine/opencode.json.template" 2>/dev/null)
  ok "template matches server set" "$tpl_gone" "false"
fi

# 3. Freshness markers (tip 35334f4).
[[ -f "$ENGINE/scripts/gen-skills-manifest.sh" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL gen-skills-manifest.sh missing"; }
[[ -f "$ENGINE/doc/generate_diagrams.py" ]] && { fail=$((fail+1)); echo "FAIL generate_diagrams.py must be absent"; } || pass=$((pass+1))
svgs=$(find "$ENGINE/doc" -name '*.svg' 2>/dev/null | wc -l | tr -d ' ')
ok "no generated svgs in doc" "$svgs" "0"

# 4. Entry-point and score-gate markers stay findable.
grep -q '^## Architecture' "$ENGINE/README.md" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL Architecture section"; }
grep -q 'below pass: RETRY' "$ENGINE/README.md" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL score-gate sentence"; }
if (( DEPLOYED )); then
  na "docs/git-mirrors.md"
else
  [[ -f "$ROOT/docs/git-mirrors.md" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL docs/git-mirrors.md missing"; }
fi

# 5. Diagram freshness markers stay in place (mermaid only, no binary images).
if (( DEPLOYED )); then
  na "flowchart LR in root README"
else
  grep -q 'flowchart LR' "$ROOT/README.md" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL flowchart LR in root README"; }
fi
grep -q 'stateDiagram-v2' "$ENGINE/README.md" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL state machine mermaid block"; }
imgs=$(grep -cE '!\[[^]]*\]\(' "$ENGINE/README.md" 2>/dev/null || true)
ok "no image links in engine README" "$imgs" "0"

# 6. Every "N MCP servers" claim in engine markdown matches the config count.
if (( DEPLOYED )); then
  na "mcp count claims match config"
else
  mcps=$(jq -r '.mcp.servers | keys | length' "$ROOT/config/opencode.json" 2>/dev/null)
  bad=$(grep -rhoE '[0-9]+ MCP servers' "$ENGINE" --include='*.md' 2>/dev/null | grep -oE '^[0-9]+' | grep -vc "^$mcps\$" || true)
  ok "mcp count claims match config" "$bad" "0"
fi

grep -q 'Inventory is pinned' "$ENGINE/README.md" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL inventory boundary note"; }

# 7. The removed graph container and service stay removed.
if (( DEPLOYED )); then
  na "removed container dir"
  na "removed service in root compose"
  na "removed retrieval bind in socket-proxy compose"
else
  [[ ! -e "$ROOT/../../ai/mcp/$FK" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL removed container dir still present"; }
  grep -q "$FK_SVC" "$ROOT/../../../docker-compose.example.yaml" && { fail=$((fail+1)); echo "FAIL removed service still in root compose"; } || pass=$((pass+1))
  grep -q "/opt/${RG}" "$ROOT/../../../docker-compose.socket-proxy.yaml" && { fail=$((fail+1)); echo "FAIL removed retrieval bind still in socket-proxy compose"; } || pass=$((pass+1))
fi

# 8. The removed retrieval MCP stays removed from shipped docs and configs.
rag_hits=$(grep -rn -E "$RAG_PAT" "$ROOT/README.md" "$ROOT/config/opencode.json" "$ENGINE/README.md" "$ENGINE/agent.md" "$ENGINE/usage/opencode.md" "$ROOT/docs" 2>/dev/null | wc -l | tr -d ' ')
ok "no removed retrieval references in shipped docs" "$rag_hits" "0"
if (( DEPLOYED )); then
  na "removed retrieval dir"
else
  [[ ! -d "$ROOT/rag" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL removed retrieval dir still present"; }
fi

# 9. The removed graph pipe stays out of shipped docs.
pipe_hits=$(grep -rn -E "$PIPE_PAT" "$ROOT/README.md" "$ENGINE/README.md" "$ENGINE/agent.md" "$ROOT/docs" 2>/dev/null | wc -l | tr -d ' ')
ok "no graph pipe references in shipped docs" "$pipe_hits" "0"

# 10. Binary pins stay in versions.lock.
if (( DEPLOYED )); then
  na "ast-grep pin in versions.lock"
  na "codebase-memory-mcp pin in versions.lock"
else
  grep -q '^ast-grep=' "$ROOT/pre-install/versions.lock" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL ast-grep pin missing in versions.lock"; }
  grep -q '^codebase-memory-mcp=' "$ROOT/pre-install/versions.lock" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL codebase-memory-mcp pin missing in versions.lock"; }
fi


# 11. The removed UI agent stays removed repo-wide. The sweep root is the
#     REPO root, not $ROOT (which is .../workspace/agents/opencode and would
#     miss workspace/certs/*). The literal is fragment-assembled so this
#     sweep does not self-trigger.
REPO="$(cd "$ROOT/../../.." && pwd)"
if (( DEPLOYED )); then
  na "removed UI agent stays removed repo-wide"
else
  oui_hits=$(grep -rniI "$OUI" "$REPO" --exclude-dir=.git --exclude-dir=session --exclude-dir=.session --exclude-dir=sandbox --exclude-dir=node_modules 2>/dev/null | wc -l | tr -d ' ')
  ok "removed UI agent stays removed repo-wide" "$oui_hits" "0"
fi

echo "doc-hygiene: doc hygiene: $pass passed, $fail failed, $na N/A"
[[ "$fail" -eq 0 ]]
