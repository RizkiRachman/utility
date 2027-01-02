#!/usr/bin/env node
// workflow-envelope-resolve.mjs - print the resolved envelope contract path.
// Reads no rules for policy, writes no audits: a thin adapter over the
// guard's own resolveSessionLayout so the shell controller and the hook
// share one resolver (T41 pins parity). The caller supplies the base dir.
//
// v0.9.0 "Parent-Scoped Persistence": additive multi-tier adapter around the
// pre-0.9 resolver. The session id always comes from the process environment
// (OPENCODE_SESSION_ID) - never from a global mutable pointer. Every path is
// derived from this script's location or the environment; no deployment path
// is ever hardcoded.
//
// Frozen tier order (stdout tag -> resolution; tier 0 prints the bare path
// for byte parity with the pre-0.9 resolver):
//
//   tier 0  (bare path) explicit flag/env via guard resolveSessionLayout.
//                       Hit when the resolved path exists, or verbatim when
//                       WORKFLOW_SESSION_DIR is set (explicit overrides keep
//                       pre-0.9 semantics even when the file is missing).
//   tier 1  sessions:   OPENCODE_SESSION_ID own contract in the sessions
//                       tree: <root>/sessions/<ses>/contract.json
//   tier 2  pointer:    registered parent pointer
//                       <root>/sessions/parents/parent_ses_<id>.json
//                       (state-derive.sh naming parity: keyed by the parent
//                       id, children[] registers the child) resolving
//                       <root>/sessions/<parent>/contract.json
//   tier 3  parent:     OPENCODE_PARENT_SESSION_ID chain. An explicit
//                       parent REQUIRES a registered pointer: tier 2
//                       fails closed without one (tier 3 no longer
//                       resolves an unregistered parent pointer-less).
//                       Remaining use: pointer-backed scopes whose parent
//                       contract was unreadable at tier 2://                       <root>/sessions/<parent>/contract.json
//   tier 4  legacy:     <root>/session/<slug>/contract.json - the legacy
//                       slug-canonical layout, shadow-only and explicitly
//                       tagged `legacy:`.
//   tier 5  wal:        scripts/state-derive.sh recover <root> <parent>
//                       folds the parent-scoped WAL (frozen interface:
//                       derive|replay|recover|check). WAL folding is never
//                       reimplemented here. On success WF_WAL_RECOVERED is
//                       emitted on stderr and the recovered contract must
//                       carry session.recovery={from:"wal",at:<ts>}.
//   tier 6  (no stdout) fail closed: WF_CONTRACT_MISSING on stderr, exit 3.
//                       Integrity failures (FK / rules_sha256) print
//                       CHECK_FAIL and exit 4 - state-derive.sh's vocabulary.
//
// Verified on every resolved contract (tiers 1-4): a declared
// session.parent_id must match the parent id resolution used (env chain or a
// registered parent pointer - FK), and a stamped governance.rules_sha256
// must equal sha256(rules/rules.json). An unreadable live rules asset fails
// closed (CHECK_FAIL, exit 4) - the stale-check is never skipped. Absent
// stamps are tolerated (WAL-folded contracts carry none until
// session-init.sh re-stamps them); mismatches fail closed. Reason codes live
// in rules/reason-codes.json; this file never edits them.
//
// Root resolution (state-derive.sh parity): OPENCODE_WORKFLOW_ROOT wins,
// else <engine-root>/.opencode/workflow.

import { resolveSessionLayout } from "../guard.js";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { createHash } from "node:crypto";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const SCRIPT_DIR = dirname(fileURLToPath(import.meta.url));
const PLUGIN_HOME = resolve(SCRIPT_DIR, "..");
// Engine shim exports _WF_SHIM_ENGINE_ROOT; nested plugins/<name>/ layout
// derives it; standalone falls back to the plugin home.
const ENGINE_ROOT =
  process.env._WF_SHIM_ENGINE_ROOT ||
  (basename(dirname(PLUGIN_HOME)) === "plugins"
    ? resolve(PLUGIN_HOME, "../..")
    : PLUGIN_HOME);
const STATE_DERIVE = join(SCRIPT_DIR, "state-derive.sh");

const TAG_SESSIONS = "sessions";
const TAG_POINTER = "pointer";
const TAG_PARENT = "parent";
const TAG_LEGACY = "legacy";
const TAG_WAL = "wal";

