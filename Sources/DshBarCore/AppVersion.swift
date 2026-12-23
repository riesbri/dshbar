import Foundation

/// The version shown in the popover footer, built from the bundle's own
/// `CFBundleShortVersionString` and `CFBundleVersion` rather than a hardcoded string.
/// Missing, blank or control-character-laden values degrade gracefully.
public struct AppVersion: Equatable, Sendable {
    public let shortVersion: String?
    public let build: String?

    public init(shortVersion: String?, build: String?) {
        self.shortVersion = Self.clean(shortVersion)
        self.build = Self.clean(build)
    }

    /// Compact footer text: `0.1.0 (1)`. Either component is shown alone if the other is
    /// absent; a bundle with neither still renders something honest.
    public var displayText: String {
        switch (shortVersion, build) {
        case let (version?, build?): return "\(version) (\(build))"
        case let (version?, nil): return version
        case let (nil, build?): return "build \(build)"
        case (nil, nil): return "Version unknown"
        }
    }

    /// Full spoken/tooltip description for accessibility.
    public var accessibilityLabel: String {
        switch (shortVersion, build) {
        case let (version?, build?): return "Version \(version), build \(build)"
        case let (version?, nil): return "Version \(version)"
        case let (nil, build?): return "Build \(build)"
        case (nil, nil): return "Version unknown"
        }
    }

    private static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let scalars = value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let trimmed = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let prefix = trimmed.prefix(64)
        return prefix.count == trimmed.count ? trimmed : String(prefix) + "…"
    }
}
