# Model Tier Assignments

**Date:** 2026-12-31 · **Providers:** 2 — `sumopod` (executor), `kanari` (reasoning + lookup)

## Rationale

- **DeepSeek V4.1 Flash 1214** (`kanari`) — strongest structured reasoning on the roster; analysis/review/decision roles. Provider-level separation from the executor is stronger than model-name separation.
- **GLM 5.3 Flash** (`sumopod`) — executor: tool loops, edits, 1M-ctx visual analysis.
- **Qwen4 35B A3B** (`kanari`) — fast/cheap lookup tier: search, docs, low-stakes helpers.
- **Muse Ember 1.1** — excluded from the pipeline until calibrated on a real task.

## Assignments

| Agent | Model | Role |
|---|---|---|
| build, orchestrator, design-orchestrator, product-manager, scrum-master, system-analyst, software-architect, quality-analyst, security-engineer, council, learner | `kanari/deepseek-v4.1-flash-1214` | reasoning/review/judge (11) |
| developer, devops-engineer, fixer, observer | `sumopod/glm-5.3-flash` | executor (4) |
| explorer, librarian, plan, general, explore | `kanari/qwen4-35b-a3b` | cheap lookup (5) |

## Known Limitation

Judge and reviewer share one model → strict 3-way separation (judge ≠ reviewer ≠ executor) cannot hold. Options: accept `cross_model_degraded` (verdict capped at RETRY) or relax the separation rule to `judge ≠ executor` only. Decision pending in [refactor-plan.md](./refactor-plan.md) R5.

## Fallback

`kanari/glm-5.3-flash` is declared as fallback tier only; on quota error re-dispatch with the fallback model set explicitly.

## rules.json tier block (must stay in sync with config/opencode.json)

```json
"model_tiers": {
  "light":    ["kanari/qwen4-35b-a3b"],
  "executor": ["sumopod/glm-5.3-flash"],
  "default":  ["sumopod/glm-5.3-flash"],
  "fallback": ["kanari/glm-5.3-flash"],
  "reviewer": ["kanari/deepseek-v4.1-flash-1214"],
  "judge":    ["kanari/deepseek-v4.1-flash-1214"]
}
```

`.phase_assignment.judge.model` mirrors `kanari/deepseek-v4.1-flash-1214`;

**Sync rule:** `check-model-config-drift.sh` enforces `opencode.json` ↔ `rules.json` agreement. Any agent/model change updates BOTH files in one commit.

**Provider settings (landed in #224):** `opencode.json` declares `kanari` with `baseURL: "{env:KENARI_BASE_URL}"` and `apiKey` from the VEIL placeholder scheme; `.env.template` / `docker-compose.example.yaml` carry the matching `KENARI_API_KEY` / `KENARI_BASE_URL` / `KENARI_BASE_MODEL` vars.

## Routing Flow (who runs where)

```mermaid
flowchart TD
    subgraph orch[Orchestrator phase]
      O[orchestrator · kanari/deepseek-v4.1-flash-1214]
    end
    subgraph reasoning[Reasoning / review / judge tier — 11 slots]
      DS[kanari/deepseek-v4.1-flash-1214]
      PM[product-manager]
      SA[system-analyst]
      AR[software-architect]
      QA[quality-analyst · cross-model reviewer]
      SE[security-engineer · cross-model reviewer]
      SM[scrum-master]
      CO[council]
      LN[learner]
      DO[design-orchestrator]
      BU[build]
    end
    subgraph exec[Executor tier — 4 slots]
      GLM[sumopod/glm-5.3-flash]
      DEV[developer]
      OPS[devops-engineer]
      FX[fixer]
      OB[observer]
    end
    subgraph look[Lookup tier — 5 slots]
      QW[kanari/qwen4-35b-a3b]
      EX[explorer]
      LB[librarian]
      PL[plan]
      GE[general]
      EXP[explore]
    end
    subgraph fb[Fallback]
      KFB[kanari/glm-5.3-flash]
    end

    O -->|delegates plan| DS
    DS -->|produces plan| O
    O -->|delegates build| GLM
    GLM -->|produces code| O
    O -->|delegates review| QA
    QA -->|judge + review verdict| O
    O -->|cheap lookup| QW
    GLM -. quota error, explicit re-dispatch .-> KFB

    style DS fill:#e8f0fe
    style GLM fill:#e6f4ea
    style QW fill:#fff4e5
    style KFB fill:#fce8e6
```

**Cross-model rule:** reviewers/judge (`quality-analyst`, `security-engineer`, `software-architect`) must not run on the executor model. With 2 providers: executor = `sumopod/glm-5.3-flash`, reviewer/judge = `kanari/deepseek-v4.1-flash-1214` — separation holds at provider level. Judge and reviewer share one model, so a strict judge ≠ reviewer split is not possible (see Known Limitation above).
