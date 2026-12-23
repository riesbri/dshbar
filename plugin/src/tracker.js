// Pure status projection for root Harness sessions. No I/O: it turns Harness
// observations into records and hands them to `publish`/`unpublish`.
//
// Semantics follow the DshBar v2 contract: live state is derived from observed
// activity, while completion is authoritative (`turn/end` matched to the live
// turn, or `agent/status idle` settling an unmatched turn as unknown). State
// names stay the v1 phase enum; a settled turn is still `ready`.
//
// Facts come from post-commit events and live stream frames only: monotonic
// timestamps at the source, nonempty reasoning/text edges, attempt-ID gating,
// committed assistant/message pairing and provider usage only. Retained metrics
// are frozen at settlement so writer recovery cannot change them.

const MAX_ROOTS = 32
const MAX_CHILDREN = 256
const MAX_TOOLS = 128
const MAX_INTERACTIONS = 64
const TEXT_LIMIT = 120
const MIN_RATE_SPAN_MS = 250
const OUTCOMES = new Set(['completed', 'aborted', 'error', 'max-tokens', 'interrupted', 'blocked', 'forked', 'unknown'])
// eslint-disable-next-line no-control-regex
const UNSAFE_TEXT = /[\u0000-\u001f\u007f-\u009f‪-‮⁦-⁩]/

export function toolLabel(name) {
  switch (name) {
    case 'bash': case 'terminal': case 'shell': return 'Bash'
    case 'read': case 'read_file': return 'Read'
    case 'edit': case 'write': case 'write_file': case 'apply_patch': return 'Edit'
    case 'grep': case 'glob': case 'search': return 'Search'
    case 'test': case 'tests': return 'Tests'
    default: return 'Tool'
  }
}

/** A UTF-8 bounded prefix; text containing terminal controls or bidi overrides is dropped. */
export function bounded(value) {
  if (typeof value !== 'string' || value === '') return undefined
  let text = value
  if (Buffer.byteLength(text) > TEXT_LIMIT) {
    text = Buffer.from(text).subarray(0, TEXT_LIMIT).toString('utf8').replace(/�+$/, '')
  }
  return text === '' || UNSAFE_TEXT.test(text) ? undefined : text
}

function basename(path) {
  if (typeof path !== 'string') return undefined
  const trimmed = path.replace(/\/+$/, '')
  return bounded(trimmed.slice(trimmed.lastIndexOf('/') + 1))
}

const count = (value) => Number.isSafeInteger(value) && value >= 0 ? value : undefined
const text = (value) => typeof value === 'string' && value !== '' ? value : undefined
const idOf = (session) => session && (typeof session.id === 'string' || typeof session.id === 'number')
  ? String(session.id) : undefined

export class Tracker {
  constructor({ now, publish, unpublish, randomKey, contextOf = () => undefined }) {
    this.now = now
    this.publish = publish
    this.unpublish = unpublish
    this.randomKey = randomKey
    this.contextOf = contextOf
    this.roots = new Map()
    // Per-chunk lookups go by session object, avoiding id conversion on the hot path.
    this.bySession = new WeakMap()
    this.children = new Map()
    // Bubbled child approvals carry the child session's own sequence; it is never
    // compared with the root counter.
    this.childSeq = new Map()
    this.dropped = 0
  }

  // --- registration -------------------------------------------------------

  /** `agent/created`: only top-level sessions become records. */
  attach(agent) {
    const session = agent?.session
    const id = idOf(session)
    if (id === undefined) return
    if (!this.isRoot(session)) {
      // Learn the chain now so a grandchild's approval can reach the root later.
      this.rootIdOf(session)
      return
    }
    let root = this.roots.get(id)
    if (root === undefined) {
      if (this.roots.size >= MAX_ROOTS) { this.dropped++; return }
      root = newRoot(this.randomKey())
      this.roots.set(id, root)
    }
    root.session = session
    this.bySession.set(session, root)
    root.project = basename(session.header?.cwd) ?? root.project
    try {
      const current = agent.model?.current?.()
      if (current) setModel(root, current)
    } catch { /* model is optional; absent, never guessed */ }
    this.refreshContext(root)
    this.changed(root)
  }

