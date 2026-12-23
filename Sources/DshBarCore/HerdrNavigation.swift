import Darwin
import Foundation

/// A Herdr pane, tab and workspace identity resolved from the local `herdr` CLI.
public struct HerdrNavigationPane: Equatable, Sendable {
    public let paneID: String
    public let tabID: String
    public let workspaceID: String?

    public init(paneID: String, tabID: String, workspaceID: String? = nil) {
        self.paneID = paneID
        self.tabID = tabID
        self.workspaceID = workspaceID
    }
}

/// Processes reported by `herdr pane process-info` for one pane.
public struct HerdrProcessInfo: Equatable, Sendable {
    public let paneID: String
    public let processIDs: Set<Int32>

    public init(paneID: String, processIDs: Set<Int32>) {
        self.paneID = paneID
        self.processIDs = processIDs
    }
}

public struct HerdrCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: Data

    public init(exitCode: Int32, stdout: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
    }
}

/// Result of an attempt to navigate Herdr to the pane hosting a session.
public enum HerdrFocusOutcome: Equatable, Sendable {
    case unavailable
    case noMatchingPane
    case focusedPane(HerdrNavigationPane)
    case focusedTab(HerdrNavigationPane)
    case focusFailed(HerdrNavigationPane)

    /// The pane matched to the session, even when every focus command failed. Callers still
    /// know to bring the Herdr client's terminal forward.
    public var matchedPane: HerdrNavigationPane? {
        switch self {
        case .focusedPane(let pane), .focusedTab(let pane), .focusFailed(let pane): return pane
        case .unavailable, .noMatchingPane: return nil
        }
    }
}

/// Resolves the installed Herdr CLI and default local socket without prompting or starting
/// a server. Finder launches DshBar with a minimal PATH, so standard install locations are
/// checked explicitly.
public enum HerdrNavigationLocator {
    public static func socketPath(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path)
        -> String {
        if let override = environment["HERDR_SOCKET_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        return URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".config/herdr/herdr.sock").path
    }

    public static func candidateExecutablePaths(environment: [String: String] = ProcessInfo.processInfo.environment,
                                                homeDirectory: String) -> [String] {
        var candidates: [String] = []
        var seen = Set<String>()
        func append(_ path: String) {
            guard !path.isEmpty, seen.insert(path).inserted else { return }
            candidates.append(path)
        }
        if let override = environment["HERDR_BIN_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            append(override)
        }
        if let path = environment["PATH"] {
            for directory in path.split(separator: ":", omittingEmptySubsequences: true) {
                append("\(directory)/herdr")
            }
        }
        let home = URL(fileURLWithPath: homeDirectory)
        append(home.appendingPathComponent(".local/bin/herdr").path)
        append("/opt/homebrew/bin/herdr")
        append("/usr/local/bin/herdr")
        append(home.appendingPathComponent(".cargo/bin/herdr").path)
        return candidates
    }

    public static func resolveExecutable(environment: [String: String] = ProcessInfo.processInfo.environment,
                                         homeDirectory: String,
                                         isExecutable: (String) -> Bool = {
                                             let fileManager = FileManager.default
                                             var isDirectory: ObjCBool = false
                                             return fileManager.fileExists(atPath: $0, isDirectory: &isDirectory)
                                                 && !isDirectory.boolValue
                                                 && fileManager.isExecutableFile(atPath: $0)
                                         }) -> String? {
        candidateExecutablePaths(environment: environment, homeDirectory: homeDirectory)
            .first(where: isExecutable)
    }

    public static func isUnixSocket(atPath path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFSOCK
    }
}

/// Tolerant decoders for the two read-only Herdr CLI responses used to locate a pane.
/// Unknown fields are ignored; malformed entries are skipped.
public enum HerdrNavigationParser {
    private struct PaneListEnvelope: Decodable {
        struct Result: Decodable { let panes: [Pane]? }
        struct Pane: Decodable {
            let pane_id: String?
            let tab_id: String?
            let workspace_id: String?
        }
        let result: Result?
    }

