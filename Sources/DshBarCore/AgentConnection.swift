import Foundation

/// An agent that DshBar can connect with one of its bundled installers.
public enum Agent: String, CaseIterable, Identifiable, Sendable {
    case claudeCode, codex, harness

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .harness: return "DeepSeek Harness"
        }
    }

    /// File name in `DshBar.app/Contents/Resources`.
    public var installer: String {
        switch self {
        case .claudeCode: return "install-claude-code-hooks.sh"
        case .codex: return "install-codex-hooks.sh"
        case .harness: return "install-harness-plugin.sh"
        }
    }

    /// What is left for the user to do after the installer succeeds.
    public func nextStep(connected: Bool) -> String {
        guard connected else { return "Disconnected. Restart \(name) to finish." }
        switch self {
        case .claudeCode:
            return "Connected. Restart Claude Code to see its sessions here."
        case .codex:
            return "One more step: in Codex, run /hooks and trust the DshBar entries. Then start a new session."
        case .harness:
            return "Connected. Restart Harness to see its sessions here."
        }
    }
}

/// What DshBar found out about one agent on this Mac.
public struct AgentConnection: Equatable, Identifiable, Sendable {
    public enum State: Equatable, Sendable {
        case notFound
        /// Found, but it cannot be connected yet. The text says why.
        case unavailable(String)
        case disconnected
        /// Connected, with a helper from another DshBar version.
        case outdated
        case connected
    }

    public let agent: Agent
    public let state: State
    /// Something of DshBar's is installed, even if the agent itself is gone.
    public let canDisconnect: Bool
    /// Arguments that keep the installer on the paths that detection looked at.
    public let installArguments: [String]
    public let uninstallArguments: [String]

    public var id: Agent { agent }

    public init(agent: Agent, state: State, canDisconnect: Bool = false,
                installArguments: [String] = [], uninstallArguments: [String] = []) {
        self.agent = agent
        self.state = state
        self.canDisconnect = canDisconnect
        self.installArguments = installArguments
        self.uninstallArguments = uninstallArguments
    }

    public var actionTitle: String? {
        switch state {
        case .disconnected: return "Connect"
        case .outdated: return "Update"
        case .notFound, .unavailable, .connected: return nil
        }
    }

    /// "Not now" hides offers to connect. An outdated connection is always worth showing.
    public func isOffered(dismissed: Bool) -> Bool {
        switch state {
        case .disconnected, .unavailable: return !dismissed
        case .outdated: return true
        case .notFound, .connected: return false
        }
    }
}

public enum AgentConnections {
    public static func detect(environment: [String: String] = ProcessInfo.processInfo.environment,
                              homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
                              appBundleURL: URL) -> [AgentConnection] {
        let environment = searchEnvironment(environment, homeDirectory: homeDirectory)
        return [
            claudeCode(ClaudeCodeIntegration.detect(environment: environment, homeDirectory: homeDirectory,
                                                    appBundleURL: appBundleURL)),
            codex(environment: environment, homeDirectory: homeDirectory, appBundleURL: appBundleURL),
            harness(environment: environment, homeDirectory: homeDirectory, appBundleURL: appBundleURL),
        ]
    }

