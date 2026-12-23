import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import { existsSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { test } from 'node:test'
import { Writer } from '../src/writer.js'
import { trustedHelper } from '../src/index.js'

class FakeChild extends EventEmitter {
  constructor(args, input) {
    super()
    this.args = args
    this.input = input
    this.killed = undefined
    this.stdout = new EventEmitter()
    this.stdin = { on() {}, end: (data) => { this.input = data } }
  }

  kill(signal) { this.killed = signal }
  finish(code, output) {
    if (output !== undefined) this.stdout.emit('data', output)
    this.emit('close', code)
  }
}

function harness({ skew = 0 } = {}) {
  let clock = 50_000
  const children = []
  const timers = []
  const unlinked = []
  const unlinkErrors = new Map() // key -> errno code thrown by the fallback unlink
  const syncCalls = []
  let syncStatus = 0
  const writer = new Writer({
    helper: '/fake/helper', pid: 4242, now: () => clock, directory: '/fake/dir',
    spawn: (_helper, args) => { const child = new FakeChild(args); children.push(child); return child },
    spawnSync: (_helper, args) => { syncCalls.push(args); return { status: syncStatus } },
    unlink: path => {
      unlinked.push(path)
      const code = unlinkErrors.get(path.slice(path.lastIndexOf('-') + 1, -5))
      if (code) throw Object.assign(new Error(code), { code })
    },
    setTimer: (fn, ms) => { const timer = { fn, ms, cleared: false }; timers.push(timer); return timer },
    clearTimer: timer => { if (timer) timer.cleared = true },
    defer: fn => fn(),
  })
  const h = {
    writer, children, timers, unlinked, syncCalls, unlinkErrors,
    advance: ms => { clock += ms },
    setSyncStatus: code => { syncStatus = code },
    last: () => children.at(-1),
    ready: () => {
      writer.start()
      h.last().finish(0, `1700000000 123456 ${clock + skew}\n`)
      h.last().finish(0) // sweep
    },
    /** Fail every helper run until the writer withdraws (30 s of failures). */
    failUntilWithdrawn: () => {
      for (let i = 0; i < 20; i++) {
        h.last().finish(1)
        if (h.writer.withdrawn) return
        h.advance(h.timers.filter(t => !t.cleared && t.ms !== 2000).at(-1).ms)
        h.fireBackoff()
      }
      throw new Error('never withdrew')
    },
    fireBackoff: () => {
      const timer = timers.filter(t => !t.cleared && t.ms !== 2000).at(-1)
      timer.cleared = true
      timer.fn()
    },
  }
  return h
}

const record = (state) => () => ({ observed_uptime_ms: 1, state })

test('startup resolves identity, rejects clock disagreement, sweeps before writing', () => {
  const h = harness()
  h.writer.write('aaaaaaaaaaaaaaaa', record('ready'))
  assert.equal(h.children.length, 0, 'nothing is written before identity is known')
  h.writer.start()
  assert.deepEqual(h.last().args, ['identity', '4242'])
  h.last().finish(0, '1700000000 123456 50000\n')
  assert.deepEqual(h.last().args, ['sweep', '4242'])
  h.last().finish(0)
  assert.deepEqual(h.last().args, ['write', '4242', 'aaaaaaaaaaaaaaaa'])
  const body = JSON.parse(h.last().input)
  assert.deepEqual(body, {
    version: 2, instance_id: '4242-1700000000-123456-aaaaaaaaaaaaaaaa', pid: 4242,
    process_start_sec: 1700000000, process_start_usec: 123456, revision: 1, observed_uptime_ms: 1, state: 'ready',
  })
  for (const [output, code] of [['1700000000 123456 52000', 0], ['garbage', 0], ['0 0 50000', 0]]) {
    const bad = harness()
    bad.writer.start()
    bad.last().finish(code, output)
    assert.equal(bad.writer.state, 'disabled', output)
    bad.writer.write('aaaaaaaaaaaaaaaa', record('ready'))
    assert.equal(bad.children.length, 1)
  }
})

test('regression: a host event loop blocked during startup is not mistaken for clock disagreement', () => {
  // The identity result can be handled seconds after the helper read its clock (Harness boot).
  const h = harness()
  h.writer.start()
  const issued = 50_000
  h.advance(4_000)
  h.last().finish(0, `1700000000 123456 ${issued + 5}\n`)
  assert.equal(h.writer.state, 'ready')
  // A reading outside the issue-to-handling window still disables publication.
  for (const raw of [issued - 1_500, issued + 4_000 + 1_500]) {
    const bad = harness()
    bad.writer.start()
    bad.advance(4_000)
    bad.last().finish(0, `1700000000 123456 ${raw}\n`)
    assert.equal(bad.writer.state, 'disabled', String(raw))
  }
})

test('a helper that cannot run at startup is retried; only a mismatch disables', () => {
  const h = harness()
  h.writer.write('aaaaaaaaaaaaaaaa', record('ready'))
  h.writer.start()
  h.last().finish(null) // killed by the timeout, e.g. a first launch being scanned
  assert.equal(h.writer.state, 'starting')
  h.fireBackoff()
  assert.deepEqual(h.last().args, ['identity', '4242'])
  h.last().finish(0, '1700000000 123456 50000\n')
  assert.equal(h.writer.state, 'ready')
  const g = harness()
  g.writer.start()
  for (let i = 0; i < 3; i++) {
    g.last().finish(1)
    if (g.writer.state === 'disabled') break
    g.fireBackoff()
  }
  assert.equal(g.writer.state, 'disabled', 'gives up after three attempts')
  assert.equal(g.children.length, 3)
})

test('latest value wins per session and revisions are monotonic', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('waiting'))
  const first = h.last()
  for (const state of ['thinking', 'generating', 'tool']) h.writer.write('aaaaaaaaaaaaaaaa', record(state))
  h.writer.write('bbbbbbbbbbbbbbbb', record('ready'))
  assert.equal(h.children.length, 3, 'one helper at a time')
  first.finish(0)
  assert.equal(JSON.parse(h.last().input).state, 'tool')
  assert.equal(JSON.parse(h.last().input).revision, 2)
  h.last().finish(0)
  assert.equal(JSON.parse(h.last().input).instance_id.endsWith('bbbbbbbbbbbbbbbb'), true)
  h.last().finish(0)
  assert.equal(h.children.length, 5, 'bursts coalesce: 4 updates of one session cost 2 writes')
  assert.equal(h.writer.pending.size, 0)
})

