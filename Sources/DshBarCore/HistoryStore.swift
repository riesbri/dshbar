import CryptoKit
import Darwin
import Foundation

/// Bounded, aggregate-only append store for settled turns.
///
/// The store lives in a private 0700 directory owned by the real user (default
/// `~/Library/Application Support/DshBar/History`, overridable with `DSHBAR_HISTORY_DIR`)
/// and keeps one 0600 `history.jsonl` file, a 0600 random `salt` file and a 0600 `cutoff`
/// watermark file holding only a wall-clock millisecond timestamp. Every file operation is
/// relative to the verified directory descriptor (`O_NOFOLLOW`, owner and mode checks, no
/// extended ACL). Commits are either a single append of complete newline-terminated rows or an
/// atomic temp-file + `renameat` compaction; a crash can lose only an in-flight row, and a
/// partial trailing line is skipped and compacted away on the next load. Erase publishes a
/// monotonic cutoff watermark first, then removes the rows, salt and staging temp files; ingest skips
/// completions whose derived ended wall time is at or before the cutoff, so still-live snapshots
/// cannot resurrect erased rows under a fresh salt and periods when recording is off are not backfilled.
///
/// The file holds one row per settled turn with only: ended wall time, outcome, duration,
/// output tokens, speed, compacted model and project basename. Idempotency across restarts
/// uses a salted SHA-256 of `CompletionKey(instanceID, turn)`. The raw session ID and turn
/// never appear in the file or in exports; the internal key hash is omitted from exports.
///
/// Caps: rows older than 90 days and rows beyond the newest 10,000 settled turns are evicted
/// oldest first on load and ingest, rewriting the file atomically when anything is evicted or
/// corrupt. The standard instance is thread-safe; the CLI is a separate read-only process.
public final class HistoryStore {
    public enum Failure: Error, Equatable {
        case directory, file, salt, size, io(Int32)
    }

    public static let maxTurns = 10_000
    public static let retentionDays = 90
    public static let dataFileName = "history.jsonl"
    public static let saltFileName = "salt"
    public static let cutoffFileName = "cutoff"
    public static let environmentKey = "DSHBAR_HISTORY_DIR"
    public static let maxRowBytes = 1_024
    public static let maxFileBytes = 16 * 1_024 * 1_024
    static let saltByteCount = 32
    static let maxCutoffBytes = 32

    public let directory: String
    private let uid: uid_t
    private let wallClock: () -> UInt64
    private let uptimeClock: () -> UInt64
    private let calendar: Calendar
    private let lock = NSLock()
    private var loaded = false
    private var rows: [StoredRow] = []
    private var cachedSalt: [UInt8]?
    private var cachedCutoff: UInt64?

    public var path: String { directory }

    /// The real account home, independent of `$HOME`, so the app and CLI agree.
    public static var defaultDirectory: String {
        var record = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        let home = getpwuid_r(getuid(), &record, &buffer, buffer.count, &result) == 0 && result != nil
            ? String(cString: record.pw_dir) : FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/DshBar/History", isDirectory: true).path
    }

    public static func resolvedDirectory(environment: [String: String]) -> String {
        if let override = environment[environmentKey], !override.isEmpty { return override }
        return defaultDirectory
    }

    public init(directory: String? = nil, uid: uid_t = getuid(),
                wallClock: @escaping () -> UInt64 = HistoryTime.wallClockMilliseconds,
                uptimeClock: @escaping () -> UInt64 = Snapshot.monotonicMilliseconds,
                calendar: Calendar = HistoryTime.currentCalendar) {
        self.directory = directory ?? Self.resolvedDirectory(environment: ProcessInfo.processInfo.environment)
        self.uid = uid
        self.wallClock = wallClock
        self.uptimeClock = uptimeClock
        self.calendar = calendar
    }

    // MARK: - Public reads

    /// Reads the store, applying sanitization, deduplication and both caps in memory, and
    /// rewrites the file atomically when corruption, duplicates or evictions were found.
    @discardableResult
    public func load(nowMs: UInt64? = nil) throws -> [HistoryRecord] {
        lock.lock()
        defer { lock.unlock() }
        return try loadLocked(nowMs: nowMs ?? wallClock(), forceReload: true)
    }