    private struct ProcessInfoEnvelope: Decodable {
        struct Result: Decodable { let process_info: ProcessInfo? }
        struct ProcessInfo: Decodable {
            let pane_id: String?
            let shell_pid: Int?
            let foreground_processes: [Process]?
        }
        struct Process: Decodable { let pid: Int? }
        let result: Result?
    }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func validPID(_ value: Int?) -> Int32? {
        guard let value, value > 0, let pid = Int32(exactly: value) else { return nil }
        return pid
    }

    public static func panes(from data: Data) -> [HerdrNavigationPane]? {
        guard let response = try? JSONDecoder().decode(PaneListEnvelope.self, from: data),
              let rawPanes = response.result?.panes else { return nil }
        var result: [HerdrNavigationPane] = []
        var seen = Set<String>()
        for pane in rawPanes {
            guard let paneID = clean(pane.pane_id), let tabID = clean(pane.tab_id),
                  seen.insert(paneID).inserted else { continue }
            result.append(HerdrNavigationPane(paneID: paneID, tabID: tabID,
                                              workspaceID: clean(pane.workspace_id)))
        }
        return result
    }

    public static func processInfo(from data: Data, expectedPaneID: String? = nil) -> HerdrProcessInfo? {
        guard let response = try? JSONDecoder().decode(ProcessInfoEnvelope.self, from: data),
              let info = response.result?.process_info,
              let paneID = clean(info.pane_id) else { return nil }
        if let expectedPaneID, expectedPaneID != paneID { return nil }
        var pids = Set<Int32>()
        if let shellPID = validPID(info.shell_pid) { pids.insert(shellPID) }
        for process in info.foreground_processes ?? [] {
            if let pid = validPID(process.pid) { pids.insert(pid) }
        }
        return HerdrProcessInfo(paneID: paneID, processIDs: pids)
    }
}

/// Maps a session host PID to the Herdr pane that contains it. Exact matches win over ancestor
/// matches (for example a host launched through a shell wrapper or tmux inside a Herdr pane).
public enum HerdrPaneMatcher {
    public static func match(pid: Int32, ancestry: [Int32], panes: [HerdrNavigationPane],
                             processInfos: [String: HerdrProcessInfo]) -> HerdrNavigationPane? {
        guard pid > 0 else { return nil }
        let candidates = Set(ancestry).union([pid])
        var ancestorMatch: HerdrNavigationPane?
        for pane in panes {
            guard let info = processInfos[pane.paneID] else { continue }
            if info.processIDs.contains(pid) { return pane }
            if ancestorMatch == nil, !info.processIDs.isDisjoint(with: candidates) {
                ancestorMatch = pane
            }
        }
        return ancestorMatch
    }
}

/// Bounded synchronous process runner and ancestry helpers for the notification click path.
public enum HerdrCommandRunner {
    public static let maximumOutputBytes = 1_048_576
    private static let terminateGraceNanos: UInt64 = 200_000_000
    private static let exitDrainGraceNanos: UInt64 = 300_000_000
    private static let pollIntervalMs: Int32 = 10

