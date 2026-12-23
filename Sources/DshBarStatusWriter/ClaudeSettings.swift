import CryptoKit
import Darwin
import Foundation

// Strict JSON merge/backup/atomic-write helper for install-claude-code-hooks.sh.
// Doing the settings.json edit in compiled Swift keeps JSON parsing, handler
// identity matching, backups and fsync/rename atomicity out of fragile shell
// text manipulation. This mode exits nonzero with a diagnostic on error; the
// hook mode above is the one that must always exit 0 silently.

private struct SettingsFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private let claudeSettingsEvents = [
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
    "PostToolUse", "PostToolUseFailure", "MessageDisplay", "Stop", "StopFailure",
    "Interrupt", "PreCompact", "PostCompact", "SessionEnd",
]

private func canonicalTimeout(_ event: String) -> Int? {
    switch event {
    case "MessageDisplay": return 2
    case "SessionEnd": return nil
    default: return 5
    }
}

private func canonicalHandler(event: String, helper: String) -> [String: Any] {
    var handler: [String: Any] = [
        "type": "command",
        "command": helper,
        "args": ["claude-hook"],
    ]
    if let timeout = canonicalTimeout(event) {
        handler["timeout"] = timeout
    }
    return handler
}

private func handlerMatchesCanonical(_ handler: [String: Any], canonical: [String: Any]) -> Bool {
    NSDictionary(dictionary: handler).isEqual(to: canonical)
}

private func isOurHandler(_ handler: [String: Any], helperPaths: Set<String>) -> Bool {
    guard (handler["type"] as? String) == "command",
          let command = handler["command"] as? String, helperPaths.contains(command),
          let args = handler["args"] as? [Any], args.count == 1,
          let arg = args[0] as? String, arg == "claude-hook" else { return false }
    return true
}

private func parseSettingsRoot(_ data: Data, requireNonEmpty: Bool = true) throws -> [String: Any] {
    if requireNonEmpty && data.isEmpty {
        throw SettingsFailure("settings file is empty, not valid JSON")
    }
    let object: Any
    do {
        object = try JSONSerialization.jsonObject(with: data, options: [])
    } catch {
        throw SettingsFailure("invalid JSON in settings file: \(error.localizedDescription)")
    }
    guard let root = object as? [String: Any] else {
        throw SettingsFailure("settings root must be a JSON object")
    }
    if let hooksValue = root["hooks"] {
        guard let hooks = hooksValue as? [String: Any] else {
            throw SettingsFailure("settings \"hooks\" must be a JSON object")
        }
        for event in claudeSettingsEvents {
            if let value = hooks[event], !(value is [Any]) {
                throw SettingsFailure("settings hooks.\(event) must be an array")
            }
        }
    }
    return root
}

