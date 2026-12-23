// Latest-value publication through the native `dshbar-status-writer` helper.
//
// One helper invocation runs at a time for the whole host. Each pending key
// holds only its newest record (or a removal), so bursts coalesce and memory is
// bounded by the number of tracked sessions.
//
// A helper that fails, times out or is killed may still have renamed its record
// into place, so a key counts as possibly on disk from the moment its write is
// issued until a removal succeeds. Removal is queued behind any in-flight write,
// so a disposed session is never recreated. Failures back off (100 ms → 5 s);
// after 30 s of continuous failure every possibly published record is withdrawn
// (fail closed) and the newest state of each live session is retried every 30 s,
// independently of the tracker's change detection, until the helper works again.
// While withdrawn, every failed attempt withdraws again. A record is forgotten only
// once its removal succeeded or its absence was established; obligations that could
// not be discharged stay queued, and new sessions are not published while
// MAX_OBLIGATIONS records await cleanup, so memory stays bounded under churn.

import { spawn as nodeSpawn, spawnSync as nodeSpawnSync } from 'node:child_process'
import { unlinkSync } from 'node:fs'
import { join } from 'node:path'

const MAX_BYTES = 4096
const HELPER_TIMEOUT_MS = 2000
const BACKOFF_START_MS = 100
const BACKOFF_MAX_MS = 5000
const FAILURE_RETENTION_MS = 30_000
const RECOVERY_RETRY_MS = 30_000
const CLOCK_TOLERANCE_MS = 1000
const START_ATTEMPTS = 3
const MAX_OBLIGATIONS = 64
const REMOVE = Symbol('remove')
const SWEEP = Symbol('sweep')

export class Writer {
  constructor({
    helper, pid = process.pid, now, directory,
    spawn = nodeSpawn, spawnSync = nodeSpawnSync, unlink = unlinkSync,
    setTimer = setTimeout, clearTimer = clearTimeout, defer = setImmediate, onState = () => {},
  }) {
    Object.assign(this, { helper, pid, now, directory, spawn, spawnSync, unlink, setTimer, clearTimer, defer, onState })
    // The helper inherits nothing from the host's environment except where to write.
    this.env = directory === undefined ? {} : { DSHBAR_STATUS_DIR: directory }
    this.kicked = false
    this.state = 'starting'
    this.identity = undefined
    this.pending = new Map() // key -> builder | REMOVE | SWEEP, in issue order
    this.latest = new Map() // key -> newest builder of each live session
    this.onDisk = new Set() // keys whose record may exist, acknowledged or not
    this.revisions = new Map()
    this.inFlight = undefined
    this.timer = undefined
    this.backoff = BACKOFF_START_MS
    this.failingSince = undefined
    this.withdrawn = false
    this.stats = { writes: 0, removals: 0, failures: 0, dropped: 0 }
  }

  /**
   * Resolve the host's birth identity through the helper and check clock agreement. A helper that
   * cannot run yet (for example a first launch still being scanned) is retried a few times; only a
   * wrong identity or clock disables publication.
   */
  start(attempt = 1) {
    // The helper's clock reading lies between these two instants however long the host's event
    // loop is busy (Harness boot can block it for seconds), so agreement is checked against both.
    const issued = this.now()
    this.run(['identity', String(this.pid)], undefined, (ok, output) => {
      if (this.state !== 'starting') return
      const [sec, usec, raw] = ok ? String(output).trim().split(' ').map(Number) : []
      const agrees = raw >= issued - CLOCK_TOLERANCE_MS && raw <= this.now() + CLOCK_TOLERANCE_MS
      if (!ok && attempt < START_ATTEMPTS) {
        this.timer = this.setTimer(() => { this.timer = undefined; this.start(attempt + 1) }, BACKOFF_MAX_MS * attempt)
        this.timer?.unref?.()
        return
      }
      if (!ok || !Number.isSafeInteger(sec) || sec <= 0 || !Number.isSafeInteger(usec) || usec < 0
        || usec >= 1_000_000 || !agrees) {
        this.disable(ok ? 'identity or clock mismatch' : 'helper unavailable')
        return
      }
      this.identity = { sec, usec, prefix: `${this.pid}-${sec}-${usec}` }
      this.state = 'ready'
      this.onState('ready')
      this.pending = new Map([[SWEEP, SWEEP], ...this.pending])
      this.pump()
    }, true)
  }

  /** `build` is called when the write is issued, so only the newest state is serialized. */
  write(key, build) {
    if (this.state === 'disabled' || this.state === 'closed') return
    this.latest.set(key, build)
    this.pending.delete(key)
    this.pending.set(key, build)
    this.kick()
  }

  remove(key) {
    if (this.state === 'disabled' || this.state === 'closed') return
    this.latest.delete(key)
    this.revisions.delete(key)
    this.pending.delete(key)
    // Never issued and not in flight: nothing can be on disk.
    if (!this.onDisk.has(key) && this.inFlight?.key !== key) return
    this.pending.set(key, REMOVE)
    this.kick()
  }

  /** Harness listeners only record intent; the helper is started after they return. */
  kick() {
    if (this.kicked) return
    this.kicked = true
    this.defer(() => { this.kicked = false; this.pump() })
  }

