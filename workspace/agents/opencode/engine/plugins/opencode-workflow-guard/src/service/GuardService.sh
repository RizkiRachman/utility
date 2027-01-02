#!/usr/bin/env bash
# GuardService.sh - the one decision function: check(tool, target) -> decision.
#
# Strategy: each tool kind has its own evaluate function, looked up in
# GuardService_strategies. Adding a kind is one line, not another branch.

GuardService_stateName() {
  local state=""
  if StateRepository_exists; then
    state="$(WorkflowState_getState "$(StateRepository_read)")"
  fi
  [[ -n "$state" ]] || state="$WorkflowStateName_INIT"
  printf '%s' "$state"
}

GuardService_strategies() { # <kind>:<function>
  printf '%s\n' \
    "write:GuardService_strategyWrite" \
    "shell:GuardService_strategyShell"
}

GuardService_toolKind() { # <tool> <rulesJson> -> read | write | shell
  # Tool-name classes are engine vocabulary: the canonical manifest declares
  # states, edges and protected paths, not tool names. Defaults mirror guard.js
  # (bash/shell are shell tools; edit/write/patch class tools are writes).
  printf '%s' "$2" | jq -r --arg t "${1,,}" '
    def matches($list): [$list[]? | select(. as $k | $t | contains($k))] | length > 0;
    if matches(.tools.shell // ["shell", "bash", "exec"]) then "shell"
    elif matches(.tools.write // ["edit", "write", "patch", "create", "delete"]) then "write"
    else "read" end' 2>/dev/null
}

GuardService_protectedPatterns() { # <rulesJson>
  JsonUtil_getJson "$1" protectedPaths
}

GuardService_writeGate() { # <state> <rulesJson>
  local state="$1"
  if printf '%s' "$2" | jq -e --arg s "$state" '(.writeStates // []) | index($s) != null' >/dev/null 2>&1; then
    GuardDecision_allow
    return 0
  fi
  GuardDecision_deny "$DecisionCode_WRONG_STATE" \
    "state $state does not allow writes; finish the state, score it, then transition"
}

GuardService_strategyWrite() { # <tool> <target> <rulesJson>
  local target="$2" rules="$3" patterns
  patterns="$(GuardService_protectedPatterns "$rules")"
  if PathUtil_isProtected "$target" "$patterns"; then
    GuardDecision_deny "$DecisionCode_PROTECTED" "protected target: $target"
    return 0
  fi
  GuardService_writeGate "$(GuardService_stateName)" "$rules"
}

GuardService_strategyShell() { # <tool> <target> <rulesJson>
  local command="$2" rules="$3" patterns code
  local -a pats=()
  patterns="$(GuardService_protectedPatterns "$rules")"
  mapfile -t pats < <(printf '%s' "$patterns" | jq -r '.[]?' 2>/dev/null)
  if code="$(guard_shell_verdict "$command" ${pats[@]+"${pats[@]}"})"; then
    GuardDecision_deny "$DecisionCode_PROTECTED" "shell command denied: $code"
    return 0
  fi
  if ShellUtil_isMutating "$command"; then
    GuardService_writeGate "$(GuardService_stateName)" "$rules"
    return 0
  fi
  GuardDecision_allow
}

GuardService_evaluate() { # <tool> <target> <rulesJson> -> GuardDecision json
  local tool="$1" target="$2" rules="$3" kind entry handler
  kind="$(GuardService_toolKind "$tool" "$rules")"
  for entry in $(GuardService_strategies); do
    [[ "${entry%%:*}" == "$kind" ]] || continue
    handler="${entry#*:}"
    "$handler" "$tool" "$target" "$rules"
    return 0
  done
  GuardDecision_allow
}

GuardService_check() { # <CheckRequest json> -> GuardDecision json
  local request="$1" tool target decision allowed code mode
  tool="$(CheckRequest_getTool "$request")"
  target="$(CheckRequest_getTarget "$request")"
  mode="${WORKFLOW_MODE:-enforce}"

  if [[ "$mode" == "off" ]]; then
    GuardDecision_allow
    return 0
  fi

  decision="$(GuardService_evaluate "$tool" "$target" "$(RulesRepository_load)")"
  allowed="$(GuardDecision_isAllowed "$decision" && printf 'true' || printf 'false')"
  code="$(GuardDecision_getCode "$decision")"

  if [[ "$mode" == "shadow" && "$allowed" == "false" ]]; then
    AuditRepository_append tool check \
      "$(jq -cn --arg tool "$tool" --arg code "$code" '{tool:$tool,status:"would_deny",code:$code}')"
    GuardDecision_new true "$DecisionCode_ALLOW" "shadow: would deny with $code" ""
    return 0
  fi

  if [[ "$(AuditRepository_mode)" != "deny" || "$allowed" == "false" ]]; then
    AuditRepository_append tool check "$(GuardService_auditFields "$tool" "$allowed" "$code" "$target")"
  fi

  printf '%s' "$decision"
  return 0
}

GuardService_auditFields() { # <tool> <allowed> <code> <target>
  jq -cn --arg tool "$1" --arg status "$2" --arg code "$3" --arg target "${4:0:200}" \
    '{tool:$tool,status:$status,code:$code,target:$target}'
}
