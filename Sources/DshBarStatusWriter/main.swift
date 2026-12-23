import Darwin
import DshBarCore

// Short-lived helper for the DshBar Harness status plugin. Node cannot call openat,
// renameat, flock, acl_get_fd_np or proc_pidinfo, which the v1 exporter's guarantees need.
// The plugin starts one invocation per publication; nothing here stays resident.
//
//   dshbar-status-writer identity <pid>          print "<sec> <usec> <monotonic-raw-ms>"
//   dshbar-status-writer write <pid> <key>       publish stdin (1...4096 bytes)
//   dshbar-status-writer remove <pid> <key>...   unlink records
//   dshbar-status-writer sweep <pid>             drop records of dead/reused processes
//   dshbar-status-writer hook-read <kind> <key>            print prior record body
//   dshbar-status-writer hook-write <kind> <key> [pid]     stamp stdin object and publish
//   dshbar-status-writer hook-remove <kind> <key> [pid]    unlink hook record
//   dshbar-status-writer claude-hook                       consume a Claude Code hook payload
//   dshbar-status-writer claude-statusline [--wrap ...]    publish Claude statusline context %
//   dshbar-status-writer claude-settings <verb> ...        install/uninstall Claude hooks JSON
//   dshbar-status-writer codex-hook                        consume a Codex hook payload
//   dshbar-status-writer codex-settings <verb> ...         install/uninstall Codex hooks JSON
//
// <pid> must be this helper's parent: a record can only be published under the live
// birth identity of the process that started the helper. Hook modes instead accept an
// optional claimed ancestor PID, or resolve the nearest ancestor executable named after
// <kind> (claude or codex), walking at most six live ancestors.

func fail(_ code: Int32) -> Never { exit(code) }

let arguments = CommandLine.arguments
if arguments.count >= 2 {
    if arguments[1] == "claude-hook" {
        runClaudeHookMode()
    }
    if arguments[1] == "claude-statusline" {
        runClaudeStatuslineMode(arguments)
    }
    if arguments[1] == "claude-settings" {
        runClaudeSettingsMode(arguments)
    }
    if arguments[1] == "codex-hook" {
        runCodexHookMode()
    }
    if arguments[1] == "codex-settings" {
        runCodexSettingsMode(arguments)
    }
    if ["hook-read", "hook-write", "hook-remove"].contains(arguments[1]) {
        runHookMode(arguments)
    }
}
guard arguments.count >= 3, let pid = Int32(arguments[2]), pid > 1, getppid() == pid else { fail(2) }
guard let identity = ProcessIdentity.live(pid: pid) else { fail(3) }
// Tests and isolated runs only; the directory checks apply unchanged to any override.
let store = getenv("DSHBAR_STATUS_DIR").map { StatusStore(path: String(cString: $0)) } ?? StatusStore()

func names(_ keys: ArraySlice<String>) -> [String] {
    keys.map { key in
        guard let name = RecordName(identity: identity, key: key) else { fail(2) }
        return name.fileName
    }
}

do {
    switch arguments[1] {
    case "identity" where arguments.count == 3:
        print("\(identity.seconds) \(identity.microseconds) \(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000)")
    case "write" where arguments.count == 4:
        let name = names(arguments[3...])[0]
        var bytes = [UInt8](repeating: 0, count: StatusDirectory.maxBytes + 1)
        var count = 0
        while count < bytes.count {
            let read = bytes.withUnsafeMutableBytes { Darwin.read(0, $0.baseAddress!.advanced(by: count), $0.count - count) }
            if read == 0 { break }
            if read < 0 {
                if errno == EINTR { continue }
                fail(1)
            }
            count += read
        }
        try store.publish(Array(bytes.prefix(count)), as: name)
    case "remove" where arguments.count >= 4:
        try store.remove(names(arguments[3...]))
    case "sweep" where arguments.count == 3:
        try store.sweep()
    default:
        fail(2)
    }
} catch {
    fail(1)
}
