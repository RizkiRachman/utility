#!/usr/bin/env bash
# guard-matcher.sh — canonical path and shell matcher for the workflow guard.
#
# Single source of truth for the matching semantics shared by the controller
# (scripts/workflow-controller.sh) and the plugin (guard.js mirrors these
# functions in TypeScript-free JavaScript; guard/hardening-corpus.sh pins parity).
#
# PURE FUNCTIONS ONLY: no writes, no network, no side effects, no globals
# mutated. Every function takes its inputs as arguments and prints results or
# returns a status. Callers own I/O and policy decisions.
#
# Matching semantics (F-03):
#   - Commands are split into segments on ; && || | honouring quotes, and every
#     segment is checked independently.
#   - Redirect targets of >, >>, >|, &> are checked against the protected
#     patterns. File-descriptor duplication (N>&M) and /dev/null are ignored.
#   - Writer commands (mv, cp, tee, rm, chmod, chown, ln, dd, truncate,
#     install, rsync, touch, shred) with any protected argument are denied.
#     Writer flags are command-scoped so readers keep working: -i for
#     sed/perl/awk, -sf for ln, of= for dd, -o/-O for curl and wget.
#   - Protected paths are matched by canonical path component after
#     realpath -m, never by substring, so .env does not match .env.example.
#     Glob patterns (contract.json*) match path components with bash globbing.
#   - Opaque forms (bash -c, sh -c, eval, inline interpreter code) keep a
#     conservative text fallback because shell parsing can never be complete:
#     slash-style patterns match at path-segment boundaries only (mysession/
#     is not session/), bare filename patterns stay substring probes.
#
# Reason codes (I-05): every denial carries a stable code from wf_reason_code.

GUARD_MATCHER_VERSION="1.0.0"

# Unconditional writer commands (writer + protected argument = deny).
GUARD_WRITERS=" mv cp tee rm chmod chown ln dd truncate install rsync touch shred "
GUARD_INTERPRETERS=" python python2 python3 node nodejs ruby perl "
# Outcome vocabulary for the file-based foundation (doc/workflow/11).
# Documentation of the vocabulary only: nothing branches on these constants
# in this revision, and no deny behavior changes.
#   ALLOWED          operation permitted by policy
#   DENIED           operation denied by policy
#   STALE_REVISION   optimistic concurrency: --expect-revision mismatch
#   ALREADY_APPLIED  idempotency: the key already has a committed journal line
#   ALREADY_AT_STATE repeated delivery of the current state
#   LOCK_TIMEOUT     the shared lock could not be acquired within its timeout
#   CONTROLLER_ERROR controller validation failed or was unavailable
#   SHADOW_DENY      would-be denial recorded in shadow mode, not enforced
WF_OUTCOME_ALLOWED="ALLOWED"
WF_OUTCOME_DENIED="DENIED"
WF_OUTCOME_STALE_REVISION="STALE_REVISION"
WF_OUTCOME_ALREADY_APPLIED="ALREADY_APPLIED"
WF_OUTCOME_ALREADY_AT_STATE="ALREADY_AT_STATE"
WF_OUTCOME_LOCK_TIMEOUT="LOCK_TIMEOUT"
WF_OUTCOME_CONTROLLER_ERROR="CONTROLLER_ERROR"
WF_OUTCOME_SHADOW_DENY="SHADOW_DENY"