  /** `agent/disposed` / `session/disposed`: the record disappears; a child's requests stop bubbling. */
  detach(session) {
    const id = idOf(session)
    if (id === undefined) return
    const root = this.roots.get(id)
    if (root !== undefined) {
      this.roots.delete(id)
      this.bySession.delete(root.session)
      root.disposed = true
      this.unpublish(root.key)
      return
    }
    const rootId = this.children.get(id)
    this.children.delete(id)
    this.childSeq.delete(id)
    const parent = rootId === undefined ? undefined : this.roots.get(rootId)
    if (parent !== undefined && dropInteractions(parent, id)) this.changed(parent)
  }

  close() {
    for (const root of this.roots.values()) root.disposed = true
    this.roots.clear()
    this.children.clear()
    this.childSeq.clear()
  }

  isRoot(session) {
    const header = session?.header
    // `origin` marks delegated children ('subagent' and 'side') and 'rewind'
    // children, which are listed and used like ordinary top-level Sessions.
    // `parentSession` alone also appears on ordinary forks, which are top-level.
    return header !== undefined && header !== null
      && (header.origin === undefined || header.origin === 'rewind')
  }

  /** The root a child's approvals bubble to, via each subagent header's direct creator. */
  rootIdOf(session) {
    const id = idOf(session)
    if (id === undefined) return undefined
    if (this.roots.has(id)) return id
    const known = this.children.get(id)
    if (known !== undefined) return known
    const header = session.header
    if (header?.origin !== 'subagent') return undefined
    const parent = header.parentSession === undefined ? undefined : String(header.parentSession)
    const rootId = parent === undefined ? undefined
      : this.roots.has(parent) ? parent : this.children.get(parent)
    if (rootId !== undefined && this.children.size < MAX_CHILDREN) this.children.set(id, rootId)
    return rootId
  }

  // --- observations ---------------------------------------------------------

