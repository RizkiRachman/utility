#!/bin/sh
grep -q "$(printf '\r')" "$0" 2>/dev/null && { tr -d '\r' < "$0" > "${0%/*}/.$(basename "$0").$$.lf" && exec sh "${0%/*}/.$(basename "$0").$$.lf" "$@"; } # CRLF self-heal: re-exec an LF copy of this script from its own dir when Windows line endings are detected
# Populate the offline package store (workspace-root pre-installer/) used by
# the Docker build.
#
# The store lives at <workspace-root>/pre-installer/ (env PREINSTALL_STORE
# overrides) and is fully gitignored: its contents live only on the local
# disk / inside the workspace volume and are NEVER committed or pushed. The
# store is portable - copy the workspace to another machine and the store
# comes with it. Only the version lock (agents/opencode/pre-install/
# versions.lock) is git-tracked.
#
# Idempotent and VERSION-AWARE: an artifact is skipped only when the SAME
# version is already in the store; a different version is fetched and the old
# copies of that package are pruned (the Dockerfile tiers are single-match
# globs, so two versions on disk break them). Pruning runs on the SKIP path
# too, so a store that predates pruning self-heals instead of lingering
# forever. The opencode platform tarballs are additionally pruned by ARCH:
# mixed-platform stores (arm64 files on an x64 host) cause npm EBADPLATFORM at
# build time. Dependency closures are never pruned - add-only, see the
# version-aware guard header.
# Root is required only for the apt section. Sections: npm pip bin apt git dist.
#
# Cert refresh: the detector runs on EVERY run before CA trust, so rotated
# corporate MITM roots are re-derived from the live wire. certs/ (workspace
# root, single source) keeps manual certs and replaces only
# zscaler-autodetected-*.crt; certs/sync-certs.sh mirrors the set into the
# submodule cert dirs after every run.
#
# Version policy: latest at populate time - the STORE is the lockfile. The
# Dockerfile store-first tiers are glob-based (...-*.tgz / *-*.whl), so the
# store always governs offline installs; only the network fallbacks care about
# numbers, and those are now "latest" when the Dockerfile ARG is empty.
# The exact versions used by this run are written to
# agents/opencode/pre-install/versions.lock (git-tracked).
# Env overrides (OPENCODE_VERSION=... sh populate-preinstall.sh) win and are
# the reproducibility escape hatch.
set -eu

# Versions - env-overridable. Empty here means "resolve latest below, after
# the CA-trust block" (resolution needs network + trusted corporate CAs).
OPENCODE_VERSION="${OPENCODE_VERSION:-}"
# @opencode/cli-linux-<arch> platform suffix. npm platform names are x64 /
# arm64; the preinstall container always runs on the host's NATIVE arch, so the
# running machine's uname -m is the correct default (a hardcoded arm64 default
# installed arm64 tarballs on x64 Docker hosts -> npm EBADPLATFORM at build).
OPENCODE_ARCH="${OPENCODE_ARCH:-}"
OPENCODE_PLATFORM_VERSION="${OPENCODE_PLATFORM_VERSION:-}"
CONTEXT7_VERSION="${CONTEXT7_VERSION:-}"
LEAN_CTX_VERSION="${LEAN_CTX_VERSION:-}"
MCP_VERSION="${MCP_VERSION:-}"
MCP_SERVER_FETCH_VERSION="${MCP_SERVER_FETCH_VERSION:-}"
AST_GREP_VERSION="${AST_GREP_VERSION:-}"
# codebase-memory-mcp native binary (stdio MCP, SQLite code graph). Empty
# here = resolve latest below. The store file name carries no version (like
# lean-ctx/ast-grep); this number labels versions.lock and pins the
# Dockerfile network fallback.
CODEBASE_MEMORY_MCP_VERSION="${CODEBASE_MEMORY_MCP_VERSION:-}"
# @firecrawl/opencode runtime dependency + CLI companion (offline store pins)
ZOD_VERSION="${ZOD_VERSION:-}"
FIRECRAWL_CLI_VERSION="${FIRECRAWL_CLI_VERSION:-}"
# Docker CLI static client (bin/docker). Empty here = resolve latest below.
DOCKER_CLI_VERSION="${DOCKER_CLI_VERSION:-}"

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
# Store: workspace-root pre-installer/ - the single source shared across all
# submodules. PREINSTALL_STORE overrides for non-standard checkouts.
STORE_DIR="${PREINSTALL_STORE:-$REPO_ROOT/pre-installer}"
# The version lock stays inside the agents/opencode submodule (git-tracked).
LOCK_FILE="$SCRIPT_DIR/pre-install/versions.lock"
mkdir -p "$(dirname "$LOCK_FILE")"
# --- digest pinning modes (S3/P2-9) ----------------------------------------
# populate (default): fetch artifacts; at the END of the run re-verify EVERY
#   recorded digest (pinned artifacts are hashed again even when a fetch
#   guard skipped them - this closes the skip path) and warn on store files
#   with no pin.
# --verify-digests: OFFLINE gate - no network, no resolvers. Exits 1 on any
#   digest mismatch (file quarantined), missing pinned file, OR store file
#   with no manifest entry (reverse sweep).
# --update-digests: maintainer path - REGENERATES digests.sha256 from the
#   current store (sorted, deduped) after all fetchers run. NOT an append:
#   a dependency bump must not leave the old pin behind and FATAL the gate
#   forever. One-time re-pin cost per bump - noted in README.
# Digests file: pre-install/digests.sha256 ("<sha256>  <store-relative-path>").
# Policy: recorded digests are ENFORCED (mismatch aborts the run and
#   quarantines the file); unrecorded artifacts warn in populate mode and
#   FAIL the gate in verify mode.
#
# TOFU window (disclosed, not hidden): the FIRST fetch of an artifact cannot
# be digest-verified - there is no prior pin to check against (Trust On First
# Use). Once --update-digests records pins, every later populate run and
# every --verify-digests gate re-hashes the pinned files, so post-first-fetch
# tampering is detected. First-fetch substitution is NOT; the pins themselves
# come from a maintainer run on a trusted connection.
DIGESTS_FILE="$SCRIPT_DIR/pre-install/digests.sha256"
POPULATE_MODE=populate
case "${1:-}" in
  --verify-digests) POPULATE_MODE=verify ;;
  --update-digests) POPULATE_MODE=update-digests ;;
  esac
# One sha256 line per store artifact FILE. Git-mirror clones are directory
# tree state - out of scope for line digests; noted in the lock file instead.

# Count REAL pins: non-comment, non-blank lines. A comment-only manifest (as
# shipped) has ZERO pins - a non-empty file is not enforcement.
digest_pin_count() {
  [ -f "$DIGESTS_FILE" ] || { echo 0; return 0; }
  _c=0
  _c=$(grep -cvE '^[[:space:]]*(#|$)' "$DIGESTS_FILE" 2>/dev/null) || _c=0
  echo "${_c:-0}"
}

