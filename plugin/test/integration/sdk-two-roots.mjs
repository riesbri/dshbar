// Two live root sessions in one stock `dsh --profile sdk` host, one delegating to an
// in-process subagent. Expect exactly two records (no child record), independent
// lifecycles, and removal on shutdown.
//
//   DSH_PREFIX=<npm prefix> WORK=<empty scratch dir> node test/integration/sdk-two-roots.mjs

import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, realpathSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { dirname, join } from 'node:path'
import { createInterface } from 'node:readline'
import { fileURLToPath, pathToFileURL } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const plugin = join(here, '../../src/index.js')
const helper = realpathSync(join(here, '../../../.build/debug/dshbar-status-writer'))
const prefix = process.env.DSH_PREFIX
const work = process.env.WORK
assert.ok(prefix && work && existsSync(helper))
const require = createRequire(join(prefix, 'package.json'))
const { startMockLlmServer } = await import(pathToFileURL(require.resolve('@deepseek-ai/dsh-llm-mock-server')))
const statusDir = join(work, 'status')
mkdirSync(join(work, 'dsh-home'), { recursive: true })
const overlay = join(work, 'sdk.yml')
writeFileSync(overlay, `- insert:\n    - id: dshbar-status\n      name: ${JSON.stringify(plugin)}\n      config:\n        helper: ${JSON.stringify(helper)}\n`)

let requests = 0
const server = await startMockLlmServer({
  sequence: ['tool_call_success', 'slow_success'], repeatLast: true, chunkDelayMs: 30, chunkSize: 8,
  successText: 'two root sessions in one host. '.repeat(6), apiKey: 'mock-key', toolName: 'subagent',
  toolArguments: JSON.stringify({ description: 'child status check', prompt: 'say hi' }),
  onEvent: event => { if (event.type === 'request') requests++ },
})
const child = spawn(join(prefix, 'node_modules/.bin/dsh'), ['--profile', 'sdk', '--patch', overlay], {
  env: {
    ...process.env, DSH_HOME: join(work, 'dsh-home'), DSHBAR_STATUS_DIR: statusDir, DSHBAR_STATUS_DEBUG: '1',
    DEEPSEEK_BASE_URL: `${server.baseURL}/v1`, DEEPSEEK_API_KEY: 'mock-key',
  },
  stdio: ['pipe', 'pipe', 'pipe'],
})
let stderr = ''
child.stderr.on('data', d => { stderr += d })
const pending = new Map()
const notifications = []
let nextId = 1
createInterface({ input: child.stdout }).on('line', line => {
  let message
  try { message = JSON.parse(line) } catch { return }
  if (message.id !== undefined && pending.has(message.id)) {
    const { resolve, reject } = pending.get(message.id)
    pending.delete(message.id)
    message.error ? reject(new Error(JSON.stringify(message.error))) : resolve(message.result)
  } else if (message.method) {
    notifications.push(message)
  }
})
const call = (method, params) => new Promise((resolve, reject) => {
  const id = nextId++
  pending.set(id, { resolve, reject })
  child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`)
})

const seen = new Map()
const timer = setInterval(() => {
  let names = []
  try { names = readdirSync(statusDir) } catch { return }
  for (const name of names) {
    if (name.startsWith('.') || !name.endsWith('.json')) continue
    try {
      const record = JSON.parse(readFileSync(join(statusDir, name), 'utf8'))
      const list = seen.get(name) ?? []
      if (list.at(-1)?.revision !== record.revision) list.push(record)
      seen.set(name, list)
    } catch { /* replaced mid-read */ }
  }
}, 2)

const result = {}
try {
  await call('initialize', { cwd: work, provider: 'deepseek-official', model: 'deepseek-flash' })
  const a = `session-${randomUUID()}`
  const b = `session-${randomUUID()}`
  await call('session/prompt', { sessionId: a, contentBlocks: [{ type: 'text', text: 'delegate something' }] })
  await call('session/prompt', { sessionId: b, contentBlocks: [{ type: 'text', text: 'say hi' }] })
  await Promise.all([call('session/wait', { sessionId: a }), call('session/wait', { sessionId: b })])
  await new Promise(r => setTimeout(r, 300))
  const started = notifications.filter(n => n.method === 'subagent.started').map(n => n.params)
  const live = [...seen.entries()]
  result.subagentsStarted = started.length
  result.records = live.length
  result.perRecord = live.map(([name, list]) => ({
    key: name.split('-').at(-1).slice(0, 16),
    states: list.map(x => x.state).filter((s, i, all) => s !== all[i - 1]),
    revisions: list.length,
    final: { state: list.at(-1).state, turn: list.at(-1).turn, outcome: list.at(-1).turn_outcome, ended: list.at(-1).turn_ended_uptime_ms, tokensPerSecond: list.at(-1).tokens_per_second },
  }))
  result.distinctPids = new Set(live.map(([name]) => name.split('-')[0])).size
  await call('shutdown')
  await new Promise(resolve => child.on('close', resolve))
  clearInterval(timer)
  result.remainingAfterShutdown = existsSync(statusDir) ? readdirSync(statusDir).length : 0
  result.mockRequests = requests
  result.writer = stderr.match(/dshbar-status: (\{.*\})/)?.[1]
  assert.ok(started.length >= 1, 'a subagent ran in-process')
  assert.equal(result.records, 2, 'two roots, no child record')
  assert.equal(result.distinctPids, 1, 'one host process')
  for (const r of result.perRecord) {
    assert.equal(r.final.outcome, 'completed', JSON.stringify(r))
    assert.ok(Number.isSafeInteger(r.final.ended) && r.final.ended > 0, 'settlement timestamp retained')
    assert.ok(r.final.tokensPerSecond > 0, 'matched completed-call speed retained in Ready')
  }
  assert.equal(result.remainingAfterShutdown, 0)
  result.ok = true
} catch (error) {
  result.ok = false
  result.error = String(error?.stack ?? error).slice(0, 1500)
  result.stderr = stderr.slice(-1500)
  child.kill('SIGKILL')
} finally {
  clearInterval(timer)
  await server.close()
}
console.log(JSON.stringify(result, null, 2))
process.exitCode = result.ok ? 0 : 1
