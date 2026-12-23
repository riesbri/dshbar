import Darwin
import Foundation
import Testing
@testable import DshBarCore

enum ClaudeTestSupport {
    struct RunResult {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func repoRoot() throws -> URL {
        try TripwireSupport.repoRoot()
    }

    static func locateHelper() throws -> URL {
        let manager = FileManager.default
        if let configured = ProcessInfo.processInfo.environment["DSHBAR_STATUS_WRITER"], !configured.isEmpty {
            let url = URL(fileURLWithPath: configured).resolvingSymlinksInPath()
            guard manager.isExecutableFile(atPath: url.path) else {
                throw Failure("DSHBAR_STATUS_WRITER is not executable: \(configured)")
            }
            return url
        }
        let root = try repoRoot()
        for candidate in [root.appendingPathComponent(".build/debug/dshbar-status-writer"),
                          root.appendingPathComponent(".build/out/Products/Debug/dshbar-status-writer"),
                          root.appendingPathComponent(".build/DshBar.app/Contents/Helpers/dshbar-status-writer")] {
            let resolved = candidate.resolvingSymlinksInPath()
            if manager.isExecutableFile(atPath: resolved.path) { return resolved }
        }
        throw Failure("dshbar-status-writer is not built; run swift build --product dshbar-status-writer")
    }

    static func scratchDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    static func runProcess(executable: URL, arguments: [String], stdin: Data = Data(),
                           environment: [String: String] = [:], removeEnvironment: [String] = [],
                           currentDirectory: URL? = nil) throws -> RunResult {
        let manager = FileManager.default
        let scratch = try scratchDirectory("run")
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
        try? input.close()
        try? output.close()
        try? error.close()
        return RunResult(status: process.terminationStatus,
                         stdout: try Data(contentsOf: outputURL),
                         stderr: try Data(contentsOf: errorURL))
    }

    static func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("data is not a JSON object")
        }
        return object
    }

    static func jsonData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    static func rawMonotonicMilliseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
    }

    static func fileMode(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }
}
