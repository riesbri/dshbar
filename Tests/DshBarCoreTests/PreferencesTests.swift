import Foundation
import Testing
@testable import DshBarCore

@Suite
struct PreferencesTests {
    // MARK: - Preferences model and store

    @Test func testDefaultsPreservePresentationAndEnableHerdrFollow() {
        func requireSendable<T: Sendable>(_: T.Type) {}
        requireSendable(Preferences.self)

        let prefs = Preferences.default
        #expect(prefs == Preferences())
        #expect(prefs.version == Preferences.currentVersion)
        #expect(prefs.version == 1)
        #expect(prefs.menuLabelStyle == .stateAndTimer)
        #expect(prefs.showSpeed)
        #expect(prefs.showOutput)
        #expect(prefs.showContext)
        #expect(!prefs.hideProjectName)
        #expect(prefs.followHerdrTab)
        #expect(prefs.attentionWindowSeconds == 8)
        #expect(prefs.attentionWindowMs == 8_000)
        #expect(Preferences.attentionWindowPresets.contains(8))
        #expect(MenuLabelStyle.allCases.map(\.label)
                == ["State only", "State + timer", "State + project"])
        #expect(PreferencesStore.suiteName == "dev.dshline.dshbar")
    }

    @Test func testSuiteNameMatchesAppBundleIdentifierInInfoPlist() throws {
        let infoPlist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: infoPlist)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        let dictionary = try #require(plist as? [String: Any])
        #expect(dictionary["CFBundleIdentifier"] as? String == PreferencesStore.suiteName)
    }

    @Test func testRoundTripPersistsEveryField() throws {
        let prefs = Preferences(menuLabelStyle: .stateAndProject, showSpeed: false,
                                showOutput: false, showContext: false, hideProjectName: true,
                                attentionWindowSeconds: 30, followHerdrTab: false)
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(Preferences.self, from: data)
        #expect(decoded == prefs)
        #expect(decoded.menuLabelStyle == .stateAndProject)
        #expect(!decoded.showSpeed && !decoded.showOutput && !decoded.showContext)
        #expect(decoded.hideProjectName)
        #expect(!decoded.followHerdrTab)
        #expect(decoded.attentionWindowSeconds == 30)
    }

    @Test func testAttentionWindowIsClampedOnInitSetAndDecode() throws {
        #expect(Preferences(attentionWindowSeconds: Int.min).attentionWindowSeconds == 1)
        #expect(Preferences(attentionWindowSeconds: 0).attentionWindowSeconds == 1)
        #expect(Preferences(attentionWindowSeconds: 1).attentionWindowMs == 1_000)
        #expect(Preferences(attentionWindowSeconds: 60).attentionWindowMs == 60_000)
        #expect(Preferences(attentionWindowSeconds: 61).attentionWindowSeconds == 60)
        #expect(Preferences(attentionWindowSeconds: 999).attentionWindowSeconds == 60)
        #expect(Preferences(attentionWindowSeconds: Int.max).attentionWindowSeconds == 60)
        #expect(Preferences.clampAttentionWindow(-10) == 1)
        #expect(Preferences.clampAttentionWindow(10) == 10)
        #expect(Preferences.clampAttentionWindow(100) == 60)

        var prefs = Preferences()
        prefs.attentionWindowSeconds = 120
        #expect(prefs.attentionWindowSeconds == 60)
        #expect(prefs.attentionWindowMs == 60_000)
        prefs.attentionWindowSeconds = -5
        #expect(prefs.attentionWindowSeconds == 1)
        #expect(prefs.attentionWindowMs == 1_000)

        let tooHigh = try JSONDecoder().decode(Preferences.self, from: json([
            "version": 1, "attentionWindowSeconds": 999,
        ]))
        #expect(tooHigh.attentionWindowSeconds == 60)
        let tooLow = try JSONDecoder().decode(Preferences.self, from: json([
            "version": 1, "attentionWindowSeconds": -12,
        ]))
        #expect(tooLow.attentionWindowSeconds == 1)
    }

    @Test func testDecodeIsTolerantOfMissingFields() throws {
        let partial = try JSONDecoder().decode(Preferences.self, from: json([
            "version": 1, "showSpeed": false, "hideProjectName": true, "attentionWindowSeconds": 15,
        ]))
        #expect(partial.menuLabelStyle == .stateAndTimer)
        #expect(!partial.showSpeed)
        #expect(partial.showOutput)
        #expect(partial.showContext)
        #expect(partial.hideProjectName)
        #expect(partial.attentionWindowSeconds == 15)
        #expect(partial.followHerdrTab)
        let disabled = try JSONDecoder().decode(Preferences.self, from: json([
            "version": 1, "followHerdrTab": false,
        ]))
        #expect(!disabled.followHerdrTab)
    }

    @Test func testResolvedStoreHonorsEnvironmentSuiteOverride() throws {
        let suite = temporaryDefaultsSuite("dshbar-resolved-prefs")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { removeDefaultsSuite(defaults, suite) }
        let env = ["DSHBAR_PREFERENCES_SUITE": suite]
        let store = PreferencesStore.resolved(environment: env)
        store.save(Preferences(followHerdrTab: false))
        #expect(!PreferencesStore(defaults: defaults).load().followHerdrTab)
        #expect(!PreferencesStore.resolved(environment: env).load().followHerdrTab)
    }

    @Test func testStorePersistsAndReloadsData() throws {
        let suite = temporaryDefaultsSuite("dshbar-preferences-test")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { removeDefaultsSuite(defaults, suite) }
        let store = PreferencesStore(defaults: defaults, key: "preferences-test")
        #expect(store.load() == .default)

        let prefs = Preferences(menuLabelStyle: .stateOnly, showSpeed: false,
                                showOutput: true, showContext: false, hideProjectName: true,
                                attentionWindowSeconds: 4)
        store.save(prefs)
        #expect(defaults.data(forKey: "preferences-test") != nil)
        #expect(store.load() == prefs)
        #expect(PreferencesStore(defaults: defaults, key: "preferences-test").load() == prefs)
    }

    @Test func testObservationReportsWritesFromAnotherProcess() async throws {
        let suite = temporaryDefaultsSuite("dshbar-preferences-observe")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { removeDefaultsSuite(defaults, suite) }
        let store = PreferencesStore(defaults: defaults)
        store.save(.default)

        let (changes, continuation) = AsyncStream.makeStream(of: Void.self)
        let observation = store.observeChanges { continuation.yield() }
        defer { withExtendedLifetime(observation) {} }

        let imported = Preferences(menuLabelStyle: .stateOnly, hideProjectName: true)
        let hex = try JSONEncoder().encode(imported).map { String(format: "%02x", $0) }.joined()
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        writer.arguments = ["write", suite, PreferencesStore.defaultKey, "-data", hex]
        try writer.run()
        writer.waitUntilExit()
        #expect(writer.terminationStatus == 0)

        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            continuation.finish()
        }
        defer { timeout.cancel() }
        var observed: Preferences?
        for await _ in changes {
            observed = store.loadStored()
            if observed == imported { break }
        }
        #expect(observed == imported)
    }

    @Test func testLoadStoredDistinguishesUnusableDataFromDefaults() throws {
        let suite = temporaryDefaultsSuite("dshbar-preferences-stored")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { removeDefaultsSuite(defaults, suite) }
        let store = PreferencesStore(defaults: defaults)
        #expect(store.loadStored() == nil)
        defaults.set(Data("not json".utf8), forKey: PreferencesStore.defaultKey)
        #expect(store.loadStored() == nil)
        #expect(store.load() == .default)
        store.save(.default)
        #expect(store.loadStored() == .default)
    }

    @Test func testStoreFallsBackToDefaultsForAbsentCorruptAndUnsupportedData() throws {
        let suite = temporaryDefaultsSuite("dshbar-preferences-test")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { removeDefaultsSuite(defaults, suite) }
        let key = "preferences-test"
        let store = PreferencesStore(defaults: defaults, key: key)

        // Absent.
        #expect(store.load() == .default)

        // Corrupt bytes and wrong stored object type.
        defaults.set(Data("{not json".utf8), forKey: key)
        #expect(store.load() == .default)
        defaults.set("not data", forKey: key)
        #expect(store.load() == .default)

        // Unsupported future version, both encoded from the model and hand-written.
        defaults.set(try JSONEncoder().encode(Preferences(version: 99, showSpeed: false)), forKey: key)
        #expect(store.load() == .default)
        defaults.set(Data(#"{"version":2,"showSpeed":false}"#.utf8), forKey: key)
        #expect(store.load() == .default)

        // A missing version or a wrongly typed field is also rejected as corrupt.
        defaults.set(Data(#"{"showSpeed":false}"#.utf8), forKey: key)
        #expect(store.load() == .default)
        defaults.set(Data(#"{"version":1,"showSpeed":"yes"}"#.utf8), forKey: key)
        #expect(store.load() == .default)

        // A supported version with missing fields keeps the present values and defaults the rest.
        defaults.set(Data(#"{"version":1,"showOutput":false,"attentionWindowSeconds":999}"#.utf8),
                     forKey: key)
        let loaded = store.load()
        #expect(loaded.showOutput == false)
        #expect(loaded.showSpeed)
        #expect(loaded.menuLabelStyle == .stateAndTimer)
        #expect(loaded.attentionWindowSeconds == 60)
    }

    // MARK: - Menu labels

    @Test func testMenuLabelStylesPreserveTimerAndToolTrimming() throws {
        let generating = try makeSnapshot(state: "generating", observed: 10_000, fields: [
            "phase_elapsed_ms": 1_000, "project": "Demo Project",
        ])
        let tool = try makeSnapshot(state: "tool", observed: 10_000, fields: [
            "tool_label": "abcdefghijklmnopqrstuvwxyz", "phase_elapsed_ms": 1_000,
            "project": "Demo Project",
        ])
        let waiting = try makeSnapshot(state: "waiting", observed: 1_000, fields: [
            "phase_elapsed_ms": 0,
        ])
        let done = try settled(id: "done", outcome: "completed", ended: 5_000)
        let interrupted = try settled(id: "interrupted", outcome: "interrupted", ended: 5_000)

        // Default stateAndTimer is the exact existing behaviour.
        #expect(generating.menuLabel(now: 11_500) == "Generating 2s")
        #expect(tool.menuLabel(now: 11_500) == "abcdefghijklmnop… · 2s")
        #expect(waiting.menuLabel(now: 2_500) == "Waiting 1s")
        let defaultStyle = Preferences(menuLabelStyle: .stateAndTimer)
        #expect(generating.menuLabel(now: 11_500, preferences: defaultStyle) == "Generating 2s")

        // stateOnly keeps the state/tool label (trimmed) and drops the timer.
        let stateOnly = Preferences(menuLabelStyle: .stateOnly)
        #expect(generating.menuLabel(now: 11_500, preferences: stateOnly) == "Generating")
        #expect(tool.menuLabel(now: 11_500, preferences: stateOnly) == "abcdefghijklmnop…")
        #expect(waiting.menuLabel(now: 2_500, preferences: stateOnly) == "Waiting")

        // stateAndProject appends the compacted project and keeps tool trimming.
        let stateAndProject = Preferences(menuLabelStyle: .stateAndProject)
        #expect(generating.menuLabel(now: 11_500, preferences: stateAndProject)
                == "Generating · Demo Project")
        #expect(tool.menuLabel(now: 11_500, preferences: stateAndProject)
                == "abcdefghijklmnop… · Demo Project")
        #expect(waiting.menuLabel(now: 2_500, preferences: stateAndProject) == "Waiting")
        let longProject = try makeSnapshot(state: "generating", observed: 10_000, fields: [
            "project": "  A very long project name with\nwhitespace  ",
        ])
        #expect(longProject.menuLabel(now: 11_000, preferences: stateAndProject)
                == "Generating · A very long project name…")
        let projectOnly = try makeSnapshot(state: "tool", fields: ["project": "  Project  "])
        #expect(projectOnly.menuLabel(now: 1_000, preferences: stateAndProject) == "Tool · Project")

        // Approval/question use their compact state label.
        let approval = try makeSnapshot(state: "approval", fields: ["project": "Demo Project"])
        #expect(approval.menuLabel(now: 1_000, preferences: stateAndProject) == "Approval · Demo Project")

        // Completion labels remain the completion outcome in every style.
        for style in MenuLabelStyle.allCases {
            let prefs = Preferences(menuLabelStyle: style, hideProjectName: false)
            #expect(done.menuLabel(now: 10_000, preferences: prefs) == "Done")
            #expect(interrupted.menuLabel(now: 10_000, preferences: prefs) == "Interrupted")
        }

        // Hidden project names never leak through the stateAndProject menu label.
        let hidden = Preferences(menuLabelStyle: .stateAndProject, hideProjectName: true)
        #expect(generating.menuLabel(now: 11_500, preferences: hidden) == "Generating")
        #expect(tool.menuLabel(now: 11_500, preferences: hidden) == "abcdefghijklmnop…")
    }

    // MARK: - Hide project

    @Test func testHideProjectOmitsProjectFromIdentityAndAccessibility() throws {
        let done = try settled(ended: 5_000, fields: [
            "project": "Secret Project", "model": "Demo Model", "reasoning_effort": "high",
            "turn_elapsed_ms": 4_000, "output_tokens": 128, "tokens_per_second": 42.5,
            "throughput_kind": "completed_call", "context_percent": 23.5,
        ])
        let visible = done.presentation(now: 10_000)
        #expect(visible.project == "Secret Project")
        #expect(visible.profileTitle == "Secret Project")
        #expect(visible.profileDetail == "Demo Model · high")
        #expect(visible.accessibilityProfile == "Project Secret Project, model Demo Model, effort high")

        let hiddenPrefs = Preferences(hideProjectName: true)
        let hidden = done.presentation(now: 10_000, preferences: hiddenPrefs)
        #expect(hidden.project == nil)
        #expect(hidden.profileTitle == "Demo Model")
        #expect(hidden.profileDetail == "high")
        #expect(hidden.accessibilityProfile == "model Demo Model, effort high")
        let summary = hidden.menuAccessibilitySummary(phaseElapsedMs: nil)
        #expect(!summary.contains("Secret Project"))
        #expect(!summary.contains("Project"))
        #expect(hidden.popoverLabel == "Done")

        // A project-only session hides completely rather than leaking on another line.
        let projectOnly = try settled(ended: 5_000, fields: ["project": "Secret Project"])
        let hiddenProjectOnly = projectOnly.presentation(now: 10_000, preferences: hiddenPrefs)
        #expect(hiddenProjectOnly.project == nil)
        #expect(hiddenProjectOnly.profileTitle == nil)
        #expect(hiddenProjectOnly.profileDetail == nil)
        #expect(hiddenProjectOnly.accessibilityProfile == nil)
        #expect(projectOnly.presentation(now: 10_000).profileTitle == "Secret Project")
    }

    @Test func testHideProjectFallsBackToModelOrSessionInPickerLabels() throws {
        let first = try makeSnapshot(id: "41-11-1-0123456789abcdef", state: "ready", observed: 5_100,
                                     pid: 41, turn: 1, outcome: "completed", ended: 200,
                                     fields: ["project": "Secret Project", "model": "Model One"])
        let second = try makeSnapshot(id: "42-11-1-fedcba9876543210", state: "ready", observed: 5_100,
                                      pid: 42, turn: 1, outcome: "completed", ended: 300,
                                      fields: ["project": "Secret Project", "model": "Model Two"])
        let hiddenPrefs = Preferences(hideProjectName: true)
        let hiddenLabels = Snapshot.sessionPickerLabels(for: [first, second], preferences: hiddenPrefs)
        #expect(hiddenLabels[first.id] == "Model One")
        #expect(hiddenLabels[second.id] == "Model Two")
        #expect(!hiddenLabels.values.contains { $0.contains("Secret") })

        // Default labels still use the project.
        let visibleLabels = Snapshot.sessionPickerLabels(for: [first, second])
        #expect(visibleLabels[first.id] == "Secret Project · 41")
        #expect(visibleLabels[second.id] == "Secret Project · 42")

        // No model falls back to Session and disambiguates without leaking the project.
        let noModelOne = try makeSnapshot(id: "41-11-1-0123456789abcdef", state: "ready",
                                          observed: 5_100, pid: 41, turn: 1, outcome: "completed",
                                          ended: 200, fields: ["project": "Secret Project"])
        let noModelTwo = try makeSnapshot(id: "42-11-1-fedcba9876543210", state: "ready",
                                          observed: 5_100, pid: 42, turn: 1, outcome: "completed",
                                          ended: 300, fields: ["project": "Secret Project"])
        let fallback = Snapshot.sessionPickerLabels(for: [noModelOne, noModelTwo],
                                                    preferences: hiddenPrefs)
        #expect(fallback[noModelOne.id] == "Session · 41")
        #expect(fallback[noModelTwo.id] == "Session · 42")
        #expect(!fallback.values.contains { $0.contains("Secret") })
        #expect(Snapshot.sessionPickerLabels(for: [noModelOne], preferences: hiddenPrefs)[noModelOne.id]
                == "Session")
    }

    // MARK: - Metrics visibility

    @Test func testMetricsVisibilityExcludesHiddenMetricsAndKeepsElapsed() throws {
        let done = try settled(ended: 5_000, fields: [
            "project": "Demo Project", "model": "Demo Model", "reasoning_effort": "high",
            "turn_elapsed_ms": 4_000, "output_tokens": 128, "tokens_per_second": 42.5,
            "throughput_kind": "completed_call", "context_percent": 23.5,
        ])

        var hideSpeed = Preferences()
        hideSpeed.showSpeed = false
        let noSpeed = done.presentation(now: 10_000, preferences: hideSpeed)
        #expect(noSpeed.metrics.map(\.kind) == [.output, .elapsed, .context])
        #expect(noSpeed.metrics.map(\.text) == ["128 tokens", "4s", "23.5%"])
        #expect(noSpeed.metric(.speed) == nil)
        #expect(noSpeed.metric(.output)?.text == "128 tokens")
        #expect(!noSpeed.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Speed"))

        var hideOutput = Preferences()
        hideOutput.showOutput = false
        let noOutput = done.presentation(now: 10_000, preferences: hideOutput)
        #expect(noOutput.metrics.map(\.kind) == [.speed, .elapsed, .context])
        #expect(noOutput.metrics.map(\.text) == ["42.5 tok/s", "4s", "23.5%"])
        #expect(noOutput.metric(.output) == nil)
        #expect(!noOutput.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Output"))

        var hideContext = Preferences()
        hideContext.showContext = false
        let noContext = done.presentation(now: 10_000, preferences: hideContext)
        #expect(noContext.metrics.map(\.kind) == [.speed, .output, .elapsed])
        #expect(noContext.metric(.context) == nil)
        #expect(noContext.contextLevel == nil)
        #expect(!noContext.menuAccessibilitySummary(phaseElapsedMs: nil).contains("Context"))

        let hideAll = Preferences(showSpeed: false, showOutput: false, showContext: false)
        let elapsedOnly = done.presentation(now: 10_000, preferences: hideAll)
        #expect(elapsedOnly.metrics.map(\.kind) == [.elapsed])
        #expect(elapsedOnly.metrics.map(\.text) == ["4s"])

        // Ready state has only context; hiding it leaves no metrics.
        let ready = try makeSnapshot(fields: ["context_percent": 42])
        #expect(ready.presentation(now: 10_000).metrics.map(\.kind) == [.context])
        #expect(ready.presentation(now: 10_000, preferences: hideContext).metrics.isEmpty)
        #expect(ready.presentation(now: 10_000, preferences: hideContext).contextLevel == nil)

        // Terminal failures still omit speed/output and drop context when hidden.
        let failed = try settled(outcome: "error", ended: 5_000, fields: [
            "turn_elapsed_ms": 2_000, "output_tokens": 128, "tokens_per_second": 42.5,
            "throughput_kind": "completed_call", "context_percent": 50,
        ])
        #expect(failed.presentation(now: 10_000, preferences: hideContext).metrics.map(\.kind) == [.elapsed])
    }

    @Test func testVisibleMissingMetricsStillRenderAsDash() throws {
        let done = try settled(ended: 5_000)
        let presentation = done.presentation(now: 10_000)
        #expect(presentation.metrics.map(\.kind) == [.speed, .output, .elapsed, .context])
        #expect(presentation.metrics.map(\.text) == ["—", "—", "—", "—"])
        #expect(presentation.metric(.speed)?.text == "—")
        #expect(presentation.contextLevel == nil)

        var hideOutput = Preferences()
        hideOutput.showOutput = false
        let partial = done.presentation(now: 10_000, preferences: hideOutput)
        #expect(partial.metrics.map(\.kind) == [.speed, .elapsed, .context])
        #expect(partial.metrics.map(\.text) == ["—", "—", "—"])
        #expect(partial.metric(.output) == nil)
    }

    // MARK: - Context levels

    @Test func testContextLevelThresholdsAndMissingContext() throws {
        #expect(ContextLevel.level(for: nil) == nil)
        #expect(ContextLevel.level(for: -1) == nil)
        #expect(ContextLevel.level(for: .nan) == nil)
        #expect(ContextLevel.level(for: .infinity) == nil)
        #expect(ContextLevel.level(for: 0) == .normal)
        #expect(ContextLevel.level(for: 79.9) == .normal)
        #expect(ContextLevel.level(for: 80) == .warning)
        #expect(ContextLevel.level(for: 94.9) == .warning)
        #expect(ContextLevel.level(for: 95) == .critical)
        #expect(ContextLevel.level(for: 100) == .critical)
        #expect(ContextLevel.level(for: 1e300) == .critical)
        #expect(ContextLevel.warningThreshold == 80)
        #expect(ContextLevel.criticalThreshold == 95)
        #expect(ContextLevel.allCases.map(\.label) == ["Normal", "Warning", "Critical"])

        for (value, expected) in [(79.9, ContextLevel.normal), (80.0, .warning), (95.0, .critical)] {
            let snapshot = try makeSnapshot(fields: ["context_percent": value])
            #expect(snapshot.contextLevel == expected, "\(value)")
            let presentation = snapshot.presentation(now: 10_000)
            #expect(presentation.contextLevel == expected, "\(value)")
            #expect(presentation.metric(.context)?.isAvailable == true, "\(value)")
        }

        let missing = try makeSnapshot()
        #expect(missing.contextLevel == nil)
        #expect(missing.presentation(now: 10_000).contextLevel == nil)
        let invalid = try makeSnapshot(fields: ["context_percent": -5])
        #expect(invalid.context == nil)
        #expect(invalid.contextLevel == nil)
        #expect(invalid.presentation(now: 10_000).metric(.context)?.text == "—")

        // Hiding context removes its presentation level along with its metric.
        let warning = try makeSnapshot(fields: ["context_percent": 80])
        var hideContext = Preferences()
        hideContext.showContext = false
        #expect(warning.presentation(now: 10_000, preferences: hideContext).contextLevel == nil)
    }

    // MARK: - Attention window selection

    @Test func testSelectionUsesNonDefaultAttentionWindow() throws {
        let active = try makeSnapshot(id: "active", state: "generating", observed: 100)
        let done = try settled(id: "done", ended: 200, observed: 200)
        var selection = SessionSelection(attentionWindowMs: 3_000)
        #expect(selection.attentionWindowMs == 3_000)
        #expect(selection.update([active], now: 100)?.id == "active")
        #expect(selection.update([active, done], now: 300)?.id == "done")
        #expect(selection.attentionOverridesActiveWork)
        #expect(selection.attentionDeadline == 3_300)
        #expect(selection.update([active, done], now: 3_299)?.id == "done")
        #expect(selection.attentionDeadline == 3_300)
        #expect(selection.expireAttention(now: 3_300)?.id == "active")
        #expect(selection.attentionDeadline == nil)
        #expect(!selection.attentionOverridesActiveWork)
    }

    @Test func testSelectionAttentionWindowUpdatesLiveFromPreferences() throws {
        let active = try makeSnapshot(id: "active", state: "generating", observed: 100)
        let done = try settled(id: "done", ended: 200, observed: 200)

        // Preferences drive the initial attention window.
        let initial = Preferences(attentionWindowSeconds: 15)
        var selection = SessionSelection(attentionWindowMs: initial.attentionWindowMs)
        #expect(selection.update([active], now: 100)?.id == "active")
        #expect(selection.update([active, done], now: 300)?.id == "done")
        #expect(selection.attentionDeadline == 15_300)

        // Changing the preference updates the already-running selection state.
        var updated = Preferences()
        updated.attentionWindowSeconds = 2
        selection.setAttentionWindowMs(updated.attentionWindowMs)
        #expect(selection.attentionWindowMs == 2_000)
        #expect(selection.update([active, done], now: 400)?.id == "done")
        #expect(selection.attentionDeadline == 2_300)
        #expect(selection.update([active, done], now: 2_300)?.id == "active")
        #expect(selection.attentionDeadline == nil)
    }

    @Test func testDefaultSelectionStillUsesEightSecondWindow() throws {
        #expect(SessionSelection.attentionWindowMs == 8_000)
        #expect(Preferences.default.attentionWindowMs == SessionSelection.attentionWindowMs)
        let active = try makeSnapshot(id: "active", state: "generating", observed: 100)
        let done = try settled(id: "done", ended: 200, observed: 200)
        var selection = SessionSelection()
        _ = selection.update([active], now: 100)
        #expect(selection.update([active, done], now: 300)?.id == "done")
        #expect(selection.attentionDeadline == 8_300)
    }

    // MARK: - Helpers

    private func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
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
