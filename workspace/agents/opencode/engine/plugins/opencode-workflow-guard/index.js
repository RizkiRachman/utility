import { appendFileSync, mkdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import { adoptParentMetadata, adoptSessionIdentity, ensureEnvelope, guardTool, resolveSessionLayout, scopeShellCwd, toolCompleted, sessionStatusReport } from "./guard.js";

// Engine selection (A/B). WORKFLOW_ENGINE=wf routes the before-tool decision to
// the bash engine (wf check); anything else, and any failure inside it, runs
// the legacy guard. Default stays legacy until the cutover.
const wfEnginePath = () => join(dirname(fileURLToPath(import.meta.url)), "wf");
const wfEngineTarget = (args) =>
  String(args?.command ?? args?.filePath ?? args?.file ?? args?.path ?? "").slice(0, 2000);
const guardToolByEngine = async (directory, tool, args = {}) => {
  if (process.env.WORKFLOW_ENGINE !== "wf") return guardTool(directory, tool, args);
  let decision = null;
  try {
    const run = spawnSync("bash", [wfEnginePath(), "check", "--tool", String(tool), "--target", wfEngineTarget(args)], {
      encoding: "utf8",
      env: { ...process.env, WF_STATE_DIR: process.env.WF_STATE_DIR || join(directory || process.cwd(), "session") },
    });
    decision = JSON.parse(String(run.stdout || ""));
  } catch {
    // A broken or missing engine never weakens the guard: fall back to legacy.
    return guardTool(directory, tool, args);
  }
  if (decision && decision.allow === false) {
    throw new Error(`WorkflowPolicy: ${decision.code} - ${decision.message}${decision.fix ? ` (${decision.fix})` : ""}`);
  }
};

const isIdentityBootstrapTool = (tool) =>
  /(?:^|[./])get_session_id$/.test(typeof tool === "string" ? tool : "");
const requireSessionIdentity = (adopted, tool) => {
  if (adopted.ok || isIdentityBootstrapTool(tool)) return;
  throw new Error(
    "Workflow guard: runtime session identity is unavailable. Call get_session_id before other tools; if it cannot return an identity, stop and ask the host to initialize the session.",
  );
};

const v2 = {
  id: "workflow-guard",
  async setup(ctx) {
    if (!ctx.tool || typeof ctx.tool.hook !== "function") return;
    const directory = ctx.location?.directory || process.cwd();
    const setupIdentity = adoptSessionIdentity(ctx);
    let layout = null;
    // One-time proof setup ran: registration files alone cannot distinguish an
    // armed hook from a setup() that silently returned.
    try {
      // The heartbeat follows the session-envelope resolution chain (G0) so it
      // lands inside the resolved session dir, where the controller's
      // liveness check reads it.
      if (setupIdentity.ok) {
        layout = resolveSessionLayout(directory, { writeContext: true });
        mkdirSync(dirname(layout.audit), { recursive: true });
        let session_id = null;
        try { session_id = JSON.parse(readFileSync(layout.contract, "utf8")).session?.task_id || null; } catch { /* no contract yet */ }
        appendFileSync(layout.audit,
          JSON.stringify({ ts: new Date().toISOString(), op: "guard_armed", pid: process.pid, session_id }) + "\n");
      }
    } catch { /* best effort: hooks still arm */ }
    // A failed tool registration must leave a trace: otherwise the guard
    // denies with a tool name the agent cannot call and there is no log.
    const reportToolFailure = (name, error) => {
      if (!layout) {
        console.error(`Workflow guard: failed to register ${name}: ${String(error?.message || error)}`);
        return;
      }
      try {
        appendFileSync(layout.audit,
          JSON.stringify({ ts: new Date().toISOString(), op: "tool_registration_failed",
            tool: name, error: String(error?.message || error) }) + "\n");
      } catch { /* audit unwritable: hooks stay armed */ }
    };
    // Arm hooks first: a partial host exposing transform but not the editor
    // methods must never leave the guard silently unarmed.
    await ctx.tool.hook("execute.before", async (event) => {
      // Publish runtime identity before any policy decision so every layer
      // resolves the same per-session envelope.
      const adopted = adoptSessionIdentity(event);
      requireSessionIdentity(adopted, event.tool);
      if (!adopted.ok) return;
      if (adopted.ok && !adopted.parentID && ctx.session?.get) {
        // The hook event carries only sessionID. The host SDK is the
        // authoritative source for parentID; resolve it before the envelope
        // is created so child sessions nest under their parent.
        try {
          const session = await ctx.session.get({ sessionID: adopted.sessionID });
          adoptParentMetadata(session?.parentID);
        } catch { /* host cannot resolve parent: keep the flat layout */ }
      }
      ensureEnvelope(directory);
      await guardToolByEngine(directory, event.tool, event.args ?? event.input ?? {});
      scopeShellCwd(directory, event.tool, event);
    });
    await ctx.tool.hook("execute.after", async (event) => {
      await toolCompleted(directory, event.tool, event.args ?? event.input ?? {}, event.status || "completed");
    });

    // The only sanctioned way for an agent to inspect session state: a
    // redacted report (counts, integrity hashes, flags). No input path, so
    // path traversal cannot surface file contents or audit lines.
    if (typeof ctx.tool.transform === "function") {
      try {
        await ctx.tool.transform((editor) => {
          if (typeof editor.add !== "function") return;
          const tool = {
            name: "session_status",
            description: "Session verification: state, counts, integrity hashes, blocker flag, and this session's private sandbox directory.",
            input: { type: "object", properties: {}, additionalProperties: false },
            async execute() {
              return { content: JSON.stringify(sessionStatusReport(directory), null, 2) };
            },
          };
          if (typeof editor.namespace === "function") {
            editor.namespace({ name: "workflow", description: "Workflow guard verification" });
            tool.options = { namespace: "workflow" };
          }
          editor.add(tool);
        });
      } catch (error) {
        reportToolFailure("session_status", error);
      }
    }

    // Option 1: a call-only custom tool that returns the current session
    // identity on demand. No per-turn context bloat, preserves the prompt
    // cache, and does not depend on the user to supply a session id. Its own
    // transform keeps it un-namespaced as `get_session_id`.
    if (typeof ctx.tool.transform === "function") {
      try {
        await ctx.tool.transform((editor) => {
          if (typeof editor.add !== "function") return;
          editor.add({
            name: "get_session_id",
            description: "Return the current session identity (sessionID, parentID, messageID, agent, directory) so an agent can bootstrap the workflow envelope without asking the user. The worktree key is reserved and null on hosts that do not expose one. Call only when needed.",
            input: { type: "object", properties: {}, additionalProperties: false },
            async execute(_input, context) {
              const c = context || {};
              // Tool context is authoritative when the hook event omits the id.
              const adopted = adoptSessionIdentity(c);
              if (!adopted.ok) {
                return { content: JSON.stringify({ ok: false, error: adopted.error }) };
              }
              if (!adopted.parentID && ctx.session?.get) {
                try {
                  const session = await ctx.session.get({ sessionID: adopted.sessionID });
                  if (adoptParentMetadata(session?.parentID)) adopted.parentID = session.parentID;
                } catch { /* optional host metadata */ }
              }
              return { content: JSON.stringify({
                ok: true,
                sessionID: adopted.sessionID,
                parentID: adopted.parentID,
                messageID: c.messageID ?? null,
                agent: c.agent ?? null,
                directory,
                // V2 tool context has no worktree field; keep the key for contract compatibility.
                worktree: c.worktree ?? null,
              }, null, 2) };
            },
          });
        });
      } catch (error) {
        reportToolFailure("get_session_id", error);
      }
    }
  },
};

const server = async ({ directory } = {}) => ({
  "tool.execute.before": async (input, output) => {
    const adopted = adoptSessionIdentity(input);
    requireSessionIdentity(adopted, input.tool);
    if (!adopted.ok) return;
    ensureEnvelope(directory || process.cwd());
    await guardToolByEngine(directory || process.cwd(), input.tool, output?.args ?? {});
    scopeShellCwd(directory || process.cwd(), input.tool, output);
  },
  "tool.execute.after": async (input, output) => {
    await toolCompleted(directory || process.cwd(), input.tool, output?.args ?? {}, output?.status || "completed");
  },
});

export { v2, server };
export default { ...v2, server };
