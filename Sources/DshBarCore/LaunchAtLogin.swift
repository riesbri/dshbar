import Foundation

/// Platform-independent projection of the system login-item status. The app target maps
/// `SMAppService.mainApp.status` onto this; the UI always trusts the system status, never a
/// stored preference, so a failed registration cannot appear enabled.
public enum LaunchAtLoginStatus: String, Equatable, Sendable {
    case enabled
    case notRegistered
    case requiresApproval
    case notFound
    case unknown

    public var isEnabled: Bool { self == .enabled }

    /// Short help text for the toggle. A registration/unregistration failure is surfaced
    /// verbatim (sanitized and bounded) without claiming the toggle succeeded or failed to
    /// reflect the system status.
    public func helpText(failure: String? = nil) -> String {
        if let failure = Self.cleanFailure(failure) {
            return "Launch at login failed: \(failure)"
        }
        switch self {
        case .enabled:
            return "DshBar starts automatically when you log in."
        case .notRegistered:
            return "DshBar does not start automatically when you log in."
        case .requiresApproval:
            return "Launch at login needs approval in System Settings > General > Login Items."
        case .notFound:
            return "macOS could not find this app as a login item; move DshBar.app to Applications and try again."
        case .unknown:
            return "Launch at login status is unavailable."
        }
    }

    /// A visible notice for states that need the user's attention, or nil when normal.
    public func noticeText(failure: String? = nil) -> String? {
        if let failure = Self.cleanFailure(failure) {
            return "Launch at login failed: \(failure)"
        }
        guard self == .requiresApproval else { return nil }
        return "Launch at login requires approval in System Settings > General > Login Items."
    }

    private static func cleanFailure(_ failure: String?) -> String? {
        guard let failure else { return nil }
        let scalars = failure.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let single = String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !single.isEmpty else { return nil }
        let prefix = single.prefix(180)
        return prefix.count == single.count ? single : String(prefix) + "…"
    }
}
