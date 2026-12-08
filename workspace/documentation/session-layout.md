# Session layout and self-heal

This page is the single reference for the visible session layout. It replaces
the older notes that described several competing roots.

## Layout

The visible root is the directory named by `OPENCODE_SESSION_DIR`. The host
creates it and owns it. The engine never creates this root and never replaces
it with a fresh tree.

Directly inside that root:

- `ses_<id>/` is the envelope directory for one session id.
- `parents/` holds one parent pointer per session.
- `parents/parent_ses_<id>.json` maps the id to `ses_<id>/contract.json`.
- Each envelope holds `contract.json`, `contract.lock`, `state.md`, and three ledgers:
  wal.jsonl, scores.jsonl, and audit.jsonl. Child sessions nest as directories under their parent envelope.

There is no extra nesting level between the root and the envelope directories.
This is the main correction over the earlier draft, which placed `parents/`
under a second `sessions/` tier.

## Self-heal at session start

`session-init.sh --self-heal` runs at session start. It only creates what is
missing inside an existing root:

- the envelope directory and `parents/`,
- a parent pointer when none exists,
- `contract.json`, seeded from the nearest valid canonical source and then the engine
  contract template,
- `state.md` from the state template,
- the three ledgers and `contract.lock`, created empty only when absent.

Every step is presence gated. A second run leaves the pointer modification time
and all existing file bytes untouched.

When the root does not exist, the step warns and returns zero. The root itself
is never created here.

A pointer whose hash differs from the live rules file is quarantined when its
contract path is dead, then rewritten. A hash conflict against a live contract
stops with exit code two and leaves the pointer unchanged. An unparseable
pointer is quarantined by content hash and rewritten. Quarantine renames to a
`.stale-<hash>` suffix; nothing is deleted.

## Guard read and write split

Cross-session references are checked first and denied. A read-classified tool
may then read the agent's own envelope. A write, patch, edit, shell redirect,
writer command, or opaque shell form targeting the envelope is denied.
`workflow_session_status` stays the supported verification path and returns
counts, hashes, and flags only, never paths.

The guard resolves its root from `WORKFLOW_SESSION_ROOT`, then
`OPENCODE_SESSION_DIR`, then the project session fallback.

## Lock file

The shared writer lock is a visible `contract.lock` beside the contract. The
`CONTRACT_LOCK_PATH` environment variable overrides its location. The old
hidden dotfile name is gone.

## Entrypoint environment

`entrypoint.sh` exports `WORKFLOW_SESSION_ROOT` set to the session directory. It
does not export `WORKFLOW_SESSION_DIR`, which would collapse every agent onto a
single envelope.
