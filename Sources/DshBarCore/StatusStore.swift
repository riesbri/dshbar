import Darwin
import Foundation

/// Writer side of the v2 status directory, used by the `dshbar-status-writer` helper.
///
/// It keeps the v1 exporter's guarantees: a private 0700 directory owned by the real user
/// with no extended ACL, every file operation relative to that verified directory descriptor
/// (a replaced or symlinked path cannot redirect a write), exclusive 0600 staging files that
/// are rejected if they inherit an ACL, and atomic `renameat` publication. A directory lock
/// orders publication and removal between concurrent helper invocations.
public struct StatusStore {
    public enum Failure: Error, Equatable {
        case directory, file, size, io(Int32)
    }

    public let path: String
    private let uid: uid_t
    /// Test seam: runs after the directory is verified and locked, before staging.
    var afterDirectoryVerified: (() -> Void)?

    public init(path: String = StatusDirectory.v2Path, uid: uid_t = getuid()) {
        self.path = path
        self.uid = uid
    }

    private func verifiedDirectory(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == uid
            && info.st_mode & 0o7777 == 0o700 && StatusDirectory.noExtendedACL(fd)
    }

    /// Bounded lock: helpers run inside an agent's hook, so a stuck lock holder must cost a
    /// dropped update rather than a stalled host.
    private static func lock(_ fd: Int32, _ operation: Int32) -> Bool {
        let deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + 1_000_000_000
        while flock(fd, operation | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR,
                  clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) < deadline else {
                errno = code
                return false
            }
            usleep(2_000)
        }
        return true
    }

    /// Opens and verifies the directory, creating it 0700 when absent. The caller owns the descriptor.
    public func openDirectory() throws -> Int32 {
        if mkdir(path, 0o700) != 0, errno != EEXIST { throw Failure.io(errno) }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.directory }
        guard verifiedDirectory(fd) else {
            close(fd)
            throw Failure.directory
        }
        return fd
    }

    public func publish(_ bytes: [UInt8], as name: String) throws {
        guard (1...StatusDirectory.maxBytes).contains(bytes.count) else { throw Failure.size }
        let directory = try openDirectory()
        defer { close(directory) }
        guard Self.lock(directory, LOCK_EX) else { throw Failure.io(errno) }
        afterDirectoryVerified?()
        try stage(bytes, as: name, in: directory)
    }

    /// Reads the exact stored bytes of a verified record, or nil when the record or directory is absent.
    /// The directory is never created by a read.
    public func read(_ name: String) throws -> [UInt8]? {
        let directory = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.directory
        }
        defer { close(directory) }
        guard verifiedDirectory(directory) else { throw Failure.directory }
        guard Self.lock(directory, LOCK_SH) else { throw Failure.io(errno) }
        return try readRecord(name, in: directory)
    }

    /// Reads the prior record, applies `transform` to it (nil when absent), and publishes the
    /// returned bytes atomically while holding the directory lock across read and rename.
    public func update(_ name: String, _ transform: ([UInt8]?) throws -> [UInt8]) throws {
        let directory = try openDirectory()
        defer { close(directory) }
        guard Self.lock(directory, LOCK_EX) else { throw Failure.io(errno) }
        afterDirectoryVerified?()
        let prior = try readRecord(name, in: directory)
        let bytes = try transform(prior)
        guard (1...StatusDirectory.maxBytes).contains(bytes.count) else { throw Failure.size }
        try stage(bytes, as: name, in: directory)
    }

    private func stage(_ bytes: [UInt8], as name: String, in directory: Int32) throws {
        // Staging names are unique per helper process; a leftover from a dead helper with a
        // reused pid is ours to replace.
        let staging = ".\(name).\(getpid()).tmp"
        unlinkat(directory, staging, 0)
        let fd = openat(directory, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.io(errno) }
        var published = false
        defer { if !published { unlinkat(directory, staging, 0) } }
        do {
            defer { close(fd) }
            var info = stat()
            // A default ACL on the directory would be inherited here and could grant access
            // independently of the mode, so the staging file is checked before it holds data.
            guard fchmod(fd, 0o600) == 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == uid, info.st_mode & 0o7777 == 0o600,
                  StatusDirectory.noExtendedACL(fd) else { throw Failure.file }
            try bytes.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let count = write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw Failure.io(errno)
                    }
                    offset += count
                }
            }
        }
        guard renameat(directory, staging, directory, name) == 0 else { throw Failure.io(errno) }
        published = true
    }

    private func readRecord(_ name: String, in directory: Int32) throws -> [UInt8]? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw Failure.io(code)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == uid,
              info.st_mode & 0o7777 == 0o600, StatusDirectory.noExtendedACL(fd) else {
            throw Failure.file
        }
        guard info.st_size > 0, info.st_size <= StatusDirectory.maxBytes else { throw Failure.size }
        let expected = Int(info.st_size)
        var bytes = [UInt8](repeating: 0, count: expected)
        var consumed = 0
        while consumed < expected {
            let count = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress!.advanced(by: consumed), expected - consumed)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw Failure.io(errno)
            }
            consumed += count
        }
        guard consumed == expected else { throw Failure.file }
        return bytes
    }

    public func remove(_ names: [String]) throws {
        let directory = try openDirectory()
        defer { close(directory) }
        guard Self.lock(directory, LOCK_EX) else { throw Failure.io(errno) }
        for name in names where unlinkat(directory, name, 0) != 0 && errno != ENOENT {
            throw Failure.io(errno)
        }
    }

    /// Removes records whose process identity is no longer live and staging files of dead helpers.
    @discardableResult
    public func sweep(liveIdentity: (Int32) -> ProcessIdentity? = ProcessIdentity.live,
                      helperAlive: (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }) throws -> Int {
        let directory = try openDirectory()
        guard Self.lock(directory, LOCK_EX) else {
            close(directory)
            throw Failure.io(errno)
        }
        let listing = dup(directory)
        guard listing >= 0, let stream = fdopendir(listing) else {
            if listing >= 0 { close(listing) }
            close(directory)
            throw Failure.io(errno)
        }
        defer {
            closedir(stream)
            close(directory)
        }
        var stale: [String] = []
        while let entry = readdir(stream) {
            let length = Int(entry.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: &entry.pointee.d_name, {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }), name != ".", name != ".." else { continue }
            if let record = RecordName(fileName: name) {
                if liveIdentity(record.identity.pid) != record.identity { stale.append(name) }
            } else if name.hasPrefix("."), name.hasSuffix(".tmp"),
                      let helper = name.dropLast(4).split(separator: ".").last.flatMap({ Int32($0) }),
                      helper > 0, !helperAlive(helper) {
                stale.append(name)
            }
        }
        for name in stale { unlinkat(directory, name, 0) }
        return stale.count
    }
}

/// `<pid>-<sec>-<usec>-<key>.json`: the v1 process birth identity plus an opaque per-session key.
public struct RecordName: Equatable {
    public static let keyLength = 16
    public let identity: ProcessIdentity
    public let key: String

    public init?(identity: ProcessIdentity, key: String) {
        guard Self.validKey(key) else { return nil }
        self.identity = identity
        self.key = key
    }

    public init?(instanceID: String) {
        guard let split = instanceID.lastIndex(of: "-"),
              let identity = ProcessIdentity(instanceID: String(instanceID[..<split])) else { return nil }
        self.init(identity: identity, key: String(instanceID[instanceID.index(after: split)...]))
    }

    public init?(fileName: String) {
        guard fileName.hasSuffix(".json") else { return nil }
        self.init(instanceID: String(fileName.dropLast(5)))
    }

    public var instanceID: String { "\(identity.instanceID)-\(key)" }
    public var fileName: String { "\(instanceID).json" }

    public static func validKey(_ key: String) -> Bool {
        key.utf8.count == keyLength && key.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}
