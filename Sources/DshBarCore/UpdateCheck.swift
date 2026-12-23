import Foundation

/// A parsed release/bundle version (leading `v` allowed; optional `-prerelease` and `+build`).
/// Comparison is semantic: numeric components padded with zeros, stable > prerelease.
public struct ReleaseVersion: Equatable, Comparable, Sendable, CustomStringConvertible {
    public let components: [Int]
    public let prerelease: [String]

    public init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        if let plus = text.firstIndex(of: "+") { text = String(text[..<plus]) }
        var prerelease: [String] = []
        if let dash = text.firstIndex(of: "-") {
            let suffix = String(text[text.index(after: dash)...])
            guard !suffix.isEmpty else { return nil }
            prerelease = suffix.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard prerelease.allSatisfy({ !$0.isEmpty }) else { return nil }
            text = String(text[..<dash])
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let value = Int(part), value >= 0 else { return nil }
            numbers.append(value)
        }
        self.components = numbers
        self.prerelease = prerelease
    }

    public var normalizedString: String {
        var base = components.map(String.init).joined(separator: ".")
        if !prerelease.isEmpty { base += "-" + prerelease.joined(separator: ".") }
        return base
    }

    public var description: String { normalizedString }

    public static func == (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        let sameNumbers = (0..<count).allSatisfy { index in
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            return left == right
        }
        return sameNumbers && lhs.prerelease == rhs.prerelease
    }

    public static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        if lhs.prerelease.isEmpty != rhs.prerelease.isEmpty {
            // A stable version outranks a prerelease of the same numeric version.
            return !lhs.prerelease.isEmpty
        }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) where left != right {
            if let l = Int(left), let r = Int(right) { return l < r }
            if Int(left) != nil { return true } // numeric identifier < alphanumeric
            if Int(right) != nil { return false }
            return left < right
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

public struct LatestRelease: Equatable, Sendable {
    public let tag: String
    public let releaseURL: String?

    public init(tag: String, releaseURL: String? = nil) {
        self.tag = tag
        self.releaseURL = releaseURL
    }
}

public protocol LatestReleaseFetching: Sendable {
    func fetchLatestRelease() async throws -> LatestRelease
}

public enum UpdateCheckError: Error, Equatable, LocalizedError, Sendable {
    case message(String)

    public var errorDescription: String? {
        switch self {
        case .message(let message): return message
        }
    }
}

public struct AvailableUpdate: Equatable, Sendable {
    public let tag: String
    public let version: String
    public let releaseURL: URL

    public init(tag: String, version: String, releaseURL: URL) {
        self.tag = tag
        self.version = version
        self.releaseURL = releaseURL
    }

    public var line: String { "DshBar \(version) available — Release notes" }
    public var accessibilityLabel: String { "DshBar \(version) available. Open release notes." }
}

public struct UpdateCheckOutcome: Equatable, Sendable {
    public let available: AvailableUpdate?
    /// Silent in the UI except as toggle help text (including failures/offline).
    public let helpText: String

    public init(available: AvailableUpdate?, helpText: String) {
        self.available = available
        self.helpText = helpText
    }
}

/// Pure update check policy: compares a fetched latest tag with the running app version
/// and suppresses a version the user dismissed. Network acquisition lives behind
/// `LatestReleaseFetching`, whose app implementation is the single opted-in network site.
public struct UpdateChecker: Sendable {
    public let fetcher: any LatestReleaseFetching

    public init(fetcher: any LatestReleaseFetching) {
        self.fetcher = fetcher
    }

    public static func releaseURL(tag: String, candidate: String?) -> URL {
        if let candidate, let url = URL(string: candidate), url.scheme == "https",
           url.host == "github.com", url.path.hasPrefix("/riesbri/dshbar/releases/"),
           !url.pathComponents.contains("..") {
            return url
        }
        let encoded = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag
        return URL(string: "https://github.com/riesbri/dshbar/releases/tag/\(encoded)")!
    }

    public func check(currentVersion: String, dismissedVersion: String) async -> UpdateCheckOutcome {
        do {
            let latest = try await fetcher.fetchLatestRelease()
            guard let candidate = ReleaseVersion(latest.tag) else {
                return UpdateCheckOutcome(available: nil, helpText: "Update check returned an invalid version tag.")
            }
            guard let current = ReleaseVersion(currentVersion) else {
                return UpdateCheckOutcome(available: nil, helpText: "Running app version is not comparable.")
            }
            guard candidate > current else {
                return UpdateCheckOutcome(available: nil, helpText: "Up to date (latest: \(candidate.normalizedString)).")
            }
            let version = candidate.normalizedString
            if let dismissed = ReleaseVersion(dismissedVersion), dismissed == candidate {
                return UpdateCheckOutcome(available: nil, helpText: "DshBar \(version) available (dismissed).")
            }
            let url = Self.releaseURL(tag: latest.tag, candidate: latest.releaseURL)
            let update = AvailableUpdate(tag: latest.tag, version: version, releaseURL: url)
            return UpdateCheckOutcome(available: update, helpText: "DshBar \(version) available.")
        } catch {
            return UpdateCheckOutcome(available: nil, helpText: "Update check failed: \(error.localizedDescription)")
        }
    }
}
