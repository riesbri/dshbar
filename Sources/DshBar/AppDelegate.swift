import AppKit
import DshBarCore
import SwiftUI

final class ViewState: ObservableObject {
    @Published var snapshot: Snapshot?
    @Published var sessions: [Snapshot] = []
    @Published var manualID: String?
    @Published var now = Snapshot.monotonicMilliseconds()
    @Published var demoCycles = true
    @Published var diagnostics: DiagnosticsSummary?
    @Published var showDiagnostics = false
    @Published var preferences: Preferences
    @Published var launchAtLogin: LaunchAtLoginStatus = .unknown
    @Published var launchAtLoginFailure: String?
    @Published var notificationPermission: NotificationPermission = .unknown
    @Published var hotKeyStatus: HotKeyStatus = .unregistered
    @Published var availableUpdate: AvailableUpdate?
    @Published var updateCheckHelp: String?
    @Published var installKind: InstallKind = .manual
    @Published var homebrewUpgradeState: HomebrewUpgradeState = .idle
    @Published var agentConnections: [AgentConnection] = []
    @Published var agentSetup: [Agent: AgentSetupState] = [:]
    @Published var historyTrends: HistoryTrends?
    @Published var historyDiagnostics: HistoryDiagnostics?
    let appVersion: AppVersion
    let isDemo: Bool
    let demoSource: DemoSource?
    /// `DemoSource.state` is the single source of truth; the view reads it through this projection.
    var demoState: DemoState { demoSource?.state ?? .run(.ready) }
    var isHomebrewInstall: Bool { installKind.isHomebrew }
    var updateController: UpdateController { HomebrewCask.updateController(for: installKind) }

    init(isDemo: Bool, preferences: Preferences = .default,
         appVersion: AppVersion = AppVersion(shortVersion: nil, build: nil),
         installKind: InstallKind = .manual) {
        self.isDemo = isDemo
        self.preferences = preferences
        self.demoSource = isDemo ? DemoSource(initial: .run(.ready)) : nil
        self.appVersion = appVersion
        self.installKind = installKind
    }
}


