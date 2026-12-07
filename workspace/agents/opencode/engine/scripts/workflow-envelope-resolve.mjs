#!/usr/bin/env node
// workflow-envelope-resolve.mjs - print the resolved envelope contract path.
// Reads no rules, writes no audits: a thin adapter over the guard's own
// resolveSessionLayout so the shell controller and the hook share one
// resolver (T41 pins parity). The caller supplies the base directory.
import { resolveSessionLayout } from "../plugins/opencode-workflow-guard/guard.js";

const base = process.argv[2] || process.cwd();
const layout = resolveSessionLayout(base);
process.stdout.write(layout.contract + "\n");
