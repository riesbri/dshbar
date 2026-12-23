import Foundation
import Testing
@testable import DshBarCore

enum TripwireFailure: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case .message(let message): return message
        }
    }
}

enum TripwireSupport {
    /// Repository root found by walking up from this test source (`#filePath`).
    static func repoRoot(file: StaticString = #filePath) throws -> URL {
        var url = URL(fileURLWithPath: "\(file)").deletingLastPathComponent()
        let manager = FileManager.default
        while true {
            if manager.fileExists(atPath: url.appendingPathComponent("Package.swift").path),
               manager.fileExists(atPath: url.appendingPathComponent("Sources").path) {
                return url
            }
            let parent = url.deletingLastPathComponent()
            guard parent.path != url.path else {
                throw TripwireFailure.message("Could not locate repository root from \(file)")
            }
            url = parent
        }
    }
}

@Suite
struct TripwireTests {
    private struct NetworkingRule {
        let name: String
        let pattern: String
    }

    /// Deliberate exceptions to the no-network guard, keyed by path relative to `Sources/` and
    /// listing the exact rule names allowed in that file.
    ///
    /// Keep this empty unless an opt-in feature is deliberately approved. The single approved
    /// exception is the opt-in update check from #26 (default off; one GET to the GitHub latest
    /// release endpoint when the user enables the preference):
    ///
    ///     "DshBar/UpdateCheck.swift": ["URLSession", "URLRequest"],
    ///
    /// `URLRequest` is the type in the delegate signature that refuses HTTP redirects.
    /// Never add an existing file or a broad rule name here to silence the guard.
    private static let networkingAllowlist: [String: Set<String>] = [
        "DshBar/UpdateCheck.swift": ["URLSession", "URLRequest"],
    ]