const EXIT_OK = 0;
const EXIT_USAGE = 2;
const EXIT_MISSING = 3;
const EXIT_INTEGRITY = 4;

// Same id gate as workflow-controller.sh wf_id_ok and the guard's sesIdOk.
const sesIdOk = (id) =>
  typeof id === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(id);

// envId - sanitized env value or "". Read fresh on every call: the session
// id is runtime identity from the environment, never cached state.
function envId(name) {
  const v = process.env[name];
  return sesIdOk(v) ? v : "";
}

// workflowRoot - OPENCODE_WORKFLOW_ROOT wins, else engine-relative default.
function workflowRoot() {
  const env = process.env.OPENCODE_WORKFLOW_ROOT;
  if (typeof env === "string" && env.trim()) {
    return resolve(env.replace(/\/+$/, ""));
  }
  return join(ENGINE_ROOT, ".opencode", "workflow");
}

// liveRulesSha256Strict - { sha, rules } on success; { error, rules } when
// the rules asset is unreadable. Integrity-verifying tiers must fail
// closed on an unreadable asset (CHECK_FAIL / exit 4): skipping the
// stale-check permissively is never an option.
function liveRulesSha256Strict() {
  const rules = process.env.RULES_FILE || join(PLUGIN_HOME, "rules", "rules.json");
  try {
    return {
      sha: createHash("sha256").update(readFileSync(rules)).digest("hex"),
      rules,
    };
  } catch (e) {
    return { error: e && e.code ? `${e.code}: ${e.message}` : String(e), rules };
  }
}

// readContractJson - parsed JSON object, or null when missing/torn.
function readContractJson(path) {
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8"));
    return parsed && typeof parsed === "object" && !Array.isArray(parsed)
      ? parsed
      : null;
  } catch {
    return null;
  }
}

// readPointerJson - parsed pointer object, or null when unreadable.
function readPointerJson(path) {
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8"));
    return parsed && typeof parsed === "object" && !Array.isArray(parsed)
      ? parsed
      : null;
  } catch {
    return null;
  }
}

const declaredParentId = (contract) => {
  const pid = contract?.session?.parent_id;
  return typeof pid === "string" && pid ? pid : null;
};

const auditOf = (contract) => join(dirname(contract), "tool-audit.jsonl");

const missingFail = (why) => ({
  error: { exit: EXIT_MISSING, reason: "WF_CONTRACT_MISSING", why },
});
const integrityFail = (why, path) => ({
  error: { exit: EXIT_INTEGRITY, reason: "CHECK_FAIL", why: path ? `${why} (${path})` : why },
});

// fkMismatch - a declared parent must match the parent id resolution used;
// a null declared parent is a top-level envelope (no FK to verify).
function fkMismatch(contract, expected) {
  const declared = declaredParentId(contract);
  if (!declared || !expected) return null;
  return declared === expected
    ? null
    : `FK broken: session.parent_id '${declared}' != resolved parent '${expected}'`;
}

// rulesShaMismatch - a stamped governance.rules_sha256 must match the live
// rules hash; an absent stamp is tolerated until session-init.sh stamps it.
// A present stamp with an unreadable live asset fails closed: the
// stale-check is never silently skipped.
function rulesShaMismatch(contract, liveSha) {
  const stamped = contract?.governance?.rules_sha256;
  if (typeof stamped !== "string" || !stamped) return null;
  if (!liveSha) {
    return "rules_sha256 stamp unverifiable: live rules asset unreadable";
  }
  return stamped === liveSha
    ? null
    : `rules_sha256 mismatch: contract=${stamped.slice(0, 12)}\u2026 live=${liveSha.slice(0, 12)}\u2026`;
}

// pointerCandidateNames - state-derive.sh find_parent_pointer naming parity.
function pointerCandidateNames(parent) {
  const base = parent.startsWith("ses_") ? parent.slice(4) : parent;
  return [`parent_${parent}.json`, `parent_ses_${base}.json`];
}