  /** `session/event`: the post-commit durable feed. Seed (history) events never arrive here. */
  sessionEvent(session, event) {
    const type = event?.type
    const data = event?.data
    if (typeof type !== 'string' || data === null || typeof data !== 'object') return
    const id = idOf(session)
    const root = id === undefined ? undefined : this.roots.get(id)
    if (root === undefined) {
      // Delegated children only contribute approval requests to their root.
      if (type !== 'approval/asked' && type !== 'approval/decided' && type !== 'turn/end') return
      const parent = this.roots.get(this.rootIdOf(session))
      if (parent === undefined) return
      // A child's `seq` belongs to the child session. Keep one guard per known
      // child and never compare it with the root's sequence. Only tracked children
      // are guarded, so this map shares the `children` bound.
      const seq = count(event.seq)
      if (seq !== undefined && this.children.has(id)) {
        const seen = this.childSeq.get(id)
        if (seen !== undefined && seq <= seen) return
        this.childSeq.set(id, seq)
      }
      if (type === 'turn/end' ? dropInteractions(parent, id) : approval(parent, id, type, data)) this.changed(parent)
      return
    }
    const seq = count(event.seq)
    if (seq !== undefined) {
      if (root.seq !== undefined && seq <= root.seq) return
      root.seq = seq
    }
    const now = this.now()
    switch (type) {
      case 'turn/start': {
        const turn = count(data.turn)
        // A missing/invalid, duplicate or non-monotonic start is ignored.
        if (turn === undefined || (root.turnNumber !== undefined && turn <= root.turnNumber)) return
        startTurn(root, turn, now)
        break
      }
      case 'turn/end': {
        // Only the live, active turn can settle, exactly once.
        if (root.turnStart === undefined || data.turn !== root.turnNumber) return
        const kind = data.reason?.kind
        const outcome = kind === undefined ? 'other' : OUTCOMES.has(kind) ? kind : 'other'
        settle(root, now, outcome)
        dropInteractions(root, id)
        this.refreshContext(root)
        break
      }
      case 'tool/call': {
        if (root.turnStart === undefined) return
        const callId = text(data.callId)
        if (callId === undefined) return
        // ask_user_question is an ordinary running tool here. Its call is committed before any
        // answerer accepts it (with none, it fails NO_PROVIDER), so it does not prove a human is
        // being asked; Harness has no authoritative pending-question signal for plugins.
        if (root.tools.length < MAX_TOOLS && !root.tools.some(tool => tool.id === callId)) {
          root.tools.push({ id: callId, label: toolLabel(data.name), since: now })
        }
        break
      }
      case 'tool/result': {
        const callId = text(data.message?.source?.callId)
        if (callId === undefined) return
        root.tools = root.tools.filter(tool => tool.id !== callId)
        break
      }
      case 'compaction/start': {
        const compactionId = text(data.compactionId)
        if (compactionId === undefined || root.compaction !== undefined) return
        const owner = data.turn === null ? null : count(data.turn)
        // The durable owner is a numbered live turn or null for a standalone manual
        // compaction between turns. Stale/mismatched/duplicate starts are ignored so a
        // duplicate cannot reset the elapsed start or publish a false attempt.
        if (data.turn !== null && owner === undefined) return
        if (owner === null) {
          if (root.turnStart !== undefined) return
        } else if (root.turnStart === undefined || owner !== root.turnNumber) return
        root.compaction = { id: compactionId, turn: owner, start: now, summary: false }
        root.compactionOutcome = undefined
        break
      }
      case 'compaction/summary':
        // Summary content is never read or stored; only the durable completion marker matters.
        if (root.compaction === undefined || text(data.compactionId) !== root.compaction.id) return
        root.compaction.summary = true
        return
      case 'compaction/end': {
        if (root.compaction === undefined) return
        const compactionId = text(data.compactionId)
        const owner = data.turn === null ? null : count(data.turn)
        if (compactionId !== root.compaction.id || owner !== root.compaction.turn) return
        if (data.error !== undefined) {
          const message = text(data.error) ?? ''
          root.compactionOutcome = /abort|cancel/i.test(message) ? 'interrupted' : 'failed'
        } else {
          root.compactionOutcome = root.compaction.summary ? 'completed' : 'unknown'
        }
        root.compaction = undefined
        break
      }
      case 'assistant/message': {
        // Only committed messages of the live turn count. Step numbers increase
        // within a turn, so a repeated or stale step is not counted twice.
        if (root.turnStart === undefined || data.turn !== root.turnNumber) return
        const step = count(data.step)
        // A committed message we cannot place in the turn's step order makes the
        // turn's output sum untrustworthy. Harness commits one assistant message
        // per step, so an equal step is a duplicate; a missing or lower step means
        // the sum may be partial and poisons completeness.
        if (step === undefined || (root.messageStep !== undefined && step < root.messageStep)) {
          root.outputComplete = false
          this.changed(root)
          return
        }
        if (root.messageStep === step) return
        root.messageStep = step
        const output = count(data.usage?.outputTokens)
        if (output === undefined || data.interrupted === true) root.outputComplete = false
        if (output !== undefined) root.output = (root.output ?? 0) + output
        const attempt = root.attempt
        if (attempt && attempt.turn === data.turn && attempt.step === data.step) {
          attempt.committed = { seq: event.seq, output, interrupted: data.interrupted === true }
        }
        this.refreshContext(root)
        break
      }
      case 'approval/asked':
      case 'approval/decided':
        if (!approval(root, id, type, data)) return
        break
      case 'request/header':
        setModel(root, data.header?.config)
        break
      case 'model/selection':
        setModel(root, data)
        break
      case 'workspace-root/change':
        root.project = basename(data.cwd) ?? root.project
        break
      default:
        return
    }
    this.changed(root)
  }

  /**
   * `agent/status`: idle settles an open turn whose `turn/end` never arrived as
   * `unknown`. An already settled turn is never changed.
   */
  agentStatus(agent, status) {
    const root = this.roots.get(idOf(agent?.session))
    if (root === undefined) return
    if (status === 'running') {
      root.running = true
    } else if (status === 'idle') {
      root.running = false
      root.attempt = undefined
      root.stream = undefined
      if (root.turnStart !== undefined) settle(root, this.now(), 'unknown')
      else if (root.compaction !== undefined && root.compaction.turn !== null) abandonCompaction(root)
      // A standalone manual compaction (turn owner null) is not cleared by idle
      // reconciliation; only its matching compaction/end may settle it.
    } else {
      return
    }
    this.changed(root)
  }