    /// Networking APIs and frameworks denied throughout `Sources/`. Existing Darwin file
    /// descriptor and dispatch IPC calls (open/read/write/close, DispatchSource, etc.) are
    /// intentionally not matched; sockets and network clients are.
    ///
    /// The scan masks Swift comments and string literal contents first (preserving newlines),
    /// so naming a networking API in a comment or a static string does not false-trip.
    /// Documented accepted blind spots (this is a regression tripwire, not a sandbox):
    /// - Network access delegated to another executable or shell, e.g. Process spawning
    ///   `/usr/bin/curl`, `ssh`, `git`, or `nc`, is not matched.
    /// - Dynamically resolved symbols (`dlsym`, `NSClassFromString`, reflection) and code in
    ///   third-party dependencies are not scanned; only Swift files under `Sources/` are.
    /// - String interpolations are masked with their enclosing string literal, so an API name
    ///   assembled inside `\(...)` is not seen.
    /// - The allowlist above stays empty/narrow: any exemption must name one file and exact
    ///   rule names, never a broad pattern or an existing file. Reviewers must still inspect
    ///   process-spawning and dynamic-symbol changes manually.
    private static let networkingRules: [NetworkingRule] = [
        NetworkingRule(name: "URLSession", pattern: #"\b(?:NS)?URLSession[A-Za-z0-9_]*\b"#),
        NetworkingRule(name: "URLRequest",
                       pattern: #"\b(?:NS)?URL(?:Request|Response|Protocol|Credential|CredentialStorage|ProtectionSpace|Cache|Download|Connection)[A-Za-z0-9_]*\b"#),
        NetworkingRule(name: "Network",
                       pattern: #"\bimport\s+Network(?:Extension)?\b|\bNW[A-Z][A-Za-z0-9_]*\b|\bnw_[a-z0-9_]+\b"#),
        NetworkingRule(name: "CFNetwork",
                       pattern: #"\bCF(?:Network|Socket|Host|Stream|HTTP|ReadStream|WriteStream|URLSession)[A-Za-z0-9_]*\b"#),
        NetworkingRule(name: "SystemConfiguration network",
                       pattern: #"\bSCNetwork[A-Za-z0-9_]*\b"#),
        NetworkingRule(name: "socket",
                       pattern: #"\b(?:socket|socketpair|connect|bind|listen|accept|accept4|send|sendto|sendmsg|recv|recvfrom|recvmsg|getaddrinfo|freeaddrinfo|gethostbyname|gethostbyaddr|getnameinfo|setsockopt|getsockopt|shutdown)\s*\("#),
    ]

    @Test func testSourcesContainNoNetworkingAPIsOutsideAllowlist() throws {
        let root = try TripwireSupport.repoRoot()
        let sources = root.appendingPathComponent("Sources", isDirectory: true)
        let manager = FileManager.default

        for (path, allowed) in Self.networkingAllowlist {
            let file = sources.appendingPathComponent(path)
            #expect(manager.fileExists(atPath: file.path),
                    "Networking allowlist names a missing source file: \(path)")
            let validNames = Set(Self.networkingRules.map(\.name))
            #expect(allowed.isSubset(of: validNames),
                    "Networking allowlist for \(path) names an unknown rule: \(allowed.subtracting(validNames).sorted())")
        }

        let files = try Self.files(under: sources)
        #expect(!files.isEmpty, "Expected Swift source files under \(sources.path)")
        let sourcesPrefix = sources.path.hasSuffix("/") ? sources.path : sources.path + "/"
        var violations: [String] = []
        for file in files {
            let relative = file.path.hasPrefix(sourcesPrefix)
                ? String(file.path.dropFirst(sourcesPrefix.count)) : file.path
            let source = try String(contentsOf: file, encoding: .utf8)
            violations.append(contentsOf: try Self.networkingViolations(
                in: source, relativePath: relative, allowlist: Self.networkingAllowlist))
        }
        #expect(violations.isEmpty,
                "Networking APIs found under Sources/ outside the explicit allowlist:\n\(violations.joined(separator: "\n"))")
    }

    @Test func testNetworkGuardRecognisesRepresentativeAPIs() throws {
        let forbidden = [
            "let session = URLSession.shared",
            "func open() async throws -> Data { try await URLSession.shared.data(from: url).0 }",
            "import Network\nlet connection = NWConnection(host: host, port: port, using: .tcp)",
            "import CFNetwork\nlet socket = CFSocketCreate(nil, AF_INET, SOCK_STREAM, 0, nil, nil)",
            "let fd = socket(AF_INET, SOCK_STREAM, 0)",
            "connect(fd, address, length)",
            "let task = NSURLSessionDataTask()",
        ]
        for sample in forbidden {
            let violations = try Self.networkingViolations(
                in: sample, relativePath: "Sample.swift", allowlist: [:])
            #expect(!violations.isEmpty, "Guard failed to detect: \(sample)")
        }
        let allowed = [
            "let url = URL(fileURLWithPath: \"/tmp/example\")",
            "let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW)",
            "let timer = DispatchSource.makeTimerSource(queue: queue)",
            "Darwin.read(fd, buffer, count)",
        ]
        for sample in allowed {
            let violations = try Self.networkingViolations(
                in: sample, relativePath: "Sample.swift", allowlist: [:])
            #expect(violations.isEmpty, "Guard false-positived on allowed code: \(sample) -> \(violations)")
        }
        let exempt = try Self.networkingViolations(
            in: forbidden[0], relativePath: "DshBar/UpdateCheck.swift",
            allowlist: ["DshBar/UpdateCheck.swift": ["URLSession"]])
        #expect(exempt.isEmpty, "Allowlist entry did not exempt its file/rule")

        // Comments and string literal contents are masked before matching; real code beside
        // them is still detected. This pins the comment/string stripping behavior while the
        // process-spawned and dynamic-symbol blind spots remain explicitly documented above.
        let decoys = [
            "// let session = URLSession.shared",
            "/* import Network\nlet connection = NWConnection(host: host, port: port, using: .tcp) */",
            "let label = \"URLSession.shared socket(AF_INET, SOCK_STREAM, 0)\"",
            "let text = \"\"\"\nURLSession.shared\nlet fd = socket(AF_INET, SOCK_STREAM, 0)\n\"\"\"",
            "let raw = #\"URLSession.shared\"#",
            "/* outer /* URLSession.shared */ import Network */",
        ]
        for sample in decoys {
            let violations = try Self.networkingViolations(
                in: sample, relativePath: "Sample.swift", allowlist: [:])
            #expect(violations.isEmpty, "Guard false-positived on comment/string: \(sample) -> \(violations)")
        }
        let mixed = "let label = \"URLSession\"\nlet session = URLSession.shared\n// URLSession"
        let mixedViolations = try Self.networkingViolations(
            in: mixed, relativePath: "Sample.swift", allowlist: [:])
        #expect(mixedViolations.count == 1 && mixedViolations[0].contains(":2:"),
                "Expected only the real URLSession code on line 2, got: \(mixedViolations)")
    }

    @Test func testRecordSizeCapAtSwiftPublishBoundary() throws {
        #expect(StatusDirectory.maxBytes == 4_096)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-bounds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StatusStore(path: root.appendingPathComponent("dsh-status-v2").path)
        try store.publish([UInt8](repeating: 0x20, count: 4_096), as: "edge.json")
        #expect(throws: StatusStore.Failure.size) {
            try store.publish([UInt8](repeating: 0x20, count: 4_097), as: "over.json")
        }
        #expect(throws: StatusStore.Failure.size) {
            try store.publish([], as: "empty.json")
        }
        // The plugin side has matching boundary tripwires at its writer serialization boundary
        // and the helper stdin boundary in plugin/test/writer.test.js, plus text byte caps in
        // plugin/test/tracker.test.js.
    }

