# Tool Call Economy

Mandatory tool-call discipline for all agents. Every tool call is one full LLM inference round-trip; wasted calls are wasted inference, latency, and quota. Use when planning any multi-step task, delegating to subagents, or when a task exceeds its turn budget.

## The Six Rules

1. **Batch rule**  -  2+ independent tool calls: one turn, parallel. Serialized independent calls are the most common waste pattern.
2. **Chain rule**  -  dependent commands on the same tool: one call chained with `&&` (commit-push-sync-verify is ONE call, not five).
3. **Gate-first rule**  -  check policy/security constraints BEFORE composing a command. If denied, satisfy the stated workflow prerequisite; never switch tools or shell forms to evade the gate.
4. **Spawn-tax rule**  -  subagent prompts carry complete context: requirements, decisions, retry issues, exact file paths, validation steps. A subagent that re-discovers state burns turns the parent already paid for.
5. **Tier rule**  -  execution tiers choose implementation ownership by blast radius x reversibility x ambiguity; they never skip workflow phases:

   | Tier | When | Flow | Budget |
   |---|---|---|---|
   | T1 Small | 1-2 files, reversible, clear scope | orchestrator may implement inline during EXECUTE; full plan/score/review/complete gates | <=10 turns |
   | T2 Bounded | 3-10 files or parallelizable | max ONE subagent, full-context prompt, orchestrator verifies; full phase gates | <=20 turns |
   | T3 Full | security-sensitive, ambiguous, multi-service, audit requested | analyst -> developer -> review, with additional evidence and all gates | unconstrained |

6. **Verdict rule**  -  mechanical decisions (score pass/fail, route choice, risk class, retry-or-stop): single-shot no-tools inference on the cheapest capable model. Never a tool-loop turn.

## Retrieval Routing

| Question type | Tool (1 call) | Never |
|---|---|---|
| Exact symbol, callers, blast radius | ctx_search symbol / ctx_impact | grep sweeps |
| How does our code do X | codebase-memory-mcp `search_graph` (engine code: lean-ctx) | opening many files |
| Library/framework API | context7 | guessing, random web |
| Errors, issues, PR discussions | firecrawl_developer_search | broad web search |
| Single known page | fetch | scrape-first |
| Past decisions, conventions | ctx_knowledge recall | re-deriving |

## Anti-patterns (real incidents)

- Content-scan rejection on staged literals (printf/base64 routes) cost 3 wasted inferences. Gate-first: use the sanctioned write path directly.
- Subagent spawn on executor tier died on provider quota with no automatic fallback. Re-dispatch explicitly with the fallback model set (documented platform gap, engine agent.md §6).
- Parallel commands raced a fresh git clone and edited missing files. Dependent steps chain into ONE call (chain rule).

## Turn budgets

T1 <=10 turns, T2 <=20, T3 unconstrained. Exceeding budget: stop, report state, then either simplify the approach or escalate to the user.
