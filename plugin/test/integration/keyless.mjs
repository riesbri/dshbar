// Keyless end-to-end check against an installed, unmodified DeepSeek Harness
// at a version listed in plugin/package.json.
//
//   DSH_PREFIX=<npm prefix with @deepseek-ai/dsh and @deepseek-ai/dsh-llm-mock-server>
//   WORK=<empty scratch directory>  node test/integration/keyless.mjs [scenario...]
//
// Everything runs in an isolated DSH_HOME and status directory; no API key, no
// dshline-rust, no frontend changes. The plugin is loaded from this checkout
// through a --patch overlay with the locally built helper.

import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, readdirSync, realpathSync, watch, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { dirname, join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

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
const askUser = require.resolve('@deepseek-ai/dsh-tool-ask-user')
const home = join(work, 'dsh-home')
const statusDir = join(work, 'status')
mkdirSync(home, { recursive: true })

function overlay(name, extra = []) {
  const rows = [
    `    - id: dshbar-status\n      name: ${JSON.stringify(plugin)}\n      config:\n        helper: ${JSON.stringify(helper)}`,
    ...extra,
  ]
  const path = join(work, `${name}.yml`)
  writeFileSync(path, `- insert:\n${rows.join('\n')}\n`)
  return path
}

const answerers = `    - id: dshbar-test-answerers\n      name: ${JSON.stringify(join(here, 'answerers.mjs'))}\n      config:\n        delayMs: 1500`
const askTool = `    - id: tool-ask-user-test\n      name: ${JSON.stringify(askUser)}`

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
  let watcher
  const arm = () => { try { watcher ??= watch(statusDir, capture) } catch { /* not yet created */ } }
  const timer = setInterval(() => { arm(); capture() }, 2)
  return { seen, capture, stop: () => { clearInterval(timer); watcher?.close() } }
}

const LONG_TEXT = 'DshBar keyless status check. '.repeat(12)
const escalate = JSON.stringify({ command: 'echo dshbar', description: 'status check', sandbox_permissions: 'workspace-write', justification: 'keyless approval check' })

