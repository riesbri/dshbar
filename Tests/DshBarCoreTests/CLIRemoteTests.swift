import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct CLIRemoteTests {
    private let manager = FileManager.default
    private let root: URL

    init() throws {
        root = manager.temporaryDirectory.appendingPathComponent("dshbar-cli-remote-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func cleanup(_ path: URL) {
        try? manager.removeItem(at: path)
    }

    private func rawNow() -> UInt64 {
        let offset = Int64(Snapshot.rawToMonotonicOffset())
        return UInt64(max(0, Int64(Snapshot.monotonicMilliseconds()) - offset))
    }

    private func writeRecord(in dir: URL, key: String = "0123456789abcdef", state: String = "ready",
                             project: String? = "Remote Project", model: String? = "Remote Model",
                             outcome: String? = nil) throws {
        try manager.createDirectory(at: dir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let identity = try #require(ProcessIdentity.live(pid: getpid()))
        let instanceID = "\(identity.instanceID)-\(key)"
        var object: [String: Any] = [
            "version": 2, "instance_id": instanceID, "pid": identity.pid,
            "process_start_sec": identity.seconds, "process_start_usec": identity.microseconds,
            "revision": 1, "observed_uptime_ms": rawNow(), "state": state,
        ]
        if let project { object["project"] = project }
        if let model { object["model"] = model }
        if let outcome {
            object["turn"] = 1
            object["turn_outcome"] = outcome
            object["turn_ended_uptime_ms"] = rawNow()
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        let url = dir.appendingPathComponent("\(instanceID).json")
        try data.write(to: url)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private struct Shim {
        let environment: [String: String]
        let fixtures: URL
        let log: URL
        let statusJSON: String
        let guardJSON: String
    }

    private func makeShim() throws -> Shim {
        let bin = root.appendingPathComponent("bin-\(UUID().uuidString)")
        let fixtures = root.appendingPathComponent("fixtures-\(UUID().uuidString)")
        let log = root.appendingPathComponent("ssh-args-\(UUID().uuidString).log")
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        try manager.createDirectory(at: fixtures, withIntermediateDirectories: true)
        let script = bin.appendingPathComponent("ssh")
        let body = """
        #!/bin/sh
        printf '%s\\n' "$@" >> "$DSHBAR_TEST_SSH_LOG"
        prev=
        last=
        for arg in "$@"; do
          prev=$last
          last=$arg
        done
        host=$prev
        case "$host" in
          ok|empty|tripped|guard-clean)
            cat "$DSHBAR_TEST_FIXTURES/$host.json"
            case "$host" in
              ok|guard-clean) exit 0 ;;
              empty) exit 2 ;;
              tripped) exit 3 ;;
            esac
            ;;
          chunked)
            f="$DSHBAR_TEST_FIXTURES/ok.json"
            dd if="$f" bs=1 count=1 2>/dev/null
            sleep 0.05
            dd if="$f" bs=1 skip=1 count=37 2>/dev/null
            sleep 0.05
            dd if="$f" bs=1 skip=38 count=113 2>/dev/null
            sleep 0.05
            dd if="$f" bs=1 skip=151 2>/dev/null
            exit 0
            ;;
          large)
            cat "$DSHBAR_TEST_FIXTURES/large.json"
            exit 0
            ;;
          bigstderr)
            yes e | head -c 98304 >&2
            cat "$DSHBAR_TEST_FIXTURES/ok.json"
            exit 0
            ;;
          failnoisy)
            yes e | tr -d '\\n' | head -c 98304 >&2
            exit 127
            ;;
          orphan)
            cat "$DSHBAR_TEST_FIXTURES/ok.json"
            (trap '' HUP; exec sleep 8) &
            printf '%s\\n' "$!" > "$DSHBAR_TEST_FIXTURES/orphan.pid"
            exit 0
            ;;
          unreachable)
            printf 'ssh: connect to host unreachable port 22: Connection refused\\n' >&2
            exit 255
            ;;
          escapes)
            printf '\\033]0;pwned\\007\\033[2Jdenied\\n' >&2
            exit 255
            ;;
          missing)
            printf 'sh: dshbar: command not found\\n' >&2
            exit 127
            ;;
          garbage)
            printf 'not json at all\\n'
            exit 0
            ;;
          mismatch)
            cat "$DSHBAR_TEST_FIXTURES/ok.json"
            exit 2
            ;;
          huge)
            i=0
            while [ "$i" -lt 2000 ]; do
              printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'
              i=$((i + 1))
            done
            exit 0
            ;;
          slow)
            exec sleep 10
            ;;
          slowtree)
            (trap '' TERM; exec sleep 30) &
            printf '%s\n' "$!" > "$DSHBAR_TEST_FIXTURES/grandchild.pid"
            exec sleep 30
            ;;
          *)
            exit 255
            ;;
        esac
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        // Fixtures generated by the local CLI so the schema stays in lockstep.
        let localDir = root.appendingPathComponent("local-\(UUID().uuidString)")
        let emptyDir = root.appendingPathComponent("empty-\(UUID().uuidString)")
        try manager.createDirectory(at: emptyDir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: emptyDir.path)
        try writeRecord(in: localDir, state: "approval")
        let localEnv = ["DSHBAR_STATUS_DIR": localDir.path]
        let statusJSON = DshBarCommand.run(arguments: ["status", "--json"], environment: localEnv).standardOutput
        let guardJSON = DshBarCommand.run(arguments: ["guard", "--fail-if", "approval", "--json"],
                                          environment: localEnv).standardOutput
        let emptyJSON = DshBarCommand.run(arguments: ["status", "--json"],
                                          environment: ["DSHBAR_STATUS_DIR": emptyDir.path]).standardOutput
        let cleanGuard = """
        {"schema_version":1,"condition":"approval","tripped":false,"session_count":0,"session":null}
        """
        try statusJSON.write(to: fixtures.appendingPathComponent("ok.json"), atomically: true, encoding: .utf8)
        try guardJSON.write(to: fixtures.appendingPathComponent("tripped.json"), atomically: true, encoding: .utf8)
        try emptyJSON.write(to: fixtures.appendingPathComponent("empty.json"), atomically: true, encoding: .utf8)
        try cleanGuard.write(to: fixtures.appendingPathComponent("guard-clean.json"), atomically: true, encoding: .utf8)
        // A large but valid payload (padded JSON whitespace) that exceeds a pipe buffer.
        let largeJSON = String(repeating: " ", count: 48_000) + statusJSON
        try largeJSON.write(to: fixtures.appendingPathComponent("large.json"), atomically: true, encoding: .utf8)
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "\(bin.path):/usr/bin:/bin:/usr/sbin:/sbin"
        environment["DSHBAR_TEST_FIXTURES"] = fixtures.path
        environment["DSHBAR_TEST_SSH_LOG"] = log.path
        // Keep local status overrides out of remote runs.
        environment.removeValue(forKey: "DSHBAR_STATUS_DIR")
        environment.removeValue(forKey: "DSHBAR_STATUS_V1_DIR")
        return Shim(environment: environment, fixtures: fixtures, log: log,
                    statusJSON: statusJSON, guardJSON: guardJSON)
    }

    private func json(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func canonicalJSON(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func canonicalJSON(_ text: String) throws -> Data {
        try canonicalJSON(try json(text))
    }

    private func elapsedMilliseconds(since start: UInt64) -> UInt64 {
        (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    @Test func testRemoteStatusAndGuardForSingleAndMultipleHosts() throws {
        let shim = try makeShim()
        defer { cleanup(root) }

        let single = DshBarCommand.run(arguments: ["status", "--remote", "ok"], environment: shim.environment)
        #expect(single.exitCode == 0)
        #expect(single.standardOutput.contains("[ok]"))
        #expect(single.standardOutput.contains("Needs approval"))
        #expect(single.standardOutput.contains("Remote Project"))

        let singleJSON = DshBarCommand.run(arguments: ["status", "--json", "--remote", "ok"],
                                           environment: shim.environment)
        #expect(singleJSON.exitCode == 0)
        let object = try json(singleJSON.standardOutput)
        #expect(object["schema_version"] as? Int == 1)
        #expect(object["remote"] as? Bool == true)
        let hosts = try #require(object["hosts"] as? [[String: Any]])
        #expect(hosts.count == 1)
        #expect(hosts[0]["host"] as? String == "ok")
        #expect(hosts[0]["ok"] as? Bool == true)
        let session = try #require(hosts[0]["session"] as? [String: Any])
        #expect((session["snapshot"] as? [String: Any])?["state"] as? String == "approval")

        // Multiple hosts: separate sections, never merged; one empty host still exit 0 when another has a session.
        let multi = DshBarCommand.run(arguments: ["status", "--json", "--remote", "ok", "--remote", "empty"],
                                      environment: shim.environment)
        #expect(multi.exitCode == 0)
        let multiJSON = try json(multi.standardOutput)
        let multiHosts = try #require(multiJSON["hosts"] as? [[String: Any]])
        #expect(multiHosts.map { $0["host"] as? String } == ["ok", "empty"])
        #expect(multiHosts[1]["ok"] as? Bool == true)
        #expect(multiHosts[1]["session"] is NSNull)
        #expect(multiHosts[1]["session_count"] as? Int == 0)

        // No sessions on any host -> exit 2.
        let empty = DshBarCommand.run(arguments: ["status", "--remote", "empty", "--remote=empty"],
                                      environment: shim.environment)
        #expect(empty.exitCode == 2)
        #expect(empty.standardOutput.contains("No active session"))
        try? manager.removeItem(at: shim.log)

        // Guard across hosts: a trip wins, clean hosts still reported.
        let tripped = DshBarCommand.run(arguments: ["guard", "--fail-if", "approval", "--json",
                                                    "--remote", "tripped", "--remote", "guard-clean"],
                                        environment: shim.environment)
        #expect(tripped.exitCode == 3)
        let trippedJSON = try json(tripped.standardOutput)
        #expect(trippedJSON["condition"] as? String == "approval")
        #expect(trippedJSON["tripped"] as? Bool == true)
        let trippedHosts = try #require(trippedJSON["hosts"] as? [[String: Any]])
        #expect(trippedHosts.count == 2)
        #expect(trippedHosts[0]["tripped"] as? Bool == true)
        #expect((trippedHosts[0]["session"] as? [String: Any]) != nil)
        #expect(trippedHosts[1]["tripped"] as? Bool == false)
        #expect(trippedHosts[1]["session"] is NSNull)

        let clean = DshBarCommand.run(arguments: ["guard", "--fail-if", "approval", "--remote", "guard-clean"],
                                      environment: shim.environment)
        #expect(clean.exitCode == 0)
        #expect(clean.standardOutput.contains("clean (approval)"))
        #expect(clean.standardOutput.contains("[guard-clean]"))
    }

    @Test func testRemoteErrorsArePerHostAndFailClosed() throws {
        let shim = try makeShim()
        defer { cleanup(root) }

        let result = DshBarCommand.run(arguments: [
            "status", "--json", "--remote", "ok", "--remote", "unreachable",
            "--remote", "missing", "--remote", "garbage", "--remote", "huge", "--remote", "mismatch",
        ], environment: shim.environment)
        #expect(result.exitCode == 4)
        let object = try json(result.standardOutput)
        let hosts = try #require(object["hosts"] as? [[String: Any]])
        #expect(hosts.count == 6)
        #expect(hosts[0]["ok"] as? Bool == true)
        #expect(hosts[1]["ok"] as? Bool == false)
        #expect((hosts[1]["error"] as? String)?.contains("unreachable") == true)
        #expect(hosts[2]["ok"] as? Bool == false)
        #expect((hosts[2]["error"] as? String)?.contains("not found") == true)
        #expect(hosts[3]["ok"] as? Bool == false)
        #expect((hosts[3]["error"] as? String)?.contains("invalid remote output") == true)
        #expect(hosts[4]["ok"] as? Bool == false)
        #expect((hosts[4]["error"] as? String)?.contains("exceeded") == true)
        #expect(hosts[5]["ok"] as? Bool == false)
        #expect((hosts[5]["error"] as? String)?.contains("mismatch") == true)
        // A healthy host is still reported alongside failures.
        #expect(hosts[0]["ok"] as? Bool == true)

        // Guard with mixed failure + clean hosts exits 4; trip beats failure.
        let guardResult = DshBarCommand.run(arguments: [
            "guard", "--fail-if", "approval", "--remote", "unreachable", "--remote", "guard-clean",
        ], environment: shim.environment)
        #expect(guardResult.exitCode == 4)
        #expect(guardResult.standardOutput.contains("[guard-clean]"))
        #expect(guardResult.standardOutput.contains("error:"))
        let trippedAndFailed = DshBarCommand.run(arguments: [
            "guard", "--fail-if", "approval", "--remote", "unreachable", "--remote", "tripped",
        ], environment: shim.environment)
        #expect(trippedAndFailed.exitCode == 3)
        #expect(trippedAndFailed.standardOutput.contains("[unreachable]"))
        #expect(trippedAndFailed.standardOutput.contains("error:"))
    }

    @Test func testRemoteTextCannotSendTerminalEscapes() throws {
        let shim = try makeShim()
        defer { cleanup(root) }
        let hostile = shim.statusJSON.replacingOccurrences(of: "Remote Project", with: "\\u001b[2JRemote Project")
        try hostile.write(to: shim.fixtures.appendingPathComponent("ok.json"), atomically: true, encoding: .utf8)
        let result = DshBarCommand.run(arguments: ["status", "--remote", "ok", "--remote", "escapes"],
                                       environment: shim.environment)
        #expect(result.standardOutput.contains("Remote Project"))
        #expect(result.standardOutput.contains("denied"))
        #expect(!result.standardOutput.unicodeScalars.contains { $0.value == 0x1b || $0.value == 0x07 })
    }

    @Test func testRemoteTimeoutAndArgvSafety() throws {
        let shim = try makeShim()
        defer { cleanup(root) }

        let started = DispatchTime.now().uptimeNanoseconds
        let timedOut = DshBarCommand.run(arguments: ["status", "--remote", "slow"],
                                          environment: shim.environment, remoteTimeoutMs: 400)
        #expect(timedOut.exitCode == 4)
        #expect(timedOut.standardOutput.contains("timed out"))
        #expect(elapsedMilliseconds(since: started) < 5_000)

        try? manager.removeItem(at: shim.log)
        let ok = DshBarCommand.run(arguments: ["guard", "--fail-if", "error", "--remote", "ok"],
                                   environment: shim.environment)
        #expect(ok.exitCode == 4 || ok.exitCode == 0) // fixture is status JSON, guard parse fails closed
        let logged = try String(contentsOf: shim.log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(logged.contains("-T"))
        #expect(logged.contains("-o"))
        #expect(logged.contains("BatchMode=yes"))
        #expect(logged.contains("ClearAllForwardings=yes"))
        #expect(logged.contains("ForwardAgent=no"))
        #expect(logged.contains("--"))
        #expect(logged.contains("ok"))
        #expect(logged.contains("dshbar guard --fail-if error --json"))

        // Invalid hosts and unsupported --remote commands fail before spawning ssh.
        for arguments in [
            ["status", "--remote", "-oProxyCommand=evil"],
            ["status", "--remote", "bad host"],
            ["status", "--remote", "host;rm -rf /"],
            ["status", "--remote"],
            ["sessions", "--remote", "ok"],
            ["diagnostics", "--remote", "ok"],
        ] {
            try? manager.removeItem(at: shim.log)
            let result = DshBarCommand.run(arguments: arguments, environment: shim.environment)
            #expect(result.exitCode == 1, "\(arguments)")
            #expect(result.standardOutput.isEmpty, "\(arguments)")
            #expect(!manager.fileExists(atPath: shim.log.path), "ssh spawned for \(arguments)")
        }
    }

    @Test func testRemoteFullJSONSamplesAreExact() throws {
        let shim = try makeShim()
        defer { cleanup(root) }

        let statusObject = try json(shim.statusJSON)
        let statusSession = try #require(statusObject["session"] as? [String: Any])
        let status = DshBarCommand.run(arguments: ["status", "--json", "--remote", "ok"],
                                       environment: shim.environment)
        #expect(status.exitCode == 0)
        let expectedStatus: [String: Any] = [
            "schema_version": 1,
            "remote": true,
            "hosts": [[
                "host": "ok",
                "ok": true,
                "schema_version": 1,
                "session_count": 1,
                "session": statusSession,
            ]],
        ]
        #expect(try canonicalJSON(status.standardOutput) == canonicalJSON(expectedStatus))

        let guardObject = try json(shim.guardJSON)
        let guardSession = try #require(guardObject["session"] as? [String: Any])
        let guardResult = DshBarCommand.run(arguments: ["guard", "--fail-if", "approval", "--json",
                                                        "--remote", "tripped"],
                                            environment: shim.environment)
        #expect(guardResult.exitCode == 3)
        let expectedGuard: [String: Any] = [
            "schema_version": 1,
            "condition": "approval",
            "remote": true,
            "tripped": true,
            "hosts": [[
                "host": "tripped",
                "ok": true,
                "schema_version": 1,
                "tripped": true,
                "session_count": 1,
                "session": guardSession,
            ]],
        ]
        #expect(try canonicalJSON(guardResult.standardOutput) == canonicalJSON(expectedGuard))
    }

    @Test func testRemoteChunkedLargeNoisyAndOversizedCapture() throws {
        let shim = try makeShim()
        defer { cleanup(root) }

        let expectedSession = try #require(try json(shim.statusJSON)["session"] as? [String: Any])
        #expect(shim.statusJSON.utf8.count + 48_000 <= 65_536)

        for (host, timeout) in [("chunked", 10_000), ("large", 10_000), ("bigstderr", 10_000)] {
            let result = DshBarCommand.run(arguments: ["status", "--json", "--remote", host],
                                           environment: shim.environment,
                                           remoteTimeoutMs: UInt64(timeout))
            #expect(result.exitCode == 0, "host \(host)")
            let object = try json(result.standardOutput)
            let hosts = try #require(object["hosts"] as? [[String: Any]])
            #expect(hosts.count == 1, "host \(host)")
            #expect(hosts[0]["host"] as? String == host)
            #expect(hosts[0]["ok"] as? Bool == true, "host \(host)")
            let session = try #require(hosts[0]["session"] as? [String: Any])
            #expect(try canonicalJSON(session) == canonicalJSON(expectedSession), "host \(host)")
        }

        // stderr over its cap is drained and discarded; an exit error still reports its first line.
        let noisyFailure = DshBarCommand.run(arguments: ["status", "--json", "--remote", "failnoisy"],
                                             environment: shim.environment, remoteTimeoutMs: 2_000)
        #expect(noisyFailure.exitCode == 4)
        let noisyObject = try json(noisyFailure.standardOutput)
        let noisyHosts = try #require(noisyObject["hosts"] as? [[String: Any]])
        let error = try #require(noisyHosts[0]["error"] as? String)
        #expect(error.contains("not found"))
        #expect(error.count < 4_096 + 128)

        // stdout over the 65,536-byte cap terminates the child and fails that host only.
        let started = DispatchTime.now().uptimeNanoseconds
        let oversized = DshBarCommand.run(arguments: ["status", "--json", "--remote", "huge"],
                                          environment: shim.environment, remoteTimeoutMs: 10_000)
        #expect(oversized.exitCode == 4)
        let oversizedObject = try json(oversized.standardOutput)
        let oversizedHosts = try #require(oversizedObject["hosts"] as? [[String: Any]])
        #expect((oversizedHosts[0]["error"] as? String)?.contains("exceeded") == true)
        #expect(elapsedMilliseconds(since: started) < 5_000)
    }

    @Test func testRemoteTimeoutTerminatesProcessGroupGrandchild() throws {
        let shim = try makeShim()
        let grandchildPIDFile = shim.fixtures.appendingPathComponent("grandchild.pid")
        defer {
            if let text = try? String(contentsOf: grandchildPIDFile, encoding: .utf8),
               let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                _ = kill(pid, SIGKILL)
            }
            cleanup(root)
        }

        let started = DispatchTime.now().uptimeNanoseconds
        let timedOut = DshBarCommand.run(arguments: ["status", "--remote", "slowtree"],
                                        environment: shim.environment, remoteTimeoutMs: 400)
        let elapsed = elapsedMilliseconds(since: started)
        #expect(timedOut.exitCode == 4)
        #expect(timedOut.standardOutput.contains("timed out"))
        #expect(elapsed < 5_000, "group timeout took \(elapsed) ms")

        // The fake ssh child spawns a TERM-ignoring grandchild in the same process group.
        // Timeout must terminate the whole group (SIGTERM then SIGKILL), not just the child.
        let raw = try String(contentsOf: grandchildPIDFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let grandchild = try #require(Int32(raw))
        var alive = true
        for _ in 0..<100 {
            if kill(grandchild, 0) != 0, errno == ESRCH {
                alive = false
                break
            }
            usleep(20_000)
        }
        #expect(!alive, "TERM-ignoring grandchild process survived remote timeout")
    }

    @Test func testRemoteOrphanedGrandchildDoesNotHang() throws {
        let shim = try makeShim()
        let orphanPIDFile = shim.fixtures.appendingPathComponent("orphan.pid")
        defer {
            if let text = try? String(contentsOf: orphanPIDFile, encoding: .utf8),
               let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                _ = kill(pid, SIGKILL)
            }
            cleanup(root)
        }

        let expectedSession = try #require(try json(shim.statusJSON)["session"] as? [String: Any])
        let started = DispatchTime.now().uptimeNanoseconds
        let result = DshBarCommand.run(arguments: ["status", "--json", "--remote", "orphan"],
                                       environment: shim.environment, remoteTimeoutMs: 15_000)
        let elapsed = elapsedMilliseconds(since: started)
        #expect(result.exitCode == 0)
        let object = try json(result.standardOutput)
        let hosts = try #require(object["hosts"] as? [[String: Any]])
        #expect(hosts[0]["ok"] as? Bool == true)
        let session = try #require(hosts[0]["session"] as? [String: Any])
        #expect(try canonicalJSON(session) == canonicalJSON(expectedSession))
        // The background grandchild holds the write ends for ~8s; the CLI must stop its
        // bounded post-exit drain instead of waiting for EOF.
        #expect(elapsed < 5_000, "orphan drain took \(elapsed) ms")
    }

    @Test func testRemoteStressRepeatedInvocationsCaptureCompleteJSON() throws {
        let shim = try makeShim()
        defer { cleanup(root) }

        let statusSession = try #require(try json(shim.statusJSON)["session"] as? [String: Any])
        let expectedOK = try canonicalJSON([
            "schema_version": 1,
            "remote": true,
            "hosts": [[
                "host": "ok",
                "ok": true,
                "schema_version": 1,
                "session_count": 1,
                "session": statusSession,
            ]],
        ] as [String: Any])
        let expectedLarge = try canonicalJSON([
            "schema_version": 1,
            "remote": true,
            "hosts": [[
                "host": "large",
                "ok": true,
                "schema_version": 1,
                "session_count": 1,
                "session": statusSession,
            ]],
        ] as [String: Any])
        let guardSession = try #require(try json(shim.guardJSON)["session"] as? [String: Any])
        let expectedGuard = try canonicalJSON([
            "schema_version": 1,
            "condition": "approval",
            "remote": true,
            "tripped": true,
            "hosts": [[
                "host": "tripped",
                "ok": true,
                "schema_version": 1,
                "tripped": true,
                "session_count": 1,
                "session": guardSession,
            ]],
        ] as [String: Any])

        let environment = shim.environment
        let lock = NSLock()
        var failures: [String] = []
        DispatchQueue.concurrentPerform(iterations: 16) { worker in
            for round in 0..<2 {
                let useLarge = (worker + round) % 3 == 0
                let host = useLarge ? "large" : "ok"
                let status = DshBarCommand.run(arguments: ["status", "--json", "--remote", host],
                                               environment: environment, remoteTimeoutMs: 15_000)
                do {
                    let parsed = try JSONSerialization.jsonObject(with: Data(status.standardOutput.utf8))
                    let actual = try JSONSerialization.data(withJSONObject: parsed, options: [.sortedKeys])
                    let expected = useLarge ? expectedLarge : expectedOK
                    if status.exitCode != 0 || actual != expected {
                        lock.lock()
                        let detail = String(decoding: status.standardOutput.utf8, as: UTF8.self)
                            .replacingOccurrences(of: "\n", with: " ")
                        failures.append("status host=\(host) worker=\(worker) round=\(round) exit=\(status.exitCode) bytes=\(status.standardOutput.utf8.count) out=\(detail.prefix(240))")
                        lock.unlock()
                    }
                } catch {
                    lock.lock()
                    failures.append("status host=\(host) worker=\(worker) round=\(round) parse error: \(error)")
                    lock.unlock()
                }

                let guardResult = DshBarCommand.run(
                    arguments: ["guard", "--fail-if", "approval", "--json", "--remote", "tripped"],
                    environment: environment, remoteTimeoutMs: 15_000)
                do {
                    let parsed = try JSONSerialization.jsonObject(with: Data(guardResult.standardOutput.utf8))
                    let actual = try JSONSerialization.data(withJSONObject: parsed, options: [.sortedKeys])
                    if guardResult.exitCode != 3 || actual != expectedGuard {
                        lock.lock()
                        let detail = String(decoding: guardResult.standardOutput.utf8, as: UTF8.self)
                            .replacingOccurrences(of: "\n", with: " ")
                        failures.append("guard worker=\(worker) round=\(round) exit=\(guardResult.exitCode) bytes=\(guardResult.standardOutput.utf8.count) out=\(detail.prefix(240))")
                        lock.unlock()
                    }
                } catch {
                    lock.lock()
                    failures.append("guard worker=\(worker) round=\(round) parse error: \(error)")
                    lock.unlock()
                }
            }
        }
        #expect(failures.isEmpty, "\(failures.prefix(8).joined(separator: "\n"))")
    }
}