// pointerError - frozen pointer shape (state-derive.sh): session_id names
// the parent, children[] registers children, rules_sha256 pins live rules.
// An explicitly requested parent (expectedParent) must carry the stamp; a
// present stamp with an unreadable live asset fails closed. Returns an
// error string, or null when the pointer validates.
function pointerError(ptr, { expectedParent, ses, liveSha, requireChild = false }) {
  if (!sesIdOk(ptr.session_id)) return "pointer session_id invalid";
  if (expectedParent && ptr.session_id !== expectedParent) {
    return `pointer session_id '${ptr.session_id}' != requested parent '${expectedParent}'`;
  }
  // children[] FK is fail-closed only on explicitly requested parents (env
  // chain or a declared session.parent_id); registry scans skip non-member
  // pointers instead - the child may legitimately resolve elsewhere.
  if (requireChild && Array.isArray(ptr.children) && ses && !ptr.children.includes(ses)) {
    return `FK broken: child '${ses}' not registered in pointer children[]`;
  }
  const stamped = ptr.rules_sha256;
  if (typeof stamped !== "string" || !stamped) {
    // An explicitly requested parent must present a stamped pointer: a
    // stamp-less pointer pins nothing and is rejected, not tolerated.
    // Registry scans keep tolerating stamp-less pointers (skip semantics).
    if (expectedParent) {
      return "pointer missing rules_sha256 stamp (explicitly requested parent)";
    }
    return null;
  }
  if (!liveSha) {
    // Fail closed: a present stamp with an unreadable live asset must not
    // silently pass as "no mismatch".
    return "pointer rules_sha256 unverifiable: live rules asset unreadable";
  }
  return stamped === liveSha
    ? null
    : `pointer stale: rules_sha256 mismatch (pointer=${stamped.slice(0, 12)}\u2026 live=${liveSha.slice(0, 12)}\u2026)`;
}

// findRegisteredPointer - the pointer registering `parent` (direct naming
// first, then a scan for a pointer whose children[] include this session).
function findRegisteredPointer(root, parent, ses) {
  const dir = join(root, "sessions", "parents");
  const tried = [...pointerCandidateNames(parent).map((n) => join(dir, n))];
  if (ses) {
    try {
      for (const f of readdirSync(dir).sort()) {
        if (f.endsWith(".json")) tried.push(join(dir, f));
      }
    } catch {
      // parents dir absent: no registered pointer
    }
  }
  for (const path of [...new Set(tried)]) {
    const ptr = readPointerJson(path);
    if (!ptr || !sesIdOk(ptr.session_id) || ptr.session_id !== parent) continue;
    if (ses && Array.isArray(ptr.children) && !ptr.children.includes(ses)) {
      return { path, ptr, error: `FK broken: child '${ses}' not registered in pointer children[]` };
    }
    return { path, ptr };
  }
  return null;
}

// tierOwnContract - tier 1: the session's own contract in the sessions tree.
// Missing/torn falls through (later tiers may recover it from the WAL).
function tierOwnContract(root, ses, { envParent, liveSha }) {
  const path = join(root, "sessions", ses, "contract.json");
  const contract = readContractJson(path);
  if (!contract) return null;
  const declared = declaredParentId(contract);
  let pointer = null;
  if (declared && !envParent) {
    // Declared parents must be registered pointers (FK).
    pointer = findRegisteredPointer(root, declared, ses);
    if (!pointer) {
      return integrityFail(
        `FK broken: declared parent '${declared}' has no registered pointer`,
        path,
      );
    }
    if (pointer.error) return integrityFail(pointer.error, path);
    const perr = pointerError(pointer.ptr, { expectedParent: declared, ses, liveSha, requireChild: true });
    if (perr) return integrityFail(perr, path);
  }
  const err =
    fkMismatch(contract, envParent || null) || rulesShaMismatch(contract, liveSha);
  if (err) return integrityFail(err, path);
  return {
    contract: path,
    audit: auditOf(path),
    tier: 1,
    tag: TAG_SESSIONS,
    parentId: declared || envParent || null,
    pointer: pointer ? pointer.path : null,
  };
}

