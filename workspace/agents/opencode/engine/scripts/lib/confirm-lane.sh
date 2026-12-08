#!/usr/bin/env bash
# confirm-lane.sh - host-minted, one-shot structural override verification.
#
# Sourced by workflow-controller.sh. Every decision here is inert unless the
# host sets WORKFLOW_CONFIRM_FEATURE=1; with the flag unset the controller
# never calls confirm_lane_allows and the original deny path is unchanged.
#
# A structural protected write is allowed only when all of these hold:
#   - the target is structural (rules/, docs/adr/, memos/) and not hard floor
#   - a single well-formed WFC1 token was passed via --arg-token
#   - the token's ledger row matches exact target, policy, agent and session
#   - the nonce hash, chained ledger hash and prior ask event all verify
#   - the token is unexpired and unconsumed
# On success the token is consumed under the contract lock and a chained
# WF_POLICY_SCOPED_OFF audit event is emitted for the exact action.

_CONFIRM_CLASSES=(structural_rules_dir structural_docs_adr structural_memos)

# Verify the prev_hash/hash chain of a JSONL ledger. hash = sha256(body
# without .hash), prev_hash = previous row's hash (empty for the first row).
_wf_ledger_chain_ok() {
  local file="$1" line body prev="" got want ph
  [[ -f "$file" ]] || return 1
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    body=$(printf '%s' "$line" | jq -c 'del(.hash)' 2>/dev/null) || return 1
    want=$(printf '%s' "$body" | sha256_stream) || return 1
    got=$(printf '%s' "$line" | jq -r '.hash // empty' 2>/dev/null) || return 1
    [[ "$got" == "$want" ]] || return 1
    ph=$(printf '%s' "$line" | jq -r '.prev_hash // ""' 2>/dev/null) || return 1
    [[ "$ph" == "$prev" ]] || return 1
    prev="$got"
  done < "$file"
  return 0
}