# Canonical reason-code registry.
wf_reason_code() {
  case "$1" in
    shell_write)         echo "WF_SHELL_WRITE" ;;
    redirect_protected)  echo "WF_REDIRECT_PROTECTED" ;;
    protected_target)    echo "WF_PROTECTED_TARGET" ;;
    opaque_shell)        echo "WF_OPAQUE_SHELL" ;;
    mutating_state)      echo "WF_MUTATING_STATE" ;;
    unclassified_state)  echo "WF_UNCLASSIFIED_STATE" ;;
    missing_arg)         echo "WF_MISSING_ARG" ;;
    contract_unparsed)   echo "WF_CONTRACT_UNPARSEABLE" ;;
    invalid_state)       echo "WF_INVALID_STATE" ;;
    contract_missing)    echo "WF_CONTRACT_MISSING" ;;
    illegal_transition)  echo "WF_ILLEGAL_TRANSITION" ;;
    agent_denied)        echo "WF_AGENT_NOT_PERMITTED" ;;
    evidence_denied)     echo "WF_EVIDENCE_INVALID" ;;
    heartbeat_missing)   echo "WF_HEARTBEAT_MISSING" ;;
    loop_repeat)         echo "WF_LOOP_REPEAT" ;;
    loop_limit)          echo "WF_LOOP_LIMIT" ;;
    loop_unavailable)    echo "WF_LOOP_UNAVAILABLE" ;;
    maintenance_lane)    echo "WF_MAINTENANCE_DENIED" ;;
    breakglass_required) echo "WF_BREAKGLASS_REQUIRED" ;;
    policy_tamper)       echo "WF_POLICY_TAMPER" ;;
    session_bootstrap_missing) echo "WF_SESSION_BOOTSTRAP_MISSING" ;;
    session_bootstrap_mismatch) echo "WF_SESSION_BOOTSTRAP_MISMATCH" ;;
    audit_failure)       echo "WF_AUDIT_FAILURE" ;;
    repair_exhausted)    echo "WF_REPAIR_EXHAUSTED" ;;
    contract_unrecoverable) echo "WF_CONTRACT_UNRECOVERABLE" ;;
    contract_restart)    echo "WF_CONTRACT_RESTART" ;;
    restart_limit)       echo "WF_RESTART_LIMIT" ;;
    validator_unavailable) echo "WF_VALIDATOR_UNAVAILABLE" ;;
    confirmation_required) echo "WF_CONFIRMATION_REQUIRED" ;;
    policy_scoped_off)   echo "WF_POLICY_SCOPED_OFF" ;;
    hard_floor_deny)     echo "WF_HARD_FLOOR_DENY" ;;
    allow)               echo "WF_ALLOW" ;;
    *)                   echo "WF_UNKNOWN" ;;
  esac
}

# reason_code_doc CODE
# Data-only companion of wf_reason_code (WP3): prints the
# sanctioned_alternative for a reason code from the plugin reason-codes asset
# (resolved through wf_reason_codes).
# Vocabulary and documentation only - no deny path reads it. Unknown codes
# print an empty string. jq is the only dependency.
reason_code_doc() {
  local doc="${REASON_CODES_FILE:-}"
  if [[ -z "$doc" ]] && command -v wf_reason_codes >/dev/null 2>&1; then
    doc="$(wf_reason_codes 2>/dev/null || true)"
  fi
  if [[ -z "$doc" ]]; then
    local lib_dir
    lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [[ -f "$lib_dir/plugin-assets.sh" ]]; then
      # shellcheck disable=SC1091
      source "$lib_dir/plugin-assets.sh"
    elif [[ -f "$lib_dir/../api.sh" ]]; then
      # shellcheck disable=SC1091
      source "$lib_dir/../api.sh"
    fi
    if command -v wf_reason_codes >/dev/null 2>&1; then
      doc="$(wf_reason_codes 2>/dev/null || true)"
    elif command -v getPolicyReasonCodes >/dev/null 2>&1; then
      doc="$(getPolicyReasonCodes 2>/dev/null || true)"
    fi
  fi
  [[ -f "$doc" ]] || { printf ''; return 0; }
  jq -r --arg c "$1" '.[$c].sanctioned_alternative // ""' "$doc" 2>/dev/null || printf ''
}

# Trim leading and trailing whitespace (pure bash, no subprocesses).
guard_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# guard_split_segments CMD
# Split a command into segments on ; && || and |, honouring single and double
# quotes. Prints one non-empty trimmed segment per line.
guard_split_segments() {
  local cmd="$1" seg="" q="" i len c nxt
  len=${#cmd}
  for ((i = 0; i < len; i++)); do
    c="${cmd:$i:1}"
    if [[ -n "$q" ]]; then
      seg+="$c"
      [[ "$c" == "$q" ]] && q=""
      continue
    fi
    case "$c" in
      "'" | '"')
        q="$c"
        seg+="$c"
        ;;
      ';')
        seg=$(guard_trim "$seg")
        [[ -n "$seg" ]] && printf '%s\n' "$seg"
        seg=""
        ;;
      '|')
        # A pipe only separates when it is not part of the >| no-clobber
        # redirect operator (previous char is >).
        if [[ "${cmd:$((i - 1)):1}" == ">" ]]; then
          seg+="$c"
        else
          seg=$(guard_trim "$seg")
          [[ -n "$seg" ]] && printf '%s\n' "$seg"
          seg=""
        fi
        ;;
      '&')
        nxt="${cmd:$((i + 1)):1}"
        if [[ "$nxt" == "&" ]]; then
          seg=$(guard_trim "$seg")
          [[ -n "$seg" ]] && printf '%s\n' "$seg"
          seg=""
          ((i += 1))
        else
          seg+="$c"
        fi
        ;;
      *)
        seg+="$c"
        ;;
    esac
  done
  seg=$(guard_trim "$seg")
  [[ -n "$seg" ]] && printf '%s\n' "$seg"
  return 0
}

