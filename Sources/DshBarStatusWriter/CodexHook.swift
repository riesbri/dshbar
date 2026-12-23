import CryptoKit
import Darwin
import Foundation
import DshBarCore

// Codex hook producer.
//
// Invoked as `dshbar-status-writer codex-hook` by exec-form command hooks in
// Codex's $CODEX_HOME/hooks.json. Codex injects no host PID environment
// variable: identity is resolved purely from the ancestor walk (nearest live
// ancestor whose executable basename is `codex`). Like the Claude hook mode,
// this mode is contractual: it always exits 0 and writes nothing to stderr on
// success or on every failure (exit 2 would fail the hook). It spawns no
// children, logs nothing, and reads only `DSHBAR_STATUS_DIR` from the
// environment plus the allowlisted hook payload fields. Stop/Interrupt/
// SubagentStop emit `{}` on stdout because Codex expects JSON there; all other
// events stay silent.

private let codexStdinCap = 8 * 1024 * 1024
private let codexScalarByteLimit = 120
private let codexSource = "codex"

private let codexHookEvents: Set<String> = [
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest",
    "PreModelRequest", "PostModelRequest", "PreCompact", "PostCompact", "Stop", "Interrupt",
    "SessionEnd", "SubagentStart", "SubagentStop",
]
private let codexJSONRequiredEvents: Set<String> = ["Stop", "Interrupt", "SubagentStop"]

private struct CodexHookFailure: Error {}
private struct CodexNoChange: Error {}

private func codexStore() -> StatusStore {
    // Read DSHBAR_STATUS_DIR only after identity, payload and key validation.
    getenv("DSHBAR_STATUS_DIR").map { StatusStore(path: String(cString: $0)) } ?? StatusStore()
}

private func readCodexStdin() -> [UInt8]? {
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
        if bytes.count + count > codexStdinCap { return nil }
        bytes.append(contentsOf: chunk[0..<count])
    }
}

private func writeCodexStdout(_ bytes: [UInt8]) {
    var offset = 0
    while offset < bytes.count {
        let count = bytes.withUnsafeBytes { Darwin.write(1, $0.baseAddress!.advanced(by: offset), bytes.count - offset) }
        if count < 0 {
            if errno == EINTR { continue }
            return
        }
        offset += count
    }
}

