import { basename, dirname, join, resolve, sep } from "node:path";
import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync, appendFileSync, realpathSync, statSync, writeFileSync, renameSync, unlinkSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { homedir } from "node:os";

// The plugin resolves its own assets first, so it works standalone as well as
// nested under engine/plugins/. Engine-relative paths are only a fallback.
const PLUGIN_DIR = dirname(fileURLToPath(import.meta.url));

// workflow-guard plugin.
//
// Matching semantics mirror scripts/lib/guard-matcher.sh (the canonical bash
// implementation). guard/hardening-corpus.sh pins bash/JS parity on a shared
// corpus; when you change one side, change both and extend the corpus.

// Match on name tokens, never exact names: MCP hosts prefix tools with a
// server name (server_ctx_shell, server_ctx_playbook). No host is special-cased.
const toolParts = (tool) => String(tool || "").toLowerCase().split(/[^a-z0-9]+/);
const nameTokens = (tool) => String(tool || "").toLowerCase().match(/[a-z0-9_]+/g) || [];
const isShellTool = (tool) => toolParts(tool).some((p) => p === "bash" || p === "shell");
const isDelegateTool = (tool) => toolParts(tool).some((p) => p === "task" || p === "subagent");
const isGuardedTool = (tool) => toolParts(tool).some((p) => p === "edit" || p === "write" || p === "patch");

// ── Policy (loaded once; defaults keep the guard armed without rules.json) ──
const DEFAULT_PROTECTED = [".session-owner", "contract.json*", ".env", "!.env.example", ".env*", "opencode.json",
  ".session/", "session/", "sandbox/session/", "workflow-audit.jsonl", "tool-audit.jsonl", "scores.jsonl",
  "loop-state.json", "rules/"];
const DEFAULT_OVERRIDES = { index_status: "read", index_repository: "mutate", remember: "mutate",
  forget: "mutate", recall: "read", search: "read", list: "read", check_index_coverage: "read",
  get_session_id: "read" };
const DEFAULT_SUFFIXES = ["status", "list", "get", "info", "stats", "health", "search", "query",
  "trace", "read", "glob", "tree"];
const DEFAULT_MUTATING = ["manage_adr", "upsert", "delete", "remove", "remember", "forget", "save",
  "index", "ingest", "create", "update", "apply", "commit", "push", "sync", "reset", "set",
  "register", "import", "restore", "rename", "move"];
const MUTATING_INTERPRETERS = new Set(["python", "python2", "python3", "node", "nodejs", "ruby", "perl"]);
const DEFAULT_LANE = ["index_repository"];
const CONTROLLER = process.env.WORKFLOW_CONTROLLER || "/opt/engine/scripts/workflow-controller.sh";
const RULES = process.env.RULES_FILE
  || (existsSync(join(PLUGIN_DIR, "rules.json")) ? join(PLUGIN_DIR, "rules.json") : "/opt/engine/rules/rules.json");

// Envelope auto-bootstrap (G0). The first tool event creates the per-tab
// envelope from engine templates using the runtime id adopted by the hook.
const BOOTSTRAP_SCRIPT = process.env.SESSION_BOOTSTRAP_SCRIPT
  || join(dirname(CONTROLLER), "session-isolation-guard.sh");
const CONTRACT_RESTART_SCRIPT = process.env.CONTRACT_RESTART_SCRIPT
  || join(dirname(CONTROLLER), "contract-restart.sh");
const CONTRACT_RECOVER_SCRIPT = process.env.CONTRACT_RECOVER_SCRIPT
  || join(dirname(CONTROLLER), "contract-recover.sh");
const ENGINE_ROOT = dirname(dirname(BOOTSTRAP_SCRIPT));

/** Resolve an asset from the plugin dir first, then the engine tree. */
function pluginAsset(rel, engineRel) {
  const local = join(PLUGIN_DIR, rel);
  return existsSync(local) ? local : join(ENGINE_ROOT, engineRel);
}
/** Resolve an engine-owned asset first, then the plugin copy (standalone mode). */
function engineAsset(engineRel, rel) {
  const fromEngine = join(ENGINE_ROOT, engineRel);
  return existsSync(fromEngine) ? fromEngine : join(PLUGIN_DIR, rel);
}
const ENSURED = new Set();
const fileHash = (p) => {
  try { return createHash("sha256").update(readFileSync(p)).digest("hex"); }
  catch { return null; }
};

let POLICY = {
  protected: DEFAULT_PROTECTED,
  overrides: DEFAULT_OVERRIDES,
  suffixes: DEFAULT_SUFFIXES,
  mutating: DEFAULT_MUTATING,
  lane: DEFAULT_LANE,
  writeStates: [],
  mutatingStates: [],
  requireFullFlow: false,
};
try {
  const e = JSON.parse(readFileSync(RULES, "utf8")).enforcement || {};
  POLICY = {
    protected: [...new Set([...DEFAULT_PROTECTED,
      ...(e.shell_policy?.protected_patterns || []),
      ...(e.retrieval_and_kg_policy?.protected_paths || [])])],
    overrides: { ...DEFAULT_OVERRIDES, ...(e.retrieval_and_kg_policy?.tool_overrides || {}) },
    suffixes: [...new Set([...DEFAULT_SUFFIXES,
      ...(e.retrieval_and_kg_policy?.read_suffixes || [])])],
    mutating: [...new Set([...DEFAULT_MUTATING,
      ...(e.retrieval_and_kg_policy?.mutating_tool_tokens || [])])],
    lane: e.maintenance_lane?.allowed_tools?.length ? e.maintenance_lane.allowed_tools : DEFAULT_LANE,
    writeStates: e.flow_compliance?.write_allowed_states || [],
    mutatingStates: e.retrieval_and_kg_policy?.mutating_allowed_states || [],
    requireFullFlow: e.flow_compliance?.require_full_flow === true,
  };
} catch { /* defaults keep the fallback armed when rules.json is unavailable */ }

// ── Canonical matcher (mirror of guard-matcher.sh) ──────────────────────────
const trim = (s) => String(s).replace(/^\s+/, "").replace(/\s+$/, "");

export function splitSegments(cmd) {
  const out = [];
  let seg = "";
  let q = "";
  const s = String(cmd);
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (q) { seg += c; if (c === q) q = ""; continue; }
    if (c === "'" || c === '"') { q = c; seg += c; continue; }
    if (c === ";" || c === "|") {
      // A pipe only separates when it is not part of the >| no-clobber
      // redirect operator (previous char is >).
      if (c === "|" && s[i - 1] === ">") { seg += c; continue; }
      const t = trim(seg); if (t) out.push(t); seg = ""; continue;
    }
    if (c === "&") {
      if (s[i + 1] === "&") { const t = trim(seg); if (t) out.push(t); seg = ""; i++; continue; }
      seg += c; continue;
    }
    seg += c;
  }
  const t = trim(seg);
  if (t) out.push(t);
  return out;
}