test('a disposed session is never recreated by an in-flight write', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('generating'))
  const inFlight = h.last()
  h.writer.remove('aaaaaaaaaaaaaaaa')
  h.writer.write('aaaaaaaaaaaaaaaa', record('ignored-after-remove-is-a-new-session-key-only'))
  h.writer.remove('aaaaaaaaaaaaaaaa')
  inFlight.finish(0)
  assert.deepEqual(h.last().args, ['remove', '4242', 'aaaaaaaaaaaaaaaa'])
  h.last().finish(0)
  assert.equal(h.children.length, 4)
  assert.equal(h.writer.onDisk.size, 0)
  // Removing something never issued needs no helper run.
  h.writer.remove('cccccccccccccccc')
  assert.equal(h.children.length, 4)
})

test('failures back off, newer values supersede retries, recovery resets, 30 s fails closed', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('waiting'))
  h.last().finish(0)
  h.writer.write('aaaaaaaaaaaaaaaa', record('thinking'))
  h.last().finish(1)
  assert.equal(h.timers.filter(t => t.ms === 100).length, 1)
  h.writer.write('aaaaaaaaaaaaaaaa', record('generating'))
  assert.equal(h.children.length, 4, 'no helper while backing off')
  h.fireBackoff()
  assert.equal(JSON.parse(h.last().input).state, 'generating')
  h.last().finish(0)
  assert.equal(h.writer.backoff, 100, 'success resets the backoff')
  const backoffs = []
  h.writer.write('aaaaaaaaaaaaaaaa', record('tool'))
  for (let i = 0; i < 12; i++) {
    h.last().finish(1)
    if (h.writer.withdrawn) break
    backoffs.push(h.timers.at(-1).ms)
    h.advance(h.timers.at(-1).ms)
    h.fireBackoff()
  }
  assert.deepEqual(backoffs.slice(0, 7), [100, 200, 400, 800, 1600, 3200, 5000])
  assert.deepEqual(h.unlinked, ['/fake/dir/4242-1700000000-123456-aaaaaaaaaaaaaaaa.json'])
  assert.equal(h.writer.onDisk.size, 0)
  assert.equal(h.timers.at(-1).ms, 30_000, 'withdrawn: low-frequency recovery only')
})

