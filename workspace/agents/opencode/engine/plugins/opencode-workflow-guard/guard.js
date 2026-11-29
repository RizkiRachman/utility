import { basename, dirname, join, resolve } from "node:path";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, appendFileSync, realpathSync } from "node:fs";
import { spawnSync } from "node:child_process";

// Match on name tokens, never exact names: MCP hosts prefix tools with a
// server name (server_ctx_shell, server_ctx_patch). No host is special-cased.
const toolParts = (tool) => String(tool || "").toLowerCase().split(/[^a-z0-9]+/);
const isShellTool = (tool) => toolParts(tool).some((p) => p === "bash" || p === "shell");
const isDelegateTool = (tool) => toolParts(tool).some((p) => p === "task" || p === "subagent");
const isGuardedTool = (tool) => toolParts(tool).some((p) => p === "edit" || p === "write" || p === "patch");
// State-writing MCP tools (ADR, knowledge, index, session). Read tools such as
// recall/search/query never match; no host prefix is hard-coded.
const MUTATING_TOKENS = new Set(["manage_adr", "upsert", "delete", "remove", "remember", "forget", "save", "index", "ingest"]);
const isMutatingMcpTool = (tool) => {
  const raw = String(tool || "").toLowerCase();
  return [...MUTATING_TOKENS].some((t) => t.includes("_") ? raw.includes(t) : toolParts(raw).includes(t));
};
const targetsOf = (args) => [...new Set([
  args.filePath, args.file_path, args.path, args.file, args.filename, args.target,
  ...(Array.isArray(args.paths) ? args.paths : []),
  ...(Array.isArray(args.files) ? args.files : []),
  ...(Array.isArray(args.targets) ? args.targets : []),
].filter((v) => typeof v === "string" && v))];
const targetOf = (args) => targetsOf(args)[0] || null;
const AUDIT = "session/tool-audit.jsonl";
const CONTROLLER = process.env.WORKFLOW_CONTROLLER || "/opt/engine/scripts/workflow-controller.sh";
const RULES = process.env.RULES_FILE || "/opt/engine/rules/rules.json";
const DEFAULT_PROTECTED = ["contract.json", ".env", "opencode.json", ".session/", "workflow-audit.jsonl", "tool-audit.jsonl", "scores.jsonl", "loop-state.json"];
let PROTECTED = DEFAULT_PROTECTED;
try {
  const e = JSON.parse(readFileSync(RULES, "utf8")).enforcement || {};
  PROTECTED = [...new Set([...DEFAULT_PROTECTED, ...(e.shell_policy?.protected_patterns || []), ...(e.retrieval_and_kg_policy?.protected_paths || [])])];
} catch { /* defaults keep the fallback armed when rules.json is unavailable */ }

function controllerEnv(base) {
  return { ...process.env, CONTRACT_FILE: join(base, "session", "contract.json") };
}

/** Invoke the central controller. A nonzero exit is a policy denial. */
function callController(base, flags) {
  if (!existsSync(CONTROLLER)) return null;
  for (let attempt = 0; attempt < 2; attempt++) {
    const r = spawnSync("bash", [CONTROLLER, ...flags], {
      env: controllerEnv(base), encoding: "utf8", timeout: 3000,
    });
    const timedOut = r.error?.code === "ETIMEDOUT";
    if (timedOut && attempt === 0) continue; // transient scheduler stall: retry once
    if (r.error || r.status !== 0) {
      const why = (r.stderr || "").trim() || (timedOut ? "controller timed out" : `${flags[0]} denied`);
      throw new Error(`WorkflowPolicy: ${why} (see session/workflow-audit.jsonl)`);
    }
    return r.stdout.trim();
  }
}

function agentOf(args) {
  return args.agent || args.subagent_type || args.agent_type || args.subagent || null;
}

function stableStringify(value) {
  if (value === undefined) return "null";
  if (Array.isArray(value)) return `[${value.map(stableStringify).join(",")}]`;
  if (value && typeof value === "object") {
    return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${stableStringify(value[key])}`).join(",")}}`;
  }
  return JSON.stringify(value);
}

