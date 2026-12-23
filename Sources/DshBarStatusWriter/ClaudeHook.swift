import CryptoKit
import Darwin
import Foundation
import DshBarCore

// Claude Code hook producer.
//
// Invoked as `dshbar-status-writer claude-hook` by exec-form command hooks in
// Claude Code's settings.json. This mode is contractual: it always exits 0 and
// writes nothing to stdout or stderr, on success and on every failure (exit 2
// would block Claude). It spawns no children, logs nothing, and reads only the
// two environment variables below plus the allowlisted hook payload fields.

private let claudeStdinCap = 8 * 1024 * 1024
private let claudeScalarByteLimit = 120
private let claudeSource = "claude-code"

private let claudeHookEvents: Set<String> = [
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
    "PostToolUse", "PostToolUseFailure", "MessageDisplay", "Stop", "StopFailure",
    "Interrupt", "PreCompact", "PostCompact", "SessionEnd",
]

private struct ClaudeHookFailure: Error {}
private struct ClaudeNoChange: Error {}

private func claudeClaimedPID() -> Int32? {
    guard let raw = getenv("CLAUDE_PID") else { return nil }
    let text = String(cString: raw)
    guard !text.isEmpty, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
          let pid = Int32(text), pid > 1 else { return nil }
    return pid
}

func claudeStore() -> StatusStore {
    // Read DSHBAR_STATUS_DIR only after identity, payload and key validation.
    getenv("DSHBAR_STATUS_DIR").map { StatusStore(path: String(cString: $0)) } ?? StatusStore()
}

private func readClaudeStdin() -> [UInt8]? {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(16 * 1024)
    var chunk = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
        let count = chunk.withUnsafeMutableBytes { buffer in
            Darwin.read(0, buffer.baseAddress, buffer.count)
        }
        if count == 0 { return bytes }
        if count < 0 {
            if errno == EINTR { continue }
            return nil
        }
        if bytes.count + count > claudeStdinCap { return nil }
        bytes.append(contentsOf: chunk[0..<count])
    }
}

func claudeRecordKey(_ sessionID: String) -> String {
    var hasher = SHA256()
    hasher.update(data: Data("claude:".utf8))
    hasher.update(data: Data(sessionID.utf8))
    let digest = hasher.finalize()
    let hex: [UInt8] = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    out.reserveCapacity(16)
    for byte in digest.prefix(8) {
        out.append(hex[Int(byte >> 4)])
        out.append(hex[Int(byte & 0x0f)])
    }
    return String(decoding: out, as: UTF8.self)
}

private func claudeDroppedScalar(_ scalar: Unicode.Scalar) -> Bool {
    if CharacterSet.controlCharacters.contains(scalar) { return true }
    switch scalar.value {
    case 0x061C, 0x200E, 0x200F, 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069:
        return true
    default:
        return false
    }
}

private func claudeSanitize(_ raw: String, limit: Int = claudeScalarByteLimit) -> String? {
    var scalars = String.UnicodeScalarView()
    for scalar in raw.unicodeScalars where !claudeDroppedScalar(scalar) {
        scalars.append(scalar)
    }
    var clean = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return nil }
    if clean.utf8.count > limit {
        var truncated = String.UnicodeScalarView()
        var used = 0
        for scalar in clean.unicodeScalars {
            let value = scalar.value
            let length = value <= 0x7F ? 1 : (value <= 0x7FF ? 2 : (value <= 0xFFFF ? 3 : 4))
            if used + length > limit { break }
            truncated.append(scalar)
            used += length
        }
        clean = String(truncated)
    }
    return clean.isEmpty ? nil : clean
}

private func claudeExtractEffort(_ payload: [String: Any]) -> String? {
    guard let effort = payload["effort"] as? [String: Any],
          let level = effort["level"] as? String else { return nil }
    return claudeSanitize(level)
}

private func claudeExtractModel(_ payload: [String: Any]) -> String? {
    guard let model = payload["model"] as? String else { return nil }
    return claudeSanitize(model)
}

