// DshBar status plugin for DeepSeek Harness: an opt-in, read-only observer that
// publishes one private v2 snapshot per live root session for the DshBar menu
// bar app. It listens to post-commit and live notification events only; it
// never answers, appends, rewrites requests or touches UI. Listener failures
// are contained here (fail open for Harness, closed for telemetry).

import { randomBytes } from 'node:crypto'
import { lstatSync, realpathSync } from 'node:fs'
import { userInfo } from 'node:os'
import { dirname, isAbsolute, join } from 'node:path'
import { Tracker } from './tracker.js'
import { Writer } from './writer.js'

export const name = 'dshbar-status'
export const DEFAULT_HELPER = '/Applications/DshBar.app/Contents/Helpers/dshbar-status-writer'

// Node's hrtime reads mach continuous time, i.e. CLOCK_MONOTONIC_RAW; the helper checks agreement at startup.
const now = () => Number(process.hrtime.bigint() / 1_000_000n)

/**
 * The helper runs with the host's privileges, so it must not be replaceable by another account.
 * Accepted: an absolute path without symlinks to an executable regular file owned by the user or
 * root and writable by neither group nor others, under directories owned by the user or root that
 * others cannot write. Root-owned group-writable directories (such as /Applications, admin
 * group) are accepted: those administrators can already replace any application the user runs.
 * Not checked: ACLs on the helper or its directories (Node cannot read them) and same-user
 * tampering, which is outside the threat model (docs/harness-plugin.md#threat-model).
 */
export function trustedHelper(path, uid = process.getuid()) {
  const safe = info => (info.uid === uid || info.uid === 0) && (info.mode & 0o002) === 0
    && ((info.mode & 0o020) === 0 || info.uid === 0)
  try {
    if (!isAbsolute(path) || realpathSync(path) !== path) return false
    const file = lstatSync(path)
    if (!file.isFile() || !safe(file) || (file.mode & 0o020) !== 0 || (file.mode & 0o111) === 0) return false
    for (let dir = dirname(path); ; dir = dirname(dir)) {
      if (!safe(lstatSync(dir))) return false
      if (dir === '/') return true
    }
  } catch {
    return false
  }
}

/**
 * Listener wrapper: telemetry exceptions never reach Harness, and the listener always returns
 * undefined, because `agent/created` is awaited serially and a returned value could end the chain.
 */
export function contain(onFault) {
  return fn => (...args) => {
    try { fn(...args) } catch { onFault() }
  }
}

export function apply(ctx, config) {
  if (process.platform !== 'darwin' || config?.enabled === false) return
  const helper = typeof config?.helper === 'string' ? config.helper : DEFAULT_HELPER
  if (!trustedHelper(helper)) return
  const debug = process.env.DSHBAR_STATUS_DEBUG === '1'
    ? message => process.stderr.write(`dshbar-status: ${message}\n`) : () => {}
  // One directory for both the helper (passed explicitly, minimal environment) and the fallback
  // unlink. DSHBAR_STATUS_DIR exists for isolated tests; every directory check still applies to it.
  const directory = process.env.DSHBAR_STATUS_DIR || join(userInfo().homedir, 'Library/Caches/dsh-status-v2')
  const writer = new Writer({
    helper, now, directory,
    onState: (state, reason) => debug(`${state}${reason ? ` (${reason})` : ''}`),
  })
  const tracker = new Tracker({
    now,
    publish: (key, build) => writer.write(key, build),
    unpublish: key => writer.remove(key),
    randomKey: () => randomBytes(8).toString('hex'),
    contextOf: session => ctx.get('tokenMeter')?.contextPressure(session),
  })
  let faults = 0
  const safe = contain(() => { faults++ })
  ctx.on('agent/created', safe(({ agent }) => tracker.attach(agent)))
  ctx.on('agent/disposed', safe(({ agent }) => tracker.detach(agent?.session)))
  ctx.on('session/disposed', safe(session => tracker.detach(session)))
  ctx.on('session/event', safe((session, event) => tracker.sessionEvent(session, event)))
  ctx.on('agent/status', safe(({ agent, status }) => tracker.agentStatus(agent, status)))
  // Called per streamed chunk: no wrapper allocation, one WeakMap lookup.
  ctx.on('agent/assistant-stream', (payload) => {
    try { tracker.stream(payload.agent, payload.frame) } catch { faults++ }
  })
  ctx.effect(() => {
    writer.start()
    // A reloaded plugin (web hot reload) adopts sessions that are already open, as Ready.
    safe(() => { for (const agent of ctx.get('agents')?.list?.() ?? []) tracker.attach(agent) })()
    return () => {
      tracker.close()
      writer.close()
      debug(JSON.stringify({ ...writer.stats, faults, dropped: tracker.dropped }))
    }
  }, 'dshbar-status')
}
