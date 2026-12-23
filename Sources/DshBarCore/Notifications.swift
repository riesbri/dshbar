import Foundation

extension CompletionKind {
    /// Terminal outcomes eligible for the failure notification toggle. Unknown outcomes are
    /// not guessed as failures.
    public var isNotifiableFailure: Bool {
        switch self {
        case .interrupted, .error, .limitReached, .blocked: return true
        case .done, .unknown: return false
        }
    }
}

/// Platform-independent notification authorization projection maintained by the app target.
public enum NotificationPermission: String, Equatable, Sendable {
    case unknown
    case notDetermined
    case authorized
    case denied

    public var canDeliver: Bool { self == .authorized }

    public static let deniedNotice =
        "Notification permission is denied in System Settings > Notifications > DshBar."

    /// Help text shared by the notification toggles. Denied permission stays visible without
    /// prompting again; System Settings is the only way back.
    public func helpText(anyEnabled: Bool) -> String {
        switch self {
        case .denied:
            return Self.deniedNotice
        case .authorized:
            return "Notifications are allowed."
        case .notDetermined:
            return anyEnabled
                ? "Enabling a notification toggle requests permission."
                : "Enabling a notification toggle asks for permission once."
        case .unknown:
            return "Notification permission status is unavailable."
        }
    }

    /// Visible notice for the popover footer. Shown only when permission is denied and at least
    /// one notification option (including sound alone) is enabled, so a denied app stays calm
    /// with everything off.
    public func noticeText(anyEnabled: Bool) -> String? {
        guard self == .denied, anyEnabled else { return nil }
        return Self.deniedNotice
    }
}

/// Pure transition decision for notification preference changes. The app target performs the
/// side effects (lazy authorization request, clearing pending requests); keeping the decision
/// here lets tests cover sound-only enablement and disabling without AppKit or UserNotifications.
public struct NotificationPreferenceChange: Equatable, Sendable {
    public let requestAuthorization: Bool
    public let clearPending: Bool

    public init(requestAuthorization: Bool, clearPending: Bool) {
        self.requestAuthorization = requestAuthorization
        self.clearPending = clearPending
    }
}

extension Preferences {
    /// Enabling any notification option for the first time, including sound alone, requests
    /// authorization lazily. Disabling sound or the last notification category clears pending
    /// requests. Nothing is requested or cleared for unrelated preference changes.
    public static func notificationChange(from previous: Preferences,
                                          to current: Preferences) -> NotificationPreferenceChange {
        let newlyEnabled = (!previous.notifyOnCompletion && current.notifyOnCompletion)
            || (!previous.notifyOnFailure && current.notifyOnFailure)
            || (!previous.notifyOnApproval && current.notifyOnApproval)
            || (!previous.notificationSound && current.notificationSound)
        let soundDisabled = previous.notificationSound && !current.notificationSound
        let categoriesDisabled = previous.anyNotificationCategoriesEnabled
            && !current.anyNotificationCategoriesEnabled
        return NotificationPreferenceChange(
            requestAuthorization: newlyEnabled && current.anyNotificationsEnabled,
            clearPending: soundDisabled || categoriesDisabled)
    }
}

public enum NotificationKind: Equatable, Sendable {
    case completion(CompletionKind)
    case approval(RunState)
}

/// A decided, privacy-bounded local notification ready to hand to `UNUserNotificationCenter`.
public struct LocalNotification: Equatable, Sendable {
    /// Non-visible `userInfo` key carrying the snapshot identity for click navigation.
    public static let snapshotIDKey = "snapshotID"

    public let identifier: String
    public let kind: NotificationKind
    /// Snapshot instance identity used to resolve the clicked session's terminal pane.
    public let snapshotID: String
    public let title: String
    public let body: String
    public let playSound: Bool

    public init(identifier: String, kind: NotificationKind, snapshotID: String, title: String,
                body: String, playSound: Bool) {
        self.identifier = identifier
        self.kind = kind
        self.snapshotID = snapshotID
        self.title = title
        self.body = body
        self.playSound = playSound
    }
}