private func claudeExtractProject(_ payload: [String: Any]) -> String? {
    guard let cwd = payload["cwd"] as? String, !cwd.isEmpty else { return nil }
    guard let basename = cwd.split(separator: "/", omittingEmptySubsequences: true).last else { return nil }
    return claudeSanitize(String(basename))
}

private func claudeHasAgentID(_ payload: [String: Any]) -> Bool {
    guard let value = payload["agent_id"] else { return false }
    if value is NSNull { return false }
    if let text = value as? String { return !text.isEmpty }
    return true
}

private func claudeNonEmptyArray(_ value: Any?) -> Bool {
    if let array = value as? [Any] { return !array.isEmpty }
    return false
}

private func claudeMappedToolLabel(_ toolName: String?) -> String {
    switch toolName {
    case "Bash", "PowerShell": return "Bash"
    case "Read": return "Read"
    case "Edit", "Write", "NotebookEdit": return "Edit"
    case "Grep", "Glob": return "Search"
    default: return "Tool"
    }
}

private func claudeUInt64(_ value: Any?) -> UInt64? {
    guard let number = value as? NSNumber else { return nil }
    let type = String(cString: number.objCType)
    if type == "c" || type == "B" { return nil }
    let double = number.doubleValue
    guard double.isFinite, double >= 0, double.rounded() == double else { return nil }
    return number.uint64Value
}

private func claudeString(_ object: [String: Any], _ key: String) -> String? {
    object[key] as? String
}

private func claudeDouble(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber else { return nil }
    let type = String(cString: number.objCType)
    if type == "c" || type == "B" { return nil }
    let double = number.doubleValue
    return double.isFinite && double >= 0 ? double : nil
}

private struct ClaudePrior {
    let state: String?
    let turn: UInt64?
    let turnOutcome: String?
    let turnEndedUptimeMs: UInt64?
    let observedUptimeMs: UInt64?
    let project: String?
    let model: String?
    let reasoningEffort: String?
    let toolLabel: String?
    let phaseElapsedMs: UInt64?
    let turnElapsedMs: UInt64?
    let contextPercent: Double?
}

private func claudeParsePrior(_ bytes: [UInt8]?) throws -> ClaudePrior? {
    guard let bytes else { return nil }
    guard let object = try? JSONSerialization.jsonObject(with: Data(bytes), options: []),
          let dict = object as? [String: Any] else { throw ClaudeHookFailure() }
    return ClaudePrior(
        state: claudeString(dict, "state"),
        turn: claudeUInt64(dict["turn"]),
        turnOutcome: claudeString(dict, "turn_outcome"),
        turnEndedUptimeMs: claudeUInt64(dict["turn_ended_uptime_ms"]),
        observedUptimeMs: claudeUInt64(dict["observed_uptime_ms"]),
        project: claudeString(dict, "project"),
        model: claudeString(dict, "model"),
        reasoningEffort: claudeString(dict, "reasoning_effort"),
        toolLabel: claudeString(dict, "tool_label"),
        phaseElapsedMs: claudeUInt64(dict["phase_elapsed_ms"]),
        turnElapsedMs: claudeUInt64(dict["turn_elapsed_ms"]),
        contextPercent: claudeDouble(dict["context_percent"]))
}

private struct ClaudeBody {
    let state: String
    let turn: UInt64?
    let turnOutcome: String?
    let turnEndedUptimeMs: UInt64?
    let toolLabel: String?
    let model: String?
    let project: String?
    let reasoningEffort: String?
    let phaseElapsedMs: UInt64?
    let turnElapsedMs: UInt64?

    func dictionary() -> [String: Any] {
        var object: [String: Any] = [
            "version": 2,
            "source": claudeSource,
            "state": state,
        ]
        if let turn { object["turn"] = NSNumber(value: turn) }
        if let turnOutcome { object["turn_outcome"] = turnOutcome }
        if let turnEndedUptimeMs { object["turn_ended_uptime_ms"] = NSNumber(value: turnEndedUptimeMs) }
        if let toolLabel { object["tool_label"] = toolLabel }
        if let model { object["model"] = model }
        if let project { object["project"] = project }
        if let reasoningEffort { object["reasoning_effort"] = reasoningEffort }
        if let phaseElapsedMs { object["phase_elapsed_ms"] = NSNumber(value: phaseElapsedMs) }
        if let turnElapsedMs { object["turn_elapsed_ms"] = NSNumber(value: turnElapsedMs) }
        return object
    }
}

