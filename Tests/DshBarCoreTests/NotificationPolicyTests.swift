import Foundation
import Testing
@testable import DshBarCore

@Suite
struct NotificationPolicyTests {
    // MARK: - Preferences

    @Test func testNotificationPreferencesDefaultOffAndRoundTrip() throws {
        let defaults = Preferences.default
        #expect(!defaults.notifyOnCompletion)
        #expect(!defaults.notifyOnFailure)
        #expect(!defaults.notifyOnApproval)
        #expect(!defaults.notificationSound)
        #expect(!defaults.anyNotificationsEnabled)
        #expect(Preferences.currentVersion == 1)

        let prefs = Preferences(notifyOnCompletion: true, notifyOnFailure: true,
                                notifyOnApproval: true, notificationSound: true)
        #expect(prefs.anyNotificationsEnabled)
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(Preferences.self, from: data)
        #expect(decoded == prefs)
        #expect(decoded.notifyOnCompletion && decoded.notifyOnFailure
                && decoded.notifyOnApproval && decoded.notificationSound)

        // Older version-1 data without the new keys still decodes, with notifications off.
        let partial = try JSONDecoder().decode(
            Preferences.self, from: Data(#"{"version":1,"showSpeed":false}"#.utf8))
        #expect(!partial.showSpeed)
        #expect(!partial.notifyOnCompletion && !partial.notifyOnFailure
                && !partial.notifyOnApproval && !partial.notificationSound)
        #expect(!partial.anyNotificationsEnabled)

        // Sound alone enables no notification event category, but still counts as an enabled
        // notification option for permission help/notice and lazy authorization.
        let soundOnly = Preferences(notificationSound: true)
        #expect(!soundOnly.anyNotificationCategoriesEnabled)
        #expect(soundOnly.anyNotificationsEnabled)
        #expect(Preferences(notifyOnFailure: true).anyNotificationCategoriesEnabled)
        #expect(Preferences(notifyOnFailure: true).anyNotificationsEnabled)

        let suite = temporaryDefaultsSuite("dshbar-notification-prefs-test")
        let userDefaults = try #require(UserDefaults(suiteName: suite))
        defer { removeDefaultsSuite(userDefaults, suite) }
        let store = PreferencesStore(defaults: userDefaults, key: "preferences-test")
        store.save(prefs)
        #expect(store.load() == prefs)
    }

    // MARK: - Completion dedupe and transitions

    @Test func testInitialScanSuppressesExistingCompletions() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        let prefs = Preferences(notifyOnCompletion: true, notifyOnApproval: true)
        let oldDone = try settled(id: "old", ended: 500)
        let oldApproval = try makeSnapshot(id: "approval", state: "approval")
        #expect(policy.update([oldDone, oldApproval], popoverOpen: false, preferences: prefs).isEmpty)
        #expect(policy.rememberedCompletionCount == 1)
        #expect(policy.activeApprovalCount == 1)

