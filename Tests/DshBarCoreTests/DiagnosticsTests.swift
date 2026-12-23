import Foundation
import Testing
@testable import DshBarCore

@Suite
struct DiagnosticsTests {
    private func report(identifier: String = "v2",
                        location: String? = "/Users/alice/Library/Caches/dsh-status-v2",
                        scanned: Int = 5,
                        accepted: Int = 1,
                        rejected: [RejectionReason: Int] = [.deadProcess: 2, .decodeFailure: 1],
                        scannedAtMs: UInt64? = 10_000,
                        available: Bool = true) -> SourceReport {
        SourceReport(identifier: identifier, location: location, diagnostics: SourceDiagnostics(
            scanned: scanned, accepted: accepted, rejected: rejected,
            scannedAtMs: scannedAtMs, directoryAvailable: available))
    }

    @Test func testSummaryCountsAndRedaction() {
        let summary = DiagnosticsSummary(appVersion: "0.2.0", sources: [report()], liveSessionCount: 0,
                                         environmentExportConflict: true)
        #expect(summary.hasRejections)
        #expect(summary.totalRejected == 3)
        #expect(summary.rejectionCounts.map(\.reason) == [.deadProcess, .decodeFailure])
        #expect(summary.rejectionCounts.map(\.count) == [2, 1])
        #expect(summary.exportConflictWarning?.contains("DSHLINE_STATUS_EXPORT=1") == true)

        let text = summary.redactedText(nowMs: 12_500)
        #expect(text.contains("DshBar diagnostics"))
        #expect(text.contains("Version: 0.2.0"))
        #expect(text.contains("Live sessions: 0"))
        #expect(text.contains("dsh-status-v2"))
        #expect(text.contains("dead_process: 2"))
        #expect(text.contains("decode_failure: 1"))
        #expect(text.contains("last_scan=2s ago"))
        #expect(text.contains("DSHLINE_STATUS_EXPORT=1 conflict"))
        // Redacted copy never carries home/project paths, session IDs or content.
        #expect(!text.contains("/Users"))
        #expect(!text.contains("alice"))
        #expect(!text.contains("/Library"))
        #expect(!text.contains("42-11-1"))
    }

    @Test func testV1ExporterConflictDerivedFromObservedDiagnostics() {
        let v1 = report(identifier: "v1", location: "/Users/alice/Library/Caches/dshline-rust-status-v1",
                        scanned: 3, accepted: 2, rejected: [:], scannedAtMs: 10_000)
        let v2Only = report(identifier: "v2", accepted: 1, rejected: [:])

        // Real host conflict: v1 records are visible even though DshBar's own env has no export var.
        let observed = DiagnosticsSummary(appVersion: "0.2.0", sources: [v1, v2Only],
                                          liveSessionCount: 2)
        #expect(observed.v1ExporterActive)
        #expect(observed.hasExportConflict)
        #expect(observed.exportConflictWarning?.contains("DSHLINE_STATUS_EXPORT=1") == true)
        #expect(observed.exportConflictWarning?.contains("v1 exporter") == true)
        let observedText = observed.redactedText(nowMs: 12_500)
        #expect(observedText.contains("Conflict: legacy v1 exporter active (DSHLINE_STATUS_EXPORT=1)"))
        #expect(!observedText.contains("/Users"))
        #expect(!observedText.contains("alice"))

        // v2-only (or v1 with no accepted records) is not a conflict.
        let clean = DiagnosticsSummary(appVersion: "0.2.0", sources: [v2Only], liveSessionCount: 1)
        #expect(!clean.v1ExporterActive)
        #expect(!clean.hasExportConflict)
        #expect(clean.exportConflictWarning == nil)
        #expect(!clean.redactedText(nowMs: 12_500).contains("conflict"))

        let rejectedV1 = report(identifier: "v1", accepted: 0, rejected: [.deadProcess: 1])
        let noAccepted = DiagnosticsSummary(appVersion: "0.2.0", sources: [rejectedV1],
                                            liveSessionCount: 0)
        #expect(!noAccepted.v1ExporterActive)
        #expect(!noAccepted.hasExportConflict)
        #expect(noAccepted.exportConflictWarning == nil)

        // Shell-launched fallback: own environment still flags the conflict without v1 records.
        let envFallback = DiagnosticsSummary(appVersion: "0.2.0", sources: [v2Only],
                                             liveSessionCount: 1, environmentExportConflict: true)
        #expect(envFallback.hasExportConflict)
        #expect(!envFallback.v1ExporterActive)
        #expect(envFallback.exportConflictWarning?.contains("DSHLINE_STATUS_EXPORT=1") == true)
        #expect(envFallback.redactedText(nowMs: 12_500)
            .contains("Environment: DSHLINE_STATUS_EXPORT=1 conflict"))
    }

    @Test func testEmptyStateHintSaysWhatToDoAndAbbreviatesKnownPaths() {
        let hint = DiagnosticsSummary.emptyStateHint
        #expect(hint.contains("Connect an agent"))
        #expect(hint.contains("Diagnostics"))
        #expect(DiagnosticsSummary.abbreviatePath("/Users/alice/Library/Caches/dsh-status-v2",
                                                 homePath: "/Users/alice")
                == "~/Library/Caches/dsh-status-v2")
        #expect(DiagnosticsSummary.abbreviatePath("/tmp/elsewhere", homePath: "/Users/alice") == "/tmp/elsewhere")
        let empty = DiagnosticsSummary(appVersion: "0.2.0", sources: [], liveSessionCount: 0)
        #expect(!empty.hasRejections)
        #expect(empty.rejectedSummary == nil)
        #expect(empty.redactedText(nowMs: 1).contains("Sources: none"))
    }

    @Test func testLastScanAndRejectedAggregation() {
        let older = report(identifier: "v1", rejected: [.oversize: 1], scannedAtMs: 1_000, available: false)
        let newer = report(identifier: "v2", rejected: [.oversize: 2, .wrongVersion: 1], scannedAtMs: 9_000)
        let summary = DiagnosticsSummary(appVersion: "x", sources: [older, newer], liveSessionCount: 2)
        #expect(summary.rejectionCounts.map(\.reason) == [.wrongVersion, .oversize])
        #expect(summary.rejectionCounts.map(\.count) == [1, 3])
        #expect(summary.lastScanDescription(older, nowMs: 5_000) == "4s ago")
        #expect(summary.lastScanDescription(newer, nowMs: 5_000) == "just now")
        let never = SourceReport(identifier: "x", location: nil, diagnostics: SourceDiagnostics())
        #expect(summary.lastScanDescription(never, nowMs: 5_000) == "not scanned yet")
        let text = summary.redactedText(nowMs: 5_000)
        #expect(text.contains("available=no"))
        let inMemory = DiagnosticsSummary(appVersion: "x", sources: [never], liveSessionCount: 0)
        #expect(inMemory.redactedText(nowMs: 5_000).contains("Source x [in-memory]:"))
    }
}