test('regression: a write that failed, timed out or was killed may be on disk and is still removed', () => {
  // The helper can rename the record into place and then fail (or be killed) before exiting 0.
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('generating'))
  h.last().finish(1)
  h.writer.remove('aaaaaaaaaaaaaaaa')
  h.fireBackoff()
  assert.deepEqual(h.last().args, ['remove', '4242', 'aaaaaaaaaaaaaaaa'])
  h.last().finish(0)
  assert.equal(h.writer.onDisk.size, 0)
  // Unacknowledged writes are included in shutdown cleanup too.
  const g = harness()
  g.ready()
  g.writer.write('bbbbbbbbbbbbbbbb', record('generating'))
  g.last().finish(null) // killed by the timeout
  g.writer.close()
  assert.deepEqual(g.syncCalls, [['remove', '4242', 'bbbbbbbbbbbbbbbb']])
})

test('regression: after failing closed, the newest state is republished once the helper recovers', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('ready'))
  h.writer.write('bbbbbbbbbbbbbbbb', record('ready'))
  h.last().finish(0)
  h.last().finish(0)
  // Both sessions are idle: the tracker publishes nothing new. The next helper run fails for 30 s.
  h.writer.write('aaaaaaaaaaaaaaaa', record('working'))
  for (let i = 0; i < 20; i++) {
    h.last().finish(1)
    if (h.writer.withdrawn) break
    h.advance(h.timers.at(-1).ms)
    h.fireBackoff()
  }
  assert.equal(h.writer.withdrawn, true)
  assert.equal(h.unlinked.length, 2, 'both records withdrawn')
  // No tracker activity: recovery is driven by the writer's own newest state.
  const runs = h.children.length
  h.fireBackoff()
  assert.equal(h.children.length, runs + 1)
  h.last().finish(0)
  h.last().finish(0)
  const republished = h.children.slice(runs).map(c => [c.args[2], JSON.parse(c.input).state])
  assert.deepEqual(republished, [['aaaaaaaaaaaaaaaa', 'working'], ['bbbbbbbbbbbbbbbb', 'ready']])
  assert.equal(h.writer.withdrawn, false)
  assert.deepEqual([...h.writer.onDisk].sort(), ['aaaaaaaaaaaaaaaa', 'bbbbbbbbbbbbbbbb'])
})

test('regression: a fallback unlink that fails keeps the cleanup obligation until removal succeeds', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('generating'))
  h.writer.write('bbbbbbbbbbbbbbbb', record('generating'))
  h.last().finish(0)
  h.last().finish(0)
  h.writer.remove('bbbbbbbbbbbbbbbb') // disposed; its removal will fail along with everything else
  h.writer.write('aaaaaaaaaaaaaaaa', record('tool'))
  h.unlinkErrors.set('aaaaaaaaaaaaaaaa', 'EACCES')
  h.unlinkErrors.set('bbbbbbbbbbbbbbbb', 'ENOTDIR')
  h.failUntilWithdrawn()
  assert.deepEqual([...h.writer.onDisk].sort(), ['aaaaaaaaaaaaaaaa', 'bbbbbbbbbbbbbbbb'], 'nothing forgotten')
  // The disposed session is queued for removal only; the live one for its newest state.
  assert.equal(h.writer.pending.get('bbbbbbbbbbbbbbbb') !== undefined && typeof h.writer.pending.get('bbbbbbbbbbbbbbbb'), 'symbol')
  assert.equal(typeof h.writer.pending.get('aaaaaaaaaaaaaaaa'), 'function')
  // The helper recovers: the obligation is discharged through it and the live state republished.
  h.fireBackoff()
  const recovered = []
  for (let i = 0; i < 2; i++) { recovered.push(h.last().args.slice(0, 3).join(' ')); h.last().finish(0) }
  assert.deepEqual(recovered.sort(), ['remove 4242 bbbbbbbbbbbbbbbb', 'write 4242 aaaaaaaaaaaaaaaa'])
  assert.deepEqual([...h.writer.onDisk], ['aaaaaaaaaaaaaaaa'])
})

