import Darwin
import Foundation
import Testing
@testable import DshBarCore

/// Harness for the Codex hook producer. Codex injects no host PID variable, so tests
/// keep one persistent compiled tiny C launcher named `codex` alive (never a copied
/// platform binary such as `/bin/bash`, which dies with SIGSEGV on some CI runners) and
/// run the real helper as a descendant so the same process ancestry is visible.
enum CodexTestSupport {
    struct RunResult {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func locateHelper() throws -> URL {
        try ClaudeTestSupport.locateHelper()
    }

    static func scratchDirectory(_ label: String) throws -> URL {
        try ClaudeTestSupport.scratchDirectory(label)
    }

    static func rawMonotonicMilliseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
    }

    static func fileMode(_ path: String) -> mode_t {
        ClaudeTestSupport.fileMode(path)
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Runs a process directly (no Codex ancestor unless one is created by the caller).
    /// Requires a normal exit and reports the termination reason on a signal.
    static func runProcess(executable: URL, arguments: [String], stdin: Data = Data(),
                           environment: [String: String] = [:], removeEnvironment: [String] = [],
                           currentDirectory: URL? = nil) throws -> RunResult {
        let manager = FileManager.default
        let scratch = try scratchDirectory("codex-run")
        defer { try? manager.removeItem(at: scratch) }
        let inputURL = scratch.appendingPathComponent("stdin")
        let outputURL = scratch.appendingPathComponent("stdout")
        let errorURL = scratch.appendingPathComponent("stderr")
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
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        var env = ProcessInfo.processInfo.environment
        for key in removeEnvironment { env.removeValue(forKey: key) }
        for (key, value) in environment { env[key] = value }
        process.environment = env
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
            throw Failure(
                "process terminated by signal: reason=\(reason) status=\(status) executable=\(executable.path)")
        }
        return RunResult(status: status,
                         stdout: try Data(contentsOf: outputURL),
                         stderr: try Data(contentsOf: errorURL))
    }

    final class Harness {
        let root: URL
        let statusDir: String
        let helper: URL
        let codexLauncher: URL
        private let process: Process
        private let input: FileHandle
        private let output: FileHandle
        private let error: FileHandle
        private var requestCounter = 0
        private var shutDown = false

        init(label: String = "codex-hook") throws {
            root = try CodexTestSupport.scratchDirectory(label)
            statusDir = root.appendingPathComponent("dsh-status-v2").path
            helper = try CodexTestSupport.locateHelper()
            codexLauncher = try TinyShellLauncher.make(named: "codex")
            let process = Process()
            process.executableURL = codexLauncher
            process.arguments = []
            let inputPipe = Pipe()
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            process.standardInput = inputPipe
            process.standardOutput = outputPipe
            process.standardError = errorPipe
            try process.run()
            self.process = process
            self.input = inputPipe.fileHandleForWriting
            self.output = outputPipe.fileHandleForReading
            self.error = errorPipe.fileHandleForReading
        }

        var hostPID: Int32 { process.processIdentifier }

        func shutdown() {
            guard !shutDown else { return }
            shutDown = true
            try? input.close()
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning && Date() < deadline {
                usleep(5_000)
            }
            var forced = false
            if process.isRunning {
                forced = true
                process.terminate()
            }
            process.waitUntilExit()
            if !forced && process.terminationReason != .exit {
                Issue.record("codex test host terminated unexpectedly: reason=\(process.terminationReason) status=\(process.terminationStatus)")
            }
            try? output.close()
            try? error.close()
            try? FileManager.default.removeItem(at: root)
        }

        deinit { shutdown() }

        fileprivate struct Request {
            let input: URL
            let output: URL
            let error: URL
            let status: URL
        }

