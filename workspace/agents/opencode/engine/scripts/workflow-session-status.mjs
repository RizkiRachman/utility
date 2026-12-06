#!/usr/bin/env node
// Redacted session-envelope status for agents whose tool surface does not
// include workflow_session_status (a session started before the workflow-guard
// MCP server was registered keeps its original tool schemas until a full
// restart). Uses the guard's own report builder so the CLI, MCP tool and
// plugin tool cannot drift. Prints counts, integrity hashes and flags only:
// no file contents, paths or audit lines.
import { sessionStatusReport } from "../plugins/opencode-workflow-guard/guard.js";

const report = sessionStatusReport(process.env.WORKFLOW_SESSION_DIR || process.cwd());
if (!report.contract_present) {
  process.stderr.write(
    "workflow-session-status: no active session contract found. Checked, in order: " +
    "WORKFLOW_SESSION_DIR; OPENCODE_SESSION_ID resolved under WORKFLOW_SESSION_ROOT; " +
    "cwd ancestry; the legacy <cwd>/session layout. " +
    "Set WORKFLOW_SESSION_DIR to your session envelope directory and rerun, or run from inside it. " +
    "Refusing to report an empty envelope as healthy.\n"
  );
  process.exit(1);
}
if (!report.contract_valid) {
  process.stderr.write(
    'workflow-session-status: contract.json is present but invalid JSON. ' +
    'Refusing to report a corrupt envelope as healthy.\n'
  );
  process.exit(1);
}
process.stdout.write(JSON.stringify(report, null, 2) + "\n");
