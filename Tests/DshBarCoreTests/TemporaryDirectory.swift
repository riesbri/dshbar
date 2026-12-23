import Foundation

/// Removes a suite's scratch directory when the test instance holding it goes away.
final class TemporaryDirectory {
    let url: URL
    init(_ url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url) }
}
