import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct HookWriterTests {
    private struct RunResult {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    private struct TestError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private let root: URL
    private let path: String
    private let manager = FileManager.default
    private let helper: URL

    init() throws {
        root = manager.temporaryDirectory.appendingPathComponent("dshbar-hooks-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        path = root.appendingPathComponent("dsh-status-v2").path
        helper = try Self.locateHelper()
    }

    // MARK: - Fixtures

    private static func locateHelper() throws -> URL {
        let manager = FileManager.default
        if let configured = ProcessInfo.processInfo.environment["DSHBAR_STATUS_WRITER"], !configured.isEmpty {
            let url = URL(fileURLWithPath: configured).resolvingSymlinksInPath()
            guard manager.isExecutableFile(atPath: url.path) else {
                throw TestError("DSHBAR_STATUS_WRITER is not executable: \(configured)")
            }
            return url
        }
        let root = try TripwireSupport.repoRoot()
        for candidate in [root.appendingPathComponent(".build/debug/dshbar-status-writer"),
                          root.appendingPathComponent(".build/out/Products/Debug/dshbar-status-writer")] {
            let resolved = candidate.resolvingSymlinksInPath()
            if manager.isExecutableFile(atPath: resolved.path) { return resolved }
        }
        throw TestError("dshbar-status-writer is not built; run swift build --product dshbar-status-writer")
    }

    private func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func helperCommand(_ arguments: [String]) -> String {
        ([helper.path] + arguments).map(quote).joined(separator: " ")
    }

    private func jsonData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private func write(_ data: Data, to name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func runProcess(executable: URL, arguments: [String], stdin: Data = Data()) throws -> RunResult {
        let id = UUID().uuidString
        let inputURL = root.appendingPathComponent("in-\(id)")
        let outputURL = root.appendingPathComponent("out-\(id)")
        let errorURL = root.appendingPathComponent("err-\(id)")
        try stdin.write(to: inputURL)
        manager.createFile(atPath: outputURL.path, contents: nil)
        manager.createFile(atPath: errorURL.path, contents: nil)
        let input = try FileHandle(forReadingFrom: inputURL)
        let output = try FileHandle(forWritingTo: outputURL)
        let error = try FileHandle(forWritingTo: errorURL)
        defer {
            try? input.close()
            try? output.close()
            try? error.close()
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["DSHBAR_STATUS_DIR"] = path
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = error
        try process.run()
        process.waitUntilExit()
        let reason = process.terminationReason
        let status = process.terminationStatus
        try? input.close()
        try? output.close()
        try? error.close()
        guard reason == .exit else {
            throw TestError("process terminated by signal: reason=\(reason) status=\(status)")
        }
        return RunResult(status: status,
                         stdout: try Data(contentsOf: outputURL),
                         stderr: try Data(contentsOf: errorURL))
    }

    /// A tiny compiled C launcher named after the requested kind (`claude`/`codex`) stays
    /// alive as the process whose `proc_pidpath` basename is that kind, running the script
    /// through `/bin/sh -c`. Never copy platform binaries such as `/bin/bash`: copies die
    /// with SIGSEGV on some CI runners.
    private func makeKindShell(_ name: String) throws -> URL {
        try TinyShellLauncher.make(named: name)
    }

    private func runInKindShell(kind: String, script: String, stdin: Data = Data()) throws -> RunResult {
        let shell = try makeKindShell(kind)
        return try runProcess(executable: shell, arguments: ["-c", script], stdin: stdin)
    }

    private func shellLayers(_ depth: Int, command: String) -> String {
        var script = "\(command)\ns=$?\nexit $s"
        for _ in 0..<depth {
            script = "/bin/sh -c \(quote(script))\ns=$?\nexit $s"
        }
        return script
    }

    private func directoryEntries() -> [String] {
        (try? manager.contentsOfDirectory(atPath: path)) ?? []
    }

    private func mode(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }

    private func readPid(_ url: URL) throws -> Int32 {
        let text = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(text), pid > 1 else { throw TestError("bad pid file \(url.path): \(text)") }
        return pid
    }

    private func recordObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TestError("record is not a JSON object")
        }
        return object
    }

    private func failureText(_ result: RunResult) -> String {
        "status \(result.status): \(String(decoding: result.stderr, as: UTF8.self))"
    }

    // MARK: - Tests

    @Test func testHookWriteStampsIdentityUptimeAndPreservesBodyFields() throws {
        defer { try? manager.removeItem(at: root) }
        let key = "0123456789abcdef"
        let nested: [String: Any] = ["items": [1, true, NSNull(), "x"] as [Any], "flag": false]
        let inputObject: [String: Any] = [
            "version": 2, "state": "thinking", "project": "demo", "phase_elapsed_ms": 1_500,
            "nested": nested,
            "pid": 999, "process_start_sec": 1, "process_start_usec": 2,
            "instance_id": "bogus", "observed_uptime_ms": 3, "revision": 99,
        ]
        let input = try jsonData(inputObject)
        let pidFile = root.appendingPathComponent("claude.pid")
        let script = "echo $PPID > \(quote(pidFile.path))\n\(helperCommand(["hook-write", "claude", key]))\ns=$?\nexit $s\n"
        let before = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
        let result = try runInKindShell(kind: "claude", script: script, stdin: input)
        let after = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
        guard result.status == 0 else { throw TestError("hook-write failed: \(failureText(result))") }
        let shellPid = try readPid(pidFile)
        let entries = directoryEntries()
        #expect(entries.count == 1)
        let fileName = try #require(entries.first)
        let name = try #require(RecordName(fileName: fileName))
        #expect(name.key == key)
        #expect(name.identity.pid == shellPid)
        #expect(fileName == name.fileName)
        let recordURL = URL(fileURLWithPath: path).appendingPathComponent(fileName)
        #expect(mode(path) == 0o700)
        #expect(mode(recordURL.path) == 0o600)
        let record = try Data(contentsOf: recordURL)
        let body = try recordObject(record)
        #expect((body["pid"] as? NSNumber)?.int32Value == shellPid)
        #expect((body["process_start_sec"] as? NSNumber)?.uint64Value == name.identity.seconds)
        #expect((body["process_start_usec"] as? NSNumber)?.uint64Value == name.identity.microseconds)
        #expect(body["instance_id"] as? String == name.instanceID)
        #expect((body["revision"] as? NSNumber)?.intValue == 1)
        let observed = try #require((body["observed_uptime_ms"] as? NSNumber)?.uint64Value)
        #expect(observed >= before && observed <= after)
        #expect((body["version"] as? NSNumber)?.intValue == 2)
        #expect(body["state"] as? String == "thinking")
        #expect(body["project"] as? String == "demo")
        #expect((body["phase_elapsed_ms"] as? NSNumber)?.intValue == 1_500)
        let expected = try #require(try JSONSerialization.jsonObject(with: input) as? [String: Any])
        let nestedActual = try JSONSerialization.data(withJSONObject: try #require(body["nested"]), options: [.sortedKeys])
        let nestedExpected = try JSONSerialization.data(withJSONObject: try #require(expected["nested"]), options: [.sortedKeys])
        #expect(nestedActual == nestedExpected)
    }

    @Test func testHookReadReturnsExactStoredBodyAndRevisionIncrements() throws {
        defer { try? manager.removeItem(at: root) }
        let key = "0123456789abcdef"
        let body1 = try jsonData(["version": 2, "state": "thinking", "note": "first"])
        let body2 = try jsonData(["version": 2, "state": "generating", "note": "second"])
        let body1File = try write(body1, to: "body1.json")
        let body2File = try write(body2, to: "body2.json")
        let pidFile = root.appendingPathComponent("claude.pid")
        let emptyOut = root.appendingPathComponent("empty.out")
        let read1 = root.appendingPathComponent("read1.out")
        let read2 = root.appendingPathComponent("read2.out")
        let snap1 = root.appendingPathComponent("snap1.json")
        let snap2 = root.appendingPathComponent("snap2.json")
        let script = """
        set -eu
        echo $PPID > \(quote(pidFile.path))
        \(helperCommand(["hook-read", "claude", key])) > \(quote(emptyOut.path))
        test ! -e \(quote(path))
        \(helperCommand(["hook-write", "claude", key])) < \(quote(body1File.path))
        \(helperCommand(["hook-read", "claude", key])) > \(quote(read1.path))
        cp "\(path)"/*-\(key).json \(quote(snap1.path))
        \(helperCommand(["hook-write", "claude", key])) < \(quote(body2File.path))
        \(helperCommand(["hook-read", "claude", key])) > \(quote(read2.path))
        cp "\(path)"/*-\(key).json \(quote(snap2.path))
        """
        let result = try runInKindShell(kind: "claude", script: script)
        guard result.status == 0 else { throw TestError("hook read/write failed: \(failureText(result))") }
        let claudePid = try readPid(pidFile)
        #expect(try Data(contentsOf: emptyOut).isEmpty)
        let first = try Data(contentsOf: snap1)
        let second = try Data(contentsOf: snap2)
        #expect(try Data(contentsOf: read1) == first)
        #expect(try Data(contentsOf: read2) == second)
        let firstBody = try recordObject(first)
        let secondBody = try recordObject(second)
        #expect((firstBody["revision"] as? NSNumber)?.intValue == 1)
        #expect((secondBody["revision"] as? NSNumber)?.intValue == 2)
        #expect(firstBody["state"] as? String == "thinking")
        #expect(secondBody["state"] as? String == "generating")
        #expect(firstBody["note"] as? String == "first")
        #expect(secondBody["note"] as? String == "second")
        #expect(firstBody["instance_id"] as? String == secondBody["instance_id"] as? String)
        #expect((secondBody["pid"] as? NSNumber)?.int32Value == claudePid)
        #expect(directoryEntries().count == 1)
    }

    @Test func testHookRemoveIsIdempotentIncludingMissingDirectory() throws {
        defer { try? manager.removeItem(at: root) }
        let key = "0123456789abcdef"
        let bodyFile = try write(try jsonData(["version": 2, "state": "ready"]), to: "body.json")
        let afterOut = root.appendingPathComponent("after.out")
        let script = """
        set -eu
        \(helperCommand(["hook-remove", "claude", key]))
        \(helperCommand(["hook-write", "claude", key])) < \(quote(bodyFile.path))
        \(helperCommand(["hook-remove", "claude", key]))
        \(helperCommand(["hook-remove", "claude", key]))
        \(helperCommand(["hook-read", "claude", key])) > \(quote(afterOut.path))
        """
        let result = try runInKindShell(kind: "claude", script: script)
        guard result.status == 0 else { throw TestError("hook remove failed: \(failureText(result))") }
        #expect(directoryEntries().isEmpty)
        #expect(try Data(contentsOf: afterOut).isEmpty)
    }

    @Test func testHookWriteWorksThroughShellLayersUpToSixAncestors() throws {
        defer { try? manager.removeItem(at: root) }
        let input = try jsonData(["version": 2, "state": "ready"])
        for (depth, key) in [(1, "0000000000000001"), (2, "0000000000000002"), (4, "0000000000000003")] {
            let pidFile = root.appendingPathComponent("pid-\(depth)")
            let script = "echo $PPID > \(quote(pidFile.path))\n"
                + shellLayers(depth, command: helperCommand(["hook-write", "claude", key]))
            let result = try runInKindShell(kind: "claude", script: script, stdin: input)
            guard result.status == 0 else { throw TestError("depth \(depth) failed: \(failureText(result))") }
            let claudePid = try readPid(pidFile)
            let record = try #require(directoryEntries().first { $0.hasSuffix("-\(key).json") })
            let name = try #require(RecordName(fileName: record))
            #expect(name.identity.pid == claudePid, "depth \(depth)")
        }
        // Five wrapper shells plus the launcher's shell put the claude ancestor at depth 7,
        // outside the six-ancestor limit.
        let failKey = "0000000000000004"
        let failPid = root.appendingPathComponent("pid-fail")
        let failScript = "echo $PPID > \(quote(failPid.path))\n"
            + shellLayers(5, command: helperCommand(["hook-write", "claude", failKey]))
        let failed = try runInKindShell(kind: "claude", script: failScript, stdin: input)
        #expect(failed.status != 0)
        #expect(!directoryEntries().contains { $0.contains(failKey) })
        #expect(!directoryEntries().contains { $0.hasSuffix(".tmp") })
    }

    @Test func testHookClaimedAncestorResolvesIdentity() throws {
        defer { try? manager.removeItem(at: root) }
        let body = try jsonData(["version": 2, "state": "thinking"])
        let bodyFile = try write(body, to: "body.json")
        // Claimed parent; kind codex differs from the claude basename, proving the claim is used.
        let parentKey = "0000000000000011"
        let pidFile = root.appendingPathComponent("claude-parent.pid")
        let parentScript = """
        pid=$$
        echo $pid > \(quote(pidFile.path))
        \(helperCommand(["hook-write", "codex", parentKey])) "$pid" < \(quote(bodyFile.path))
        s=$?
        exit $s
        """
        let parentResult = try runInKindShell(kind: "claude", script: parentScript)
        guard parentResult.status == 0 else { throw TestError("claimed parent failed: \(failureText(parentResult))") }
        let parentPid = try readPid(pidFile)
        let parentRecord = try #require(directoryEntries().first { $0.hasSuffix("-\(parentKey).json") })
        let parentName = try #require(RecordName(fileName: parentRecord))
        #expect(parentName.identity.pid == parentPid)

        // Claimed grandparent through an intermediate shell.
        let grandKey = "0000000000000012"
        let grandPidFile = root.appendingPathComponent("claude-grand.pid")
        let inner = "\(helperCommand(["hook-write", "codex", grandKey])) \"$1\" < \(quote(bodyFile.path))\ns=$?\nexit $s"
        let grandScript = """
        pid=$$
        echo $pid > \(quote(grandPidFile.path))
        /bin/sh -c \(quote(inner)) sh "$pid"
        s=$?
        exit $s
        """
        let grandResult = try runInKindShell(kind: "claude", script: grandScript)
        guard grandResult.status == 0 else { throw TestError("claimed grandparent failed: \(failureText(grandResult))") }
        let grandPid = try readPid(grandPidFile)
        let grandRecord = try #require(directoryEntries().first { $0.hasSuffix("-\(grandKey).json") })
        let grandName = try #require(RecordName(fileName: grandRecord))
        #expect(grandName.identity.pid == grandPid)
    }

    @Test func testHookRejectsSelfSiblingAndUnrelatedClaims() throws {
        defer { try? manager.removeItem(at: root) }
        let body = try jsonData(["version": 2, "state": "ready"])
        let bodyFile = try write(body, to: "body.json")

        // Self claim: the inner shell execs the helper so $$ is the helper's own PID.
        let selfKey = "0000000000000021"
        let selfInner = "exec \(quote(helper.path)) hook-write claude \(selfKey) $$"
        let selfScript = "/bin/sh -c \(quote(selfInner))\ns=$?\nexit $s\n"
        let selfResult = try runInKindShell(kind: "claude", script: selfScript, stdin: body)
        #expect(selfResult.status != 0)

        // Live sibling/descendant of the claude shell.
        let siblingKey = "0000000000000022"
        let siblingScript = """
        /bin/sleep 30 &
        sib=$!
        \(helperCommand(["hook-write", "claude", siblingKey])) "$sib" < \(quote(bodyFile.path))
        st=$?
        kill "$sib" 2>/dev/null || true
        wait "$sib" 2>/dev/null || true
        exit $st
        """
        let siblingResult = try runInKindShell(kind: "claude", script: siblingScript)
        #expect(siblingResult.status != 0)

        // Live unrelated process spawned outside the claude tree.
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer {
            if sleeper.isRunning { sleeper.terminate() }
            sleeper.waitUntilExit()
        }
        let unrelatedKey = "0000000000000023"
        let unrelatedScript = """
        \(helperCommand(["hook-write", "claude", unrelatedKey])) \(sleeper.processIdentifier) < \(quote(bodyFile.path))
        s=$?
        exit $s
        """
        let unrelatedResult = try runInKindShell(kind: "claude", script: unrelatedScript)
        #expect(unrelatedResult.status != 0)

        #expect(directoryEntries().isEmpty)
    }

    @Test func testHookRejectsMalformedArguments() throws {
        defer { try? manager.removeItem(at: root) }
        let key = "0123456789abcdef"
        let body = try jsonData(["version": 2, "state": "ready"])
        let invalid: [[String]] = [
            ["hook-write", "claude", key, "1", "2"],
            ["hook-remove", "claude", key, "1", "2"],
            ["hook-read", "claude", key, "1"],
            ["hook-write", "Claude", key],
            ["hook-write", "other", key],
            ["hook-remove", "CLAUDE", key],
            ["hook-write", "claude", "0123456789ABCDEF"],
            ["hook-write", "claude", "0123456789abcde"],
            ["hook-write", "claude", "0123456789abcdef0"],
            ["hook-write", "claude", "0123456789abcdeg"],
            ["hook-remove", "claude", "NOT-A-KEY"],
            ["hook-read", "claude", "0123456789ABCDEF"],
            ["hook-read", "Claude", key],
            ["hook-write", "claude", key, "abc"],
            ["hook-write", "claude", key, "0"],
            ["hook-write", "claude", key, "-5"],
            ["hook-remove", "claude", key, "not-a-pid"],
            ["hook-write", "claude"],
            ["hook-read", "claude"],
        ]
        for arguments in invalid {
            let script = "\(helperCommand(arguments))\ns=$?\nexit $s\n"
            let result = try runInKindShell(kind: "claude", script: script, stdin: body)
            #expect(result.status != 0, "\(arguments)")
        }
        #expect(directoryEntries().isEmpty)
    }

    @Test func testHookBasenameFallbackPicksNearestMatchingAncestor() throws {
        defer { try? manager.removeItem(at: root) }
        let codex = try makeKindShell("codex")
        let bodyFile = try write(try jsonData(["version": 2, "state": "ready"]), to: "body.json")

        func treeScript(kind: String, key: String, prefix: String) -> String {
            let claudePid = root.appendingPathComponent("\(prefix)-claude.pid")
            let codexPid = root.appendingPathComponent("\(prefix)-codex.pid")
            let inner = """
            echo $PPID > \(quote(codexPid.path))
            \(helperCommand(["hook-write", kind, key])) < \(quote(bodyFile.path))
            s=$?
            exit $s
            """
            return """
            echo $PPID > \(quote(claudePid.path))
            \(quote(codex.path)) -c \(quote(inner))
            s=$?
            exit $s
            """
        }

        let claudeKey = "00000000000000c1"
        let claudeResult = try runInKindShell(kind: "claude",
                                              script: treeScript(kind: "claude", key: claudeKey, prefix: "a"))
        guard claudeResult.status == 0 else { throw TestError("claude tree failed: \(failureText(claudeResult))") }
        let outerClaudePid = try readPid(root.appendingPathComponent("a-claude.pid"))
        let innerCodexPid = try readPid(root.appendingPathComponent("a-codex.pid"))
        #expect(outerClaudePid != innerCodexPid)
        let claudeRecord = try #require(directoryEntries().first { $0.hasSuffix("-\(claudeKey).json") })
        let claudeName = try #require(RecordName(fileName: claudeRecord))
        #expect(claudeName.identity.pid == outerClaudePid)

        let codexKey = "00000000000000c2"
        let codexResult = try runInKindShell(kind: "claude",
                                             script: treeScript(kind: "codex", key: codexKey, prefix: "b"))
        guard codexResult.status == 0 else { throw TestError("codex tree failed: \(failureText(codexResult))") }
        let secondClaudePid = try readPid(root.appendingPathComponent("b-claude.pid"))
        let secondCodexPid = try readPid(root.appendingPathComponent("b-codex.pid"))
        #expect(secondClaudePid != secondCodexPid)
        let codexRecord = try #require(directoryEntries().first { $0.hasSuffix("-\(codexKey).json") })
        let codexName = try #require(RecordName(fileName: codexRecord))
        #expect(codexName.identity.pid == secondCodexPid)
    }

    @Test func testHookConcurrentWritesSerializeRevisionAndRemainAtomic() throws {
        defer { try? manager.removeItem(at: root) }
        let key = "0000000000000031"
        let bodyA = try jsonData(["version": 2, "state": "thinking", "marker": "A", "phase_elapsed_ms": 111])
        let bodyB = try jsonData(["version": 2, "state": "generating", "marker": "B", "phase_elapsed_ms": 222])
        let bodyAFile = try write(bodyA, to: "body-a.json")
        let bodyBFile = try write(bodyB, to: "body-b.json")
        let pidFile = root.appendingPathComponent("claude.pid")
        let finalOut = root.appendingPathComponent("final.json")
        let script = """
        echo $PPID > \(quote(pidFile.path))
        \(helperCommand(["hook-write", "claude", key])) < \(quote(bodyAFile.path)) &
        p1=$!
        \(helperCommand(["hook-write", "claude", key])) < \(quote(bodyBFile.path)) &
        p2=$!
        wait $p1
        s1=$?
        wait $p2
        s2=$?
        if [ $s1 -ne 0 ] || [ $s2 -ne 0 ]; then exit 30; fi
        \(helperCommand(["hook-read", "claude", key])) > \(quote(finalOut.path))
        s=$?
        exit $s
        """
        let before = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
        let result = try runInKindShell(kind: "claude", script: script)
        let after = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
        guard result.status == 0 else { throw TestError("concurrent write failed: \(failureText(result))") }
        let claudePid = try readPid(pidFile)
        let entries = directoryEntries()
        #expect(entries.count == 1)
        let fileName = try #require(entries.first)
        let name = try #require(RecordName(fileName: fileName))
        let stored = try Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent(fileName))
        #expect(try Data(contentsOf: finalOut) == stored)
        let body = try recordObject(stored)
        #expect((body["pid"] as? NSNumber)?.int32Value == claudePid)
        #expect(body["instance_id"] as? String == name.instanceID)
        #expect((body["revision"] as? NSNumber)?.intValue == 2)
        let observed = try #require((body["observed_uptime_ms"] as? NSNumber)?.uint64Value)
        #expect(observed >= before && observed <= after)
        let marker = try #require(body["marker"] as? String)
        switch marker {
        case "A":
            #expect(body["state"] as? String == "thinking")
            #expect((body["phase_elapsed_ms"] as? NSNumber)?.intValue == 111)
        case "B":
            #expect(body["state"] as? String == "generating")
            #expect((body["phase_elapsed_ms"] as? NSNumber)?.intValue == 222)
        default:
            Issue.record("unexpected marker \(marker)")
        }
    }

    @Test func testHookWriteFailuresLeaveNoPartialOrStagingFiles() throws {
        defer { try? manager.removeItem(at: root) }
        let key = "0000000000000041"
        let writeScript = "\(helperCommand(["hook-write", "claude", key]))\ns=$?\nexit $s\n"
        let malformed: [Data] = [
            Data(),
            Data("not json".utf8),
            Data("[]".utf8),
            Data("\"string\"".utf8),
            Data("42".utf8),
            Data("null".utf8),
            Data("{".utf8),
        ]
        for input in malformed {
            let result = try runInKindShell(kind: "claude", script: writeScript, stdin: input)
            #expect(result.status != 0)
            #expect(directoryEntries().isEmpty)
        }
        let rawOversize = Data(String(repeating: "x", count: 4_097).utf8)
        let oversizeResult = try runInKindShell(kind: "claude", script: writeScript, stdin: rawOversize)
        #expect(oversizeResult.status != 0)
        #expect(directoryEntries().isEmpty)

        // A valid object whose stamped serialization exceeds 4096 bytes fails before staging.
        let nearCap = try jsonData(["version": 2, "state": "thinking", "pad": String(repeating: "x", count: 3_900)])
        #expect(nearCap.count < 4_096)
        let nearCapResult = try runInKindShell(kind: "claude", script: writeScript, stdin: nearCap)
        #expect(nearCapResult.status != 0)
        #expect(directoryEntries().isEmpty)

        // A failed rewrite preserves the prior record byte-for-byte and leaves no staging file.
        let badFile = try write(Data("not json".utf8), to: "bad.json")
        let nearCapFile = try write(nearCap, to: "nearcap.json")
        let goodFile = try write(try jsonData(["version": 2, "state": "ready", "marker": "good"]), to: "good.json")
        let snap = root.appendingPathComponent("snap.json")
        let afterOut = root.appendingPathComponent("after.json")
        let rewriteScript = """
        \(helperCommand(["hook-write", "claude", key])) < \(quote(goodFile.path))
        w=$?
        if [ $w -ne 0 ]; then exit 20; fi
        cp "\(path)"/*-\(key).json \(quote(snap.path))
        \(helperCommand(["hook-write", "claude", key])) < \(quote(badFile.path))
        s1=$?
        \(helperCommand(["hook-write", "claude", key])) < \(quote(nearCapFile.path))
        s2=$?
        if [ $s1 -eq 0 ] || [ $s2 -eq 0 ]; then exit 21; fi
        \(helperCommand(["hook-read", "claude", key])) > \(quote(afterOut.path))
        s=$?
        exit $s
        """
        let rewriteResult = try runInKindShell(kind: "claude", script: rewriteScript)
        guard rewriteResult.status == 0 else { throw TestError("rewrite failure test failed: \(failureText(rewriteResult))") }
        let entries = directoryEntries()
        #expect(entries.count == 1)
        let recordFile = try #require(entries.first)
        let stored = try Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent(recordFile))
        #expect(stored == (try Data(contentsOf: snap)))
        #expect(try Data(contentsOf: afterOut) == stored)
        #expect(!entries.contains { $0.hasSuffix(".tmp") })

        // An unsafe directory is refused without writing anything.
        try manager.removeItem(atPath: path)
        try manager.createDirectory(atPath: path, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o755])
        let unsafeWrite = try runInKindShell(kind: "claude", script: writeScript, stdin: bodyOrReady())
        #expect(unsafeWrite.status != 0)
        let unsafeRead = try runInKindShell(kind: "claude",
                                            script: "\(helperCommand(["hook-read", "claude", key]))\ns=$?\nexit $s\n")
        #expect(unsafeRead.status != 0)
        let unsafeRemove = try runInKindShell(kind: "claude",
                                              script: "\(helperCommand(["hook-remove", "claude", key]))\ns=$?\nexit $s\n")
        #expect(unsafeRemove.status != 0)
        #expect(directoryEntries().isEmpty)
    }

    private func bodyOrReady() -> Data {
        Data("{\"version\":2,\"state\":\"ready\"}".utf8)
    }

    @Test func testStoreReadUpdateAndStagingCleanupSeam() throws {
        defer { try? manager.removeItem(at: root) }
        let name = try #require(RecordName(identity: ProcessIdentity(pid: 41, seconds: 11, microseconds: 1),
                                           key: "0000000000000051"))
        var store = StatusStore(path: path)
        #expect(try store.read(name.fileName) == nil)
        #expect(!manager.fileExists(atPath: path), "read must not create the directory")
        let first = Array("{\"revision\":1}".utf8)
        try store.publish(first, as: name.fileName)
        #expect(try store.read(name.fileName) == first)
        var seen: [UInt8]?
        try store.update(name.fileName) { prior in
            seen = prior
            return Array("{\"revision\":2}".utf8)
        }
        #expect(seen == first)
        #expect(try store.read(name.fileName) == Array("{\"revision\":2}".utf8))
        struct Boom: Error {}
        #expect(throws: Boom.self) {
            try store.update(name.fileName) { _ in throw Boom() }
        }
        #expect(throws: StatusStore.Failure.size) {
            try store.update(name.fileName) { _ in [UInt8](repeating: 1, count: 4_097) }
        }
        #expect(try manager.contentsOfDirectory(atPath: path) == [name.fileName])
        // The publish/update seam still injects an ACL after directory verification: staging must
        // be rejected and removed, leaving only the prior record.
        let statusPath = path
        store.afterDirectoryVerified = {
            let chmodACL = Process()
            chmodACL.executableURL = URL(fileURLWithPath: "/bin/chmod")
            chmodACL.arguments = ["+a", "everyone allow read,file_inherit", statusPath]
            try? chmodACL.run()
            chmodACL.waitUntilExit()
        }
        #expect(throws: StatusStore.Failure.file) {
            try store.update(name.fileName) { _ in Array("{\"revision\":3}".utf8) }
        }
        #expect(try manager.contentsOfDirectory(atPath: path) == [name.fileName])
        #expect(try Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent(name.fileName))
                == Data("{\"revision\":2}".utf8))
    }

    @Test func testLegacyWriterModesRemainUnchanged() throws {
        defer { try? manager.removeItem(at: root) }
        let pid = getpid()
        let identity = try #require(ProcessIdentity.live(pid: pid))
        let key = "fedcba9876543210"
        let body = Data("{\"legacy\":true}".utf8)
        let identityResult = try runProcess(executable: helper, arguments: ["identity", String(pid)])
        #expect(identityResult.status == 0)
        let fields = String(decoding: identityResult.stdout, as: UTF8.self)
            .split(whereSeparator: { $0 == " " || $0 == "\n" })
            .compactMap { UInt64($0) }
        #expect(fields.count == 3)
        #expect(fields.first == identity.seconds)
        #expect(fields.dropFirst().first == identity.microseconds)
        let writeResult = try runProcess(executable: helper, arguments: ["write", String(pid), key], stdin: body)
        #expect(writeResult.status == 0)
        let name = try #require(RecordName(identity: identity, key: key))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent(name.fileName)) == body)
        let removeResult = try runProcess(executable: helper, arguments: ["remove", String(pid), key])
        #expect(removeResult.status == 0)
        #expect(directoryEntries().isEmpty)
        let foreign = try runProcess(executable: helper, arguments: ["identity", "1"])
        #expect(foreign.status == 2)
    }
}