export function redirectTargets(seg) {
  const out = [];
  const s = String(seg);
  let q = "";
  const collect = (start) => {
    let target = "";
    let iq = "";
    for (let i = start; i < s.length; i++) {
      const c = s[i];
      if (!target && !iq && /\s/.test(c)) continue;
      if (!iq && (c === "'" || c === '"')) { iq = c; continue; }
      if (iq) { if (c === iq) iq = ""; else target += c; continue; }
      if (/\s/.test(c)) break;
      target += c;
    }
    return target;
  };
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (q) { if (c === q) q = ""; continue; }
    if (c === "'" || c === '"') { q = c; continue; }
    if (c === ">") {
      let j = i + 1;
      if (s[j] === ">" || s[j] === "|") j++;
      else if (s[j] === "&" && /[0-9-]/.test(s[j + 1] || "")) { i = j + 1; continue; } // N>&M dup
      else if (s[j] === "&") j++;
      out.push(collect(j + 1));
      i = j;
      continue;
    }
    if (c === "&" && s[i + 1] === ">") {
      q = "";
      out.push(collect(i + 2));
      i++;
      continue;
    }
  }
  return out.filter((t) => t);
}

const GUARD_WRITERS = new Set(["mv", "cp", "tee", "rm", "chmod", "chown", "ln", "dd", "truncate",
  "install", "rsync", "touch", "shred"]);

export function writerCmd(seg) {
  const s = trim(String(seg));
  if (!s) return false;
  const first = trim(s.split(/\s+/)[0] || "").replace(/^.*\//, "");
  if (!first) return false;
  if (GUARD_WRITERS.has(first)) return true;
  if (["sed", "perl", "awk"].includes(first)) return /(^|\s)(-i(\.[^\s]*)?|-inplace)(\s|$)/.test(s);
  if (first === "ln") return /(^|\s)-sf(\s|$)/.test(s);
  if (first === "dd") return s.includes("of=");
  if (first === "curl") return /(^|\s)(-o|-O|--output)(\s|=|$)/.test(s);
  if (first === "wget") return /(^|\s)(-o|-O)(\s|=|$)/.test(s);
  if (first === "ast-grep") return /(^|\s)(-U|--update-all)(\s|$)/.test(s);
  return false;
}

export function isOpaque(cmd) {
  const s = String(cmd);
  return /(^|\s)(bash|sh|zsh|ksh|dash)\s+-c(\s|$)/.test(s)
    || /(^|\s)eval(\s|$)/.test(s)
    || /(^|\s)(python|python3|perl|ruby)\s+(-c|--eval)(\s|$)/.test(s)
    || /(^|\s)node\s+(-e|--eval)(\s|$)/.test(s);
}

const globToRe = (p) => new RegExp(
  "^" + [...p].map((c) => (c === "*" ? ".*" : c === "?" ? "." : c.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))).join("") + "$"
);

export function isProtectedPath(path, patterns = POLICY.protected) {
  if (!path) return true;
  let canonical = resolve(String(path));
  try { canonical = realpathSync.native(canonical); }
  catch {
    try { canonical = join(realpathSync.native(dirname(canonical)), basename(canonical)); }
    catch { /* normalized path is canonical enough */ }
  }
  const comps = canonical.split("/");
  for (const rawPat of patterns) {
    if (!rawPat) continue;
    // A leading ! negates the entry: a matching path is explicitly allowed.
    // Entries are evaluated in order; the first decisive match wins.
    const neg = rawPat.startsWith("!");
    const p = neg ? rawPat.slice(1) : rawPat;
    const decide = () => { if (neg) return false; return true; };
    if (p.endsWith("/")) {
      const pc = p.slice(0, -1).split("/");
      if (!pc.length) continue;
      for (let i = 0; i + pc.length <= comps.length; i++) {
        if (pc.every((x, j) => comps[i + j] === x)) return decide();
      }
    } else if (/[?*]/.test(p)) {
      const re = globToRe(p);
      for (const c of comps) if (re.test(c)) return decide();
    } else if (comps.includes(p)) return decide();
  }
  return false;
}

export function shellVerdict(cmd, patterns = POLICY.protected) {
  const s = String(cmd || "");
  if (!s) return "WF_MISSING_ARG";
  if (isOpaque(s)) {
    for (const p of patterns) {
      // Glob metacharacters are stripped for the substring probe: the opaque
      // fallback cannot glob, and "contract.json*" must still match text.
      const base = String(p || "").replace(/[*?]/g, "");
      if (base && s.includes(base)) return "WF_OPAQUE_SHELL";
    }
    return "WF_ALLOW";
  }
  for (const seg of splitSegments(s)) {
    for (const t of redirectTargets(seg)) {
      if (t === "/dev/null" || t.endsWith("/dev/null")) continue;
      if (isProtectedPath(t, patterns)) return "WF_REDIRECT_PROTECTED";
    }
    if (writerCmd(seg)) {
      const toks = seg.split(/\s+/);
      for (let k = 1; k < toks.length; k++) {
        let tok = toks[k];
        tok = tok.replace(/^of=/, "").replace(/^-o=/, "").replace(/^--output=/, "");
        if (/^-/.test(tok) || tok.includes("=")) continue;
        if (/^".*"$/.test(tok) || /^'.*'$/.test(tok)) tok = tok.slice(1, -1);
        if (!tok) continue;
        if (isProtectedPath(tok, patterns)) return "WF_SHELL_WRITE";
      }
    }
  }
  return "WF_ALLOW";
}

// ── Layered tool classification (mirror of guard_classify) ──────────────────
// Resolution order: explicit tool_overrides entry matched with token-boundary
// regex on the raw name (server prefixes and underscore joins must not hide
// the key), then read_suffixes on the final name segment, then a mutating
// token boundary-matched on the name or equality-matched on an action-like
// argument token; everything else is unclassified.
const boundaryRe = (key) => new RegExp(`(^|[^a-z0-9])${key}([^a-z0-9]|$)`);
export function classifyTool(tool, argTokens = [], policy = POLICY) {
  const raw = String(tool || "").toLowerCase();
  if (!raw) return "unclassified";
  const args = (argTokens || []).map((a) => String(a || "").toLowerCase());
  for (const [key, value] of Object.entries(policy.overrides || {})) {
    if (boundaryRe(key).test(raw) || args.includes(key.toLowerCase())) return value;
  }
  const segs = raw.split(/[^a-z0-9]+/).filter(Boolean);
  const last = segs[segs.length - 1] || "";
  if ((policy.suffixes || []).includes(last)) return "read";
  for (const m of policy.mutating || []) {
    if (boundaryRe(m).test(raw) || args.includes(m)) return "mutate";
  }
  return "unclassified";
}
// Back-compat alias (guard/retrieval-policy.sh and workflow/controller-integration.sh probe the mutation predicate by name).
const isMutatingMcpTool = (tool, argTokens) => classifyTool(tool, argTokens) === "mutate";
export function shellMutates(cmd, policy = POLICY) {
  const command = String(cmd || "");
  if (!command) return false;
  for (const segment of splitSegments(command)) {
    const first = segment.trim().split(/\s+/, 1)[0].split("/").pop();
    if (isOpaque(segment) || writerCmd(segment) || MUTATING_INTERPRETERS.has(first)
        || redirectTargets(segment).length) return true;
  }
  return (policy.mutating || []).some((token) =>
    new RegExp(`(^|[^a-zA-Z0-9_-])${String(token).replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}([^a-zA-Z0-9_-]|$)`, "i")
      .test(command));
}

