#!/usr/bin/env node
/**
 * smoke-test.mjs - drives graphify-mcp over stdio like a real MCP client.
 *
 * Speaks newline-delimited JSON-RPC 2.0: initialize, notifications/initialized,
 * ping, tools/list, then tools/call "graphify" against the tiny ./fixture dir.
 * Uses the live OFM endpoint; the bearer key is read from the key file and is
 * never printed. Prints PASS/FAIL counts and exits nonzero on any failure.
 * If the free lane is rate limited, the server's stderr diagnostics (gateway
 * status) are printed and the test fails honestly.
 */
import { spawn } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import process from 'node:process'

const HERE = path.dirname(fileURLToPath(import.meta.url))
const SERVER = path.join(HERE, 'server.mjs')
const FIXTURE = path.join(HERE, 'fixture')
const KEY_FILE = process.env.OFM_KEY_FILE || ''
const ENDPOINT = process.env.OFM_ENDPOINT || 'http://127.0.0.1:41899/v1/chat/completions'
const MODEL = process.env.OFM_MODEL || 'kilo-auto/free'
const REQUEST_TIMEOUT_MS = 300_000 // worst case: per-file 90s upstream timeout

// ---------- tiny fixture (idempotent) ----------
const FIXTURE_FILES = {
  'util.js': [
    'export function add(a, b) {',
    '  return a + b',
    '}',
    '',
    'export function greet(name) {',
    '  return "hi " + name',
    '}',
    '',
  ].join('\n'),
  'calc.js': [
    'import { add } from "./util.js"',
    '',
    'export function total(items) {',
    '  let sum = 0',
    '  for (const item of items) sum = add(sum, item)',
    '  return sum',
    '}',
    '',
  ].join('\n'),
  'main.js': [
    'import { total } from "./calc.js"',
    'import { greet } from "./util.js"',
    '',
    'export function run(items) {',
    '  return greet("world") + ": " + total(items)',
    '}',
    '',
  ].join('\n'),
}

function ensureFixture() {
  fs.mkdirSync(FIXTURE, { recursive: true })
  for (const [name, content] of Object.entries(FIXTURE_FILES)) {
    const file = path.join(FIXTURE, name)
    if (!fs.existsSync(file)) fs.writeFileSync(file, content)
  }
}

// ---------- stdio MCP client ----------
class StdioMcpClient {
  constructor(env) {
    this.stderr = []
    this.pending = new Map()
    this.nextId = 1
    this.child = spawn(process.execPath, [SERVER], { env, stdio: ['pipe', 'pipe', 'pipe'] })
    this.child.stdout.setEncoding('utf8')
    let buffer = ''
    this.child.stdout.on('data', (chunk) => {
      buffer += chunk
      let newlineAt
      while ((newlineAt = buffer.indexOf('\n')) !== -1) {
        const line = buffer.slice(0, newlineAt).trim()
        buffer = buffer.slice(newlineAt + 1)
        if (!line) continue
        let message
        try {
          message = JSON.parse(line)
        } catch {
          continue
        }
        if (message && message.id !== undefined && this.pending.has(message.id)) {
          const pending = this.pending.get(message.id)
          this.pending.delete(message.id)
          clearTimeout(pending.timer)
          pending.resolve(message)
        }
      }
    })
    this.child.stderr.on('data', (chunk) => this.stderr.push(String(chunk)))
    this.child.on('error', () => {})
  }

  request(method, params) {
    const id = this.nextId++
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id)
        reject(new Error(`timeout (${REQUEST_TIMEOUT_MS}ms) waiting for ${method}`))
      }, REQUEST_TIMEOUT_MS)
      this.pending.set(id, { resolve, timer })
      this.child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n')
    })
  }

  notify(method, params) {
    this.child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method, params }) + '\n')
  }

  stderrText(maxChars = 800) {
    return this.stderr.join('').trim().slice(0, maxChars)
  }

  async close() {
    this.child.stdin.end()
    await new Promise((resolve) => setTimeout(resolve, 150))
    if (this.child.exitCode === null && !this.child.killed) this.child.kill('SIGTERM')
  }
}

// ---------- assertions ----------
let passCount = 0
let failCount = 0
function check(name, ok, detail) {
  if (ok) {
    passCount++
    console.log(`PASS ${name}`)
  } else {
    failCount++
    console.log(`FAIL ${name}${detail ? ` - ${detail}` : ''}`)
  }
}

