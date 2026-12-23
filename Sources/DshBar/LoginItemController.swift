import DshBarCore
import Foundation
import ServiceManagement

/// Thin adapter over `SMAppService.mainApp` (macOS 14+, no helper bundle).
///
/// Signing/distribution constraints: `SMAppService.mainApp` registers the bundle at its current
/// location, so it is intended for a copy in a stable place such as `/Applications`. Registration
/// can fail for ad-hoc-signed, quarantined, translocated or replace-in-place development builds
/// (or require approval in System Settings). Those failures are returned to the UI and never
/// thrown further, blocked or fatal; the toggle always re-reads the real system status afterwards.
enum LoginItemController {
    static var status: LaunchAtLoginStatus {
        Self.map(SMAppService.mainApp.status)
    }

    /// Attempts to register or unregister the main app as a login item. Returns a sanitizable
    /// error description on failure, or nil when the call succeeded. The caller must refresh
    /// `status` from the system afterwards rather than assuming the requested state stuck.
    static func setEnabled(_ enabled: Bool) -> String? {
        let service = SMAppService.mainApp
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private static func map(_ status: SMAppService.Status) -> LaunchAtLoginStatus {
        switch status {
        case .enabled: return .enabled
        case .notRegistered: return .notRegistered
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .unknown
        }
    }
}
