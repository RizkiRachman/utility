#!/usr/bin/env node
// Redacted session-envelope status for agents whose tool surface does not
// include workflow_session_status (a session started before the workflow-guard
// MCP server was registered keeps its original tool schemas until a full
// restart). Uses the guard's own report builder so the CLI, MCP tool and
// plugin tool cannot drift. Prints counts, integrity hashes and flags only:
// no file contents, paths or audit lines.
import { sessionStatusReport } from "../plugins/opencode-workflow-guard/guard.js";

const report = sessionStatusReport(process.env.WORKFLOW_SESSION_DIR || process.cwd());
process.stdout.write(JSON.stringify(report, null, 2) + "\n");
