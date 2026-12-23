import Foundation

/// How the status item summarizes a non-completion state.
public enum MenuLabelStyle: String, Codable, CaseIterable, Sendable {
    case stateOnly
    case stateAndTimer
    case stateAndProject

    public var label: String {
        switch self {
        case .stateOnly: return "State only"
        case .stateAndTimer: return "State + timer"
        case .stateAndProject: return "State + project"
        }
    }
}

/// Versioned user preferences persisted as encoded `Data` in `UserDefaults`.
/// Every stored value is a plain `Sendable` type. Defaults preserve DshBar's original
/// presentation and automatic priorities, with `followHerdrTab` on so a running Herdr's
/// focused tab wins in Automatic mode (it is inert when Herdr is absent).
public struct Preferences: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let minimumAttentionWindowSeconds = 1
    public static let maximumAttentionWindowSeconds = 60
    public static let defaultAttentionWindowSeconds = 8
    /// Presets offered by the popover picker; the stored value itself may be any clamped second.
    public static let attentionWindowPresets = [2, 4, 8, 15, 30, 60]

    public static let `default` = Preferences()

    public var version: Int
    public var menuLabelStyle: MenuLabelStyle
    public var showSpeed: Bool
    public var showOutput: Bool
    public var showContext: Bool
    public var hideProjectName: Bool
    /// Opt-in notifications; every toggle defaults off and stays off until the user enables it.
    public var notifyOnCompletion: Bool
    public var notifyOnFailure: Bool
    public var notifyOnApproval: Bool
    public var notificationSound: Bool
    /// Opt-in interim update check (default off; no request unless enabled).
    public var checkForUpdates: Bool
    /// Normalized release version the user dismissed, or empty when none.
    public var dismissedUpdateVersion: String
    /// Opt-in aggregate turn history (default off). Only snapshots already in the live
    /// stream are recorded, reduced to aggregate rows with no IDs, paths or content.
    public var historyEnabled: Bool
    /// Machine-local onboarding dismissal for the detected-Claude-Code Connect prompt.
    /// "Not now" in the card that offers to connect agents. Named after the first agent it covered.
    public var claudeCodePromptDismissed: Bool
    /// In Automatic mode, show the live session in the focused Herdr tab when one is mapped.
    /// Enabled by default; manual selection still wins and Herdr absence falls back to tiers.
    public var followHerdrTab: Bool
    private var storedAttentionWindowSeconds: Int

    /// Attention window in seconds. Always clamped to `1...60` on init, decode and assignment.
    public var attentionWindowSeconds: Int {
        get { storedAttentionWindowSeconds }
        set { storedAttentionWindowSeconds = Self.clampAttentionWindow(newValue) }
    }

    /// The attention window in the monotonic milliseconds used by `SessionSelection`.
    public var attentionWindowMs: UInt64 { UInt64(storedAttentionWindowSeconds) * 1_000 }

    /// Whether any notification category (Done/failure/approval) is enabled.
    public var anyNotificationCategoriesEnabled: Bool {
        notifyOnCompletion || notifyOnFailure || notifyOnApproval
    }

    /// Whether any notification option is enabled, including sound alone. Enabling sound alone
    /// still needs notification authorization and permission help/notice, even though it only
    /// modulates notifications and does not select which events notify.
    public var anyNotificationsEnabled: Bool {
        anyNotificationCategoriesEnabled || notificationSound
    }

    public init(version: Int = Preferences.currentVersion,
                menuLabelStyle: MenuLabelStyle = .stateAndTimer,
                showSpeed: Bool = true,
                showOutput: Bool = true,
                showContext: Bool = true,
                hideProjectName: Bool = false,
                attentionWindowSeconds: Int = Preferences.defaultAttentionWindowSeconds,
                notifyOnCompletion: Bool = false,
                notifyOnFailure: Bool = false,
                notifyOnApproval: Bool = false,
                notificationSound: Bool = false,
                checkForUpdates: Bool = false,
                dismissedUpdateVersion: String = "",
                historyEnabled: Bool = false,
                claudeCodePromptDismissed: Bool = false,
                followHerdrTab: Bool = true) {
        self.version = version
        self.menuLabelStyle = menuLabelStyle
        self.showSpeed = showSpeed
        self.showOutput = showOutput
        self.showContext = showContext
        self.hideProjectName = hideProjectName
        self.notifyOnCompletion = notifyOnCompletion
        self.notifyOnFailure = notifyOnFailure
        self.notifyOnApproval = notifyOnApproval
        self.notificationSound = notificationSound
        self.checkForUpdates = checkForUpdates
        self.dismissedUpdateVersion = dismissedUpdateVersion
        self.historyEnabled = historyEnabled
        self.claudeCodePromptDismissed = claudeCodePromptDismissed
        self.followHerdrTab = followHerdrTab
        self.storedAttentionWindowSeconds = Self.clampAttentionWindow(attentionWindowSeconds)
    }

    public static func clampAttentionWindow(_ seconds: Int) -> Int {
        min(max(seconds, minimumAttentionWindowSeconds), maximumAttentionWindowSeconds)
    }

    enum CodingKeys: String, CodingKey {
        case version, menuLabelStyle, showSpeed, showOutput, showContext, hideProjectName
        case attentionWindowSeconds
        case notifyOnCompletion, notifyOnFailure, notifyOnApproval, notificationSound
        case checkForUpdates, dismissedUpdateVersion, historyEnabled, claudeCodePromptDismissed
        case followHerdrTab
    }

    /// Missing preference fields fall back to their defaults so fields can be added later.
    /// The version key is required and must match `currentVersion`; unsupported versions fail
    /// decoding and the store falls back to `.default`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: container,
                debugDescription: "Unsupported preferences version \(version)")
        }
        self.version = version
        self.menuLabelStyle = try container.decodeIfPresent(MenuLabelStyle.self, forKey: .menuLabelStyle)
            ?? .stateAndTimer
        self.showSpeed = try container.decodeIfPresent(Bool.self, forKey: .showSpeed) ?? true
        self.showOutput = try container.decodeIfPresent(Bool.self, forKey: .showOutput) ?? true
        self.showContext = try container.decodeIfPresent(Bool.self, forKey: .showContext) ?? true
        self.hideProjectName = try container.decodeIfPresent(Bool.self, forKey: .hideProjectName) ?? false
        self.notifyOnCompletion = try container.decodeIfPresent(Bool.self, forKey: .notifyOnCompletion) ?? false
        self.notifyOnFailure = try container.decodeIfPresent(Bool.self, forKey: .notifyOnFailure) ?? false
        self.notifyOnApproval = try container.decodeIfPresent(Bool.self, forKey: .notifyOnApproval) ?? false
        self.notificationSound = try container.decodeIfPresent(Bool.self, forKey: .notificationSound) ?? false
        self.checkForUpdates = try container.decodeIfPresent(Bool.self, forKey: .checkForUpdates) ?? false
        self.dismissedUpdateVersion = try container.decodeIfPresent(String.self, forKey: .dismissedUpdateVersion) ?? ""
        self.historyEnabled = try container.decodeIfPresent(Bool.self, forKey: .historyEnabled) ?? false
        self.claudeCodePromptDismissed = try container.decodeIfPresent(Bool.self, forKey: .claudeCodePromptDismissed) ?? false
        self.followHerdrTab = try container.decodeIfPresent(Bool.self, forKey: .followHerdrTab) ?? true
        self.storedAttentionWindowSeconds = Self.clampAttentionWindow(
            try container.decodeIfPresent(Int.self, forKey: .attentionWindowSeconds)
                ?? Self.defaultAttentionWindowSeconds)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(menuLabelStyle, forKey: .menuLabelStyle)
        try container.encode(showSpeed, forKey: .showSpeed)
        try container.encode(showOutput, forKey: .showOutput)
        try container.encode(showContext, forKey: .showContext)
        try container.encode(hideProjectName, forKey: .hideProjectName)
        try container.encode(storedAttentionWindowSeconds, forKey: .attentionWindowSeconds)
        try container.encode(notifyOnCompletion, forKey: .notifyOnCompletion)
        try container.encode(notifyOnFailure, forKey: .notifyOnFailure)
        try container.encode(notifyOnApproval, forKey: .notifyOnApproval)
        try container.encode(notificationSound, forKey: .notificationSound)
        try container.encode(checkForUpdates, forKey: .checkForUpdates)
        try container.encode(dismissedUpdateVersion, forKey: .dismissedUpdateVersion)
        try container.encode(historyEnabled, forKey: .historyEnabled)
        try container.encode(claudeCodePromptDismissed, forKey: .claudeCodePromptDismissed)
        try container.encode(followHerdrTab, forKey: .followHerdrTab)
    }
}

