import Foundation

/// Pure description of the global popover-toggle shortcut. Carbon's `RegisterEventHotKey`
/// adapter lives in the app target; this value only carries the key code, modifiers and the
/// display string shared by the preferences menu and help text.
public struct HotKeyShortcut: Equatable, Sendable {
    public enum Modifier: String, Hashable, Sendable {
        case control, option, shift, command
    }

    public let keyCode: UInt32
    public let key: String
    public let modifiers: Set<Modifier>

    public init(keyCode: UInt32, key: String, modifiers: Set<Modifier>) {
        self.keyCode = keyCode
        self.key = key
        self.modifiers = modifiers
    }

    /// Standard macOS symbol order: control, option, shift, command, then the key.
    public var displayString: String {
        var result = ""
        if modifiers.contains(.control) { result += "⌃" }
        if modifiers.contains(.option) { result += "⌥" }
        if modifiers.contains(.shift) { result += "⇧" }
        if modifiers.contains(.command) { result += "⌘" }
        return result + key
    }

    /// Conservative default: ⌃⌥⌘D. Requiring three modifiers plus the D mnemonic makes accidental
    /// collisions with common single/double-modifier system or app shortcuts unlikely. If another
    /// app already owns the combination, registration failure is surfaced in preferences/help.
    public static let `default` = HotKeyShortcut(
        keyCode: 0x02, // ANSI D (kVK_ANSI_D)
        key: "D",
        modifiers: [.control, .option, .command])
}

/// Registration outcome for the global hotkey, kept platform-independent for the UI and tests.
public enum HotKeyStatus: Equatable, Sendable {
    case unregistered
    case registered
    case failed(String)

    /// Shared keyboard-focus guidance for the Preferences menu/help. The global hotkey only
    /// toggles visibility and deliberately does not activate DshBar, so arrow/Esc handling
    /// becomes available only after a click focuses the popover.
    public static let clickToFocusHelp =
        "Click the status item or inside the popover to focus DshBar; then ←/→ switch sessions "
        + "and Esc closes the popover."

    public func helpText(shortcut: HotKeyShortcut = .default) -> String {
        switch self {
        case .registered:
            return "Press \(shortcut.displayString) from any app to show or hide DshBar without "
                + "taking focus (visibility only). " + Self.clickToFocusHelp
        case .unregistered:
            return "Global hotkey \(shortcut.displayString) is not registered. "
                + Self.clickToFocusHelp
        case .failed(let reason):
            let cleaned = Self.cleanReason(reason)
            let separator = cleaned.hasSuffix(".") ? " " : ". "
            return "Global hotkey \(shortcut.displayString) is unavailable: "
                + cleaned + separator + Self.clickToFocusHelp
        }
    }

    /// A visible notice for a registration conflict/failure, or nil when normal.
    public var failureNotice: String? {
        guard case .failed(let reason) = self else { return nil }
        return "Global hotkey unavailable: \(Self.cleanReason(reason))"
    }

    private static func cleanReason(_ reason: String) -> String {
        // Keep word boundaries when control whitespace is normalized; DisplayText.compact then
        // removes any remaining controls and bounds the length.
        let spaced = reason.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        let filtered = String(String.UnicodeScalarView(
            spaced.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        return DisplayText.compact(filtered, limit: 140) ?? "registration failed"
    }
}
