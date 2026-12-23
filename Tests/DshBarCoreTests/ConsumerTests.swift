import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct ConsumerTests {
    private let directory: URL
    private let scratch: TemporaryDirectory
    private let manager = FileManager.default

    init() throws {
        directory = manager.temporaryDirectory.appendingPathComponent("dshbar-consumer-\(UUID().uuidString)")
        scratch = TemporaryDirectory(directory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    // MARK: - Completion derivation

    @Test func testCompletedOutcomeMapsToDone() throws {
        let snapshot = try settled()
        let completion = try #require(snapshot.completion)
        #expect(completion.kind == .done)
        #expect(completion.turn == 1)
        #expect(completion.endedUptimeMs == 5_000)
    }

    @Test func testOutcomeMappingIsExact() throws {
        let cases: [(String, CompletionKind)] = [
            ("completed", .done),
            ("aborted", .interrupted),
            ("interrupted", .interrupted),
            ("error", .error),
            ("max-tokens", .limitReached),
            ("blocked", .blocked),
            ("forked", .unknown),
            ("other", .unknown),
            ("unknown", .unknown),
            ("something-new", .unknown),
        ]
        for (outcome, kind) in cases {
            let snapshot = try settled(outcome: outcome)
            #expect(snapshot.completion?.kind == kind, "\(outcome)")
            #expect(snapshot.presentation(now: 6_000).popoverLabel == kind.label, "\(outcome)")
        }
    }

    @Test func testCompletionNeedsEverySettlementPart() throws {
        #expect(try makeSnapshot(turn: 1, outcome: "completed").completion == nil)
        #expect(try makeSnapshot(turn: 1, ended: 5_000).completion == nil)
        #expect(try makeSnapshot(outcome: "completed", ended: 5_000).completion == nil)
        let active = try makeSnapshot(state: "generating", turn: 1, outcome: "completed", ended: 5_000)
        #expect(active.completion == nil, "active states suppress the overlay")
        let approval = try makeSnapshot(state: "approval", turn: 1, outcome: "completed", ended: 5_000)
        #expect(approval.completion == nil, "approval suppresses the overlay")
        #expect(try makeSnapshot().completion == nil)
    }

    @Test func testOldV2WithoutSettlementStaysPlainReady() throws {
        let old = try makeSnapshot(turn: 3, outcome: "completed", fields: [
            "first_output_delta_ms": 500,
            "output_tokens": 128,
            "tokens_per_second": 42.5,
            "throughput_kind": "completed_call",
            "turn_elapsed_ms": 2_000,
            "context_percent": 23,
        ])
        #expect(old.turn == 3)
        #expect(old.turnOutcome == "completed")
        #expect(old.completion == nil, "settlement timestamp is mandatory")
        let presentation = old.presentation(now: 90_000)
        #expect(presentation.popoverLabel == "Ready")
        #expect(presentation.metrics.map(\.kind) == [.context])
        #expect(old.menuLabel(now: 90_000) == "Ready")
    }

    @Test func testV1RecordNeverBecomesDone() throws {
        let plain = try makeSnapshot(version: 1)
        #expect(plain.completion == nil)
        // Even a forged v1 record carrying v2 settlement fields cannot produce Done.
        let forged = try makeSnapshot(version: 1, turn: 1, outcome: "completed", ended: 5_000)
        #expect(forged.completion == nil)
    }

    // MARK: - Decoding and clocks

    @Test func testSettlementTimestampDecodesAndRebasesWithObservation() throws {
        let snapshot = try settled(ended: 4_000, observed: 5_000)
        #expect(snapshot.observedUptimeMs == 5_000)
        #expect(snapshot.turnEndedUptimeMs == 4_000)
        var rebased = snapshot
        rebased.rebase(by: -1_000)
        #expect(rebased.observedUptimeMs == 4_000)
        #expect(rebased.turnEndedUptimeMs == 3_000)
    }

    @Test func testRebaseSaturatesBothTimestamps() throws {
        var high = try settled(ended: UInt64(Int64.max), observed: UInt64(Int64.max))
        high.rebase(by: 1)
        #expect(high.observedUptimeMs == UInt64(Int64.max))
        #expect(high.turnEndedUptimeMs == UInt64(Int64.max))
        var low = try settled(ended: 10, observed: 10)
        low.rebase(by: Int64.min)
        #expect(low.observedUptimeMs == 0)
        #expect(low.turnEndedUptimeMs == 0)
    }

    @Test func testUnknownOldKeysStillDecode() throws {
        let snapshot = try makeSnapshot(fields: ["first_output_delta_ms": 750, "something_else": "ignored"])
        #expect(snapshot.observedUptimeMs == 1_000)
        #expect(snapshot.completion == nil)
    }

    // MARK: - Metrics

    @Test func testDoneMetricsUseExactLabelsUnitsAndFrozenElapsed() throws {
        let done = try settled(observed: 10_000, fields: [
            "project": "Demo Project", "model": "Demo Model", "reasoning_effort": "high",
            "turn_elapsed_ms": 4_000, "output_tokens": 128, "tokens_per_second": 42.5,
            "throughput_kind": "completed_call", "context_percent": 23.5,
        ])
        let presentation = done.presentation(now: 999_999)
        #expect(presentation.completionKind == .done)
        #expect(presentation.metrics.map(\.kind) == [.speed, .output, .elapsed, .context])
        #expect(presentation.metrics.map(\.kind.label) == ["Speed", "Output", "Turn elapsed", "Context"])
        #expect(presentation.metrics.map(\.text) == ["42.5 tok/s", "128 tokens", "4s", "23.5%"])
        #expect(presentation.metrics[0].help.contains("most recently completed model call"))
        #expect(presentation.metrics[0].help.contains("not live throughput"))
        #expect(presentation.metrics[2].help == "Frozen when the turn ended.")
        #expect(presentation.profileTitle == "Demo Project")
        #expect(presentation.profileDetail == "Demo Model · high")
        #expect(presentation.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Done"))
        #expect(presentation.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Project Demo Project, model Demo Model, effort high"))
        #expect(presentation.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Speed 42.5 tok/s"))
        #expect(presentation.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Output 128 tokens"))
        #expect(presentation.menuAccessibilitySummary(phaseElapsedMs: nil).contains("turn elapsed 4s"))
        #expect(presentation.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Context 23.5%"))
    }

    @Test func testMissingMetricsRenderAsDashNeverZero() throws {
        let done = try settled()
        let presentation = done.presentation(now: 10_000)
        #expect(presentation.metrics.map(\.kind) == [.speed, .output, .elapsed, .context])
        #expect(presentation.metrics.allSatisfy { !$0.isAvailable })
        #expect(presentation.metrics.map(\.text) == ["—", "—", "—", "—"])
        #expect(presentation.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Speed unavailable"))
    }

    @Test func testRealZeroValuesAreNotTreatedAsMissing() throws {
        let done = try settled(fields: [
            "turn_elapsed_ms": 0, "output_tokens": 0, "tokens_per_second": 0,
            "throughput_kind": "completed_call", "context_percent": 0,
        ])
        let presentation = done.presentation(now: 10_000)
        #expect(presentation.metrics.map(\.text) == ["—", "0 tokens", "0s", "0%"])
    }

    @Test func testExtremeContextNeverTrapsFormatting() throws {
        let snapshot = try settled(fields: ["context_percent": 1e300])
        let context = try #require(snapshot.presentation(now: 10_000).metrics.last)
        #expect(context.kind == .context)
        #expect(context.isAvailable)
        #expect(!context.text.isEmpty)
        #expect(snapshot.context.map { $0.isFinite } == true)
    }

    @Test func testTerminalFailuresOmitSpeedAndOutput() throws {
        for kind in [CompletionKind.interrupted, .error, .limitReached, .blocked, .unknown] {
            let snapshot = try settled(outcome: outcome(for: kind), fields: [
                "turn_elapsed_ms": 2_000, "output_tokens": 128, "tokens_per_second": 42.5,
                "throughput_kind": "completed_call", "context_percent": 50,
            ])
            let presentation = snapshot.presentation(now: 900_000)
            #expect(presentation.completionKind == kind)
            #expect(presentation.metrics.map(\.kind) == [.elapsed, .context], "\(kind)")
            #expect(presentation.metrics.map(\.text) == ["2s", "50%"], "\(kind)")
            #expect(!presentation.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Speed"), "\(kind)")
            #expect(!presentation.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Output"), "\(kind)")
        }
        #expect(CompletionKind.interrupted.label == "Interrupted")
        #expect(CompletionKind.limitReached.label == "Limit reached")
    }

    @Test func testActiveMetricsRunAndReadyShowsNoPriorTurnNumbers() throws {
        let active = try makeSnapshot(state: "generating", observed: 10_000, fields: [
            "turn_elapsed_ms": 1_000, "output_tokens": 0, "tokens_per_second": 12.34,
            "throughput_kind": "completed_call", "context_percent": 40,
        ])
        let live = active.presentation(now: 12_500)
        #expect(live.completion == nil)
        #expect(live.metrics.map(\.kind) == [.speed, .output, .elapsed, .context])
        #expect(live.metrics.map(\.text) == ["12.3 tok/s", "0 tokens", "3s", "40%"])

        let ready = try makeSnapshot(observed: 10_000, fields: [
            "turn_elapsed_ms": 4_000, "output_tokens": 128, "tokens_per_second": 42.5,
            "throughput_kind": "completed_call", "context_percent": 23,
        ])
        let idle = ready.presentation(now: 999_999)
        #expect(idle.completion == nil)
        #expect(idle.metrics.map(\.kind) == [.context])
        #expect(idle.metrics.map(\.text) == ["23%"])
        #expect(ready.menuLabel(now: 999_999) == "Ready")
        #expect(!idle.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Speed"))
        #expect(!idle.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Elapsed"))
    }

    @Test func testMenuLabelsAndSymbolsAreExplicitForEveryTerminalKind() throws {
        let expected: [(CompletionKind, String)] = [
            (.done, "✓"), (.interrupted, "■"), (.error, "✕"),
            (.limitReached, "▲"), (.blocked, "⊘"), (.unknown, "?"),
        ]
        let labels = Set(CompletionKind.allCases.map(\.label))
        let symbols = Set(CompletionKind.allCases.map(\.menuSymbol))
        let systemSymbols = Set(CompletionKind.allCases.map(\.systemSymbolName))
        #expect(labels.count == CompletionKind.allCases.count)
        #expect(symbols.count == CompletionKind.allCases.count)
        #expect(systemSymbols.count == CompletionKind.allCases.count)
        for (kind, symbol) in expected {
            let snapshot = try settled(outcome: outcome(for: kind))
            #expect(snapshot.menuLabel(now: 10_000) == kind.label)
            #expect(snapshot.presentation(now: 10_000).statusSymbol == symbol)
            #expect(snapshot.presentation(now: 10_000).completionKind == kind)
        }
    }

    @Test func testDemoCoversEveryRunStateAndTerminalKind() throws {
        for state in RunState.allCases {
            let demo = Snapshot.demo(state, now: 10_000)
            #expect(demo.state == state)
            #expect(demo.version == 2)
            if state == .ready {
                #expect(demo.completion == nil)
                #expect(demo.presentation(now: 10_000).metrics.map(\.kind) == [.context])
            }
        }
        for kind in CompletionKind.allCases {
            let demo = Snapshot.demo(.ready, now: 10_000, completion: kind)
            #expect(demo.completion?.kind == kind)
            let presentation = demo.presentation(now: 10_000)
            #expect(presentation.popoverLabel == kind.label)
            if kind == .done {
                #expect(presentation.metrics.map(\.kind) == [.speed, .output, .elapsed, .context])
                #expect(presentation.metrics[0].isAvailable)
                #expect(presentation.metrics[1].isAvailable)
            } else {
                #expect(presentation.metrics.map(\.kind) == [.elapsed, .context])
                #expect(presentation.metrics[0].isAvailable)
            }
        }
    }

    // MARK: - Session selection

    @Test func testPriorityOrder() throws {
        let offline = try makeSnapshot(id: "offline", state: "offline", observed: 50)
        let ready = try makeSnapshot(id: "ready", state: "ready", observed: 60)
        let seenDone = try settled(id: "seen", ended: 70, observed: 70)
        let connecting = try makeSnapshot(id: "connecting", state: "connecting", observed: 80)
        let active = try makeSnapshot(id: "active", state: "generating", observed: 90)
        let approval = try makeSnapshot(id: "approval", state: "approval", observed: 95)

        var selection = SessionSelection()
        #expect(selection.update([offline, ready, seenDone, connecting, active], now: 1_000)?.id == "active")
        #expect(selection.update([offline, ready, seenDone, connecting, active, approval], now: 1_001)?.id == "approval")
        selection.select("ready")
        #expect(selection.update([ready, approval, active], now: 1_002)?.id == "ready")
        selection.select(nil)

        var connectingSelection = SessionSelection()
        #expect(connectingSelection.update([offline, ready, seenDone, connecting], now: 1_000)?.id == "connecting")
        var seenSelection = SessionSelection()
        #expect(seenSelection.update([offline, ready, seenDone], now: 1_000)?.id == "seen")
        var readySelection = SessionSelection()
        #expect(readySelection.update([offline, ready], now: 1_000)?.id == "ready")
    }

    @Test func testInitialScanNeverRaisesAttention() throws {
        let done = try settled(id: "done", ended: 2_000, observed: 2_100)
        let active = try makeSnapshot(id: "active", state: "generating", observed: 2_050)
        var selection = SessionSelection()
        #expect(selection.update([done, active], now: 2_200)?.id == "active")
        #expect(!selection.attentionOverridesActiveWork)
        #expect(selection.attentionDeadline == nil)
        // With active work gone the already-seen Done is still selectable, just not attentional.
        #expect(selection.update([done], now: 2_300)?.id == "done")
        #expect(selection.attentionDeadline == nil)
    }

    @Test func testAttentionKeyIsStableAcrossSettlementRebase() throws {
        let active = try makeSnapshot(id: "worker", state: "generating", observed: 100)
        let first = try settled(id: "session", turn: 1, ended: 2_000, observed: 2_000)
        // The same turn after a clock-offset refresh: only the rebased timestamps move.
        let rebased = try settled(id: "session", turn: 1, ended: 2_010, observed: 2_010)
        var selection = SessionSelection()
        _ = selection.update([active], now: 100)
        #expect(selection.update([active, first], now: 200)?.id == "session")
        #expect(selection.attentionDeadline == 8_200)
        _ = selection.markDisplayedCompletionSeen(now: 300)
        #expect(selection.attentionDeadline == nil)
        #expect(selection.update([active, rebased], now: 400)?.id == "worker")
        #expect(selection.attentionDeadline == nil, "a rebase does not re-alert a seen completion")
        // A different turn is a new completion identity and does alert.
        let next = try settled(id: "session", turn: 2, ended: 4_000, observed: 4_000)
        #expect(selection.update([active, next], now: 500)?.id == "session")
        #expect(selection.attentionDeadline == 8_500)
    }

    @Test func testCompletionHistoryIsBounded() throws {
        let active = try makeSnapshot(id: "active", state: "generating", observed: 100)
        var selection = SessionSelection()
        _ = selection.update([active], now: 100)
        for turn in 1...300 {
            let done = try settled(id: "session", turn: UInt64(turn), ended: UInt64(1_000 + turn))
            _ = selection.update([active, done], now: UInt64(1_000 + turn))
        }
        #expect(selection.rememberedCompletionCount <= 256)
        #expect(selection.rememberedCompletionCount >= 32)
    }

    @Test func testPopoverHoldKeepsDoneAcrossActiveUpdates() throws {
        let active = try makeSnapshot(id: "active", state: "generating", observed: 100)
        var selection = SessionSelection()
        _ = selection.update([active], now: 100)
        let done = try settled(id: "done", ended: 200)
        #expect(selection.update([active, done], now: 300)?.id == "done")
        _ = selection.markDisplayedCompletionSeen(now: 400)

        // With the popover open, active work updates must not replace the inspected Done.
        #expect(selection.update([active, done], now: 500, holdCompletion: true)?.id == "done")
        #expect(selection.update([active, done], now: 600, holdCompletion: true)?.id == "done")

        // Closing the popover resumes automatic priority.
        #expect(selection.update([active, done], now: 700)?.id == "active")
        #expect(done.completion?.kind == .done)
    }

    @Test func testPopoverHoldDoesNotOverrideManualSelectionOrHideApproval() throws {
        let active = try makeSnapshot(id: "active", state: "generating", observed: 100)
        let approval = try makeSnapshot(id: "approval", state: "approval", observed: 110)
        let done = try settled(id: "done", ended: 200)

        var manual = SessionSelection()
        _ = manual.update([active], now: 100)
        #expect(manual.update([active, done], now: 300)?.id == "done")
        _ = manual.markDisplayedCompletionSeen(now: 400)
        manual.select("active")
        #expect(manual.update([active, done], now: 500, holdCompletion: true)?.id == "active")

        var attention = SessionSelection()
        _ = attention.update([active], now: 100)
        #expect(attention.update([active, done], now: 300)?.id == "done")
        _ = attention.markDisplayedCompletionSeen(now: 400)
        #expect(attention.update([active, done], now: 500, holdCompletion: true)?.id == "done")
        // A new approval must not be hidden by the inspected Done.
        #expect(attention.update([approval, active, done], now: 600, holdCompletion: true)?.id == "approval")
        #expect(done.completion?.kind == .done)
    }

    @Test func testAttentionIgnoresCompletionPredatingThisAppLifetime() throws {
        let active = try makeSnapshot(id: "active", state: "generating", observed: 5_100)
        let old = try settled(id: "old", ended: 4_000, observed: 4_100)
        var selection = SessionSelection(startUptimeMs: 5_000)
        _ = selection.update([], now: 5_000)
        #expect(selection.update([active, old], now: 6_000)?.id == "active")
        #expect(selection.attentionDeadline == nil)
        #expect(!selection.attentionOverridesActiveWork)
        #expect(old.completion?.kind == .done)
    }

    @Test func testAttentionOnlyForObservedTransitionsAndExpiresOnce() throws {
        let active = try makeSnapshot(id: "active", state: "generating", observed: 100)
        var selection = SessionSelection()
        _ = selection.update([active], now: 1_000)
        #expect(selection.attentionDeadline == nil)

        let done = try settled(id: "done", ended: 2_000, observed: 2_100)
        #expect(selection.update([active, done], now: 2_200)?.id == "done")
        #expect(selection.attentionOverridesActiveWork)
        #expect(selection.attentionDeadline == 10_200)
        #expect(selection.update([active, done], now: 9_000)?.id == "done")
        #expect(selection.attentionDeadline == 10_200)

        #expect(selection.expireAttention(now: 10_200)?.id == "active")
        #expect(!selection.attentionOverridesActiveWork)
        #expect(selection.attentionDeadline == nil)
        #expect(done.completion?.kind == .done, "expiry never clears Done")

        #expect(selection.update([active, done], now: 10_300)?.id == "active")
        #expect(selection.attentionDeadline == nil)
    }

    @Test func testAttentionTimerOnlyWhileOverridingActiveWork() throws {
        let ready = try makeSnapshot(id: "ready", state: "ready")
        var noActive = SessionSelection()
        _ = noActive.update([ready], now: 100)
        let done = try settled(id: "done", ended: 200)
        #expect(noActive.update([ready, done], now: 300)?.id == "done")
        #expect(noActive.attentionDeadline == nil)
        #expect(!noActive.attentionOverridesActiveWork)

        let active = try makeSnapshot(id: "active", state: "generating")
        let approval = try makeSnapshot(id: "approval", state: "approval")
        let second = try settled(id: "second", ended: 200)
        var approvalFirst = SessionSelection()
        _ = approvalFirst.update([active], now: 100)
        #expect(approvalFirst.update([active, approval, second], now: 300)?.id == "approval")
        #expect(approvalFirst.attentionDeadline == nil)
        #expect(approvalFirst.update([active, second], now: 400)?.id == "second")
        #expect(approvalFirst.attentionDeadline == 8_300)
    }

    @Test func testManualSelectionWinsAndCancelsAttention() throws {
        let active = try makeSnapshot(id: "active", state: "generating", observed: 100)
        var selection = SessionSelection()
        _ = selection.update([active], now: 100)
        let done = try settled(id: "done", ended: 200)
        #expect(selection.update([active, done], now: 300)?.id == "done")

        selection.select("active")
        #expect(selection.update([active, done], now: 400)?.id == "active")
        #expect(selection.attentionDeadline == nil)
        #expect(selection.update([done], now: 500)?.id == "done")
        #expect(selection.manualID == nil, "a disappeared manual selection falls back")
        #expect(selection.update([done], now: 600)?.id == "done")
    }

    @Test func testPopoverAcknowledgementKeepsDisplayedDoneSelected() throws {
        let active = try makeSnapshot(id: "active", state: "generating", observed: 100)
        var selection = SessionSelection()
        _ = selection.update([active], now: 100)
        let done = try settled(id: "done", ended: 200, fields: [
            "project": "Project", "turn_elapsed_ms": 2_000, "output_tokens": 128,
            "tokens_per_second": 42.5, "throughput_kind": "completed_call", "context_percent": 50,
        ])
        #expect(selection.update([active, done], now: 300)?.id == "done")
        #expect(selection.attentionOverridesActiveWork)
        #expect(selection.attentionDeadline == 8_300)

        // Opening the popover acknowledges the displayed completion and cancels its attention,
        // but keeps it selected so Done and its retained metrics can be inspected.
        let acknowledgedSnapshot = selection.markDisplayedCompletionSeen(now: 400)
        #expect(acknowledgedSnapshot?.id == "done")
        let acknowledged = try #require(acknowledgedSnapshot)
        #expect(selection.currentID == "done")
        #expect(!selection.attentionOverridesActiveWork)
        #expect(selection.attentionDeadline == nil)
        let presentation = acknowledged.presentation(now: 400)
        #expect(presentation.completionKind == .done)
        #expect(presentation.popoverLabel == "Done")
        #expect(acknowledged.menuLabel(now: 400) == "Done")
        #expect(presentation.metrics.map(\.text) == ["42.5 tok/s", "128 tokens", "2s", "50%"])

        // A later snapshot update may recompute selection to active work; Done remains.
        #expect(selection.update([active, done], now: 500)?.id == "active")
        #expect(selection.update([active, done], now: 600)?.id == "active")
        #expect(done.presentation(now: 700).completionKind == .done)
        #expect(done.presentation(now: 700).metrics.map(\.text) == ["42.5 tok/s", "128 tokens", "2s", "50%"])
    }

    @Test func testManualSelectionStillWinsAfterPopoverAcknowledgement() throws {
        let active = try makeSnapshot(id: "active", state: "generating", observed: 100)
        var selection = SessionSelection()
        _ = selection.update([active], now: 100)
        let done = try settled(id: "done", ended: 200)
        #expect(selection.update([active, done], now: 300)?.id == "done")
        _ = selection.markDisplayedCompletionSeen(now: 400)

        // Manual selection of active work still wins over the acknowledged Done.
        selection.select("active")
        #expect(selection.update([active, done], now: 500)?.id == "active")
        #expect(selection.attentionDeadline == nil)

        // Manual selection of Done keeps it visible for inspection despite active work.
        selection.select("done")
        #expect(selection.update([active, done], now: 600)?.id == "done")
        #expect(selection.manualID == "done")
        #expect(selection.update([active, done], now: 700)?.id == "done")
        #expect(!selection.attentionOverridesActiveWork)
        #expect(selection.attentionDeadline == nil)
    }

    @Test func testSessionPickerLabelsDisambiguateRootsSharingOneProcess() throws {
        let first = try settled(id: "41-11-1-0123456789abcdef", ended: 200, fields: ["project": "Shared"])
        let second = try settled(id: "41-11-1-fedcba9876543210", ended: 300, fields: ["project": "Shared"])
        let labels = Snapshot.sessionPickerLabels(for: [first, second])
        #expect(labels[first.id] == "Shared · 01234567")
        #expect(labels[second.id] == "Shared · fedcba98")
        #expect(labels[first.id] != labels[second.id])

        // A single session has no process noise; distinct processes use the pid.
        #expect(Snapshot.sessionPickerLabels(for: [first])[first.id] == "Shared")
        let otherProcess = try makeSnapshot(id: "42-11-1-fedcba9876543210", pid: 42, turn: 1,
                                            outcome: "completed", ended: 400, fields: ["project": "Shared"])
        let distinct = Snapshot.sessionPickerLabels(for: [first, otherProcess])
        #expect(distinct[first.id] == "Shared · 41")
        #expect(distinct[otherProcess.id] == "Shared · 42")
    }

    @Test func testSessionPickerLabelsExtendCollidingKeyPrefixes() throws {
        let first = try settled(id: "41-11-1-0123456789abcdef", ended: 200, fields: ["project": "Shared"])
        let second = try settled(id: "41-11-1-01234567fedcba98", ended: 300, fields: ["project": "Shared"])
        let labels = Snapshot.sessionPickerLabels(for: [first, second])
        #expect(labels[first.id] == "Shared · 01234567")
        #expect(labels[second.id] == "Shared · 01234567fe")
        #expect(labels[first.id] != labels[second.id])
    }

    @Test func testSessionPickerLabelsAvoidNaturalSuffixCollisions() throws {
        let sharedOne = try makeSnapshot(id: "41-11-1-aaaaaaaaaaaaaaaa", pid: 41,
                                         fields: ["project": "Shared"])
        let sharedTwo = try makeSnapshot(id: "42-11-1-bbbbbbbbbbbbbbbb", pid: 42,
                                         fields: ["project": "Shared"])
        let naturallySuffixed = try makeSnapshot(id: "99-11-1-cccccccccccccccc", pid: 99,
                                                 fields: ["project": "Shared · 41"])
        let snapshots = [sharedOne, sharedTwo, naturallySuffixed]
        let labels = Snapshot.sessionPickerLabels(for: snapshots)
        #expect(labels.count == snapshots.count)
        #expect(Set(labels.values).count == snapshots.count)
        #expect(labels[sharedOne.id] == "Shared · aaaaaaaa")
        #expect(labels[sharedTwo.id] == "Shared · 42")
        #expect(labels[naturallySuffixed.id] == "Shared · 41")
    }

    @Test func testLegacySessionPickerLabelsAreDeterministicAndUnique() throws {
        let first = try makeSnapshot(id: "41-11-1", version: 1, pid: 41,
                                     fields: ["project": "Shared"])
        let second = try makeSnapshot(id: "42-11-1", version: 1, pid: 42,
                                      fields: ["project": "Shared"])
        let snapshots = [first, second]
        let labels = Snapshot.sessionPickerLabels(for: snapshots)
        #expect(labels.count == snapshots.count)
        #expect(Set(labels.values).count == snapshots.count)
        #expect(labels[first.id] == "Shared · 41")
        #expect(labels[second.id] == "Shared · 42")
        #expect(Snapshot.sessionPickerLabels(for: snapshots) == labels)
    }

    @Test func testSessionPickerLabelsResolveFallbackCollisions() throws {
        let targetID = "1-1-1-0123456789abcdef"
        let target = try makeSnapshot(id: targetID, pid: 1, fields: ["project": "S"])
        let sibling = try makeSnapshot(id: "1-1-1-fedcba9876543210", pid: 1,
                                       fields: ["project": "S"])
        let prefixes = ["01234567", "0123456789", "0123456789ab",
                        "0123456789abcd", "0123456789abcdef"]
        var sessions = [target, sibling]
        for (index, prefix) in prefixes.enumerated() {
            let id = "\(50 + index)-11-1-111111111111111\(index)"
            sessions.append(try makeSnapshot(id: id, pid: Int32(50 + index),
                                             fields: ["project": "S · \(prefix)"]))
        }
        let fallback = "S · \(targetID)"
        sessions.append(try makeSnapshot(id: "60-11-1-7777777777777777", pid: 60,
                                         fields: ["project": fallback]))
        let labels = Snapshot.sessionPickerLabels(for: sessions)
        #expect(labels.count == sessions.count)
        #expect(Set(labels.values).count == sessions.count)
        #expect(labels[target.id] == "\(fallback) · 2")
        #expect(labels[sibling.id] == "S · fedcba98")
        #expect(labels[target.id] != fallback)
    }

    @Test func testSessionPickerLabelsPreserveSimpleAndModelFallbackLabels() throws {
        let project = try makeSnapshot(id: "41-11-1-aaaaaaaaaaaaaaaa", pid: 41,
                                       fields: ["project": "Project", "model": "Model"])
        let model = try makeSnapshot(id: "42-11-1-bbbbbbbbbbbbbbbb", pid: 42,
                                     fields: ["model": "Model"])
        let snapshots = [project, model]
        let labels = Snapshot.sessionPickerLabels(for: snapshots)
        #expect(labels[project.id] == "Project")
        #expect(labels[model.id] == "Model")
        #expect(labels.count == snapshots.count)
        #expect(Set(labels.keys) == Set(snapshots.map(\.id)))
    }

    @Test func testOutputGroupingAndProfileFallbacks() throws {
        let done = try settled(fields: ["output_tokens": 1_284])
        let presentation = done.presentation(now: 10_000)
        #expect(presentation.metric(.output)?.text == "1,284 tokens")
        let large = try settled(fields: ["output_tokens": 1_234_567])
        #expect(large.presentation(now: 10_000).metric(.output)?.text == "1,234,567 tokens")

        let modelOnly = try settled(fields: ["model": "Model", "reasoning_effort": "high"])
        #expect(modelOnly.presentation(now: 10_000).profileTitle == "Model")
        #expect(modelOnly.presentation(now: 10_000).profileDetail == "high")

        let empty = try settled()
        #expect(empty.presentation(now: 10_000).profileTitle == nil)
        #expect(empty.presentation(now: 10_000).profileDetail == nil)
    }

    @Test func testMenuAccessibilitySeparatesPhaseFromTurnElapsed() throws {
        let waiting = try makeSnapshot(state: "waiting", observed: 1_000, fields: [
            "phase_elapsed_ms": 0, "turn_elapsed_ms": 0,
        ])
        let phase = waiting.phaseDuration(now: 2_500)
        let summary = waiting.presentation(now: 2_500).menuAccessibilitySummary(phaseElapsedMs: phase)
        #expect(phase == 1_500)
        #expect(summary.contains("phase elapsed 1s"))
        #expect(!summary.contains("turn elapsed"))

        let done = try settled(fields: ["turn_elapsed_ms": 4_000])
        let doneSummary = done.presentation(now: 10_000)
            .menuAccessibilitySummary(phaseElapsedMs: nil)
        #expect(doneSummary.contains("turn elapsed 4s"))
    }

    @Test func testOldDoneNeverOutranksActiveWork() throws {
        let done = try settled(id: "done", ended: 100)
        var selection = SessionSelection()
        #expect(selection.update([done], now: 10_000)?.id == "done")
        let active = try makeSnapshot(id: "active", state: "thinking", observed: 10_100)
        #expect(selection.update([done, active], now: 10_100)?.id == "active")
    }

    @Test func testDeterministicTiesAndStableCurrentSession() throws {
        let a = try makeSnapshot(id: "a", state: "generating", observed: 100)
        let b = try makeSnapshot(id: "b", state: "generating", observed: 200)
        var selection = SessionSelection()
        #expect(selection.update([a, b], now: 1_000)?.id == "b")
        let aNewer = try makeSnapshot(id: "a", state: "generating", observed: 300)
        #expect(selection.update([aNewer, b], now: 1_000)?.id == "b", "current ID stays in the winning tier")

        let x = try makeSnapshot(id: "x", state: "generating", observed: 500, turn: 1)
        let y = try makeSnapshot(id: "y", state: "generating", observed: 500, turn: 2)
        var turns = SessionSelection()
        #expect(turns.update([x, y], now: 1_000)?.id == "y", "higher turn wins")

        let c = try makeSnapshot(id: "c", state: "generating", observed: 500, turn: 2)
        let d = try makeSnapshot(id: "d", state: "generating", observed: 500, turn: 2)
        var ids = SessionSelection()
        #expect(ids.update([d, c], now: 1_000)?.id == "c", "ID ascending breaks a complete tie")

        let active = try makeSnapshot(id: "worker", state: "generating", observed: 10)
        let old = try settled(id: "old", turn: 1, ended: 1_000)
        let new = try settled(id: "new", turn: 2, ended: 2_000)
        var settlements = SessionSelection()
        _ = settlements.update([active], now: 100)
        #expect(settlements.update([active, old, new], now: 2_100)?.id == "new")

        let lowTurn = try settled(id: "low", turn: 1, ended: 3_000)
        let highTurn = try settled(id: "high", turn: 2, ended: 3_000)
        var equalSettlement = SessionSelection()
        _ = equalSettlement.update([active], now: 100)
        #expect(equalSettlement.update([active, lowTurn, highTurn], now: 3_100)?.id == "high")

        let aa = try settled(id: "aa", turn: 2, ended: 4_000)
        let ab = try settled(id: "ab", turn: 2, ended: 4_000)
        var equalEverything = SessionSelection()
        _ = equalEverything.update([active], now: 100)
        #expect(equalEverything.update([active, ab, aa], now: 4_100)?.id == "aa")
    }

    @Test func testNextTurnAndRecordLossClearTheOverlayForSelection() throws {
        let done = try settled(id: "session", turn: 1, ended: 2_000)
        let next = try makeSnapshot(id: "session", state: "thinking", observed: 3_000, turn: 2,
                                    fields: ["turn_elapsed_ms": 10])
        #expect(done.presentation(now: 3_000).completionKind == .done)
        #expect(next.completion == nil)
        #expect(next.presentation(now: 3_100).metrics.map(\.kind) == [.speed, .output, .elapsed, .context])

        var selection = SessionSelection()
        _ = selection.update([done], now: 3_000)
        #expect(selection.update([next], now: 3_100)?.id == "session")
        #expect(selection.update([], now: 3_200) == nil)
        #expect(selection.currentID == nil)
    }

    // MARK: - Helpers

    private func outcome(for kind: CompletionKind) -> String {
        switch kind {
        case .done: return "completed"
        case .interrupted: return "interrupted"
        case .error: return "error"
        case .limitReached: return "max-tokens"
        case .blocked: return "blocked"
        case .unknown: return "unknown"
        }
    }

    private func settled(id: String = "41-11-1-0123456789abcdef", outcome: String = "completed",
                         turn: UInt64 = 1, ended: UInt64 = 5_000, observed: UInt64 = 5_100,
                         fields: [String: Any] = [:]) throws -> Snapshot {
        try makeSnapshot(id: id, state: "ready", observed: observed, turn: turn, outcome: outcome,
                         ended: ended, fields: fields)
    }

    private func makeSnapshot(id: String = "41-11-1-0123456789abcdef", version: Int = 2,
                              state: String = "ready", observed: UInt64 = 1_000, pid: Int32 = 41,
                              turn: UInt64? = nil, outcome: String? = nil, ended: UInt64? = nil,
                              fields: [String: Any] = [:]) throws -> Snapshot {
        var object: [String: Any] = [
            "version": version, "instance_id": id, "pid": pid,
            "process_start_sec": 11, "process_start_usec": 1,
            "revision": 1, "observed_uptime_ms": observed, "state": state,
        ]
        if let turn { object["turn"] = turn }
        if let outcome { object["turn_outcome"] = outcome }
        if let ended { object["turn_ended_uptime_ms"] = ended }
        object.merge(fields) { $1 }
        return try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: object))
    }
}