// tierParentPointer - tier 2: registered parent pointer resolving
// <root>/sessions/<parent>/contract.json. With OPENCODE_PARENT_SESSION_ID
// the pointer is looked up by the parent id; otherwise the parents/ registry
// is scanned for a pointer whose children[] include this session.
function tierParentPointer(root, ses, envParent, liveSha) {
  const dir = join(root, "sessions", "parents");
  const candidates = [];
  if (envParent) {
    for (const name of pointerCandidateNames(envParent)) candidates.push(join(dir, name));
  } else if (ses) {
    try {
      for (const f of readdirSync(dir).sort()) {
        if (f.endsWith(".json")) candidates.push(join(dir, f));
      }
    } catch {
      // parents dir absent
    }
  }
  for (const path of [...new Set(candidates)]) {
    const ptr = readPointerJson(path);
    if (!ptr) {
      if (envParent && existsSync(path)) {
        // Explicitly requested parent with a present-but-unreadable
        // pointer: fail closed (integrity) - never fall through to a
        // pointer-less resolution.
        return integrityFail(
          `parent pointer unreadable for explicitly requested parent '${envParent}'`,
          path,
        );
      }
      continue;
    }
    if (!envParent) {
      // Registry scan: only pointers declaring this child participate; the
      // rest are skipped, never FK-failed.
      if (!sesIdOk(ptr.session_id) || !Array.isArray(ptr.children) || !ptr.children.includes(ses)) {
        continue;
      }
    }
    const err = pointerError(ptr, { expectedParent: envParent || null, ses, liveSha, requireChild: Boolean(envParent) });
    if (err) return integrityFail(err, path);
    return {
      pointerPath: path,
      parent: ptr.session_id,
      contractPath: join(root, "sessions", ptr.session_id, "contract.json"),
    };
  }
  if (envParent) {
    // Explicit parent without a registered pointer: fail closed (missing
    // input) instead of degrading to pointer-less resolution (tier 3 /
    // WAL recovery of an unregistered parent scope).
    return missingFail(
      `no registered parent pointer for explicitly requested parent '${envParent}'`,
    );
  }
  return null;
}

// tierParentContract - tier 3: env parent chain without a pointer.
function tierParentContract(root, envParent, liveSha) {
  const path = join(root, "sessions", envParent, "contract.json");
  const contract = readContractJson(path);
  if (!contract) return null;
  const err = fkMismatch(contract, envParent) || rulesShaMismatch(contract, liveSha);
  if (err) return integrityFail(err, path);
  return { contract: path, audit: auditOf(path), tier: 3, tag: TAG_PARENT, parentId: envParent };
}

// tierLegacy - tier 4: legacy slug-canonical layout, shadow-only (tagged).
// Pre-0.9 envelopes are top-level: FK has no parent context here; the
// rules_sha256 stamp is verified when present.
function tierLegacy(root, ses, liveSha) {
  const path = join(root, "session", ses, "contract.json");
  const contract = readContractJson(path);
  if (!contract) return null;
  const err = rulesShaMismatch(contract, liveSha);
  if (err) return integrityFail(err, path);
  return { contract: path, audit: auditOf(path), tier: 4, tag: TAG_LEGACY, parentId: declaredParentId(contract) };
}

// tierWal - tier 5: fold the parent-scoped WAL via state-derive.sh recover.
// WAL folding is never reimplemented here (frozen interface:
// derive|replay|recover|check <root> <parent>). Exit codes mirror the tool:
// 3 fail-closed missing input (WF_CONTRACT_MISSING), 4 integrity (CHECK_FAIL).
function tierWal(root, parent) {
  if (!parent) return null;
  if (!existsSync(STATE_DERIVE)) {
    return missingFail(`recovery tool unavailable: ${STATE_DERIVE}`);
  }
  const r = spawnSync("bash", [STATE_DERIVE, "recover", root, parent], {
    encoding: "utf8",
    timeout: 20000,
    env: { ...process.env, OPENCODE_WORKFLOW_ROOT: root },
  });
  const lines = String(r.stdout || "")
    .split("\n")
    .filter((l) => l.trim());
  const reasonLine =
    lines.find((l) => l.startsWith("WF_CONTRACT_MISSING:") || l.startsWith("CHECK_FAIL:")) ||
    String(r.stderr || "")
      .split("\n")
      .find((l) => l.trim()) ||
    "";
  if (r.error || r.status === null) {
    return missingFail(
      `recovery tool failed (${r.error ? r.error.code : "no status"}): ${reasonLine}`.trim(),
    );
  }
  if (r.status === EXIT_OK) {
    const sig = lines.find((l) => l.startsWith("WF_WAL_RECOVERED:"));
    const contract = sig
      ? sig.slice("WF_WAL_RECOVERED:".length).trim()
      : join(root, "sessions", parent, "contract.json");
    const recovered = readContractJson(contract);
    if (!recovered) {
      return missingFail(`recovery produced no readable contract: ${contract}`);
    }
    const rec = recovered?.session?.recovery;
    if (!rec || rec.from !== "wal" || typeof rec.at !== "string" || !rec.at) {
      return integrityFail(
        'recovered contract lacks session.recovery={from:"wal",at:<ts>}',
        contract,
      );
    }
    return {
      contract,
      audit: auditOf(contract),
      tier: 5,
      tag: TAG_WAL,
      parentId: parent,
      recovered: true,
      signal: "WF_WAL_RECOVERED",
    };
  }
  if (r.status === EXIT_INTEGRITY) {
    return integrityFail(
      reasonLine.replace(/^CHECK_FAIL:\s*/, "") || "recovery integrity check failed",
    );
  }
  return missingFail(
    reasonLine.replace(/^WF_CONTRACT_MISSING:\s*/, "") || `recovery failed (exit ${r.status})`,
  );
}

