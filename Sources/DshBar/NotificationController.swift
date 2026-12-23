import DshBarCore
import Foundation
import UserNotifications

/// Thin adapter around `UNUserNotificationCenter`. All transition decisions live in
/// `NotificationPolicy` in DshBarCore; this type only requests permission lazily when the user
/// enables a toggle, posts already-decided notifications, mirrors the authorization state for
/// the preferences help text, and routes clicked notifications to their snapshot target.
final class NotificationController: NSObject, UNUserNotificationCenterDelegate {
    /// Delivered on the main queue with the clicked notification's snapshot identity.
    var onOpenTarget: ((String) -> Void)?

    private let center = UNUserNotificationCenter.current()
    private var authorizationRequestInFlight = false
    private var hasRequestedAuthorization = false

    override init() {
        super.init()
        center.delegate = self
    }

    /// Reads the current authorization without prompting. Safe to call at launch.
    func currentPermission(_ completion: @escaping (NotificationPermission) -> Void) {
        center.getNotificationSettings { [weak self] settings in
            let permission = self?.map(settings.authorizationStatus) ?? .unknown
            DispatchQueue.main.async { completion(permission) }
        }
    }

    /// Called lazily when the user enables a notification toggle, never at launch. Requests
    /// authorization at most once; an already denied state is reported back without prompting
    /// again, so the app never nags.
    func requestAuthorizationIfNeeded(_ completion: @escaping (NotificationPermission) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard !self.authorizationRequestInFlight, !self.hasRequestedAuthorization else {
                self.currentPermission(completion)
                return
            }
            self.authorizationRequestInFlight = true
            self.center.getNotificationSettings { [weak self] settings in
                guard let self else { return }
                guard settings.authorizationStatus == .notDetermined else {
                    let permission = self.map(settings.authorizationStatus)
                    DispatchQueue.main.async {
                        self.authorizationRequestInFlight = false
                        completion(permission)
                    }
                    return
                }
                DispatchQueue.main.async {
                    self.hasRequestedAuthorization = true
                    self.center.requestAuthorization(options: [.alert, .sound]) { _, _ in
                        self.center.getNotificationSettings { updated in
                            let permission = self.map(updated.authorizationStatus)
                            DispatchQueue.main.async {
                                self.authorizationRequestInFlight = false
                                completion(permission)
                            }
                        }
                    }
                }
            }
        }
    }

    func post(_ notification: LocalNotification) {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.userInfo = [LocalNotification.snapshotIDKey: notification.snapshotID]
        if notification.playSound { content.sound = .default }
        let request = UNNotificationRequest(identifier: notification.identifier,
                                            content: content, trigger: nil)
        center.add(request, withCompletionHandler: nil)
    }

    /// Removes pending requests when the user disables notifications or sound. Immediate
    /// notifications have no scheduled trigger, so future transitions are the main thing that
    /// stops via the policy's preference check; this covers anything still queued.
    func clearPending() {
        center.removeAllPendingNotificationRequests()
    }

    /// Withdraws already delivered and still-pending notifications by identifier. Used when an
    /// approval/question episode ends (or its session disappears) so its notification clears
    /// and cannot repeat.
    func withdraw(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    private func map(_ status: UNAuthorizationStatus) -> NotificationPermission {
        switch status {
        case .notDetermined: return .notDetermined
        case .authorized, .provisional, .ephemeral: return .authorized
        case .denied: return .denied
        @unknown default: return .unknown
        }
    }

    /// Opens the clicked notification's session in its terminal. Dismissals are ignored.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let rawSnapshotID = response.notification.request.content.userInfo[LocalNotification.snapshotIDKey] as? String
        if let snapshotID = NotificationClickPolicy.targetSnapshotID(
            isDefaultAction: response.actionIdentifier == UNNotificationDefaultActionIdentifier,
            rawSnapshotID: rawSnapshotID) {
            DispatchQueue.main.async { [weak self] in
                self?.onOpenTarget?(snapshotID)
                completionHandler()
            }
        } else {
            completionHandler()
        }
    }

    /// Present banners while DshBar itself is frontmost (for example demo mode); the policy
    /// suppresses transitions observed while the popover is open.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        var options: UNNotificationPresentationOptions = [.banner, .list]
        if notification.request.content.sound != nil { options.insert(.sound) }
        completionHandler(options)
    }
}