# Store artifact FILES (same glob set as the update sweep; git-mirror clone
# dirs are directory state, out of scope for line digests).
store_artifact_count() {
  _n=0
  for _f in "$STORE_DIR"/npm/*.tgz "$STORE_DIR"/pip/*.whl "$STORE_DIR"/bin/* \
            "$STORE_DIR"/apt/*.deb "$STORE_DIR"/dist/*; do
    if [ -f "$_f" ]; then _n=$((_n + 1)); fi
  done
  echo "$_n"
}

# Move a store artifact that failed its pin OUT of the store so no consumer
# (Dockerfile globs, runtime) can use it; print the path for the operator.
quarantine() { # quarantine <store-relative-path>
  mkdir -p "$STORE_DIR/.quarantine" 2>/dev/null || true
  _name=$(printf '%s' "$1" | tr '/' '_')
  if mv "$STORE_DIR/$1" "$STORE_DIR/.quarantine/$_name" 2>/dev/null; then
    echo "QUARANTINED: $STORE_DIR/.quarantine/$_name (was $1)" >&2
  else
    echo "WARN: could not quarantine $STORE_DIR/$1 - remove it manually" >&2
  fi
}

digest_check() { # digest_check <absolute-marker-path>
  [ -f "$1" ] || return 0
  rel=${1#"$STORE_DIR/"}
  [ "$rel" != "$1" ] || return 0
  recorded=$(awk -v r="$rel" "\$2==r {print \$1; exit}" "$DIGESTS_FILE" 2>/dev/null)
  actual=$(sha256sum "$1" | cut -d" " -f1)
  if [ -n "$recorded" ]; then
    if [ "$recorded" != "$actual" ]; then
      echo "FATAL: digest mismatch for $rel (recorded $recorded, actual $actual)" >&2
      quarantine "$rel"
      exit 1
    fi
  elif [ "$POPULATE_MODE" = update-digests ]; then
    : # entries come from the end-of-run full regenerate (sorted, deduped)
  else
    echo "WARN: no digest recorded for $rel - run with --update-digests to record" >&2
  fi
}

# Entry parser: `read -r sum rel` splits on any whitespace run, so both the
# sha256sum-style two-space form and a single-space form parse correctly
# (a fixed two-space strip silently breaks on single-space lines).
verify_all_digests() {
  pins=$(digest_pin_count)
  store_count=$(store_artifact_count)
  if [ "$pins" -eq 0 ]; then
    if [ "$store_count" -gt 0 ]; then
      if [ "$POPULATE_MODE" = verify ]; then
        echo "FATAL: $DIGESTS_FILE pins NOTHING (0 non-comment entries) but the store holds $store_count artifact(s) - nothing is enforced; run --update-digests once with network access" >&2
        exit 1
      fi
      echo "WARN: TOFU - $store_count store artifact(s) with 0 pins: nothing is enforced yet; run --update-digests to record pins" >&2
      return 0
    fi
    echo "WARN: nothing pinned (TOFU): empty store and empty pin set - first-fetch integrity is unverified until --update-digests records pins" >&2
    return 0
  fi
  fail=0
  while read -r sum rel || [ -n "$sum" ]; do
    case "$sum" in ""|\#*) continue ;; esac
    case "$sum" in
      [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) : ;;
      *) echo "FATAL: malformed pin line (expected \"<sha256> <path>\"): $sum" >&2; fail=1; continue ;;
    esac
    if [ ! -f "$STORE_DIR/$rel" ]; then
      echo "FATAL: pinned artifact missing from store: $rel" >&2
      fail=1
      continue
    fi
    actual=$(sha256sum "$STORE_DIR/$rel" | cut -d" " -f1)
    if [ "$sum" != "$actual" ]; then
      echo "FATAL: digest mismatch for $rel (recorded $sum, actual $actual)" >&2
      quarantine "$rel"
      fail=1
    fi
  done < "$DIGESTS_FILE"
  # Sweep every store file against the manifest: verify mode FAILS on files
  # with no pin (an unpinned file could otherwise ride into the build outside
  # the gate); populate/update end-of-run only warns.
  for f in "$STORE_DIR"/npm/*.tgz "$STORE_DIR"/pip/*.whl "$STORE_DIR"/bin/* \
           "$STORE_DIR"/apt/*.deb "$STORE_DIR"/dist/*; do
    [ -f "$f" ] || continue
    rel=${f#"$STORE_DIR/"}
    # Exact match (N1): the manifest's path column must equal the store file
    # name byte-for-byte. A regex here would interpolate the file name into
    # an ERE - `+`/`[`/`(`/`*` in names false-FAIL validly pinned artifacts
    # and an unescaped `.` is a wildcard bypass. Same approach as
    # digest_check above: awk with an exact string comparison.
    if awk -v r="$rel" '$2==r {found=1; exit} END {exit !found}' "$DIGESTS_FILE" 2>/dev/null; then
      continue
    fi
    if [ "$POPULATE_MODE" = verify ]; then
      echo "FATAL: store artifact with no digest pin: $rel" >&2
      fail=1
    else
      echo "WARN: no digest recorded for $rel - run with --update-digests to record" >&2
    fi
  done
  if [ "$fail" -ne 0 ]; then
    echo "REMEDY: pins in pre-install/digests.sha256 are host-architecture-specific and enforced fail-closed - regenerate them on the build host (after a bump or arch change) with: docker compose -f docker-compose.example.yaml --profile tools run --rm opencode-preinstall-pins  (runs populate-preinstall.sh --update-digests then --verify-digests)" >&2
    exit 1
  fi
  echo "==> digest verification OK ($pins pin(s) re-verified)"
}
if [ "$POPULATE_MODE" = verify ]; then
  verify_all_digests
  exit 0
fi
mkdir -p "$STORE_DIR/npm" "$STORE_DIR/pip" "$STORE_DIR/bin" "$STORE_DIR/apt" \
  "$STORE_DIR/git" "$STORE_DIR/dist"

# Trust extra root CAs from the workspace-root certs/ folder - the single
# cert source shared across submodules (corporate MITM proxies like Zscaler).
# Needs root; warn-only so non-root runs still proceed.
#
# Rotation-ready: refresh auto-detected MITM certs from the live wire on every
# run (corporate roots rotate). The detector lives in certs/ and seeds the
# parent folder; certs/sync-certs.sh then mirrors the set into the submodule
# cert dirs. Manual certs in certs/ are never touched.
# Best-effort: a failed probe must not abort the store population.
# The trust block below only installs what is in certs/ - it runs after the
# detector so a freshly refreshed set is what gets trusted.
#
# The cert GATE is enforcing (N3): sync-certs.sh can exit nonzero for benign
# reasons (the seeding detector hitting an environment error), so the sync
# itself stays best-effort - but the allowlist CHECK is re-run directly and
# fails the run when a non-allowlisted cert is present: Dockerfile
# `COPY certs/` must not be able to trust a smuggled CA. Set
# CERTS_GATE_REQUIRED=0 to opt out (not recommended).
# CRLF heal: a Windows checkout or editor can save the certs scripts or the
# allowlist with \r line endings, which dash dies on ("set: Illegal option
# -"). Normalize in place before anything below runs, so the detector, the
# sync and the gate all see LF (temp file + mv - no sed -i, which BSD/macOS
# lacks; tr, not sed 's/\r$//', which BSD/macOS cannot parse).
for _f in "$REPO_ROOT"/certs/*.sh "$REPO_ROOT"/certs/certs-allowlist.txt; do
  [ -f "$_f" ] || continue
  if grep -q "$(printf '\r')" "$_f" 2>/dev/null; then
    tr -d '\r' < "$_f" > "$_f.$$.lf" && mv "$_f.$$.lf" "$_f" && echo "==> normalized CRLF: $_f"
  fi
done
echo "==> probing network for TLS interception (cert refresh)"
sh "$REPO_ROOT/certs/detect-zscaler.sh" "$REPO_ROOT/certs" || true
if ! sh "$REPO_ROOT/certs/sync-certs.sh"; then
  if ! sh "$REPO_ROOT/certs/check-certs.sh"; then
    if [ "${CERTS_GATE_REQUIRED:-1}" = "1" ]; then
      echo "FATAL: certs allowlist check failed - a non-allowlisted cert is present; refusing to populate the store (set CERTS_GATE_REQUIRED=0 to override)" >&2
      exit 1
    fi
    echo "WARN: CERTS_GATE_REQUIRED=0 - continuing despite a non-allowlisted cert" >&2
  else
    echo "WARN: cert sync failed for a benign reason (e.g. the detector hit an environment error); the allowlist check passed" >&2
  fi
fi

ca_trusted=0
for crt in "$REPO_ROOT/certs"/*.crt; do
  if [ -e "$crt" ]; then
    if cp "$crt" /usr/local/share/ca-certificates/; then
      ca_trusted=1
    else
      echo "WARN: could not install CA $crt (need root) - proxied TLS hosts may fail" >&2
    fi
  fi
done
if [ "$ca_trusted" -eq 1 ]; then
  echo "==> trusting extra root CAs from certs/"
  update-ca-certificates >/dev/null 2>&1 || \
    echo "WARN: update-ca-certificates failed - proxied TLS hosts may fail" >&2
fi

# --------------------------------------------------------------------------
# pip/python trust: aim pip, requests, and openssl at the SYSTEM CA bundle.
#
# pip validates TLS against its bundled certifi store by default - certifi
# does NOT contain the corporate MITM intermediates the block above installed
# into the system trust store, so pip downloads fail SSL on an inspected host
# even though curl/update-ca-certificates succeeded. The system bundle is
# rebuilt by update-ca-certificates from certs/*.crt and carries the zscaler
# chain; exporting it covers the PyPI and npm downloads on inspected hosts.
# Inherited env
# values win (existing pins stay honored). These exports hold for everything
# below in this shell: the version resolvers and every pip call site.
# --------------------------------------------------------------------------
pip_ca_bundle=
for ca_bundle_candidate in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/cert.pem; do
  if [ -f "$ca_bundle_candidate" ]; then
    pip_ca_bundle=$ca_bundle_candidate
    break
  fi
done
if [ -n "$pip_ca_bundle" ]; then
  export PIP_CERT="${PIP_CERT:-$pip_ca_bundle}"
  export REQUESTS_CA_BUNDLE="${REQUESTS_CA_BUNDLE:-$pip_ca_bundle}"
  export SSL_CERT_FILE="${SSL_CERT_FILE:-$pip_ca_bundle}"
  echo "==> pip/python TLS trust via system bundle: PIP_CERT/REQUESTS_CA_BUNDLE/SSL_CERT_FILE=$pip_ca_bundle"
else
  echo "WARN: no system CA bundle found (looked for /etc/ssl/certs/ca-certificates.crt, /etc/pki/tls/cert.pem) - pip keeps its certifi defaults" >&2
fi

# --------------------------------------------------------------------------
# opencode platform arch - follows the machine running this script.
#
# The preinstall container is started on the host's native architecture, so
# uname -m here is the platform the image will run on (no emulation in the
# normal build path). Resolved BEFORE the version block below because
# OPENCODE_PLATFORM_VERSION resolves against @opencode/cli-linux-<arch>.
# OPENCODE_ARCH in the environment wins (pins cross-builds, e.g. building an
# arm64 image from an x64 host).
# --------------------------------------------------------------------------
if [ -z "$OPENCODE_ARCH" ]; then
  case "$(uname -m)" in
    x86_64)  OPENCODE_ARCH=x64 ;;
    aarch64) OPENCODE_ARCH=arm64 ;;
    *) OPENCODE_ARCH=arm64; echo "WARN: unknown arch $(uname -m) - defaulting arm64" >&2 ;;
  esac
  echo "==> detected opencode arch: $OPENCODE_ARCH"
else
  echo "==> OPENCODE_ARCH=$OPENCODE_ARCH (env pin)"
fi

# --------------------------------------------------------------------------
# version resolution - latest at populate time (env overrides win)
#
# Each resolver prints one version and exits non-zero on any failure, so the
# `|| VAR=""` chain below treats "no output" and "failed" the same way. The
# fallbacks are the previous default pins: a registry hiccup warns and keeps
# populating instead of aborting the store build.
# --------------------------------------------------------------------------
latest_npm() {   # $1 = package name
  npm view "$1" version 2>/dev/null
}

pip_python() {
  if [ -x /opt/pipx/venvs/mcp-server-fetch/bin/python ]; then
    printf '%s' /opt/pipx/venvs/mcp-server-fetch/bin/python
  else
    printf '%s' python3
  fi
}

latest_pypi() {  # $1 = package name
  _py=$(pip_python)
  curl -fsSL "https://pypi.org/pypi/$1/json" 2>/dev/null | \
    "$_py" -c '
import json, platform, sys

data = json.load(sys.stdin)
try:
    try:
        from packaging.version import Version, InvalidVersion
        from packaging.specifiers import SpecifierSet, InvalidSpecifier
    except ImportError:
        from pip._vendor.packaging.version import Version, InvalidVersion
        from pip._vendor.packaging.specifiers import SpecifierSet, InvalidSpecifier
except ImportError:
    print(data["info"]["version"])
    sys.exit(0)

py_ver = platform.python_version()
compatible = []

for ver_str, files in data.get("releases", {}).items():
    if not files:
        continue
    try:
        v = Version(ver_str)
    except InvalidVersion:
        continue
    if v.is_prerelease or v.is_devrelease:
        continue
    for f in files:
        if f.get("yanked"):
            continue
        req = f.get("requires_python")
        if req:
            try:
                if not SpecifierSet(req).contains(py_ver, prereleases=True):
                    continue
            except InvalidSpecifier:
                continue
        compatible.append(v)
        break

print(max(compatible) if compatible else data["info"]["version"])
' 2>/dev/null
}

latest_github() {  # $1 = owner/repo
  curl -fsSL "https://api.github.com/repos/$1/releases/latest" 2>/dev/null | \
    python3 -c "import json,sys; print(json.load(sys.stdin)['tag_name'].lstrip('v'))" 2>/dev/null
}

resolve_field() { # resolve_field <var> <package> <fallback> <resolver> <arg>
  name=$1 pkg=$2 fallback=$3 resolver=$4 arg=$5
  result=$("$resolver" "$arg") || result=""
  if [ -z "$result" ]; then
    result=$fallback
    echo "WARN: could not resolve latest ${pkg} - falling back to ${fallback}" >&2
  else
    echo "==> resolved ${pkg} -> ${result}"
  fi
  eval "$name=\$result"
}

if [ -z "$OPENCODE_VERSION" ]; then
  resolve_field OPENCODE_VERSION @opencode/cli 2.2.5 latest_npm @opencode/cli
else
  echo "==> OPENCODE_VERSION=$OPENCODE_VERSION (env pin)"
fi

if [ -z "$OPENCODE_PLATFORM_VERSION" ]; then
  resolve_field OPENCODE_PLATFORM_VERSION "@opencode/cli-linux-${OPENCODE_ARCH}" 2.2.5 \
    latest_npm "@opencode/cli-linux-${OPENCODE_ARCH}"
else
  echo "==> OPENCODE_PLATFORM_VERSION=$OPENCODE_PLATFORM_VERSION (env pin)"
fi

if [ -z "$CONTEXT7_VERSION" ]; then
  resolve_field CONTEXT7_VERSION @upstash/context7-mcp 4.4.4 latest_npm @upstash/context7-mcp
else
  echo "==> CONTEXT7_VERSION=$CONTEXT7_VERSION (env pin)"
fi

# The lean-ctx installer already pulls the latest release; this number only
# labels the fetched install.sh tag (or the default branch when it cannot be
# resolved, see fetch_lean_ctx).
if [ -z "$LEAN_CTX_VERSION" ]; then
  resolve_field LEAN_CTX_VERSION yvgude/lean-ctx 3.12.0 latest_github yvgude/lean-ctx
else
  echo "==> LEAN_CTX_VERSION=$LEAN_CTX_VERSION (env pin)"
fi

if [ -z "$MCP_VERSION" ]; then
  resolve_field MCP_VERSION mcp 2.3.0 latest_pypi mcp
else
  echo "==> MCP_VERSION=$MCP_VERSION (env pin)"
fi

if [ -z "$MCP_SERVER_FETCH_VERSION" ]; then
  resolve_field MCP_SERVER_FETCH_VERSION mcp-server-fetch 2026.10.28 latest_pypi mcp-server-fetch
else
  echo "==> MCP_SERVER_FETCH_VERSION=$MCP_SERVER_FETCH_VERSION (env pin)"
fi

if [ -z "$AST_GREP_VERSION" ]; then
  resolve_field AST_GREP_VERSION ast-grep 0.51.3 latest_github ast-grep
else
  echo "==> AST_GREP_VERSION=$AST_GREP_VERSION (env pin)"
fi

if [ -z "$CODEBASE_MEMORY_MCP_VERSION" ]; then
  resolve_field CODEBASE_MEMORY_MCP_VERSION codebase-memory-mcp 0.12.1 latest_github DeusData/codebase-memory-mcp
else
  echo "==> CODEBASE_MEMORY_MCP_VERSION=$CODEBASE_MEMORY_MCP_VERSION (env pin)"
fi

if [ -z "$ZOD_VERSION" ]; then
  resolve_field ZOD_VERSION zod 4.1.8 latest_npm zod
else
  echo "==> ZOD_VERSION=$ZOD_VERSION (env pin)"
fi

if [ -z "$FIRECRAWL_CLI_VERSION" ]; then
  resolve_field FIRECRAWL_CLI_VERSION firecrawl-cli 1.26.24 latest_npm firecrawl-cli
else
  echo "==> FIRECRAWL_CLI_VERSION=$FIRECRAWL_CLI_VERSION (env pin)"
fi

if [ -z "$DOCKER_CLI_VERSION" ]; then
  resolve_field DOCKER_CLI_VERSION docker/cli 27.3.1 latest_github docker/cli
else
  echo "==> DOCKER_CLI_VERSION=$DOCKER_CLI_VERSION (env pin)"
fi

ADDED=0
SKIPPED=0

mark_added() {
  ADDED=$((ADDED + 1))
  echo "  added:   $1"
}

mark_skipped() {
  SKIPPED=$((SKIPPED + 1))
  echo "  skipped: $1"
}

# --- digest verification (S3/P2-9) -----------------------------------------

# Generic skip-if-exists guard for one store artifact.
#
#   fetch_if_missing MARKER CMD [ARG...]
#
# MARKER is a file (e.g. a downloaded zip) or a directory (e.g. a git clone);
# it counts as present when it exists as a file or holds at least one entry
# as a directory. Present -> return 1 so the caller can report a skip;
# absent -> run CMD with the remaining arguments. Multi-step fetches pass a
# shell function as CMD (POSIX sh has no arrays, so commands are dispatched
# through "$@"). A failed fetch stays fatal: set -e is suspended in an
# if-condition, so a nonzero CMD status is turned into an explicit exit.
fetch_if_missing() {
  marker=$1
  shift
  if [ -e "$marker" ] && { [ -f "$marker" ] || [ -n "$(ls -A "$marker" 2>/dev/null)" ]; }; then
    return 1
  fi
  "$@" || exit $?
  digest_check "$marker"
}

# --------------------------------------------------------------------------
# version-aware store guards
#
# Presence globs alone are wrong in both directions: an artifact already in the
# store never updates (mcp-server-fetch stuck on its first version forever), and
# after a bump the old file LINGERS next to the new one - which breaks the
# Dockerfile's store tiers, because they are single-match globs
# (`npm install -g /pi/npm/@opencode+cli-*.tgz` fails with two versions on
# disk). So: skip only when the SAME version is already stored, otherwise
# fetch and PRUNE the old copies of that exact package.
#
# PRUNE IS CONSERVATIVE BY DESIGN: only the primary artifact's own old files
# are removed. Dependency-closure wheels (mcp_*, torch, transformers, and
# friends) are ADD-ONLY - a closure resolved for a new parent may still need an
# older dependency wheel, and guessing which transitive wheels are dead is how
# offline installs break. Extra dep wheels are harmless (pip resolves by name
# and version); missing ones are not.
# --------------------------------------------------------------------------

# Version embedded in a store filename: strips everything up to the last dash
# before the extension ("opencode-cli-2.3.0.tgz" -> "2.3.0").
store_version_of() { # store_version_of <file-path>
  base=${1##*/}
  base=${base%.*}
  printf '%s' "${base##*-}"
}

