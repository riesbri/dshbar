import DshBarCore
import Foundation

private func appVersion() -> String {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let appBundle = executable
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    if let bundle = Bundle(url: appBundle),
       let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
        return version
    }
    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
        return version
    }
    return "unknown"
}

let preferences = PreferencesStore.resolved().load()
let herdrClient = HerdrCLIClient()
let herdrFocusProvider: (() -> HerdrFocusedPane?)? = preferences.followHerdrTab
    ? { herdrClient.fetchFocusedPane() } : nil
let result = DshBarCommand.run(arguments: Array(CommandLine.arguments.dropFirst()),
                               environment: ProcessInfo.processInfo.environment,
                               appVersion: appVersion(),
                               hideProjectName: preferences.hideProjectName,
                               herdrFocusProvider: herdrFocusProvider)
if !result.standardOutput.isEmpty {
    FileHandle.standardOutput.write(Data(result.standardOutput.utf8))
}
if !result.standardError.isEmpty {
    FileHandle.standardError.write(Data(result.standardError.utf8))
}
exit(result.exitCode)
