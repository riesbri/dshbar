import CryptoKit
import Darwin
import Foundation
import Testing
@testable import DshBarCore

/// Tiny compiled C launcher used to act as a fake host process (`codex`/`claude`) in hook
/// tests. Platform binaries such as `/bin/bash` must never be copied or re-signed as fake
/// hosts: copies die with SIGSEGV on some CI runners. The launcher stays alive under the
/// requested basename, reads shell command lines from stdin (`codex` mode) or runs one
/// `-c <script>` (`claude` mode), and forks `/bin/sh -c ...` children so hooks still see
/// the launcher as an ancestor process with basename `codex`/`claude`.
enum TinyShellLauncher {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static let lock = NSLock()
    private static var cached: [String: URL] = [:]

    private static let source = """
    #include <errno.h>
    #include <fcntl.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/types.h>
    #include <sys/wait.h>
    #include <unistd.h>

    static int run_shell(const char *script, int detach_stdin) {
        pid_t child = fork();
        if (child < 0) return 127;
        if (child == 0) {
            if (detach_stdin) {
                int devnull = open("/dev/null", O_RDONLY);
                if (devnull >= 0) {
                    dup2(devnull, STDIN_FILENO);
                    close(devnull);
                }
            }
            execl("/bin/sh", "sh", "-c", script, (char *)NULL);
            _exit(127);
        }
        int status = 0;
        while (waitpid(child, &status, 0) < 0) {
            if (errno != EINTR) return 127;
        }
        if (WIFEXITED(status)) return WEXITSTATUS(status);
        if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
        return 127;
    }

    int main(int argc, char **argv) {
        if (argc == 3 && strcmp(argv[1], "-c") == 0) {
            return run_shell(argv[2], 0);
        }
        if (argc != 1) {
            fprintf(stderr, "usage: %s [-c script]\\n", argv[0]);
            return 2;
        }
        char *line = NULL;
        size_t capacity = 0;
        ssize_t length;
        while ((length = getline(&line, &capacity, stdin)) >= 0) {
            while (length > 0 && (line[length - 1] == '\\n' || line[length - 1] == '\\r')) {
                line[--length] = '\\0';
            }
            if (length == 0) continue;
            (void)run_shell(line, 1);
        }
        free(line);
        return 0;
    }
    """

    /// Returns the cached executable named `name` (e.g. "codex"), compiling it on first use.
    static func make(named name: String) throws -> URL {
        guard !name.isEmpty, name.unicodeScalars.allSatisfy({
            let value = $0.value
            return (0x30...0x39).contains(value) || (0x41...0x5A).contains(value)
                || (0x61...0x7A).contains(value) || value == 0x2D || value == 0x5F
        }) else {
            throw Failure("invalid launcher name: \(name)")
        }
        lock.lock()
        defer { lock.unlock() }
        if let existing = cached[name], FileManager.default.isExecutableFile(atPath: existing.path) {
            return existing
        }
        let digest = SHA256.hash(data: Data(source.utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-tiny-shell-\(getuid())-\(digest)", isDirectory: true)
        let manager = FileManager.default
        if !manager.fileExists(atPath: directory.path) {
            try manager.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        let binary = directory.appendingPathComponent(name)
        if manager.isExecutableFile(atPath: binary.path) {
            cached[name] = binary
            return binary
        }
        let sourceURL = directory.appendingPathComponent("launcher.c")
        try Data(source.utf8).write(to: sourceURL)
        let temporary = directory.appendingPathComponent(".\(name)-\(UUID().uuidString).tmp")
        defer { try? manager.removeItem(at: temporary) }
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compile.arguments = [
            "clang", "-O2", "-Wall", "-Wextra", "-o", temporary.path, sourceURL.path,
        ]
        let errorPipe = Pipe()
        compile.standardError = errorPipe
        compile.standardOutput = FileHandle.nullDevice
        try compile.run()
        compile.waitUntilExit()
        let stderr = errorPipe.fileHandleForReading.readDataToEndOfFile()
        guard compile.terminationReason == .exit, compile.terminationStatus == 0 else {
            throw Failure("compiling tiny shell launcher failed: reason=\(compile.terminationReason) status=\(compile.terminationStatus) stderr=\(String(decoding: stderr, as: UTF8.self))")
        }
        guard chmod(temporary.path, 0o755) == 0 else {
            throw Failure("chmod failed for tiny shell launcher: \(temporary.path)")
        }
        guard rename(temporary.path, binary.path) == 0 else {
            throw Failure("rename failed for tiny shell launcher: \(binary.path) errno=\(errno)")
        }
        guard manager.isExecutableFile(atPath: binary.path) else {
            throw Failure("tiny shell launcher is not executable: \(binary.path)")
        }
        cached[name] = binary
        return binary
    }
}
