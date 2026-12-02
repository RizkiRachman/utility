#!/usr/bin/env node
/**
 * graphify-mcp - stdio MCP server that extracts a code graph from a source
 * directory using an OpenAI-compatible (OFM) gateway free-model endpoint.
 *
 * Zero runtime dependencies. Requires Node >= 22 (global fetch,
 * AbortSignal.timeout). Protocol: newline-delimited JSON-RPC 2.0 over
 * stdin/stdout. Methods: initialize, notifications/initialized, tools/list,
 * tools/call (tool "graphify"), ping.
 *
 * Secrets: the bearer key is read from OFM_KEY_FILE (path to a JSON file with
 * a "forwardKey" field) or OFM_KEY (raw token). The key is never logged,
 * echoed, or included in error output.
 */
import { createInterface } from 'node:readline'
import fs from 'node:fs'
import path from 'node:path'
import process from 'node:process'

const SERVER_NAME = 'graphify-mcp'
const SERVER_VERSION = '1.0.0'
const FALLBACK_PROTOCOL_VERSION = '2024-11-05'
const REQUEST_TIMEOUT_MS = 90_000
// Some free-lane models spend the entire completion budget on reasoning tokens
// and emit no content. Default high enough for a small graph, and retry once
// with double the budget when that happens.
const EXTRACT_MAX_TOKENS = Math.max(500, Number(process.env.OFM_MAX_TOKENS) || 2000)
const RETRY_MAX_TOKENS = EXTRACT_MAX_TOKENS * 2

const DEFAULT_ENDPOINT =
  process.env.OFM_ENDPOINT || 'http://127.0.0.1:41899/v1/chat/completions'
const DEFAULT_MODEL = process.env.OFM_MODEL || 'kilo-auto/free'

const SKIP_DIRS = new Set([
  'node_modules',
  '.git',
  'vendor',
  'dist',
  'build',
  '.cache',
  'sandbox',
  '.session',
])
const ALLOWED_EXTENSIONS = new Set([
  '.js',
  '.mjs',
  '.cjs',
  '.ts',
  '.py',
  '.sh',
  '.java',
  '.go',
  '.rs',
  '.rb',
  '.md',
  '.json',
])
// Credential carriers that must never be shipped to a third-party gateway.
const SKIP_FILE_NAMES = new Set([
  'settings.json',
  'secrets.json',
  'credentials.json',
  'forward-key.json',
])

const SYSTEM_PROMPT = `You extract a code dependency graph. Return ONLY one JSON object:
{"nodes":[{"id":"symbol","kind":"function|class|module|route|config","file":"rel/path"}],
 "edges":[{"from":"symbol","to":"symbol","type":"calls|imports|extends|uses"}]}
Rules: ids are bare symbol names exactly as written in the code. Only include symbols that actually appear in the file. The "file" field is exactly the FILE path given in the user message. No prose, no fences.`

// ---------- diagnostics (stderr only; stdout is the MCP protocol channel) ----------
function diag(message) {
  process.stderr.write(`[graphify-mcp] ${message}\n`)
}

// ---------- JSON-RPC framing ----------
function send(message) {
  process.stdout.write(JSON.stringify(message) + '\n')
}
function replyResult(id, result) {
  send({ jsonrpc: '2.0', id, result })
}
function replyError(id, code, message) {
  send({ jsonrpc: '2.0', id, error: { code, message } })
}

// ---------- tool definition ----------
const TOOL_DEF = {
  name: 'graphify',
  description:
    'Walk a source directory and extract a code graph (nodes/edges) per file using an ' +
    'OpenAI-compatible gateway model. Returns {files,skipped,nodes,edges,model}. ' +
    'WARNING: file contents are sent to a third-party free gateway; never point root at secrets.',
  inputSchema: {
    type: 'object',
    additionalProperties: false,
    required: ['root'],
    properties: {
      root: {
        type: 'string',
        description: 'Directory to walk (absolute or relative to the server cwd).',
      },
      max_files: {
        type: 'number',
        default: 12,
        description: 'Maximum number of files sent to the model.',
      },
      max_chars: {
        type: 'number',
        default: 5000,
        description: 'Truncate each file to this many characters before sending.',
      },
      model: { type: 'string', default: DEFAULT_MODEL, description: 'Model id on the gateway.' },
      endpoint: {
        type: 'string',
        default: DEFAULT_ENDPOINT,
        description: 'OpenAI-compatible chat/completions URL.',
      },
    },
  },
}
const TOOLS = [TOOL_DEF]

