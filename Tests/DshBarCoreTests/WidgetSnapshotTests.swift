import Foundation
import Testing
@testable import DshBarCore

@Suite
struct WidgetSnapshotTests {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dshbar-widget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    @Test func testProjectActivePhaseTurnAndContext() {
        let now: UInt64 = 10_000
        let snapshot = Snapshot.demo(.generating, now: now)
        let projection = WidgetSnapshotProjector.project(snapshot: snapshot, now: now, publishedAt: epoch)
        let session = projection.session
        #expect(session?.status == .generating)
        #expect(session?.label == "Generating")
        #expect(session?.project == "Demo Project")
        #expect(session?.toolLabel == nil)
        #expect(session?.contextPercent == 23)
        #expect(session?.contextText == "23%")
        // phase elapsed base is 1500 ms; turn elapsed base is 4000 ms at observedUptimeMs == now.
        #expect(session?.phaseStartedAt == epoch.addingTimeInterval(-1.5))
        #expect(session?.turnStartedAt == epoch.addingTimeInterval(-4.0))
        #expect(session?.turnEndedAt == nil)
        #expect(projection.publishedAt == epoch)
        #expect(projection.version == WidgetSnapshot.currentVersion)
    }

    @Test func testCompletionUsesOutcomeAndFrozenEndedAnchor() {
        let now: UInt64 = 10_000
        let snapshot = Snapshot.demo(.ready, now: now, completion: .error)
        let projection = WidgetSnapshotProjector.project(snapshot: snapshot, now: now, publishedAt: epoch)
        let session = projection.session
        #expect(session?.status == .error)
        #expect(session?.label == "Error")
        #expect(session?.turnEndedAt == epoch.addingTimeInterval(-1.0))
        #expect(session?.turnStartedAt == nil)
        #expect(session?.phaseStartedAt == nil)
        #expect(WidgetStatus(presentation: snapshot.presentation(now: now)).isCompletion)
    }

    @Test func testAllStatusMappingsAndSymbolsAreExplicit() {
        for state in RunState.allCases {
            let snapshot = Snapshot.demo(state, now: 2_000)
            let status = WidgetStatus(presentation: snapshot.presentation(now: 2_000))
            #expect(!status.systemSymbolName.isEmpty)
        }
        for kind in CompletionKind.allCases {
            let snapshot = Snapshot.demo(.ready, now: 2_000, completion: kind)
            let status = WidgetStatus(presentation: snapshot.presentation(now: 2_000))
            #expect(status.isCompletion)
            #expect(!status.systemSymbolName.isEmpty)
        }
    }

    @Test func testToolLabelAndPreferencesRedaction() {
        let snapshot = Snapshot.demo(.tool, now: 2_000)
        var prefs = Preferences.default
        prefs.hideProjectName = true
        prefs.showContext = false
        let projection = WidgetSnapshotProjector.project(snapshot: snapshot, now: 2_000,
                                                         publishedAt: epoch, preferences: prefs)
        #expect(projection.session?.status == .tool)
        #expect(projection.session?.label == "Tool")
        #expect(projection.session?.toolLabel == "Example tool")
        #expect(projection.session?.project == nil)
        #expect(projection.session?.contextPercent == nil)
        #expect(projection.session?.contextText == nil)
    }

    /// Real clocks never line up exactly, so an unchanged phase must still compare equal.
    @Test func testAnchorJitterIsNotAContentChange() {
        let snapshot = Snapshot.demo(.generating, now: 10_000)
        let base = Date(timeIntervalSince1970: 1_000)
        func project(_ now: UInt64, _ wall: TimeInterval, _ value: Snapshot) -> WidgetSnapshot {
            WidgetSnapshotProjector.project(snapshot: value, now: now, publishedAt: base.addingTimeInterval(wall))
        }
        let first = project(10_000, 0, snapshot)
        let later = project(15_000, 5.0009, snapshot)
        #expect(first.session != later.session)
        #expect(first.hasEquivalentSession(to: later))
        #expect(!first.hasEquivalentSession(to: project(10_000, 3, snapshot)))
        #expect(!first.hasEquivalentSession(to: project(10_000, 0, Snapshot.demo(.tool, now: 10_000))))
        #expect(!first.hasEquivalentSession(to: WidgetSnapshot(publishedAt: base, session: nil)))
    }

    @Test func testNoSessionProjection() {
        let projection = WidgetSnapshotProjector.project(snapshot: nil, now: 1, publishedAt: epoch)
        #expect(projection.session == nil)
        #expect(projection.publishedAt == epoch)
    }