        private func stageRequest(_ data: Data) throws -> Request {
            requestCounter += 1
            let dir = root.appendingPathComponent("requests", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let id = "\(requestCounter)-\(UUID().uuidString)"
            let inputURL = dir.appendingPathComponent("in-\(id)")
            let outputURL = dir.appendingPathComponent("out-\(id)")
            let errorURL = dir.appendingPathComponent("err-\(id)")
            let statusURL = dir.appendingPathComponent("status-\(id)")
            try data.write(to: inputURL)
            FileManager.default.createFile(atPath: outputURL.path, contents: nil)
            FileManager.default.createFile(atPath: errorURL.path, contents: nil)
            return Request(input: inputURL, output: outputURL, error: errorURL, status: statusURL)
        }

        private func command(for request: Request, statusDir: String, layers: Int) -> String {
            var base = "\(CodexTestSupport.shellQuote(helper.path)) codex-hook"
            for _ in 0..<layers {
                // Keep the intermediate shell alive (do not let it exec the last command).
                base = "/bin/sh -c \(CodexTestSupport.shellQuote(base + "; rc=$?; exit $rc"))"
            }
            let env = "DSHBAR_STATUS_DIR=\(CodexTestSupport.shellQuote(statusDir))"
            let statusTmp = request.status.path + ".tmp"
            return "\(env) \(base) < \(CodexTestSupport.shellQuote(request.input.path)) > \(CodexTestSupport.shellQuote(request.output.path)) 2> \(CodexTestSupport.shellQuote(request.error.path)); rc=$?; printf '%s' \"$rc\" > \(CodexTestSupport.shellQuote(statusTmp)); mv \(CodexTestSupport.shellQuote(statusTmp)) \(CodexTestSupport.shellQuote(request.status.path))"
        }

        private func sendLine(_ line: String) throws {
            let data = Data((line + "\n").utf8)
            try input.write(contentsOf: data)
        }

        private func waitForStatus(_ url: URL, timeout: TimeInterval = 10) throws -> Int32 {
            let deadline = Date().addingTimeInterval(timeout)
            while !FileManager.default.fileExists(atPath: url.path) {
                if !process.isRunning {
                    throw Failure("codex host exited before hook completed: reason=\(process.terminationReason) status=\(process.terminationStatus)")
                }
                if Date() > deadline {
                    throw Failure("timed out waiting for hook request")
                }
                usleep(1_000)
            }
            let text = try String(contentsOf: url, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let status = Int32(text) else { throw Failure("bad status file: \(text)") }
            return status
        }

        private func finish(_ request: Request, statusDir: String) throws -> RunResult {
            let status = try waitForStatus(request.status)
            return RunResult(
                status: status,
                stdout: try Data(contentsOf: request.output),
                stderr: try Data(contentsOf: request.error))
        }

        /// Runs one hook invocation synchronously and returns its status/stdout/stderr.
        func run(_ data: Data, statusDir override: String? = nil, layers: Int = 0) throws -> RunResult {
            let request = try stageRequest(data)
            let target = override ?? statusDir
            let line = command(for: request, statusDir: target, layers: layers)
            try sendLine(line)
            return try finish(request, statusDir: target)
        }

        func send(_ payload: [String: Any], statusDir override: String? = nil,
                  layers: Int = 0) throws -> RunResult {
            try run(try JSONSerialization.data(withJSONObject: payload), statusDir: override, layers: layers)
        }

        /// Runs an explicit shell snippet in the persistent codex host (used to verify an
        /// exec-form command's process ancestry without adding a shell layer).
        func runShellSnippet(_ commandPrefix: String, stdin data: Data,
                             statusDir override: String? = nil) throws -> RunResult {
            let request = try stageRequest(data)
            let target = override ?? statusDir
            let quote = CodexTestSupport.shellQuote
            let statusTmp = request.status.path + ".tmp"
            let env = "DSHBAR_STATUS_DIR=\(quote(target))"
            let line = "\(env) \(commandPrefix) < \(quote(request.input.path)) > \(quote(request.output.path)) 2> \(quote(request.error.path)); rc=$?; printf '%s' \"$rc\" > \(quote(statusTmp)); mv \(quote(statusTmp)) \(quote(request.status.path))"
            try sendLine(line)
            return try finish(request, statusDir: target)
        }

        /// Runs several hook invocations concurrently as direct children of the same
        /// persistent codex host process (no subshell wrapper, so the identity is stable).
        /// Each invocation's real exit status is recorded and returned.
        func runConcurrently(_ inputs: [Data]) throws -> [RunResult] {
            let quote = CodexTestSupport.shellQuote
            let requests = try inputs.map { try stageRequest($0) }
            var pieces: [String] = []
            for (index, request) in requests.enumerated() {
                let env = "DSHBAR_STATUS_DIR=\(quote(statusDir))"
                pieces.append("\(env) \(quote(helper.path)) codex-hook < \(quote(request.input.path)) > \(quote(request.output.path)) 2> \(quote(request.error.path)) & p\(index)=$!")
            }
            for (index, request) in requests.enumerated() {
                let statusTmp = request.status.path + ".tmp"
                pieces.append("wait \"$p\(index)\"; rc=$?; printf '%s' \"$rc\" > \(quote(statusTmp)); mv \(quote(statusTmp)) \(quote(request.status.path))")
            }
            let marker = root.appendingPathComponent("concurrent-done-\(UUID().uuidString)")
            pieces.append("printf 'done' > \(quote(marker.path))")
            try sendLine(pieces.joined(separator: "; "))
            let deadline = Date().addingTimeInterval(15)
            while !FileManager.default.fileExists(atPath: marker.path) {
                if !process.isRunning {
                    throw Failure("codex host exited during concurrent hooks: reason=\(process.terminationReason) status=\(process.terminationStatus)")
                }
                if Date() > deadline { throw Failure("timed out waiting for concurrent hooks") }
                usleep(1_000)
            }
            return try requests.map { try finish($0, statusDir: statusDir) }
        }
    }
}

extension CodexTestSupport.Failure {
    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Self(message) }
    }
}