/**
 * resolveEnvelopeMultiTier - the v0.9.0 resolution chain as an additive
 * adapter around resolveSessionLayout. Returns
 *   {ok:true, contract, audit, tier, tag, parentId, pointer?, recovered, root}
 * or {error:{exit, reason, why}, root}. Never writes outside the recovery
 * tier's sanctioned state-derive.sh call.
 */
export function resolveEnvelopeMultiTier(inputBase) {
  const base = inputBase || process.cwd();
  const root = workflowRoot();
  const ses = envId("OPENCODE_SESSION_ID");
  const envParent = envId("OPENCODE_PARENT_SESSION_ID");
  const live = liveRulesSha256Strict();
  const liveSha = live.sha;

  // Tier 0 - explicit flag/env, byte parity with the pre-0.9 resolver. An
  // explicit WORKFLOW_SESSION_DIR is honored verbatim even when the file is
  // missing; otherwise tier 0 hits only when the path exists so the
  // parent-scoped tiers below can pick up the sessions tree.
  const tier0 = resolveSessionLayout(base);
  if (process.env.WORKFLOW_SESSION_DIR || existsSync(tier0.contract)) {
    return {
      ok: true,
      contract: tier0.contract,
      audit: tier0.audit,
      tier: 0,
      tag: null,
      parentId: null,
      pointer: null,
      recovered: false,
      root,
    };
  }

  // Integrity gate for tiers 1-4: they verify FK + rules_sha256 stamps,
  // which needs a readable live rules asset. An unreadable asset fails
  // closed (CHECK_FAIL, exit 4) - never a permissive resolution. Tier 0
  // keeps explicit-override byte parity; tier 5 delegates integrity to
  // state-derive.sh.
  if (live.error && (ses || envParent)) {
    return {
      root,
      ...integrityFail(`live rules asset unreadable (${live.error}): ${live.rules}`),
    };
  }

  // Tier 1 - own contract in the sessions tree (env id chain).
  if (ses) {
    const t1 = tierOwnContract(root, ses, { envParent, liveSha });
    if (t1?.error) return { root, ...t1 };
    if (t1) return { root, ok: true, ...t1, recovered: false };
  }

  // Tier 2 - registered parent pointer resolving the parent contract.
  let pointerParent = null;
  if (ses || envParent) {
    const t2 = tierParentPointer(root, ses, envParent, liveSha);
    if (t2?.error) return { root, ...t2 };
    if (t2) {
      pointerParent = t2.parent;
      const contract = readContractJson(t2.contractPath);
      if (contract) {
        const err = fkMismatch(contract, t2.parent) || rulesShaMismatch(contract, liveSha);
        if (err) return { root, ...integrityFail(err, t2.contractPath) };
        return {
          root,
          ok: true,
          contract: t2.contractPath,
          audit: auditOf(t2.contractPath),
          tier: 2,
          tag: TAG_POINTER,
          parentId: t2.parent,
          pointer: t2.pointerPath,
          recovered: false,
        };
      }
      // torn or missing parent contract: fall through; the WAL tier may
      // recover this scope
    }
  }

  // Tier 3 - env parent chain without a pointer.
  if (envParent) {
    const t3 = tierParentContract(root, envParent, liveSha);
    if (t3?.error) return { root, ...t3 };
    if (t3) return { root, ok: true, ...t3, pointer: null, recovered: false };
  }

  // Tier 4 - legacy slug-canonical layout (shadow-only, tagged `legacy:`).
  if (ses) {
    const t4 = tierLegacy(root, ses, liveSha);
    if (t4?.error) return { root, ...t4 };
    if (t4) return { root, ok: true, ...t4, pointer: null, recovered: false };
  }

  // Tier 5 - WAL recovery. Scope: env parent, else the registered pointer's
  // parent, else the session's own WAL (top-level sessions commit to it).
  const t5 = tierWal(root, envParent || pointerParent || ses || null);
  if (t5?.error) return { root, ...t5 };
  if (t5) return { root, ok: true, ...t5, pointer: null };

  // Tier 6 - fail closed: zero recoverable inputs. No stdout, exit nonzero.
  return {
    root,
    error: {
      exit: EXIT_MISSING,
      reason: "WF_CONTRACT_MISSING",
      why:
        ses || envParent
          ? `no contract, parent pointer or recoverable WAL for session '${ses || envParent}' under ${root}`
          : `no session identity and no discoverable envelope under ${root}`,
    },
  };
}

