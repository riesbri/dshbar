import Foundation
import Testing
@testable import DshBarCore

@Suite
struct ClaudeCodeIntegrationTests {
    // Independent fixture contract (mirrors the Claude Code schema spec/installer rather than
    // reusing production constants), so drift in production definitions is caught.
    private let fixtureEvents = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
        "PostToolUse", "PostToolUseFailure", "MessageDisplay", "Stop", "StopFailure",
        "Interrupt", "PreCompact", "PostCompact", "SessionEnd",
    ]

    private func fixtureTimeout(_ event: String) -> Int? {
        if event == "MessageDisplay" { return 2 }
        if event == "SessionEnd" { return nil }
        return 5
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-claude-integration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func settingsObject(helperPath: String, events: [String]? = nil,
                                includeUserHook: Bool = false) -> [String: Any] {
        var hooks: [String: Any] = [:]
        for event in events ?? fixtureEvents {
            var handler: [String: Any] = [
                "type": "command",
                "command": helperPath,
                "args": ["claude-hook"],
            ]
            if let timeout = fixtureTimeout(event) { handler["timeout"] = timeout }
            var groups: [[String: Any]] = [["hooks": [handler]]]
            if includeUserHook, event == "PreToolUse" {
                groups.append(["matcher": "Bash", "hooks": [
                    ["type": "command", "command": "/tmp/user-hook.sh"],
                ]])
            }
            hooks[event] = groups
        }
        return ["hooks": hooks, "model": "sonnet"]
    }

    private func settingsData(helperPath: String, events: [String]? = nil,
                              includeUserHook: Bool = false) -> Data {
        try! JSONSerialization.data(withJSONObject: settingsObject(
            helperPath: helperPath, events: events, includeUserHook: includeUserHook),
            options: [.sortedKeys])
    }

    private func mutateJSON(_ data: Data, _ transform: (inout [String: Any]) throws -> Void) throws -> Data {
        var root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        try transform(&root)
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    @Test func testVersionParsingAndGate() {
        #expect(ClaudeCodeIntegration.canonicalEvents == fixtureEvents)
        #expect(ClaudeCodeIntegration.canonicalEvents.allSatisfy {
            ClaudeCodeIntegration.canonicalTimeout(for: $0) == fixtureTimeout($0)
        })
        #expect(ClaudeCodeIntegration.parseVersion(from: "2.1.345 (Claude Code)") == "2.1.345")
        #expect(ClaudeCodeIntegration.parseVersion(from: "claude 2.1.330") == "2.1.330")
        #expect(ClaudeCodeIntegration.parseVersion(from: "no version here") == nil)
        #expect(ClaudeCodeIntegration.isSupported(version: "2.1.335"))
        #expect(ClaudeCodeIntegration.isSupported(version: "2.1.345"))
        #expect(!ClaudeCodeIntegration.isSupported(version: "2.1.334"))
        #expect(!ClaudeCodeIntegration.isSupported(version: "2.0.999"))
        #expect(ClaudeCodeIntegration.isSupported(version: "3.0.0"))
        #expect(!ClaudeCodeIntegration.isSupported(version: "garbage"))
    }

    @Test func testExecutableDiscoveryOrderAndOverrides() {
        let env = ["PATH": "/usr/bin:/opt/bin", "DSHBAR_CLAUDE": "/custom/claude"]
        let candidates = ClaudeCodeIntegration.candidateExecutablePaths(environment: env, homeDirectory: "/home/u")
        #expect(candidates.prefix(4) == ["/custom/claude", "/usr/bin/claude", "/opt/bin/claude", "/home/u/.local/bin/claude"])
        #expect(candidates.contains("/opt/homebrew/bin/claude"))
        #expect(candidates.contains("/usr/local/bin/claude"))
        #expect(ClaudeCodeIntegration.resolveClaudeExecutable(
            environment: env, homeDirectory: "/home/u", isExecutable: { $0 == "/opt/bin/claude" }) == "/opt/bin/claude")
        #expect(ClaudeCodeIntegration.resolveClaudeExecutable(
            environment: env, homeDirectory: "/home/u", isExecutable: { _ in false }) == nil)
    }

    @Test func testResolvedPathsExpandTildeAndOverrides() {
        let env = ["CLAUDE_CONFIG_DIR": "/tmp/claude-config", "DSHBAR_SUPPORT_DIR": "/tmp/dsh-support"]
        let paths = ClaudeCodeIntegration.resolvePaths(environment: env, homeDirectory: "/home/u",
                                                       appBundleURL: URL(fileURLWithPath: "/Applications/DshBar.app"))
        #expect(paths.settingsPath == "/tmp/claude-config/settings.json")
        #expect(paths.supportDirectory.hasPrefix(ClaudeCodeIntegration.canonicalPath("/tmp/dsh-support")))
        #expect(paths.stableHelperPath.hasSuffix("/ClaudeHooks/dshbar-status-writer"))
        #expect(paths.bundledHelperPath == "/Applications/DshBar.app/Contents/Helpers/dshbar-status-writer")
        #expect(ClaudeCodeIntegration.defaultSettingsPath(environment: [:], homeDirectory: "/home/u")
            == "/home/u/.claude/settings.json")
        // Tilde overrides are expanded once in the resolved paths passed to the installer.
        let tildePaths = ClaudeCodeIntegration.resolvePaths(
            environment: ["CLAUDE_CONFIG_DIR": "~/custom-claude", "DSHBAR_SUPPORT_DIR": "~/custom-support"],
            homeDirectory: "/home/u", appBundleURL: URL(fileURLWithPath: "/Applications/DshBar.app"))
        #expect(!tildePaths.settingsPath.contains("~"))
        #expect(tildePaths.settingsPath.hasPrefix("/"))
        #expect(!tildePaths.supportDirectory.contains("~"))
        #expect(tildePaths.stableHelperPath.hasPrefix(tildePaths.supportDirectory))
    }

    @Test func testHooksInstalledRequiresEveryCanonicalHandler() throws {
        let helper = "/tmp/dshbar-support/ClaudeHooks/dshbar-status-writer"
        let data = settingsData(helperPath: helper, includeUserHook: true)
        #expect(ClaudeCodeIntegration.hooksInstalled(settingsData: data, stableHelperPath: helper))

        let missing = settingsData(helperPath: helper, events: Array(fixtureEvents.dropLast()))
        #expect(!ClaudeCodeIntegration.hooksInstalled(settingsData: missing, stableHelperPath: helper))
        #expect(!ClaudeCodeIntegration.hooksInstalled(settingsData: Data("not json".utf8), stableHelperPath: helper))
        #expect(!ClaudeCodeIntegration.hooksInstalled(settingsData: nil, stableHelperPath: helper))
        #expect(!ClaudeCodeIntegration.hooksInstalled(settingsData: data, stableHelperPath: "/other/helper"))

        // Matcher-restricted groups are not canonical (schema: canonical group has no matcher).
        let matcherData = try mutateJSON(data) { root in
            var hooks = try #require(root["hooks"] as? [String: Any])
            var groups = try #require(hooks["PreToolUse"] as? [[String: Any]])
            groups[0]["matcher"] = "Bash"
            hooks["PreToolUse"] = groups
            root["hooks"] = hooks
        }
        let matcherInspection = ClaudeCodeIntegration.inspectHooks(settingsData: matcherData, stableHelperPath: helper)
        #expect(!matcherInspection.hooksInstalled)
        #expect(matcherInspection.dshbarHooksPresent)

        // Wrong args, timeout, extra key, or command path each fail canonical detection while
        // keeping DshBar handler presence for Disconnect.
        let mutations: [(String, (inout [String: Any]) -> Void)] = [
            ("args", { $0["args"] = ["claude-hook", "extra"] }),
            ("timeout", { $0["timeout"] = 99 }),
            ("extraKey", { $0["async"] = true }),
            ("command", { $0["command"] = "/tmp/other-helper" }),
            ("type", { $0["type"] = "prompt" }),
        ]
        for (label, mutate) in mutations {
            let mutated = try mutateJSON(data) { root in
                var hooks = try #require(root["hooks"] as? [String: Any])
                var groups = try #require(hooks["PreToolUse"] as? [[String: Any]])
                var handlers = try #require(groups[0]["hooks"] as? [[String: Any]])
                var handler = handlers[0]
                mutate(&handler)
                handlers[0] = handler
                groups[0]["hooks"] = handlers
                hooks["PreToolUse"] = groups
                root["hooks"] = hooks
            }
            let inspection = ClaudeCodeIntegration.inspectHooks(settingsData: mutated, stableHelperPath: helper)
            #expect(!inspection.hooksInstalled, "mutation \(label) counted as canonical")
            #expect(inspection.dshbarHooksPresent, "mutation \(label) lost other owned handlers")
        }
    }

    @Test func testHooksInstalledRejectsSymlinkAndOversizeSettings() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = "/tmp/helper"
        let target = directory.appendingPathComponent("real-settings.json")
        let link = directory.appendingPathComponent("settings.json")
        try settingsData(helperPath: helper).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(!ClaudeCodeIntegration.hooksInstalled(settingsPath: link.path, stableHelperPath: helper))
        #expect(ClaudeCodeIntegration.hooksInstalled(settingsPath: target.path, stableHelperPath: helper))

        // Oversize settings file is rejected without parsing (16 MiB + 1).
        let oversized = directory.appendingPathComponent("oversized.json")
        try Data(repeating: 0x20, count: 16 * 1_048_576 + 1).write(to: oversized)
        let inspection = ClaudeCodeIntegration.inspectHooks(
            settingsData: try Data(contentsOf: URL(fileURLWithPath: target.path)),
            stableHelperPath: helper)
        #expect(inspection.hooksInstalled)
        #expect(!ClaudeCodeIntegration.hooksInstalled(settingsPath: oversized.path, stableHelperPath: helper))
    }

    @Test func testHelperFreshnessComparesExactBytes() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundled = directory.appendingPathComponent("bundled")
        let stable = directory.appendingPathComponent("stable")
        try Data("helper-v1".utf8).write(to: bundled)
        try Data("helper-v1".utf8).write(to: stable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stable.path)
        #expect(ClaudeCodeIntegration.helperIsUpToDate(bundledPath: bundled.path, stablePath: stable.path))
        try Data("helper-v2".utf8).write(to: stable)
        #expect(!ClaudeCodeIntegration.helperIsUpToDate(bundledPath: bundled.path, stablePath: stable.path))
        try FileManager.default.removeItem(at: stable)
        #expect(!ClaudeCodeIntegration.helperIsUpToDate(bundledPath: bundled.path, stablePath: stable.path))
    }

    @Test func testVersionCommandUsesStdoutAndExitStatusOnly() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func script(_ body: String) throws -> URL {
            let url = directory.appendingPathComponent("claude-\(UUID().uuidString)")
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let success = try script("printf '2.1.345 (Claude Code)\\n'")
        #expect(ClaudeCodeIntegration.parseVersion(from: try #require(
            ClaudeCodeIntegration.runVersionOutput(success.path))) == "2.1.345")

        // Version text on stderr must not count.
        let stderrOnly = try script("printf '2.1.345 (Claude Code)\\n' >&2; exit 0")
        let stderrOutput = try #require(ClaudeCodeIntegration.runVersionOutput(stderrOnly.path))
        #expect(ClaudeCodeIntegration.parseVersion(from: stderrOutput) == nil)

        // A descendant holding stdout open must not outlast the deadline.
        let lingering = try script("sleep 20 & printf '2.1.345 (Claude Code)\\n'")
        let started = Date()
        _ = ClaudeCodeIntegration.runVersionOutput(lingering.path, timeout: 1)
        #expect(Date().timeIntervalSince(started) < 10)

        // Nonzero exit status must not count even with a version on stdout.
        let failing = try script("printf '2.1.345 (Claude Code)\\n'; exit 7")
        #expect(ClaudeCodeIntegration.runVersionOutput(failing.path) == nil)
    }

    @Test func testSetupOutputSurfacesWarnings() {
        let output = """
        warning: disableAllHooks is enabled in /tmp/settings.json; Claude Code hooks will not run.
        warning: allowManagedHooksOnly is enabled in /tmp/managed-settings.json; user hooks (including these) will not run.
        Installed DshBar Claude Code hooks (all 13 canonical events, including Interrupt) in /tmp/settings.json.
        Helper: /tmp/support/ClaudeHooks/dshbar-status-writer
        Events: 13
        Restart Claude Code to load the hooks. If Claude Code was running while editing settings.json, quit it and re-run this installer if it rewrites the file.
        """
        let warnings = AgentConnections.warnings(in: output)
        #expect(warnings.count == 2)
        #expect(warnings[0].contains("disableAllHooks"))
        #expect(warnings[1].contains("allowManagedHooksOnly"))
        #expect(AgentConnections.warnings(in: "").isEmpty)
    }

    @Test func testDetectStatusesAndOffers() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("home")
        let support = directory.appendingPathComponent("support")
        let config = directory.appendingPathComponent("claude-config")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let app = directory.appendingPathComponent("DshBar.app", isDirectory: true)
        let bundledHelper = app.appendingPathComponent("Contents/Helpers/dshbar-status-writer")
        try FileManager.default.createDirectory(at: bundledHelper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("helper".utf8).write(to: bundledHelper)
        let env = ["DSHBAR_CLAUDE": "/opt/homebrew/bin/claude", "DSHBAR_SUPPORT_DIR": support.path,
                   "CLAUDE_CONFIG_DIR": config.path]

        func detect(versionOutput: String?, executable: Bool = true) -> ClaudeCodeStatus {
            ClaudeCodeIntegration.detect(
                environment: env, homeDirectory: home.path, appBundleURL: app,
                isExecutable: { _ in executable },
                readVersionOutput: { _ in versionOutput })
        }

        func offer(_ status: ClaudeCodeStatus, dismissed: Bool = false) -> String? {
            let connection = AgentConnections.claudeCode(status)
            guard connection.isOffered(dismissed: dismissed) else { return nil }
            if case .unavailable(let reason) = connection.state { return reason }
            return connection.actionTitle
        }

        let twoCopies = ClaudeCodeIntegration.detect(
            environment: env.merging(["PATH": "/new"]) { $1 }, homeDirectory: home.path, appBundleURL: app,
            isExecutable: { ["/opt/homebrew/bin/claude", "/new/claude"].contains($0) },
            readVersionOutput: { $0 == "/new/claude" ? "2.1.345" : "2.1.330" })
        #expect(twoCopies.availability == .supported(version: "2.1.345", claudePath: "/new/claude"))

        let notInstalled = detect(versionOutput: "2.1.345 (Claude Code)", executable: false)
        #expect(notInstalled.availability == .notInstalled)
        #expect(notInstalled.hooksInstalled == false)
        #expect(notInstalled.canDisconnect == false)
        #expect(offer(notInstalled) == nil)

        let unsupported = detect(versionOutput: "2.1.330 (Claude Code)")
        #expect(unsupported.availability == .unsupported(version: "2.1.330"))
        #expect(unsupported.hooksInstalled == false)
        #expect(offer(unsupported)?.contains("2.1.335 or newer") == true)
        let unreadable = detect(versionOutput: "garbage")
        #expect(unreadable.availability == .unsupported(version: "unknown"))
        #expect(offer(unreadable)?.contains("2.1.335 or newer") == true)
        let failedVersion = detect(versionOutput: nil)
        #expect(failedVersion.availability == .unsupported(version: "unknown"))

        let disconnected = detect(versionOutput: "2.1.345 (Claude Code)")
        #expect(disconnected.availability == .supported(version: "2.1.345", claudePath: "/opt/homebrew/bin/claude"))
        #expect(!disconnected.hooksInstalled)
        #expect(!disconnected.canDisconnect)
        #expect(disconnected.paths.settingsPath == config.appendingPathComponent("settings.json").path)
        #expect(offer(disconnected) == "Connect")
        #expect(offer(disconnected, dismissed: true) == nil)

        let stablePath = disconnected.paths.stableHelperPath
        let stableHelper = URL(fileURLWithPath: stablePath)
        try FileManager.default.createDirectory(at: stableHelper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("helper".utf8).write(to: stableHelper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stableHelper.path)
        try settingsData(helperPath: stablePath, includeUserHook: true)
            .write(to: config.appendingPathComponent("settings.json"))

        let connected = detect(versionOutput: "2.1.345 (Claude Code)")
        #expect(connected.availability == .supported(version: "2.1.345", claudePath: "/opt/homebrew/bin/claude"))
        #expect(connected.hooksInstalled)
        #expect(connected.canDisconnect)
        #expect(connected.helperUpToDate)
        #expect(offer(connected) == nil)

        try Data("stale".utf8).write(to: stableHelper)
        let stale = detect(versionOutput: "2.1.345 (Claude Code)")
        #expect(!stale.helperUpToDate)
        #expect(offer(stale) == "Update")
        #expect(offer(stale, dismissed: true) == "Update")

        // Claude Code disappears or is downgraded while hooks remain: cleanup stays available.
        let claudeRemoved = detect(versionOutput: nil, executable: false)
        #expect(claudeRemoved.availability == .notInstalled)
        #expect(claudeRemoved.hooksInstalled)
        #expect(claudeRemoved.canDisconnect)
        #expect(offer(claudeRemoved) == nil)

        let downgraded = detect(versionOutput: "2.1.330 (Claude Code)")
        #expect(downgraded.availability == .unsupported(version: "2.1.330"))
        #expect(downgraded.canDisconnect)
        #expect(offer(downgraded)?.contains("2.1.335 or newer") == true)

        // One canonical hook disappears: not fully connected, but Disconnect remains.
        let partial = settingsData(helperPath: stablePath, events: Array(fixtureEvents.dropLast()))
        try partial.write(to: config.appendingPathComponent("settings.json"))
        let partialStatus = detect(versionOutput: "2.1.345 (Claude Code)")
        #expect(!partialStatus.hooksInstalled)
        #expect(partialStatus.canDisconnect)
        #expect(offer(partialStatus) == "Connect")
    }

    @Test func testEndToEndInstallerThenDetectionAndDisconnect() throws {
        let manager = FileManager.default
        let helper = try ClaudeTestSupport.locateHelper()
        let script = try ClaudeTestSupport.repoRoot().appendingPathComponent("scripts/install-claude-code-hooks.sh")
        let root = try temporaryDirectory()
        defer { try? manager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let config = root.appendingPathComponent("config")
        let support = root.appendingPathComponent("support")
        let bin = root.appendingPathComponent("bin")
        let app = root.appendingPathComponent("DshBar.app", isDirectory: true)
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        try manager.createDirectory(at: config, withIntermediateDirectories: true)
        try manager.createDirectory(at: support, withIntermediateDirectories: true)
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        let bundledHelper = app.appendingPathComponent("Contents/Helpers/dshbar-status-writer")
        try manager.createDirectory(at: bundledHelper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: helper, to: bundledHelper)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundledHelper.path)

        let claude = bin.appendingPathComponent("claude")
        try Data("#!/bin/sh\nprintf '2.1.345 (Claude Code)\\n'\n".utf8).write(to: claude)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        let env = [
            "HOME": home.path,
            "DSHBAR_CLAUDE": claude.path,
            "DSHBAR_SUPPORT_DIR": support.path,
            "CLAUDE_CONFIG_DIR": config.path,
            "PATH": bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        let paths = ClaudeCodeIntegration.resolvePaths(
            environment: env, homeDirectory: home.path, appBundleURL: app)
        // Pre-existing matcher-restricted "canonical" handler plus a user hook: the installer
        // must not preserve the matcher restriction as canonical.
        let preexisting: [String: Any] = [
            "theme": "dark",
            "hooks": [
                "PreToolUse": [
                    ["matcher": "Bash", "hooks": [
                        ["type": "command", "command": paths.stableHelperPath,
                         "args": ["claude-hook"], "timeout": 5],
                        ["type": "command", "command": "/tmp/user-pre-hook.sh"],
                    ]],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: preexisting, options: [.sortedKeys])
            .write(to: URL(fileURLWithPath: paths.settingsPath))

        let install = try ClaudeTestSupport.runProcess(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [script.path, "--helper", helper.path, "--claude", claude.path,
                        "--settings", paths.settingsPath, "--support-dir", paths.supportDirectory],
            environment: env)
        #expect(install.status == 0, "stderr: \(String(decoding: install.stderr, as: UTF8.self))")

        let installed = ClaudeCodeIntegration.detect(
            environment: env, homeDirectory: home.path, appBundleURL: app,
            isExecutable: { $0 == claude.path },
            readVersionOutput: { _ in "2.1.345 (Claude Code)" })
        #expect(installed.availability == .supported(version: "2.1.345", claudePath: claude.path))
        #expect(installed.hooksInstalled)
        #expect(installed.canDisconnect)
        #expect(installed.helperUpToDate)

        // The matcher-restricted fixture was replaced by a canonical no-matcher group; the
        // user's non-DshBar hook remains.
        let rootObject = try ClaudeTestSupport.jsonObject(Data(contentsOf: URL(fileURLWithPath: paths.settingsPath)))
        let hooks = try #require(rootObject["hooks"] as? [String: Any])
        let preTool = try #require(hooks["PreToolUse"] as? [[String: Any]])
        let canonicalGroups = preTool.filter { group in
            group["matcher"] == nil && ((group["hooks"] as? [[String: Any]])?.contains {
                ($0["command"] as? String) == paths.stableHelperPath
            } ?? false)
        }
        #expect(canonicalGroups.count == 1)
        #expect(preTool.contains { group in
            group["matcher"] as? String == "Bash" && ((group["hooks"] as? [[String: Any]])?.contains {
                ($0["command"] as? String) == "/tmp/user-pre-hook.sh"
            } ?? false)
        })

        // Claude Code disappears: detection still sees our hooks and offers Disconnect.
        try manager.removeItem(at: claude)
        let removed = ClaudeCodeIntegration.detect(
            environment: env, homeDirectory: home.path, appBundleURL: app,
            isExecutable: { $0 == paths.bundledHelperPath },
            readVersionOutput: { _ in nil })
        #expect(removed.availability == .notInstalled)
        #expect(removed.canDisconnect)

        let uninstall = try ClaudeTestSupport.runProcess(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [script.path, "--settings", paths.settingsPath,
                        "--support-dir", paths.supportDirectory, "--uninstall"],
            environment: env)
        #expect(uninstall.status == 0, "stderr: \(String(decoding: uninstall.stderr, as: UTF8.self))")
        let cleaned = ClaudeCodeIntegration.detect(
            environment: env, homeDirectory: home.path, appBundleURL: app,
            isExecutable: { _ in false }, readVersionOutput: { _ in nil })
        #expect(!cleaned.hooksInstalled)
        #expect(!cleaned.canDisconnect)
        #expect(cleaned.availability == .notInstalled)
    }

    @Test func testPromptDismissalPreferenceRoundTripAndPortableExclusion() throws {
        let suite = temporaryDefaultsSuite("dshbar-claude-prompt-test")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { removeDefaultsSuite(defaults, suite) }
        let store = PreferencesStore(defaults: defaults, key: "preferences-test")
        #expect(Preferences.default.claudeCodePromptDismissed == false)
        let prefs = Preferences(claudeCodePromptDismissed: true)
        store.save(prefs)
        #expect(store.load().claudeCodePromptDismissed)

        let exported = DshBarCommand.run(arguments: ["preferences", "export"], preferencesStore: store)
        #expect(exported.exitCode == 0)
        let envelope = try #require(JSONSerialization.jsonObject(with: Data(exported.standardOutput.utf8)) as? [String: Any])
        let portable = try #require(envelope["preferences"] as? [String: Any])
        #expect(portable["claudeCodePromptDismissed"] == nil)

        let forbidden = #"{"version":1,"preferences":{"version":1,"claudeCodePromptDismissed":false}}"#
        let rejected = DshBarCommand.run(arguments: ["preferences", "import"], standardInput: Data(forbidden.utf8),
                                         preferencesStore: store)
        #expect(rejected.exitCode == 1)

        // A valid portable import preserves the machine-local dismissal.
        let valid = #"{"version":1,"preferences":{"version":1,"showSpeed":false}}"#
        let imported = DshBarCommand.run(arguments: ["preferences", "import"], standardInput: Data(valid.utf8),
                                         preferencesStore: store)
        #expect(imported.exitCode == 0)
        #expect(store.load().showSpeed == false)
        #expect(store.load().claudeCodePromptDismissed)
    }
}