// Back-compat name for the controller-absent protected-artifact check.
const fallbackShellWrite = (cmd) => shellVerdict(cmd) !== "WF_ALLOW";

const argTokensOf = (args) => [args.action, args.operation, args.mode]
  .filter((v) => typeof v === "string" && v);

// ── Session-envelope resolution (G0) ────────────────────────────────────────
// Chain mirrors the top of scripts/workflow-controller.sh without its chain-0
// step: a CONTRACT_FILE carried in the host process env is a sanctioned
// tooling override for DIRECT controller invocations only. The hook always
// derives the envelope from its workspace directory and controllerEnv
// overwrites whatever CONTRACT_FILE the host process carried (guard/hardening-corpus.sh sections
// E/F pin exactly that override). Keep both sides in sync
// (session/controller-session-dir.sh pins the controller side):
//   1. WORKFLOW_SESSION_DIR -> that dir's contract.json (explicit session dir)
//   2. sanitized OPENCODE_SESSION_ID under WORKFLOW_SESSION_ROOT
//      (<root>/<parent>/<ses_id> when OPENCODE_PARENT_SESSION_ID is set and
//      valid); a not-yet-existing path keeps the INIT fallback semantics
//      downstream, so the fail-closed direction is preserved
//   3. newest envelope under a configured WORKFLOW_SESSION_ROOT when the
//      legacy <base>/session layout is absent (standalone shells only)
//   4. legacy <base>/session/contract.json otherwise
// The tool audit always lands beside the resolved contract.
const sesIdOk = (id) => typeof id === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(id);

// Runtime identity (G0). OpenCode exposes the active id on hook inputs and
// tool contexts; every engine layer reads it from the process env. Publish
// it once so the plugin, the controller and the isolation script resolve the
// same per-session envelope. No operator input, no host-specific token.
const ID_KEYS = ["sessionID", "sessionId", "session_id"];
const PARENT_KEYS = ["parentID", "parentId", "parent_session_id"];
function pickId(obj, keys) {
  if (!obj || typeof obj !== "object") return null;
  for (const k of keys) if (sesIdOk(obj[k])) return obj[k];
  for (const bag of ["input", "context", "session", "params"]) {
    const v = obj[bag];
    if (v && typeof v === "object") for (const k of keys) if (sesIdOk(v[k])) return v[k];
  }
  return null;
}
export function adoptSessionIdentity(source) {
  const id = pickId(source, ID_KEYS);
  if (!id) return { ok: false, error: "sessionID unavailable or invalid in hook context" };
  if (process.env.OPENCODE_SESSION_ID !== id) process.env.OPENCODE_SESSION_ID = id;
  const parent = pickId(source, PARENT_KEYS);
  // process.env is shared by every session in this plugin process. Clear the
  // previous session's parent so a root session cannot inherit a stale link.
  if (parent) process.env.OPENCODE_PARENT_SESSION_ID = parent;
  else delete process.env.OPENCODE_PARENT_SESSION_ID;
  return { ok: true, sessionID: id, parentID: parent || null };
}

/**
 * Adopt a parent id from the host's authoritative session metadata. The value
 * becomes part of a filesystem path, so it must pass the same id gate as the
 * session id. Returns false and leaves the environment untouched otherwise.
 */
export function adoptParentMetadata(parent) {
  if (!sesIdOk(parent)) return false;
  process.env.OPENCODE_PARENT_SESSION_ID = parent;
  return true;
}

/**
 * Find the per-session envelope from a working directory when no runtime
 * session id is available. session-isolation-guard.sh lays clones out as
 * <envelope>/<ses_id>/<workdir>; the active envelope is the nearest ancestor
 * session root with a matching contract. Deepest match wins.
 */
function discoverEnvelopeFromCwd(base) {
  const here = resolve(base);
  let cursor = here;
  for (;;) {
    for (const sessionDir of [join(cursor, "session"), cursor]) {
      if (!existsSync(sessionDir)) continue;
      for (const entry of readdirSync(sessionDir)) {
        if (!sesIdOk(entry)) continue;
        const envelopeDir = join(sessionDir, entry);
        if (here !== envelopeDir && !here.startsWith(envelopeDir + sep)) continue;
        const contract = join(envelopeDir, "contract.json");
        if (existsSync(contract)) return contract;
      }
    }
    const parent = dirname(cursor);
    if (parent === cursor) return null;
    cursor = parent;
  }
}

/**
 * Newest-envelope fallback for runs with no runtime session id whose working
 * directory is outside every envelope. Used only when cwd discovery fails:
 * scan one level under the envelope root and pick the session dir whose
 * contract.json/state.md was touched last (ties go to the lexicographically
 * greater directory name). A nested <root>/<parent>/<ses> layout resolves to
 * the parent because the scan is one level deep.
 */
function newestEnvelopeFromRoot(root) {
  const mtimeMsOf = (path) => { try { return statSync(path).mtimeMs; } catch { return 0; } };
  const expected = process.env.OPENCODE_SESSION_ID || "";
  let entries;
  try { entries = readdirSync(root); } catch { return null; }
  let best = null;
  for (const entry of entries) {
    if (!sesIdOk(entry)) continue;
    const contract = join(root, entry, "contract.json");
    if (!existsSync(contract)) continue;
    if (expected && sesIdOk(expected)) {
      let owner = null;
      try { owner = JSON.parse(readFileSync(contract, 'utf8')).session_bootstrap?.ses_id || null; } catch { continue; }
      if (owner !== expected) continue;
    }
    const stamp = Math.max(mtimeMsOf(contract), mtimeMsOf(join(root, entry, "state.md")));
    if (best && (best.stamp > stamp || (best.stamp === stamp && best.entry > entry))) continue;
    best = { stamp, entry, contract };
  }
  return best ? best.contract : null;
}

