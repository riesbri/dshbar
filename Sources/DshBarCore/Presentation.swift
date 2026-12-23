import Foundation

extension RunState {
    /// States that represent live work, below approvals and below a fresh completion.
    public var isActiveWork: Bool {
        switch self {
        case .waiting, .thinking, .generating, .tool, .compacting, .working: return true
        default: return false
        }
    }

    public var isApproval: Bool { self == .approval || self == .question }
    public var showsMenuTimer: Bool { [.waiting, .thinking, .tool, .generating, .compacting].contains(self) }
    public var advancesTurnTimer: Bool { isActiveWork || isApproval }

    public var compactLabel: String {
        switch self {
        case .approval: return "Approval"
        case .question: return "Input needed"
        case .tool: return "Tool"
        default: return label
        }
    }
}

/// The settled outcome of a v2 turn. `completed` is the only success; every other recognized
/// outcome is terminal but not Done, and unrecognized strings are Unknown rather than guessed.
public enum CompletionKind: CaseIterable, Hashable, Sendable {
    case done, interrupted, error, limitReached, blocked, unknown

    public init(outcome: String) {
        switch outcome {
        case "completed": self = .done
        case "aborted", "interrupted": self = .interrupted
        case "error": self = .error
        case "max-tokens": self = .limitReached
        case "blocked": self = .blocked
        default: self = .unknown
        }
    }

    public var label: String {
        switch self {
        case .done: return "Done"
        case .interrupted: return "Interrupted"
        case .error: return "Error"
        case .limitReached: return "Limit reached"
        case .blocked: return "Blocked"
        case .unknown: return "Unknown"
        }
    }

    /// Text marker for the menu bar, where the status item title is attributed text.
    public var menuSymbol: String {
        switch self {
        case .done: return "✓"
        case .interrupted: return "■"
        case .error: return "✕"
        case .limitReached: return "▲"
        case .blocked: return "⊘"
        case .unknown: return "?"
        }
    }

    /// SF Symbol for the popover; the adjacent label is always visible and accessible, so
    /// color and symbol never carry the meaning alone.
    public var systemSymbolName: String {
        switch self {
        case .done: return "checkmark.circle.fill"
        case .interrupted: return "stop.circle.fill"
        case .error: return "xmark.octagon.fill"
        case .limitReached: return "exclamationmark.triangle.fill"
        case .blocked: return "hand.raised.fill"
        case .unknown: return "questionmark.circle.fill"
        }
    }

    /// Speed and Output are retained only for a completed turn. Terminal failures omit them.
    public var retainsWorkMetrics: Bool { self == .done }
}

/// Settled outcome of the latest compaction attempt, derived only from authoritative
/// Harness lifecycle events. Missing means no outcome was published; unknown means an
/// attempt ended without a summary or was abandoned, never success.
public enum CompactionKind: String, CaseIterable, Hashable, Sendable {
    case completed, failed, interrupted, unknown

    public init(outcome: String) {
        switch outcome {
        case "completed": self = .completed
        case "failed": self = .failed
        case "interrupted": self = .interrupted
        default: self = .unknown
        }
    }

    public var detail: String {
        switch self {
        case .completed: return "Context compacted"
        case .failed: return "Compaction failed"
        case .interrupted: return "Compaction interrupted"
        case .unknown: return "Compaction outcome unknown"
        }
    }

    public var systemSymbolName: String {
        switch self {
        case .completed: return "arrow.down.right.and.arrow.up.left.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .interrupted: return "stop.circle.fill"
        case .unknown: return "questionmark.circle.fill"
        }
    }
}

public struct CompletionKey: Hashable, Sendable {
    public let instanceID: String
    public let turn: UInt64

    public init(instanceID: String, turn: UInt64) {
        self.instanceID = instanceID
        self.turn = turn
    }
}

/// A completion is derived, never a wire state: it exists only for a settled v2 turn whose
/// record is back at ready and carries every part of the settlement tuple.
public struct Completion: Equatable, Hashable, Sendable {
    public let kind: CompletionKind
    public let turn: UInt64
    public let endedUptimeMs: UInt64

    public init(outcome: String, turn: UInt64, endedUptimeMs: UInt64) {
        self.kind = CompletionKind(outcome: outcome)
        self.turn = turn
        self.endedUptimeMs = endedUptimeMs
    }

