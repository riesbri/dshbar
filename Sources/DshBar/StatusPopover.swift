import AppKit
import DshBarCore
import SwiftUI

struct StatusPopover: View {
    @ObservedObject var model: ViewState
    var select: (String?) -> Void
    var demonstrate: (DemoState) -> Void
    var setCycling: (Bool) -> Void
    var setPreferences: (Preferences) -> Void
    var setLaunchAtLogin: (Bool) -> Void
    var focusSession: (String) -> Void
    var dismissUpdate: (String) -> Void
    var upgradeHomebrew: () -> Void
    var changeConnection: (Agent, _ install: Bool) -> Void
    var dismissAgentPrompt: () -> Void
    var eraseHistory: () -> Void

    var body: some View {
        let snapshot = model.snapshot
        let presentation = snapshot?.presentation(now: model.now, preferences: model.preferences)
        VStack(alignment: .leading, spacing: 12) {
            header(presentation)
            if let snapshot, let presentation {
                identity(presentation, snapshotID: snapshot.id)
                if hasMetrics(presentation) {
                    metrics(snapshot: snapshot, presentation: presentation)
                        .glassCard()
                }
            } else if !model.isDemo {
                emptyState
                    .glassCard()
            }
            if !model.isDemo, !visibleConnections.isEmpty {
                agentCard
                    .glassCard()
            }
            if model.preferences.historyEnabled,
               let trends = model.historyTrends, !trends.isEmpty {
                trendsLine(trends)
            }
            if model.showDiagnostics {
                diagnosticsPanel
                    .glassCard()
            }
            if model.isDemo {
                demoControls
            }
            footer()
        }
        .padding(16)
        .frame(width: 352, alignment: .leading)
        .background(GlassStateWash(color: washColor(presentation)))
    }

    /// Neutral states (Ready, no session) keep the plain system glass.
    private func washColor(_ presentation: SessionPresentation?) -> NSColor? {
        let color = accentNSColor(presentation)
        return color == .labelColor || color == .secondaryLabelColor ? nil : color
    }

