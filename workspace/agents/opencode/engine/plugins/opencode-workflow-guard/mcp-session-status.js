#!/usr/bin/env node
// MCP fallback for the workflow-guard session verification tool.
import { createInterface } from "node:readline";
import { sessionStatusReport } from "./guard.js";

const send = (msg) => process.stdout.write(JSON.stringify(msg) + "\n");
const TOOL = {
  name: "workflow_session_status",
  description: "Session verification: state, counts, integrity hashes, blocker flag, and this session's private sandbox directory when runtime identity is available.",
  inputSchema: { type: "object", properties: {}, additionalProperties: false },
};

createInterface({ input: process.stdin, terminal: false }).on("line", (line) => {
  let msg;
  try { msg = JSON.parse(line); } catch { return; }
  const id = msg.id;
  switch (msg.method) {
    case "initialize":
      send({ jsonrpc: "2.0", id, result: {
        protocolVersion: "2024-11-05",
        capabilities: { tools: {} },
        serverInfo: { name: "workflow-guard", version: "1.0.0" },
      } });
      break;
    case "tools/list":
      send({ jsonrpc: "2.0", id, result: { tools: [TOOL] } });
      break;
    case "tools/call":
      if (msg.params?.name !== TOOL.name) {
        send({ jsonrpc: "2.0", id, error: { code: -32602, message: "unknown tool" } });
        break;
      }
      try {
        const report = sessionStatusReport(process.env.WORKFLOW_SESSION_DIR || process.cwd());
        send({ jsonrpc: "2.0", id, result: {
          content: [{ type: "text", text: JSON.stringify(report, null, 2) }],
        } });
      } catch (error) {
        send({ jsonrpc: "2.0", id, result: {
          content: [{ type: "text", text: String(error?.message || error) }],
          isError: true,
        } });
      }
      break;
    case "notifications/initialized":
      break;
    default:
      if (id !== undefined) {
        send({ jsonrpc: "2.0", id, error: { code: -32601, message: "method not found" } });
      }
  }
});
