<!-- omit from toc -->

# Workflow Guard Reference

> Source: `rules.json` v0.8.2, `plugins/opencode-workflow-guard/lib/guard-matcher.sh`, `scripts/workflow-controller.sh`, `plugins/opencode-workflow-guard/guard.js`. Rules and contract assets are plugin-owned and resolved through the accessors in `scripts/lib/plugin-assets.sh` (`wf_rules_file`, `wf_contract_template`, `wf_contract_schema`).

The workflow guard is the hard enforcement layer between an agent tool call and the tool itself. It audits every shell command, delegation, tool action and state transition. `pre_*` operations can deny; `post_*` operations only append audit records. Every deny carries a machine-readable reason code (`WF_*`).

## 1. Controller operations

| Operation | Check |
|---|---|
| `pre_shell` / `post_shell` | Command audit; deny write operators on protected paths |
| `pre_tool_action` / `post_tool_action` | Tool audit; deny protected targets, enforce state gates |
| `pre_delegation` / `post_delegation` | Agent identity, attempt hash, delegation loop limit |
| `pre_transition` / `post_transition` | Legal edge, agent identity, evidence kind and resolution, policy integrity, terminal-state block |
| `pre_maintenance` | Rate-limited sanctioned lane for mutating maintenance tools |
| `pre_policy_edit` | Break-glass override for policy file edits |
| `pre_completion` | Score ledger, memory bootstrap receipt, judge-backed REVIEW, judge coverage, verified learning record |

Every event lands in `session/workflow-audit.jsonl` as a hash-chained record: each row carries `prev_hash` and a `hash` over its own body, so silent edits to the audit trail are detectable (`audit_chain_ok`). Legacy rows without hash fields are accepted only before the first chained row.

## 2. Matcher: one decision point, two implementations

Shell and path verdicts come from `plugins/opencode-workflow-guard/lib/guard-matcher.sh`. `guard.js` mirrors the same functions in JavaScript (`shellVerdict`, `isProtectedPath`, `splitSegments`, `redirectTargets`, `writerCmd`, `isOpaque`). The parity corpus in `scripts/eval-tasks/guard/hardening-corpus.sh` pins the two implementations to identical verdicts; a divergence fails the eval.

Matching is segment- and component-based, not substring-based:

- Commands are split on quote-aware segment boundaries (`;`, `|`, `&&`, `||`). A pipe that is part of the `>|` no-clobber redirect operator does not split.
- Redirect targets are extracted from every segment, including `N>&M` duplications and `>|`; `/dev/null` is ignored.
- Paths match per path component after canonicalization, so `.env` does not match `.env.example`, and symlink or `..` traversal resolves before matching.
- Pattern entries may carry a leading `!` (negation). Entries are evaluated in order and the first decisive match wins: `!.env.example` before `.env*` keeps example env files readable while secret variants stay protected.
- Opaque invocations (`bash -c`, `sh -c`, `eval`, `python3 -c`) fall back to a substring probe with glob metacharacters stripped, so `contract.json*` still matches text inside an opaque string.

Verdict codes: `WF_ALLOW`, `WF_SHELL_WRITE` (writer verb on a protected path), `WF_REDIRECT_PROTECTED` (redirect into a protected path), `WF_OPAQUE_SHELL` (opaque invocation touching a protected path).

## 2b. Envelope resolution parity and recovery pointers

`resolveSessionLayout` in the guard plugin is the single resolver. The shell controller calls `scripts/workflow-envelope-resolve.mjs` when no runtime identity is present, so hook and controller agree without an explicit id (resolution-parity pins parity). `CONTRACT_FILE` stays a controller-only step-0 override (hardening-corpus).

Agents recover a lost envelope with `scripts/workflow-envelope-pointer.mjs`: it prints a write-once lean-ctx pointer `workflow-envelope:<project>:<ses_id>` = `{dir, parent_id, contract_sha256_12, ts}`. Store it with `ctx_knowledge remember` after G0; on recovery recall the exact key, validate the directory and short hash, then pass the path explicitly. Resolvers never read lean-ctx; pointers never carry payload files.

## 2c. Contract write lock and torn-envelope recovery

