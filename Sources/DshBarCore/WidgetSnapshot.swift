import Foundation

/// Compact state/outcome vocabulary carried in the widget projection. The app's richer
/// `SessionPresentation` is reduced to this before anything leaves its process.
public enum WidgetStatus: String, Codable, Equatable, Sendable {
    case ready, working, waiting, thinking, generating, tool, approval, question, compacting
    case done, interrupted, error, blocked, unknown
    case limitReached = "limit_reached"

    public init(presentation: SessionPresentation) {
        if let completion = presentation.completionKind {
            switch completion {
            case .done: self = .done
            case .interrupted: self = .interrupted
            case .error: self = .error
            case .limitReached: self = .limitReached
            case .blocked: self = .blocked
            case .unknown: self = .unknown
            }
            return
        }
        switch presentation.state {
        case .ready: self = .ready
        case .working: self = .working
        case .waiting: self = .waiting
        case .thinking: self = .thinking
        case .generating: self = .generating
        case .tool: self = .tool
        case .approval: self = .approval
        case .question: self = .question
        case .compacting: self = .compacting
        case .connecting, .offline: self = .unknown
        }
    }

    public var isCompletion: Bool {
        switch self {
        case .done, .interrupted, .error, .limitReached, .blocked, .unknown: return true
        default: return false
        }
    }

    public var isActiveWork: Bool {
        switch self {
        case .working, .waiting, .thinking, .generating, .tool, .approval, .question, .compacting: return true
        default: return false
        }
    }

    /// SF Symbol shown beside the always-visible label (never the sole carrier of meaning).
    public var systemSymbolName: String {
        switch self {
        case .ready: return "checkmark.circle"
        case .working: return "circle.fill"
        case .waiting: return "hourglass"
        case .thinking: return "brain"
        case .generating: return "sparkles"
        case .tool: return "wrench.and.screwdriver"
        case .approval: return "hand.raised.fill"
        case .question: return "questionmark.bubble.fill"
        case .compacting: return "arrow.down.right.and.arrow.up.left"
        case .done: return "checkmark.circle.fill"
        case .interrupted: return "stop.circle.fill"
        case .error: return "xmark.octagon.fill"
        case .limitReached: return "exclamationmark.triangle.fill"
        case .blocked: return "hand.raised.fill"
        case .unknown: return "questionmark.circle.fill"
        }
    }
}

/// One selected session's redacted projection for the WidgetKit extension. Only display
/// labels (compacted, basename-only project/tool), status, relative timing anchors and a
/// numeric context percent cross the app-group boundary; no IDs, PIDs, paths, prompts,
/// commands, arguments, results or credentials.
public struct WidgetSession: Codable, Equatable, Sendable {
    public let status: WidgetStatus
    public let label: String
    public let project: String?
    public let toolLabel: String?
    public let phaseStartedAt: Date?
    public let turnStartedAt: Date?
    public let turnEndedAt: Date?
    public let contextPercent: Double?

    public init(status: WidgetStatus, label: String, project: String? = nil, toolLabel: String? = nil,
                phaseStartedAt: Date? = nil, turnStartedAt: Date? = nil, turnEndedAt: Date? = nil,
                contextPercent: Double? = nil) {
        self.status = status
        self.label = label
        self.project = project
        self.toolLabel = toolLabel
        self.phaseStartedAt = phaseStartedAt
        self.turnStartedAt = turnStartedAt
        self.turnEndedAt = turnEndedAt
        self.contextPercent = contextPercent
    }

    /// Timing anchors are derived from "now minus elapsed" on every call, so the same phase
    /// jitters by a millisecond or so. Treat anchors within a second as the same instant.
    public func isEquivalent(to other: WidgetSession) -> Bool {
        func same(_ lhs: Date?, _ rhs: Date?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case let (lhs?, rhs?): return abs(lhs.timeIntervalSince(rhs)) < 1
            default: return false
            }
        }
        return status == other.status && label == other.label && project == other.project
            && toolLabel == other.toolLabel && contextPercent == other.contextPercent
            && same(phaseStartedAt, other.phaseStartedAt) && same(turnStartedAt, other.turnStartedAt)
            && same(turnEndedAt, other.turnEndedAt)
    }

    public var contextText: String? {
        guard let percent = contextPercent, percent.isFinite, percent >= 0 else { return nil }
        let tenths = (percent * 10).rounded() / 10
        if tenths == tenths.rounded() { return String(format: "%.0f%%", locale: Locale(identifier: "en_US_POSIX"), tenths) }
        return String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), tenths)
    }
}