function usage() {
  return `usage: workflow-envelope-resolve.mjs [--json] [--tier0] [--] [base-dir]

Prints the resolved envelope contract path. Tier 0 (explicit flag/env) prints
the bare path, byte-identical to the pre-0.9 resolver; parent-scoped tiers
prefix the path with their tag (sessions:, pointer:, parent:, legacy:, wal:).
WF_WAL_RECOVERED is emitted on stderr when the WAL tier recovered the
envelope. Zero recoverable inputs print WF_CONTRACT_MISSING to stderr and
exit 3; integrity failures print CHECK_FAIL and exit 4.

  --json    one JSON line: {ok, contract, tier, tag, parent_id, ...}
  --tier0   pre-0.9 parity mode: resolveSessionLayout verbatim, exit 0
  base-dir  working directory for tier-0 discovery (default: cwd)

Root: OPENCODE_WORKFLOW_ROOT, else <engine-root>/.opencode/workflow.
Identity: OPENCODE_SESSION_ID (+ OPENCODE_PARENT_SESSION_ID) from the
environment - never a global mutable pointer.
`;
}

function parseArgv(argv) {
  const parsed = { base: null, json: false, tier0: false, help: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--") {
      if (parsed.base === null && i + 1 < argv.length) parsed.base = argv[++i];
    } else if (a === "--json") {
      parsed.json = true;
    } else if (a === "--tier0" || a === "--parity") {
      parsed.tier0 = true;
    } else if (a === "-h" || a === "--help") {
      parsed.help = true;
    } else if (a.startsWith("-")) {
      return { error: `unknown flag: ${a}` };
    } else if (parsed.base === null) {
      parsed.base = a;
    }
  }
  if (parsed.base === null) parsed.base = process.cwd();
  return parsed;
}

function main(argv) {
  const args = parseArgv(argv);
  if (args.error) {
    process.stderr.write(`workflow-envelope-resolve.mjs: ${args.error}\n\n${usage()}`);
    return EXIT_USAGE;
  }
  if (args.help) {
    process.stdout.write(usage());
    return EXIT_OK;
  }
  // --tier0: pre-0.9 parity mode, verbatim (harness escape hatch).
  if (args.tier0) {
    const layout = resolveSessionLayout(args.base);
    process.stdout.write(layout.contract + "\n");
    return EXIT_OK;
  }
  const r = resolveEnvelopeMultiTier(args.base);
  if (args.json) {
    process.stdout.write(
      JSON.stringify(
        r.error
          ? {
              ok: false,
              reason: r.error.reason,
              why: r.error.why,
              exit: r.error.exit,
              root: r.root,
            }
          : {
              ok: true,
              contract: r.contract,
              audit: r.audit,
              tier: r.tier,
              tag: r.tag,
              parent_id: r.parentId,
              pointer: r.pointer || null,
              recovered: r.recovered,
              root: r.root,
            },
      ) + "\n",
    );
    return r.error ? r.error.exit : EXIT_OK;
  }
  if (r.error) {
    process.stderr.write(`${r.error.reason}: ${r.error.why}\n`);
    return r.error.exit;
  }
  if (r.recovered) {
    process.stderr.write(`WF_WAL_RECOVERED: ${r.contract}\n`);
  }
  process.stdout.write((r.tag ? `${r.tag}:` : "") + r.contract + "\n");
  return EXIT_OK;
}

// Harness parity: the pre-0.9 resolver remains importable from this module.
export { resolveSessionLayout };

// Run as CLI only when executed directly; importers get pure functions.
if (process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url))) {
  process.exitCode = main(process.argv.slice(2));
}