/// Loads and saves `Preferences` as `Data` in `UserDefaults`.
///
/// `suiteName` is the canonical shared preferences domain: it must match the app's
/// `Info.plist` `CFBundleIdentifier` so the app and any CLI/helper target can read and write
/// the same preferences even when a plain command-line tool has no bundle identifier of its
/// own. `PreferencesTests` asserts this against `Info.plist` to catch drift. Tests inject an
/// isolated suite instead of touching the shared domain.
public final class PreferencesStore {
    /// Canonical `CFBundleIdentifier` domain shared by the app and CLI.
    public static let suiteName = "dev.dshline.dshbar"
    public static let defaultKey = "preferences"

    /// Resolves the shared suite, honoring the CLI/test `DSHBAR_PREFERENCES_SUITE` override.
    public static func resolved(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> PreferencesStore {
        if let suite = environment["DSHBAR_PREFERENCES_SUITE"], !suite.isEmpty,
           let defaults = UserDefaults(suiteName: suite) {
            return PreferencesStore(defaults: defaults)
        }
        return PreferencesStore()
    }

    public let defaults: UserDefaults
    public let key: String

    public init(defaults: UserDefaults? = nil, key: String = PreferencesStore.defaultKey) {
        self.defaults = defaults ?? UserDefaults(suiteName: Self.suiteName) ?? .standard
        self.key = key
    }

    /// Absent, corrupt, or unsupported-version stored data falls back to `.default`.
    public func load() -> Preferences { loadStored() ?? .default }

    /// `nil` for absent, corrupt, or unsupported-version stored data, so a running app keeps its
    /// current preferences instead of resetting them.
    public func loadStored() -> Preferences? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Preferences.self, from: data)
    }

    /// Reports every write to the stored preferences, including `dshbar preferences import` in
    /// another process. `onChange` runs on an arbitrary thread and also fires for this store's own
    /// saves. Observation ends when the returned token is released.
    public func observeChanges(_ onChange: @escaping @Sendable () -> Void) -> AnyObject {
        PreferencesObservation(defaults: defaults, key: key, onChange: onChange)
    }

    public func save(_ preferences: Preferences) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(preferences) else { return }
        defaults.set(data, forKey: key)
    }
}

/// `UserDefaults` delivers key-value observations for changes made by other processes too, so no
/// polling or custom notification is needed.
private final class PreferencesObservation: NSObject {
    private let defaults: UserDefaults
    private let key: String
    private let onChange: @Sendable () -> Void

    init(defaults: UserDefaults, key: String, onChange: @escaping @Sendable () -> Void) {
        self.defaults = defaults
        self.key = key
        self.onChange = onChange
        super.init()
        defaults.addObserver(self, forKeyPath: key, options: [], context: nil)
    }

    deinit { defaults.removeObserver(self, forKeyPath: key) }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        onChange()
    }
}
