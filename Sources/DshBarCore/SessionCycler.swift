import Foundation

/// Pure session-picker cycling used by the popover's arrow-key navigation. Arrow keys work
/// only while DshBar has focus: opening from the status item or clicking inside the popover
/// focuses it, whereas the global hotkey opens without taking focus. Cycling always starts
/// from the currently displayed session (manual if set, otherwise the automatic selection)
/// and wraps around the picker's session order. A single session is a no-op.
public enum SessionCycler {
    public enum Direction: Sendable {
        case previous
        case next
    }

    public struct Result: Equatable, Sendable {
        public let id: String?
        public let changed: Bool

        public init(id: String?, changed: Bool) {
            self.id = id
            self.changed = changed
        }
    }

    public static func cycle(currentID: String?, sessions: [Snapshot],
                             direction: Direction) -> Result {
        guard sessions.count > 1 else {
            return Result(id: currentID, changed: false)
        }
        let ids = sessions.map(\.id)
        guard let currentID, let index = ids.firstIndex(of: currentID) else {
            // No current selection (or a stale id): start at a deterministic end of the list.
            let id = direction == .next ? ids[0] : ids[ids.count - 1]
            return Result(id: id, changed: true)
        }
        let offset = direction == .next ? 1 : ids.count - 1
        let nextIndex = (index + offset) % ids.count
        let nextID = ids[nextIndex]
        return Result(id: nextID, changed: nextID != currentID)
    }
}
