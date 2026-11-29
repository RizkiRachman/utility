/**
 * opencode-cbmcp - arms the codebase-memory-mcp session hooks.
 *
 * Conventional entrypoint for OpenCode v2: `index.ts` next to a
 * `package.json` with `name` + `exports["."]`, so the plugin directory
 * resolves without a build step (a bare cbm-augment.ts file is not
 * resolvable by OpenCode v2). Zero import statements on purpose: the file
 * must load with no module resolution and no dependencies, and every path
 * is best-effort - a failing heartbeat never throws into the host. A
 * plugin load failure is silent and non-blocking by design; it is detected
 * through the missing cbmcp_armed row in session/tool-audit.jsonl plus the
 * boot asset checks (check-plugin-registration.sh, mcp_check_assets).
 *
 * Zero imports is a KEEP, and the blocker is concrete: a static ESM import
 * of node:fs throws at module load wherever node builtins are absent,
 * turning a degraded heartbeat into a failed plugin load so the hooks
 * never arm. The production host is Bun, where global require exists; a
 * dynamic import() would add async plumbing to a diagnostic-only
 * heartbeat.
 *
 * Hooks (best-effort against the OpenCode v2 hook API; exact event names
 * are unverified here because no bun runtime is available in this sandbox,
 * and registration failures are swallowed by the guards below):
 * - ctx.session.hook("compaction"): the extension point where graph context
 *   can be re-injected after a context compaction; records one audit row.
 * - ctx.tool.hook("execute.after"): proves the tool hook bus armed; writes
 *   one cbmcp_tools_verified row on the first tool completion, then stays
 *   silent so the audit ledger does not grow per tool call.
 *
 * The codebase-memory-mcp MCP server itself is wired in
 * config/opencode.json (.mcp.servers); plugins never register MCP servers.
 */
type FsLike = {
  appendFileSync: (path: string, data: string) => void;
  mkdirSync: (path: string, options?: Record<string, unknown>) => void;
  readFileSync: (path: string, options?: Record<string, unknown>) => string | Buffer;
};
type PathLike = {
  join: (...parts: string[]) => string;
};

const auditRow = (directory: unknown, op: string): void => {
  try {
    // No imports: require is reachable as a global in the Bun runtime that
    // hosts OpenCode v2 (node:fs/path need no install). Any other runtime
    // degrades to a no-op heartbeat.
    const req = (globalThis as {
      require?: ((id: string) => unknown) | undefined;
      process?: { cwd?: () => string };
    }).require;
    if (typeof req !== "function") return;
    const fs = req("node:fs") as FsLike;
    const path = req("node:path") as PathLike;
    if (!fs?.appendFileSync || !path?.join) return;
    const host = (globalThis as { process?: { cwd?: () => string } }).process;
    const dir =
      typeof directory === "string" && directory.length > 0
        ? directory
        : typeof host?.cwd === "function"
          ? host.cwd()
          : ".";
    const sessionDir = path.join(dir, "session");
    fs.mkdirSync(sessionDir, { recursive: true });
    let sessionId: string | null = null;
    try {
      const raw = fs.readFileSync(path.join(sessionDir, "contract.json"), "utf8");
      const contract = JSON.parse(String(raw)) as { session?: { task_id?: string } };
      sessionId = contract?.session?.task_id ?? null;
    } catch {
      // No contract yet: the heartbeat still records.
    }
    fs.appendFileSync(
      path.join(sessionDir, "tool-audit.jsonl"),
      `${JSON.stringify({ ts: new Date().toISOString(), op, session_id: sessionId })}\n`,
    );
  } catch {
    // Best effort: hooks still arm when the audit write fails.
  }
};

export default {
  id: "cbmcp",
  async setup(ctx: unknown) {
    const host = ctx as {
      location?: { directory?: string };
      session?: { hook?: (name: string, cb: (event?: unknown) => Promise<void> | void) => Promise<unknown> };
      tool?: { hook?: (name: string, cb: (event?: unknown) => Promise<void> | void) => Promise<unknown> };
    } | undefined;
    const directory = host?.location?.directory;
    // One-time proof setup ran: registration files alone cannot distinguish
    // an armed hook from a setup() that silently returned.
    auditRow(directory, "cbmcp_armed");
    try {
      if (host?.session && typeof host.session.hook === "function") {
        await host.session.hook("compaction", async () => {
          auditRow(directory, "cbmcp_compaction");
        });
      }
    } catch {
      // Non-fatal: the compaction heartbeat is optional.
    }
    try {
      if (host?.tool && typeof host.tool.hook === "function") {
        let verified = false;
        await host.tool.hook("execute.after", async () => {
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