  pump() {
    if (this.state !== 'ready' || this.inFlight !== undefined || this.timer !== undefined) return
    const next = this.pending.entries().next()
    if (next.done) return
    const [key, job] = next.value
    this.pending.delete(key)
    if (job === SWEEP) {
      this.run(['sweep', String(this.pid)], undefined, () => this.pump())
      return
    }
    if (job === REMOVE) {
      this.run(['remove', String(this.pid), key], undefined, ok => this.settle(key, job, ok), false, key)
      return
    }
    if (!this.onDisk.has(key) && this.onDisk.size >= MAX_OBLIGATIONS) {
      // Cleanup is backed up: publishing a new record would add an obligation without bound.
      // The newest state stays in `latest` and is republished during recovery.
      this.stats.dropped++
      this.pump()
      return
    }
    let body
    try {
      const revision = (this.revisions.get(key) ?? 0) + 1
      const id = this.identity
      body = JSON.stringify({
        version: 2, instance_id: `${id.prefix}-${key}`, pid: this.pid,
        process_start_sec: id.sec, process_start_usec: id.usec, revision, ...job(),
      })
      if (Buffer.byteLength(body) > MAX_BYTES) throw new Error('oversized record')
      this.revisions.set(key, revision)
    } catch {
      // Invalid or oversized snapshots are not retried; the previous record stays until the next change.
      this.stats.dropped++
      this.pump()
      return
    }
    this.onDisk.add(key)
    this.run(['write', String(this.pid), key], body, ok => this.settle(key, job, ok), false, key)
  }

  settle(key, job, ok) {
    if (this.state === 'closed') return
    if (ok) {
      if (job === REMOVE) { this.onDisk.delete(key); this.stats.removals++ } else { this.stats.writes++ }
      this.failingSince = undefined
      this.backoff = BACKOFF_START_MS
      this.withdrawn = false
      this.pump()
      return
    }
    this.stats.failures++
    // Retry unless a newer job superseded this one.
    if (!this.pending.has(key) && (job === REMOVE || this.latest.get(key) === job)) {
      this.pending = new Map([[key, job], ...this.pending])
    }
    this.failingSince ??= this.now()
    // Once withdrawn, a failed recovery attempt may still have renamed its record into place:
    // withdraw again rather than leave it visible until the helper recovers.
    if (this.withdrawn || this.now() - this.failingSince >= FAILURE_RETENTION_MS) this.failClosed()
    this.timer = this.setTimer(() => { this.timer = undefined; this.pump() }, this.withdrawn ? RECOVERY_RETRY_MS : this.backoff)
    this.timer?.unref?.()
    this.backoff = Math.min(this.backoff * 2, BACKOFF_MAX_MS)
  }

  /**
   * The helper keeps failing: withdraw everything that may be published rather than leave a
   * stale state visible, then keep the newest state of every live session queued for recovery.
   */
  failClosed() {
    this.withdrawn = true
    // Only confirmed removals or established absence discharge an obligation.
    this.onDisk = new Set(this.unlinkDirect([...this.onDisk]))
    const pending = new Map()
    for (const key of this.onDisk) if (!this.latest.has(key)) pending.set(key, REMOVE)
    for (const [key, build] of this.latest) pending.set(key, build)
    this.pending = pending
  }

  disable(reason) {
    this.state = 'disabled'
    this.pending.clear()
    this.latest.clear()
    this.onState('disabled', reason)
  }

  /** Host shutdown: stop the in-flight helper, then remove every possible record synchronously. */
  close() {
    if (this.state === 'closed') return
    const wasReady = this.state === 'ready'
    this.state = 'closed'
    if (this.timer !== undefined) this.clearTimer(this.timer)
    this.pending.clear()
    this.latest.clear()
    const keys = new Set(this.onDisk)
    if (this.inFlight !== undefined) {
      if (this.inFlight.key !== undefined) keys.add(this.inFlight.key)
      try { this.inFlight.child.kill('SIGKILL') } catch { /* already gone */ }
    }
    this.onDisk.clear()
    if (!wasReady || keys.size === 0) return
    // The helper takes the directory lock, so it waits for a write that was mid-rename.
    let result
    try {
      result = this.spawnSync(this.helper, ['remove', String(this.pid), ...keys],
        { stdio: 'ignore', timeout: HELPER_TIMEOUT_MS, env: this.env })
    } catch { /* fall through to direct unlink */ }
    // Nothing can be retried after exit; a record left behind names a dead host and is rejected by
    // DshBar's process identity check, then removed by the next host's sweep.
    if (result?.status !== 0) this.unlinkDirect([...keys])
  }

  /**
   * Last resort when the helper cannot run. Returns the keys whose record may still exist. Path-based, so it is not protected against the
   * directory being replaced; it only ever unlinks this host's own exact record names and
   * reads nothing, which is acceptable under the same-user trust boundary (docs/harness-plugin.md).
   */
  unlinkDirect(keys) {
    if (this.identity === undefined || this.directory === undefined) return keys
    return keys.filter((key) => {
      try {
        this.unlink(join(this.directory, `${this.identity.prefix}-${key}.json`))
        return false
      } catch (error) {
        return error?.code !== 'ENOENT' // absent: nothing left to clean up
      }
    })
  }

  run(args, input, done, captureOutput = false, key) {
    let finished = false
    let output = ''
    let child
    let timeout
    const finish = (ok) => {
      if (finished) return
      finished = true
      this.clearTimer(timeout)
      if (this.inFlight?.child === child) this.inFlight = undefined
      done(ok, output)
    }
    try {
      child = this.spawn(this.helper, args, { stdio: ['pipe', captureOutput ? 'pipe' : 'ignore', 'ignore'], env: this.env })
    } catch {
      queueMicrotask(() => finish(false))
      return
    }
    this.inFlight = { child, key }
    timeout = this.setTimer(() => { try { child.kill('SIGKILL') } catch { /* gone */ } }, HELPER_TIMEOUT_MS)
    timeout?.unref?.()
    child.on('error', () => finish(false))
    child.on('close', (code) => finish(code === 0))
    if (captureOutput) child.stdout.on('data', (data) => { if (output.length < 256) output += data })
    child.stdin.on('error', () => {})
    child.stdin.end(input)
  }
}