/// Versioned snapshot file contents. `session == nil` is an explicit "DshBar is running but
/// has no selected/live session"; a missing file means the app has not published yet.
public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public let version: Int
    public let publishedAt: Date
    public let session: WidgetSession?

    public init(publishedAt: Date, session: WidgetSession?) {
        self.version = Self.currentVersion
        self.publishedAt = publishedAt
        self.session = session
    }

    enum CodingKeys: String, CodingKey { case version, publishedAt, session }

    /// True when both describe the same session content, ignoring `publishedAt` and jitter.
    public func hasEquivalentSession(to other: WidgetSnapshot) -> Bool {
        switch (session, other.session) {
        case (nil, nil): return true
        case let (lhs?, rhs?): return lhs.isEquivalent(to: rhs)
        default: return false
        }
    }
}

public enum WidgetSnapshotProjector {
    /// Reduce the currently selected session to the widget projection at a wall-clock instant.
    /// Elapsed durations are converted to start dates so WidgetKit can render live relative
    /// text in its own process without access to the host's monotonic clock.
    public static func project(snapshot: Snapshot?, now: UInt64, publishedAt: Date,
                               preferences: Preferences = .default) -> WidgetSnapshot {
        guard let snapshot else { return WidgetSnapshot(publishedAt: publishedAt, session: nil) }
        let presentation = snapshot.presentation(now: now, preferences: preferences)
        let status = WidgetStatus(presentation: presentation)
        let label = DisplayText.compact(presentation.popoverLabel, limit: 40) ?? "Unknown"
        let project = DisplayText.compact(presentation.project, limit: 40)
        let toolLabel = status == .tool ? DisplayText.compact(presentation.toolLabel, limit: 24) : nil
        let context = preferences.showContext ? snapshot.context : nil

        let phaseStartedAt: Date? = snapshot.state.showsMenuTimer
            ? snapshot.phaseDuration(now: now).map { publishedAt.addingTimeInterval(-Double($0) / 1_000) }
            : nil
        let completion = presentation.completion
        let turnStartedAt: Date? = completion == nil && snapshot.state.advancesTurnTimer
            ? snapshot.turnDuration(now: now).map { publishedAt.addingTimeInterval(-Double($0) / 1_000) }
            : nil
        let turnEndedAt: Date? = completion.map { settled in
            let age = now > settled.endedUptimeMs ? now - settled.endedUptimeMs : 0
            return publishedAt.addingTimeInterval(-Double(age) / 1_000)
        }
        return WidgetSnapshot(publishedAt: publishedAt, session: WidgetSession(
            status: status, label: label, project: project, toolLabel: toolLabel,
            phaseStartedAt: phaseStartedAt, turnStartedAt: turnStartedAt,
            turnEndedAt: turnEndedAt, contextPercent: context))
    }
}

public enum WidgetSnapshotStoreError: Error, Equatable {
    case oversized(Int)
}

/// File store for the app-group projection. The app writes atomically and skips unchanged
/// snapshots before calling `reload` (write-before-reload); the extension only reads.
public final class WidgetSnapshotStore {
    public static let appGroupIdentifier = "group.dev.dshline.dshbar"
    public static let filename = "selected-session.json"
    public static let maximumBytes = 4_096

    public let directory: URL
    private let fileManager: FileManager

    public init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    public static func appGroup(fileManager: FileManager = .default,
                                containerURL: (String) -> URL? = {
                                    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
                                }) -> WidgetSnapshotStore? {
        guard let directory = containerURL(appGroupIdentifier) else { return nil }
        return WidgetSnapshotStore(directory: directory, fileManager: fileManager)
    }

    public var fileURL: URL {
        directory.appendingPathComponent(Self.filename, isDirectory: false)
    }

    public func encode(_ snapshot: WidgetSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(snapshot)
        guard data.count <= Self.maximumBytes else {
            throw WidgetSnapshotStoreError.oversized(data.count)
        }
        return data
    }

    public func decode(_ data: Data) -> WidgetSnapshot? {
        guard data.count > 0, data.count <= Self.maximumBytes else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let snapshot = try? decoder.decode(WidgetSnapshot.self, from: data),
              snapshot.version == WidgetSnapshot.currentVersion else { return nil }
        return snapshot
    }

    /// Missing, oversize, symlinked/non-regular, corrupt or future-version files fail closed
    /// to nil so the extension shows its empty state instead of crashing or guessing.
    public func load() -> WidgetSnapshot? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              size.intValue > 0, size.intValue <= Self.maximumBytes,
              let data = try? Data(contentsOf: fileURL) else { return nil }
        return decode(data)
    }

    /// Write only when the encoded projection changed. Returns true when a write happened.
    @discardableResult
    public func publish(_ snapshot: WidgetSnapshot) throws -> Bool {
        let data = try encode(snapshot)
        if let existing = try? Data(contentsOf: fileURL), existing == data {
            return false
        }
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        }
        try data.write(to: fileURL, options: [.atomic])
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        return true
    }

    /// Write first, then call `reload` only when the projection changed. Tests inject a
    /// closure that checks the new file is already on disk when `reload` runs.
    @discardableResult
    public func publish(_ snapshot: WidgetSnapshot, reload: () -> Void) throws -> Bool {
        let changed = try publish(snapshot)
        if changed { reload() }
        return changed
    }
}