    public func key(instanceID: String) -> CompletionKey {
        CompletionKey(instanceID: instanceID, turn: turn)
    }
}

public enum MetricKind: Hashable, Sendable {
    case speed, output, elapsed, context

    public var label: String {
        switch self {
        case .speed: return "Speed"
        case .output: return "Output"
        case .elapsed: return "Turn elapsed"
        case .context: return "Context"
        }
    }

}

/// Severity of the current-session context pressure. Presentation-only thresholds are fixed:
/// warning at >= 80%, critical at >= 95%. Missing or invalid context has no level.
public enum ContextLevel: String, CaseIterable, Equatable, Sendable {
    case normal, warning, critical

    public static let warningThreshold: Double = 80
    public static let criticalThreshold: Double = 95

    public static func level(for percent: Double?) -> ContextLevel? {
        guard let percent, percent.isFinite, percent >= 0 else { return nil }
        if percent >= criticalThreshold { return .critical }
        if percent >= warningThreshold { return .warning }
        return .normal
    }

    public var label: String {
        switch self {
        case .normal: return "Normal"
        case .warning: return "Warning"
        case .critical: return "Critical"
        }
    }
}

public struct Metric: Equatable, Hashable, Sendable {
    public let kind: MetricKind
    /// The formatted value including its unit, or nil when the record has no valid value.
    /// The UI renders nil as an em dash and must never substitute a zero.
    public let value: String?
    public let help: String

    public var text: String { value ?? "—" }
    public var isAvailable: Bool { value != nil }
}

/// Everything the menu bar and popover render for one snapshot. The wire `RunState` is left
/// untouched; the completion overlay and its presentation rules live here.
public struct SessionPresentation: Equatable, Sendable {
    public let state: RunState
    public let completion: Completion?
    public let source: String
    public let sourceName: String
    public let compactionOutcome: CompactionKind?
    public let project: String?
    public let model: String?
    public let reasoningEffort: String?
    public let toolLabel: String?
    public let metrics: [Metric]
    /// Context gauge severity, nil when context is hidden or unavailable.
    public let contextLevel: ContextLevel?

    /// Full label for the popover header. The menu keeps its compact label.
    public var popoverLabel: String {
        if let completion { return completion.kind.label }
        if state == .tool { return "Tool" }
        if state == .compacting { return "Compacting context…" }
        return state.label
    }
    public var statusSymbol: String { completion?.kind.menuSymbol ?? (state == .ready ? "◇" : "◆") }
    public var completionKind: CompletionKind? { completion?.kind }

    /// Project (or model) on the first identity line.
    public var profileTitle: String? {
        DisplayText.compact(project) ?? DisplayText.compact(model)
    }

    /// Model and effort on the secondary identity line. If project is absent, model already
    /// occupies the first line, so only effort remains here. The source name is appended only
    /// when the caller reports mixed sources, keeping single-source UI unchanged.
    public var profileDetail: String? { profileDetail(includeSource: false) }