# guard_redirect_targets SEGMENT
# Print the target word of every redirect operator (>, >>, >|, &>) in the
# segment, one per line. Skips file-descriptor duplication (N>&M, >&N) and
# /dev/null targets. Quoted spans never contain redirects.
guard_redirect_targets() {
  local seg="$1" q="" i len c nxt op target
  len=${#seg}
  for ((i = 0; i < len; i++)); do
    c="${seg:$i:1}"
    if [[ -n "$q" ]]; then
      [[ "$c" == "$q" ]] && q=""
      continue
    fi
    case "$c" in
      "'" | '"')
        q="$c"
        ;;
      '>')
        op=">"
        nxt="${seg:$((i + 1)):1}"
        if [[ "$nxt" == ">" || "$nxt" == "|" ]]; then
          op=">$nxt"
          ((i += 1))
        elif [[ "$nxt" == "&" ]]; then
          # N>&M duplication: skip. >&2 and 2>&1 are never writes.
          if [[ "${seg:$((i + 2)):1}" =~ [0-9-] ]]; then
            ((i += 2))
            continue
          fi
          ((i += 1))
        fi
        # Collect the target word: skip spaces, honour one quoting level.
        target=""
        ((i += 1))
        while ((i < len)); do
          c="${seg:$i:1}"
          if [[ -z "$target" && "$c" == [[:space:]] ]]; then
            ((i += 1))
            continue
          fi
          if [[ -z "$q" && ("$c" == "'" || "$c" == '"') ]]; then
            q="$c"
            ((i += 1))
            continue
          fi
          if [[ -n "$q" ]]; then
            [[ "$c" == "$q" ]] && q=""
            ((i += 1))
            continue
          fi
          [[ "$c" == [[:space:]] ]] && break
          target+="$c"
          ((i += 1))
        done
        ((i -= 1))
        [[ -n "$target" ]] && printf '%s\n' "$target"
        ;;
      '&')
        # &>file and &>>file
        nxt="${seg:$((i + 1)):1}"
        if [[ "$nxt" == ">" ]]; then
          op="&>"
          ((i += 1))
          target=""
          ((i += 1))
          while ((i < len)); do
            c="${seg:$i:1}"
            if [[ -z "$target" && "$c" == [[:space:]] ]]; then
              ((i += 1))
              continue
            fi
            if [[ -z "$q" && ("$c" == "'" || "$c" == '"') ]]; then
              q="$c"
              ((i += 1))
              continue
            fi
            if [[ -n "$q" ]]; then
              [[ "$c" == "$q" ]] && q=""
              ((i += 1))
              continue
            fi
            [[ "$c" == [[:space:]] ]] && break
            target+="$c"
            ((i += 1))
          done
          ((i -= 1))
          [[ -n "$target" ]] && printf '%s\n' "$target"
        else
          q=""
        fi
        ;;
    esac
  done
  return 0
}

# guard_is_opaque CMD
# True for shell indirection the parser cannot see through. These keep the
# conservative substring fallback against the protected patterns.
guard_is_opaque() {
  local cmd="$1"
  [[ "$cmd" =~ (^|[[:space:]])(bash|sh|zsh|ksh|dash)[[:space:]]+-c([[:space:]]|$) ]] && return 0
  [[ "$cmd" =~ (^|[[:space:]])eval([[:space:]]|$) ]] && return 0
  [[ "$cmd" =~ (^|[[:space:]])(python|python3|perl|ruby)[[:space:]]+(-c|--eval)([[:space:]]|$) ]] && return 0
  [[ "$cmd" =~ (^|[[:space:]])node[[:space:]]+(-e|--eval)([[:space:]]|$) ]] && return 0
  return 1
}

