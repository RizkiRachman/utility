# Shared Agent Protocol

Binding on every agent. Read this file at session start; the short references in agent instruction files point here.

## 1. Envelope recall (exact)

Resolve `<task_id>` from `session.task_id` in `session/contract.json` first, then recall:

`ctx_knowledge recall key="orchestration-contract:<task_id>" mode="exact"`

This is an MCP tool call, never a shell command. A bare un-namespaced legacy key is a one-time compatibility fallback only when the namespaced recall misses. If the envelope does not exist, create it from the seed at `wf_contract_template` with `state=INIT`. Record a `memory_bootstrap` receipt before the first delegation.

Resolve every plugin asset through the accessors in `scripts/lib/plugin-assets.sh` (`wf_contract_template`, `wf_contract_schema`, `wf_rules_file`, `wf_rules_dir`, `wf_reason_codes`); never write a `plugins/opencode-workflow-guard/...` path by hand.

## 2. Envelope purpose

The envelope seeded from `wf_contract_template` is the single source of truth for state, decisions, scores, retry context, and outputs. It persists across sessions. Never write `contract.state` directly: use `scripts/transition.sh --to STATE --agent NAME --evidence ID`, the only sanctioned mutator.

## 3. Full flow (mandatory)

Every task follows `INIT → PLAN → EXECUTE →
REVIEW → COMPLETE`. Scope or task labels never waive a phase.
The guard allows direct file-edit tools and recognized shell mutations only in
`EXECUTE`; MCP mutations follow their explicit `mutating_allowed_states`
allowlist, and unknown non-read tools are denied outside `EXECUTE`. Scoring
and transition scripts are the sanctioned way to move between phases. If a
guard denies an action, stop and satisfy its prerequisite instead of retrying
through another tool or shell command. `BLOCKED` requires user intervention.

## 4. Access policy (mandatory)

All tool access flows through lean-ctx: `ctx_read` / `ctx_glob` / `ctx_search` for reads and discovery, `ctx_shell` for commands, `ctx_impact` before edits, `ctx_knowledge remember` with a category for persistence, `ctx_session` for saves. File edits use the host native edit tool. Library documentation uses context7. Native `read` / `grep` / `bash` bypasses are governance violations.

## 5. Persistence

After every transition, delegation, scoring, and phase completion, persist the envelope with `lean-ctx ctx_knowledge remember key orchestration-contract:<task_id> value <updated JSON>` and sync `session/state.md`. Shell writes to `contract.json`, `.env*`, `opencode.json`, `.session/`, and the audit and score ledgers are denied by `rules.json -> enforcement.shell_policy`.

## 6. Post-flight (before commit)

Run `ctx_impact` on changed symbols, `ctx_delta()` to verify scope, persist knowledge, and update `session/state.md`. Docs-only changes skip impact and change detection; config-only changes skip impact. Never commit `session/`, `.session/`, `.env`, or credentials.
