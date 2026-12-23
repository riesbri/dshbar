import Darwin
import Foundation

public enum RunState: String, Codable, CaseIterable, Sendable {
    case ready, connecting, waiting, thinking, generating, tool, compacting
    case approval, question, offline, working

    public var label: String {
        switch self {
        case .tool: return "Running tool"
        case .approval: return "Needs approval"
        case .question: return "Needs input"
        default: return rawValue.capitalized
        }
    }
}

public struct ProcessIdentity: Equatable {
    public let pid: Int32
    public let seconds: UInt64
    public let microseconds: UInt64

    public init(pid: Int32, seconds: UInt64, microseconds: UInt64) {
        self.pid = pid
        self.seconds = seconds
        self.microseconds = microseconds
    }

    public init?(instanceID: String) {
        let components = instanceID.split(separator: "-", omittingEmptySubsequences: false)
        guard components.count == 3, let pid = Int32(components[0]), pid > 0,
              let seconds = UInt64(components[1]), seconds > 0,
              let microseconds = UInt64(components[2]), microseconds < 1_000_000 else { return nil }
        self.init(pid: pid, seconds: seconds, microseconds: microseconds)
        guard self.instanceID == instanceID else { return nil }
    }

    public var instanceID: String { "\(pid)-\(seconds)-\(microseconds)" }

    public static func live(pid: Int32) -> Self? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_status != UInt32(SZOMB) else { return nil }
        return Self(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}

public struct Snapshot: Codable, Equatable, Identifiable {
    public let version: Int
    public let instanceID: String
    public let pid: Int32
    public let processStartSec: UInt64
    public let processStartUsec: UInt64
    public let revision: UInt64
    public private(set) var observedUptimeMs: UInt64
    public let state: RunState
    /// v2 additive optional origin discriminator; nil means `harness` for legacy records.
    public let source: String?
    public private(set) var project: String?
    public let model: String?
    public let reasoningEffort: String?
    public let toolLabel: String?
    public let phaseElapsedMs: UInt64?
    public let turnElapsedMs: UInt64?
    public let outputTokens: UInt64?
    public let tokensPerSecond: Double?
    public let throughputKind: String?
    public let contextPercent: Double?
    /// v2 only: the live turn the record describes, and how it ended once it has.
    public let turn: UInt64?
    public let turnOutcome: String?
    /// v2 only: CLOCK_MONOTONIC_RAW at the matched `turn/end`, present with any outcome.
    public private(set) var turnEndedUptimeMs: UInt64?
    /// v2 only: outcome of the most recent settled compaction attempt, if published.
    public let compactionOutcome: String?

    enum CodingKeys: String, CodingKey {
        case version, pid, revision, state, source, project, model
        case instanceID = "instance_id", processStartSec = "process_start_sec", processStartUsec = "process_start_usec"
        case observedUptimeMs = "observed_uptime_ms", reasoningEffort = "reasoning_effort", toolLabel = "tool_label"
        case phaseElapsedMs = "phase_elapsed_ms", turnElapsedMs = "turn_elapsed_ms", outputTokens = "output_tokens"
        case tokensPerSecond = "tokens_per_second"
        case throughputKind = "throughput_kind", contextPercent = "context_percent"
        case turn, turnOutcome = "turn_outcome", turnEndedUptimeMs = "turn_ended_uptime_ms"
        case compactionOutcome = "compaction_outcome"
    }

    public var id: String { instanceID }
    public var identity: ProcessIdentity {
        ProcessIdentity(pid: pid, seconds: processStartSec, microseconds: processStartUsec)
    }

    public static func monotonicMilliseconds() -> UInt64 {
        var time = timespec()
        guard clock_gettime(CLOCK_MONOTONIC, &time) == 0 else { return 0 }
        return UInt64(time.tv_sec) * 1_000 + UInt64(time.tv_nsec) / 1_000_000
    }

    /// CLOCK_MONOTONIC minus CLOCK_MONOTONIC_RAW, sampled now. Both include sleep on macOS but
    /// diverge by days-scale drift, so v2 timestamps are moved into the v1 clock domain on read.
    public static func rawToMonotonicOffset() -> Int64 {
        Int64(bitPattern: clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000)
            - Int64(bitPattern: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000)
    }

    /// Saturating: a malformed or extreme observation can never trap or wrap. The settlement
    /// timestamp is produced on the same raw clock as the observation, so it moves with it.
    mutating func rebase(by offset: Int64) {
        observedUptimeMs = Self.rebased(observedUptimeMs, by: offset)
        if let ended = turnEndedUptimeMs {
            turnEndedUptimeMs = Self.rebased(ended, by: offset)
        }
    }

    private static func rebased(_ value: UInt64, by offset: Int64) -> UInt64 {
        let (moved, overflow) = Int64(clamping: value).addingReportingOverflow(offset)
        return overflow ? (offset > 0 ? UInt64(Int64.max) : 0) : UInt64(max(moved, 0))
    }

    /// Copy for output that must honour the "Hide project name" preference.
    public func hidingProject() -> Snapshot {
        var copy = self
        copy.project = nil
        return copy
    }

    public var completedSpeed: Double? {
        guard throughputKind == "completed_call", let tokensPerSecond,
              tokensPerSecond.isFinite, tokensPerSecond > 0 else { return nil }
        return tokensPerSecond
    }

    public var context: Double? {
        guard let contextPercent, contextPercent.isFinite, contextPercent >= 0 else { return nil }
        return contextPercent
    }

    public static func demo(_ state: RunState, now: UInt64, completion: CompletionKind? = nil,
                            compactionOutcome: CompactionKind? = nil) -> Self {
        let active = state.advancesTurnTimer
        let settled = completion != nil
        let outcome: String? = completion.map { kind in
            switch kind {
            case .done: return "completed"
            case .interrupted: return "interrupted"
            case .error: return "error"
            case .limitReached: return "max-tokens"
            case .blocked: return "blocked"
            case .unknown: return "unknown"
            }
        }
        let showsTurn = settled || active
        let showsWork = completion == .done || (settled == false && [.generating, .tool].contains(state))
        let speed = showsWork ? 42.5 : nil
        let ended = now >= 1_000 ? now - 1_000 : 0
        return Self(version: 2, instanceID: "1-1-0-0000000000000000", pid: 1,
                    processStartSec: 1, processStartUsec: 0,
                    revision: 1, observedUptimeMs: now, state: state, source: SessionSource.harness,
                    project: "Demo Project",
                    model: "Demo Model", reasoningEffort: "high",
                    toolLabel: state == .tool ? "Example tool" : nil,
                    phaseElapsedMs: state.showsMenuTimer ? 1_500 : nil,
                    turnElapsedMs: showsTurn ? 4_000 : nil,
                    outputTokens: showsWork ? 128 : nil,
                    tokensPerSecond: speed, throughputKind: speed == nil ? nil : "completed_call",
                    contextPercent: 23, turn: showsTurn ? 7 : nil,
                    turnOutcome: outcome, turnEndedUptimeMs: settled ? ended : nil,
                    compactionOutcome: compactionOutcome?.rawValue)
    }
}
