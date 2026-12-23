import Foundation
import Testing
@testable import DshBarCore

private struct FakeReleaseFetcher: LatestReleaseFetching {
    let result: Result<LatestRelease, UpdateCheckError>
    func fetchLatestRelease() async throws -> LatestRelease { try result.get() }
}

@Suite
struct UpdateCheckTests {
    @Test func testVersionComparison() {
        #expect(ReleaseVersion("v0.3.0")! > ReleaseVersion("0.2.0")!)
        #expect(ReleaseVersion("0.2.0")! == ReleaseVersion("v0.2.0")!)
        #expect(!(ReleaseVersion("0.2.0")! > ReleaseVersion("0.2.0")!))
        #expect(ReleaseVersion("0.10.0")! > ReleaseVersion("0.9.9")!)
        #expect(ReleaseVersion("0.2.0")! > ReleaseVersion("0.2.0-rc.1")!)
        #expect(ReleaseVersion("0.2.0-rc.2")! > ReleaseVersion("0.2.0-rc.1")!)
        #expect(ReleaseVersion("1")! == ReleaseVersion("1.0.0")!)
        #expect(ReleaseVersion("v") == nil)
        #expect(ReleaseVersion("") == nil)
        #expect(ReleaseVersion("not-a-version") == nil)
        #expect(ReleaseVersion("1..2") == nil)
        #expect(ReleaseVersion("-1.0") == nil)
        #expect(ReleaseVersion("0.2.0+build.5") == ReleaseVersion("0.2.0"))
        #expect(ReleaseVersion("v0.2.0-rc.1")!.normalizedString == "0.2.0-rc.1")
    }

    @Test func testUpdateCheckerOutcomesAndDismissal() async {
        let newer = FakeReleaseFetcher(result: .success(LatestRelease(
            tag: "v0.3.0", releaseURL: "https://github.com/riesbri/dshbar/releases/tag/v0.3.0")))
        let checker = UpdateChecker(fetcher: newer)
        let available = await checker.check(currentVersion: "0.2.0", dismissedVersion: "")
        let update = try! #require(available.available)
        #expect(update.version == "0.3.0")
        #expect(update.tag == "v0.3.0")
        #expect(update.line == "DshBar 0.3.0 available — Release notes")
        #expect(update.releaseURL.absoluteString == "https://github.com/riesbri/dshbar/releases/tag/v0.3.0")

        let dismissed = await checker.check(currentVersion: "0.2.0", dismissedVersion: "0.3.0")
        #expect(dismissed.available == nil)
        #expect(dismissed.helpText.contains("dismissed"))

        // A later release is shown again even when an older one was dismissed.
        let later = UpdateChecker(fetcher: FakeReleaseFetcher(result: .success(LatestRelease(tag: "v0.4.0"))))
        let laterAvailable = await later.check(currentVersion: "0.2.0", dismissedVersion: "0.3.0")
        #expect(laterAvailable.available?.version == "0.4.0")

        // Equal or older versions stay silent.
        let equal = await checker.check(currentVersion: "0.3.0", dismissedVersion: "")
        #expect(equal.available == nil)
        #expect(equal.helpText.contains("Up to date"))
        let older = await checker.check(currentVersion: "0.4.0", dismissedVersion: "")
        #expect(older.available == nil)
        // Invalid latest tag stays silent.
        let invalidTag = UpdateChecker(fetcher: FakeReleaseFetcher(result: .success(LatestRelease(tag: "garbage"))))
        #expect(await invalidTag.check(currentVersion: "0.2.0", dismissedVersion: "").available == nil)

        // Network failure is silent except help text.
        let offline = UpdateChecker(fetcher: FakeReleaseFetcher(result: .failure(.message("offline"))))
        let failure = await offline.check(currentVersion: "0.2.0", dismissedVersion: "")
        #expect(failure.available == nil)
        #expect(failure.helpText.contains("Update check failed"))
        #expect(failure.helpText.contains("offline"))

        // Third-party release URLs are never used; fall back to the canonical repo URL.
        let thirdParty = UpdateChecker(fetcher: FakeReleaseFetcher(result: .success(LatestRelease(
            tag: "v0.5.0", releaseURL: "https://evil.example/release"))))
        let canonical = await thirdParty.check(currentVersion: "0.2.0", dismissedVersion: "")
        #expect(canonical.available?.releaseURL.host == "github.com")
        #expect(canonical.available?.releaseURL.path == "/riesbri/dshbar/releases/tag/v0.5.0")
    }

