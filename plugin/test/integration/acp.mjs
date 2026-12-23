// Keyless lifecycle check through the stock `dsh --profile acp` stdio server.
//
//   DSH_PREFIX=<npm prefix with @deepseek-ai/dsh and @deepseek-ai/dsh-llm-mock-server>
//   WORK=<empty scratch directory>  node test/integration/acp.mjs [scenario...]
//
// The ACP client speaks newline-delimited JSON-RPC (initialize, session/new,
// session/prompt, session/close) and answers the agent's session/request_permission
// requests itself, exercising the real ACP approval path. Everything runs in an
// isolated DSH_HOME and status directory with no API key.

import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, readdirSync, realpathSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { dirname, join } from 'node:path'
import { createInterface } from 'node:readline'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { startDelayedSseProxy } from './sse-delay.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const plugin = join(here, '../../src/index.js')
const helper = realpathSync(join(here, '../../../.build/debug/dshbar-status-writer'))
const prefix = process.env.DSH_PREFIX
const work = process.env.WORK
assert.ok(prefix && work, 'set DSH_PREFIX and WORK')
assert.ok(existsSync(helper), 'build the helper first: swift build --product dshbar-status-writer')
const require = createRequire(join(prefix, 'package.json'))
const dsh = join(prefix, 'node_modules/.bin/dsh')
const { startMockLlmServer } = await import(pathToFileURL(require.resolve('@deepseek-ai/dsh-llm-mock-server')))
const home = join(work, 'dsh-home')
const statusDir = join(work, 'status')
const project = join(work, 'project')
mkdirSync(home, { recursive: true })
mkdirSync(project, { recursive: true })

const LONG_TEXT = 'DshBar keyless status check. '.repeat(12)
const escalate = JSON.stringify({ command: 'echo dshbar', description: 'status check', sandbox_permissions: 'danger-full-access', justification: 'keyless approval check' })
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))

function overlay(name) {
  const path = join(work, `${name}.yml`)
  writeFileSync(path, `- insert:\n    - id: dshbar-status\n      name: ${JSON.stringify(plugin)}\n      config:\n        helper: ${JSON.stringify(helper)}\n`)
  return path
}

/** Observe every published revision of every record until the host exits. */
function observe() {
  const seen = new Map()
  const capture = () => {
    let names = []
    try { names = readdirSync(statusDir) } catch { return }
    for (const name of names) {
      if (!name.endsWith('.json')) continue
      try {
        const record = JSON.parse(readFileSync(join(statusDir, name), 'utf8'))
        const list = seen.get(name) ?? []
        if (list.at(-1)?.revision !== record.revision) list.push(record)
        seen.set(name, list)
      } catch { /* replaced mid-read */ }
    }
  }
  const timer = setInterval(capture, 2)
  return { seen, capture, stop: () => clearInterval(timer) }
}

const states = list => list.map(x => x.state).filter((s, i, a) => s !== a[i - 1])
const live = () => (existsSync(statusDir) ? readdirSync(statusDir).filter(n => n.endsWith('.json')) : [])

