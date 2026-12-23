import Darwin
import Foundation
import DshBarCore

// Claude Code statusLine companion.
//
// `dshbar-status-writer claude-statusline` reads Claude's statusLine JSON on
// stdin, extracts only session_id and the numeric context_window fields
// total_input_tokens/context_window_size, computes the honest current-session
// percentage (total_input_tokens * 100 / context_window_size), and merges only
// context_percent into an existing v2 record (plus source "claude-code" when
// missing) under the StatusStore directory lock. It never creates a record for
// an unknown session and never modifies state/outcome/turn/timing/metric/
// identity fields. Every failure is silent and exits 0.
//
// With `--wrap --state PATH`, it also runs the user's recorded original
// statusLine command as a child (`/bin/sh -c`) with the same stdin bytes and
// inherited environment, forwarding stdout/stderr byte-identically and
// returning the child's exit status. Stdin is streamed to a private 0600
// temporary file (never held in memory beyond the 8 MiB parse cap) and passed
// to the child as its stdin; stdout/stderr are inherited directly so output
// streams unchanged and a child that ignores stdin cannot deadlock the parent.
// The temporary file is unlinked before any payload is written, so a killed helper
// cannot leave it behind. If stdin exceeds the
// parse cap, publishing fails closed (no context update) while wrap mode still
// runs the original command with the full byte-identical input. This child
// process is the documented exception to the hook producer's no-children
// privacy rule: the helper never reads or logs the inherited environment or
// statusLine payload.

private let statuslineChunkBytes = 64 * 1024
private let statuslineStdinCap = 8 * 1024 * 1024
let claudeStatuslineStateCap = 1024 * 1024
private struct StatuslineNoChange: Error {}

/// Reads statusline stdin for non-wrap/replace publishing, bounded to the
/// documented 8 MiB cap. Returns nil silently on overflow or read errors.
private func readStatuslineStdinCapped() -> Data? {
    var data = Data()
    data.reserveCapacity(16 * 1024)
    var buffer = [UInt8](repeating: 0, count: statuslineChunkBytes)
    while true {
        let count = buffer.withUnsafeMutableBytes { raw in
            Darwin.read(0, raw.baseAddress, raw.count)
        }
        if count == 0 { return data }
        if count < 0 {
            if errno == EINTR { continue }
            return nil
        }
        if data.count + count > statuslineStdinCap { return nil }
        data.append(contentsOf: buffer[0..<count])
    }
}

private func statuslineTempDirectory() -> String {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    let length = buffer.withUnsafeMutableBufferPointer { pointer in
        confstr(_CS_DARWIN_USER_TEMP_DIR, pointer.baseAddress, pointer.count)
    }
    if length > 1 {
        let path = String(cString: buffer)
        if !path.isEmpty { return path }
    }
    return "/tmp"
}

/// Returns a read-write descriptor for an already unlinked 0600 file. Claude Code may kill
/// the helper at any point, so the payload must never be reachable by a path.
private func createStatuslineTempFile() -> Int32? {
    let directory = statuslineTempDirectory()
    let template = (directory.hasSuffix("/") ? directory : directory + "/")
        + "dshbar-statusline.XXXXXX"
    var buffer = Array(template.utf8CString)
    let fd = buffer.withUnsafeMutableBufferPointer { pointer -> Int32 in
        guard let base = pointer.baseAddress else { return -1 }
        return mkstemp(base)
    }
    guard fd >= 0 else { return nil }
    let path = String(cString: buffer)
    guard unlink(path) == 0, fchmod(fd, 0o600) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
        close(fd)
        return nil
    }
    return fd
}

private enum StatuslineSpoolResult {
    case success(fd: Int32, parseData: Data?)
    case unavailable
    case failed
}

