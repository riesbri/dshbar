import Darwin
import Foundation

public struct StatusDirectory {
    public enum Format {
        /// dshline-rust exporter: `<pid>-<sec>-<usec>.json`, CLOCK_MONOTONIC.
        case v1
        /// Harness status plugin: `<pid>-<sec>-<usec>-<key>.json`, one record per root session,
        /// observed on CLOCK_MONOTONIC_RAW (the clock Node's hrtime reads on macOS).
        case v2
    }

    public static let maxBytes = 4_096
    public static var defaultPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/dshline-rust-status-v1", isDirectory: true).path
    }
    public static var v2Path: String { cachePath("dsh-status-v2") }

    /// The real account home, independent of $HOME, so the v2 helper and reader always agree.
    static func cachePath(_ name: String) -> String {
        var record = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        let home = getpwuid_r(getuid(), &record, &buffer, buffer.count, &result) == 0 && result != nil
            ? String(cString: record.pw_dir) : FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: home).appendingPathComponent("Library/Caches/\(name)", isDirectory: true).path
    }

    public let path: String
    public let format: Format
    private let uid: uid_t
    private let liveIdentity: (Int32) -> ProcessIdentity?
    private let rawToMonotonic: () -> Int64

    public init(path: String = Self.defaultPath, format: Format = .v1, uid: uid_t = getuid(),
                liveIdentity: @escaping (Int32) -> ProcessIdentity? = ProcessIdentity.live,
                rawToMonotonic: @escaping () -> Int64 = ClockOffset.shared.current) {
        self.path = path
        self.format = format
        self.uid = uid
        self.liveIdentity = liveIdentity
        self.rawToMonotonic = rawToMonotonic
    }

    public static func v2(uid: uid_t = getuid()) -> Self { Self(path: v2Path, format: .v2, uid: uid) }

    public func openVerified() -> Int32? {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == uid,
              info.st_mode & 0o7777 == 0o700, Self.noExtendedACL(fd) else {
            close(fd)
            return nil
        }
        return fd
    }

    static func noExtendedACL(_ fd: Int32) -> Bool {
        // Darwin's extended ACL can grant access independently of POSIX mode.
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
        acl_free(UnsafeMutableRawPointer(acl))
        return false
    }

    /// Runs one scan and records why each candidate record was accepted or rejected.
    public func scan() -> StatusScan {
        let scannedAt = Snapshot.monotonicMilliseconds()
        guard let fd = openVerified() else {
            return StatusScan(snapshots: [], diagnostics: SourceDiagnostics(
                scannedAtMs: scannedAt, directoryAvailable: false))
        }
        guard let directory = fdopendir(fd) else {
            close(fd)
            return StatusScan(snapshots: [], diagnostics: SourceDiagnostics(
                scannedAtMs: scannedAt, directoryAvailable: false))
        }
        defer { closedir(directory) }
        var snapshots: [Snapshot] = []
        var scanned = 0
        var rejected: [RejectionReason: Int] = [:]
        func reject(_ reason: RejectionReason) {
            rejected[reason, default: 0] += 1
        }
        let decoder = JSONDecoder()
        // Max canonical name: 10 pid + 20 seconds + 6 microseconds + separators + extension (+ key).
        let (version, maxLength) = format == .v1 ? (1, 43) : (2, 44 + RecordName.keyLength)
        let offset = format == .v2 ? rawToMonotonic() : 0
        while let entry = readdir(directory) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            guard let name, name.hasSuffix(".json") else { continue }
            scanned += 1
            guard length <= maxLength else {
                reject(.nameMismatch)
                continue
            }
            let stem = String(name.dropLast(5))
            let parsed = format == .v1 ? ProcessIdentity(instanceID: stem) : RecordName(instanceID: stem)?.identity
            guard let identity = parsed else {
                reject(.nameMismatch)
                continue
            }
            guard let live = liveIdentity(identity.pid) else {
                reject(.deadProcess)
                continue
            }
            guard live == identity else {
                reject(.identityMismatch)
                continue
            }
            guard let data = readSnapshot(name, directoryFD: fd, scanned: &scanned, rejected: &rejected) else {
                continue
            }
            guard let decoded = try? decoder.decode(Snapshot.self, from: data) else {
                reject(.decodeFailure)
                continue
            }
            var snapshot = decoded
            guard snapshot.version == version else {
                reject(.wrongVersion)
                continue
            }
            guard snapshot.instanceID == stem else {
                reject(.nameMismatch)
                continue
            }
            guard snapshot.identity == identity else {
                reject(.identityMismatch)
                continue
            }
            if format == .v2 { snapshot.rebase(by: offset) }
            snapshots.append(snapshot)
        }
        let diagnostics = SourceDiagnostics(
            scanned: scanned, accepted: snapshots.count, rejected: rejected,
            scannedAtMs: Snapshot.monotonicMilliseconds(), directoryAvailable: true)
        return StatusScan(snapshots: snapshots, diagnostics: diagnostics)
    }

    public func snapshots() -> [Snapshot] { scan().snapshots }

    private func readSnapshot(_ name: String, directoryFD: Int32, scanned: inout Int,
                              rejected: inout [RejectionReason: Int]) -> Data? {
        func reject(_ reason: RejectionReason) {
            rejected[reason, default: 0] += 1
        }
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            reject(code == EACCES || code == EPERM ? .permissionsACL : .unreadable)
            return nil
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            reject(.unreadable)
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            reject(.unreadable)
            return nil
        }
        // Size precedes permissions/ACL so an oversize record has one deterministic bucket
        // regardless of its mode; the file still fails closed on either check.
        guard info.st_size > 0 else {
            reject(.decodeFailure)
            return nil
        }
        guard info.st_size <= Self.maxBytes else {
            reject(.oversize)
            return nil
        }
        guard info.st_mode & 0o7777 == 0o600, info.st_uid == uid, Self.noExtendedACL(fd) else {
            reject(.permissionsACL)
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: Self.maxBytes + 1)
        var consumed = 0
        while consumed < bytes.count {
            let count = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress!.advanced(by: consumed), buffer.count - consumed)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                reject(.unreadable)
                return nil
            }
            consumed += count
        }
        guard consumed == info.st_size else {
            reject(.unreadable)
            return nil
        }
        return Data(bytes.prefix(consumed))
    }
}

