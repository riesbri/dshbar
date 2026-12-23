import Darwin
import Foundation
import DshBarCore

// Hook producers (Claude Code, Codex) are descendants of the host process, sometimes through a
// shell, and stateless per invocation. They publish under the identity of a kernel-attested
// ancestor instead of the helper's direct parent, and keep their own state in the prior record.

private let maxAncestors = 6
private let hookKinds: Set<String> = ["claude", "codex"]

struct Ancestor {
    let identity: ProcessIdentity
    let executableBasename: String?
    let executablePath: String?
}

struct HookFailure: Error {}

func processInfo(pid: Int32) -> (identity: ProcessIdentity, ppid: Int32)? {
    guard pid > 0 else { return nil }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
          info.pbi_pid == UInt32(pid), info.pbi_status != UInt32(SZOMB),
          let ppid = Int32(exactly: info.pbi_ppid) else { return nil }
    let identity = ProcessIdentity(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    return (identity, ppid)
}

func executablePath(pid: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: 4_096)
    let length = buffer.withUnsafeMutableBytes { raw in
        proc_pidpath(pid, raw.baseAddress, UInt32(raw.count))
    }
    guard length > 0 else { return nil }
    let bytes = buffer.prefix(Int(length)).prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    let path = String(decoding: bytes, as: UTF8.self)
    return path.isEmpty ? nil : path
}

/// Live ancestors from parent (depth 1) to at most six levels up.
func ancestry() -> [Ancestor] {
    guard var current = processInfo(pid: getpid())?.ppid else { return [] }
    var result: [Ancestor] = []
    for _ in 0..<maxAncestors {
        guard current > 1, let info = processInfo(pid: current) else { break }
        let path = executablePath(pid: current)
        let basename = path?.split(separator: "/").last.map(String.init)
        result.append(Ancestor(identity: info.identity, executableBasename: basename, executablePath: path))
        current = info.ppid
    }
    return result
}

/// Resolves the host identity: the claimed PID must be a live ancestor other than the helper
/// itself; without a claim the nearest ancestor whose executable basename matches the kind wins.
func resolveHost(kind: String, claimed: Int32?) -> ProcessIdentity? {
    let chain = ancestry()
    if let claimed {
        return chain.first(where: { $0.identity.pid == claimed })?.identity
    }
    return chain.first(where: { $0.executableBasename == kind })?.identity
}

private func makeStore() -> StatusStore {
    getenv("DSHBAR_STATUS_DIR").map { StatusStore(path: String(cString: $0)) } ?? StatusStore()
}

private func readStdin() -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: StatusDirectory.maxBytes + 1)
    var count = 0
    while count < bytes.count {
        let read = bytes.withUnsafeMutableBytes { Darwin.read(0, $0.baseAddress!.advanced(by: count), $0.count - count) }
        if read == 0 { break }
        if read < 0 {
            if errno == EINTR { continue }
            exit(1)
        }
        count += read
    }
    return Array(bytes.prefix(count))
}

private func writeStdout(_ bytes: [UInt8]) {
    var offset = 0
    while offset < bytes.count {
        let count = bytes.withUnsafeBytes { Darwin.write(1, $0.baseAddress!.advanced(by: offset), bytes.count - offset) }
        if count < 0 {
            if errno == EINTR { continue }
            exit(1)
        }
        offset += count
    }
}

private struct RevisionProbe: Decodable {
    let revision: UInt64?
}

private func priorRevision(_ prior: [UInt8]?) -> UInt64 {
    guard let prior, let probe = try? JSONDecoder().decode(RevisionProbe.self, from: Data(prior)) else { return 0 }
    return probe.revision ?? 0
}

func stampedBody(_ body: [String: Any], prior: [UInt8]?, identity: ProcessIdentity,
                 name: RecordName, observedUptimeMs: UInt64? = nil) throws -> [UInt8] {
    let (revision, overflow) = priorRevision(prior).addingReportingOverflow(1)
    guard !overflow else { throw HookFailure() }
    var object = body
    object["pid"] = NSNumber(value: Int(identity.pid))
    object["process_start_sec"] = NSNumber(value: identity.seconds)
    object["process_start_usec"] = NSNumber(value: identity.microseconds)
    object["instance_id"] = name.instanceID
    object["observed_uptime_ms"] = NSNumber(value: observedUptimeMs ?? clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000)
    object["revision"] = NSNumber(value: revision)
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: []) else {
        throw HookFailure()
    }
    return Array(data)
}

func runHookMode(_ arguments: [String]) -> Never {
    let mode = arguments[1]
    switch mode {
    case "hook-read":
        guard arguments.count == 4 else { exit(2) }
        let kind = arguments[2], key = arguments[3]
        guard hookKinds.contains(kind), RecordName.validKey(key) else { exit(2) }
        guard let identity = resolveHost(kind: kind, claimed: nil),
              let name = RecordName(identity: identity, key: key) else { exit(3) }
        do {
            if let bytes = try makeStore().read(name.fileName) { writeStdout(bytes) }
        } catch {
            exit(1)
        }
        exit(0)
    case "hook-write", "hook-remove":
        guard arguments.count == 4 || arguments.count == 5 else { exit(2) }
        let kind = arguments[2], key = arguments[3]
        guard hookKinds.contains(kind), RecordName.validKey(key) else { exit(2) }
        var claimed: Int32?
        if arguments.count == 5 {
            guard let pid = Int32(arguments[4]), pid > 1 else { exit(2) }
            claimed = pid
        }
        guard let identity = resolveHost(kind: kind, claimed: claimed) else {
            // Rejecting a non-ancestor claim is argument validation; an unresolved basename
            // fallback is a failed identity lookup.
            exit(claimed == nil ? 3 : 2)
        }
        guard let name = RecordName(identity: identity, key: key) else { exit(2) }
        if mode == "hook-remove" {
            do {
                try makeStore().remove([name.fileName])
            } catch {
                exit(1)
            }
            exit(0)
        }
        let input = readStdin()
        guard input.count <= StatusDirectory.maxBytes,
              let object = try? JSONSerialization.jsonObject(with: Data(input), options: []),
              let body = object as? [String: Any] else { exit(1) }
        do {
            try makeStore().update(name.fileName) { prior in
                try stampedBody(body, prior: prior, identity: identity, name: name)
            }
        } catch {
            exit(1)
        }
        exit(0)
    default:
        exit(2)
    }
}
