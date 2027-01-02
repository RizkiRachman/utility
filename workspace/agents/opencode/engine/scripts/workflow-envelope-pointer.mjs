#!/usr/bin/env node
// scripts/workflow-envelope-pointer.mjs — engine entrypoint; the implementation lives in the
// workflow-guard plugin (resolved through lib/plugin-assets.sh).
import { dirname, join, resolve } from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const assets = resolve(here, "lib", "plugin-assets.sh");
let plugin = process.env.WF_PLUGIN_DIR || "";
if (!plugin) {
  try {
    plugin = execFileSync(
      "bash",
      ["-c", 'source "$1" && wf_plugin_dir', "_", assets],
      { encoding: "utf8" }
    ).trim();
  } catch {}
}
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