    /// Replaces Swift comments and string literal contents with spaces while preserving line
    /// breaks so reported line numbers still match the original source. Supports line comments,
    /// nested block comments, multiline strings, and raw strings (with one or more `#`).
    private static func strippingCommentsAndStrings(_ source: String) -> String {
        let characters = Array(source)
        var result = ""
        result.reserveCapacity(characters.count)
        var index = 0

        func mask(_ character: Character) {
            result.append(character == "\n" ? "\n" : " ")
        }
        func maskTokens(_ count: Int) {
            for _ in 0..<count where index < characters.count {
                mask(characters[index])
                index += 1
            }
        }

        while index < characters.count {
            let character = characters[index]

            // Line comment.
            if character == "/", index + 1 < characters.count, characters[index + 1] == "/" {
                while index < characters.count, characters[index] != "\n" {
                    mask(characters[index])
                    index += 1
                }
                continue
            }

            // Block comment; Swift block comments nest.
            if character == "/", index + 1 < characters.count, characters[index + 1] == "*" {
                var depth = 1
                mask("/")
                mask("*")
                index += 2
                while index < characters.count, depth > 0 {
                    if characters[index] == "/", index + 1 < characters.count,
                       characters[index + 1] == "*" {
                        mask("/")
                        mask("*")
                        index += 2
                        depth += 1
                    } else if characters[index] == "*", index + 1 < characters.count,
                              characters[index + 1] == "/" {
                        mask("*")
                        mask("/")
                        index += 2
                        depth -= 1
                    } else {
                        mask(characters[index])
                        index += 1
                    }
                }
                continue
            }

            // Raw string: one or more `#` hashes directly before a quote.
            if character == "#" {
                var hashEnd = index
                while hashEnd < characters.count, characters[hashEnd] == "#" { hashEnd += 1 }
                if hashEnd < characters.count, characters[hashEnd] == "\"" {
                    let hashCount = hashEnd - index
                    let multiline = hashEnd + 2 < characters.count
                        && characters[hashEnd + 1] == "\"" && characters[hashEnd + 2] == "\""
                    let quoteCount = multiline ? 3 : 1
                    maskTokens(hashCount + quoteCount)
                    while index < characters.count {
                        if characters[index] == "\\" {
                            // A raw-string escape is `\` + the same number of `#` + a character.
                            var probe = index + 1
                            var hashes = 0
                            while probe < characters.count, characters[probe] == "#", hashes < hashCount {
                                probe += 1
                                hashes += 1
                            }
                            if hashes == hashCount, probe < characters.count,
                               characters[probe] != "#" {
                                maskTokens(probe - index + 1)
                            } else {
                                mask(characters[index])
                                index += 1
                            }
                            continue
                        }
                        if multiline {
                            if index + 2 < characters.count,
                               characters[index] == "\"", characters[index + 1] == "\"",
                               characters[index + 2] == "\"" {
                                var after = index + 3
                                var matched = 0
                                while after < characters.count, characters[after] == "#",
                                      matched < hashCount {
                                    after += 1
                                    matched += 1
                                }
                                if matched == hashCount {
                                    maskTokens(3 + hashCount)
                                    break
                                }
                            }
                        } else if characters[index] == "\"" {
                            var after = index + 1
                            var matched = 0
                            while after < characters.count, characters[after] == "#",
                                  matched < hashCount {
                                after += 1
                                matched += 1
                            }
                            if matched == hashCount {
                                maskTokens(1 + hashCount)
                                break
                            }
                        }
                        mask(characters[index])
                        index += 1
                    }
                    continue
                }
            }

            // Ordinary or multiline string.
            if character == "\"" {
                let multiline = index + 2 < characters.count
                    && characters[index + 1] == "\"" && characters[index + 2] == "\""
                maskTokens(multiline ? 3 : 1)
                while index < characters.count {
                    if characters[index] == "\\" {
                        mask(characters[index])
                        index += 1
                        if index < characters.count {
                            mask(characters[index])
                            index += 1
                        }
                        continue
                    }
                    if multiline {
                        if index + 2 < characters.count,
                           characters[index] == "\"", characters[index + 1] == "\"",
                           characters[index + 2] == "\"" {
                            maskTokens(3)
                            break
                        }
                    } else if characters[index] == "\"" {
                        maskTokens(1)
                        break
                    }
                    mask(characters[index])
                    index += 1
                }
                continue
            }

            result.append(character)
            index += 1
        }
        return result
    }

    private static func files(under directory: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw TripwireFailure.message("Could not enumerate \(directory.path)")
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true { files.append(url) }
        }
        return files.sorted { $0.path < $1.path }
    }

    private static func networkingViolations(in source: String, relativePath: String,
                                             allowlist: [String: Set<String>]) throws -> [String] {
        let scannable = strippingCommentsAndStrings(source)
        let ns = scannable as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var violations: [String] = []
        for rule in networkingRules {
            if allowlist[relativePath]?.contains(rule.name) == true { continue }
            let regex = try NSRegularExpression(pattern: rule.pattern)
            for match in regex.matches(in: scannable, range: fullRange) {
                let line = 1 + ns.substring(to: match.range.location).filter { $0 == "\n" }.count
                let token = ns.substring(with: match.range)
                violations.append("\(relativePath):\(line): \(rule.name) matched `\(token)`")
            }
        }
        return violations
    }
}
