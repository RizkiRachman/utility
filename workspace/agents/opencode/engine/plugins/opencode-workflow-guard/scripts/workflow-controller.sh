#!/usr/bin/env bash
# workflow-controller.sh — central WorkflowPolicy boundary (hardened).
# Every operation loads + schema-checks the contract, applies policy, and
# writes a durable audit event. Audit failure is fail-closed.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/plugin-root.sh"
ENGINE_ROOT="$(wf_detect_engine_root)"
export _WF_SHIM_ENGINE_ROOT="$ENGINE_ROOT"
source "$SCRIPT_DIR/../lib/paths.sh"
source "$SCRIPT_DIR/../lib/contract-lock.sh"
source "$SCRIPT_DIR/../api.sh"
# Session-envelope resolution chain (G0). Mirrors resolveSessionLayout in
# plugins/opencode-workflow-guard/guard.js - keep both sides identical
# (session/controller-session-dir.sh pins the chain end to end):
#   0. explicit CONTRACT_FILE wins (eval harnesses, sanctioned overrides)
#   1. WORKFLOW_SESSION_DIR -> <dir>/contract.json (explicit session dir
#      wins over the derived per-session path)
#   2. sanitized OPENCODE_SESSION_ID (+ OPENCODE_PARENT_SESSION_ID) under
#      WORKFLOW_SESSION_ROOT -> <root>/<parent>/<ses_id>/contract.json. Ids
#      use the same sanitization as session-isolation-guard.sh
#      (^[A-Za-z0-9_-]+$, max 128 chars). A not-yet-existing path resolves
#      to the same path: CONTRACT_EXISTS stays false and INIT fallback
#      semantics apply (fail-closed direction preserved: past-INIT gates
#      still deny and delegation without a contract denies).
#   3. with no runtime id, the guard's resolveSessionLayout (via
#      scripts/workflow-envelope-resolve.mjs) discovers the active envelope
#      from cwd ancestry or the newest envelope under WORKFLOW_SESSION_ROOT.
#   4. legacy <cwd>/session/contract.json otherwise - the existence check
#      is unnecessary for path computation, so the legacy discovery chain and
#      the legacy default collapse into one branch (backward compat: keeps
#      every legacy eval fixture green).
wf_id_ok() {
  local id="$1"
  [[ -n "$id" && "$id" =~ ^[A-Za-z0-9_-]+$ && ${#id} -le 128 ]]
}

PER_SESSION_LAYOUT=0
CONTRACT="${CONTRACT_FILE:-}"
if [[ -z "$CONTRACT" ]]; then
  if [[ -n "${WORKFLOW_SESSION_DIR:-}" ]]; then
    CONTRACT="${WORKFLOW_SESSION_DIR%/}/contract.json"
    PER_SESSION_LAYOUT=1
  else
    _SES_ID="${OPENCODE_SESSION_ID:-}" _SES_ROOT="${WORKFLOW_SESSION_ROOT:-$(resolve_project_root "$ENGINE_ROOT")/session}" _SES_PARENT="${OPENCODE_PARENT_SESSION_ID:-}"
    if [[ -n "$_SES_ID" && -n "$_SES_ROOT" ]] && wf_id_ok "$_SES_ID" \
      && { [[ -z "$_SES_PARENT" ]] || wf_id_ok "$_SES_PARENT"; }; then
      if [[ -n "$_SES_PARENT" ]]; then
        CONTRACT="${_SES_ROOT%/}/${_SES_PARENT}/${_SES_ID}/contract.json"
      else
        CONTRACT="${_SES_ROOT%/}/${_SES_ID}/contract.json"
      fi
      PER_SESSION_LAYOUT=1
    else
      CONTRACT="session/contract.json"
      # No runtime id: use the guard's own resolver so hook and controller
      # agree when the runtime identity env is absent (session/resolution-parity.sh pins parity).
      RESOLVER="$(wf_plugin_asset scripts/workflow-envelope-resolve.mjs 2>/dev/null || true)"
      [[ -n "$RESOLVER" ]] || RESOLVER="$SCRIPT_DIR/workflow-envelope-resolve.mjs"
      if [[ -f "$RESOLVER" ]] && command -v node >/dev/null 2>&1; then
        DISCOVERED="$(node "$RESOLVER" "$(pwd)" 2>/dev/null || true)"
        if [[ -n "$DISCOVERED" && -f "$DISCOVERED" ]]; then
          CONTRACT="$DISCOVERED"
          PER_SESSION_LAYOUT=1
        fi
      fi
    fi
  fi
fi
SESSION_DIR="$(dirname "$CONTRACT")"
AUDIT="${AUDIT_FILE:-$SESSION_DIR/workflow-audit.jsonl}"
# Runtime session identity for the receipt binding: sanitized
# OPENCODE_SESSION_ID only - an unsanitized value is not an identity.
RUNTIME_SES_ID=""
if [[ -n "${OPENCODE_SESSION_ID:-}" ]] && wf_id_ok "$OPENCODE_SESSION_ID"; then
  RUNTIME_SES_ID="$OPENCODE_SESSION_ID"
fi
RULES="${RULES_FILE:-$(wf_rules_file)}"
SCHEMA="${SCHEMA_FILE:-$(wf_contract_schema)}"
# Canonical matcher: one decision point shared with guard.js (guard/hardening-corpus.sh pins parity).
source "$SCRIPT_DIR/../lib/guard-matcher.sh"
# Scoped structural override (host-only, default off). The verifier is inert
# unless WORKFLOW_CONFIRM_FEATURE=1; confirm_lane_allows is called only then.
[ -f "$SCRIPT_DIR/../lib/confirm-lane.sh" ] && source "$SCRIPT_DIR/../lib/confirm-lane.sh"
# One policy read at startup; bash-side split avoids jq on the hot path.
POLICY=$(jq -r '[
  (((.enforcement.shell_policy.protected_patterns // []) + (.enforcement.retrieval_and_kg_policy.protected_paths // []) | unique) | join(",")),
  ((.enforcement.retrieval_and_kg_policy.mutating_tool_tokens // []) | join("|")),
  ((.enforcement.retrieval_and_kg_policy.mutating_allowed_states // []) | join(" ")),
  ((.enforcement.retrieval_and_kg_policy.tool_overrides // {} | to_entries | map(.key + "=" + .value)) | join(",")),
  ((.enforcement.retrieval_and_kg_policy.read_suffixes // []) | join("|")),
  ((.enforcement.maintenance_lane.allowed_tools // []) | join(",")),
  ((.enforcement.maintenance_lane.allowed_states // []) | join(" ")),
  ((.enforcement.maintenance_lane.max_per_session // 2) | tostring),
  ((.state_machine.terminal_states // []) | join(" "))
] | .[]' "$RULES" 2>/dev/null)
{ IFS= read -r PROTECTED_PATTERNS; IFS= read -r MUTATING_TOKENS; IFS= read -r MUTATING_STATES; \
  IFS= read -r TOOL_OVERRIDES; IFS= read -r READ_SUFFIXES; IFS= read -r LANE_TOOLS; \
  IFS= read -r LANE_STATES; IFS= read -r LANE_MAX; IFS= read -r TERMINAL_STATES; } <<< "$POLICY"
LANE_MAX="${LANE_MAX:-2}"
TERMINAL_STATES="${TERMINAL_STATES:-COMPLETE}"
WRITE_STATES=$(jq -r '(.enforcement.flow_compliance.write_allowed_states // ["EXECUTE"]) | join(" ")' "$RULES" 2>/dev/null)
FLOW_REQUIRED=$(jq -r '.enforcement.flow_compliance.require_full_flow // false' "$RULES" 2>/dev/null)
# Rollout mode for the file-based foundation checks (shadow default). The
# mode travels on audit records only; no allow/deny logic reads it yet.
ROLLOUT_MODE=$(jq -r '.rollout.default_mode // "shadow"' "$RULES" 2>/dev/null)
ROLLOUT_MODE="${ROLLOUT_MODE:-shadow}"
# Protected patterns as a bash array for the matcher.
IFS=',' read -r -a PROTECTED_PATTERNS_ARR <<< "${PROTECTED_PATTERNS:-}"

START_US=${EPOCHREALTIME/./}
# Original argv (pre-parse) for the post-repair re-exec (D11.8).
ORIGINAL_ARGV=("$@")
OP="${1:-}"; [[ $# -gt 0 ]] && shift
TOOL=""; AGENT=""; TARGET=""; STATUS=""; TO=""; FROM=""; EVIDENCE=""; CMD=""; ATTEMPT_HASH=""
REASON=""; ARG_TOKENS=()
TARGETS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tool) TOOL="$2"; shift 2 ;; --agent) AGENT="$2"; shift 2 ;;
    --target) TARGETS+=("$2"); TARGET="${TARGET:-$2}"; shift 2 ;; --status) STATUS="$2"; shift 2 ;;
    --to) TO="$2"; shift 2 ;; --from) FROM="$2"; shift 2 ;;
    --evidence) EVIDENCE="$2"; shift 2 ;; --command) CMD="$2"; shift 2 ;;
    --attempt-hash) ATTEMPT_HASH="$2"; shift 2 ;; --reason) REASON="$2"; shift 2 ;;
    --arg-token) ARG_TOKENS+=("$2"); shift 2 ;;
    *) echo "WorkflowPolicy: unknown arg $1" >&2; exit 2 ;;
  esac
done

# Schema gate: full Draft 2020-12 validation. The runtime must provide
# python3-jsonschema; an unavailable validator fails closed.
sha256_stream() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  else shasum -a 256 2>/dev/null | cut -d' ' -f1; fi
}

contract_schema_valid() {
  [[ -f "$SCHEMA" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$SCHEMA" "$CONTRACT" <<'PY' >/dev/null 2>&1
import json, sys
try:
    import jsonschema
except ImportError:
    raise SystemExit(2)
with open(sys.argv[1], encoding="utf-8") as f:
    schema = json.load(f)
with open(sys.argv[2], encoding="utf-8") as f:
    contract = json.load(f)
try:
    jsonschema.Draft202012Validator.check_schema(schema)
    jsonschema.Draft202012Validator(schema).validate(contract)
except Exception:
    raise SystemExit(1)
PY
  [[ $? -eq 0 ]] || return 1
  return 0
}

contract_problem() {
  if [[ ! -f "$CONTRACT" ]]; then
    printf 'contract missing at %s' "$CONTRACT"
  elif ! jq -e 'type == "object"' "$CONTRACT" >/dev/null 2>&1; then
    printf 'contract JSON is invalid at %s' "$CONTRACT"
  elif ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import jsonschema' >/dev/null 2>&1; then
    printf 'contract schema validator is unavailable for %s' "$CONTRACT"
  else
    printf 'contract failed schema validation at %s' "$CONTRACT"
  fi
}

evidence_kind() { local ev="$1"; printf '%s' "${ev%%:*}"; }

# MCP hosts prefix tool names (server_ctx_patch). Match on tokens, not exact
# names, so a namespaced write cannot slip past the protected-target check.
tool_is_write() {
  local t="${1,,}"
  [[ "$t" =~ (^|[^a-z0-9])(edit|write|patch)([^a-z0-9]|$) ]]
}

phase_evidence_ok() {
  local kind="$1" req
  req=$(jq -r --arg f "$FROM" --arg t "$TO" '
    .enforcement.phase_evidence // {}
    | (.[($f + "->" + $t)] // .["*->" + $t] // .[$f + "->*"] // .default // "file,phase,ledger")
  ' "$RULES" 2>/dev/null)
  [[ ",$req," == *",$kind,"* ]]
}

phase_score_threshold() {
  local phase="$1"
  # R1 (6-state): the score gate lives on the phase's exit edge
  # (${phase} -> next phase). There is no *_SCORED checkpoint state.
  jq -er --arg direct "$phase" '
    [.state_machine.transitions[]
      | select(.from == $direct and (.require_score | type == "number"))
      | .require_score] as $scores
    | ($scores | unique) as $vals
    | if ($vals | length) == 1 then $vals[0]
      else error("missing or ambiguous score threshold") end
  ' "$RULES" 2>/dev/null
}

ledger_phase_pass() {
  local ledger="$1" task_id="$2" phase="$3" judge_backed="${4:-false}" threshold floor
  [[ -f "$ledger" && -n "$task_id" ]] || return 1
  threshold=$(phase_score_threshold "$phase") || return 1
  # F-06: a tier-1 subtotal below tier1_floor cannot be averaged into a PASS.
  # Rows without a tier1 field (legacy ledgers) keep the combined-only check.
  floor=$(jq -r '.scoring.formula.tier1_floor // 70' "$RULES" 2>/dev/null) || floor=70
  [[ "$floor" =~ ^[0-9]+$ ]] || floor=70
  local wv_enabled wv_override wv_max
  wv_enabled=$(jq -r '.scoring.judge_waiver.tier1_only.enabled // false' "$RULES" 2>/dev/null)
  wv_override=$(jq -r '.governance.judge_waiver.tier1_only.human_override // false' "$CONTRACT" 2>/dev/null)
  wv_max=$(jq -r '.scoring.judge_waiver.tier1_only.max_combined_score // 70' "$RULES" 2>/dev/null)
  jq -e -R -s --arg t "$task_id" --arg p "$phase" --argjson judge "$judge_backed" \
    --argjson threshold "$threshold" --argjson floor "$floor" \
    --argjson wv "$wv_enabled" --argjson wvo "$wv_override" --argjson wvm "$wv_max" '
    split("\n") | map(select(length > 0)) | map(try fromjson catch null)
    | map(select(type == "object" and .task_id == $t and .phase == $p))
    | last // null
    | . as $row
    | ($row | type == "object")
      and $row.verdict == "PASS"
      and ($row.combined | type == "number" and . >= $threshold)
      and (($row.tier1 | type) != "number" or $row.tier1 >= $floor)
      and ($judge == false or $row.tier1_only == false or ($wv == true and $wvo == true and ($row.combined | type == "number" and . <= $wvm)))
  ' "$ledger" >/dev/null 2>&1
}

CONTRACT_EXISTS=false
STATE="INIT"
if [[ -f "$CONTRACT" ]]; then
  CONTRACT_EXISTS=true
  parsed=""
  # post_* ops only append an audit event. No policy decision depends on the
  # schema verdict there, so skip python/jsonschema on the completion half of
  # every tool event. pre_* still validates and fails closed.
  memory_bootstrap_required() {
    [[ "$STATE" == "INIT" ]] && return 0
    [[ -f "$CONTRACT" ]] || return 1
    [[ "$(jq -r '.governance.memory_bootstrap.at // empty' "$CONTRACT" 2>/dev/null)" != "" ]]
  }

  memory_bootstrap_command() {
    local script="${SCRIPT_DIR}/record-evidence.sh"
    local command="$script --memory-bootstrap --file $CONTRACT"
    [[ "$CMD" == "$command" || "$CMD" == "bash $command" ]]
  }

  operator_unblock_command() {
    [[ "${WORKFLOW_OPERATOR_OVERRIDE:-}" == "1" && "$STATE" == "BLOCKED" ]] || return 1
    local script="${SCRIPT_DIR}/unblock-session.sh" prefix remainder
    for prefix in "$script" "bash $script"; do
      [[ "$CMD" == "$prefix --to "* ]] || continue
      remainder="${CMD#"$prefix --to "}"
      [[ "$remainder" =~ ^(INIT|PLAN|EXECUTE|REVIEW)[[:space:]]--reason[[:space:]][A-Za-z0-9._-]{3,120}$ ]] && return 0
    done
    return 1
  }

  case "$OP" in
    post_*) parsed=$(jq -r '.state // empty' "$CONTRACT" 2>/dev/null) || parsed="" ;;
    *)
      if contract_schema_valid; then
        parsed=$(jq -r '.state // empty' "$CONTRACT" 2>/dev/null) || parsed=""
      fi
      ;;
  esac
  STATE="${parsed:-UNKNOWN}"
fi

ALLOWED_STATES=$(jq -r '[.state_machine.transitions[] | .from, .to] | map(select(. != "*")) | unique | join(" ")' "$RULES" 2>/dev/null || echo "")
state_valid() { [[ " $ALLOWED_STATES " == *" $1 "* ]]; }

# Layered tool classification (F-07), in resolution order:
#   1. explicit tool_overrides entry on any name or action token
#   2. read_suffixes on the final name token (takes precedence over mutating
#      name tokens: index_status stays read)
#   3. a mutating token in the name or in an action-like argument token
#   4. everything else is unclassified (audited; denied in terminal states)
# Prints read|mutate|unclassified. Action-like tokens come from --arg-token
# flags supplied by guard.js from args.action / args.operation / args.mode.
guard_classify() {
  local tool="${1,,}"
  shift
  local -a args=()
  local a m key
  for a in "$@"; do args+=("${a,,}"); done
  [[ -n "$tool" ]] || { echo "unclassified"; return 0; }
  # Explicit overrides: boundary match on the raw name (server prefixes and
  # underscore joins must not hide the key), equality on arg tokens.
  if [[ -n "${TOOL_OVERRIDES:-}" ]]; then
    for ov in ${TOOL_OVERRIDES//,/ }; do
      key="${ov%%=*}"
      if [[ "$tool" =~ (^|[^a-z0-9])${key}([^a-z0-9]|$) ]]; then echo "${ov#*=}"; return 0; fi
      for a in "${args[@]}"; do
        [[ "$a" == "$key" ]] && { echo "${ov#*=}"; return 0; }
      done
    done
  fi
  # read_suffixes on the final name segment (non-alphanumeric separators split).
  if [[ -n "${READ_SUFFIXES:-}" ]]; then
    local last
    last=$(printf '%s' "$tool" | tr -c 'a-z0-9' '\n' | sed '/^$/d' | tail -n 1)
    [[ "|${READ_SUFFIXES}|" == *"|$last|"* ]] && { echo "read"; return 0; }
  fi
  if [[ -n "$MUTATING_TOKENS" ]]; then
    for m in ${MUTATING_TOKENS//|/ }; do
      [[ "$tool" =~ (^|[^a-z0-9])${m}([^a-z0-9]|$) ]] && { echo "mutate"; return 0; }
      for a in "${args[@]}"; do
        [[ "$a" == "$m" ]] && { echo "mutate"; return 0; }
      done
    done
  fi
  echo "unclassified"
}
# Heartbeat liveness (F-04; shadow while require_guard_heartbeat is false).
# The last guard_armed record must be fresh within the configured TTL, carry a
# numeric pid, and - when guard_heartbeat.require_session_id is true - carry
# the session id recorded in the live contract.
heartbeat_ok() {
  [[ "$(jq -r '.enforcement.require_guard_heartbeat // false' "$RULES" 2>/dev/null)" == "true" ]] || return 0
  local rec ts epoch now ttl pid sid cid
  rec=$(grep '"op":"guard_armed"' "$SESSION_DIR/tool-audit.jsonl" 2>/dev/null | tail -n 1)
  [[ -n "$rec" ]] || return 1
  ts=$(printf '%s' "$rec" | jq -r '.ts // empty' 2>/dev/null)
  [[ -n "$ts" ]] || return 1
  epoch=$(date -d "$ts" +%s 2>/dev/null) || return 1
  now=$(date +%s)
  ttl=$(jq -r '.enforcement.guard_heartbeat.ttl_minutes // 30' "$RULES" 2>/dev/null)
  [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=30
  (( now - epoch >= 0 && now - epoch <= ttl * 60 )) || return 1
  pid=$(printf '%s' "$rec" | jq -r '.pid // empty' 2>/dev/null)
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  if [[ "$(jq -r '.enforcement.guard_heartbeat.require_session_id // false' "$RULES" 2>/dev/null)" == "true" ]]; then
    sid=$(printf '%s' "$rec" | jq -r '.session_id // empty' 2>/dev/null)
    cid=$(jq -r '.session.task_id // empty' "$CONTRACT" 2>/dev/null)
    [[ -n "$sid" && -n "$cid" && "$sid" == "$cid" ]] || return 1
  fi
  return 0
}

# Durable, fail-closed audit with a hash chain (F-11). Each record carries the
# sha256 of the previous record plus a hash over its own body (without the
# hash field); pre_completion verifies the chain. Only workflow-audit.jsonl
# is chained; tool-audit.jsonl stays unchained. A policy event with no audit
# record is a denial.
#
# O(1) audit head (WP3, shadow): <AUDIT>.head caches {"seq":N,"hash":"..."}
# for the last chained record. prev_hash still comes from the log tail, the
# authoritative source; a present head is cross-checked against it, and a
# missing, unreadable, or disagreeing head only warns on stderr. No deny path
# reads the head yet. With the head absent, its initial seq is derived from
# counting the existing log lines, so legacy logs keep verifying.
audit() {
  local op="$1" status="$2" detail="$3" body prev hash line seq
  local head_f="${AUDIT}.head" head_hash="" head_seq="" tail_hash=""
  mkdir -p "$SESSION_DIR" 2>/dev/null || return 1
  local ms=$(( (${EPOCHREALTIME/./} - START_US) / 1000 ))
  if [[ -f "$AUDIT" ]]; then
    tail_hash=$(tail -n 1 "$AUDIT" 2>/dev/null | jq -r '.hash // empty' 2>/dev/null) || tail_hash=""
  fi
  prev="$tail_hash"
  if [[ -f "$head_f" ]]; then
    head_hash=$(jq -r '.hash // empty' "$head_f" 2>/dev/null) || head_hash=""
    head_seq=$(jq -r '.seq // empty' "$head_f" 2>/dev/null) || head_seq=""
    if [[ -z "$head_hash" ]]; then
      echo "WorkflowPolicy[audit]: audit head unreadable; falling back to log tail" >&2
    elif [[ "$head_hash" != "$tail_hash" ]]; then
      echo "WorkflowPolicy[audit]: audit head disagrees with log tail (shadow); using log tail" >&2
    else
      prev="$head_hash"
    fi
  fi
  body=$(jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg op "$op" --arg status "$status" \
    --arg state "$STATE" --arg detail "$detail" --arg rid "$OP" --argjson ms "$ms" --arg prev "$prev" \
    --arg mode "$ROLLOUT_MODE" \
    '{ts:$ts,op:$op,status:$status,state:$state,detail:$detail,rule_id:$rid,eval_ms:$ms,mode:$mode,prev_hash:$prev}') || return 1
  hash=$(printf '%s' "$body" | sha256_stream) || return 1
  line=$(printf '%s' "$body" | jq -c --arg h "$hash" '. + {hash:$h}') || return 1
  printf '%s\n' "$line" >> "$AUDIT" || return 1
  # Atomically refresh the head (temp + rename) right after the append. The
  # log tail stays authoritative: a failed head write is a warning only.
  if [[ -n "$head_hash" && "$head_hash" == "$tail_hash" && "$head_seq" =~ ^[0-9]+$ ]]; then
    seq=$((head_seq + 1))
  else
    seq=$(wc -l < "$AUDIT" 2>/dev/null) || seq=""
    seq="${seq//[[:space:]]/}"
    [[ "$seq" =~ ^[0-9]+$ ]] || seq=0
  fi
  if printf '{"seq":%d,"hash":"%s"}\n' "$seq" "$hash" > "${head_f}.tmp" 2>/dev/null \
    && mv -f "${head_f}.tmp" "$head_f" 2>/dev/null; then
    :
  else
    rm -f "${head_f}.tmp" 2>/dev/null
    echo "WorkflowPolicy[audit]: audit head update failed (shadow); log tail remains authoritative" >&2
  fi
  return 0
}
allow() {
  audit "$OP" allow "$1" || { echo "WorkflowPolicy[$OP]: audit persistence failed" >&2; exit 1; }
  echo "$2"
}
denial_fix_command() {
  local code="$1"
  case "$code" in
    WF_SESSION_BOOTSTRAP_MISSING|WF_SESSION_BOOTSTRAP_MISMATCH)
      printf 'bash %s/bootstrap-session.sh --json' "$SCRIPT_DIR" ;;
    WF_PROTECTED_TARGET|WF_SHELL_WRITE|WF_REDIRECT_PROTECTED|WF_OPAQUE_SHELL|WF_MUTATING_STATE|WF_UNCLASSIFIED_STATE)
      printf 'run the write inside EXECUTE: bash %s/transition.sh --to EXECUTE --agent %s --evidence ledger:PASS' "$SCRIPT_DIR" "${AGENT:-orchestrator}" ;;
    WF_CONTRACT_MISSING|WF_CONTRACT_UNPARSEABLE|WF_CONTRACT_UNRECOVERABLE)
      recovery_command "${AGENT:-orchestrator}" contract_unparsed ;;
    WF_POLICY_TAMPER)
      printf 'host action, not agent-recoverable: an engine policy artifact changed or cannot be verified; compare the engine scripts against %s/policy-manifest.json' "$SESSION_DIR" ;;
    WF_EVIDENCE_INVALID)
      printf 'bash %s/phase-exit.sh --phase %s --contract %s  # lists every missing exit requirement' "$ENGINE_ROOT/scripts" "${FROM:-PLAN}" "$CONTRACT" ;;
    *)
      printf 'bash %s/state-guard.sh --agent %s  # inspect the reported constraint' "$SCRIPT_DIR" "${AGENT:-orchestrator}" ;;
  esac
}
# R4: every denial also carries a machine-readable recovery payload on its own
# line. The first line stays byte-identical (the guard reads the [CODE] token
# from it and pins its wording); this line is additive.
denial_payload() {
  local code="$1" msg="$2" fix payload missing
  # Keep the human recovery hint out of the payload: a caller that parses
  # the deny line for the Recovery command (contract/recovery-target-alignment.sh) must see exactly one
  # command, never the JSON-escaped copy of the same hint.
  missing="${msg%% Recovery: *}"
  [[ "$(jq -r '.enforcement.denial_payload.enabled // false' "$RULES" 2>/dev/null || echo false)" == "true" ]] || return 0
  fix="$(denial_fix_command "$code")"
  # Honest recoverability: a policy tamper is a host action; the agent cannot
  # retry its way out of it, so the payload must not advertise recoverable:true.
  local recoverable=true
  case "$code" in
    WF_POLICY_TAMPER) recoverable=false ;;
  esac
  payload="$(jq -cn --arg code "$code" --arg missing "$missing" --arg fix "$fix" --argjson rec "$recoverable" \
    '{code:$code, missing:$missing, fix_command:$fix, recoverable:$rec}' 2>/dev/null)"
  [[ -n "$payload" ]] || payload="{\"code\":\"$code\",\"recoverable\":true}"
  printf 'WF_DENIAL: %s\n' "$payload"
}
# deny REASON [REASON_CODE]: stable reason codes travel on stderr and in the
# audit record so agents can rank and trend denials (I-05).
deny() {
  local msg="$1" code="${2:-WF_UNKNOWN}"
  echo "WorkflowPolicy[$OP][$code]: $msg" >&2
  denial_payload "$code" "$msg" >&2
  audit "$OP" deny "code=$code $msg" 2>/dev/null || true
  exit 1
}

[[ "$FLOW_REQUIRED" == "true" ]] || \
  deny "full workflow enforcement is disabled or missing in rules.json" "$(wf_reason_code policy_tamper)"

# Deadlock lesson (D47): every contract failure deny must carry a recovery
# command admitted by the pre_shell exception below. Schema-invalid or torn
# envelopes use the bounded restart; other failures use break-glass recovery.
recovery_hint() {
  local code="${1:-contract_unparsed}" agent="${AGENT:-orchestrator}"
  printf ' Recovery: %s then retry this operation.' \
    "$(recovery_command "$agent" "$code")"
}
recovery_command() {
  local contract_path="$CONTRACT" script="contract-recover.sh"
  [[ "$2" != "contract_unparsed" ]] || script="contract-restart.sh"
  [[ "$contract_path" == /* ]] || contract_path="$PWD/$contract_path"
  printf 'bash %q --agent %q --reason %q --contract %q' \
    "$SCRIPT_DIR/$script" "$1" "$2" "$contract_path"
}
# The gate receives raw tool text before bash removes line continuations.
normalize_shell_continuations() {
  local input="$1" normalized="" ch i=0
  while (( i < ${#input} )); do
    ch="${input:i:1}"
    if [[ "$ch" == "\\" && "${input:i+1:1}" == $'\n' ]]; then
      i=$((i + 2))
      while [[ "${input:i:1}" == " " || "${input:i:1}" == $'\t' ]]; do
        i=$((i + 1))
      done
      continue
    fi
    normalized+="$ch"
    i=$((i + 1))
  done
  printf '%s' "$normalized"
}
# G0 receipt gate: envelopes past INIT must carry the session_bootstrap
# receipt stamped by session-isolation-guard.sh (verify-then-copy
# bootstrap). INIT-stage envelopes (fresh templates, source checkouts)
# stay exempt. When the envelope resolved through a per-session chain
# (WORKFLOW_SESSION_DIR or the derived <root>/<ses_id> path) and the
# runtime session id is resolvable, the receipt must carry it: a receipt
# stamped for a different session is stale and never vouches for this
# runtime. Explicit CONTRACT_FILE overrides and the legacy discovery
# chain never bind (sanctioned tooling paths and legacy fixtures).
receipt_gate() {
  local tail="$1" boot
  [[ "$STATE" != "INIT" ]] || return 0
  boot=$(jq -r '.session_bootstrap.ses_id // empty' "$CONTRACT" 2>/dev/null || echo "")
  [[ -n "$boot" ]] || deny "session envelope lacks the session_bootstrap receipt; run scripts/session-isolation-guard.sh first (G0 order: isolation guard -> contract validation -> memory bootstrap -> $tail)" "$(wf_reason_code session_bootstrap_missing)"
  if [[ "$PER_SESSION_LAYOUT" == 1 && -n "$RUNTIME_SES_ID" && "$boot" != "$RUNTIME_SES_ID" ]]; then
    deny "session_bootstrap receipt ses_id '$boot' does not match the runtime session id '$RUNTIME_SES_ID'; the envelope belongs to another session - bootstrap this session with scripts/session-isolation-guard.sh (never share envelopes)" "$(wf_reason_code session_bootstrap_mismatch)"
  fi
}

# Writes that must never bypass the sanctioned transition command. Matching
# is delegated to the canonical matcher: canonical component comparison after
# realpath -m, never substring (F-03), so .env does not match .env.example and
# contract.json* globs cover .prev/.new/.lockdir variants.
protected_target() {
  guard_is_protected_path "$1" "${PROTECTED_PATTERNS_ARR[@]}"
}

# Evidence must resolve to an artifact, not just be a non-empty string.
resolve_evidence() {
  local ev="$1" kind="${1%%:*}" val="${1#*:}" ledger="$SESSION_DIR/scores.jsonl"
  local task_id phase
  task_id=$(jq -r '.session.task_id // empty' "$CONTRACT" 2>/dev/null || echo "")
  case "$kind" in
    file)   [[ -f "$val" ]] ;;
    phase)
      [[ -f "$ledger" && -n "$task_id" ]] || return 1
      jq -e -R -s --arg t "$task_id" --arg p "$val" '
        split("\n") | map(select(length > 0)) | map(try fromjson catch null)
        | any(.[]; type == "object" and .task_id == $t and .phase == $p)
      ' "$ledger" >/dev/null 2>&1
      ;;
    ledger)
      [[ -f "$ledger" && -n "$task_id" && "$val" == "PASS" ]] || return 1
      phase="$FROM"
      ledger_phase_pass "$ledger" "$task_id" "$phase"
      ;;
    manual) [[ -n "$val" && ( "$FROM" == "BLOCKED" || "$TO" == "BLOCKED" || ( "$FROM" == "COMPLETE" && "$TO" == "INIT" ) ) ]] ;;
    *)      [[ -f "$ev" ]] ;;
  esac
}

# Shell writes to policy artifacts bypass every other boundary; deny them.
# The verdict comes from the canonical matcher (quote-aware segments, redirect
# targets, writers, opaque substring fallback). On a denial it prints the
# firing classification (opaque|redirect|writer) on stdout so deny() can
# attach a precise reason code.
protected_shell_write() {
  local code
  code=$(guard_shell_verdict "$1" "${PROTECTED_PATTERNS_ARR[@]}")
  [[ "$code" == "WF_ALLOW" ]] && return 1
  case "$code" in
    WF_OPAQUE_SHELL) echo "opaque_shell" ;;
    WF_REDIRECT_PROTECTED) echo "redirect_protected" ;;
    *) echo "shell_write" ;;
  esac
  return 0
}

# Shell commands have no tool/action object, so apply the same mutating-token
# boundary match used for tool arguments. This closes state gates without
# treating ordinary shell reads as mutations.
shell_mutating() {
  local cmd="$1" token seg first
  while IFS= read -r seg; do
    [[ -n "$seg" ]] || continue
    guard_is_opaque "$seg" && return 0
    guard_writer_cmd "$seg" && return 0
    read -r first _ <<< "$(guard_trim "$seg")"
    first="${first##*/}"
    [[ "$GUARD_INTERPRETERS" == *" $first "* ]] && return 0
    [[ -n "$(guard_redirect_targets "$seg")" ]] && return 0
  done < <(guard_split_segments "$cmd")
  [[ -n "$MUTATING_TOKENS" ]] || return 1
  for token in ${MUTATING_TOKENS//|/ }; do
    [[ "$cmd" =~ (^|[^a-zA-Z0-9_-])${token}([^a-zA-Z0-9_-]|$) ]] && return 0
  done
  return 1
}

# F-01/F-10 policy integrity. Two layers:
#   - governance.rules_sha256 is AUDIT metadata: stamped at INIT->PLAN by
#     transition.sh, stamped here on first use, and re-stamped (audited) when
#     the rules file legitimately changes mid-session. Sanctioned
#     reconfiguration - workflow/enforcement-gates.sh tunes require_score between transitions - is never
#     denied on its account; deployed-layout rules/ is shell- and tool-gated.
#   - the runtime policy manifest gates ENGINE SCRIPTS: stamped on first use,
#     verified at every transition, tamper = deny.
policy_integrity() {
  local rules_sha have rel f recorded actual manifest="$SESSION_DIR/policy-manifest.json" mline refresh_manifest=0
  if command -v sha256sum >/dev/null 2>&1; then
    rules_sha=$(sha256sum "$RULES" | cut -d' ' -f1)
  else
    rules_sha=$(shasum -a 256 "$RULES" | cut -d' ' -f1)
  fi
  [[ -n "$rules_sha" ]] || deny "unable to compute rules sha256" "$(wf_reason_code policy_tamper)"
  have=$(jq -r '.governance.rules_sha256 // empty' "$CONTRACT" 2>/dev/null || echo "")
  _stamp_rules_sha() {
    local tmp
    contract_lock_acquire "$SESSION_DIR" 30 || return 1
    tmp="$(contract_lock_tmp "$CONTRACT")" || { contract_lock_release; return 1; }
    if ! jq --arg sha "$rules_sha" '.governance.rules_sha256 = $sha' "$CONTRACT" > "$tmp" 2>/dev/null \
       || ! jq -e . "$tmp" >/dev/null 2>&1 || ! mv "$tmp" "$CONTRACT"; then
      rm -f "$tmp" 2>/dev/null || true
      contract_lock_release
      return 1
    fi
    contract_lock_release
    return 0
  }
  if [[ -z "$have" ]]; then
    _stamp_rules_sha || deny "unable to stamp governance.rules_sha256" "$(wf_reason_code policy_tamper)"
    audit policy_stamp allow "stamped governance.rules_sha256 on first use"
  elif [[ "$have" != "$rules_sha" ]]; then
    _stamp_rules_sha || true
    # #2: rules.json changed mid-session. The shipped engine scripts normally
    # change with it, so the runtime policy manifest must be re-stamped too;
    # otherwise a legitimate release update denies as manifest tamper.
    refresh_manifest=1
    audit policy_rules_changed allow "rules.json changed mid-session; sha re-stamped and policy manifest refresh scheduled"
  fi
  local -a mfiles=()
  mapfile -t mfiles < <(jq -r '.enforcement.policy_manifest.files[]?' "$RULES" 2>/dev/null)
  [[ ${#mfiles[@]} -gt 0 ]] || return 0
  if [[ ! -f "$manifest" || "$refresh_manifest" -eq 1 ]]; then
    mline=$(jq -n --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{generated_at:$ts,scripts:{}}')
    for rel in "${mfiles[@]}"; do
      # Same resolution as the verify loop below, so absolute entries (eval
      # harnesses pinning temp copies) are stamped, not silently skipped.
      case "$rel" in /*) f="$rel" ;; *) f="$ENGINE_ROOT/$rel" ;; esac
      [[ -f "$f" ]] || continue
      if command -v sha256sum >/dev/null 2>&1; then actual=$(sha256sum "$f" | cut -d' ' -f1); else actual=$(shasum -a 256 "$f" | cut -d' ' -f1); fi
      mline=$(printf '%s' "$mline" | jq -c --arg b "$(basename "$rel")" --arg h "$actual" '.scripts[$b] = $h')
    done
    printf '%s\n' "$mline" > "${manifest}.tmp" && mv "${manifest}.tmp" "$manifest" \
      || deny "unable to stamp policy manifest" "$(wf_reason_code policy_tamper)"
    if [[ "$refresh_manifest" -eq 1 ]]; then
      audit policy_manifest_refresh allow "re-stamped runtime policy manifest after rules.json changed"
    else
      audit policy_manifest_stamp allow "stamped runtime policy manifest on first use"
    fi
    return 0
  fi
  for rel in "${mfiles[@]}"; do
    # Absolute manifest entries are honored (eval harnesses pin temp copies);
    # relative entries resolve against the engine root.
    case "$rel" in /*) f="$rel" ;; *) f="$ENGINE_ROOT/$rel" ;; esac
    [[ -f "$f" ]] || continue
    if command -v sha256sum >/dev/null 2>&1; then actual=$(sha256sum "$f" | cut -d' ' -f1); else actual=$(shasum -a 256 "$f" | cut -d' ' -f1); fi
    recorded=$(jq -r --arg b "$(basename "$rel")" '.scripts[$b] // empty' "$manifest" 2>/dev/null)
    [[ -n "$recorded" ]] || continue
    [[ "$recorded" == "$actual" ]] || deny "policy manifest tamper detected: $rel" "$(wf_reason_code policy_tamper)"
  done
  return 0
}

# F-11: verify the workflow-audit.jsonl hash chain. A legacy prefix without
# hash fields is accepted only before the first chained record. On failure
# AUDIT_CHAIN_BROKEN_SEQ holds the 1-based seq (record index) of the first
# broken record, so --verify-chain can report it without changing the
# verdicts pre_completion depends on.
AUDIT_CHAIN_BROKEN_SEQ=""
audit_chain_ok() {
  AUDIT_CHAIN_BROKEN_SEQ=""
  [[ -f "$AUDIT" ]] || return 0
  local line prev hash body calc last="" seq=0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    seq=$((seq + 1))
    hash=$(printf '%s' "$line" | jq -r '.hash // empty' 2>/dev/null) || hash=""
    if [[ -z "$hash" ]]; then
      [[ -z "$last" ]] || { AUDIT_CHAIN_BROKEN_SEQ=$seq; return 1; }
      continue
    fi
    prev=$(printf '%s' "$line" | jq -r '.prev_hash // empty' 2>/dev/null) || prev=""
    [[ "$prev" == "$last" ]] || { AUDIT_CHAIN_BROKEN_SEQ=$seq; return 1; }
    body=$(printf '%s' "$line" | jq -c 'del(.hash)' 2>/dev/null) || { AUDIT_CHAIN_BROKEN_SEQ=$seq; return 1; }
    calc=$(printf '%s' "$body" | sha256_stream) || { AUDIT_CHAIN_BROKEN_SEQ=$seq; return 1; }
    [[ "$calc" == "$hash" ]] || { AUDIT_CHAIN_BROKEN_SEQ=$seq; return 1; }
    last="$hash"
  done < "$AUDIT"
  return 0
}

# --verify-chain (WP3): read-only chain verification. Walks the whole log
# with the same checks pre_completion runs and prints OK or the first broken
# seq. No policy evaluation, no writes; exit 0 only on a valid chain.
if [[ "$OP" == "--verify-chain" ]]; then
  if audit_chain_ok; then
    echo "OK"
    exit 0
  fi
  echo "BROKEN seq=${AUDIT_CHAIN_BROKEN_SEQ:-unknown}"
  exit 1
fi

# R5-R7 auto-repair hook (D8/D10/D11). Called before every contract_missing /
# contract_unparsed denial. Flag off -> returns 1 and the caller denies
# exactly as before (AC-6.1 parity). Flag on -> the bounded, audited repair
# runs; on success this process re-execs itself with the same argv so the
# very call that tripped the gate re-evaluates the repaired envelope
# (D11.8); on failure it denies with enriched feedback (AC-7.5). The schema
# validator is probed BEFORE any repair attempt (D11.7); an unreachable
# validator fails closed with validator_unavailable. A repair verdict of
# not_needed (envelope already validates) returns 1 so the caller denies
# normally - strict no-op, AC-6.2.
validator_available() {
  local probe="import jsonschema" flag="-c"
  command -v python3 >/dev/null 2>&1 || return 1
  python3 "$flag" "$probe" >/dev/null 2>&1
}

auto_repair_or_deny() {
  local code="$1" enabled out rc final dcode rout rrc
  enabled=$(jq -r '.enforcement.envelope_recovery.enabled // false' "$RULES" 2>/dev/null) || enabled=false
  [[ "$enabled" == "true" ]] || return 1
  if ! validator_available; then
    deny "schema validator unreachable; envelope repair cannot run safely for $CONTRACT" "$(wf_reason_code validator_unavailable)"
  fi
  out=$(bash "$ENGINE_ROOT/scripts/envelope-auto-repair.sh" --contract "$CONTRACT" \
    --agent "${AGENT:-controller}" --reason "$code" 2>&1); rc=$?
  final=$(printf '%s\n' "$out" | sed -n 's/^final_code=//p' | tail -n 1)
  if [[ "$out" == *"repair_state=not_needed"* || "$out" == *"repair_state=disabled"* ]]; then
    return 1
  fi
  if [[ $rc -eq 0 && "$out" == *"repair_state=repaired"* ]]; then
    audit envelope_repair_reload allow "envelope repaired (source in repair output); re-exec with the repaired envelope" 2>/dev/null || true
    exec env CONTRACT_FILE="$CONTRACT" AUDIT_FILE="$AUDIT" bash "$0" "${ORIGINAL_ARGV[@]}"
  fi
  case "$final" in
    repair_exhausted|validator_unavailable) dcode="$final" ;;
    *) dcode="contract_unrecoverable" ;;
  esac
  # Last-line recovery before failing every tool: contract-restart.sh
  # restores the newest valid snapshot or restarts the envelope from the
  # template at INIT (bounded by its own restart cap; a parseable BLOCKED
  # envelope is never rewound). On success the controller re-execs and the
  # gate re-evaluates against the recovered envelope.
  rout=$(bash "$SCRIPT_DIR/contract-restart.sh" --contract "$CONTRACT" --agent "${AGENT:-controller}" --reason "$code" 2>&1); rrc=$?
  if [[ $rrc -eq 0 ]]; then
    audit envelope_repair_reload allow "contract-restart applied ($rout); re-exec with the recovered envelope" 2>/dev/null || true
    exec env CONTRACT_FILE="$CONTRACT" AUDIT_FILE="$AUDIT" bash "$0" "${ORIGINAL_ARGV[@]}"
  fi
  if [[ $rrc -eq 4 ]]; then dcode="restart_limit"; fi
  deny "envelope auto-repair did not restore $CONTRACT; restart refused rc=$rrc ($rout)$(recovery_hint contract_unrecoverable)" "$(wf_reason_code "$dcode")"
}

case "$OP" in
  pre_shell)
    [[ -n "$CMD" ]] || deny "missing --command" "$(wf_reason_code missing_arg)"
    # Break-glass: the only command permitted while the envelope is
    # unparseable. Anchored to one recovery invocation (no chaining,
    # sanitized agent id) so a torn write cannot freeze its own repair.
    RECOVERY_RE='^[[:space:]]*bash[[:space:]]+.+contract-(recover|restart)\.sh[[:space:]]+--agent[[:space:]]+([A-Za-z0-9_-]+)[[:space:]]+--reason[[:space:]]+([A-Za-z0-9_-]+)[[:space:]]+--contract[[:space:]]+.+$'
    if [[ "$CMD" == *$'\\\n'* ]]; then
      recovery_cmd=$(normalize_shell_continuations "$CMD")
    else
      recovery_cmd="$CMD"
    fi
    if [[ "$recovery_cmd" =~ $RECOVERY_RE ]]; then
      recovery_script="contract-${BASH_REMATCH[1]}.sh"
      recovery_agent="${BASH_REMATCH[2]}"
      recovery_reason="${BASH_REMATCH[3]}"
      expected_recovery="$(recovery_command "$recovery_agent" "$recovery_reason")"
      if [[ "$recovery_script" == "contract-restart.sh" && "$recovery_reason" == "contract_unparsed" ]] \
        && [[ "$recovery_cmd" == "$expected_recovery" ]]; then
          allow "bounded contract restart recovery" "ALLOW bounded contract restart command"
          exit 0
      fi
      if [[ "$recovery_script" == "contract-recover.sh" ]] \
        && [[ "$recovery_cmd" == "$(recovery_command "$recovery_agent" "$recovery_reason" "contract-recover.sh")" ]]; then
          allow "break-glass contract recovery" "ALLOW break-glass contract recovery command"
          exit 0
      fi
    fi
    [[ "$STATE" != "UNKNOWN" ]] || auto_repair_or_deny contract_unparsed || deny "$(contract_problem)$(recovery_hint contract_unparsed)" "$(wf_reason_code contract_unparsed)"
    state_valid "$STATE" || deny "state $STATE not declared in rules.json" "$(wf_reason_code invalid_state)"
    receipt_gate "maintenance"
    heartbeat_ok || deny "guard heartbeat missing: workflow-guard plugin not armed" "$(wf_reason_code heartbeat_missing)"
    policy_integrity
    [[ "$CONTRACT_EXISTS" == true || ! -f "$SESSION_DIR/state.md" ]] || auto_repair_or_deny contract_missing || deny "contract missing in live session$(recovery_hint contract_missing)" "$(wf_reason_code contract_missing)"
    receipt_gate "shell"
    if memory_bootstrap_command \
      && [[ -z "$(jq -r '.governance.memory_bootstrap.at // empty' "$CONTRACT" 2>/dev/null)" ]]; then
      allow "sanctioned memory bootstrap evidence setter" "ALLOW memory bootstrap evidence setter"
      exit 0
    fi
    if operator_unblock_command; then
      allow "host-authorized BLOCKED recovery command" "ALLOW operator unblock command"
      exit 0
    fi
    if [[ "$CMD" == *"unblock-session.sh"* ]]; then
      deny "BLOCKED recovery is allowed only through the host-authorized wrapper lane" "$(wf_reason_code breakglass_required)"
    fi
    heartbeat_ok || deny "guard heartbeat missing: workflow-guard plugin not armed" "$(wf_reason_code heartbeat_missing)"
    policy_integrity
    if [[ " $TERMINAL_STATES " == *" $STATE "* ]]; then
      shell_mutating "$CMD" && deny "mutating shell command not allowed in terminal state $STATE" "$(wf_reason_code mutating_state)"
    fi
    if shell_mutating "$CMD"; then
      memory_bootstrap_required || deny "memory bootstrap receipt missing; complete G0/G1 bootstrap first" "$(wf_reason_code evidence_denied)"
      [[ " $WRITE_STATES " == *" $STATE "* ]] || \
        deny "shell mutation is allowed only in state(s): $WRITE_STATES (current: $STATE); use transition.sh for legal state changes after bootstrap and evidence requirements" "$(wf_reason_code mutating_state)"
    fi
    kind=$(protected_shell_write "$CMD") && deny "protected artifact write via shell: $CMD" "$(wf_reason_code "$kind")"
    allow "shell ${CMD:0:80}" "ALLOW shell command" ;;
  post_shell)
    allow "shell ${CMD:0:80}" "AUDITED shell ${CMD:0:80}" ;;
  pre_tool_action)
    [[ -n "$TOOL" ]] || deny "missing --tool" "$(wf_reason_code missing_arg)"
    [[ "$STATE" != "UNKNOWN" ]] || auto_repair_or_deny contract_unparsed || deny "$(contract_problem)$(recovery_hint contract_unparsed)" "$(wf_reason_code contract_unparsed)"
    state_valid "$STATE" || deny "state $STATE not declared in rules.json" "$(wf_reason_code invalid_state)"
    # A live session (state.md present) must have a contract. Source checkouts may not.
    [[ "$CONTRACT_EXISTS" == true || ! -f "$SESSION_DIR/state.md" ]] || auto_repair_or_deny contract_missing || deny "contract missing in live session$(recovery_hint contract_missing)" "$(wf_reason_code contract_missing)"
    # G0 session isolation: receipt gate + runtime session-id binding.
    receipt_gate "everything else"
    policy_integrity
    heartbeat_ok || deny "guard heartbeat missing: workflow-guard plugin not armed" "$(wf_reason_code heartbeat_missing)"
    class=$(guard_classify "$TOOL" "${ARG_TOKENS[@]}")
    if [[ "$class" != "read" ]]; then
      memory_bootstrap_required || deny "memory bootstrap receipt missing; complete G0/G1 bootstrap first" "$(wf_reason_code evidence_denied)"
    fi
    if tool_is_write "$TOOL"; then
      [[ " $WRITE_STATES " == *" $STATE "* ]] || \
        deny "host write tool $TOOL is allowed only in state(s): $WRITE_STATES (current: $STATE); use transition.sh for legal state changes after bootstrap and evidence requirements" "$(wf_reason_code mutating_state)"
    fi
    if tool_is_write "$TOOL" || [[ "$class" != "read" ]]; then
      [[ ${#TARGETS[@]} -gt 0 ]] || deny "missing --target for $TOOL" "$(wf_reason_code missing_arg)"
      for t in "${TARGETS[@]}"; do
        if protected_target "$t"; then
          # Host-only scoped structural override. A valid host-minted token
          # scopes exactly one structural policy off for this one write. With
          # the flag unset this branch is skipped, so the original deny path
          # is byte-identical.
          if [[ "${WORKFLOW_CONFIRM_FEATURE:-}" == "1" ]] && confirm_lane_allows "$t"; then
            continue
          fi
          deny "protected target $t (use transition.sh for contract.json, pre_policy_edit for policy files, pre_maintenance for index_repository)" "$(wf_reason_code protected_target)"
        fi
      done
      # COMPLETE is terminal (F-07): only read-classified tools flow through;
      # sanctioned post-completion writes use the learner lane scripts.
      if [[ " $TERMINAL_STATES " == *" $STATE "* ]]; then
        case "$class" in
          mutate) deny "mutating tool $TOOL not allowed in terminal state $STATE" "$(wf_reason_code mutating_state)" ;;
          *) deny "tool $TOOL (class $class) not allowed in terminal state $STATE" "$(wf_reason_code unclassified_state)" ;;
        esac
      fi
      # Full-flow gate: host writes are execution-only; MCP mutations follow
      # their explicitly configured workflow-state allowlist.
      if [[ "$class" == "mutate" ]]; then
        [[ " $MUTATING_STATES " == *" $STATE "* ]] || \
          deny "mutating tool $TOOL not allowed in state $STATE" "$(wf_reason_code mutating_state)"
      elif [[ "$class" == "unclassified" ]]; then
        [[ " $WRITE_STATES " == *" $STATE "* ]] || \
          deny "unclassified non-read tool $TOOL is allowed only in state(s): $WRITE_STATES (current: $STATE)" "$(wf_reason_code unclassified_state)"
      fi
    fi
    allow "$TOOL ${TARGET:-}" "ALLOW tool=$TOOL state=$STATE class=$class" ;;
  post_tool_action)
    allow "$TOOL" "AUDITED tool=$TOOL" ;;
  pre_maintenance)
    # F-08 sanctioned lane: allowlisted, audited, rate-limited maintenance in
    # states where mutating tools are otherwise denied. Policy artifacts are
    # never reachable through this lane.
    [[ -n "$TOOL" ]] || deny "missing --tool" "$(wf_reason_code missing_arg)"
    [[ "$STATE" != "UNKNOWN" ]] || auto_repair_or_deny contract_unparsed || deny "$(contract_problem)$(recovery_hint contract_unparsed)" "$(wf_reason_code contract_unparsed)"
    state_valid "$STATE" || deny "state $STATE not declared in rules.json" "$(wf_reason_code invalid_state)"
    lane_ok=0
    for x in ${LANE_TOOLS//,/ }; do [[ "$TOOL" == *"$x"* ]] && lane_ok=1; done
    [[ "$lane_ok" == 1 ]] || deny "tool $TOOL is not in the maintenance lane (allowed: $LANE_TOOLS)" "$(wf_reason_code maintenance_lane)"
    [[ " $LANE_STATES " == *" $STATE "* ]] || deny "maintenance lane not available in state $STATE (allowed: $LANE_STATES)" "$(wf_reason_code maintenance_lane)"
    for t in "${TARGETS[@]}"; do
      protected_target "$t" && deny "protected target $t (maintenance lane never covers policy artifacts)" "$(wf_reason_code protected_target)"
    done
    used=0
    [[ -f "$AUDIT" ]] && used=$(grep -c '"op":"pre_maintenance","status":"allow"' "$AUDIT" 2>/dev/null) || used=0
    [[ "$used" =~ ^[0-9]+$ ]] || used=0
    (( used < LANE_MAX )) || deny "maintenance lane rate-limited for this session ($used/$LANE_MAX pre_maintenance grants)" "$(wf_reason_code maintenance_lane)"
    allow "$TOOL ${TARGET:-}" "ALLOW maintenance tool=$TOOL state=$STATE ($((used + 1))/$LANE_MAX)" ;;
  pre_policy_edit)
    # I-14 break-glass: a host-only env grant plus a non-empty reason. The
    # grant must be fresh (under 15 minutes) and every use is loudly audited
    # as WF-BREAKGLASS. This is the only sanctioned path that may touch the
    # protected policy files.
    [[ "${WORKFLOW_OPERATOR_BREAKGLASS:-}" == "1" ]] || deny "policy edits require the host-only WORKFLOW_OPERATOR_BREAKGLASS=1 grant" "$(wf_reason_code breakglass_required)"
    [[ "$STATE" != "UNKNOWN" ]] || deny "policy edit refused for unparseable envelope$(recovery_hint contract_unparsed)" "$(wf_reason_code contract_unparsed)"
    state_valid "$STATE" || deny "state $STATE not declared in rules.json" "$(wf_reason_code invalid_state)"
    [[ -n "$REASON" ]] || deny "break-glass requires --reason" "$(wf_reason_code breakglass_required)"
    if [[ -n "${WORKFLOW_OPERATOR_BREAKGLASS_TS:-}" ]]; then
      bg_now=$(date +%s)
      bg_age=$(( bg_now - WORKFLOW_OPERATOR_BREAKGLASS_TS ))
      (( bg_age >= 0 && bg_age < 900 )) || deny "break-glass grant expired (must be under 15 minutes old)" "$(wf_reason_code breakglass_required)"
    fi
    [[ ${#TARGETS[@]} -gt 0 ]] || deny "missing --target for policy edit" "$(wf_reason_code missing_arg)"
    allow "WF-BREAKGLASS policy edit target=${TARGET:-} reason=${REASON}" "ALLOW break-glass policy edit" ;;
  pre_delegation)
    [[ -n "$AGENT" ]] || deny "missing --agent" "$(wf_reason_code missing_arg)"
    [[ "$ATTEMPT_HASH" =~ ^[a-fA-F0-9]{64}$ ]] || deny "missing or invalid --attempt-hash" "$(wf_reason_code missing_arg)"
    [[ "$STATE" != "UNKNOWN" ]] || auto_repair_or_deny contract_unparsed || deny "$(contract_problem)$(recovery_hint contract_unparsed)" "$(wf_reason_code contract_unparsed)"
    [[ "$STATE" != "BLOCKED" ]] || deny "state BLOCKED requires user intervention; no automatic recovery" "$(wf_reason_code invalid_state)"
    # G0 session isolation: receipt gate + runtime session-id binding.
    receipt_gate "any delegation"
    [[ -f "$CONTRACT" ]] || auto_repair_or_deny contract_missing || deny "no contract for delegation$(recovery_hint contract_missing)" "$(wf_reason_code contract_missing)"
    policy_integrity
    memory_bootstrap_required || deny "memory bootstrap receipt missing; run ctx_knowledge recall and scripts/record-evidence.sh --memory-bootstrap before delegating" "$(wf_reason_code evidence_denied)"
    args=(--contract "$CONTRACT" --agent "$AGENT")
    bash "$SCRIPT_DIR/state-guard.sh" "${args[@]}" >/dev/null 2>&1 || deny "agent $AGENT not permitted in $STATE" "$(wf_reason_code agent_denied)"
    loop_diff_hash=""
    if command -v git >/dev/null 2>&1; then
      loop_diff_hash=$(
        {
          printf 'tracked\n'
          git diff HEAD --no-ext-diff --binary 2>/dev/null
          printf '\nuntracked\n'
          git ls-files --others --exclude-standard -z 2>/dev/null |
            while IFS= read -r -d '' path; do
              if command -v sha256sum >/dev/null 2>&1; then sha256sum "$path" 2>/dev/null
              else shasum -a 256 "$path" 2>/dev/null; fi
            done
        } | sha256_stream
      )
    fi
    loop_task=$(jq -r '.session.task_id // "unknown"' "$CONTRACT" 2>/dev/null || echo unknown)
    loop_hash=$(printf '%s\n' "$loop_task" "$STATE" "$AGENT" "$ATTEMPT_HASH" "$loop_diff_hash" | sha256_stream)
    [[ "$loop_hash" =~ ^[a-fA-F0-9]{64}$ ]] || deny "unable to fingerprint delegation attempt" "$(wf_reason_code loop_unavailable)"
    heartbeat_ok || deny "guard heartbeat missing: workflow-guard plugin not armed" "$(wf_reason_code heartbeat_missing)"
    loop_rc=0
    # Serialize loop-state updates across concurrent subagents.
    exec 199>"$SESSION_DIR/.loop.lock" 2>/dev/null || true
    [[ -x /usr/bin/flock ]] && /usr/bin/flock -x 199 2>/dev/null || true
    bash "$SCRIPT_DIR/loop-guard.sh" \
      --contract "$CONTRACT" --state "$SESSION_DIR/loop-state.json" \
      --task "$loop_task" --phase "$STATE" --hash "$loop_hash" >/dev/null 2>&1 || loop_rc=$?
    [[ -x /usr/bin/flock ]] && /usr/bin/flock -u 199 2>/dev/null || true
    exec 199>&- 2>/dev/null || true
    if [[ "$loop_rc" -eq 2 ]]; then
      deny "identical delegation attempt hash: change approach" "$(wf_reason_code loop_repeat)"
    elif [[ "$loop_rc" -eq 3 ]]; then
      deny "delegation loop limit exceeded" "$(wf_reason_code loop_limit)"
    elif [[ "$loop_rc" -ne 0 ]]; then
      deny "loop guard unavailable or invalid" "$(wf_reason_code loop_unavailable)"
    fi
    allow "$AGENT" "ALLOW delegation agent=$AGENT state=$STATE" ;;
  post_delegation)
    allow "$AGENT" "AUDITED delegation agent=$AGENT" ;;
  pre_transition)
    heartbeat_ok || deny "guard heartbeat missing: workflow-guard plugin not armed" "$(wf_reason_code heartbeat_missing)"
    receipt_gate "transition"
    [[ -n "$TO" ]] || deny "missing --to" "$(wf_reason_code missing_arg)"
    [[ -n "$AGENT" ]] || deny "agent identity required for transition" "$(wf_reason_code missing_arg)"
    [[ -n "$EVIDENCE" ]] || deny "evidence id required" "$(wf_reason_code missing_arg)"
    [[ "$STATE" != "UNKNOWN" ]] || auto_repair_or_deny contract_unparsed || deny "$(contract_problem)$(recovery_hint contract_unparsed)" "$(wf_reason_code contract_unparsed)"
    state_valid "$STATE" || deny "state $STATE not declared in rules.json" "$(wf_reason_code invalid_state)"
    FROM="$STATE"
    # Repeated delivery of the same desired state is an idempotent success,
    # not an illegal transition. This makes retries resilient to process
    # crashes and prevents PLAN->PLAN style audit denials.
    if [[ "$FROM" == "$TO" ]]; then
      heartbeat_ok || deny "guard heartbeat missing: workflow-guard plugin not armed" "$(wf_reason_code heartbeat_missing)"
      receipt_gate "transition"
      policy_integrity
      resolve_evidence "$EVIDENCE" || deny "evidence $EVIDENCE does not resolve to an artifact" "$(wf_reason_code evidence_denied)"
      allow "$STATE==$TO (idempotent)" "ALLOW already-at-state $STATE -> $TO"
    fi
    if [[ "$TO" != "BLOCKED" \
      && -z "$(jq -r '.governance.memory_bootstrap.at // empty' "$CONTRACT" 2>/dev/null)" ]]; then
      deny "memory bootstrap receipt missing; run ctx_knowledge recall and scripts/record-evidence.sh --memory-bootstrap before transitioning" "$(wf_reason_code evidence_denied)"
    fi
    # COMPLETE is terminal (F-10): no edge leaves it except the single audited
    # continuation COMPLETE->INIT authorized by user override.
    if [[ " $TERMINAL_STATES " == *" $FROM "* ]]; then
      if [[ "$FROM" == "COMPLETE" && "$TO" == "INIT" \
            && "$(evidence_kind "$EVIDENCE")" == "manual" \
            && "$(jq -r '.governance.user_override // false' "$CONTRACT" 2>/dev/null)" == "true" \
            && -f "$SESSION_DIR/learning-records.jsonl" ]]; then
        active=$(LEARNING_LOG="$SESSION_DIR/learning-records.jsonl" bash "$SCRIPT_DIR/learning-record.sh" active 2>/dev/null) || active="[]"
        if [[ "$(printf '%s' "$active" | jq 'length' 2>/dev/null || echo 0)" -ge 1 ]] && audit_chain_ok; then
          allow "continuation $FROM->$TO" "ALLOW audited continuation COMPLETE->INIT"
        else
          deny "state $FROM is terminal; follow-up work opens a new session" "$(wf_reason_code illegal_transition)"
        fi
      else
        deny "state $FROM is terminal; follow-up work opens a new session" "$(wf_reason_code illegal_transition)"
      fi
    fi
    policy_integrity
    phase_evidence_ok "$(evidence_kind "$EVIDENCE")" || deny "evidence kind not permitted for $FROM->$TO" "$(wf_reason_code evidence_denied)"
    resolve_evidence "$EVIDENCE" || deny "evidence $EVIDENCE does not resolve to an artifact" "$(wf_reason_code evidence_denied)"
    args=(--contract "$CONTRACT" --to "$TO" --agent "$AGENT")
    bash "$SCRIPT_DIR/state-guard.sh" "${args[@]}" >/dev/null 2>&1 || deny "illegal transition $STATE -> $TO (agent $AGENT)" "$(wf_reason_code illegal_transition)"
    allow "$STATE->$TO evidence=$EVIDENCE" "ALLOW transition $STATE -> $TO" ;;
  post_transition)
    allow "${FROM:-?}->${TO:-?}" "AUDITED transition ${FROM:-?} -> ${TO:-?}" ;;
  pre_completion)
    missing=""
    ledger="$SESSION_DIR/scores.jsonl"
    [[ -f "$ledger" ]] || missing="$missing scores.jsonl"
    if [[ -f "$CONTRACT" ]]; then
      [[ "$(jq -r '.governance.memory_bootstrap.at // empty' "$CONTRACT" 2>/dev/null)" != "" ]] || missing="$missing memory_bootstrap"
      [[ "$(jq -r '.governance.judge_coverage.judge_backed // 0' "$CONTRACT" 2>/dev/null)" -ge 1 ]] 2>/dev/null || missing="$missing judge_backed_coverage"
    fi
    # Completion evidence must belong to this task; stale ledger rows from a
    # prior task cannot satisfy the current task's gates.
    task_id=$(jq -r '.session.task_id // empty' "$CONTRACT" 2>/dev/null || echo "")
    [[ -n "$task_id" ]] || missing="$missing task_id"
    for phase in PLAN EXECUTE REVIEW; do
      if [[ -n "$task_id" ]]; then
        judge_backed=false
        [[ "$phase" != "REVIEW" ]] || judge_backed=true
        ledger_phase_pass "$ledger" "$task_id" "$phase" "$judge_backed" || {
          if [[ "$phase" == "REVIEW" ]]; then missing="$missing judge_backed_REVIEW"
          else missing="$missing ledger_${phase}"; fi
        }
      fi
    done
    # A verified, unexpired learning record must exist.
    if [[ -f "$SESSION_DIR/learning-records.jsonl" ]]; then
      active=$(LEARNING_LOG="$SESSION_DIR/learning-records.jsonl" bash "$SCRIPT_DIR/learning-record.sh" active 2>/dev/null) || active="[]"
      [[ "$(printf '%s' "$active" | jq 'length' 2>/dev/null || echo 0)" -ge 1 ]] || missing="$missing learning_record"
    else
      missing="$missing learning_record"
    fi
    audit_chain_ok || deny "workflow audit hash chain broken (tamper-evident trail, F-11)" "$(wf_reason_code audit_failure)"
    [[ -z "$missing" ]] || deny "incomplete evidence:$missing" "$(wf_reason_code evidence_denied)"
    allow "completion evidence present" "ALLOW completion" ;;
  *)
    echo "usage: workflow-controller.sh {pre_shell|post_shell|pre_tool_action|post_tool_action|pre_maintenance|pre_policy_edit|pre_delegation|post_delegation|pre_transition|post_transition|pre_completion|--verify-chain} [flags]" >&2
    exit 2 ;;
esac
