import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct HerdrFocusTests {
    private func makeSnapshot(id: String = "41-11-1-0123456789abcdef", pid: Int32 = 41,
                              state: String = "ready", observed: UInt64 = 1_000,
                              turn: UInt64? = nil, outcome: String? = nil,
                              ended: UInt64? = nil) throws -> Snapshot {
        var object: [String: Any] = [
            "version": 2, "instance_id": id, "pid": pid,
            "process_start_sec": 11, "process_start_usec": 1,
            "revision": 1, "observed_uptime_ms": observed, "state": state,
        ]
        if let turn { object["turn"] = turn }
        if let outcome { object["turn_outcome"] = outcome }
        if let ended { object["turn_ended_uptime_ms"] = ended }
        return try JSONDecoder().decode(Snapshot.self,
                                        from: JSONSerialization.data(withJSONObject: object))
    }

    private func settled(id: String, pid: Int32, ended: UInt64 = 5_000,
                         observed: UInt64 = 5_100) throws -> Snapshot {
        try makeSnapshot(id: id, pid: pid, state: "ready", observed: observed,
                         turn: 1, outcome: "completed", ended: ended)
    }

    private let snapshotJSON = """
    {"id":"cli:api:snapshot","result":{"type":"session_snapshot","snapshot":{"version":"0.9.5","protocol":22,"focused_workspace_id":"w2","focused_tab_id":"w2:t55","focused_pane_id":"w2:p55","workspaces":[],"tabs":[{"tab_id":"w2:t55","label":"JobHunt","focused":true}],"panes":[{"pane_id":"w2:p55","tab_id":"w2:t55","focused":true}],"layouts":[],"agents":[]}}}
    """

    private let processInfoJSON = """
    {"id":"cli:pane:process_info","result":{"type":"pane_process_info","process_info":{"pane_id":"w2:p55","shell_pid":76719,"foreground_process_group_id":76934,"foreground_processes":[{"pid":76935,"name":"node"},{"pid":76934,"name":"dshrs"},{"pid":76935,"name":"node"}]}}}
    """

    // MARK: - Parsing

    @Test func testSnapshotParserReadsFocusedPaneAndTabID() throws {
        let pane = try #require(HerdrFocusParser.focusedPane(fromSnapshot: Data(snapshotJSON.utf8)))
        #expect(pane.paneID == "w2:p55")
        #expect(pane.tabID == "w2:t55")
        #expect(pane.foregroundPIDs.isEmpty)
    }

    @Test func testSnapshotParserFallsBackToFocusedPaneInFocusedTab() throws {
        let json = """
        {"result":{"snapshot":{"focused_tab_id":"w2:t54","focused_pane_id":null,"tabs":[{"tab_id":"w2:t54","label":"Review"}],"panes":[{"pane_id":"w2:p53","tab_id":"w2:t53","focused":true},{"pane_id":"w2:p54","tab_id":"w2:t54","focused":true}]}}}
        """
        let pane = try #require(HerdrFocusParser.focusedPane(fromSnapshot: Data(json.utf8)))
        #expect(pane.paneID == "w2:p54")
        #expect(pane.tabID == "w2:t54")
    }

    @Test func testSnapshotParserFailsClosedOnErrorMalformedOrEmpty() {
        let inputs = [
            #"{"id":"x","error":{"code":"invalid_request","message":"nope"}}"#,
            #"{"result":{"snapshot":{"focused_pane_id":"   ","focused_tab_id":null,"tabs":[],"panes":[]}}}"#,
            #"not json"#,
            #"{"result":{}}"#,
        ]
        for input in inputs {
            #expect(HerdrFocusParser.focusedPane(fromSnapshot: Data(input.utf8)) == nil, "\(input)")
        }
    }

    @Test func testProcessInfoParserReturnsSortedUniqueForegroundPIDsAndChecksPane() throws {
        let pids = try #require(HerdrFocusParser.foregroundPIDs(
            fromProcessInfo: Data(processInfoJSON.utf8), expectedPaneID: "w2:p55"))
        #expect(pids == [76934, 76935])
        // Shell PID is intentionally not used: only foreground process IDs can match a status
        // writer record.
        #expect(!pids.contains(76719))
        #expect(HerdrFocusParser.foregroundPIDs(fromProcessInfo: Data(processInfoJSON.utf8),
                                                expectedPaneID: "w2:p56") == nil)
        #expect(HerdrFocusParser.foregroundPIDs(fromProcessInfo: Data(#"{"error":{"message":"x"}}"#.utf8)) == nil)
        #expect(HerdrFocusParser.foregroundPIDs(fromProcessInfo: Data("not json".utf8)) == nil)
    }

    // MARK: - Resolver

    @Test func testResolverMatchesUniqueForegroundPID() throws {
        let first = try makeSnapshot(id: "first", pid: 41)
        let second = try makeSnapshot(id: "second", pid: 42)
        #expect(HerdrFocusResolver.sessionID(foregroundPIDs: [42], snapshots: [first, second]) == "second")
        #expect(HerdrFocusResolver.sessionID(foregroundPIDs: [42, 99], snapshots: [first, second]) == "second")
        #expect(HerdrFocusResolver.sessionID(foregroundPIDs: [], snapshots: [first, second]) == nil)
        #expect(HerdrFocusResolver.sessionID(foregroundPIDs: [99], snapshots: [first, second]) == nil)
        #expect(HerdrFocusResolver.sessionID(foregroundPIDs: [41, 42], snapshots: [first, second]) == nil,
                "multiple matching sessions are ambiguous")
        #expect(HerdrFocusResolver.sessionID(foregroundPIDs: [42], snapshots: []) == nil)
    }

    @Test func testResolverRejectsMultipleRootsSharingOnePID() throws {
        let rootA = try makeSnapshot(id: "41-11-1-0123456789abcdef", pid: 41)
        let rootB = try makeSnapshot(id: "41-11-1-fedcba9876543210", pid: 41)
        #expect(HerdrFocusResolver.sessionID(foregroundPIDs: [41], snapshots: [rootA, rootB]) == nil)
    }

    // MARK: - Selection

    @Test func testFocusedSessionWinsOverApprovalActiveAndAttentionTimer() throws {
        let approval = try makeSnapshot(id: "approval", pid: 2, state: "approval", observed: 200)
        let active = try makeSnapshot(id: "active", pid: 3, state: "generating", observed: 210)
        let focused = try settled(id: "focus", pid: 1, ended: 2_000, observed: 2_100)
        var selection = SessionSelection()
        _ = selection.update([approval, active], now: 2_200)

        #expect(selection.update([approval, active, focused], now: 2_300,
                                focusedSessionID: "focus")?.id == "focus")
        #expect(!selection.attentionOverridesActiveWork)
        #expect(selection.attentionDeadline == nil)

        // The attention timer callback recomputes through the stored focus, so an expiry cannot
        // steal the status bar back from the focused tab.
        #expect(selection.expireAttention(now: 20_000)?.id == "focus")
        #expect(selection.update([approval, active, focused], now: 20_100,
                                focusedSessionID: "focus")?.id == "focus")

        // Losing the focus mapping restores the existing automatic tiers.
        #expect(selection.update([approval, active, focused], now: 20_200,
                                focusedSessionID: nil)?.id == "approval")
    }

    @Test func testFocusedSessionBeatsPopoverHeldCompletion() throws {
        let active = try makeSnapshot(id: "active", pid: 1, state: "generating", observed: 100)
        let done = try settled(id: "done", pid: 2, ended: 200, observed: 250)
        var selection = SessionSelection()
        _ = selection.update([active], now: 100)
        #expect(selection.update([active, done], now: 300)?.id == "done")
        _ = selection.markDisplayedCompletionSeen(now: 400)

        #expect(selection.update([active, done], now: 500, holdCompletion: true,
                                focusedSessionID: "done")?.id == "done")
        // Switching Herdr focus while the popover is open moves to the newly focused session
        // instead of staying pinned to the previously displayed completion.
        #expect(selection.update([active, done], now: 600, holdCompletion: true,
                                focusedSessionID: "active")?.id == "active")
        #expect(selection.currentID == "active")
    }

    @Test func testManualSelectionAlwaysWinsAndMissingFocusFallsBack() throws {
        let approval = try makeSnapshot(id: "approval", pid: 2, state: "approval")
        let active = try makeSnapshot(id: "active", pid: 3, state: "generating")
        let focus = try makeSnapshot(id: "focus", pid: 1, state: "ready")
        var selection = SessionSelection()
        #expect(selection.update([approval, active, focus], now: 1_000,
                                focusedSessionID: "focus")?.id == "focus")

        selection.select("approval")
        #expect(selection.update([approval, active, focus], now: 1_100,
                                focusedSessionID: "focus")?.id == "approval")
        selection.select(nil)
        #expect(selection.update([approval, active, focus], now: 1_200,
                                focusedSessionID: "focus")?.id == "focus")

        // A stale/vanished focus id never invents a selection.
        #expect(selection.update([approval, active, focus], now: 1_300,
                                focusedSessionID: "ghost")?.id == "approval")
        // A stale manual id clears and focus takes over in the same update.
        selection.select("vanished")
        #expect(selection.update([approval, active, focus], now: 1_400,
                                focusedSessionID: "focus")?.id == "focus")
        #expect(selection.manualID == nil)
    }

    // MARK: - Location and CLI client

    @Test func testSocketAndExecutableResolution() {
        let home = "/Users/example"
        #expect(HerdrCLIClient.socketPath(environment: [:], homeDirectory: home)
                == "/Users/example/.config/herdr/herdr.sock")
        #expect(HerdrCLIClient.socketPath(environment: ["HERDR_SOCKET_PATH": " /tmp/custom.sock "],
                                         homeDirectory: home) == "/tmp/custom.sock")

        #expect(HerdrCLIClient.executablePath(environment: ["HERDR_BIN_PATH": "/custom/herdr"],
                                              homeDirectory: home) { $0 == "/custom/herdr" }
                == "/custom/herdr")
        #expect(HerdrCLIClient.executablePath(environment: ["PATH": "/a:/b"], homeDirectory: home) {
            $0 == "/b/herdr"
        } == "/b/herdr")
        #expect(HerdrCLIClient.executablePath(environment: [:], homeDirectory: home) {
            $0 == "/Users/example/.local/bin/herdr"
        } == "/Users/example/.local/bin/herdr")
        #expect(HerdrCLIClient.executablePath(environment: [:], homeDirectory: home) { _ in false } == nil)
    }

    @Test func testCLIClientInvokesSnapshotThenProcessInfoForFocusedPane() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-herdr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("herdr.sock")
        let script = directory.appendingPathComponent("herdr")
        let body = """
        #!/bin/sh
        if [ "$HERDR_SOCKET_PATH" != "\(socket.path)" ]; then exit 9; fi
        if [ "$1" = "api" ] && [ "$2" = "snapshot" ]; then
          printf '%s\\n' '\(snapshotJSON.trimmingCharacters(in: .whitespacesAndNewlines))'
          exit 0
        fi
        if [ "$1" = "pane" ] && [ "$2" = "process-info" ] && [ "$3" = "--pane" ] && [ "$4" = "w2:p55" ]; then
          printf '%s\\n' '\(processInfoJSON.trimmingCharacters(in: .whitespacesAndNewlines))'
          exit 0
        fi
        exit 1
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let client = HerdrCLIClient(environment: ["PATH": "/usr/bin:/bin"], homeDirectory: directory.path,
                                    executablePath: script.path, socketPath: socket.path,
                                    checkSocket: true, socketAvailable: { $0 == socket.path })
        let pane = try #require(client.fetchFocusedPane(timeout: 1))
        #expect(pane.paneID == "w2:p55")
        #expect(pane.tabID == "w2:t55")
        #expect(pane.foregroundPIDs == [76934, 76935])

        // A missing socket is checked before spawning the fake CLI.
        let offline = HerdrCLIClient(environment: ["PATH": "/usr/bin:/bin"], homeDirectory: directory.path,
                                     executablePath: script.path,
                                     socketPath: directory.appendingPathComponent("missing.sock").path,
                                     checkSocket: true, socketAvailable: { $0 == socket.path })
        #expect(offline.fetchFocusedPane(timeout: 1) == nil)
    }

    @Test func testCLIClientRejectsOversizeOutputOnFastExit() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-herdr-oversize-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("herdr")
        let body = """
        #!/bin/sh
        if [ "$1" = "api" ] && [ "$2" = "snapshot" ]; then
          /usr/bin/yes a | /usr/bin/head -c 1100000
          exit 0
        fi
        exit 1
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let client = HerdrCLIClient(environment: ["PATH": "/usr/bin:/bin"], homeDirectory: directory.path,
                                    executablePath: script.path, checkSocket: false)
        let started = Snapshot.monotonicMilliseconds()
        #expect(client.fetchFocusedPane(timeout: 2) == nil)
        let elapsed = Snapshot.monotonicMilliseconds() &- started
        #expect(elapsed < 2_000, "oversize output took too long: \(elapsed)ms")
    }

    @Test func testCLIClientTimesOutBoundedScript() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-herdr-slow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("herdr")
        try "#!/bin/sh\nexec /bin/sleep 5\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let client = HerdrCLIClient(environment: ["PATH": "/usr/bin:/bin"], homeDirectory: directory.path,
                                    executablePath: script.path, checkSocket: false)
        let started = Snapshot.monotonicMilliseconds()
        #expect(client.fetchFocusedPane(timeout: 0.15) == nil)
        let elapsed = Snapshot.monotonicMilliseconds() &- started
        #expect(elapsed < 1_500, "timed out too slowly: \(elapsed)ms")
    }

    // MARK: - CLI selection

    @Test func testCLIProviderSelectsFocusedSessionAboveAutomaticTiers() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-herdr-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["5"]
        try sleeper.run()
        defer {
            sleeper.terminate()
            sleeper.waitUntilExit()
        }
        let current = try #require(ProcessIdentity.live(pid: getpid()))
        let other = try #require(ProcessIdentity.live(pid: sleeper.processIdentifier))
        func rawNow() -> UInt64 {
            let offset = Int64(Snapshot.rawToMonotonicOffset())
            return UInt64(max(0, Int64(Snapshot.monotonicMilliseconds()) - offset))
        }
        @discardableResult
        func writeRecord(_ identity: ProcessIdentity, key: String, state: String,
                         project: String) throws -> String {
            let instanceID = "\(identity.instanceID)-\(key)"
            let object: [String: Any] = [
                "version": 2, "instance_id": instanceID, "pid": identity.pid,
                "process_start_sec": identity.seconds, "process_start_usec": identity.microseconds,
                "revision": 1, "observed_uptime_ms": rawNow(), "state": state,
                "project": project,
            ]
            let url = directory.appendingPathComponent("\(instanceID).json")
            try JSONSerialization.data(withJSONObject: object).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return instanceID
        }
        try writeRecord(current, key: "0123456789abcdef", state: "approval", project: "Approval")
        let parentID = try writeRecord(other, key: "fedcba9876543210", state: "ready",
                                       project: "Focused")
        let environment = ["DSHBAR_STATUS_DIR": directory.path]
        let focused = HerdrFocusedPane(paneID: "w2:p55", tabID: "w2:t55",
                                       foregroundPIDs: [other.pid])

        let withoutFocus = DshBarCommand.run(arguments: ["status", "--json"],
                                             environment: environment, appVersion: "0.2.0")
        let baseline = try JSONSerialization.jsonObject(with: Data(withoutFocus.standardOutput.utf8))
            as? [String: Any]
        let baselineSession = baseline?["session"] as? [String: Any]
        let baselineSnapshot = baselineSession?["snapshot"] as? [String: Any]
        #expect(baselineSnapshot?["state"] as? String == "approval")

        let withFocus = DshBarCommand.run(arguments: ["status", "--json"],
                                          environment: environment, appVersion: "0.2.0",
                                          herdrFocusProvider: { focused })
        let payload = try #require(JSONSerialization.jsonObject(with: Data(withFocus.standardOutput.utf8))
                                   as? [String: Any])
        let session = try #require(payload["session"] as? [String: Any])
        let snapshot = try #require(session["snapshot"] as? [String: Any])
        #expect(snapshot["state"] as? String == "ready")
        #expect(snapshot["instance_id"] as? String == parentID)

        let sessionsResult = DshBarCommand.run(arguments: ["sessions", "--json"],
                                               environment: environment, appVersion: "0.2.0",
                                               herdrFocusProvider: { focused })
        let sessionsPayload = try #require(JSONSerialization.jsonObject(
            with: Data(sessionsResult.standardOutput.utf8)) as? [String: Any])
        let sessions = try #require(sessionsPayload["sessions"] as? [[String: Any]])
        let showing = sessions.filter { $0["selected"] as? Bool == true }
        #expect(showing.count == 1)
        #expect((showing.first?["snapshot"] as? [String: Any])?["instance_id"] as? String == parentID)
    }
}