# Returns 0 when the structural write is confirmed (token consumed, audit
# emitted); 1 when the target is not a structural class, so the caller falls
# through to the ordinary protected-target deny. Security failures call deny
# directly (they are fail-closed and exit 1).
confirm_lane_allows() {
  local target="$1" canon policy="" p pattern tok="" a row qid
  local issued expires now nonce_hash row_pattern prev cbody chash cline tmp
  canon=$(realpath -m -- "$target" 2>/dev/null) || canon="$target"

  # Floor beats override: no token can authorize a floor artifact.
  if wf_hard_floor_match "$canon"; then
    deny "no confirmation token can override the hard floor: $target" "$(wf_reason_code hard_floor_deny)"
  fi

  # Derive the policy from the registry, never from the token: a token cannot
  # widen its own scope. A non-structural protected target is left to the
  # normal deny path.
  for p in "${_CONFIRM_CLASSES[@]}"; do
    pattern=$(wf_scoped_policy_pattern "$p")
    if guard_is_protected_path "$canon" "$pattern"; then policy="$p"; break; fi
  done
  [[ -n "$policy" ]] || return 1
  # Serialize verification and consumption under the shared contract lock
  # (same domain as user-confirm.sh) so two writers cannot consume one token.
  contract_lock_acquire "$SESSION_DIR" 30 || deny "could not acquire contract lock for confirmation" "$(wf_reason_code audit_failure)"
  trap 'contract_lock_release' EXIT

  for a in "${ARG_TOKENS[@]}"; do
    if [[ "$a" == WFC1_* ]]; then
      [[ -z "$tok" ]] || deny "multiple confirmation tokens supplied" "$(wf_reason_code hard_floor_deny)"
      tok="$a"
    fi
  done
  [[ -n "$tok" ]] || deny "structural write $target requires a host-minted token (scripts/user-confirm.sh)" "$(wf_reason_code confirmation_required)"

  wf_confirm_parse_token "$tok" || deny "malformed confirmation token" "$(wf_reason_code hard_floor_deny)"

  local ledger="$SESSION_DIR/user-confirmations.jsonl"
  [[ -f "$ledger" ]] || deny "confirmation ledger missing" "$(wf_reason_code hard_floor_deny)"
  _wf_ledger_chain_ok "$ledger" || deny "confirmation ledger hash chain broken" "$(wf_reason_code hard_floor_deny)"

  # Reuse / forgery / stale / wrong-target probes are all audited as floor
  # abuse (attempt labels are carried in the denial detail).
  if jq -e -R -s --arg tid "$WF_C_TOKEN_ID" '
      split("\n") | map(select(length > 0) | fromjson? )
      | any(.[]; .token_id == $tid and .consumed == true)
    ' "$ledger" >/dev/null 2>&1; then
    deny "confirmation token already consumed (attempt=reused)" "$(wf_reason_code hard_floor_deny)"
  fi

  row=$(jq -c -R -s --arg tid "$WF_C_TOKEN_ID" --arg policy "$policy" --arg target "$canon" '
      split("\n") | map(select(length > 0) | fromjson? )
      | map(select(.token_id == $tid and .consumed == false and .confirm_method == "host_cli" and .policy == $policy and .target == $target))
      | if length == 1 then .[0] else empty end
    ' "$ledger" 2>/dev/null) || deny "no matching unconsumed confirmation row" "$(wf_reason_code hard_floor_deny)"
  [[ -n "$row" ]] || deny "no matching unconsumed confirmation row" "$(wf_reason_code hard_floor_deny)"

  [[ "$(jq -r '.agent' <<<"$row")" == "$AGENT" ]] || deny "confirmation agent mismatch (attempt=agent_mismatch)" "$(wf_reason_code hard_floor_deny)"
  [[ "$(jq -r '.session' <<<"$row")" == "$WF_C_SESSION" ]] || deny "confirmation session mismatch (attempt=agent_mismatch)" "$(wf_reason_code hard_floor_deny)"
  row_pattern=$(jq -r '.pattern // empty' <<<"$row")
  [[ -n "$row_pattern" ]] && guard_is_protected_path "$canon" "$row_pattern" || deny "confirmation pattern does not cover target (attempt=wrong_target)" "$(wf_reason_code hard_floor_deny)"
  nonce_hash=$(printf '%s' "$WF_C_NONCE" | sha256_stream)
  [[ "$(jq -r '.nonce_hash' <<<"$row")" == "$nonce_hash" ]] || deny "confirmation nonce mismatch (attempt=forged)" "$(wf_reason_code hard_floor_deny)"

  issued=$(jq -r '.issued_ts // empty' <<<"$row")
  expires=$(jq -r '.expires_ts // empty' <<<"$row")
  [[ "$issued" =~ ^[0-9]+$ && "$expires" =~ ^[0-9]+$ ]] || deny "confirmation timestamps invalid (attempt=stale)" "$(wf_reason_code hard_floor_deny)"
  now=$(date -u +%s)
  (( now >= issued && now <= expires )) || deny "confirmation token expired (attempt=stale)" "$(wf_reason_code hard_floor_deny)"

  # The ask must exist: the question event id is the hash of a chained
  # WF_CONFIRMATION_REQUIRED audit record (an agent-recorded ask is rejected).
  qid=$(jq -r '.question_event_id // empty' <<<"$row")
  [[ -n "$qid" ]] || deny "confirmation has no ask event" "$(wf_reason_code hard_floor_deny)"
  grep -F "\"hash\":\"$qid\"" "$AUDIT" 2>/dev/null | grep -q 'WF_CONFIRMATION_REQUIRED' || \
    deny "confirmation ask event not found in audit (attempt=forged)" "$(wf_reason_code hard_floor_deny)"

  # Consume under the shared contract lock (same domain as the minter).
  prev=$(tail -n 1 "$ledger" 2>/dev/null | jq -r '.hash // empty' 2>/dev/null) || prev=""
  cbody=$(jq -cn --arg tid "$WF_C_TOKEN_ID" --arg target "$canon" --arg agent "$AGENT" \
    --arg status "consumed" --arg prev "$prev" \
    '{token_id:$tid,consumed:true,target:$target,agent:$agent,status:$status,prev_hash:$prev}') || {
    contract_lock_release; deny "could not build consumption record" "$(wf_reason_code audit_failure)"; }
  chash=$(printf '%s' "$cbody" | sha256_stream)
  cline=$(printf '%s' "$cbody" | jq -c --arg h "$chash" '. + {hash:$h}') || {
    contract_lock_release; deny "could not serialize consumption record" "$(wf_reason_code audit_failure)"; }
  tmp=$(contract_lock_tmp "$ledger") || {
    contract_lock_release; deny "could not stage consumption temp" "$(wf_reason_code audit_failure)"; }
  if ! { cat "$ledger"; printf '%s\n' "$cline"; } > "$tmp"; then
    rm -f "$tmp"; contract_lock_release; deny "could not stage consumption ledger" "$(wf_reason_code audit_failure)"
  fi
  mv -f "$tmp" "$ledger" || {
    rm -f "$tmp"; contract_lock_release; deny "could not commit consumption ledger" "$(wf_reason_code audit_failure)"; }
  contract_lock_release
  trap - EXIT

  # Chained, single-action audit for the exact protected write.
  audit "$OP" scoped_off "code=WF_POLICY_SCOPED_OFF target=$target policy=$policy token_id=$WF_C_TOKEN_ID" || \
    deny "scoped-off audit persistence failed" "$(wf_reason_code audit_failure)"
  return 0
}
