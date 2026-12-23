import Foundation
import Testing
@testable import DshBarCore

@Suite
struct NotificationNavigationTests {
    @Test func testClickPolicyOpensOnlyDefaultActionWithSnapshot() {
        #expect(NotificationClickPolicy.targetSnapshotID(
            isDefaultAction: true, rawSnapshotID: "41-11-1-abc") == "41-11-1-abc")
        #expect(NotificationClickPolicy.targetSnapshotID(
            isDefaultAction: true, rawSnapshotID: " 41-11-1-abc ") == "41-11-1-abc")
        #expect(NotificationClickPolicy.targetSnapshotID(
            isDefaultAction: false, rawSnapshotID: "41-11-1-abc") == nil)
        #expect(NotificationClickPolicy.targetSnapshotID(
            isDefaultAction: true, rawSnapshotID: nil) == nil)
        #expect(NotificationClickPolicy.targetSnapshotID(
            isDefaultAction: true, rawSnapshotID: "") == nil)
        #expect(NotificationClickPolicy.targetSnapshotID(
            isDefaultAction: true, rawSnapshotID: "   ") == nil)
        #expect(NotificationClickPolicy.targetSnapshotID(
            isDefaultAction: false, rawSnapshotID: nil) == nil)
    }

    @Test func testTargetPolicyFocusesLiveSessionOrQueuesBeforeFirstScan() throws {
        let live = try makeSnapshot(id: "live", pid: 41)
        let other = try makeSnapshot(id: "other", pid: 42)

        #expect(NotificationTargetPolicy.openTarget(snapshotID: "live",
                                                    liveSessions: [live, other],
                                                    hasReceivedSnapshots: true) == .focus("live"))
        #expect(NotificationTargetPolicy.openTarget(snapshotID: " live ",
                                                    liveSessions: [live, other],
                                                    hasReceivedSnapshots: true) == .focus("live"))
        // Before the initial scan a click can be queued; once scanned, a missing session is gone.
        #expect(NotificationTargetPolicy.openTarget(snapshotID: "pending",
                                                    liveSessions: [],
                                                    hasReceivedSnapshots: false) == .pending("pending"))
        #expect(NotificationTargetPolicy.openTarget(snapshotID: "missing",
                                                    liveSessions: [live],
                                                    hasReceivedSnapshots: true) == .none)
        #expect(NotificationTargetPolicy.openTarget(snapshotID: "missing",
                                                    liveSessions: [live],
                                                    hasReceivedSnapshots: false) == .pending("missing"))
        #expect(NotificationTargetPolicy.openTarget(snapshotID: "  ",
                                                    liveSessions: [live],
                                                    hasReceivedSnapshots: false) == .none)
    }

    @Test func testPendingTargetResolvesOnlyWhenSessionIsLive() throws {
        let live = try makeSnapshot(id: "live", pid: 41)
        #expect(NotificationTargetPolicy.resolvedPending(targetID: "live",
                                                         liveSessions: [live]) == "live")
        #expect(NotificationTargetPolicy.resolvedPending(targetID: " live ",
                                                         liveSessions: [live]) == "live")
        #expect(NotificationTargetPolicy.resolvedPending(targetID: "gone",
                                                         liveSessions: [live]) == nil)
        #expect(NotificationTargetPolicy.resolvedPending(targetID: "",
                                                         liveSessions: [live]) == nil)
    }

    private func makeSnapshot(id: String, pid: Int32) throws -> Snapshot {
        let object: [String: Any] = [
            "version": 2, "instance_id": id, "pid": pid,
            "process_start_sec": 11, "process_start_usec": 1,
            "revision": 1, "observed_uptime_ms": 1_000, "state": "ready",
        ]
        return try JSONDecoder().decode(Snapshot.self,
                                        from: JSONSerialization.data(withJSONObject: object))
    }
}