# Version of a WHEEL filename. Wheel naming is
# <pkg>-<version>-<python>-<abi>-<platform>.whl, so the version is the SECOND
# dash field - NOT the last (dashes inside the version's abi/platform tail, and
# multi-dash package names like mcp_server_fetch, both defeat store_version_of):
#   aiohttp-3.14.5-cp311-cp311-manylinux...whl      -> 3.14.5
wheel_version_of() { # wheel_version_of <file-path>
  base=${1##*/}
  base=${base%.whl}
  printf '%s' "$base" | cut -d- -f2
}

# 0 when some file matching GLOB (shell glob, may match nothing) holds
# WANTED-VERSION. The glob is passed QUOTED and word-split inside so a
# multi-match expansion cannot be mistaken for glob+version arguments.
#
#   same_version_in_store '<glob>' <wanted-version>
#
# Paths in this workspace have no spaces, so unquoted splitting is deliberate.
same_version_in_store() {
  _glob=$1
  _want=$2
  for _f in $_glob; do
    [ -e "$_f" ] || continue
    if [ "$(store_version_of "$_f")" = "$_want" ]; then
      return 0
    fi
  done
  return 1
}

# 0 when some wheel matching GLOB already holds WANTED-VERSION (wheel naming).
same_wheel_version_in_store() {
  _glob=$1
  _want=$2
  for _f in $_glob; do
    [ -e "$_f" ] || continue
    if [ "$(wheel_version_of "$_f")" = "$_want" ]; then
      return 0
    fi
  done
  return 1
}

# Delete every match of GLOB whose version differs from KEEP-VERSION.
#
#   prune_old_versions '<glob>' <keep-version>
#
# Prints each removed path. Sibling packages that share a filename prefix
# (opencode-cli-* vs opencode-cli-linux-*) are never in the same glob: each
# caller passes the tightest pattern for its own artifact.
prune_old_versions() {
  _glob=$1
  _keep=$2
  for _f in $_glob; do
    [ -e "$_f" ] || continue
    if [ "$(store_version_of "$_f")" != "$_keep" ]; then
      if rm -f "$_f"; then
        echo "  pruned:  $_f (kept $_keep)"
      else
        echo "WARN: could not prune $_f" >&2
      fi
    fi
  done
}

# Wheel flavour of prune_old_versions (see wheel_version_of for the naming).
prune_old_wheel_versions() {
  _glob=$1
  _keep=$2
  for _f in $_glob; do
    [ -e "$_f" ] || continue
    if [ "$(wheel_version_of "$_f")" != "$_keep" ]; then
      if rm -f "$_f"; then
        echo "  pruned:  $_f (kept $_keep)"
      else
        echo "WARN: could not prune $_f" >&2
      fi
    fi
  done
}

# --------------------------------------------------------------------------
# opencode platform arch in a store filename.
#
# Store names are flat (npm pack drops the scope and the slashes):
#   @opencode/cli-linux-arm64@2.3.0 -> opencode-cli-linux-arm64-2.3.0.tgz
# so the arch is everything between the "linux-" marker and the LAST dash
# before "<version>.tgz". Parsed by sed rather than store_version_of, which only
# understands the trailing version field. Anchoring on the trailing
# -<version>.tgz pair (dots allowed in the version, no dash) is what keeps a
# non-matching name from yielding a wrong arch.
# --------------------------------------------------------------------------
store_arch_of() { # store_arch_of <opencode-platform-tarball>
  printf '%s' "${1##*/}" | sed -n 's/^opencode-cli-linux-\(.*\)-[0-9][^-]*\.tgz$/\1/p'
}

# Delete opencode tarballs in the store that the Dockerfile must never see.
#
# Cross-arch cleanup: the store is portable and predates the arch fix, so it
# can hold OTHER-platform tarballs (e.g. arm64 files fetched on an x64 host
# before OPENCODE_ARCH followed uname -m) next to the wanted ones. Those are
# useless for this image and were the arm64-on-x64 EBADPLATFORM source.
#
#   prune_opencode_tarballs <arch> <cli-version> <platform-version>
#
# Plain CLI tarballs (opencode-cli-<v>.tgz) are arch-neutral: keep only the
# wanted version. Platform tarballs (opencode-cli-linux-<arch>-<v>.tgz) keep
# only <arch> at the wanted platform version. Sibling packages with another
# prefix (firecrawl-cli-*, zod-*) never match these globs.
prune_opencode_tarballs() {
  _arch=$1
  _cli_keep=$2
  _plat_keep=$3
  prune_old_versions "$STORE_DIR/npm/opencode-cli-[0-9]*.tgz" "$_cli_keep"
  for _f in "$STORE_DIR"/npm/opencode-cli-linux-*.tgz; do
    [ -e "$_f" ] || continue
    if [ "$(store_arch_of "$_f")" != "$_arch" ] || \
       [ "$(store_version_of "$_f")" != "$_plat_keep" ]; then
      if rm -f "$_f"; then
        echo "  pruned:  $_f (kept ${_arch}/${_plat_keep})"
      else
        echo "WARN: could not prune $_f" >&2
      fi
    fi
  done
}

# --------------------------------------------------------------------------
# npm - one tarball per package.
# --------------------------------------------------------------------------

# Store glob for an npm package spec (version stripped). This npm writes scoped
# packages WITHOUT the @scope/ or + separator:
#   @upstash/context7-mcp@4.7.0 -> upstash-context7-mcp-4.7.0.tgz
#   @opencode/cli-linux-arm64    -> opencode-cli-linux-arm64-<v>.tgz
# (verified with `npm pack @upstash/context7-mcp@4.7.0`). The result is a
# PATTERN, not a file list - callers pass it quoted to the guard helpers, which
# split it.
npm_store_glob() {
  pkg=${1%@*}
  case "$pkg" in
    @*/*)
      # @scope/name -> scope-name-*.tgz (drop the @, turn the / into -)
      _scope=${pkg%%/*}
      _name=${pkg#*/}
      printf '%s' "$STORE_DIR/npm/${_scope#@}-${_name}-*.tgz" ;;
    *)    printf '%s' "$STORE_DIR/npm/$pkg-*.tgz" ;;
  esac
}