private func encodeSettings(_ root: [String: Any]) throws -> Data {
    guard JSONSerialization.isValidJSONObject(root) else {
        throw SettingsFailure("settings could not be serialized")
    }
    var data = try JSONSerialization.data(
        withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    data.append(0x0A)
    return data
}

private func parentDirectory(_ path: String) -> String {
    let parent = (path as NSString).deletingLastPathComponent
    return parent.isEmpty ? "." : parent
}

private func absolutePath(_ path: String) -> String {
    if path.hasPrefix("/") { return path }
    return FileManager.default.currentDirectoryPath + "/" + path
}

private func fileStatus(_ path: String) -> (exists: Bool, isRegular: Bool, isSymlink: Bool, mode: mode_t)? {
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

private func readSettingsFile(_ path: String) throws -> (exists: Bool, bytes: Data, mode: mode_t) {
    guard let status = fileStatus(path) else {
        throw SettingsFailure("cannot stat settings file: \(path)")
    }
    guard status.exists else { return (false, Data(), 0) }
    guard !status.isSymlink else {
        throw SettingsFailure("refusing symlinked settings file: \(path)")
    }
    guard status.isRegular else {
        throw SettingsFailure("settings path is not a regular file: \(path)")
    }
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return (true, data, status.mode)
    } catch {
        throw SettingsFailure("cannot read settings file \(path): \(error.localizedDescription)")
    }
}

/// Creates missing parent directories with mode 0700. Existing directories are left alone.
private func ensureDirectory(_ path: String) throws {
    let absolute = absolutePath(path)
    var current = ""
    for component in absolute.split(separator: "/") {
        current += "/" + component
        var info = stat()
        if lstat(current, &info) == 0 {
            if info.st_mode & S_IFMT == S_IFLNK {
                // Resolve directory symlinks (for example /var -> /private/var) the way the OS does.
                var target = stat()
                guard stat(current, &target) == 0, target.st_mode & S_IFMT == S_IFDIR else {
                    throw SettingsFailure("settings directory component is not a directory: \(current)")
                }
            } else {
                guard info.st_mode & S_IFMT == S_IFDIR else {
                    throw SettingsFailure("settings directory component is not a directory: \(current)")
                }
            }
            continue
        }
        if errno != ENOENT {
            throw SettingsFailure("cannot stat settings directory \(current): \(String(cString: strerror(errno)))")
        }
        if mkdir(current, 0o700) != 0 {
            if errno == EEXIST { continue }
            throw SettingsFailure("cannot create settings directory \(current): \(String(cString: strerror(errno)))")
        }
        if chmod(current, 0o700) != 0 {
            throw SettingsFailure("cannot set mode 0700 on \(current): \(String(cString: strerror(errno)))")
        }
    }
}

private func reparseCheck(_ data: Data) throws {
    _ = try parseSettingsRoot(data)
}

private func atomicWrite(_ bytes: Data, to path: String, mode: mode_t) throws {
    let directory = parentDirectory(path)
    try ensureDirectory(directory)
    let basename = (path as NSString).lastPathComponent
    if basename.isEmpty || basename == "." || basename == ".." {
        throw SettingsFailure("invalid settings path: \(path)")
    }
    let temp = directory + "/." + basename + "." + String(getpid()) + ".tmp"
    unlink(temp)
    let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
        throw SettingsFailure("cannot create staging file for \(path): \(String(cString: strerror(errno)))")
    }
    var published = false
    defer {
        if !published { unlink(temp) }
    }
    do {
        defer { close(fd) }
        if fchmod(fd, mode) != 0 {
            throw SettingsFailure("cannot set mode on staging file: \(String(cString: strerror(errno)))")
        }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw SettingsFailure("cannot write settings file: \(String(cString: strerror(errno)))")
                }
                offset += count
            }
        }
        if fsync(fd) != 0 {
            throw SettingsFailure("cannot fsync settings file: \(String(cString: strerror(errno)))")
        }
    }
    // Re-parse what actually landed on disk before replacing the user's file.
    let staged: Data
    do {
        staged = try Data(contentsOf: URL(fileURLWithPath: temp))
        try reparseCheck(staged)
    } catch {
        unlink(temp)
        throw SettingsFailure("staged settings failed re-parse: \(error)")
    }
    if staged != bytes {
        unlink(temp)
        throw SettingsFailure("staged settings changed while writing")
    }
    if rename(temp, path) != 0 {
        throw SettingsFailure("cannot replace \(path): \(String(cString: strerror(errno)))")
    }
    published = true
    let dirFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    if dirFD >= 0 {
        fsync(dirFD)
        close(dirFD)
    }
}

private func backupIfNeeded(prior: Data, settingsPath: String, mode: mode_t) throws {
    let backup = settingsPath + ".bak"
    var info = stat()
    if lstat(backup, &info) == 0 { return }
    guard errno == ENOENT else {
        throw SettingsFailure("cannot inspect backup path \(backup): \(String(cString: strerror(errno)))")
    }
    try atomicWrite(prior, to: backup, mode: 0o600)
}

private func isEnabledFlag(_ value: Any?) -> Bool {
    if let bool = value as? Bool { return bool }
    if let number = value as? NSNumber {
        let type = String(cString: number.objCType)
        if type == "c" || type == "B" { return number.boolValue }
    }
    return false
}

private func warnDisabledHooks(root: [String: Any], path: String, alreadyWarned: inout Set<String>) {
    if isEnabledFlag(root["disableAllHooks"]), alreadyWarned.insert("disableAllHooks").inserted {
        FileHandle.standardError.write(Data(
            "warning: disableAllHooks is enabled in \(path); Claude Code hooks will not run.\n".utf8))
    }
    if isEnabledFlag(root["allowManagedHooksOnly"]), alreadyWarned.insert("allowManagedHooksOnly").inserted {
        FileHandle.standardError.write(Data(
            "warning: allowManagedHooksOnly is enabled in \(path); user hooks (including these) will not run.\n".utf8))
    }
}

