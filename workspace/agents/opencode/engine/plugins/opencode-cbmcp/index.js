/**
 * opencode-cbmcp - arms the codebase-memory-mcp session hooks.
 *
 * Conventional entrypoint for OpenCode v2: an `index.js` next to a
 * `package.json` with `name` + `exports["."]`, so the plugin directory
 * resolves without a build step. Plain JavaScript with static ESM
 * imports, mirroring the proven opencode-workflow-guard layout. The
 * previous index.ts variant loaded as a module but its global-`require`
 * probe found no `require` in the host's ESM scope, so every heartbeat
 * degraded to a no-op and no cbmcp_armed row ever landed in the resolved
 * envelope's tool-audit.jsonl. Static `node:fs`/`node:path` imports are
 * proven safe in the same host by the workflow guard.
 *
 * Every path is best-effort: a failing heartbeat never throws into the
 * host. A silent plugin load failure is detected through the missing
 * cbmcp_armed row in session/tool-audit.jsonl plus the boot asset checks
 * (check-plugin-registration.sh, mcp_check_assets).
 *
 * Hooks (best-effort against the OpenCode v2 hook API; registration
 * failures are swallowed by the guards below):
 * - ctx.session.hook("compaction"): the extension point where graph
 *   context can be re-injected after a context compaction; records one
 *   audit row.
 * - ctx.tool.hook("execute.after"): proves the tool hook bus armed;
 *   writes one cbmcp_tools_verified row on the first tool completion,
 *   then stays silent so the audit ledger does not grow per tool call.
 *
 * The codebase-memory-mcp MCP server itself is wired in
 * config/opencode.json (.mcp.servers); plugins never register MCP servers.
 */
import { appendFileSync, mkdirSync, readFileSync } from "node:fs";
import { dirname } from "node:path";
import { resolveSessionLayout } from "../opencode-workflow-guard/guard.js";

const auditRow = (directory, op) => {
  try {
    const dir =
      typeof directory === "string" && directory.length > 0
        ? directory
        : process.cwd();
    const layout = resolveSessionLayout(dir, { writeContext: true });
    mkdirSync(dirname(layout.audit), { recursive: true });
    let sessionId = null;
    try {
      const raw = readFileSync(layout.contract, "utf8");
      sessionId = JSON.parse(String(raw))?.session?.task_id ?? null;
    } catch {
      // No contract yet: the heartbeat still records.
    }
    appendFileSync(
      layout.audit,
      `${JSON.stringify({ ts: new Date().toISOString(), op, session_id: sessionId })}\n`,
    );
  } catch {
    // Best effort: hooks still arm when the audit write fails.
  }
};

const v2 = {
  id: "cbmcp",
  async setup(ctx) {
    const directory = ctx?.location?.directory;
    // One-time proof setup ran: registration files alone cannot
    // distinguish an armed hook from a setup() that silently returned.
    auditRow(directory, "cbmcp_armed");
    try {
      if (ctx?.session && typeof ctx.session.hook === "function") {
        await ctx.session.hook("compaction", async () => {
          auditRow(directory, "cbmcp_compaction");
        });
      }
    } catch {
      // Non-fatal: the compaction heartbeat is optional.
    }
    try {
      if (ctx?.tool && typeof ctx.tool.hook === "function") {
        let verified = false;
        await ctx.tool.hook("execute.after", async () => {
          if (verified) return;
          verified = true;
          auditRow(directory, "cbmcp_tools_verified");
        });
      }
    } catch {
      // Non-fatal: the tool heartbeat is optional.
    }
  },
};

export default v2;