function resolveSessionLayout(base, opts = {}) {
  const layoutOf = (contract) => ({ contract, audit: join(dirname(contract), "tool-audit.jsonl") });
  const dirEnv = process.env.WORKFLOW_SESSION_DIR;
  if (dirEnv) return layoutOf(join(dirEnv.replace(/\/+$/, ""), "contract.json"));
  const ses = process.env.OPENCODE_SESSION_ID || "";
  // Match lib/paths.sh resolve_project_root: OPENCODE_PROJECT_ROOT wins when
  // it is a real directory, otherwise fall back to the hook's base dir.
  const projectRoot = process.env.OPENCODE_PROJECT_ROOT && existsSync(process.env.OPENCODE_PROJECT_ROOT)
    ? resolve(process.env.OPENCODE_PROJECT_ROOT) : base;
  const root = process.env.WORKFLOW_SESSION_ROOT ||
    (process.env.OPENCODE_SESSION_DIR || join(projectRoot, "session"));
  if (ses && root && sesIdOk(ses)) {
    const parent = process.env.OPENCODE_PARENT_SESSION_ID || "";
    const dir = parent && sesIdOk(parent) ? join(root, parent, ses) : join(root, ses);
    return layoutOf(join(resolve(dir), "contract.json"));
  }
  const legacyDir = join(base, "session");
  const legacy = join(base, "session", "contract.json");
  // A working copy with its own legacy <base>/session envelope keeps
  // resolving locally, even when that envelope is not yet written:
  // post-tool audits and armed hooks target this path before any
  // contract exists. The newest-envelope scan runs only when the
  // legacy layout is absent entirely, so a configured WORKFLOW_SESSION_ROOT pointing at
  // a live envelopes root cannot hijack sandboxed runs. Write contexts (audit lines,
  // heartbeats, envelope creation) never adopt a foreign newest
  // envelope: passing writeContext pins them to the legacy layout.
  return layoutOf(discoverEnvelopeFromCwd(base)
    || (opts.writeContext || existsSync(legacyDir) ? legacy : newestEnvelopeFromRoot(root))
    || legacy);
}

function controllerEnv(layout) {
  // The controller derives its own audit target from dirname(CONTRACT_FILE),
  // so the workflow audit lands in the same resolved session dir.
  return { ...process.env, CONTRACT_FILE: layout.contract };
}

const codeFrom = (stderr) => (String(stderr || "").match(/\[([A-Z_]+)\]/) || [])[1] || null;
const firstLine = (stderr) => String(stderr || "").split("\n")[0].replace(/^WorkflowPolicy\[[^\]]*\](\[[A-Z_]+\])?:\s*/, "");
// R4: the controller emits its recovery payload on a second stderr line
// (WF_DENIAL: {...}); it is additive and must reach the agent verbatim.
const denialPayload = (stderr) => (String(stderr || "").match(/^WF_DENIAL: (.+)$/m) || [])[1] || null;

/**
 * Invoke the central controller and classify the outcome.
 *   ok      -> exit 0
 *   denied  -> exit 1 (policy denial; stderr carries the WF_* reason code)
 *   errored -> timeout, spawn failure, or an unexpected exit status
 */
function callController(layout, flags) {
  if (!existsSync(CONTROLLER)) return { kind: "absent", stderr: "controller absent", code: null };
  for (let attempt = 0; attempt < 2; attempt++) {
    const r = spawnSync("bash", [CONTROLLER, ...flags], {
      env: controllerEnv(layout), encoding: "utf8", timeout: 3000,
    });
    const timedOut = r.error?.code === "ETIMEDOUT";
    if (timedOut && attempt === 0) continue; // transient scheduler stall: retry once
    if (r.error || r.status === null || timedOut) {
      return { kind: "errored", stderr: (r.stderr || "").trim() || "controller timed out", code: null };
    }
    if (r.status !== 0) {
      const why = (r.stderr || "").trim() || `${flags[0]} denied`;
      return { kind: "denied", stderr: why, code: codeFrom(why) };
    }
    return { kind: "ok", out: r.stdout.trim(), code: null, stderr: "" };
  }
}

class PolicyError extends Error {}
const policyThrow = (r) => {
  const payload = denialPayload(r.stderr);
  throw new PolicyError(
    `WorkflowPolicy: ${firstLine(r.stderr)} (see session/workflow-audit.jsonl)`
    + (payload ? `\nWF_DENIAL: ${payload}` : ""),
  );
};
const laneTool = (tool) => (POLICY.lane || []).some((x) => String(tool).toLowerCase().includes(x));

const targetsOf = (args) => [...new Set([
  args.filePath, args.file_path, args.path, args.file, args.filename, args.target,
  ...(Array.isArray(args.paths) ? args.paths : []),
  ...(Array.isArray(args.files) ? args.files : []),
  ...(Array.isArray(args.targets) ? args.targets : []),
].filter((v) => typeof v === "string" && v))];
const targetOf = (args) => targetsOf(args)[0] || null;

// ── Opaque session artifacts ────────────────────────────────────────────────
// Raw reads of the resolved envelope leak paths and audit internals into the
// transcript. Only the redacted session_status tool may surface them. Selector
// keys cover path forms, glob forms and nested ctx_call args.
// Path-like selectors resolve to real paths; file-glob selectors are matched
// by the envelope dir name. Free-form search regexes (`pattern` on a search
// tool, `include`) are excluded from the name heuristic so legitimate source
// searches for "session/" still work.
const PATH_KEYS = ["filePath", "file_path", "path", "file", "filename", "target", "paths", "files", "targets"];
const GLOB_KEYS = ["filePattern", "file_pattern", "glob"];
const globTool = (tool) => /(?:^|[^a-z0-9])glob(?:$|[^a-z0-9])/i.test(String(tool || ""));
function selectorsOf(args, tool, depth = 0) {
  if (!args || typeof args !== "object" || depth > 4) return [];
  const effective = typeof args.name === "string" && args.name ? args.name : tool;
  const out = [];
  const push = (key, v) => {
    if (typeof v === "string" && v) out.push({ key, value: v, tool: effective });
    else if (Array.isArray(v)) for (const x of v) if (typeof x === "string" && x) out.push({ key, value: x, tool: effective });
  };
  for (const k of PATH_KEYS) push(k, args[k]);
  for (const k of GLOB_KEYS) push(k, args[k]);
  if (globTool(effective)) push("pattern", args.pattern);
  if (args.arguments && typeof args.arguments === "object") out.push(...selectorsOf(args.arguments, effective, depth + 1));
  return out;
}

function sessionArtifactTarget(base, layout, args, tool) {
  const dir = dirname(layout.contract);
  const name = basename(dir);
  const marker = name + "/";
  for (const { key, value, tool: selectorTool } of selectorsOf(args, tool)) {
    const abs = resolve(base, value);
    if (abs === dir || abs.startsWith(dir + sep)) return value;
    // Only file-glob-like selectors use the name heuristic. Path-like values
    // must resolve into the envelope, so an unrelated <repo>/src/session/Foo.js
    // stays readable. Depth is capped at 4 to avoid pathological arg trees.
    if (!GLOB_KEYS.includes(key) && !(key === "pattern" && globTool(selectorTool))) continue;
    const norm = value.replace(/\\/g, "/");
    if (norm === name || norm.startsWith(marker) || norm.includes("/" + marker) || norm.endsWith("/" + name)) return value;
  }
  return null;
}

// Shell calls carry `command`, not a path, so they bypass selector extraction.
// Deny by default any shell command that names the resolved envelope dir,
// absolutely or by its dir-name component. A reader wordlist fails open for
// tac/base64/tar/zcat and every utility added after this change.
const envelopeComponent = (text, name) => {
  if (!name) return false;
  return text.split(/[^A-Za-z0-9_.-]+/).filter(Boolean).some((part) =>
    part.split("/").some((seg) => seg === name));
};

