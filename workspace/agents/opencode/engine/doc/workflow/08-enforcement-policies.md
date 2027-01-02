<!-- omit from toc -->

# Enforcement Policy Reference

> Source: `wf_rules_file` v0.8.2, `enforcement` section.

## 1. Control layers

| Layer | Mechanism | Limit |
|---|---|---|
| C3 loop guard | `scripts/loop-guard.sh`, pre-delegation and post-verdict | 12 iterations; same hash forces a changed approach; state in `session/loop-state.json` |
| C4 checkpoint | `scripts/checkpoint.sh`, before every delegation | Warn at `token_budget.warning_threshold`, hard at `hard_limit`, 20 delegations between checkpoints |
| C5 memory policy | `scripts/knowledge-gate.sh write` with category, key, source-task and tag | `dead_end` entries excluded from guidance |
| C6 controller | `scripts/workflow-controller.sh` plus `transition.sh` | Exclusive lock, schema validation, fail-closed on missing or unparseable contract, hash-chained audit, `WF_*` denial reason codes |
| C7 guard matcher | `plugins/opencode-workflow-guard/lib/guard-matcher.sh`, mirrored in `guard.js` | Segment- and component-based shell and path verdicts; parity pinned by `guard/hardening-corpus.sh` |
| C8 lanes | `pre_maintenance`, `pre_policy_edit`, learner lane scripts | Rate-limited or break-glass sanctioned writes in otherwise denied states |

On C4 warn the agent runs the Save Session Protocol; on critical it resets context. A structurally incomplete contract with a valid state is treated as UNKNOWN and denies all operations.

The enforcement data itself (protected patterns, writer verbs and flags, opaque patterns, tool overrides, read suffixes, mutating tokens and their allowed states, the maintenance lane, the policy manifest, `tier1_floor`, terminal states, heartbeat shadow settings) lives in `rules.json` under `enforcement` and `scoring`. The runtime semantics are documented in `06-workflow-guard.md`.

## 2. Cross-model review

Reviewer model is `sumopod/glm-5.3-flash`, executor is `sumopod/glm-5.3-flash`. The tier 2 judge is pinned to `opencode/gemini-3.8-flash` (`models.json` `judge` tier). A reviewer that falls back onto the executor model caps the verdict at RETRY and sets `governance.cross_model_degraded`. Conflicting reviewer verdicts force `BLOCKED`, arbitrated by `council` in multi-model consensus mode.

Security trigger paths include `auth`, `security`, secret and credential names, `application*.yml`, `application*.properties` and `*.env*`. Trigger keywords include password, secret, token, apikey, api_key, private_key, jwt, oauth and crypto.

## 3. Runtime validation and timeouts

`contract-enforcer.sh` modes: `validate`, `enforce`, `mcp`. Hardening levels soft (50, warn), medium (70, block) and hard (85, block), default medium.

Scoring timeout 30s, delegation 120s, MCP health 10s. Violations block. Watchdog detects parallel deadlock after 5 wait cycles and falls back to serial; drift check every 3 phases.

## 4. Delegation and sandbox limits

Subagent depth 1 maximum, 20 delegations per session. Sandbox folders use the session slug, allow writes only inside the own folder, cap at 200 MB and 7 days, bind to 127.0.0.1 on ports 4100 to 4999, forbid secrets and customer data, and promote durable work before COMPLETE. Repeat violations move from warning to `BLOCKED`.

## 5. Resilience

`mcp-retry.sh` supports exponential, linear and fibonacci backoff, 5 attempts maximum, retrying on timeout, rate limit, connection refused and API error.

## 6. Shell matching boundaries and the judge-coverage lane

Protected-path matching is anchored, never a raw substring. The canonical matcher (`plugins/opencode-workflow-guard/lib/guard-matcher.sh`, mirrored by `guard.js`) compares canonical path components after `realpath -m`, so `mysession/notes.md` does not match the `session/` entry while `session/contract.json`, `session/scores.jsonl`, `session/workflow-audit.jsonl`, `session/tool-audit.jsonl`, `session/loop-state.json`, `session/learning-records.jsonl`, `sandbox/session/` and `.session/` stay protected. The conservative text fallback for opaque commands (`bash -c`, `eval`, inline interpreter code) applies the same boundary rule to slash-style patterns: a match counts only at the start of the text or after a character that cannot continue a path component. Bare filename patterns keep the substring probe there because an opaque command cannot be parsed into arguments. `guard/path-allowlist.sh` pins these verdicts next to the `hardening-corpus` parity corpus.

`scripts/judge-coverage.sh` is a read-only reporting tool and is intentionally absent from `shell_policy.protected_patterns`: agents invoke it against the scores ledger in any state, and a name entry there denied every opaque-wrapped invocation through the substring fallback. Its integrity stays enforced: the file remains in `policy_manifest.files` (hash-verified at every transition) and on the matcher hard-floor list, while enforcement-path scripts (`transition.sh`, `state-guard.sh`, `auto-score.sh`, `guard-matcher.sh` and the rest) keep both their name protection and their manifest pins.
