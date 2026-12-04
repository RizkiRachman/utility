import { appendFileSync, mkdirSync, readFileSync } from "node:fs";
import { dirname } from "node:path";
import { guardTool, resolveSessionLayout, toolCompleted } from "./guard.js";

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
    await ctx.tool.hook("execute.before", async (event) => {
      await guardTool(directory, event.tool, event.args ?? event.input ?? {});
    });
    await ctx.tool.hook("execute.after", async (event) => {
      await toolCompleted(directory, event.tool, event.args ?? event.input ?? {}, event.status || "completed");
    });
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