        // Repeats of the initial records still do not notify.
        #expect(policy.update([oldDone, oldApproval], popoverOpen: false, preferences: prefs).isEmpty)
    }

    @Test func testCompletionNotifiesOncePerKeyAndIgnoresChurn() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        let prefs = Preferences(notifyOnCompletion: true)
        _ = policy.update([], popoverOpen: false, preferences: prefs)

        let done = try settled(id: "done-session", turn: 2, ended: 500,
                               fields: ["project": "Demo Project", "model": "Demo Model"])
        let first = policy.update([done], popoverOpen: false, preferences: prefs).notifications
        #expect(first.count == 1)
        let event = try #require(first.first)
        #expect(event.kind == .completion(.done))
        #expect(event.snapshotID == "done-session")
        #expect(event.title == "Done")
        #expect(event.body == "Demo Project · Demo Model")
        #expect(!event.playSound)
        #expect(event.identifier.contains("done-session"))
        #expect(event.identifier.contains("2"))

        // Repeated identical record.
        #expect(policy.update([done], popoverOpen: false, preferences: prefs).isEmpty)
        // Revision-only / observation churn.
        let churn = try settled(id: "done-session", turn: 2, ended: 500, observed: 900,
                                revision: 7,
                                fields: ["project": "Demo Project", "model": "Demo Model"])
        #expect(policy.update([churn], popoverOpen: false, preferences: prefs).isEmpty)
        // Same CompletionKey with a changed outcome is still the same receipt.
        let changedOutcome = try settled(id: "done-session", outcome: "error", turn: 2,
                                         ended: 600)
        #expect(policy.update([changedOutcome], popoverOpen: false, preferences: prefs).isEmpty)
        // A new turn in the same session is a new key and does notify.
        let nextTurn = try settled(id: "done-session", turn: 3, ended: 700)
        #expect(policy.update([nextTurn], popoverOpen: false, preferences: prefs).notifications.count == 1)
    }

    @Test func testCompletionPredatingLaunchIsSuppressed() throws {
        var policy = NotificationPolicy(startUptimeMs: 1_000)
        let prefs = Preferences(notifyOnCompletion: true)
        _ = policy.update([], popoverOpen: false, preferences: prefs)

        let old = try settled(id: "old", ended: 999)
        #expect(policy.update([old], popoverOpen: false, preferences: prefs).isEmpty)
        #expect(policy.update([old], popoverOpen: false, preferences: prefs).isEmpty)

        let atLaunch = try settled(id: "at-launch", ended: 1_000)
        #expect(policy.update([old, atLaunch], popoverOpen: false, preferences: prefs).notifications.count == 1)
    }

    @Test func testDisabledCategoriesRecordReceiptsWithoutReplay() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        let done = try settled(id: "done", ended: 500)
        let off = Preferences.default
        _ = policy.update([], popoverOpen: false, preferences: off)

        #expect(policy.update([done], popoverOpen: false, preferences: off).isEmpty)
        // Enabling later must not replay a completion that was already observed.
        let enabled = Preferences(notifyOnCompletion: true)
        #expect(policy.update([done], popoverOpen: false, preferences: enabled).isEmpty)
        #expect(policy.rememberedCompletionCount == 1)
    }

    @Test func testFailureCategoryCoversTerminalFailuresOnly() throws {
        #expect(CompletionKind.done.isNotifiableFailure == false)
        #expect(CompletionKind.unknown.isNotifiableFailure == false)
        for kind: CompletionKind in [.interrupted, .error, .limitReached, .blocked] {
            #expect(kind.isNotifiableFailure)
        }

        let outcomes: [(CompletionKind, String)] = [
            (.done, "completed"),
            (.interrupted, "interrupted"),
            (.error, "error"),
            (.limitReached, "max-tokens"),
            (.blocked, "blocked"),
            (.unknown, "something-new"),
        ]
        var policy = NotificationPolicy(startUptimeMs: 100)
        let failurePrefs = Preferences(notifyOnFailure: true)
        _ = policy.update([], popoverOpen: false, preferences: failurePrefs)
        for (index, entry) in outcomes.enumerated() {
            let snapshot = try settled(id: "s-\(index)", outcome: entry.1,
                                       turn: UInt64(index + 1), ended: 200)
            let decisions = policy.update([snapshot], popoverOpen: false,
                                          preferences: failurePrefs).notifications
            if entry.0.isNotifiableFailure {
                #expect(decisions.count == 1, "\(entry.1)")
                #expect(decisions.first?.kind == .completion(entry.0))
                #expect(decisions.first?.title == entry.0.label)
            } else {
                #expect(decisions.isEmpty, "\(entry.1)")
            }
        }

        // Completion-only prefs notify Done but not failures.
        var donePolicy = NotificationPolicy(startUptimeMs: 100)
        let donePrefs = Preferences(notifyOnCompletion: true)
        _ = donePolicy.update([], popoverOpen: false, preferences: donePrefs)
        let error = try settled(id: "err", outcome: "error", ended: 200)
        #expect(donePolicy.update([error], popoverOpen: false, preferences: donePrefs).isEmpty)
        let done = try settled(id: "ok", outcome: "completed", ended: 200)
        #expect(donePolicy.update([done], popoverOpen: false, preferences: donePrefs).notifications.count == 1)
    }

    @Test func testPopoverOpenSuppressesCompletionAndApprovalWithoutReplay() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        let prefs = Preferences(notifyOnCompletion: true, notifyOnApproval: true)
        _ = policy.update([], popoverOpen: false, preferences: prefs)

        let done = try settled(id: "done", ended: 200)
        #expect(policy.update([done], popoverOpen: true, preferences: prefs).isEmpty)
        #expect(policy.update([done], popoverOpen: false, preferences: prefs).isEmpty)

        let approval = try makeSnapshot(id: "approval", state: "approval")
        #expect(policy.update([done, approval], popoverOpen: true, preferences: prefs).isEmpty)
        #expect(policy.update([done, approval], popoverOpen: false, preferences: prefs).isEmpty)
        #expect(policy.activeApprovalCount == 1)

        // Leaving and re-entering after the popover is closed is a new episode and notifies.
        let active = try makeSnapshot(id: "approval", state: "generating")
        #expect(policy.update([done, active], popoverOpen: false, preferences: prefs).isEmpty)
        let question = try makeSnapshot(id: "approval", state: "question")
        let afterClose = policy.update([done, active], popoverOpen: false, preferences: prefs)
        #expect(afterClose.isEmpty) // still active, but exited the approval tier
        let reentered = policy.update([done, question], popoverOpen: false, preferences: prefs)
        #expect(reentered.notifications.count == 1)
        #expect(reentered.notifications.first?.kind == .approval(.question))
    }

    // MARK: - Approval episodes

    @Test func testApprovalEdgeTriggeredOncePerEpisodeAndRearmedOnExit() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        let prefs = Preferences(notifyOnApproval: true)
        _ = policy.update([], popoverOpen: false, preferences: prefs)

        let approval = try makeSnapshot(id: "s1", state: "approval",
                                        fields: ["project": "Proj", "model": "Model"])
        let first = policy.update([approval], popoverOpen: false, preferences: prefs).notifications
        #expect(first.count == 1)
        let event = try #require(first.first)
        #expect(event.kind == .approval(.approval))
        #expect(event.snapshotID == "s1")
        #expect(event.title == "Approval needed")
        #expect(event.body == "Proj · Model")
        #expect(!event.playSound)

        // Repeated record, revision churn, and approval->question within the same tier do not
        // create a new episode.
        #expect(policy.update([approval], popoverOpen: false, preferences: prefs).isEmpty)
        let churn = try makeSnapshot(id: "s1", state: "approval", revision: 9,
                                     fields: ["project": "Proj", "model": "Model"])
        #expect(policy.update([churn], popoverOpen: false, preferences: prefs).isEmpty)
        let question = try makeSnapshot(id: "s1", state: "question",
                                        fields: ["project": "Proj", "model": "Model"])
        #expect(policy.update([question], popoverOpen: false, preferences: prefs).isEmpty)

        // Exit re-arms and withdraws the delivered notification; the next entry notifies once more.
        let active = try makeSnapshot(id: "s1", state: "generating",
                                      fields: ["project": "Proj", "model": "Model"])
        let exited = policy.update([active], popoverOpen: false, preferences: prefs)
        #expect(exited.notifications.isEmpty)
        #expect(exited.withdrawnIdentifiers == [event.identifier])
        #expect(policy.activeApprovalCount == 0)
        #expect(policy.activeApprovalNotificationCount == 0)
        let second = policy.update([question], popoverOpen: false, preferences: prefs)
        #expect(second.notifications.count == 1)
        #expect(second.withdrawnIdentifiers.isEmpty)
        #expect(second.notifications.first?.kind == .approval(.question))
        #expect(second.notifications.first?.title == "Input needed")
        #expect(second.notifications.first?.identifier != event.identifier)
        #expect(policy.update([question], popoverOpen: false, preferences: prefs).isEmpty)
    }

    @Test func testApprovalDisabledStillTracksEpisodeWithoutReplay() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        _ = policy.update([], popoverOpen: false, preferences: .default)
        let approval = try makeSnapshot(id: "s1", state: "approval")
        #expect(policy.update([approval], popoverOpen: false, preferences: .default).isEmpty)
        // Enabling mid-episode does not replay it.
        let enabled = Preferences(notifyOnApproval: true)
        #expect(policy.update([approval], popoverOpen: false, preferences: enabled).isEmpty)
        // Exiting and re-entering does notify.
        let ready = try makeSnapshot(id: "s1", state: "ready")
        #expect(policy.update([ready], popoverOpen: false, preferences: enabled).isEmpty)
        #expect(policy.update([approval], popoverOpen: false, preferences: enabled).notifications.count == 1)
    }

    // MARK: - Compaction and churn

    @Test func testCompactionAloneNeverNotifies() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        let prefs = Preferences(notifyOnCompletion: true, notifyOnFailure: true,
                                notifyOnApproval: true, notificationSound: true)
        _ = policy.update([], popoverOpen: false, preferences: prefs)

        let generating = try makeSnapshot(id: "s", state: "generating")
        let compacting = try makeSnapshot(id: "s", state: "compacting")
        let compactingChurn = try makeSnapshot(id: "s", state: "compacting", revision: 4)
        let ready = try makeSnapshot(id: "s", state: "ready")
        #expect(policy.update([generating], popoverOpen: false, preferences: prefs).isEmpty)
        #expect(policy.update([compacting], popoverOpen: false, preferences: prefs).isEmpty)
        #expect(policy.update([compactingChurn], popoverOpen: false, preferences: prefs).isEmpty)
        #expect(policy.update([ready], popoverOpen: false, preferences: prefs).isEmpty)
    }

    // MARK: - Receipt bound and privacy

    @Test func testReceiptsAreBoundedTo256AndCurrentCompletionIsRetained() throws {
        var policy = NotificationPolicy(startUptimeMs: 0)
        let prefs = Preferences(notifyOnCompletion: true)
        _ = policy.update([], popoverOpen: false, preferences: prefs)
        for index in 0..<300 {
            let snapshot = try settled(id: "s-\(index)", turn: UInt64(index + 1),
                                       ended: 10, observed: 10)
            #expect(policy.update([snapshot], popoverOpen: false, preferences: prefs).notifications.count == 1)
            _ = policy.update([], popoverOpen: false, preferences: prefs)
            #expect(policy.rememberedCompletionCount <= NotificationPolicy.receiptLimit)
        }
        #expect(policy.rememberedCompletionCount == 256)

        // A currently visible completion is never pruned just to satisfy the bound.
        var retained = NotificationPolicy(startUptimeMs: 0)
        let off = Preferences.default
        _ = retained.update([], popoverOpen: false, preferences: off)
        let anchor = try settled(id: "anchor", turn: 1, ended: 10)
        #expect(retained.update([anchor], popoverOpen: false, preferences: prefs).notifications.count == 1)
        for index in 0..<300 {
            let other = try settled(id: "other-\(index)", turn: 1, ended: 20)
            _ = retained.update([anchor, other], popoverOpen: false, preferences: off)
            _ = retained.update([anchor], popoverOpen: false, preferences: off)
        }
        #expect(retained.rememberedCompletionCount == 256)
        _ = retained.update([], popoverOpen: false, preferences: off)
        _ = retained.update([], popoverOpen: false, preferences: off)
        // Anchor's receipt survived; when it disappears and reappears it does not re-notify.
        #expect(retained.update([anchor], popoverOpen: false, preferences: prefs).isEmpty)
    }

    @Test func testNotificationBodiesArePrivacyBounded() throws {
        let snapshot = try settled(id: "private", ended: 200, fields: [
            "project": "/Users/alice/Private/Secret Repo",
            "model": "deepseek-v4",
            "tool_label": "shell --token=secret",
            "reasoning_effort": "high",
            "context_percent": 50,
        ])
        let descriptor = NotificationPolicy.sessionDescriptor(for: snapshot,
                                                              hideProjectName: false)
        #expect(descriptor == "Secret Repo · deepseek-v4")
        #expect(!descriptor.contains("/Users"))
        #expect(!descriptor.contains("alice"))
        #expect(!descriptor.contains("shell"))
        #expect(!descriptor.contains("secret"))
        #expect(!descriptor.contains("high"))
        #expect(NotificationPolicy.sessionDescriptor(for: snapshot, hideProjectName: true)
                == "deepseek-v4")

        var policy = NotificationPolicy(startUptimeMs: 100)
        let prefs = Preferences(notifyOnCompletion: true)
        _ = policy.update([], popoverOpen: false, preferences: prefs)
        let event = try #require(policy.update([snapshot], popoverOpen: false,
                                               preferences: prefs).notifications.first)
        #expect(event.body == "Secret Repo · deepseek-v4")
        #expect(event.title == "Done")
        #expect(!event.body.contains("/Users"))
        #expect(!event.body.contains("shell"))

        let projectOnly = try settled(id: "project-only", ended: 200,
                                      fields: ["project": "Only Project"])
        #expect(NotificationPolicy.sessionDescriptor(for: projectOnly, hideProjectName: false)
                == "Only Project")
        let modelOnly = try makeSnapshot(id: "model-only", state: "question",
                                         fields: ["model": "Model X"])
        #expect(NotificationPolicy.sessionDescriptor(for: modelOnly, hideProjectName: false)
                == "Model X")
        let noIdentity = try makeSnapshot(id: "no-identity", state: "approval")
        #expect(NotificationPolicy.sessionDescriptor(for: noIdentity, hideProjectName: false)
                == "Session")
        let rootPath = try makeSnapshot(id: "root", state: "approval",
                                        fields: ["project": "/"])
        #expect(NotificationPolicy.sessionDescriptor(for: rootPath, hideProjectName: false)
                == "Session")
    }

    // MARK: - Approval withdrawal lifecycle

    @Test func testApprovalNotificationWithdrawnWhenEpisodeEndsOrSessionDisappears() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        let prefs = Preferences(notifyOnApproval: true)
        _ = policy.update([], popoverOpen: false, preferences: prefs)

        let approval = try makeSnapshot(id: "s1", state: "approval")
        let first = policy.update([approval], popoverOpen: false, preferences: prefs)
        let identifier = try #require(first.notifications.first?.identifier)
        #expect(policy.activeApprovalNotificationCount == 1)

        // approval -> question stays in the same episode: no new notification, no withdrawal.
        let question = try makeSnapshot(id: "s1", state: "question")
        let inTier = policy.update([question], popoverOpen: false, preferences: prefs)
        #expect(inTier.isEmpty)

        // Leaving the approval/question tier withdraws that episode's notification once.
        let generating = try makeSnapshot(id: "s1", state: "generating")
        let ended = policy.update([generating], popoverOpen: false, preferences: prefs)
        #expect(ended.notifications.isEmpty)
        #expect(ended.withdrawnIdentifiers == [identifier])
        #expect(policy.activeApprovalCount == 0)
        #expect(policy.activeApprovalNotificationCount == 0)
        #expect(policy.update([generating], popoverOpen: false, preferences: prefs).isEmpty)

        // A later episode gets a distinct deterministic identifier; record loss also withdraws.
        let reentered = policy.update([question], popoverOpen: false, preferences: prefs)
        let secondIdentifier = try #require(reentered.notifications.first?.identifier)
        #expect(secondIdentifier != identifier)
        let disappeared = policy.update([], popoverOpen: false, preferences: prefs)
        #expect(disappeared.notifications.isEmpty)
        #expect(disappeared.withdrawnIdentifiers == [secondIdentifier])
        #expect(policy.activeApprovalNotificationCount == 0)
    }

    @Test func testSuppressedApprovalsWithdrawNothingAndMultipleSessionsWithdrawIndividually() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        let prefs = Preferences(notifyOnApproval: true)

        // Initial scan baseline: no notification and nothing to withdraw on exit.
        let initial = try makeSnapshot(id: "initial", state: "approval")
        #expect(policy.update([initial], popoverOpen: false, preferences: prefs).isEmpty)
        let ready = try makeSnapshot(id: "initial", state: "ready")
        #expect(policy.update([ready], popoverOpen: false, preferences: prefs).isEmpty)

        // Popover-open suppression: the episode is tracked but posts nothing, so exit withdraws nothing.
        let popoverApproval = try makeSnapshot(id: "popover", state: "approval")
        #expect(policy.update([popoverApproval], popoverOpen: true, preferences: prefs).isEmpty)
        let popoverReady = try makeSnapshot(id: "popover", state: "ready")
        #expect(policy.update([popoverReady], popoverOpen: false, preferences: prefs).isEmpty)

        // Two live approval sessions each get one identifier; endings withdraw only their own.
        let first = try makeSnapshot(id: "first", state: "approval")
        let second = try makeSnapshot(id: "second", state: "question")
        let posted = policy.update([first, second], popoverOpen: false, preferences: prefs)
        #expect(posted.notifications.count == 2)
        let firstID = try #require(posted.notifications.first { $0.identifier.contains("first") }?.identifier)
        let secondID = try #require(posted.notifications.first { $0.identifier.contains("second") }?.identifier)
        #expect(firstID != secondID)
        #expect(policy.activeApprovalNotificationCount == 2)

        let firstReady = try makeSnapshot(id: "first", state: "ready")
        let oneEnded = policy.update([firstReady, second], popoverOpen: false, preferences: prefs)
        #expect(oneEnded.notifications.isEmpty)
        #expect(oneEnded.withdrawnIdentifiers == [firstID])
        #expect(policy.activeApprovalNotificationCount == 1)

        let oneDisappeared = policy.update([firstReady], popoverOpen: false, preferences: prefs)
        #expect(oneDisappeared.notifications.isEmpty)
        #expect(oneDisappeared.withdrawnIdentifiers == [secondID])
        #expect(policy.activeApprovalNotificationCount == 0)
    }

    @Test func testApprovalWithdrawalTrackingStaysLiveOnly() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        let prefs = Preferences(notifyOnApproval: true)
        _ = policy.update([], popoverOpen: false, preferences: prefs)
        #expect(NotificationPolicy.receiptLimit == 256)

        for index in 0..<300 {
            let approval = try makeSnapshot(id: "s-\(index)", state: "approval")
            let posted = policy.update([approval], popoverOpen: false, preferences: prefs)
            let identifier = try #require(posted.notifications.first?.identifier)
            #expect(policy.activeApprovalNotificationCount == 1)
            let generating = try makeSnapshot(id: "s-\(index)", state: "generating")
            let ended = policy.update([generating], popoverOpen: false, preferences: prefs)
            #expect(ended.withdrawnIdentifiers == [identifier])
            #expect(policy.activeApprovalNotificationCount == 0)
            #expect(policy.activeApprovalCount == 0)
        }
    }

    // MARK: - Permission, sound, and preference transitions

    @Test func testSoundAloneRequestsAuthorizationAndPermissionNotice() {
        let off = Preferences.default
        let soundOnly = Preferences(notificationSound: true)
        #expect(Preferences.notificationChange(from: off, to: soundOnly)
                == NotificationPreferenceChange(requestAuthorization: true, clearPending: false))
        #expect(soundOnly.anyNotificationsEnabled)
        #expect(NotificationPermission.denied.noticeText(
            anyEnabled: soundOnly.anyNotificationsEnabled)?.contains("System Settings") == true)
        #expect(NotificationPermission.denied.noticeText(anyEnabled: false) == nil)
        #expect(NotificationPermission.notDetermined.helpText(
            anyEnabled: soundOnly.anyNotificationsEnabled).contains("requests permission"))
        for permission: NotificationPermission in [.unknown, .notDetermined, .authorized] {
            #expect(permission.noticeText(anyEnabled: true) == nil)
        }

        // Unrelated preference edits do not request permission or clear pending requests.
        var unrelated = soundOnly
        unrelated.showSpeed = false
        #expect(Preferences.notificationChange(from: soundOnly, to: unrelated)
                == NotificationPreferenceChange(requestAuthorization: false, clearPending: false))

        // Disabling sound clears pending requests.
        #expect(Preferences.notificationChange(from: soundOnly, to: off)
                == NotificationPreferenceChange(requestAuthorization: false, clearPending: true))

        // Enabling a category lazily requests; disabling the last category clears pending even
        // when sound remains enabled.
        let done = Preferences(notifyOnCompletion: true)
        #expect(Preferences.notificationChange(from: off, to: done)
                == NotificationPreferenceChange(requestAuthorization: true, clearPending: false))
        let doneWithSound = Preferences(notifyOnCompletion: true, notificationSound: true)
        #expect(Preferences.notificationChange(from: done, to: doneWithSound)
                == NotificationPreferenceChange(requestAuthorization: true, clearPending: false))
        #expect(Preferences.notificationChange(from: doneWithSound, to: soundOnly)
                == NotificationPreferenceChange(requestAuthorization: false, clearPending: true))
        #expect(Preferences.notificationChange(from: doneWithSound, to: off)
                == NotificationPreferenceChange(requestAuthorization: false, clearPending: true))

        // Disabling one of two categories keeps pending requests; sound disable still clears.
        let doneAndApproval = Preferences(notifyOnCompletion: true, notifyOnApproval: true)
        let approvalOnly = Preferences(notifyOnApproval: true)
        #expect(Preferences.notificationChange(from: doneAndApproval, to: approvalOnly)
                == NotificationPreferenceChange(requestAuthorization: false, clearPending: false))
        let doneAndApprovalWithSound = Preferences(notifyOnCompletion: true, notifyOnApproval: true,
                                                   notificationSound: true)
        #expect(Preferences.notificationChange(from: doneWithSound, to: doneAndApprovalWithSound)
                == NotificationPreferenceChange(requestAuthorization: true, clearPending: false))
        #expect(Preferences.notificationChange(from: doneAndApprovalWithSound, to: approvalOnly)
                == NotificationPreferenceChange(requestAuthorization: false, clearPending: true))
    }

    @Test func testSoundFlagFollowsPreference() throws {
        var policy = NotificationPolicy(startUptimeMs: 100)
        _ = policy.update([], popoverOpen: false, preferences: .default)
        let done = try settled(id: "done", ended: 200)
        let approval = try makeSnapshot(id: "approval", state: "approval")

        let withSound = Preferences(notifyOnCompletion: true, notifyOnApproval: true,
                                    notificationSound: true)
        let events = policy.update([done, approval], popoverOpen: false,
                                   preferences: withSound).notifications
        #expect(events.count == 2)
        for event in events { #expect(event.playSound) }

        var quietPolicy = NotificationPolicy(startUptimeMs: 100)
        _ = quietPolicy.update([], popoverOpen: false, preferences: .default)
        let quiet = Preferences(notifyOnCompletion: true, notifyOnApproval: true,
                                notificationSound: false)
        let quietEvents = quietPolicy.update([done, approval], popoverOpen: false,
                                             preferences: quiet).notifications
        #expect(quietEvents.count == 2)
        for event in quietEvents { #expect(!event.playSound) }
    }

    @Test func testNotificationPermissionHelpText() {
        #expect(NotificationPermission.authorized.canDeliver)
        for permission: NotificationPermission in [.unknown, .notDetermined, .denied] {
            #expect(!permission.canDeliver)
            #expect(!permission.helpText(anyEnabled: true).isEmpty)
        }
        #expect(NotificationPermission.denied.helpText(anyEnabled: true)
                .contains("System Settings"))
        #expect(NotificationPermission.denied.helpText(anyEnabled: false)
                .contains("denied"))
        #expect(NotificationPermission.notDetermined.helpText(anyEnabled: false)
                .contains("once"))
        #expect(NotificationPermission.notDetermined.helpText(anyEnabled: true)
                .contains("requests permission"))
        #expect(!NotificationPermission.notDetermined.helpText(anyEnabled: false)
                .contains("System Settings"))
        #expect(NotificationPermission.authorized.helpText(anyEnabled: true)
                .contains("allowed"))
        #expect(NotificationPermission.unknown.helpText(anyEnabled: true)
                .contains("unavailable"))
        #expect(NotificationPermission.deniedNotice.contains("System Settings"))
    }

    // MARK: - Helpers

    private func settled(id: String = "41-11-1-0123456789abcdef", outcome: String = "completed",
                         turn: UInt64 = 1, ended: UInt64 = 5_000, observed: UInt64 = 5_100,
                         revision: UInt64 = 1, fields: [String: Any] = [:]) throws -> Snapshot {
        try makeSnapshot(id: id, state: "ready", observed: observed, revision: revision,
                         turn: turn, outcome: outcome, ended: ended, fields: fields)
    }

    private func makeSnapshot(id: String = "41-11-1-0123456789abcdef", version: Int = 2,
                              state: String = "ready", observed: UInt64 = 1_000,
                              pid: Int32 = 41, revision: UInt64 = 1,
                              turn: UInt64? = nil, outcome: String? = nil,
                              ended: UInt64? = nil,
                              fields: [String: Any] = [:]) throws -> Snapshot {
        var object: [String: Any] = [
            "version": version, "instance_id": id, "pid": pid,
            "process_start_sec": 11, "process_start_usec": 1,
            "revision": revision, "observed_uptime_ms": observed, "state": state,
        ]
        if let turn { object["turn"] = turn }
        if let outcome { object["turn_outcome"] = outcome }
        if let ended { object["turn_ended_uptime_ms"] = ended }
        object.merge(fields) { $1 }
        return try JSONDecoder().decode(Snapshot.self,
                                        from: JSONSerialization.data(withJSONObject: object))
    }
}