    /// Runs a local executable in its own process group with a hard deadline covering both
    /// process exit and pipe EOF. Stdout is drained concurrently and bounded; nil is returned
    /// on launch failure, timeout, oversized output or a descendant holding stdout open after
    /// the direct child exits.
    public static func run(executable: String, arguments: [String], environment: [String: String],
                           timeout: TimeInterval,
                           maximumOutputBytes: Int = maximumOutputBytes) -> HerdrCommandResult? {
        guard timeout.isFinite, timeout > 0, maximumOutputBytes > 0 else { return nil }
        var outFds: [Int32] = [-1, -1]
        guard pipe(&outFds) == 0 else { return nil }
        _ = fcntl(outFds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outFds[1], F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            _ = Darwin.close(outFds[0]); _ = Darwin.close(outFds[1]); return nil
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, outFds[1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else {
            _ = Darwin.close(outFds[0]); _ = Darwin.close(outFds[1]); return nil
        }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            _ = Darwin.close(outFds[0]); _ = Darwin.close(outFds[1]); return nil
        }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
            _ = Darwin.close(outFds[0]); _ = Darwin.close(outFds[1]); return nil
        }

        let argv = [executable] + arguments
        let environmentStrings = environment.map { "\($0.key)=\($0.value)" }
        var pid: pid_t = 0
        let spawnResult: Int32 = withCStringArray(argv) { argvPointer in
            withCStringArray(environmentStrings) { environmentPointer in
                posix_spawn(&pid, executable, &actions, &attributes, argvPointer, environmentPointer)
            }
        }
        _ = Darwin.close(outFds[1])
        guard spawnResult == 0 else {
            _ = Darwin.close(outFds[0])
            return nil
        }
        makeNonBlocking(outFds[0])
        let readFD = outFds[0]

        let started = DispatchTime.now().uptimeNanoseconds
        let timeoutNanos = timeout >= Double(UInt64.max) / 1_000_000_000
            ? UInt64.max : UInt64(timeout * 1_000_000_000)
        let deadline = timeoutNanos >= UInt64.max - started
            ? UInt64.max : started + timeoutNanos
        var stdoutOpen = true
        var childExited = false
        var childStatus: Int32 = 0
        var exitDetectedAt: UInt64?
        var output = Data()
        var readBuffer = [UInt8](repeating: 0, count: 8_192)
        var oversized = false

        func drainOutput() {
            var chunks = 0
            while chunks < 16, stdoutOpen, !oversized {
                let count = readBuffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.read(readFD, base, raw.count)
                }
                if count > 0 {
                    chunks += 1
                    if output.count + count > maximumOutputBytes {
                        oversized = true
                    } else {
                        output.append(contentsOf: readBuffer[0..<count])
                    }
                } else if count == 0 {
                    stdoutOpen = false
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                } else {
                    stdoutOpen = false
                }
            }
        }

        func reapChild(wait: Bool) {
            guard !childExited else { return }
            var status: Int32 = 0
            let options = wait ? 0 : WNOHANG
            let result = waitpid(pid, &status, options)
            if result == pid {
                childExited = true
                childStatus = status
            } else if result < 0, errno == ECHILD {
                childExited = true
            }
        }

        func signalGroup(_ signal: Int32) {
            _ = kill(-pid, signal)
            if !childExited { _ = kill(pid, signal) }
        }

        func terminateAndReap() {
            signalGroup(SIGTERM)
            let graceEnd = DispatchTime.now().uptimeNanoseconds &+ terminateGraceNanos
            while !childExited, DispatchTime.now().uptimeNanoseconds < graceEnd {
                reapChild(wait: false)
                if !childExited { usleep(10_000) }
            }
            // Always kill the whole group after the grace, so descendants that ignored
            // SIGTERM cannot survive even when the direct child exits promptly.
            _ = kill(-pid, SIGKILL)
            if !childExited {
                signalGroup(SIGKILL)
                reapChild(wait: true)
            }
        }

        while true {
            if stdoutOpen { drainOutput() }
            if !childExited { reapChild(wait: false) }
            let now = DispatchTime.now().uptimeNanoseconds
            if childExited, exitDetectedAt == nil { exitDetectedAt = now }

            if oversized {
                terminateAndReap()
                break
            }
            if childExited, !stdoutOpen { break }
            if childExited, stdoutOpen, let exitDetectedAt,
               now >= exitDetectedAt &+ exitDrainGraceNanos {
                // A descendant inherited stdout and kept the pipe open after the child exited.
                signalGroup(SIGKILL)
                _ = Darwin.close(readFD)
                return nil
            }
            if !childExited, now >= deadline {
                terminateAndReap()
                _ = Darwin.close(readFD)
                return nil
            }
            if stdoutOpen {
                var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                _ = poll(&descriptor, 1, pollIntervalMs)
            } else {
                usleep(5_000)
            }
        }
        _ = Darwin.close(readFD)
        if oversized { return nil }
        let signal = childStatus & 0x7f
        let exitCode: Int32 = signal == 0 ? (childStatus >> 8) & 0xff : 128 + signal
        return HerdrCommandResult(exitCode: exitCode, stdout: output)
    }