    /// Apps opened from Finder get a minimal PATH. Agents installed with npm or Homebrew need
    /// `node` and `pnpm` from these folders.
    public static func searchEnvironment(_ environment: [String: String],
                                         homeDirectory: String) -> [String: String] {
        var result = environment
        var folders = (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        for folder in ["\(homeDirectory)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
                       "\(homeDirectory)/Library/pnpm"] where !folders.contains(folder) {
            folders.append(folder)
        }
        result["PATH"] = folders.joined(separator: ":")
        return result
    }

    // MARK: Claude Code

    public static func claudeCode(_ status: ClaudeCodeStatus) -> AgentConnection {
        let paths = ["--settings", status.paths.settingsPath, "--support-dir", status.paths.supportDirectory]
        var install = paths
        let state: AgentConnection.State
        switch status.availability {
        case .notInstalled:
            state = .notFound
        case .unsupported(let version):
            let minimum = ClaudeCodeIntegration.minimumVersion
            state = .unavailable(version == "unknown"
                ? "Could not read its version. DshBar needs \(minimum) or newer."
                : "Version \(version) is too old. DshBar needs \(minimum) or newer.")
        case .supported(_, let claudePath):
            install = ["--claude", claudePath] + paths
            state = !status.hooksInstalled ? .disconnected : status.helperUpToDate ? .connected : .outdated
        }
        return AgentConnection(agent: .claudeCode, state: state, canDisconnect: status.canDisconnect,
                               installArguments: install, uninstallArguments: paths)
    }

    // MARK: Codex

    private static let codexBasicEvents = [
        "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
        "PostToolUse", "PreCompact", "PostCompact", "Stop", "Interrupt",
    ]
    private static let codexModelEvents = ["PreModelRequest", "PostModelRequest"]

    static func codex(environment: [String: String], homeDirectory: String, appBundleURL: URL,
                      fileManager: FileManager = .default) -> AgentConnection {
        let configured = environment["CODEX_HOME"] ?? ""
        let hooksPath = (configured.isEmpty ? "\(homeDirectory)/.codex" : configured) + "/hooks.json"
        let support = ClaudeCodeIntegration.defaultSupportDirectoryPath(environment: environment,
                                                                        homeDirectory: homeDirectory)
        let helper = ClaudeCodeIntegration.canonicalPath("\(support)/CodexHooks/dshbar-status-writer")
        let events = codexEvents(hooks: jsonObject(atPath: hooksPath)?["hooks"], helperPath: helper)
        let paths = ["--hooks", hooksPath, "--support-dir", support]

        var candidates = [environment["DSHBAR_CODEX"] ?? ""]
        candidates += (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/codex" }
        candidates.append("/Applications/Codex.app/Contents/Resources/codex")
        let copies = candidates.filter { !$0.isEmpty && fileManager.isExecutableFile(atPath: $0) }
        // Like Claude Code, prefer a current copy over an old one that is found first.
        guard let codex = copies.count < 2 ? copies.first
            : copies.first(where: { codexHasModelEvents($0, environment: environment) }) ?? copies.first else {
            return AgentConnection(agent: .codex, state: .notFound, canDisconnect: !events.isEmpty,
                                   uninstallArguments: paths)
        }
        let state: AgentConnection.State
        if !events.isSuperset(of: codexBasicEvents) {
            state = .disconnected
        } else if !ClaudeCodeIntegration.helperIsUpToDate(
            bundledPath: ClaudeCodeIntegration.bundledHelperPath(appBundleURL: appBundleURL), stablePath: helper) {
            state = .outdated
        } else if !events.isSuperset(of: codexModelEvents), codexHasModelEvents(codex, environment: environment) {
            state = .outdated // Connected while Codex was older; more detail is available now.
        } else {
            state = .connected
        }
        return AgentConnection(agent: .codex, state: state, canDisconnect: !events.isEmpty,
                               installArguments: ["--codex", codex] + paths, uninstallArguments: paths)
    }

    /// Events in hooks.json that run DshBar's helper. The command forms match the installer's.
    static func codexEvents(hooks: Any?, helperPath: String) -> Set<String> {
        let quoted = "'" + helperPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let commands: Set<String> = ["exec \(helperPath) codex-hook", "exec \(quoted) codex-hook"]
        guard let hooks = hooks as? [String: Any] else { return [] }
        return Set(hooks.filter { _, value in
            (value as? [[String: Any]] ?? []).contains { group in
                (group["hooks"] as? [[String: Any]] ?? []).contains { commands.contains($0["command"] as? String ?? "") }
            }
        }.keys)
    }

    private static func codexHasModelEvents(_ codex: String, environment: [String: String]) -> Bool {
        guard let result = HerdrCommandRunner.run(executable: codex, arguments: ["--version"],
                                                  environment: environment, timeout: 5),
              result.exitCode == 0 else { return false }
        return isFullCodexVersion(String(decoding: result.stdout, as: UTF8.self))
    }

    /// 0.177.4 or newer. A prerelease such as 0.177.4-alpha.1 comes before 0.177.4.
    static func isFullCodexVersion(_ output: String) -> Bool {
        guard let version = ClaudeCodeIntegration.parseVersion(from: output) else { return false }
        let order = version.compare("0.177.4", options: .numeric)
        return order == .orderedDescending || (order == .orderedSame && !output.contains("\(version)-"))
    }

    // MARK: DeepSeek Harness

    static func harness(environment: [String: String], homeDirectory: String, appBundleURL: URL,
                        fileManager: FileManager = .default) -> AgentConnection {
        let home: String
        let profiles: [String]
        let isDesktop = desktopHarnessURL(environment: environment, homeDirectory: homeDirectory) != nil
        if isDesktop {
            let configured = environment["DSH_HOME"] ?? ""
            home = configured.isEmpty ? "\(homeDirectory)/.dsh" : configured
            // The Desktop app loads only its own profile. dshrs and the SDK use sdk.
            profiles = ["desktop", "sdk"].filter {
                fileManager.fileExists(atPath: "\(home)/profiles/\($0)/package.json")
            }
        } else {
            let data = environment["XDG_DATA_HOME"] ?? ""
            home = (data.isEmpty ? "\(homeDirectory)/Library/Application Support" : data) + "/dshrs/harness-home"
            guard fileManager.fileExists(atPath: home) else {
                return AgentConnection(agent: .harness, state: .notFound)
            }
            profiles = ["sdk"]
        }

        let resources = appBundleURL.appendingPathComponent("Contents/Resources/harness-plugin").path
        let bundledHelper = ClaudeCodeIntegration.bundledHelperPath(appBundleURL: appBundleURL)
        let copies = profiles.map { installedPlugin(package: "\(home)/profiles/\($0)/package.json") }
        let state: AgentConnection.State
        if isDesktop, !profiles.contains("desktop") {
            state = .unavailable("Open it once and finish its setup, then connect it here.")
        } else if copies.contains(nil) {
            state = .disconnected
        } else if copies.compactMap({ $0 }).allSatisfy({ copy in
            fileManager.contentsEqual(atPath: "\(copy)/src", andPath: "\(resources)/src")
                && fileManager.contentsEqual(atPath: "\(copy)/package.json", andPath: "\(resources)/package.json")
                && ClaudeCodeIntegration.helperIsUpToDate(bundledPath: bundledHelper,
                                                          stablePath: "\(copy)/Helpers/dshbar-status-writer")
        }) {
            state = .connected
        } else {
            state = .outdated
        }
        return AgentConnection(agent: .harness, state: state, canDisconnect: copies.contains { $0 != nil })
    }

    /// The Desktop app, found the same way as in install-harness-plugin.sh.
    public static func desktopHarnessURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                                         homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path)
        -> URL? {
        guard environment["DSHRS_HARNESS"] != "managed" else { return nil }
        let configured = environment["DSHRS_DESKTOP_APP"] ?? ""
        let candidates = configured.isEmpty
            ? ["/Applications/DeepSeek Harness.app", "\(homeDirectory)/Applications/DeepSeek Harness.app"]
            : [configured]
        return candidates.first {
            FileManager.default.isExecutableFile(atPath: "\($0)/Contents/Resources/runtime/cli/bin/dsh")
        }.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// The folder a Harness profile loads DshBar's plugin from, or nil if it does not load it.
    private static func installedPlugin(package: String) -> String? {
        guard let manifest = jsonObject(atPath: package),
              let spec = (manifest["dependencies"] as? [String: Any])?["dsh-plugin-dshbar"] as? String,
              let bundles = ((manifest["dsh"] as? [String: Any])?["profile"] as? [String: Any])?["bundles"] as? [String],
              bundles.contains("dsh-plugin-dshbar") else { return nil }
        return spec.hasPrefix("file:") ? String(spec.dropFirst("file:".count)) : spec
    }

    private static func jsonObject(atPath path: String) -> [String: Any]? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber,
              size.intValue <= 16 * 1_048_576,
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // MARK: Installer output

    /// Installer warnings worth showing, for example a policy that disables hooks.
    public static func warnings(in output: String) -> [String] {
        var warnings: [String] = []
        for line in output.split(whereSeparator: \.isNewline) where line.lowercased().contains("warning:") {
            var text = line.trimmingCharacters(in: .whitespaces)
            if text.contains("installing basic hooks only") {
                text = "This Codex version shows less detail. Update Codex to 0.177.4 or newer to see everything."
            }
            if let clean = DisplayText.compact(text.replacingOccurrences(of: "warning: ", with: ""), limit: 240),
               !warnings.contains(clean), warnings.count < 4 {
                warnings.append(clean)
            }
        }
        return warnings
    }

    /// One readable sentence from a failed installer run.
    public static func failure(in output: String, agent: Agent) -> String {
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let prefix = (agent.installer as NSString).deletingPathExtension + ": "
        let reason = lines.last { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) } ?? lines.last
        guard let reason, let text = DisplayText.compact(reason, limit: 240) else {
            return "Could not change the \(agent.name) connection."
        }
        if agent == .harness, reason.contains("engines.dsh") {
            return "This DshBar version does not support the installed DeepSeek Harness version."
        }
        return "\(agent.name): \(text)"
    }
}