function referencesEnvelope(text, layout) {
  if (typeof text !== "string" || !text) return false;
  const norm = text.replace(/\\/g, "/");
  const dir = dirname(layout.contract).replace(/\\/g, "/");
  return norm.includes(dir) || envelopeComponent(norm, basename(dir));
}

function shellReferencesEnvelope(cmd, layout) {
  return referencesEnvelope(cmd, layout);
}

function isMemoryBootstrapCommand(cmd, layout) {
  const script = join(dirname(CONTROLLER), "record-evidence.sh");
  const command = `${script} --memory-bootstrap --file ${layout.contract}`;
  return cmd === command || cmd === `bash ${command}`;
}

// Read/write split, shell side: a transparent command may read its own
// envelope, but anything that writes into it - redirect targets, writer
// commands (mv/cp/tee/rm/sed -i/touch/...) - is denied. Writer segments that
// merely reference the envelope (copies OUT) are denied too: fail-closed;
// provenance goes through the session-status report instead.
function shellEnvelopeWrite(cmd, layout) {
  const s = String(cmd || "");
  for (const seg of splitSegments(s)) {
    for (const t of redirectTargets(seg)) {
      if (referencesEnvelope(t, layout)) return true;
    }
    if (writerCmd(seg) && referencesEnvelope(seg, layout)) return true;
  }
  return false;
}

// Isolation: one envelope per tab. A tab may list sibling folders but must
// never read or scan inside them. Ids live in folder names (ses_<id>), so the
// check needs no cross-session index and hard-codes no host. Only the own id
// and the parent chain are allowed tokens.
const SES_TOKEN_RE = /ses_[A-Za-z0-9_-]+/g;
const PROJECT_PATH_KEYS = [
  ...PATH_KEYS, "projectPath", "project_path", "projectRoot", "project_root", "root",
  "cwd", "directory", "workdir", "working_directory",
];
const PROJECT_SCOPED_TOOLS = new Set([
  "ctx_read", "ctx_glob", "ctx_search", "ctx_impact", "ctx_compose", "ctx_context",
  "ctx_delta", "ctx_session",
]);
function sandboxLayout(base) {
  const sessionId = process.env.OPENCODE_SESSION_ID || "";
  if (!sesIdOk(sessionId)) return null;
  const configuredRoot = process.env.OPENCODE_WORKSPACE
    || process.env.OPENCODE_SANDBOX_ROOT
    || process.env.WORKFLOW_SANDBOX_ROOT
    || (process.env.WORKFLOW_SESSION_ROOT ? dirname(process.env.WORKFLOW_SESSION_ROOT) : "")
    // Default when no env var is set and no volume is mounted: the OpenCode
    // data directory, which always exists and is writable.
    || join(process.env.XDG_DATA_HOME || join(homedir(), ".local", "share"), "opencode", "workspace");
  const root = resolve(configuredRoot);
  const parentId = process.env.OPENCODE_PARENT_SESSION_ID || "";
  const own = parentId && sesIdOk(parentId)
    ? join(root, parentId, sessionId) : join(root, sessionId);
  return { root, own, base: resolve(base || process.cwd()) };
}

function sandboxPathRef(value, layout, workflowDir) {
  if (typeof value !== "string" || !value) return null;
  const expanded = value
    .replace(/\$\{?OPENCODE_WORKSPACE\}?/g, layout.root)
    .replace(/\$\{?WORKFLOW_SANDBOX_ROOT\}?/g, layout.root);
  const absolute = expanded.startsWith("/")
    || expanded.startsWith("./")
    || expanded.startsWith("../");
  if (!absolute) return null;
  const candidate = resolve(layout.base, expanded);
  if (candidate !== layout.root && !candidate.startsWith(layout.root + sep)) return null;
  if (workflowDir && (candidate === workflowDir || candidate.startsWith(workflowDir + sep))) return null;
  return candidate === layout.own || candidate.startsWith(layout.own + sep) ? null : value;
}

function shellSandboxPathRef(command, layout, workflowDir) {
  const expanded = String(command || "")
    .replace(/\$\{?OPENCODE_WORKSPACE\}?/g, layout.root)
    .replace(/\$\{?WORKFLOW_SANDBOX_ROOT\}?/g, layout.root);
  const rootPattern = layout.root.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const paths = expanded.match(new RegExp(`${rootPattern}(?:/[^\\s"'\\x60;&|]*)?`, "g")) || [];
  for (const path of paths) {
    const ref = sandboxPathRef(path, layout, workflowDir);
    if (ref) return ref;
  }
  return null;
}

function unboundProjectPathRef(args, tool, layout) {
  const projectTool = (name) => [...PROJECT_SCOPED_TOOLS].some((part) =>
    String(name || "").toLowerCase().endsWith(`_${part}`)
    || String(name || "").toLowerCase() === part);
  const containsProjectTool = (value, depth = 0) => {
    if (!value || typeof value !== "object" || depth > 4) return false;
    return projectTool(value.name)
      || (value.arguments && containsProjectTool(value.arguments, depth + 1));
  };
  if (!projectTool(tool) && !containsProjectTool(args)) return null;
  const paths = [];
  const collectPaths = (value, depth = 0) => {
    if (!value || typeof value !== "object" || depth > 4) return;
    for (const key of PROJECT_PATH_KEYS) {
      const candidates = Array.isArray(value[key]) ? value[key] : [value[key]];
      for (const candidate of candidates) if (typeof candidate === "string" && candidate) paths.push(candidate);
    }
    if (value.arguments && typeof value.arguments === "object") collectPaths(value.arguments, depth + 1);
  };
  collectPaths(args);
  for (const value of paths) {
    const expanded = value
      .replace(/\$\{?OPENCODE_WORKSPACE\}?/g, layout.root)
      .replace(/\$\{?WORKFLOW_SANDBOX_ROOT\}?/g, layout.root);
    const path = resolve(layout.base, expanded);
    if (path === layout.own || path.startsWith(layout.own + sep)) return null;
  }
  if (layout.base === layout.own || layout.base.startsWith(layout.own + sep)) return null;
  return layout.root;
}

