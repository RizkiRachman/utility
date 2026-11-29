# pre-installer

Offline package store that feeds the Docker builds: once this folder is
populated, images build with no network access.

<p>
  <img alt="store: gitignored" src="https://img.shields.io/badge/store-gitignored-red">
  <img alt="versions.lock: tracked" src="https://img.shields.io/badge/versions.lock-tracked-green">
  <img alt="validate workflow" src="https://github.com/RizkiRachman/utility/actions/workflows/validate.yml/badge.svg">
</p>

This folder is the single source shared by all submodules. It mirrors apt
`.deb` pools, npm tarballs, pip wheels, git repo mirrors (`git/`), standalone
binaries (`bin/`), and platform dist tarballs (`dist/`) onto local disk, and
the Dockerfile mounts it as the `preinstall` build context for every offline
install tier. Its contents are never committed (gitignored by design); the
only git-tracked record is `agents/opencode/pre-install/versions.lock`, which
holds the resolved versions of the last populate run. The store is the
lockfile: rebuilds alone never move a version, a populate run does.

## Table of Contents

1. [Quick Start](#quick-start)
2. [What the store holds](#what-the-store-holds)
3. [Who consumes it](#who-consumes-it)
4. [Configuration](#configuration)
5. [Portability](#portability)
6. [Architecture](#architecture)
7. [Contributing and License](#contributing-and-license)

## Quick Start

From the repository root:

```bash
docker compose -f docker-compose.example.yaml --profile tools run --rm opencode-preinstall
# or, without compose (needs network + sh):
sh workspace/agents/opencode/populate-preinstall.sh
```

The populate script fetches every artifact once, then stays idempotent and
version-aware: same-version artifacts are skipped, changed versions are
re-fetched, and stale copies are pruned (single-match globs in the Dockerfile
tiers break if two versions of one package sit in the store). The cert
refresh (wire probe plus `certs/sync-certs.sh`) runs before the downloads so
corporate MITM proxies are trusted. Resolved versions land in
`agents/opencode/pre-install/versions.lock`. The installer is
trust-on-first-use: it does not verify artifact digests, and no digest gate
runs at build time.

## What the store holds

| Section | Content | Consumed by |
|---|---|---|
| `npm/` | npm tarballs (opencode CLI platform packages, MCP servers, lean-ctx deps) | Dockerfile npm tiers |
| `pip/` | pip wheels (MCP Python SDK, fetch server) | Dockerfile pip tiers |
| `bin/` | standalone binaries (lean-ctx, firecrawl-cli, ast-grep) | Dockerfile bin tiers |
| `apt/` | `.deb` pool | Dockerfile apt tier |
| `git/` | git repo mirrors | Dockerfile git tiers |
| `dist/` | platform dist tarballs | Dockerfile dist tiers |

The ML closure (torch, transformers) is skip-if-present because it is large
and slow to re-fetch; set `REFRESH_ML=1` to force a refresh.

## Who consumes it

- `agents/opencode/Dockerfile`: every offline tier mounts the store via
  `--mount=from=preinstall` (build additional context `preinstall`).
- `agents/opencode/docker-compose.example.yaml` and the repository-root
  `docker-compose.example.yaml`: `build.additional_contexts.preinstall`
  points at this folder.

Without the store, installs fall back to the network and fail in offline
environments.

## Configuration

Environment overrides for the populate script (see the script header for the
full list and rationale):

| Variable | Default | Purpose |
|---|---|---|
| `PREINSTALL_STORE` | `<workspace-root>/pre-installer` | Store location override for non-standard checkouts |
| `OPENCODE_VERSION` | resolve latest at populate time | OpenCode CLI pin (reproducibility escape hatch) |
| `OPENCODE_ARCH` | host `uname -m` (`x86_64` to `x64`, `aarch64` to `arm64`) | Platform package arch; stores are single-arch (mixed arches break npm at build) |
| `OPENCODE_PLATFORM_VERSION` | resolve latest | `@opencode/cli-linux-<arch>` pin |
| `CONTEXT7_VERSION` | resolve latest | `@upstash/context7-mcp` pin |
| `LEAN_CTX_VERSION` | resolve latest | lean-ctx binary pin |
| `MCP_VERSION` / `MCP_SERVER_FETCH_VERSION` | resolve latest | MCP Python SDK / fetch server pins |
| `AST_GREP_VERSION` | resolve latest | ast-grep binary pin |
| `ZOD_VERSION` / `FIRECRAWL_CLI_VERSION` | resolve latest | zod / firecrawl-cli pins |
| `CERTS_GATE_REQUIRED` | `1` | Set to `0` to continue populate despite a non-allowlisted cert (not recommended) |

Empty version vars mean "resolve latest below, after the CA-trust block";
env overrides win over resolution and are written to `versions.lock`.

## Portability

The store lives only on local disk / inside the workspace volume. To move it,
copy the workspace (the store comes with it). To start fresh, delete
sections and re-run the populate script; a mixed-platform store self-heals
on the next run (arch pruning). Only `versions.lock` is tracked; store
contents never are.

## Architecture

```mermaid
flowchart LR
    NET["package registries<br/>npm, PyPI, apt, GitHub"]
    P["populate-preinstall.sh<br/>fetch, prune"]
    CERTS["certs/<br/>wire probe + sync<br/>(runs first)"]
    S["pre-installer/<br/>npm, pip, bin, apt, git, dist"]
    L["pre-install/versions.lock<br/>(git-tracked)"]
    D["Dockerfile<br/>--mount=from=preinstall<br/>offline tiers"]
    P --> S
    P --> L
    CERTS --> P
    NET --> P
    S -->|"build context"| D
```

The populate script is the only writer; the Dockerfile is a reader.

## Contributing and License

This is an internal repository and is not open for external contribution.
Changes are made in place through pull requests, which run the validate
workflow automatically. Store contents are never committed; version locks
are reviewed in PRs. No LICENSE file ships with the
repository; treat the contents as proprietary and for internal use only.