Every writer of the live envelope (`workflow-controller.sh`, `transition.sh`, `continue-session.sh`, `persist-contract.sh`, `auto-persist.sh`, `session-isolation-guard.sh`) sources `scripts/lib/contract-lock.sh` and wraps each read -> jq -> `mktemp` -> rename in `contract_lock_acquire` / `contract_lock_release` (flock on the resolved envelope dir's `.contract.lock`). A fixed temp name was previously shared by the controller and `transition.sh`; two processes truncating and renaming the same inode produced an unparseable envelope. Temp files are now unique and validated with `jq -e .` before rename. write-lock pins the invariant under eight concurrent writers.

An unparseable or schema-invalid envelope is otherwise a dead end: `pre_shell` and `pre_tool_action` deny every operation, including the command that could repair it. A narrow `pre_shell` exception admits the exact unchained `contract-restart.sh --agent <id> --reason contract_unparsed --contract <resolved-path>` command in UNKNOWN state. The target is pinned to the same resolved envelope used by preflight, so a different healthy `session/contract.json` cannot mask a broken per-session contract. The restart checks the live envelope's score/schema gate, restores a valid snapshot or falls back to the template under a restart cap, refuses to rewind BLOCKED, writes under the shared lock, and audits the recovery. `contract-recover.sh` remains available as the manual break-glass fallback. recovery and restart pin target parity, recovery access, and rejection of alternate targets or chained commands.

## 3. Guard dispatch

`guardTool(directory, tool, args)` classifies by name token, never by exact tool name, so MCP host prefixes such as `codebase-memory-mcp_index_status` still classify.

| Classifier | Match tokens | Action |
|---|---|---|
| `isShellTool` | `bash`, `shell` | `pre_shell` with the command |
| `isDelegateTool` | `task`, `subagent` | `pre_delegation` with agent and hash |
| `isGuardedTool` | `edit`, `write`, `patch` | `pre_tool_action` with targets |
| `isMutatingMcpTool` | state-writing tokens, section 5 | `pre_tool_action` with targets |

`targetsOf` collects `filePath`, `file_path`, `path`, `file`, `filename`, `target`, and the arrays `paths`, `files`, `targets`. Action-like argument values (`args.action`, `args.operation`, `args.mode`) are forwarded to the controller as `--arg-token`, so a read-named tool invoked with a mutating action is classified by its action.

`callController` distinguishes three controller outcomes:

- `ok`: controller allowed; proceed.
- `denied`: controller denied; raise `PolicyError` with the controller's reason code.
- `absent`: the controller file does not exist (source checkout). The plugin fallback gates remain active: `fallbackShellWrite` denies protected shell writes, `fallbackGate` denies protected targets and BLOCKED or UNKNOWN states, and completion audits keep a local trail.
- `errored`: the controller exists but timed out or failed to spawn. Non-read calls fail closed; `post_*` audits record `controller_errored` and stay best-effort.

The controller call uses a 3 second timeout and one retry on `ETIMEDOUT`. Environment overrides: `WORKFLOW_CONTROLLER`, `RULES_FILE`.

## 4. Protected artifacts

Writes to these paths are denied. Both the bash matcher and the plugin canonicalize with `realpath` before matching, so symlink and traversal tricks do not bypass them. Patterns come from `rules.json` (`enforcement.shell_policy.protected_patterns` plus `enforcement.retrieval_and_kg_policy.protected_paths`); `guard.js` carries the same list as a default when rules are unavailable.

`contract.json*`, `.env` (and `.env*` secret variants, with `!.env.example` negated), `opencode.json`, `.session/`, `session/`, `workflow-audit.jsonl`, `tool-audit.jsonl`, `scores.jsonl`, `loop-state.json`, `.leankg/`, `.codesearch.db/`, `.ck/`, `.mv2`, `docs/adr/`, `memos/`, `rules/`, `plugins/opencode-workflow-guard/`, and the named policy scripts (`workflow-controller.sh`, `transition.sh`, `loop-guard.sh`, `checkpoint.sh`, `knowledge-gate.sh`, `learning-record.sh`, `state-guard.sh`, `contract-enforcer.sh`, `check-plugin-registration.sh`, `auto-score.sh`, `judge-coverage.sh`, `guard-matcher.sh`).

Direct tool edits against `rules/` or the plugin directory are denied via `pre_tool_action` protected targets. Sanctioned policy changes go through `pre_policy_edit` (section 7).

## 5. Tool classification and states

Layered classification, in resolution order:

1. An explicit `tool_overrides` entry on any name or action token wins. `check_index_coverage` is read even though its name carries a mutating suffix pattern.
2. A `read_suffixes` match on the final name token wins over mutating name tokens, so `index_status`, `search_graph` and friends stay read.
3. A mutating token in the tool name or in an action-like argument token marks the tool as mutating (`manage_adr`, `upsert`, `delete`, `remove`, `remember`, `forget`, `save`, `index`, `ingest` and the remaining configured tokens).
4. Everything else is unclassified: audited, denied outside the execution states, and denied in terminal states.

Every task follows the full state machine; task size and task-class labels do
not bypass phases. Host write tools (`edit`, `write`, `patch`), unclassified
non-read tools, and recognized shell mutations are allowed only in
`enforcement.flow_compliance.write_allowed_states` (currently `EXECUTE`).
Shell detection covers writer commands, in-place writer flags, output
redirections, interpreter invocations, and configured mutating tokens.
Classified MCP mutations follow the separate
`enforcement.retrieval_and_kg_policy.mutating_allowed_states` allowlist so
workflow persistence remains available. Read-only inspection remains available
in planning and review, including when the memory-bootstrap receipt is missing.
Until that receipt exists, mutations and forward transitions are denied; the
exact `record-evidence.sh --memory-bootstrap --file <resolved-contract>` command
is the only shell-write exception. Run the required memory recall first, then
stamp the receipt before moving from `INIT` to `PLAN`. The plugin derives the
active contract for every call and overwrites `CONTRACT_FILE` passed to its
controller; agent-supplied environment overrides cannot redirect the gate.
A denied operation must be retried only through its documented lane, never
through an alternate tool or shell form.

`COMPLETE` is terminal: only read-classified tools flow through. Sanctioned post-completion writes use dedicated lanes (section 6).

## 6. Lanes

`pre_maintenance` is a rate-limited lane for genuinely mutating maintenance tools (`index_repository`). It is allowed in `INIT`, `COMPLETE` and `BLOCKED`, capped at `max_per_session` (2) allowed calls per session, counted from chained audit rows. A mutating call outside the lane in a lane-eligible state is re-routed to the lane.

`learning-record.sh` and `knowledge-gate.sh` are sanctioned writers for their own record files in `session/`; a bare shell redirect into those files is still denied. The learner lane works in `COMPLETE` without leaving the terminal state.

`unblock-session.sh` is the only sanctioned exit from `BLOCKED`. It requires
the host-process grant `WORKFLOW_OPERATOR_OVERRIDE=1`, a reason token, and a
valid memory-bootstrap receipt. The controller admits only the wrapper command
in `BLOCKED`; setting the variable inline in an agent shell command does not
grant the lane. The script audits the one-use override, performs the manual
transition, then clears the override in the atomic transition.

## 7. Break-glass policy edit

`pre_policy_edit` gates direct edits to policy files. It denies unless all of:

- `WORKFLOW_OPERATOR_BREAKGLASS=1` is set,
- a non-empty `--reason` is supplied,
- the optional `WORKFLOW_OPERATOR_BREAKGLASS_TS` epoch, when set, is less than 15 minutes old.

An allowed break-glass edit is audited with the `WF-BREAKGLASS` marker and the operator reason. There is no silent path to a policy edit.

## 8. Policy integrity

Two layers, different semantics:

- `governance.rules_sha256` is audit metadata. It is stamped at `INIT` to `PLAN` by `transition.sh`, stamped by the controller on first use, and re-stamped (audited as `policy_rules_changed`) when `rules.json` legitimately changes mid-session. Sanctioned reconfiguration is never denied on its account; the deployed `rules/` root is separately shell- and tool-gated.
- The runtime policy manifest (`session/policy-manifest.json`) gates engine scripts. On first use the controller hashes every `enforcement.policy_manifest.files` entry (relative entries resolve against the engine root, absolute entries are honored) and stamps the manifest. Every later transition verifies the recorded hashes; a mismatch denies with `WF_POLICY_TAMPER`. Hashes are computed at runtime, never hand-authored.

## 9. Shell write operators

The writer set is command-scoped and flag-aware: writer verbs (`rm`, `cp`, `mv`, `tee`, `chmod`, `chown`, `touch`, `truncate`, `install`, `rsync`, `shred`, `jq` with a write filter, `ln`, `ln -sf`, `dd`, `perl -i`, `awk -i inplace`, `sed -i`), writer flags (`-i`, `-sf`, `-r`, `of=`, `-o`, `-O`, `--output`, ast-grep `-U` and `--update-all`), and redirect operators. A writer verb only triggers when its redirect or argument touches a protected path; `echo x > /tmp/notes.txt` with a protected substring elsewhere in the command stays allowed.

## 10. Guard heartbeat and registration

`require_guard_heartbeat` is `false`: the heartbeat is shadow, not a gate. When enabled, the controller verifies the latest `guard_armed` record in `session/tool-audit.jsonl` for a fresh `ts` (TTL 30 minutes), a numeric `pid`, and, when `require_session_id` is set, a `session_id` equal to `session.task_id`. `check-plugin-registration.sh` reports a `heartbeat_shape` validity marker; registration proves configuration and file integrity, not that a live process loaded the hook.

## 11. Audit files

| File | Content |
|---|---|
| `session/workflow-audit.jsonl` | Hash-chained controller events (all operations) |
| `session/tool-audit.jsonl` | Tool and shell events, plus plugin heartbeat markers |
| `session/scores.jsonl` | One scoring row per phase, each row carries `tier1` when available |
| `session/loop-state.json` | Loop iteration and attempt-hash state |

## 12. Known limits

- Process substitution `>(...)` can redirect into a writer without matching the redirect grammar; the command text bypasses the redirect-target extraction. Complexity budget: accepted residual risk, monitored.
- Opaque command bodies are matched by substring, not by parsing; a sufficiently indirect indirection can still evade classification.
- `check-plugin-registration.sh` cannot prove a live OpenCode process loaded the guard hook; it verifies registration, path presence and file integrity.

## 13. No-bare-deny invariant (D47)

A contract failure is never a terminal dead end. A denial whose reason code is
`WF_CONTRACT_UNPARSEABLE`, `WF_CONTRACT_MISSING`, `WF_CONTRACT_UNRECOVERABLE`, or
`WF_RESTART_LIMIT` must carry the exact break-glass command:

`bash <engine>/scripts/contract-recover.sh --agent <agent> --reason <code> --contract <resolved-path>`

This applies to the controller (`recovery_hint()`) and to the guard fallback
(`recoveryHint()` in `guard.js`). The path is absolute and must match the
controller's selected envelope exactly; the command is allowlisted by
`pre_shell` only for that target, even while the envelope is unparseable.
`contract/deadlock-denials.sh` checks the hint and gate; `contract/recovery.sh`
checks path parity when the shell's working directory contains a different,
healthy envelope.

`BLOCKED` is different: it is a valid state requiring user intervention, not
automatic recovery. Its denial says so explicitly and carries no recovery hint.

## 14. Plugin-owned guard engine (`wf`)

The workflow-guard plugin ships a small bash engine beside the JavaScript guard,
so the guard can be tested and A/B-switched without touching the controller.
`wf` answers `check`, `transition`, `score`, `status`, and `init`; each call
prints one JSON line, and `check` / `transition` print a `GuardDecision`
(`allow`, `code`, `message`, `fix`) and exit 1 on a deny. Deny codes are
`WRONG_STATE`, `PROTECTED`, `NOT_READY`, `BAD_ARG`.

Set `WORKFLOW_ENGINE=wf` to route the OpenCode before-tool hook to `wf check`;
anything else keeps the legacy `guard.js` path. `WORKFLOW_MODE` (`enforce`,
`shadow`, `off`) and `WORKFLOW_AUDIT` (`all`, `deny`, `off`) control the engine
behavior and its log. The engine reads and writes `state.json` plus a single
`audit.jsonl` in `WF_STATE_DIR` (default `./session`). See the plugin README for
the command and configuration tables.