/// The decisions produced by one policy update: new notifications to post and identifiers of
/// approval notifications to withdraw (both delivered and pending).
public struct NotificationUpdate: Equatable, Sendable {
    public let notifications: [LocalNotification]
    public let withdrawnIdentifiers: [String]

    public init(notifications: [LocalNotification] = [],
                withdrawnIdentifiers: [String] = []) {
        self.notifications = notifications
        self.withdrawnIdentifiers = withdrawnIdentifiers
    }

    public var isEmpty: Bool { notifications.isEmpty && withdrawnIdentifiers.isEmpty }
}

/// Pure, stateful decision policy for opt-in notifications. `UNUserNotificationCenter` stays in
/// the app target; this type only turns snapshot transitions into notifications/withdrawals.
///
/// Rules:
/// - One notification per `CompletionKey(instanceID, turn)`, using a bounded receipt history
///   (256 cap, reusing the `SessionSelection` pattern). Receipts are recorded even while a
///   category is off, the popover is open, or permission is denied, so nothing replays later.
/// - Completions discovered on the initial scan, and later completions whose settlement predates
///   app launch, never notify.
/// - Approval/question notifications are edge-triggered per session: once on entering the tier,
///   re-armed only after leaving it. The initial scan is only a baseline.
/// - A posted approval/question notification is withdrawn by its deterministic identifier when
///   approval/question is no longer active for that session or the session disappears. The
///   active-episode set and identifier map only hold currently live approvals, so they stay
///   bounded by the live snapshots; suppressed episodes post nothing and withdraw nothing.
/// - Transitions seen while the popover is open are suppressed (the user is already looking).
/// - Repeated identical records and revision-only churn carry no new keys or edges, and
///   compaction is not a completion or approval state, so they never notify.
public struct NotificationPolicy {
    /// Reuse the completion-history bound from `SessionSelection`.
    public static let receiptLimit = 256

    public let startUptimeMs: UInt64
    private var hasScanned = false
    private var completionReceipts: Set<CompletionKey> = []
    private var completionReceiptOrder: [CompletionKey] = []
    private var approvalActive: Set<String> = []
    private var approvalNotificationIDs: [String: String] = [:]
    private var approvalEpisodeSequence: UInt64 = 0

    /// Test seam for the bounded dedupe receipts.
    var rememberedCompletionCount: Int { completionReceiptOrder.count }
    /// Test seam for approval episode tracking.
    var activeApprovalCount: Int { approvalActive.count }
    /// Test seam for notification identifiers retained for live approval episodes.
    var activeApprovalNotificationCount: Int { approvalNotificationIDs.count }

    public init(startUptimeMs: UInt64 = 0) {
        self.startUptimeMs = startUptimeMs
    }