    public func profileDetail(includeSource: Bool) -> String? {
        var parts: [String] = []
        if DisplayText.compact(project) != nil, let model = DisplayText.compact(model) { parts.append(model) }
        if let effort = DisplayText.compact(reasoningEffort) { parts.append(effort) }
        if includeSource { parts.append(sourceName) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var accessibilityProfile: String? { accessibilityProfile(includeSource: false) }

    public func accessibilityProfile(includeSource: Bool) -> String? {
        var parts: [String] = []
        if let project = DisplayText.compact(project) { parts.append("Project \(project)") }
        if let model = DisplayText.compact(model) { parts.append("model \(model)") }
        if let effort = DisplayText.compact(reasoningEffort) { parts.append("effort \(effort)") }
        if includeSource { parts.append("source \(sourceName)") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    public func metric(_ kind: MetricKind) -> Metric? {
        metrics.first { $0.kind == kind }
    }

    /// Summary for the status item. The visible menu timer is phase elapsed; the popover owns
    /// the turn-elapsed description. When no phase timer is visible, frozen turn time is useful.
    public func menuAccessibilitySummary(phaseElapsedMs: UInt64?) -> String {
        var parts = [popoverLabel]
        if state == .tool, let tool = DisplayText.compact(toolLabel) { parts.append(tool) }
        if state.showsMenuTimer, let phase = phaseElapsedMs {
            parts.append("phase elapsed \(DisplayText.duration(phase))")
        } else if let elapsed = metric(.elapsed), elapsed.isAvailable {
            parts.append("turn elapsed \(elapsed.text)")
        }
        if let profile = accessibilityProfile { parts.append(profile) }
        for metric in metrics where metric.kind != .elapsed {
            parts.append(metric.isAvailable ? "\(metric.kind.label) \(metric.text)" : "\(metric.kind.label) unavailable")
        }
        return parts.joined(separator: ". ")
    }
}

extension Snapshot {
    /// Completion requires all four conditions. Requiring the settlement timestamp is what
    /// keeps old v2 records (turn + outcome but no `turn_ended_uptime_ms`) plain Ready.
    public var completion: Completion? {
        guard version >= 2, state == .ready, let turn, let turnOutcome,
              let turnEndedUptimeMs else { return nil }
        return Completion(outcome: turnOutcome, turn: turn, endedUptimeMs: turnEndedUptimeMs)
    }

    /// Current-session context severity, independent of any presentation preferences.
    public var contextLevel: ContextLevel? { ContextLevel.level(for: context) }

    /// Last settled compaction outcome, or nil when the record carries none (legacy/unknown).
    public var compactionKind: CompactionKind? {
        compactionOutcome.map(CompactionKind.init(outcome:))
    }

    public func presentation(now: UInt64, preferences: Preferences = .default) -> SessionPresentation {
        let completion = completion
        var metrics: [Metric]
        if let completion {
            if completion.kind.retainsWorkMetrics {
                metrics = [speedMetric, outputMetric, elapsedMetric(now: now, settled: true), contextMetric]
            } else {
                metrics = [elapsedMetric(now: now, settled: true), contextMetric]
            }
        } else if state.advancesTurnTimer {
            metrics = [speedMetric, outputMetric, elapsedMetric(now: now, settled: false), contextMetric]
        } else {
            // Ready with no completion: no prior-turn numbers. Context is a current-session
            // value, never a prior-turn metric.
            metrics = [contextMetric]
        }
        metrics = metrics.filter { metric in
            switch metric.kind {
            case .speed: return preferences.showSpeed
            case .output: return preferences.showOutput
            case .elapsed: return true
            case .context: return preferences.showContext
            }
        }
        return SessionPresentation(state: state, completion: completion,
                                   source: resolvedSource, sourceName: sourceName,
                                   compactionOutcome: compactionKind,
                                   project: preferences.hideProjectName ? nil : project, model: model,
                                   reasoningEffort: reasoningEffort, toolLabel: toolLabel, metrics: metrics,
                                   contextLevel: preferences.showContext ? contextLevel : nil)
    }

    public func menuLabel(now: UInt64, preferences: Preferences = .default) -> String {
        if let completion { return completion.kind.label }
        var label = state.compactLabel
        if state == .tool, let tool = DisplayText.compact(toolLabel, limit: 16) { label = tool }
        switch preferences.menuLabelStyle {
        case .stateOnly:
            return label
        case .stateAndTimer:
            if state.showsMenuTimer, let elapsed = phaseDuration(now: now) {
                label += (state == .tool ? " · " : " ") + DisplayText.duration(elapsed)
            }
            return label
        case .stateAndProject:
            guard !preferences.hideProjectName,
                  let projectName = DisplayText.compact(project, limit: 24) else { return label }
            return "\(label) · \(projectName)"
        }
    }

    public func phaseDuration(now: UInt64) -> UInt64? {
        duration(phaseElapsedMs, now: now, running: state.showsMenuTimer)
    }

    /// Active turns run; a settled turn uses the frozen `turn_elapsed_ms` and never moves.
    public func turnDuration(now: UInt64) -> UInt64? {
        duration(turnElapsedMs, now: now, running: state.advancesTurnTimer)
    }

    private func duration(_ base: UInt64?, now: UInt64, running: Bool) -> UInt64? {
        guard let base else { return nil }
        guard running, now > observedUptimeMs else { return base }
        let (elapsed, overflow) = base.addingReportingOverflow(now - observedUptimeMs)
        return overflow ? .max : elapsed
    }

    private var speedMetric: Metric {
        Metric(kind: .speed, value: completedSpeed.map(Self.speedText),
               help: "Rate for the most recently completed model call with a measured decode span, "
                   + "not live throughput.")
    }

    private var outputMetric: Metric {
        Metric(kind: .output, value: outputTokens.map(Self.outputText),
               help: "Provider-reported output tokens for this turn. A reported zero is a real value.")
    }

    private func elapsedMetric(now: UInt64, settled: Bool) -> Metric {
        let milliseconds = settled ? turnElapsedMs : (state.advancesTurnTimer ? turnDuration(now: now) : nil)
        return Metric(kind: .elapsed, value: milliseconds.map(DisplayText.duration),
                      help: settled ? "Frozen when the turn ended." : "Time since this turn started.")
    }

    private var contextMetric: Metric {
        Metric(kind: .context, value: context.map(Self.contextText),
               help: "Current session context use. It is not frozen when a turn ends.")
    }

    private static let formattingLocale = Locale(identifier: "en_US_POSIX")

    static func speedText(_ speed: Double) -> String {
        String(format: "%.1f tok/s", locale: formattingLocale, speed)
    }

    static func outputText(_ tokens: UInt64) -> String {
        let digits = String(tokens)
        var grouped = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index).isMultiple(of: 3) { grouped.append(",") }
            grouped.append(digit)
        }
        return "\(grouped) tokens"
    }

    static func contextText(_ percent: Double) -> String {
        guard percent.isFinite, percent >= 0 else { return "—" }
        let tenths = (percent * 10).rounded() / 10
        if tenths == tenths.rounded() { return String(format: "%.0f%%", locale: formattingLocale, tenths) }
        return String(format: "%.1f%%", locale: formattingLocale, tenths)
    }
}

extension Snapshot {
    /// The per-root record key of a v2 snapshot. It is stable for one session even when several
    /// roots share a Harness process (and therefore a pid); v1 records have no such key.
    var instanceKey: String? {
        guard version >= 2, let key = instanceID.split(separator: "-").last,
              key.count == 16, key.allSatisfy(\.isHexDigit) else { return nil }
        return String(key)
    }

    /// The session picker label before collision disambiguation: project (or model). The
    /// process and root key are added only when labels actually collide.
    func sessionPickerBaseLabel(hideProjectName: Bool, sourceName: String?) -> String {
        let base: String
        if !hideProjectName, let project = DisplayText.compact(project, limit: 26) {
            base = project
        } else {
            base = DisplayText.compact(model, limit: 26) ?? "Session"
        }
        guard let sourceName, !sourceName.isEmpty else { return base }
        return "\(sourceName) · \(base)"
    }

    /// Picker labels keyed by snapshot ID. Display-shortened labels are disambiguated with the
    /// process when processes differ, or with an extending root-key prefix when one process owns
    /// several roots. Every assignment is checked against the complete set of labels already
    /// assigned, and the final fallback gets a deterministic numeric suffix if necessary, so the
    /// returned labels are globally unique. IDs, never labels, remain the selection values.
    /// Hidden project names are never used, falling back to the model or "Session".
    public static func sessionPickerLabels(for snapshots: [Snapshot],
                                           preferences: Preferences = .default) -> [String: String] {
        let hideProjectName = preferences.hideProjectName
        let mixedSources = SessionSource.hasMultipleSources(in: snapshots)
        func baseLabel(_ snapshot: Snapshot) -> String {
            snapshot.sessionPickerBaseLabel(hideProjectName: hideProjectName,
                                            sourceName: mixedSources ? snapshot.sourceName : nil)
        }
        var groups: [String: [Snapshot]] = [:]
        for snapshot in snapshots {
            groups[baseLabel(snapshot), default: []].append(snapshot)
        }

        var labels: [String: String] = [:]
        var used: Set<String> = []
        func claim(_ candidate: String) -> String {
            if used.insert(candidate).inserted { return candidate }
            var suffix = 2
            while true {
                let next = "\(candidate) · \(suffix)"
                if used.insert(next).inserted { return next }
                suffix += 1
            }
        }

        // Assign naturally unique base labels first. A disambiguated candidate must not steal a
        // label that another session already displays naturally (for example "Shared · 41").
        for snapshot in snapshots {
            let base = baseLabel(snapshot)
            if groups[base, default: []].count == 1 {
                labels[snapshot.id] = claim(base)
            }
        }

        for snapshot in snapshots {
            let base = baseLabel(snapshot)
            guard groups[base, default: []].count > 1 else { continue }
            let group = groups[base] ?? []
            var candidate: String
            if Set(group.map(\.pid)).count == group.count {
                candidate = "\(base) · \(snapshot.pid)"
                if used.contains(candidate) {
                    candidate = keyCandidate(base: base, snapshot: snapshot, used: used)
                        ?? "\(base) · \(snapshot.id)"
                }
            } else if let key = keyCandidate(base: base, snapshot: snapshot, used: used) {
                candidate = key
            } else {
                candidate = "\(base) · \(snapshot.id)"
            }
            labels[snapshot.id] = claim(candidate)
        }
        return labels
    }

    private static func keyCandidate(base: String, snapshot: Snapshot, used: Set<String>) -> String? {
        guard let key = snapshot.instanceKey else { return nil }
        for length in stride(from: 8, through: 16, by: 2) {
            let candidate = "\(base) · \(key.prefix(length))"
            if !used.contains(candidate) { return candidate }
        }
        return nil
    }
}

public struct SessionSelection {
    public static let attentionWindowMs: UInt64 = 8_000

    public private(set) var currentID: String?
    public private(set) var manualID: String?
    /// The deadline for the one-shot attention timer, present only while an unseen terminal
    /// completion is overriding active work. The app must schedule exactly one timer for it.
    public private(set) var attentionDeadline: UInt64?
    public private(set) var attentionOverridesActiveWork = false

    /// The active attention window. Seeded from `init` and changeable at runtime so preference
    /// changes take effect without recreating the selection state.
    public private(set) var attentionWindowMs: UInt64
    /// Uptime when the app started observing. A completion first discovered after the initial
    /// scan is only attention if it settled at or after this point; an older record that simply
    /// appeared late is already history, not a transition observed during this app lifetime.
    public let startUptimeMs: UInt64
    private var snapshots: [Snapshot] = []
    private var selected: Snapshot?
    /// Optional live session hosted by the focused Herdr pane. When present it beats all
    /// automatic tiers (including approval/attention) but never a live manual selection.
    private var focusedSessionID: String?
    private var hasScanned = false
    private var knownCompletionKeys: Set<CompletionKey> = []
    private var seenCompletionKeys: Set<CompletionKey> = []
    private var completionKeyOrder: [CompletionKey] = []
    private var attentionObservedAt: [CompletionKey: UInt64] = [:]
    private static let rememberedCompletionLimit = 256

    /// Test seam for the bounded acknowledgement history.
    var rememberedCompletionCount: Int { completionKeyOrder.count }

    public init(attentionWindowMs: UInt64 = SessionSelection.attentionWindowMs,
                startUptimeMs: UInt64 = 0) {
        self.attentionWindowMs = attentionWindowMs
        self.startUptimeMs = startUptimeMs
    }

    /// Changes the attention window for subsequent updates, letting a running app apply new
    /// preferences without restarting. Callers should recompute selection at the current time.
    public mutating func setAttentionWindowMs(_ milliseconds: UInt64) {
        attentionWindowMs = milliseconds
    }

    /// A live manual selection wins. Choosing one also acknowledges any attention, so a manual
    /// pick never gets stolen when its record disappears.
    public mutating func select(_ id: String?) {
        manualID = id
        if id != nil { clearAttention() }
    }

    @discardableResult
    public mutating func update(_ snapshots: [Snapshot], now: UInt64,
                                holdCompletion: Bool = false,
                                focusedSessionID: String? = nil) -> Snapshot? {
        self.snapshots = snapshots
        self.focusedSessionID = focusedSessionID
        let completions = completionsByKey(in: snapshots)
        let keys = Set(completions.keys)
        if !hasScanned {
            // Initial scan: a completion that predates this app is already seen and must not
            // produce an attention takeover.
            hasScanned = true
            for key in keys {
                remember(key)
                seenCompletionKeys.insert(key)
            }
        } else {
            for key in keys where !knownCompletionKeys.contains(key) {
                remember(key)
                guard let completion = completions[key], completion.endedUptimeMs >= startUptimeMs else {
                    seenCompletionKeys.insert(key)
                    continue
                }
                attentionObservedAt[key] = now
            }
        }
        pruneCompletionKeys(current: keys)
        let disappeared = attentionObservedAt.keys.filter { !keys.contains($0) }
        for key in disappeared {
            attentionObservedAt.removeValue(forKey: key)
            seenCompletionKeys.insert(key)
        }
        expireAttentionKeys(now: now)
        // Herdr focus is the strongest automatic signal: when the focused pane maps to a live
        // session it wins over every automatic tier, including approval/attention and an open
        // popover's held completion. A live manual selection still wins inside recompute.
        if manualID == nil, focusedSnapshot != nil {
            return recompute(now: now)
        }
        // While the popover is open for inspection, keep the displayed completion selected even
        // as active work publishes updates. Closing the popover updates without the hold, so
        // normal automatic priority resumes. Done data itself is never held stale: the matching
        // snapshot from this update is returned.
        if holdCompletion, manualID == nil,
           !snapshots.contains(where: { $0.state.isApproval }),
           let selected, selected.completion != nil,
           let current = snapshots.first(where: { $0.id == selected.id }) {
            self.selected = current
            currentID = current.id
            refreshAttentionTimer(now: now)
            return current
        }
        return recompute(now: now)
    }

    private var focusedSnapshot: Snapshot? {
        guard let focusedSessionID else { return nil }
        return snapshots.first(where: { $0.id == focusedSessionID })
    }

    private mutating func remember(_ key: CompletionKey) {
        if knownCompletionKeys.insert(key).inserted {
            completionKeyOrder.append(key)
        }
    }

    /// Keep the acknowledgement history bounded. Current completions are never
    /// pruned, so a visible Done cannot be re-alerted by the bound itself.
    private mutating func pruneCompletionKeys(current: Set<CompletionKey>) {
        var index = 0
        while completionKeyOrder.count > Self.rememberedCompletionLimit,
              index < completionKeyOrder.count {
            let key = completionKeyOrder[index]
            guard !current.contains(key) else {
                index += 1
                continue
            }
            completionKeyOrder.remove(at: index)
            knownCompletionKeys.remove(key)
            seenCompletionKeys.remove(key)
        }
    }

    /// The one-shot timer calls this. Expired attention becomes seen, then selection is
    /// recomputed; the completion record itself (Done) is untouched.
    @discardableResult
    public mutating func expireAttention(now: UInt64) -> Snapshot? {
        expireAttentionKeys(now: now)
        return recompute(now: now)
    }

    /// Opening the popover on a completion acknowledges that completion and cancels its
    /// attention timer, but keeps it selected so its Done record and retained metrics can be
    /// inspected. Done is snapshot data and is never cleared here. A later snapshot update may
    /// still recompute selection (for example back to active work).
    @discardableResult
    public mutating func markDisplayedCompletionSeen(now: UInt64) -> Snapshot? {
        guard let selected, let completion = selected.completion else { return selected }
        let key = completion.key(instanceID: selected.id)
        seenCompletionKeys.insert(key)
        attentionObservedAt.removeValue(forKey: key)
        refreshAttentionTimer(now: now)
        return selected
    }

    private func completionsByKey(in snapshots: [Snapshot]) -> [CompletionKey: Completion] {
        var completions: [CompletionKey: Completion] = [:]
        for snapshot in snapshots {
            if let completion = snapshot.completion {
                completions[completion.key(instanceID: snapshot.id)] = completion
            }
        }
        return completions
    }

    private mutating func expireAttentionKeys(now: UInt64) {
        let expired = attentionObservedAt.compactMap { key, observed -> CompletionKey? in
            let (deadline, overflow) = observed.addingReportingOverflow(attentionWindowMs)
            return overflow || now >= deadline ? key : nil
        }
        for key in expired {
            attentionObservedAt.removeValue(forKey: key)
            seenCompletionKeys.insert(key)
        }
    }

    private mutating func recompute(now: UInt64) -> Snapshot? {
        if let manualID {
            if let manual = snapshots.first(where: { $0.id == manualID }) {
                currentID = manual.id
                selected = manual
                refreshAttentionTimer(now: now)
                return manual
            }
            self.manualID = nil
        }
        if let focused = focusedSnapshot {
            currentID = focused.id
            selected = focused
            refreshAttentionTimer(now: now)
            return focused
        }
        guard !snapshots.isEmpty else {
            currentID = nil
            selected = nil
            refreshAttentionTimer(now: now)
            return nil
        }
        let tiers = snapshots.map { ($0, tier(of: $0, now: now)) }
        let winningTier = tiers.map(\.1).min() ?? 8
        let winners = tiers.filter { $0.1 == winningTier }.map(\.0)
        let chosen = choose(winners)
        currentID = chosen?.id
        selected = chosen
        refreshAttentionTimer(now: now)
        return chosen
    }

    private func tier(of snapshot: Snapshot, now: UInt64) -> Int {
        guard let completion = snapshot.completion else {
            if snapshot.state.isApproval { return 2 }
            if snapshot.state.isActiveWork { return 4 }
            if snapshot.state == .connecting { return 5 }
            if snapshot.state == .ready { return 7 }
            return 8
        }
        let key = completion.key(instanceID: snapshot.id)
        if seenCompletionKeys.contains(key) { return 6 }
        if let observed = attentionObservedAt[key] {
            let (deadline, overflow) = observed.addingReportingOverflow(attentionWindowMs)
            if overflow || now < deadline { return 3 }
        }
        return 6
    }

    private func choose(_ winners: [Snapshot]) -> Snapshot? {
        if let currentID, let current = winners.first(where: { $0.id == currentID }) {
            return current
        }
        return winners.min { lhs, rhs in
            let left = tieTime(lhs), right = tieTime(rhs)
            if left != right { return left > right }
            let leftTurn = lhs.turn ?? 0, rightTurn = rhs.turn ?? 0
            if leftTurn != rightTurn { return leftTurn > rightTurn }
            return lhs.id < rhs.id
        }
    }

    private func tieTime(_ snapshot: Snapshot) -> UInt64 {
        snapshot.completion?.endedUptimeMs ?? snapshot.observedUptimeMs
    }

    private mutating func refreshAttentionTimer(now: UInt64) {
        attentionDeadline = nil
        attentionOverridesActiveWork = false
        // A live Herdr focus owns the status bar; completions elsewhere remain
        // notification/history events but must not arm a timer that steals display.
        let focusIsActive = manualID == nil && focusedSnapshot != nil
        guard !focusIsActive,
              let selected, selected.completion != nil,
              tier(of: selected, now: now) == 3,
              snapshots.contains(where: { $0.state.isActiveWork }) else { return }
        let currentKeys = Set(completionsByKey(in: snapshots).keys)
        let deadlines = attentionObservedAt.compactMap { key, observed -> UInt64? in
            guard currentKeys.contains(key) else { return nil }
            let (deadline, overflow) = observed.addingReportingOverflow(attentionWindowMs)
            return overflow ? UInt64.max : deadline
        }
        guard let deadline = deadlines.min() else { return }
        attentionDeadline = deadline
        attentionOverridesActiveWork = true
    }

    private mutating func clearAttention() {
        for key in attentionObservedAt.keys { seenCompletionKeys.insert(key) }
        attentionObservedAt.removeAll()
        attentionDeadline = nil
        attentionOverridesActiveWork = false
    }
}

public enum DisplayText {
    /// Keep protocol strings single-line and prevent control characters from entering menu text.
    public static func compact(_ value: String?, limit: Int = 80) -> String? {
        guard let value else { return nil }
        let clean = value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let single = String(String.UnicodeScalarView(clean)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !single.isEmpty else { return nil }
        let prefix = single.prefix(limit)
        return prefix.count == single.count ? single : String(prefix) + "…"
    }

    public static func duration(_ milliseconds: UInt64) -> String {
        let seconds = milliseconds / 1_000
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3_600 { return "\(seconds / 60)m \(seconds % 60)s" }
        if seconds < 86_400 { return "\(seconds / 3_600)h \(seconds % 3_600 / 60)m" }
        return "\(seconds / 86_400)d"
    }
}
