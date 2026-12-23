import Foundation

/// Aggregate outcome of one settled turn. Stored as a short stable string.
public enum HistoryOutcome: String, Codable, CaseIterable, Sendable {
    case completed
    case interrupted
    case error
    case maxTokens = "max-tokens"
    case blocked
    case unknown

    public init(_ kind: CompletionKind) {
        switch kind {
        case .done: self = .completed
        case .interrupted: self = .interrupted
        case .error: self = .error
        case .limitReached: self = .maxTokens
        case .blocked: self = .blocked
        case .unknown: self = .unknown
        }
    }

    /// Whether the outcome counts as an error in trends. A user-interrupted turn is a normal
    /// cancellation and an unknown outcome is not a confirmed failure; only failure outcomes
    /// (`error`, `max-tokens`, `blocked`) count as errors.
    public var isError: Bool {
        switch self {
        case .completed, .interrupted, .unknown:
            return false
        case .error, .maxTokens, .blocked:
            return true
        }
    }
}

/// One row of the bounded turn-history store. It carries aggregates only: never a session ID,
/// path, prompt, tool argument or any other record content.
public struct HistoryRecord: Equatable, Sendable {
    public let endedAtMs: UInt64
    public let outcome: HistoryOutcome
    public let durationMs: UInt64?
    public let outputTokens: UInt64?
    public let speed: Double?
    public let model: String?
    public let project: String?

    public init(endedAtMs: UInt64, outcome: HistoryOutcome, durationMs: UInt64? = nil,
                outputTokens: UInt64? = nil, speed: Double? = nil, model: String? = nil,
                project: String? = nil) {
        self.endedAtMs = endedAtMs
        self.outcome = outcome
        self.durationMs = durationMs
        self.outputTokens = outputTokens
        self.speed = speed
        self.model = model
        self.project = project
    }

    public var isError: Bool { outcome.isError }
}

/// Aggregate trends over a set of history rows. Missing durations or output tokens stay
/// missing (nil), never zero-filled. The median is computed over rows that carry a duration
/// (average of the two middle values, rounded down, for even counts).
public struct HistoryTrends: Equatable, Sendable {
    public let turns: Int
    public let errors: Int
    public let medianDurationMs: UInt64?
    public let outputTokens: UInt64?

    public init(turns: Int, errors: Int, medianDurationMs: UInt64?, outputTokens: UInt64?) {
        self.turns = turns
        self.errors = errors
        self.medianDurationMs = medianDurationMs
        self.outputTokens = outputTokens
    }

    public var isEmpty: Bool { turns == 0 }

    public static func compute(from records: [HistoryRecord]) -> HistoryTrends {
        let turns = records.count
        let errors = records.reduce(0) { $0 + ($1.outcome.isError ? 1 : 0) }

        let durations = records.compactMap(\.durationMs).sorted()
        var median: UInt64?
        if !durations.isEmpty {
            let middle = durations.count / 2
            if durations.count % 2 == 1 {
                median = durations[middle]
            } else {
                // Floor of the average of the two middle values without overflowing.
                let low = durations[middle - 1]
                let high = durations[middle]
                median = low / 2 + high / 2 + ((low % 2) + (high % 2)) / 2
            }
        }

        let tokenCount = records.compactMap(\.outputTokens).count
        var tokens: UInt64?
        if tokenCount > 0 {
            var total: UInt64 = 0
            for record in records {
                guard let value = record.outputTokens else { continue }
                let (sum, overflow) = total.addingReportingOverflow(value)
                total = overflow ? .max : sum
            }
            tokens = total
        }

        return HistoryTrends(turns: turns, errors: errors, medianDurationMs: median,
                             outputTokens: tokens)
    }

    /// Compact popover line, for example `Today: 3 turns · 1 error · median 4s · 512 tokens`.
    /// The median and token segments are omitted when no row carries that value.
    public func compactLine(label: String = "Today") -> String {
        var parts = [
            "\(label): \(turns) \(turns == 1 ? "turn" : "turns")",
            "\(errors) \(errors == 1 ? "error" : "errors")",
        ]
        if let medianDurationMs {
            parts.append("median \(DisplayText.duration(medianDurationMs))")
        }
        if let outputTokens {
            parts.append("\(outputTokens) \(outputTokens == 1 ? "token" : "tokens")")
        }
        return parts.joined(separator: " · ")
    }