# guard_slash_pattern_at_boundary TEXT PATTERN
# True when PATTERN (a slash-style entry such as session/ or docs/adr/)
# occurs in TEXT at a path-segment boundary: at the start of the text, or
# preceded by a character that cannot continue a path component ('/', space,
# quote, redirect or separator characters). A match preceded by a path
# character ([A-Za-z0-9._-]) is a sibling name - mysession/ is not session/
# - and does not match. Pure text probe for the opaque fallback: an opaque
# command cannot be parsed into arguments, but segment boundaries are still
# knowable. Bare filename patterns keep the conservative substring probe.
guard_slash_pattern_at_boundary() {
  local text="$1" pat="$2"
  [[ -n "$text" && -n "$pat" ]] || return 1
  local off=0 tail prev
  while (( off <= ${#text} )); do
    tail="${text:off}"
    case "$tail" in
      "$pat"*)
        if (( off == 0 )); then return 0; fi
        prev="${text:off-1:1}"
        case "$prev" in
          [A-Za-z0-9._-]) ;;   # mid-component: mysession/ is not session/
          *) return 0 ;;       # boundary: /, space, quote, =, separator
        esac
        ;;
    esac
    off=$((off + 1))
  done
  return 1
}

# guard_writer_cmd SEGMENT
# True when the segment carries a writer command, or a command-scoped
# mutating flag (-i for sed/perl/awk, -sf for ln, of= for dd, -o/-O for
# curl/wget). Reader invocations of the same tools stay unflagged.
guard_writer_cmd() {
  local seg="$1" first
  read -r first _ <<< "$(guard_trim "$seg")"
  first="${first##*/}"
  [[ -z "$first" ]] && return 1
  [[ "$GUARD_WRITERS" == *" $first "* ]] && return 0
  case "$first" in
    sed | perl | awk)
      [[ "$seg" =~ (^|[[:space:]])(-i([.][^[:space:]]*)?|-inplace)([[:space:]]|$) ]] && return 0
      ;;
    ln)
      [[ "$seg" =~ (^|[[:space:]])-sf([[:space:]]|$) ]] && return 0
      ;;
    dd)
      [[ "$seg" == *"of="* ]] && return 0
      ;;
    ast-grep)
      [[ "$seg" =~ (^|[[:space:]])(-U|--update-all)([[:space:]]|$) ]] && return 0
      ;;
    curl)
      [[ "$seg" =~ (^|[[:space:]])(-o|-O|--output)([[:space:]]|=|$) ]] && return 0
      ;;
    wget)
      [[ "$seg" =~ (^|[[:space:]])(-o|-O)([[:space:]]|=|$) ]] && return 0
      ;;
  esac
  return 1
}