/// CLOCK_MONOTONIC − CLOCK_MONOTONIC_RAW, held steady. Sampling the two clocks separately jitters
/// by about a millisecond; recomputing it on every scan would change unchanged v2 snapshots and
/// refresh the UI each fallback tick. The cached value moves only when real drift exceeds the tolerance.
public final class ClockOffset {
    public static let shared = ClockOffset()
    private let sample: () -> Int64
    private let toleranceMs: Int64
    private var cached: Int64?
    private let lock = NSLock()

    public init(toleranceMs: Int64 = 50, sample: @escaping () -> Int64 = Snapshot.rawToMonotonicOffset) {
        self.sample = sample
        self.toleranceMs = toleranceMs
    }

    public func current() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let value = sample()
        if let cached {
            let (delta, overflow) = value.subtractingReportingOverflow(cached)
            if !overflow, delta.magnitude <= UInt64(toleranceMs) { return cached }
        }
        cached = value
        return value
    }
}

public struct SourceReport: Equatable, Sendable {
    public let identifier: String
    public let location: String?
    public let diagnostics: SourceDiagnostics

    public init(identifier: String, location: String?, diagnostics: SourceDiagnostics) {
        self.identifier = identifier
        self.location = location
        self.diagnostics = diagnostics
    }
}

/// Coordinates the configured sources: merges their snapshots (no deduplication), drives watch
/// hooks, and keeps the three-second fallback for directory creation/replacement or missed events.
/// The sources own their format and directory verification; the monitor only scans and merges.
public final class DirectoryMonitor {
    private let sources: [any StatusSource]
    private let changed: ([Snapshot]) -> Void
    private let queue = DispatchQueue(label: "DshBar.status-directory")
    private var fallback: DispatchSourceTimer?
    private var previous: [Snapshot]?
    private let reportsLock = NSLock()
    private var reports: [SourceReport] = []

    public convenience init(directory: StatusDirectory, changed: @escaping ([Snapshot]) -> Void) {
        self.init(sources: [StatusDirectorySource(directory)], changed: changed)
    }

    public convenience init(directories: [StatusDirectory], changed: @escaping ([Snapshot]) -> Void) {
        self.init(sources: directories.map { StatusDirectorySource($0) }, changed: changed)
    }

    public init(sources: [any StatusSource], changed: @escaping ([Snapshot]) -> Void) {
        self.sources = sources
        self.changed = changed
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.refresh() }
        timer.schedule(deadline: .now(), repeating: .seconds(3), leeway: .milliseconds(500))
        fallback = timer
        timer.activate()
    }

    deinit {
        fallback?.cancel()
        for case let source as WatchableStatusSource in sources {
            source.unwatch()
        }
    }

    /// Latest per-source diagnostics, refreshed on every scan (including unchanged scans).
    public var sourceReports: [SourceReport] {
        reportsLock.lock()
        defer { reportsLock.unlock() }
        return reports
    }

    private func refresh() {
        for case let source as WatchableStatusSource in sources {
            source.watch(queue: queue) { [weak self] in self?.refresh() }
        }
        let scans = sources.map { ($0, $0.scan()) }
        let latest = scans.map { source, scan in
            SourceReport(identifier: source.identifier, location: source.location, diagnostics: scan.diagnostics)
        }
        reportsLock.lock()
        reports = latest
        reportsLock.unlock()
        let snapshots = scans.flatMap { $0.1.snapshots }.sorted { $0.instanceID < $1.instanceID }
        guard snapshots != previous else { return }
        previous = snapshots
        let changed = self.changed
        DispatchQueue.main.async { changed(snapshots) }
    }
}