// ---------- key resolution (never logged or echoed) ----------
function resolveApiKey() {
  const keyFile = process.env.OFM_KEY_FILE
  if (keyFile && keyFile.trim()) {
    let raw
    try {
      raw = fs.readFileSync(path.resolve(keyFile.trim()), 'utf8')
    } catch {
      throw new Error('OFM_KEY_FILE points to an unreadable file')
    }
    let parsed
    try {
      parsed = JSON.parse(raw)
    } catch {
      throw new Error('OFM_KEY_FILE does not contain valid JSON')
    }
    const key = parsed?.forwardKey
    if (typeof key !== 'string' || !key.trim()) {
      throw new Error('OFM_KEY_FILE JSON has no non-empty "forwardKey" field')
    }
    return key.trim()
  }
  const rawKey = process.env.OFM_KEY
  if (rawKey && rawKey.trim()) return rawKey.trim()
  throw new Error('neither OFM_KEY_FILE nor OFM_KEY is set')
}

// ---------- walker ----------
function walk(root, maxFiles) {
  const files = []
  let skipped = 0
  const queue = [root]
  while (queue.length > 0) {
    const dir = queue.shift()
    let entries
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true })
    } catch {
      skipped++
      continue
    }
    for (const entry of entries) {
      if (entry.name.startsWith('.')) continue // dotfiles/dirs: no secrets, no cycles
      const full = path.join(dir, entry.name)
      if (entry.isDirectory()) {
        if (SKIP_DIRS.has(entry.name)) {
          skipped++
          continue
        }
        queue.push(full)
      } else if (entry.isFile()) {
        if (SKIP_FILE_NAMES.has(entry.name)) {
          skipped++
          continue
        }
        if (!ALLOWED_EXTENSIONS.has(path.extname(entry.name).toLowerCase())) continue
        if (files.length >= maxFiles) {
          skipped++
          continue
        }
        files.push(full)
      }
    }
  }
  files.sort()
  return { files, skipped }
}

// ---------- OFM call ----------
async function callOfmOnce({ endpoint, model, apiKey, source, relPath, maxTokens }) {
  const response = await fetch(endpoint, {
    method: 'POST',
    headers: { authorization: `Bearer ${apiKey}`, 'content-type': 'application/json' },
    body: JSON.stringify({
      model,
      messages: [
        { role: 'system', content: SYSTEM_PROMPT },
        { role: 'user', content: `FILE: ${relPath}\n\n${source}` },
      ],
      temperature: 0,
      max_tokens: maxTokens,
      stream: false,
    }),
    signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  })
  const payload = await response.json().catch(() => null)
  if (!response.ok) {
    const detail = payload?.error?.message || payload?.error || ''
    const text = typeof detail === 'string' ? detail : ''
    throw new Error(`gateway error: HTTP ${response.status}${text ? ` ${text.slice(0, 200)}` : ''}`)
  }
  const choice = payload?.choices?.[0]
  const content = choice?.message?.content
  if (typeof content !== 'string' || !content.trim()) {
    const err = new Error(`empty completion (finish=${choice?.finish_reason ?? '?'})`)
    err.reasoningExhausted = choice?.finish_reason === 'length'
    throw err
  }
  return content
}

async function callOfm(args) {
  try {
    return await callOfmOnce({ ...args, maxTokens: EXTRACT_MAX_TOKENS })
  } catch (err) {
    if (!err.reasoningExhausted) throw err
    diag(`${args.relPath}: reasoning exhausted ${EXTRACT_MAX_TOKENS} tokens, retrying with ${RETRY_MAX_TOKENS}`)
    return callOfmOnce({ ...args, maxTokens: RETRY_MAX_TOKENS })
  }
}

// ---------- defensive graph parsing ----------
function parseGraph(text, relPath) {
  const match = String(text).match(/\{[\s\S]*\}/)
  if (!match) throw new Error('no JSON object in model output')
  let parsed
  try {
    parsed = JSON.parse(match[0])
  } catch {
    throw new Error('unparseable JSON in model output')
  }
  const nodes = []
  const ids = new Set()
  for (const node of Array.isArray(parsed.nodes) ? parsed.nodes : []) {
    const id = String(node?.id ?? '').trim()
    if (!id || ids.has(id)) continue
    ids.add(id)
    nodes.push({ id, kind: String(node?.kind ?? 'symbol'), file: String(node?.file ?? relPath) })
  }
  const edges = []
  const edgeKeys = new Set()
  for (const edge of Array.isArray(parsed.edges) ? parsed.edges : []) {
    const from = String(edge?.from ?? '').trim()
    const to = String(edge?.to ?? '').trim()
    if (!from || !to) continue
    if (!ids.has(from) || !ids.has(to)) continue // keep only edges whose endpoints exist
    const type = String(edge?.type ?? 'uses')
    const key = `${from}\u0000${to}\u0000${type}`
    if (edgeKeys.has(key)) continue
    edgeKeys.add(key)
    edges.push({ from, to, type })
  }
  return { nodes, edges }
}

// ---------- helpers ----------
function toInt(value, fallback, min, max) {
  const n = Number(value)
  if (!Number.isFinite(n)) return fallback
  return Math.min(max, Math.max(min, Math.round(n)))
}

