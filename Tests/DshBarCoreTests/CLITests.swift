import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct CLITests {
    private let manager = FileManager.default
    private let root: URL
    private let statusDir: URL
    private let scratch: TemporaryDirectory

    init() throws {
        root = manager.temporaryDirectory.appendingPathComponent("dshbar-cli-\(UUID().uuidString)")
        scratch = TemporaryDirectory(root)
        statusDir = root.appendingPathComponent("status")
        try manager.createDirectory(at: statusDir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: statusDir.path)
    }

    private func env(v2: String? = nil) -> [String: String] {
        ["DSHBAR_STATUS_DIR": v2 ?? statusDir.path]
    }

    private func rawNow() -> UInt64 {
        let offset = Int64(Snapshot.rawToMonotonicOffset())
        return UInt64(max(0, Int64(Snapshot.monotonicMilliseconds()) - offset))
    }

    @discardableResult
    private func writeRecord(key: String = "0123456789abcdef", state: String = "ready",
                             project: String? = "Demo Project", model: String? = "Demo Model",
                             outcome: String? = nil, endedRawMs: UInt64? = nil,
                             observedRawMs: UInt64? = nil) throws -> String {
        let identity = try #require(ProcessIdentity.live(pid: getpid()))
        let instanceID = "\(identity.instanceID)-\(key)"
        var object: [String: Any] = [
            "version": 2,
            "instance_id": instanceID,
            "pid": identity.pid,
            "process_start_sec": identity.seconds,
            "process_start_usec": identity.microseconds,
            "revision": 1,
            "observed_uptime_ms": observedRawMs ?? rawNow(),
            "state": state,
        ]
        if let project { object["project"] = project }
        if let model { object["model"] = model }
        if let outcome, let endedRawMs {
            object["turn"] = 1
            object["turn_outcome"] = outcome
            object["turn_ended_uptime_ms"] = endedRawMs
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        let url = statusDir.appendingPathComponent("\(instanceID).json")
        try data.write(to: url)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return instanceID
    }

    private func json(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func testStatusTextAndJSONForApproval() throws {
        try writeRecord(state: "approval")
        let result = DshBarCommand.run(arguments: ["status", "--json"], environment: env(),
                                       appVersion: "0.2.0")
        #expect(result.exitCode == 0)
        let object = try json(result.standardOutput)
        #expect(object["schema_version"] as? Int == 1)
        #expect(object["session_count"] as? Int == 1)
        let session = try #require(object["session"] as? [String: Any])
        let snapshot = try #require(session["snapshot"] as? [String: Any])
        #expect(snapshot["state"] as? String == "approval")
        let presentation = try #require(session["presentation"] as? [String: Any])
        #expect(presentation["label"] as? String == "Needs approval")
        #expect(presentation["state"] as? String == "approval")
        #expect(presentation["project"] as? String == "Demo Project")
        #expect(presentation["model"] as? String == "Demo Model")
        #expect(session["selected"] as? Bool == true)
        let metrics = try #require(presentation["metrics"] as? [[String: Any]])
        #expect(metrics.contains { $0["kind"] as? String == "elapsed" })

        let text = DshBarCommand.run(arguments: ["status"], environment: env(), appVersion: "0.2.0")
        #expect(text.exitCode == 0)
        #expect(text.standardOutput.contains("Needs approval"))
        #expect(text.standardOutput.contains("Demo Project"))
        #expect(text.standardOutput.contains("Speed:"))
    }

    @Test func testHiddenProjectNameIsAbsentFromEveryLocalCommand() throws {
        try writeRecord(state: "approval", project: "SECRET_PROJECT")
        for arguments in [["status"], ["status", "--json"], ["sessions"], ["sessions", "--json"],
                          ["guard", "--fail-if", "approval"], ["guard", "--fail-if", "approval", "--json"]] {
            let shown = DshBarCommand.run(arguments: arguments, environment: env())
            #expect(shown.standardOutput.contains("SECRET_PROJECT"))
            let hidden = DshBarCommand.run(arguments: arguments, environment: env(), hideProjectName: true)
            #expect(hidden.exitCode == shown.exitCode)
            #expect(!hidden.standardOutput.contains("SECRET_PROJECT"))
        }
    }

    @Test func testDiagnosticsJSONAbbreviatesHome() throws {
        let result = DshBarCommand.run(arguments: ["diagnostics", "--json"],
                                       environment: ["DSHBAR_STATUS_DIR": statusDir.path, "HOME": root.path])
        #expect(!result.standardOutput.contains(root.path))
        let sources = try #require(try json(result.standardOutput)["sources"] as? [[String: Any]])
        #expect(sources.first?["location"] as? String == "~/status")
    }

    @Test func testStatusNoSessionsAndUsageErrors() throws {
        let jsonResult = DshBarCommand.run(arguments: ["status", "--json"], environment: env(),
                                           appVersion: "0.2.0")
        #expect(jsonResult.exitCode == 2)
        let object = try json(jsonResult.standardOutput)
        #expect(object["schema_version"] as? Int == 1)
        #expect(object["session"] is NSNull)
        #expect(object["session_count"] as? Int == 0)

        let text = DshBarCommand.run(arguments: ["status"], environment: env(), appVersion: "0.2.0")
        #expect(text.exitCode == 2)
        #expect(text.standardOutput.contains("No active session"))

        let missing = root.appendingPathComponent("does-not-exist").path
        for arguments in [["status", "--bogus"], ["status", "extra"], ["status", "--json", "--json"],
                          ["bogus"], ["guard"], ["guard", "--fail-if", "nope"], ["guard", "--fail-if"],
                          ["guard", "--fail-if", "approval", "extra"], ["diagnostics", "--fail-if", "error"]] {
            let result = DshBarCommand.run(arguments: arguments, environment: env(v2: missing))
            #expect(result.exitCode == 1, "\(arguments)")
            #expect(!result.standardError.isEmpty, "\(arguments)")
            #expect(result.standardOutput.isEmpty, "\(arguments)")
        }
    }

    @Test func testSessionsOrderAndLabels() throws {
        try writeRecord(key: "000000000000000a", state: "ready")
        try writeRecord(key: "000000000000000b", state: "approval", project: "Demo Project",
                        model: "Other Model")
        let result = DshBarCommand.run(arguments: ["sessions", "--json"], environment: env(),
                                       appVersion: "0.2.0")
        #expect(result.exitCode == 0)
        let object = try json(result.standardOutput)
        #expect(object["schema_version"] as? Int == 1)
        #expect(object["count"] as? Int == 2)
        let sessions = try #require(object["sessions"] as? [[String: Any]])
        #expect(sessions.count == 2)
        let labels = sessions.compactMap { $0["picker_label"] as? String }
        #expect(Set(labels).count == 2)
        let selected = sessions.filter { $0["selected"] as? Bool == true }
        #expect(selected.count == 1)
        let selectedSnapshot = try #require(selected.first?["snapshot"] as? [String: Any])
        #expect(selectedSnapshot["state"] as? String == "approval")
        let text = DshBarCommand.run(arguments: ["sessions"], environment: env(), appVersion: "0.2.0")
        #expect(text.exitCode == 0)
        #expect(text.standardOutput.contains("Needs approval"))
        #expect(text.standardOutput.contains("showing"))
    }

    @Test func testGuardExitCodesAndJSON() throws {
        try writeRecord(state: "approval")
        let approval = DshBarCommand.run(arguments: ["guard", "--fail-if", "approval", "--json"],
                                         environment: env(), appVersion: "0.2.0")
        #expect(approval.exitCode == 3)
        let approvalJSON = try json(approval.standardOutput)
        #expect(approvalJSON["condition"] as? String == "approval")
        #expect(approvalJSON["tripped"] as? Bool == true)
        #expect((approvalJSON["session"] as? [String: Any])?["selected"] as? Bool == true)

        let clean = DshBarCommand.run(arguments: ["guard", "--fail-if=error"],
                                      environment: env(), appVersion: "0.2.0")
        #expect(clean.exitCode == 0)
        #expect(clean.standardOutput.contains("clean"))

        let identity = try #require(ProcessIdentity.live(pid: getpid()))
        let errorKey = "0123456789abcdef"
        let errorURL = statusDir.appendingPathComponent("\(identity.instanceID)-\(errorKey).json")
        try writeRecord(state: "ready", outcome: "error", endedRawMs: rawNow())
        let error = DshBarCommand.run(arguments: ["guard", "--fail-if", "error"],
                                      environment: env(), appVersion: "0.2.0")
        #expect(error.exitCode == 3)
        #expect(error.standardOutput.contains("error"))
        #expect(DshBarCommand.run(arguments: ["guard", "--fail-if", "approval"],
                                 environment: env()).exitCode == 0)

        let monoNow = Snapshot.monotonicMilliseconds()
        let offset = Int64(Snapshot.rawToMonotonicOffset())
        let freshRaw = UInt64(max(0, Int64(monoNow) - offset))
        try writeRecord(key: "000000000000000a", state: "ready", outcome: "completed",
                        endedRawMs: freshRaw)
        try manager.removeItem(at: errorURL)
        let fresh = DshBarCommand.run(arguments: ["guard", "--fail-if", "attention"],
                                      environment: env(), appVersion: "0.2.0")
        #expect(fresh.exitCode == 3)
        let staleRaw = UInt64(max(0, Int64(monoNow) - offset - 60_000))
        try writeRecord(key: "000000000000000a", state: "ready", outcome: "completed",
                        endedRawMs: staleRaw)
        let stale = DshBarCommand.run(arguments: ["guard", "--fail-if", "attention"],
                                      environment: env(), appVersion: "0.2.0")
        #expect(stale.exitCode == 0)
    }

    @Test func testDiagnosticsJSONAndRedaction() throws {
        try writeRecord(state: "ready")
        let deadIdentity = ProcessIdentity(pid: 999_999, seconds: 1, microseconds: 1)
        let deadName = "\(deadIdentity.instanceID)-00000000000000ff.json"
        let dead = try JSONSerialization.data(withJSONObject: [
            "version": 2, "instance_id": "\(deadIdentity.instanceID)-00000000000000ff",
            "pid": deadIdentity.pid, "process_start_sec": deadIdentity.seconds,
            "process_start_usec": deadIdentity.microseconds, "revision": 1,
            "observed_uptime_ms": 0, "state": "ready",
        ])
        let deadURL = statusDir.appendingPathComponent(deadName)
        try dead.write(to: deadURL)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: deadURL.path)

        let result = DshBarCommand.run(arguments: ["diagnostics", "--json"], environment: env(),
                                       appVersion: "0.2.0")
        #expect(result.exitCode == 0)
        let object = try json(result.standardOutput)
        #expect(object["schema_version"] as? Int == 1)
        #expect(object["app_version"] as? String == "0.2.0")
        #expect(object["live_sessions"] as? Int == 1)
        #expect(object["environment_export_conflict"] as? Bool == false)
        let sources = try #require(object["sources"] as? [[String: Any]])
        let source = try #require(sources.first)
        #expect(source["identifier"] as? String == "v2")
        #expect(source["accepted"] as? Int == 1)
        #expect(source["scanned"] as? Int == 2)
        #expect(source["rejected_total"] as? Int == 1)
        let rejected = try #require(source["rejected"] as? [String: Any])
        #expect(rejected["dead_process"] as? Int == 1)

        let text = DshBarCommand.run(arguments: ["diagnostics"], environment: env(), appVersion: "0.2.0")
        #expect(text.exitCode == 0)
        #expect(text.standardOutput.contains("Version: 0.2.0"))
        #expect(text.standardOutput.contains("dead_process: 1"))
        #expect(!text.standardOutput.contains(statusDir.path))
    }
}