# guard_is_protected_path PATH PATTERNS...
# Canonical component matching against the protected patterns:
#   - trailing-slash patterns match a contiguous sequence of path components
#     (session/, rules/, docs/adr/, plugins/opencode-workflow-guard/)
#   - glob patterns (contract.json*) match any path component via bash glob
#   - bare patterns match a component exactly (.env never matches .env.example)
# Unresolvable paths fail closed (treated as protected).
guard_is_protected_path() {
  local path="$1"
  shift
  local -a patterns=("$@")
  local resolved comp p
  [[ -n "$path" ]] || return 0
  if command -v realpath >/dev/null 2>&1; then
    resolved=$(realpath -m -- "$path" 2>/dev/null || true)
  fi
  if [[ -z "$resolved" ]]; then
    resolved=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$path" 2>/dev/null || true)
  fi
  [[ -n "$resolved" ]] || return 0
  local -a comps=()
  IFS='/' read -r -a comps <<< "$resolved"

  # Negations are decisive and evaluated before positive patterns.
  for p in "${patterns[@]}"; do
    [[ "$p" == !* ]] || continue
    p="${p#!}"
    if [[ "$p" == */ ]]; then
      local -a pc=()
      IFS='/' read -r -a pc <<< "${p%/}"
      local n=${#pc[@]} i j ok
      (( n > 0 )) || continue
      for ((i = 0; i <= ${#comps[@]} - n; i++)); do
        ok=1
        for ((j = 0; j < n; j++)); do
          [[ "${comps[$((i + j))]}" == "${pc[$j]}" ]] || { ok=0; break; }
        done
        [[ "$ok" == 1 ]] && return 1
      done
    elif [[ "$p" == *[\*\?]* ]]; then
      for comp in "${comps[@]}"; do
        [[ "$comp" == $p ]] && return 1
      done
    else
      for comp in "${comps[@]}"; do
        [[ "$comp" == "$p" ]] && return 1
      done
    fi
  done

  for p in "${patterns[@]}"; do
    [[ -n "$p" && "$p" != !* ]] || continue
    if [[ "$p" == */ ]]; then
      local -a pc=()
      IFS='/' read -r -a pc <<< "${p%/}"
      local n=${#pc[@]} i j ok
      (( n > 0 )) || continue
      for ((i = 0; i <= ${#comps[@]} - n; i++)); do
        ok=1
        for ((j = 0; j < n; j++)); do
          [[ "${comps[$((i + j))]}" == "${pc[$j]}" ]] || { ok=0; break; }
        done
        if [[ "$ok" == 1 ]]; then return 0; fi
      done
    elif [[ "$p" == *[\*\?]* ]]; then
      for comp in "${comps[@]}"; do
        # shellcheck disable=SC2053
        if [[ "$comp" == $p ]]; then return 0; fi
      done
    else
      for comp in "${comps[@]}"; do
        if [[ "$comp" == "$p" ]]; then return 0; fi
      done
    fi
  done
  return 1
}

# --- Scoped structural override registry (feature: WORKFLOW_CONFIRM_FEATURE) --
# Exactly three structural policy classes may be scoped off by a host-minted
# confirmation token. Unknown names fail closed. Patterns use the same
# component semantics as guard_is_protected_path (trailing slash = contiguous
# component sequence), so a grant cannot bleed onto a sibling path.
wf_scoped_policy_name_ok() {
  case "$1" in
    structural_rules_dir | structural_docs_adr | structural_memos) return 0 ;;
    *) return 1 ;;
  esac
}

wf_scoped_policy_pattern() {
  case "$1" in
    structural_rules_dir) printf '%s\n' 'rules/' ;;
    structural_docs_adr)  printf '%s\n' 'docs/adr/' ;;
    structural_memos)     printf '%s\n' 'memos/' ;;
    *) return 1 ;;
  esac
}

# Hard floor (D-12): never overridable. A token whose target lands on any of
# these components is abuse and is denied with WF_HARD_FLOOR_DENY. This list is
# a superset of the structural registry: the floor always beats the override.
WF_HARD_FLOOR_PATTERNS=(
  'contract.json*' '.env' '.env*' 'opencode.json'
  '.session/' 'session/' 'sandbox/session/'
  'workflow-audit.jsonl' 'tool-audit.jsonl' 'scores.jsonl'
  'loop-state.json' 'user-confirmations.jsonl'
  'workflow-controller.sh' 'transition.sh' 'unblock-session.sh' 'record-evidence.sh' 'loop-guard.sh'
  'checkpoint.sh' 'knowledge-gate.sh' 'learning-record.sh'
  'state-guard.sh' 'contract-enforcer.sh' 'check-plugin-registration.sh'
  'auto-score.sh' 'judge-coverage.sh' 'guard-matcher.sh'
  'user-confirm.sh' 'contract.mirror.json' 'envelope-repair.jsonl'
  'plugins/opencode-workflow-guard/'
)

wf_hard_floor_match() {
  guard_is_protected_path "$1" "${WF_HARD_FLOOR_PATTERNS[@]}"
}

# Token shape: WFC1_<session>_<token_id:16hex>_<nonce:64hex>. Fixed-width
# suffixes make the session component unambiguous even when it contains '_'.
# Sets WF_C_SESSION, WF_C_TOKEN_ID, WF_C_NONCE on success.
wf_confirm_parse_token() {
  local tok="$1"
  [[ "$tok" =~ ^WFC1_(.+)_([0-9a-f]{16})_([0-9a-f]{64})$ ]] || return 1
  WF_C_SESSION="${BASH_REMATCH[1]}"
  WF_C_TOKEN_ID="${BASH_REMATCH[2]}"
  WF_C_NONCE="${BASH_REMATCH[3]}"
  [[ "$WF_C_SESSION" =~ ^[A-Za-z0-9_-]+$ && ${#WF_C_SESSION} -le 128 ]]
}

# guard_shell_verdict CMD PATTERNS...
# Full shell verdict: prints the reason code for a denial, or WF_ALLOW, and
# returns 0 when the command must be denied, 1 when it is allowed.
# This is the single decision point shared by the controller and mirrored by
# guard.js (hardening-corpus pins identical verdicts on a parity corpus).
guard_shell_verdict() {
  local cmd="$1"
  shift
  local -a patterns=("$@")
  [[ -n "$cmd" ]] || { echo "WF_MISSING_ARG"; return 0; }
  if guard_is_opaque "$cmd"; then
    local p base
    for p in "${patterns[@]}"; do
      # Glob metacharacters are stripped for the text probe: the opaque
      # fallback cannot glob, and "contract.json*" must still match text.
      base="${p//\*/}"
      base="${base//\?/}"
      [[ -n "$base" ]] || continue
      # Slash-style patterns match at path-segment boundaries only, so
      # mysession/notes.md no longer trips the session/ entry while
      # sandbox/session/x still does. Bare filename patterns keep the
      # conservative substring probe: an opaque command cannot be parsed
      # into arguments (hardening-corpus pins open-contract.json-write as denied).
      if [[ "$base" == */* ]]; then
        guard_slash_pattern_at_boundary "$cmd" "$base" && { echo "WF_OPAQUE_SHELL"; return 0; }
      elif [[ "$cmd" == *"$base"* ]]; then
        echo "WF_OPAQUE_SHELL"
        return 0
      fi
    done
    echo "WF_ALLOW"
    return 1
  fi
  local seg tgt tok stripped
  while IFS= read -r seg; do
    [[ -n "$seg" ]] || continue
    while IFS= read -r tgt; do
      [[ -n "$tgt" ]] || continue
      [[ "$tgt" == "/dev/null" || "$tgt" == */dev/null ]] && continue
      if guard_is_protected_path "$tgt" "${patterns[@]}"; then
        echo "WF_REDIRECT_PROTECTED"
        return 0
      fi
    done < <(guard_redirect_targets "$seg")
    if guard_writer_cmd "$seg"; then
      local -a toks=()
      read -r -a toks <<< "$seg"
      local k
      for ((k = 1; k < ${#toks[@]}; k++)); do
        tok="${toks[$k]}"
        stripped="$tok"
        case "$stripped" in
          of=*) stripped="${stripped#of=}" ;;
          -o=*) stripped="${stripped#-o=}" ;;
          --output=*) stripped="${stripped#--output=}" ;;
        esac
        [[ "$stripped" == -* || "$stripped" == *=* ]] && continue
        # Strip one level of surrounding quotes from the candidate path.
        if [[ "$stripped" == \"*\" || "$stripped" == \'*\' ]]; then
          stripped="${stripped:1:${#stripped}-2}"
        fi
        [[ -n "$stripped" ]] || continue
        if guard_is_protected_path "$stripped" "${patterns[@]}"; then
          echo "WF_SHELL_WRITE"
          return 0
        fi
      done
    fi
  done < <(guard_split_segments "$cmd")
  echo "WF_ALLOW"
  return 1
}

# guard_is_sanctioned_lane SCRIPT_PATH LANE...
# True when the invoking script's basename is in the sanctioned lane list.
# When a runtime policy manifest exists (GUARD_POLICY_MANIFEST), the script's
# computed sha256 must also match the manifest entry; a mismatch denies.
guard_is_sanctioned_lane() {
  local script_path="$1"
  shift
  local -a lanes=("$@")
  local base want manifest recorded actual
  base=$(basename "$script_path")
  local found=0
  for want in "${lanes[@]}"; do
    [[ "$base" == "$want" ]] && { found=1; break; }
  done
  [[ "$found" == 1 ]] || return 1
  manifest="${GUARD_POLICY_MANIFEST:-}"
  [[ -n "$manifest" && -f "$manifest" ]] || return 0
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum "$script_path" 2>/dev/null | cut -d' ' -f1)
  else
    actual=$(shasum -a 256 "$script_path" 2>/dev/null | cut -d' ' -f1)
  fi
  [[ -n "$actual" ]] || return 1
  recorded=$(jq -r --arg f "$base" '.scripts[$f] // empty' "$manifest" 2>/dev/null) || return 1
  [[ -n "$recorded" && "$recorded" == "$actual" ]]
}
