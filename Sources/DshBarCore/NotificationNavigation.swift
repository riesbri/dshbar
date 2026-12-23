import Foundation

/// Decides whether a notification response opens a snapshot, independent of UserNotifications.
public enum NotificationClickPolicy {
    /// Only the notification's default click action opens a session; dismissals and missing or
    /// blank snapshot identifiers are ignored.
    public static func targetSnapshotID(isDefaultAction: Bool, rawSnapshotID: String?) -> String? {
        guard isDefaultAction, let rawSnapshotID else { return nil }
        let trimmed = rawSnapshotID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public enum NotificationTargetResolution: Equatable, Sendable {
    case focus(String)
    case pending(String)
    case none
}

/// Resolves a clicked notification against the live snapshot list, including clicks that
/// relaunch DshBar before the first directory scan completes.
public enum NotificationTargetPolicy {
    public static func openTarget(snapshotID: String,
                                  liveSessions: [Snapshot],
                                  hasReceivedSnapshots: Bool) -> NotificationTargetResolution {
        guard let target = clean(snapshotID) else { return .none }
        if liveSessions.contains(where: { $0.id == target }) { return .focus(target) }
        return hasReceivedSnapshots ? .none : .pending(target)
    }

    public static func resolvedPending(targetID: String, liveSessions: [Snapshot]) -> String? {
        guard let target = clean(targetID),
              liveSessions.contains(where: { $0.id == target }) else { return nil }
        return target
    }

    private static func clean(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
