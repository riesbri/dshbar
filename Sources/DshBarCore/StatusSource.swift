import Darwin
import Foundation

/// Why a candidate record was rejected by a status source. The reader keeps failing closed;
/// these counters only make the silent drops diagnosable.
public enum RejectionReason: String, CaseIterable, Codable, Sendable {
    case deadProcess = "dead_process"
    case identityMismatch = "identity_mismatch"
    case wrongVersion = "wrong_version"
    case oversize
    case permissionsACL = "permissions_acl"
    case decodeFailure = "decode_failure"
    case nameMismatch = "name_mismatch"
    case unreadable

    public var label: String {
        switch self {
        case .deadProcess: return "Dead process"
        case .identityMismatch: return "Identity mismatch"
        case .wrongVersion: return "Wrong version"
        case .oversize: return "Oversize"
        case .permissionsACL: return "Permissions/ACL"
        case .decodeFailure: return "Decode failure"
        case .nameMismatch: return "Name mismatch"
        case .unreadable: return "Unreadable file"
        }
    }
}

/// Per-source counters from the most recent scan. Each scan replaces the previous snapshot;
/// counts never accumulate across scans.
public struct SourceDiagnostics: Equatable, Sendable {
    public var scanned: Int
    public var accepted: Int
    public var rejected: [RejectionReason: Int]
    public var scannedAtMs: UInt64?
    public var directoryAvailable: Bool

    public init(scanned: Int = 0, accepted: Int = 0, rejected: [RejectionReason: Int] = [:],
                scannedAtMs: UInt64? = nil, directoryAvailable: Bool = true) {
        self.scanned = scanned
        self.accepted = accepted
        self.rejected = rejected
        self.scannedAtMs = scannedAtMs
        self.directoryAvailable = directoryAvailable
    }
}

public struct StatusScan: Equatable, Sendable {
    public let snapshots: [Snapshot]
    public let diagnostics: SourceDiagnostics

    public init(snapshots: [Snapshot], diagnostics: SourceDiagnostics) {
        self.snapshots = snapshots
        self.diagnostics = diagnostics
    }
}

/// A source of live session snapshots consumed by `DirectoryMonitor`. Concrete sources own
/// their storage format and verification rules; the monitor only merges and watches them.
public protocol StatusSource: AnyObject {
    /// Stable short name such as `v1`, `v2` or `demo`, used in diagnostics.
    var identifier: String { get }
    /// Known backing location, if the source reads from one. Never derived from record content.
    var location: String? { get }
    /// One atomic scan returning accepted snapshots together with its diagnostics snapshot.
    func scan() -> StatusScan
}

public extension StatusSource {
    func snapshots() -> [Snapshot] { scan().snapshots }
    func diagnostics() -> SourceDiagnostics { scan().diagnostics }
}

/// Sources that can report directory/state changes. The callback may run on any thread;
/// implementations with an explicit queue dispatch onto it.
public protocol WatchableStatusSource: StatusSource {
    func watch(queue: DispatchQueue, onChange: @escaping () -> Void)
    func unwatch()
}

/// Adds the standard v1 (legacy exporter) and v2 (Harness plugin) directory sources.
/// Custom directories must carry their format explicitly through `StatusDirectory`.
public enum StatusSources {
    public static func standard(directories: [StatusDirectory]? = nil) -> [any StatusSource] {
        if let directories {
            return directories.map { StatusDirectorySource($0) }
        }
        return [
            StatusDirectorySource(StatusDirectory()),
            StatusDirectorySource(StatusDirectory.v2()),
        ]
    }
}

/// File-backed source for one verified status directory. Watch creation and directory identity
/// checks belong to the source so the monitor never inspects the directory layout itself.
public final class StatusDirectorySource: WatchableStatusSource {
    public let directory: StatusDirectory
    private let lock = NSLock()
    private var watcher: Watcher?
    private var lastDiagnostics = SourceDiagnostics()
    private struct DirectoryIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }
    private final class Watcher {
        let identity: DirectoryIdentity
        let source: DispatchSourceFileSystemObject
        init(identity: DirectoryIdentity, source: DispatchSourceFileSystemObject) {
            self.identity = identity
            self.source = source
        }
    }

    public init(_ directory: StatusDirectory) {
        self.directory = directory
    }

    public var identifier: String {
        switch directory.format {
        case .v1: return "v1"
        case .v2: return "v2"
        }
    }

    public var location: String? { directory.path }

    public func scan() -> StatusScan {
        let scan = directory.scan()
        lock.lock()
        lastDiagnostics = scan.diagnostics
        lock.unlock()
        return scan
    }

    public func diagnostics() -> SourceDiagnostics {
        lock.lock()
        defer { lock.unlock() }
        return lastDiagnostics
    }

    public func watch(queue: DispatchQueue, onChange: @escaping () -> Void) {
        guard let fd = directory.openVerified() else {
            cancelWatcher()
            return
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            return
        }
        let identity = DirectoryIdentity(device: info.st_dev, inode: info.st_ino)
        lock.lock()
        if let watcher, watcher.identity == identity {
            lock.unlock()
            close(fd)
            return
        }
        let previous = watcher
        watcher = nil
        lock.unlock()
        previous?.source.cancel()
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .attrib, .revoke], queue: queue)
        source.setEventHandler { onChange() }
        source.setRegistrationHandler { onChange() }
        source.setCancelHandler { close(fd) }
        let created = Watcher(identity: identity, source: source)
        lock.lock()
        watcher = created
        lock.unlock()
        source.activate()
    }

    public func unwatch() {
        cancelWatcher()
    }

    private func cancelWatcher() {
        lock.lock()
        let previous = watcher
        watcher = nil
        lock.unlock()
        previous?.source.cancel()
    }

    deinit {
        watcher?.source.cancel()
    }
}

/// Demo source so `--demo` flows through the same monitor/selection path as real records.
/// The demo state is owned here as the single source of truth; a snapshot is captured when
/// the state changes so timers advance naturally with `now`.
public final class DemoSource: WatchableStatusSource {
    private let lock = NSLock()
    private var demoState: DemoState
    private var observedAt: UInt64
    private var queue: DispatchQueue?
    private var onChange: (() -> Void)?

    public init(initial: DemoState = .run(.ready), now: UInt64 = Snapshot.monotonicMilliseconds()) {
        demoState = initial
        observedAt = now
    }

    public var identifier: String { "demo" }
    public var location: String? { nil }

    /// Current demo state; callers read this instead of keeping a second copy in sync.
    public var state: DemoState {
        lock.lock()
        defer { lock.unlock() }
        return demoState
    }

    public func scan() -> StatusScan {
        lock.lock()
        let current = demoState.snapshot(now: observedAt)
        lock.unlock()
        let snapshots = current.map { [$0] } ?? []
        return StatusScan(snapshots: snapshots, diagnostics: SourceDiagnostics(
            scanned: snapshots.count, accepted: snapshots.count, rejected: [:],
            scannedAtMs: Snapshot.monotonicMilliseconds(), directoryAvailable: true))
    }

    public func update(_ state: DemoState, now: UInt64 = Snapshot.monotonicMilliseconds()) {
        lock.lock()
        demoState = state
        observedAt = now
        let queue = self.queue
        let callback = self.onChange
        lock.unlock()
        if let queue, let callback {
            queue.async { callback() }
        }
    }

    public func watch(queue: DispatchQueue, onChange: @escaping () -> Void) {
        lock.lock()
        self.queue = queue
        self.onChange = onChange
        lock.unlock()
    }

    public func unwatch() {
        lock.lock()
        queue = nil
        onChange = nil
        lock.unlock()
    }
}
