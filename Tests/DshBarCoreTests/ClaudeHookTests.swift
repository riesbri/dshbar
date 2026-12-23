import CryptoKit
import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct ClaudeHookTests {
    private typealias Failure = ClaudeTestSupport.Failure
    private typealias RunResult = ClaudeTestSupport.RunResult

    private let root: URL
    private let statusDir: String
    private let manager = FileManager.default
    private let helper: URL
    private let sessionID = "test-session-3f9a"
    private let key: String

    init() throws {
        root = try ClaudeTestSupport.scratchDirectory("claude-hook")
        statusDir = root.appendingPathComponent("dsh-status-v2").path
        helper = try ClaudeTestSupport.locateHelper()
        key = Self.expectedKey("test-session-3f9a")
    }

    private static func expectedKey(_ sessionID: String) -> String {
        let digest = SHA256.hash(data: Data(("claude:" + sessionID).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func payload(_ event: String, session: String? = nil, _ fields: [String: Any] = [:]) -> [String: Any] {
        var object = fields
        object["hook_event_name"] = event
        if let session { object["session_id"] = session }
        return object
    }

    private func sendRaw(_ data: Data, environment: [String: String] = [:],
                         removeEnvironment: [String] = [], currentDirectory: URL? = nil) throws -> RunResult {
        var env = ["DSHBAR_STATUS_DIR": statusDir, "CLAUDE_PID": String(getpid())]
        for (key, value) in environment { env[key] = value }
        return try ClaudeTestSupport.runProcess(
            executable: helper, arguments: ["claude-hook"], stdin: data, environment: env,
            removeEnvironment: removeEnvironment, currentDirectory: currentDirectory)
    }

    private func send(_ payload: [String: Any], environment: [String: String] = [:],
                      removeEnvironment: [String] = [], currentDirectory: URL? = nil) throws -> RunResult {
        try sendRaw(try JSONSerialization.data(withJSONObject: payload), environment: environment,
                    removeEnvironment: removeEnvironment, currentDirectory: currentDirectory)
    }

    private func sendEvent(_ event: String, _ fields: [String: Any] = [:], session: String? = nil,
                           environment: [String: String] = [:]) throws -> RunResult {
        let object = payload(event, session: session ?? sessionID, fields)
        return try send(object, environment: environment)
    }

    private func expectSilentSuccess(_ result: RunResult) {
        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
    }

    private func recordFiles() -> [String] {
        ((try? manager.contentsOfDirectory(atPath: statusDir)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
    }

    private func recordBytes() -> Data? {
        let files = recordFiles()
        guard files.count == 1 else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: statusDir).appendingPathComponent(files[0]))
    }

    private func currentRecord() throws -> [String: Any] {
        let files = recordFiles()
        guard files.count == 1, let data = recordBytes() else {
            throw Failure("expected exactly one record, found \(files)")
        }
        return try ClaudeTestSupport.jsonObject(data)
    }

    private func currentData() throws -> Data {
        guard let data = recordBytes() else { throw Failure("no record file") }
        return data
    }

    private func recordString() throws -> String {
        String(decoding: try currentData(), as: UTF8.self)
    }

    private func text(_ record: [String: Any], _ key: String) -> String? {
        record[key] as? String
    }

    private func number(_ record: [String: Any], _ key: String) -> UInt64? {
        (record[key] as? NSNumber)?.uint64Value
    }

    private func expectNoMetrics(_ record: [String: Any]) {
        for key in ["output_tokens", "tokens_per_second", "throughput_kind", "context_percent"] {
            #expect(record[key] == nil, "unexpected metric key \(key)")
        }
    }

    private func expectState(_ record: [String: Any], _ expected: String,
                             sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(record["state"] as? String == expected, sourceLocation: sourceLocation)
        for forbidden in ["waiting", "thinking", "blocked", "connecting", "offline"] {
            #expect(record["state"] as? String != forbidden, sourceLocation: sourceLocation)
        }
    }

    // MARK: - Identity, key, allowlisted SessionStart fields

    @Test func testSessionStartIdentityKeyAndAllowlistedFields() throws {
        defer { try? manager.removeItem(at: root) }
        let identity = try #require(ProcessIdentity.live(pid: getpid()))
        let before = ClaudeTestSupport.rawMonotonicMilliseconds()
        let object = payload("SessionStart", session: sessionID, [
            "source": "startup",
            "model": "claude-opus-5",
            "effort": ["level": "high"],
            "cwd": "/Users/CANARY_PARENT_9a7c/Projects/My Project",
            "prompt": "CANARY_PROMPT_9a7c",
            "tool_input": ["command": "CANARY_TOOL_INPUT_9a7c"],
            "tool_response": "CANARY_TOOL_RESPONSE_9a7c",
            "transcript_path": "/tmp/CANARY_TRANSCRIPT_9a7c.jsonl",
            "last_assistant_message": "CANARY_LAST_ASSISTANT_9a7c",
            "custom_instructions": "CANARY_CUSTOM_9a7c",
            "session_title": "CANARY_TITLE_9a7c",
        ])
        let result = try send(object, environment: ["SECRET_CANARY_ENV_9a7c": "CANARY_ENV_9a7c"])
        let after = ClaudeTestSupport.rawMonotonicMilliseconds()
        expectSilentSuccess(result)
        let files = recordFiles()
        #expect(files == ["\(identity.instanceID)-\(key).json"])
        #expect(try manager.contentsOfDirectory(atPath: statusDir).count == 1)
        #expect(ClaudeTestSupport.fileMode(statusDir) == 0o700)
        #expect(ClaudeTestSupport.fileMode("\(statusDir)/\(files[0])") == 0o600)
        let record = try currentRecord()
        #expect(text(record, "source") == "claude-code")
        #expect(text(record, "state") == "ready")
        #expect(text(record, "model") == "claude-opus-5")
        #expect(text(record, "reasoning_effort") == "high")
        #expect(text(record, "project") == "My Project")
        #expect(record["version"] as? Int == 2)
        #expect(number(record, "pid") == UInt64(identity.pid))
        #expect(number(record, "process_start_sec") == identity.seconds)
        #expect(number(record, "process_start_usec") == identity.microseconds)
        #expect(text(record, "instance_id") == "\(identity.instanceID)-\(key)")
        #expect(number(record, "revision") == 1)
        #expect(number(record, "phase_elapsed_ms") == 0)
        let observed = try #require(number(record, "observed_uptime_ms"))
        #expect(observed >= before && observed <= after)
        for absent in ["turn", "turn_outcome", "turn_ended_uptime_ms", "turn_elapsed_ms", "tool_label"] {
            #expect(record[absent] == nil, "unexpected \(absent)")
        }
        expectNoMetrics(record)
        let recordText = try recordString()
        #expect(!recordText.contains(sessionID))
        for canary in ["CANARY_PARENT_9a7c", "CANARY_PROMPT_9a7c", "CANARY_TOOL_INPUT_9a7c",
                       "CANARY_TOOL_RESPONSE_9a7c", "CANARY_TRANSCRIPT_9a7c", "CANARY_LAST_ASSISTANT_9a7c",
                       "CANARY_CUSTOM_9a7c", "CANARY_TITLE_9a7c", "CANARY_ENV_9a7c"] {
            #expect(!recordText.contains(canary), "leaked \(canary)")
        }
        // The existing generic v2 reader accepts the record and resolves its source label.
        let snapshots = StatusDirectory(path: statusDir, format: .v2).snapshots()
        #expect(snapshots.count == 1)
        let snapshot = try #require(snapshots.first)
        #expect(snapshot.state == .ready)
        #expect(snapshot.source == "claude-code")
        #expect(snapshot.sourceName == "Claude Code")
        #expect(snapshot.project == "My Project")
        #expect(snapshot.completion == nil)
    }

    @Test func testSessionStartSweepsRecordsOfDeadProcesses() throws {
        defer { try? manager.removeItem(at: root) }
        #expect(mkdir(statusDir, 0o700) == 0)
        let dead = statusDir + "/99999-1-1-0123456789abcdef.json"
        #expect(manager.createFile(atPath: dead, contents: Data("{}".utf8),
                                   attributes: [.posixPermissions: 0o600]))
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"]))
        #expect(!manager.fileExists(atPath: dead))
        #expect(try manager.contentsOfDirectory(atPath: statusDir).count == 1)
    }

    @Test func testKeyHashTwoSecretsAndSessionEndRemovesOnlyItsKey() throws {
        defer { try? manager.removeItem(at: root) }
        let sessionA = "session-alpha"
        let sessionB = "session-beta"
        let keyA = Self.expectedKey(sessionA)
        let keyB = Self.expectedKey(sessionB)
        #expect(keyA.count == 16 && keyA.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(keyA != keyB)
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"], session: sessionA))
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"], session: sessionB))
        #expect(recordFiles().count == 2)
        #expect(recordFiles().contains { $0.hasSuffix("-\(keyA).json") })
        #expect(recordFiles().contains { $0.hasSuffix("-\(keyB).json") })
        for file in recordFiles() {
            let data = try Data(contentsOf: URL(fileURLWithPath: statusDir).appendingPathComponent(file))
            let text = String(decoding: data, as: UTF8.self)
            #expect(!text.contains(sessionA) && !text.contains(sessionB))
        }
        expectSilentSuccess(try sendEvent("SessionEnd", ["reason": "clear"], session: sessionA))
        #expect(recordFiles().count == 1)
        #expect(recordFiles().contains { $0.hasSuffix("-\(keyB).json") })
        // Idempotent SessionEnd.
        expectSilentSuccess(try sendEvent("SessionEnd", ["reason": "clear"], session: sessionA))
        #expect(recordFiles().count == 1)
        // Malformed SessionEnd must leave the remaining record untouched.
        let before = try currentData()
        let bad = try send(payload("SessionEnd", session: sessionA, ["reason": "other"]).merging(["session_id": 42]) { _, new in new })
        expectSilentSuccess(bad)
        #expect(try currentData() == before)
        expectSilentSuccess(try sendEvent("SessionEnd", ["reason": "prompt_input_exit"], session: sessionB))
        #expect(recordFiles().isEmpty)
        #expect(!manager.fileExists(atPath: statusDir) || ((try? manager.contentsOfDirectory(atPath: statusDir)) ?? []).isEmpty)
    }

    // MARK: - Lifecycle, timers, outcomes and suppression

    @Test func testLifecycleStatesElapsedTimersAndCompletion() throws {
        defer { try? manager.removeItem(at: root) }
        expectSilentSuccess(try sendEvent("SessionStart", [
            "source": "startup", "model": "claude-opus-5", "effort": ["level": "high"],
            "cwd": "/Users/tester/Projects/Alpha",
        ]))
        var record = try currentRecord()
        #expect(number(record, "revision") == 1)
        #expect(text(record, "source") == "claude-code")
        #expect(text(record, "project") == "Alpha")

        expectSilentSuccess(try sendEvent("UserPromptSubmit", [
            "prompt": "CANARY_PROMPT", "effort": ["level": "medium"],
        ]))
        record = try currentRecord()
        expectState(record, "working")
        #expect(number(record, "revision") == 2)
        #expect(number(record, "turn") == 1)
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
        #expect(number(record, "turn_elapsed_ms") == 0)
        #expect(number(record, "phase_elapsed_ms") == 0)
        #expect(record["tool_label"] == nil)
        #expect(text(record, "reasoning_effort") == "medium")
        #expect(text(record, "model") == "claude-opus-5")
        expectNoMetrics(record)
        #expect(!(try recordString()).contains("CANARY_PROMPT"))

        expectSilentSuccess(try sendEvent("PreToolUse", [
            "tool_name": "Bash", "tool_input": ["command": "CANARY_BASH"],
        ]))
        record = try currentRecord()
        expectState(record, "tool")
        #expect(text(record, "tool_label") == "Bash")
        #expect(number(record, "revision") == 3)
        #expect(number(record, "turn") == 1)
        let toolElapsed = try #require(number(record, "turn_elapsed_ms"))
        #expect(number(record, "phase_elapsed_ms") == 0)
        #expect(!(try recordString()).contains("CANARY_BASH"))

        expectSilentSuccess(try sendEvent("PostToolUse", [
            "tool_name": "Bash", "tool_response": "CANARY_RESPONSE",
        ]))
        record = try currentRecord()
        expectState(record, "working")
        #expect(record["tool_label"] == nil)
        #expect(record["turn_outcome"] == nil)
        #expect(number(record, "revision") == 4)
        #expect(try #require(number(record, "turn_elapsed_ms")) >= toolElapsed)

        expectSilentSuccess(try sendEvent("PreToolUse", ["tool_name": "AskUserQuestion"]))
        record = try currentRecord()
        expectState(record, "question")
        #expect(record["tool_label"] == nil)
        // Live 2.1.347 emits PermissionRequest for AskUserQuestion while showing the
        // question picker; it must not overwrite question with approval.
        expectSilentSuccess(try sendEvent("PermissionRequest", ["tool_name": "AskUserQuestion"]))
        record = try currentRecord()
        expectState(record, "question")
        #expect(record["tool_label"] == nil)
        expectSilentSuccess(try sendEvent("PostToolUse", ["tool_name": "AskUserQuestion"]))
        expectState(try currentRecord(), "working")

        expectSilentSuccess(try sendEvent("PreToolUse", ["tool_name": "ExitPlanMode"]))
        record = try currentRecord()
        expectState(record, "approval")
        #expect(record["tool_label"] == nil)
        expectSilentSuccess(try sendEvent("PermissionRequest", [
            "tool_name": "ExitPlanMode", "permission_suggestions": ["CANARY_SUGGESTION"],
        ]))
        record = try currentRecord()
        expectState(record, "approval")
        #expect(!(try recordString()).contains("CANARY_SUGGESTION"))
        expectSilentSuccess(try sendEvent("PostToolUse", ["tool_name": "ExitPlanMode"]))
        expectState(try currentRecord(), "working")

        expectSilentSuccess(try sendEvent("MessageDisplay", ["delta": "CANARY_DELTA"]))
        record = try currentRecord()
        expectState(record, "generating")
        #expect(!(try recordString()).contains("CANARY_DELTA"))

        // Stop with pending background work suppresses completion.
        expectSilentSuccess(try sendEvent("Stop", [
            "background_tasks": [["id": "CANARY_BG_TASK"]], "session_crons": [],
            "last_assistant_message": "CANARY_LAST_MESSAGE",
        ]))
        record = try currentRecord()
        expectState(record, "working")
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
        #expect(number(record, "turn") == 1)
        #expect(!(try recordString()).contains("CANARY_BG_TASK"))
        #expect(!(try recordString()).contains("CANARY_LAST_MESSAGE"))

        // Session crons alone also suppress.
        expectSilentSuccess(try sendEvent("Stop", [
            "background_tasks": [], "session_crons": [["cron": "CANARY_CRON"]],
        ]))
        record = try currentRecord()
        expectState(record, "working")
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
        #expect(!(try recordString()).contains("CANARY_CRON"))

        // Empty arrays complete the turn; ended timestamp is on CLOCK_MONOTONIC_RAW.
        let stopBefore = ClaudeTestSupport.rawMonotonicMilliseconds()
        expectSilentSuccess(try sendEvent("Stop", ["background_tasks": [], "session_crons": []]))
        let stopAfter = ClaudeTestSupport.rawMonotonicMilliseconds()
        record = try currentRecord()
        expectState(record, "ready")
        #expect(number(record, "turn") == 1)
        #expect(text(record, "turn_outcome") == "completed")
        let ended = try #require(number(record, "turn_ended_uptime_ms"))
        #expect(ended >= stopBefore && ended <= stopAfter)
        let snapshot = try #require(StatusDirectory(path: statusDir, format: .v2, rawToMonotonic: { 0 }).snapshots().first)
        #expect(snapshot.completion?.kind == .done)
        #expect(snapshot.turnEndedUptimeMs == ended)
        expectNoMetrics(record)

        // Next root prompt starts turn 2 and clears the completed outcome.
        expectSilentSuccess(try sendEvent("UserPromptSubmit", ["prompt": "CANARY_TURN2"]))
        record = try currentRecord()
        expectState(record, "working")
        #expect(number(record, "turn") == 2)
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
        #expect(number(record, "turn_elapsed_ms") == 0)
        #expect(try #require(number(record, "revision")) > 5)

        // StopFailure maps max_output_tokens to max-tokens and other values to error.
        let failureBefore = ClaudeTestSupport.rawMonotonicMilliseconds()
        expectSilentSuccess(try sendEvent("StopFailure", [
            "error": "max_output_tokens", "error_details": "CANARY_ERROR_DETAILS",
        ]))
        let failureAfter = ClaudeTestSupport.rawMonotonicMilliseconds()
        record = try currentRecord()
        expectState(record, "ready")
        #expect(number(record, "turn") == 2)
        #expect(text(record, "turn_outcome") == "max-tokens")
        let failureEnded = try #require(number(record, "turn_ended_uptime_ms"))
        #expect(failureEnded >= failureBefore && failureEnded <= failureAfter)
        #expect(try #require(StatusDirectory(path: statusDir, format: .v2).snapshots().first).completion?.kind == .limitReached)
        let failureText = try recordString()
        #expect(!failureText.contains("max_output_tokens"))
        #expect(!failureText.contains("CANARY_ERROR_DETAILS"))

        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        expectSilentSuccess(try sendEvent("StopFailure", ["error": "billing_error"]))
        record = try currentRecord()
        expectState(record, "ready")
        #expect(text(record, "turn_outcome") == "error")
        #expect(try #require(StatusDirectory(path: statusDir, format: .v2).snapshots().first).completion?.kind == .error)
        #expect(!(try recordString()).contains("billing_error"))
        #expect(number(record, "turn_elapsed_ms") != nil)

        // Interrupt maps to interrupted; ended frozen on the raw clock.
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        let interruptBefore = ClaudeTestSupport.rawMonotonicMilliseconds()
        expectSilentSuccess(try sendEvent("Interrupt", ["reason": "CANARY_INTERRUPT_REASON"]))
        let interruptAfter = ClaudeTestSupport.rawMonotonicMilliseconds()
        record = try currentRecord()
        expectState(record, "ready")
        #expect(number(record, "turn") == 4)
        #expect(text(record, "turn_outcome") == "interrupted")
        let interruptEnded = try #require(number(record, "turn_ended_uptime_ms"))
        #expect(interruptEnded >= interruptBefore && interruptEnded <= interruptAfter)
        #expect(try #require(StatusDirectory(path: statusDir, format: .v2).snapshots().first).completion?.kind == .interrupted)
        #expect(!(try recordString()).contains("CANARY_INTERRUPT_REASON"))

        // Stop without a turn does not fabricate completion.
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent("Stop", ["background_tasks": [], "session_crons": []]))
        record = try currentRecord()
        expectState(record, "ready")
        #expect(record["turn"] == nil)
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
        #expect(StatusDirectory(path: statusDir, format: .v2).snapshots().first?.completion == nil)
    }

    @Test func testPreToolUseSixLabelMappingNeverStoresRawOrMCPNames() throws {
        defer { try? manager.removeItem(at: root) }
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        let cases: [(String, String)] = [
            ("Bash", "Bash"), ("PowerShell", "Bash"), ("Read", "Read"),
            ("Edit", "Edit"), ("Write", "Edit"), ("NotebookEdit", "Edit"),
            ("Grep", "Search"), ("Glob", "Search"), ("WebFetch", "Tool"),
            ("mcp__canary_server__secret_tool", "Tool"), ("SomeFutureTool", "Tool"),
        ]
        for (raw, expected) in cases {
            expectSilentSuccess(try sendEvent("PreToolUse", [
                "tool_name": raw, "tool_input": ["value": "CANARY_INPUT_\(raw)"],
            ]))
            let record = try currentRecord()
            expectState(record, "tool")
            #expect(text(record, "tool_label") == expected, "\(raw)")
            let recordText = try recordString()
            #expect(!recordText.contains("CANARY_INPUT_\(raw)"))
            if raw != expected {
                #expect(!recordText.contains(raw), "raw tool name \(raw) leaked")
            }
        }
        // PermissionRequest never stores a raw tool name either.
        expectSilentSuccess(try sendEvent("PermissionRequest", [
            "tool_name": "mcp__canary_server__approval_tool",
        ]))
        expectState(try currentRecord(), "approval")
        #expect(!(try recordString()).contains("mcp__canary_server__approval_tool"))
    }

    @Test func testSubagentFilteringAndBubbledApproval() throws {
        defer { try? manager.removeItem(at: root) }
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        expectSilentSuccess(try sendEvent("PreToolUse", ["tool_name": "Bash"]))
        let baseline = try currentRecord()
        #expect(text(baseline, "state") == "tool")
        #expect(text(baseline, "tool_label") == "Bash")
        #expect(number(baseline, "turn") == 1)
        let baselineData = try currentData()

        // All events carrying a non-empty agent_id are ignored for root state except
        // PermissionRequest (bubbles approval) and PostToolUse when root is approval/question.
        let ignored: [[String: Any]] = [
            payload("UserPromptSubmit", session: sessionID, [
                "agent_id": "agent-secret-1", "agent_type": "Explore", "prompt": "CANARY_SUB_PROMPT",
            ]),
            payload("PreToolUse", session: sessionID, [
                "agent_id": "agent-secret-1", "agent_type": "Explore", "tool_name": "Edit",
            ]),
            payload("PostToolUse", session: sessionID, [
                "agent_id": "agent-secret-1", "agent_type": "Explore", "tool_name": "Edit",
            ]),
            payload("PostToolUseFailure", session: sessionID, [
                "agent_id": "agent-secret-1", "agent_type": "Explore",
            ]),
            payload("MessageDisplay", session: sessionID, [
                "agent_id": "agent-secret-1", "agent_type": "Explore", "delta": "CANARY_SUB_DELTA",
            ]),
            payload("Stop", session: sessionID, [
                "agent_id": "agent-secret-1", "background_tasks": [], "session_crons": [],
            ]),
            payload("StopFailure", session: sessionID, ["agent_id": "agent-secret-1", "error": "api_error"]),
            payload("PreCompact", session: sessionID, ["agent_id": "agent-secret-1"]),
            payload("PostCompact", session: sessionID, ["agent_id": "agent-secret-1"]),
            payload("SessionStart", session: sessionID, ["agent_id": "agent-secret-1", "source": "startup"]),
        ]
        for object in ignored {
            expectSilentSuccess(try send(object))
            #expect(try currentData() == baselineData, "subagent event changed record: \(object["hook_event_name"] ?? "?")")
        }

        // Empty agent_id is treated as root.
        expectSilentSuccess(try sendEvent("PreToolUse", ["agent_id": "", "tool_name": "Read"]))
        var record = try currentRecord()
        expectState(record, "tool")
        #expect(text(record, "tool_label") == "Read")
        #expect(!(try recordString()).contains("agent-secret-1"))

        // Root approval, then subagent PostToolUse clears it.
        expectSilentSuccess(try sendEvent("PreToolUse", ["tool_name": "ExitPlanMode"]))
        expectState(try currentRecord(), "approval")
        let beforeSubagentApproval = try currentRecord()
        expectSilentSuccess(try sendEvent("PermissionRequest", [
            "agent_id": "agent-secret-2", "agent_type": "Plan",
            "tool_name": "mcp__canary_subagent_tool",
        ]))
        record = try currentRecord()
        expectState(record, "approval")
        #expect(number(record, "revision") == (number(beforeSubagentApproval, "revision") ?? 0) + 1)
        #expect(record["tool_label"] == nil)
        #expect(!(try recordString()).contains("agent-secret-2"))
        #expect(!(try recordString()).contains("mcp__canary_subagent_tool"))

        expectSilentSuccess(try sendEvent("PostToolUse", [
            "agent_id": "agent-secret-2", "agent_type": "Plan",
        ]))
        record = try currentRecord()
        expectState(record, "working")
        #expect(record["turn_outcome"] == nil)
        #expect(record["tool_label"] == nil)
        #expect(number(record, "turn") == 1)

        // Question is also cleared by a subagent PostToolUse; root PostToolUse clears it too.
        expectSilentSuccess(try sendEvent("PreToolUse", ["tool_name": "AskUserQuestion"]))
        expectState(try currentRecord(), "question")
        expectSilentSuccess(try sendEvent("PostToolUseFailure", ["agent_id": "agent-secret-3"]))
        expectState(try currentRecord(), "working")

        // A subagent tool event after a completed turn must not clear Done.
        expectSilentSuccess(try sendEvent("MessageDisplay"))
        expectSilentSuccess(try sendEvent("Stop", ["background_tasks": [], "session_crons": []]))
        let done = try currentRecord()
        #expect(text(done, "turn_outcome") == "completed")
        let doneData = try currentData()
        expectSilentSuccess(try sendEvent("PostToolUse", [
            "agent_id": "agent-secret-4", "tool_name": "Bash",
        ]))
        #expect(try currentData() == doneData)
    }

    @Test func testCompactAndSessionStartSources() throws {
        defer { try? manager.removeItem(at: root) }
        expectSilentSuccess(try sendEvent("SessionStart", [
            "source": "startup", "model": "claude-opus-5", "cwd": "/Users/tester/OldProject",
        ]))
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        expectSilentSuccess(try sendEvent("PreToolUse", ["tool_name": "Bash"]))

        // Active turn: PreCompact -> compacting; SessionStart compact keeps compacting and
        // updates model/project; PostCompact -> working while the turn is active.
        expectSilentSuccess(try sendEvent("PreCompact", ["trigger": "manual"]))
        var record = try currentRecord()
        expectState(record, "compacting")
        #expect(number(record, "turn") == 1)
        #expect(record["turn_outcome"] == nil)
        expectSilentSuccess(try sendEvent("SessionStart", [
            "source": "compact", "model": "claude-sonnet-5", "cwd": "/Users/tester/NewProject",
        ]))
        record = try currentRecord()
        expectState(record, "compacting")
        #expect(text(record, "model") == "claude-sonnet-5")
        #expect(text(record, "project") == "NewProject")
        #expect(number(record, "turn") == 1)
        expectSilentSuccess(try sendEvent("PostCompact"))
        record = try currentRecord()
        expectState(record, "working")
        #expect(number(record, "turn") == 1)
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)

        // Completed turn: idle compact hides Done while compacting and preserves it after.
        expectSilentSuccess(try sendEvent("Stop", ["background_tasks": [], "session_crons": []]))
        let completed = try currentRecord()
        #expect(text(completed, "turn_outcome") == "completed")
        let completedEnded = try #require(number(completed, "turn_ended_uptime_ms"))
        let completedElapsed = try #require(number(completed, "turn_elapsed_ms"))
        expectSilentSuccess(try sendEvent("PreCompact"))
        record = try currentRecord()
        expectState(record, "compacting")
        #expect(StatusDirectory(path: statusDir, format: .v2).snapshots().first?.completion == nil)
        expectSilentSuccess(try sendEvent("PostCompact"))
        record = try currentRecord()
        expectState(record, "ready")
        #expect(number(record, "turn") == 1)
        #expect(text(record, "turn_outcome") == "completed")
        #expect(number(record, "turn_ended_uptime_ms") == completedEnded)
        #expect(number(record, "turn_elapsed_ms") == completedElapsed)
        #expect(StatusDirectory(path: statusDir, format: .v2).snapshots().first?.completion?.kind == .done)

        // Idle compact with no turn returns ready with no completion.
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent("PreCompact"))
        expectSilentSuccess(try sendEvent("PostCompact"))
        record = try currentRecord()
        expectState(record, "ready")
        #expect(record["turn"] == nil)
        #expect(record["turn_outcome"] == nil)

        // SessionStart startup/resume/fork/clear reset outcome, turn, timers and fields.
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        expectSilentSuccess(try sendEvent("Stop", ["background_tasks": [], "session_crons": []]))
        #expect(try currentRecord()["turn_outcome"] as? String == "completed")
        for source in ["startup", "resume", "fork", "clear"] {
            expectSilentSuccess(try sendEvent("UserPromptSubmit"))
            expectSilentSuccess(try sendEvent("Stop", ["background_tasks": [], "session_crons": []]))
            expectSilentSuccess(try sendEvent("SessionStart", [
                "source": source, "model": "claude-opus-5", "cwd": "/Users/tester/ResetProject",
                "effort": ["level": "low"],
            ]))
            record = try currentRecord()
            expectState(record, "ready")
            #expect(record["turn"] == nil, "\(source)")
            #expect(record["turn_outcome"] == nil, "\(source)")
            #expect(record["turn_ended_uptime_ms"] == nil, "\(source)")
            #expect(record["turn_elapsed_ms"] == nil, "\(source)")
            #expect(text(record, "model") == "claude-opus-5", "\(source)")
            #expect(text(record, "project") == "ResetProject", "\(source)")
            #expect(text(record, "reasoning_effort") == "low", "\(source)")
            #expect(try #require(StatusDirectory(path: statusDir, format: .v2).snapshots().first).completion == nil)
        }
        // A SessionStart with no model/cwd clears those fields rather than guessing.
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"]))
        record = try currentRecord()
        #expect(record["model"] == nil)
        #expect(record["project"] == nil)
        #expect(record["reasoning_effort"] == nil)
    }

    @Test func testMessageDisplayRequiresActiveTurnAndNeverReopensSettledOutcome() throws {
        defer { try? manager.removeItem(at: root) }
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"]))
        let readyData = try currentData()
        // A MessageDisplay before any prompt must not fabricate activity.
        expectSilentSuccess(try sendEvent("MessageDisplay"))
        #expect(try currentData() == readyData)
        expectState(try currentRecord(), "ready")
        #expect(try currentRecord()["turn"] == nil)

        // Active turn: MessageDisplay still advances to generating.
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        expectSilentSuccess(try sendEvent("MessageDisplay"))
        expectState(try currentRecord(), "generating")
        expectSilentSuccess(try sendEvent("Stop", ["background_tasks": [], "session_crons": []]))
        let completedData = try currentData()
        // Late MessageDisplay after completed Stop leaves the Done record byte-identical.
        expectSilentSuccess(try sendEvent("MessageDisplay"))
        #expect(try currentData() == completedData)
        expectState(try currentRecord(), "ready")
        #expect(text(try currentRecord(), "turn_outcome") == "completed")

        // The next prompt starts a new active turn; settled outcomes are not reopened.
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        expectSilentSuccess(try sendEvent("StopFailure", ["error": "api_error"]))
        let errorData = try currentData()
        expectSilentSuccess(try sendEvent("MessageDisplay"))
        #expect(try currentData() == errorData)
        expectState(try currentRecord(), "ready")
        #expect(text(try currentRecord(), "turn_outcome") == "error")

        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        expectSilentSuccess(try sendEvent("Interrupt"))
        let interruptedData = try currentData()
        expectSilentSuccess(try sendEvent("MessageDisplay"))
        #expect(try currentData() == interruptedData)
        expectState(try currentRecord(), "ready")
        #expect(text(try currentRecord(), "turn_outcome") == "interrupted")
    }

    @Test func testPostToolUseClearsStaleOutcomeAfterStop() throws {
        defer { try? manager.removeItem(at: root) }
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        expectSilentSuccess(try sendEvent("MessageDisplay"))
        expectSilentSuccess(try sendEvent("Stop", ["background_tasks": [], "session_crons": []]))
        var record = try currentRecord()
        let firstEnded = try #require(number(record, "turn_ended_uptime_ms"))
        #expect(text(record, "turn_outcome") == "completed")

        // A late MessageDisplay after Stop (live 2.1.347 orders these either way) must not
        // reopen the settled turn or clear Done. PostToolUse still clears the stale
        // outcome/ended pair for a continuation that actually exercises a tool.
        let doneData = try currentData()
        expectSilentSuccess(try sendEvent("MessageDisplay", ["delta": "CANARY_CONTINUE"]))
        #expect(try currentData() == doneData)
        record = try currentRecord()
        expectState(record, "ready")
        #expect(text(record, "turn_outcome") == "completed")
        #expect(StatusDirectory(path: statusDir, format: .v2).snapshots().first?.completion?.kind == .done)
        #expect(number(record, "turn") == 1)
        expectSilentSuccess(try sendEvent("PostToolUse", ["tool_name": "Bash"]))
        record = try currentRecord()
        expectState(record, "working")
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
        #expect(number(record, "turn") == 1)
        expectSilentSuccess(try sendEvent("Stop", ["background_tasks": [], "session_crons": []]))
        record = try currentRecord()
        expectState(record, "ready")
        #expect(text(record, "turn_outcome") == "completed")
        #expect(try #require(number(record, "turn_ended_uptime_ms")) >= firstEnded)
        #expect(number(record, "turn") == 1)

        // PostToolUseFailure clears stale outcome too.
        expectSilentSuccess(try sendEvent("PostToolUseFailure", ["tool_name": "Read"]))
        record = try currentRecord()
        expectState(record, "working")
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
    }

    // MARK: - Privacy, sanitization, failure handling

    @Test func testCanaryLeakPrivacyAcrossEvents() throws {
        defer { try? manager.removeItem(at: root) }
        let canaries = [
            "CANARY_PROMPT_7c1", "CANARY_TOOL_INPUT_7c1", "CANARY_TOOL_RESPONSE_7c1",
            "CANARY_DELTA_7c1", "CANARY_LAST_ASSISTANT_7c1", "CANARY_COMPACT_7c1",
            "CANARY_CUSTOM_7c1", "CANARY_SUGGESTIONS_7c1", "CANARY_TRANSCRIPT_7c1",
            "CANARY_AGENT_TRANSCRIPT_7c1", "CANARY_SCRATCHPAD_7c1", "CANARY_SESSION_TITLE_7c1",
            "CANARY_ERROR_DETAILS_7c1", "CANARY_MESSAGE_7c1", "CANARY_TITLE_7c1",
            "CANARY_FULL_CWD_7c1",
        ]
        func assertClean(_ record: [String: Any], _ step: String,
                         sourceLocation: SourceLocation = #_sourceLocation) throws {
            let text = String(decoding: try currentData(), as: UTF8.self)
            for canary in canaries {
                #expect(!text.contains(canary), "leaked \(canary) at \(step)", sourceLocation: sourceLocation)
            }
            for forbiddenKey in ["prompt", "tool_input", "tool_response", "delta",
                                 "last_assistant_message", "compact_summary", "custom_instructions",
                                 "permission_suggestions", "transcript_path", "agent_transcript_path",
                                 "scratchpad_dir", "session_title", "error_details", "agent_id",
                                 "agent_type", "background_tasks", "session_crons", "cwd", "reason"] {
                #expect(record[forbiddenKey] == nil, "stored forbidden key \(forbiddenKey) at \(step)",
                        sourceLocation: sourceLocation)
            }
        }
        let noise: [String: Any] = [
            "prompt": "CANARY_PROMPT_7c1",
            "tool_input": ["command": "CANARY_TOOL_INPUT_7c1"],
            "tool_response": "CANARY_TOOL_RESPONSE_7c1",
            "delta": "CANARY_DELTA_7c1",
            "last_assistant_message": "CANARY_LAST_ASSISTANT_7c1",
            "compact_summary": "CANARY_COMPACT_7c1",
            "custom_instructions": "CANARY_CUSTOM_7c1",
            "permission_suggestions": ["CANARY_SUGGESTIONS_7c1"],
            "transcript_path": "/tmp/CANARY_TRANSCRIPT_7c1.jsonl",
            "agent_transcript_path": "/tmp/CANARY_AGENT_TRANSCRIPT_7c1.jsonl",
            "scratchpad_dir": "/tmp/CANARY_SCRATCHPAD_7c1",
            "session_title": "CANARY_SESSION_TITLE_7c1",
            "error_details": "CANARY_ERROR_DETAILS_7c1",
            "message": "CANARY_MESSAGE_7c1",
            "title": "CANARY_TITLE_7c1",
            "cwd": "/Users/CANARY_FULL_CWD_7c1/Project",
        ]
        var start = noise
        start["source"] = "startup"
        start["model"] = "claude-opus-5"
        start["effort"] = ["level": "high"]
        expectSilentSuccess(try send(payload("SessionStart", session: sessionID, start),
                                     environment: ["SECRET_CANARY_7c1": "CANARY_ENV_7c1"]))
        try assertClean(try currentRecord(), "SessionStart")

        let steps: [(String, [String: Any])] = [
            ("UserPromptSubmit", noise),
            ("PreToolUse", noise.merging(["tool_name": "Bash"]) { _, new in new }),
            ("PostToolUse", noise.merging(["tool_name": "Bash"]) { _, new in new }),
            ("PermissionRequest", noise.merging(["tool_name": "Read"]) { _, new in new }),
            ("MessageDisplay", noise),
            ("Stop", noise.merging(["background_tasks": [["id": "CANARY_BG_7c1"]], "session_crons": []]) { _, new in new }),
            ("StopFailure", noise.merging(["error": "api_error"]) { _, new in new }),
            ("PreCompact", noise),
            ("PostCompact", noise),
            ("SessionStart", noise.merging(["source": "compact"]) { _, new in new }),
        ]
        for (event, fields) in steps {
            expectSilentSuccess(try send(payload(event, session: sessionID, fields)))
            let record = try currentRecord()
            try assertClean(record, event)
        }
    }

    @Test func testScalarSanitizationBoundsAndEffortCarry() throws {
        defer { try? manager.removeItem(at: root) }
        let bidiAndControl = "cla\u{202E}ude\u{0007}\n-opus \u{2066}5"
        let longModel = String(repeating: "m", count: 200)
        expectSilentSuccess(try sendEvent("SessionStart", [
            "source": "startup",
            "model": longModel,
            "effort": ["level": "hi\u{202E}gh\u{0007}\t"],
            "cwd": "/Users/CANARY_PARENT_LONG/" + String(repeating: "p", count: 200) + "/",
        ]))
        var record = try currentRecord()
        #expect(text(record, "model")?.utf8.count == 120)
        #expect(text(record, "reasoning_effort") == "high")
        #expect(text(record, "project")?.utf8.count == 120)
        let recordText = try recordString()
        #expect(!recordText.contains("\u{202E}"))
        #expect(!recordText.contains("\u{2066}"))
        #expect(!recordText.contains("\u{0007}"))
        #expect(!recordText.contains("CANARY_PARENT_LONG"))

        // A sanitized model drops bidi/control characters.
        expectSilentSuccess(try sendEvent("SessionStart", [
            "source": "startup", "model": bidiAndControl,
        ]))
        record = try currentRecord()
        #expect(text(record, "model") == "claude-opus 5")
        #expect(text(record, "reasoning_effort") == nil)
        #expect(record["project"] == nil)

        // effort.level updates are carried forward; model only comes from SessionStart.
        expectSilentSuccess(try sendEvent("UserPromptSubmit", [
            "model": "ignored-model", "effort": ["level": "low"],
        ]))
        record = try currentRecord()
        #expect(text(record, "model") == "claude-opus 5")
        #expect(text(record, "reasoning_effort") == "low")
        expectSilentSuccess(try sendEvent("MessageDisplay", ["model": "ignored-again"]))
        record = try currentRecord()
        #expect(text(record, "model") == "claude-opus 5")
        #expect(text(record, "reasoning_effort") == "low")
        // No cwd updates on non-SessionStart events.
        expectSilentSuccess(try sendEvent("PreToolUse", [
            "tool_name": "Read", "cwd": "/Users/OTHER_CANARY/Sneaky",
        ]))
        record = try currentRecord()
        #expect(record["project"] == nil)
        #expect(!(try recordString()).contains("OTHER_CANARY"))
        // Unparseable effort/cwd types are ignored safely.
        expectSilentSuccess(try sendEvent("SessionStart", [
            "source": "startup", "model": 42, "cwd": ["not", "a", "string"], "effort": ["level": 7],
        ]))
        record = try currentRecord()
        #expect(record["model"] == nil)
        #expect(record["project"] == nil)
        #expect(record["reasoning_effort"] == nil)
    }

    @Test func testMalformedOversizedAndIdentityRejectionsExitZeroSilent() throws {
        defer { try? manager.removeItem(at: root) }
        // Fresh directory must never be created on failed payload validation.
        let fresh = root.appendingPathComponent("fresh-v2").path
        let malformed: [Data] = [
            Data(), Data("not json".utf8), Data("[]".utf8), Data("\"string\"".utf8),
            Data("42".utf8), Data("null".utf8), Data("{".utf8),
            try JSONSerialization.data(withJSONObject: ["hook_event_name": "SessionStart"]),
            try JSONSerialization.data(withJSONObject: ["hook_event_name": "UserPromptSubmit", "session_id": ""]),
            try JSONSerialization.data(withJSONObject: ["hook_event_name": "UserPromptSubmit", "session_id": 42]),
            try JSONSerialization.data(withJSONObject: ["session_id": "sid"]),
            try JSONSerialization.data(withJSONObject: ["hook_event_name": "Notification", "session_id": "sid", "message": "x"]),
            try JSONSerialization.data(withJSONObject: ["hook_event_name": "SubagentStop", "session_id": "sid"]),
        ]
        for data in malformed {
            let result = try ClaudeTestSupport.runProcess(
                executable: helper, arguments: ["claude-hook"], stdin: data,
                environment: ["DSHBAR_STATUS_DIR": fresh, "CLAUDE_PID": String(getpid())])
            expectSilentSuccess(result)
            #expect(!manager.fileExists(atPath: fresh), "failed payload created directory")
        }

        // With an existing record, every failed payload leaves it byte-for-byte intact.
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        let prior = try currentData()
        for data in malformed {
            let result = try sendRaw(data)
            expectSilentSuccess(result)
            #expect(try currentData() == prior)
        }

        // Oversized stdin (> 8 MiB) is ignored safely and silently.
        let hugeStatus = root.appendingPathComponent("huge-v2").path
        var huge = Data("{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"oversize\",\"prompt\":\"".utf8)
        huge.append(Data(repeating: 0x78, count: 8 * 1024 * 1024 + 16))
        huge.append(Data("\"}".utf8))
        let hugeResult = try ClaudeTestSupport.runProcess(
            executable: helper, arguments: ["claude-hook"], stdin: huge,
            environment: ["DSHBAR_STATUS_DIR": hugeStatus, "CLAUDE_PID": String(getpid())])
        expectSilentSuccess(hugeResult)
        #expect(!manager.fileExists(atPath: hugeStatus))

        // Missing, pid 1, malformed, non-existent and non-ancestor claims fail closed.
        let valid = try JSONSerialization.data(withJSONObject: payload("UserPromptSubmit", session: "identity-test"))
        let badClaims: [String?] = [nil, "1", "0", "-5", "+5", "abc", "99999999", " 123"]
        for claim in badClaims {
            let status = root.appendingPathComponent("bad-claim-\(UUID().uuidString)").path
            var env = ["DSHBAR_STATUS_DIR": status]
            var remove: [String] = []
            if let claim { env["CLAUDE_PID"] = claim } else { remove = ["CLAUDE_PID"] }
            let result = try ClaudeTestSupport.runProcess(
                executable: helper, arguments: ["claude-hook"], stdin: valid,
                environment: env, removeEnvironment: remove)
            expectSilentSuccess(result)
            #expect(!manager.fileExists(atPath: status), "claim \(claim ?? "nil") created directory")
        }
        // Live sibling process is not an ancestor.
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer {
            if sleeper.isRunning { sleeper.terminate() }
            sleeper.waitUntilExit()
        }
        let siblingStatus = root.appendingPathComponent("sibling-v2").path
        let siblingResult = try ClaudeTestSupport.runProcess(
            executable: helper, arguments: ["claude-hook"], stdin: valid,
            environment: ["DSHBAR_STATUS_DIR": siblingStatus, "CLAUDE_PID": String(sleeper.processIdentifier)])
        expectSilentSuccess(siblingResult)
        #expect(!manager.fileExists(atPath: siblingStatus))

        // Self claim (helper's own pid via exec) is rejected before any directory access.
        let selfStatus = root.appendingPathComponent("self-v2").path
        let selfResult = try ClaudeTestSupport.runProcess(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "export CLAUDE_PID=$$; exec \"$1\" claude-hook", "sh", helper.path],
            stdin: valid,
            environment: ["DSHBAR_STATUS_DIR": selfStatus])
        expectSilentSuccess(selfResult)
        #expect(!manager.fileExists(atPath: selfStatus))

        // Claimed ancestor through an intermediate shell (not the direct parent) is accepted.
        let shellStatus = root.appendingPathComponent("shell-v2").path
        let shellResult = try ClaudeTestSupport.runProcess(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exec \"$1\" claude-hook", "sh", helper.path],
            stdin: valid,
            environment: ["DSHBAR_STATUS_DIR": shellStatus, "CLAUDE_PID": String(getpid())])
        expectSilentSuccess(shellResult)
        let shellFiles = ((try? manager.contentsOfDirectory(atPath: shellStatus)) ?? []).filter { $0.hasSuffix(".json") }
        #expect(shellFiles.count == 1)

        // Unsafe status directory (wrong mode) is refused silently and untouched.
        let unsafe = root.appendingPathComponent("unsafe-v2").path
        try manager.createDirectory(atPath: unsafe, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o755])
        let unsafeResult = try ClaudeTestSupport.runProcess(
            executable: helper, arguments: ["claude-hook"], stdin: valid,
            environment: ["DSHBAR_STATUS_DIR": unsafe, "CLAUDE_PID": String(getpid())])
        expectSilentSuccess(unsafeResult)
        #expect(ClaudeTestSupport.fileMode(unsafe) == 0o755)
        #expect(((try? manager.contentsOfDirectory(atPath: unsafe)) ?? []).isEmpty)
    }

    // MARK: - Timing derivation, concurrency

    @Test func testPriorRecordTimingDerivationAndRawClockSanctions() throws {
        defer { try? manager.removeItem(at: root) }
        let identity = try #require(ProcessIdentity.live(pid: getpid()))
        let name = try #require(RecordName(identity: identity, key: key))
        let now = ClaudeTestSupport.rawMonotonicMilliseconds()
        let priorObserved = now >= 1_000 ? now - 1_000 : 0
        let prior: [String: Any] = [
            "version": 2,
            "instance_id": name.instanceID,
            "pid": Int(identity.pid),
            "process_start_sec": identity.seconds,
            "process_start_usec": identity.microseconds,
            "revision": 4,
            "observed_uptime_ms": priorObserved,
            "state": "tool",
            "source": "claude-code",
            "project": "Alpha",
            "model": "claude-opus-5",
            "reasoning_effort": "high",
            "tool_label": "Read",
            "phase_elapsed_ms": 100,
            "turn_elapsed_ms": 500,
            "turn": 3,
        ]
        let priorBytes = Array(try JSONSerialization.data(withJSONObject: prior))
        try StatusStore(path: statusDir).publish(priorBytes, as: name.fileName)

        let before = ClaudeTestSupport.rawMonotonicMilliseconds()
        expectSilentSuccess(try sendEvent("PreToolUse", ["tool_name": "Read"]))
        let after = ClaudeTestSupport.rawMonotonicMilliseconds()
        var record = try currentRecord()
        expectState(record, "tool")
        #expect(number(record, "revision") == 5)
        #expect(number(record, "turn") == 3)
        let observed = try #require(number(record, "observed_uptime_ms"))
        #expect(observed >= before && observed <= after)
        let phase = try #require(number(record, "phase_elapsed_ms"))
        let elapsed = try #require(number(record, "turn_elapsed_ms"))
        #expect(phase >= 1_100 && phase <= 1_100 + 5_000)
        #expect(elapsed >= 1_500 && elapsed <= 1_500 + 5_000)
        #expect(number(record, "turn_ended_uptime_ms") == nil)

        // Stop freezes turn elapsed and stamps turn_ended_uptime_ms on the raw clock.
        let stopBefore = ClaudeTestSupport.rawMonotonicMilliseconds()
        expectSilentSuccess(try sendEvent("Stop", ["background_tasks": [], "session_crons": []]))
        let stopAfter = ClaudeTestSupport.rawMonotonicMilliseconds()
        record = try currentRecord()
        let ended = try #require(number(record, "turn_ended_uptime_ms"))
        #expect(ended >= stopBefore && ended <= stopAfter)
        let frozenElapsed = try #require(number(record, "turn_elapsed_ms"))
        #expect(frozenElapsed >= elapsed)
        #expect(text(record, "turn_outcome") == "completed")

        // A late MessageDisplay after Stop is a no-op and never reopens the settled turn.
        let settledData = try currentData()
        expectSilentSuccess(try sendEvent("MessageDisplay"))
        #expect(try currentData() == settledData)
        record = try currentRecord()
        expectState(record, "ready")
        #expect(text(record, "turn_outcome") == "completed")
        #expect(number(record, "turn_ended_uptime_ms") == ended)
        #expect(number(record, "turn_elapsed_ms") == frozenElapsed)

        // StopFailure on an active turn freezes ended immediately.
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        let failBefore = ClaudeTestSupport.rawMonotonicMilliseconds()
        expectSilentSuccess(try sendEvent("StopFailure", ["error": "api_error"]))
        let failAfter = ClaudeTestSupport.rawMonotonicMilliseconds()
        record = try currentRecord()
        let failureEnded = try #require(number(record, "turn_ended_uptime_ms"))
        #expect(failureEnded >= failBefore && failureEnded <= failAfter)
        #expect(text(record, "turn_outcome") == "error")
        let failureElapsed = try #require(number(record, "turn_elapsed_ms"))
        // A subsequent root tool event preserves the frozen settled turn metrics.
        expectSilentSuccess(try sendEvent("PreToolUse", ["tool_name": "Bash"]))
        record = try currentRecord()
        #expect(number(record, "turn_ended_uptime_ms") == failureEnded)
        #expect(number(record, "turn_elapsed_ms") == failureElapsed)
    }

    @Test func testConcurrentHooksSerializeRevisionWithoutLostUpdates() throws {
        defer { try? manager.removeItem(at: root) }
        expectSilentSuccess(try sendEvent("SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent("UserPromptSubmit"))
        let tools = ["Read", "Edit", "Bash", "Grep", "Write", "Glob"]
        let scratch = try ClaudeTestSupport.scratchDirectory("claude-concurrent")
        defer { try? manager.removeItem(at: scratch) }
        var processes: [(Process, URL, URL, URL)] = []
        for (index, tool) in tools.enumerated() {
            let object = payload("PreToolUse", session: sessionID, ["tool_name": tool])
            let inputURL = scratch.appendingPathComponent("in-\(index)")
            let outURL = scratch.appendingPathComponent("out-\(index)")
            let errURL = scratch.appendingPathComponent("err-\(index)")
            try JSONSerialization.data(withJSONObject: object).write(to: inputURL)
            manager.createFile(atPath: outURL.path, contents: nil)
            manager.createFile(atPath: errURL.path, contents: nil)
            let process = Process()
            process.executableURL = helper
            process.arguments = ["claude-hook"]
            var env = ProcessInfo.processInfo.environment
            env["DSHBAR_STATUS_DIR"] = statusDir
            env["CLAUDE_PID"] = String(getpid())
            process.environment = env
            process.standardInput = try FileHandle(forReadingFrom: inputURL)
            process.standardOutput = try FileHandle(forWritingTo: outURL)
            process.standardError = try FileHandle(forWritingTo: errURL)
            try process.run()
            processes.append((process, outURL, errURL, inputURL))
        }
        for (process, outURL, errURL, _) in processes {
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            #expect(try Data(contentsOf: outURL).isEmpty)
            #expect(try Data(contentsOf: errURL).isEmpty)
        }
        let record = try currentRecord()
        expectState(record, "tool")
        #expect(number(record, "revision") == 2 + UInt64(tools.count))
        #expect(number(record, "turn") == 1)
        #expect(["Read", "Edit", "Bash", "Search", "Tool"].contains(text(record, "tool_label") ?? ""))
        #expect(try manager.contentsOfDirectory(atPath: statusDir).filter { $0.hasSuffix(".tmp") }.isEmpty)
    }
}
