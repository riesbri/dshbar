import Darwin
import Foundation
import Testing
@testable import DshBarCore

@Suite
struct HerdrNavigationTests {
    // MARK: - Locator

    @Test func testSocketPathAndExecutableDiscovery() {
        let home = "/Users/example"
        #expect(HerdrNavigationLocator.socketPath(environment: [:], homeDirectory: home)
                == "/Users/example/.config/herdr/herdr.sock")
        #expect(HerdrNavigationLocator.socketPath(
            environment: ["HERDR_SOCKET_PATH": " /tmp/custom.sock "], homeDirectory: home)
                == "/tmp/custom.sock")

        let environment = ["HERDR_BIN_PATH": "/custom/herdr", "PATH": "/a:/b"]
        let candidates = HerdrNavigationLocator.candidateExecutablePaths(
            environment: environment, homeDirectory: home)
        #expect(Array(candidates.prefix(3)) == ["/custom/herdr", "/a/herdr", "/b/herdr"])
        #expect(candidates.contains("/Users/example/.local/bin/herdr"))
        #expect(candidates.contains("/opt/homebrew/bin/herdr"))

        #expect(HerdrNavigationLocator.resolveExecutable(environment: environment,
                                                        homeDirectory: home) {
            $0 == "/b/herdr"
        } == "/b/herdr")
        #expect(HerdrNavigationLocator.resolveExecutable(environment: environment,
                                                        homeDirectory: home) { _ in false } == nil)
    }

    // MARK: - Parsing

    @Test func testPaneListParserIsTolerant() throws {
        let json = """
        {"id":"cli:pane:list","result":{"type":"pane_list","panes":[
          {"pane_id":" w2:p55 ","tab_id":"w2:t55","workspace_id":"w2","unknown":true},
          {"pane_id":"w2:p56","tab_id":"","workspace_id":"w2"},
          {"pane_id":"w2:p55","tab_id":"w2:t55","workspace_id":"w2"},
          {"pane_id":"w2:p57","tab_id":"w2:t57"}
        ]}}
        """
        let panes = try #require(HerdrNavigationParser.panes(from: Data(json.utf8)))
        #expect(panes == [
            HerdrNavigationPane(paneID: "w2:p55", tabID: "w2:t55", workspaceID: "w2"),
            HerdrNavigationPane(paneID: "w2:p57", tabID: "w2:t57", workspaceID: nil),
        ])

        #expect(HerdrNavigationParser.panes(from: Data("not json".utf8)) == nil)
        #expect(HerdrNavigationParser.panes(from: Data(#"{"error":{"message":"nope"}}"#.utf8)) == nil)
        #expect(HerdrNavigationParser.panes(from: Data(#"{"result":{"panes":[]}}"#.utf8)) == [])
    }

    @Test func testProcessInfoParserReadsOnlyPositivePIDsAndChecksPane() throws {
        let json = """
        {"id":"cli:pane:process_info","result":{"type":"pane_process_info","process_info":{
          "pane_id":"w2:p56","shell_pid":86681,"tty":"ttys001",
          "foreground_processes":[
            {"pid":86814,"name":"node","argv":["node","script.js"]},
            {"pid":86813,"name":"dshrs"},
            {"pid":86814,"name":"node"},
            {"pid":0,"name":"bad"},
            {"pid":-3,"name":"bad"}
          ]
        }}}
        """
        let info = try #require(HerdrNavigationParser.processInfo(
            from: Data(json.utf8), expectedPaneID: "w2:p56"))
        #expect(info.paneID == "w2:p56")
        #expect(info.processIDs == [86681, 86813, 86814])

        #expect(HerdrNavigationParser.processInfo(from: Data(json.utf8),
                                                  expectedPaneID: "w2:p55") == nil)
        #expect(HerdrNavigationParser.processInfo(from: Data("not json".utf8)) == nil)
        #expect(HerdrNavigationParser.processInfo(
            from: Data(#"{"error":{"message":"nope"}}"#.utf8)) == nil)
    }

    @Test func testPaneMatcherPrefersExactPIDOverAncestorAndUsesAncestry() throws {
        let paneA = HerdrNavigationPane(paneID: "w2:p53", tabID: "w2:t53", workspaceID: "w2")
        let paneB = HerdrNavigationPane(paneID: "w2:p56", tabID: "w2:t56", workspaceID: "w2")
        let infos: [String: HerdrProcessInfo] = [
            paneA.paneID: HerdrProcessInfo(paneID: paneA.paneID, processIDs: [41]),
            paneB.paneID: HerdrProcessInfo(paneID: paneB.paneID, processIDs: [42]),
        ]
        // Exact 42 in pane B wins even though ancestor 41 matched pane A first.
        #expect(HerdrPaneMatcher.match(pid: 42, ancestry: [42, 41, 1], panes: [paneA, paneB],
                                       processInfos: infos) == paneB)
        // Without an exact match, an ancestor in the foreground group still resolves the pane.
        let ancestorOnly: [String: HerdrProcessInfo] = [
            paneA.paneID: HerdrProcessInfo(paneID: paneA.paneID, processIDs: [20, 21]),
            paneB.paneID: HerdrProcessInfo(paneID: paneB.paneID, processIDs: [99]),
        ]
        #expect(HerdrPaneMatcher.match(pid: 42, ancestry: [42, 41, 20], panes: [paneA, paneB],
                                       processInfos: ancestorOnly) == paneA)
        #expect(HerdrPaneMatcher.match(pid: 42, ancestry: [42], panes: [], processInfos: [:]) == nil)
        #expect(HerdrPaneMatcher.match(pid: 0, ancestry: [0], panes: [paneA],
                                       processInfos: infos) == nil)
    }

    // MARK: - Navigator

    @Test func testNavigatorUsesAgentFocusForMatchedPane() {
        let calls = CallRecorder()
        let runner: HerdrSessionNavigator.CommandRunner = { executable, arguments, environment, timeout in
            calls.append(executable: executable, arguments: arguments,
                         environment: environment, timeout: timeout)
            switch arguments {
            case ["pane", "list"]:
                return Self.result(#"{"result":{"panes":[{"pane_id":"w2:p55","tab_id":"w2:t55","workspace_id":"w2"},{"pane_id":"w2:p56","tab_id":"w2:t56","workspace_id":"w2"},{"pane_id":"w2:p57","tab_id":"w2:t57","workspace_id":"w2"}]}}"#)
            case ["pane", "process-info", "--pane", "w2:p55"]:
                return Self.result(#"{"result":{"process_info":{"pane_id":"w2:p55","foreground_processes":[{"pid":100}]}}}"#)
            case ["pane", "process-info", "--pane", "w2:p56"]:
                return Self.result(#"{"result":{"process_info":{"pane_id":"w2:p56","shell_pid":90,"foreground_processes":[{"pid":42}]}}}"#)
            case ["agent", "focus", "w2:p56"]:
                return Self.result(#"{"result":{"type":"ok"}}"#)
            default:
                return Self.result("{}", exitCode: 1)
            }
        }
        let navigator = HerdrSessionNavigator(
            environment: ["HERDR_SOCKET_PATH": "/tmp/test.sock"], homeDirectory: "/Users/example",
            isExecutable: { $0 == "/Users/example/.local/bin/herdr" },
            socketAvailable: { $0 == "/tmp/test.sock" },
            ancestry: { _ in [42, 41] }, runner: runner)
        let outcome = navigator.focus(pid: 42)
        let expected = HerdrNavigationPane(paneID: "w2:p56", tabID: "w2:t56", workspaceID: "w2")
        #expect(outcome == .focusedPane(expected))
        #expect(calls.arguments == [
            ["pane", "list"],
            ["pane", "process-info", "--pane", "w2:p55"],
            ["pane", "process-info", "--pane", "w2:p56"],
            ["agent", "focus", "w2:p56"],
        ])
        #expect(calls.executables.allSatisfy { $0 == "/Users/example/.local/bin/herdr" })
        #expect(calls.environments.allSatisfy {
            $0["HERDR_SOCKET_PATH"] == "/tmp/test.sock" && $0["HOME"] == "/Users/example"
        })
        #expect(calls.timeouts.allSatisfy { $0 > 0 && $0.isFinite })
    }

    @Test func testNavigatorFallsBackToWorkspaceAndTabFocus() {
        let calls = CallRecorder()
        let runner: HerdrSessionNavigator.CommandRunner = { _, arguments, _, _ in
            calls.append(arguments: arguments)
            switch arguments {
            case ["pane", "list"]:
                return Self.result(#"{"result":{"panes":[{"pane_id":"w2:p56","tab_id":"w2:t56","workspace_id":"w2"}]}}"#)
            case ["pane", "process-info", "--pane", "w2:p56"]:
                return Self.result(#"{"result":{"process_info":{"pane_id":"w2:p56","foreground_processes":[{"pid":42}]}}}"#)
            case ["agent", "focus", "w2:p56"]:
                return Self.result(#"{"error":{"code":"unknown_agent"}}"#, exitCode: 1)
            case ["workspace", "focus", "w2"]:
                return Self.result(#"{"result":{"type":"workspace_info"}}"#)
            case ["tab", "focus", "w2:t56"]:
                return Self.result(#"{"result":{"type":"tab_info"}}"#)
            default:
                return Self.result("{}", exitCode: 1)
            }
        }
        let navigator = HerdrSessionNavigator(
            environment: [:], homeDirectory: "/Users/example",
            isExecutable: { _ in true }, socketAvailable: { _ in true },
            ancestry: { _ in [42] }, runner: runner)
        let outcome = navigator.focus(pid: 42)
        #expect(outcome == .focusedTab(HerdrNavigationPane(
            paneID: "w2:p56", tabID: "w2:t56", workspaceID: "w2")))
        #expect(calls.arguments == [
            ["pane", "list"],
            ["pane", "process-info", "--pane", "w2:p56"],
            ["agent", "focus", "w2:p56"],
            ["workspace", "focus", "w2"],
            ["tab", "focus", "w2:t56"],
        ])
    }

    @Test func testNavigatorUnavailableNoMatchAndFocusFailure() {
        let paneList = #"{"result":{"panes":[{"pane_id":"w2:p56","tab_id":"w2:t56","workspace_id":"w2"}]}}"#
        let processInfo = #"{"result":{"process_info":{"pane_id":"w2:p56","foreground_processes":[{"pid":42}]}}}"#
        let baseRunner: HerdrSessionNavigator.CommandRunner = { _, arguments, _, _ in
            switch arguments {
            case ["pane", "list"]:
                return Self.result(paneList)
            case ["pane", "process-info", "--pane", "w2:p56"]:
                return Self.result(processInfo)
            default:
                return Self.result("{}", exitCode: 1)
            }
        }

        let failed = HerdrSessionNavigator(environment: [:], homeDirectory: "/tmp",
                                           isExecutable: { _ in true },
                                           socketAvailable: { _ in true },
                                           ancestry: { _ in [42] }, runner: baseRunner).focus(pid: 42)
        let expected = HerdrNavigationPane(paneID: "w2:p56", tabID: "w2:t56", workspaceID: "w2")
        #expect(failed == .focusFailed(expected))
        #expect(failed.matchedPane == expected)

        let noMatch = HerdrSessionNavigator(environment: [:], homeDirectory: "/tmp",
                                            isExecutable: { _ in true },
                                            socketAvailable: { _ in true },
                                            ancestry: { _ in [7] }, runner: baseRunner).focus(pid: 7)
        #expect(noMatch == .noMatchingPane)
        #expect(noMatch.matchedPane == nil)

        let count = CallRecorder()
        let offline = HerdrSessionNavigator(
            environment: [:], homeDirectory: "/tmp",
            isExecutable: { _ in true }, socketAvailable: { _ in false },
            ancestry: { _ in [42] }, runner: { _, arguments, _, _ in
                count.append(arguments: arguments)
                return Self.result("{}")
            }).focus(pid: 42)
        #expect(offline == .unavailable)
        #expect(count.arguments.isEmpty)

        let noBinary = HerdrSessionNavigator(environment: [:], homeDirectory: "/tmp",
                                             isExecutable: { _ in false },
                                             socketAvailable: { _ in true },
                                             ancestry: { _ in [42] }, runner: baseRunner).focus(pid: 42)
        #expect(noBinary == .unavailable)

        let listError = HerdrSessionNavigator(
            environment: [:], homeDirectory: "/tmp",
            isExecutable: { _ in true }, socketAvailable: { _ in true },
            ancestry: { _ in [42] }, runner: { _, _, _, _ in Self.result("{}", exitCode: 1) })
            .focus(pid: 42)
        #expect(listError == .unavailable)

        let malformed = HerdrSessionNavigator(
            environment: [:], homeDirectory: "/tmp",
            isExecutable: { _ in true }, socketAvailable: { _ in true },
            ancestry: { _ in [42] }, runner: { _, _, _, _ in Self.result("not json") }).focus(pid: 42)
        #expect(malformed == .unavailable)

        let empty = HerdrSessionNavigator(
            environment: [:], homeDirectory: "/tmp",
            isExecutable: { _ in true }, socketAvailable: { _ in true },
            ancestry: { _ in [42] },
            runner: { _, _, _, _ in Self.result(#"{"result":{"panes":[]}}"#) }).focus(pid: 42)
        #expect(empty == .noMatchingPane)
        #expect(HerdrSessionNavigator(environment: [:], homeDirectory: "/tmp",
                                      isExecutable: { _ in true }, socketAvailable: { _ in true },
                                      runner: { _, _, _, _ in nil }).focus(pid: 0) == .noMatchingPane)
    }

    // MARK: - Process helpers and runner

    @Test func testProcessAncestryAndRunningProcessHelpers() {
        let pid = getpid()
        let chain = ProcessAncestry.chain(from: pid)
        #expect(chain.first == pid)
        if getppid() > 1 {
            #expect(chain.dropFirst().first == Int32(getppid()))
        }
        #expect(ProcessAncestry.chain(from: pid, limit: 1) == [pid])
        #expect(ProcessAncestry.chain(from: 0).isEmpty)
        #expect(ProcessAncestry.chain(from: -1).isEmpty)
        #expect(ProcessAncestry.allPIDs().contains(pid))
        #expect(ProcessAncestry.executablePath(of: pid)?.isEmpty == false)
        #expect(ProcessAncestry.executablePath(of: 0) == nil)
        #expect(ProcessAncestry.parent(of: 0) == nil)
    }

    @Test func testCommandRunnerCapturesOutputExitCodeAndTimesOut() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-herdr-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func script(_ name: String, _ body: String) throws -> String {
            let url = directory.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }
        let success = try script("success", "#!/bin/sh\nprintf 'ok'\nexit 0\n")
        let result = try #require(HerdrCommandRunner.run(
            executable: success, arguments: [], environment: [:], timeout: 1))
        #expect(result.exitCode == 0)
        #expect(String(data: result.stdout, encoding: .utf8) == "ok")

        let failure = try script("failure", "#!/bin/sh\nprintf 'bad'\nexit 3\n")
        let failed = try #require(HerdrCommandRunner.run(
            executable: failure, arguments: [], environment: [:], timeout: 1))
        #expect(failed.exitCode == 3)
        #expect(String(data: failed.stdout, encoding: .utf8) == "bad")

        let slow = try script("slow", "#!/bin/sh\nexec sleep 5\n")
        let started = Snapshot.monotonicMilliseconds()
        #expect(HerdrCommandRunner.run(executable: slow, arguments: [], environment: [:],
                                       timeout: 0.15) == nil)
        #expect(Snapshot.monotonicMilliseconds() &- started < 2_000)
        #expect(HerdrCommandRunner.run(executable: directory.appendingPathComponent("missing").path,
                                       arguments: [], environment: [:], timeout: 1) == nil)

        // Oversized output is rejected and the child group is terminated promptly.
        let huge = try script("huge", """
        #!/bin/sh
        i=0
        while [ $i -lt 100 ]; do printf '0123456789abcdefghijklmnopqrstuvwxyz'; i=$((i+1)); done
        """)
        let hugeStarted = Snapshot.monotonicMilliseconds()
        #expect(HerdrCommandRunner.run(executable: huge, arguments: [], environment: [:],
                                       timeout: 2, maximumOutputBytes: 64) == nil)
        #expect(Snapshot.monotonicMilliseconds() &- hugeStarted < 1_500)

        // A descendant that inherits stdout must not block the read until the deadline.
        let descendant = try script("descendant", """
        #!/bin/sh
        ( sleep 5 ) &
        printf 'ok'
        exit 0
        """)
        let descendantStarted = Snapshot.monotonicMilliseconds()
        #expect(HerdrCommandRunner.run(executable: descendant, arguments: [], environment: [:],
                                       timeout: 2) == nil)
        #expect(Snapshot.monotonicMilliseconds() &- descendantStarted < 1_500)
    }

    // MARK: - Helpers

    private static func result(_ json: String, exitCode: Int32 = 0) -> HerdrCommandResult {
        HerdrCommandResult(exitCode: exitCode, stdout: Data(json.utf8))
    }

    private final class CallRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storedArguments: [[String]] = []
        private var storedExecutables: [String] = []
        private var storedEnvironments: [[String: String]] = []
        private var storedTimeouts: [TimeInterval] = []

        var arguments: [[String]] {
            lock.lock(); defer { lock.unlock() }
            return storedArguments
        }
        var executables: [String] {
            lock.lock(); defer { lock.unlock() }
            return storedExecutables
        }
        var environments: [[String: String]] {
            lock.lock(); defer { lock.unlock() }
            return storedEnvironments
        }
        var timeouts: [TimeInterval] {
            lock.lock(); defer { lock.unlock() }
            return storedTimeouts
        }

        func append(arguments: [String]) {
            lock.lock(); defer { lock.unlock() }
            storedArguments.append(arguments)
        }

        func append(executable: String, arguments: [String],
                    environment: [String: String], timeout: TimeInterval) {
            lock.lock(); defer { lock.unlock() }
            storedArguments.append(arguments)
            storedExecutables.append(executable)
            storedEnvironments.append(environment)
            storedTimeouts.append(timeout)
        }
    }
}
