import assert from 'node:assert/strict'
import { existsSync, mkdirSync, mkdtempSync, readdirSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { test } from 'node:test'
import { apply, contain, trustedHelper } from '../src/index.js'

const built = fileURLToPath(new URL('../../.build/debug/dshbar-status-writer', import.meta.url))
const helper = existsSync(built) ? realpathSync(built) : built
const applyHelper = existsSync('/bin/echo') ? realpathSync('/bin/echo') : undefined

function fakeContext() {
  const listeners = new Map()
  const effects = []
  return {
    listeners, effects,
    on: (name, fn) => listeners.set(name, fn),
    effect: (fn) => effects.push(fn),
    get: () => undefined,
  }
}

test('contain: exceptions never escape and listeners always return undefined', () => {
  let faults = 0
  const safe = contain(() => { faults++ })
  assert.equal(safe(() => { throw new Error('boom') })(), undefined)
  assert.equal(safe(() => true)(), undefined)
  assert.equal(faults, 1)
})

test('inactive unless opted in on macOS with a trusted helper', () => {
  for (const config of [{ enabled: false, helper }, { helper: '/nonexistent' }, { helper: 'relative' }]) {
    const ctx = fakeContext()
    apply(ctx, config)
    assert.equal(ctx.listeners.size, 0, JSON.stringify(config))
    assert.equal(ctx.effects.length, 0)
  }
})

test('wired plugin: malformed payloads are contained; disposal removes records', { skip: !existsSync(helper) }, async () => {
  const root = mkdtempSync(join(tmpdir(), 'dshbar-index-'))
  process.env.DSHBAR_STATUS_DIR = join(root, 'status')
  try {
    const ctx = fakeContext()
    apply(ctx, { helper })
    assert.deepEqual([...ctx.listeners.keys()].sort(), [
      'agent/assistant-stream', 'agent/created', 'agent/disposed', 'agent/status', 'session/disposed', 'session/event',
    ])
    for (const fn of ctx.listeners.values()) {
      assert.equal(fn(undefined), undefined)
      assert.equal(fn(null, null), undefined)
      assert.equal(fn({ agent: { get session() { throw new Error('hostile getter') } } }), undefined)
    }
    const dispose = ctx.effects[0]()
    const session = { id: 's1', header: { cwd: '/x/project' } }
    ctx.listeners.get('agent/created')({ agent: { session } })
    ctx.listeners.get('session/event')(session, { type: 'turn/start', data: { turn: 1 }, seq: 1 })
    const dir = process.env.DSHBAR_STATUS_DIR
    for (let i = 0; i < 100 && !(existsSync(dir) && readdirSync(dir).length === 1); i++) await new Promise(r => setTimeout(r, 20))
    assert.equal(readdirSync(dir).length, 1)
    dispose()
    assert.deepEqual(readdirSync(dir), [])
  } finally {
    delete process.env.DSHBAR_STATUS_DIR
    rmSync(root, { recursive: true, force: true })
  }
})
