import Foundation

/// Origin discriminator for a session record. The wire contract is an additive optional
/// lowercase-id string; legacy records omit it and mean `harness`. Reserved ids are
/// `harness`, `claude-code` and `codex`; unknown values are preserved for display, never rejected.
public enum SessionSource {
    public static let harness = "harness"

    /// Trims the optional stored source; absent/blank means `harness`.
    public static func normalized(_ raw: String?) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return harness
        }
        return trimmed
    }

    /// Human-readable source label. Known ids get names; unknown ids stay verbatim (compacted).
    public static func displayName(_ raw: String?) -> String {
        switch normalized(raw) {
        case "harness": return "Harness"
        case "claude-code": return "Claude Code"
        case "codex": return "Codex"
        case let other: return DisplayText.compact(other, limit: 24) ?? other
        }
    }

    /// Source display label for a snapshot (nil/legacy records resolve to Harness).
    public static func displayName(snapshot: Snapshot) -> String {
        displayName(snapshot.source)
    }

    /// True when the live set contains more than one distinct normalized source.
    public static func hasMultipleSources(in snapshots: [Snapshot]) -> Bool {
        Set(snapshots.map { normalized($0.source) }).count > 1
    }
}

public extension Snapshot {
    /// Resolved source id: stored value, or `harness` for legacy/blank records.
    var resolvedSource: String { SessionSource.normalized(source) }
    /// Display name for the source; unknown values are preserved.
    var sourceName: String { SessionSource.displayName(source) }
}