# Pack PKG@VERSION unless that exact version is already in the store. Pruning
# runs on BOTH paths: a store populated before pruning existed still holds the
# previous version next to the wanted one (that is how opencode-cli 2.2.5 +
# 2.3.0 ended up side by side and broke the single-match Dockerfile glob), and
# a skip is exactly when that legacy state is sitting there unfixed. After the
# prune the package's older tarballs are gone, so the Dockerfile's single-match
# glob (@opencode+cli-*.tgz) can never see two versions. Deps inside the
# tarballs stay untouched - npm install -g resolves them at install time from
# its own store tier, not from sibling files here.
npm_maybe_pack() {
  spec=$1
  ver=${spec##*@}
  glob=$(npm_store_glob "$spec")
  if same_version_in_store "$glob" "$ver"; then
    prune_old_versions "$glob" "$ver"
    mark_skipped "$spec (same version in store)"
    return 0
  fi
  npm pack "$spec" --pack-destination "$STORE_DIR/npm"
  prune_old_versions "$glob" "$ver"
  mark_added "$spec"
}

echo "==> npm tarballs"
npm_maybe_pack "@opencode/cli@${OPENCODE_VERSION}"
npm_maybe_pack "@opencode/cli-linux-${OPENCODE_ARCH}@${OPENCODE_PLATFORM_VERSION}"
# Cross-arch / mixed-version cleanup for BOTH opencode artifacts: the stores
# above only know their own glob, so stale arm64 platform tarballs on an x64
# host (or a legacy extra version) survive a skip. Runs once, after both, so
# the store is single-arch and single-version whatever path it took.
prune_opencode_tarballs "$OPENCODE_ARCH" "$OPENCODE_VERSION" "$OPENCODE_PLATFORM_VERSION"
npm_maybe_pack "@upstash/context7-mcp@${CONTEXT7_VERSION}"
npm_maybe_pack "zod@${ZOD_VERSION}"
npm_maybe_pack "firecrawl-cli@${FIRECRAWL_CLI_VERSION}"

# NOTE: V1-API custom plugin tarballs (opencode-ai/plugin, model-fallback,
# dcp, websearch-cited) are no longer packed - the plugins are removed from
# the image until they are ported to the @opencode/plugin V2 API.

# --------------------------------------------------------------------------
# pip - full wheel closure.
# --------------------------------------------------------------------------

# The container ships pipx but NOT python3-pip; prefer the fetch venv's pip
# and fall back to python3 -m pip (e.g. on a dev host).
fetch_pip_wheels() {
  if [ -x /opt/pipx/venvs/mcp-server-fetch/bin/pip ]; then
    /opt/pipx/venvs/mcp-server-fetch/bin/pip download --dest "$STORE_DIR/pip" \
      "mcp==${MCP_VERSION}" "mcp-server-fetch==${MCP_SERVER_FETCH_VERSION}"
  else
    python3 -m pip download --dest "$STORE_DIR/pip" \
      "mcp==${MCP_VERSION}" "mcp-server-fetch==${MCP_SERVER_FETCH_VERSION}"
  fi
}

# Guarded by the PRIMARY artifact (the mcp_server_fetch wheel): the closure is
# one `pip download`, so a new mcp-server-fetch version must refetch the whole
# closure - its deps may have moved with it. Pruning is primary-only: the dep
# wheels stay add-only (see the version-aware guard header), which keeps the
# Dockerfile's mcp_server_fetch-*.whl single-match glob safe while leaving
# pip's resolver every dependency version it might need.
echo "==> python wheels (full closure)"
if same_wheel_version_in_store "$STORE_DIR/pip/mcp_server_fetch-*.whl" \
    "$MCP_SERVER_FETCH_VERSION"; then
  # Prune on the skip path too: a store populated before pruning existed can
  # hold the previous primary wheel next to the wanted one and break the
  # Dockerfile's single-match *.whl glob without this.
  prune_old_wheel_versions "$STORE_DIR/pip/mcp_server_fetch-*.whl" \
    "$MCP_SERVER_FETCH_VERSION"
  mark_skipped "pip wheels: mcp-server-fetch==${MCP_SERVER_FETCH_VERSION} (same version in store)"
else
  fetch_pip_wheels
  prune_old_wheel_versions "$STORE_DIR/pip/mcp_server_fetch-*.whl" \
    "$MCP_SERVER_FETCH_VERSION"
  mark_added "pip wheels: mcp==${MCP_VERSION}, mcp-server-fetch==${MCP_SERVER_FETCH_VERSION}"
fi

# Each store artifact has its OWN guard, so a partially-filled store self-heals
# on re-run: a store missing one wheel no longer blocks the others (see the
# mcp_server_fetch guard above).

# --------------------------------------------------------------------------
# bin - release binaries.
# --------------------------------------------------------------------------

# Fetch the lean-ctx release binary via its install script. The return status
# reflects reality: being called inside an if-condition suspends set -e, so
# every step returns 1 explicitly and the final test proves the binary landed.
# A resolved LEAN_CTX_VERSION pins install.sh to that release tag; the 3.12.0
# fallback pin is kept for tag honesty but an unresolved version also works:
# fetch install.sh from the default branch, which is the latest logic.
fetch_lean_ctx() {
  HOME=$(mktemp -d)
  if [ "$LEAN_CTX_VERSION" = "3.12.0" ]; then
    installer_url="https://raw.githubusercontent.com/yvgude/lean-ctx/main/install.sh"
  else
    installer_url="https://raw.githubusercontent.com/yvgude/lean-ctx/v${LEAN_CTX_VERSION}/install.sh"
  fi
  curl -fsSL "$installer_url" -o "$HOME/inst.sh" || return 1
  LEAN_CTX_NO_ONBOARD=1 sh "$HOME/inst.sh" --download || return 1
  cp "$HOME/.local/bin/lean-ctx" "$STORE_DIR/bin/lean-ctx" || return 1
  chmod 0755 "$STORE_DIR/bin/lean-ctx" || return 1
  rm -rf "$HOME"
  test -x "$STORE_DIR/bin/lean-ctx"
}

echo "==> lean-ctx binary"
if [ -e "$STORE_DIR/bin/lean-ctx" ]; then
  mark_skipped "lean-ctx ${LEAN_CTX_VERSION} (binary already in store)"
elif fetch_lean_ctx; then
  mark_added "lean-ctx ${LEAN_CTX_VERSION}"
else
  echo "WARN: lean-ctx binary fetch FAILED - store incomplete; builds fall back to network" >&2
fi

# Docker CLI static client binary. Store-first: the image build installs it
# from the store when present and only falls back to the network tier when the
# store lacks it (re-download costs ~55s per build behind the corporate proxy).
# Version resolved at populate time (env DOCKER_CLI_VERSION overrides) like
# every other artifact - the store is the lockfile.
fetch_docker_cli() {
  case "$(uname -m)" in
    x86_64)  DC_ARCH=x86_64 ;;
    aarch64) DC_ARCH=aarch64 ;;
    *) echo "WARN: unknown arch $(uname -m) for docker CLI" >&2; return 1 ;;
  esac
  curl -fsSL "https://download.docker.com/linux/static/stable/${DC_ARCH}/docker-${DOCKER_CLI_VERSION}.tgz" \
    -o "$STORE_DIR/bin/docker-cli.tgz" || return 1
  # The tgz's top-level member is the directory docker/ containing the binary;
  # extract to a workdir and install just the binary (bin/docker is the store
  # layout the build expects - a bare binary, same as bin/lean-ctx).
  rm -rf "$STORE_DIR/bin/.docker-cli-tmp"
  mkdir -p "$STORE_DIR/bin/.docker-cli-tmp"
  tar -xzf "$STORE_DIR/bin/docker-cli.tgz" -C "$STORE_DIR/bin/.docker-cli-tmp" || return 1
  rm -rf "$STORE_DIR/bin/docker"
  install -m 0755 "$STORE_DIR/bin/.docker-cli-tmp/docker/docker" "$STORE_DIR/bin/docker" || return 1
  rm -rf "$STORE_DIR/bin/.docker-cli-tmp" "$STORE_DIR/bin/docker-cli.tgz"
  # Wrong-arch guard: the static binary must be runnable on this host, same
  # check the build performs on the store copy before trusting it.
  "$STORE_DIR/bin/docker" --version >/dev/null 2>&1 || return 1
  test -x "$STORE_DIR/bin/docker"
}

