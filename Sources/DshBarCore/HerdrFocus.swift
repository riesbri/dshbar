import Foundation

/// The focused Herdr pane plus the OS processes currently in its foreground process group.
/// Herdr's session snapshot has pane/tab IDs but no PIDs, so the PID list comes from a second
/// `pane.process-info` query for the focused pane.
public struct HerdrFocusedPane: Equatable, Sendable {
    public let paneID: String
    public let tabID: String?
    public let foregroundPIDs: [Int32]

    public init(paneID: String, tabID: String? = nil, foregroundPIDs: [Int32] = []) {
        self.paneID = paneID
        self.tabID = tabID
        self.foregroundPIDs = foregroundPIDs
    }
}

/// Tolerant decoders for the two read-only Herdr CLI responses consumed by focus tracking.
/// Only the focused pane identity and foreground PIDs are read; pane output, terminal titles,
/// commands and arguments are never retained.
public enum HerdrFocusParser {
    private struct SnapshotEnvelope: Decodable {
        struct Result: Decodable { let snapshot: Snapshot? }
        struct Snapshot: Decodable {
            let focused_pane_id: String?
            let focused_tab_id: String?
            let panes: [Pane]?
        }
        struct Pane: Decodable {
            let pane_id: String?
            let tab_id: String?
            let focused: Bool?
        }
        let result: Result?
    }

    private struct ProcessInfoEnvelope: Decodable {
        struct Result: Decodable { let process_info: ProcessInfo? }
        struct ProcessInfo: Decodable {
            let pane_id: String?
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

    /// Reads `result.snapshot.focused_pane_id`. If that field is absent, falls back to a focused
    /// pane in the focused tab so an older compatible server still resolves. Returns nil for
    /// error responses, malformed JSON, or a snapshot with no focused pane.
    public static func focusedPane(fromSnapshot data: Data) -> HerdrFocusedPane? {
        guard let snapshot = try? JSONDecoder().decode(SnapshotEnvelope.self, from: data)
            .result?.snapshot else { return nil }
        let focusedTabID = clean(snapshot.focused_tab_id)
        let panes = snapshot.panes ?? []

        var paneID = clean(snapshot.focused_pane_id)
        var paneTabID: String?
        if let currentID = paneID {
            paneTabID = clean(panes.first(where: { clean($0.pane_id) == currentID })?.tab_id)
        }
        if paneID == nil {
            let focusedPanes = panes.filter { $0.focused == true }
            let preferred = focusedPanes.first(where: {
                focusedTabID == nil || clean($0.tab_id) == focusedTabID
            }) ?? focusedPanes.first ?? panes.first(where: {
                focusedTabID != nil && clean($0.tab_id) == focusedTabID
            })
            paneID = clean(preferred?.pane_id)
            paneTabID = clean(preferred?.tab_id)
        }
        guard let paneID else { return nil }

        let tabID = focusedTabID ?? paneTabID
        return HerdrFocusedPane(paneID: paneID, tabID: tabID)
    }

    /// Reads the foreground process IDs from a `pane.process-info` response. A response
    /// for a different pane is rejected; PIDs are positive, deduplicated and sorted.
    public static func foregroundPIDs(fromProcessInfo data: Data,
                                      expectedPaneID: String? = nil) -> [Int32]? {
        guard let info = try? JSONDecoder().decode(ProcessInfoEnvelope.self, from: data)
            .result?.process_info else { return nil }
        if let expectedPaneID, let returned = clean(info.pane_id), returned != expectedPaneID {
            return nil
        }
        var seen = Set<Int32>()
        for process in info.foreground_processes ?? [] {
            guard let raw = process.pid, raw > 0, let pid = Int32(exactly: raw) else { continue }
            seen.insert(pid)
        }
        return seen.sorted()
    }
}

/// Maps Herdr's focused pane processes to a live DshBar session. Matching is by exact process
/// ID because project names and working directories can be identical across tabs. If a PID is
/// shared by several records (one host with multiple roots) or several records match, the
/// mapping is ambiguous and selection falls back to the normal automatic tiers.
public enum HerdrFocusResolver {
    public static func sessionID(foregroundPIDs: [Int32], snapshots: [Snapshot]) -> String? {
        guard !foregroundPIDs.isEmpty, !snapshots.isEmpty else { return nil }
        let pids = Set(foregroundPIDs)
        let matches = Set(snapshots.lazy.filter { pids.contains($0.pid) }.map(\.id))
        return matches.count == 1 ? matches.first : nil
    }
}

/// Locates and invokes the installed `herdr` CLI. The CLI is Herdr's documented public API
/// surface, so this stays decoupled from its private socket protocol/version. It reuses the
/// shared local Herdr locator and bounded process runner added for session navigation.
public final class HerdrCLIClient {
    public static let snapshotOutputLimit = 1_048_576
    public static let processInfoOutputLimit = 262_144