    /// Reads the store without writing anything (the CLI uses this so it stays read-only).
    /// Invalid lines are skipped and caps are applied in memory only.
    public func readOnlyRecords(nowMs: UInt64? = nil) throws -> [HistoryRecord] {
        lock.lock()
        defer { lock.unlock() }
        return try readOnlySnapshot(nowMs: nowMs ?? wallClock()).records
    }

    /// Read-only row count and file byte size for diagnostics.
    public func readOnlyDiagnostics() throws -> HistoryDiagnostics {
        lock.lock()
        defer { lock.unlock() }
        return try readOnlySnapshot(nowMs: wallClock()).diagnostics
    }

    /// Row count (after load/sanitization) and current file byte size. Loads if needed.
    public func diagnostics() throws -> HistoryDiagnostics {
        lock.lock()
        defer { lock.unlock() }
        if !loaded {
            _ = try loadLocked(nowMs: wallClock(), forceReload: true)
        }
        guard let dir = try openDirectory(create: false) else {
            return HistoryDiagnostics(rows: rows.count, bytes: 0)
        }
        defer { close(dir) }
        guard flock(dir, LOCK_SH) == 0 else { throw Failure.io(errno) }
        let bytes = try statDataFile(directoryFD: dir) ?? 0
        return HistoryDiagnostics(rows: rows.count, bytes: bytes)
    }

    /// Aggregates over the requested range, filtered with the injected calendar/time zone.
    public func trends(for range: HistoryRange = .today, nowMs: UInt64? = nil) throws -> HistoryTrends {
        let now = nowMs ?? wallClock()
        lock.lock()
        defer { lock.unlock() }
        if !loaded {
            _ = try loadLocked(nowMs: now, forceReload: true)
        }
        let all = rows.map(Self.record(from:))
        return HistoryTrends.compute(from: range.filter(all, nowMs: now, calendar: calendar))
    }

    // MARK: - Ingest

    /// Adds one row for every settled turn in `snapshots` whose `CompletionKey` has not been
    /// recorded before (including earlier app launches and duplicates within the batch or
    /// file). The ended wall time is `wallClock - (uptimeClock - completion.endedUptimeMs)`.
    /// Returns the number of newly stored rows. No write happens when nothing is new.
    @discardableResult
    public func ingest(_ snapshots: [Snapshot], hideProjectName: Bool = false, nowMs: UInt64? = nil,
                       nowUptimeMs: UInt64? = nil) throws -> Int {
        lock.lock()
        defer { lock.unlock() }

        let wall = nowMs ?? wallClock()
        let uptime = nowUptimeMs ?? uptimeClock()
        var settled: [(Snapshot, Completion)] = []
        for snapshot in snapshots {
            guard let completion = snapshot.completion else { continue }
            settled.append((snapshot, completion))
        }
        guard !settled.isEmpty else { return 0 }

        if !loaded {
            _ = try loadLocked(nowMs: wall, forceReload: true)
        }

        // Completions that ended at or before the persisted cutoff (an erase or opt-in
        // boundary) are never re-ingested, even though the salt and rows they belonged to may
        // be gone. Skip them before touching the salt or creating any files.
        let cutoff = cachedCutoff
        var candidates: [(Snapshot, Completion, UInt64)] = []
        for (snapshot, completion) in settled {
            let age = uptime > completion.endedUptimeMs ? uptime - completion.endedUptimeMs : 0
            let endedAtMs = wall > age ? wall - age : 0
            if let cutoff, endedAtMs <= cutoff { continue }
            candidates.append((snapshot, completion, endedAtMs))
        }
        guard !candidates.isEmpty else { return 0 }

        let salt = try saltForIngest()
        var seenKeys = Set(rows.map(\.keyHash))
        var newRows: [StoredRow] = []
        for (snapshot, completion, endedAtMs) in candidates {
            let keyHash = Self.keyHash(salt: salt, instanceID: snapshot.id, turn: completion.turn)
            guard seenKeys.insert(keyHash).inserted else { continue }
            let keepMetrics = completion.kind == .done
            let row = StoredRow(
                v: 1,
                endedAtMs: endedAtMs,
                outcome: HistoryOutcome(completion.kind),
                durationMs: snapshot.turnElapsedMs,
                outputTokens: keepMetrics ? snapshot.outputTokens : nil,
                speed: keepMetrics ? HistorySanitizer.speed(snapshot.completedSpeed) : nil,
                model: HistorySanitizer.model(snapshot.model),
                project: hideProjectName ? nil : HistorySanitizer.project(snapshot.project),
                keyHash: keyHash)
            newRows.append(row)
        }
        guard !newRows.isEmpty else { return 0 }

        guard let dir = try openDirectory(create: true) else { throw Failure.directory }
        defer { close(dir) }
        guard flock(dir, LOCK_EX) == 0 else { throw Failure.io(errno) }

        let merged = rows + newRows
        let (kept, changed) = Self.sanitizeRows(merged, nowMs: wall)
        let keptKeys = Set(kept.map(\.keyHash))
        let added = newRows.reduce(0) { $0 + (keptKeys.contains($1.keyHash) ? 1 : 0) }
        let fileExists = try statDataFile(directoryFD: dir) != nil
        if changed || !fileExists {
            try publishBytes(Self.encodeRows(kept), name: Self.dataFileName, directoryFD: dir)
        } else {
            try appendRows(newRows, directoryFD: dir)
        }
        rows = kept
        loaded = true
        return added
    }

