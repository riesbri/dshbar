import Darwin
import Foundation

// Strict JSON merge/backup/atomic-write helper for install-codex-hooks.sh.
// Codex hooks live in $CODEX_HOME/hooks.json only; config.toml [hooks] is never
// written (dual declaration would double-run every matching handler). This mode
// exits nonzero with a diagnostic on error; codex-hook mode always exits 0.

private struct CodexSettingsFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private let codexSettingsEvents = [
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest",
    "PreModelRequest", "PostModelRequest", "PreCompact", "PostCompact", "Stop", "Interrupt",
    "SessionEnd",
]

private let codexBasicEvents = codexSettingsEvents.filter {
    $0 != "PreModelRequest" && $0 != "PostModelRequest"
}

private func codexCanonicalTimeout(_ event: String) -> Int {
    switch event {
    case "Interrupt": return 1
    case "SessionEnd": return 2
    default: return 5
    }
}

/// Paths without shell metacharacters stay unquoted (`exec <helper> codex-hook`); the default
/// support path contains a space, so it is single-quoted and embedded quotes are escaped.
private func codexCommandToken(_ helper: String) -> String {
    let safe = !helper.isEmpty && helper.unicodeScalars.allSatisfy { scalar in
        let value = scalar.value
        if (0x30...0x39).contains(value) || (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value) {
            return true
        }
        return "/._-+:@%,".unicodeScalars.contains(scalar)
    }
    if safe { return helper }
    return "'" + helper.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func codexCommand(helper: String) -> String {
    "exec " + codexCommandToken(helper) + " codex-hook"
}

private func codexCandidateCommands(_ helper: String) -> Set<String> {
    var commands: Set<String> = [codexCommand(helper: helper)]
    // Accept the documented unquoted/old form so stale handlers from earlier installs are removed.
    commands.insert("exec " + helper + " codex-hook")
    commands.insert("exec '" + helper.replacingOccurrences(of: "'", with: "'\\''") + "' codex-hook")
    commands.insert("exec \"" + helper + "\" codex-hook")
    return commands
}

private func canonicalCodexHandler(event: String, helper: String) -> [String: Any] {
    [
        "type": "command",
        "command": codexCommand(helper: helper),
        "timeout": codexCanonicalTimeout(event),
    ]
}

private func handlerMatchesCanonical(_ handler: [String: Any], canonical: [String: Any]) -> Bool {
    NSDictionary(dictionary: handler).isEqual(to: canonical)
}

private func isOurCodexHandler(_ handler: [String: Any], helperPaths: Set<String>) -> Bool {
    guard (handler["type"] as? String) == "command",
          let command = handler["command"] as? String else { return false }
    for helper in helperPaths where codexCandidateCommands(helper).contains(command) {
        return true
    }
    return false
}

private func parseCodexHooksRoot(_ data: Data, requireNonEmpty: Bool = true) throws -> [String: Any] {
    if requireNonEmpty && data.isEmpty {
        throw CodexSettingsFailure("hooks file is empty, not valid JSON")
    }
    let object: Any
    do {
        object = try JSONSerialization.jsonObject(with: data, options: [])
    } catch {
        throw CodexSettingsFailure("invalid JSON in hooks file: \(error.localizedDescription)")
    }
    guard let root = object as? [String: Any] else {
        throw CodexSettingsFailure("hooks root must be a JSON object")
    }
    if let hooksValue = root["hooks"] {
        guard let hooks = hooksValue as? [String: Any] else {
            throw CodexSettingsFailure("hooks \"hooks\" must be a JSON object")
        }
        for event in codexSettingsEvents {
            if let value = hooks[event], !(value is [Any]) {
                throw CodexSettingsFailure("hooks.hooks.\(event) must be an array")
            }
        }
    }
    return root
}

private func encodeCodexHooks(_ root: [String: Any]) throws -> Data {
    guard JSONSerialization.isValidJSONObject(root) else {
        throw CodexSettingsFailure("hooks could not be serialized")
    }
    var data = try JSONSerialization.data(
        withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    data.append(0x0A)
    return data
}

private func codexParentDirectory(_ path: String) -> String {
    let parent = (path as NSString).deletingLastPathComponent
    return parent.isEmpty ? "." : parent
}

private func codexAbsolutePath(_ path: String) -> String {
    if path.hasPrefix("/") { return path }
    return FileManager.default.currentDirectoryPath + "/" + path
}

private func codexFileStatus(_ path: String) -> (exists: Bool, isRegular: Bool, isSymlink: Bool, mode: mode_t)? {
    var info = stat()
    if lstat(path, &info) != 0 {
        if errno == ENOENT { return (false, false, false, 0) }
        return nil
    }
    let isSymlink = info.st_mode & S_IFMT == S_IFLNK
    if isSymlink {
        var target = stat()
        if stat(path, &target) != 0 { return (true, false, true, 0) }
        return (true, target.st_mode & S_IFMT == S_IFREG, true, target.st_mode & 0o7777)
    }
    return (true, info.st_mode & S_IFMT == S_IFREG, false, info.st_mode & 0o7777)
}

private func readCodexHooksFile(_ path: String) throws -> (exists: Bool, bytes: Data, mode: mode_t) {
    guard let status = codexFileStatus(path) else {
        throw CodexSettingsFailure("cannot stat hooks file: \(path)")
    }
    guard status.exists else { return (false, Data(), 0) }
    guard !status.isSymlink else {
        throw CodexSettingsFailure("refusing symlinked hooks file: \(path)")
    }
    guard status.isRegular else {
        throw CodexSettingsFailure("hooks path is not a regular file: \(path)")
    }
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return (true, data, status.mode)
    } catch {
        throw CodexSettingsFailure("cannot read hooks file \(path): \(error.localizedDescription)")
    }
}

/// Creates missing parent directories with mode 0700. Existing directories are left alone.
private func ensureCodexDirectory(_ path: String) throws {
    let absolute = codexAbsolutePath(path)
    var current = ""
    for component in absolute.split(separator: "/") {
        current += "/" + component
        var info = stat()
        if lstat(current, &info) == 0 {
            if info.st_mode & S_IFMT == S_IFLNK {
                var target = stat()
                guard stat(current, &target) == 0, target.st_mode & S_IFMT == S_IFDIR else {
                    throw CodexSettingsFailure("hooks directory component is not a directory: \(current)")
                }
            } else {
                guard info.st_mode & S_IFMT == S_IFDIR else {
                    throw CodexSettingsFailure("hooks directory component is not a directory: \(current)")
                }
            }
            continue
        }
        if errno != ENOENT {
            throw CodexSettingsFailure("cannot stat hooks directory \(current): \(String(cString: strerror(errno)))")
        }
        if mkdir(current, 0o700) != 0 {
            if errno == EEXIST { continue }
            throw CodexSettingsFailure("cannot create hooks directory \(current): \(String(cString: strerror(errno)))")
        }
        if chmod(current, 0o700) != 0 {
            throw CodexSettingsFailure("cannot set mode 0700 on \(current): \(String(cString: strerror(errno)))")
        }
    }
}

private func reparsedCodexHooks(_ data: Data) throws {
    _ = try parseCodexHooksRoot(data)
}

private func atomicWriteCodexHooks(_ bytes: Data, to path: String, mode: mode_t) throws {
    let directory = codexParentDirectory(path)
    try ensureCodexDirectory(directory)
    let basename = (path as NSString).lastPathComponent
    if basename.isEmpty || basename == "." || basename == ".." {
        throw CodexSettingsFailure("invalid hooks path: \(path)")
    }
    let temp = directory + "/." + basename + "." + String(getpid()) + ".tmp"
    unlink(temp)
    let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
        throw CodexSettingsFailure("cannot create staging file for \(path): \(String(cString: strerror(errno)))")
    }
    var published = false
    defer {
        if !published { unlink(temp) }
    }
    do {
        defer { close(fd) }
        if fchmod(fd, mode) != 0 {
            throw CodexSettingsFailure("cannot set mode on staging file: \(String(cString: strerror(errno)))")
        }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw CodexSettingsFailure("cannot write hooks file: \(String(cString: strerror(errno)))")
                }
                offset += count
            }
        }
        if fsync(fd) != 0 {
            throw CodexSettingsFailure("cannot fsync hooks file: \(String(cString: strerror(errno)))")
        }
    }
    let staged: Data
    do {
        staged = try Data(contentsOf: URL(fileURLWithPath: temp))
        try reparsedCodexHooks(staged)
    } catch {
        unlink(temp)
        throw CodexSettingsFailure("staged hooks failed re-parse: \(error)")
    }
    if staged != bytes {
        unlink(temp)
        throw CodexSettingsFailure("staged hooks changed while writing")
    }
    if rename(temp, path) != 0 {
        throw CodexSettingsFailure("cannot replace \(path): \(String(cString: strerror(errno)))")
    }
    published = true
    let dirFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    if dirFD >= 0 {
        fsync(dirFD)
        close(dirFD)
    }
}