  /** `agent/assistant-stream`: live, process-local model call frames. Called per chunk: O(1). */
  stream(agent, frame) {
    const session = agent?.session
    const root = session === undefined || session === null ? undefined : this.bySession.get(session)
    if (root === undefined || root.turnStart === undefined || frame === null || typeof frame !== 'object') return
    if (frame.type === 'start') {
      // A delayed start from an older turn must not open an attempt in the live turn.
      if (frame.turn !== root.turnNumber) return
      root.attempt = { id: frame.attemptId, turn: frame.turn, step: frame.step, start: this.now(), phase: 'waiting' }
      root.stream = { phase: 'waiting', since: root.attempt.start }
      this.changed(root)
      return
    }
    const attempt = root.attempt
    if (attempt === undefined || attempt.id !== frame.attemptId) return
    if (frame.type === 'end') {
      root.attempt = undefined
      root.stream = undefined
      const message = attempt.committed
      const outcome = frame.outcome
      const completed = outcome?.kind === 'committed' && outcome.eventType === 'assistant/message'
        && message !== undefined && Number.isSafeInteger(message.seq) && message.seq === outcome.seq
        && !message.interrupted
      const span = attempt.last - attempt.first
      if (completed && message.output !== undefined && message.output > 0
        && Number.isFinite(span) && span >= MIN_RATE_SPAN_MS) {
        // One chunk or a buffered stream has no defensible decode interval.
        root.rate = (message.output * 1000) / span
      }
      // A call without a valid measured rate leaves the last valid rate in place.
      this.changed(root)
      return
    }
    if (frame.type !== 'chunk') return
    const chunk = frame.chunk
    const type = chunk?.type
    const visible = type === 'text-delta' && typeof chunk.text === 'string' && chunk.text !== ''
    const phase = visible ? 'generating'
      : type === 'reasoning-delta' && typeof chunk.text === 'string' && chunk.text !== '' ? 'thinking'
        : type === 'tool-call-delta' && (chunk.name || chunk.argumentsDelta) ? 'working' : undefined
    if (phase === undefined) return
    const at = this.now()
    attempt.first ??= at
    attempt.last = at
    if (phase === attempt.phase) return
    attempt.phase = phase
    root.stream = { phase, since: at }
    this.changed(root)
  }

  // --- records --------------------------------------------------------------

  refreshContext(root) {
    try {
      const pressure = this.contextOf(root.session)
      const used = count(pressure?.pressureTokens)
      const window = count(pressure?.contextWindow)
      root.context = used !== undefined && window > 0 ? Math.round((used * 1000) / window) / 10 : undefined
    } catch {
      root.context = undefined
    }
  }

  changed(root) {
    if (root.disposed) return
    const shape = shapeOf(root)
    const key = JSON.stringify(shape)
    if (key === root.lastShape) return
    root.lastShape = key
    this.publish(root.key, () => recordOf(shape, this.now()))
  }
}

function newRoot(key) {
  return {
    key, session: undefined, disposed: false, lastShape: undefined,
    project: undefined, model: undefined, effort: undefined, context: undefined,
    running: false, turnNumber: undefined, turnStart: undefined,
    outcome: undefined, turnEnded: undefined, turnElapsed: undefined,
    messageStep: undefined, output: undefined, outputComplete: true, rate: undefined,
    tools: [], approvals: new Set(), compaction: undefined, compactionOutcome: undefined,
    attempt: undefined, stream: undefined, seq: undefined,
  }
}

/** A new turn clears the prior outcome and every retained metric. */
function startTurn(root, turn, start) {
  root.turnNumber = turn
  root.turnStart = start
  root.outcome = undefined
  root.turnEnded = undefined
  root.turnElapsed = undefined
  root.messageStep = undefined
  root.output = undefined
  root.outputComplete = true
  root.rate = undefined
  // A numbered compaction belongs to the turn being replaced; a standalone manual
  // compaction (owner null) is not owned by any turn and is preserved.
  if (root.compaction !== undefined && root.compaction.turn !== null) abandonCompaction(root)
  root.tools = []
  root.attempt = undefined
  root.stream = undefined
}

/**
 * Freeze a turn exactly once. Only a completed turn keeps output (and only when
 * every committed message had valid, uninterrupted usage) and a measured rate.
 */
