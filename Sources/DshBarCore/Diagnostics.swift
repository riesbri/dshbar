import Foundation

public struct RejectionCount: Identifiable, Equatable, Sendable {
    public let reason: RejectionReason
    public let count: Int

    public init(reason: RejectionReason, count: Int) {
        self.reason = reason
        self.count = count
    }

    public var id: String { reason.rawValue }
}

/// Redacted, pure diagnostics summary shared by the popover and (later) the CLI.
/// It carries only source identifiers, known-location basenames, versions and counters —
/// never record contents, project paths, session IDs or prompts.
public struct DiagnosticsSummary: Equatable, Sendable {
    public let appVersion: String
    public let sources: [SourceReport]
    public let liveSessionCount: Int
    public let environmentExportConflict: Bool
    /// Aggregate turn-history health (row count and file bytes); nil when unavailable.
    public let historyRowCount: Int?
    public let historyFileBytes: UInt64?

    public init(appVersion: String, sources: [SourceReport], liveSessionCount: Int,
                environmentExportConflict: Bool = false,
                historyRowCount: Int? = nil, historyFileBytes: UInt64? = nil) {
        self.appVersion = appVersion
        self.sources = sources
        self.liveSessionCount = liveSessionCount
        self.environmentExportConflict = environmentExportConflict
        self.historyRowCount = historyRowCount
        self.historyFileBytes = historyFileBytes
    }

    public var rejectionCounts: [RejectionCount] {
        var totals: [RejectionReason: Int] = [:]
        for source in sources {
            for (reason, count) in source.diagnostics.rejected {
                totals[reason, default: 0] += count
            }
        }
        return RejectionReason.allCases.compactMap { reason in
            guard let count = totals[reason], count > 0 else { return nil }
            return RejectionCount(reason: reason, count: count)
        }
    }

    public var hasRejections: Bool { !rejectionCounts.isEmpty }
    public var totalRejected: Int { rejectionCounts.reduce(0) { $0 + $1.count } }
    /// Plain fallback summary line when there are rejections, or nil when clean.
    public var rejectedSummary: String? {
        guard hasRejections else { return nil }
        return rejectionCounts.map { "\($0.reason.label) \($0.count)" }.joined(separator: ", ")
    }

    public static let emptyStateHint =
        "No live sessions. Connect an agent, then start or restart it. "
        + "If one is missing, Diagnostics shows what DshBar found."

    /// True when a source observed accepted records from the legacy v1 exporter. Hosts launched
    /// from Finder do not inherit the shell environment, so the v1 records themselves are the
    /// reliable signal that the old exporter is active in the host process.
    public var v1ExporterActive: Bool {
        sources.contains { $0.identifier == "v1" && $0.diagnostics.accepted > 0 }
    }

    /// Export conflict from either observed v1 records (real host conflict) or DshBar's own
    /// environment (shell-launched fallback).
    public var hasExportConflict: Bool {
        environmentExportConflict || v1ExporterActive
    }

    public var exportConflictWarning: String? {
        guard hasExportConflict else { return nil }
        if environmentExportConflict {
            return "DSHLINE_STATUS_EXPORT=1 is set: unset it to stop the old v1 exporter from duplicating sessions."
        }
        return "Legacy v1 exporter records detected: unset DSHLINE_STATUS_EXPORT=1 and restart the host to stop it duplicating sessions."
    }

    public var historySummaryText: String? {
        guard let historyRowCount, let historyFileBytes else { return nil }
        return HistoryDiagnostics(rows: historyRowCount, bytes: historyFileBytes).summaryText
    }

    /// Replaces the real home prefix with `~` for display of known cache locations.
    public static func abbreviatePath(_ path: String, homePath: String) -> String {
        if path == homePath { return "~" }
        if path.hasPrefix(homePath + "/") { return "~" + path.dropFirst(homePath.count) }
        return path
    }

    public func lastScanDescription(_ source: SourceReport, nowMs: UInt64) -> String {
        guard let scannedAt = source.diagnostics.scannedAtMs else { return "not scanned yet" }
        guard nowMs > scannedAt else { return "just now" }
        return "\(DisplayText.duration(nowMs - scannedAt)) ago"
    }

    public func redactedText(nowMs: UInt64) -> String {
        var lines = [
            "DshBar diagnostics",
            "Version: \(appVersion)",
            "Live sessions: \(liveSessionCount)",
        ]
        if environmentExportConflict {
            lines.append("Environment: DSHLINE_STATUS_EXPORT=1 conflict")
        } else if v1ExporterActive {
            lines.append("Conflict: legacy v1 exporter active (DSHLINE_STATUS_EXPORT=1)")
        }
        if let historySummaryText {
            lines.append("History: \(historySummaryText)")
        }
        if sources.isEmpty {
            lines.append("Sources: none")
        }
        for source in sources {
            let locationName = source.location.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "in-memory"
            let diagnostics = source.diagnostics
            let rejectedTotal = diagnostics.rejected.values.reduce(0, +)
            lines.append(
                "Source \(source.identifier) [\(locationName)]: "
                + "available=\(diagnostics.directoryAvailable ? "yes" : "no"), "
                + "scanned=\(diagnostics.scanned), accepted=\(diagnostics.accepted), "
                + "rejected=\(rejectedTotal), last_scan=\(lastScanDescription(source, nowMs: nowMs))"
            )
            for (reason, count) in diagnostics.rejected.sorted(by: { $0.key.rawValue < $1.key.rawValue })
            where count > 0 {
                lines.append("  \(reason.rawValue): \(count)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