test('regression: an unlink reporting absence discharges the obligation', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('generating'))
  h.last().finish(0)
  h.writer.remove('aaaaaaaaaaaaaaaa')
  h.unlinkErrors.set('aaaaaaaaaaaaaaaa', 'ENOENT')
  h.failUntilWithdrawn()
  assert.equal(h.writer.onDisk.size, 0)
  assert.equal(h.writer.pending.size, 0, 'nothing to retry for a disposed, absent record')
})

test('regression: a failed recovery write while withdrawn is withdrawn again at once', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('generating'))
  h.failUntilWithdrawn()
  const before = h.unlinked.length
  // Recovery attempt: the helper may rename the record into place and still report failure.
  h.fireBackoff()
  assert.equal(h.last().args[0], 'write')
  h.last().finish(1)
  assert.equal(h.unlinked.length, before + 1, 'the possibly published recovery record is withdrawn immediately')
  assert.equal(h.writer.onDisk.size, 0)
  assert.equal(h.timers.filter(t => !t.cleared && t.ms !== 2000).at(-1).ms, 30_000)
})

test('regression: a session disposed during recovery is removed, never republished', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('generating'))
  h.unlinkErrors.set('aaaaaaaaaaaaaaaa', 'EACCES')
  h.failUntilWithdrawn()
  h.writer.remove('aaaaaaaaaaaaaaaa')
  const disposedAt = h.children.length
  h.fireBackoff()
  assert.deepEqual(h.last().args, ['remove', '4242', 'aaaaaaaaaaaaaaaa'])
  h.last().finish(1) // still failing: withdraw again, keep the obligation
  assert.deepEqual([...h.writer.onDisk], ['aaaaaaaaaaaaaaaa'])
  h.fireBackoff()
  assert.deepEqual(h.last().args, ['remove', '4242', 'aaaaaaaaaaaaaaaa'])
  h.last().finish(0)
  assert.equal(h.writer.onDisk.size, 0)
  assert.deepEqual(h.children.slice(disposedAt).map(c => c.args[0]), ['remove', 'remove'], 'no write after disposal')
  assert.equal(h.writer.latest.size, 0)
})

test('bounded: prolonged failure with session churn keeps obligations and queues finite', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('generating'))
  for (const key of [...Array(300).keys()].map(i => i.toString(16).padStart(16, '0'))) h.unlinkErrors.set(key, 'EACCES')
  h.unlinkErrors.set('aaaaaaaaaaaaaaaa', 'EACCES')
  h.failUntilWithdrawn()
  // 300 short sessions come and go while the helper and the fallback keep failing.
  for (let i = 0; i < 300; i++) {
    const key = i.toString(16).padStart(16, '0')
    h.writer.write(key, record('working'))
    h.fireBackoff()
    h.last()?.finish(1)
    h.writer.remove(key)
  }
  assert.ok(h.writer.onDisk.size <= 64, `obligations ${h.writer.onDisk.size}`)
  assert.ok(h.writer.pending.size <= 65, `pending ${h.writer.pending.size}`)
  assert.ok(h.writer.latest.size <= 1)
  assert.ok(h.writer.revisions.size <= 65)
})

