import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct StatusStoreTests {
    private let root: URL
    private let scratch: TemporaryDirectory
    private let path: String
    private let manager = FileManager.default

    init() throws {
        root = manager.temporaryDirectory.appendingPathComponent("dshbar-store-\(UUID().uuidString)")
        scratch = TemporaryDirectory(root)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        path = root.appendingPathComponent("dsh-status-v2").path
    }

    private func mode(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }

    private func record(_ identity: ProcessIdentity, key: String = "0123456789abcdef", state: String = "thinking",
                        observed: UInt64 = 5_000, extra: [String: Any] = [:]) throws -> [UInt8] {
        var object: [String: Any] = [
            "version": 2, "instance_id": "\(identity.instanceID)-\(key)", "pid": identity.pid,
            "process_start_sec": identity.seconds, "process_start_usec": identity.microseconds,
            "revision": 1, "observed_uptime_ms": observed, "state": state, "phase_elapsed_ms": 100,
        ]
        object.merge(extra) { $1 }
        return Array(try JSONSerialization.data(withJSONObject: object))
    }

    @Test func testPublishCreatesPrivateDirectoryAndAtomicPrivateRecord() throws {
        defer { try? manager.removeItem(at: root) }
        let identity = try #require(ProcessIdentity.live(pid: getpid()))
        let name = try #require(RecordName(identity: identity, key: "0123456789abcdef"))
        let store = StatusStore(path: path)
        try store.publish(try record(identity), as: name.fileName)
        #expect(mode(path) == 0o700)
        #expect(mode("\(path)/\(name.fileName)") == 0o600)
        #expect(try manager.contentsOfDirectory(atPath: path) == [name.fileName])
        let reader = StatusDirectory(path: path, format: .v2, rawToMonotonic: { -1_000 })
        let snapshots = reader.snapshots()
        #expect(snapshots.map(\.id) == [name.instanceID])
        // v2 observations are CLOCK_MONOTONIC_RAW; the reader moves them into the v1 domain.
        #expect(snapshots.first?.observedUptimeMs == 4_000)
        try store.publish(try record(identity, state: "generating"), as: name.fileName)
        #expect(reader.snapshots().first?.state == .generating)
        try store.remove([name.fileName, "absent.json"])
        #expect(try manager.contentsOfDirectory(atPath: path).isEmpty)
    }

    @Test func testRefusesUnsafeDirectoriesAndSizes() throws {
        defer { try? manager.removeItem(at: root) }
        let store = StatusStore(path: path)
        #expect(throws: StatusStore.Failure.size) { try store.publish([], as: "a.json") }
        #expect(throws: StatusStore.Failure.size) {
            try store.publish([UInt8](repeating: 32, count: 4_097), as: "a.json")
        }
        try store.publish([UInt8](repeating: 32, count: 4_096), as: "a.json")
        // Wrong mode is never repaired.
        #expect(chmod(path, 0o755) == 0)
        #expect(throws: StatusStore.Failure.directory) { try store.publish([1], as: "b.json") }
        #expect(chmod(path, 0o700) == 0)
        // A directory replaced by a symlink is refused, even if the target looks private.
        let elsewhere = root.appendingPathComponent("elsewhere")
        try manager.moveItem(atPath: path, toPath: elsewhere.path)
        try manager.createSymbolicLink(atPath: path, withDestinationPath: elsewhere.path)
        #expect(throws: StatusStore.Failure.directory) { try store.publish([1], as: "b.json") }
        #expect(!manager.fileExists(atPath: elsewhere.appendingPathComponent("b.json").path))
        // Another owner is refused.
        try manager.removeItem(atPath: path)
        try manager.moveItem(atPath: elsewhere.path, toPath: path)
        #expect(throws: StatusStore.Failure.directory) {
            try StatusStore(path: path, uid: getuid() ^ 1).publish([1], as: "b.json")
        }
    }

    @Test func testRefusesInheritableACLBeforeWritingData() throws {
        defer { try? manager.removeItem(at: root) }
        let store = StatusStore(path: path)
        try store.publish([1], as: "a.json")
        // A default ACL would be inherited by new staging files and grant access beyond 0600.
        let chmodACL = Process()
        chmodACL.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmodACL.arguments = ["+a", "everyone allow read,file_inherit", path]
        try chmodACL.run()
        chmodACL.waitUntilExit()
        #expect(chmodACL.terminationStatus == 0)
        #expect(throws: StatusStore.Failure.directory) { try store.publish([2], as: "b.json") }
        #expect(try manager.contentsOfDirectory(atPath: path) == ["a.json"])
        #expect(StatusDirectory(path: path, format: .v2).openVerified() == nil)
    }

    @Test func testInheritedACLAfterDirectoryVerificationIsRejectedPerFile() throws {
        defer { try? manager.removeItem(at: root) }
        var store = StatusStore(path: path)
        try store.publish([1], as: "a.json")
        store.afterDirectoryVerified = {
            let chmodACL = Process()
            chmodACL.executableURL = URL(fileURLWithPath: "/bin/chmod")
            chmodACL.arguments = ["+a", "everyone allow read,file_inherit", path]
            try? chmodACL.run()
            chmodACL.waitUntilExit()
        }
        #expect(throws: StatusStore.Failure.file) { try store.publish([2], as: "b.json") }
        // Nothing with the inherited ACL is left behind, staged or published.
        #expect(try manager.contentsOfDirectory(atPath: path) == ["a.json"])
    }

    @Test func testDirectoryReplacedAfterVerificationCannotRedirectWrites() throws {
        defer { try? manager.removeItem(at: root) }
        let store = StatusStore(path: path)
        let fd = try store.openDirectory()
        defer { close(fd) }
        // Swap the path under the verified descriptor: fd-relative operations stay in the original.
        let moved = root.appendingPathComponent("moved")
        try manager.moveItem(atPath: path, toPath: moved.path)
        try manager.createDirectory(atPath: path, withIntermediateDirectories: false)
        let staged = openat(fd, "x.json", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        #expect(staged >= 0)
        close(staged)
        #expect(manager.fileExists(atPath: moved.appendingPathComponent("x.json").path))
        #expect(!manager.fileExists(atPath: "\(path)/x.json"))
    }

    @Test func testSweepRemovesDeadAndReusedIdentitiesOnly() throws {
        defer { try? manager.removeItem(at: root) }
        let live = ProcessIdentity(pid: 41, seconds: 11, microseconds: 1)
        let reused = ProcessIdentity(pid: 41, seconds: 10, microseconds: 1)
        let dead = ProcessIdentity(pid: 42, seconds: 11, microseconds: 1)
        let store = StatusStore(path: path)
        let names = [live, reused, dead].map { RecordName(identity: $0, key: "00000000000000aa")!.fileName }
        for name in names { try store.publish([1], as: name) }
        try store.publish([1], as: ".x.json.999999.tmp")
        try store.publish([1], as: ".y.json.777.tmp")
        let removed = try store.sweep(liveIdentity: { $0 == 41 ? live : nil }, helperAlive: { $0 == 777 })
        #expect(removed == 3)
        #expect(Set(try manager.contentsOfDirectory(atPath: path)) == [names[0], ".y.json.777.tmp"])
    }

    /// A stuck lock holder costs a dropped update, never a stalled agent hook.
    @Test func testLockWaitIsBounded() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("dshbar-lock-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = StatusStore(path: path)
        let holder = try store.openDirectory()
        defer { close(holder) }
        #expect(flock(holder, LOCK_EX) == 0)
        let started = Date()
        #expect(throws: StatusStore.Failure.self) { try store.remove(["x"]) }
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(flock(holder, LOCK_UN) == 0)
        try store.remove(["x"])
    }

    @Test func testRecordNamesAndReaderValidation() throws {
        defer { try? manager.removeItem(at: root) }
        let identity = ProcessIdentity(pid: 41, seconds: 11, microseconds: 1)
        #expect(RecordName(instanceID: "41-11-1-0123456789abcdef")?.identity == identity)
        for bad in ["41-11-1", "41-11-1-0123456789ABCDEF", "41-11-1-0123456789abcde", "41-11-01-0123456789abcdef",
                    "41-11-1-0123456789abcdef0", "41-11-1--0123456789abcde"] {
            #expect(RecordName(instanceID: bad) == nil)
        }
        let store = StatusStore(path: path)
        let reader = StatusDirectory(path: path, format: .v2, liveIdentity: { $0 == 41 ? identity : nil },
                                     rawToMonotonic: { 0 })
        let a = RecordName(identity: identity, key: "000000000000000a")!
        let b = RecordName(identity: identity, key: "000000000000000b")!
        // Two root sessions in one host process are two records.
        try store.publish(try record(identity, key: a.key), as: a.fileName)
        try store.publish(try record(identity, key: b.key, extra: ["turn": 3, "turn_outcome": "completed"]),
                          as: b.fileName)
        let snapshots = reader.snapshots().sorted { $0.id < $1.id }
        #expect(snapshots.map(\.id) == [a.instanceID, b.instanceID])
        #expect(snapshots.last?.turn == 3 && snapshots.last?.turnOutcome == "completed")
        // A v1 record, a key mismatch or a v1 version is never accepted as v2, and v1 never reads v2.
        try store.publish(try record(identity, key: a.key, extra: ["version": 1]), as: a.fileName)
        try store.publish(try record(identity, key: a.key), as: b.fileName)
        #expect(reader.snapshots().isEmpty)
        try store.publish(try record(identity, key: a.key), as: a.fileName)
        #expect(StatusDirectory(path: path, liveIdentity: { _ in identity }).snapshots().isEmpty)
        #expect(reader.snapshots().count == 1)
    }

    @Test func testMonitorMergesDirectoriesWithoutDeduplication() throws {
        defer { try? manager.removeItem(at: root) }
        let identity = try #require(ProcessIdentity.live(pid: getpid()))
        let v1Path = root.appendingPathComponent("v1").path
        try manager.createDirectory(atPath: v1Path, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        let v1 = try JSONSerialization.data(withJSONObject: [
            "version": 1, "instance_id": identity.instanceID, "pid": identity.pid,
            "process_start_sec": identity.seconds, "process_start_usec": identity.microseconds,
            "revision": 1, "observed_uptime_ms": 1, "state": "ready",
        ])
        try v1.write(to: URL(fileURLWithPath: "\(v1Path)/\(identity.instanceID).json"))
        #expect(chmod("\(v1Path)/\(identity.instanceID).json", 0o600) == 0)
        let name = RecordName(identity: identity, key: "00000000000000cc")!
        try StatusStore(path: path).publish(try record(identity, key: name.key), as: name.fileName)
        let both = DispatchSemaphore(value: 0)
        let monitor = DirectoryMonitor(directories: [StatusDirectory(path: v1Path),
                                                     StatusDirectory(path: path, format: .v2)]) { snapshots in
            if Set(snapshots.map(\.id)) == [identity.instanceID, name.instanceID] { both.signal() }
        }
        withExtendedLifetime(monitor) { #expect(both.wait(timeout: .now() + 2) == .success) }
    }

    @Test func testRegressionClockOffsetJitterDoesNotChangeSnapshots() throws {
        defer { try? manager.removeItem(at: root) }
        let identity = ProcessIdentity(pid: 41, seconds: 11, microseconds: 1)
        let name = RecordName(identity: identity, key: "00000000000000dd")!
        try StatusStore(path: path).publish(try record(identity, key: name.key, observed: 50_000), as: name.fileName)
        var samples: [Int64] = [-7_400, -7_401, -7_399, -7_400, -7_460]
        let offset = ClockOffset(sample: { samples.removeFirst() })
        let reader = StatusDirectory(path: path, format: .v2, liveIdentity: { _ in identity }, rawToMonotonic: offset.current)
        // Millisecond jitter between the two clock reads must not change an unchanged record.
        let first = reader.snapshots()
        #expect(reader.snapshots() == first)
        #expect(reader.snapshots() == first)
        #expect(reader.snapshots() == first)
        #expect(first.first?.observedUptimeMs == 50_000 - 7_400)
        // Real drift beyond the tolerance is followed.
        #expect(reader.snapshots().first?.observedUptimeMs == 50_000 - 7_460)
    }

    @Test func testSettlementTimestampIsRebasedWithObservation() throws {
        defer { try? manager.removeItem(at: root) }
        let identity = ProcessIdentity(pid: 41, seconds: 11, microseconds: 1)
        let name = RecordName(identity: identity, key: "00000000000000ff")!
        try StatusStore(path: path).publish(
            try record(identity, key: name.key, state: "ready", observed: 50_000,
                       extra: ["turn": 4, "turn_outcome": "completed", "turn_ended_uptime_ms": 45_000]),
            as: name.fileName)
        let reader = StatusDirectory(path: path, format: .v2, liveIdentity: { _ in identity },
                                     rawToMonotonic: { -7_400 })
        let snapshot = try #require(reader.snapshots().first)
        #expect(snapshot.observedUptimeMs == 42_600)
        #expect(snapshot.turnEndedUptimeMs == 37_600)
        #expect(snapshot.completion?.kind == .done)
    }

    @Test func testRegressionRebaseSaturatesInsteadOfTrapping() throws {
        defer { try? manager.removeItem(at: root) }
        let identity = ProcessIdentity(pid: 41, seconds: 11, microseconds: 1)
        let name = RecordName(identity: identity, key: "00000000000000ee")!
        let store = StatusStore(path: path)
        for (observed, offset, expected) in [(UInt64.max, Int64.max, UInt64(Int64.max)), (UInt64.max, Int64.min, UInt64(0)),
                                             (UInt64(10), Int64.min, UInt64(0)), (UInt64(10), Int64(-20), UInt64(0)),
                                             (UInt64(Int64.max), Int64(1), UInt64(Int64.max))] {
            // JSONSerialization cannot carry UInt64.max exactly; write the number literally.
            let body = String(decoding: try record(identity, key: name.key, observed: 1), as: UTF8.self)
                .replacingOccurrences(of: "\"observed_uptime_ms\":1", with: "\"observed_uptime_ms\":\(observed)")
            try store.publish(Array(body.utf8), as: name.fileName)
            let reader = StatusDirectory(path: path, format: .v2, liveIdentity: { _ in identity }, rawToMonotonic: { offset })
            #expect(reader.snapshots().first?.observedUptimeMs == expected, "\(observed) \(offset)")
        }
    }
}