echo "==> docker CLI binary"
if [ -e "$STORE_DIR/bin/docker" ]; then
  mark_skipped "docker-cli ${DOCKER_CLI_VERSION} (binary already in store)"
elif fetch_docker_cli; then
  digest_check "$STORE_DIR/bin/docker"
  mark_added "docker-cli ${DOCKER_CLI_VERSION}"
else
  echo "WARN: docker CLI fetch FAILED - builds fall back to network" >&2
fi

# ast-grep structural AST search CLI. Store-first: the image build installs
# bin/ast-grep when present and only falls back to the network tier when the
# store lacks it. Release zips carry BOTH an `sg` compat shim and the real
# `ast-grep` binary; only the ast-grep member is extracted and stored, NEVER
# as `sg` (coreutils ships /usr/bin/sg; a collision would shadow it).
# Digest pinned: pre-install/digests.sha256 -> bin/ast-grep. The release
# publishes no checksum FILES; provenance = zip sha256
# 22803eb0c5bf83164fb7fd76d4721d355ecf0c8466ef47342c1ec7d80897ca47,
# cross-verified against the GitHub API asset digest at pin time (2026-11-28).
# Re-pin via --update-digests on version bump or store-arch change (the pin is
# the x86_64-unknown-linux-gnu build; populate prunes the store to host arch).
# Never fabricate.
fetch_ast_grep() {
  case "$(uname -m)" in
    x86_64)  AG_TARGET=x86_64-unknown-linux-gnu ;;
    aarch64) AG_TARGET=aarch64-unknown-linux-gnu ;;
    *) echo "WARN: unknown arch $(uname -m) for ast-grep" >&2; return 1 ;;
  esac
  curl -fsSL "https://github.com/ast-grep/ast-grep/releases/download/${AST_GREP_VERSION}/app-${AG_TARGET}.zip" \
    -o "$STORE_DIR/bin/.ast-grep.zip" || return 1
  # python3's zipfile extracts exactly the named member: no unzip dependency,
  # and the `sg` shim inside the zip never touches the store.
  rm -rf "$STORE_DIR/bin/.ast-grep-tmp"
  mkdir -p "$STORE_DIR/bin/.ast-grep-tmp"
  python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extract("ast-grep", sys.argv[2])' \
    "$STORE_DIR/bin/.ast-grep.zip" "$STORE_DIR/bin/.ast-grep-tmp" || return 1
  install -m 0755 "$STORE_DIR/bin/.ast-grep-tmp/ast-grep" "$STORE_DIR/bin/ast-grep" || return 1
  rm -rf "$STORE_DIR/bin/.ast-grep-tmp" "$STORE_DIR/bin/.ast-grep.zip"
  # Wrong-arch guard: the binary must be runnable on this host, same check
  # the build performs on the store copy before trusting it.
  "$STORE_DIR/bin/ast-grep" --version >/dev/null 2>&1 || return 1
  test -x "$STORE_DIR/bin/ast-grep"
}