private func backupCodexHooksIfNeeded(prior: Data, hooksPath: String, mode: mode_t) throws {
    let backup = hooksPath + ".bak"
    var info = stat()
    if lstat(backup, &info) == 0 { return }
    guard errno == ENOENT else {
        throw CodexSettingsFailure("cannot inspect backup path \(backup): \(String(cString: strerror(errno)))")
    }
    try atomicWriteCodexHooks(prior, to: backup, mode: 0o600)
}

private func deleteCodexHooksFile(_ path: String) throws {
    if unlink(path) != 0 {
        if errno == ENOENT { return }
        throw CodexSettingsFailure("cannot remove \(path): \(String(cString: strerror(errno)))")
    }
    let directory = codexParentDirectory(path)
    let dirFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    if dirFD >= 0 {
        fsync(dirFD)
        close(dirFD)
    }
}

private func installCodexHooks(root: inout [String: Any], helper: String,
                               knownHelpers: Set<String>, degraded: Bool) -> Bool {
    var hooks = (root["hooks"] as? [String: Any]) ?? [:]
    let helperPaths = knownHelpers.union([helper])
    let canonicalEvents = degraded ? codexBasicEvents : codexSettingsEvents
    let canonicalSet = Set(canonicalEvents)

    var existingCanonical: Set<String> = []
    for event in canonicalEvents {
        guard let groups = hooks[event] as? [Any] else { continue }
        let canonical = canonicalCodexHandler(event: event, helper: helper)
        for group in groups {
            guard let dict = group as? [String: Any],
                  let handlers = dict["hooks"] as? [Any] else { continue }
            if handlers.contains(where: {
                ($0 as? [String: Any]).map { handlerMatchesCanonical($0, canonical: canonical) } ?? false
            }) {
                existingCanonical.insert(event)
                break
            }
        }
    }

    var changed = false
    var nextHooks: [String: Any] = [:]
    for (event, value) in hooks {
        guard let groups = value as? [Any] else {
            nextHooks[event] = value
            continue
        }
        let isCanonicalEvent = canonicalSet.contains(event)
        let canonical = isCanonicalEvent ? canonicalCodexHandler(event: event, helper: helper) : nil
        let keepExisting = existingCanonical.contains(event)
        var keptCanonical = false
        var eventChanged = false
        var newGroups: [Any] = []
        for group in groups {
            guard let dict = group as? [String: Any],
                  let handlers = dict["hooks"] as? [Any] else {
                newGroups.append(group)
                continue
            }
            var newHandlers: [Any] = []
            var groupChanged = false
            for handlerAny in handlers {
                guard let handler = handlerAny as? [String: Any] else {
                    newHandlers.append(handlerAny)
                    continue
                }
                if isOurCodexHandler(handler, helperPaths: helperPaths) {
                    if keepExisting, !keptCanonical, let canonical,
                       handlerMatchesCanonical(handler, canonical: canonical) {
                        newHandlers.append(handlerAny)
                        keptCanonical = true
                    } else {
                        groupChanged = true
                        eventChanged = true
                    }
                } else {
                    newHandlers.append(handlerAny)
                }
            }
            if groupChanged {
                guard !newHandlers.isEmpty else { continue }
                var dict = dict
                dict["hooks"] = newHandlers
                newGroups.append(dict)
            } else {
                newGroups.append(group)
            }
        }
        if eventChanged {
            changed = true
            if !newGroups.isEmpty { nextHooks[event] = newGroups }
        } else {
            nextHooks[event] = value
        }
    }
    hooks = nextHooks

    for event in canonicalEvents where !existingCanonical.contains(event) {
        var groups = (hooks[event] as? [Any]) ?? []
        groups.append(["hooks": [canonicalCodexHandler(event: event, helper: helper)]])
        hooks[event] = groups
        changed = true
    }

    if changed {
        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }
    }
    return changed
}

