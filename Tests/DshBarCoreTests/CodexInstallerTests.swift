import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct CodexInstallerTests {
    private typealias Failure = CodexTestSupport.Failure
    private typealias RunResult = CodexTestSupport.RunResult

    private let manager = FileManager.default
    private let helper: URL

    private static let allEvents = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest",
        "PreModelRequest", "PostModelRequest", "PreCompact", "PostCompact", "Stop", "Interrupt",
        "SessionEnd",
    ]
    private static let basicEvents = allEvents.filter {
        $0 != "PreModelRequest" && $0 != "PostModelRequest"
    }

    init() throws {
        helper = try CodexTestSupport.locateHelper()
    }

    private func installerScript() throws -> URL {
        try ClaudeTestSupport.repoRoot().appendingPathComponent("scripts/install-codex-hooks.sh")
    }

    private struct Scratch {
        let root: URL
        let home: URL
        let config: URL
        let support: URL
        let bin: URL
        let codex: URL
        let hooks: URL
        let configToml: URL
        let stableDir: URL
        let stableHelper: URL
        let backup: URL
    }

    private func makeScratch(version: String = "0.177.4", hooks: Data? = nil,
                             createConfig: Bool = true, createSupport: Bool = true,
                             supportName: String = "support",
                             configToml: Data? = nil) throws -> Scratch {
        let root = try CodexTestSupport.scratchDirectory("codex-installer")
        let home = root.appendingPathComponent("home", isDirectory: true)
        let config = root.appendingPathComponent("codexhome", isDirectory: true)
        let support = root.appendingPathComponent(supportName, isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        try manager.createDirectory(at: bin, withIntermediateDirectories: false)
        if createConfig { try manager.createDirectory(at: config, withIntermediateDirectories: false) }
        if createSupport { try manager.createDirectory(at: support, withIntermediateDirectories: false) }
        let codex = bin.appendingPathComponent("codex")
        let fakeCodex = """
        #!/bin/sh
        if [ "${FAKE_CODEX_FAIL:-0}" = 1 ]; then
          echo "fake codex failure" >&2
          exit 7
        fi
        if [ -n "${FAKE_CODEX_OUTPUT:-}" ]; then
          printf '%s\\n' "$FAKE_CODEX_OUTPUT"
          exit 0
        fi
        printf 'codex-cli %s\\n' "${FAKE_CODEX_VERSION:-\(version)}"
        """
        try Data(fakeCodex.utf8).write(to: codex)
        #expect(chmod(codex.path, 0o755) == 0)
        let hooksURL = config.appendingPathComponent("hooks.json")
        if let hooks { try hooks.write(to: hooksURL) }
        let configTomlURL = config.appendingPathComponent("config.toml")
        if let configToml { try configToml.write(to: configTomlURL) }
        return Scratch(root: root, home: home, config: config, support: support, bin: bin,
                       codex: codex, hooks: hooksURL, configToml: configTomlURL,
                       stableDir: support.appendingPathComponent("CodexHooks", isDirectory: true),
                       stableHelper: support.appendingPathComponent("CodexHooks/dshbar-status-writer"),
                       backup: URL(fileURLWithPath: hooksURL.path + ".bak"))
    }

    private func cleanup(_ scratch: Scratch) {
        try? manager.removeItem(at: scratch.root)
    }

    private func runInstaller(_ scratch: Scratch, arguments: [String] = [],
                              passHelper: Bool = true, passCodex: Bool = true,
                              usePATHForCodex: Bool = false, scriptURL: URL? = nil,
                              cwd: URL? = nil, environment: [String: String] = [:]) throws -> RunResult {
        let installer = try scriptURL ?? installerScript()
        var args: [String] = []
        if passHelper { args += ["--helper", helper.path] }
        if passCodex && !usePATHForCodex { args += ["--codex", scratch.codex.path] }
        args += arguments
        var env: [String: String] = [
            "HOME": scratch.home.path,
            "CODEX_HOME": scratch.config.path,
            "DSHBAR_SUPPORT_DIR": scratch.support.path,
            "PATH": scratch.bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        for (key, value) in environment { env[key] = value }
        return try CodexTestSupport.runProcess(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [installer.path] + args,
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
        URL(fileURLWithPath: canonicalPath(scratch.stableDir.path) + "/dshbar-status-writer")
    }

    private func readHooks(_ scratch: Scratch) throws -> [String: Any] {
        try ClaudeTestSupport.jsonObject(Data(contentsOf: scratch.hooks))
    }

    private func hooks(_ root: [String: Any]) throws -> [String: Any] {
        guard let hooks = root["hooks"] as? [String: Any] else {
            throw Failure("hooks.json has no hooks object")
        }
        return hooks
    }

    private func handlers(inGroup group: Any) -> [[String: Any]] {
        guard let dict = group as? [String: Any],
              let handlers = dict["hooks"] as? [[String: Any]] else { return [] }
        return handlers
    }

    private func expectedCommand(helper: String) -> String {
        let safe = !helper.isEmpty && helper.unicodeScalars.allSatisfy { scalar in
            let value = scalar.value
            if (0x30...0x39).contains(value) || (0x41...0x5A).contains(value)
                || (0x61...0x7A).contains(value) { return true }
            return "/._-+:@%,".unicodeScalars.contains(scalar)
        }
        let token = safe ? helper : "'" + helper.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "exec " + token + " codex-hook"
    }

    private func expectCanonicalHandler(_ handler: [String: Any], event: String,
                                        helper stableHelper: String,
                                        sourceLocation: SourceLocation = #_sourceLocation) {
        let comment = Comment(rawValue: event)
        #expect(handler["type"] as? String == "command", comment, sourceLocation: sourceLocation)
        #expect(handler["command"] as? String == expectedCommand(helper: stableHelper),
                comment, sourceLocation: sourceLocation)
        let timeout = (handler["timeout"] as? NSNumber)?.intValue
        let expectedTimeout = event == "Interrupt" ? 1 : (event == "SessionEnd" ? 2 : 5)
        #expect(timeout == expectedTimeout, comment, sourceLocation: sourceLocation)
        #expect(Set(handler.keys) == ["type", "command", "timeout"], comment, sourceLocation: sourceLocation)
        for forbidden in ["args", "async", "onFailure", "statusMessage", "matcher",
                          "additionalContextLimit", "commandWindows"] {
            #expect(handler[forbidden] == nil, comment, sourceLocation: sourceLocation)
        }
    }

    private func expectCanonicalEvents(_ root: [String: Any], degraded: Bool,
                                       stableHelper: String) throws {
        let hooks = try hooks(root)
        let events = degraded ? Self.basicEvents : Self.allEvents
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
                expectCanonicalHandler(handler, event: event, helper: stableHelper)
            }
        }
    }

    private func canonicalJSON(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    // MARK: - Tests

    @Test func testVersionGateAndDegradedInstall() throws {
        // Full >= 0.177.4: 12 events, trust step, no warning, no config.toml created.
        let modern = try makeScratch(version: "0.177.4", hooks: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(modern) }
        let modernResult = try runInstaller(modern, passHelper: true, passCodex: false,
                                            usePATHForCodex: true)
        #expect(modernResult.status == 0, "stderr: \(String(decoding: modernResult.stderr, as: UTF8.self))")
        #expect(modernResult.stderr.isEmpty)
        let out = String(decoding: modernResult.stdout, as: UTF8.self)
        #expect(out.contains("Installed"))
        #expect(out.contains("Events: 12"))
        #expect(out.contains("Trust step (required): open codex, run /hooks, trust the DshBar entries."))
        #expect(out.contains("config.toml [hooks] is never written"))
        #expect(out.contains("Restart Codex"))
        #expect(!manager.fileExists(atPath: modern.configToml.path))
        let stable = expectedStableHelper(modern)
        #expect(stable.path.contains("/CodexHooks/dshbar-status-writer"))
        #expect(manager.isExecutableFile(atPath: stable.path))
        #expect(CodexTestSupport.fileMode(stable.path) == 0o755)
        #expect(CodexTestSupport.fileMode(modern.stableDir.path) == 0o700)
        #expect(CodexTestSupport.fileMode(modern.support.path) == 0o700)
        var info = stat()
        #expect(stat(stable.path, &info) == 0 && info.st_uid == getuid())
        try expectCanonicalEvents(try readHooks(modern), degraded: false, stableHelper: stable.path)
        #expect(try readHooks(modern)["theme"] as? String == "dark")

        // 0.177.4-alpha.1 is a pre-release of the full minimum: degraded.
        let prerelease = try makeScratch(version: "0.177.4-alpha.1", hooks: Data("{}".utf8))
        defer { cleanup(prerelease) }
        let preResult = try runInstaller(prerelease)
        #expect(preResult.status == 0)
        #expect(String(decoding: preResult.stdout, as: UTF8.self).contains("Events: 10"))
        #expect(String(decoding: preResult.stderr, as: UTF8.self).contains("0.177.4"))

        // 0.177.3: older than verified full minimum; basic 10 events, warning, upgrade note.
        let older = try makeScratch(version: "0.177.3", hooks: Data("{\"theme\":\"light\"}".utf8))
        defer { cleanup(older) }
        let olderResult = try runInstaller(older)
        #expect(olderResult.status == 0)
        let olderErr = String(decoding: olderResult.stderr, as: UTF8.self)
        #expect(olderErr.contains("0.177.4"))
        #expect(olderErr.contains("waiting status and output token metrics are omitted"))
        let olderOut = String(decoding: olderResult.stdout, as: UTF8.self)
        #expect(olderOut.contains("Events: 10"))
        #expect(olderOut.contains("degraded mode"))
        #expect(olderOut.contains("open codex, run /hooks, trust the DshBar entries"))
        let olderRoot = try readHooks(older)
        try expectCanonicalEvents(olderRoot, degraded: true, stableHelper: expectedStableHelper(older).path)
        #expect((try hooks(olderRoot))["PreModelRequest"] == nil)
        #expect((try hooks(olderRoot))["PostModelRequest"] == nil)
        #expect((try hooks(olderRoot))["SessionStart"] != nil)
        #expect((try hooks(olderRoot))["Interrupt"] != nil)
        #expect(!manager.fileExists(atPath: older.configToml.path))

        // < 0.164.0-alpha.4 predates model-request hooks: warning names both floors.
        for oldVersion in ["0.164.0-alpha.3", "0.146.0", "0.163.9"] {
            let old = try makeScratch(version: oldVersion, hooks: Data("{}".utf8))
            defer { cleanup(old) }
            let result = try runInstaller(old)
            #expect(result.status == 0, "version \(oldVersion)")
            let err = String(decoding: result.stderr, as: UTF8.self)
            #expect(err.contains("predates model-request hooks"), "version \(oldVersion)")
            #expect(err.contains("0.164.0-alpha.4"), "version \(oldVersion)")
            #expect(err.contains("0.177.4"), "version \(oldVersion)")
            #expect(err.contains("waiting status and output token metrics are omitted"),
                    "version \(oldVersion)")
            let root = try readHooks(old)
            try expectCanonicalEvents(root, degraded: true,
                                      stableHelper: expectedStableHelper(old).path)
            #expect((try hooks(root))["PreModelRequest"] == nil)
        }

        // 0.164.0-alpha.4 and 0.164.0 have model-request hooks on disk but not the
        // 0.177.4 fields; degraded with the upgrade warning (no "predates" message).
        for midVersion in ["0.164.0-alpha.4", "0.164.0", "0.170.0"] {
            let mid = try makeScratch(version: midVersion, hooks: Data("{}".utf8))
            defer { cleanup(mid) }
            let result = try runInstaller(mid)
            #expect(result.status == 0, "version \(midVersion)")
            let err = String(decoding: result.stderr, as: UTF8.self)
            #expect(err.contains("0.177.4"), "version \(midVersion)")
            #expect(!err.contains("predates model-request hooks"), "version \(midVersion)")
            try expectCanonicalEvents(try readHooks(mid), degraded: true,
                                      stableHelper: expectedStableHelper(mid).path)
        }

        // A later release stays full, including the prefixed version output form.
        let future = try makeScratch(version: "0.180.0", hooks: Data("{}".utf8))
        defer { cleanup(future) }
        let futureResult = try runInstaller(future)
        #expect(futureResult.status == 0)
        #expect(futureResult.stderr.isEmpty)
        try expectCanonicalEvents(try readHooks(future), degraded: false,
                                  stableHelper: expectedStableHelper(future).path)
        #expect(String(decoding: futureResult.stdout, as: UTF8.self).contains("Events: 12"))
    }

    @Test func testInstallReinstallUninstallPreservesUserConfigAndConfigToml() throws {
        let originalObject: [String: Any] = [
            "description": "my hooks",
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
                         "command": "exec /Applications/DshBar.app/Contents/Helpers/dshbar-status-writer codex-hook",
                         "timeout": 5],
                    ]],
                    ["hooks": [
                        ["type": "command",
                         "command": "exec /Applications/DshBar.app/Contents/Helpers/dshbar-status-writer codex-hook",
                         "timeout": 5],
                    ]],
                ],
                "Stop": [
                    ["hooks": [["type": "command", "command": "/usr/local/bin/user-stop"]]],
                ],
            ],
        ]
        let originalData = try JSONSerialization.data(withJSONObject: originalObject,
                                                      options: [.prettyPrinted, .sortedKeys])
        let configToml = Data("model = \"gpt-5\"\n\n[hooks]\n".utf8)
        let scratch = try makeScratch(version: "0.177.4", hooks: originalData,
                                      configToml: configToml)
        defer { cleanup(scratch) }
        #expect(chmod(scratch.hooks.path, 0o640) == 0)
        let stable = expectedStableHelper(scratch)

        let install = try runInstaller(scratch)
        #expect(install.status == 0, "stderr: \(String(decoding: install.stderr, as: UTF8.self))")
        #expect(manager.fileExists(atPath: scratch.backup.path))
        #expect(try Data(contentsOf: scratch.backup) == originalData)
        #expect(try Data(contentsOf: scratch.configToml) == configToml)
        #expect(CodexTestSupport.fileMode(scratch.hooks.path) == 0o640)
        let installed = try readHooks(scratch)
        for key in ["description", "theme", "permissions", "customUnknown"] {
            let expected = try canonicalJSON([key: try #require(originalObject[key])])
            let actual = try canonicalJSON([key: try #require(installed[key])])
            #expect(actual == expected, "unrelated key changed: \(key)")
        }
        let installedHooks = try hooks(installed)
        let notification = try #require(installedHooks["Notification"] as? [[String: Any]])
        #expect(notification.count == 1)
        #expect(try canonicalJSON(notification) == canonicalJSON(
            try #require((originalObject["hooks"] as? [String: Any])?["Notification"])))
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
            expectCanonicalHandler(handler, event: "PreToolUse", helper: stable.path)
        }
        #expect(preTool[2]["matcher"] == nil)
        let stop = try #require(installedHooks["Stop"] as? [[String: Any]])
        #expect(stop.count == 2)
        #expect(handlers(inGroup: stop[0]).map { $0["command"] as? String } == ["/usr/local/bin/user-stop"])
        if let handler = handlers(inGroup: stop[1]).first {
            expectCanonicalHandler(handler, event: "Stop", helper: stable.path)
        }
        for event in Self.allEvents {
            #expect(installedHooks[event] != nil, "missing \(event)")
            if !["Notification", "PreToolUse", "Stop"].contains(event) {
                let groups = try #require(installedHooks[event] as? [[String: Any]])
                #expect(groups.count == 1)
                if let handler = handlers(inGroup: groups[0]).first {
                    expectCanonicalHandler(handler, event: event, helper: stable.path)
                }
            }
        }
        // No config.toml [hooks] declaration was added.
        #expect(try Data(contentsOf: scratch.configToml) == configToml)

        // Reinstall is a byte-for-byte, mtime-preserving no-op.
        let installedBytes = try Data(contentsOf: scratch.hooks)
        let installedBackup = try Data(contentsOf: scratch.backup)
        let installedDate = try #require(
            try manager.attributesOfItem(atPath: scratch.hooks.path)[.modificationDate] as? Date)
        let reinstall = try runInstaller(scratch)
        #expect(reinstall.status == 0, "stderr: \(String(decoding: reinstall.stderr, as: UTF8.self))")
        let reinstallOut = String(decoding: reinstall.stdout, as: UTF8.self)
        #expect(reinstallOut.contains("already up to date"))
        #expect(reinstallOut.contains("open codex, run /hooks, trust the DshBar entries"))
        #expect(try Data(contentsOf: scratch.hooks) == installedBytes)
        #expect(try Data(contentsOf: scratch.backup) == installedBackup)
        #expect(try Data(contentsOf: scratch.configToml) == configToml)
        let reinstallDate = try #require(
            try manager.attributesOfItem(atPath: scratch.hooks.path)[.modificationDate] as? Date)
        #expect(reinstallDate == installedDate)
        #expect(CodexTestSupport.fileMode(scratch.hooks.path) == 0o640)

        // Uninstall removes only DshBar handlers and restores the user hooks, preserving mode.
        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status == 0, "stderr: \(String(decoding: uninstall.stderr, as: UTF8.self))")
        #expect(String(decoding: uninstall.stdout, as: UTF8.self).contains("Removed"))
        #expect(CodexTestSupport.fileMode(scratch.hooks.path) == 0o640)
        #expect(try Data(contentsOf: scratch.backup) == originalData)
        #expect(try Data(contentsOf: scratch.configToml) == configToml)
        let uninstalled = try readHooks(scratch)
        for key in ["description", "theme", "permissions", "customUnknown"] {
            let expected = try canonicalJSON([key: try #require(originalObject[key])])
            let actual = try canonicalJSON([key: try #require(uninstalled[key])])
            #expect(actual == expected, "unrelated key changed after uninstall: \(key)")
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
        let uninstalledText = String(decoding: try Data(contentsOf: scratch.hooks), as: UTF8.self)
        #expect(!uninstalledText.contains("CodexHooks"))
        #expect(!uninstalledText.contains("codex-hook"))

        // Idempotent uninstall: no rewrite, no mtime change.
        let uninstalledBytes = try Data(contentsOf: scratch.hooks)
        let uninstalledDate = try #require(
            try manager.attributesOfItem(atPath: scratch.hooks.path)[.modificationDate] as? Date)
        let secondUninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(secondUninstall.status == 0)
        #expect(String(decoding: secondUninstall.stdout, as: UTF8.self).contains("nothing changed"))
        #expect(try Data(contentsOf: scratch.hooks) == uninstalledBytes)
        let secondDate = try #require(
            try manager.attributesOfItem(atPath: scratch.hooks.path)[.modificationDate] as? Date)
        #expect(secondDate == uninstalledDate)
        #expect(CodexTestSupport.fileMode(scratch.hooks.path) == 0o640)
    }

    @Test func testSpaceInStableHelperPathIsQuotedAndRemoved() throws {
        let scratch = try makeScratch(version: "0.177.4", hooks: Data("{}".utf8),
                                      supportName: "Support Dir With Spaces")
        defer { cleanup(scratch) }
        let install = try runInstaller(scratch)
        #expect(install.status == 0, "stderr: \(String(decoding: install.stderr, as: UTF8.self))")
        let stable = expectedStableHelper(scratch)
        #expect(stable.path.contains(" "))
        let root = try readHooks(scratch)
        try expectCanonicalEvents(root, degraded: false, stableHelper: stable.path)
        let pre = try #require(try hooks(root)["PreToolUse"] as? [[String: Any]])
        let handler = try #require(handlers(inGroup: pre[0]).first)
        let command = try #require(handler["command"] as? String)
        #expect(command == "exec '\(stable.path)' codex-hook")
        // The command token is safely quoted and idempotent.
        let before = try Data(contentsOf: scratch.hooks)
        let reinstall = try runInstaller(scratch)
        #expect(reinstall.status == 0)
        #expect(try Data(contentsOf: scratch.hooks) == before)
        // Uninstall matches the quoted command and deletes the empty file.
        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status == 0, "stderr: \(String(decoding: uninstall.stderr, as: UTF8.self))")
        #expect(!manager.fileExists(atPath: scratch.hooks.path))
    }

    @Test func testUninstallDeletesEmptyHooksFileAndMissingIsNoOp() throws {
        let scratch = try makeScratch(version: "0.177.4", hooks: nil, createConfig: false)
        defer { cleanup(scratch) }
        #expect(!manager.fileExists(atPath: scratch.config.path))
        let install = try runInstaller(scratch)
        #expect(install.status == 0, "stderr: \(String(decoding: install.stderr, as: UTF8.self))")
        #expect(manager.fileExists(atPath: scratch.hooks.path))
        #expect(CodexTestSupport.fileMode(scratch.config.path) == 0o700)
        #expect(CodexTestSupport.fileMode(scratch.hooks.path) == 0o600)
        #expect(!manager.fileExists(atPath: scratch.backup.path))
        #expect(!manager.fileExists(atPath: scratch.configToml.path))
        #expect(try manager.contentsOfDirectory(atPath: scratch.config.path) == ["hooks.json"])
        try expectCanonicalEvents(try readHooks(scratch), degraded: false,
                                  stableHelper: expectedStableHelper(scratch).path)

        // Uninstall from a file that only holds our handlers deletes hooks.json.
        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status == 0, "stderr: \(String(decoding: uninstall.stderr, as: UTF8.self))")
        #expect(String(decoding: uninstall.stdout, as: UTF8.self).contains("deleted the now-empty hooks file"))
        #expect(!manager.fileExists(atPath: scratch.hooks.path))
        #expect(!manager.fileExists(atPath: scratch.backup.path))
        #expect(!manager.fileExists(atPath: scratch.configToml.path))
        #expect(try manager.contentsOfDirectory(atPath: scratch.config.path).isEmpty)
        let second = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(second.status == 0)
        #expect(String(decoding: second.stdout, as: UTF8.self).contains("nothing changed"))
        #expect(!manager.fileExists(atPath: scratch.hooks.path))

        // Uninstall with missing settings does not create config, hooks or backup.
        let missing = try makeScratch(version: "0.177.4", hooks: nil, createConfig: false)
        defer { cleanup(missing) }
        let missingUninstall = try runInstaller(missing, arguments: ["--uninstall"])
        #expect(missingUninstall.status == 0, "stderr: \(String(decoding: missingUninstall.stderr, as: UTF8.self))")
        #expect(String(decoding: missingUninstall.stdout, as: UTF8.self).contains("nothing changed"))
        #expect(!manager.fileExists(atPath: missing.config.path))
        #expect(!manager.fileExists(atPath: missing.hooks.path))
        #expect(!manager.fileExists(atPath: missing.backup.path))

        // Existing non-hooks top-level keys keep the file alive after uninstall.
        let withMeta = try makeScratch(version: "0.177.4", hooks: Data("{\"description\":\"keep\"}".utf8))
        defer { cleanup(withMeta) }
        #expect(try runInstaller(withMeta).status == 0)
        let metaUninstall = try runInstaller(withMeta, arguments: ["--uninstall"])
        #expect(metaUninstall.status == 0)
        #expect(manager.fileExists(atPath: withMeta.hooks.path))
        let metaRoot = try readHooks(withMeta)
        #expect(metaRoot["description"] as? String == "keep")
        #expect(metaRoot["hooks"] == nil)
    }

    @Test func testParseFailuresAbortUntouched() throws {
        let invalidPayloads: [Data] = [
            Data("not json{".utf8),
            Data("[]".utf8),
            Data("\"string\"".utf8),
            Data("{\"hooks\":[]}".utf8),
            Data("{\"hooks\":null}".utf8),
            Data("{\"hooks\":{\"Stop\":\"oops\"}}".utf8),
            Data("{\"hooks\":{\"PreModelRequest\":\"oops\"}}".utf8),
            Data(),
        ]
        for (index, payload) in invalidPayloads.enumerated() {
            let scratch = try makeScratch(version: "0.177.4", hooks: payload)
            defer { cleanup(scratch) }
            #expect(chmod(scratch.hooks.path, 0o640) == 0)
            let result = try runInstaller(scratch)
            #expect(result.status != 0, "case \(index)")
            #expect(result.stdout.isEmpty, "case \(index)")
            let errorText = String(decoding: result.stderr, as: UTF8.self)
            #expect(errorText.contains("codex-settings"), "case \(index): \(errorText)")
            #expect(try Data(contentsOf: scratch.hooks) == payload, "case \(index)")
            #expect(CodexTestSupport.fileMode(scratch.hooks.path) == 0o640)
            #expect(!manager.fileExists(atPath: scratch.backup.path), "case \(index)")
            #expect(!manager.fileExists(atPath: scratch.stableDir.path), "case \(index)")
            let configEntries = try manager.contentsOfDirectory(atPath: scratch.config.path)
            #expect(configEntries == ["hooks.json"], "case \(index): \(configEntries)")
            #expect(!manager.fileExists(atPath: scratch.configToml.path))
            if index == 0 || index == 3 || index == 6 {
                let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
                #expect(uninstall.status != 0, "uninstall case \(index)")
                #expect(try Data(contentsOf: scratch.hooks) == payload, "uninstall case \(index)")
                #expect(!manager.fileExists(atPath: scratch.backup.path), "uninstall case \(index)")
            }
        }
    }

    @Test func testVersionRefusalMissingUnparsableAndOutputFormats() throws {
        let original = Data("{\"theme\":\"dark\"}\n".utf8)
        // Explicit missing codex path.
        let missingPath = try makeScratch(version: "0.177.4", hooks: original)
        defer { cleanup(missingPath) }
        let result = try runInstaller(missingPath, arguments: ["--codex", "/nonexistent/codex"],
                                      passCodex: false)
        #expect(result.status != 0)
        #expect(!manager.fileExists(atPath: missingPath.stableDir.path))
        #expect(try Data(contentsOf: missingPath.hooks) == original)
        #expect(!manager.fileExists(atPath: missingPath.backup.path))

        // No codex on PATH.
        let missingPathCodex = try makeScratch(version: "0.177.4", hooks: original)
        defer { cleanup(missingPathCodex) }
        let resultNoPath = try runInstaller(missingPathCodex, passHelper: true, passCodex: false,
                                            environment: ["PATH": "/usr/bin:/bin"])
        #expect(resultNoPath.status != 0)
        #expect(try Data(contentsOf: missingPathCodex.hooks) == original)
        #expect(!manager.fileExists(atPath: missingPathCodex.stableDir.path))

        // Unparsable version output.
        let unparsable = try makeScratch(version: "0.177.4", hooks: original)
        defer { cleanup(unparsable) }
        let resultUnparsable = try runInstaller(unparsable,
                                                environment: ["FAKE_CODEX_OUTPUT": "not a version"])
        #expect(resultUnparsable.status != 0)
        #expect(String(decoding: resultUnparsable.stderr, as: UTF8.self).contains("parse"))
        #expect(try Data(contentsOf: unparsable.hooks) == original)
        #expect(!manager.fileExists(atPath: unparsable.stableDir.path))
        #expect(!manager.fileExists(atPath: unparsable.backup.path))

        // Failing codex --version command.
        let failing = try makeScratch(version: "0.177.4", hooks: original)
        defer { cleanup(failing) }
        let resultFailing = try runInstaller(failing, environment: ["FAKE_CODEX_FAIL": "1"])
        #expect(resultFailing.status != 0)
        #expect(try Data(contentsOf: failing.hooks) == original)
        #expect(!manager.fileExists(atPath: failing.stableDir.path))

        // Prefixed output forms still parse; the parsed version drives the gate.
        let prefixed = try makeScratch(version: "0.177.4", hooks: Data("{}".utf8))
        defer { cleanup(prefixed) }
        let resultPrefixed = try runInstaller(prefixed,
                                              environment: ["FAKE_CODEX_OUTPUT": "codex-cli 0.177.4"])
        #expect(resultPrefixed.status == 0, "stderr: \(String(decoding: resultPrefixed.stderr, as: UTF8.self))")
        #expect((try hooks(try readHooks(prefixed)))["PreModelRequest"] != nil)
        let prefixedOld = try makeScratch(version: "0.177.4", hooks: Data("{}".utf8))
        defer { cleanup(prefixedOld) }
        let resultPrefixedOld = try runInstaller(prefixedOld,
                                                 environment: ["FAKE_CODEX_OUTPUT": "codex-cli 0.146.0"])
        #expect(resultPrefixedOld.status == 0)
        #expect((try hooks(try readHooks(prefixedOld)))["PreModelRequest"] == nil)
    }

    @Test func testStableHelperOnlyUninstallBundledAppDiscoveryAndOverrides() throws {
        let scratch = try makeScratch(version: "0.177.4", hooks: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(scratch) }
        let install = try runInstaller(scratch)
        #expect(install.status == 0)
        // Uninstall without --helper/--codex/--app from an unrelated cwd: stable helper works
        // without querying codex (even with no codex on PATH).
        let stableUninstall = try runInstaller(
            scratch, arguments: ["--uninstall"], passHelper: false, passCodex: false,
            cwd: scratch.root, environment: ["PATH": "/usr/bin:/bin"])
        #expect(stableUninstall.status == 0, "stderr: \(String(decoding: stableUninstall.stderr, as: UTF8.self))")
        #expect(!(String(decoding: try Data(contentsOf: scratch.hooks), as: UTF8.self).contains("codex-hook")))
        let secondUninstall = try runInstaller(
            scratch, arguments: ["--uninstall"], passHelper: false, passCodex: false,
            cwd: scratch.root, environment: ["PATH": "/usr/bin:/bin"])
        #expect(secondUninstall.status == 0)
        #expect(String(decoding: secondUninstall.stdout, as: UTF8.self).contains("nothing changed"))

        // Explicit --hooks / --settings target override and CODEX_HOME default.
        let custom = try makeScratch(version: "0.177.4", hooks: nil)
        defer { cleanup(custom) }
        let customHooks = custom.root.appendingPathComponent("elsewhere/hooks.json")
        let customInstall = try runInstaller(custom, arguments: ["--hooks", customHooks.path])
        #expect(customInstall.status == 0, "stderr: \(String(decoding: customInstall.stderr, as: UTF8.self))")
        #expect(manager.fileExists(atPath: customHooks.path))
        #expect(!manager.fileExists(atPath: custom.hooks.path))
        let settingsAlias = custom.root.appendingPathComponent("alias/hooks.json")
        let aliasInstall = try runInstaller(custom, arguments: ["--settings", settingsAlias.path])
        #expect(aliasInstall.status == 0)
        #expect(manager.fileExists(atPath: settingsAlias.path))
        let aliasUninstall = try runInstaller(custom, arguments: ["--uninstall", "--settings", settingsAlias.path])
        #expect(aliasUninstall.status == 0)
        #expect(!manager.fileExists(atPath: settingsAlias.path))

        // Enclosing bundle discovery: a fake DshBar.app runs its bundled installer with
        // no --app/--helper and uses its own Contents/Helpers/dshbar-status-writer.
        let bundleScratch = try makeScratch(version: "0.177.4", hooks: Data("{\"theme\":\"dark\"}".utf8))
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
        let bundledInstaller = resources.appendingPathComponent("install-codex-hooks.sh")
        try manager.copyItem(at: try installerScript(), to: bundledInstaller)
        #expect(chmod(bundledInstaller.path, 0o755) == 0)
        let bundledRun = try runInstaller(bundleScratch, passHelper: false, scriptURL: bundledInstaller,
                                          cwd: bundleScratch.root)
        #expect(bundledRun.status == 0, "stderr: \(String(decoding: bundledRun.stderr, as: UTF8.self))")
        let bundledStable = expectedStableHelper(bundleScratch)
        try expectCanonicalEvents(try readHooks(bundleScratch), degraded: false,
                                  stableHelper: bundledStable.path)
        #expect(try Data(contentsOf: bundledStable) == Data(contentsOf: bundledHelper))
        let bundledUninstall = try runInstaller(bundleScratch, arguments: ["--uninstall"],
                                                passHelper: false, scriptURL: bundledInstaller,
                                                cwd: bundleScratch.root)
        #expect(bundledUninstall.status == 0, "stderr: \(String(decoding: bundledUninstall.stderr, as: UTF8.self))")
        #expect(!(String(decoding: try Data(contentsOf: bundleScratch.hooks), as: UTF8.self).contains("codex-hook")))

        // Explicit --app discovery using the repository installer.
        let appScratch = try makeScratch(version: "0.177.4", hooks: Data("{}".utf8))
        defer { cleanup(appScratch) }
        let appRun = try runInstaller(appScratch, arguments: ["--app", app.path],
                                      passHelper: false, passCodex: true)
        #expect(appRun.status == 0, "stderr: \(String(decoding: appRun.stderr, as: UTF8.self))")
        #expect(try hooks(try readHooks(appScratch)).count == Self.allEvents.count)
    }
}