echo "==> ast-grep binary"
if [ -e "$STORE_DIR/bin/ast-grep" ]; then
  mark_skipped "ast-grep ${AST_GREP_VERSION} (binary already in store)"
elif fetch_ast_grep; then
  digest_check "$STORE_DIR/bin/ast-grep"
  mark_added "ast-grep ${AST_GREP_VERSION}"
else
  echo "WARN: ast-grep fetch FAILED - builds fall back to network" >&2
fi

# codebase-memory-mcp: stdio MCP server (SQLite code graph, 17 tools).
# Store-first like the other binaries: populate-preinstall.sh bakes
# bin/codebase-memory-mcp (extracted from the release tarball, which carries
# the binary, LICENSE, install.sh and THIRD_PARTY_NOTICES.md - only the
# binary member is stored). The -portable static build is mandatory: the
# image base is Debian 12 (bookworm, glibc 2.36) and the dynamic build needs
# glibc 2.38. The upstream `install` command and its install.sh are NEVER
# run: they write agent configs, skills, and hooks that collide with
# engine-owned surfaces. Digest pinned by the maintainer --update-digests
# run; provenance = tarball sha256 cross-verified against the GitHub API
# asset digest (releases/download/v<ver>/codebase-memory-mcp-linux-<arch>
# -portable.tar.gz) and the release checksums.txt. Never fabricate.
# Version bump: delete bin/codebase-memory-mcp from the store, re-run
# populate, then re-pin via --update-digests (the store file name carries no
# version, mirroring ast-grep/lean-ctx).
fetch_codebase_memory_mcp() {
  case "$(uname -m)" in
    x86_64)  CBM_ARCH=amd64 ;;
    aarch64) CBM_ARCH=arm64 ;;
    *) echo "WARN: unknown arch $(uname -m) for codebase-memory-mcp" >&2; return 1 ;;
  esac
  curl -fsSL "https://github.com/DeusData/codebase-memory-mcp/releases/download/v${CODEBASE_MEMORY_MCP_VERSION}/codebase-memory-mcp-linux-${CBM_ARCH}-portable.tar.gz" \
    -o "$STORE_DIR/bin/.cbm.tar.gz" || return 1
  rm -rf "$STORE_DIR/bin/.cbm-tmp"
  mkdir -p "$STORE_DIR/bin/.cbm-tmp"
  tar -xzf "$STORE_DIR/bin/.cbm.tar.gz" -C "$STORE_DIR/bin/.cbm-tmp" codebase-memory-mcp || return 1
  install -m 0755 "$STORE_DIR/bin/.cbm-tmp/codebase-memory-mcp" "$STORE_DIR/bin/codebase-memory-mcp" || return 1
  rm -rf "$STORE_DIR/bin/.cbm-tmp" "$STORE_DIR/bin/.cbm.tar.gz"
  # Wrong-arch guard: the binary must be runnable on this host, same check
  # the build performs on the store copy before trusting it.
  "$STORE_DIR/bin/codebase-memory-mcp" --version >/dev/null 2>&1 || return 1
  test -x "$STORE_DIR/bin/codebase-memory-mcp"
}