private func codexHash(_ prefix: String, _ value: String) -> String {
    var hasher = SHA256()
    hasher.update(data: Data(prefix.utf8))
    hasher.update(data: Data(value.utf8))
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

private func codexRecordKey(_ sessionID: String) -> String {
    codexHash("codex:", sessionID)
}

private func codexToolRef(_ toolUseID: String) -> String {
    codexHash("codex-tool:", toolUseID)
}

// Bounded duplicate-delivery dedupe state. These are internal `_`-prefixed v2 record
// keys: the reader tolerates unknown keys, other producers must not rely on them, and
// every value is a hashed opaque ref, an aggregate or a flag (never a raw ID or content).
// Keys: _tool_ref (current tool correlation), _token_sum/_token_seen/_token_poisoned
// (turn output-token accumulator and poison state), _approval_bubbled (subagent-bubbled
// approval ownership), and oldest-first bounded history arrays _prompt_refs, _model_refs,
// _tool_refs, _post_tool_refs and _permission_refs.
private let codexPromptRefLimit = 8
private let codexModelRefLimit = 12
private let codexToolRefLimit = 12
private let codexPermissionRefLimit = 8

private func codexHashParts(_ prefix: String, _ parts: [String]) -> String {
    var hasher = SHA256()
    hasher.update(data: Data(prefix.utf8))
    for part in parts {
        let bytes = Data(part.utf8)
        var length = UInt32(clamping: bytes.count).bigEndian
        withUnsafeBytes(of: &length) { hasher.update(data: Data($0)) }
        hasher.update(data: bytes)
    }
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

private func codexValidRef(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    return bytes.count == 16
        && bytes.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
}

private func codexParseRefs(_ value: Any?, limit: Int) -> [String] {
    guard let raw = value as? [Any] else { return [] }
    var refs: [String] = []
    for item in raw {
        guard let ref = item as? String, codexValidRef(ref), !refs.contains(ref) else { continue }
        refs.append(ref)
    }
    return refs.count > limit ? Array(refs.suffix(limit)) : refs
}

private func codexAppendRef(_ refs: [String], _ ref: String, limit: Int) -> [String] {
    var next = refs.filter { $0 != ref }
    next.append(ref)
    if next.count > limit { next = Array(next.suffix(limit)) }
    return next
}

private func codexTurnRef(_ payload: [String: Any]) -> String? {
    guard let turnID = codexString(payload, "turn_id"), !turnID.isEmpty else { return nil }
    return codexHash("codex-turn:", turnID)
}

private func codexModelRef(event: String, payload: [String: Any]) -> String? {
    let requestID = codexString(payload, "request_id").flatMap { $0.isEmpty ? nil : $0 }
    let responseID = codexString(payload, "response_id").flatMap { $0.isEmpty ? nil : $0 }
    // A stable provider/harness ID is required; without one a duplicate delivery cannot
    // be distinguished from a distinct attempt without reading content (never done).
    guard requestID != nil || (event == "PostModelRequest" && responseID != nil) else {
        return nil
    }
    let kind = codexString(payload, "kind") ?? ""
    let status = codexString(payload, "status") ?? ""
    let attempt = codexUInt64(payload["attempt_number"]).map { String($0) } ?? ""
    let turnID = codexString(payload, "turn_id") ?? ""
    return codexHashParts("codex-model:", [
        event, requestID ?? "", kind, status, attempt, responseID ?? "", turnID,
    ])
}

private func codexPermissionRef(toolRef: String) -> String {
    codexHash("codex-permission-root:", toolRef)
}

private func codexDroppedScalar(_ scalar: Unicode.Scalar) -> Bool {
    if CharacterSet.controlCharacters.contains(scalar) { return true }
    switch scalar.value {
    case 0x061C, 0x200E, 0x200F, 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069:
        return true
    default:
        return false
    }
}

private func codexSanitize(_ raw: String, limit: Int = codexScalarByteLimit) -> String? {
    var scalars = String.UnicodeScalarView()
    for scalar in raw.unicodeScalars where !codexDroppedScalar(scalar) {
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

private func codexExtractModel(_ payload: [String: Any]) -> String? {
    guard let model = payload["model"] as? String else { return nil }
    return codexSanitize(model)
}

private func codexExtractProject(_ payload: [String: Any]) -> String? {
    guard let cwd = payload["cwd"] as? String, !cwd.isEmpty else { return nil }
    guard let basename = cwd.split(separator: "/", omittingEmptySubsequences: true).last else { return nil }
    return codexSanitize(String(basename))
}

private func codexHasAgentID(_ payload: [String: Any]) -> Bool {
    guard let value = payload["agent_id"] else { return false }
    if value is NSNull { return false }
    if let text = value as? String { return !text.isEmpty }
    return true
}

private func codexMappedToolLabel(_ toolName: String?) -> String {
    guard let name = toolName, !name.isEmpty else { return "Tool" }
    switch name {
    case "Bash", "PowerShell": return "Bash"
    case "apply_patch", "Edit", "Write": return "Edit"
    case "spawn_agent": return "Agent"
    default:
        return name.hasPrefix("mcp__") ? "MCP" : "Tool"
    }
}

private func codexUInt64(_ value: Any?) -> UInt64? {
    guard let number = value as? NSNumber else { return nil }
    let type = String(cString: number.objCType)
    if type == "c" || type == "B" { return nil }
    let double = number.doubleValue
    guard double.isFinite, double >= 0, double.rounded() == double else { return nil }
    return number.uint64Value
}

private func codexBool(_ value: Any?) -> Bool {
    guard let number = value as? NSNumber else { return false }
    let type = String(cString: number.objCType)
    guard type == "c" || type == "B" else { return false }
    return number.boolValue
}

private func codexString(_ object: [String: Any], _ key: String) -> String? {
    object[key] as? String
}

private func codexSaturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? .max : sum
}

private let codexActiveStates: Set<String> = [
    "working", "tool", "waiting", "compacting", "approval",
]

private struct CodexPrior {
    let state: String?
    let turn: UInt64?
    let turnOutcome: String?
    let turnEndedUptimeMs: UInt64?
    let observedUptimeMs: UInt64?
    let project: String?
    let model: String?
    let toolLabel: String?
    let phaseElapsedMs: UInt64?
    let turnElapsedMs: UInt64?
    let outputTokens: UInt64?
    let toolRef: String?
    let tokenSum: UInt64?
    let tokenSeen: Bool
    let tokenPoisoned: Bool
    let promptRefs: [String]
    let modelRefs: [String]
    let toolRefs: [String]
    let postToolRefs: [String]
    let permissionRefs: [String]
    let approvalBubbled: Bool
}

private func codexParsePrior(_ bytes: [UInt8]?) throws -> CodexPrior? {
    guard let bytes else { return nil }
    guard let object = try? JSONSerialization.jsonObject(with: Data(bytes), options: []),
          let dict = object as? [String: Any] else { throw CodexHookFailure() }
    let storedState = codexString(dict, "state")
    let storedOutput = codexUInt64(dict["output_tokens"])
    let internalSeen = codexBool(dict["_token_seen"])
    let internalSum = codexUInt64(dict["_token_sum"])
    let storedSeen = internalSeen || internalSum != nil || storedOutput != nil
    let tokenSum = internalSum ?? (storedSeen && !codexBool(dict["_token_poisoned"]) ? storedOutput : nil)
    let toolRef = (dict["_tool_ref"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    return CodexPrior(
        state: storedState,
        turn: codexUInt64(dict["turn"]),
        turnOutcome: codexString(dict, "turn_outcome"),
        turnEndedUptimeMs: codexUInt64(dict["turn_ended_uptime_ms"]),
        observedUptimeMs: codexUInt64(dict["observed_uptime_ms"]),
        project: codexString(dict, "project"),
        model: codexString(dict, "model"),
        toolLabel: codexString(dict, "tool_label"),
        phaseElapsedMs: codexUInt64(dict["phase_elapsed_ms"]),
        turnElapsedMs: codexUInt64(dict["turn_elapsed_ms"]),
        outputTokens: storedOutput,
        toolRef: toolRef,
        tokenSum: tokenSum,
        tokenSeen: storedSeen,
        tokenPoisoned: codexBool(dict["_token_poisoned"]),
        promptRefs: codexParseRefs(dict["_prompt_refs"], limit: codexPromptRefLimit),
        modelRefs: codexParseRefs(dict["_model_refs"], limit: codexModelRefLimit),
        toolRefs: codexParseRefs(dict["_tool_refs"], limit: codexToolRefLimit),
        postToolRefs: codexParseRefs(dict["_post_tool_refs"], limit: codexToolRefLimit),
        permissionRefs: codexParseRefs(dict["_permission_refs"], limit: codexPermissionRefLimit),
        approvalBubbled: storedState == "approval" && codexBool(dict["_approval_bubbled"]))
}

private struct CodexBody {
    let state: String
    let turn: UInt64?
    let turnOutcome: String?
    let turnEndedUptimeMs: UInt64?
    let toolLabel: String?
    let model: String?
    let project: String?
    let phaseElapsedMs: UInt64?
    let turnElapsedMs: UInt64?
    let toolRef: String?
    let tokenSum: UInt64?
    let tokenSeen: Bool
    let tokenPoisoned: Bool
    let promptRefs: [String]
    let modelRefs: [String]
    let toolRefs: [String]
    let postToolRefs: [String]
    let permissionRefs: [String]
    let approvalBubbled: Bool

    /// Turn output tokens are published only while the turn is active or completed, and
    /// only when every completed sampling attempt provided valid usage.
    var outputTokens: UInt64? {
        guard tokenSeen, !tokenPoisoned, let tokenSum else { return nil }
        if let turnOutcome, turnOutcome != "completed" { return nil }
        return tokenSum
    }

    func dictionary() -> [String: Any] {
        var object: [String: Any] = [
            "version": 2,
            "source": codexSource,
            "state": state,
        ]
        if let turn { object["turn"] = NSNumber(value: turn) }
        if let turnOutcome { object["turn_outcome"] = turnOutcome }
        if let turnEndedUptimeMs { object["turn_ended_uptime_ms"] = NSNumber(value: turnEndedUptimeMs) }
        if let toolLabel { object["tool_label"] = toolLabel }
        if let model { object["model"] = model }
        if let project { object["project"] = project }
        if let phaseElapsedMs { object["phase_elapsed_ms"] = NSNumber(value: phaseElapsedMs) }
        if let turnElapsedMs { object["turn_elapsed_ms"] = NSNumber(value: turnElapsedMs) }
        if let outputTokens { object["output_tokens"] = NSNumber(value: outputTokens) }
        if let toolRef { object["_tool_ref"] = toolRef }
        if let tokenSum { object["_token_sum"] = NSNumber(value: tokenSum) }
        if tokenSeen { object["_token_seen"] = NSNumber(value: true) }
        if tokenPoisoned { object["_token_poisoned"] = NSNumber(value: true) }
        if !promptRefs.isEmpty { object["_prompt_refs"] = promptRefs }
        if !modelRefs.isEmpty { object["_model_refs"] = modelRefs }
        if !toolRefs.isEmpty { object["_tool_refs"] = toolRefs }
        if !postToolRefs.isEmpty { object["_post_tool_refs"] = postToolRefs }
        if !permissionRefs.isEmpty { object["_permission_refs"] = permissionRefs }
        if approvalBubbled { object["_approval_bubbled"] = NSNumber(value: true) }
        return object
    }
}

private func codexBody(event: String, payload: [String: Any], prior: CodexPrior?,
                       now: UInt64) throws -> CodexBody? {
    let subagent = codexHasAgentID(payload)

    let delta: UInt64
    if let priorObserved = prior?.observedUptimeMs, now >= priorObserved {
        delta = now - priorObserved
    } else {
        delta = 0
    }
    let carriedModel = prior?.model
    let carriedProject = prior?.project
    let priorState = prior?.state
    let priorTurn = prior?.turn
    let priorOutcome = prior?.turnOutcome
    let priorTokens = (
        sum: prior?.tokenSum,
        seen: prior?.tokenSeen ?? false,
        poisoned: prior?.tokenPoisoned ?? false
    )
    let priorPromptRefs = prior?.promptRefs ?? []
    let priorModelRefs = prior?.modelRefs ?? []
    let priorToolRefs = prior?.toolRefs ?? []
    let priorPostToolRefs = prior?.postToolRefs ?? []
    let priorPermissionRefs = prior?.permissionRefs ?? []
    let priorApprovalBubbled = prior?.approvalBubbled ?? false

    func phase(_ state: String) -> UInt64 {
        priorState == state ? codexSaturatingAdd(prior?.phaseElapsedMs ?? 0, delta) : 0
    }
    func activeTurnElapsed() -> UInt64? {
        guard priorTurn != nil else { return nil }
        if priorOutcome == nil {
            return codexSaturatingAdd(prior?.turnElapsedMs ?? 0, delta)
        }
        return prior?.turnElapsedMs
    }
    func endingTurnElapsed() -> UInt64? {
        guard priorTurn != nil else { return nil }
        if priorOutcome == nil || codexActiveStates.contains(priorState ?? "") {
            return codexSaturatingAdd(prior?.turnElapsedMs ?? 0, delta)
        }
        return prior?.turnElapsedMs
    }

    if subagent {
        // Subagent events never drive root state, with two narrow exceptions:
        // PermissionRequest bubbles approval to the parent, and PostToolUse clears only
        // a bubbled subagent approval (never a root approval that is still active).
        if event == "PermissionRequest" {
            guard priorState != "approval" else { return nil }
            return CodexBody(
                state: "approval", turn: priorTurn, turnOutcome: priorOutcome,
                turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: nil,
                model: carriedModel, project: carriedProject,
                phaseElapsedMs: phase("approval"), turnElapsedMs: activeTurnElapsed(),
                toolRef: prior?.toolRef, tokenSum: priorTokens.sum,
                tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
                promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
                toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
                permissionRefs: priorPermissionRefs, approvalBubbled: true)
        }
        if event == "PostToolUse" {
            guard priorState == "approval", priorApprovalBubbled else { return nil }
            let turnElapsed: UInt64? = priorTurn != nil
                ? codexSaturatingAdd(prior?.turnElapsedMs ?? 0, delta) : nil
            return CodexBody(
                state: "working", turn: priorTurn, turnOutcome: nil, turnEndedUptimeMs: nil,
                toolLabel: nil, model: carriedModel, project: carriedProject,
                phaseElapsedMs: phase("working"), turnElapsedMs: turnElapsed,
                toolRef: nil, tokenSum: priorTokens.sum,
                tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
                promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
                toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
                permissionRefs: priorPermissionRefs, approvalBubbled: false)
        }
        return nil
    }

    switch event {
    case "SessionStart":
        let source = codexString(payload, "source")
        let modelUpdate = codexExtractModel(payload)
        let projectUpdate = codexExtractProject(payload)
        if source == "compact" {
            return CodexBody(
                state: "compacting", turn: priorTurn, turnOutcome: priorOutcome,
                turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: nil,
                model: modelUpdate ?? carriedModel, project: projectUpdate ?? carriedProject,
                phaseElapsedMs: phase("compacting"), turnElapsedMs: activeTurnElapsed(),
                toolRef: nil, tokenSum: priorTokens.sum,
                tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
                promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
                toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
                permissionRefs: priorPermissionRefs, approvalBubbled: false)
        }
        // A duplicate start hook that changes nothing is a no-op (keeps revision).
        if priorState == "ready", priorTurn == nil, priorOutcome == nil,
           prior?.turnEndedUptimeMs == nil, prior?.toolLabel == nil, prior?.toolRef == nil,
           prior?.tokenSeen != true, prior?.tokenSum == nil, prior?.tokenPoisoned != true,
           !priorApprovalBubbled, modelUpdate == prior?.model, projectUpdate == prior?.project {
            return nil
        }
        return CodexBody(
            state: "ready", turn: nil, turnOutcome: nil, turnEndedUptimeMs: nil,
            toolLabel: nil, model: modelUpdate, project: projectUpdate,
            phaseElapsedMs: 0, turnElapsedMs: nil, toolRef: nil,
            tokenSum: nil, tokenSeen: false, tokenPoisoned: false,
            promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
            toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
            permissionRefs: priorPermissionRefs, approvalBubbled: false)

    case "UserPromptSubmit":
        let turnRef = codexTurnRef(payload)
        if let turnRef, priorPromptRefs.contains(turnRef) { return nil }
        let (nextTurn, overflow) = (priorTurn ?? 0).addingReportingOverflow(1)
        guard !overflow else { throw CodexHookFailure() }
        let nextPromptRefs = turnRef.map {
            codexAppendRef(priorPromptRefs, $0, limit: codexPromptRefLimit)
        } ?? priorPromptRefs
        return CodexBody(
            state: "working", turn: nextTurn, turnOutcome: nil, turnEndedUptimeMs: nil,
            toolLabel: nil, model: carriedModel, project: carriedProject,
            phaseElapsedMs: 0, turnElapsedMs: 0, toolRef: nil,
            tokenSum: nil, tokenSeen: false, tokenPoisoned: false,
            promptRefs: nextPromptRefs, modelRefs: priorModelRefs,
            toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
            permissionRefs: priorPermissionRefs, approvalBubbled: false)

    case "PreModelRequest":
        guard codexString(payload, "kind") == "sampling" else { return nil }
        let modelRef = codexModelRef(event: event, payload: payload)
        if let modelRef, priorModelRefs.contains(modelRef) { return nil }
        let nextModelRefs = modelRef.map {
            codexAppendRef(priorModelRefs, $0, limit: codexModelRefLimit)
        } ?? priorModelRefs
        return CodexBody(
            state: "waiting", turn: priorTurn, turnOutcome: nil, turnEndedUptimeMs: nil,
            toolLabel: nil, model: carriedModel, project: carriedProject,
            phaseElapsedMs: phase("waiting"), turnElapsedMs: activeTurnElapsed(),
            toolRef: nil, tokenSum: priorTokens.sum,
            tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
            promptRefs: priorPromptRefs, modelRefs: nextModelRefs,
            toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
            permissionRefs: priorPermissionRefs, approvalBubbled: false)

    case "PostModelRequest":
        guard codexString(payload, "kind") == "sampling",
              let status = codexString(payload, "status") else { return nil }
        switch status {
        case "completed":
            let modelRef = codexModelRef(event: event, payload: payload)
            if let modelRef, priorModelRefs.contains(modelRef) { return nil }
            let nextModelRefs = modelRef.map {
                codexAppendRef(priorModelRefs, $0, limit: codexModelRefLimit)
            } ?? priorModelRefs
            var sum = priorTokens.sum
            var seen = priorTokens.seen
            var poisoned = priorTokens.poisoned
            if let usage = payload["token_usage"] as? [String: Any],
               let output = codexUInt64(usage["output_tokens"]) {
                seen = true
                if let existing = sum {
                    let (total, overflow) = existing.addingReportingOverflow(output)
                    if overflow { poisoned = true } else { sum = total }
                } else {
                    sum = output
                }
            } else {
                // token_usage null/absent (or malformed) poisons the whole turn sum.
                seen = true
                poisoned = true
            }
            let state = priorState ?? "working"
            return CodexBody(
                state: state, turn: priorTurn, turnOutcome: priorOutcome,
                turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: prior?.toolLabel,
                model: carriedModel, project: carriedProject,
                phaseElapsedMs: phase(state), turnElapsedMs: activeTurnElapsed(),
                toolRef: prior?.toolRef, tokenSum: sum, tokenSeen: seen, tokenPoisoned: poisoned,
                promptRefs: priorPromptRefs, modelRefs: nextModelRefs,
                toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
                permissionRefs: priorPermissionRefs,
                approvalBubbled: state == "approval" && priorApprovalBubbled)

        case "failed":
            let modelRef = codexModelRef(event: event, payload: payload)
            if let modelRef, priorModelRefs.contains(modelRef) { return nil }
            let nextModelRefs = modelRef.map {
                codexAppendRef(priorModelRefs, $0, limit: codexModelRefLimit)
            } ?? priorModelRefs
            return CodexBody(
                state: "ready", turn: priorTurn, turnOutcome: "error", turnEndedUptimeMs: now,
                toolLabel: nil, model: carriedModel, project: carriedProject,
                phaseElapsedMs: phase("ready"), turnElapsedMs: endingTurnElapsed(),
                toolRef: nil, tokenSum: priorTokens.sum,
                tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
                promptRefs: priorPromptRefs, modelRefs: nextModelRefs,
                toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
                permissionRefs: priorPermissionRefs, approvalBubbled: false)

        default:
            // "cancelled" is followed by Interrupt; unknown statuses stay unchanged.
            return nil
        }

    case "PreToolUse":
        let toolName = codexString(payload, "tool_name")
        let toolUseID = codexString(payload, "tool_use_id")
        let ref = (toolUseID?.isEmpty == false) ? codexToolRef(toolUseID!) : nil
        if let ref, priorToolRefs.contains(ref) { return nil }
        let label = codexMappedToolLabel(toolName)
        if ref == nil, priorState == "tool", prior?.toolLabel == label, prior?.toolRef == nil {
            return nil
        }
        let nextToolRefs = ref.map {
            codexAppendRef(priorToolRefs, $0, limit: codexToolRefLimit)
        } ?? priorToolRefs
        return CodexBody(
            state: "tool", turn: priorTurn, turnOutcome: priorOutcome,
            turnEndedUptimeMs: prior?.turnEndedUptimeMs,
            toolLabel: label, model: carriedModel,
            project: carriedProject, phaseElapsedMs: phase("tool"),
            turnElapsedMs: activeTurnElapsed(), toolRef: ref, tokenSum: priorTokens.sum,
            tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
            promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
            toolRefs: nextToolRefs, postToolRefs: priorPostToolRefs,
            permissionRefs: priorPermissionRefs, approvalBubbled: false)

    case "PermissionRequest":
        // Root permission approval. PermissionRequest carries no tool_use_id, so a root
        // duplicate is correlated through the active/last hashed tool ref; duplicates
        // while already in approval are no-ops. A subagent approval is bubbled only for
        // its PostToolUse, so a root request always marks the approval as root-owned.
        let toolContext: String?
        if priorState == "tool" {
            toolContext = prior?.toolRef
        } else {
            toolContext = prior?.toolRef ?? priorToolRefs.last
        }
        let permissionRef = toolContext.map(codexPermissionRef)
        if priorState == "approval" {
            guard priorApprovalBubbled else { return nil }
            var nextPermissionRefs = priorPermissionRefs
            if let permissionRef, !nextPermissionRefs.contains(permissionRef) {
                nextPermissionRefs = codexAppendRef(
                    nextPermissionRefs, permissionRef, limit: codexPermissionRefLimit)
            }
            return CodexBody(
                state: "approval", turn: priorTurn, turnOutcome: priorOutcome,
                turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: nil,
                model: carriedModel, project: carriedProject,
                phaseElapsedMs: phase("approval"), turnElapsedMs: activeTurnElapsed(),
                toolRef: prior?.toolRef, tokenSum: priorTokens.sum,
                tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
                promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
                toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
                permissionRefs: nextPermissionRefs, approvalBubbled: false)
        }
        if let permissionRef, priorPermissionRefs.contains(permissionRef) { return nil }
        let nextPermissionRefs = permissionRef.map {
            codexAppendRef(priorPermissionRefs, $0, limit: codexPermissionRefLimit)
        } ?? priorPermissionRefs
        return CodexBody(
            state: "approval", turn: priorTurn, turnOutcome: priorOutcome,
            turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: nil,
            model: carriedModel, project: carriedProject,
            phaseElapsedMs: phase("approval"), turnElapsedMs: activeTurnElapsed(),
            toolRef: prior?.toolRef, tokenSum: priorTokens.sum,
            tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
            promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
            toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
            permissionRefs: nextPermissionRefs, approvalBubbled: false)

    case "PostToolUse":
        let toolUseID = codexString(payload, "tool_use_id")
        let incomingRef = (toolUseID?.isEmpty == false) ? codexToolRef(toolUseID!) : nil
        if let incomingRef, priorPostToolRefs.contains(incomingRef) { return nil }
        if incomingRef == nil, priorState == "working", priorOutcome == nil,
           prior?.toolRef == nil, prior?.toolLabel == nil, !priorApprovalBubbled {
            return nil
        }
        if let stored = prior?.toolRef, let incoming = incomingRef, stored != incoming {
            return nil
        }
        let nextPostToolRefs = incomingRef.map {
            codexAppendRef(priorPostToolRefs, $0, limit: codexToolRefLimit)
        } ?? priorPostToolRefs
        let turnElapsed: UInt64? = priorTurn != nil
            ? codexSaturatingAdd(prior?.turnElapsedMs ?? 0, delta) : nil
        return CodexBody(
            state: "working", turn: priorTurn, turnOutcome: nil, turnEndedUptimeMs: nil,
            toolLabel: nil, model: carriedModel, project: carriedProject,
            phaseElapsedMs: phase("working"), turnElapsedMs: turnElapsed,
            toolRef: nil, tokenSum: priorTokens.sum,
            tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
            promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
            toolRefs: priorToolRefs, postToolRefs: nextPostToolRefs,
            permissionRefs: priorPermissionRefs, approvalBubbled: false)

    case "PreCompact":
        return CodexBody(
            state: "compacting", turn: priorTurn, turnOutcome: priorOutcome,
            turnEndedUptimeMs: prior?.turnEndedUptimeMs, toolLabel: nil,
            model: carriedModel, project: carriedProject,
            phaseElapsedMs: phase("compacting"), turnElapsedMs: activeTurnElapsed(),
            toolRef: nil, tokenSum: priorTokens.sum,
            tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
            promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
            toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
            permissionRefs: priorPermissionRefs, approvalBubbled: false)

    case "PostCompact":
        let active = priorTurn != nil && priorOutcome == nil
        let state = active ? "working" : "ready"
        let turnElapsed: UInt64? = priorTurn == nil
            ? nil
            : (active ? codexSaturatingAdd(prior?.turnElapsedMs ?? 0, delta) : prior?.turnElapsedMs)
        return CodexBody(
            state: state, turn: priorTurn, turnOutcome: active ? nil : priorOutcome,
            turnEndedUptimeMs: active ? nil : prior?.turnEndedUptimeMs, toolLabel: nil,
            model: carriedModel, project: carriedProject,
            phaseElapsedMs: phase(state), turnElapsedMs: turnElapsed,
            toolRef: nil, tokenSum: priorTokens.sum,
            tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
            promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
            toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
            permissionRefs: priorPermissionRefs, approvalBubbled: false)

    case "Stop":
        if codexBool(payload["stop_hook_active"]) {
            let turnElapsed: UInt64? = priorTurn != nil
                ? codexSaturatingAdd(prior?.turnElapsedMs ?? 0, delta) : nil
            return CodexBody(
                state: "working", turn: priorTurn, turnOutcome: nil, turnEndedUptimeMs: nil,
                toolLabel: nil, model: carriedModel, project: carriedProject,
                phaseElapsedMs: phase("working"), turnElapsedMs: turnElapsed,
                toolRef: nil, tokenSum: priorTokens.sum,
                tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
                promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
                toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
                permissionRefs: priorPermissionRefs, approvalBubbled: false)
        }
        guard let turn = priorTurn else {
            return CodexBody(
                state: "ready", turn: nil, turnOutcome: nil, turnEndedUptimeMs: nil,
                toolLabel: nil, model: carriedModel, project: carriedProject,
                phaseElapsedMs: phase("ready"), turnElapsedMs: nil, toolRef: nil,
                tokenSum: nil, tokenSeen: false, tokenPoisoned: false,
                promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
                toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
                permissionRefs: priorPermissionRefs, approvalBubbled: false)
        }
        if priorOutcome == "completed" { return nil }
        return CodexBody(
            state: "ready", turn: turn, turnOutcome: "completed", turnEndedUptimeMs: now,
            toolLabel: nil, model: carriedModel, project: carriedProject,
            phaseElapsedMs: phase("ready"), turnElapsedMs: endingTurnElapsed(),
            toolRef: nil, tokenSum: priorTokens.sum,
            tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
            promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
            toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
            permissionRefs: priorPermissionRefs, approvalBubbled: false)

    case "Interrupt":
        if priorOutcome == "interrupted" { return nil }
        return CodexBody(
            state: "ready", turn: priorTurn, turnOutcome: "interrupted", turnEndedUptimeMs: now,
            toolLabel: nil, model: carriedModel, project: carriedProject,
            phaseElapsedMs: phase("ready"), turnElapsedMs: endingTurnElapsed(),
            toolRef: nil, tokenSum: priorTokens.sum,
            tokenSeen: priorTokens.seen, tokenPoisoned: priorTokens.poisoned,
            promptRefs: priorPromptRefs, modelRefs: priorModelRefs,
            toolRefs: priorToolRefs, postToolRefs: priorPostToolRefs,
            permissionRefs: priorPermissionRefs, approvalBubbled: false)

    default:
        return nil
    }
}

func runCodexHookMode() -> Never {
    let input = readCodexStdin()
    var payload: [String: Any]?
    if let input,
       let parsed = try? JSONSerialization.jsonObject(with: Data(input), options: []),
       let object = parsed as? [String: Any] {
        payload = object
    }
    let event = payload.flatMap { codexString($0, "hook_event_name") }
    let jsonRequired = event.map { codexJSONRequiredEvents.contains($0) } ?? false
    func finish() -> Never {
        if jsonRequired { writeCodexStdout(Array("{}\n".utf8)) }
        exit(0)
    }

    guard let payload, let event, codexHookEvents.contains(event) else { finish() }
    guard let sessionID = codexString(payload, "session_id"), !sessionID.isEmpty else { finish() }
    // No claimed PID exists for Codex: only the nearest ancestor basename `codex` counts.
    guard let identity = resolveHost(kind: "codex", claimed: nil) else { finish() }
    let key = codexRecordKey(sessionID)
    guard let name = RecordName(identity: identity, key: key) else { finish() }
    let store = codexStore()
    let subagent = codexHasAgentID(payload)

    if event == "SessionEnd" {
        // SessionEnd never runs for subagents; ignore any stray subagent payload so a
        // child cannot remove the root record.
        if !subagent {
            do {
                if try store.read(name.fileName) != nil {
                    try store.remove([name.fileName])
                }
            } catch {}
        }
        finish()
    }

    let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
    // Compute without creating the status directory first so ignored/compaction/
    // cancelled/subagent no-op events leave the filesystem untouched.
    do {
        let existing = try store.read(name.fileName)
        let prior = try codexParsePrior(existing)
        guard try codexBody(event: event, payload: payload, prior: prior, now: now) != nil else {
            finish()
        }
    } catch {
        finish()
    }

    do {
        try store.update(name.fileName) { priorBytes in
            let prior = try codexParsePrior(priorBytes)
            guard let body = try codexBody(event: event, payload: payload, prior: prior, now: now) else {
                throw CodexNoChange()
            }
            return try stampedBody(body.dictionary(), prior: priorBytes, identity: identity,
                                   name: name, observedUptimeMs: now)
        }
    } catch {
        // Malformed input, failed identity/store, overflow or a raced no-op:
        // telemetry fails closed and Codex is never blocked.
    }
    // A killed session sends no SessionEnd; drop dead-process records when a new one starts.
    if event == "SessionStart" { _ = try? store.sweep() }
    finish()
}