private func uninstallCodexHooks(root: inout [String: Any], helperPaths: Set<String>) -> Bool {
    guard let hooks = root["hooks"] as? [String: Any] else { return false }
    var changed = false
    var nextHooks: [String: Any] = [:]
    for (event, value) in hooks {
        guard let groups = value as? [Any] else {
            nextHooks[event] = value
            continue
        }
        var eventChanged = false
        var newGroups: [Any] = []
        for group in groups {
            guard let dict = group as? [String: Any],
                  let handlers = dict["hooks"] as? [Any] else {
                newGroups.append(group)
                continue
            }
            var newHandlers: [Any] = []
            var groupChanged = false
            for handlerAny in handlers {
                guard let handler = handlerAny as? [String: Any] else {
                    newHandlers.append(handlerAny)
                    continue
                }
                if isOurCodexHandler(handler, helperPaths: helperPaths) {
                    groupChanged = true
                    eventChanged = true
                } else {
                    newHandlers.append(handlerAny)
                }
            }
            if groupChanged {
                guard !newHandlers.isEmpty else { continue }
                var dict = dict
                dict["hooks"] = newHandlers
                newGroups.append(dict)
            } else {
                newGroups.append(group)
            }
        }
        if eventChanged {
            changed = true
            if !newGroups.isEmpty { nextHooks[event] = newGroups }
        } else {
            nextHooks[event] = value
        }
    }
    if changed {
        if nextHooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = nextHooks
        }
    }
    return changed
}

