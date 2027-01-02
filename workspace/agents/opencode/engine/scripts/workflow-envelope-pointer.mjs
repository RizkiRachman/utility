#!/usr/bin/env node
// scripts/workflow-envelope-pointer.mjs — engine entrypoint; the implementation lives in the
// workflow-guard plugin (plugins/opencode-workflow-guard/scripts/workflow-envelope-pointer.mjs).
import { existsSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const candidates = [
  process.env.WF_PLUGIN_DIR,
  resolve(here, "..", "plugins", "opencode-workflow-guard"),
  resolve(here, ".."),
  "/opt/engine/plugins/opencode-workflow-guard",
];
const plugin = candidates.find(
  (c) => c && existsSync(join(c, "api.sh")) && existsSync(join(c, "contract", "contract.schema.json"))
);
if (!plugin) {
  process.stderr.write("workflow-guard plugin not found\n");
  process.exit(1);
}
const impl = join(plugin, "scripts", "workflow-envelope-pointer.mjs");
try {
  execFileSync(process.execPath, [impl, ...process.argv.slice(2)], {
    stdio: "inherit",
    env: { ...process.env, _WF_SHIM_ENGINE_ROOT: process.env._WF_SHIM_ENGINE_ROOT || resolve(here, "..") },
  });
} catch (e) {
  process.exit(e.status === null || e.status === undefined ? 1 : e.status);
}
