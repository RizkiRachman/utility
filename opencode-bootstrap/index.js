// opencode-bootstrap — startup reconcile loop for declared external skills.
// v1 trial. At every OpenCode boot: missing -> install, upstream drift ->
// reinstall (force-latest), unchanged -> silent skip. NEVER blocks boot:
// the reconcile runs fire-and-forget; every failure is one notify line and
// is retried on the next startup.
//
// Conventions copied from /opt/engine/plugins/opencode-workflow-guard/index.js
// (ESM, v2 { id, setup } + server factory + default export).

import { execFile } from "node:child_process";
import {
  appendFileSync,
  existsSync,
  readFileSync,
  renameSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

// ---------------------------------------------------------------------------
// Path constants
// ---------------------------------------------------------------------------
const PLUGIN_DIR = dirname(fileURLToPath(import.meta.url));
const REGISTRY_PATH = join(PLUGIN_DIR, "registry.json");
const REGISTRY_TMP = `${REGISTRY_PATH}.tmp`;
const PROVENANCE_PATH = join(PLUGIN_DIR, "provenance.log");
const LOCK_PATH = join(PLUGIN_DIR, "reconcile.lock");

// Install-root guesses, first match wins. Observed default of
// `npx skills add -g --yes` is the cross-agent global store ~/.agents/skills.
const INSTALL_ROOT_GUESSES = [
  () => join(homedir(), ".agents", "skills"),
  () => join(homedir(), ".config", "opencode", "skill"),
  () => join(process.cwd(), ".opencode", "skill"),
];

// Future kinds register here with their own list file + install argv builder.
// v1 ships only the "skills" kind.
const KINDS = {
  skills: {
    listPath: join(PLUGIN_DIR, "skills.list"),
    installArgv: (repo) => ["npx", "-y", "skills", "add", repo, "-g", "--yes"],
    installRoots: INSTALL_ROOT_GUESSES,
  },
};

const LOCK_STALE_MS = 60_000; // stale-lock takeover threshold
const SHA_TIMEOUT_MS = 5_000; // github drift-check budget
const INSTALL_TIMEOUT_MS = 300_000; // npx download + clone budget

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------
function notify(line) {
  try {
    console.log(line);
  } catch {
    /* never throw from notify */
  }
}

function describeErr(err) {
  const text = String((err && err.message) || err || "unknown error");
  return text.split("\n")[0].slice(0, 160);
}

function parseEntries(listPath) {
  const entries = [];
  let raw;
  try {
    raw = readFileSync(listPath, "utf8");
  } catch {
    return entries; // missing list -> nothing to reconcile
  }
  for (const line of raw.split("\n")) {
    const text = line.trim();
    if (!text || text.startsWith("#")) continue;
    const repo = text.replace(/^skills:/, ""); // future kind-prefixed entries
    if (!/^[^\s/]+\/[^\s/]+$/.test(repo)) continue; // only owner/repo in v1
    entries.push({ kind: "skills", repo, name: repo.split("/")[1] });
  }
  return entries;
}

// ---------------------------------------------------------------------------
// Registry + provenance + single-flight lock
// ---------------------------------------------------------------------------
function readRegistry() {
  try {
    const parsed = JSON.parse(readFileSync(REGISTRY_PATH, "utf8"));
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

// Atomic write: temp file + rename so a crash never leaves a torn registry.
function writeRegistryAtomic(registry) {
  writeFileSync(REGISTRY_TMP, `${JSON.stringify(registry, null, 2)}\n`);
  renameSync(REGISTRY_TMP, REGISTRY_PATH);
}

function acquireLock() {
  let knownStale = false;
  try {
    const stat = statSync(LOCK_PATH);
    if (Date.now() - stat.mtimeMs < LOCK_STALE_MS) return false; // in flight
    knownStale = true;
  } catch {
    /* no lock file: proceed */
  }
  const payload = JSON.stringify({ pid: process.pid, started_at: new Date().toISOString() });
  try {
    writeFileSync(LOCK_PATH, payload, { flag: "wx" });
    return true;
  } catch (err) {
    if (err && err.code !== "EEXIST") {
      try {
        writeFileSync(LOCK_PATH, payload);
        return true;
      } catch {
        return false;
      }
    }
    // EEXIST: decide takeover (stale) vs lost race (fresh) with a re-stat.
    if (!knownStale) {
      try {
        const stat = statSync(LOCK_PATH);
        if (Date.now() - stat.mtimeMs < LOCK_STALE_MS) return false;
      } catch {
        return false; // vanished mid-race: let the next run take it
      }
    }
    try {
      writeFileSync(LOCK_PATH, payload); // stale-lock takeover
      return true;
    } catch {
      return false;
    }
  }
}

function releaseLock() {
  try {
    unlinkSync(LOCK_PATH);
  } catch {
    /* best effort */
  }
}

// ---------------------------------------------------------------------------
// Upstream drift check
// ---------------------------------------------------------------------------
async function fetchHeadSha(repo) {
  const url = `https://api.github.com/repos/${repo}/commits/HEAD`;
  const response = await fetch(url, {
    signal: AbortSignal.timeout(SHA_TIMEOUT_MS),
    headers: {
      Accept: "application/vnd.github+json",
      "User-Agent": "opencode-bootstrap",
    },
  });
  if (!response.ok) throw new Error(`github api ${response.status}`);
  const data = await response.json();
  if (!data || typeof data.sha !== "string" || data.sha.length === 0) {
    throw new Error("github api response missing sha");
  }
  return data.sha;
}

// ---------------------------------------------------------------------------
// Install (explicit argv, no shell strings)
// ---------------------------------------------------------------------------
function classifyInstallError(err) {
  if (err && err.code === "ENOENT") return "npx not found (ENOENT)";
  if (err && err.killed) return "timeout (install killed)";
  const blob = `${(err && err.message) || ""} ${(err && err.stderr) || ""} ${(err && err.stdout) || ""}`.toLowerCase();
  if (
    blob.includes("enotfound") ||
    blob.includes("econnrefused") ||
    blob.includes("etimedout") ||
    blob.includes("eai_again") ||
    blob.includes("network") ||
    blob.includes("timeout")
  ) {
    return "network error";
  }
  if (
    blob.includes("repository could not be found") ||
    blob.includes("does not exist") ||
    blob.includes("not found") ||
    blob.includes("404")
  ) {
    return "repo not found or inaccessible";
  }
  return describeErr(err);
}

async function installSkill(kindName, repo) {
  const kind = KINDS[kindName];
  const argv = kind.installArgv(repo);
  try {
    await execFileAsync(argv[0], argv.slice(1), {
      cwd: homedir(),
      timeout: INSTALL_TIMEOUT_MS,
      shell: false,
      env: { ...process.env, CI: "1" },
    });
    return { ok: true };
  } catch (err) {
    return { ok: false, reason: classifyInstallError(err) };
  }
}

// ---------------------------------------------------------------------------
// Discovery predicate (AC7): read-only, never deletes anything.
// ---------------------------------------------------------------------------
function locateInstall(kindName, name) {
  for (const toRoot of KINDS[kindName].installRoots) {
    let root;
    try {
      root = toRoot();
    } catch {
      continue;
    }
    const dir = join(root, name);
    if (!existsSync(dir)) continue;
    const checks = { dirFound: true, skillMd: false, frontmatterName: false, selfCheck: false };
    const skillMdPath = join(dir, "SKILL.md");
    if (existsSync(skillMdPath)) {
      checks.skillMd = true;
      try {
        const raw = readFileSync(skillMdPath, "utf8");
        const frontmatter = raw.match(/^---\r?\n([\s\S]*?)\r?\n---/);
        if (frontmatter) {
          const nameLine = frontmatter[1].match(/^name:\s*(.+?)\s*$/m);
          if (nameLine && nameLine[1] === name) checks.frontmatterName = true;
        }
      } catch {
        /* unreadable SKILL.md -> frontmatter check stays false */
      }
    }
    checks.selfCheck = existsSync(join(dir, "scripts", "self_check.py"));
    return { path: dir, checks };
  }
  return null;
}

function discoveryLine(kindName, repo, name) {
  const found = locateInstall(kindName, name);
  if (!found) {
    notify(`bootstrap: discovery ${repo} partial missing=install-dir`);
    return;
  }
  const missing = [];
  if (!found.checks.skillMd) missing.push("SKILL.md");
  if (!found.checks.frontmatterName) missing.push("frontmatter:name");
  if (!found.checks.selfCheck) missing.push("scripts/self_check.py");
  if (missing.length === 0) {
    notify(`bootstrap: discovery ${repo} ok path=${found.path}`);
  } else {
    notify(`bootstrap: discovery ${repo} partial missing=${missing.join(",")}`);
  }
}

// ---------------------------------------------------------------------------
// Reconcile
// ---------------------------------------------------------------------------
async function reconcileEntry(entry, registry) {
  const { repo, name, kind } = entry;
  let sha;
  try {
    sha = await fetchHeadSha(repo);
  } catch (err) {
    notify(`bootstrap: drift check failed for ${repo} — keeping current version (${describeErr(err)})`);
    return "drift-check-failed";
  }
  const marker = registry[repo] ? registry[repo].sha : undefined;
  const installed = locateInstall(kind, name);
  let action;
  if (!marker || !installed) {
    action = "install"; // never installed, hand-deleted, or untracked
  } else if (marker !== sha) {
    action = "update"; // upstream drift: force-latest
  } else {
    discoveryLine(kind, repo, name); // unchanged: silent skip, read-only verify
    return "skipped";
  }

  const result = await installSkill(kind, repo);
  if (!result.ok) {
    notify(`bootstrap: skill ${name} failed to install — ${result.reason}`);
    return "failed";
  }
  registry[repo] = { kind, name, sha, updated_at: new Date().toISOString() };
  try {
    writeRegistryAtomic(registry);
  } catch (err) {
    notify(`bootstrap: registry write failed for ${repo} — ${describeErr(err)}`);
  }
  try {
    appendFileSync(PROVENANCE_PATH, `${new Date().toISOString()} ${action} ${repo} ${sha} ok\n`);
  } catch {
    /* best effort */
  }
  discoveryLine(kind, repo, name);
  return action;
}

async function runReconcile() {
  const summary = { installed: 0, updated: 0, skipped: 0, failed: 0, driftCheckFailed: 0 };
  try {
    if (!acquireLock()) return summary; // single-flight: another run owns the lock
    try {
      const registry = readRegistry();
      for (const kindName of Object.keys(KINDS)) {
        for (const entry of parseEntries(KINDS[kindName].listPath)) {
          try {
            const result = await reconcileEntry(entry, registry);
            if (result === "install") summary.installed += 1;
            else if (result === "update") summary.updated += 1;
            else if (result === "skipped") summary.skipped += 1;
            else if (result === "drift-check-failed") summary.driftCheckFailed += 1;
            else summary.failed += 1;
          } catch (err) {
            summary.failed += 1;
            notify(`bootstrap: entry ${entry.repo} crashed — ${describeErr(err)} (retried next startup)`);
          }
        }
      }
    } finally {
      releaseLock();
    }
  } catch (err) {
    notify(`bootstrap: reconcile error — ${describeErr(err)} (retried next startup)`);
  }
  return summary;
}

// ---------------------------------------------------------------------------
// Plugin entrypoints (fire-and-forget: never blocks OpenCode boot)
// ---------------------------------------------------------------------------
let started = false;
function startOnce(directory) {
  if (started) return;
  started = true;
  runReconcile(directory).catch((err) => {
    notify(`bootstrap: reconcile crashed — ${describeErr(err)}`);
  });
}

const v2 = {
  id: "opencode-bootstrap",
  async setup(ctx) {
    const directory = ctx && ctx.location ? ctx.location.directory : undefined;
    startOnce(directory);
  },
};

const server = async ({ directory } = {}) => {
  startOnce(directory);
  return {}; // no hooks: reconcile is fire-and-forget
};

export { classifyInstallError, runReconcile, startOnce, v2, server };
export default { ...v2, server };