function toolError(message) {
  return { content: [{ type: 'text', text: message }], isError: true }
}

// ---------- graphify implementation ----------
async function graphify(args = {}) {
  const rootArg = args.root
  if (typeof rootArg !== 'string' || !rootArg.trim()) {
    return toolError("graphify: required argument 'root' (string) is missing or empty")
  }
  const root = path.resolve(rootArg.trim())
  let stat
  try {
    stat = fs.statSync(root)
  } catch {
    return toolError(`graphify: root is not accessible: ${root}`)
  }
  if (!stat.isDirectory()) {
    return toolError(`graphify: root is not a directory: ${root}`)
  }

  const maxFiles = toInt(args.max_files, 12, 1, 500)
  const maxChars = toInt(args.max_chars, 5000, 50, 200_000)
  const model =
    typeof args.model === 'string' && args.model.trim() ? args.model.trim() : DEFAULT_MODEL
  const endpoint =
    typeof args.endpoint === 'string' && args.endpoint.trim() ? args.endpoint.trim() : DEFAULT_ENDPOINT

  let apiKey
  try {
    apiKey = resolveApiKey()
  } catch (err) {
    return toolError(
      `graphify: no API key configured (${err.message}). Set OFM_KEY_FILE to a JSON file ` +
        'with a "forwardKey" field, or OFM_KEY to the raw bearer token.'
    )
  }

  const { files, skipped } = walk(root, maxFiles)
  diag(`root=${root} selected=${files.length} skipped=${skipped} model=${model} endpoint=${endpoint}`)

  const nodes = []
  const edges = []
  const nodeIds = new Set()
  const edgeKeys = new Set()
  let processed = 0
  let notProcessed = skipped

  for (const filePath of files) {
    const rel = path.relative(root, filePath)
    let source
    try {
      source = fs.readFileSync(filePath, 'utf8').slice(0, maxChars)
    } catch {
      notProcessed++
      diag(`${rel}: unreadable, skipped`)
      continue
    }
    try {
      const text = await callOfm({ endpoint, model, apiKey, source, relPath: rel })
      const { nodes: fileNodes, edges: fileEdges } = parseGraph(text, rel)
      for (const node of fileNodes) {
        if (nodeIds.has(node.id)) continue
        nodeIds.add(node.id)
        nodes.push(node)
      }
      for (const edge of fileEdges) {
        const key = `${edge.from}\u0000${edge.to}\u0000${edge.type}`
        if (edgeKeys.has(key)) continue
        edgeKeys.add(key)
        edges.push(edge)
      }
      processed++
      diag(`${rel}: ${fileNodes.length} nodes, ${fileEdges.length} edges`)
    } catch (err) {
      notProcessed++
      diag(`${rel}: extraction failed (${err.message})`)
    }
  }

  return {
    content: [
      {
        type: 'text',
        text: JSON.stringify(
          { files: processed, skipped: notProcessed, nodes, edges, model },
          null,
          2
        ),
      },
    ],
  }
}

// ---------- request dispatch ----------
function handleMessage(message) {
  if (!message || typeof message !== 'object') return
  if (message.jsonrpc !== '2.0') return
  const hasId = Object.prototype.hasOwnProperty.call(message, 'id')
  const { id, method, params } = message

  switch (method) {
    case 'initialize':
      if (!hasId) return
      replyResult(id, {
        protocolVersion:
          typeof params?.protocolVersion === 'string' && params.protocolVersion
            ? params.protocolVersion
            : FALLBACK_PROTOCOL_VERSION,
        capabilities: { tools: { listChanged: false } },
        serverInfo: { name: SERVER_NAME, version: SERVER_VERSION },
      })
      return
    case 'notifications/initialized':
      return // notification: no reply
    case 'ping':
      if (!hasId) return
      replyResult(id, {})
      return
    case 'tools/list':
      if (!hasId) return
      replyResult(id, { tools: TOOLS })
      return
    case 'tools/call': {
      if (!hasId) return
      const name = params?.name
      if (name !== 'graphify') {
        replyError(id, -32602, `unknown tool: ${String(name)}`)
        return
      }
      graphify(params?.arguments ?? {})
        .then((result) => replyResult(id, result))
        .catch((err) => replyResult(id, toolError(`graphify failed: ${err.message}`)))
      return
    }
    default:
      if (hasId) replyError(id, -32601, `method not found: ${String(method)}`)
  }
}

const rl = createInterface({ input: process.stdin, terminal: false, crlfDelay: Infinity })
rl.on('line', (line) => {
  const trimmed = line.trim()
  if (!trimmed) return
  let message
  try {
    message = JSON.parse(trimmed)
  } catch {
    diag('ignoring malformed (non-JSON) input line')
    return
  }
  handleMessage(message)
})
rl.on('close', () => process.exit(0))
