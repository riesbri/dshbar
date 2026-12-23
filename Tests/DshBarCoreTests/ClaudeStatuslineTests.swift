import CryptoKit
import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct ClaudeStatuslineTests {
    private typealias Failure = ClaudeTestSupport.Failure
    private typealias RunResult = ClaudeTestSupport.RunResult

    private let root: URL
    private let statusDir: String
    private let manager = FileManager.default
    private let helper: URL
    private let sessionID = "statusline-session-40"

    init() throws {
        root = try ClaudeTestSupport.scratchDirectory("claude-statusline")
        statusDir = root.appendingPathComponent("dsh-status-v2").path
        helper = try ClaudeTestSupport.locateHelper()
    }

    private func cleanup() {
        try? manager.removeItem(at: root)
    }

    private func sendHook(_ payload: [String: Any], statusDirectory: String? = nil,
                          environment: [String: String] = [:]) throws -> RunResult {
        var env = ["DSHBAR_STATUS_DIR": statusDirectory ?? statusDir, "CLAUDE_PID": String(getpid())]
        for (key, value) in environment { env[key] = value }
        return try ClaudeTestSupport.runProcess(
            executable: helper, arguments: ["claude-hook"],
            stdin: try JSONSerialization.data(withJSONObject: payload), environment: env)
    }

    private func sendStatusline(_ payload: [String: Any]? = nil, raw: Data? = nil,
                                arguments: [String] = [], statusDirectory: String? = nil,
                                environment: [String: String] = [:],
                                removeEnvironment: [String] = []) throws -> RunResult {
        let data: Data
        if let raw {
            data = raw
        } else {
            data = try JSONSerialization.data(withJSONObject: payload ?? [:])
        }
        var env = ["DSHBAR_STATUS_DIR": statusDirectory ?? statusDir, "CLAUDE_PID": String(getpid())]
        for (key, value) in environment { env[key] = value }
        return try ClaudeTestSupport.runProcess(
            executable: helper, arguments: ["claude-statusline"] + arguments,
            stdin: data, environment: env, removeEnvironment: removeEnvironment)
    }

    private func expectSilentSuccess(_ result: RunResult) {
        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
    }

    private func recordFiles(_ directory: String? = nil) -> [String] {
        ((try? manager.contentsOfDirectory(atPath: directory ?? statusDir)) ?? [])
            .filter { $0.hasSuffix(".json") }.sorted()
    }

    private func recordBytes(_ directory: String? = nil) throws -> Data? {
        let files = recordFiles(directory)
        guard files.count == 1 else { return nil }
        return try Data(contentsOf: URL(fileURLWithPath: directory ?? statusDir).appendingPathComponent(files[0]))
    }

    private func recordData(_ directory: String? = nil) -> Data? {
        (try? recordBytes(directory)) ?? nil
    }

    private func recordText(_ directory: String? = nil) -> String {
        String(decoding: recordData(directory) ?? Data(), as: UTF8.self)
    }

    private func currentRecord(_ directory: String? = nil) throws -> [String: Any] {
        guard let data = try recordBytes(directory) else {
            throw Failure("expected one record in \(directory ?? statusDir)")
        }
        return try ClaudeTestSupport.jsonObject(data)
    }

    private func seedRecord(done: Bool, session: String? = nil) throws -> [String: Any] {
        let session = session ?? sessionID
        let events: [[String: Any]] = [
            ["hook_event_name": "SessionStart", "session_id": session, "source": "startup",
             "model": "claude-opus-5", "effort": ["level": "high"], "cwd": "/Users/tester/Projects/Alpha"],
            ["hook_event_name": "UserPromptSubmit", "session_id": session],
            ["hook_event_name": "MessageDisplay", "session_id": session, "delta": "hello"],
            ["hook_event_name": "Stop", "session_id": session, "background_tasks": [], "session_crons": []],
        ]
        let toSend = done ? events : Array(events.prefix(2))
        for object in toSend {
            expectSilentSuccess(try sendHook(object))
        }
        return try currentRecord()
    }

    private func double(_ record: [String: Any], _ key: String) -> Double? {
        (record[key] as? NSNumber)?.doubleValue
    }

    private func number(_ record: [String: Any], _ key: String) -> UInt64? {
        (record[key] as? NSNumber)?.uint64Value
    }

    private func canonicalJSON(_ value: Any?) -> Data? {
        guard let value, JSONSerialization.isValidJSONObject([value]) else { return nil }
        return try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys])
    }

    private func jsonEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (a?, b?): return canonicalJSON(a) == canonicalJSON(b)
        default: return false
        }
    }

    private func expectFieldsPreserved(_ before: [String: Any], _ after: [String: Any],
                                       except allowed: Set<String> = []) {
        for (key, value) in before where !allowed.contains(key) {
            #expect(jsonEqual(after[key], value), Comment(rawValue: "field \(key) changed"))
        }
    }

    private func writeStatuslineState(_ url: URL, command: String) throws {
        let state: [String: Any] = [
            "version": 1,
            "settings_path": root.appendingPathComponent("settings.json").path,
            "present": true,
            "original": ["type": "command", "command": command],
        ]
        try JSONSerialization.data(withJSONObject: state).write(to: url)
        #expect(chmod(url.path, 0o600) == 0)
    }

    private func paddedStatuslinePayload(extraBytes: Int) -> Data {
        var data = Data("{\"session_id\":\"\(sessionID)\",\"context_window\":{\"total_input_tokens\":1000,\"context_window_size\":10000},\"pad\":\"".utf8)
        data.append(Data(repeating: 0x41, count: extraBytes))
        data.append(Data("\"}".utf8))
        return data
    }

    // MARK: - Producer statusline mode

    @Test func testStatuslinePublishesHonestPercentWithoutDisturbingRecord() throws {
        defer { cleanup() }
        let before = try seedRecord(done: false)
        #expect(before["state"] as? String == "working")
        let payload: [String: Any] = [
            "session_id": sessionID,
            "context_window": [
                "total_input_tokens": 50000,
                "context_window_size": 200000,
                "used_percentage": 12.5,
                "remaining_percentage": 87.5,
                "total_output_tokens": 123,
            ],
            "cwd": "/Users/CANARY_PARENT_40/Project",
            "transcript_path": "/tmp/CANARY_TRANSCRIPT_40.jsonl",
        ]
        let result = try sendStatusline(payload, environment: ["SECRET_CANARY_ENV_40": "CANARY_ENV_40"])
        expectSilentSuccess(result)
        var record = try currentRecord()
        #expect(double(record, "context_percent") == 25.0)
        #expect(Set(record.keys) == Set(before.keys).union(["context_percent"]))
        expectFieldsPreserved(before, record)
        #expect(recordFiles().count == 1)
        #expect(ClaudeTestSupport.fileMode(statusDir) == 0o700)
        let fileName = try #require(recordFiles().first)
        #expect(ClaudeTestSupport.fileMode("\(statusDir)/\(fileName)") == 0o600)
        let text = recordText()
        for canary in [sessionID, "CANARY_PARENT_40", "CANARY_TRANSCRIPT_40", "CANARY_ENV_40",
                       "used_percentage", "remaining_percentage", "total_output_tokens"] {
            #expect(!text.contains(canary), "unexpected \(canary)")
        }
        let snapshot = try #require(
            StatusDirectory(path: statusDir, format: .v2, rawToMonotonic: { 0 }).snapshots().first)
        #expect(snapshot.context == 25.0)
        #expect(snapshot.state == .working)
        #expect(snapshot.revision == (number(before, "revision") ?? 0))

        // >= 2.1.336 style: used_percentage is auto-compact-window relative and differs
        // from total_input_tokens * 100 / context_window_size; the honest value wins.
        var newer = payload
        newer["context_window"] = [
            "total_input_tokens": 60000,
            "context_window_size": 200000,
            "used_percentage": 3.5,
            "remaining_percentage": 12.0,
        ]
        expectSilentSuccess(try sendStatusline(newer))
        record = try currentRecord()
        #expect(double(record, "context_percent") == 30.0)
        expectFieldsPreserved(before, record)
        // Repeating the same value is a no-op.
        let at30 = recordData()
        expectSilentSuccess(try sendStatusline(newer))
        #expect(recordData() == at30)

        // Non-integer honest result (no rounding to a different figure).
        var fractional = payload
        fractional["context_window"] = ["total_input_tokens": 33333, "context_window_size": 100000]
        expectSilentSuccess(try sendStatusline(fractional))
        record = try currentRecord()
        let percent = try #require(double(record, "context_percent"))
        #expect(abs(percent - 33.333) < 0.000001)
        expectFieldsPreserved(before, record)
    }

    @Test func testStatuslineNeverAltersSettledDoneOrTimingFields() throws {
        defer { cleanup() }
        let before = try seedRecord(done: true)
        #expect(before["state"] as? String == "ready")
        #expect(before["turn_outcome"] as? String == "completed")
        let beforeSnapshot = try #require(
            StatusDirectory(path: statusDir, format: .v2, rawToMonotonic: { 0 }).snapshots().first)
        #expect(beforeSnapshot.completion?.kind == .done)
        let payload: [String: Any] = [
            "session_id": sessionID,
            "context_window": ["total_input_tokens": 33333, "context_window_size": 100000,
                               "used_percentage": 1.0],
        ]
        expectSilentSuccess(try sendStatusline(payload))
        let after = try currentRecord()
        expectFieldsPreserved(before, after)
        #expect(Set(after.keys) == Set(before.keys).union(["context_percent"]))
        let protected = ["state", "turn", "turn_outcome", "turn_ended_uptime_ms", "turn_elapsed_ms",
                         "phase_elapsed_ms", "observed_uptime_ms", "revision", "tool_label",
                         "model", "reasoning_effort", "project", "pid", "process_start_sec",
                         "process_start_usec", "instance_id", "source", "version"]
        for key in protected {
            #expect(jsonEqual(after[key], before[key]), Comment(rawValue: "changed protected field \(key)"))
            #expect(after[key] != nil || before[key] == nil, Comment(rawValue: "field \(key) disappeared"))
        }
        let percent = try #require(double(after, "context_percent"))
        #expect(abs(percent - 33.333) < 0.000001)
        let snapshot = try #require(
            StatusDirectory(path: statusDir, format: .v2, rawToMonotonic: { 0 }).snapshots().first)
        #expect(snapshot.state == .ready)
        #expect(snapshot.completion?.kind == .done)
        #expect(snapshot.turnOutcome == "completed")
        #expect(snapshot.turn == beforeSnapshot.turn)
        #expect(snapshot.turnEndedUptimeMs == beforeSnapshot.turnEndedUptimeMs)
        #expect(snapshot.turnElapsedMs == beforeSnapshot.turnElapsedMs)
        #expect(snapshot.observedUptimeMs == beforeSnapshot.observedUptimeMs)
        #expect(snapshot.revision == beforeSnapshot.revision)
        #expect(snapshot.context != nil && abs((snapshot.context ?? 0) - 33.333) < 0.000001)
    }

    @Test func testStatuslineMissingRecordAndInvalidFieldsDoNotWrite() throws {
        defer { cleanup() }
        // Unknown session with no record: no-op, no directory creation.
        let missingStatus = root.appendingPathComponent("missing-v2").path
        let validPayload: [String: Any] = [
            "session_id": sessionID,
            "context_window": ["total_input_tokens": 1000, "context_window_size": 10000],
        ]
        let missingResult = try sendStatusline(validPayload, statusDirectory: missingStatus)
        expectSilentSuccess(missingResult)
        #expect(!manager.fileExists(atPath: missingStatus))

        _ = try seedRecord(done: true)
        let beforeBytes = try #require(recordData())
        let invalid: [Data] = [
            Data(),
            Data("not json".utf8),
            Data("[]".utf8),
            Data("\"string\"".utf8),
            Data("null".utf8),
            Data("{}".utf8),
            try JSONSerialization.data(withJSONObject: [
                "context_window": ["total_input_tokens": 1, "context_window_size": 10],
            ]),
            try JSONSerialization.data(withJSONObject: ["session_id": "", "context_window": ["total_input_tokens": 1, "context_window_size": 10]]),
            try JSONSerialization.data(withJSONObject: ["session_id": 42, "context_window": ["total_input_tokens": 1, "context_window_size": 10]] as [String: Any]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": "nope"]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": [Any]()]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["used_percentage": 42]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["total_input_tokens": 1]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["context_window_size": 100]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["total_input_tokens": "10", "context_window_size": 100]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["total_input_tokens": 10, "context_window_size": "100"]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["total_input_tokens": true, "context_window_size": 100]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["total_input_tokens": 10, "context_window_size": false]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["total_input_tokens": -1, "context_window_size": 100]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["total_input_tokens": 10, "context_window_size": 0]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["total_input_tokens": 10, "context_window_size": -100]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["total_input_tokens": NSNull(), "context_window_size": 100]]),
            try JSONSerialization.data(withJSONObject: ["session_id": sessionID, "context_window": ["total_input_tokens": 10, "context_window_size": NSNull()]]),
        ]
        for data in invalid {
            let result = try sendStatusline(raw: data)
            expectSilentSuccess(result)
            #expect(recordData() == beforeBytes, "invalid statusline payload changed record")
        }
        #expect(recordFiles().count == 1)
        #expect(!manager.fileExists(atPath: missingStatus))

        // Invalid payload after a valid context value leaves the prior value intact.
        expectSilentSuccess(try sendStatusline(validPayload))
        let withContext = try #require(recordData())
        expectSilentSuccess(try sendStatusline([
            "session_id": sessionID,
            "context_window": ["used_percentage": 77] as [String: Any],
        ]))
        #expect(recordData() == withContext)

        // Unknown session while another record exists does not create a second record.
        let otherSession: [String: Any] = [
            "session_id": "another-session-40",
            "context_window": ["total_input_tokens": 5, "context_window_size": 10],
        ]
        expectSilentSuccess(try sendStatusline(otherSession))
        #expect(recordFiles().count == 1)
        #expect(recordData() == withContext)
    }

    @Test func testStatuslineIdentityAndStoreFailuresFailClosed() throws {
        defer { cleanup() }
        _ = try seedRecord(done: true)
        let beforeBytes = try #require(recordData())
        let data = try JSONSerialization.data(withJSONObject: [
            "session_id": sessionID,
            "context_window": ["total_input_tokens": 1000, "context_window_size": 10000],
        ])

        for claim in ["1", "0", "-5", "+5", "abc", "99999999", " 123"] {
            let result = try ClaudeTestSupport.runProcess(
                executable: helper, arguments: ["claude-statusline"], stdin: data,
                environment: ["DSHBAR_STATUS_DIR": statusDir, "CLAUDE_PID": claim])
            expectSilentSuccess(result)
            #expect(recordData() == beforeBytes, "bad claim \(claim) changed record")
        }
        // Missing claim with no matching ancestor record is a no-op without a directory write.
        let noRecordData = try JSONSerialization.data(withJSONObject: [
            "session_id": "missing-claim-no-record-40",
            "context_window": ["total_input_tokens": 1000, "context_window_size": 10000],
        ])
        let missingClaim = try ClaudeTestSupport.runProcess(
            executable: helper, arguments: ["claude-statusline"], stdin: noRecordData,
            environment: ["DSHBAR_STATUS_DIR": statusDir], removeEnvironment: ["CLAUDE_PID"])
        expectSilentSuccess(missingClaim)
        #expect(recordData() == beforeBytes)
        #expect(recordFiles().count == 1)

        // Live sibling is not an ancestor.
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer {
            if sleeper.isRunning { sleeper.terminate() }
            sleeper.waitUntilExit()
        }
        let sibling = try ClaudeTestSupport.runProcess(
            executable: helper, arguments: ["claude-statusline"], stdin: data,
            environment: ["DSHBAR_STATUS_DIR": statusDir,
                          "CLAUDE_PID": String(sleeper.processIdentifier)])
        expectSilentSuccess(sibling)
        #expect(recordData() == beforeBytes)

        // Self claim via exec is rejected.
        let selfClaim = try ClaudeTestSupport.runProcess(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "export CLAUDE_PID=$$; exec \"$1\" claude-statusline", "sh", helper.path],
            stdin: data, environment: ["DSHBAR_STATUS_DIR": statusDir])
        expectSilentSuccess(selfClaim)
        #expect(recordData() == beforeBytes)

        // Unsafe status directory is refused silently.
        let unsafe = root.appendingPathComponent("unsafe-v2").path
        try manager.createDirectory(atPath: unsafe, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o755])
        let identity = try #require(ProcessIdentity.live(pid: getpid()))
        let name = try #require(RecordName(identity: identity, key: Self.expectedKey(sessionID)))
        let prior = try JSONSerialization.data(withJSONObject: [
            "version": 2, "instance_id": name.instanceID, "pid": Int(identity.pid),
            "process_start_sec": identity.seconds, "process_start_usec": identity.microseconds,
            "revision": 1, "observed_uptime_ms": 100, "state": "ready",
            "source": "claude-code", "turn": 1, "turn_outcome": "completed",
            "turn_ended_uptime_ms": 100, "turn_elapsed_ms": 50,
        ])
        let unsafeFile = URL(fileURLWithPath: unsafe).appendingPathComponent(name.fileName)
        try prior.write(to: unsafeFile)
        #expect(chmod(unsafeFile.path, 0o600) == 0)
        let unsafeResult = try ClaudeTestSupport.runProcess(
            executable: helper, arguments: ["claude-statusline"], stdin: data,
            environment: ["DSHBAR_STATUS_DIR": unsafe, "CLAUDE_PID": String(getpid())])
        expectSilentSuccess(unsafeResult)
        #expect(try Data(contentsOf: unsafeFile) == prior)
        #expect(ClaudeTestSupport.fileMode(unsafe) == 0o755)

        // Without CLAUDE_PID, an existing record whose filename identity is a live
        // ancestor is still updated (statusLine commands may not receive CLAUDE_PID).
        let fallback = try ClaudeTestSupport.runProcess(
            executable: helper, arguments: ["claude-statusline"], stdin: data,
            environment: ["DSHBAR_STATUS_DIR": statusDir],
            removeEnvironment: ["CLAUDE_PID"])
        expectSilentSuccess(fallback)
        #expect(double(try currentRecord(), "context_percent") == 10.0)
    }

    /// A nearer process that is merely named `claude` must not hide the ancestor that owns the
    /// record; otherwise the context update is dropped silently.
    @Test func testStatuslineWithoutClaimMatchesRecordOwnerPastOtherClaudeAncestor() throws {
        defer { cleanup() }
        _ = try seedRecord(done: true)
        let launcher = try TinyShellLauncher.make(named: "claude")
        let data = try JSONSerialization.data(withJSONObject: [
            "session_id": sessionID,
            "context_window": ["total_input_tokens": 1000, "context_window_size": 10000],
        ])
        let result = try ClaudeTestSupport.runProcess(
            executable: launcher, arguments: ["-c", "\"$HELPER\" claude-statusline"], stdin: data,
            environment: ["DSHBAR_STATUS_DIR": statusDir, "HELPER": helper.path],
            removeEnvironment: ["CLAUDE_PID"])
        expectSilentSuccess(result)
        #expect(double(try currentRecord(), "context_percent") == 10.0)
        #expect(recordFiles().count == 1)
    }

    private static func expectedKey(_ sessionID: String) -> String {
        let digest = SHA256.hash(data: Data(("claude:" + sessionID).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    @Test func testStatuslineCanaryPrivacyAndAllowlist() throws {
        defer { cleanup() }
        let before = try seedRecord(done: true)
        let canaries = [
            "CANARY_PROMPT_40", "CANARY_TRANSCRIPT_40", "CANARY_AGENT_TRANSCRIPT_40",
            "CANARY_CWD_40", "CANARY_PARENT_40", "CANARY_WORKSPACE_40", "CANARY_PROJECT_40",
            "CANARY_MODEL_40", "CANARY_DISPLAY_40", "CANARY_COST_40", "CANARY_TOOL_INPUT_40",
            "CANARY_TOOL_RESPONSE_40", "CANARY_LAST_40", "CANARY_TITLE_40", "CANARY_MESSAGE_40",
            "CANARY_ERROR_40", "CANARY_ENV_40",
        ]
        let payload: [String: Any] = [
            "session_id": sessionID,
            "hook_event_name": "Status",
            "context_window": [
                "total_input_tokens": 12345,
                "context_window_size": 50000,
                "used_percentage": 99.0,
                "remaining_percentage": 1.0,
                "total_output_tokens": 777,
                "current_usage": ["input_tokens": 12345],
            ],
            "cwd": "/Users/CANARY_PARENT_40/Projects/CANARY_CWD_40",
            "transcript_path": "/tmp/CANARY_TRANSCRIPT_40.jsonl",
            "agent_transcript_path": "/tmp/CANARY_AGENT_TRANSCRIPT_40.jsonl",
            "workspace": ["current_dir": "CANARY_WORKSPACE_40", "project_dir": "CANARY_PROJECT_40"],
            "model": ["id": "CANARY_MODEL_40", "display_name": "CANARY_DISPLAY_40"],
            "cost": ["total_cost_usd": 1.23, "total_duration_ms": 999, "note": "CANARY_COST_40"],
            "prompt": "CANARY_PROMPT_40",
            "tool_input": ["input": "CANARY_TOOL_INPUT_40"],
            "tool_response": "CANARY_TOOL_RESPONSE_40",
            "last_assistant_message": "CANARY_LAST_40",
            "session_title": "CANARY_TITLE_40",
            "message": "CANARY_MESSAGE_40",
            "error": "CANARY_ERROR_40",
        ]
        let result = try sendStatusline(payload, environment: ["SECRET_CANARY_ENV_40": "CANARY_ENV_40"])
        expectSilentSuccess(result)
        let after = try currentRecord()
        let percent = try #require(double(after, "context_percent"))
        #expect(abs(percent - (12345.0 * 100.0 / 50000.0)) < 0.000001)
        expectFieldsPreserved(before, after)
        #expect(Set(after.keys) == Set(before.keys).union(["context_percent"]))
        #expect(after["project"] as? String == "Alpha")
        #expect(after["model"] as? String == "claude-opus-5")
        let text = recordText()
        for canary in canaries + [sessionID] {
            #expect(!text.contains(canary), "leaked \(canary)")
        }
        for forbiddenKey in ["prompt", "transcript_path", "agent_transcript_path", "cwd",
                             "workspace", "cost", "model_display", "tool_input", "tool_response",
                             "last_assistant_message", "session_title", "message", "error",
                             "used_percentage", "remaining_percentage", "current_usage",
                             "total_output_tokens", "hook_event_name"] {
            #expect(after[forbiddenKey] == nil, "stored forbidden key \(forbiddenKey)")
        }
    }

    @Test func testHookUpdatesPreserveStatuslineContextUntilSessionReset() throws {
        defer { cleanup() }
        _ = try seedRecord(done: false)
        let payload: [String: Any] = [
            "session_id": sessionID,
            "context_window": ["total_input_tokens": 25000, "context_window_size": 100000],
        ]
        expectSilentSuccess(try sendStatusline(payload))
        #expect(double(try currentRecord(), "context_percent") == 25.0)

        expectSilentSuccess(try sendHook([
            "hook_event_name": "PreToolUse", "session_id": sessionID, "tool_name": "Bash",
        ]))
        var record = try currentRecord()
        #expect(double(record, "context_percent") == 25.0)
        #expect(record["state"] as? String == "tool")

        expectSilentSuccess(try sendHook(["hook_event_name": "UserPromptSubmit", "session_id": sessionID]))
        record = try currentRecord()
        #expect(double(record, "context_percent") == 25.0)
        #expect(number(record, "turn") == 2)

        expectSilentSuccess(try sendHook([
            "hook_event_name": "SessionStart", "session_id": sessionID, "source": "startup",
        ]))
        record = try currentRecord()
        #expect(record["context_percent"] == nil)
        #expect(record["state"] as? String == "ready")
    }

    @Test func testStatuslineOversizedStdinFailsClosedWithoutPublishing() throws {
        defer { cleanup() }
        _ = try seedRecord(done: true)
        let before = try #require(recordData())
        let oversized = paddedStatuslinePayload(extraBytes: 8 * 1024 * 1024)
        #expect(oversized.count > 8 * 1024 * 1024)
        let result = try sendStatusline(raw: oversized)
        expectSilentSuccess(result)
        #expect(recordData() == before)
    }

    @Test func testWrapLargeStdinIgnoringChildNoDeadlockAndOutputPreserved() throws {
        defer { cleanup() }
        _ = try seedRecord(done: false)

        let script = root.appendingPathComponent("ignore-stdin-status.sh")
        try Data("""
        #!/bin/sh
        # Deliberately ignore stdin and emit a large statusline payload.
        cat "$FAKE_LARGE_OUTPUT_FILE"
        printf 'USER_ERR_LINE\n' >&2
        exit 7
        """.utf8).write(to: script)
        #expect(chmod(script.path, 0o755) == 0)
        let expectedOutput = Data(String(repeating: "0123456789abcdef",
                                         count: 512 * 1024 / 16).utf8)
        let expectedOutputURL = root.appendingPathComponent("large-status-output.bin")
        try expectedOutput.write(to: expectedOutputURL)
        let stateURL = root.appendingPathComponent("wrap-state.json")
        try writeStatuslineState(stateURL, command: script.path)

        // 1 MiB of valid JSON exceeds a pipe buffer but stays under the 8 MiB parse cap.
        let payload = paddedStatuslinePayload(extraBytes: 1024 * 1024)
        let result = try sendStatusline(raw: payload,
                                        arguments: ["--wrap", "--state", stateURL.path],
                                        environment: ["FAKE_LARGE_OUTPUT_FILE": expectedOutputURL.path])
        #expect(result.status == 7)
        #expect(result.stdout == expectedOutput)
        #expect(result.stderr == Data("USER_ERR_LINE\n".utf8))
        #expect(double(try currentRecord(), "context_percent") == 10.0)
    }

    @Test func testWrapOversizedStdinSkipsPublishButForwardsByteIdenticalStdin() throws {
        defer { cleanup() }
        _ = try seedRecord(done: false)
        let before = try #require(recordData())
        let script = root.appendingPathComponent("hash-stdin-status.sh")
        try Data("""
        #!/bin/sh
        digest=$(shasum -a 256 | awk '{print $1}')
        printf 'DIGEST:%s' "$digest"
        """.utf8).write(to: script)
        #expect(chmod(script.path, 0o755) == 0)
        let stateURL = root.appendingPathComponent("oversized-wrap-state.json")
        try writeStatuslineState(stateURL, command: script.path)

        let oversized = paddedStatuslinePayload(extraBytes: 8 * 1024 * 1024)
        let digest = SHA256.hash(data: oversized)
            .map { String(format: "%02x", $0) }.joined()
        let result = try sendStatusline(raw: oversized,
                                        arguments: ["--wrap", "--state", stateURL.path])
        #expect(result.status == 0)
        #expect(result.stdout == Data("DIGEST:\(digest)".utf8))
        #expect(result.stderr.isEmpty)
        // Over the parse cap: publication fails closed while wrap still forwards
        // the full byte-identical stdin to the original command.
        #expect(recordData() == before)
    }

    @Test func testStatuslineStateFileSizeAndRegularFileChecks() throws {
        defer { cleanup() }
        _ = try seedRecord(done: true)
        let marker = root.appendingPathComponent("state-marker-status.sh")
        try Data("""
        #!/bin/sh
        printf 'ORIGINAL_RAN'
        """.utf8).write(to: marker)
        #expect(chmod(marker.path, 0o755) == 0)

        let validTarget = root.appendingPathComponent("valid-state-target.json")
        try writeStatuslineState(validTarget, command: marker.path)
        let symlink = root.appendingPathComponent("symlink-state.json")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: validTarget)

        let directoryState = root.appendingPathComponent("directory-state.json")
        try manager.createDirectory(at: directoryState, withIntermediateDirectories: false)

        let oversized = root.appendingPathComponent("oversized-state.json")
        var oversizedData = Data("{\"version\":1,\"settings_path\":\"/tmp/settings.json\",\"present\":true,\"original\":{\"type\":\"command\",\"command\":\"\(marker.path)\",\"pad\":\"".utf8)
        oversizedData.append(Data(repeating: 0x41, count: 1024 * 1024))
        oversizedData.append(Data("\"}}".utf8))
        try oversizedData.write(to: oversized)
        #expect(chmod(oversized.path, 0o600) == 0)

        for (index, path) in [oversized.path, symlink.path, directoryState.path].enumerated() {
            let percent = Double(11 + index)
            let payload: [String: Any] = [
                "session_id": sessionID,
                "context_window": ["total_input_tokens": Int(percent * 100),
                                   "context_window_size": 10000],
            ]
            let result = try sendStatusline(payload,
                                            arguments: ["--wrap", "--state", path])
            expectSilentSuccess(result)
            #expect(double(try currentRecord(), "context_percent") == percent,
                    "state path \(path) should be ignored without blocking publish")
        }
    }
}

