import AppKit
import DshBarCore
import Foundation

/// Opens the terminal for a live session. When Herdr is running and owns the session's process,
/// focus the exact pane/tab through the Herdr CLI first; otherwise activate the terminal app
/// hosting the session's process (or the app owning it).
enum SessionFocus {
    private static let queue = DispatchQueue(label: "DshBar.session-focus", qos: .userInitiated)
    private static let terminalBundleIdentifiers: [String] = [
        "com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2",
        "com.github.wez.wezterm", "net.kovidgoyal.kitty", "org.alacritty",
    ]

    static func focus(snapshot: Snapshot) {
        let pid = snapshot.pid
        queue.async {
            let outcome = HerdrSessionNavigator().focus(pid: pid)
            DispatchQueue.main.async {
                let application: NSRunningApplication?
                if outcome.matchedPane != nil {
                    application = terminalAppHostingHerdr()
                        ?? runningApp(pid: pid)
                        ?? terminalAppOwningAncestor(pid: pid)
                } else {
                    application = runningApp(pid: pid) ?? terminalAppOwningAncestor(pid: pid)
                }
                application?.activate(options: [.activateAllWindows])
            }
        }
    }

    private static var ownPID: Int32 { ProcessInfo.processInfo.processIdentifier }

    private static func runningApp(pid: Int32) -> NSRunningApplication? {
        guard pid > 0, pid != ownPID,
              let application = NSRunningApplication(processIdentifier: pid),
              !application.isTerminated,
              application.activationPolicy != .prohibited else { return nil }
        return application
    }

    private static func runningRegularApp(pid: Int32) -> NSRunningApplication? {
        guard let application = runningApp(pid: pid),
              application.activationPolicy == .regular else { return nil }
        return application
    }

    /// Prefer a regular app ancestor (the terminal), falling back to an accessory helper only
    /// when no regular ancestor exists.
    private static func terminalAppOwningAncestor(pid: Int32) -> NSRunningApplication? {
        var accessoryFallback: NSRunningApplication?
        for ancestor in ProcessAncestry.chain(from: pid).dropFirst() {
            if ancestor == ownPID { break }
            if let application = runningRegularApp(pid: ancestor) { return application }
            if accessoryFallback == nil, let application = runningApp(pid: ancestor) {
                accessoryFallback = application
            }
        }
        return accessoryFallback
    }

    /// Finds the terminal app whose process tree contains the Herdr TUI client. Herdr's server
    /// spawns panes independently, so the session PID's ancestors do not reach the terminal.
    /// Regular GUI apps are preferred over accessory helpers (Electron/pty hosts), and DshBar's
    /// own process is never selected.
    private static func terminalAppHostingHerdr() -> NSRunningApplication? {
        var regularCandidates: [NSRunningApplication] = []
        var accessoryCandidates: [NSRunningApplication] = []
        for pid in ProcessAncestry.allPIDs() {
            guard let path = ProcessAncestry.executablePath(of: pid),
                  URL(fileURLWithPath: path).lastPathComponent == "herdr" else { continue }
            var accessoryFallback: NSRunningApplication?
            var foundRegular = false
            for ancestor in ProcessAncestry.chain(from: pid).dropFirst() {
                if ancestor == ownPID { break }
                if let application = runningRegularApp(pid: ancestor) {
                    append(application, to: &regularCandidates)
                    foundRegular = true
                    break
                }
                if accessoryFallback == nil, let application = runningApp(pid: ancestor) {
                    accessoryFallback = application
                }
            }
            if !foundRegular, let accessoryFallback {
                append(accessoryFallback, to: &accessoryCandidates)
            }
        }
        if let active = regularCandidates.first(where: { $0.isActive }) { return active }
        if let only = regularCandidates.first, regularCandidates.count == 1 { return only }
        if let first = regularCandidates.first { return first }
        if let active = accessoryCandidates.first(where: { $0.isActive }) { return active }
        if let only = accessoryCandidates.first, accessoryCandidates.count == 1 { return only }
        if let first = accessoryCandidates.first { return first }

        let terminals = NSWorkspace.shared.runningApplications.filter { application in
            guard let identifier = application.bundleIdentifier,
                  terminalBundleIdentifiers.contains(identifier),
                  !application.isTerminated,
                  application.processIdentifier != ownPID else { return false }
            return application.activationPolicy != .prohibited
        }
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           terminalBundleIdentifiers.contains(frontmost.bundleIdentifier ?? "") {
            return frontmost
        }
        if let only = terminals.first, terminals.count == 1 { return only }
        return nil
    }

    private static func append(_ application: NSRunningApplication,
                               to candidates: inout [NSRunningApplication]) {
        if !candidates.contains(where: { $0.processIdentifier == application.processIdentifier }) {
            candidates.append(application)
        }
    }
}