private func claudeSaturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? .max : sum
}

private let claudeActiveStates: Set<String> = [
    "working", "tool", "generating", "compacting", "approval", "question",
]

private func claudeBody(event: String, payload: [String: Any], prior: ClaudePrior?,
                        now: UInt64) throws -> ClaudeBody? {
    let subagent = claudeHasAgentID(payload)
    if subagent && event != "PermissionRequest" && event != "PostToolUse" && event != "PostToolUseFailure" {
        return nil
    }
    if subagent && (event == "PostToolUse" || event == "PostToolUseFailure") {
        guard prior?.state == "approval" || prior?.state == "question" else { return nil }
    }

    let delta: UInt64
    if let priorObserved = prior?.observedUptimeMs, now >= priorObserved {
        delta = now - priorObserved
    } else {
        delta = 0
    }
    let effortUpdate = claudeExtractEffort(payload)
    let carriedModel = prior?.model
    let carriedProject = prior?.project
    let carriedEffort = effortUpdate ?? prior?.reasoningEffort
    let priorState = prior?.state
    let priorTurn = prior?.turn
    let priorOutcome = prior?.turnOutcome

    func phase(_ state: String) -> UInt64 {
        priorState == state ? claudeSaturatingAdd(prior?.phaseElapsedMs ?? 0, delta) : 0
    }
    func activeTurnElapsed() -> UInt64? {
        guard priorTurn != nil else { return nil }
        if priorOutcome == nil {
            return claudeSaturatingAdd(prior?.turnElapsedMs ?? 0, delta)
        }
        return prior?.turnElapsedMs
    }
    func endingTurnElapsed() -> UInt64? {
        guard priorTurn != nil else { return nil }
        if priorOutcome == nil || claudeActiveStates.contains(priorState ?? "") {
            return claudeSaturatingAdd(prior?.turnElapsedMs ?? 0, delta)
        }
        return prior?.turnElapsedMs
    }

    switch event {
    case "SessionStart":
        let source = claudeString(payload, "source")
        let modelUpdate = claudeExtractModel(payload)
        let projectUpdate = claudeExtractProject(payload)
        if source == "compact" {
            return ClaudeBody(
                state: "compacting", turn: priorTurn, turnOutcome: priorOutcome,
                turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: nil,
                model: modelUpdate ?? carriedModel, project: projectUpdate ?? carriedProject,
                reasoningEffort: effortUpdate ?? prior?.reasoningEffort,
                phaseElapsedMs: phase("compacting"), turnElapsedMs: activeTurnElapsed())
        }
        return ClaudeBody(
            state: "ready", turn: nil, turnOutcome: nil, turnEndedUptimeMs: nil,
            toolLabel: nil, model: modelUpdate, project: projectUpdate,
            reasoningEffort: effortUpdate, phaseElapsedMs: 0, turnElapsedMs: nil)

    case "UserPromptSubmit":
        let (nextTurn, overflow) = (priorTurn ?? 0).addingReportingOverflow(1)
        guard !overflow else { throw ClaudeHookFailure() }
        return ClaudeBody(
            state: "working", turn: nextTurn, turnOutcome: nil, turnEndedUptimeMs: nil,
            toolLabel: nil, model: carriedModel, project: carriedProject,
            reasoningEffort: carriedEffort, phaseElapsedMs: 0, turnElapsedMs: 0)

    case "PreToolUse":
        let toolName = claudeString(payload, "tool_name")
        let state: String
        let label: String?
        switch toolName {
        case "AskUserQuestion":
            state = "question"
            label = nil
        case "ExitPlanMode":
            state = "approval"
            label = nil
        default:
            state = "tool"
            label = claudeMappedToolLabel(toolName)
        }
        return ClaudeBody(
            state: state, turn: priorTurn, turnOutcome: priorOutcome,
            turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: label,
            model: carriedModel, project: carriedProject, reasoningEffort: carriedEffort,
            phaseElapsedMs: phase(state), turnElapsedMs: activeTurnElapsed())

    case "PermissionRequest":
        // Claude Code emits PermissionRequest for AskUserQuestion too; the visible UI is
        // the question picker, so keep the question state instead of overwriting it with
        // approval. ExitPlanMode remains approval.
        let permissionTool = claudeString(payload, "tool_name")
        let state = permissionTool == "AskUserQuestion" ? "question" : "approval"
        return ClaudeBody(
            state: state, turn: priorTurn, turnOutcome: priorOutcome,
            turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: nil,
            model: carriedModel, project: carriedProject, reasoningEffort: carriedEffort,
            phaseElapsedMs: phase(state), turnElapsedMs: activeTurnElapsed())

    case "PostToolUse", "PostToolUseFailure":
        let turnElapsed: UInt64? = priorTurn != nil
            ? claudeSaturatingAdd(prior?.turnElapsedMs ?? 0, delta) : nil
        return ClaudeBody(
            state: "working", turn: priorTurn, turnOutcome: nil, turnEndedUptimeMs: nil,
            toolLabel: nil, model: carriedModel, project: carriedProject,
            reasoningEffort: carriedEffort, phaseElapsedMs: phase("working"),
            turnElapsedMs: turnElapsed)

    case "MessageDisplay":
        // Claude Code 2.1.347 can finish Stop before the final MessageDisplay hook (and can
        // deliver MessageDisplay before any prompt). Never reopen a settled turn or invent
        // activity without an active turn; the next UserPromptSubmit starts a fresh turn.
        guard priorTurn != nil, priorOutcome == nil else { return nil }
        return ClaudeBody(
            state: "generating", turn: priorTurn, turnOutcome: priorOutcome,
            turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: nil,
            model: carriedModel, project: carriedProject, reasoningEffort: carriedEffort,
            phaseElapsedMs: phase("generating"), turnElapsedMs: activeTurnElapsed())

    case "PreCompact":
        return ClaudeBody(
            state: "compacting", turn: priorTurn, turnOutcome: priorOutcome,
            turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: nil,
            model: carriedModel, project: carriedProject, reasoningEffort: carriedEffort,
            phaseElapsedMs: phase("compacting"), turnElapsedMs: activeTurnElapsed())

    case "PostCompact":
        let active = priorTurn != nil && priorOutcome == nil
        let state = active ? "working" : "ready"
        let turnElapsed: UInt64? = priorTurn == nil
            ? nil
            : (active ? claudeSaturatingAdd(prior?.turnElapsedMs ?? 0, delta) : prior?.turnElapsedMs)
        return ClaudeBody(
            state: state, turn: priorTurn, turnOutcome: active ? nil : priorOutcome,
            turnEndedUptimeMs: active ? nil : prior?.turnEndedUptimeMs, toolLabel: nil,
            model: carriedModel, project: carriedProject, reasoningEffort: carriedEffort,
            phaseElapsedMs: phase(state), turnElapsedMs: turnElapsed)

    case "Stop":
        let pending = claudeNonEmptyArray(payload["background_tasks"])
            || claudeNonEmptyArray(payload["session_crons"])
        if pending {
            let turnElapsed: UInt64? = priorTurn != nil
                ? claudeSaturatingAdd(prior?.turnElapsedMs ?? 0, delta) : nil
            return ClaudeBody(
                state: "working", turn: priorTurn, turnOutcome: nil, turnEndedUptimeMs: nil,
                toolLabel: nil, model: carriedModel, project: carriedProject,
                reasoningEffort: carriedEffort, phaseElapsedMs: phase("working"),
                turnElapsedMs: turnElapsed)
        }
        guard let turn = priorTurn else {
            return ClaudeBody(
                state: "ready", turn: nil, turnOutcome: nil, turnEndedUptimeMs: nil,
                toolLabel: nil, model: carriedModel, project: carriedProject,
                reasoningEffort: carriedEffort, phaseElapsedMs: phase("ready"),
                turnElapsedMs: nil)
        }
        return ClaudeBody(
            state: "ready", turn: turn, turnOutcome: "completed", turnEndedUptimeMs: now,
            toolLabel: nil, model: carriedModel, project: carriedProject,
            reasoningEffort: carriedEffort, phaseElapsedMs: phase("ready"),
            turnElapsedMs: endingTurnElapsed())

    case "StopFailure":
        let error = claudeString(payload, "error")
        let outcome = error == "max_output_tokens" ? "max-tokens" : "error"
        return ClaudeBody(
            state: "ready", turn: priorTurn, turnOutcome: outcome, turnEndedUptimeMs: now,
            toolLabel: nil, model: carriedModel, project: carriedProject,
            reasoningEffort: carriedEffort, phaseElapsedMs: phase("ready"),
            turnElapsedMs: endingTurnElapsed())

    case "Interrupt":
        return ClaudeBody(
            state: "ready", turn: priorTurn, turnOutcome: "interrupted", turnEndedUptimeMs: now,
            toolLabel: nil, model: carriedModel, project: carriedProject,
            reasoningEffort: carriedEffort, phaseElapsedMs: phase("ready"),
            turnElapsedMs: endingTurnElapsed())

    default:
        return nil
    }
}

