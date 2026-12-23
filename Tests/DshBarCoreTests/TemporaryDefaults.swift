import Foundation

/// An absolute path keeps the plist out of the contributor's ~/Library/Preferences, where
/// `removePersistentDomain` would leave an empty file behind for every run.
func temporaryDefaultsSuite(_ label: String) -> String {
    FileManager.default.temporaryDirectory.appendingPathComponent("\(label)-\(UUID().uuidString)").path
}

func removeDefaultsSuite(_ defaults: UserDefaults, _ suite: String) {
    defaults.removePersistentDomain(forName: suite)
    defaults.synchronize()
    try? FileManager.default.removeItem(atPath: suite + ".plist")
}
