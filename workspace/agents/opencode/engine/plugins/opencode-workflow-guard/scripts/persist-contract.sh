#!/usr/bin/env bash
# =============================================================================
# persist-contract.sh — Atomic Envelope Persistence
#
# Atomically writes a contract.json file using temp-file + rename pattern.
# Prevents partial/corrupt writes that could break the orchestration state.
#
# Usage:
#   ./scripts/persist-contract.sh --file path [--score] [--validate] [--verbose]
#
# Options:
#   --file PATH    Target file (default: $PROJECT_DIR/session/contract.json, session-derived)
#   --score N      Score value to inject before writing (optional)
#   --validate     Validate the staged file before replacing the target
#   --verbose      Verbose output
#
# Exit codes:
#   0 = Write successful (and validation passed, if --validate)
#   1 = Validation failed before the target was replaced
#   2 = Write failed (temp file error, rename failed)
#
# Lock: holds the shared exclusive directory lock for the selected contract.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/plugin-root.sh"
export _WF_SHIM_ENGINE_ROOT="$(wf_detect_engine_root)"
source "$SCRIPT_DIR/../lib/contract-lock.sh"
# N1: session state lives with the PROJECT, not the engine copy
source "${SCRIPT_DIR}/../lib/paths.sh"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/score-threshold.sh"  # canonical thresholds
PROJECT_DIR="$(resolve_project_root "${_WF_SHIM_ENGINE_ROOT}")"
CONTRACT_FILE="${PROJECT_DIR}/session/contract.json"
SCORE=""
FROM_FILE=""
RUN_VALIDATE=false
VERBOSE=false
RESTORE=false

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Atomically persist a contract envelope using temp-file + rename.

Options:
  --file PATH    Target file (default: $PROJECT_DIR/session/contract.json)
  --from-file P  Install an already-prepared contract file atomically
  --score N      Score value to inject before writing
  --validate     Validate the staged file before replacing the target
  --restore      Restore the last valid contract from <file>.prev
  --verbose      Verbose output
  --help         Show this message
EOF
    exit 0
}

# --- Parse args ------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --file) require_option_value "$0" "$1" "${2-}" || exit 2; CONTRACT_FILE="$2"; shift 2 ;;
        --from-file) require_option_value "$0" "$1" "${2-}" || exit 2; FROM_FILE="$2"; shift 2 ;;
        --score) require_option_value "$0" "$1" "${2-}" || exit 2; SCORE="$2"; shift 2 ;;
        --validate) RUN_VALIDATE=true; shift ;;
        --restore) RESTORE=true; shift ;;
        --verbose) VERBOSE=true; shift ;;
        --help|-h) usage ;;
        *) echo "ERROR: Unknown option: $1" >&2; exit 2 ;;
    esac
done

if [[ -n "$FROM_FILE" && -n "$SCORE" ]]; then
    echo "ERROR: --from-file and --score are mutually exclusive" >&2
    exit 2
fi

TEMP_FILE=""
cleanup() {
    if [[ -n "$TEMP_FILE" ]]; then
        rm -f -- "$TEMP_FILE" || true
    fi
    release_file_lock
}

# Lock the selected contract, not the default path established before parsing.
acquire_file_lock "$CONTRACT_FILE" || exit 2
trap cleanup EXIT

if [[ "$RESTORE" == true ]]; then
    PREV="${CONTRACT_FILE}.prev"
    [[ -f "$PREV" ]] || { echo "ERROR: no snapshot at $PREV" >&2; exit 1; }
    jq -e . "$PREV" >/dev/null 2>&1 || { echo "ERROR: snapshot is not valid JSON: $PREV" >&2; exit 1; }
    mv "$PREV" "$CONTRACT_FILE" || { echo "ERROR: restore rename failed" >&2; exit 2; }
    [[ "$VERBOSE" == true ]] && echo -e "${GREEN}[PASS]${NC} Restored $CONTRACT_FILE from snapshot"
    exit 0
fi

if [[ "$VERBOSE" == true ]]; then
    echo -e "${YELLOW}[INFO]${NC} Persisting: $CONTRACT_FILE"
fi

# --- Check input file exists -----------------------------------------------
if [[ -n "$FROM_FILE" && ! -f "$FROM_FILE" ]]; then
    echo "ERROR: --from-file source not found: $FROM_FILE" >&2
    exit 2