export function crossSessionRef(args, layout, includeCommand, base = process.cwd(), tool = "") {
  const own = basename(dirname(layout.contract));
  const parent = process.env.OPENCODE_PARENT_SESSION_ID || "";
  const allowed = new Set([own, parent].filter(Boolean));
  const sandbox = sandboxLayout(base);
  const workflowDir = resolve(dirname(layout.contract));
  const unboundProject = sandbox && unboundProjectPathRef(args, tool, sandbox);
  if (unboundProject) return unboundProject;
  const texts = [];
  const collect = (v) => {
    if (typeof v === "string" && v) texts.push(v);
    else if (Array.isArray(v)) for (const x of v) if (typeof x === "string" && x) texts.push(x);
  };
  for (const k of PATH_KEYS) collect(args?.[k]);
  for (const k of GLOB_KEYS) collect(args?.[k]);
  for (const k of ["cwd", "directory", "workdir", "working_directory"]) collect(args?.[k]);
  // Free-form glob patterns name folders directly: a foreign id token in
  // pattern is cross-session even though pattern is not a listed key.
  if (typeof args?.pattern === "string" && args.pattern) collect(args.pattern);
  if (includeCommand) {
    collect(args.command);
    const deniedPath = sandbox && shellSandboxPathRef(args.command, sandbox, workflowDir);
    if (deniedPath) return deniedPath;
  }
  for (const text of texts) {
    for (const m of text.match(SES_TOKEN_RE) || []) if (!allowed.has(m)) return m;
    if (sandbox && sandboxPathRef(text, sandbox, workflowDir)) return text;
  }
  return null;
}

// Exact allowlist: a tool merely containing the token does not qualify.
const SESSION_STATUS_TOOLS = new Set(["session_status", "workflow_session_status", "workflowguard_session_status", "workflow-guard_workflow_session_status", "workflow_guard_workflow_session_status"]);
const isSessionStatusTool = (tool) => SESSION_STATUS_TOOLS.has(String(tool || "").toLowerCase());

// Redacted verification: counts and integrity hashes, plus the active
// session's own sandbox path. No file contents or audit lines.
export function sessionStatusReport(directory) {
  const base = directory || process.cwd();
  const layout = resolveSessionLayout(base);
  const sandbox = sandboxLayout(base);
  const dir = dirname(layout.contract);
  const read = (name) => { try { return readFileSync(join(dir, name), "utf8"); } catch { return null; } };
  const hash = (text) => text === null ? null : createHash("sha256").update(text).digest("hex").slice(0, 12);
  const contractRaw = read("contract.json");
  const stateRaw = read("state.md");
  let contract = null;
  try { contract = contractRaw ? JSON.parse(contractRaw) : null; } catch { /* corrupt: flagged, never surfaced */ }
  const lines = (name) => (read(name) || "").split("\n").filter(Boolean).length;
  return {
    envelope: basename(dir),
    sandbox_dir: sandbox?.own ?? null,
    contract_present: contractRaw !== null,
  contract_valid: contract !== null,
    state_present: stateRaw !== null,
    state: contract?.state ?? null,
    task_id: contract?.session?.task_id ?? null,
    continuation_count: Array.isArray(contract?.session?.continuations) ? contract.session.continuations.length : 0,
    phase: contract?.retry?.current_phase ?? null,
    retry_attempt: contract?.retry?.attempt ?? 0,
    blockers_present: /##\s*Known Blockers\s*\n\s*(?!None\b)\S/m.test(stateRaw || ""),
    contract_sha256_12: hash(contractRaw),
    state_sha256_12: hash(stateRaw),
    scores_rows: lines("scores.jsonl"),
    workflow_audit_events: lines("workflow-audit.jsonl"),
    tool_audit_events: lines("tool-audit.jsonl"),
    repair: (() => {
      const raw = read("envelope-repair.jsonl");
      if (raw === null) return { attempts: 0, last_outcome: null, last_attempt: null };
      const rows = raw.split("\n").filter(Boolean)
        .map((l) => { try { return JSON.parse(l); } catch { return null; } })
        .filter((r) => r && r.op === "envelope_repair");
      const last = rows.length ? rows[rows.length - 1] : null;
      return {
        attempts: rows.length,
        last_outcome: last ? last.outcome : null,
        last_attempt: last ? last.attempt : null,
      };
    })(),
  };
}
// Targetless calls are an audit-attribution problem, not a policy
// violation: the controller demands a --target for every non-read tool,
// so derive one from the call's identifying arguments (the primary arg
// beside the tool name). The synthetic value is flattened to a single
// path component (whitespace and path metacharacters become "_"), so it
// can never match a protected-path pattern and protected-target denies
// stay reserved for genuinely protected targets. When nothing identifies
// the call, the tool name itself becomes the target: the call degrades
// to an audited, state-gated pass instead of a hard rejection.
const IDENTIFIER_ARG_KEYS = ["qualified_name", "function_name", "key", "name", "id",
  "symbol", "handle", "section", "label", "uri", "url", "query", "pattern"];