    @discardableResult
    public mutating func update(_ snapshots: [Snapshot], popoverOpen: Bool,
                                preferences: Preferences) -> NotificationUpdate {
        let firstScan = !hasScanned
        hasScanned = true
        var notifications: [LocalNotification] = []
        var withdrawnIdentifiers: [String] = []

        var currentCompletionKeys: Set<CompletionKey> = []
        for snapshot in snapshots {
            guard let completion = snapshot.completion else { continue }
            let key = completion.key(instanceID: snapshot.id)
            currentCompletionKeys.insert(key)
            guard completionReceipts.insert(key).inserted else { continue }
            completionReceiptOrder.append(key)
            guard !firstScan else { continue }
            guard completion.endedUptimeMs >= startUptimeMs else { continue }
            guard !popoverOpen else { continue }
            guard Self.shouldNotify(completion.kind, preferences: preferences) else { continue }
            notifications.append(Self.completionNotification(snapshot, completion,
                                                             preferences: preferences))
        }
        pruneReceipts(current: currentCompletionKeys)

        var currentApprovalIDs: Set<String> = []
        for snapshot in snapshots where snapshot.state.isApproval {
            currentApprovalIDs.insert(snapshot.id)
            guard !approvalActive.contains(snapshot.id) else { continue }
            approvalActive.insert(snapshot.id)
            guard !firstScan, !popoverOpen, preferences.notifyOnApproval else { continue }
            approvalEpisodeSequence &+= 1
            let notification = Self.approvalNotification(snapshot,
                                                         sequence: approvalEpisodeSequence,
                                                         preferences: preferences)
            notifications.append(notification)
            approvalNotificationIDs[snapshot.id] = notification.identifier
        }

        // Ending an episode means the session left the approval/question tier or disappeared.
        // Only an episode that actually posted a notification can be withdrawn; the identifier
        // is deterministic (session id + episode sequence) and was retained for this episode.
        let endedApprovalIDs = approvalActive.subtracting(currentApprovalIDs)
        for id in endedApprovalIDs {
            approvalActive.remove(id)
            if let identifier = approvalNotificationIDs.removeValue(forKey: id) {
                withdrawnIdentifiers.append(identifier)
            }
        }
        withdrawnIdentifiers.sort()

        return NotificationUpdate(notifications: notifications,
                                  withdrawnIdentifiers: withdrawnIdentifiers)
    }

    private static func shouldNotify(_ kind: CompletionKind, preferences: Preferences) -> Bool {
        if kind == .done { return preferences.notifyOnCompletion }
        return kind.isNotifiableFailure && preferences.notifyOnFailure
    }

    private static func completionNotification(_ snapshot: Snapshot, _ completion: Completion,
                                              preferences: Preferences) -> LocalNotification {
        LocalNotification(
            identifier: "completion-\(snapshot.id)-\(completion.turn)",
            kind: .completion(completion.kind),
            snapshotID: snapshot.id,
            title: completion.kind.label,
            body: sessionDescriptor(for: snapshot, hideProjectName: preferences.hideProjectName),
            playSound: preferences.notificationSound)
    }

    private static func approvalNotification(_ snapshot: Snapshot, sequence: UInt64,
                                             preferences: Preferences) -> LocalNotification {
        let title: String
        switch snapshot.state {
        case .approval: title = "Approval needed"
        case .question: title = "Input needed"
        default: title = snapshot.state.label
        }
        return LocalNotification(
            identifier: "approval-\(snapshot.id)-\(sequence)",
            kind: .approval(snapshot.state),
            snapshotID: snapshot.id,
            title: title,
            body: sessionDescriptor(for: snapshot, hideProjectName: preferences.hideProjectName),
            playSound: preferences.notificationSound)
    }

    /// Privacy-bounded body: project basename and/or model only. Never a path, tool label,
    /// prompt, tool argument or other record content.
    public static func sessionDescriptor(for snapshot: Snapshot, hideProjectName: Bool) -> String {
        var parts: [String] = []
        if !hideProjectName, let project = projectBasename(snapshot.project) {
            parts.append(project)
        }
        if let model = DisplayText.compact(snapshot.model, limit: 48) {
            parts.append(model)
        }
        return parts.isEmpty ? "Session" : parts.joined(separator: " · ")
    }

    private static func projectBasename(_ value: String?) -> String? {
        guard let compact = DisplayText.compact(value, limit: 200) else { return nil }
        let components = compact.split(separator: "/").filter { $0 != "." && $0 != ".." }
        guard let last = components.last else { return nil }
        return DisplayText.compact(String(last), limit: 40)
    }

    private mutating func pruneReceipts(current: Set<CompletionKey>) {
        var index = 0
        while completionReceiptOrder.count > Self.receiptLimit,
              index < completionReceiptOrder.count {
            let key = completionReceiptOrder[index]
            guard !current.contains(key) else {
                index += 1
                continue
            }
            completionReceiptOrder.remove(at: index)
            completionReceipts.remove(key)
        }
    }
}