private func warnDisabledHooks(managedPaths: [String], alreadyWarned: inout Set<String>) {
    for path in managedPaths {
        guard let status = fileStatus(path), status.exists, status.isRegular,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let root = try? parseSettingsRoot(data) else { continue }
        warnDisabledHooks(root: root, path: path, alreadyWarned: &alreadyWarned)
    }
}

private func installHooks(root: inout [String: Any], helper: String,
                          knownHelpers: Set<String>) -> Bool {
    var hooks = (root["hooks"] as? [String: Any]) ?? [:]
    let helperPaths = knownHelpers.union([helper])
    let canonicalEvents = claudeSettingsEvents
    let canonicalSet = Set(canonicalEvents)

    var existingCanonical: Set<String> = []
    for event in canonicalEvents {
        guard let groups = hooks[event] as? [Any] else { continue }
        let canonical = canonicalHandler(event: event, helper: helper)
        for group in groups {
            guard let dict = group as? [String: Any],
                  dict["matcher"] == nil,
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
        let canonical = isCanonicalEvent ? canonicalHandler(event: event, helper: helper) : nil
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
                if isOurHandler(handler, helperPaths: helperPaths) {
                    if keepExisting, !keptCanonical, let canonical, dict["matcher"] == nil,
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
        groups.append(["hooks": [canonicalHandler(event: event, helper: helper)]])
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

private func uninstallHooks(root: inout [String: Any], helperPaths: Set<String>) -> Bool {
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
                if isOurHandler(handler, helperPaths: helperPaths) {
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


private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func jsonEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil):
        return true
    case let (a?, b?):
        guard JSONSerialization.isValidJSONObject([a]),
              JSONSerialization.isValidJSONObject([b]),
              let da = try? JSONSerialization.data(withJSONObject: [a], options: [.sortedKeys]),
              let db = try? JSONSerialization.data(withJSONObject: [b], options: [.sortedKeys]) else {
            return false
        }
        return da == db
    default:
        return false
    }
}

private struct StatuslineState {
    let path: String
    let present: Bool
    let original: Any?
}

private func statuslineStateDirectory(helper: String) -> String {
    parentDirectory(absolutePath(helper)) + "/statusline-state"
}

private func statuslineStatePath(settingsPath: String, helper: String) -> String {
    let digest = SHA256.hash(data: Data(settingsPath.utf8))
    let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    return statuslineStateDirectory(helper: helper) + "/" + hex + ".json"
}

private func ensurePrivateStatuslineDirectory(_ path: String) throws {
    try ensureDirectory(path)
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
        throw SettingsFailure("statusline state directory is not a real directory: \(path)")
    }
    guard info.st_uid == getuid() else {
        throw SettingsFailure("statusline state directory is not owned by the current user: \(path)")
    }
    if info.st_mode & 0o777 != 0o700 {
        if chmod(path, 0o700) != 0 {
            throw SettingsFailure("cannot set mode 0700 on statusline state directory: \(path)")
        }
    }
}

/// Reads the 0600 statusline state file with a regular-file check and the
/// shared 1 MiB size cap so installer/uninstaller state reads stay bounded.
private func readStatuslineStateData(_ path: String) throws -> Data {
    var info = stat()
    guard lstat(path, &info) == 0 else {
        throw SettingsFailure("cannot stat statusline state file: \(path)")
    }
    guard info.st_mode & S_IFMT == S_IFREG else {
        throw SettingsFailure("statusline state path is not a regular file: \(path)")
    }
    guard info.st_size >= 0, info.st_size <= off_t(claudeStatuslineStateCap) else {
        throw SettingsFailure("statusline state file is too large (limit \(claudeStatuslineStateCap) bytes): \(path)")
    }
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
        throw SettingsFailure("cannot read statusline state file \(path): \(String(cString: strerror(errno)))")
    }
    defer { close(fd) }
    var opened = stat()
    guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG else {
        throw SettingsFailure("statusline state path is not a regular file: \(path)")
    }
    guard opened.st_size >= 0, opened.st_size <= off_t(claudeStatuslineStateCap) else {
        throw SettingsFailure("statusline state file is too large (limit \(claudeStatuslineStateCap) bytes): \(path)")
    }
    var data = Data()
    data.reserveCapacity(min(Int(opened.st_size), 64 * 1024))
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
        let remaining = claudeStatuslineStateCap + 1 - data.count
        if remaining <= 0 { break }
        let want = min(buffer.count, remaining)
        let count = buffer.withUnsafeMutableBytes { raw in
            Darwin.read(fd, raw.baseAddress, want)
        }
        if count == 0 { break }
        if count < 0 {
            if errno == EINTR { continue }
            throw SettingsFailure("cannot read statusline state file \(path): \(String(cString: strerror(errno)))")
        }
        data.append(contentsOf: buffer[0..<count])
    }
    guard data.count <= claudeStatuslineStateCap else {
        throw SettingsFailure("statusline state file is too large (limit \(claudeStatuslineStateCap) bytes): \(path)")
    }
    return data
}

