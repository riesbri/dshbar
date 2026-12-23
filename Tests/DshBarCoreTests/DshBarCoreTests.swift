import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct DshBarCoreTests {
    private let directory: URL
    private let scratch: TemporaryDirectory
    private let manager = FileManager.default

    init() throws {
        directory = manager.temporaryDirectory.appendingPathComponent("dshbar-test-\(UUID().uuidString)")
        scratch = TemporaryDirectory(directory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
    }

    @Test func testRealProcessBirthIdentityAndOldIdleSnapshot() throws {
        defer { try? manager.removeItem(at: directory) }
        let identity = try #require(ProcessIdentity.live(pid: getpid()))
        #expect(ProcessIdentity(instanceID: identity.instanceID) == identity)
        try write(makeSnapshot(identity, state: .ready, observed: 1))
        #expect(StatusDirectory(path: directory.path).snapshots().map(\.id) == [identity.instanceID])
        try write(makeSnapshot(ProcessIdentity(pid: identity.pid, seconds: identity.seconds + 1,
                                               microseconds: identity.microseconds), state: .ready))
        #expect(StatusDirectory(path: directory.path).snapshots().map(\.id) == [identity.instanceID])
        #expect(Snapshot.monotonicMilliseconds() > 0)
    }

    @Test func testRejectsWrongVersionDeadInvalidNameAndMismatchedFields() throws {
        defer { try? manager.removeItem(at: directory) }
        let identity = ProcessIdentity(pid: 41, seconds: 11, microseconds: 1)
        let reader = StatusDirectory(path: directory.path, liveIdentity: { $0 == identity.pid ? identity : nil })
        try write(makeSnapshot(identity, version: 2))
        #expect(reader.snapshots().isEmpty)
        try write(makeSnapshot(identity, instanceID: "42-11-1"), as: "\(identity.instanceID).json")
        #expect(reader.snapshots().isEmpty)
        try write(snapshotJSON(identity, stateName: "unknown"), as: "\(identity.instanceID).json")
        #expect(reader.snapshots().isEmpty)
        try write(makeSnapshot(identity), as: "0\(identity.instanceID).json")
        try write(makeSnapshot(identity), as: "\(identity.instanceID).json.tmp")
        try write(makeSnapshot(ProcessIdentity(pid: 42, seconds: 11, microseconds: 1)))
        try write(makeSnapshot(identity, instanceID: identity.instanceID, processSeconds: 12))
        #expect(reader.snapshots().isEmpty)
        try write(makeSnapshot(identity))
        #expect(reader.snapshots().count == 1)
        for name in ["1-11-1000000", "+1-11-0", "1-01-0", "1-1-00", "0-1-0", "1-0-0", "1-1--1"] {
            #expect(ProcessIdentity(instanceID: name) == nil)
        }
    }

    @Test func testPermissionsAndSizeLimit() throws {
        defer { try? manager.removeItem(at: directory) }
        let identity = ProcessIdentity(pid: 41, seconds: 11, microseconds: 1)
        let reader = StatusDirectory(path: directory.path, liveIdentity: { _ in identity })
        let snapshot = try makeSnapshot(identity)
        let target = try write(snapshot, permissions: 0o644)
        #expect(reader.snapshots().isEmpty)
        #expect(chmod(target.path, 0o600) == 0)
        #expect(reader.snapshots().count == 1)
        #expect(chmod(directory.path, 0o755) == 0)
        #expect(reader.snapshots().isEmpty)
        #expect(chmod(directory.path, 0o700) == 0)
        let incorrectUID: uid_t = getuid() ^ 1
        #expect(StatusDirectory(path: directory.path, uid: incorrectUID).snapshots().isEmpty)
        let encoded = try JSONEncoder().encode(snapshot)
        for size in [4_096, 4_097] {
            var bytes = encoded
            bytes.append(contentsOf: repeatElement(UInt8(32), count: size - encoded.count))
            try bytes.write(to: target)
            #expect(reader.snapshots().count == (size == 4_096 ? 1 : 0))
        }
    }

    @Test func testDoesNotFollowSnapshotOrDirectorySymlinksAndSkipsFIFO() throws {
        defer { try? manager.removeItem(at: directory) }
        let identity = ProcessIdentity(pid: 41, seconds: 11, microseconds: 1)
        let snapshot = try makeSnapshot(identity)
        let reader = StatusDirectory(path: directory.path, liveIdentity: { _ in identity })
        let destination = try write(snapshot, as: "unlisted")
        let target = directory.appendingPathComponent("\(identity.instanceID).json")
        try manager.createSymbolicLink(at: target, withDestinationURL: destination)
        #expect(reader.snapshots().isEmpty)
        try manager.removeItem(at: target)
        #expect(mkfifo(target.path, 0o600) == 0)
        #expect(reader.snapshots().isEmpty)
        try manager.removeItem(at: target)
        try write(snapshot)
        let symlink = directory.appendingPathComponent("link")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: directory)
        #expect(StatusDirectory(path: symlink.path, liveIdentity: { _ in identity }).snapshots().isEmpty)
        #expect(reader.snapshots().count == 1)
    }

    @Test func testObservesAtomicReplacementWithoutWaitingForFallback() throws {
        defer { try? manager.removeItem(at: directory) }
        let identity = try #require(ProcessIdentity.live(pid: getpid()))
        let initial = DispatchSemaphore(value: 0)
        let replaced = DispatchSemaphore(value: 0)
        let monitor = DirectoryMonitor(directory: StatusDirectory(path: directory.path)) { snapshots in
            if snapshots.isEmpty { initial.signal() }
            if snapshots.first?.state == .thinking { replaced.signal() }
        }
        #expect(initial.wait(timeout: .now() + 2) == .success)
        let temporary = try write(makeSnapshot(identity, state: .thinking), as: "replacement.tmp")
        let target = directory.appendingPathComponent("\(identity.instanceID).json")
        #expect(rename(temporary.path, target.path) == 0)
        withExtendedLifetime(monitor) { #expect(replaced.wait(timeout: .now() + 2) == .success) }
    }

    @Test func testStandardSourcesUseExplicitDirectoryFormats() throws {
        let defaultSources = StatusSources.standard()
        #expect(defaultSources.map(\.identifier) == ["v1", "v2"])
        #expect(defaultSources.map(\.location) == [StatusDirectory.defaultPath, StatusDirectory.v2Path])

        let custom = StatusDirectory(path: directory.path, format: .v2, liveIdentity: { _ in nil })
        let sources = StatusSources.standard(directories: [custom])
        #expect(sources.map(\.identifier) == ["v2"])
        #expect(sources.map(\.location) == [directory.path])
        #expect(sources.first?.snapshots().isEmpty == true)
    }

    @Test func testDemoSourceStateIsSingleSourceOfTruth() {
        let demo = DemoSource(initial: .run(.thinking), now: 10)
        #expect(demo.state == .run(.thinking))
        #expect(demo.snapshots().map(\.state) == [.thinking])
        #expect(demo.snapshots().first?.observedUptimeMs == 10)

        demo.update(.run(.generating), now: 20)
        #expect(demo.state == .run(.generating))
        #expect(demo.snapshots().map(\.state) == [.generating])
        #expect(demo.snapshots().first?.observedUptimeMs == 20)

        demo.update(.completion(.done), now: 30)
        #expect(demo.state == .completion(.done))
        #expect(demo.snapshots().first?.completion?.kind == .done)

        demo.update(.none, now: 40)
        #expect(demo.state == .none)
        #expect(demo.snapshots().isEmpty)
    }

    @Test func testReaderDiagnosticsCountRejectionReasonsPerScan() throws {
        defer { try? manager.removeItem(at: directory) }
        let identity = ProcessIdentity(pid: 41, seconds: 11, microseconds: 1)
        var live: [Int32: ProcessIdentity] = [41: identity]
        let reader = StatusDirectory(path: directory.path, liveIdentity: { live[$0] })

        try write(makeSnapshot(identity))
        var scan = reader.scan()
        #expect(scan.diagnostics.accepted == 1)
        #expect(scan.diagnostics.scanned == 1)
        #expect(scan.diagnostics.rejected.isEmpty)
        #expect(scan.diagnostics.directoryAvailable)
        #expect(scan.diagnostics.scannedAtMs != nil)

        // Dead process.
        let dead = ProcessIdentity(pid: 42, seconds: 11, microseconds: 1)
        try write(makeSnapshot(dead))
        #expect(reader.scan().diagnostics.rejected == [.deadProcess: 1])

        // Identity mismatch: PID is live, but with a different birth time (PID reuse).
        let reused = ProcessIdentity(pid: 43, seconds: 11, microseconds: 1)
        try write(makeSnapshot(reused))
        live[43] = ProcessIdentity(pid: 43, seconds: 99, microseconds: 1)
        #expect(reader.scan().diagnostics.rejected[.identityMismatch] == 1)

        // Wrong version (decodes, but not valid for a v1 directory).
        try write(makeSnapshot(identity, version: 2), as: "\(identity.instanceID).json")
        #expect(reader.scan().diagnostics.rejected[.wrongVersion] == 1)

        // Oversize file.
        let oversize = ProcessIdentity(pid: 44, seconds: 11, microseconds: 1)
        live[44] = oversize
        try write(makeSnapshot(oversize))
        let oversizeTarget = directory.appendingPathComponent("\(oversize.instanceID).json")
        try Data(repeating: 32, count: 4_097).write(to: oversizeTarget)
        try chmod(oversizeTarget.path, 0o600)
        #expect(reader.scan().diagnostics.rejected[.oversize] == 1)

        // Bad permissions.
        let badMode = ProcessIdentity(pid: 45, seconds: 11, microseconds: 1)
        live[45] = badMode
        try write(makeSnapshot(badMode), permissions: 0o644)
        #expect(reader.scan().diagnostics.rejected[.permissionsACL] == 1)

        // Decode failure and name mismatch (invalid filename, and instance_id != filename).
        let badDecode = ProcessIdentity(pid: 46, seconds: 11, microseconds: 1)
        live[46] = badDecode
        let badDecodeTarget = directory.appendingPathComponent("\(badDecode.instanceID).json")
        try Data("{not json".utf8).write(to: badDecodeTarget)
        try chmod(badDecodeTarget.path, 0o600)
        let mismatched = ProcessIdentity(pid: 47, seconds: 11, microseconds: 1)
        live[47] = mismatched
        try write(makeSnapshot(mismatched, instanceID: "99-11-1"), as: "\(mismatched.instanceID).json")
        try write(makeSnapshot(identity), as: "not-a-name.json")
        scan = reader.scan()
        #expect(scan.diagnostics.rejected[.decodeFailure] == 1)
        #expect(scan.diagnostics.rejected[.nameMismatch] == 2)

        // Second identical scan replaces rather than accumulates counters.
        let second = reader.scan()
        #expect(second.diagnostics.rejected == scan.diagnostics.rejected)
        #expect(second.diagnostics.scanned == scan.diagnostics.scanned)
        #expect(second.diagnostics.accepted == scan.diagnostics.accepted)

        // Missing/unverified directory is diagnosable instead of looking empty.
        let missing = StatusDirectory(path: directory.appendingPathComponent("missing").path)
        let missingScan = missing.scan()
        #expect(!missingScan.diagnostics.directoryAvailable)
        #expect(missingScan.diagnostics.scanned == 0)
    }

    @Test func testRejectionBucketPrecedenceOversizeBeforePermissions() throws {
        defer { try? manager.removeItem(at: directory) }
        let identity = ProcessIdentity(pid: 51, seconds: 11, microseconds: 1)
        let reader = StatusDirectory(path: directory.path, liveIdentity: { $0 == identity.pid ? identity : nil })
        let target = directory.appendingPathComponent("\(identity.instanceID).json")
        try Data(repeating: 32, count: 4_097).write(to: target)
        #expect(chmod(target.path, 0o644) == 0)
        let scan = reader.scan()
        #expect(scan.snapshots.isEmpty)
        #expect(scan.diagnostics.scanned == 1)
        #expect(scan.diagnostics.rejected == [.oversize: 1])
        #expect(scan.diagnostics.rejected[.permissionsACL] == nil)

        // A normal-size record with the same mode still reports permissions, not oversize.
        try Data("{}".utf8).write(to: target)
        #expect(chmod(target.path, 0o644) == 0)
        let permissionScan = reader.scan()
        #expect(permissionScan.snapshots.isEmpty)
        #expect(permissionScan.diagnostics.rejected == [.permissionsACL: 1])
    }

    @Test func testMonitorConsumesFakeAndDemoStatusSources() throws {
        final class FakeSource: WatchableStatusSource {
            let identifier = "fake"
            let location: String? = nil
            var current: [Snapshot]
            var onChange: (() -> Void)?
            private(set) var watchCount = 0
            init(initial: [Snapshot]) { current = initial }
            func scan() -> StatusScan {
                StatusScan(snapshots: current, diagnostics: SourceDiagnostics(
                    scanned: current.count, accepted: current.count, scannedAtMs: 1))
            }
            func watch(queue: DispatchQueue, onChange: @escaping () -> Void) {
                self.onChange = onChange
                watchCount += 1
            }
            func unwatch() { onChange = nil }
            func update(_ snapshots: [Snapshot]) {
                current = snapshots
                onChange?()
            }
        }
        let initial = DispatchSemaphore(value: 0)
        let update = DispatchSemaphore(value: 0)
        let source = FakeSource(initial: [Snapshot.demo(.ready, now: 10)])
        let monitor = DirectoryMonitor(sources: [source]) { snapshots in
            if snapshots.first?.state == .thinking { update.signal() } else if snapshots.first?.state == .ready {
                initial.signal()
            }
        }
        #expect(initial.wait(timeout: .now() + 2) == .success)
        source.update([Snapshot.demo(.thinking, now: 20)])
        withExtendedLifetime(monitor) {
            #expect(update.wait(timeout: .now() + 2) == .success)
            #expect(source.watchCount >= 1)
            #expect(source.scan().diagnostics.accepted == 1)
        }

        let demoInitial = DispatchSemaphore(value: 0)
        let demoUpdate = DispatchSemaphore(value: 0)
        let demo = DemoSource(initial: .run(.ready), now: 10)
        let demoMonitor = DirectoryMonitor(sources: [demo]) { snapshots in
            if snapshots.first?.state == .thinking { demoUpdate.signal() } else if snapshots.first?.state == .ready {
                demoInitial.signal()
            }
        }
        #expect(demoInitial.wait(timeout: .now() + 2) == .success)
        #expect(demo.snapshots().first?.state == .ready)
        demo.update(.run(.thinking), now: 20)
        withExtendedLifetime(demoMonitor) {
            #expect(demoUpdate.wait(timeout: .now() + 2) == .success)
        }
        demo.update(.none, now: 30)
        #expect(demo.snapshots().isEmpty)
    }

    @Test func testMonotonicTimersAndDemoStates() throws {
        defer { try? manager.removeItem(at: directory) }
        let identity = ProcessIdentity(pid: 1, seconds: 1, microseconds: 0)
        let waiting = try makeSnapshot(identity, state: .waiting, observed: 10_000)
        #expect(waiting.menuLabel(now: 11_400) == "Waiting 2s")
        #expect(waiting.turnDuration(now: 11_400) == 3_400)
        #expect(waiting.turnDuration(now: 2) == 2_000)
        let generating = try makeSnapshot(identity, state: .generating, observed: 10_000)
        #expect(generating.menuLabel(now: 21_400) == "Generating 12s")
        #expect(generating.phaseDuration(now: 21_400) == 12_400)
        let ready = Snapshot.demo(.ready, now: 1)
        #expect(ready.completion == nil)
        #expect(ready.menuLabel(now: 100_000) == "Ready")
        #expect(ready.presentation(now: 100_000).metrics.map(\.kind) == [.context])
        #expect(Set(RunState.allCases.map { Snapshot.demo($0, now: 1).state }) == Set(RunState.allCases))
        let done = Snapshot.demo(.ready, now: 10_000, completion: .done)
        #expect(done.menuLabel(now: 10_000) == "Done")
        #expect(done.presentation(now: 10_000).statusSymbol == "✓")
    }

    @Test func testWholeSecondDurationsAndNaturalLongerFormats() throws {
        let cases: [(UInt64, String)] = [
            (0, "0s"), (999, "0s"), (1_000, "1s"), (9_999, "9s"),
            (10_000, "10s"), (59_999, "59s"), (60_000, "1m 0s"),
            (3_599_999, "59m 59s"), (3_600_000, "1h 0m"),
            (86_399_999, "23h 59m"), (86_400_000, "1d"),
        ]
        for (milliseconds, expected) in cases {
            #expect(DisplayText.duration(milliseconds) == expected, "\(milliseconds)")
        }
    }

    private func makeSnapshot(_ identity: ProcessIdentity, state: RunState = .ready, version: Int = 1,
                              observed: UInt64 = 10, instanceID: String? = nil, processSeconds: UInt64? = nil,
                              stateName: String? = nil) throws -> Snapshot {
        let data = try snapshotJSON(identity, state: state, version: version, observed: observed,
                                    instanceID: instanceID, processSeconds: processSeconds, stateName: stateName)
        return try JSONDecoder().decode(Snapshot.self, from: data)
    }

    private func snapshotJSON(_ identity: ProcessIdentity, state: RunState = .ready, version: Int = 1,
                              observed: UInt64 = 10, instanceID: String? = nil, processSeconds: UInt64? = nil,
                              stateName: String? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "version": version, "instance_id": instanceID ?? identity.instanceID, "pid": identity.pid,
            "process_start_sec": processSeconds ?? identity.seconds, "process_start_usec": identity.microseconds,
            "revision": 1, "observed_uptime_ms": observed, "state": stateName ?? state.rawValue,
            "phase_elapsed_ms": 1_000, "turn_elapsed_ms": 2_000,
        ])
    }

    @discardableResult
    private func write(_ snapshot: Snapshot, as name: String? = nil, permissions: mode_t = 0o600) throws -> URL {
        try write(JSONEncoder().encode(snapshot), as: name ?? "\(snapshot.id).json", permissions: permissions)
    }

    @discardableResult
    private func write(_ bytes: Data, as name: String, permissions: mode_t = 0o600) throws -> URL {
        let target = directory.appendingPathComponent(name)
        try bytes.write(to: target)
        #expect(chmod(target.path, permissions) == 0)
        return target
    }
}
