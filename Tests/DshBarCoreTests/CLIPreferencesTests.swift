import Foundation
import Testing
@testable import DshBarCore

@Suite
struct CLIPreferencesTests {
    private let suiteName: String
    private let defaults: UserDefaults
    private let store: PreferencesStore

    init() {
        suiteName = temporaryDefaultsSuite("dshbar-cli-prefs")
        defaults = UserDefaults(suiteName: suiteName)!
        store = PreferencesStore(defaults: defaults, key: "preferences-test")
    }

    private func cleanup() {
        removeDefaultsSuite(defaults, suiteName)
    }

    private func json(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func testExportImportRoundTripAndFileMode() throws {
        defer { cleanup() }
        let prefs = Preferences(menuLabelStyle: .stateAndProject, showSpeed: false,
                                showOutput: true, showContext: false, hideProjectName: true,
                                attentionWindowSeconds: 15, notifyOnCompletion: true,
                                notifyOnFailure: true, notifyOnApproval: true,
                                notificationSound: true,
                                checkForUpdates: true, dismissedUpdateVersion: "0.3.0")
        let portablePrefs = Preferences(menuLabelStyle: .stateAndProject, showSpeed: false,
                                        showOutput: true, showContext: false, hideProjectName: true,
                                        attentionWindowSeconds: 15, notifyOnCompletion: true,
                                        notifyOnFailure: true, notifyOnApproval: true,
                                        notificationSound: true)
        store.save(prefs)

        let exported = DshBarCommand.run(arguments: ["preferences", "export"],
                                         preferencesStore: store)
        #expect(exported.exitCode == 0)
        let object = try json(exported.standardOutput)
        #expect(Set(object.keys) == ["version", "preferences"])
        #expect(object["version"] as? Int == 1)
        let preferences = try #require(object["preferences"] as? [String: Any])
        #expect(preferences["menuLabelStyle"] as? String == "stateAndProject")
        #expect(preferences["showSpeed"] as? Bool == false)
        #expect(preferences["showOutput"] as? Bool == true)
        #expect(preferences["showContext"] as? Bool == false)
        #expect(preferences["hideProjectName"] as? Bool == true)
        #expect(preferences["attentionWindowSeconds"] as? Int == 15)
        #expect(preferences["notifyOnCompletion"] as? Bool == true)
        #expect(preferences["notifyOnFailure"] as? Bool == true)
        #expect(preferences["notifyOnApproval"] as? Bool == true)
        #expect(preferences["notificationSound"] as? Bool == true)
        #expect(preferences["checkForUpdates"] == nil)
        #expect(preferences["dismissedUpdateVersion"] == nil)

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-prefs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let fileExport = DshBarCommand.run(arguments: ["preferences", "export", "--file", file.path],
                                           preferencesStore: store)
        #expect(fileExport.exitCode == 0)
        #expect(fileExport.standardOutput.isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.path))

        defaults.removeObject(forKey: store.key)
        #expect(store.load() == .default)

        let fileImport = DshBarCommand.run(arguments: ["preferences", "import", "--file", file.path],
                                           preferencesStore: store)
        #expect(fileImport.exitCode == 0)
        #expect(fileImport.standardOutput.isEmpty)
        #expect(store.load() == portablePrefs)

        defaults.removeObject(forKey: store.key)
        let stdinImport = DshBarCommand.run(arguments: ["preferences", "import"],
                                            standardInput: Data(exported.standardOutput.utf8),
                                            preferencesStore: store)
        #expect(stdinImport.exitCode == 0)
        #expect(store.load() == portablePrefs)

        // --file= form works for both export and import.
        let secondFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-prefs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: secondFile) }
        store.save(prefs)
        let saved2 = DshBarCommand.run(arguments: ["preferences", "export", "--file=\(secondFile.path)"],
                                       preferencesStore: store)
        #expect(saved2.exitCode == 0)
        defaults.removeObject(forKey: store.key)
        let imported = DshBarCommand.run(arguments: ["preferences", "import", "--file=\(secondFile.path)"],
                                         preferencesStore: store)
        #expect(imported.exitCode == 0)
        #expect(store.load() == portablePrefs)
    }

    @Test func testInvalidPayloadsLeavePreferencesUntouched() throws {
        defer { cleanup() }
        let original = Preferences(menuLabelStyle: .stateOnly, showSpeed: false,
                                   hideProjectName: true, attentionWindowSeconds: 30)
        store.save(original)

        let payloads: [String] = [
            "",
            "not json",
            "{",
            "[]",
            "{}",
            #"{"version":1}"#,
            #"{"version":2,"preferences":{}}"#,
            #"{"version":"1","preferences":{}}"#,
            #"{"version":1,"preferences":{},"extra":true}"#,
            #"{"version":1,"preferences":"nope"}"#,
            #"{"version":1,"preferences":{"version":1,"unknownKey":1}}"#,
            #"{"version":1,"preferences":{"version":99,"menuLabelStyle":"stateOnly"}}"#,
            #"{"version":1,"preferences":{"version":1,"showSpeed":"yes"}}"#,
            #"{"version":1,"preferences":{"version":1,"menuLabelStyle":"bogus"}}"#,
            #"{"version":1,"preferences":{"version":1,"attentionWindowSeconds":"15"}}"#,
            #"{"version":1,"preferences":{"menuLabelStyle":"stateOnly"}}"#,
            #"{"version":1,"preferences":{"version":1,"checkForUpdates":true}}"#,
            #"{"version":1,"preferences":{"version":1,"checkForUpdates":false}}"#,
            #"{"version":1,"preferences":{"version":1,"dismissedUpdateVersion":"0.3.0"}}"#,
        ]
        for payload in payloads {
            let result = DshBarCommand.run(arguments: ["preferences", "import"],
                                           standardInput: Data(payload.utf8),
                                           preferencesStore: store)
            #expect(result.exitCode == 1, "payload: \(payload)")
            #expect(!result.standardError.isEmpty, "payload: \(payload)")
            #expect(result.standardOutput.isEmpty, "payload: \(payload)")
            #expect(store.load() == original, "payload: \(payload)")
        }
    }

    @Test func testVersionFieldsRequireStrictJSONInteger() throws {
        defer { cleanup() }
        let original = Preferences(menuLabelStyle: .stateOnly, showSpeed: false)
        store.save(original)

        let invalidEnvelopes = [
            #"{"version":true,"preferences":{"version":1}}"#,
            #"{"version":1.0,"preferences":{"version":1}}"#,
            #"{"version":"1","preferences":{"version":1}}"#,
            #"{"version":1.5,"preferences":{"version":1}}"#,
            #"{"preferences":{"version":1}}"#,
            #"{"version":null,"preferences":{"version":1}}"#,
            #"{"version":1,"preferences":{"version":true,"menuLabelStyle":"stateAndProject"}}"#,
            #"{"version":1,"preferences":{"version":1.0,"menuLabelStyle":"stateAndProject"}}"#,
            #"{"version":1,"preferences":{"version":"1","menuLabelStyle":"stateAndProject"}}"#,
            #"{"version":1,"preferences":{"version":1.5,"menuLabelStyle":"stateAndProject"}}"#,
            #"{"version":1,"preferences":{"menuLabelStyle":"stateAndProject"}}"#,
            #"{"version":1,"preferences":{"version":null,"menuLabelStyle":"stateAndProject"}}"#,
        ]
        for payload in invalidEnvelopes {
            let result = DshBarCommand.run(arguments: ["preferences", "import"],
                                           standardInput: Data(payload.utf8),
                                           preferencesStore: store)
            #expect(result.exitCode == 1, "payload: \(payload)")
            #expect(!result.standardError.isEmpty, "payload: \(payload)")
            #expect(result.standardOutput.isEmpty, "payload: \(payload)")
            #expect(store.load() == original, "payload: \(payload)")
        }

        let valid = #"{"version":1,"preferences":{"version":1,"menuLabelStyle":"stateAndProject"}}"#
        let imported = DshBarCommand.run(arguments: ["preferences", "import"],
                                         standardInput: Data(valid.utf8),
                                         preferencesStore: store)
        #expect(imported.exitCode == 0)
        #expect(imported.standardError.isEmpty)
        #expect(store.load() == Preferences(menuLabelStyle: .stateAndProject))
    }

    @Test func testImportFileIsBoundedAndRejectsUnsafeFiles() throws {
        defer { cleanup() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dshbar-prefs-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let original = Preferences(menuLabelStyle: .stateOnly, showSpeed: false)
        let base = #"{"version":1,"preferences":{"version":1,"menuLabelStyle":"stateAndProject"}}"#
        store.save(original)

        func padded(_ length: Int) -> Data {
            var data = Data(base.utf8)
            data.append(Data(repeating: 0x20, count: length - data.count))
            return data
        }

        let exact = directory.appendingPathComponent("exact.json")
        try padded(65_536).write(to: exact)
        let exactResult = DshBarCommand.run(arguments: ["preferences", "import", "--file", exact.path],
                                            preferencesStore: store)
        #expect(exactResult.exitCode == 0)
        #expect(store.load() == Preferences(menuLabelStyle: .stateAndProject))

        store.save(original)
        let oversized = directory.appendingPathComponent("oversized.json")
        try padded(65_537).write(to: oversized)
        let oversizedResult = DshBarCommand.run(arguments: ["preferences", "import", "--file", oversized.path],
                                                preferencesStore: store)
        #expect(oversizedResult.exitCode == 1)
        #expect(!oversizedResult.standardError.isEmpty)
        #expect(oversizedResult.standardOutput.isEmpty)
        #expect(store.load() == original)

        let link = directory.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: exact)
        let linkResult = DshBarCommand.run(arguments: ["preferences", "import", "--file", link.path],
                                           preferencesStore: store)
        #expect(linkResult.exitCode == 1)
        #expect(!linkResult.standardError.isEmpty)
        #expect(store.load() == original)

        let directoryResult = DshBarCommand.run(arguments: ["preferences", "import", "--file", directory.path],
                                                preferencesStore: store)
        #expect(directoryResult.exitCode == 1)
        #expect(!directoryResult.standardError.isEmpty)
        #expect(store.load() == original)

        let missingResult = DshBarCommand.run(
            arguments: ["preferences", "import", "--file", directory.appendingPathComponent("missing.json").path],
            preferencesStore: store)
        #expect(missingResult.exitCode == 1)
        #expect(!missingResult.standardError.isEmpty)
        #expect(store.load() == original)
    }

    @Test func testUsageAndFileErrors() throws {
        defer { cleanup() }
        let original = Preferences(menuLabelStyle: .stateAndProject)
        store.save(original)
        for arguments in [
            ["preferences"],
            ["preferences", "bogus"],
            ["preferences", "export", "--bogus"],
            ["preferences", "export", "extra"],
            ["preferences", "export", "--file"],
            ["preferences", "export", "--file", ""],
            ["preferences", "export", "--file", "a", "--file", "b"],
            ["preferences", "import", "--file", "/nonexistent/dshbar-preferences.json"],
        ] {
            let result = DshBarCommand.run(arguments: arguments, standardInput: Data(),
                                           preferencesStore: store)
            #expect(result.exitCode == 1, "\(arguments)")
            #expect(!result.standardError.isEmpty, "\(arguments)")
            #expect(store.load() == original, "\(arguments)")
        }
        let oversized = Data(repeating: 32, count: 65_537)
        let result = DshBarCommand.run(arguments: ["preferences", "import"],
                                       standardInput: oversized, preferencesStore: store)
        #expect(result.exitCode == 1)
        #expect(store.load() == original)
    }
}