@Suite
struct ClaudeStatuslineInstallerTests {
    private typealias Failure = ClaudeTestSupport.Failure
    private typealias RunResult = ClaudeTestSupport.RunResult

    private let manager = FileManager.default
    private let helper: URL
    private let script: URL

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
        let statusDir: URL
        let backup: URL
    }

    private func makeScratch(version: String = "2.1.335", settings: Data? = nil) throws -> Scratch {
        let root = try ClaudeTestSupport.scratchDirectory("claude-statusline-installer")
        let home = root.appendingPathComponent("home", isDirectory: true)
        let config = root.appendingPathComponent("config", isDirectory: true)
        let support = root.appendingPathComponent("support", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        try manager.createDirectory(at: config, withIntermediateDirectories: false)
        try manager.createDirectory(at: support, withIntermediateDirectories: false)
        try manager.createDirectory(at: bin, withIntermediateDirectories: false)
        let claude = bin.appendingPathComponent("claude")
        let fakeClaude = """
        #!/bin/sh
        printf '%s (Claude Code)\\n' "${FAKE_CLAUDE_VERSION:-\(version)}"
        """
        try Data(fakeClaude.utf8).write(to: claude)
        #expect(chmod(claude.path, 0o755) == 0)
        let settingsURL = config.appendingPathComponent("settings.json")
        if let settings { try settings.write(to: settingsURL) }
        return Scratch(
            root: root, home: home, config: config, support: support, bin: bin, claude: claude,
            settings: settingsURL,
            stableDir: support.appendingPathComponent("ClaudeHooks", isDirectory: true),
            stableHelper: support.appendingPathComponent("ClaudeHooks/dshbar-status-writer"),
            statusDir: root.appendingPathComponent("dsh-status-v2", isDirectory: true),
            backup: URL(fileURLWithPath: settingsURL.path + ".bak"))
    }

    private func cleanup(_ scratch: Scratch) {
        try? manager.removeItem(at: scratch.root)
    }

    private func runInstaller(_ scratch: Scratch, arguments: [String] = [],
                              environment: [String: String] = [:]) throws -> RunResult {
        var env: [String: String] = [
            "HOME": scratch.home.path,
            "CLAUDE_CONFIG_DIR": scratch.config.path,
            "DSHBAR_SUPPORT_DIR": scratch.support.path,
            "PATH": scratch.bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        for (key, value) in environment { env[key] = value }
        return try ClaudeTestSupport.runProcess(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [script.path, "--helper", helper.path, "--claude", scratch.claude.path] + arguments,
            environment: env)
    }

    private func canonicalPath(_ path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let parent = (path as NSString).deletingLastPathComponent
        let base = (path as NSString).lastPathComponent
        if !parent.isEmpty, parent != path { return canonicalPath(parent) + "/" + base }
        return path
    }

    private func expectedStableHelper(_ scratch: Scratch) -> URL {
        URL(fileURLWithPath: canonicalPath(scratch.stableDir.path) + "/dshbar-status-writer")
    }

    private func expectedStateDirectory(_ scratch: Scratch) -> URL {
        URL(fileURLWithPath: canonicalPath(scratch.stableDir.path) + "/statusline-state")
    }

    private func stateFiles(_ scratch: Scratch) -> [URL] {
        let directory = expectedStateDirectory(scratch)
        let names = (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted()
            .map { directory.appendingPathComponent($0) }
    }

    private func readSettings(_ scratch: Scratch) throws -> [String: Any] {
        try ClaudeTestSupport.jsonObject(Data(contentsOf: scratch.settings))
    }

    private func statusLine(_ root: [String: Any]) -> [String: Any]? {
        root["statusLine"] as? [String: Any]
    }

    private func canonicalJSON(_ value: Any?) -> Data? {
        guard let value, JSONSerialization.isValidJSONObject([value]) else { return nil }
        return try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys])
    }

    private func jsonEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (a?, b?): return canonicalJSON(a) == canonicalJSON(b)
        default: return false
        }
    }

    private func makeUserStatusScript(_ scratch: Scratch) throws -> URL {
        let url = scratch.root.appendingPathComponent("user-status.sh")
        let contents = """
        #!/bin/sh
        cat > "$FAKE_CAPTURE_FILE"
        printf 'USER_STATUS:%s' "${FAKE_STATUS_ENV:-missing}"
        """
        try Data(contents.utf8).write(to: url)
        #expect(chmod(url.path, 0o755) == 0)
        return url
    }

    private func seedDoneRecord(_ scratch: Scratch, session: String) throws -> [String: Any] {
        let events: [[String: Any]] = [
            ["hook_event_name": "SessionStart", "session_id": session, "source": "startup",
             "model": "claude-opus-5", "effort": ["level": "high"], "cwd": "/Users/tester/Projects/Alpha"],
            ["hook_event_name": "UserPromptSubmit", "session_id": session],
            ["hook_event_name": "MessageDisplay", "session_id": session, "delta": "hi"],
            ["hook_event_name": "Stop", "session_id": session, "background_tasks": [], "session_crons": []],
        ]
        for object in events {
            let result = try ClaudeTestSupport.runProcess(
                executable: helper, arguments: ["claude-hook"],
                stdin: try JSONSerialization.data(withJSONObject: object),
                environment: ["DSHBAR_STATUS_DIR": scratch.statusDir.path,
                              "CLAUDE_PID": String(getpid())])
            #expect(result.status == 0 && result.stdout.isEmpty && result.stderr.isEmpty)
        }
        return try currentRecord(scratch)
    }

    private func currentRecord(_ scratch: Scratch) throws -> [String: Any] {
        let names = ((try? manager.contentsOfDirectory(atPath: scratch.statusDir.path)) ?? [])
            .filter { $0.hasSuffix(".json") }
        guard names.count == 1 else { throw Failure("expected one status record, found \(names)") }
        return try ClaudeTestSupport.jsonObject(
            Data(contentsOf: scratch.statusDir.appendingPathComponent(names[0])))
    }

    private func runWrapper(_ scratch: Scratch, command: String, payload: Data,
                            environment: [String: String] = [:],
                            includePID: Bool = true) throws -> RunResult {
        var env: [String: String] = ["DSHBAR_STATUS_DIR": scratch.statusDir.path]
        if includePID { env["CLAUDE_PID"] = String(getpid()) }
        for (key, value) in environment { env[key] = value }
        return try ClaudeTestSupport.runProcess(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", command],
            stdin: payload, environment: env,
            removeEnvironment: includePID ? [] : ["CLAUDE_PID"])
    }

    private func double(_ record: [String: Any], _ key: String) -> Double? {
        (record[key] as? NSNumber)?.doubleValue
    }

    private func recordText(_ scratch: Scratch) -> String {
        let names = ((try? manager.contentsOfDirectory(atPath: scratch.statusDir.path)) ?? [])
            .filter { $0.hasSuffix(".json") }
        guard names.count == 1,
              let data = try? Data(contentsOf: scratch.statusDir.appendingPathComponent(names[0])) else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func expectFieldsPreserved(_ before: [String: Any], _ after: [String: Any],
                                       except allowed: Set<String> = []) {
        for (key, value) in before where !allowed.contains(key) {
            #expect(jsonEqual(after[key], value), Comment(rawValue: "field \(key) changed"))
        }
    }

    // MARK: - Installer wrap / restore

    @Test func testStatuslineWrapChainsUserCommandPublishesContextAndRestoresOriginal() throws {
        let scratch = try makeScratch()
        defer { cleanup(scratch) }
        let userScript = try makeUserStatusScript(scratch)
        let originalStatusLine: [String: Any] = [
            "type": "command",
            "command": userScript.path,
            "padding": 2,
            "refreshInterval": 30,
            "hideVimModeIndicator": true,
        ]
        let originalSettings: [String: Any] = [
            "theme": "dark",
            "statusLine": originalStatusLine,
            "hooks": [
                "Notification": [
                    ["hooks": [["type": "command", "command": "/usr/local/bin/notify"]]],
                ],
            ],
        ]
        let originalData = try JSONSerialization.data(withJSONObject: originalSettings,
                                                      options: [.prettyPrinted, .sortedKeys])
        try originalData.write(to: scratch.settings)
        #expect(chmod(scratch.settings.path, 0o640) == 0)
        let session = "wrap-session-40"
        let before = try seedDoneRecord(scratch, session: session)
        let beforeSnapshot = try #require(
            StatusDirectory(path: scratch.statusDir.path, format: .v2, rawToMonotonic: { 0 }).snapshots().first)
        #expect(beforeSnapshot.completion?.kind == .done)

        let install = try runInstaller(scratch, arguments: ["--statusline", "wrap"])
        #expect(install.status == 0, "stderr: \(String(decoding: install.stderr, as: UTF8.self))")
        #expect(install.stderr.isEmpty)
        let installOut = String(decoding: install.stdout, as: UTF8.self)
        #expect(installOut.contains("Statusline: wrap"))
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)
        #expect(try Data(contentsOf: scratch.backup) == originalData)
        let installed = try readSettings(scratch)
        let installedStatusLine = try #require(statusLine(installed))
        #expect(installedStatusLine["type"] as? String == "command")
        #expect((installedStatusLine["padding"] as? NSNumber)?.intValue == 2)
        #expect((installedStatusLine["refreshInterval"] as? NSNumber)?.intValue == 30)
        #expect(installedStatusLine["hideVimModeIndicator"] as? Bool == true)
        let wrapper = try #require(installedStatusLine["command"] as? String)
        let stable = expectedStableHelper(scratch)
        #expect(wrapper.contains(stable.path))
        #expect(wrapper.contains("claude-statusline"))
        #expect(wrapper.contains("--wrap"))
        #expect(wrapper.contains("--state"))
        #expect(wrapper != userScript.path)
        let installedHooks = try #require(installed["hooks"] as? [String: Any])
        #expect(installedHooks["Notification"] != nil)
        #expect(installedHooks["PreToolUse"] != nil)
        #expect(installedHooks["Interrupt"] != nil)

        // State directory/file privacy and original recording.
        let stateDir = expectedStateDirectory(scratch)
        #expect(manager.fileExists(atPath: stateDir.path))
        #expect(ClaudeTestSupport.fileMode(stateDir.path) == 0o700)
        let stateFile = try #require(stateFiles(scratch).first)
        #expect(ClaudeTestSupport.fileMode(stateFile.path) == 0o600)
        let stateObject = try ClaudeTestSupport.jsonObject(Data(contentsOf: stateFile))
        #expect(stateObject["present"] as? Bool == true)
        #expect(stateObject["settings_path"] as? String == scratch.settings.path)
        #expect(jsonEqual(stateObject["original"], originalStatusLine))

        // Execute the installed wrapper command exactly as Claude would (shell string,
        // statusLine JSON on stdin, inherited env). Fake user command proves stdin,
        // env and byte-identical stdout passthrough.
        let payload: [String: Any] = [
            "session_id": session,
            "context_window": [
                "total_input_tokens": 50000,
                "context_window_size": 200000,
                "used_percentage": 1.25,
            ],
            "transcript_path": "/tmp/CANARY_WRAP_TRANSCRIPT_40.jsonl",
            "cwd": "/Users/CANARY_WRAP_CWD_40/Project",
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        let captureURL = scratch.root.appendingPathComponent("captured-wrapper-stdin")
        let wrapped = try runWrapper(scratch, command: wrapper, payload: payloadData, environment: [
            "FAKE_CAPTURE_FILE": captureURL.path,
            "FAKE_STATUS_ENV": "present",
            "SECRET_CANARY_ENV_40": "CANARY_WRAP_ENV_40",
        ])
        #expect(wrapped.status == 0)
        #expect(wrapped.stdout == Data("USER_STATUS:present".utf8))
        #expect(wrapped.stderr.isEmpty)
        #expect(try Data(contentsOf: captureURL) == payloadData)
        let after = try currentRecord(scratch)
        #expect(double(after, "context_percent") == 25.0)
        expectFieldsPreserved(before, after)
        #expect(Set(after.keys) == Set(before.keys).union(["context_percent"]))
        let afterSnapshot = try #require(
            StatusDirectory(path: scratch.statusDir.path, format: .v2, rawToMonotonic: { 0 }).snapshots().first)
        #expect(afterSnapshot.completion?.kind == .done)
        #expect(afterSnapshot.turnOutcome == "completed")
        #expect(afterSnapshot.turnEndedUptimeMs == beforeSnapshot.turnEndedUptimeMs)
        #expect(afterSnapshot.turnElapsedMs == beforeSnapshot.turnElapsedMs)
        #expect(afterSnapshot.observedUptimeMs == beforeSnapshot.observedUptimeMs)
        #expect(afterSnapshot.revision == beforeSnapshot.revision)
        let afterText = recordText(scratch)
        #expect(!afterText.contains("CANARY_WRAP_TRANSCRIPT_40"))
        #expect(!afterText.contains("CANARY_WRAP_CWD_40"))
        #expect(!afterText.contains(session))

        // Idempotent reinstall: settings and recorded state bytes/mtime are untouched.
        let installedBytes = try Data(contentsOf: scratch.settings)
        let installedDate = try #require(
            try manager.attributesOfItem(atPath: scratch.settings.path)[.modificationDate] as? Date)
        let stateBytes = try Data(contentsOf: stateFile)
        let stateDate = try #require(
            try manager.attributesOfItem(atPath: stateFile.path)[.modificationDate] as? Date)
        let reinstall = try runInstaller(scratch, arguments: ["--statusline", "wrap"])
        #expect(reinstall.status == 0)
        #expect(String(decoding: reinstall.stdout, as: UTF8.self).contains("already up to date"))
        #expect(try Data(contentsOf: scratch.settings) == installedBytes)
        #expect(try Data(contentsOf: stateFile) == stateBytes)
        let reinstalledDate = try #require(
            try manager.attributesOfItem(atPath: scratch.settings.path)[.modificationDate] as? Date)
        let stateReinstallDate = try #require(
            try manager.attributesOfItem(atPath: stateFile.path)[.modificationDate] as? Date)
        #expect(reinstalledDate == installedDate)
        #expect(stateReinstallDate == stateDate)
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)

        // Uninstall restores the exact original statusLine object and removes state.
        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status == 0, "stderr: \(String(decoding: uninstall.stderr, as: UTF8.self))")
        #expect(String(decoding: uninstall.stdout, as: UTF8.self).contains("Removed"))
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)
        #expect(try Data(contentsOf: scratch.backup) == originalData)
        #expect(!manager.fileExists(atPath: stateFile.path))
        let uninstalled = try readSettings(scratch)
        #expect(jsonEqual(uninstalled["statusLine"], originalStatusLine))
        let restoredStatusLine = try #require(statusLine(uninstalled))
        #expect(restoredStatusLine["command"] as? String == userScript.path)
        #expect((restoredStatusLine["padding"] as? NSNumber)?.intValue == 2)
        #expect((restoredStatusLine["refreshInterval"] as? NSNumber)?.intValue == 30)
        #expect(restoredStatusLine["hideVimModeIndicator"] as? Bool == true)
        #expect(uninstalled["theme"] as? String == "dark")
        let remainingHooks = try #require(uninstalled["hooks"] as? [String: Any])
        #expect(Set(remainingHooks.keys) == ["Notification"])
        let uninstalledText = String(decoding: try Data(contentsOf: scratch.settings), as: UTF8.self)
        #expect(!uninstalledText.contains("claude-hook"))
        #expect(!uninstalledText.contains("dshbar-status-writer"))

        // Idempotent uninstall leaves bytes/mode/mtime untouched.
        let uninstalledBytes = try Data(contentsOf: scratch.settings)
        let uninstalledDate = try #require(
            try manager.attributesOfItem(atPath: scratch.settings.path)[.modificationDate] as? Date)
        let second = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(second.status == 0)
        #expect(String(decoding: second.stdout, as: UTF8.self).contains("nothing changed"))
        #expect(try Data(contentsOf: scratch.settings) == uninstalledBytes)
        let secondDate = try #require(
            try manager.attributesOfItem(atPath: scratch.settings.path)[.modificationDate] as? Date)
        #expect(secondDate == uninstalledDate)
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)
    }

    @Test func testStatuslineWrapNoExistingAndUninstallRemovesKey() throws {
        let scratch = try makeScratch(settings: Data("{\"theme\":\"dark\"}".utf8))
        defer { cleanup(scratch) }
        let session = "wrap-no-original-40"
        let before = try seedDoneRecord(scratch, session: session)
        let install = try runInstaller(scratch, arguments: ["--statusline", "wrap"])
        #expect(install.status == 0, "stderr: \(String(decoding: install.stderr, as: UTF8.self))")
        #expect(install.stderr.isEmpty)
        let installed = try readSettings(scratch)
        let statusline = try #require(statusLine(installed))
        #expect(statusline["type"] as? String == "command")
        let wrapper = try #require(statusline["command"] as? String)
        #expect(wrapper.contains("claude-statusline"))
        #expect(wrapper.contains("--wrap"))
        #expect(wrapper.contains("--state"))
        let stateFile = try #require(stateFiles(scratch).first)
        let state = try ClaudeTestSupport.jsonObject(Data(contentsOf: stateFile))
        #expect(state["present"] as? Bool == false)
        #expect(state["original"] == nil)
        #expect(ClaudeTestSupport.fileMode(stateFile.path) == 0o600)

        // No original command: wrapper still publishes context % and prints nothing.
        let payload: [String: Any] = [
            "session_id": session,
            "context_window": ["total_input_tokens": 25000, "context_window_size": 100000],
        ]
        let run = try runWrapper(scratch, command: wrapper,
                                 payload: try JSONSerialization.data(withJSONObject: payload),
                                 includePID: false)
        #expect(run.status == 0)
        #expect(run.stdout.isEmpty)
        #expect(run.stderr.isEmpty)
        let after = try currentRecord(scratch)
        #expect(double(after, "context_percent") == 25.0)
        expectFieldsPreserved(before, after)
        let snapshot = try #require(
            StatusDirectory(path: scratch.statusDir.path, format: .v2, rawToMonotonic: { 0 }).snapshots().first)
        #expect(snapshot.completion?.kind == .done)

        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status == 0)
        #expect(!manager.fileExists(atPath: stateFile.path))
        let uninstalled = try readSettings(scratch)
        #expect(uninstalled["statusLine"] == nil)
        #expect(uninstalled["theme"] as? String == "dark")
        #expect(uninstalled["hooks"] == nil)
        let uninstalledBytes = try Data(contentsOf: scratch.settings)
        let uninstalledDate = try #require(
            try manager.attributesOfItem(atPath: scratch.settings.path)[.modificationDate] as? Date)
        let second = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(second.status == 0)
        #expect(String(decoding: second.stdout, as: UTF8.self).contains("nothing changed"))
        #expect(try Data(contentsOf: scratch.settings) == uninstalledBytes)
        let secondDate = try #require(
            try manager.attributesOfItem(atPath: scratch.settings.path)[.modificationDate] as? Date)
        #expect(secondDate == uninstalledDate)
    }

    /// A statusLine the user sets after installing the wrapper is theirs: uninstall keeps it.
    @Test(arguments: [true, false])
    func testUninstallKeepsStatuslineChangedAfterInstall(hadOriginal: Bool) throws {
        let original = hadOriginal ? "{\"statusLine\":{\"type\":\"command\",\"command\":\"/bin/old\"}}" : "{}"
        let scratch = try makeScratch(settings: Data(original.utf8))
        defer { cleanup(scratch) }
        #expect(try runInstaller(scratch, arguments: ["--statusline", "wrap"]).status == 0)
        var settings = try readSettings(scratch)
        let mine: [String: Any] = ["type": "command", "command": "/bin/new", "padding": 1]
        settings["statusLine"] = mine
        try JSONSerialization.data(withJSONObject: settings).write(to: scratch.settings)

        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status == 0)
        #expect(String(decoding: uninstall.stderr, as: UTF8.self).contains("keeping the current value"))
        let after = try readSettings(scratch)
        #expect(jsonEqual(after["statusLine"], mine))
        #expect(after["hooks"] == nil)
        #expect(stateFiles(scratch).isEmpty)
    }

    /// Reinstalling wraps the user's newer command and records it as the value to restore.
    @Test func testReinstallWrapsStatuslineChangedAfterInstall() throws {
        let scratch = try makeScratch(
            settings: Data("{\"statusLine\":{\"type\":\"command\",\"command\":\"/bin/old\"}}".utf8))
        defer { cleanup(scratch) }
        #expect(try runInstaller(scratch, arguments: ["--statusline", "wrap"]).status == 0)
        var settings = try readSettings(scratch)
        let mine: [String: Any] = ["type": "command", "command": "/bin/new"]
        settings["statusLine"] = mine
        try JSONSerialization.data(withJSONObject: settings).write(to: scratch.settings)

        #expect(try runInstaller(scratch, arguments: ["--statusline", "wrap"]).status == 0)
        let state = try ClaudeTestSupport.jsonObject(Data(contentsOf: try #require(stateFiles(scratch).first)))
        #expect(jsonEqual(state["original"], mine))
        #expect(try runInstaller(scratch, arguments: ["--uninstall"]).status == 0)
        #expect(jsonEqual(try readSettings(scratch)["statusLine"], mine))
    }

    /// The payload spool must not be reachable by path while the user's command runs, so a
    /// killed helper cannot leave it behind.
    @Test func testWrapNeverLeavesPayloadReachableByPath() throws {
        let scratch = try makeScratch()
        defer { cleanup(scratch) }
        let listing = scratch.root.appendingPathComponent("listing")
        let command = "grep -l SPOOL_CANARY_40 \"$(getconf DARWIN_USER_TEMP_DIR)\"dshbar-statusline.* > '\(listing.path)' 2>/dev/null; cat"
        let settings = try JSONSerialization.data(withJSONObject: [
            "statusLine": ["type": "command", "command": command],
        ])
        try settings.write(to: scratch.settings)
        #expect(try runInstaller(scratch, arguments: ["--statusline", "wrap"]).status == 0)
        let wrapper = try #require(statusLine(try readSettings(scratch))?["command"] as? String)
        let payload = Data("{\"session_id\":\"SPOOL_CANARY_40\"}".utf8)
        let run = try runWrapper(scratch, command: wrapper, payload: payload)
        #expect(run.stdout == payload)
        #expect(try Data(contentsOf: listing).isEmpty)
    }

    @Test func testStatuslineReplaceWarnsPreservesRecordedOriginalAndRestores() throws {
        let scratch = try makeScratch()
        defer { cleanup(scratch) }
        let userScript = try makeUserStatusScript(scratch)
        let originalStatusLine: [String: Any] = [
            "type": "command", "command": userScript.path, "padding": 1,
        ]
        let originalSettings: [String: Any] = [
            "theme": "dark", "statusLine": originalStatusLine,
        ]
        try JSONSerialization.data(withJSONObject: originalSettings, options: [.prettyPrinted, .sortedKeys])
            .write(to: scratch.settings)
        let session = "replace-session-40"
        let before = try seedDoneRecord(scratch, session: session)

        // Direct replace on an existing statusLine warns and records the original.
        let replace = try runInstaller(scratch, arguments: ["--statusline", "replace"])
        #expect(replace.status == 0, "stderr: \(String(decoding: replace.stderr, as: UTF8.self))")
        let replaceErr = String(decoding: replace.stderr, as: UTF8.self)
        #expect(replaceErr.contains("warning"))
        #expect(replaceErr.contains("replace"))
        #expect(replaceErr.contains("statusLine"))
        #expect(String(decoding: replace.stdout, as: UTF8.self).contains("Statusline: replace"))
        var installed = try readSettings(scratch)
        var installedStatusLine = try #require(statusLine(installed))
        let replaceWrapper = try #require(installedStatusLine["command"] as? String)
        #expect(replaceWrapper.contains("claude-statusline"))
        #expect(!replaceWrapper.contains("--wrap"))
        #expect(!replaceWrapper.contains("--state"))
        #expect((installedStatusLine["padding"] as? NSNumber)?.intValue == 1)
        let stateFile = try #require(stateFiles(scratch).first)
        let stateBytes = try Data(contentsOf: stateFile)
        let stateObject = try ClaudeTestSupport.jsonObject(stateBytes)
        #expect(stateObject["present"] as? Bool == true)
        #expect(jsonEqual(stateObject["original"], originalStatusLine))

        // Replace wrapper publishes context % but does not execute the replaced user command.
        let payload: [String: Any] = [
            "session_id": session,
            "context_window": ["total_input_tokens": 40000, "context_window_size": 100000],
        ]
        let run = try runWrapper(scratch, command: replaceWrapper,
                                 payload: try JSONSerialization.data(withJSONObject: payload),
                                 environment: ["FAKE_STATUS_ENV": "present",
                                               "FAKE_CAPTURE_FILE": scratch.root.appendingPathComponent("unused").path])
        #expect(run.status == 0)
        #expect(run.stdout.isEmpty)
        #expect(run.stderr.isEmpty)
        let after = try currentRecord(scratch)
        #expect(double(after, "context_percent") == 40.0)
        expectFieldsPreserved(before, after)

        // Switching to wrap keeps the recorded original and does not overwrite state.
        let stateDate = try #require(
            try manager.attributesOfItem(atPath: stateFile.path)[.modificationDate] as? Date)
        let wrap = try runInstaller(scratch, arguments: ["--statusline", "wrap"])
        #expect(wrap.status == 0)
        #expect(wrap.stderr.isEmpty)
        #expect(String(decoding: wrap.stdout, as: UTF8.self).contains("Statusline: wrap"))
        installed = try readSettings(scratch)
        installedStatusLine = try #require(statusLine(installed))
        let wrapWrapper = try #require(installedStatusLine["command"] as? String)
        #expect(wrapWrapper.contains("--wrap"))
        #expect(try Data(contentsOf: stateFile) == stateBytes)
        let stateWrapDate = try #require(
            try manager.attributesOfItem(atPath: stateFile.path)[.modificationDate] as? Date)
        #expect(stateWrapDate == stateDate)
        let wrapState = try ClaudeTestSupport.jsonObject(Data(contentsOf: stateFile))
        #expect(jsonEqual(wrapState["original"], originalStatusLine))

        // Explicit replace again warns based on recorded original; uninstall restores it.
        let replaceAgain = try runInstaller(scratch, arguments: ["--statusline", "replace"])
        #expect(replaceAgain.status == 0)
        #expect(String(decoding: replaceAgain.stderr, as: UTF8.self).contains("warning"))
        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status == 0)
        #expect(!manager.fileExists(atPath: stateFile.path))
        let uninstalled = try readSettings(scratch)
        #expect(jsonEqual(uninstalled["statusLine"], originalStatusLine))
        #expect(uninstalled["theme"] as? String == "dark")
        #expect(uninstalled["hooks"] == nil)
    }

    @Test func testStatuslineDefaultOffNoChangeAndParseFailuresUntouched() throws {
        // Default off and explicit off leave an existing statusLine and state untouched.
        let scratch = try makeScratch()
        defer { cleanup(scratch) }
        let originalStatusLine: [String: Any] = [
            "type": "command", "command": "/usr/local/bin/my-statusline", "padding": 3,
        ]
        let settingsObject: [String: Any] = ["theme": "dark", "statusLine": originalStatusLine]
        let settingsData = try JSONSerialization.data(withJSONObject: settingsObject,
                                                      options: [.prettyPrinted, .sortedKeys])
        try settingsData.write(to: scratch.settings)
        #expect(chmod(scratch.settings.path, 0o640) == 0)
        let install = try runInstaller(scratch)
        #expect(install.status == 0, "stderr: \(String(decoding: install.stderr, as: UTF8.self))")
        #expect(!String(decoding: install.stdout, as: UTF8.self).contains("Statusline:"))
        var root = try readSettings(scratch)
        #expect(jsonEqual(root["statusLine"], originalStatusLine))
        #expect(root["hooks"] != nil)
        #expect(!manager.fileExists(atPath: expectedStateDirectory(scratch).path))
        #expect(manager.fileExists(atPath: scratch.backup.path))
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)
        // Explicit off while already installed is still a statusLine no-op.
        let off = try runInstaller(scratch, arguments: ["--statusline", "off"])
        #expect(off.status == 0)
        root = try readSettings(scratch)
        #expect(jsonEqual(root["statusLine"], originalStatusLine))
        #expect(!manager.fileExists(atPath: expectedStateDirectory(scratch).path))
        // Uninstall without ever installing statusline keeps the user's statusLine.
        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status == 0)
        root = try readSettings(scratch)
        #expect(jsonEqual(root["statusLine"], originalStatusLine))
        #expect(root["hooks"] == nil)
        #expect(ClaudeTestSupport.fileMode(scratch.settings.path) == 0o640)

        let invalidSettings: [Data] = [
            Data("not json{".utf8),
            Data("[]".utf8),
            Data("{\"hooks\":[]}".utf8),
            Data("{\"statusLine\":\"bad\"}".utf8),
            Data("{\"statusLine\":{\"type\":\"prompt\",\"command\":\"x\"}}".utf8),
            Data("{\"statusLine\":{\"type\":\"command\",\"command\":123}}".utf8),
        ]
        for (index, data) in invalidSettings.enumerated() {
            let bad = try makeScratch(settings: data)
            defer { cleanup(bad) }
            #expect(chmod(bad.settings.path, 0o640) == 0)
            let result = try runInstaller(bad, arguments: ["--statusline", "wrap"])
            #expect(result.status != 0, "case \(index)")
            #expect(result.stdout.isEmpty, "case \(index)")
            #expect(!result.stderr.isEmpty, "case \(index)")
            #expect(try Data(contentsOf: bad.settings) == data, "case \(index)")
            #expect(ClaudeTestSupport.fileMode(bad.settings.path) == 0o640, "case \(index)")
            #expect(!manager.fileExists(atPath: bad.backup.path), "case \(index)")
            #expect(!manager.fileExists(atPath: expectedStateDirectory(bad).path), "case \(index)")
            #expect(!manager.fileExists(atPath: bad.stableDir.path), "case \(index)")
        }
    }

    @Test func testInstallerRejectsOversizedStatuslineStateFile() throws {
        let scratch = try makeScratch()
        defer { cleanup(scratch) }
        let install = try runInstaller(scratch, arguments: ["--statusline", "wrap"])
        #expect(install.status == 0, "stderr: \(String(decoding: install.stderr, as: UTF8.self))")
        let stateFile = try #require(stateFiles(scratch).first)
        var oversized = Data("{\"version\":1,\"settings_path\":\"/tmp/settings.json\",\"present\":false,\"pad\":\"".utf8)
        oversized.append(Data(repeating: 0x41, count: 1024 * 1024))
        oversized.append(Data("\"}".utf8))
        try oversized.write(to: stateFile)
        #expect(chmod(stateFile.path, 0o600) == 0)

        let settingsBefore = try Data(contentsOf: scratch.settings)
        let uninstall = try runInstaller(scratch, arguments: ["--uninstall"])
        #expect(uninstall.status != 0)
        #expect(String(decoding: uninstall.stderr, as: UTF8.self).contains("too large"))
        #expect(try Data(contentsOf: scratch.settings) == settingsBefore)
        #expect(manager.fileExists(atPath: stateFile.path))
    }
}