function fallbackState(base) {
  const contract = join(base, "session", "contract.json");
  if (!existsSync(contract)) return "INIT";
  try { return JSON.parse(readFileSync(contract, "utf8")).state || "INIT"; }
  catch { return "UNKNOWN"; }
}

function fallbackProtectedTarget(target) {
  const resolved = resolve(String(target));
  let canonical = resolved;
  try { canonical = realpathSync.native(resolved); }
  catch {
    try { canonical = join(realpathSync.native(dirname(resolved)), basename(resolved)); } catch { /* use normalized path */ }
  }
  return PROTECTED.some((p) => canonical.includes(p)) || /(^|\/)\.session(\/|$)/.test(canonical);
}

/** Safety net when the deployed controller is absent (source checkout). */
function fallbackGate(base, tool, target) {
  const state = fallbackState(base);
  const entry = { ts: new Date().toISOString(), tool, state, target: target || null };
  try { appendFileSync(join(base, AUDIT), JSON.stringify(entry) + "\n"); } catch { /* best effort */ }
  if (state === "BLOCKED") throw new Error(`Workflow guard: contract state is BLOCKED; ${tool} disabled until user intervention.`);
  if (state === "UNKNOWN") throw new Error(`Workflow guard: contract unparseable; ${tool} blocked.`);
  if ((isGuardedTool(tool) || isMutatingMcpTool(tool)) && target && fallbackProtectedTarget(target)) {
    throw new Error("Workflow guard: direct write to a protected workflow artifact blocked");
  }
}

const WRITE_OPERATOR = /(>|>>|\bmv\b|\bcp\b|\btee\b|sed -i|--update-all|\brm\b|\bchmod\b|\bchown\b)/;
function fallbackShellWrite(cmd) {
  return WRITE_OPERATOR.test(cmd) && PROTECTED.some((p) => cmd.includes(p));
}

function gateToolAction(base, tool, args) {
  const targets = targetsOf(args);
  const flags = ["pre_tool_action", "--tool", tool];
  for (const t of targets) flags.push("--target", t);
  if (callController(base, flags) !== null) return;
  for (const t of (targets.length ? targets : [null])) fallbackGate(base, tool, t);
}

function auditCompletion(base, flags, tool, status) {
  if (callController(base, flags) !== null) return;
  try { appendFileSync(join(base, AUDIT), JSON.stringify({ ts: new Date().toISOString(), tool, status }) + "\n"); } catch { /* best effort */ }
}

export async function guardTool(directory, tool, args = {}) {
  const base = directory || process.cwd();

  // Shell writes to policy artifacts are denied by the central controller;
  // the inline check is a fallback when the deployed controller is absent.
  if (isShellTool(tool)) {
    const cmd = String(args.command || "");
    if (callController(base, ["pre_shell", "--command", cmd]) === null && fallbackShellWrite(cmd)) {
      throw new Error("WorkflowPolicy: shell write to a protected artifact is blocked; use transition.sh");
    }
    return;
  }

  // Delegation must be authorized by agent identity in the current state.
  if (isDelegateTool(tool)) {
    const agent = agentOf(args);
    if (!agent) throw new Error("WorkflowPolicy: delegation requires an agent identity");
    const attemptHash = createHash("sha256").update(stableStringify(args)).digest("hex");
    if (callController(base, ["pre_delegation", "--agent", agent, "--attempt-hash", attemptHash]) === null) fallbackGate(base, tool, agent);
    return;
  }

  if (isGuardedTool(tool) || isMutatingMcpTool(tool)) gateToolAction(base, tool, args);
}

export async function toolCompleted(directory, tool, args = {}, status = "completed") {
  const base = directory || process.cwd();
  if (isDelegateTool(tool)) {
    const agent = agentOf(args);
    if (agent) callController(base, ["post_delegation", "--agent", agent]);
  } else if (isShellTool(tool)) {
    auditCompletion(base, ["post_shell", "--command", String(args.command || "")], tool, status);
  } else if (isGuardedTool(tool) || isMutatingMcpTool(tool)) {
    auditCompletion(base, ["post_tool_action", "--tool", tool, "--status", status], tool, status);
  }
}

export { isShellTool, isDelegateTool, isGuardedTool, isMutatingMcpTool, targetOf, targetsOf };