    private static func makeNonBlocking(_ descriptor: Int32) {
        let flags = fcntl(descriptor, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }
    }

    private static func withCStringArray<T>(_ strings: [String],
                                            _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> T) -> T {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer {
            for pointer in pointers {
                if let pointer { free(pointer) }
            }
        }
        return pointers.withUnsafeBufferPointer { buffer in body(buffer.baseAddress!) }
    }
}

public enum ProcessAncestry {
    /// Parent PID (0 excluded) via sysctl, which also sees processes such as `login` that
    /// proc_pidinfo may refuse.
    public static func parent(of pid: Int32) -> Int32? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let result = withUnsafeMutableBytes(of: &info) { raw -> Int32 in
            sysctl(&mib, u_int(mib.count), raw.baseAddress, &size, nil, 0)
        }
        guard result == 0, size == MemoryLayout<kinfo_proc>.size,
              Int32(info.kp_proc.p_pid) == pid else { return nil }
        let ppid = Int32(info.kp_eproc.e_ppid)
        return ppid > 0 && ppid != pid ? ppid : nil
    }

    /// The PID followed by its parents, bounded and cycle-safe.
    public static func chain(from pid: Int32, limit: Int = 64) -> [Int32] {
        guard pid > 0, limit > 0 else { return [] }
        var result: [Int32] = []
        var current = pid
        var seen = Set<Int32>()
        while result.count < limit, current > 0, seen.insert(current).inserted {
            result.append(current)
            guard let next = parent(of: current), next > 1 else { break }
            current = next
        }
        return result
    }

    public static func allPIDs() -> [Int32] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var infos = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 1)
        size = infos.count * stride
        let result = infos.withUnsafeMutableBytes { raw -> Int32 in
            sysctl(&mib, u_int(mib.count), raw.baseAddress, &size, nil, 0)
        }
        guard result == 0 else { return [] }
        let count = min(size / stride, infos.count)
        var pids: [Int32] = []
        pids.reserveCapacity(count)
        for index in 0..<count {
            let pid = Int32(infos[index].kp_proc.p_pid)
            if pid > 0 { pids.append(pid) }
        }
        return pids
    }

    public static func executablePath(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}

/// Drives the installed Herdr CLI to focus the pane hosting a session. All read/write paths
/// are local process execution; no network APIs are used and no input is sent to any terminal.
public final class HerdrSessionNavigator {
    public typealias AncestryProvider = (Int32) -> [Int32]
    public typealias CommandRunner = (_ executable: String, _ arguments: [String],
                                      _ environment: [String: String], _ timeout: TimeInterval)
        -> HerdrCommandResult?

    private let environment: [String: String]
    private let homeDirectory: String
    private let isExecutable: (String) -> Bool
    private let socketAvailable: (String) -> Bool
    private let ancestry: AncestryProvider
    private let runner: CommandRunner
    private let commandTimeout: TimeInterval
    private let overallTimeout: TimeInterval

