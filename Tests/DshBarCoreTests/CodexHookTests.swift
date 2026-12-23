import CryptoKit
import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct CodexHookTests {
    private typealias Failure = CodexTestSupport.Failure
    private typealias RunResult = CodexTestSupport.RunResult
    private typealias Harness = CodexTestSupport.Harness

    private let manager = FileManager.default
    private let sessionID = "codex-session-6b2f"
    private let key: String

    init() {
        key = Self.expectedKey("codex-session-6b2f")
    }

    private static func expectedKey(_ sessionID: String) -> String {
        let digest = SHA256.hash(data: Data(("codex:" + sessionID).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func payload(_ event: String, session: String? = nil,
                         _ fields: [String: Any] = [:]) -> [String: Any] {
        var object = fields
        object["hook_event_name"] = event
        if let session { object["session_id"] = session }
        return object
    }

    private func sendEvent(_ harness: Harness, _ event: String,
                           _ fields: [String: Any] = [:], session: String? = nil,
                           layers: Int = 0) throws -> RunResult {
        try harness.send(payload(event, session: session ?? sessionID, fields), layers: layers)
    }

    private func expectSilentSuccess(_ result: RunResult) {
        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
    }

    private func expectJSONRequiredSuccess(_ result: RunResult) {
        #expect(result.status == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "{}")
        #expect(result.stderr.isEmpty)
    }

    private func recordFiles(_ harness: Harness) -> [String] {
        ((try? manager.contentsOfDirectory(atPath: harness.statusDir)) ?? [])
            .filter { $0.hasSuffix(".json") }.sorted()
    }

    private func currentRecord(_ harness: Harness) throws -> [String: Any] {
        let files = recordFiles(harness)
        guard files.count == 1 else {
            throw Failure("expected exactly one record, found \(files)")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: harness.statusDir)
            .appendingPathComponent(files[0]))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("record is not a JSON object")
        }
        return object
    }

    private func currentData(_ harness: Harness) throws -> Data {
        let files = recordFiles(harness)
        guard files.count == 1 else { throw Failure("expected one record, found \(files)") }
        return try Data(contentsOf: URL(fileURLWithPath: harness.statusDir)
            .appendingPathComponent(files[0]))
    }

    private func recordString(_ harness: Harness) throws -> String {
        String(decoding: try currentData(harness), as: UTF8.self)
    }

    private func dataForKey(_ harness: Harness, _ key: String) throws -> Data {
        let file = harness.statusDir + "/" + { () -> String in
            let files = recordFiles(harness).filter { $0.hasSuffix("-\(key).json") }
            return files.first ?? ""
        }()
        guard !file.hasSuffix("/") else { throw Failure("missing record for key \(key)") }
        return try Data(contentsOf: URL(fileURLWithPath: file))
    }

    private func text(_ record: [String: Any], _ key: String) -> String? {
        record[key] as? String
    }

    private func number(_ record: [String: Any], _ key: String) -> UInt64? {
        (record[key] as? NSNumber)?.uint64Value
    }

    private func isOpaqueRef(_ value: Any?) -> Bool {
        guard let text = value as? String else { return false }
        return text.count == 16 && text.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    private func expectNoForbiddenMetrics(_ record: [String: Any]) {
        for key in ["tokens_per_second", "throughput_kind", "context_percent", "reasoning_effort"] {
            #expect(record[key] == nil, "unexpected metric key \(key)")
        }
    }

    private func snapshot(_ harness: Harness) -> Snapshot? {
        StatusDirectory(path: harness.statusDir, format: .v2, rawToMonotonic: { 0 }).snapshots().first
    }

    // MARK: - Identity, key, allowlisted SessionStart fields

    @Test func testSessionStartIdentityKeyAllowlistAndSource() throws {
        let harness = try Harness(label: "codex-start")
        defer { harness.shutdown() }
        let identity = try #require(ProcessIdentity.live(pid: harness.hostPID))
        let before = CodexTestSupport.rawMonotonicMilliseconds()
        let canaries = [
            "CANARY_PROMPT_1a2", "CANARY_TOOL_INPUT_1a2", "CANARY_TOOL_RESPONSE_1a2",
            "CANARY_LAST_ASSISTANT_1a2", "CANARY_TRANSCRIPT_1a2", "CANARY_ERROR_1a2",
            "CANARY_CWD_PARENT_1a2", "CANARY_THREAD_1a2", "CANARY_TURN_1a2",
            "CANARY_REQUEST_1a2", "CANARY_ENV_1a2", "CANARY_AGENT_1a2",
            "CANARY_SUGGESTIONS_1a2", "CANARY_DELTA_1a2",
        ]
        let object = payload("SessionStart", session: sessionID, [
            "source": "startup",
            "model": "gpt-5",
            "cwd": "/Users/CANARY_CWD_PARENT_1a2/Projects/My Project",
            "thread_id": "CANARY_THREAD_1a2",
            "turn_id": "CANARY_TURN_1a2",
            "request_id": "CANARY_REQUEST_1a2",
            "agent_id": "",
            "agent_type": "CANARY_AGENT_1a2",
            "prompt": "CANARY_PROMPT_1a2",
            "tool_input": ["command": "CANARY_TOOL_INPUT_1a2"],
            "tool_response": "CANARY_TOOL_RESPONSE_1a2",
            "last_assistant_message": "CANARY_LAST_ASSISTANT_1a2",
            "transcript_path": "/tmp/CANARY_TRANSCRIPT_1a2.jsonl",
            "error": "CANARY_ERROR_1a2",
            "permission_suggestions": ["CANARY_SUGGESTIONS_1a2"],
            "delta": "CANARY_DELTA_1a2",
        ])
        let result = try harness.run(try JSONSerialization.data(withJSONObject: object))
        let after = CodexTestSupport.rawMonotonicMilliseconds()
        #expect(result.status == 0)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
        let files = recordFiles(harness)
        #expect(files == ["\(identity.instanceID)-\(key).json"])
        #expect(try manager.contentsOfDirectory(atPath: harness.statusDir).count == 1)
        #expect(CodexTestSupport.fileMode(harness.statusDir) == 0o700)
        #expect(CodexTestSupport.fileMode("\(harness.statusDir)/\(files[0])") == 0o600)
        let record = try currentRecord(harness)
        #expect(record["version"] as? Int == 2)
        #expect(text(record, "source") == "codex")
        #expect(text(record, "state") == "ready")
        #expect(text(record, "model") == "gpt-5")
        #expect(text(record, "project") == "My Project")
        #expect(number(record, "pid") == UInt64(identity.pid))
        #expect(number(record, "process_start_sec") == identity.seconds)
        #expect(number(record, "process_start_usec") == identity.microseconds)
        #expect(text(record, "instance_id") == "\(identity.instanceID)-\(key)")
        #expect(number(record, "revision") == 1)
        #expect(number(record, "phase_elapsed_ms") == 0)
        let observed = try #require(number(record, "observed_uptime_ms"))
        #expect(observed >= before && observed <= after)
        for absent in ["turn", "turn_outcome", "turn_ended_uptime_ms", "turn_elapsed_ms",
                       "tool_label", "output_tokens"] {
            #expect(record[absent] == nil, "unexpected \(absent)")
        }
        expectNoForbiddenMetrics(record)
        let textRecord = try recordString(harness)
        #expect(!textRecord.contains(sessionID))
        for forbiddenKey in ["prompt", "tool_input", "tool_response", "last_assistant_message",
                             "transcript_path", "error", "permission_suggestions", "delta", "cwd",
                             "session_id", "thread_id", "turn_id", "request_id", "agent_id",
                             "agent_type", "reason"] {
            #expect(record[forbiddenKey] == nil, "stored forbidden key \(forbiddenKey)")
        }
        for canary in canaries + ["CANARY_CWD_PARENT_1a2"] {
            #expect(!textRecord.contains(canary), "leaked \(canary)")
        }
        let snap = try #require(snapshot(harness))
        #expect(snap.state == .ready)
        #expect(snap.source == "codex")
        #expect(snap.sourceName == "Codex")
        #expect(snap.project == "My Project")
        #expect(snap.completion == nil)
    }

    @Test func testKeyIsSessionIDHashAndSessionEndRemovesOnlyItsKey() throws {
        let harness = try Harness(label: "codex-keys")
        defer { harness.shutdown() }
        let sessionA = "session-alpha"
        let sessionB = "session-beta"
        let keyA = Self.expectedKey(sessionA)
        let keyB = Self.expectedKey(sessionB)
        #expect(keyA.count == 16 && keyA.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(keyA != keyB)
        // On root events thread_id == session_id in real Codex payloads; keeping the key on
        // session_id also lets subagent events (same session_id, child thread_id) find the root.
        expectSilentSuccess(try sendEvent(harness, "SessionStart", [
            "source": "startup", "thread_id": sessionA,
        ], session: sessionA))
        expectSilentSuccess(try sendEvent(harness, "SessionStart", [
            "source": "startup", "thread_id": sessionB,
        ], session: sessionB))
        #expect(recordFiles(harness).count == 2)
        #expect(recordFiles(harness).contains { $0.hasSuffix("-\(keyA).json") })
        #expect(recordFiles(harness).contains { $0.hasSuffix("-\(keyB).json") })
        for file in recordFiles(harness) {
            let data = try Data(contentsOf: URL(fileURLWithPath: harness.statusDir)
                .appendingPathComponent(file))
            let content = String(decoding: data, as: UTF8.self)
            #expect(!content.contains(sessionA) && !content.contains(sessionB))
        }
        expectSilentSuccess(try sendEvent(harness, "SessionEnd", ["reason": "other"], session: sessionA))
        #expect(recordFiles(harness).count == 1)
        #expect(recordFiles(harness).contains { $0.hasSuffix("-\(keyB).json") })
        // Idempotent SessionEnd and missing SessionEnd do not create records or throw.
        expectSilentSuccess(try sendEvent(harness, "SessionEnd", ["reason": "other"], session: sessionA))
        expectSilentSuccess(try sendEvent(harness, "SessionEnd", ["reason": "other"], session: "missing"))
        #expect(recordFiles(harness).count == 1)
        // Fork with a new session id creates a second record; the original is untouched.
        let forkID = "session-fork"
        expectSilentSuccess(try sendEvent(harness, "SessionStart", ["source": "fork"], session: forkID))
        #expect(recordFiles(harness).count == 2)
        #expect(recordFiles(harness).contains { $0.hasSuffix("-\(Self.expectedKey(forkID)).json") })
        expectSilentSuccess(try sendEvent(harness, "SessionEnd", ["reason": "other"], session: forkID))
        expectSilentSuccess(try sendEvent(harness, "SessionEnd", ["reason": "other"], session: sessionB))
        #expect(recordFiles(harness).isEmpty)
    }

    // MARK: - Lifecycle, timers, outcomes, metrics

    @Test func testFullLifecycleStatesTimersOutcomesAndOutputTokens() throws {
        let harness = try Harness(label: "codex-lifecycle")
        defer { harness.shutdown() }
        expectSilentSuccess(try sendEvent(harness, "SessionStart", [
            "source": "startup", "model": "gpt-5", "cwd": "/Users/tester/Projects/Alpha",
        ]))
        var record = try currentRecord(harness)
        #expect(number(record, "revision") == 1)
        #expect(text(record, "source") == "codex")
        #expect(text(record, "project") == "Alpha")
        #expect(text(record, "model") == "gpt-5")

        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", [
            "prompt": "CANARY_TURN1_PROMPT", "turn_id": "CANARY_TURN",
        ]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "working")
        #expect(number(record, "turn") == 1)
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
        #expect(number(record, "turn_elapsed_ms") == 0)
        #expect(number(record, "phase_elapsed_ms") == 0)
        #expect(record["output_tokens"] == nil)
        #expect(!(try recordString(harness)).contains("CANARY_TURN1_PROMPT"))

        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", [
            "kind": "sampling", "attempt_number": 1, "request_id": "CANARY_REQ_1",
            "model": "gpt-5", "thread_id": "CANARY_THREAD", "turn_id": "CANARY_TURN",
        ]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "waiting")
        #expect(number(record, "turn") == 1)
        #expect(record["turn_outcome"] == nil)
        #expect(number(record, "phase_elapsed_ms") == 0)
        #expect(record["tool_label"] == nil)
        let waitingText = try recordString(harness)
        #expect(!waitingText.contains("CANARY_REQ_1") && !waitingText.contains("CANARY_THREAD"))

        // Completed model attempt keeps waiting until a tool or Stop; usage accumulates.
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "attempt_number": 1,
            "token_usage": ["output_tokens": 5, "input_tokens": 99, "total_tokens": 104],
            "error": NSNull(),
        ]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "waiting")
        #expect(number(record, "output_tokens") == 5)
        #expect(number(record, "turn") == 1)

        expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
            "tool_name": "Bash", "tool_use_id": "CANARY_TOOL_USE_1",
            "tool_input": ["command": "CANARY_BASH_COMMAND"],
        ]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "tool")
        #expect(text(record, "tool_label") == "Bash")
        #expect(!(try recordString(harness)).contains("CANARY_BASH_COMMAND"))
        #expect(!(try recordString(harness)).contains("CANARY_TOOL_USE_1"))

        // A PostModelRequest can interleave with tool hooks; it must not hide the tool.
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed",
            "token_usage": ["output_tokens": 7],
        ]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "tool")
        #expect(text(record, "tool_label") == "Bash")
        #expect(number(record, "output_tokens") == 12)

        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", [
            "tool_name": "Bash", "tool_input": ["command": "CANARY_PERMISSION_COMMAND"],
        ]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "approval")
        #expect(record["tool_label"] == nil)
        #expect(try #require(snapshot(harness)).completion == nil)
        #expect(!(try recordString(harness)).contains("CANARY_PERMISSION_COMMAND"))

        expectSilentSuccess(try sendEvent(harness, "PostToolUse", [
            "tool_name": "Bash", "tool_use_id": "CANARY_TOOL_USE_1",
            "tool_response": "CANARY_BASH_RESPONSE",
        ]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "working")
        #expect(record["tool_label"] == nil)
        #expect(record["turn_outcome"] == nil)
        #expect(number(record, "output_tokens") == 12)
        #expect(!(try recordString(harness)).contains("CANARY_BASH_RESPONSE"))

        // Stop completes the turn, freezes ended on the raw clock and settles the sum.
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", [
            "kind": "sampling", "attempt_number": 1,
        ]))
        #expect(text(try currentRecord(harness), "state") == "waiting")
        let stopBefore = CodexTestSupport.rawMonotonicMilliseconds()
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", [
            "stop_hook_active": false, "last_assistant_message": "CANARY_STOP_MESSAGE",
        ]))
        let stopAfter = CodexTestSupport.rawMonotonicMilliseconds()
        record = try currentRecord(harness)
        #expect(text(record, "state") == "ready")
        #expect(number(record, "turn") == 1)
        #expect(text(record, "turn_outcome") == "completed")
        let ended = try #require(number(record, "turn_ended_uptime_ms"))
        #expect(ended >= stopBefore && ended <= stopAfter)
        #expect(number(record, "turn_elapsed_ms") != nil)
        #expect(number(record, "output_tokens") == 12)
        #expect(try #require(snapshot(harness)).completion?.kind == .done)
        #expect(!(try recordString(harness)).contains("CANARY_STOP_MESSAGE"))
        expectNoForbiddenMetrics(record)

        // Next root prompt starts turn 2 and resets the token accumulator and outcome.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", ["prompt": "CANARY_TURN2"]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "working")
        #expect(number(record, "turn") == 2)
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
        #expect(number(record, "turn_elapsed_ms") == 0)
        #expect(record["output_tokens"] == nil)

        // A provider-reported zero is real.
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 0],
        ]))
        #expect(number(try currentRecord(harness), "output_tokens") == 0)

        // Active turn: PreCompact -> compacting; PostCompact -> working and outcome cleared.
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", ["tool_name": "Bash"]))
        expectSilentSuccess(try sendEvent(harness, "PreCompact", ["trigger": "manual"]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "compacting")
        #expect(try #require(snapshot(harness)).completion == nil)
        expectSilentSuccess(try sendEvent(harness, "PostCompact", ["trigger": "manual"]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "working")
        #expect(record["turn_outcome"] == nil)
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "ready")
        #expect(text(record, "turn_outcome") == "completed")
        #expect(number(record, "output_tokens") == 0)
        let completedEnded = try #require(number(record, "turn_ended_uptime_ms"))
        let completedElapsed = try #require(number(record, "turn_elapsed_ms"))

        // Idle compact hides Done while compacting and preserves it after PostCompact.
        expectSilentSuccess(try sendEvent(harness, "PreCompact", ["trigger": "auto"]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "compacting")
        #expect(try #require(snapshot(harness)).completion == nil)
        expectSilentSuccess(try sendEvent(harness, "PostCompact", ["trigger": "auto"]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "ready")
        #expect(text(record, "turn_outcome") == "completed")
        #expect(number(record, "turn_ended_uptime_ms") == completedEnded)
        #expect(number(record, "turn_elapsed_ms") == completedElapsed)
        #expect(try #require(snapshot(harness)).completion?.kind == .done)

        // Interrupt: ready + interrupted, ended frozen, output tokens omitted, reason ignored.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 5],
        ]))
        let interruptBefore = CodexTestSupport.rawMonotonicMilliseconds()
        expectJSONRequiredSuccess(try sendEvent(harness, "Interrupt", [
            "reason": "CANARY_INTERRUPT_REASON",
        ]))
        let interruptAfter = CodexTestSupport.rawMonotonicMilliseconds()
        record = try currentRecord(harness)
        #expect(text(record, "state") == "ready")
        #expect(number(record, "turn") == 3)
        #expect(text(record, "turn_outcome") == "interrupted")
        let interruptEnded = try #require(number(record, "turn_ended_uptime_ms"))
        #expect(interruptEnded >= interruptBefore && interruptEnded <= interruptAfter)
        #expect(record["output_tokens"] == nil)
        #expect(try #require(snapshot(harness)).completion?.kind == .interrupted)
        #expect(!(try recordString(harness)).contains("CANARY_INTERRUPT_REASON"))

        // Provisional error from PostModelRequest.status=failed, cleared by next PreModelRequest.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 5],
        ]))
        let failBefore = CodexTestSupport.rawMonotonicMilliseconds()
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "failed", "error": "CANARY_ERROR_TEXT",
            "token_usage": NSNull(), "response_id": NSNull(),
        ]))
        let failAfter = CodexTestSupport.rawMonotonicMilliseconds()
        record = try currentRecord(harness)
        #expect(text(record, "state") == "ready")
        #expect(number(record, "turn") == 4)
        #expect(text(record, "turn_outcome") == "error")
        let failEnded = try #require(number(record, "turn_ended_uptime_ms"))
        #expect(failEnded >= failBefore && failEnded <= failAfter)
        #expect(record["output_tokens"] == nil)
        #expect(try #require(snapshot(harness)).completion?.kind == .error)
        #expect(!(try recordString(harness)).contains("CANARY_ERROR_TEXT"))

        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "waiting")
        #expect(number(record, "turn") == 4)
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
        #expect(number(record, "output_tokens") == 5)
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 7],
        ]))
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        record = try currentRecord(harness)
        #expect(text(record, "turn_outcome") == "completed")
        #expect(number(record, "output_tokens") == 12)

        // Stop with stop_hook_active=true is a continuation: working, no outcome.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": true]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "working")
        #expect(number(record, "turn") == 5)
        #expect(record["turn_outcome"] == nil)
        #expect(record["turn_ended_uptime_ms"] == nil)
        #expect(try #require(snapshot(harness)).completion == nil)
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        record = try currentRecord(harness)
        #expect(text(record, "turn_outcome") == "completed")

        // Stop without a turn does not fabricate completion.
        let other = "no-turn-session"
        expectSilentSuccess(try sendEvent(harness, "SessionStart", ["source": "startup"], session: other))
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false], session: other))
        let otherFiles = recordFiles(harness).filter { $0.hasSuffix("-\(Self.expectedKey(other)).json") }
        #expect(otherFiles.count == 1)
        let otherData = try Data(contentsOf: URL(fileURLWithPath: harness.statusDir)
            .appendingPathComponent(otherFiles[0]))
        let otherRecord = try #require(try JSONSerialization.jsonObject(with: otherData) as? [String: Any])
        #expect(text(otherRecord, "state") == "ready")
        #expect(otherRecord["turn"] == nil)
        #expect(otherRecord["turn_outcome"] == nil)
        #expect(otherRecord["turn_ended_uptime_ms"] == nil)
    }

    @Test func testOutputTokenSumRetryPoisonAndCompactionExclusion() throws {
        let harness = try Harness(label: "codex-tokens")
        defer { harness.shutdown() }
        expectSilentSuccess(try sendEvent(harness, "SessionStart", ["source": "startup"]))
        var record = try currentRecord(harness)

        // Forced retry: failed attempt (null usage) does not poison; completed attempt sums.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "failed", "token_usage": NSNull(), "response_id": NSNull(),
        ]))
        #expect(text(try currentRecord(harness), "turn_outcome") == "error")
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 7],
        ]))
        #expect(number(try currentRecord(harness), "output_tokens") == 7)
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        #expect(number(try currentRecord(harness), "output_tokens") == 7)

        // Tool turn: 5 + 7 = 12.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 5],
        ]))
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", ["tool_name": "Bash"]))
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", ["tool_name": "Bash"]))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 7],
        ]))
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        #expect(number(try currentRecord(harness), "output_tokens") == 12)

        // Completed attempt with null token_usage poisons the whole turn.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 5],
        ]))
        #expect(number(try currentRecord(harness), "output_tokens") == 5)
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": NSNull(),
        ]))
        #expect(try currentRecord(harness)["output_tokens"] == nil)
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        let poisoned = try currentRecord(harness)
        #expect(text(poisoned, "state") == "ready")
        #expect(text(poisoned, "turn_outcome") == "completed")
        #expect(poisoned["output_tokens"] == nil)

        // Missing token_usage or malformed output_tokens also poisons a completed attempt.
        for badUsage in [nil, "not-an-object", ["output_tokens": NSNull()],
                         ["output_tokens": -1], ["output_tokens": "5"],
                         ["output_tokens": true], ["output_tokens": 1.5]] as [Any?] {
            expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
            expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
            var fields: [String: Any] = ["kind": "sampling", "status": "completed"]
            if let badUsage { fields["token_usage"] = badUsage }
            expectSilentSuccess(try sendEvent(harness, "PostModelRequest", fields))
            expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
            let record = try currentRecord(harness)
            #expect(text(record, "turn_outcome") == "completed")
            #expect(record["output_tokens"] == nil, "usage \(String(describing: badUsage))")
        }

        // Cancelled attempts are ignored and never poison; Interrupt follows.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 4],
        ]))
        let beforeCancelled = try currentData(harness)
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "cancelled", "token_usage": NSNull(),
        ]))
        #expect(try currentData(harness) == beforeCancelled)
        expectJSONRequiredSuccess(try sendEvent(harness, "Interrupt"))
        #expect(try currentRecord(harness)["output_tokens"] == nil)

        // Compaction attempts are excluded and never poison; sampling sum survives.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 5],
        ]))
        expectSilentSuccess(try sendEvent(harness, "PreCompact", ["trigger": "manual"]))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "foreground_compaction"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "foreground_compaction", "status": "completed",
            "token_usage": ["output_tokens": 70],
        ]))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "background_compaction"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "background_compaction", "status": "completed",
            "token_usage": NSNull(),
        ]))
        expectSilentSuccess(try sendEvent(harness, "PostCompact", ["trigger": "manual"]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "working")
        #expect(text(record, "turn_outcome") == nil)
        #expect(number(record, "output_tokens") == 5)
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        record = try currentRecord(harness)
        #expect(text(record, "turn_outcome") == "completed")
        #expect(number(record, "output_tokens") == 5)

        // A completed turn with no completed sampling attempt omits output_tokens.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        record = try currentRecord(harness)
        #expect(text(record, "turn_outcome") == "completed")
        #expect(record["output_tokens"] == nil)
    }

    // MARK: - Tool labels, correlation, approval

    @Test func testToolLabelsCorrelationAndApprovalClearPaths() throws {
        let harness = try Harness(label: "codex-tools")
        defer { harness.shutdown() }
        expectSilentSuccess(try sendEvent(harness, "SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", ["prompt": "go"]))
        let cases: [(String, String)] = [
            ("Bash", "Bash"), ("PowerShell", "Bash"), ("apply_patch", "Edit"),
            ("Edit", "Edit"), ("Write", "Edit"),
            ("mcp__canary_server__secret_tool", "MCP"), ("spawn_agent", "Agent"),
            ("SomeFutureTool", "Tool"), ("", "Tool"),
        ]
        for (raw, expected) in cases {
            expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
                "tool_name": raw, "tool_use_id": "CANARY_TOOL_USE_ID_\(raw)",
                "tool_input": ["value": "CANARY_TOOL_INPUT_\(raw)"],
            ]))
            let record = try currentRecord(harness)
            #expect(text(record, "state") == "tool")
            #expect(text(record, "tool_label") == expected, "\(raw)")
            let recordText = try recordString(harness)
            #expect(!recordText.contains("CANARY_TOOL_INPUT_\(raw)"))
            #expect(!recordText.contains("CANARY_TOOL_USE_ID"))
            if raw != expected && !raw.isEmpty {
                #expect(!recordText.contains(raw), "raw tool name \(raw) leaked")
            }
            expectSilentSuccess(try sendEvent(harness, "PostToolUse", ["tool_name": raw]))
        }

        // PreToolUse -> PermissionRequest -> PostToolUse (allow) clears approval.
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
            "tool_name": "Bash", "tool_use_id": "tool-allow",
        ]))
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", [
            "tool_name": "Bash", "tool_input": ["command": "CANARY_APPROVAL_INPUT"],
        ]))
        var record = try currentRecord(harness)
        #expect(text(record, "state") == "approval")
        #expect(record["tool_label"] == nil)
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", [
            "tool_name": "Bash", "tool_use_id": "tool-allow",
        ]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "working")
        #expect(record["tool_label"] == nil)
        #expect(record["turn_outcome"] == nil)

        // Parallel tool correlation: a mismatched PostToolUse leaves the current tool intact.
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
            "tool_name": "Bash", "tool_use_id": "tool-A",
        ]))
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
            "tool_name": "apply_patch", "tool_use_id": "tool-B",
        ]))
        record = try currentRecord(harness)
        #expect(text(record, "tool_label") == "Edit")
        let beforeMismatch = try currentData(harness)
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", [
            "tool_name": "Bash", "tool_use_id": "tool-A",
        ]))
        #expect(try currentData(harness) == beforeMismatch)
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", [
            "tool_name": "apply_patch", "tool_use_id": "tool-B",
        ]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "working")
        #expect(record["tool_label"] == nil)
        // Missing tool_use_id falls back to clearing the current tool.
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", ["tool_name": "Bash"]))
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", ["tool_name": "Bash"]))
        #expect(text(try currentRecord(harness), "state") == "working")

        // PreToolUse -> PermissionRequest -> PreModelRequest (deny path) clears approval.
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
            "tool_name": "Bash", "tool_use_id": "tool-deny",
        ]))
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", ["tool_name": "Bash"]))
        #expect(text(try currentRecord(harness), "state") == "approval")
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "waiting")
        #expect(record["tool_label"] == nil)

        // Approval clears on Stop and on Interrupt as well.
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", ["tool_name": "Bash"]))
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", ["tool_name": "Bash"]))
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "ready")
        #expect(text(record, "turn_outcome") == "completed")

        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", ["tool_name": "Bash"]))
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", ["tool_name": "Bash"]))
        expectJSONRequiredSuccess(try sendEvent(harness, "Interrupt"))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "ready")
        #expect(text(record, "turn_outcome") == "interrupted")
        #expect(record["tool_label"] == nil)
    }

    @Test func testSubagentIsolationBubbledApprovalAndTwoTerminals() throws {
        let harness = try Harness(label: "codex-subagent")
        defer { harness.shutdown() }
        expectSilentSuccess(try sendEvent(harness, "SessionStart", [
            "source": "startup", "model": "gpt-5", "cwd": "/Users/tester/RootProject",
        ]))
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", ["prompt": "root"]))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"]))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", [
            "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 5],
        ]))
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
            "tool_name": "spawn_agent", "tool_use_id": "root-spawn",
        ]))
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", [
            "tool_name": "spawn_agent", "tool_use_id": "root-spawn",
        ]))
        let baseline = try currentRecord(harness)
        #expect(text(baseline, "state") == "working")
        #expect(number(baseline, "turn") == 1)
        #expect(number(baseline, "output_tokens") == 5)
        let baselineData = try currentData(harness)
        let childThread = "child-thread-0001"
        let sub: [String: Any] = [
            "session_id": sessionID, "thread_id": childThread,
            "agent_id": "agent-secret-1", "agent_type": "default",
        ]

        func subPayload(_ event: String, _ extra: [String: Any] = [:]) -> [String: Any] {
            var object = payload(event, session: sessionID, extra)
            for (key, value) in sub { object[key] = value }
            return object
        }

        // All other subagent events leave the root record byte-for-byte unchanged.
        let ignored: [[String: Any]] = [
            subPayload("SubagentStart", ["agent_type": "default"]),
            subPayload("SubagentStop", ["stop_hook_active": false]),
            subPayload("UserPromptSubmit", ["prompt": "CANARY_SUB_PROMPT"]),
            subPayload("PreModelRequest", ["kind": "sampling", "attempt_number": 1]),
            subPayload("PostModelRequest", [
                "kind": "sampling", "status": "completed", "token_usage": ["output_tokens": 99],
            ]),
            subPayload("PreToolUse", ["tool_name": "Edit", "tool_use_id": "sub-tool"]),
            subPayload("PostToolUse", ["tool_name": "Edit", "tool_use_id": "sub-tool"]),
            subPayload("PreCompact", ["trigger": "auto"]),
            subPayload("PostCompact", ["trigger": "auto"]),
            subPayload("Stop", ["stop_hook_active": false]),
            subPayload("Interrupt", [:]),
            subPayload("SessionEnd", ["reason": "other"]),
        ]
        for object in ignored {
            let sent = try harness.send(object)
            let ignoredEvent = object["hook_event_name"] as? String
            if ignoredEvent == "SubagentStop" || ignoredEvent == "Stop" || ignoredEvent == "Interrupt" {
                expectJSONRequiredSuccess(sent)
            } else {
                expectSilentSuccess(sent)
            }
            #expect(try currentData(harness) == baselineData,
                    "subagent event changed root record: \(object["hook_event_name"] ?? "?")")
        }
        #expect(recordFiles(harness).count == 1)

        // Root spawn_agent is a normal root tool event (already exercised above).
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
            "tool_name": "spawn_agent", "tool_use_id": "root-spawn-2",
        ]))
        let rootTool = try currentRecord(harness)
        #expect(text(rootTool, "state") == "tool")
        #expect(text(rootTool, "tool_label") == "Agent")
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", [
            "tool_name": "spawn_agent", "tool_use_id": "root-spawn-2",
        ]))

        // Subagent PermissionRequest bubbles approval to the root record.
        expectSilentSuccess(try harness.send(subPayload("PermissionRequest", [
            "tool_name": "mcp__canary_subagent_tool",
            "tool_input": ["command": "CANARY_SUB_PERMISSION"],
        ])))
        var record = try currentRecord(harness)
        #expect(text(record, "state") == "approval")
        #expect((number(record, "revision") ?? 0) > (number(baseline, "revision") ?? 0))
        #expect(number(record, "turn") == 1)
        #expect(record["tool_label"] == nil)
        let bubbled = try recordString(harness)
        #expect(!bubbled.contains("agent-secret-1"))
        #expect(!bubbled.contains(childThread))
        #expect(!bubbled.contains("mcp__canary_subagent_tool"))
        #expect(!bubbled.contains("CANARY_SUB_PERMISSION"))
        #expect(recordFiles(harness).count == 1)

        // Subagent PostToolUse clears the bubbled approval.
        expectSilentSuccess(try harness.send(subPayload("PostToolUse", ["tool_name": "Bash"])))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "working")
        #expect(record["tool_label"] == nil)
        #expect(record["turn_outcome"] == nil)
        #expect(recordFiles(harness).count == 1)

        // After Done, subagent PostToolUse must not clear or alter the completed turn.
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        let done = try currentRecord(harness)
        #expect(text(done, "turn_outcome") == "completed")
        let doneData = try currentData(harness)
        expectSilentSuccess(try harness.send(subPayload("PostToolUse", ["tool_name": "Bash"])))
        #expect(try currentData(harness) == doneData)

        // Empty agent_id is treated as root.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", ["agent_id": ""]))
        #expect(number(try currentRecord(harness), "turn") == 2)

        // Two terminals: a second session is a second record; child events on the
        // second session never touch the first.
        let rootDataBeforeSecond = try dataForKey(harness, key)
        let sessionB = "session-terminal-B"
        expectSilentSuccess(try sendEvent(harness, "SessionStart", [
            "source": "startup", "cwd": "/Users/tester/OtherProject",
        ], session: sessionB))
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", ["prompt": "other"], session: sessionB))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"], session: sessionB))
        #expect(recordFiles(harness).count == 2)
        let firstKey = key
        #expect(recordFiles(harness).contains { $0.hasSuffix("-\(firstKey).json") })
        #expect(recordFiles(harness).contains { $0.hasSuffix("-\(Self.expectedKey(sessionB)).json") })
        #expect(try dataForKey(harness, key) == rootDataBeforeSecond)
    }

    // MARK: - Privacy, malformed input, identity, stdout discipline

    @Test func testCanaryLeakPrivacyAcrossAllEvents() throws {
        let harness = try Harness(label: "codex-privacy")
        defer { harness.shutdown() }
        let canaries = [
            "CANARY_PROMPT_9e4", "CANARY_TOOL_INPUT_9e4", "CANARY_TOOL_RESPONSE_9e4",
            "CANARY_LAST_ASSISTANT_9e4", "CANARY_TRANSCRIPT_9e4", "CANARY_ERROR_9e4",
            "CANARY_SUGGESTIONS_9e4", "CANARY_DELTA_9e4", "CANARY_CWD_9e4",
            "CANARY_SESSION_9e4", "CANARY_THREAD_9e4", "CANARY_TURN_9e4",
            "CANARY_REQUEST_9e4", "CANARY_RESPONSE_9e4", "CANARY_TOOL_USE_9e4",
            "CANARY_TOOL_NAME_9e4", "CANARY_AGENT_9e4", "CANARY_ENV_9e4",
            "CANARY_WORKSPACE_9e4", "CANARY_REASON_9e4",
        ]
        let session = "CANARY_SESSION_9e4"
        let noise: [String: Any] = [
            "prompt": "CANARY_PROMPT_9e4",
            "tool_input": ["command": "CANARY_TOOL_INPUT_9e4"],
            "tool_response": "CANARY_TOOL_RESPONSE_9e4",
            "last_assistant_message": "CANARY_LAST_ASSISTANT_9e4",
            "transcript_path": "/tmp/CANARY_TRANSCRIPT_9e4.jsonl",
            "agent_transcript_path": "/tmp/CANARY_TRANSCRIPT_9e4-agent.jsonl",
            "error": "CANARY_ERROR_9e4",
            "permission_suggestions": ["CANARY_SUGGESTIONS_9e4"],
            "delta": "CANARY_DELTA_9e4",
            "cwd": "/Users/CANARY_CWD_9e4/Project",
            "thread_id": "CANARY_THREAD_9e4",
            "turn_id": "CANARY_TURN_9e4",
            "request_id": "CANARY_REQUEST_9e4",
            "response_id": "CANARY_RESPONSE_9e4",
            "tool_use_id": "CANARY_TOOL_USE_9e4",
            "agent_type": "CANARY_AGENT_9e4",
            "workspace_cwd": "/Users/CANARY_WORKSPACE_9e4/x",
            "reason": "CANARY_REASON_9e4",
        ]
        func assertClean(_ step: String) throws {
            let text = try recordString(harness)
            for canary in canaries {
                #expect(!text.contains(canary), "leaked \(canary) at \(step)")
            }
            let record = try currentRecord(harness)
            for forbidden in ["prompt", "tool_input", "tool_response", "last_assistant_message",
                              "transcript_path", "agent_transcript_path", "error",
                              "permission_suggestions", "delta", "cwd", "session_id", "thread_id",
                              "turn_id", "request_id", "response_id", "tool_use_id", "agent_id",
                              "agent_type", "reason", "trigger", "workspace_cwd"] {
                #expect(record[forbidden] == nil, "stored forbidden key \(forbidden) at \(step)")
            }
            expectNoForbiddenMetrics(record)
        }

        var start = noise
        start["source"] = "startup"
        start["model"] = "gpt-5"
        start["thread_id"] = "CANARY_THREAD_9e4"
        expectSilentSuccess(try harness.send(payload("SessionStart", session: session, start)))
        try assertClean("SessionStart")

        let steps: [(String, [String: Any])] = [
            ("UserPromptSubmit", noise),
            ("PreModelRequest", noise.merging(["kind": "sampling", "attempt_number": 1]) { _, new in new }),
            ("PostModelRequest", noise.merging([
                "kind": "sampling", "status": "completed",
                "token_usage": ["output_tokens": 5, "input_tokens": 100],
            ]) { _, new in new }),
            ("PreToolUse", noise.merging(["tool_name": "Bash"]) { _, new in new }),
            ("PermissionRequest", noise.merging(["tool_name": "mcp__CANARY_TOOL_NAME_9e4"]) { _, new in new }),
            ("PostToolUse", noise.merging(["tool_name": "Bash"]) { _, new in new }),
            ("PreCompact", noise.merging(["trigger": "manual"]) { _, new in new }),
            ("PostCompact", noise.merging(["trigger": "manual"]) { _, new in new }),
            ("PostModelRequest", noise.merging([
                "kind": "sampling", "status": "failed", "token_usage": NSNull(),
            ]) { _, new in new }),
            ("PreModelRequest", noise.merging(["kind": "sampling"]) { _, new in new }),
            ("PostModelRequest", noise.merging([
                "kind": "sampling", "status": "completed",
                "token_usage": ["output_tokens": 3],
            ]) { _, new in new }),
            ("Stop", noise.merging(["stop_hook_active": false]) { _, new in new }),
            ("UserPromptSubmit", noise),
            ("PreModelRequest", noise.merging(["kind": "sampling"]) { _, new in new }),
            ("Interrupt", noise),
        ]
        for (event, fields) in steps {
            let result = try harness.send(payload(event, session: session, fields))
            if event == "Interrupt" || event == "Stop" {
                expectJSONRequiredSuccess(result)
            } else {
                expectSilentSuccess(result)
            }
            try assertClean(event)
        }
        // Subagent noise (including agent_id canary) must not leak either.
        var subNoise = noise
        subNoise["agent_id"] = "CANARY_AGENT_9e4"
        subNoise["hook_event_name"] = "SubagentStop"
        subNoise["session_id"] = session
        expectJSONRequiredSuccess(try harness.send(subNoise))
        try assertClean("SubagentStop")
        expectSilentSuccess(try harness.send(payload("SessionEnd", session: session, noise)))
        #expect(recordFiles(harness).isEmpty)
    }

    @Test func testMalformedOversizeIdentityAndStdoutDiscipline() throws {
        let harness = try Harness(label: "codex-failures")
        defer { harness.shutdown() }
        let fresh = harness.root.appendingPathComponent("fresh-v2").path
        let malformed: [Data] = [
            Data(), Data("not json".utf8), Data("[]".utf8), Data("\"string\"".utf8),
            Data("42".utf8), Data("null".utf8), Data("{".utf8),
            try JSONSerialization.data(withJSONObject: ["hook_event_name": "SessionStart"]),
            try JSONSerialization.data(withJSONObject: ["hook_event_name": "SessionStart", "session_id": ""]),
            try JSONSerialization.data(withJSONObject: ["hook_event_name": "SessionStart", "session_id": 42]),
            try JSONSerialization.data(withJSONObject: ["session_id": "sid"]),
            try JSONSerialization.data(withJSONObject: ["hook_event_name": "Notification", "session_id": "sid"]),
            try JSONSerialization.data(withJSONObject: ["hook_event_name": "SubagentStart", "session_id": "sid"]),
        ]
        for data in malformed {
            let result = try harness.run(data, statusDir: fresh)
            expectSilentSuccess(result)
            #expect(!manager.fileExists(atPath: fresh), "failed payload created directory")
        }
        // Stop/Interrupt (and SubagentStop) always emit `{}` even when the payload is
        // otherwise invalid; PermissionRequest and diagnostic events stay silent.
        for event in ["Stop", "Interrupt", "SubagentStop"] {
            for fields in [[String: Any](), ["session_id": 42]] {
                let object = payload(event, session: nil, fields)
                let result = try harness.send(object, statusDir: fresh)
                expectJSONRequiredSuccess(result)
                #expect(!manager.fileExists(atPath: fresh))
            }
        }
        let permissionMalformed = try harness.send(payload("PermissionRequest"), statusDir: fresh)
        expectSilentSuccess(permissionMalformed)
        #expect(!manager.fileExists(atPath: fresh))

        // Existing record stays intact across malformed payloads.
        expectSilentSuccess(try sendEvent(harness, "SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        let prior = try currentData(harness)
        for data in malformed {
            expectSilentSuccess(try harness.run(data))
            #expect(try currentData(harness) == prior)
        }
        for event in ["Stop", "Interrupt"] {
            var object = payload(event, session: nil, [:])
            object["session_id"] = 42
            let result = try harness.send(object)
            expectJSONRequiredSuccess(result)
            #expect(try currentData(harness) == prior)
        }

        // Oversized stdin (> 8 MiB) is ignored safely and silently, creating nothing.
        let hugeStatus = harness.root.appendingPathComponent("huge-v2").path
        var huge = Data("{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"oversize\",\"prompt\":\"".utf8)
        huge.append(Data(repeating: 0x78, count: 8 * 1024 * 1024 + 16))
        huge.append(Data("\"}".utf8))
        expectSilentSuccess(try harness.run(huge, statusDir: hugeStatus))
        #expect(!manager.fileExists(atPath: hugeStatus))

        // A process with no `codex` ancestor fails closed. Setting CLAUDE_PID/CODEX_PID to
        // the test process must not act as a claimed identity (Codex has no PID env).
        let noAncestorStatus = harness.root.appendingPathComponent("noancestor-v2").path
        let valid = try JSONSerialization.data(withJSONObject: payload("SessionStart", session: sessionID, [
            "source": "startup",
        ]))
        let noAncestor = try CodexTestSupport.runProcess(
            executable: harness.helper, arguments: ["codex-hook"], stdin: valid,
            environment: [
                "DSHBAR_STATUS_DIR": noAncestorStatus,
                "CLAUDE_PID": String(getpid()),
                "CODEX_PID": String(getpid()),
            ])
        expectSilentSuccess(noAncestor)
        #expect(!manager.fileExists(atPath: noAncestorStatus))
        let stopNoAncestor = try CodexTestSupport.runProcess(
            executable: harness.helper, arguments: ["codex-hook"],
            stdin: try JSONSerialization.data(withJSONObject: payload("Stop", session: sessionID, [
                "stop_hook_active": false,
            ])),
            environment: ["DSHBAR_STATUS_DIR": noAncestorStatus])
        expectJSONRequiredSuccess(stopNoAncestor)
        #expect(!manager.fileExists(atPath: noAncestorStatus))

        // Shell layers within the six-ancestor walk still resolve the codex host.
        expectSilentSuccess(try sendEvent(harness, "SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", layers: 1))
        #expect(number(try currentRecord(harness), "turn") == 1)
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", ["kind": "sampling"], layers: 4))
        #expect(text(try currentRecord(harness), "state") == "waiting")
        // Six intervening shells put the codex ancestor at depth 7, outside the walk.
        let beforeTooDeep = try currentData(harness)
        let tooDeep = try sendEvent(harness, "UserPromptSubmit", layers: 6)
        expectSilentSuccess(tooDeep)
        #expect(try currentData(harness) == beforeTooDeep)
        // exec through one shell removes that shell layer (helper parent is the codex shell).
        let execStatus = harness.root.appendingPathComponent("exec-v2").path
        let inner = "exec \(CodexTestSupport.shellQuote(harness.helper.path)) codex-hook"
        let execScript = "/bin/sh -c \(CodexTestSupport.shellQuote(inner))"
        let stdinRequest = try harness.runShellSnippet(execScript, stdin: valid, statusDir: execStatus)
        expectSilentSuccess(stdinRequest)
        let execFiles = ((try? manager.contentsOfDirectory(atPath: execStatus)) ?? []).filter { $0.hasSuffix(".json") }
        #expect(execFiles.count == 1)

        // Unsafe status directory (wrong mode) is refused silently and untouched.
        let unsafe = harness.root.appendingPathComponent("unsafe-v2").path
        try manager.createDirectory(atPath: unsafe, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o755])
        expectSilentSuccess(try harness.run(valid, statusDir: unsafe))
        #expect(CodexTestSupport.fileMode(unsafe) == 0o755)
        #expect(((try? manager.contentsOfDirectory(atPath: unsafe)) ?? []).isEmpty)

        // A corrupt prior record is left byte-for-byte intact.
        let corrupt = try Harness(label: "codex-corrupt")
        defer { corrupt.shutdown() }
        try manager.createDirectory(atPath: corrupt.statusDir, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        let identity = try #require(ProcessIdentity.live(pid: corrupt.hostPID))
        let name = try #require(RecordName(identity: identity, key: key))
        let corruptBytes = Data("{not json".utf8)
        let corruptPath = corrupt.statusDir + "/" + name.fileName
        manager.createFile(atPath: corruptPath, contents: corruptBytes,
                           attributes: [.posixPermissions: 0o600])
        expectSilentSuccess(try sendEvent(corrupt, "SessionStart", ["source": "startup"]))
        #expect(try Data(contentsOf: URL(fileURLWithPath: corruptPath)) == corruptBytes)
    }

    // MARK: - Timing, concurrency

    @Test func testPriorTimingDerivationAndRawClockSettlement() throws {
        let harness = try Harness(label: "codex-timing")
        defer { harness.shutdown() }
        let identity = try #require(ProcessIdentity.live(pid: harness.hostPID))
        let name = try #require(RecordName(identity: identity, key: key))
        let now = CodexTestSupport.rawMonotonicMilliseconds()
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
            "source": "codex",
            "project": "Alpha",
            "model": "gpt-5",
            "tool_label": "Edit",
            "phase_elapsed_ms": 100,
            "turn_elapsed_ms": 500,
            "turn": 3,
        ]
        let priorBytes = Array(try JSONSerialization.data(withJSONObject: prior))
        try StatusStore(path: harness.statusDir).publish(priorBytes, as: name.fileName)

        let before = CodexTestSupport.rawMonotonicMilliseconds()
        let result = try sendEvent(harness, "PreToolUse", ["tool_name": "Bash", "tool_use_id": "x"])
        #expect(result.status == 0)
        let after = CodexTestSupport.rawMonotonicMilliseconds()
        var record = try currentRecord(harness)
        #expect(text(record, "state") == "tool")
        #expect(text(record, "tool_label") == "Bash")
        #expect(number(record, "revision") == 5)
        #expect(number(record, "turn") == 3)
        #expect(text(record, "project") == "Alpha")
        #expect(text(record, "model") == "gpt-5")
        let observed = try #require(number(record, "observed_uptime_ms"))
        #expect(observed >= before && observed <= after)
        let phase = try #require(number(record, "phase_elapsed_ms"))
        let elapsed = try #require(number(record, "turn_elapsed_ms"))
        #expect(phase >= 0 && phase <= 5_000)
        #expect(elapsed >= 1_500 && elapsed <= 1_500 + 5_000)

        // Stop freezes turn elapsed and stamps turn_ended_uptime_ms on CLOCK_MONOTONIC_RAW.
        let stopBefore = CodexTestSupport.rawMonotonicMilliseconds()
        let stopResult = try sendEvent(harness, "Stop", ["stop_hook_active": false])
        expectJSONRequiredSuccess(stopResult)
        let stopAfter = CodexTestSupport.rawMonotonicMilliseconds()
        record = try currentRecord(harness)
        let ended = try #require(number(record, "turn_ended_uptime_ms"))
        #expect(ended >= stopBefore && ended <= stopAfter)
        #expect(text(record, "turn_outcome") == "completed")
        #expect((number(record, "turn_elapsed_ms") ?? 0) >= elapsed)
        #expect(try #require(snapshot(harness)).completion?.kind == .done)

        // UserPromptSubmit resets turn timers and starts a new turn.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        record = try currentRecord(harness)
        #expect(number(record, "turn") == 4)
        #expect(number(record, "turn_elapsed_ms") == 0)
        #expect(number(record, "phase_elapsed_ms") == 0)
        #expect(number(record, "revision") == 7)
    }

    @Test func testConcurrentHooksSerializeRevisionWithoutLostUpdates() throws {
        let harness = try Harness(label: "codex-concurrent")
        defer { harness.shutdown() }
        expectSilentSuccess(try sendEvent(harness, "SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit"))
        let tools = ["Bash", "apply_patch", "mcp__server__tool", "spawn_agent", "FutureTool", "Bash"]
        let inputs = try tools.enumerated().map { index, tool in
            try JSONSerialization.data(withJSONObject: payload("PreToolUse", session: sessionID, [
                "tool_name": tool, "tool_use_id": "concurrent-\(index)",
            ]))
        }
        let results = try harness.runConcurrently(inputs)
        for result in results {
            #expect(result.status == 0)
            #expect(result.stdout.isEmpty)
            #expect(result.stderr.isEmpty)
        }
        let record = try currentRecord(harness)
        #expect(text(record, "state") == "tool")
        #expect(number(record, "revision") == 2 + UInt64(tools.count))
        #expect(number(record, "turn") == 1)
        #expect(["Bash", "Edit", "MCP", "Agent", "Tool"].contains(text(record, "tool_label") ?? ""))
        let leftovers = try manager.contentsOfDirectory(atPath: harness.statusDir)
            .filter { $0.hasSuffix(".tmp") }
        #expect(leftovers.isEmpty)
    }

    // MARK: - Duplicate hook delivery dedupe and approval ownership

    @Test func testDuplicatePromptAndModelDedupeWithRetrySequence() throws {
        let harness = try Harness(label: "codex-dedupe-model")
        defer { harness.shutdown() }
        expectSilentSuccess(try sendEvent(harness, "SessionStart", ["source": "startup"]))

        // Duplicate root UserPromptSubmit with the same turn_id increments once.
        let prompt1: [String: Any] = ["prompt": "CANARY_PROMPT_ONE", "turn_id": "CANARY_TURN_ONE"]
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", prompt1))
        let afterPrompt1 = try currentData(harness)
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", prompt1))
        #expect(try currentData(harness) == afterPrompt1)
        #expect(number(try currentRecord(harness), "turn") == 1)

        // A delayed duplicate of an earlier turn id is still suppressed after a new turn.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", [
            "prompt": "CANARY_PROMPT_TWO", "turn_id": "CANARY_TURN_TWO",
        ]))
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", prompt1))
        #expect(number(try currentRecord(harness), "turn") == 2)
        #expect(text(try currentRecord(harness), "state") == "working")

        // Duplicate PreModelRequest and completed PostModelRequest count once.
        let pre1: [String: Any] = [
            "kind": "sampling", "request_id": "CANARY_REQ_ONE", "attempt_number": 1,
            "turn_id": "CANARY_TURN_TWO",
        ]
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", pre1))
        let afterPre1 = try currentData(harness)
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", pre1))
        #expect(try currentData(harness) == afterPre1)
        let post1: [String: Any] = [
            "kind": "sampling", "status": "completed", "request_id": "CANARY_REQ_ONE",
            "attempt_number": 1, "response_id": "CANARY_RESPONSE_ONE",
            "token_usage": ["output_tokens": 5], "turn_id": "CANARY_TURN_TWO",
        ]
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", post1))
        let afterPost1 = try currentData(harness)
        #expect(number(try currentRecord(harness), "output_tokens") == 5)
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", post1))
        #expect(try currentData(harness) == afterPost1)
        #expect(number(try currentRecord(harness), "output_tokens") == 5)
        // A late duplicate PreModelRequest must not re-enter waiting after completion.
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", pre1))
        #expect(try currentData(harness) == afterPost1)

        // Forced retry: attempt 1 failed then attempt 2 completed with the same request_id.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", ["turn_id": "CANARY_TURN_THREE"]))
        let requestRetry = "CANARY_REQ_RETRY"
        let turnRetry = "CANARY_TURN_THREE"
        let preRetry1: [String: Any] = [
            "kind": "sampling", "request_id": requestRetry, "attempt_number": 1,
            "turn_id": turnRetry,
        ]
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", preRetry1))
        let failedRetry1: [String: Any] = [
            "kind": "sampling", "status": "failed", "request_id": requestRetry,
            "attempt_number": 1, "response_id": NSNull(), "token_usage": NSNull(),
            "error": "CANARY_ERROR_DEDUPE", "turn_id": turnRetry,
        ]
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", failedRetry1))
        let afterFailed1 = try currentData(harness)
        #expect(text(try currentRecord(harness), "state") == "ready")
        #expect(text(try currentRecord(harness), "turn_outcome") == "error")
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", failedRetry1))
        #expect(try currentData(harness) == afterFailed1)

        let preRetry2 = preRetry1.merging(["attempt_number": 2]) { _, new in new }
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", preRetry2))
        let afterPre2 = try currentData(harness)
        #expect(text(try currentRecord(harness), "state") == "waiting")
        #expect(try currentRecord(harness)["turn_outcome"] == nil)
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", preRetry2))
        #expect(try currentData(harness) == afterPre2)
        // A late duplicate of failed attempt 1 must not re-apply after attempt 2.
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", failedRetry1))
        #expect(try currentData(harness) == afterPre2)

        let completedRetry2: [String: Any] = [
            "kind": "sampling", "status": "completed", "request_id": requestRetry,
            "attempt_number": 2, "response_id": "CANARY_RESPONSE_RETRY",
            "token_usage": ["output_tokens": 7], "turn_id": turnRetry,
        ]
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", completedRetry2))
        let afterCompleted2 = try currentData(harness)
        #expect(number(try currentRecord(harness), "output_tokens") == 7)
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", completedRetry2))
        #expect(try currentData(harness) == afterCompleted2)
        #expect(number(try currentRecord(harness), "output_tokens") == 7)

        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        let completed = try currentData(harness)
        #expect(number(try currentRecord(harness), "output_tokens") == 7)
        #expect(text(try currentRecord(harness), "turn_outcome") == "completed")
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        #expect(try currentData(harness) == completed)

        // Cancelled model attempts are ignored, duplicates are no-ops, duplicate Interrupt no-op.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", ["turn_id": "CANARY_TURN_FOUR"]))
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", [
            "kind": "sampling", "request_id": "CANARY_REQ_CANCEL", "attempt_number": 1,
        ]))
        let beforeCancelled = try currentData(harness)
        let cancelled: [String: Any] = [
            "kind": "sampling", "status": "cancelled", "request_id": "CANARY_REQ_CANCEL",
            "attempt_number": 1, "token_usage": NSNull(),
        ]
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", cancelled))
        expectSilentSuccess(try sendEvent(harness, "PostModelRequest", cancelled))
        #expect(try currentData(harness) == beforeCancelled)
        expectJSONRequiredSuccess(try sendEvent(harness, "Interrupt"))
        let interrupted = try currentData(harness)
        expectJSONRequiredSuccess(try sendEvent(harness, "Interrupt"))
        #expect(try currentData(harness) == interrupted)

        // Concurrent duplicate deliveries serialize through the record lock and apply once.
        let promptFive = try JSONSerialization.data(withJSONObject: payload("UserPromptSubmit", session: sessionID, [
            "prompt": "CANARY_PROMPT_FIVE", "turn_id": "CANARY_TURN_FIVE",
        ]))
        for result in try harness.runConcurrently([promptFive, promptFive, promptFive]) {
            expectSilentSuccess(result)
        }
        #expect(number(try currentRecord(harness), "turn") == 5)
        expectSilentSuccess(try sendEvent(harness, "PreModelRequest", [
            "kind": "sampling", "request_id": "CANARY_REQ_RACE", "attempt_number": 1,
        ]))
        let postFive = try JSONSerialization.data(withJSONObject: payload("PostModelRequest", session: sessionID, [
            "kind": "sampling", "status": "completed", "request_id": "CANARY_REQ_RACE",
            "attempt_number": 1, "response_id": "CANARY_RESPONSE_RACE",
            "token_usage": ["output_tokens": 9], "turn_id": "CANARY_TURN_FIVE",
        ]))
        for result in try harness.runConcurrently([postFive, postFive, postFive]) {
            expectSilentSuccess(result)
        }
        #expect(number(try currentRecord(harness), "output_tokens") == 9)
    }

    @Test func testDuplicateToolPermissionAndSubagentApprovalOwnership() throws {
        let harness = try Harness(label: "codex-dedupe-approval")
        defer { harness.shutdown() }
        expectSilentSuccess(try sendEvent(harness, "SessionStart", ["source": "startup"]))
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", ["turn_id": "CANARY_ROOT_TURN_1"]))

        // Duplicate PreToolUse with the same tool_use_id is a no-op.
        let tool1: [String: Any] = ["tool_name": "Bash", "tool_use_id": "CANARY_TOOL_DUPE_1"]
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", tool1))
        #expect(text(try currentRecord(harness), "state") == "tool")
        #expect(text(try currentRecord(harness), "tool_label") == "Bash")
        let afterPre = try currentData(harness)
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", tool1))
        #expect(try currentData(harness) == afterPre)

        // Duplicate root PermissionRequest is idempotent and stores only the internal flag.
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", ["tool_name": "Bash"]))
        #expect(text(try currentRecord(harness), "state") == "approval")
        #expect(try currentRecord(harness)["_approval_bubbled"] == nil)
        let rootApproval = try currentData(harness)
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", ["tool_name": "Bash"]))
        #expect(try currentData(harness) == rootApproval)

        // A subagent PostToolUse must NOT clear a root approval.
        let subAgent1: [String: Any] = [
            "agent_id": "CANARY_SUB_AGENT_ONE", "agent_type": "default",
            "tool_name": "Bash", "tool_use_id": "CANARY_SUB_TOOL_ONE",
        ]
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", subAgent1))
        #expect(try currentData(harness) == rootApproval)
        #expect(text(try currentRecord(harness), "state") == "approval")

        // A root PostToolUse clears it; duplicates are idempotent.
        let rootPost1: [String: Any] = ["tool_name": "Bash", "tool_use_id": "CANARY_TOOL_DUPE_1"]
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", rootPost1))
        #expect(text(try currentRecord(harness), "state") == "working")
        let afterPost = try currentData(harness)
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", rootPost1))
        #expect(try currentData(harness) == afterPost)
        // A late duplicate PermissionRequest after the allow is ignored via the hashed tool ref.
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", ["tool_name": "Bash"]))
        #expect(try currentData(harness) == afterPost)

        // A duplicate PostToolUse after Stop must not clear the completed turn.
        expectJSONRequiredSuccess(try sendEvent(harness, "Stop", ["stop_hook_active": false]))
        let done = try currentData(harness)
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", rootPost1))
        #expect(try currentData(harness) == done)
        #expect(text(try currentRecord(harness), "turn_outcome") == "completed")

        // Subagent PermissionRequest bubbles approval, and only a subagent PostToolUse clears it.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", ["turn_id": "CANARY_ROOT_TURN_2"]))
        var subPermission: [String: Any] = [
            "agent_id": "CANARY_SUB_AGENT_TWO", "agent_type": "default",
            "tool_name": "mcp__canary_server__secret_tool",
        ]
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", subPermission))
        var record = try currentRecord(harness)
        #expect(text(record, "state") == "approval")
        #expect((record["_approval_bubbled"] as? NSNumber)?.boolValue == true)
        let bubbled = try currentData(harness)
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", subPermission))
        #expect(try currentData(harness) == bubbled)

        var subPost: [String: Any] = [
            "agent_id": "CANARY_SUB_AGENT_TWO", "agent_type": "default",
            "tool_name": "mcp__canary_server__secret_tool",
        ]
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", subPost))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "working")
        #expect(record["_approval_bubbled"] == nil)
        let afterSubClear = try currentData(harness)
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", subPost))
        #expect(try currentData(harness) == afterSubClear)

        // A root PermissionRequest takes ownership from a bubbled approval; a subagent
        // PostToolUse then cannot clear it, while the root PostToolUse does.
        expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", ["turn_id": "CANARY_ROOT_TURN_3"]))
        expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
            "tool_name": "Edit", "tool_use_id": "CANARY_ROOT_EDIT",
        ]))
        subPermission = [
            "agent_id": "CANARY_SUB_AGENT_THREE", "agent_type": "default",
            "tool_name": "Bash",
        ]
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", subPermission))
        #expect((try currentRecord(harness)["_approval_bubbled"] as? NSNumber)?.boolValue == true)
        expectSilentSuccess(try sendEvent(harness, "PermissionRequest", ["tool_name": "Bash"]))
        record = try currentRecord(harness)
        #expect(text(record, "state") == "approval")
        #expect(record["_approval_bubbled"] == nil)
        let rootOwned = try currentData(harness)
        subPost = [
            "agent_id": "CANARY_SUB_AGENT_THREE", "agent_type": "default",
            "tool_name": "Bash",
        ]
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", subPost))
        #expect(try currentData(harness) == rootOwned)
        #expect(text(try currentRecord(harness), "state") == "approval")
        expectSilentSuccess(try sendEvent(harness, "PostToolUse", [
            "tool_name": "Edit", "tool_use_id": "CANARY_ROOT_EDIT",
        ]))
        #expect(text(try currentRecord(harness), "state") == "working")
    }

    @Test func testDedupeStateBoundedAndStoresOnlyHashedRefs() throws {
        let harness = try Harness(label: "codex-dedupe-bounds")
        defer { harness.shutdown() }
        expectSilentSuccess(try sendEvent(harness, "SessionStart", ["source": "startup"]))
        var canaries = [sessionID]
        for index in 0..<10 {
            let turn = "CANARY_TURN_BOUND_\(index)"
            let prompt = "CANARY_PROMPT_BOUND_\(index)"
            canaries += [turn, prompt]
            expectSilentSuccess(try sendEvent(harness, "UserPromptSubmit", [
                "prompt": prompt, "turn_id": turn,
            ]))
        }
        for index in 0..<14 {
            let request = "CANARY_REQUEST_BOUND_\(index)"
            canaries.append(request)
            expectSilentSuccess(try sendEvent(harness, "PreModelRequest", [
                "kind": "sampling", "request_id": request, "attempt_number": 1,
            ]))
        }
        for index in 0..<14 {
            let tool = "CANARY_TOOL_BOUND_\(index)"
            canaries.append(tool)
            expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
                "tool_name": "Bash", "tool_use_id": tool,
            ]))
            expectSilentSuccess(try sendEvent(harness, "PostToolUse", [
                "tool_name": "Bash", "tool_use_id": tool,
            ]))
        }
        for index in 0..<9 {
            let tool = "CANARY_PERM_TOOL_BOUND_\(index)"
            canaries.append(tool)
            expectSilentSuccess(try sendEvent(harness, "PreToolUse", [
                "tool_name": "Bash", "tool_use_id": tool,
            ]))
            expectSilentSuccess(try sendEvent(harness, "PermissionRequest", ["tool_name": "Bash"]))
            expectSilentSuccess(try sendEvent(harness, "PostToolUse", [
                "tool_name": "Bash", "tool_use_id": tool,
            ]))
        }

        let data = try currentData(harness)
        #expect(data.count <= 4_096)
        let record = try currentRecord(harness)
        let text = try recordString(harness)
        for canary in canaries {
            #expect(!text.contains(canary), "leaked raw value \(canary)")
        }
        for key in ["_prompt_refs", "_model_refs", "_tool_refs", "_post_tool_refs", "_permission_refs"] {
            guard let refs = record[key] as? [Any] else { throw Failure("missing array key \(key)") }
            #expect(!refs.isEmpty)
            for ref in refs {
                #expect(isOpaqueRef(ref), "non-opaque ref in \(key): \(String(describing: ref))")
            }
        }
        #expect((record["_prompt_refs"] as? [Any])?.count == 8)
        #expect((record["_model_refs"] as? [Any])?.count == 12)
        #expect((record["_tool_refs"] as? [Any])?.count == 12)
        #expect((record["_post_tool_refs"] as? [Any])?.count == 12)
        #expect((record["_permission_refs"] as? [Any])?.count == 8)
        for key in ["_tool_ref", "_token_sum", "_token_seen", "_token_poisoned", "_approval_bubbled"] {
            #expect(record[key] == nil || record[key] is NSNumber, "unexpected type for \(key)")
        }
        #expect(record["_tool_ref"] == nil)
    }

}
