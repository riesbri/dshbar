import AppKit
import DshBarCore

enum AgentSetupState: Equatable {
    case running
    case succeeded(nextStep: String, warnings: [String])
    case failed(String)
}

/// Runs a bundled installer, only after the user clicks Connect, Update or Disconnect. The
/// installers keep the user's own settings and make backups.
enum AgentSetup {
    static func run(_ connection: AgentConnection, install: Bool, appBundleURL: URL,
                    completion: @escaping (AgentSetupState) -> Void) {
        let agent = connection.agent
        let script = appBundleURL.appendingPathComponent("Contents/Resources/\(agent.installer)").path
        let environment = AgentConnections.searchEnvironment(
            ProcessInfo.processInfo.environment,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
        let process = Process()
        var isDone = false // Main thread only.
        func finish(_ result: AgentSetupState) {
            guard !isDone else { return }
            isDone = true
            completion(result)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
            guard !isDone else { return }
            if process.isRunning { process.terminate() }
            finish(.failed("The \(agent.name) installer took too long and was stopped. Try again."))
        }
        DispatchQueue.global(qos: .userInitiated).async {
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script, "--app", appBundleURL.path]
                + (install ? connection.installArguments : connection.uninstallArguments + ["--uninstall"])
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            let result: AgentSetupState
            do {
                try process.run()
                let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                result = process.terminationStatus == 0
                    ? .succeeded(nextStep: agent.nextStep(connected: install),
                                 warnings: AgentConnections.warnings(in: output))
                    : .failed(AgentConnections.failure(in: output, agent: agent))
            } catch {
                result = .failed("Could not run the \(agent.name) installer.")
            }
            DispatchQueue.main.async { finish(result) }
        }
    }
}

/// The Desktop app rewrites its profile while it runs, so it must quit before a change.
enum HarnessDesktop {
    static var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.deepseek.dsh").first
    }

    static func confirmQuit() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Quit and reopen DeepSeek Harness?"
        alert.informativeText = "It has to be closed for this change. Sessions that are working will stop."
        alert.addButton(withTitle: "Quit and Reopen")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Asks the app to quit, as its own Quit command does. Calls back with false after 15 seconds.
    static func quit(_ app: NSRunningApplication, completion: @escaping (Bool) -> Void) {
        app.terminate()
        let deadline = Date().addingTimeInterval(15)
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
            guard app.isTerminated || Date() > deadline else { return }
            timer.invalidate()
            completion(app.isTerminated)
        }
    }
}