    /// Spoken form for VoiceOver; the visible compact line is not read punctuation by punctuation.
    public func accessibilityText(label: String = "Today") -> String {
        var parts = [
            "\(label): \(turns) \(turns == 1 ? "turn" : "turns")",
            "\(errors) \(errors == 1 ? "error" : "errors")",
        ]
        if let medianDurationMs {
            parts.append("median duration \(DisplayText.duration(medianDurationMs))")
        }
        if let outputTokens {
            parts.append("\(outputTokens) output \(outputTokens == 1 ? "token" : "tokens")")
        }
        return parts.joined(separator: ", ")
    }
}

/// Time windows supported by the `history` CLI and trend helpers.
///
/// `today` is the local calendar day containing `nowMs` (local midnight inclusive to the next
/// local midnight exclusive). `7d`, `30d` and `90d` are the last N local calendar days
/// including today: from local midnight N-1 days before today through the end of today.
/// `all` returns every retained row. Calendar arithmetic uses the injected `Calendar` and its
/// time zone, so day boundaries follow local time and daylight-saving changes.
public enum HistoryRange: String, CaseIterable, Sendable {
    case today
    case last7Days = "7d"
    case last30Days = "30d"
    case last90Days = "90d"
    case all

    public var label: String { rawValue }

    public var days: Int? {
        switch self {
        case .today: return 1
        case .last7Days: return 7
        case .last30Days: return 30
        case .last90Days: return 90
        case .all: return nil
        }
    }

    public func filter(_ records: [HistoryRecord], nowMs: UInt64, calendar: Calendar) -> [HistoryRecord] {
        guard let days else { return records }
        let nowBounds = HistoryTime.dayBounds(containing: nowMs, calendar: calendar)
        guard let startDate = calendar.date(byAdding: .day, value: -(days - 1),
                                            to: HistoryTime.date(nowBounds.start)) else {
            // Fall back to millisecond arithmetic only if Calendar fails on an extreme date.
            let span = UInt64(days) * 86_400_000
            let start = nowBounds.start > span ? nowBounds.start - span + 86_400_000 : 0
            return records.filter { $0.endedAtMs >= start && $0.endedAtMs < nowBounds.end }
        }
        let startMs = HistoryTime.milliseconds(startDate)
        return records.filter { $0.endedAtMs >= startMs && $0.endedAtMs < nowBounds.end }
    }

    public static func filter(_ records: [HistoryRecord], range: HistoryRange, nowMs: UInt64,
                              calendar: Calendar = HistoryTime.currentCalendar) -> [HistoryRecord] {
        range.filter(records, nowMs: nowMs, calendar: calendar)
    }
}

/// Redacted history store health for diagnostics: only counts and file bytes, never rows.
public struct HistoryDiagnostics: Equatable, Sendable {
    public let rows: Int
    public let bytes: UInt64

    public init(rows: Int, bytes: UInt64) {
        self.rows = rows
        self.bytes = bytes
    }

    public var summaryText: String {
        "\(rows) \(rows == 1 ? "turn" : "turns"), \(bytes) bytes"
    }
}

/// Injectable wall-clock/calendar helpers shared by the store and CLI.
public enum HistoryTime {
    public static func wallClockMilliseconds() -> UInt64 {
        let seconds = Date().timeIntervalSince1970
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let milliseconds = seconds * 1_000
        guard milliseconds < Double(UInt64.max) else { return .max }
        return UInt64(milliseconds.rounded(.down))
    }

    public static var currentCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    public static func date(_ milliseconds: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
    }

    public static func milliseconds(_ date: Date) -> UInt64 {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let value = seconds * 1_000
        guard value < Double(UInt64.max) else { return .max }
        return UInt64(value.rounded(.down))
    }

    /// Local-day bounds in Unix milliseconds: start inclusive, next midnight exclusive.
    public static func dayBounds(containing nowMs: UInt64, calendar: Calendar) -> (start: UInt64, end: UInt64) {
        let startDate = calendar.startOfDay(for: date(nowMs))
        let endDate = calendar.date(byAdding: .day, value: 1, to: startDate)
            ?? startDate.addingTimeInterval(86_400)
        let start = milliseconds(startDate)
        let end = milliseconds(endDate)
        return (start, end > start ? end : start + 86_400_000)
    }
}

/// Prompt-free compaction for the two free-text fields allowed in history rows.
enum HistorySanitizer {
    static func model(_ value: String?, limit: Int = 80) -> String? {
        DisplayText.compact(value, limit: limit)
    }

    /// A project is reduced to its basename (either slash direction) and compacted.
    static func project(_ value: String?, limit: Int = 40) -> String? {
        guard let compact = DisplayText.compact(value, limit: 200) else { return nil }
        let components = compact.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .filter { $0 != "." && $0 != ".." }
        guard let last = components.last else { return nil }
        return DisplayText.compact(String(last), limit: limit)
    }

    static func speed(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }
}
