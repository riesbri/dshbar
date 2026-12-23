import DshBarCore
import Foundation

enum HomebrewUpgradeError: Error, Equatable {
    case brewNotFound
    case launchFailed
    case failed(status: Int32)

    var userMessage: String {
        switch self {
        case .brewNotFound:
            return "Homebrew was not found at /opt/homebrew/bin/brew or /usr/local/bin/brew. Run \"brew upgrade --cask dshbar\" in Terminal."
        case .launchFailed:
            return "Could not start Homebrew. Run \"brew upgrade --cask dshbar\" in Terminal."
        case .failed(let status):
            return "Homebrew upgrade failed (exit \(status)). Run \"brew upgrade --cask dshbar\" in Terminal for details."
        }
    }
}

/// Thin Process adapter for the one Homebrew-managed action: `brew upgrade --cask dshbar`.
/// Homebrew owns replacement of the app bundle; DshBar relaunches the installed app afterwards.
enum HomebrewUpdater {
    static func upgrade(environment: [String: String] = ProcessInfo.processInfo.environment,
                        completion: @escaping (Result<Void, HomebrewUpgradeError>) -> Void) {
        guard let executable = HomebrewUpgrade.executable(environment: environment) else {
            DispatchQueue.main.async { completion(.failure(.brewNotFound)) }
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = HomebrewUpgrade.arguments
        // Discard brew's output: upgrading a cask can be long, and the popover shows a calm
        // exit-status message with the exact Terminal command on failure instead of buffering logs.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { finished in
            let result: Result<Void, HomebrewUpgradeError> = finished.terminationStatus == 0
                ? .success(())
                : .failure(.failed(status: finished.terminationStatus))
            DispatchQueue.main.async { completion(result) }
        }
        do {
            try process.run()
        } catch {
            DispatchQueue.main.async { completion(.failure(.launchFailed)) }
        }
    }

    /// Launch a detached `/bin/sh` that waits briefly and opens the updated bundle with `open -n`.
    /// The bundle path is positional (`$1`), never interpolated into the script.
    static func relaunch(bundleURL: URL) {
        let invocation = HomebrewUpgrade.relaunchInvocation(bundlePath: bundleURL.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: invocation.executable)
        process.arguments = invocation.arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}