    // MARK: - Erase and opt-in boundary

    /// Persists a monotonic cutoff watermark (wall clock milliseconds) in the atomic 0600
    /// `cutoff` file FIRST, then removes all stored rows and the salt file and cleans
    /// staging/orphan temp files. Publishing the cutoff before deletion closes the crash window
    /// in which a restart could otherwise re-ingest erased rows under a fresh salt; if cutoff
    /// publication fails, no rows or salt are deleted. Subsequent ingests skip completions whose
    /// derived ended wall time is at or before the watermark, so still-live Done snapshots cannot
    /// resurrect erased rows. Safe when nothing has been stored yet; repeated erases keep the
    /// newest watermark without accumulating files.
    public func erase() throws {
        lock.lock()
        defer { lock.unlock() }
        let now = wallClock()
        guard let dir = try openDirectory(create: true) else { throw Failure.directory }
        defer { close(dir) }
        guard flock(dir, LOCK_EX) == 0 else { throw Failure.io(errno) }

        // Preserve a valid existing watermark if the wall clock moved backwards. Publish the
        // cutoff FIRST: if the process crashes after this atomic rename but before rows/salt
        // are deleted, a restart still honors the watermark and can never resurrect erased
        // completions under a fresh salt. If publication fails, abort before deleting anything.
        let existing = try? readCutoffIfPresent(directoryFD: dir)
        let cutoff = max(existing ?? 0, now)
        try publishBytes(Self.encodeCutoff(cutoff), name: Self.cutoffFileName, directoryFD: dir)
        try removeStagingFiles(directoryFD: dir)
        for name in [Self.dataFileName, Self.saltFileName] {
            if unlinkat(dir, name, 0) != 0 && errno != ENOENT {
                throw Failure.io(errno)
            }
        }
        rows = []
        cachedSalt = nil
        cachedCutoff = cutoff
        loaded = true
    }