final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model: ViewState
    private let preferencesStore: PreferencesStore
    private var preferencesObservation: AnyObject?
    private let historyStore: HistoryStore
    private let popover = NSPopover()
    private var item: NSStatusItem?
    private var monitor: DirectoryMonitor?
    private var ticker: Timer?
    private var demoTimer: Timer?
    private var attentionTimer: Timer?
    private var scheduledAttentionDeadline: UInt64?
    private var herdrFocusTimer: Timer?
    private var herdrFocusInFlight = false
    private var herdrFocusGeneration: UInt64 = 0
    private var herdrFocusUpdatedAt: UInt64 = 0
    private var herdrFocusedPIDs: [Int32] = []
    private let herdrFocusFreshnessMs: UInt64 = 2_500
    private let herdrFocusQueue = DispatchQueue(label: "DshBar.herdr-focus", qos: .utility)
    private lazy var herdrFocusClient = HerdrCLIClient()
    private var outsideClickMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var dismissalGeneration: UInt64 = 0
    private var selection: SessionSelection
    private var notificationPolicy: NotificationPolicy
    private let notifications = NotificationController()
    private var hasReceivedSnapshots = false
    private var pendingNotificationTargetID: String?
    private var hotKey: GlobalHotKeyController?
    private var interactionMonitor: Any?
    private var opensFromHotKey = false
    private lazy var updateChecker = UpdateChecker(
        fetcher: GitHubReleaseFetcher(currentVersion: model.appVersion.shortVersion ?? "0"))
    private lazy var widgetPublisher = WidgetPublisher()
    private var previousMenuKey: String?
    private var previousAccessibility: String?
    private lazy var idleIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "RippleTemplate", withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        return image
    }()
    private lazy var menuFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize(for: .regular), weight: .regular)

    override init() {
        let store = PreferencesStore()
        let preferences = store.load()
        preferencesStore = store
        let bundleVersion = AppVersion(
            shortVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        model = ViewState(isDemo: CommandLine.arguments.contains("--demo"), preferences: preferences,
                          appVersion: bundleVersion, installKind: HomebrewCask.detect())
        historyStore = HistoryStore()
        let startUptimeMs = Snapshot.monotonicMilliseconds()
        selection = SessionSelection(attentionWindowMs: preferences.attentionWindowMs,
                                     startUptimeMs: startUptimeMs)
        notificationPolicy = NotificationPolicy(startUptimeMs: startUptimeMs)
        super.init()
        notifications.onOpenTarget = { [weak self] in self?.openNotificationTarget($0) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.item = item
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.toolTip = model.isDemo ? "DshBar demo – simulated status" : "DshBar — dshline status"
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        refreshNotificationPermission()
        prepareHistory()
        registerHotKey()
        preferencesObservation = preferencesStore.observeChanges { [weak self] in
            DispatchQueue.main.async { self?.adoptStoredPreferences() }
        }
        refreshAgentConnections()
        if model.preferences.checkForUpdates, !model.isDemo,
           model.updateController == .manualReleaseCheck {
            performUpdateCheck()
        }
        renderMenu()
        if let source = model.demoSource {
            monitor = DirectoryMonitor(sources: [source]) { [weak self] in self?.receive($0) }
            setCycling(true)
            NSApplication.shared.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
                guard let self, !self.popover.isShown else { return }
                self.togglePopover()
            }
        } else {
            monitor = DirectoryMonitor(sources: StatusSources.standard()) { [weak self] in self?.receive($0) }
            refreshDiagnostics(liveSessions: 0)
            publishWidgetSnapshot()
            if model.preferences.followHerdrTab {
                startHerdrFocusPolling()
            }
        }
    }

    private func refreshDiagnostics(liveSessions: Int) {
        let version = model.appVersion.shortVersion ?? "unknown"
        // Own-environment fallback only: a Finder-launched host conflict is derived by
        // DiagnosticsSummary from observed v1 source records.
        let conflict = ProcessInfo.processInfo.environment["DSHLINE_STATUS_EXPORT"] == "1"
        let history = model.historyDiagnostics
        model.diagnostics = DiagnosticsSummary(appVersion: version,
                                               sources: monitor?.sourceReports ?? [],
                                               liveSessionCount: liveSessions,
                                               environmentExportConflict: conflict,
                                               historyRowCount: history?.rows,
                                               historyFileBytes: history?.bytes)
    }

    // MARK: - Aggregate turn history

    private func prepareHistory() {
        guard !model.isDemo else { return }
        if model.preferences.historyEnabled {
            do {
                _ = try historyStore.load()
                refreshHistoryUI()
            } catch {
                // History is best-effort; a store failure never affects live status.
                model.historyTrends = nil
            }
        } else {
            model.historyTrends = nil
            model.historyDiagnostics = try? historyStore.readOnlyDiagnostics()
        }
    }

    private func refreshHistoryUI() {
        guard model.preferences.historyEnabled else {
            model.historyTrends = nil
            return
        }
        model.historyTrends = try? historyStore.trends(for: .today)
        model.historyDiagnostics = try? historyStore.diagnostics()
    }

    private func recordHistory(_ snapshots: [Snapshot]) {
        guard !model.isDemo, model.preferences.historyEnabled else { return }
        do {
            let added = try historyStore.ingest(snapshots, hideProjectName: model.preferences.hideProjectName)
            if added > 0 {
                refreshHistoryUI()
            }
        } catch {
            // Best-effort: never crash or block the live UI when the store is unavailable.
        }
    }

    private func eraseHistory() {
        guard !model.isDemo else { return }
        do {
            try historyStore.erase()
            model.historyTrends = nil
            model.historyDiagnostics = HistoryDiagnostics(rows: 0, bytes: 0)
        } catch {
            // Best-effort; leave the UI showing the last known state.
        }
        refreshDiagnostics(liveSessions: model.sessions.count)
    }

    @objc private func togglePopover() {
        opensFromHotKey = false
        togglePopoverInternal()
    }

    private func togglePopoverFromHotKey() {
        opensFromHotKey = true
        togglePopoverInternal()
    }

    private func togglePopoverInternal() {
        if popover.isShown { popover.performClose(nil); return }
        guard let button = item?.button else { return }
        if popover.contentViewController == nil {
            popover.contentViewController = NSHostingController(rootView: StatusPopover(
                model: model,
                select: { [weak self] in self?.select($0) },
                demonstrate: { [weak self] in self?.demonstrate($0, pause: true) },
                setCycling: { [weak self] in self?.setCycling($0) },
                setPreferences: { [weak self] in self?.setPreferences($0) },
                setLaunchAtLogin: { [weak self] in self?.setLaunchAtLogin($0) },
                focusSession: { [weak self] in self?.focusSession(snapshotID: $0) },
                dismissUpdate: { [weak self] in self?.dismissUpdate($0) },
                upgradeHomebrew: { [weak self] in self?.upgradeWithHomebrew() },
                changeConnection: { [weak self] in self?.changeConnection($0, install: $1) },
                dismissAgentPrompt: { [weak self] in self?.dismissAgentPrompt() },
                eraseHistory: { [weak self] in self?.eraseHistory() }))
        }
        model.now = Snapshot.monotonicMilliseconds()
        refreshHistoryUI() // "Today" must roll over even when no new turn has been recorded.
        refreshDiagnostics(liveSessions: model.sessions.count)
        refreshAgentConnections()
        // Re-read the real system login-item status each time the popover opens so changes made
        // in System Settings while DshBar runs are visible without toggling. This is a
        // non-prompting SMAppService status read, not a registration attempt or blocking wait;
        // the launch path intentionally does not read it before the popover is opened.
        refreshLaunchAtLogin(clearFailure: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        updateTicker()
    }

    func popoverDidClose(_ notification: Notification) {
        model.now = Snapshot.monotonicMilliseconds()
        refreshDiagnostics(liveSessions: model.sessions.count)
        // Resume normal automatic priority after inspection.
        if !model.isDemo, !model.sessions.isEmpty {
            applySelection()
        } else {
            updateTicker()
        }
    }

    func popoverDidShow(_ notification: Notification) {
        refreshNotificationPermission()
        // A status-item click is a normal focus request: activate DshBar and make the popover
        // key so its local key monitor receives ←/→ and Esc. A global hotkey deliberately only
        // toggles visibility and leaves focus in the foreground app; if DshBar was already
        // active, make the popover key without changing the foreground app. Clicking inside a
        // hotkey-opened popover is handled by the interaction monitor as an explicit focus
        // request (click-to-activate), so arrow/Esc work only after that click.
        if !opensFromHotKey {
            activatePopoverForInteraction()
        } else if NSApp.isActive {
            popover.contentViewController?.view.window?.makeKey()
        }
        installInteractionMonitor()
        // A displayed completion is acknowledged by opening the popover: its attention timer is
        // cancelled, but the completed session stays selected so its Done record and retained
        // metrics can be inspected. Selection may move on a later snapshot update.
        if !model.isDemo {
            model.now = Snapshot.monotonicMilliseconds()
            refreshDiagnostics(liveSessions: model.sessions.count)
            model.snapshot = selection.markDisplayedCompletionSeen(now: model.now)
            model.manualID = selection.manualID
            publishWidgetSnapshot()
            renderMenu()
            updateTicker()
            updateAttentionTimer()
        }
        // .transient only sees interactions routed through this app. A status-item popover is
        // normally shown while another app is active, so AppKit never receives the outside
        // clicks. A mouse-only global monitor supplies those clicks, and an activation observer
        // covers app switching such as Command-Tab. Both exist only while the popover is open.
        // Mouse-only global monitors do not require Accessibility or Input Monitoring.
        let generation = dismissalGeneration
        if activationObserver == nil {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] notification in
                guard let self, self.dismissalGeneration == generation, self.popover.isShown else { return }
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                self.popover.performClose(nil)
            }
        }
        if outsideClickMonitor == nil {
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
                guard let self, self.dismissalGeneration == generation, self.popover.isShown else { return }
                // The status item's action owns this click and toggles the popover.
                if event.type == .leftMouseDown, self.statusItemContains(event) { return }
                self.popover.performClose(nil)
            }
        }
    }

    func popoverWillClose(_ notification: Notification) {
        PopoverMenuPresenter.shared.cancelAll()
        removeDismissalObservers()
        removeInteractionMonitor()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if !model.isDemo {
            widgetPublisher.publish(snapshot: nil, now: 0, preferences: model.preferences)
        }
        PopoverMenuPresenter.shared.cancelAll()
        removeDismissalObservers()
        removeInteractionMonitor()
        hotKey?.unregister()
        hotKey = nil
        attentionTimer?.invalidate()
        attentionTimer = nil
        stopHerdrFocusPolling()
    }

    private func removeDismissalObservers() {
        dismissalGeneration &+= 1
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        outsideClickMonitor = nil
    }

    private func statusItemContains(_ event: NSEvent) -> Bool {
        // Global monitor events are not tied to a window, so locationInWindow is in screen
        // coordinates.
        guard let button = item?.button, let window = button.window else { return false }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return frame.contains(event.locationInWindow)
    }

    private func receive(_ snapshots: [Snapshot]) {
        hasReceivedSnapshots = true
        model.sessions = snapshots
        recordHistory(snapshots)
        refreshDiagnostics(liveSessions: snapshots.count)
        applySelection()
        processNotifications(snapshots)
        if let targetID = pendingNotificationTargetID {
            pendingNotificationTargetID = nil
            if let snapshotID = NotificationTargetPolicy.resolvedPending(targetID: targetID,
                                                                         liveSessions: snapshots) {
                focusSession(snapshotID: snapshotID)
            }
        }
    }

    private func select(_ id: String?) {
        selection.select(id)
        applySelection()
        // Restoring Automatic should reflect the current Herdr tab promptly rather than
        // waiting for the next one-second poll.
        if id == nil, model.preferences.followHerdrTab {
            pollHerdrFocus()
        }
    }

    private func applySelection() {
        model.now = Snapshot.monotonicMilliseconds()
        let focusedID = model.preferences.followHerdrTab && herdrFocusIsFresh(at: model.now)
            ? HerdrFocusResolver.sessionID(foregroundPIDs: herdrFocusedPIDs,
                                           snapshots: model.sessions)
            : nil
        model.snapshot = selection.update(model.sessions, now: model.now,
                                          holdCompletion: popover.isShown,
                                          focusedSessionID: focusedID)
        model.manualID = selection.manualID
        publishWidgetSnapshot()
        renderMenu()
        updateTicker()
        updateAttentionTimer()
    }

    // MARK: - Herdr focus tracking

    private func herdrFocusIsFresh(at now: UInt64) -> Bool {
        herdrFocusUpdatedAt > 0 && now >= herdrFocusUpdatedAt
            && now - herdrFocusUpdatedAt <= herdrFocusFreshnessMs
    }

    private func startHerdrFocusPolling() {
        guard !model.isDemo, model.preferences.followHerdrTab else {
            stopHerdrFocusPolling()
            return
        }
        guard herdrFocusTimer == nil else {
            pollHerdrFocus()
            return
        }
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(herdrFocusTick),
                          userInfo: nil, repeats: true)
        timer.tolerance = 0.2
        herdrFocusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        pollHerdrFocus()
    }

    private func stopHerdrFocusPolling() {
        herdrFocusTimer?.invalidate()
        herdrFocusTimer = nil
        herdrFocusGeneration &+= 1
        herdrFocusInFlight = false
        herdrFocusUpdatedAt = 0
        herdrFocusedPIDs = []
    }

    @objc private func herdrFocusTick() {
        pollHerdrFocus()
    }

    private func pollHerdrFocus() {
        // Each lookup spawns the Herdr CLI twice. Focus only decides between several sessions
        // in Automatic mode, so skip the lookup when it cannot change what is displayed.
        guard !model.isDemo, model.preferences.followHerdrTab,
              selection.manualID == nil, model.sessions.count > 1,
              !herdrFocusInFlight else { return }
        herdrFocusInFlight = true
        let generation = herdrFocusGeneration
        let client = herdrFocusClient
        herdrFocusQueue.async { [weak self] in
            let pane = client.fetchFocusedPane()
            DispatchQueue.main.async {
                guard let self, self.herdrFocusGeneration == generation else { return }
                self.herdrFocusInFlight = false
                guard !self.model.isDemo, self.model.preferences.followHerdrTab else { return }
                // After a pause in polling the selection was computed without focus, so an
                // unchanged PID list still has to be applied.
                let wasFresh = self.herdrFocusIsFresh(at: Snapshot.monotonicMilliseconds())
                self.herdrFocusUpdatedAt = Snapshot.monotonicMilliseconds()
                let pids = pane?.foregroundPIDs ?? []
                let changed = pids != self.herdrFocusedPIDs
                self.herdrFocusedPIDs = pids
                // A manual selection made while the lookup ran keeps its display.
                if changed || !wasFresh, self.selection.manualID == nil {
                    self.applySelection()
                }
            }
        }
    }

    /// Publish the selected-session projection only when its content changed. Cleared on
    /// termination so a quit DshBar cannot leave a stale active widget from an old run.
    private func publishWidgetSnapshot() {
        guard !model.isDemo else { return }
        widgetPublisher.publish(snapshot: model.snapshot, now: model.now, preferences: model.preferences)
    }

    private func registerHotKey() {
        let controller = GlobalHotKeyController { [weak self] in self?.togglePopoverFromHotKey() }
        let failure = controller.register(.default)
        hotKey = controller
        model.hotKeyStatus = failure.map { .failed($0) } ?? .registered
    }

    private func activatePopoverForInteraction() {
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        popover.contentViewController?.view.window?.makeKey()
    }

    private func installInteractionMonitor() {
        guard interactionMonitor == nil else { return }
        // Key events only reach a local monitor while DshBar is active/key. A left click inside
        // the popover (for example after a non-activating hotkey open) is an explicit focus
        // request, so activate and make the popover key before letting the click reach its
        // control. Clicks on the status item are left to its own action.
        interactionMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown]
        ) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            if event.type == .leftMouseDown {
                let popoverWindow = self.popover.contentViewController?.view.window
                if let popoverWindow, event.window === popoverWindow {
                    self.activatePopoverForInteraction()
                }
                return event
            }
            return self.handleKeyDown(event) ? nil : event
        }
    }

    private func removeInteractionMonitor() {
        if let interactionMonitor {
            NSEvent.removeMonitor(interactionMonitor)
        }
        interactionMonitor = nil
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        // Plain keys only; arrow events also carry .numericPad/.function, so ignore just the
        // command/control/option/shift modifiers. Only local events from the focused popover
        // reach this monitor: the status-item click or a click inside the popover activates
        // DshBar, and a hotkey-open intentionally leaves keys with the foreground app. Normal
        // typing in other apps is never observed or blocked.
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.isEmpty else { return false }
        switch event.keyCode {
        case 123: // ← (kVK_LeftArrow)
            cycleSession(.previous)
            return true
        case 124: // → (kVK_RightArrow)
            cycleSession(.next)
            return true
        case 53: // Esc (kVK_Escape)
            popover.performClose(nil)
            return true
        default:
            return false
        }
    }

    private func cycleSession(_ direction: SessionCycler.Direction) {
        guard popover.isShown else { return }
        let currentID = selection.manualID ?? selection.currentID
        let result = SessionCycler.cycle(currentID: currentID, sessions: model.sessions,
                                         direction: direction)
        guard result.changed, let id = result.id else { return }
        // Cycling sets a manual selection through SessionSelection.select; Automatic remains
        // available through the existing session menu / Use Automatic control.
        select(id)
    }

    private func openNotificationTarget(_ snapshotID: String) {
        switch NotificationTargetPolicy.openTarget(snapshotID: snapshotID,
                                                   liveSessions: model.sessions,
                                                   hasReceivedSnapshots: hasReceivedSnapshots) {
        case .focus(let target):
            focusSession(snapshotID: target)
        case .pending(let target):
            // A notification click can relaunch DshBar before the initial directory scan.
            pendingNotificationTargetID = target
        case .none:
            break
        }
    }

    private func focusSession(snapshotID: String) {
        guard !model.isDemo, let snapshot = model.sessions.first(where: { $0.id == snapshotID }),
              ProcessIdentity.live(pid: snapshot.pid) == snapshot.identity else { return }
        SessionFocus.focus(snapshot: snapshot)
    }

    private func refreshLaunchAtLogin(clearFailure: Bool = false) {
        // A previous toggle's failure notice is only relevant to that attempt. Opening the
        // popover starts from the authoritative system status (whose requiresApproval notice is
        // calm and persistent), so a stale failure cannot linger after the user changes Login
        // Items in System Settings. A failure from the current toggle is kept until the next open.
        if clearFailure { model.launchAtLoginFailure = nil }
        model.launchAtLogin = LoginItemController.status
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        model.launchAtLoginFailure = LoginItemController.setEnabled(enabled)
        // Always re-read the system status; a successful call is not proof the login item is on
        // (for example SMAppService can move to requiresApproval).
        refreshLaunchAtLogin()
    }

    private func setPreferences(_ preferences: Preferences) {
        preferencesStore.save(preferences)
        applyPreferences(preferences)
    }

    /// Picks up preferences written by another process, such as `dshbar preferences import`, so a
    /// later change in the app does not overwrite them. The app's own saves are already applied.
    private func adoptStoredPreferences() {
        guard let stored = preferencesStore.loadStored(), stored != model.preferences else { return }
        applyPreferences(stored)
    }

    private func applyPreferences(_ preferences: Preferences) {
        let previous = model.preferences
        model.preferences = preferences
        // The attention window is live selection state; apply it and recompute immediately.
        selection.setAttentionWindowMs(preferences.attentionWindowMs)
        if previous.followHerdrTab != preferences.followHerdrTab {
            if preferences.followHerdrTab {
                startHerdrFocusPolling()
            } else {
                stopHerdrFocusPolling()
            }
        }
        applySelection()
        updateNotificationAuthorization(previous: previous, current: preferences)
        if previous.historyEnabled != preferences.historyEnabled {
            if !model.isDemo {
                if preferences.historyEnabled {
                    do {
                        // Mark the re-enable boundary before ingesting the current snapshots so
                        // still-live completions and turns from while recording was off are skipped
                        // while existing earlier history and new completions remain.
                        _ = try historyStore.markIgnoreBeforeNow()
                        _ = try historyStore.load()
                        _ = try historyStore.ingest(model.sessions,
                                                    hideProjectName: preferences.hideProjectName)
                        refreshHistoryUI()
                    } catch {
                        model.historyTrends = nil
                    }
                } else {
                    // Persist the disabled-period boundary; best-effort because recording is already off.
                    _ = try? historyStore.markIgnoreBeforeNow()
                    model.historyTrends = nil
                }
            } else {
                model.historyTrends = nil
            }
            refreshDiagnostics(liveSessions: model.sessions.count)
        }
        if previous.checkForUpdates != preferences.checkForUpdates {
            if preferences.checkForUpdates {
                performUpdateCheck()
            } else {
                model.availableUpdate = nil
                model.updateCheckHelp = nil
            }
        } else if let update = model.availableUpdate,
                  preferences.dismissedUpdateVersion == update.version {
            model.availableUpdate = nil
        }
    }

    private func dismissUpdate(_ version: String) {
        var preferences = model.preferences
        preferences.dismissedUpdateVersion = version
        model.availableUpdate = nil
        setPreferences(preferences)
    }

    // MARK: - Agent connections

    private var isRefreshingAgentConnections = false
    private var needsAnotherAgentRefresh = false

    private func refreshAgentConnections() {
        guard !model.isDemo else { return }
        // The check in flight may predate a change that just finished, so run once more after it.
        guard !isRefreshingAgentConnections else {
            needsAnotherAgentRefresh = true
            return
        }
        isRefreshingAgentConnections = true
        let bundleURL = Bundle.main.bundleURL
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let connections = AgentConnections.detect(appBundleURL: bundleURL)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingAgentConnections = false
                if self.needsAnotherAgentRefresh {
                    self.needsAnotherAgentRefresh = false
                    self.refreshAgentConnections()
                } else {
                    self.model.agentConnections = connections
                }
            }
        }
    }

    private func changeConnection(_ agent: Agent, install: Bool) {
        guard !model.isDemo, model.agentSetup[agent] != .running,
              let connection = model.agentConnections.first(where: { $0.agent == agent }),
              install ? connection.actionTitle != nil : connection.canDisconnect else { return }
        guard agent == .harness, let harnessURL = AgentConnections.desktopHarnessURL(),
              let harness = HarnessDesktop.running else {
            model.agentSetup[agent] = .running
            runSetup(connection, install: install)
            return
        }
        guard HarnessDesktop.confirmQuit() else { return }
        model.agentSetup[agent] = .running
        HarnessDesktop.quit(harness) { [weak self] didQuit in
            guard let self else { return }
            guard didQuit else {
                self.model.agentSetup[agent] = .failed("DeepSeek Harness is still open. Quit it, then try again.")
                return
            }
            self.runSetup(connection, install: install) {
                NSWorkspace.shared.openApplication(at: harness.bundleURL ?? harnessURL, configuration: .init())
            }
        }
    }

    private func runSetup(_ connection: AgentConnection, install: Bool, then finish: (() -> Void)? = nil) {
        AgentSetup.run(connection, install: install, appBundleURL: Bundle.main.bundleURL) { [weak self] result in
            finish?()
            guard let self else { return }
            var result = result
            if finish != nil, case .succeeded(_, let warnings) = result { // Already reopened.
                result = .succeeded(nextStep: install ? "Connected. New sessions appear here." : "Disconnected.",
                                    warnings: warnings)
            }
            self.model.agentSetup[connection.agent] = result
            self.refreshAgentConnections()
        }
    }

    private func dismissAgentPrompt() {
        guard !model.preferences.claudeCodePromptDismissed else { return }
        var preferences = model.preferences
        preferences.claudeCodePromptDismissed = true
        setPreferences(preferences)
    }

    private func upgradeWithHomebrew() {
        guard !model.isDemo, model.isHomebrewInstall,
              model.homebrewUpgradeState != .running else { return }
        model.homebrewUpgradeState = .running
        HomebrewUpdater.upgrade { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.model.homebrewUpgradeState = .idle
                HomebrewUpdater.relaunch(bundleURL: Bundle.main.bundleURL)
                NSApp.terminate(nil)
            case .failure(let error):
                self.model.homebrewUpgradeState = .failed(error.userMessage)
            }
        }
    }

    private func performUpdateCheck() {
        guard !model.isDemo, model.updateController == .manualReleaseCheck else {
            model.availableUpdate = nil
            model.updateCheckHelp = nil
            return
        }
        let version = model.appVersion.shortVersion ?? "0"
        let dismissed = model.preferences.dismissedUpdateVersion
        let checker = updateChecker
        Task { [weak self] in
            let outcome = await checker.check(currentVersion: version, dismissedVersion: dismissed)
            await MainActor.run { [weak self] in
                guard let self, self.model.preferences.checkForUpdates else { return }
                self.model.availableUpdate = outcome.available
                self.model.updateCheckHelp = outcome.helpText
            }
        }
    }

    private func refreshNotificationPermission() {
        notifications.currentPermission { [weak self] permission in
            self?.model.notificationPermission = permission
        }
    }

    private func requestNotificationAuthorization() {
        notifications.requestAuthorizationIfNeeded { [weak self] permission in
            self?.model.notificationPermission = permission
        }
    }

    private func updateNotificationAuthorization(previous: Preferences, current: Preferences) {
        let change = Preferences.notificationChange(from: previous, to: current)
        if change.clearPending {
            notifications.clearPending()
        }
        if change.requestAuthorization {
            requestNotificationAuthorization()
        }
    }

    private func processNotifications(_ snapshots: [Snapshot]) {
        let decisions = notificationPolicy.update(snapshots, popoverOpen: popover.isShown,
                                                  preferences: model.preferences)
        for decision in decisions.notifications {
            notifications.post(decision)
        }
        notifications.withdraw(identifiers: decisions.withdrawnIdentifiers)
    }

    private func demonstrate(_ demo: DemoState, pause: Bool = false) {
        if pause { setCycling(false) }
        let now = Snapshot.monotonicMilliseconds()
        model.demoSource?.update(demo, now: now)
        model.now = now
    }

    private func setCycling(_ enabled: Bool) {
        model.demoCycles = enabled
        demoTimer?.invalidate()
        demoTimer = nil
        if enabled {
            let timer = Timer(timeInterval: 5, target: self, selector: #selector(advanceDemo), userInfo: nil, repeats: true)
            demoTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    @objc private func advanceDemo() {
        let states = DemoState.all
        let current = states.firstIndex(of: model.demoState) ?? 0
        demonstrate(states[(current + 1) % states.count])
    }

    private var menuNeedsPhaseTime: Bool {
        model.preferences.menuLabelStyle == .stateAndTimer
            && (model.snapshot.map { $0.state.showsMenuTimer && $0.phaseElapsedMs != nil } ?? false)
    }

    private var detailNeedsTurnTime: Bool {
        popover.isShown && (model.snapshot.map { $0.state.advancesTurnTimer && $0.turnElapsedMs != nil } ?? false)
    }

    /// While the popover is open the existing conditional 1 Hz ticker refreshes diagnostics
    /// from DirectoryMonitor.sourceReports and advances `now`, so rejection counts and
    /// "last scan" ages cannot freeze when snapshots are unchanged. Closing the popover
    /// returns to the original menu-only ticker conditions (no new closed-app timer).
    private var diagnosticsNeedsRefresh: Bool {
        popover.isShown
    }

    private func updateTicker() {
        if menuNeedsPhaseTime || detailNeedsTurnTime || diagnosticsNeedsRefresh {
            guard ticker?.timeInterval != 1 else { return }
            ticker?.invalidate()
            let timer = Timer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
            timer.tolerance = 0.2
            ticker = timer
            RunLoop.main.add(timer, forMode: .common)
        } else {
            ticker?.invalidate()
            ticker = nil
        }
    }

    @objc private func tick() {
        let now = Snapshot.monotonicMilliseconds()
        if popover.isShown {
            model.now = now
            refreshDiagnostics(liveSessions: model.sessions.count)
        } else if detailNeedsTurnTime {
            model.now = now
        }
        renderMenu(now: now)
    }

    /// One cancellable one-shot timer, re-armed only while the attention tier is overriding
    /// active work. There is deliberately no periodic attention ticker.
    private func updateAttentionTimer() {
        guard selection.attentionOverridesActiveWork, let deadline = selection.attentionDeadline else {
            attentionTimer?.invalidate()
            attentionTimer = nil
            scheduledAttentionDeadline = nil
            return
        }
        guard attentionTimer == nil || scheduledAttentionDeadline != deadline else { return }
        attentionTimer?.invalidate()
        let now = Snapshot.monotonicMilliseconds()
        let delay = deadline > now ? Double(deadline - now) / 1_000 : 0.001
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            self?.attentionExpired()
        }
        timer.tolerance = min(0.05, delay / 10)
        attentionTimer = timer
        scheduledAttentionDeadline = deadline
        RunLoop.main.add(timer, forMode: .common)
    }

    private func attentionExpired() {
        attentionTimer = nil
        scheduledAttentionDeadline = nil
        model.now = Snapshot.monotonicMilliseconds()
        model.snapshot = selection.expireAttention(now: model.now)
        model.manualID = selection.manualID
        publishWidgetSnapshot()
        renderMenu()
        updateTicker()
        updateAttentionTimer()
    }

    private func renderMenu(now: UInt64 = Snapshot.monotonicMilliseconds()) {
        guard let button = item?.button else { return }
        let snapshot = model.snapshot
        let preferences = model.preferences
        let presentation = snapshot?.presentation(now: now, preferences: preferences)
        let marker = presentation?.statusSymbol ?? "◇"
        let label = (model.isDemo ? "Demo · " : "")
            + (snapshot?.menuLabel(now: now, preferences: preferences) ?? "Idle")
        let visibleKey = "\(marker)|\(label)|\(accentKey(presentation))"
        let accessibility = "DshBar: "
            + (presentation?.menuAccessibilitySummary(phaseElapsedMs: snapshot?.phaseDuration(now: now))
               ?? "No active session")

        if visibleKey != previousMenuKey {
            previousMenuKey = visibleKey
            // Ready is a live session. Only the no-session item uses the template image.
            let icon = snapshot == nil ? idleIcon : nil
            if button.image !== icon {
                button.image = icon
                button.imagePosition = icon == nil ? .noImage : .imageLeading
            }
            let title = NSMutableAttributedString()
            if icon == nil {
                title.append(NSAttributedString(string: "\(marker) ", attributes: [
                    .font: menuFont, .foregroundColor: accentNSColor(presentation)
                ]))
            }
            // Leave the text foreground to the status bar's native highlight/appearance handling.
            title.append(NSAttributedString(string: label, attributes: [.font: menuFont]))
            button.attributedTitle = title
        }
        if accessibility != previousAccessibility {
            previousAccessibility = accessibility
            button.setAccessibilityLabel(accessibility)
        }
    }

    private func accentKey(_ presentation: SessionPresentation?) -> String {
        if let kind = presentation?.completionKind { return "completion:\(kind)" }
        return "state:\(presentation?.state.rawValue ?? "none")"
    }
}