echo "==> codebase-memory-mcp binary"
if [ -e "$STORE_DIR/bin/codebase-memory-mcp" ]; then
  mark_skipped "codebase-memory-mcp ${CODEBASE_MEMORY_MCP_VERSION} (binary already in store)"
elif fetch_codebase_memory_mcp; then
  digest_check "$STORE_DIR/bin/codebase-memory-mcp"
  mark_added "codebase-memory-mcp ${CODEBASE_MEMORY_MCP_VERSION}"
else
  echo "WARN: codebase-memory-mcp fetch FAILED - builds fall back to network" >&2
fi

TERRAFORM_VERSION="${TERRAFORM_VERSION:-1.11.4}"  # matches the Dockerfile ARG
case "$(uname -m)" in
  x86_64)  TF_ARCH=amd64 ;;
  aarch64) TF_ARCH=arm64 ;;
  *) echo "WARN: unknown arch $(uname -m) for terraform" >&2; TF_ARCH=amd64 ;;
esac
TF_STORE_PATH="$STORE_DIR/dist/terraform_${TERRAFORM_VERSION}_linux_${TF_ARCH}.zip"
fetch_terraform() {
  curl -fsSL "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_${TF_ARCH}.zip" \
    -o "$TF_STORE_PATH" || return 1
  test -s "$TF_STORE_PATH"
}

mkdir -p "$STORE_DIR/dist"
echo "==> terraform binary"
if [ -e "$TF_STORE_PATH" ]; then
  mark_skipped "terraform ${TERRAFORM_VERSION} (${TF_ARCH}) (zip already in store)"
elif fetch_terraform; then
  digest_check "$TF_STORE_PATH"
  mark_added "terraform ${TERRAFORM_VERSION}"
else
  echo "WARN: terraform fetch FAILED - build falls back to network" >&2
fi

# --------------------------------------------------------------------------
# apt - full transitive .deb closure of pre-install/packages-apt.txt (root).
#
# pre-install/packages-apt.txt is the SINGLE SOURCE OF TRUTH for the image's
# apt package set: the Dockerfile's network fallback (apt-install.sh)
# installs exactly these names, and apt-closure.sh (sourced below) resolves
# their full transitive closure into store/apt/ plus a deps-first
# install-order.txt (apt's plan schedule: u=dpkg --unpack, c=dpkg
# --configure) so the offline build needs no apt resolver, no update, no
# network. Resolution is independent of THIS container's apt state (plan +
# download run against an EMPTY dpkg status): the populate
# container installs curl/git/python3/... on top of the base image, and a
# download-only run against live state would silently drop exactly those
# debs. REFRESH_APT=1 forces a refetch, mirroring REFRESH_ML.
# --------------------------------------------------------------------------

. "$SCRIPT_DIR/apt-closure.sh"