func runClaudeHookMode() -> Never {
    guard let claimed = claudeClaimedPID(),
          let identity = resolveHost(kind: "claude", claimed: claimed) else {
        exit(0)
    }
    guard let input = readClaudeStdin(),
          let parsed = try? JSONSerialization.jsonObject(with: Data(input), options: []),
          let payload = parsed as? [String: Any] else {
        exit(0)
    }
    guard let event = payload["hook_event_name"] as? String,
          claudeHookEvents.contains(event) else {
        exit(0)
    }
    guard let sessionID = payload["session_id"] as? String, !sessionID.isEmpty else {
        exit(0)
    }
    let key = claudeRecordKey(sessionID)
    guard let name = RecordName(identity: identity, key: key) else { exit(0) }
    let store = claudeStore()

    if event == "SessionEnd" {
        do { try store.remove([name.fileName]) } catch {}
        exit(0)
    }

    if claudeHasAgentID(payload) && event != "PermissionRequest"
        && event != "PostToolUse" && event != "PostToolUseFailure" {
        exit(0)
    }

    // Subagent tool completions only clear a root approval/question. Read first
    // so the common no-op does not create the status directory or touch a file.
    if claudeHasAgentID(payload) && (event == "PostToolUse" || event == "PostToolUseFailure") {
        do {
            guard let priorBytes = try store.read(name.fileName),
                  let prior = try claudeParsePrior(priorBytes),
                  prior.state == "approval" || prior.state == "question" else { exit(0) }
        } catch {
            exit(0)
        }
    }

    let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
    do {
        try store.update(name.fileName) { priorBytes in
            let prior = try claudeParsePrior(priorBytes)
            guard let body = try claudeBody(event: event, payload: payload, prior: prior, now: now) else {
                throw ClaudeNoChange()
            }
            var object = body.dictionary()
            // Hook updates never invent context metrics, but a current-session value
            // published by the optional statusline companion survives state updates
            // until a session reset.
            if let contextPercent = prior?.contextPercent {
                let resetsSession = event == "SessionStart" && (payload["source"] as? String) != "compact"
                if !resetsSession { object["context_percent"] = NSNumber(value: contextPercent) }
            }
            return try stampedBody(object, prior: priorBytes, identity: identity,
                                   name: name, observedUptimeMs: now)
        }
    } catch {
        // Malformed input, failed identity/store, overflow or a raced subagent
        // no-op: telemetry fails closed and the host is never blocked.
    }
    // A killed session sends no SessionEnd; drop dead-process records when a new one starts.
    if event == "SessionStart" { _ = try? store.sweep() }
    exit(0)
}