    private let environment: [String: String]
    private let homeDirectory: String
    private let fileManager: FileManager
    private let executablePathOverride: String?
    private let socketPathOverride: String?
    private let checksSocket: Bool
    private let socketAvailable: (String) -> Bool

    public init(environment: [String: String] = ProcessInfo.processInfo.environment,
                homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
                fileManager: FileManager = .default,
                executablePath: String? = nil,
                socketPath: String? = nil,
                checkSocket: Bool = true,
                socketAvailable: @escaping (String) -> Bool = {
                    HerdrNavigationLocator.isUnixSocket(atPath: $0)
                }) {
        self.environment = environment
        self.homeDirectory = homeDirectory
        self.fileManager = fileManager
        self.executablePathOverride = executablePath
        self.socketPathOverride = socketPath
        self.checksSocket = checkSocket
        self.socketAvailable = socketAvailable
    }

    /// Default Herdr API socket path. Checking it avoids spawning the CLI (which may launch a
    /// server when none is running) when Herdr is not active on this Mac.
    public static func socketPath(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path)
        -> String {
        HerdrNavigationLocator.socketPath(environment: environment, homeDirectory: homeDirectory)
    }

    /// Finds `herdr` even when DshBar was started by Finder with the minimal launchd PATH.
    public static func executablePath(environment: [String: String] = ProcessInfo.processInfo.environment,
                                      homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
                                      fileManager: FileManager = .default) -> String? {
        executablePath(environment: environment, homeDirectory: homeDirectory) { path in
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: path, isDirectory: &isDirectory)
                && !isDirectory.boolValue && fileManager.isExecutableFile(atPath: path)
        }
    }

    static func executablePath(environment: [String: String], homeDirectory: String,
                               isExecutable: (String) -> Bool) -> String? {
        HerdrNavigationLocator.resolveExecutable(environment: environment,
                                                 homeDirectory: homeDirectory,
                                                 isExecutable: isExecutable)
    }

    /// Runs the two bounded, read-only queries for the focused pane. Returns nil on any
    /// missing binary/socket, timeout, non-zero exit, oversize output, malformed response or
    /// missing fields; callers then use normal automatic selection.
    public func fetchFocusedPane(timeout: TimeInterval = 0.5) -> HerdrFocusedPane? {
        let socket = socketPathOverride ?? Self.socketPath(environment: environment,
                                                           homeDirectory: homeDirectory)
        if checksSocket, !socketAvailable(socket) { return nil }
        guard let executable = executablePathOverride
            ?? Self.executablePath(environment: environment, homeDirectory: homeDirectory,
                                   fileManager: fileManager) else { return nil }
        guard timeout.isFinite, timeout > 0 else { return nil }
        let started = Snapshot.monotonicMilliseconds()
        let timeoutMs = UInt64(min(timeout * 1_000, Double(UInt64.max / 2)))
        func remainingSeconds() -> TimeInterval {
            let elapsed = Snapshot.monotonicMilliseconds() &- started
            guard elapsed < timeoutMs else { return 0 }
            return Double(timeoutMs - elapsed) / 1_000
        }
        var commandEnvironment: [String: String] = [
            "HOME": homeDirectory,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HERDR_SOCKET_PATH": socket,
        ]
        if let tmp = environment["TMPDIR"], !tmp.isEmpty {
            commandEnvironment["TMPDIR"] = tmp
        }
        func run(_ arguments: [String], limit: Int) -> Data? {
            let budget = remainingSeconds()
            guard budget > 0,
                  let result = HerdrCommandRunner.run(executable: executable, arguments: arguments,
                                                      environment: commandEnvironment,
                                                      timeout: budget,
                                                      maximumOutputBytes: limit),
                  result.exitCode == 0 else { return nil }
            return result.stdout
        }
        guard let snapshotData = run(["api", "snapshot"], limit: Self.snapshotOutputLimit),
              let pane = HerdrFocusParser.focusedPane(fromSnapshot: snapshotData),
              let processData = run(["pane", "process-info", "--pane", pane.paneID],
                                    limit: Self.processInfoOutputLimit),
              let pids = HerdrFocusParser.foregroundPIDs(fromProcessInfo: processData,
                                                         expectedPaneID: pane.paneID) else { return nil }
        return HerdrFocusedPane(paneID: pane.paneID, tabID: pane.tabID,
                                foregroundPIDs: pids)
    }
}
