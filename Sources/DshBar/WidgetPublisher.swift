import DshBarCore
import Foundation
import WidgetKit

/// Thin app-side publisher. Projects the selected session, writes only when its content
/// changed, and asks WidgetKit to reload timelines after the write. Best-effort: a missing
/// app-group container or a failed write never affects live status.
final class WidgetPublisher {
    private let store: WidgetSnapshotStore?
    private let reload: () -> Void
    private var lastProjection: WidgetSnapshot?

    init(store: WidgetSnapshotStore? = WidgetSnapshotStore.appGroup(),
         reload: @escaping () -> Void = { WidgetCenter.shared.reloadAllTimelines() }) {
        self.store = store
        self.reload = reload
    }

    func publish(snapshot: Snapshot?, now: UInt64, preferences: Preferences, publishedAt: Date = Date()) {
        guard let store else { return }
        let projection = WidgetSnapshotProjector.project(snapshot: snapshot, now: now,
                                                         publishedAt: publishedAt, preferences: preferences)
        // Compare session content only: publishedAt changes on every call, while the timing
        // anchors of an unchanged phase/turn only jitter within the comparison tolerance. This keeps repeated monitor scans
        // and ticker refreshes from rewriting the file or reloading timelines.
        if let lastProjection, projection.hasEquivalentSession(to: lastProjection) { return }
        do {
            let changed = try store.publish(projection, reload: reload)
            if changed { lastProjection = projection }
        } catch {
            // Projection is display-only; failures never change live session handling.
        }
    }
}