/// Streams all of stdin to a private 0600 temp file while retaining at most the
/// 8 MiB parse window in memory. `parseData` is nil when the input exceeded the
/// parse cap (the temp file still holds the complete byte-identical input).
private func spoolStatuslineStdinToTempFile() -> StatuslineSpoolResult {
    guard let temp = createStatuslineTempFile() else { return .unavailable }
    var parseData = Data()
    parseData.reserveCapacity(16 * 1024)
    var parseOverflow = false
    var failed = false
    var buffer = [UInt8](repeating: 0, count: statuslineChunkBytes)
    loop: while true {
        let count = buffer.withUnsafeMutableBytes { raw in
            Darwin.read(0, raw.baseAddress, raw.count)
        }
        if count == 0 { break }
        if count < 0 {
            if errno == EINTR { continue }
            failed = true
            break
        }
        var offset = 0
        while offset < count {
            let written = buffer.withUnsafeBytes { raw in
                Darwin.write(temp, raw.baseAddress!.advanced(by: offset), count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                failed = true
                break loop
            }
            if written == 0 {
                failed = true
                break loop
            }
            offset += written
        }
        if !parseOverflow {
            if parseData.count + count > statuslineStdinCap {
                parseOverflow = true
                parseData.removeAll(keepingCapacity: false)
            } else {
                parseData.append(contentsOf: buffer[0..<count])
            }
        }
    }
    if failed || lseek(temp, 0, SEEK_SET) != 0 {
        close(temp)
        return .failed
    }
    return .success(fd: temp, parseData: parseOverflow ? nil : parseData)
}

/// Reads the statusline state file only when it is a regular, non-symlink file
/// within the 1 MiB state cap. Any mismatch is ignored silently.
private func readStatuslineStateFile(_ path: String) -> Data? {
    var info = stat()
    guard lstat(path, &info) == 0,
          info.st_mode & S_IFMT == S_IFREG,
          info.st_size >= 0, info.st_size <= off_t(claudeStatuslineStateCap) else { return nil }
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var opened = stat()
    guard fstat(fd, &opened) == 0,
          opened.st_mode & S_IFMT == S_IFREG,
          opened.st_size >= 0, opened.st_size <= off_t(claudeStatuslineStateCap) else { return nil }
    var data = Data()
    data.reserveCapacity(min(Int(opened.st_size), 64 * 1024))
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
        let remaining = claudeStatuslineStateCap + 1 - data.count
        if remaining <= 0 { return nil }
        let want = min(buffer.count, remaining)
        let count = buffer.withUnsafeMutableBytes { raw in
            Darwin.read(fd, raw.baseAddress, want)
        }
        if count == 0 { break }
        if count < 0 {
            if errno == EINTR { continue }
            return nil
        }
        data.append(contentsOf: buffer[0..<count])
    }
    guard data.count <= claudeStatuslineStateCap else { return nil }
    return data
}

private func statuslineNumber(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber else { return nil }
    let type = String(cString: number.objCType)
    if type == "c" || type == "B" { return nil }
    let double = number.doubleValue
    return double.isFinite ? double : nil
}

/// Honest current-session figure: total_input_tokens * 100 / context_window_size.
/// `used_percentage` is deliberately never read (>= 2.1.336 reports a percentage
/// of the auto-compact window, not of the context window denominator).
private func statuslineContextPercent(_ payload: [String: Any]) -> Double? {
    guard let window = payload["context_window"] as? [String: Any],
          let total = statuslineNumber(window["total_input_tokens"]),
          let size = statuslineNumber(window["context_window_size"]),
          total >= 0, size > 0 else { return nil }
    let percent = total * 100.0 / size
    return percent.isFinite && percent >= 0 ? percent : nil
}

private enum StatuslineIdentity {
    case resolved(ProcessIdentity)
    case absent
    case rejected
}

private func statuslineIdentity() -> StatuslineIdentity {
    if let raw = getenv("CLAUDE_PID") {
        let text = String(cString: raw)
        if !text.isEmpty {
            guard text.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  let pid = Int32(text), pid > 1,
                  let identity = resolveHost(kind: "claude", claimed: pid) else {
                return .rejected
            }
            return .resolved(identity)
        }
    }
    return .absent
}

/// CLAUDE_PID is documented for hooks, so a statusLine invocation may not have it.
/// Without a claim, find an existing record with this session key whose filename
/// identity is literally a live ancestor of this helper (verified birth identity).
/// Matching the record rather than an executable name keeps the update when some other
/// `claude` process sits between the helper and the session that owns the record. This
/// never creates a record or accepts a non-ancestor identity.
private func statuslineAncestorRecordName(key: String, store: StatusStore) -> RecordName? {
    guard let directory = opendir(store.path) else { return nil }
    defer { closedir(directory) }
    var names = Set<String>()
    while let entry = readdir(directory) {
        let length = Int(entry.pointee.d_namlen)
        guard let name = withUnsafeBytes(of: &entry.pointee.d_name, {
            String(bytes: $0.prefix(length), encoding: .utf8)
        }), name.hasSuffix(".json") else { continue }
        names.insert(name)
    }
    for ancestor in ancestry() {
        guard let candidate = RecordName(identity: ancestor.identity, key: key),
              names.contains(candidate.fileName) else { continue }
        return candidate
    }
    return nil
}

