<!-- omit from toc -->
# Opencode Workflow

Two views of the stack: how the offline package store becomes a running container, and how a task moves through the gated orchestration state machine. Gitea renders both Mermaid blocks inline.

## Build to runtime

The offline store is the lockfile: populate-preinstall resolves the latest versions at populate time, fetches them, prunes older copies, and records the result in `versions.lock`. Re-running populate is the update-everything action; between populate runs, builds stay frozen at whichever snapshot the store holds.

```mermaid
flowchart TB
    subgraph POP["populate-preinstall.sh"]
        direction TB
        P1["cert probe<br/>certs/detect-zscaler.sh"] --> P2["CA trust<br/>certs/ + update-ca-certificates"]
        P2 --> P3["resolve latest<br/>npm / PyPI / GitHub API"]
        P3 --> P4["fetch + prune<br/>version-aware guards"]
        P4 --> P5["write versions.lock<br/>audit manifest"]
    end

    subgraph STORE["pre-installer store (gitignored, portable)"]
        direction LR
        S1["npm"]
        S2["pip"]
        S3["bin"]
        S4["apt"]
        S5["git"]
        S6["dist"]
    end

    subgraph BUILD["docker build"]
        direction TB
        B1["store-first install<br/>single-match globs"] --> B2["network fallback<br/>@latest when ARG empty"]
        B2 --> B3["arch from TARGETARCH<br/>OPENCODE_ARCH optional override"]
    end

    subgraph RUN["runtime container"]
        direction TB
        R1["opencode engine<br/>17 agents / 47 skills"]
        R1 --> R2["lean-ctx"]
        R1 --> R3["context7"]
        R1 --> R4["codebase-memory-mcp<br/>code graph"]
        R1 --> R5["firecrawl plugin"]
    end

    P5 --> S1
    STORE --> B1
    B3 --> R1
```

## Orchestration workflow

Every task follows the full state machine; task size, urgency, or a task-class label never skips a state, score gate, review, or completion gate. Each scored phase runs rule checks first, then an LLM judge, then a combined verdict. A score of 70 or above passes, 50-69 retries with feedback, and below 50 (or three exhausted retries) blocks.

The workflow guard makes the phase boundary mechanical: host edit/write/patch calls and recognized shell mutations are allowed only in `EXECUTE`. MCP mutations follow their explicit `mutating_allowed_states` allowlist, and unknown non-read tools are denied outside `EXECUTE`. A denial requires completing the named transition or score gate; do not retry through a different tool or shell form. `BLOCKED` requires user intervention and resumes only through a permitted, audited transition.

```mermaid
stateDiagram-v2
    direction LR
    [*] --> INIT
    INIT --> PLAN
    PLAN --> PLAN_SCORED
    PLAN_SCORED --> EXECUTE : score >= 70
    EXECUTE --> EXECUTE_SCORED
    EXECUTE_SCORED --> REVIEW : score >= 70
    REVIEW --> REVIEW_SCORED
    REVIEW_SCORED --> COMPLETE : score >= 70
    COMPLETE --> [*]
    COMPLETE --> INIT : audited continuation (user override)

    PLAN_SCORED --> BLOCKED : score < 50
    EXECUTE_SCORED --> BLOCKED : score < 50
    REVIEW_SCORED --> BLOCKED : score < 50
    PLAN_SCORED --> EXECUTE : retry 50-69 (max 3)
    EXECUTE_SCORED --> EXECUTE : retry 50-69 (max 3)
    REVIEW_SCORED --> REVIEW : retry 50-69 (max 3)
    BLOCKED --> INIT : user override (new task)
    BLOCKED --> PLAN : user override (resume planning)
    BLOCKED --> EXECUTE : user override (resume execution)
    BLOCKED --> REVIEW : user override (resume review)

    note right of PLAN_SCORED
        Scoring tiers per transition:
        1. rule-based checks (deductions)
        2. LLM-as-judge (0-100)
        3. combined verdict: >= 70 PASS
    end note
```

Source edits and recognized shell mutations are policy-gated to `EXECUTE`;
planning and review agents remain read-only. Explicit MCP mutation allowlists
support workflow persistence without opening alternate source-edit paths.
Task class changes supplemental evidence only and cannot bypass this state
machine.
## Per-tab orchestration envelopes

An OpenCode tab owns one orchestration envelope. The guard reads the active `sessionID` and `parentID` from the hook event or the `get_session_id` tool context and publishes them to the process environment before any policy check. Every enforcement layer then resolves the same directory: `<root>/<parent>/<tab>/`. A missing contract resolves to INIT, so a new tab can bootstrap without unlocking an existing envelope.

The first tool event creates a missing envelope from the engine templates. Later starts refresh `rules.json` and the contract schema when the engine changes. Live contract state and the state log are never replaced.

Sibling envelopes are listable but closed. The guard rejects any path, glob or shell argument that names another tab id. The check is token based, so it needs no index of other tabs and no host-specific name. Child tabs nest under the parent id in the runtime context.