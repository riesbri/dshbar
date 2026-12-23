import Darwin
import Foundation

/// Resolved absolute paths used by both detection and the bundled installer. Passing these
/// explicitly with `--settings` / `--support-dir` keeps detection and installation on the same
/// targets even when environment overrides use `~`.
public struct ClaudeCodePaths: Equatable, Sendable {
    public let settingsPath: String
    public let supportDirectory: String
    public let stableHelperPath: String
    public let bundledHelperPath: String
}

public enum ClaudeCodeAvailability: Equatable, Sendable {
    case notInstalled
    case unsupported(version: String)
    case supported(version: String, claudePath: String)
}

/// Detection result: CLI availability and version are independent from the installed hook
/// state, so cleanup stays available if Claude Code disappears or is downgraded.
public struct ClaudeCodeStatus: Equatable, Sendable {
    public let availability: ClaudeCodeAvailability
    public let paths: ClaudeCodePaths
    /// All 13 canonical events have the exact canonical handler in a group without a matcher.
    public let hooksInstalled: Bool
    /// At least one DshBar-owned handler remains in settings.json (Disconnect stays offered).
    public let dshbarHooksPresent: Bool
    public let helperUpToDate: Bool

    public var canDisconnect: Bool { dshbarHooksPresent }

}

public enum ClaudeCodeIntegration {
    public static let minimumVersion = "2.1.335"
    public static let canonicalEvents = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
        "PostToolUse", "PostToolUseFailure", "MessageDisplay", "Stop", "StopFailure",
        "Interrupt", "PreCompact", "PostCompact", "SessionEnd",
    ]
    private static let maximumSettingsBytes = 16 * 1_048_576
    private static let maximumHelperBytes = 32 * 1_048_576

    public static func canonicalTimeout(for event: String) -> Int? {
        switch event {
        case "MessageDisplay": return 2
        case "SessionEnd": return nil
        default: return 5
        }
    }

    /// First `major.minor.patch` found in `claude --version` output (for example
    /// "2.1.345 (Claude Code)" -> "2.1.345").
    public static func parseVersion(from output: String) -> String? {
        let scalars = Array(output.unicodeScalars)
        var index = 0
        while index < scalars.count {
            guard CharacterSet.decimalDigits.contains(scalars[index]) else { index += 1; continue }
            var end = index
            while end < scalars.count, CharacterSet.decimalDigits.contains(scalars[end]) { end += 1 }
            let major = String(String.UnicodeScalarView(scalars[index..<end]))
            if end + 1 < scalars.count, scalars[end] == ".", CharacterSet.decimalDigits.contains(scalars[end + 1]) {
                var minorEnd = end + 1
                while minorEnd < scalars.count, CharacterSet.decimalDigits.contains(scalars[minorEnd]) { minorEnd += 1 }
                let minor = String(String.UnicodeScalarView(scalars[(end + 1)..<minorEnd]))
                if minorEnd + 1 < scalars.count, scalars[minorEnd] == ".",
                   CharacterSet.decimalDigits.contains(scalars[minorEnd + 1]) {
                    var patchEnd = minorEnd + 1
                    while patchEnd < scalars.count, CharacterSet.decimalDigits.contains(scalars[patchEnd]) { patchEnd += 1 }
                    let patch = String(String.UnicodeScalarView(scalars[(minorEnd + 1)..<patchEnd]))
                    return "\(major).\(minor).\(patch)"
                }
            }
            index = end
        }
        return nil
    }

    public static func isSupported(version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let minimumParts = minimumVersion.split(separator: ".")
        guard parts.count == 3, minimumParts.count == 3,
              let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]),
              let minimumMajor = Int(minimumParts[0]), let minimumMinor = Int(minimumParts[1]),
              let minimumPatch = Int(minimumParts[2]) else { return false }
        if major != minimumMajor { return major > minimumMajor }
        if minor != minimumMinor { return minor > minimumMinor }
        return patch >= minimumPatch
    }

    public static func candidateExecutablePaths(environment: [String: String] = ProcessInfo.processInfo.environment,
                                                homeDirectory: String) -> [String] {
        var paths: [String] = []
        func append(_ path: String) {
            guard !path.isEmpty, !paths.contains(path) else { return }
            paths.append(path)
        }
        if let override = environment["DSHBAR_CLAUDE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            append(override)
        }
        if let path = environment["PATH"] {
            for directory in path.split(separator: ":", omittingEmptySubsequences: true) {
                append("\(directory)/claude")
            }
        }
        let home = homeDirectory
        append("\(home)/.local/bin/claude")
        append("/opt/homebrew/bin/claude")
        append("/usr/local/bin/claude")
        append("\(home)/.claude/local/claude")
        return paths
    }

    public static func resolveClaudeExecutable(environment: [String: String] = ProcessInfo.processInfo.environment,
                                               homeDirectory: String,
                                               isExecutable: (String) -> Bool = {
                                                   FileManager.default.isExecutableFile(atPath: $0)
                                               }) -> String? {
        candidateExecutablePaths(environment: environment, homeDirectory: homeDirectory)
            .first(where: isExecutable)
    }

    public static func defaultSettingsPath(environment: [String: String] = ProcessInfo.processInfo.environment,
                                           homeDirectory: String) -> String {
        let configured = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let directory = configured.isEmpty
            ? "\(homeDirectory)/.claude"
            : (configured as NSString).expandingTildeInPath
        return "\(directory)/settings.json"
    }

    public static func defaultSupportDirectoryPath(environment: [String: String] = ProcessInfo.processInfo.environment,
                                                   homeDirectory: String) -> String {
        let configured = environment["DSHBAR_SUPPORT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let support = configured.isEmpty
            ? "\(homeDirectory)/Library/Application Support/DshBar"
            : (configured as NSString).expandingTildeInPath
        return canonicalPath(support)
    }

    /// Resolve existing path components through realpath, matching the shell installer's
    /// `canonical_path` (Foundation's resolvingSymlinksInPath leaves /var and /tmp symlinks).
    public static func canonicalPath(_ path: String) -> String {
        var clean = path
        while clean.count > 1, clean.hasSuffix("/") { clean.removeLast() }
        if let resolved = realpath(clean, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let parent = (clean as NSString).deletingLastPathComponent
        let base = (clean as NSString).lastPathComponent
        if !parent.isEmpty, parent != clean {
            return canonicalPath(parent) + "/" + base
        }
        return clean
    }

    public static func bundledHelperPath(appBundleURL: URL) -> String {
        appBundleURL.appendingPathComponent("Contents/Helpers/dshbar-status-writer").path
    }

    public static func resolvePaths(environment: [String: String] = ProcessInfo.processInfo.environment,
                                    homeDirectory: String,
                                    appBundleURL: URL) -> ClaudeCodePaths {
        let support = defaultSupportDirectoryPath(environment: environment, homeDirectory: homeDirectory)
        let stable = canonicalPath("\(support)/ClaudeHooks/dshbar-status-writer")
        return ClaudeCodePaths(
            settingsPath: defaultSettingsPath(environment: environment, homeDirectory: homeDirectory),
            supportDirectory: support,
            stableHelperPath: stable,
            bundledHelperPath: bundledHelperPath(appBundleURL: appBundleURL))
    }

    /// True only when every canonical event already contains the exact canonical handler in
    /// a group without a matcher. User hooks, unrelated groups and matcher-restricted groups
    /// are ignored. `knownHelperPaths` scopes ownership to DshBar's helper path(s).
    public static func hooksInstalled(settingsData: Data?, stableHelperPath: String) -> Bool {
        inspectHooks(settingsData: settingsData, stableHelperPath: stableHelperPath,
                     knownHelperPaths: [stableHelperPath]).hooksInstalled
    }

    public struct HookInspection: Equatable, Sendable {
        public let hooksInstalled: Bool
        public let dshbarHooksPresent: Bool
    }

    public static func inspectHooks(settingsData: Data?, stableHelperPath: String,
                                    knownHelperPaths: Set<String> = []) -> HookInspection {
        guard let data = settingsData, !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = object["hooks"] as? [String: Any] else {
            return HookInspection(hooksInstalled: false, dshbarHooksPresent: false)
        }
        let ownedPaths = knownHelperPaths.union([stableHelperPath])
        var present = false
        for (_, value) in hooks {
            guard let groups = value as? [[String: Any]] else { continue }
            for group in groups {
                guard let handlers = group["hooks"] as? [[String: Any]] else { continue }
                if handlers.contains(where: { isDshBarOwnedHandler($0, helperPaths: ownedPaths) }) {
                    present = true
                }
            }
        }
        var canonical = true
        for event in canonicalEvents {
            guard let groups = hooks[event] as? [[String: Any]] else {
                canonical = false
                continue
            }
            let found = groups.contains { group in
                guard group["matcher"] == nil,
                      let handlers = group["hooks"] as? [[String: Any]] else { return false }
                return handlers.contains { handler in
                    handlerMatchesCanonical(handler, event: event, helperPath: stableHelperPath)
                }
            }
            if !found { canonical = false }
        }
        return HookInspection(hooksInstalled: canonical, dshbarHooksPresent: present)
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    private static func isDshBarOwnedHandler(_ handler: [String: Any], helperPaths: Set<String>) -> Bool {
        guard (handler["type"] as? String) == "command",
              let command = handler["command"] as? String, helperPaths.contains(command),
              let args = handler["args"] as? [Any], args.count == 1,
              let argument = args[0] as? String, argument == "claude-hook" else { return false }
        return true
    }

    private static func handlerMatchesCanonical(_ handler: [String: Any], event: String, helperPath: String) -> Bool {
        guard (handler["type"] as? String) == "command",
              (handler["command"] as? String) == helperPath,
              let args = handler["args"] as? [Any], args.count == 1,
              let argument = args[0] as? String, argument == "claude-hook" else { return false }
        var expectedKeys: Set<String> = ["type", "command", "args"]
        if let timeout = canonicalTimeout(for: event) {
            expectedKeys.insert("timeout")
            guard let value = handler["timeout"] as? NSNumber,
                  value.intValue == timeout, value.doubleValue == Double(timeout) else { return false }
        }
        return Set(handler.keys) == expectedKeys
    }

    public static func hooksInstalled(settingsPath: String, stableHelperPath: String,
                                      fileManager: FileManager = .default) -> Bool {
        inspectSettings(settingsPath: settingsPath, stableHelperPath: stableHelperPath,
                        knownHelperPaths: [stableHelperPath], fileManager: fileManager).hooksInstalled
    }

    private static func inspectSettings(settingsPath: String, stableHelperPath: String,
                                       knownHelperPaths: Set<String>,
                                       fileManager: FileManager) -> HookInspection {
        guard isRegularFile(settingsPath),
              let attributes = try? fileManager.attributesOfItem(atPath: settingsPath),
              let size = attributes[.size] as? NSNumber,
              size.intValue > 0, size.intValue <= maximumSettingsBytes,
              let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)) else {
            return HookInspection(hooksInstalled: false, dshbarHooksPresent: false)
        }
        return inspectHooks(settingsData: data, stableHelperPath: stableHelperPath,
                            knownHelperPaths: knownHelperPaths)
    }

    /// Byte-for-byte freshness check for the stable helper copy vs the bundled helper.
    public static func helperIsUpToDate(bundledPath: String, stablePath: String,
                                        fileManager: FileManager = .default) -> Bool {
        guard fileManager.isExecutableFile(atPath: stablePath),
              isRegularFile(stablePath), isRegularFile(bundledPath),
              let stableAttributes = try? fileManager.attributesOfItem(atPath: stablePath),
              let bundledAttributes = try? fileManager.attributesOfItem(atPath: bundledPath),
              let stableSize = stableAttributes[.size] as? NSNumber,
              let bundledSize = bundledAttributes[.size] as? NSNumber,
              stableSize.intValue > 0, stableSize.intValue <= maximumHelperBytes,
              stableSize == bundledSize,
              let stableData = try? Data(contentsOf: URL(fileURLWithPath: stablePath)),
              let bundledData = try? Data(contentsOf: URL(fileURLWithPath: bundledPath)) else { return false }
        return stableData == bundledData
    }

    /// Run `executable --version` like the installer: stdout only, exit status must be zero,
    /// stderr diagnostics are discarded, and the deadline also covers a descendant that keeps
    /// stdout open after the direct child exits.
    public static func runVersionOutput(_ executablePath: String,
                                        environment: [String: String] = ProcessInfo.processInfo.environment,
                                        timeout: TimeInterval = 5) -> String? {
        guard let result = HerdrCommandRunner.run(executable: executablePath, arguments: ["--version"],
                                                  environment: environment, timeout: timeout),
              result.exitCode == 0 else { return nil }
        return String(data: result.stdout, encoding: .utf8)
    }

    public static func detect(environment: [String: String] = ProcessInfo.processInfo.environment,
                              homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
                              appBundleURL: URL,
                              fileManager: FileManager = .default,
                              isExecutable: ((String) -> Bool)? = nil,
                              readVersionOutput: ((String) -> String?)? = nil) -> ClaudeCodeStatus {
        let paths = resolvePaths(environment: environment, homeDirectory: homeDirectory, appBundleURL: appBundleURL)
        let ownedPaths: Set<String> = [paths.stableHelperPath, paths.bundledHelperPath]
        let inspection = inspectSettings(settingsPath: paths.settingsPath,
                                         stableHelperPath: paths.stableHelperPath,
                                         knownHelperPaths: ownedPaths, fileManager: fileManager)
        let fresh = helperIsUpToDate(bundledPath: paths.bundledHelperPath,
                                     stablePath: paths.stableHelperPath, fileManager: fileManager)
        let executableCheck = isExecutable ?? { fileManager.isExecutableFile(atPath: $0) }
        // Several copies can be installed, and the first may be an old one that is no longer used.
        var availability = ClaudeCodeAvailability.notInstalled
        for claudePath in candidateExecutablePaths(environment: environment, homeDirectory: homeDirectory)
        where executableCheck(claudePath) {
            let output = readVersionOutput.map { $0(claudePath) } ?? runVersionOutput(claudePath, environment: environment)
            let version = output.flatMap { parseVersion(from: $0) }
            if let version, isSupported(version: version) {
                availability = .supported(version: version, claudePath: claudePath)
                break
            }
            if availability == .notInstalled { availability = .unsupported(version: version ?? "unknown") }
        }
        return ClaudeCodeStatus(availability: availability, paths: paths,
                                hooksInstalled: inspection.hooksInstalled,
                                dshbarHooksPresent: inspection.dshbarHooksPresent,
                                helperUpToDate: fresh)
    }
}