/** Start one stock ACP host and a raw ACP client; permission requests are answered after a delay. */
async function startHost(name, server, { permissionDelayMs = 400, baseURL = server.baseURL } = {}) {
  const observer = observe()
  const child = spawn(dsh, ['--profile', 'acp', '--patch', overlay(name)], {
    env: {
      ...process.env, DSH_HOME: home, DSHBAR_STATUS_DIR: statusDir, DSHBAR_STATUS_DEBUG: '1',
      DEEPSEEK_BASE_URL: `${baseURL}/v1`, DEEPSEEK_API_KEY: 'mock-key',
    },
    stdio: ['pipe', 'pipe', 'pipe'],
  })
  let stderr = ''
  child.stderr.on('data', d => { stderr += d })
  const pending = new Map()
  const notifications = []
  const permissionRequests = []
  let nextId = 1
  const call = (method, params) => new Promise((resolve, reject) => {
    const id = nextId++
    pending.set(id, { resolve, reject, method })
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`)
  })
  createInterface({ input: child.stdout }).on('line', (line) => {
    let message
    try { message = JSON.parse(line) } catch { return }
    if (message.id !== undefined && pending.has(message.id)) {
      const { resolve, reject, method } = pending.get(message.id)
      pending.delete(message.id)
      message.error ? reject(new Error(`${method}: ${JSON.stringify(message.error)}`)) : resolve(message.result)
    } else if (message.id !== undefined && message.method === 'session/request_permission') {
      permissionRequests.push(message.params)
      setTimeout(() => {
        if (child.stdin.destroyed) return
        child.stdin.write(`${JSON.stringify({
          jsonrpc: '2.0', id: message.id,
          result: { outcome: { outcome: 'selected', optionId: 'allow-once' } },
        })}\n`)
      }, permissionDelayMs)
    } else if (message.method !== undefined) {
      notifications.push(message)
    }
  })
  const closed = new Promise(resolve => child.on('close', (code, signal) => resolve({ code, signal })))
  const shutdown = async () => {
    try { child.stdin.end() } catch { /* already closed */ }
    let exit = await Promise.race([closed, sleep(5000).then(() => 'timeout')])
    if (exit === 'timeout') {
      try { child.kill('SIGKILL') } catch { /* gone */ }
      exit = await Promise.race([closed, sleep(1000).then(() => ({ code: null, signal: 'SIGKILL' }))])
    }
    observer.capture()
    observer.stop()
    return { exit, stderr }
  }
  return {
    child, call, shutdown, observer, notifications, permissionRequests,
    capture: () => observer.capture(),
    records: () => [...observer.seen.values()],
    get stderr() { return stderr },
  }
}

function writerStats(stderr) {
  return [...stderr.matchAll(/dshbar-status: (\{[^}]*\})/g)].map(m => JSON.parse(m[1])).at(-1)
}

const scenarios = {
  async lifecycle() {
    const serverOptions = {
      sequence: ['tool_call_success', 'slow_success'], repeatLast: true, toolName: 'bash', toolArguments: escalate,
      chunkDelayMs: 40, chunkSize: 8, successText: LONG_TEXT, apiKey: 'mock-key',
    }
    const server = await startMockLlmServer(serverOptions)
    const host = await startHost('lifecycle', server)
    try {
      const init = await host.call('initialize', {
        protocolVersion: 1, clientCapabilities: {}, clientInfo: { name: 'dshbar-test', version: '0' },
      })
      assert.equal(init.protocolVersion, 1)
      assert.ok(init.agentCapabilities?.sessionCapabilities?.close)
      const session = await host.call('session/new', { cwd: project, mcpServers: [] })
      assert.ok(session.sessionId)
      await sleep(250)
      host.capture()
      const initial = host.records()
      assert.equal(initial.length, 1, 'one root session, one record')
      assert.deepEqual(states(initial[0]), ['ready'], 'ready before the first prompt')
      assert.equal(live().length, 1)

      const prompt = await host.call('session/prompt', {
        sessionId: session.sessionId, prompt: [{ type: 'text', text: 'say hi' }],
      })
      assert.equal(prompt.stopReason, 'end_turn')
      await sleep(250)
      host.capture()
      const records = host.records()
      assert.equal(records.length, 1)
      const seq = states(records[0])
      for (const s of ['ready', 'working', 'waiting', 'tool', 'approval', 'generating']) assert.ok(seq.includes(s), `${s} in ${seq}`)
      assert.equal(seq.at(-1), 'ready')
      const final = records[0].at(-1)
      assert.equal(final.state, 'ready')
      assert.equal(final.turn_outcome, 'completed')
      assert.equal(final.turn, 1)
      assert.ok(Number.isSafeInteger(final.turn_ended_uptime_ms) && final.turn_ended_uptime_ms > 0)
      assert.ok(final.tokens_per_second > 0)
      assert.equal(records[0].find(x => x.state === 'tool')?.tool_label, 'Bash')
      assert.equal(host.permissionRequests.length, 1, 'one session/request_permission round trip')
      assert.deepEqual(host.permissionRequests[0].options.map(o => o.optionId), ['allow-once', 'reject-once'])

      assert.deepEqual(await host.call('session/close', { sessionId: session.sessionId }), {})
      await sleep(300)
      host.capture()
      assert.deepEqual(live(), [], 'record removed when its ACP session closes')
      const notes = host.notifications.filter(n => n.method === 'session/update').map(n => n.params?.update?.sessionUpdate)
      assert.ok(notes.includes('tool_call') && notes.includes('agent_message_chunk'), JSON.stringify(notes))
      const shutdown = await host.shutdown()
      await Promise.race([server.close().catch(() => {}), sleep(1000)])
      const writer = writerStats(shutdown.stderr)
      assert.equal(shutdown.exit.code, 0, shutdown.stderr)
      assert.equal(writer.failures, 0)
      assert.equal(writer.faults, 0)
      assert.equal(writer.removals, 1)
      return { ok: true, states: seq, final, upstreamUpdates: [...new Set(notes)], writer, remaining: live().length, permissionRequests: host.permissionRequests.length }
    } catch (error) {
      try { await host.shutdown() } catch {}
      await Promise.race([server.close().catch(() => {}), sleep(1000)])
      throw error
    }
  },

  async thinking() {
    const serverOptions = {
      sequence: ['reasoning_success'], repeatLast: true, chunkDelayMs: 0, chunkSize: 4,
      reasoningText: 'Checking the status lifecycle step by step. '.repeat(4), successText: LONG_TEXT, apiKey: 'mock-key',
    }
    const server = await startMockLlmServer(serverOptions)
    const proxy = await startDelayedSseProxy(server.baseURL, 60)
    const host = await startHost('thinking', server, { baseURL: proxy.url })
    try {
      await host.call('initialize', { protocolVersion: 1, clientCapabilities: {} })
      const session = await host.call('session/new', { cwd: project, mcpServers: [] })
      const prompt = await host.call('session/prompt', {
        sessionId: session.sessionId, prompt: [{ type: 'text', text: 'reason about it' }],
      })
      assert.equal(prompt.stopReason, 'end_turn')
      await sleep(250)
      host.capture()
      const records = host.records()
      assert.equal(records.length, 1)
      const seq = states(records[0])
      for (const s of ['ready', 'working', 'waiting', 'thinking', 'generating']) assert.ok(seq.includes(s), `${s} in ${seq}`)
      assert.equal(records[0].at(-1).turn_outcome, 'completed')
      assert.deepEqual(await host.call('session/close', { sessionId: session.sessionId }), {})
      await sleep(250)
      const shutdown = await host.shutdown()
      await Promise.race([server.close().catch(() => {}), sleep(1000)])
      await Promise.race([proxy.close(), sleep(1000)])
      const writer = writerStats(shutdown.stderr)
      assert.equal(shutdown.exit.code, 0, shutdown.stderr)
      assert.equal(writer.failures, 0)
      assert.equal(writer.faults, 0)
      assert.deepEqual(live(), [])
      return { ok: true, states: seq, writer }
    } catch (error) {
      try { await host.shutdown() } catch {}
      await Promise.race([server.close().catch(() => {}), sleep(1000)])
      await Promise.race([proxy.close(), sleep(1000)])
      throw error
    }
  },

  async twoRoots() {
    const server = await startMockLlmServer({
      sequence: ['slow_success'], repeatLast: true, toolName: 'bash', toolArguments: escalate,
      chunkDelayMs: 30, chunkSize: 8, successText: LONG_TEXT, apiKey: 'mock-key',
    })
    const host = await startHost('two-roots', server)
    try {
      await host.call('initialize', { protocolVersion: 1, clientCapabilities: {} })
      const a = await host.call('session/new', { cwd: project, mcpServers: [] })
      const b = await host.call('session/new', { cwd: project, mcpServers: [] })
      assert.ok(a.sessionId && b.sessionId && a.sessionId !== b.sessionId)
      await sleep(250)
      host.capture()
      assert.equal(host.records().length, 2, 'two roots, two records')
      assert.deepEqual(live().length, 2)
      const [ra, rb] = await Promise.all([
        host.call('session/prompt', { sessionId: a.sessionId, prompt: [{ type: 'text', text: 'first root' }] }),
        host.call('session/prompt', { sessionId: b.sessionId, prompt: [{ type: 'text', text: 'second root' }] }),
      ])
      assert.equal(ra.stopReason, 'end_turn')
      assert.equal(rb.stopReason, 'end_turn')
      await sleep(250)
      host.capture()
      const records = host.records()
      assert.equal(records.length, 2, 'no child or phantom record')
      assert.equal(new Set(records.map(r => r[0].pid)).size, 1, 'one ACP host process')
      assert.equal(new Set(records.map(r => r[0].instance_id.split('-').slice(-1)[0])).size, 2, 'independent root keys')
      const per = records.map(list => ({
        states: states(list),
        final: { state: list.at(-1).state, turn: list.at(-1).turn, outcome: list.at(-1).turn_outcome },
      }))
      for (const p of per) {
        assert.deepEqual(p.final, { state: 'ready', turn: 1, outcome: 'completed' })
        for (const s of ['ready', 'working', 'waiting', 'generating']) assert.ok(p.states.includes(s), `${s} in ${p.states}`)
      }
      assert.deepEqual(await host.call('session/close', { sessionId: a.sessionId }), {})
      await sleep(300)
      assert.equal(live().length, 1, 'closing one ACP session removes only its record')
      assert.deepEqual(await host.call('session/close', { sessionId: b.sessionId }), {})
      await sleep(300)
      assert.deepEqual(live(), [], 'closing the second ACP session removes the last record')
      const shutdown = await host.shutdown()
      await Promise.race([server.close().catch(() => {}), sleep(1000)])
      const writer = writerStats(shutdown.stderr)
      assert.equal(shutdown.exit.code, 0, shutdown.stderr)
      assert.equal(writer.failures, 0)
      assert.equal(writer.faults, 0)
      assert.equal(writer.removals, 2)
      return { ok: true, perRecord: per, writer, remaining: live().length }
    } catch (error) {
      try { await host.shutdown() } catch {}
      await Promise.race([server.close().catch(() => {}), sleep(1000)])
      throw error
    }
  },
}

const selected = process.argv.slice(2).length ? process.argv.slice(2) : Object.keys(scenarios)
const results = {}
for (const name of selected) {
  try {
    results[name] = await scenarios[name]()
  } catch (error) {
    results[name] = { ok: false, error: String(error?.stack ?? error).slice(0, 2000) }
  }
}
process.stdout.write(`${JSON.stringify(results, null, 2)}\n`, () => {
  process.exitCode = Object.values(results).every(r => r.ok) ? 0 : 1
})
