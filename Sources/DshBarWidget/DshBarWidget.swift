import DshBarCore
import SwiftUI
import WidgetKit

struct DshBarWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

struct DshBarWidgetProvider: TimelineProvider {
    private let store = WidgetSnapshotStore.appGroup()

    func placeholder(in context: Context) -> DshBarWidgetEntry {
        DshBarWidgetEntry(date: Date(), snapshot: WidgetSnapshot(
            publishedAt: Date(),
            session: WidgetSession(status: .ready, label: "Ready", project: "Project", contextPercent: 23)))
    }

    func getSnapshot(in context: Context, completion: @escaping (DshBarWidgetEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
        } else {
            completion(DshBarWidgetEntry(date: Date(), snapshot: store?.load()))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<DshBarWidgetEntry>) -> Void) {
        // No polling: DshBar calls reloadAllTimelines only after a changed projection write.
        // Relative/timer text updates in-process; lifecycle changes arrive by reload.
        let entry = DshBarWidgetEntry(date: Date(), snapshot: store?.load())
        completion(Timeline(entries: [entry], policy: .never))
    }
}

struct DshBarWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: DshBarWidgetEntry

    var body: some View {
        Group {
            if let snapshot = entry.snapshot {
                if let session = snapshot.session {
                    sessionView(session)
                } else {
                    emptyState(title: "No active session", detail: "DshBar is running; no live session is selected.")
                }
            } else {
                emptyState(title: "DshBar", detail: "Open DshBar to see session status.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private func emptyState(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: "diamond")
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
                .lineLimit(1)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(family == .systemSmall ? 2 : 1)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func sessionView(_ session: WidgetSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: session.status.systemSymbolName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(statusColor(session.status))
                    .accessibilityHidden(true)
                Text(session.label)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            if let project = session.project {
                Text(project)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if let tool = session.toolLabel {
                Text(tool)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
            timingView(session)
            if let contextText = session.contextText {
                contextView(session, text: contextText)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary(session))
    }

    @ViewBuilder
    private func timingView(_ session: WidgetSession) -> some View {
        if let phase = session.phaseStartedAt {
            HStack(spacing: 4) {
                Image(systemName: "timer").font(.caption2).accessibilityHidden(true)
                Text(phase, style: .timer).font(.caption.monospacedDigit())
            }
            .foregroundStyle(.secondary)
        } else if let turn = session.turnStartedAt {
            HStack(spacing: 4) {
                Image(systemName: "timer").font(.caption2).accessibilityHidden(true)
                Text(turn, style: .timer).font(.caption.monospacedDigit())
            }
            .foregroundStyle(.secondary)
        } else if let ended = session.turnEndedAt {
            HStack(spacing: 4) {
                Image(systemName: "clock").font(.caption2).accessibilityHidden(true)
                Text(ended, style: .relative).font(.caption.monospacedDigit())
            }
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func contextView(_ session: WidgetSession, text: String) -> some View {
        if family == .systemMedium, let percent = session.contextPercent {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text("Context").font(.caption2).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(text).font(.caption.monospacedDigit())
                }
                ProgressView(value: min(max(percent, 0), 100), total: 100)
                    .progressViewStyle(.linear)
                    .accessibilityHidden(true)
            }
        } else {
            Text("Context \(text)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func statusColor(_ status: WidgetStatus) -> Color {
        switch status {
        case .done: return .green
        case .error, .limitReached: return .red
        case .approval, .question, .blocked, .interrupted, .unknown: return .orange
        case .generating, .thinking, .tool, .compacting, .working, .waiting: return .accentColor
        case .ready: return .secondary
        }
    }

    private func accessibilitySummary(_ session: WidgetSession) -> String {
        var parts = [session.label]
        if let project = session.project { parts.append(project) }
        if let tool = session.toolLabel { parts.append(tool) }
        if let context = session.contextText { parts.append("Context \(context)") }
        return parts.joined(separator: ", ")
    }
}

struct DshBarWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "DshBarSelectedSession", provider: DshBarWidgetProvider()) { entry in
            DshBarWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Selected Session")
        .description("State, elapsed time and context of DshBar's selected session.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct DshBarWidgetBundle: WidgetBundle {
    var body: some Widget {
        DshBarWidget()
    }
}