test('oversized or throwing records are dropped, not retried', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', () => ({ state: 'x'.repeat(5000) }))
  h.writer.write('bbbbbbbbbbbbbbbb', () => { throw new Error('boom') })
  assert.equal(h.children.length, 2)
  assert.equal(h.writer.stats.dropped, 2)
})

test('bounds: writer accepts exactly 4096-byte records and drops 4097-byte records', () => {
  const h = harness()
  h.ready()
  const envelope = {
    version: 2, instance_id: '4242-1700000000-123456-bbbbbbbbbbbbbbbb', pid: 4242,
    process_start_sec: 1700000000, process_start_usec: 123456, revision: 1,
    observed_uptime_ms: 1, state: '',
  }
  const overhead = Buffer.byteLength(JSON.stringify(envelope))
  // 4097 first: dropped before any helper process is spawned.
  h.writer.write('bbbbbbbbbbbbbbbb', () => ({
    observed_uptime_ms: 1, state: 'r'.repeat(4096 - overhead + 1),
  }))
  assert.equal(h.children.length, 2, 'oversized record never reaches the helper')
  assert.equal(h.writer.stats.dropped, 1)
  // Exactly 4096: serialized with the envelope and published.
  h.writer.write('aaaaaaaaaaaaaaaa', () => ({
    observed_uptime_ms: 1, state: 'r'.repeat(4096 - overhead),
  }))
  assert.equal(h.children.length, 3)
  assert.equal(Buffer.byteLength(h.last().input), 4096)
  h.last().finish(0)
  assert.equal(h.writer.stats.writes, 1)
  assert.equal(h.writer.stats.dropped, 1)
})

test('close kills the in-flight helper and removes every record synchronously, with fallback', () => {
  const h = harness()
  h.ready()
  h.writer.write('aaaaaaaaaaaaaaaa', record('ready'))
  h.last().finish(0)
  h.writer.write('bbbbbbbbbbbbbbbb', record('waiting'))
  const inFlight = h.last()
  h.setSyncStatus(1)
  h.writer.close()
  assert.equal(inFlight.killed, 'SIGKILL')
  assert.deepEqual(h.syncCalls, [['remove', '4242', 'aaaaaaaaaaaaaaaa', 'bbbbbbbbbbbbbbbb']])
  assert.equal(h.unlinked.length, 2)
  inFlight.finish(0)
  h.writer.write('aaaaaaaaaaaaaaaa', record('ready'))
  assert.equal(h.children.length, 4, 'nothing runs after close')
})

// Canonical path: .build/debug itself is a symlink, which trustedHelper refuses.
const built = fileURLToPath(new URL('../../.build/debug/dshbar-status-writer', import.meta.url))
const helper = existsSync(built) ? realpathSync(built) : built