    @Test func testReleaseURLRejectsPathTraversal() {
        for candidate in ["https://github.com/riesbri/dshbar/releases/../../../evil/repo",
                          "https://github.com/riesbri/dshbar/releases/%2e%2e/%2e%2e/evil"] {
            #expect(UpdateChecker.releaseURL(tag: "v1.0.0", candidate: candidate).absoluteString
                == "https://github.com/riesbri/dshbar/releases/tag/v1.0.0")
        }
    }

    @Test func testDismissalAndTogglePersistInPreferences() throws {
        let suite = temporaryDefaultsSuite("dshbar-update-test")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { removeDefaultsSuite(defaults, suite) }
        let store = PreferencesStore(defaults: defaults, key: "preferences-test")
        #expect(store.load() == .default)
        #expect(Preferences.default.checkForUpdates == false)
        #expect(Preferences.default.dismissedUpdateVersion == "")

        let prefs = Preferences(checkForUpdates: true, dismissedUpdateVersion: "0.3.0")
        store.save(prefs)
        #expect(PreferencesStore(defaults: defaults, key: "preferences-test").load() == prefs)

        // Legacy stored data without the new fields decodes with opt-in off and no dismissal.
        let legacy = #"{"version":1,"menuLabelStyle":"stateOnly","showSpeed":false}"#
        defaults.set(Data(legacy.utf8), forKey: "preferences-test")
        let loaded = store.load()
        #expect(loaded.menuLabelStyle == .stateOnly)
        #expect(loaded.showSpeed == false)
        #expect(loaded.checkForUpdates == false)
        #expect(loaded.dismissedUpdateVersion == "")

        // Local persistence (Preferences Codable) carries both update-check fields;
        // only the portable CLI envelope filters them out.
        let encoded = try JSONEncoder().encode(Preferences.default)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["checkForUpdates"] as? Bool == false)
        #expect(object["dismissedUpdateVersion"] as? String == "")
    }

    @Test func testPortablePreferencesExcludeUpdateChecksAndRejectThemOnImport() throws {
        let suite = temporaryDefaultsSuite("dshbar-update-portable-test")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { removeDefaultsSuite(defaults, suite) }
        let store = PreferencesStore(defaults: defaults, key: "preferences-test")
        let local = Preferences(menuLabelStyle: .stateOnly, showSpeed: false,
                                checkForUpdates: true, dismissedUpdateVersion: "0.3.0")
        store.save(local)

        let exported = DshBarCommand.run(arguments: ["preferences", "export"], preferencesStore: store)
        #expect(exported.exitCode == 0)
        let envelope = try #require(
            JSONSerialization.jsonObject(with: Data(exported.standardOutput.utf8)) as? [String: Any])
        let portable = try #require(envelope["preferences"] as? [String: Any])
        #expect(portable["checkForUpdates"] == nil)
        #expect(portable["dismissedUpdateVersion"] == nil)
        #expect(portable["version"] as? Int == 1)
        #expect(portable["menuLabelStyle"] as? String == "stateOnly")
        #expect(portable["showSpeed"] as? Bool == false)

        // A valid portable import changes portable fields but preserves local update-check state.
        let validPayload = #"{"version":1,"preferences":{"version":1,"menuLabelStyle":"stateAndProject","showSpeed":true}}"#
        let applied = DshBarCommand.run(arguments: ["preferences", "import"],
                                        standardInput: Data(validPayload.utf8),
                                        preferencesStore: store)
        #expect(applied.exitCode == 0)
        let loaded = store.load()
        #expect(loaded.menuLabelStyle == .stateAndProject)
        #expect(loaded.showSpeed == true)
        #expect(loaded.checkForUpdates == true)
        #expect(loaded.dismissedUpdateVersion == "0.3.0")

        // Payloads containing either machine-local key are rejected whole.
        let before = store.load()
        let forbiddenPayloads = [
            #"{"version":1,"preferences":{"version":1,"menuLabelStyle":"stateOnly","checkForUpdates":true}}"#,
            #"{"version":1,"preferences":{"version":1,"menuLabelStyle":"stateOnly","checkForUpdates":false}}"#,
            #"{"version":1,"preferences":{"version":1,"menuLabelStyle":"stateOnly","dismissedUpdateVersion":"0.4.0"}}"#,
            #"{"version":1,"preferences":{"version":1,"menuLabelStyle":"stateOnly","dismissedUpdateVersion":""}}"#,
        ]
        for payload in forbiddenPayloads {
            let result = DshBarCommand.run(arguments: ["preferences", "import"],
                                           standardInput: Data(payload.utf8),
                                           preferencesStore: store)
            #expect(result.exitCode == 1, "payload: \(payload)")
            #expect(!result.standardError.isEmpty, "payload: \(payload)")
            #expect(result.standardOutput.isEmpty, "payload: \(payload)")
            #expect(store.load() == before, "payload: \(payload)")
        }

        // With local opt-in off, a rejected payload cannot enable update checks.
        store.save(.default)
        let attempt = DshBarCommand.run(arguments: ["preferences", "import"],
                                        standardInput: Data(forbiddenPayloads[0].utf8),
                                        preferencesStore: store)
        #expect(attempt.exitCode == 1)
        #expect(store.load().checkForUpdates == false)
        #expect(store.load() == .default)
    }
}