private func codexSettingsUsage() -> Never {
    FileHandle.standardError.write(Data(
        "usage: dshbar-status-writer codex-settings <validate|install|uninstall> --settings PATH [--helper PATH] [--known-helper PATH]... [--degraded yes|no]\n".utf8))
    exit(2)
}

private func failCodexSettings(_ error: Error) -> Never {
    let message = (error as? CodexSettingsFailure)?.description ?? String(describing: error)
    FileHandle.standardError.write(Data("codex-settings: \(message)\n".utf8))
    exit(1)
}

func runCodexSettingsMode(_ arguments: [String]) -> Never {
    guard arguments.count >= 3 else { codexSettingsUsage() }
    let verb = arguments[2]
    var settings: String?
    var helper: String?
    var knownHelpers: [String] = []
    var degraded = false
    var index = 3
    while index < arguments.count {
        let argument = arguments[index]
        func value() -> String {
            guard index + 1 < arguments.count else { codexSettingsUsage() }
            index += 1
            return arguments[index]
        }
        switch argument {
        case "--settings", "--hooks": settings = value()
        case "--helper": helper = value()
        case "--known-helper": knownHelpers.append(value())
        case "--degraded":
            let raw = value()
            guard raw == "yes" || raw == "no" else { codexSettingsUsage() }
            degraded = raw == "yes"
        default: codexSettingsUsage()
        }
        index += 1
    }
    guard let settingsPath = settings, !settingsPath.isEmpty else { codexSettingsUsage() }
    let absoluteSettings = codexAbsolutePath(settingsPath)

    do {
        let read = try readCodexHooksFile(absoluteSettings)
        switch verb {
        case "validate":
            if read.exists {
                _ = try parseCodexHooksRoot(read.bytes)
            }
            exit(0)
        case "install", "uninstall":
            guard let helperPath = helper, !helperPath.isEmpty else { codexSettingsUsage() }
            var root: [String: Any] = read.exists ? try parseCodexHooksRoot(read.bytes) : [:]
            if verb == "install" {
                let changed = installCodexHooks(root: &root, helper: helperPath,
                                                knownHelpers: Set(knownHelpers), degraded: degraded)
                if !changed {
                    print("unchanged")
                    exit(0)
                }
                if read.exists {
                    try backupCodexHooksIfNeeded(prior: read.bytes, hooksPath: absoluteSettings, mode: read.mode)
                }
                let encoded = try encodeCodexHooks(root)
                let mode: mode_t = read.exists ? read.mode : 0o600
                try atomicWriteCodexHooks(encoded, to: absoluteSettings, mode: mode)
                print("updated")
                exit(0)
            } else {
                let changed = uninstallCodexHooks(root: &root, helperPaths: Set(knownHelpers).union([helperPath]))
                if !changed {
                    print("unchanged")
                    exit(0)
                }
                if read.exists && root.isEmpty {
                    try deleteCodexHooksFile(absoluteSettings)
                    print("updated")
                    exit(0)
                }
                if read.exists {
                    try backupCodexHooksIfNeeded(prior: read.bytes, hooksPath: absoluteSettings, mode: read.mode)
                }
                let encoded = try encodeCodexHooks(root)
                let mode: mode_t = read.exists ? read.mode : 0o600
                try atomicWriteCodexHooks(encoded, to: absoluteSettings, mode: mode)
                print("updated")
                exit(0)
            }
        default:
            codexSettingsUsage()
        }
    } catch {
        failCodexSettings(error)
    }
}