async function run(name, { sequence, toolName, toolArguments, extra = [], args = [], prompt = 'say hi' }) {
  const server = await startMockLlmServer({ sequence, repeatLast: true, toolName, toolArguments, chunkDelayMs: 40, chunkSize: 8, successText: LONG_TEXT, apiKey: 'mock-key' })
  const observer = observe()
  const started = performance.now()
  const child = spawn(dsh, ['--profile', 'headless', '--patch', overlay(name, extra), ...args, '--json', prompt], {
    env: {
      ...process.env, DSH_HOME: home, DSHBAR_STATUS_DIR: statusDir, DSHBAR_STATUS_DEBUG: '1',
      DEEPSEEK_BASE_URL: `${server.baseURL}/v1`, DEEPSEEK_API_KEY: 'mock-key',
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  })
  let stdout = ''
  let stderr = ''
  child.stdout.on('data', d => { stdout += d })
  child.stderr.on('data', d => { stderr += d })
  const code = await new Promise(resolve => child.on('close', resolve))
  const elapsed = Math.round(performance.now() - started)
  observer.capture()
  observer.stop()
  await server.close()
  const records = [...observer.seen.values()]
  const remaining = existsSync(statusDir) ? readdirSync(statusDir) : []
  lastStderr = stderr
  const stats = stderr.match(/dshbar-status: (\{.*\})/)?.[1]
  return { name, code, elapsed, records, remaining, stdout, stderr, stats: stats && JSON.parse(stats), server }
}

let lastStderr = ''
const states = r => r.map(x => x.state).filter((s, i, a) => s !== a[i - 1])
const scenarios = {
  async basic() {
    const r = await run('basic', {
      sequence: ['tool_call_success', 'slow_success'], toolName: 'bash', toolArguments: escalate,
      extra: [answerers], args: ['--permission-mode', 'read-only'],
    })
    assert.equal(r.code, 0, r.stderr)
    assert.equal(r.records.length, 1, 'one root session, one record')
    const seq = states(r.records[0])
    assert.deepEqual(r.remaining, [], 'record removed on exit')
    for (const s of ['waiting', 'working', 'approval', 'tool', 'generating']) assert.ok(seq.includes(s), `${s} in ${seq}`)
    // Headless exits right after its turn: the final Ready may be superseded by removal on exit.
    const last = r.records[0].at(-1)
    if (last.state === 'ready') assert.equal(last.turn_outcome, 'completed')
    const tool = r.records[0].find(x => x.state === 'tool')
    assert.equal(tool.tool_label, 'Bash')
    return { ...r, seq }
  },
  async question() {
    const r = await run('question', {
      sequence: ['tool_call_success', 'success'], toolName: 'ask_user_question',
      toolArguments: JSON.stringify({ questions: [{ id: 'q1', question: 'Pick one', options: [{ label: 'A' }, { label: 'B' }] }] }),
      extra: [answerers, askTool],
    })
    // Answered by a (test) human after 1.5 s: shown as a running tool, never as an inferred question.
    assert.equal(r.code, 0, r.stderr)
    const seq = states(r.records[0])
    assert.ok(!seq.includes('question') && seq.includes('tool'), `${seq}`)
    return { ...r, seq }
  },
  async questionNoAnswerer() {
    // ask_user_question with no answerer fails NO_PROVIDER at once: no false question state.
    const r = await run('question-no-answerer', {
      sequence: ['tool_call_success', 'success'], toolName: 'ask_user_question',
      toolArguments: JSON.stringify({ questions: [{ id: 'q1', question: 'Pick one', options: [{ label: 'A' }, { label: 'B' }] }] }),
      extra: [askTool],
    })
    assert.equal(r.code, 0, r.stderr)
    const seq = states(r.records[0])
    assert.ok(!seq.includes('question'), `${seq}`)
    return { ...r, seq }
  },
  async noAnswerer() {
    // No answerer: approval is decided 'unavailable' immediately and ask_user_question is absent.
    const r = await run('no-answerer', {
      sequence: ['tool_call_success', 'success'], toolName: 'bash', toolArguments: escalate,
      args: ['--permission-mode', 'read-only'],
    })
    // The audit pair is appended and decided 'unavailable' in the same tick: no false approval state.
    const seq = states(r.records[0] ?? [])
    assert.ok(!seq.includes('approval'), `${seq}`)
    return { ...r, seq }
  },
  async reasoning() {
    // The mock sends all reasoning chunks at once; thinking is observable only if a write lands in that window.
    const r = await run('reasoning', { sequence: ['reasoning_success'] })
    assert.equal(r.code, 0, r.stderr)
    return { ...r, seq: states(r.records[0]) }
  },
  async error() {
    const r = await run('error', { sequence: ['auth_error'] })
    const last = r.records[0]?.at(-1)
    return { ...r, seq: states(r.records[0] ?? []), outcome: last?.turn_outcome }
  },
  async resume() {
    const first = await run('resume-a', { sequence: ['success'] })
    const sessionId = first.stdout.match(/"sessionId":"([^"]+)"/)?.[1]
    assert.ok(sessionId, 'session id from --json output')
    const r = await run('resume-b', { sequence: ['success'], args: ['--session-id', sessionId], prompt: 'again' })
    assert.equal(r.code, 0, r.stderr)
    // Headless starts its live turn at once, so the first record may already be working; what
    // matters is that nothing from the replayed history (turn 1, completed) is ever published.
    const live = r.records[0]
    assert.ok(live.slice(0, -1).every(x => x.turn_outcome === undefined), 'no completion from history')
    assert.ok(live.every(x => x.turn === undefined || x.turn === 2), JSON.stringify(live.map(x => x.turn)))
    assert.equal(live.at(-1).turn_outcome, 'completed')
    return { ...r, seq: states(r.records[0]), resumedTurn: r.records[0].at(-1).turn }
  },
}

const selected = process.argv.slice(2).length ? process.argv.slice(2) : Object.keys(scenarios)
const results = {}
for (const name of selected) {
  try {
    const r = await scenarios[name]()
    results[name] = {
      ok: true, code: r.code, elapsedMs: r.elapsed, states: r.seq, revisions: r.records.map(x => x.length),
      remaining: r.remaining.length, writer: r.stats, ...(r.outcome && { outcome: r.outcome }),
      ...(r.resumedTurn !== undefined && { resumedTurn: r.resumedTurn }),
      sample: r.records[0]?.find(x => x.state === 'ready' && x.turn_outcome) ?? r.records[0]?.at(-1),
    }
  } catch (error) {
    results[name] = { ok: false, error: String(error?.stack ?? error).slice(0, 2000), diagnostics: lastStderr.split('\n').filter(l => l.startsWith('dshbar-status')).join('\n') }
  }
}
console.log(JSON.stringify(results, null, 2))
process.exitCode = Object.values(results).every(r => r.ok) ? 0 : 1
