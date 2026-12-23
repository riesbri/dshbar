import Foundation
import Testing
@testable import DshBarCore

@Suite
struct CompactionTests {
    private func snapshot(fields: [String: Any] = [:]) throws -> Snapshot {
        var object: [String: Any] = [
            "version": 2, "instance_id": "41-11-1-0123456789abcdef", "pid": 41,
            "process_start_sec": 11, "process_start_usec": 1,
            "revision": 1, "observed_uptime_ms": 10_000,
        ]
        object.merge(fields) { $1 }
        return try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: object))
    }

    @Test func testCompactionOutcomeDecodesConservatively() throws {
        let missing = try snapshot(fields: ["state": "ready"])
        #expect(missing.compactionOutcome == nil)
        #expect(missing.compactionKind == nil)
        #expect(missing.presentation(now: 11_000).compactionOutcome == nil)

        let completed = try snapshot(fields: ["state": "ready", "compaction_outcome": "completed"])
        #expect(completed.compactionKind == .completed)
        let failed = try snapshot(fields: ["state": "ready", "compaction_outcome": "failed"])
        #expect(failed.compactionKind == .failed)
        let interrupted = try snapshot(fields: ["state": "ready", "compaction_outcome": "interrupted"])
        #expect(interrupted.compactionKind == .interrupted)
        let unknownString = try snapshot(fields: ["state": "ready", "compaction_outcome": "weird"])
        #expect(unknownString.compactionKind == .unknown)
        #expect(completed.presentation(now: 11_000).compactionOutcome == .completed)
    }

    @Test func testCompactionDetailLabelsAndDoneSeparation() throws {
        let labels: [(CompactionKind, String)] = [
            (.completed, "Context compacted"),
            (.failed, "Compaction failed"),
            (.interrupted, "Compaction interrupted"),
            (.unknown, "Compaction outcome unknown"),
        ]
        for (kind, expected) in labels {
            #expect(kind.detail == expected)
            let snap = try snapshot(fields: ["state": "ready", "compaction_outcome": kind.rawValue])
            let presentation = snap.presentation(now: 11_000)
            #expect(presentation.compactionOutcome == kind)
            #expect(presentation.popoverLabel == "Ready")
            #expect(snap.completion == nil, "compaction outcome never fabricates a Done turn")
            #expect(snap.menuLabel(now: 11_000) == "Ready")
        }
        // A completed turn keeps Done and also carries the compaction detail.
        let done = try snapshot(fields: [
            "state": "ready", "turn": 3, "turn_outcome": "completed",
            "turn_ended_uptime_ms": 9_500, "compaction_outcome": "completed",
        ])
        let presentation = done.presentation(now: 12_000)
        #expect(presentation.popoverLabel == "Done")
        #expect(presentation.compactionOutcome == .completed)
        #expect(done.completion?.kind == .done)
    }

    @Test func testCompactionTimerAndPopoverLabel() throws {
        let compacting = try snapshot(fields: [
            "state": "compacting", "phase_elapsed_ms": 1_500, "observed_uptime_ms": 10_000,
        ])
        #expect(compacting.state.showsMenuTimer)
        #expect(compacting.menuLabel(now: 11_500) == "Compacting 3s")
        #expect(compacting.phaseDuration(now: 12_500) == 4_000)
        let presentation = compacting.presentation(now: 11_500)
        #expect(presentation.popoverLabel == "Compacting context…")
        #expect(presentation.metrics.map(\.kind) == [.speed, .output, .elapsed, .context])
        #expect(presentation.metric(.elapsed)?.isAvailable == false)
        // Approval state does not show the compaction timer, but timer resumes afterward.
        let approval = try snapshot(fields: ["state": "approval", "phase_elapsed_ms": 1_000])
        #expect(!approval.state.showsMenuTimer)
        #expect(approval.menuLabel(now: 11_000) == "Approval")
    }

    @Test func testDemoCoversCompactionKinds() {
        let demos = CompactionKind.allCases.map(DemoState.compaction)
        for demo in demos {
            #expect(Snapshot.demo(.ready, now: 1, compactionOutcome: .completed).compactionKind != nil)
            #expect(demo.snapshot(now: 1)?.compactionKind != nil)
        }
        let all = DemoState.all
        #expect(CompactionKind.allCases.allSatisfy { kind in all.contains(.compaction(kind)) })
    }
}