fi
if [[ -z "$FROM_FILE" && ! -f "$CONTRACT_FILE" ]]; then
    echo "ERROR: Contract file not found: $CONTRACT_FILE" >&2
    exit 2
fi

# --- Prepare a same-directory staging file --------------------------------
SOURCE_FILE="${FROM_FILE:-$CONTRACT_FILE}"
if ! TEMP_FILE=$(mktemp "${CONTRACT_FILE}.tmp.XXXXXX"); then
    echo "ERROR: Failed to create staging file beside $CONTRACT_FILE" >&2
    exit 2
fi

if [[ -n "$SCORE" ]]; then
    if [[ "$VERBOSE" == true ]]; then
        echo -e "${YELLOW}[INFO]${NC} Injecting score: $SCORE"
    fi
    resolve_score_thresholds "$SOURCE_FILE" "${PERSIST_RULES_FILE:-$(wf_rules_file)}"
    if ! python3 - "$SOURCE_FILE" "$TEMP_FILE" "$SCORE" "$EFFECTIVE_PASS_THRESHOLD" "$EFFECTIVE_ESCALATION_THRESHOLD" <<'PY'
import json
import math
import sys

source, target, raw_score = sys.argv[1:4]
pass_threshold = int(sys.argv[4])
escalation_threshold = int(sys.argv[5])
score = json.loads(raw_score)
if isinstance(score, bool) or not isinstance(score, (int, float)) or not math.isfinite(score):
    raise ValueError("score must be a finite JSON number")
with open(source) as stream:
    data = json.load(stream)
data["score"] = data.get("score") or {}
data["score"]["combined"] = score
data["score"]["verdict"] = ("PASS" if pass_threshold <= score
                                else "RETRY" if escalation_threshold <= score
                                else "BLOCKED")
with open(target, "w") as stream:
    json.dump(data, stream, indent=2)
    stream.write("\n")
PY
    then
        echo "ERROR: Score injection failed" >&2
        exit 2
    fi
elif ! cp "$SOURCE_FILE" "$TEMP_FILE"; then
    echo "ERROR: Failed to stage contract from $SOURCE_FILE" >&2
    exit 2
fi

if ! python3 - "$TEMP_FILE" <<'PY'
import json
import sys

with open(sys.argv[1]) as stream:
    json.load(stream)
PY
then
    echo "ERROR: Staged contract is invalid JSON — aborting" >&2
    exit 2
fi

if [[ "$VERBOSE" == true ]]; then
    echo -e "${YELLOW}[INFO]${NC} Temp file: $TEMP_FILE (valid JSON)"
fi

# --- Validate before committing -------------------------------------------
if [[ "$RUN_VALIDATE" == true ]]; then
    if [[ "$VERBOSE" == true ]]; then
        echo -e "${YELLOW}[INFO]${NC} Validating staged contract..."
    fi
    SCORE_OUTPUT=$("$SCRIPT_DIR/validate-contract.sh" --file "$TEMP_FILE" --score 2>/dev/null || true)
    if [[ -z "$SCORE_OUTPUT" || "$SCORE_OUTPUT" == "0" ]]; then
        echo -e "${RED}[FAIL]${NC} Staged contract validation failed; target was not changed" >&2
        exit 1
    fi
    if [[ "$VERBOSE" == true ]]; then
        echo -e "${GREEN}[PASS]${NC} Staged contract validation passed (score: $SCORE_OUTPUT)"
    fi
fi

# --- Commit by same-filesystem rename -------------------------------------
# Keep the last known-good contract so an UNKNOWN fault has a deterministic
# rollback path. Only a valid JSON snapshot is retained.
contract_lock_acquire "$(dirname "$CONTRACT_FILE")" 30 || true
if [[ -f "$CONTRACT_FILE" ]] && jq -e . "$CONTRACT_FILE" >/dev/null 2>&1; then
    cp "$CONTRACT_FILE" "${CONTRACT_FILE}.prev" 2>/dev/null || true
fi
if ! mv "$TEMP_FILE" "$CONTRACT_FILE"; then
    contract_lock_release
    echo "ERROR: Rename failed: $TEMP_FILE → $CONTRACT_FILE" >&2
    exit 2
fi
TEMP_FILE=""
contract_lock_release

if [[ "$VERBOSE" == true ]]; then
    echo -e "${GREEN}[PASS]${NC} Atomic write successful: $CONTRACT_FILE"
fi

exit 0