private func publishStatuslineContext(_ stdinData: Data) {
    guard stdinData.count <= statuslineStdinCap,
          let parsed = try? JSONSerialization.jsonObject(with: stdinData, options: []),
          let payload = parsed as? [String: Any],
          let sessionID = payload["session_id"] as? String, !sessionID.isEmpty,
          let percent = statuslineContextPercent(payload) else { return }
    let key = claudeRecordKey(sessionID)
    let store = claudeStore()
    let name: RecordName?
    switch statuslineIdentity() {
    case .resolved(let identity):
        name = RecordName(identity: identity, key: key)
    case .rejected:
        return
    case .absent:
        name = statuslineAncestorRecordName(key: key, store: store)
    }
    guard let name else { return }
    do {
        // Read without creating the directory; a missing record is a no-op so a
        // statusLine-only setup never fabricates an empty session.
        guard try store.read(name.fileName) != nil else { return }
        try store.update(name.fileName) { priorBytes in
            guard let priorBytes,
                  let object = try? JSONSerialization.jsonObject(with: Data(priorBytes), options: []),
                  var dict = object as? [String: Any] else { throw StatuslineNoChange() }
            let sourcePresent = (dict["source"] as? String).map { !$0.isEmpty } ?? false
            if let existing = dict["context_percent"] as? NSNumber {
                let type = String(cString: existing.objCType)
                if type != "c" && type != "B" && existing.doubleValue == percent && sourcePresent {
                    throw StatuslineNoChange()
                }
            }
            dict["context_percent"] = NSNumber(value: percent)
            if !sourcePresent { dict["source"] = "claude-code" }
            guard JSONSerialization.isValidJSONObject(dict),
                  let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else {
                throw StatuslineNoChange()
            }
            return Array(data)
        }
    } catch {
        // Fail closed silently; the statusline output (if wrapped) still runs.
    }
}

private func statuslineOriginalCommand(statePath: String) -> String? {
    guard let data = readStatuslineStateFile(statePath),
          let object = try? JSONSerialization.jsonObject(with: data, options: []),
          let dict = object as? [String: Any],
          (dict["present"] as? Bool) == true,
          let original = dict["original"] as? [String: Any],
          let command = original["command"] as? String,
          !command.isEmpty else { return nil }
    return command
}

private func runStatuslineOriginal(_ command: String, stdin: Int32) -> Int32? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    let input = FileHandle(fileDescriptor: stdin, closeOnDealloc: false)
    defer { close(stdin) }
    process.standardInput = input
    process.standardOutput = FileHandle.standardOutput
    process.standardError = FileHandle.standardError
    do {
        try process.run()
    } catch {
        return nil
    }
    process.waitUntilExit()
    return process.terminationStatus
}

private func runStatuslineOriginalInherited(_ command: String) -> Int32? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    do {
        try process.run()
    } catch {
        return nil
    }
    process.waitUntilExit()
    return process.terminationStatus
}

func runClaudeStatuslineMode(_ arguments: [String]) -> Never {
    signal(SIGPIPE, SIG_IGN)
    var wrap = false
    var statePath: String?
    var index = 2
    while index < arguments.count {
        switch arguments[index] {
        case "--wrap":
            wrap = true
            index += 1
        case "--state":
            if index + 1 < arguments.count {
                statePath = arguments[index + 1]
                index += 2
            } else {
                index += 1
            }
        default:
            index += 1
        }
    }
    if wrap, let statePath, let command = statuslineOriginalCommand(statePath: statePath) {
        switch spoolStatuslineStdinToTempFile() {
        case .success(let input, let parseData):
            if let parseData { publishStatuslineContext(parseData) }
            let status = runStatuslineOriginal(command, stdin: input)
            if let status { exit(status) }
            exit(0)
        case .unavailable:
            // Temp file could not be created before consuming stdin: preserve
            // the original command with inherited stdin and skip publishing.
            if let status = runStatuslineOriginalInherited(command) { exit(status) }
            exit(0)
        case .failed:
            // Stdin spool I/O failure: fail closed silently rather than forward
            // a truncated payload or publish from partial input.
            exit(0)
        }
    }
    if let stdinData = readStatuslineStdinCapped() {
        publishStatuslineContext(stdinData)
    }
    exit(0)
}
