/**
 * Workflow State Engine — State Machine Definition
 *
 * This file encodes the canonical state machine as TypeScript symbols,
 * enabling lean-ctx to index it as execution flows.
 *
 * State machine: INIT → PLAN → EXECUTE → REVIEW → COMPLETE
 * Any state → BLOCKED on escalation (score < 50 or max retries exhausted)
 */

// ---- State Enum ----
export const STATE_MACHINE_VERSION = "0.8.0";

export const STATES = [
  "INIT",
  "PLAN",
  "EXECUTE",
  "REVIEW",
  "COMPLETE",
  "BLOCKED",
] as const;

export type State = (typeof STATES)[number];

// ---- Transition Map ----
// Each entry: from → to with gate condition
export interface Transition {
  from: State;
  to: State;
  gate?: "always" | "score_ge_70" | "score_lt_50_or_retry_ge_3";
  description: string;
}

export const TRANSITIONS: Transition[] = [
  { from: "INIT",     to: "PLAN",     gate: "always",                     description: "Session created" },
  { from: "PLAN",     to: "EXECUTE",  gate: "score_ge_70",                description: "Plan scored ≥ 70 → execute" },
  { from: "EXECUTE",  to: "REVIEW",   gate: "score_ge_70",                description: "Implementation scored ≥ 70 → review" },
  { from: "REVIEW",   to: "COMPLETE", gate: "score_ge_70",                description: "Review scored ≥ 70 → complete" },
  // Escalation paths
  { from: "PLAN",     to: "BLOCKED",  gate: "score_lt_50_or_retry_ge_3", description: "Plan failed to pass scoring" },
  { from: "EXECUTE",  to: "BLOCKED",  gate: "score_lt_50_or_retry_ge_3", description: "Implementation failed to pass scoring" },
  { from: "REVIEW",   to: "BLOCKED",  gate: "score_lt_50_or_retry_ge_3", description: "Review failed to pass scoring" },
];

// ---- Forward Flow Path ----
// The happy path through the state machine
export const FORWARD_FLOW: State[] = [
  "INIT",
  "PLAN",
  "EXECUTE",
  "REVIEW",
  "COMPLETE",
];

// ---- Transition Validator ----
export function isValidTransition(from: State, to: State): boolean {
  return TRANSITIONS.some((t) => t.from === from && t.to === to);
}

export function getTransition(from: State): Transition[] {
  return TRANSITIONS.filter((t) => t.from === from);
}

// ---- Orchestrator Function ----
// Entry point for state machine orchestration.
// lean-ctx detects this as an execution flow process.

export interface OrchestrationContext {
  currentState: State;
  score: { combined: number };
  retry: { attempt: number };
}

function checkScoreGate(score: number): boolean {
  return score >= 70;
}

function checkEscalation(score: number, attempt: number): boolean {
  return score < 50 || attempt >= 3;
}

export function orchestrateTransition(ctx: OrchestrationContext): State {
  const { currentState, score, retry } = ctx;

  // Forward transitions
  if (currentState === "INIT") return "PLAN";

  // Plan scoring gate (the scored phase is the state itself)
  if (currentState === "PLAN") {
    if (checkEscalation(score.combined, retry.attempt)) return "BLOCKED";
    if (checkScoreGate(score.combined)) return "EXECUTE";
    return "BLOCKED";
  }

  // Execute scoring gate
  if (currentState === "EXECUTE") {
    if (checkEscalation(score.combined, retry.attempt)) return "BLOCKED";
    if (checkScoreGate(score.combined)) return "REVIEW";
    return "BLOCKED";
  }

  // Review scoring gate
  if (currentState === "REVIEW") {
    if (checkEscalation(score.combined, retry.attempt)) return "BLOCKED";
    if (checkScoreGate(score.combined)) return "COMPLETE";
    return "BLOCKED";
  }

  // Terminal states
  if (currentState === "COMPLETE") return "COMPLETE";
  if (currentState === "BLOCKED") return "BLOCKED";

  return "BLOCKED";
}
