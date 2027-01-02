#!/usr/bin/env bash
# installer-trust.sh - regression gate: NO digest enforcement remains in the
# installer. A user decision removed sha256 pin verification from the
# installer entirely: the installer is trust-on-first-use, populate runs with
# no pin checks, and the Docker build never consults a pin manifest.
#
# This gate fails if any installer-scope file regains the pin machinery (the
# pin-check helpers, pin-manifest references, the pin CLI modes, or the pins
# compose service), if the deleted pin files (pre-install manifest and the
# pin protocol doc) come back, or if versions.lock regains the digests-* /
# apt-pinned bookkeeping. The CI workflows (.github/workflows/validate.yml
# and .github/workflows/deploy-digest.yml) are scanned too: they must not
# reference the removed installer gate. It also asserts the installer still
# populates the store: fetchers, the apt closure, and the versions.lock
# write survive.
#
# The asserted patterns below are split across shell string concatenations
# so this gate file itself stays free of the very tokens it asserts against
# (a repo-wide grep for the tokens must only ever hit unrelated skill data).
#
# mktemp fixtures, pass/fail counters, final rc - same harness style as the
# other T* tasks. No network, no docker.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R="$SCRIPT_DIR/../../../../../../.."
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected $3, got $2"; }; }
absent() { [[ ! -e "$1" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $2: $1 exists"; }; }
present() { [[ -e "$1" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $2: $1 missing"; }; }
ungreet() { grep -qiF "$2" "$1" && { fail=$((fail+1)); echo "FAIL $3: pattern '$2' found in $1"; } || pass=$((pass+1)); }
greet() { grep -qF "$2" "$1" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $3: pattern '$2' missing from $1"; }; }

# --- asserted patterns (concatenated; see header) ----------------------------
T_PINCHECK='digest''_check'          # per-artifact fetch-time pin check
T_VERIFYALL='verify''_all_digests'   # end-of-run / verify-mode gate
T_QMOVE='quaranti''ne'               # failed-pin artifact move
T_MANIFEST='digests''.sha256'        # the pin manifest file
T_UPDATE='update-''digests'          # re-pin CLI mode
T_VERIFY='verify-''digests'          # offline gate CLI mode
T_PINSVC='opencode-preinstall''-pins'  # compose re-pin service
T_GATE='Offline store digest ''gate'  # removed validate.yml CI step
TOKENS=("$T_PINCHECK" "$T_VERIFYALL" "$T_QMOVE" "$T_MANIFEST" \
        "$T_UPDATE" "$T_VERIFY" "$T_PINSVC")

# --- installer-scope files that must carry zero pin machinery ----------------
FILES=(
  "$R/workspace/agents/opencode/populate-preinstall.sh"
  "$R/workspace/agents/opencode/Dockerfile"
  "$R/docker-compose.example.yaml"
  "$R/workspace/agents/opencode/apt-install.sh"
  "$R/workspace/agents/opencode/apt-closure.sh"
  "$R/workspace/agents/opencode/pre-install/versions.lock"
  "$R/README.md"
  "$R/workspace/agents/opencode/README.md"
  "$R/workspace/pre-installer/README.md"
  "$R/workspace/agents/opencode/engine/config/cbmcp-usage.md"
)

for f in "${FILES[@]}"; do
  present "$f" "installer file exists: $f"
  for t in "${TOKENS[@]}"; do
    ungreet "$f" "$t" "no pin machinery ($(basename "$f"))"
  done
done

# --- CI workflows must not reference the removed installer gate --------------
WF_TOKENS=("$T_MANIFEST" "$T_UPDATE" "$T_VERIFY" "$T_GATE" "$T_PINSVC")
WORKFLOWS=(
  "$R/.github/workflows/validate.yml"
  "$R/.github/workflows/deploy-digest.yml"
)

for f in "${WORKFLOWS[@]}"; do
  present "$f" "workflow file exists: $f"
  for t in "${WF_TOKENS[@]}"; do
    ungreet "$f" "$t" "no stale gate refs ($(basename "$f"))"
  done
done

# --- the two deleted pin files stay deleted ----------------------------------
absent "$R/workspace/agents/opencode/pre-install/digests"".sha256" "pin manifest stays deleted"
absent "$R/workspace/agents/opencode/docs/digest-review-protocol.md" "pin protocol doc stays deleted"

# --- versions.lock must not regain pin bookkeeping ---------------------------
LOCK="$R/workspace/agents/opencode/pre-install/versions.lock"
for t in 'digests-file' 'digests-pins' 'digests-enforced' 'apt-pinned'; do
  ungreet "$LOCK" "$t" "versions.lock free of $t"
done

# --- installer behavior survived the removal ---------------------------------
P="$R/workspace/agents/opencode/populate-preinstall.sh"
bash -n "$P" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL populate syntax: bash -n"; }
bash -n "$R/workspace/agents/opencode/apt-install.sh" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL apt-install syntax: bash -n"; }
bash -n "$R/workspace/agents/opencode/apt-closure.sh" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL apt-closure syntax: bash -n"; }
greet "$P" 'fetch_if_missing' "populate keeps fetch_if_missing guard"
greet "$P" '. "$SCRIPT_DIR/apt-closure.sh"' "populate keeps apt closure resolution"
greet "$P" '} > "$LOCK_FILE"' "populate still writes versions.lock"
greet "$P" 'mkdir -p "$STORE_DIR/npm"' "populate still creates the store tiers"

# --- compose keeps the two services that matter ------------------------------
C="$R/docker-compose.example.yaml"
greet "$C" 'opencode-preinstall:' "compose keeps opencode-preinstall service"
greet "$C" '  opencode:' "compose keeps opencode service"

echo "installer-trust: no-digest-installer: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