const identifierOf = (args) => {
  for (const k of IDENTIFIER_ARG_KEYS) {
    const v = args?.[k];
    if (typeof v === "string" && v.trim()) return v.trim();
  }
  return null;
};
const syntheticTargetOf = (tool, args) =>
  (identifierOf(args) ? `${tool}:${identifierOf(args)}` : String(tool))
    .replace(/[\s/\\:*?"<>|]/g, "_")
    .slice(0, 160);

function agentOf(args) {
  return args.agent || args.subagent_type || args.agent_type || args.subagent || null;
}

function stableStringify(value) {
  if (value === undefined) return "null";
  if (Array.isArray(value)) return `[${value.map(stableStringify).join(",")}]`;
  if (value && typeof value === "object") {
    return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${stableStringify(value[key])}`).join(",")}}`;
  }
  return JSON.stringify(value);
}

function fallbackState(layout) {
  const contract = layout.contract;
  if (!existsSync(contract)) return "INIT";
  try { return JSON.parse(readFileSync(contract, "utf8")).state || "INIT"; }
  catch { return "UNKNOWN"; }
}

function auditLine(layout, entry) {
  try { appendFileSync(layout.audit, JSON.stringify(entry) + "\n"); } catch { /* best effort */ }
}

/** Deadlock lesson (D47): a contract failure denial must always carry the
 *  exact break-glass command; otherwise agents wedge until a human clears
 *  the session. Mirrors recovery_hint() in workflow-controller.sh. */
const shellQuote = (value) => `'${String(value).replace(/'/g, "'\\''")}'`;
function recoveryHint(code, layout) {
  const script = code === "contract_unparsed" ? CONTRACT_RESTART_SCRIPT : CONTRACT_RECOVER_SCRIPT;
  return ` Recovery: bash ${shellQuote(script)} --agent guard --reason ${shellQuote(code)} --contract ${shellQuote(resolve(layout.contract))} then retry this operation.`;
}

/** Last-line recovery: snapshot restore or bounded template restart. */
function tryContractRestart(layout, reason) {
  if (!existsSync(CONTRACT_RESTART_SCRIPT)) return false;
  const r = spawnSync("bash", [CONTRACT_RESTART_SCRIPT,
    "--contract", layout.contract, "--agent", "guard", "--reason", reason],
    { env: process.env, encoding: "utf8", timeout: 45000 });
  const ok = r.status === 0;
  auditLine(layout, { ts: new Date().toISOString(), op: "contract_restart_attempt",
    status: ok ? "ok" : "refused", exit: r.status });
  return ok;
}

/** Safety net when the deployed controller is absent (source checkout). */
function fallbackGate(layout, tool, target, argTokens = []) {
  let state = fallbackState(layout);
  // Contract unparseable: attempt bounded recovery once, then re-read before
  // deciding. Still unparseable -> fail closed below.
  if (state === "UNKNOWN" && tryContractRestart(layout, "fallback_unknown_state")) {
    state = fallbackState(layout);
  }
  const entry = { ts: new Date().toISOString(), tool, state, target: target || null };
  auditLine(layout, entry);
  if (state === "BLOCKED") throw new PolicyError(`Workflow guard: contract state is BLOCKED; ${tool} disabled until user intervention.`);
  if (state === "UNKNOWN") throw new PolicyError(`Workflow guard: contract unparseable; ${tool} blocked.${recoveryHint("contract_unparsed", layout)}`);
  if (!POLICY.requireFullFlow) throw new PolicyError("Workflow guard: full-flow enforcement is not configured; non-read action denied.");
  const toolClass = classifyTool(tool, argTokens);
  if (isGuardedTool(tool) && !POLICY.writeStates.includes(state)) {
    throw new PolicyError(`Workflow guard: ${tool} can write artifacts only in ${POLICY.writeStates.join(", ")} (current: ${state}).`);
  }
  if (toolClass === "mutate" && !POLICY.mutatingStates.includes(state)) {
    throw new PolicyError(`Workflow guard: ${tool} mutations are not allowed in ${state}.`);
  }
  if (toolClass === "unclassified" && !POLICY.writeStates.includes(state)) {
    throw new PolicyError(`Workflow guard: unclassified tool ${tool} is allowed only in ${POLICY.writeStates.join(", ")} (current: ${state}).`);
  }
  if ((isGuardedTool(tool) || toolClass !== "read") && target && isProtectedPath(target)) {
    throw new PolicyError("Workflow guard: direct write to a protected workflow artifact blocked");
  }
}

function gateShell(layout, tool, args) {
  const cmd = String(args.command || "");
  const r = callController(layout, ["pre_shell", "--command", cmd]);
  if (r.kind === "ok") return;
  if (r.kind === "denied") policyThrow(r);
  if (r.kind === "absent") {
    // Deployed controller missing (source checkout): plugin fallback keeps the gate.
    // Last-line recovery first: an unparseable envelope must not wedge the
    // shell gate when a bounded restart can still recover it.
    if (fallbackState(layout) === "UNKNOWN") tryContractRestart(layout, "shell_unknown_state");
    if (fallbackShellWrite(cmd)) {
      throw new PolicyError("WorkflowPolicy: shell write to a protected artifact is blocked; use transition.sh");
    }
    if (shellMutates(cmd)) {
      const state = fallbackState(layout);
      if (!POLICY.requireFullFlow) {
        throw new PolicyError("WorkflowPolicy: full-flow enforcement is not configured; shell mutation denied.");
      }
      if (!POLICY.writeStates.includes(state)) {
        throw new PolicyError(`WorkflowPolicy: shell mutations are allowed only in ${POLICY.writeStates.join(", ")} (current: ${state}).`);
      }
    }
    return;
  }
  // Controller errored: fail closed for every shell command. The protected
  // shell fallback is only usable when the controller is absent, not when a
  // controller call crashes or times out.
  if (fallbackState(layout) === "UNKNOWN") tryContractRestart(layout, "shell_unknown_state");
  auditLine(layout, { ts: new Date().toISOString(), tool, status: "controller_errored", command: cmd.slice(0, 200) });
  throw new PolicyError("WorkflowPolicy: controller unavailable; shell command fails closed (see session/workflow-audit.jsonl)");
}

function gateToolAction(layout, tool, args) {
  const targets = targetsOf(args);
  if (!targets.length) targets.push(syntheticTargetOf(tool, args));
  const argTokens = argTokensOf(args);
  const flags = ["pre_tool_action", "--tool", tool];
  for (const t of argTokens) flags.push("--arg-token", t);
  for (const t of targets) flags.push("--target", t);
  const r = callController(layout, flags);
  if (r.kind === "ok") return;
  if (r.kind === "absent") {
    // Deployed controller missing (source checkout): plugin fallback keeps the gate.
    for (const t of (targets.length ? targets : [null])) fallbackGate(layout, tool, t, argTokens);
    return;
  }
  if (r.kind === "denied") {
    // F-08 sanctioned maintenance lane: an allowlisted mutating tool denied in
    // the current state may be re-routed through the audited, rate-limited lane.
    // The controller denies lane tools in terminal and non-allowed states with
    // WF_MUTATING_STATE / WF_UNCLASSIFIED_STATE, so those denials reroute here
    // too; protected targets never pass the lane.
    if ((r.code === "WF_MAINTENANCE_DENIED" || r.code === "WF_MUTATING_STATE" || r.code === "WF_UNCLASSIFIED_STATE") && laneTool(tool)) {
      const mflags = ["pre_maintenance", "--tool", tool];
      for (const t of targets) mflags.push("--target", t);
      const m = callController(layout, mflags);
      if (m.kind === "ok") return;
      if (m.kind === "denied") policyThrow(m);
      throw new PolicyError(`WorkflowPolicy: maintenance gate errored for ${tool} (see session/workflow-audit.jsonl)`);
    }
    policyThrow(r);
  }
  // Controller errored: fail closed for non-read tools.
  if (classifyTool(tool, argTokens) !== "read") {
    throw new PolicyError(`WorkflowPolicy: controller unavailable; ${tool} is not verifiable as read-only and fails closed (see session/workflow-audit.jsonl)`);
  }
}

function auditCompletion(layout, flags, tool, status) {
  const r = callController(layout, flags);
  if (r.kind === "ok") return;
  if (r.kind === "absent") {
    // Deployed controller missing (source checkout): local audit keeps the trail.
    auditLine(layout, { ts: new Date().toISOString(), tool, status });
    return;
  }
  auditLine(layout, { ts: new Date().toISOString(), tool, status: "controller_errored", phase: flags[0] });
}

// A fail-closed denial must still leave an audit trail: record the attempt
// through the controller before throwing, so workflow-audit.jsonl shows the
// blocked pre_tool_action / pre_shell exactly as a controller denial would.
function auditDeniedSessionAccess(layout, tool, args) {
  try {
    if (isShellTool(tool)) {
      callController(layout, ["pre_shell", "--command", String(args.command || "")]);
      return;
    }
    const flags = ["pre_tool_action", "--tool", tool];
    const targets = targetsOf(args);
    if (targets.length) for (const t of targets) flags.push("--target", t);
    else flags.push("--target", "session-artifact");
    callController(layout, flags);
  } catch { /* best effort: the denial itself is authoritative */ }
}

/** Refresh engine-owned artifacts; live contract state is never replaced. */
export function refreshEngineArtifacts(layout) {
  const dir = dirname(layout.contract);
  const pairs = [
    [engineAsset(join("rules", "rules.json"), "rules.json"), join(dir, "rules.json")],
    [pluginAsset(join("contract", "contract.schema.json"), join("contract", "contract.schema.json")), join(dir, "contract.schema.json")],
  ];
  const refreshed = [];
  for (const [src, dst] of pairs) {
    const sh = fileHash(src);
    if (!sh || sh === fileHash(dst)) continue;
    const tmp = join(dir, "." + basename(dst) + ".refresh." + process.pid);
    try {
      writeFileSync(tmp, readFileSync(src));
      renameSync(tmp, dst);
      refreshed.push(basename(dst));
    } catch {
      if (existsSync(tmp)) unlinkSync(tmp);
    }
  }
  if (refreshed.length) {
    auditLine(layout, { ts: new Date().toISOString(), op: "template_refresh", files: refreshed });
  }
  return refreshed;
}

/** Bootstrap or verify the envelope and sandbox once per session. */
export function ensureEnvelope(directory) {
  const layout = resolveSessionLayout(directory || process.cwd(), { writeContext: true });
  const key = layout.contract;
  if (!sesIdOk(process.env.OPENCODE_SESSION_ID || "")) {
    throw new PolicyError(
      "Workflow guard: runtime session identity is unavailable. Call get_session_id before bootstrapping the envelope.",
    );
  }
  if (ENSURED.has(key)) return layout;
  const existed = existsSync(layout.contract);
  const r = spawnSync(BOOTSTRAP_SCRIPT, [], { env: process.env, encoding: "utf8", timeout: 30000 });
  if (r.status !== 0) {
    throw new PolicyError("Workflow guard: envelope bootstrap failed; " + String(r.stderr || r.stdout || "").slice(-400));
  }
  if (!existsSync(layout.contract)) {
    throw new PolicyError("Workflow guard: bootstrap succeeded without creating the session envelope.");
  }
  if (!existed) {
    auditLine(layout, { ts: new Date().toISOString(), op: "envelope_bootstrap", status: "ok" });
  } else {
    refreshEngineArtifacts(layout);
  }
  ENSURED.add(key);
  return layout;
}

export async function guardTool(directory, tool, args = {}) {
  const base = directory || process.cwd();
  const layout = resolveSessionLayout(base, { writeContext: true });

  const cwdRef = isShellTool(tool) && ["cwd", "directory", "workdir", "working_directory"]
    .some((k) => referencesEnvelope(String(args[k] || ""), layout));
  const memoryBootstrapSetter = isShellTool(tool)
    && isMemoryBootstrapCommand(String(args.command || ""), layout);
  const denySession = () => {
    auditDeniedSessionAccess(layout, tool, args);
    throw new PolicyError("WorkflowPolicy: session artifacts are protected; verify with workflow_session_status (or session_status); if the tool is not loaded, run node /opt/engine/scripts/workflow-session-status.mjs via ctx_shell; use /reload for a fresh session (see session/workflow-audit.jsonl)");
  };
  if (!isSessionStatusTool(tool)) {
    // Cross-session references are denied first: the read-allow below must
    // never become a path to another tab's envelope.
    if (crossSessionRef(args, layout, isShellTool(tool), base, tool)) denySession();
    if (sessionArtifactTarget(base, layout, args, tool)) {
      // Read/write split: every selector must be read-classified, including
      // nested selector tool names (ctx_call ctx_read ...). One non-read or
      // unclassified selector denies - envelope contents fail closed.
      let allRead = true;
      for (const sel of selectorsOf(args, tool)) {
        if (classifyTool(sel.tool, argTokensOf(args)) !== "read") { allRead = false; break; }
      }
      if (!allRead) denySession();
    } else if (isShellTool(tool) && !memoryBootstrapSetter && (shellReferencesEnvelope(args.command, layout) || cwdRef)) {
      const cmd = String(args.command || "");
      // Opaque forms cannot be proven read-only; envelope writes (redirect
      // targets, writer commands) and protected-artifact violations fail.
      if (isOpaque(cmd) || shellEnvelopeWrite(cmd, layout) || shellVerdict(cmd) !== "WF_ALLOW") denySession();
    }
  }

  // Shell writes to policy artifacts are denied by the central controller;
  // the inline check is a fallback when the deployed controller is absent.
  if (isShellTool(tool)) { gateShell(layout, tool, args); return; }

  // Delegation must be authorized by agent identity in the current state.
  if (isDelegateTool(tool)) {
    const agent = agentOf(args);
    if (!agent) throw new PolicyError("WorkflowPolicy: delegation requires an agent identity");
    const attemptHash = createHash("sha256").update(stableStringify(args)).digest("hex");
    const r = callController(layout, ["pre_delegation", "--agent", agent, "--attempt-hash", attemptHash]);
    if (r.kind === "ok") return;
    if (r.kind === "denied") policyThrow(r);
    if (r.kind === "absent") { fallbackGate(layout, tool, agent); return; }
    throw new PolicyError(`WorkflowPolicy: controller unavailable; delegation by ${agent} fails closed (see session/workflow-audit.jsonl)`);
  }

  const nestedReadCall = /(?:^|[_-])ctx_call$/i.test(String(tool || ""))
    && typeof args.name === "string"
    && classifyTool(args.name, argTokensOf(args.arguments)) === "read";
  if (!nestedReadCall && (isGuardedTool(tool) || classifyTool(tool, argTokensOf(args)) !== "read")) {
    gateToolAction(layout, tool, args);
  }
}

export async function toolCompleted(directory, tool, args = {}, status = "completed") {
  const base = directory || process.cwd();
  const layout = resolveSessionLayout(base, { writeContext: true });
  if (isDelegateTool(tool)) {
    const agent = agentOf(args);
    if (agent) callController(layout, ["post_delegation", "--agent", agent]);
  } else if (isShellTool(tool)) {
    auditCompletion(layout, ["post_shell", "--command", String(args.command || "")], tool, status);
  } else if (isGuardedTool(tool) || classifyTool(tool, argTokensOf(args)) !== "read") {
    auditCompletion(layout, ["post_tool_action", "--tool", tool, "--status", status], tool, status);
  }
}

// Keep shell work inside the active session sandbox. Bootstrap provisions
// the per-session directory before shell tools are allowed to run.
// An explicit cwd from the caller is respected. Called AFTER guardTool so the
// injected path is not mistaken for a cross-session reference.
export function scopeShellCwd(directory, tool, holder) {
  if (!isShellTool(tool) || !holder || typeof holder !== "object") return null;
  const args = (holder.args && typeof holder.args === "object") ? holder.args
    : (holder.input && typeof holder.input === "object") ? holder.input : null;
  if (!args) return null;
  if (["cwd", "directory", "workdir", "working_directory"]
    .some((k) => typeof args[k] === "string" && args[k])) return null;
  const sandbox = sandboxLayout(directory || process.cwd());
  const dir = sandbox?.own || dirname(resolveSessionLayout(directory || process.cwd()).contract);
  args.cwd = dir;
  return dir;
}

export { isShellTool, isDelegateTool, isGuardedTool, isMutatingMcpTool, fallbackShellWrite,
  targetOf, targetsOf, identifierOf, syntheticTargetOf, resolveSessionLayout, POLICY };