    @Test func testStorePublishesSkipsUnchangedAndWritesBeforeReload() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WidgetSnapshotStore(directory: directory)
        let first = WidgetSnapshotProjector.project(snapshot: Snapshot.demo(.approval, now: 2_000),
                                                    now: 2_000, publishedAt: epoch)
        var reloadCount = 0
        var fileExistedWhenReloaded = false
        let changed = try store.publish(first) {
            reloadCount += 1
            fileExistedWhenReloaded = store.load() == first
        }
        #expect(changed)
        #expect(reloadCount == 1)
        #expect(fileExistedWhenReloaded)
        #expect(store.load() == first)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        // Same projection (even a fresh instance) is skipped and does not reload.
        let again = WidgetSnapshotProjector.project(snapshot: Snapshot.demo(.approval, now: 2_000),
                                                    now: 2_000, publishedAt: epoch)
        #expect(try store.publish(again) { reloadCount += 1 } == false)
        #expect(reloadCount == 1)
        #expect(try store.publish(again) == false)

        // A selection/state change writes and reloads.
        let second = WidgetSnapshotProjector.project(snapshot: nil, now: 2_000, publishedAt: epoch.addingTimeInterval(1))
        #expect(try store.publish(second) { reloadCount += 1 } == true)
        #expect(reloadCount == 2)
        #expect(store.load() == second)
        #expect(store.load()?.session == nil)
    }

    @Test func testStoreFailsClosedOnCorruptOversizeSymlinkAndFutureVersion() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WidgetSnapshotStore(directory: directory)
        #expect(store.load() == nil)

        try Data("not json".utf8).write(to: store.fileURL)
        #expect(store.load() == nil)

        // Future schema version is ignored.
        let future = #"{"version":99,"publishedAt":0,"session":null}"#
        try Data(future.utf8).write(to: store.fileURL)
        #expect(store.load() == nil)

        // Oversize data is ignored on load.
        try Data(repeating: 65, count: WidgetSnapshotStore.maximumBytes + 1).write(to: store.fileURL)
        #expect(store.load() == nil)

        // Oversize projection is refused before writing.
        let huge = WidgetSnapshot(publishedAt: epoch, session: WidgetSession(
            status: .ready, label: String(repeating: "x", count: WidgetSnapshotStore.maximumBytes)))
        do {
            _ = try store.publish(huge)
            Issue.record("oversize projection was written")
        } catch let error as WidgetSnapshotStoreError {
            guard case .oversized(let count) = error else {
                Issue.record("unexpected store error: \(error)")
                return
            }
            #expect(count > WidgetSnapshotStore.maximumBytes)
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        // A symlink at the snapshot path is not a regular file and fails closed.
        let target = directory.appendingPathComponent("target.json")
        let valid = WidgetSnapshot(publishedAt: epoch, session: nil)
        try store.encode(valid).write(to: target)
        try FileManager.default.removeItem(at: store.fileURL)
        try FileManager.default.createSymbolicLink(at: store.fileURL, withDestinationURL: target)
        #expect(store.load() == nil)
    }

    @Test func testEncodedProjectionContainsNoHostIdentityOrPaths() throws {
        let snapshot = Snapshot.demo(.generating, now: 2_000)
        let projection = WidgetSnapshotProjector.project(snapshot: snapshot, now: 2_000, publishedAt: epoch)
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = try WidgetSnapshotStore(directory: directory).encode(projection)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains(snapshot.id))
        #expect(!text.contains("\"pid\""))
        #expect(!text.contains("instance_id"))
        #expect(!text.contains("/Users/"))
        #expect(text.contains("\"label\":\"Generating\""))
        #expect(text.contains("\"contextPercent\":23"))
    }

    @Test func testContextTextFormattingRejectsInvalidValues() {
        let valid = WidgetSession(status: .ready, label: "Ready", contextPercent: 12.34)
        #expect(valid.contextText == "12.3%")
        let whole = WidgetSession(status: .ready, label: "Ready", contextPercent: 50)
        #expect(whole.contextText == "50%")
        #expect(WidgetSession(status: .ready, label: "Ready", contextPercent: nil).contextText == nil)
        #expect(WidgetSession(status: .ready, label: "Ready", contextPercent: -1).contextText == nil)
        #expect(WidgetSession(status: .ready, label: "Ready", contextPercent: .infinity).contextText == nil)
    }
}