    public init(environment: [String: String] = ProcessInfo.processInfo.environment,
                homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
                isExecutable: @escaping (String) -> Bool = {
                    let fileManager = FileManager.default
                    var isDirectory: ObjCBool = false
                    return fileManager.fileExists(atPath: $0, isDirectory: &isDirectory)
                        && !isDirectory.boolValue && fileManager.isExecutableFile(atPath: $0)
                },
                socketAvailable: @escaping (String) -> Bool = {
                    HerdrNavigationLocator.isUnixSocket(atPath: $0)
                },
                ancestry: @escaping AncestryProvider = { ProcessAncestry.chain(from: $0) },
                runner: @escaping CommandRunner = {
                    HerdrCommandRunner.run(executable: $0, arguments: $1,
                                           environment: $2, timeout: $3)
                },
                commandTimeout: TimeInterval = 1.5,
                overallTimeout: TimeInterval = 4.0) {
        self.environment = environment
        self.homeDirectory = homeDirectory
        self.isExecutable = isExecutable
        self.socketAvailable = socketAvailable
        self.ancestry = ancestry
        self.runner = runner
        self.commandTimeout = commandTimeout
        self.overallTimeout = overallTimeout
    }

    public func focus(pid: Int32) -> HerdrFocusOutcome {
        guard pid > 0 else { return .noMatchingPane }
        let socket = HerdrNavigationLocator.socketPath(environment: environment,
                                                       homeDirectory: homeDirectory)
        guard socketAvailable(socket),
              let executable = HerdrNavigationLocator.resolveExecutable(
                  environment: environment, homeDirectory: homeDirectory,
                  isExecutable: isExecutable) else { return .unavailable }
        let commandEnvironment: [String: String] = {
            var environment = ["HOME": homeDirectory,
                               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                               "HERDR_SOCKET_PATH": socket]
            if let tmp = self.environment["TMPDIR"], !tmp.isEmpty {
                environment["TMPDIR"] = tmp
            }
            return environment
        }()
        let started = DispatchTime.now().uptimeNanoseconds
        guard let list = run(executable, ["pane", "list"], commandEnvironment, started: started),
              list.exitCode == 0 else { return .unavailable }
        guard let panes = HerdrNavigationParser.panes(from: list.stdout) else { return .unavailable }
        guard !panes.isEmpty else { return .noMatchingPane }

        var processInfos: [String: HerdrProcessInfo] = [:]
        for pane in panes {
            guard let result = run(executable,
                                   ["pane", "process-info", "--pane", pane.paneID],
                                   commandEnvironment, started: started),
                  result.exitCode == 0,
                  let info = HerdrNavigationParser.processInfo(from: result.stdout,
                                                               expectedPaneID: pane.paneID) else {
                continue
            }
            processInfos[pane.paneID] = info
            if info.processIDs.contains(pid) { break }
        }
        guard let pane = HerdrPaneMatcher.match(pid: pid, ancestry: ancestry(pid),
                                                panes: panes, processInfos: processInfos) else {
            return .noMatchingPane
        }

        if runFocus(executable, arguments: ["agent", "focus", pane.paneID],
                    environment: commandEnvironment, started: started) {
            return .focusedPane(pane)
        }
        // Unknown/custom agents cannot use agent focus; fall back to the tab (and workspace).
        if let workspaceID = pane.workspaceID {
            _ = runFocus(executable, arguments: ["workspace", "focus", workspaceID],
                         environment: commandEnvironment, started: started)
        }
        if runFocus(executable, arguments: ["tab", "focus", pane.tabID],
                    environment: commandEnvironment, started: started) {
            return .focusedTab(pane)
        }
        return .focusFailed(pane)
    }

    private func run(_ executable: String, _ arguments: [String],
                     _ environment: [String: String], started: UInt64) -> HerdrCommandResult? {
        let budget = overallTimeout.isFinite && overallTimeout > 0 ? overallTimeout : 4.0
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000_000
        let remaining = budget - elapsed
        guard remaining > 0, commandTimeout.isFinite, commandTimeout > 0 else { return nil }
        return runner(executable, arguments, environment, min(commandTimeout, remaining))
    }

    private func runFocus(_ executable: String, arguments: [String],
                          environment: [String: String], started: UInt64) -> Bool {
        guard let result = run(executable, arguments, environment, started: started) else {
            return false
        }
        return result.exitCode == 0
    }
}