echo "==> apt debs (full transitive closure of pre-install/packages-apt.txt, root only)"
if [ "$(id -u)" -eq 0 ]; then
  if [ "${REFRESH_APT:-0}" = "1" ] || ! apt_store_covers_manifest; then
    if apt_resolve_closure && fetch_apt_debs; then
      mark_added "apt closure: $(apt_manifest_pkgs | grep -c .) manifest package(s) -> $(printf '%s' "$APT_ALL" | grep -c .) debs"
    else
      echo "WARN: apt closure fetch FAILED - store apt tier unchanged; the build falls back to the network tier" >&2
    fi
  else
    mark_skipped "apt closure (manifest coverage complete)"
  fi
else
  echo "  apt section skipped (needs root) - re-run with: docker compose -f docker-compose.example.yaml --profile tools run --rm opencode-preinstall"
fi

# --------------------------------------------------------------------------
# git/ - shallow clones of git-sourced artifacts (reserved for future use).
#
# Pattern: the marker is the clone directory; the clone is skipped while it
# holds at least one entry (an empty or partial clone refetches):
#
#   fetch_if_missing "$STORE_DIR/git/<name>" \
#     git clone --depth 1 <url> "$STORE_DIR/git/<name>"
#
# Working example (uncomment and fill in when a git-sourced artifact is
# needed; wrap with if/else + mark_added/mark_skipped to keep counts):
#
#   echo "==> git clones"
#   # fetch_if_missing "$STORE_DIR/git/example-repo" \
#   #   git clone --depth 1 https://github.com/example/example-repo.git \
#   #   "$STORE_DIR/git/example-repo"
# --------------------------------------------------------------------------

# --------------------------------------------------------------------------
# dist/ - zips, tarballs, and other direct-URL downloads (reserved for
# future use).
#
# Pattern: the marker is the downloaded file itself; the download is skipped
# while the file exists:
#
#   fetch_if_missing "$STORE_DIR/dist/<name>.zip" \
#     curl -fsSL <url> -o "$STORE_DIR/dist/<name>.zip"
#
# Working example (uncomment and fill in when a direct-download artifact is
# needed):
#
#   echo "==> direct downloads"
#   # fetch_if_missing "$STORE_DIR/dist/example-1.0.0.zip" \
#   #   curl -fsSL https://example.com/example-1.0.0.zip \
#   #   -o "$STORE_DIR/dist/example-1.0.0.zip"
# --------------------------------------------------------------------------

# --------------------------------------------------------------------------
# version manifest - the store is the lockfile; this records what it holds.
# Values read back from the store are what the Dockerfile globs consume, so
# this file is the audit trail (and the pin list for a reproducible re-run).
# The platform arch is part of what the store holds: without it a re-run on a
# different machine silently mixes arm64 and x64 tarballs.
# --------------------------------------------------------------------------
# --update-digests REGENERATES the manifest from the current store (truncate +
# full sweep, sorted, deduped) instead of appending: after a dependency bump
# the old pin would otherwise linger next to the new artifact and FATAL the
# gate on every later run. Regeneration re-pins everything once - the cost of
# a bump, noted in README.
if [ "$POPULATE_MODE" = update-digests ]; then
  echo "==> regenerating $DIGESTS_FILE from the store (sorted, deduped)"
  {
    printf '%s\n' "# resolved by populate-preinstall.sh --update-digests (maintainer run with network)"
    printf '%s\n' "# one line per store artifact: \"<sha256>  <store-relative-path>\""
    printf '%s\n' "# recorded digests are enforced on every populate run and by --verify-digests"
    for f in "$STORE_DIR"/npm/*.tgz "$STORE_DIR"/pip/*.whl "$STORE_DIR"/bin/* \
             "$STORE_DIR"/apt/*.deb "$STORE_DIR"/dist/*; do
      [ -f "$f" ] || continue
      printf '%s  %s\n' "$(sha256sum "$f" | cut -d' ' -f1)" "${f#"$STORE_DIR/"}"
    done | LC_ALL=C sort -u
  } > "$DIGESTS_FILE"
fi

# End-of-run digest gate (N5): every normal populate run re-hashes EVERY
# pinned artifact before declaring success (fetch-guard skips included) and
# warns on store files with no pin. A mismatch quarantines the file and
# aborts. This runs BEFORE versions.lock is written so the lock only ever
# records a state that passed the gate.
echo "==> digest gate: end-of-run re-verification of pinned artifacts"
verify_all_digests

# digests-enforced comes from the PIN COUNT (real non-comment entries), not
# file size - a comment-only manifest is NOT enforcement.
digest_pins=$(digest_pin_count)
# apt coverage (offline apt tier): the release/arch the closure was resolved
# for, the manifest size, the store's deb count, and how many of those debs
# carry digest pins (0 until the maintainer --update-digests run;
# digests-pins below counts every tier).
apt_lock_manifest=$(apt_manifest_pkgs 2>/dev/null | grep -c . || true)
apt_lock_release=$( { . /etc/os-release 2>/dev/null || true; printf '%s' "${VERSION_CODENAME:-unknown}"; } )
apt_lock_arch=$(dpkg --print-architecture 2>/dev/null || echo unknown)
apt_lock_debs=0
for _f in "$STORE_DIR"/apt/*.deb; do
  if [ -f "$_f" ]; then apt_lock_debs=$((apt_lock_debs + 1)); fi
done
apt_lock_pins=$(awk '$2 ~ /^apt\// && $1 !~ /^#/ { n++ } END { print n+0 }' "$DIGESTS_FILE" 2>/dev/null || echo 0)
{
  printf '%s\n' "# resolved by populate-preinstall.sh (latest-at-populate-time; env overrides recorded as pins)"
  printf '%s\n' "opencode=$OPENCODE_VERSION"
  printf '%s\n' "opencode-arch=$OPENCODE_ARCH"
  printf '%s\n' "opencode-platform=$OPENCODE_PLATFORM_VERSION"
  printf '%s\n' "context7=$CONTEXT7_VERSION"
  printf '%s\n' "lean-ctx=$LEAN_CTX_VERSION"
  printf '%s\n' "mcp=$MCP_VERSION"
  printf '%s\n' "mcp-server-fetch=$MCP_SERVER_FETCH_VERSION"
  printf '%s\n' "ast-grep=$AST_GREP_VERSION"
  printf '%s\n' "codebase-memory-mcp=$CODEBASE_MEMORY_MCP_VERSION"
  printf '%s\n' "zod=$ZOD_VERSION"
  printf '%s\n' "firecrawl-cli=$FIRECRAWL_CLI_VERSION"
  printf '%s\n' "docker-cli=$DOCKER_CLI_VERSION"
  printf '%s\n' "apt-release=$apt_lock_release"
  printf '%s\n' "apt-arch=$apt_lock_arch"
  printf '%s\n' "apt-packages=$apt_lock_manifest"
  printf '%s\n' "apt-debs=$apt_lock_debs"
  printf '%s\n' "apt-pinned=$apt_lock_pins"
  printf "%s\n" "digests-file=pre-install/digests.sha256"
  printf "%s\n" "digests-pins=$digest_pins"
  printf "%s\n" "digests-enforced=$( [ "$digest_pins" -gt 0 ] && echo true || echo false )"
} > "$LOCK_FILE"

echo ""
echo "==> done: ${ADDED} added, ${SKIPPED} skipped - store at ${STORE_DIR}"
echo "    sections: npm pip bin apt git dist"
echo "==> versions locked to $LOCK_FILE"