private func readStatuslineState(_ path: String, settingsPath: String) throws -> StatuslineState? {
    guard let status = fileStatus(path) else {
        throw SettingsFailure("cannot stat statusline state file: \(path)")
    }
    guard status.exists else { return nil }
    guard !status.isSymlink else {
        throw SettingsFailure("refusing symlinked statusline state file: \(path)")
    }
    guard status.isRegular else {
        throw SettingsFailure("statusline state path is not a regular file: \(path)")
    }
    let data = try readStatuslineStateData(path)
    guard let object = try? JSONSerialization.jsonObject(with: data, options: []),
          let dict = object as? [String: Any],
          let version = (dict["version"] as? NSNumber)?.intValue, version == 1,
          let recordedPath = dict["settings_path"] as? String, recordedPath == settingsPath,
          let present = dict["present"] as? Bool else {
        throw SettingsFailure("invalid statusline state file: \(path)")
    }
    if present {
        guard dict.keys.contains("original") else {
            throw SettingsFailure("invalid statusline state file (missing original): \(path)")
        }
        return StatuslineState(path: path, present: true, original: dict["original"])
    }
    return StatuslineState(path: path, present: false, original: nil)
}

private func encodeStatuslineState(settingsPath: String, present: Bool, original: Any?) throws -> Data {
    var dict: [String: Any] = [
        "version": 1,
        "settings_path": settingsPath,
        "present": present,
    ]
    if present { dict["original"] = original ?? NSNull() }
    guard JSONSerialization.isValidJSONObject(dict) else {
        throw SettingsFailure("statusline state could not be serialized")
    }
    var data = try JSONSerialization.data(
        withJSONObject: dict, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    data.append(0x0A)
    return data
}

private func statuslineWrapperCommand(helper: String, statePath: String, wrap: Bool) -> String {
    var command = shellQuote(helper) + " claude-statusline"
    if wrap {
        command += " --wrap --state " + shellQuote(statePath)
    }
    return command
}

private func statuslineCommandLooksOurs(_ root: [String: Any], helper: String) -> Bool {
    guard let statusline = root["statusLine"] as? [String: Any],
          let command = statusline["command"] as? String else { return false }
    let basename = (helper as NSString).lastPathComponent
    return command.contains("claude-statusline")
        && (command.contains(helper) || command.contains(basename))
}

private func validatedOriginalStatusLine(present: Bool, value: Any?) throws -> [String: Any]? {
    guard present, let value else { return nil }
    if value is NSNull { return nil }
    guard let object = value as? [String: Any] else {
        throw SettingsFailure("settings \"statusLine\" must be a JSON object")
    }
    if let type = object["type"], !(type is NSNull) {
        guard let typeString = type as? String, typeString == "command" else {
            throw SettingsFailure("settings \"statusLine.type\" must be \"command\"")
        }
    }
    if let command = object["command"], !(command is NSNull), !(command is String) {
        throw SettingsFailure("settings \"statusLine.command\" must be a string")
    }
    return object
}

private struct StatuslineInstallPlan {
    let changed: Bool
    let originalPresent: Bool
    let newStatePath: String?
    let newStateData: Data?
}

private func planStatuslineInstall(root: inout [String: Any], helper: String, mode: String,
                                   settingsPath: String) throws -> StatuslineInstallPlan {
    let absoluteHelper = absolutePath(helper)
    let statePath = statuslineStatePath(settingsPath: settingsPath, helper: absoluteHelper)
    let existingState = try readStatuslineState(statePath, settingsPath: settingsPath)
    let currentPresent = root.keys.contains("statusLine")
    let currentValue = root["statusLine"]
    let originalPresent: Bool
    let originalValue: Any?
    var newStatePath: String?
    var newStateData: Data?
    // The recorded original only applies while our wrapper is still the current value. If the
    // user has changed or removed statusLine since, their current value is the new original.
    if let existingState, statuslineCommandLooksOurs(root, helper: absoluteHelper) {
        originalPresent = existingState.present
        originalValue = existingState.original
    } else {
        if existingState == nil, statuslineCommandLooksOurs(root, helper: absoluteHelper) {
            throw SettingsFailure("existing DShBar statusline wrapper has no recorded original state (\(statePath)); refusing to overwrite")
        }
        originalPresent = currentPresent
        originalValue = currentValue
        newStatePath = statePath
        newStateData = try encodeStatuslineState(settingsPath: settingsPath, present: originalPresent,
                                                 original: originalValue)
    }
    let originalObject = try validatedOriginalStatusLine(present: originalPresent, value: originalValue)
    var desired: [String: Any] = originalObject ?? [:]
    if !(desired["type"] is String) { desired["type"] = "command" }
    desired["command"] = statuslineWrapperCommand(helper: absoluteHelper, statePath: statePath,
                                                  wrap: mode == "wrap")
    let changed = !(currentPresent && jsonEqual(currentValue, desired))
    if changed { root["statusLine"] = desired }
    return StatuslineInstallPlan(changed: changed, originalPresent: originalPresent,
                                 newStatePath: newStatePath, newStateData: newStateData)
}

private struct StatuslineRestoreResult {
    let changed: Bool
    let stateRemoved: Bool
    var keptUserValue = false
}

private func restoreStatusline(root: inout [String: Any], helper: String, settingsPath: String,
                               settingsExists: Bool) throws -> StatuslineRestoreResult {
    let absoluteHelper = absolutePath(helper)
    let statePath = statuslineStatePath(settingsPath: settingsPath, helper: absoluteHelper)
    if let state = try readStatuslineState(statePath, settingsPath: settingsPath) {
        var changed = false
        if settingsExists {
            // Never replace a statusLine the user set (or removed) after installing ours.
            guard statuslineCommandLooksOurs(root, helper: absoluteHelper) else {
                return StatuslineRestoreResult(changed: false, stateRemoved: true, keptUserValue: true)
            }
            if state.present {
                if !jsonEqual(root["statusLine"], state.original) {
                    root["statusLine"] = state.original ?? NSNull()
                    changed = true
                }
            } else if root.keys.contains("statusLine") {
                root.removeValue(forKey: "statusLine")
                changed = true
            }
        }
        return StatuslineRestoreResult(changed: changed, stateRemoved: true)
    }
    if settingsExists, statuslineCommandLooksOurs(root, helper: absoluteHelper) {
        root.removeValue(forKey: "statusLine")
        return StatuslineRestoreResult(changed: true, stateRemoved: false)
    }
    return StatuslineRestoreResult(changed: false, stateRemoved: false)
}

private func settingsUsage() -> Never {
    FileHandle.standardError.write(Data(
        "usage: dshbar-status-writer claude-settings <validate|install|uninstall> --settings PATH [--helper PATH] [--known-helper PATH]... [--managed-settings PATH]... [--statusline off|wrap|replace]\n".utf8))
    exit(2)
}

private func failSettings(_ error: Error) -> Never {
    let message = (error as? SettingsFailure)?.description ?? String(describing: error)
    FileHandle.standardError.write(Data("claude-settings: \(message)\n".utf8))
    exit(1)
}

func runClaudeSettingsMode(_ arguments: [String]) -> Never {
    guard arguments.count >= 3 else { settingsUsage() }
    let verb = arguments[2]
    var settings: String?
    var helper: String?
    var knownHelpers: [String] = []
    var managedPaths: [String] = []
    var statuslineMode = "off"
    var index = 3
    while index < arguments.count {
        let argument = arguments[index]
        func value() -> String {
            guard index + 1 < arguments.count else { settingsUsage() }
            index += 1
            return arguments[index]
        }
        switch argument {
        case "--settings": settings = value()
        case "--helper": helper = value()
        case "--known-helper": knownHelpers.append(value())
        case "--managed-settings": managedPaths.append(value())
        case "--statusline":
            let raw = value()
            guard raw == "off" || raw == "wrap" || raw == "replace" else { settingsUsage() }
            statuslineMode = raw
        default: settingsUsage()
        }
        index += 1
    }
    guard let settingsPath = settings, !settingsPath.isEmpty else { settingsUsage() }
    let absoluteSettings = absolutePath(settingsPath)

    do {
        let read = try readSettingsFile(absoluteSettings)
        switch verb {
        case "validate":
            if read.exists {
                let root = try parseSettingsRoot(read.bytes)
                if statuslineMode != "off", let value = root["statusLine"] {
                    _ = try validatedOriginalStatusLine(present: true, value: value)
                }
            }
            exit(0)
        case "install", "uninstall":
            guard let helperPath = helper, !helperPath.isEmpty else { settingsUsage() }
            var root: [String: Any] = read.exists ? try parseSettingsRoot(read.bytes) : [:]
            var hooksChanged = false
            var statuslineChanged = false
            var statuslineOriginalPresent = false
            var pendingState: (path: String, data: Data)?
            var statePathToRemove: String?
            if verb == "install" {
                hooksChanged = installHooks(root: &root, helper: helperPath,
                                            knownHelpers: Set(knownHelpers))
                if statuslineMode != "off" {
                    let plan = try planStatuslineInstall(root: &root, helper: helperPath,
                                                         mode: statuslineMode, settingsPath: absoluteSettings)
                    statuslineChanged = plan.changed
                    statuslineOriginalPresent = plan.originalPresent
                    if let path = plan.newStatePath, let data = plan.newStateData {
                        pendingState = (path, data)
                    }
                }
            } else {
                hooksChanged = uninstallHooks(root: &root, helperPaths: Set(knownHelpers).union([helperPath]))
                let restore = try restoreStatusline(root: &root, helper: helperPath,
                                                    settingsPath: absoluteSettings, settingsExists: read.exists)
                statuslineChanged = restore.changed
                if restore.keptUserValue {
                    FileHandle.standardError.write(Data(
                        "note: statusLine was changed after DshBar was installed; keeping the current value.\n".utf8))
                }
                if restore.stateRemoved {
                    statePathToRemove = statuslineStatePath(settingsPath: absoluteSettings,
                                                            helper: absolutePath(helperPath))
                }
            }
            let changed = hooksChanged || statuslineChanged
            var warned: Set<String> = []
            if read.exists { warnDisabledHooks(root: root, path: absoluteSettings, alreadyWarned: &warned) }
            warnDisabledHooks(managedPaths: managedPaths, alreadyWarned: &warned)
            if verb == "install", statuslineMode == "replace", statuslineOriginalPresent {
                FileHandle.standardError.write(Data(
                    "warning: --statusline replace replaces the existing statusLine configuration; the original value is saved for --uninstall restoration.\n".utf8))
            }
            if !changed {
                if let statePathToRemove { unlink(statePathToRemove) }
                print("unchanged")
                exit(0)
            }
            if let pendingState {
                try ensurePrivateStatuslineDirectory(parentDirectory(pendingState.path))
                try atomicWrite(pendingState.data, to: pendingState.path, mode: 0o600)
            }
            if read.exists {
                try backupIfNeeded(prior: read.bytes, settingsPath: absoluteSettings, mode: read.mode)
            }
            let encoded = try encodeSettings(root)
            let mode: mode_t = read.exists ? read.mode : 0o600
            try atomicWrite(encoded, to: absoluteSettings, mode: mode)
            if let statePathToRemove { unlink(statePathToRemove) }
            print("updated")
            exit(0)
        default:
            settingsUsage()
        }
    } catch {
        failSettings(error)
    }
}