    /// Marks the current wall-clock time (or `nowMs`) as an ingest boundary: completions whose
    /// derived ended wall time is at or before it are ignored. Existing rows and the salt are
    /// preserved and the watermark only moves forward. Used when history is disabled/re-enabled
    /// or recording is re-enabled so in-flight or disabled-period completions are not backfilled.
    @discardableResult
    public func markIgnoreBeforeNow(nowMs: UInt64? = nil) throws -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let now = nowMs ?? wallClock()
        guard let dir = try openDirectory(create: true) else { throw Failure.directory }
        defer { close(dir) }
        guard flock(dir, LOCK_EX) == 0 else { throw Failure.io(errno) }
        let existing = (try? readCutoffIfPresent(directoryFD: dir)) ?? cachedCutoff
        let cutoff = max(existing ?? 0, now)
        try publishBytes(Self.encodeCutoff(cutoff), name: Self.cutoffFileName, directoryFD: dir)
        cachedCutoff = cutoff
        return cutoff
    }

    // MARK: - Load internals

    private func loadLocked(nowMs: UInt64, forceReload: Bool) throws -> [HistoryRecord] {
        if loaded && !forceReload {
            return rows.map(Self.record(from:))
        }
        guard let dir = try openDirectory(create: false) else {
            rows = []
            cachedSalt = nil
            cachedCutoff = nil
            loaded = true
            return []
        }
        defer { close(dir) }
        guard flock(dir, LOCK_EX) == 0 else { throw Failure.io(errno) }
        let cutoff = try readCutoffIfPresent(directoryFD: dir)
        guard let data = try readDataFile(directoryFD: dir) else {
            rows = []
            cachedSalt = (try? readSaltIfPresent(directoryFD: dir)) ?? nil
            cachedCutoff = cutoff
            loaded = true
            return []
        }
        let parsed = Self.parseFile(data)
        let (kept, changed) = Self.sanitizeRows(parsed.rows, nowMs: nowMs)
        if changed || parsed.needsCompaction {
            try publishBytes(Self.encodeRows(kept), name: Self.dataFileName, directoryFD: dir)
        }
        rows = kept
        cachedSalt = (try? readSaltIfPresent(directoryFD: dir)) ?? nil
        cachedCutoff = cutoff
        loaded = true
        return kept.map(Self.record(from:))
    }

    private func readOnlySnapshot(nowMs: UInt64) throws -> (records: [HistoryRecord], diagnostics: HistoryDiagnostics) {
        guard let dir = try openDirectory(create: false) else {
            return ([], HistoryDiagnostics(rows: 0, bytes: 0))
        }
        defer { close(dir) }
        guard flock(dir, LOCK_SH) == 0 else { throw Failure.io(errno) }
        guard let data = try readDataFile(directoryFD: dir) else {
            return ([], HistoryDiagnostics(rows: 0, bytes: 0))
        }
        let parsed = Self.parseFile(data)
        let (kept, _) = Self.sanitizeRows(parsed.rows, nowMs: nowMs)
        let records = kept.map(Self.record(from:))
        return (records, HistoryDiagnostics(rows: records.count, bytes: UInt64(data.count)))
    }

    private func saltForIngest() throws -> [UInt8] {
        if let cachedSalt { return cachedSalt }
        guard let dir = try openDirectory(create: true) else { throw Failure.directory }
        defer { close(dir) }
        guard flock(dir, LOCK_EX) == 0 else { throw Failure.io(errno) }
        return try ensureSaltLocked(directoryFD: dir)
    }

    // MARK: - Directory and file primitives

    private func openDirectory(create: Bool) throws -> Int32? {
        guard !directory.isEmpty else { throw Failure.directory }
        if !create {
            let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 {
                if errno == ENOENT { return nil }
                throw Failure.directory
            }
            guard Self.verifyDirectory(fd, uid: uid) else {
                close(fd)
                throw Failure.directory
            }
            return fd
        }
        if mkdir(directory, 0o700) != 0 {
            let code = errno
            if code == ENOENT {
                try createMissingParents()
                if mkdir(directory, 0o700) != 0, errno != EEXIST {
                    throw Failure.io(errno)
                }
            } else if code != EEXIST {
                throw Failure.io(code)
            }
        }
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.directory }
        guard Self.verifyDirectory(fd, uid: uid) else {
            close(fd)
            throw Failure.directory
        }
        return fd
    }

    private func createMissingParents() throws {
        let parent = (directory as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent != "/" else { return }
        var missing: [String] = []
        var current = parent
        while !current.isEmpty, current != "/", !FileManager.default.fileExists(atPath: current) {
            missing.append(current)
            let next = (current as NSString).deletingLastPathComponent
            if next == current { break }
            current = next
        }
        for path in missing.reversed() {
            if mkdir(path, 0o700) != 0, errno != EEXIST {
                throw Failure.io(errno)
            }
        }
    }

    private static func verifyDirectory(_ fd: Int32, uid: uid_t) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == uid
            && info.st_mode & 0o7777 == 0o700 && StatusDirectory.noExtendedACL(fd)
    }

    private static func verifyFile(_ fd: Int32, uid: uid_t) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == uid
            && info.st_mode & 0o7777 == 0o600 && StatusDirectory.noExtendedACL(fd)
    }

    private func readDataFile(directoryFD: Int32) throws -> Data? {
        let fd = openat(directoryFD, Self.dataFileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.file
        }
        defer { close(fd) }
        guard Self.verifyFile(fd, uid: uid) else { throw Failure.file }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= 0 else { throw Failure.file }
        let size = UInt64(info.st_size)
        guard size <= UInt64(Self.maxFileBytes) else { throw Failure.size }
        if size == 0 { return Data() }
        var data = Data(count: Int(size))
        var consumed = 0
        try data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            while consumed < Int(size) {
                let count = Darwin.read(fd, base.advanced(by: consumed), Int(size) - consumed)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw Failure.io(errno)
                }
                if count == 0 { break }
                consumed += count
            }
        }
        guard consumed == Int(size) else { throw Failure.io(EIO) }
        return data
    }

    private func statDataFile(directoryFD: Int32) throws -> UInt64? {
        let fd = openat(directoryFD, Self.dataFileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.file
        }
        defer { close(fd) }
        guard Self.verifyFile(fd, uid: uid) else { throw Failure.file }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= 0 else { throw Failure.file }
        return UInt64(info.st_size)
    }

    private func appendRows(_ newRows: [StoredRow], directoryFD: Int32) throws {
        var payload = Data()
        for row in newRows {
            let line = try Self.encodeLine(row)
            payload.append(line)
            payload.append(0x0A)
        }
        let created = openat(directoryFD, Self.dataFileName,
                             O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if created < 0 {
            guard errno == EEXIST else { throw Failure.io(errno) }
            let fd = openat(directoryFD, Self.dataFileName, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.io(errno) }
            defer { close(fd) }
            guard Self.verifyFile(fd, uid: uid) else { throw Failure.file }
            try writeAll(fd, payload)
            guard fsync(fd) == 0 else { throw Failure.io(errno) }
            return
        }
        defer { close(created) }
        guard fchmod(created, 0o600) == 0 else { throw Failure.io(errno) }
        guard Self.verifyFile(created, uid: uid) else { throw Failure.file }
        try writeAll(created, payload)
        guard fsync(created) == 0 else { throw Failure.io(errno) }
    }

    /// Atomic publication of `bytes` as `name` inside the locked, verified directory.
    private func publishBytes(_ bytes: Data, name: String, directoryFD: Int32) throws {
        guard name == Self.dataFileName || name == Self.saltFileName || name == Self.cutoffFileName else {
            throw Failure.file
        }
        guard bytes.count <= (name == Self.cutoffFileName ? Self.maxCutoffBytes : Self.maxFileBytes) else {
            throw Failure.size
        }
        let staging = ".\(name).\(getpid()).tmp"
        unlinkat(directoryFD, staging, 0)
        let fd = openat(directoryFD, staging,
                        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.io(errno) }
        var published = false
        defer { if !published { unlinkat(directoryFD, staging, 0) } }
        do {
            defer { close(fd) }
            guard fchmod(fd, 0o600) == 0 else { throw Failure.io(errno) }
            guard Self.verifyFile(fd, uid: uid) else { throw Failure.file }
            try writeAll(fd, bytes)
            guard fsync(fd) == 0 else { throw Failure.io(errno) }
        }
        guard renameat(directoryFD, staging, directoryFD, name) == 0 else { throw Failure.io(errno) }
        published = true
    }

    private func writeAll(_ fd: Int32, _ data: Data) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { buffer in
            guard var pointer = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let count = Darwin.write(fd, pointer, remaining)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw Failure.io(errno)
                }
                if count == 0 { throw Failure.io(EIO) }
                pointer = pointer.advanced(by: count)
                remaining -= count
            }
        }
    }

    // MARK: - Cutoff watermark and staging cleanup

    private func readCutoffIfPresent(directoryFD: Int32) throws -> UInt64? {
        let fd = openat(directoryFD, Self.cutoffFileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.file
        }
        defer { close(fd) }
        guard Self.verifyFile(fd, uid: uid) else { throw Failure.file }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0,
              info.st_size <= Int64(Self.maxCutoffBytes) else { throw Failure.file }
        let size = Int(info.st_size)
        var data = Data(count: size)
        var consumed = 0
        try data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            while consumed < size {
                let count = Darwin.read(fd, base.advanced(by: consumed), size - consumed)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw Failure.file
                }
                if count == 0 { break }
                consumed += count
            }
        }
        guard consumed == size, let value = Self.parseCutoff(data) else { throw Failure.file }
        return value
    }

    private static func encodeCutoff(_ milliseconds: UInt64) -> Data {
        Data("\(milliseconds)\n".utf8)
    }

    private static func parseCutoff(_ data: Data) -> UInt64? {
        guard !data.isEmpty, data.count <= maxCutoffBytes,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let digits = text.hasSuffix("\n") ? String(text.dropLast()) : text
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return UInt64(digits)
    }

    private static func isStagingName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".tmp") else { return false }
        let core = String(name.dropFirst().dropLast(4))
        return [dataFileName, saltFileName, cutoffFileName].contains { base in
            core == base || core.hasPrefix(base + ".")
        }
    }

    /// Removes `.history.jsonl.<pid>.tmp`, `.salt.<pid>.tmp`, `.cutoff.<pid>.tmp` and similar
    /// staging leftovers from interrupted atomic publications.
    private func removeStagingFiles(directoryFD: Int32) throws {
        let streamFD = dup(directoryFD)
        guard streamFD >= 0 else { throw Failure.io(errno) }
        guard let stream = fdopendir(streamFD) else {
            let code = errno
            close(streamFD)
            throw Failure.io(code)
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw Failure.io(errno) }
                break
            }
            var rawName = entry.pointee.d_name
            let rawNameSize = MemoryLayout.size(ofValue: rawName)
            let name = withUnsafePointer(to: &rawName) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: rawNameSize) {
                    String(cString: $0)
                }
            }
            if Self.isStagingName(name) { names.append(name) }
        }
        for name in names {
            if unlinkat(directoryFD, name, 0) != 0, errno != ENOENT {
                throw Failure.io(errno)
            }
        }
    }

    // MARK: - Salt and key hashing

    private func readSaltIfPresent(directoryFD: Int32) throws -> [UInt8]? {
        let fd = openat(directoryFD, Self.saltFileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.salt
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == uid,
              info.st_mode & 0o7777 == 0o600, StatusDirectory.noExtendedACL(fd) else {
            throw Failure.salt
        }
        guard info.st_size == Self.saltByteCount else { return nil }
        var bytes = [UInt8](repeating: 0, count: Self.saltByteCount)
        var consumed = 0
        while consumed < Self.saltByteCount {
            let count = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress!.advanced(by: consumed), Self.saltByteCount - consumed)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw Failure.salt
            }
            if count == 0 { return nil }
            consumed += count
        }
        return bytes
    }

    private func ensureSaltLocked(directoryFD: Int32) throws -> [UInt8] {
        if let cachedSalt { return cachedSalt }
        if let existing = try readSaltIfPresent(directoryFD: directoryFD) {
            cachedSalt = existing
            return existing
        }
        var rng = SystemRandomNumberGenerator()
        let salt = (0..<Self.saltByteCount).map { _ in UInt8.random(in: 0...255, using: &rng) }
        try publishBytes(Data(salt), name: Self.saltFileName, directoryFD: directoryFD)
        cachedSalt = salt
        return salt
    }

    static func keyHash(salt: [UInt8], instanceID: String, turn: UInt64) -> String {
        var input = Data(salt)
        input.append(contentsOf: Array(instanceID.utf8))
        input.append(0)
        input.append(contentsOf: Array(String(turn).utf8))
        let digest = SHA256.hash(data: input)
        var hex = ""
        hex.reserveCapacity(64)
        for byte in digest {
            hex += String(format: "%02x", byte)
        }
        return hex
    }

    // MARK: - Row encoding, parsing and caps

    struct StoredRow: Codable, Equatable {
        let v: Int
        let endedAtMs: UInt64
        let outcome: HistoryOutcome
        let durationMs: UInt64?
        let outputTokens: UInt64?
        let speed: Double?
        let model: String?
        let project: String?
        let keyHash: String

        enum CodingKeys: String, CodingKey {
            case v
            case endedAtMs = "ended_at_ms"
            case outcome
            case durationMs = "duration_ms"
            case outputTokens = "output_tokens"
            case speed, model, project
            case keyHash = "key_hash"
        }
    }

    struct ParsedFile {
        var rows: [StoredRow] = []
        var needsCompaction = false
    }

    private static func record(from row: StoredRow) -> HistoryRecord {
        HistoryRecord(endedAtMs: row.endedAtMs, outcome: row.outcome,
                      durationMs: row.durationMs, outputTokens: row.outputTokens,
                      speed: row.speed, model: row.model, project: row.project)
    }

    private static func validKeyHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte)
        }
    }

    private static func decodeLine(_ data: Data) -> StoredRow? {
        guard !data.isEmpty, data.count <= maxRowBytes else { return nil }
        guard let row = try? JSONDecoder().decode(StoredRow.self, from: data) else { return nil }
        guard row.v == 1, validKeyHash(row.keyHash) else { return nil }
        return row
    }

    static func parseFile(_ data: Data) -> ParsedFile {
        var parsed = ParsedFile()
        guard !data.isEmpty else { return parsed }
        let bytes = [UInt8](data)
        var start = 0
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x0A {
                if index > start {
                    if let row = decodeLine(Data(bytes[start..<index])) {
                        parsed.rows.append(row)
                    } else {
                        parsed.needsCompaction = true
                    }
                } else {
                    // Blank line.
                    parsed.needsCompaction = true
                }
                start = index + 1
            }
            index += 1
        }
        if start < bytes.count {
            if let row = decodeLine(Data(bytes[start..<bytes.count])) {
                parsed.rows.append(row)
                // Valid JSON missing its terminating newline: accepted, normalized on rewrite.
                parsed.needsCompaction = true
            } else {
                // Partial trailing line from a crash mid-append: skip it.
                parsed.needsCompaction = true
            }
        }
        return parsed
    }

    static func sanitizeRows(_ raw: [StoredRow], nowMs: UInt64,
                             maxTurns: Int = HistoryStore.maxTurns,
                             retentionDays: Int = HistoryStore.retentionDays) -> (rows: [StoredRow], changed: Bool) {
        var changed = false
        var seen = Set<String>()
        var unique: [StoredRow] = []
        for row in raw {
            let key = row.keyHash.lowercased()
            let model = HistorySanitizer.model(row.model)
            let project = HistorySanitizer.project(row.project)
            let speed = HistorySanitizer.speed(row.speed)
            if key != row.keyHash || model != row.model || project != row.project
                || speed != row.speed || row.v != 1 {
                changed = true
            }
            guard seen.insert(key).inserted else {
                changed = true
                continue
            }
            unique.append(StoredRow(v: 1, endedAtMs: row.endedAtMs, outcome: row.outcome,
                                    durationMs: row.durationMs, outputTokens: row.outputTokens,
                                    speed: speed, model: model, project: project, keyHash: key))
        }

        let retentionMs = UInt64(retentionDays) * 86_400_000
        let cutoff: UInt64? = nowMs > retentionMs ? nowMs - retentionMs : nil
        var kept: [StoredRow] = []
        for row in unique {
            if let cutoff, row.endedAtMs < cutoff {
                changed = true
                continue
            }
            kept.append(row)
        }

        if maxTurns >= 0, kept.count > maxTurns {
            changed = true
            let indexed = kept.enumerated().map { (index: $0.offset, row: $0.element) }
            let newest = indexed.sorted { lhs, rhs in
                if lhs.row.endedAtMs != rhs.row.endedAtMs { return lhs.row.endedAtMs > rhs.row.endedAtMs }
                return lhs.index > rhs.index
            }
            let keepIndices = Set(newest.prefix(maxTurns).map(\.index))
            kept = indexed.filter { keepIndices.contains($0.index) }.map(\.row)
        }
        return (kept, changed)
    }

    private static func encodeLine(_ row: StoredRow) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(row), data.count <= maxRowBytes else {
            throw Failure.size
        }
        return data
    }

    private static func encodeRows(_ rows: [StoredRow]) throws -> Data {
        var data = Data()
        for row in rows {
            let line = try encodeLine(row)
            data.append(line)
            data.append(0x0A)
            if data.count > maxFileBytes { throw Failure.size }
        }
        return data
    }
}
