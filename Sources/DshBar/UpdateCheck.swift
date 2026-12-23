import DshBarCore
import Foundation

/// The only networked code in DshBar, and only invoked when the user enables the opt-in
/// "Check for updates" preference. One GET to the GitHub latest-release endpoint with a
/// User-Agent naming only the app/version; no cookies, cache, credentials or redirects.
final class GitHubReleaseFetcher: NSObject, LatestReleaseFetching, URLSessionTaskDelegate {
    static let endpoint = URL(string: "https://api.github.com/repos/riesbri/dshbar/releases/latest")!

    private let userAgent: String

    init(currentVersion: String) {
        self.userAgent = "DshBar/\(currentVersion)"
        super.init()
    }

    func fetchLatestRelease() async throws -> LatestRelease {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = [
            "User-Agent": userAgent,
            "Accept": "application/vnd.github+json",
        ]
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: Self.endpoint)
        } catch {
            throw UpdateCheckError.message("offline or network error")
        }
        guard let http = response as? HTTPURLResponse else {
            throw UpdateCheckError.message("invalid response")
        }
        guard http.statusCode == 200 else {
            throw UpdateCheckError.message("GitHub returned HTTP \(http.statusCode)")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = object["tag_name"] as? String, !tag.isEmpty else {
            throw UpdateCheckError.message("invalid release payload")
        }
        let releaseURL = object["html_url"] as? String
        return LatestRelease(tag: tag, releaseURL: releaseURL)
    }

    /// Refuse redirects so the request can never be bounced to a third party.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
