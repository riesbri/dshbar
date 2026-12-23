import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct ClaudeInstallerTests {
    private typealias Failure = ClaudeTestSupport.Failure
    private typealias RunResult = ClaudeTestSupport.RunResult

    private let manager = FileManager.default
    private let helper: URL
    private let script: URL

    private static let allEvents = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
        "PostToolUse", "PostToolUseFailure", "MessageDisplay", "Stop", "StopFailure",
        "Interrupt", "PreCompact", "PostCompact", "SessionEnd",
    ]

    init() throws {
        helper = try ClaudeTestSupport.locateHelper()
        script = try ClaudeTestSupport.repoRoot().appendingPathComponent("scripts/install-claude-code-hooks.sh")
    }

    private struct Scratch {
        let root: URL
        let home: URL
        let config: URL
        let support: URL
        let bin: URL
        let claude: URL
        let settings: URL
        let stableDir: URL
        let stableHelper: URL
        let backup: URL
    }

    private func makeScratch(version: String = "2.1.335", settings: Data? = nil,
                             createConfig: Bool = true, createSupport: Bool = true) throws -> Scratch {
        let root = try ClaudeTestSupport.scratchDirectory("claude-installer")
        let home = root.appendingPathComponent("home", isDirectory: true)
        let config = root.appendingPathComponent("config", isDirectory: true)
        let support = root.appendingPathComponent("support", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        try manager.createDirectory(at: bin, withIntermediateDirectories: false)
        if createConfig { try manager.createDirectory(at: config, withIntermediateDirectories: false) }
        if createSupport { try manager.createDirectory(at: support, withIntermediateDirectories: false) }
        let claude = bin.appendingPathComponent("claude")
        let fakeClaude = """
        #!/bin/sh
        if [ "${FAKE_CLAUDE_FAIL:-0}" = 1 ]; then
          echo "fake claude failure" >&2
          exit 7
        fi
        if [ -n "${FAKE_CLAUDE_OUTPUT:-}" ]; then
          printf '%s\\n' "$FAKE_CLAUDE_OUTPUT"
          exit 0
        fi
        printf '%s (Claude Code)\\n' "${FAKE_CLAUDE_VERSION:-\(version)}"
        """
        try Data(fakeClaude.utf8).write(to: claude)
        #expect(chmod(claude.path, 0o755) == 0)
        let settingsURL = config.appendingPathComponent("settings.json")
        if let settings { try settings.write(to: settingsURL) }
        return Scratch(root: root, home: home, config: config, support: support, bin: bin,
                       claude: claude, settings: settingsURL,
                       stableDir: support.appendingPathComponent("ClaudeHooks", isDirectory: true),
                       stableHelper: support.appendingPathComponent("ClaudeHooks/dshbar-status-writer"),
                       backup: URL(fileURLWithPath: settingsURL.path + ".bak"))
    }

    private func cleanup(_ scratch: Scratch) {
        try? manager.removeItem(at: scratch.root)
    }

    private func runInstaller(_ scratch: Scratch, arguments: [String] = [],
                              passHelper: Bool = true, passClaude: Bool = true,
                              usePATHForClaude: Bool = false, scriptURL: URL? = nil,
                              cwd: URL? = nil, environment: [String: String] = [:]) throws -> RunResult {
        var args: [String] = []
        if passHelper { args += ["--helper", helper.path] }
        if passClaude && !usePATHForClaude { args += ["--claude", scratch.claude.path] }
        args += arguments
        var env: [String: String] = [
            "HOME": scratch.home.path,
            "CLAUDE_CONFIG_DIR": scratch.config.path,
            "DSHBAR_SUPPORT_DIR": scratch.support.path,
            "PATH": scratch.bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        for (key, value) in environment { env[key] = value }
        return try ClaudeTestSupport.runProcess(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [(scriptURL ?? script).path] + args,
            environment: env, currentDirectory: cwd)
    }

    private func canonicalPath(_ path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let parent = (path as NSString).deletingLastPathComponent
        let base = (path as NSString).lastPathComponent
        if !parent.isEmpty, parent != path {
            return canonicalPath(parent) + "/" + base
        }
        return path
    }

    private func expectedStableHelper(_ scratch: Scratch) -> URL {
        URL(fileURLWithPath: canonicalPath(scratch.stableDir.path)
            + "/dshbar-status-writer")
    }

    private func readSettings(_ scratch: Scratch) throws -> [String: Any] {
        try ClaudeTestSupport.jsonObject(Data(contentsOf: scratch.settings))
    }

    private func hooks(_ root: [String: Any]) throws -> [String: Any] {
        guard let hooks = root["hooks"] as? [String: Any] else { throw Failure("settings has no hooks object") }
        return hooks
    }

    private func handlers(inGroup group: Any) -> [[String: Any]] {
        guard let dict = group as? [String: Any],
              let handlers = dict["hooks"] as? [[String: Any]] else { return [] }
        return handlers
    }

    private func expectCanonicalHandler(_ handler: [String: Any], event: String,
                                        help: String, stableHelper: String,
                                        sourceLocation: SourceLocation = #_sourceLocation) {
        let comment = Comment(rawValue: help)
        #expect(handler["type"] as? String == "command", comment, sourceLocation: sourceLocation)
        #expect(handler["command"] as? String == stableHelper, comment, sourceLocation: sourceLocation)
        #expect(handler["args"] as? [String] == ["claude-hook"], comment, sourceLocation: sourceLocation)
        let timeout = (handler["timeout"] as? NSNumber)?.intValue
        if event == "MessageDisplay" {
            #expect(timeout == 2, comment, sourceLocation: sourceLocation)
        } else if event == "SessionEnd" {
            #expect(handler["timeout"] == nil, comment, sourceLocation: sourceLocation)
        } else {
            #expect(timeout == 5, comment, sourceLocation: sourceLocation)
        }
        #expect(handler["async"] == nil, comment, sourceLocation: sourceLocation)
        #expect(handler["onFailure"] == nil, comment, sourceLocation: sourceLocation)
        let expectedKeys: Set<String> = event == "SessionEnd"
            ? ["type", "command", "args"] : ["type", "command", "args", "timeout"]
        #expect(Set(handler.keys) == expectedKeys, comment, sourceLocation: sourceLocation)
    }

    private func expectCanonicalEvents(_ root: [String: Any],
                                       stableHelper: String) throws {
        let hooks = try hooks(root)
        let events = Self.allEvents
        #expect(Set(hooks.keys) == Set(events))
        for event in events {
            guard let groups = hooks[event] as? [[String: Any]] else {
                throw Failure("event \(event) has no group array")
            }
            #expect(groups.count == 1)
            guard let group = groups.first else { throw Failure("event \(event) has no group") }
            #expect(group["matcher"] == nil)
            #expect(Set(group.keys) == ["hooks"])
            let eventHandlers = handlers(inGroup: group)
            #expect(eventHandlers.count == 1)
            if let handler = eventHandlers.first {
                expectCanonicalHandler(handler, event: event, help: event, stableHelper: stableHelper)
            }
        }
    }

    private func canonicalJSON(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    // MARK: - Tests

    @Test func testVersionGateRequiresAtLeast21335() throws {
        // 2.1.335 floor: all 13 events including Interrupt, explicit PATH resolution works.
        let modern = try makeScratch(version: "2.1.335", settings: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(modern) }
        let modernResult = try runInstaller(modern, passHelper: true, passClaude: false, usePATHForClaude: true)
        #expect(modernResult.status == 0, "stderr: \(String(decoding: modernResult.stderr, as: UTF8.self))")
        #expect(modernResult.stderr.isEmpty)
        let modernOut = String(decoding: modernResult.stdout, as: UTF8.self)
        #expect(modernOut.contains("Installed"))
        #expect(modernOut.contains("Events: 13"))
        #expect(modernOut.contains("Restart Claude Code"))
        let stable = expectedStableHelper(modern)
        #expect(stable.path.contains("/ClaudeHooks/dshbar-status-writer"))
        #expect(manager.isExecutableFile(atPath: stable.path))
        #expect(ClaudeTestSupport.fileMode(stable.path) == 0o755)
        #expect(ClaudeTestSupport.fileMode(modern.stableDir.path) == 0o700)
        #expect(ClaudeTestSupport.fileMode(modern.support.path) == 0o700)
        var info = stat()
        #expect(stat(stable.path, &info) == 0 && info.st_uid == getuid())
        try expectCanonicalEvents(try readSettings(modern), stableHelper: stable.path)
        #expect(try readSettings(modern)["theme"] as? String == "dark")

        // A later 2.x release includes all 13 events as well.
        let future = try makeScratch(version: "2.2.1", settings: Data("{}".utf8))
        defer { cleanup(future) }
        let futureResult = try runInstaller(future)
        #expect(futureResult.status == 0, "stderr: \(String(decoding: futureResult.stderr, as: UTF8.self))")
        try expectCanonicalEvents(try readSettings(future),
                                  stableHelper: expectedStableHelper(future).path)

        // Any version below 2.1.335 is refused untouched: no degraded install,
        // no helper copy, no backup, no settings rewrite.
        let rejectedVersions = ["2.1.334", "2.1.330", "2.1.214", "2.1.145", "2.0.9"]
        for version in rejectedVersions {
            let unsupported = try makeScratch(version: version,
                                               settings: Data("{\"theme\":\"dark\"}".utf8))
            defer { cleanup(unsupported) }
            #expect(chmod(unsupported.settings.path, 0o640) == 0)
            let originalUnsupported = try Data(contentsOf: unsupported.settings)
            let unsupportedResult = try runInstaller(unsupported)
            #expect(unsupportedResult.status != 0, "version \(version)")
            #expect(unsupportedResult.stdout.isEmpty, "version \(version)")
            let errorText = String(decoding: unsupportedResult.stderr, as: UTF8.self)
            #expect(errorText.contains("2.1.335"), "version \(version): \(errorText)")
            #expect(errorText.contains("CLAUDE_PID"), "version \(version): \(errorText)")
            #expect(errorText.contains("Stop"), "version \(version): \(errorText)")
            #expect(errorText.contains("Interrupt"), "version \(version): \(errorText)")
            #expect(try Data(contentsOf: unsupported.settings) == originalUnsupported,
                    "version \(version)")
            #expect(ClaudeTestSupport.fileMode(unsupported.settings.path) == 0o640,
                    "version \(version)")
            #expect(!manager.fileExists(atPath: unsupported.stableDir.path), "version \(version)")
            #expect(!manager.fileExists(atPath: unsupported.backup.path), "version \(version)")
            #expect(try manager.contentsOfDirectory(atPath: unsupported.config.path) == ["settings.json"],
                    "version \(version)")
        }
    }

    @Test func testInstallReinstallUninstallPreservesUserConfig() throws {
        let originalObject: [String: Any] = [
            "theme": "dark",
            "permissions": ["allow": ["Bash"], "deny": []],
            "customUnknown": [1, true, NSNull(), ["nested": "x"]] as [Any],
            "hooks": [
                "Notification": [
                    ["matcher": "*", "hooks": [
                        ["type": "command", "command": "/usr/local/bin/notify", "args": ["a"]],
                    ]],
                ],
                "PreToolUse": [
                    ["matcher": "Bash", "hooks": [
                        ["type": "command", "command": "/usr/local/bin/user-pre"],
                    ]],
                    ["hooks": [
                        ["type": "command", "command": "/usr/local/bin/user-mixed"],
                        ["type": "command",
                         "command": "/Applications/DshBar.app/Contents/Helpers/dshbar-status-writer",
                         "args": ["claude-hook"], "timeout": 5],
                    ]],
                    ["hooks": [
                        ["type": "command",
                         "command": "/Applications/DshBar.app/Contents/Helpers/dshbar-status-writer",
                         "args": ["claude-hook"], "timeout": 5],
                    ]],
                ],
                "Stop": [
                    ["hooks": [["type": "command", "command": "/usr/local/bin/user-stop"]]],
                ],
            ],
        ]
        let originalData = try JSONSerialization.data(withJSONObject: originalObject,
                                                      options: [.prettyPrinted, .sortedKeys])
        let scratch = try makeScratch(version: "2.1.335", settings: originalData)
        defer { cleanup(scratch) }
        #expect(chmod(scratch.settings.path, 0o640) == 0)
        let stable = expectedStableHelper(scratch)

        let install = try runInstaller(scratch)
        #expect(install.status == 0, "stderr: \(String(decoding: install.stderr, as: UTF8.self))")
        #expect(manager.fileExists(atPath: scratch.backup.path))
        #expect(try Data(contentsOf: scratch.backup) == originalData)
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)
        let installed = try readSettings(scratch)
        for key in ["theme", "permissions", "customUnknown"] {
            let expected = try canonicalJSON([key: try #require(originalObject[key])])
            let actual = try canonicalJSON([key: try #require(installed[key])])
            #expect(actual == expected, "unrelated key changed: \(key)")
        }
        let installedHooks = try hooks(installed)
        // Notification user group is untouched.
        let notification = try #require(installedHooks["Notification"] as? [[String: Any]])
        #expect(notification.count == 1)
        #expect(try canonicalJSON(notification) == canonicalJSON(try #require((originalObject["hooks"] as? [String: Any])?["Notification"])))
        // PreToolUse: mixed group keeps user handler, stale-only group dropped, canonical appended last.
        let preTool = try #require(installedHooks["PreToolUse"] as? [[String: Any]])
        #expect(preTool.count == 3)
        #expect(preTool[0]["matcher"] as? String == "Bash")
        #expect(handlers(inGroup: preTool[0]).map { $0["command"] as? String } == ["/usr/local/bin/user-pre"])
        let mixedHandlers = handlers(inGroup: preTool[1])
        #expect(mixedHandlers.count == 1)
        #expect(mixedHandlers.first?["command"] as? String == "/usr/local/bin/user-mixed")
        #expect(preTool[1]["matcher"] == nil)
        let preCanonical = handlers(inGroup: preTool[2])
        #expect(preCanonical.count == 1)
        if let handler = preCanonical.first {
            expectCanonicalHandler(handler, event: "PreToolUse", help: "PreToolUse canonical", stableHelper: stable.path)
        }
        #expect(preTool[2]["matcher"] == nil)
        // Stop: user group preserved first, canonical appended.
        let stop = try #require(installedHooks["Stop"] as? [[String: Any]])
        #expect(stop.count == 2)
        #expect(handlers(inGroup: stop[0]).map { $0["command"] as? String } == ["/usr/local/bin/user-stop"])
        if let handler = handlers(inGroup: stop[1]).first {
            expectCanonicalHandler(handler, event: "Stop", help: "Stop canonical", stableHelper: stable.path)
        }
        // All remaining canonical events exist.
        for event in Self.allEvents {
            #expect(installedHooks[event] != nil, "missing \(event)")
            if !["Notification", "PreToolUse", "Stop"].contains(event) {
                let groups = try #require(installedHooks[event] as? [[String: Any]])
                #expect(groups.count == 1)
                if let handler = handlers(inGroup: groups[0]).first {
                    expectCanonicalHandler(handler, event: event, help: event, stableHelper: stable.path)
                }
            }
        }

        // Reinstall is a byte-for-byte, mtime-preserving no-op.
        let installedBytes = try Data(contentsOf: scratch.settings)
        let installedBackup = try Data(contentsOf: scratch.backup)
        let installedDate = try #require(
            try manager.attributesOfItem(atPath: scratch.settings.path)[.modificationDate] as? Date)
        let reinstall = try runInstaller(scratch)
        #expect(reinstall.status == 0, "stderr: \(String(decoding: reinstall.stderr, as: UTF8.self))")
        let reinstallOut = String(decoding: reinstall.stdout, as: UTF8.self)
        #expect(reinstallOut.contains("already up to date"))
        #expect(try Data(contentsOf: scratch.settings) == installedBytes)
        #expect(try Data(contentsOf: scratch.backup) == installedBackup)
        let reinstallDate = try #require(
            try manager.attributesOfItem(atPath: scratch.settings.path)[.modificationDate] as? Date)
        #expect(reinstallDate == installedDate)
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)

        // Uninstall removes only DshBar handlers and restores the user hooks, preserving mode.
        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status == 0, "stderr: \(String(decoding: uninstall.stderr, as: UTF8.self))")
        #expect(String(decoding: uninstall.stdout, as: UTF8.self).contains("Removed"))
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)
        // First-change backup is preserved through reinstall and uninstall.
        #expect(try Data(contentsOf: scratch.backup) == originalData)
        let uninstalled = try readSettings(scratch)
        for key in ["theme", "permissions", "customUnknown"] {
            let expected = try canonicalJSON([key: try #require(originalObject[key])])
            let actual = try canonicalJSON([key: try #require(uninstalled[key])])
            #expect(actual == expected)
        }
        let uninstalledHooks = try hooks(uninstalled)
        #expect(Set(uninstalledHooks.keys) == ["Notification", "PreToolUse", "Stop"])
        let uninstalledNotification = try #require(uninstalledHooks["Notification"] as? [[String: Any]])
        #expect(try canonicalJSON(uninstalledNotification) == canonicalJSON(notification))
        let uninstalledPre = try #require(uninstalledHooks["PreToolUse"] as? [[String: Any]])
        #expect(uninstalledPre.count == 2)
        #expect(handlers(inGroup: uninstalledPre[0]).map { $0["command"] as? String } == ["/usr/local/bin/user-pre"])
        #expect(handlers(inGroup: uninstalledPre[1]).map { $0["command"] as? String } == ["/usr/local/bin/user-mixed"])
        let uninstalledStop = try #require(uninstalledHooks["Stop"] as? [[String: Any]])
        #expect(uninstalledStop.count == 1)
        #expect(handlers(inGroup: uninstalledStop[0]).map { $0["command"] as? String } == ["/usr/local/bin/user-stop"])
        #expect(uninstalledHooks["Interrupt"] == nil && uninstalledHooks["SessionStart"] == nil)
        let uninstalledText = String(decoding: try Data(contentsOf: scratch.settings), as: UTF8.self)
        #expect(!uninstalledText.contains("ClaudeHooks"))
        #expect(!uninstalledText.contains("claude-hook"))

        // Idempotent uninstall: no rewrite, no mtime change.
        let uninstalledBytes = try Data(contentsOf: scratch.settings)
        let uninstalledDate = try #require(
            try manager.attributesOfItem(atPath: scratch.settings.path)[.modificationDate] as? Date)
        let secondUninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(secondUninstall.status == 0)
        #expect(String(decoding: secondUninstall.stdout, as: UTF8.self).contains("nothing changed"))
        #expect(try Data(contentsOf: scratch.settings) == uninstalledBytes)
        let secondDate = try #require(
            try manager.attributesOfItem(atPath: scratch.settings.path)[.modificationDate] as? Date)
        #expect(secondDate == uninstalledDate)
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)
    }

    @Test func testParseFailuresAbortUntouched() throws {
        let invalidPayloads: [Data] = [
            Data("not json{".utf8),
            Data("[]".utf8),
            Data("\"string\"".utf8),
            Data("{\"hooks\":[]}".utf8),
            Data("{\"hooks\":null}".utf8),
            Data("{\"hooks\":{\"Stop\":\"oops\"}}".utf8),
            Data(),
        ]
        for (index, payload) in invalidPayloads.enumerated() {
            let scratch = try makeScratch(version: "2.1.335", settings: payload)
            defer { cleanup(scratch) }
            #expect(chmod(scratch.settings.path, 0o640) == 0)
            let result = try runInstaller(scratch)
            #expect(result.status != 0, "case \(index)")
            #expect(result.stdout.isEmpty, "case \(index)")
            let errorText = String(decoding: result.stderr, as: UTF8.self)
            #expect(errorText.contains("claude-settings"), "case \(index): \(errorText)")
            #expect(try Data(contentsOf: scratch.settings) == payload, "case \(index)")
            #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)
            #expect(!manager.fileExists(atPath: scratch.backup.path), "case \(index)")
            #expect(!manager.fileExists(atPath: scratch.stableDir.path), "case \(index)")
            let configEntries = try manager.contentsOfDirectory(atPath: scratch.config.path)
            #expect(configEntries == ["settings.json"], "case \(index): \(configEntries)")
            // Uninstall also aborts untouched on parse failure.
            if index == 0 || index == 3 {
                let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
                #expect(uninstall.status != 0)
                #expect(try Data(contentsOf: scratch.settings) == payload)
                #expect(!manager.fileExists(atPath: scratch.backup.path))
            }
        }
    }

    @Test func testMissingSettingsCreatedWithPrivateModesAndIdempotentUninstall() throws {
        let scratch = try makeScratch(version: "2.1.335", settings: nil, createConfig: false)
        defer { cleanup(scratch) }
        #expect(!manager.fileExists(atPath: scratch.config.path))
        let install = try runInstaller(scratch)
        #expect(install.status == 0, "stderr: \(String(decoding: install.stderr, as: UTF8.self))")
        #expect(manager.fileExists(atPath: scratch.settings.path))
        #expect(ClaudeTestSupport.fileMode(scratch.config.path) == 0o700)
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o600)
        #expect(!manager.fileExists(atPath: scratch.backup.path))
        let installed = try readSettings(scratch)
        try expectCanonicalEvents(installed,
                                  stableHelper: expectedStableHelper(scratch).path)
        #expect(try manager.contentsOfDirectory(atPath: scratch.config.path) == ["settings.json"])

        // Uninstall on a file installed from missing: hooks key removed, file remains valid.
        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status == 0)
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o600)
        let uninstalled = try readSettings(scratch)
        #expect(uninstalled["hooks"] == nil)
        #expect(uninstalled.isEmpty)
        let uninstalledBytes = try Data(contentsOf: scratch.settings)
        let second = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(second.status == 0)
        #expect(String(decoding: second.stdout, as: UTF8.self).contains("nothing changed"))
        #expect(try Data(contentsOf: scratch.settings) == uninstalledBytes)

        // Uninstall with missing settings does not create config, settings or backup.
        let missing = try makeScratch(version: "2.1.335", settings: nil, createConfig: false)
        defer { cleanup(missing) }
        let missingUninstall = try runInstaller(missing, arguments: ["--uninstall"])
        #expect(missingUninstall.status == 0)
        #expect(String(decoding: missingUninstall.stdout, as: UTF8.self).contains("nothing changed"))
        #expect(!manager.fileExists(atPath: missing.config.path))
        #expect(!manager.fileExists(atPath: missing.settings.path))
        #expect(!manager.fileExists(atPath: missing.backup.path))
    }

    @Test func testVersionRefusalMissingAndUnparsable() throws {
        // Explicit missing claude path.
        let missingPath = try makeScratch(version: "2.1.335", settings: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(missingPath) }
        let original = try Data(contentsOf: missingPath.settings)
        let result = try runInstaller(missingPath, arguments: ["--claude", "/nonexistent/claude"],
                                      passClaude: false)
        #expect(result.status != 0)
        #expect(!manager.fileExists(atPath: missingPath.stableDir.path))
        #expect(try Data(contentsOf: missingPath.settings) == original)
        #expect(!manager.fileExists(atPath: missingPath.backup.path))

        // No claude on PATH.
        let missingPathClaude = try makeScratch(version: "2.1.335", settings: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(missingPathClaude) }
        let resultNoPath = try runInstaller(missingPathClaude, passHelper: true, passClaude: false,
                                            environment: ["PATH": "/usr/bin:/bin"])
        #expect(resultNoPath.status != 0)
        #expect(try Data(contentsOf: missingPathClaude.settings) == original)
        #expect(!manager.fileExists(atPath: missingPathClaude.stableDir.path))

        // Unparsable version output.
        let unparsable = try makeScratch(version: "2.1.335", settings: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(unparsable) }
        let resultUnparsable = try runInstaller(unparsable, environment: ["FAKE_CLAUDE_OUTPUT": "not a version"])
        #expect(resultUnparsable.status != 0)
        #expect(String(decoding: resultUnparsable.stderr, as: UTF8.self).contains("parse"))
        #expect(try Data(contentsOf: unparsable.settings) == original)
        #expect(!manager.fileExists(atPath: unparsable.stableDir.path))
        #expect(!manager.fileExists(atPath: unparsable.backup.path))

        // Failing claude --version command.
        let failing = try makeScratch(version: "2.1.335", settings: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(failing) }
        let resultFailing = try runInstaller(failing, environment: ["FAKE_CLAUDE_FAIL": "1"])
        #expect(resultFailing.status != 0)
        #expect(try Data(contentsOf: failing.settings) == original)
        #expect(!manager.fileExists(atPath: failing.stableDir.path))

        // Version with a leading product name still parses.
        let prefixed = try makeScratch(version: "2.1.335", settings: Data("{}".utf8))
        defer { cleanup(prefixed) }
        let resultPrefixed = try runInstaller(prefixed, environment: ["FAKE_CLAUDE_OUTPUT": "Claude Code 2.1.335"])
        #expect(resultPrefixed.status == 0)
        #expect((try hooks(try readSettings(prefixed)))["Interrupt"] != nil)
    }

    @Test func testManagedHookFlagsWarnAndArePreserved() throws {
        let settings = Data("{\"disableAllHooks\":true,\"allowManagedHooksOnly\":true,\"hooks\":{}}".utf8)
        let scratch = try makeScratch(version: "2.1.335", settings: settings)
        defer { cleanup(scratch) }
        let result = try runInstaller(scratch)
        #expect(result.status == 0, "stderr: \(String(decoding: result.stderr, as: UTF8.self))")
        let errorText = String(decoding: result.stderr, as: UTF8.self)
        #expect(errorText.contains("disableAllHooks"))
        #expect(errorText.contains("allowManagedHooksOnly"))
        #expect(errorText.contains("will not run"))
        let root = try readSettings(scratch)
        #expect(root["disableAllHooks"] as? Bool == true)
        #expect(root["allowManagedHooksOnly"] as? Bool == true)
        #expect(try hooks(root).count == Self.allEvents.count)
        // Backup contains the original flags-only settings.
        #expect(try Data(contentsOf: scratch.backup) == settings)
    }

    @Test func testHelperRejectsLegacyInterruptNoOptionAndAlwaysInstallsAllEvents() throws {
        let scratch = try makeScratch(version: "2.1.347", settings: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(scratch) }
        let original = try Data(contentsOf: scratch.settings)
        // Degraded 12-event install is not reachable: --interrupt no is a usage error and
        // leaves settings untouched.
        let rejected = try ClaudeTestSupport.runProcess(
            executable: helper,
            arguments: ["claude-settings", "install", "--settings", scratch.settings.path,
                        "--helper", helper.path, "--interrupt", "no"],
            environment: [:])
        #expect(rejected.status == 2)
        #expect(try Data(contentsOf: scratch.settings) == original)
        #expect(!manager.fileExists(atPath: scratch.backup.path))
        // A direct helper install still writes all 13 events (including Interrupt).
        let installed = try ClaudeTestSupport.runProcess(
            executable: helper,
            arguments: ["claude-settings", "install", "--settings", scratch.settings.path,
                        "--helper", helper.path],
            environment: [:])
        #expect(installed.status == 0, "stderr: \(String(decoding: installed.stderr, as: UTF8.self))")
        let root = try readSettings(scratch)
        #expect(Set(try hooks(root).keys) == Set(Self.allEvents))
        #expect(try hooks(root)["Interrupt"] != nil)
    }

    @Test func testStableHelperOnlyUninstallAndBundledAppResolution() throws {
        let scratch = try makeScratch(version: "2.1.335", settings: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(scratch) }
        let install = try runInstaller(scratch)
        #expect(install.status == 0)
        // Uninstall without --helper/--app from an unrelated cwd: the stable helper copy
        // is found and used even if no DshBar.app is visible.
        let stableUninstall = try runInstaller(scratch, arguments: ["--uninstall"],
                                               passHelper: false, passClaude: false,
                                               cwd: scratch.root)
        #expect(stableUninstall.status == 0, "stderr: \(String(decoding: stableUninstall.stderr, as: UTF8.self))")
        #expect(!(String(decoding: try Data(contentsOf: scratch.settings), as: UTF8.self).contains("claude-hook")))
        // A second uninstall still works because the stable helper remains.
        let secondUninstall = try runInstaller(scratch, arguments: ["--uninstall"],
                                               passHelper: false, passClaude: false,
                                               cwd: scratch.root)
        #expect(secondUninstall.status == 0)
        #expect(String(decoding: secondUninstall.stdout, as: UTF8.self).contains("nothing changed"))

        // Install again and uninstall explicitly with the stable helper as --helper.
        let reinstall = try runInstaller(scratch)
        #expect(reinstall.status == 0)
        let stable = expectedStableHelper(scratch)
        let explicitStable = try runInstaller(scratch, arguments: ["--uninstall", "--helper", stable.path],
                                              passHelper: false, passClaude: false)
        #expect(explicitStable.status == 0)
        #expect(!(String(decoding: try Data(contentsOf: scratch.settings), as: UTF8.self).contains("claude-hook")))

        // Enclosing bundle discovery: a fake DshBar.app runs its bundled installer with
        // no --app/--helper and uses its own Contents/Helpers/dshbar-status-writer.
        let bundleScratch = try makeScratch(version: "2.1.335", settings: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(bundleScratch) }
        let app = bundleScratch.root.appendingPathComponent("DshBar.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let macos = contents.appendingPathComponent("MacOS", isDirectory: true)
        let helpers = contents.appendingPathComponent("Helpers", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try manager.createDirectory(at: macos, withIntermediateDirectories: true)
        try manager.createDirectory(at: helpers, withIntermediateDirectories: true)
        try manager.createDirectory(at: resources, withIntermediateDirectories: true)
        let appBinary = macos.appendingPathComponent("DshBar")
        try Data("#!/bin/sh\n".utf8).write(to: appBinary)
        #expect(chmod(appBinary.path, 0o755) == 0)
        try Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>".utf8)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let bundledHelper = helpers.appendingPathComponent("dshbar-status-writer")
        try manager.copyItem(at: helper, to: bundledHelper)
        #expect(chmod(bundledHelper.path, 0o755) == 0)
        let bundledInstaller = resources.appendingPathComponent("install-claude-code-hooks.sh")
        try manager.copyItem(at: script, to: bundledInstaller)
        #expect(chmod(bundledInstaller.path, 0o755) == 0)
        let bundledRun = try runInstaller(bundleScratch, passHelper: false,
                                          scriptURL: bundledInstaller, cwd: bundleScratch.root)
        #expect(bundledRun.status == 0, "stderr: \(String(decoding: bundledRun.stderr, as: UTF8.self))")
        let bundledStable = expectedStableHelper(bundleScratch)
        try expectCanonicalEvents(try readSettings(bundleScratch),
                                  stableHelper: bundledStable.path)
        #expect(try Data(contentsOf: bundledStable) == Data(contentsOf: bundledHelper))
        let bundledUninstall = try runInstaller(bundleScratch, arguments: ["--uninstall"],
                                                passHelper: false, scriptURL: bundledInstaller,
                                                cwd: bundleScratch.root)
        #expect(bundledUninstall.status == 0)
        #expect(!(String(decoding: try Data(contentsOf: bundleScratch.settings), as: UTF8.self).contains("claude-hook")))

        // Explicit --app discovery using the repository installer.
        let appScratch = try makeScratch(version: "2.1.335", settings: Data("{}".utf8))
        defer { cleanup(appScratch) }
        let appRun = try runInstaller(appScratch, arguments: ["--app", app.path],
                                      passHelper: false, passClaude: true)
        #expect(appRun.status == 0, "stderr: \(String(decoding: appRun.stderr, as: UTF8.self))")
        #expect(try hooks(try readSettings(appScratch)).count == Self.allEvents.count)
    }
}