    private func header(_ presentation: SessionPresentation?) -> some View {
        HStack(alignment: .center, spacing: 10) {
            statusIcon(presentation)
            Text(presentation?.popoverLabel ?? "No active session")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            if presentation?.state == .tool,
               let tool = DisplayText.compact(presentation?.toolLabel) {
                Text("· \(tool)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if model.isDemo {
                Text("DEMO · SIMULATED")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let elapsed = presentation?.metric(.elapsed) {
                Text(elapsed.text)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(headerAccessibility(presentation))
    }

    private func headerAccessibility(_ presentation: SessionPresentation?) -> String {
        guard let presentation else { return "No active session" }
        var parts = [presentation.popoverLabel]
        if presentation.state == .tool,
           let tool = DisplayText.compact(presentation.toolLabel) {
            parts.append("tool \(tool)")
        }
        if let elapsed = presentation.metric(.elapsed) {
            parts.append(elapsed.isAvailable
                         ? "turn elapsed \(elapsed.text)" : "turn elapsed unavailable")
        }
        if model.isDemo { parts.append("demo, simulated") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private func statusIcon(_ presentation: SessionPresentation?) -> some View {
        ZStack {
            if let kind = presentation?.completionKind {
                Image(systemName: kind.systemSymbolName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(nsColor: completionColor(kind)))
            } else {
                Text(presentation?.statusSymbol ?? "◇")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(nsColor: stateColor(presentation?.state)))
            }
        }
        .frame(width: 28, height: 28, alignment: .center)
        .background(Circle().fill(Color(nsColor: accentNSColor(presentation)).opacity(0.14)))
        .accessibilityHidden(true)
    }

    private let focusHelp =
        "Open the terminal showing this session when available (including its Herdr pane/tab), "
        + "or activate the app owning it. DshBar never sends input, answers, or approvals."

    private func identity(_ presentation: SessionPresentation, snapshotID: String) -> some View {
        let includeSource = SessionSource.hasMultipleSources(in: model.sessions)
        let detail = presentation.profileDetail(includeSource: includeSource)
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(presentation.profileTitle ?? "Session")
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(presentation.profileTitle ?? "Session")
                if let detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(detail)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(presentation.accessibilityProfile(includeSource: includeSource) ?? "Session")
            Spacer(minLength: 8)
            Button("Focus") { focusSessionIfPresent(snapshotID) }
                .buttonStyle(CompactPopoverButtonStyle())
                .compactPopoverFocusRing()
                .help(focusHelp)
                .accessibilityLabel("Focus session")
                .accessibilityHint(Text(focusHelp))
        }
    }

    private func compactionDetail(_ compaction: CompactionKind) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: compaction.systemSymbolName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(compaction.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last compaction: \(compaction.detail)")
    }

    /// False when every metric is hidden or missing, so no empty card is drawn.
    private func hasMetrics(_ presentation: SessionPresentation) -> Bool {
        presentation.metric(.speed)?.isAvailable == true
            || presentation.metric(.output)?.isAvailable == true
            || presentation.metric(.context) != nil
            || presentation.compactionOutcome != nil
    }

    private func metrics(snapshot: Snapshot, presentation: SessionPresentation) -> some View {
        let speed = presentation.metric(.speed)
        let output = presentation.metric(.output)
        let contextMetric = presentation.metric(.context)
        return VStack(alignment: .leading, spacing: 12) {
            if speed?.isAvailable == true || output?.isAvailable == true {
                HStack(alignment: .top, spacing: 16) {
                    if let speed { metricColumn("Speed", metric: speed) }
                    if let output { metricColumn("Output", metric: output) }
                }
            }
            if let contextMetric {
                context(snapshot: snapshot, presentation: presentation, metric: contextMetric)
            }
            if let compaction = presentation.compactionOutcome {
                compactionDetail(compaction)
            }
        }
    }

    private func metricColumn(_ label: String, metric: Metric?) -> some View {
        let accessibleValue: String
        if let metric, metric.isAvailable {
            accessibleValue = metric.text
        } else {
            accessibleValue = "unavailable"
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(metric?.text ?? "—")
                .font(.title3.weight(.medium).monospacedDigit())
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(metric?.help ?? "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label), \(accessibleValue)")
        .accessibilityHint(Text(metric?.help ?? ""))
    }

    private func context(snapshot: Snapshot, presentation: SessionPresentation, metric: Metric) -> some View {
        let available = metric.isAvailable
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Context")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(metric.text)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(available ? Color.primary : Color.secondary)
            }
            if available, let value = snapshot.context {
                contextGauge(value: value, level: presentation.contextLevel)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(available ? "Context, \(metric.text) used" : "Context, unavailable")
        .accessibilityHint(Text(metric.help))
    }

    private func contextGauge(value: Double, level: ContextLevel?) -> some View {
        let color: Color
        switch level {
        case .warning: color = Color(nsColor: .systemOrange)
        case .critical: color = Color(nsColor: .systemRed)
        default: color = .accentColor
        }
        return GlassGauge(fraction: value / 100, color: color)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(DiagnosticsSummary.emptyStateHint)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let warning = model.diagnostics?.exportConflictWarning {
                Text(warning)
                    .font(.subheadline)
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(warning)
            }
            if let diagnostics = model.diagnostics, diagnostics.hasRejections {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Rejected records")
                        .font(.subheadline.weight(.semibold))
                    ForEach(diagnostics.rejectionCounts) { item in
                        Text("\(item.reason.label): \(item.count)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("\(item.reason.label), \(item.count) rejected")
                    }
                }
                .accessibilityElement(children: .contain)
            }
        }
    }

    private var diagnosticsPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text("Diagnostics")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if let summary = model.diagnostics {
                    popoverTextButton("Copy diagnostics") { copyDiagnostics(summary) }
                        .accessibilityLabel("Copy diagnostics")
                }
            }
            if let summary = model.diagnostics {
                VStack(alignment: .leading, spacing: 6) {
                    diagnosticsRow("Version", summary.appVersion)
                    diagnosticsRow("Live sessions", "\(summary.liveSessionCount)")
                    if let history = summary.historySummaryText {
                        diagnosticsRow("History", history)
                    }
                }
                if !summary.sources.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(summary.sources.enumerated()), id: \.offset) { _, source in
                            sourceRow(source, summary: summary)
                        }
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    if summary.hasRejections {
                        ForEach(summary.rejectionCounts) { item in
                            diagnosticsRow("Rejected · \(item.reason.label)", "\(item.count)")
                        }
                    } else {
                        Text("No rejected records")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("No rejected records")
                    }
                }
                if let warning = summary.exportConflictWarning {
                    Text(warning)
                        .font(.subheadline)
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(warning)
                }
            } else {
                Text("Collecting diagnostics…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func diagnosticsRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
            Text(value)
                .font(.subheadline.monospacedDigit())
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label), \(value)")
    }

    private func sourceRow(_ source: SourceReport, summary: DiagnosticsSummary) -> some View {
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let location = source.location.map { DiagnosticsSummary.abbreviatePath($0, homePath: homePath) } ?? "in-memory"
        let diagnostics = source.diagnostics
        let status = diagnostics.directoryAvailable
            ? summary.lastScanDescription(source, nowMs: model.now)
            : "directory unavailable"
        let rejected = diagnostics.rejected.values.reduce(0, +)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(source.identifier)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Text(location)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(location)
            Text("\(diagnostics.accepted) accepted · \(diagnostics.scanned) scanned · \(rejected) rejected")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(source.identifier), \(location), \(diagnostics.accepted) accepted, \(diagnostics.scanned) scanned, \(rejected) rejected, \(status)")
    }

    private func copyDiagnostics(_ summary: DiagnosticsSummary) {
        let text = summary.redactedText(nowMs: Snapshot.monotonicMilliseconds())
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func trendsLine(_ trends: HistoryTrends) -> some View {
        let help = "Aggregate turn history recorded today on this Mac: outcomes, durations, "
            + "output tokens, model and project basename only. No prompts, tool content, paths "
            + "or session IDs; bounded to 90 days and 10,000 turns. Manage in Preferences."
        return Text(trends.compactLine())
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .help(help)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(trends.accessibilityText())
            .accessibilityHint(Text(help))
    }

    private var demoControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                demoMenuButton
                demoCycleToggle
            }
            VStack(alignment: .leading, spacing: 6) {
                demoMenuButton
                demoCycleToggle
            }
        }
        .font(.caption)
    }

    private var demoMenuButton: some View {
        PopoverMenuButton(menu: makeDemoMenu) {
            HStack(spacing: 4) {
                Text("Demo: \(model.demoState.title)")
                    .fixedSize(horizontal: true, vertical: false)
                popoverMenuChevron
            }
        }
        .accessibilityLabel("Demo state, \(model.demoState.title)")
        .accessibilityHint(Text("Opens the demo state menu."))
    }

    private var demoCycleToggle: some View {
        Toggle("Cycle", isOn: Binding(get: { model.demoCycles }, set: setCycling))
            .toggleStyle(.checkbox)
    }

    private var popoverMenuChevron: some View {
        Image(systemName: "chevron.down")
            .font(.system(size: 9, weight: .semibold))
            .accessibilityHidden(true)
    }

    private func makeDemoMenu() -> NSMenu {
        let builder = PopoverMenuBuilder(title: "Demo state")
        for state in DemoState.all {
            builder.addItem(state.title, checked: model.demoState == state) {
                demonstrate(state)
            }
        }
        return builder.menu
    }

    private var launchAtLoginHelp: String {
        model.launchAtLogin.helpText(failure: model.launchAtLoginFailure)
    }

    private var launchAtLoginNotice: String? {
        model.launchAtLogin.noticeText(failure: model.launchAtLoginFailure)
    }

    private var notificationNotice: String? {
        model.notificationPermission.noticeText(
            anyEnabled: model.preferences.anyNotificationsEnabled)
    }

    private var hotKeyHelp: String {
        model.hotKeyStatus.helpText(shortcut: .default)
    }

    private var hotKeyFailureNotice: String? {
        model.hotKeyStatus.failureNotice
    }

    private func notificationHelp(_ description: String) -> String {
        let permission = model.notificationPermission.helpText(
            anyEnabled: model.preferences.anyNotificationsEnabled)
        return "\(description) \(permission)"
    }

    private var versionLabel: some View {
        Text(model.appVersion.displayText)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .help(model.appVersion.accessibilityLabel)
            .accessibilityLabel(model.appVersion.accessibilityLabel)
    }

    private func popoverTextButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(CompactPopoverButtonStyle())
        .compactPopoverFocusRing()
    }

    private func footer() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if hasSessionControls {
                VStack(alignment: .leading, spacing: 8) {
                    footerRow { sessionControls } trailing: { preferencesTrigger }
                    footerRow { diagnosticsButton } trailing: { versionAndQuit }
                }
            } else {
                footerRow {
                    HStack(spacing: 8) {
                        diagnosticsButton
                        preferencesTrigger
                    }
                } trailing: { versionAndQuit }
            }
            if let update = model.availableUpdate,
               model.preferences.checkForUpdates,
               model.preferences.dismissedUpdateVersion != update.version {
                updateLine(update)
            }
            if model.isHomebrewInstall, !model.isDemo {
                homebrewUpdateLine
            }
            if let notice = model.homebrewUpgradeState.notice {
                noticeText(notice)
            }
            if let notice = launchAtLoginNotice {
                noticeText(notice)
            }
            if let notice = notificationNotice {
                noticeText(notice)
            }
            if let notice = hotKeyFailureNotice {
                noticeText(notice)
            }
        }
    }

    /// Leading and trailing controls on one line, stacked when they do not fit.
    private func footerRow<Leading: View, Trailing: View>(
        @ViewBuilder _ leading: () -> Leading, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        let leading = leading()
        let trailing = trailing()
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 8) {
                leading
                Spacer(minLength: 8)
                trailing
            }
            VStack(alignment: .leading, spacing: 8) {
                leading
                trailing
            }
        }
    }

    private var versionAndQuit: some View {
        HStack(alignment: .center, spacing: 8) {
            versionLabel
            quitButton
        }
    }

    private var hasSessionControls: Bool {
        model.sessions.count > 1 || model.manualID != nil
    }

    @ViewBuilder
    private var sessionControls: some View {
        if model.sessions.count > 1 {
            sessionTrigger
        } else if model.manualID != nil {
            popoverTextButton("Use Automatic") { selectIfPresent(nil) }
        }
    }

    private var sessionTrigger: some View {
        let mode = model.manualID == nil ? "Automatic" : "Manual"
        let count = model.sessions.count
        let countText = count == 1 ? "1 session" : "\(count) sessions"
        return PopoverMenuButton(menu: makeSessionMenu) {
            HStack(spacing: 4) {
                Image(systemName: "rectangle.stack")
                    .accessibilityHidden(true)
                Text("\(mode) · \(count)")
                    .fixedSize(horizontal: true, vertical: false)
                popoverMenuChevron
            }
        }
        .accessibilityLabel("Session, \(mode), \(countText)")
        .accessibilityHint(Text("Opens the session menu."))
    }

    private var preferencesTrigger: some View {
        PopoverMenuButton(menu: makePreferencesMenu) {
            HStack(spacing: 4) {
                Image(systemName: "gearshape")
                    .accessibilityHidden(true)
                Text("Preferences")
                    .fixedSize(horizontal: true, vertical: false)
                popoverMenuChevron
            }
        }
        .accessibilityLabel("Preferences")
        .help(hotKeyHelp)
        .accessibilityHint(Text("Opens the Preferences menu. \(hotKeyHelp)"))
    }

    private var diagnosticsButton: some View {
        popoverTextButton(model.showDiagnostics ? "Hide diagnostics" : "Diagnostics") {
            model.showDiagnostics.toggle()
        }
        .accessibilityLabel(model.showDiagnostics ? "Hide diagnostics" : "Show diagnostics")
    }

    private var quitButton: some View {
        popoverTextButton("Quit") { NSApplication.shared.terminate(nil) }
            .accessibilityLabel("Quit DshBar")
    }

    private func noticeText(_ notice: String) -> some View {
        Text(notice)
            .font(.subheadline)
            .foregroundStyle(Color(nsColor: .systemOrange))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(notice)
    }

    private func updateLine(_ update: AvailableUpdate) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Link(update.line, destination: update.releaseURL)
                .font(.caption)
                .accessibilityLabel(update.accessibilityLabel)
            Spacer(minLength: 4)
            popoverTextButton("Dismiss") { dismissUpdate(update.version) }
                .accessibilityLabel("Dismiss update for DshBar \(update.version)")
        }
    }

    private var homebrewUpdateLine: some View {
        let running = model.homebrewUpgradeState.isRunning
        let status = running ? "Upgrading via Homebrew…" : "Homebrew-managed"
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(status)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(running ? "Upgrading via Homebrew" : "Installed with Homebrew")
            Spacer(minLength: 4)
            popoverTextButton(running ? "Upgrading…" : "Upgrade with Homebrew") { upgradeHomebrew() }
                .disabled(running)
                .accessibilityLabel("Upgrade DshBar with Homebrew")
                .help("Runs \"brew upgrade --cask dshbar\" and relaunches DshBar.")
        }
    }

    private var visibleConnections: [AgentConnection] {
        model.agentConnections.filter {
            model.agentSetup[$0.agent] != nil
                || $0.isOffered(dismissed: model.preferences.claudeCodePromptDismissed)
        }
    }

    private var agentCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text("Connect your agents")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if visibleConnections.contains(where: { $0.isOffered(dismissed: false) && $0.state != .outdated }) {
                    popoverTextButton("Not now") { dismissAgentPrompt() }
                        .help("Hides this. You can connect agents from Preferences at any time.")
                }
            }
            ForEach(visibleConnections) { agentRow($0) }
        }
        .controlSize(.small)
    }

    private func agentRow(_ connection: AgentConnection) -> some View {
        let agent = connection.agent
        let setup = model.agentSetup[agent]
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Text(agent.name)
                    .font(.subheadline)
                Spacer(minLength: 8)
                if setup == .running {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Changing the \(agent.name) connection")
                } else if case .succeeded = setup {
                    popoverTextButton("OK") { model.agentSetup[agent] = nil }
                        .accessibilityLabel("Dismiss the \(agent.name) message")
                } else if let action = connection.actionTitle {
                    popoverTextButton(action) { changeConnection(agent, true) }
                        .accessibilityLabel("\(action) \(agent.name)")
                        .help(connectHelp(agent))
                } else if setup != nil {
                    popoverTextButton("OK") { model.agentSetup[agent] = nil }
                        .accessibilityLabel("Dismiss the \(agent.name) message")
                }
            }
            switch setup {
            case .succeeded(let nextStep, let warnings):
                agentNote(nextStep)
                ForEach(warnings, id: \.self) { noticeText($0) }
            case .failed(let message):
                noticeText(message)
            case .running:
                EmptyView()
            case nil:
                if case .unavailable(let reason) = connection.state {
                    agentNote(reason)
                } else if connection.state == .outdated {
                    agentNote("Connected, but this connection needs an update.")
                }
            }
        }
    }

    private func agentNote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func connectHelp(_ agent: Agent) -> String {
        switch agent {
        case .claudeCode: return "Adds DshBar's hooks to Claude Code's settings. Your own hooks are kept and a backup is made."
        case .codex: return "Adds DshBar's hooks to Codex. Your own hooks are kept and a backup is made."
        case .harness: return "Adds DshBar's read-only plugin to DeepSeek Harness."
        }
    }

    private func addAgentItems(to builder: PopoverMenuBuilder) {
        let connections = model.agentConnections.filter { $0.state != .notFound || $0.canDisconnect }
        guard !model.isDemo, !connections.isEmpty else { return }

        builder.addSeparator()
        builder.addHeader("Agents")
        for connection in connections {
            let agent = connection.agent
            let enabled = model.agentSetup[agent] != .running
            if case .unavailable(let reason) = connection.state {
                builder.addItem("Connect \(agent.name)", enabled: false, help: reason) {}
            } else if let action = connection.actionTitle {
                builder.addItem("\(action) \(agent.name)", enabled: enabled, help: connectHelp(agent)) {
                    changeConnection(agent, true)
                }
            }
            if connection.canDisconnect {
                builder.addItem("Disconnect \(agent.name)", enabled: enabled,
                                help: "Removes what DshBar added. Everything else stays.") {
                    changeConnection(agent, false)
                }
            }
        }
    }

    private func updatePreferences(_ mutate: (inout Preferences) -> Void) {
        var preferences = model.preferences
        mutate(&preferences)
        setPreferences(preferences)
    }

    private func togglePreference(_ keyPath: WritableKeyPath<Preferences, Bool>) {
        updatePreferences { $0[keyPath: keyPath].toggle() }
    }

    private var attentionWindowOptions: [Int] {
        let presets = Preferences.attentionWindowPresets
        let current = model.preferences.attentionWindowSeconds
        return presets.contains(current) ? presets : (presets + [current]).sorted()
    }

    private var historyHelp: String {
        "Keep aggregate turn history on this Mac (outcome, ended time, duration, output tokens, "
            + "speed, model, project basename) for up to 90 days / 10,000 turns. Derived only "
            + "from live snapshots already in memory; no prompts, tool content, paths or session "
            + "IDs. Off stops recording immediately; Erase removes stored rows."
    }

    private var herdrHelp: String {
        "In Automatic mode, show the live session in the focused Herdr tab. Manual selection "
            + "still wins. When Herdr is not running or the focused pane has no tracked session, "
            + "normal automatic priority applies."
    }

    private func makePreferencesMenu() -> NSMenu {
        let preferences = model.preferences
        let builder = PopoverMenuBuilder(title: "Preferences")

        builder.addHeader("Menu label")
        for style in MenuLabelStyle.allCases {
            builder.addItem(style.label, checked: preferences.menuLabelStyle == style) {
                updatePreferences { $0.menuLabelStyle = style }
            }
        }

        builder.addSeparator()
        let popoverHeader = model.hotKeyStatus == .registered
            ? "Popover · \(HotKeyShortcut.default.displayString)"
            : "Popover"
        builder.addHeader(popoverHeader)
        builder.addItem("Show speed", checked: preferences.showSpeed) {
            togglePreference(\.showSpeed)
        }
        builder.addItem("Show output", checked: preferences.showOutput) {
            togglePreference(\.showOutput)
        }
        builder.addItem("Show context", checked: preferences.showContext) {
            togglePreference(\.showContext)
        }
        builder.addItem("Hide project name", checked: preferences.hideProjectName) {
            togglePreference(\.hideProjectName)
        }

        builder.addSeparator()
        builder.addHeader("Automatic selection")
        builder.addItem("Follow Herdr tab", checked: preferences.followHerdrTab,
                        help: herdrHelp) {
            togglePreference(\.followHerdrTab)
        }

        builder.addSeparator()
        builder.addHeader("Attention window")
        let attentionWindows = attentionWindowOptions
        for seconds in attentionWindows {
            builder.addItem("\(seconds)s", checked: preferences.attentionWindowSeconds == seconds) {
                updatePreferences { $0.attentionWindowSeconds = seconds }
            }
        }

        builder.addSeparator()
        builder.addItem("Notify on Done", checked: preferences.notifyOnCompletion,
                        help: notificationHelp("Notify when a turn finishes with Done.")) {
            togglePreference(\.notifyOnCompletion)
        }
        builder.addItem("Notify on failure", checked: preferences.notifyOnFailure,
                        help: notificationHelp("Notify on Error, Interrupted, Limit reached or Blocked.")) {
            togglePreference(\.notifyOnFailure)
        }
        builder.addItem("Notify on approval or input", checked: preferences.notifyOnApproval,
                        help: notificationHelp("Notify when a session needs approval or input.")) {
            togglePreference(\.notifyOnApproval)
        }
        builder.addItem("Notification sound", checked: preferences.notificationSound,
                        help: notificationHelp("Play the system default sound with notifications.")) {
            togglePreference(\.notificationSound)
        }

        builder.addSeparator()
        builder.addItem("Launch at login", checked: model.launchAtLogin.isEnabled,
                        help: launchAtLoginHelp) {
            setLaunchAtLogin(!model.launchAtLogin.isEnabled)
        }
        let updateHelp = model.isHomebrewInstall
            ? "Homebrew manages updates for cask installs. Use Upgrade with Homebrew in the popover."
            : (model.updateCheckHelp
               ?? "Check GitHub releases for a newer version. Off by default; one request to api.github.com when enabled.")
        builder.addItem("Check for updates", checked: preferences.checkForUpdates,
                        enabled: !model.isHomebrewInstall, help: updateHelp) {
            togglePreference(\.checkForUpdates)
        }

        addAgentItems(to: builder)

        builder.addSeparator()
        builder.addItem("Record turn history", checked: preferences.historyEnabled,
                        help: historyHelp) {
            togglePreference(\.historyEnabled)
        }

        builder.addSeparator()
        builder.addItem("Erase history", image: popoverMenuSymbolImage("trash"),
                        help: "Remove all stored aggregate turn-history rows immediately. No prompts, tool content, paths or session IDs are ever stored.") {
            eraseHistory()
        }
        return builder.menu
    }

    private func makeSessionMenu() -> NSMenu {
        // One collision-safe label pass on invocation, shared by selection and Focus lists.
        let labels = Snapshot.sessionPickerLabels(for: model.sessions, preferences: model.preferences)
        let builder = PopoverMenuBuilder(title: "Session")
        let automaticHelp = model.preferences.followHerdrTab
            ? "Choose the displayed session automatically. The focused Herdr tab's session wins when Follow Herdr tab is on."
            : "Choose the displayed session automatically."
        builder.addItem("Automatic", checked: model.manualID == nil,
                        help: automaticHelp) {
            selectIfPresent(nil)
        }
        for snapshot in model.sessions {
            let title = sessionRow(snapshot, labels: labels)
            let id = snapshot.id
            builder.addItem(title, checked: model.manualID == id,
                            image: popoverMenuStateDot(for: snapshot), help: title) {
                selectIfPresent(id)
            }
        }
        if !model.sessions.isEmpty {
            builder.addSeparator()
            builder.addSubmenu("Focus session", help: focusHelp) { submenu in
                for snapshot in model.sessions {
                    let title = sessionFocusRow(snapshot, labels: labels)
                    let id = snapshot.id
                    submenu.addItem(title,
                                    image: popoverMenuStateDot(for: snapshot),
                                    help: "\(title). \(focusHelp)") {
                        focusSessionIfPresent(id)
                    }
                }
            }
        }
        return builder.menu
    }

    private func selectIfPresent(_ id: String?) {
        if let id, !model.sessions.contains(where: { $0.id == id }) { return }
        select(id)
    }

    private func focusSessionIfPresent(_ id: String) {
        guard model.sessions.contains(where: { $0.id == id }) else { return }
        focusSession(id)
    }

    private func sessionRow(_ snapshot: Snapshot, labels: [String: String]) -> String {
        let state = snapshot.completion?.kind.label ?? snapshot.state.label
        let showing = model.manualID == nil && model.snapshot?.id == snapshot.id
        return "\(labels[snapshot.id] ?? "Session") — \(state)\(showing ? " · showing" : "")"
    }

    private func sessionFocusRow(_ snapshot: Snapshot, labels: [String: String]) -> String {
        let state = snapshot.completion?.kind.label ?? snapshot.state.label
        return "\(labels[snapshot.id] ?? "Session") — \(state)"
    }
}