test('real helper: private atomic records, identity, removal and refusal of a foreign parent', { skip: !existsSync(helper) }, async () => {
  const root = mkdtempSync(join(tmpdir(), 'dshbar-plugin-'))
  const directory = join(root, 'dsh-status-v2')
  process.env.DSHBAR_STATUS_DIR = directory
  try {
    assert.equal(trustedHelper(helper), true)
    const now = () => Number(process.hrtime.bigint() / 1_000_000n)
    const writer = new Writer({ helper, now, directory })
    const states = []
    writer.onState = state => states.push(state)
    writer.start()
    writer.write('0123456789abcdef', () => ({ observed_uptime_ms: now(), state: 'thinking' }))
    for (let i = 0; i < 100 && writer.stats.writes === 0; i++) await new Promise(r => setTimeout(r, 20))
    assert.deepEqual(states, ['ready'], 'helper identity and CLOCK_MONOTONIC_RAW agree with Node hrtime')
    const [name] = readdirSync(directory)
    assert.match(name, new RegExp(`^${process.pid}-\\d+-\\d+-0123456789abcdef\\.json$`))
    assert.equal(statSync(directory).mode & 0o777, 0o700)
    assert.equal(statSync(join(directory, name)).mode & 0o777, 0o600)
    assert.equal(JSON.parse(readFileSync(join(directory, name), 'utf8')).instance_id, name.slice(0, -5))
    writer.remove('0123456789abcdef')
    for (let i = 0; i < 100 && writer.onDisk.size > 0; i++) await new Promise(r => setTimeout(r, 20))
    assert.deepEqual(readdirSync(directory), [])
    writer.write('0123456789abcdef', () => ({ observed_uptime_ms: now(), state: 'ready' }))
    for (let i = 0; i < 100 && writer.stats.writes === 0; i++) await new Promise(r => setTimeout(r, 20))
    writer.close()
    assert.deepEqual(readdirSync(directory), [], 'close removes synchronously')
    // The helper only publishes for its real parent, and its stdin boundary is exactly 4096 bytes.
    const { spawnSync } = await import('node:child_process')
    assert.equal(spawnSync(helper, ['identity', '1']).status, 2)
    assert.equal(spawnSync(helper, ['write', String(process.pid), 'NOT-A-KEY'], { input: '{}' }).status, 2)
    const exactCap = JSON.stringify({ version: 2, state: 'ready' }).padEnd(4096, ' ')
    assert.equal(Buffer.byteLength(exactCap), 4096)
    assert.equal(spawnSync(helper, ['write', String(process.pid), '0123456789abcdee'],
      { input: exactCap }).status, 0)
    const exactName = readdirSync(directory).find(name => name.endsWith('-0123456789abcdee.json'))
    assert.ok(exactName, 'exact-cap record published')
    assert.equal(statSync(join(directory, exactName)).size, 4096)
    assert.equal(spawnSync(helper, ['write', String(process.pid), '0123456789abcdef'], { input: '' }).status, 1)
    assert.equal(spawnSync(helper, ['write', String(process.pid), '0123456789abcdef'], { input: 'x'.repeat(4097) }).status, 1)
  } finally {
    delete process.env.DSHBAR_STATUS_DIR
    rmSync(root, { recursive: true, force: true })
  }
})

test('helper trust: symlinks, writable files and writable ancestors are refused', async () => {
  const { chmodSync, copyFileSync, mkdirSync, symlinkSync } = await import('node:fs')
  assert.equal(trustedHelper('relative/helper'), false)
  assert.equal(trustedHelper('/nonexistent/helper'), false)
  assert.equal(trustedHelper('/bin'), false, 'not a regular file')
  // Resolved first: /bin is itself a symlink on merged-/usr Linux.
  assert.equal(trustedHelper(realpathSync('/bin/ls')), true, 'root-owned file under root-owned directories')
  // A private tree under the (non-symlinked) home directory.
  const home = realpathSync(mkdtempSync(join(realpathSync(tmpdir()), 'dshbar-trust-')))
  try {
    chmodSync(home, 0o700)
    const dir = join(home, 'Helpers')
    mkdirSync(dir, { mode: 0o755 })
    const file = join(dir, 'helper')
    copyFileSync('/bin/echo', file)
    chmodSync(file, 0o755)
    // tmpdir() is under /var/folders (user-owned, 0700 at the per-user level) — accepted ancestors.
    assert.equal(trustedHelper(file), true)
    chmodSync(file, 0o775)
    assert.equal(trustedHelper(file), false, 'group-writable file')
    chmodSync(file, 0o755)
    chmodSync(dir, 0o775)
    assert.equal(trustedHelper(file), false, 'user-owned group-writable ancestor')
    chmodSync(dir, 0o757)
    assert.equal(trustedHelper(file), false, 'world-writable ancestor')
    chmodSync(dir, 0o755)
    chmodSync(file, 0o644)
    assert.equal(trustedHelper(file), false, 'not executable')
    chmodSync(file, 0o755)
    const link = join(home, 'link')
    symlinkSync(file, link)
    assert.equal(trustedHelper(link), false, 'symlink')
    assert.equal(trustedHelper(`${home}/Helpers/../Helpers/helper`), false, 'non-canonical path')
  } finally {
    rmSync(home, { recursive: true, force: true })
  }
  assert.equal(trustedHelper(join(realpathSync('/tmp'), 'x')), false)
})