async function main() {
  ensureFixture()

  if (!fs.existsSync(KEY_FILE)) {
    console.log(`FAIL key file not found at ${KEY_FILE} - cannot run live extraction`)
    console.log('\nPASS 0 / FAIL 1')
    process.exit(1)
  }

  const env = { ...process.env, OFM_KEY_FILE: KEY_FILE, OFM_ENDPOINT: ENDPOINT, OFM_MODEL: MODEL }
  delete env.OFM_KEY

  const client = new StdioMcpClient(env)
  try {
    // 1. initialize
    const initRes = await client.request('initialize', {
      protocolVersion: '2024-11-05',
      capabilities: {},
      clientInfo: { name: 'smoke-test', version: '1.0.0' },
    })
    check(
      'initialize: protocolVersion echoed as non-empty string',
      typeof initRes?.result?.protocolVersion === 'string' && initRes.result.protocolVersion.length > 0,
      `got ${JSON.stringify(initRes?.result?.protocolVersion)}`
    )
    check(
      'initialize: serverInfo.name === graphify-mcp',
      initRes?.result?.serverInfo?.name === 'graphify-mcp',
      `got ${JSON.stringify(initRes?.result?.serverInfo)}`
    )
    check(
      'initialize: capabilities.tools present',
      Boolean(initRes?.result?.capabilities?.tools),
      `got ${JSON.stringify(initRes?.result?.capabilities)}`
    )

    // 2. initialized notification (no reply expected; just send it)
    client.notify('notifications/initialized', {})

    // 3. ping
    const pingRes = await client.request('ping', {})
    check(
      'ping: returns empty result object',
      pingRes?.result !== undefined && pingRes?.error === undefined && Object.keys(pingRes.result).length === 0
    )

    // 4. tools/list
    const listRes = await client.request('tools/list', {})
    const tools = Array.isArray(listRes?.result?.tools) ? listRes.result.tools : []
    const graphifyTool = tools.find((tool) => tool?.name === 'graphify')
    check(
      'tools/list: graphify tool listed',
      Boolean(graphifyTool),
      `tools=${JSON.stringify(tools.map((tool) => tool?.name))}`
    )
    check(
      'tools/list: graphify inputSchema requires root',
      Array.isArray(graphifyTool?.inputSchema?.required) && graphifyTool.inputSchema.required.includes('root'),
      `required=${JSON.stringify(graphifyTool?.inputSchema?.required)}`
    )

    // 5. tools/call graphify against the fixture (max_files: 2 to stay friendly to the free lane)
    let graph = null
    let callError = ''
    try {
      const callRes = await client.request('tools/call', {
        name: 'graphify',
        arguments: { root: FIXTURE, max_files: 2 },
      })
      if (callRes?.result?.isError) {
        callError = callRes.result.content?.[0]?.text || 'tool error'
      } else {
        const text = callRes?.result?.content?.find((block) => block?.type === 'text')?.text
        try {
          graph = JSON.parse(text)
        } catch {
          callError = `result content is not valid JSON: ${String(text).slice(0, 200)}`
        }
      }
    } catch (err) {
      callError = err.message
    }

    const expectedKeys = ['edges', 'files', 'model', 'nodes', 'skipped']
    const shapeOk =
      graph !== null &&
      JSON.stringify(Object.keys(graph).sort()) === JSON.stringify(expectedKeys) &&
      Number.isFinite(graph.files) &&
      Number.isFinite(graph.skipped) &&
      Array.isArray(graph.nodes) &&
      Array.isArray(graph.edges) &&
      typeof graph.model === 'string' &&
      graph.model.length > 0
    check(
      'graphify: result shape is exactly {files,skipped,nodes,edges,model} with correct types',
      shapeOk,
      callError || (graph ? `keys=${JSON.stringify(Object.keys(graph))}` : 'no result')
    )

    const nodeIds = new Set((graph?.nodes ?? []).map((node) => node?.id))
    const edgesOk = graph !== null && graph.edges.every((edge) => nodeIds.has(edge.from) && nodeIds.has(edge.to))
    check(
      'graphify: every edge endpoint exists in nodes',
      edgesOk,
      graph ? `${graph.edges.length} edges` : callError
    )

    const fixtureSymbols = new Set(['add', 'greet', 'total', 'run'])
    const hasFixtureNode =
      graph !== null &&
      graph.nodes.length > 0 &&
      graph.nodes.some(
        (node) => fixtureSymbols.has(node?.id) || String(node?.file ?? '').includes('fixture')
      )
    check(
      'graphify: at least one node from the fixture',
      hasFixtureNode,
      graph ? `nodes=${JSON.stringify(graph.nodes).slice(0, 200)}` : callError
    )

    if (graph && graph.files === 0) {
      console.log('NOTE: upstream extracted 0 files (rate limit or gateway error). Server diagnostics:')
      console.log(client.stderrText() || '(no stderr diagnostics)')
    }
  } finally {
    await client.close()
  }

  // 6. missing key → clean MCP tool error (separate server instance, no key env)
  {
    const noKeyEnv = { ...process.env }
    delete noKeyEnv.OFM_KEY_FILE
    delete noKeyEnv.OFM_KEY
    const noKeyClient = new StdioMcpClient(noKeyEnv)
    try {
      await noKeyClient.request('initialize', { protocolVersion: '2024-11-05', capabilities: {} })
      noKeyClient.notify('notifications/initialized', {})
      const res = await noKeyClient.request('tools/call', {
        name: 'graphify',
        arguments: { root: FIXTURE },
      })
      const text = res?.result?.content?.[0]?.text || ''
      let leaked = false
      try {
        leaked = text.includes(JSON.parse(fs.readFileSync(KEY_FILE, 'utf8')).forwardKey)
      } catch {
        leaked = false
      }
      const cleanError = res?.result?.isError === true && /OFM_KEY/.test(text) && !leaked
      check('missing key: clean MCP tool error, key never leaked', cleanError, `text=${text.slice(0, 200)}`)
    } catch (err) {
      check('missing key: clean MCP tool error, key never leaked', false, err.message)
    } finally {
      await noKeyClient.close()
    }
  }

  console.log(`\nPASS ${passCount} / FAIL ${failCount}`)
  process.exit(failCount === 0 ? 0 : 1)
}

main().catch((err) => {
  console.error(`smoke-test crashed: ${err.message}`)
  console.log(`\nPASS ${passCount} / FAIL ${failCount}`)
  process.exit(1)
})