function settle(root, now, outcome) {
  root.turnElapsed = Math.max(0, now - root.turnStart)
  root.turnEnded = now
  root.outcome = outcome
  root.turnStart = undefined
  // A compaction owned by the settled turn can no longer complete; record it as
  // unknown rather than inferring success. Standalone manual compactions survive.
  if (root.compaction !== undefined && root.compaction.turn !== null) abandonCompaction(root)
  root.tools = []
  root.attempt = undefined
  root.stream = undefined
  if (outcome !== 'completed' || !root.outputComplete) root.output = undefined
  if (outcome !== 'completed') root.rate = undefined
}

/** Abandon an unfinished compaction attempt without claiming success. */
function abandonCompaction(root) {
  if (root.compaction === undefined) return
  root.compactionOutcome = 'unknown'
  root.compaction = undefined
}

function setModel(root, config) {
  const provider = text(config?.provider)
  const model = text(config?.model)
  if (provider !== undefined && model !== undefined) root.model = bounded(`${provider}/${model}`)
  if (config && 'reasoningEffort' in config) root.effort = bounded(config.reasoningEffort)
}

function approval(root, sessionId, type, data) {
  const id = text(data.id)
  if (id === undefined) return false
  const key = `${sessionId}:${id}`
  if (type === 'approval/asked') {
    if (root.approvals.size >= MAX_INTERACTIONS) return false
    root.approvals.add(key)
  } else if (!root.approvals.delete(key)) {
    return false
  }
  return true
}

function dropInteractions(root, sessionId) {
  const prefix = `${sessionId}:`
  let changed = false
  for (const key of root.approvals) if (key.startsWith(prefix)) { root.approvals.delete(key); changed = true }
  return changed
}

/** Everything that defines the record except the clock; equal shapes are not republished. */
function shapeOf(root) {
  let state, since, tool
  if (root.approvals.size > 0) state = 'approval'
  else if (root.compaction !== undefined) [state, since] = ['compacting', root.compaction.start]
  else if (root.tools.length > 0) [state, since, tool] = ['tool', root.tools[0].since, root.tools[0].label]
  else if (root.stream !== undefined) [state, since] = [root.stream.phase, root.stream.since]
  else state = root.turnStart !== undefined || root.running ? 'working' : 'ready'
  const active = root.turnStart !== undefined
  const settled = !active && root.outcome !== undefined
  const completed = settled && root.outcome === 'completed'
  return {
    state, since, tool,
    turn: root.turnNumber,
    turnStart: active ? root.turnStart : undefined,
    turnElapsed: settled ? root.turnElapsed : undefined,
    turnEnded: settled ? root.turnEnded : undefined,
    outcome: settled ? root.outcome : undefined,
    project: root.project, model: root.model, effort: root.effort, context: root.context,
    // A partial sum is never emitted: a missing or interrupted usage poisons the
    // whole turn's output. Output and speed belong to the active turn, or to a
    // completed one; every other settled outcome omits them.
    output: ((active && root.outputComplete) || completed) ? root.output : undefined,
    rate: (active || completed) ? root.rate : undefined,
    compactionOutcome: root.compactionOutcome,
  }
}

/** The v2 record body (identity and revision are added by the writer). Absent facts are omitted. */
function recordOf(shape, now) {
  const record = { observed_uptime_ms: now, state: shape.state, source: 'harness' }
  const put = (name, value) => { if (value !== undefined) record[name] = value }
  put('phase_elapsed_ms', shape.since === undefined ? undefined : Math.max(0, now - shape.since))
  put('turn_elapsed_ms', shape.turnStart !== undefined ? Math.max(0, now - shape.turnStart) : shape.turnElapsed)
  put('turn_ended_uptime_ms', shape.turnEnded)
  put('tool_label', shape.tool)
  put('project', shape.project)
  put('model', shape.model)
  put('reasoning_effort', shape.effort)
  put('context_percent', shape.context)
  put('output_tokens', shape.output)
  if (Number.isFinite(shape.rate) && shape.rate > 0) {
    record.tokens_per_second = Math.round(shape.rate * 10) / 10
    record.throughput_kind = 'completed_call'
  }
  put('turn', shape.turn)
  put('turn_outcome', shape.outcome)
  put('compaction_outcome', shape.compactionOutcome)
  return record
}
