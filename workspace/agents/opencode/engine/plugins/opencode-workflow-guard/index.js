import { appendFileSync, mkdirSync, readFileSync } from "node:fs";
import { dirname } from "node:path";
import { guardTool, resolveSessionLayout, toolCompleted, sessionStatusReport } from "./guard.js";

const v2 = {
  id: "workflow-guard",
  async setup(ctx) {
    if (!ctx.tool || typeof ctx.tool.hook !== "function") return;
    const directory = ctx.location?.directory || process.cwd();
    // One-time proof setup ran: registration files alone cannot distinguish an
    // armed hook from a setup() that silently returned.
    try {
      // The heartbeat follows the session-envelope resolution chain (G0) so it
      // lands inside the resolved session dir, where the controller's
      // liveness check reads it.
      const layout = resolveSessionLayout(directory);
      mkdirSync(dirname(layout.audit), { recursive: true });
      let session_id = null;
      try { session_id = JSON.parse(readFileSync(layout.contract, "utf8")).session?.task_id || null; } catch { /* no contract yet */ }
      appendFileSync(layout.audit,
        JSON.stringify({ ts: new Date().toISOString(), op: "guard_armed", pid: process.pid, session_id }) + "\n");
    } catch { /* best effort: hooks still arm */ }
    // Arm hooks first: a partial host exposing transform but not the editor
    // methods must never leave the guard silently unarmed.
    await ctx.tool.hook("execute.before", async (event) => {
      await guardTool(directory, event.tool, event.args ?? event.input ?? {});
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
            description: "Redacted session-envelope verification: state, counts, integrity hashes, blocker flag. No file contents or paths.",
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
      } catch { /* hooks remain armed; tool unavailable on this host */ }
    }
  },
};

const server = async ({ directory } = {}) => ({
  "tool.execute.before": async (input, output) => {
    await guardTool(directory || process.cwd(), input.tool, output?.args ?? {});
  },
  "tool.execute.after": async (input, output) => {
    await toolCompleted(directory || process.cwd(), input.tool, output?.args ?? {}, output?.status || "completed");
  },
});

export { v2, server };
export default { ...v2, server };
