import Foundation

/// How this copy of DshBar was installed. Homebrew cask installs carry a Caskroom receipt;
/// every other copy is a manual release/archive (or local build).
public enum InstallKind: Equatable, Sendable {
    case manual
    case homebrew(version: String?)

    public var isHomebrew: Bool {
        if case .homebrew = self { return true }
        return false
    }

    public var installedCaskVersion: String? {
        if case .homebrew(let version) = self { return version }
        return nil
    }
}

/// The one active update mechanism for an install. Homebrew owns the bundle of a cask
/// install, so the release check is off there.
public enum UpdateController: Equatable, Sendable {
    case manualReleaseCheck
    case homebrewCask
}

public enum HomebrewCask {
    public static let token = "dshbar"
    public static let defaultCaskroomDirectories = ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"]
    public static let caskroomOverrideKey = "DSHBAR_CASKROOM_DIR"
    private static let maximumReceiptBytes = 1_048_576

    /// Detect a Homebrew cask receipt without running `brew` or touching the network.
    /// `caskroomDirectories` is for tests; `DSHBAR_CASKROOM_DIR` (colon-separated) is the
    /// isolation override for manual testing, checked before the default prefixes.
    public static func detect(environment: [String: String] = ProcessInfo.processInfo.environment,
                              caskroomDirectories: [String]? = nil,
                              fileManager: FileManager = .default) -> InstallKind {
        let directories: [String]
        if let caskroomDirectories {
            directories = caskroomDirectories
        } else if let override = environment[caskroomOverrideKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !override.isEmpty {
            directories = override.split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        } else {
            directories = defaultCaskroomDirectories
        }
        for root in directories {
            let caskDir = URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent(token, isDirectory: true)
            guard isDirectory(caskDir, fileManager: fileManager) else { continue }
            return .homebrew(version: installedVersion(in: caskDir, fileManager: fileManager))
        }
        return .manual
    }

    /// Strictly a real directory: a file or symlink at the Caskroom slot is not a receipt.
    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return false }
        return attributes[.type] as? FileAttributeType == .typeDirectory
    }

    /// Best-effort installed cask version from the JSON receipt, falling back to Homebrew's
    /// version-named metadata directory. Bounded read; malformed receipts simply yield nil.
    public static func installedVersion(in caskDir: URL, fileManager: FileManager = .default) -> String? {
        let receipt = caskDir.appendingPathComponent(".metadata/INSTALL_RECEIPT.json")
        if let attributes = try? fileManager.attributesOfItem(atPath: receipt.path),
           let size = attributes[.size] as? NSNumber,
           size.intValue > 0, size.intValue <= maximumReceiptBytes,
           let data = try? Data(contentsOf: receipt),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let source = object["source"] as? [String: Any],
           let version = normalizedVersion(source["version"] as? String) {
            return version
        }
        for base in [caskDir.appendingPathComponent(".metadata"), caskDir] {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { continue }
            let versions: [(ReleaseVersion, String)] = entries.compactMap { url in
                guard isDirectory(url, fileManager: fileManager) else { return nil }
                let name = url.lastPathComponent
                guard !name.hasPrefix("."), let parsed = ReleaseVersion(name) else { return nil }
                return (parsed, name)
            }.sorted { $0.0 < $1.0 }
            if let latest = versions.last, let version = normalizedVersion(latest.1) {
                return version
            }
        }
        return nil
    }

    private static func normalizedVersion(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.count <= 64,
              trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return trimmed
    }

    public static func updateController(for kind: InstallKind) -> UpdateController {
        switch kind {
        case .homebrew:
            return .homebrewCask
        case .manual:
            return .manualReleaseCheck
        }
    }
}

/// Fixed Homebrew upgrade invocation and relaunch shape. No user input is interpolated into
/// arguments or a shell: the cask token is a constant and the bundle path is passed positionally.
public enum HomebrewUpgrade {
    public static let arguments = ["upgrade", "--cask", HomebrewCask.token]
    public static let brewEnvironmentOverride = "DSHBAR_BREW"
    public static let defaultExecutables = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]

    public static func executableCandidates(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        var result: [String] = []
        if let override = environment[brewEnvironmentOverride]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            result.append(override)
        }
        for path in defaultExecutables where !result.contains(path) {
            result.append(path)
        }
        return result
    }

    public static func executable(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        executableCandidates(environment: environment).first(where: isExecutable)
    }

    public static func relaunchInvocation(bundlePath: String) -> (executable: String, arguments: [String]) {
        ("/bin/sh", ["-c", "sleep 1; exec /usr/bin/open -n \"$1\"", "dshbar-relaunch", bundlePath])
    }
}

public enum HomebrewUpgradeState: Equatable, Sendable {
    case idle
    case running
    case failed(String)

    public var isRunning: Bool { self == .running }
    public var notice: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}
