import Foundation
import Testing
@testable import DshBarCore

struct AgentConnectionTests {
    private let root: URL
    private let cleanup: TemporaryDirectory
    private let manager = FileManager.default
    private var home: String { root.appendingPathComponent("home").path }
    private var app: URL { root.appendingPathComponent("DshBar.app", isDirectory: true) }

    init() throws {
        let path = ClaudeCodeIntegration.canonicalPath(NSTemporaryDirectory()) + "/dshbar-agents-\(UUID().uuidString)"
        root = URL(fileURLWithPath: path, isDirectory: true)
        cleanup = TemporaryDirectory(root)
        try write("helper", to: "DshBar.app/Contents/Helpers/dshbar-status-writer", mode: 0o755)
        try write("plugin", to: "DshBar.app/Contents/Resources/harness-plugin/src/index.js")
        try write("{}", to: "DshBar.app/Contents/Resources/harness-plugin/package.json")
    }

    private func write(_ text: String, to path: String, mode: Int = 0o644) throws {
        let url = root.appendingPathComponent(path)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    // MARK: Codex

    private func codex() -> AgentConnection {
        AgentConnections.codex(environment: ["DSHBAR_CODEX": root.path + "/codex"], homeDirectory: home,
                               appBundleURL: app)
    }

    private func writeHooks(_ events: [String]) throws {
        let helper = home + "/Library/Application Support/DshBar/CodexHooks/dshbar-status-writer"
        let hooks = Dictionary(uniqueKeysWithValues: events.map {
            ($0, [["hooks": [["type": "command", "command": "exec '\(helper)' codex-hook"]]]])
        })
        let data = try JSONSerialization.data(withJSONObject: ["hooks": hooks])
        try write(String(decoding: data, as: UTF8.self), to: "home/.codex/hooks.json")
    }

    private let basic = ["SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
                         "PostToolUse", "PreCompact", "PostCompact", "Stop", "Interrupt"]

    @Test func testCodexStates() throws {
        try write("#!/bin/sh\necho codex-cli 0.170.0\n", to: "codex", mode: 0o755)
        #expect(codex().state == .disconnected)
        #expect(!codex().canDisconnect)

        try writeHooks(Array(basic.dropLast()))
        #expect(codex().state == .disconnected)
        #expect(codex().canDisconnect)

        try writeHooks(basic)
        #expect(codex().state == .outdated) // No helper yet.
        let helper = "home/Library/Application Support/DshBar/CodexHooks/dshbar-status-writer"
        try write("helper", to: helper, mode: 0o755)
        #expect(codex().state == .connected)

        // Codex was updated since: the hooks that need a newer Codex can be added now.
        try write("#!/bin/sh\necho codex-cli 0.177.4\n", to: "codex", mode: 0o755)
        #expect(codex().state == .outdated)
        try writeHooks(basic + ["PreModelRequest", "PostModelRequest"])
        #expect(codex().state == .connected)

        try write("older helper", to: helper, mode: 0o755)
        #expect(codex().state == .outdated)
    }

    @Test func testCodexPrefersACurrentCopy() throws {
        try write("#!/bin/sh\necho codex-cli 0.146.0\n", to: "old/codex", mode: 0o755)
        try write("#!/bin/sh\necho codex-cli 0.178.0\n", to: "new/codex", mode: 0o755)
        let connection = AgentConnections.codex(environment: ["PATH": "\(root.path)/old:\(root.path)/new"],
                                                homeDirectory: home, appBundleURL: app)
        #expect(connection.installArguments.prefix(2) == ["--codex", root.path + "/new/codex"])
    }

    @Test func testFullCodexVersion() {
        #expect(AgentConnections.isFullCodexVersion("codex-cli 0.177.4"))
        #expect(AgentConnections.isFullCodexVersion("codex-cli 0.178.0-alpha.1"))
        #expect(!AgentConnections.isFullCodexVersion("codex-cli 0.177.4-alpha.1"))
        #expect(!AgentConnections.isFullCodexVersion("codex-cli 0.99.0"))
        #expect(!AgentConnections.isFullCodexVersion("unknown"))
    }

    /// npm installs are scripts that need `node`, which is not on the PATH of an app opened from Finder.
    @Test func testClaudeCodeInstalledWithNpm() throws {
        try write("#!/usr/bin/env dshbar-test-node\n", to: "home/.local/bin/claude", mode: 0o755)
        try write("#!/bin/sh\necho '2.1.345 (Claude Code)'\n", to: "home/.local/bin/dshbar-test-node", mode: 0o755)
        let connections = AgentConnections.detect(
            environment: ["PATH": "/usr/bin:/bin", "DSHBAR_CLAUDE": home + "/.local/bin/claude"],
            homeDirectory: home, appBundleURL: app)
        #expect(connections.first?.state == .disconnected)
    }

    // MARK: Harness

    private func harness(desktop: Bool = true) -> AgentConnection {
        let environment = desktop ? ["DSHRS_DESKTOP_APP": root.path + "/Harness.app"] : ["DSHRS_HARNESS": "managed"]
        return AgentConnections.harness(environment: environment, homeDirectory: home, appBundleURL: app)
    }

    private func writeProfile(_ profile: String, in harnessHome: String = "home/.dsh", copy: String? = nil) throws {
        let dependencies = copy.map { #""dsh-plugin-dshbar":"file:\#(root.path)/\#($0)""# } ?? ""
        let bundles = copy == nil ? "" : #""dsh-plugin-dshbar""#
        try write(#"{"dependencies":{\#(dependencies)},"dsh":{"profile":{"bundles":[\#(bundles)]}}}"#,
                  to: "\(harnessHome)/profiles/\(profile)/package.json")
    }

    private func writeCopy(_ name: String, source: String = "plugin") throws {
        try write("helper", to: "\(name)/Helpers/dshbar-status-writer", mode: 0o755)
        try write(source, to: "\(name)/src/index.js")
        try write("{}", to: "\(name)/package.json")
    }

    @Test func testDesktopHarnessNeedsEveryProfileItUses() throws {
        try write("", to: "Harness.app/Contents/Resources/runtime/cli/bin/dsh", mode: 0o755)
        guard case .unavailable = harness().state else {
            Issue.record("Harness was never opened, so there is no profile to connect")
            return
        }
        try writeProfile("desktop")
        #expect(harness().state == .disconnected)

        try writeCopy("copy")
        try writeProfile("desktop", copy: "copy")
        #expect(harness().state == .connected)

        // sdk alone is what older installers did; the Desktop app never loads it.
        try writeProfile("desktop")
        try writeProfile("sdk", copy: "copy")
        #expect(harness().state == .disconnected)
        #expect(harness().canDisconnect)

        try writeProfile("desktop", copy: "copy")
        #expect(harness().state == .connected)
        try writeCopy("copy", source: "older plugin")
        #expect(harness().state == .outdated)
    }

    @Test func testManagedHarness() throws {
        #expect(harness(desktop: false).state == .notFound)
        let managed = "home/Library/Application Support/dshrs/harness-home"
        try manager.createDirectory(atPath: root.path + "/" + managed, withIntermediateDirectories: true)
        #expect(harness(desktop: false).state == .disconnected)
        try writeCopy("copy")
        try writeProfile("sdk", in: managed, copy: "copy")
        #expect(harness(desktop: false).state == .connected)
    }

    // MARK: Shared

    @Test func testOffers() {
        func offered(_ state: AgentConnection.State, dismissed: Bool) -> Bool {
            AgentConnection(agent: .codex, state: state).isOffered(dismissed: dismissed)
        }
        #expect(offered(.disconnected, dismissed: false))
        #expect(!offered(.disconnected, dismissed: true))
        #expect(offered(.outdated, dismissed: true))
        #expect(!offered(.connected, dismissed: false))
        #expect(!offered(.notFound, dismissed: false))
    }

    @Test func testSearchPathKeepsTheUsersOrder() {
        let path = AgentConnections.searchEnvironment(["PATH": "/opt/homebrew/bin:/bin"], homeDirectory: "/h")["PATH"]
        #expect(path == "/opt/homebrew/bin:/bin:/h/.local/bin:/usr/local/bin:/h/Library/pnpm")
    }

    @Test func testFailureShowsTheInstallersReason() {
        #expect(AgentConnections.failure(in: "noise\ninstall-codex-hooks: Codex CLI not found\ntrailing\n", agent: .codex)
                == "Codex: Codex CLI not found")
        #expect(AgentConnections.failure(in: "", agent: .codex) == "Could not change the Codex connection.")
        #expect(AgentConnections.failure(
            in: "install-harness-plugin: x reports version 9, but the bundled plugin requires engines.dsh 1; refusing",
            agent: .harness).contains("does not support the installed"))
    }
}
