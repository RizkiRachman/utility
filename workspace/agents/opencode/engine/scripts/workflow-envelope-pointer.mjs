#!/usr/bin/env node
// workflow-envelope-pointer.mjs - emit a lean-ctx recovery pointer for the
// resolved envelope. Pointer only: no payload files, no writes. Resolvers
// never call this; it is the agent-side cold fallback after G0.
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { dirname } from "node:path";
import { resolveSessionLayout } from "../plugins/opencode-workflow-guard/guard.js";

const base = process.argv[2] || process.cwd();
const layout = resolveSessionLayout(base);
const raw = readFileSync(layout.contract);
const meta = JSON.parse(String(raw));
const boot = meta.session_bootstrap || {};
const sha = createHash("sha256").update(raw).digest("hex").slice(0, 12);
const pointer = {
  key: `workflow-envelope:${process.env.WORKFLOW_PROJECT || "workspace"}:${boot.ses_id || meta.session?.task_id || "unknown"}`,
  dir: dirname(layout.contract),
  parent_id: boot.parent_id ?? null,
  contract_sha256_12: sha,
  ts: new Date().toISOString(),
};
process.stdout.write(JSON.stringify(pointer) + "\n");
