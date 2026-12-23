import Foundation
import Testing
@testable import DshBarCore

@Suite
struct KeyboardFocusTests {
    @Test func testCyclingWrapsAcrossTwoAndFiveSessions() throws {
        let two = try ["a", "b"].map { try session($0) }
        #expect(SessionCycler.cycle(currentID: "a", sessions: two, direction: .next).id == "b")
        #expect(SessionCycler.cycle(currentID: "b", sessions: two, direction: .next).id == "a")
        #expect(SessionCycler.cycle(currentID: "a", sessions: two, direction: .previous).id == "b")
        #expect(SessionCycler.cycle(currentID: "b", sessions: two, direction: .previous).id == "a")
        #expect(SessionCycler.cycle(currentID: nil, sessions: two, direction: .next).id == "a")
        #expect(SessionCycler.cycle(currentID: nil, sessions: two, direction: .previous).id == "b")

        let five = try (0..<5).map { try session("s\($0)") }
        #expect(SessionCycler.cycle(currentID: "s0", sessions: five, direction: .next).id == "s1")
        #expect(SessionCycler.cycle(currentID: "s2", sessions: five, direction: .next).id == "s3")
        #expect(SessionCycler.cycle(currentID: "s4", sessions: five, direction: .next).id == "s0")
        #expect(SessionCycler.cycle(currentID: "s0", sessions: five, direction: .previous).id == "s4")
        #expect(SessionCycler.cycle(currentID: "s3", sessions: five, direction: .previous).id == "s2")
        #expect(SessionCycler.cycle(currentID: "stale", sessions: five, direction: .next).id == "s0")
        #expect(SessionCycler.cycle(currentID: "stale", sessions: five, direction: .previous).id == "s4")

        // Walking next five times returns to the starting point.
        var current: String? = "s0"
        var visited: [String] = []
        for _ in 0..<5 {
            let result = SessionCycler.cycle(currentID: current, sessions: five, direction: .next)
            #expect(result.changed)
            current = result.id
            visited.append(result.id ?? "")
        }
        #expect(visited == ["s1", "s2", "s3", "s4", "s0"])
    }

    @Test func testSingleSessionCyclingIsNoOp() throws {
        let one = [try session("only")]
        let fromCurrent = SessionCycler.cycle(currentID: "only", sessions: one, direction: .next)
        #expect(!fromCurrent.changed)
        #expect(fromCurrent.id == "only")
        let fromNil = SessionCycler.cycle(currentID: nil, sessions: one, direction: .previous)
        #expect(!fromNil.changed)
        #expect(fromNil.id == nil)
        let fromStale = SessionCycler.cycle(currentID: "ghost", sessions: one, direction: .next)
        #expect(!fromStale.changed)
        #expect(fromStale.id == "ghost")
        let empty = SessionCycler.cycle(currentID: nil, sessions: [], direction: .next)
        #expect(!empty.changed)
        #expect(empty.id == nil)
    }

    @Test func testCyclingFeedsManualSelectionAndAutomaticRestores() throws {
        var selection = SessionSelection(attentionWindowMs: 8_000, startUptimeMs: 0)
        let sessions = try ["a", "b", "c"].map { try session($0) }
        #expect(selection.update(sessions, now: 100)?.id == "a")
        #expect(selection.manualID == nil)

        let next = SessionCycler.cycle(currentID: selection.manualID ?? selection.currentID,
                                       sessions: sessions, direction: .next)
        #expect(next.changed)
        #expect(next.id == "b")
        selection.select(next.id)
        #expect(selection.manualID == "b")
        #expect(selection.update(sessions, now: 200)?.id == "b")

        let previous = SessionCycler.cycle(currentID: selection.manualID ?? selection.currentID,
                                           sessions: sessions, direction: .previous)
        #expect(previous.id == "a")
        selection.select(previous.id)
        #expect(selection.update(sessions, now: 300)?.id == "a")
        #expect(selection.manualID == "a")

        // The existing Automatic control calls select(nil) and revives automatic selection.
        selection.select(nil)
        #expect(selection.manualID == nil)
        #expect(selection.update(sessions, now: 400)?.id == "a")
    }

    @Test func testHotKeyShortcutAndStatusPresentation() {
        let shortcut = HotKeyShortcut.default
        #expect(shortcut.displayString == "⌃⌥⌘D")
        #expect(shortcut.keyCode == 0x02)
        #expect(shortcut.modifiers == [.control, .option, .command])
        #expect(HotKeyShortcut(keyCode: 0, key: "K", modifiers: [.shift, .option])
                .displayString == "⌥⇧K")
        #expect(HotKeyShortcut(keyCode: 0, key: "X", modifiers: []).displayString == "X")

        let registered = HotKeyStatus.registered
        let help = registered.helpText()
        #expect(help.contains("⌃⌥⌘D"))
        #expect(help.contains("any app"))
        #expect(help.contains("without taking focus"))
        #expect(help.contains("visibility only"))
        #expect(help.contains("Click the status item or inside the popover"))
        #expect(help.contains("←/→"))
        #expect(help.contains("Esc"))
        #expect(HotKeyStatus.clickToFocusHelp.contains("focus DshBar"))
        #expect(registered.failureNotice == nil)
        #expect(HotKeyStatus.unregistered.failureNotice == nil)
        #expect(HotKeyStatus.unregistered.helpText().contains("not registered"))
        #expect(HotKeyStatus.unregistered.helpText().contains("Click the status item"))

        let failed = HotKeyStatus.failed("already in use\nby another app")
        #expect(failed.helpText().contains("unavailable"))
        #expect(failed.helpText().contains("already in use by another app"))
        #expect(!failed.helpText().contains("\n"))
        #expect(failed.failureNotice?.contains("Global hotkey unavailable") == true)
        #expect(failed.failureNotice?.contains("\n") == false)
    }

    // MARK: - Helpers

    private func session(_ id: String, state: String = "generating",
                         observed: UInt64 = 1_000) throws -> Snapshot {
        let object: [String: Any] = [
            "version": 2, "instance_id": id, "pid": 41,
            "process_start_sec": 11, "process_start_usec": 1,
            "revision": 1, "observed_uptime_ms": observed, "state": state,
        ]
        return try JSONDecoder().decode(Snapshot.self,
                                        from: JSONSerialization.data(withJSONObject: object))
    }
}
