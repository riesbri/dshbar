import Foundation
import Testing
@testable import DshBarCore

@Suite
struct AppInfoTests {
    @Test func testBundleVersionFormatting() {
        let full = AppVersion(shortVersion: "0.1.0", build: "1")
        #expect(full.displayText == "0.1.0 (1)")
        #expect(full.accessibilityLabel == "Version 0.1.0, build 1")

        #expect(AppVersion(shortVersion: "1.2.3", build: nil).displayText == "1.2.3")
        #expect(AppVersion(shortVersion: nil, build: "42").displayText == "build 42")
        #expect(AppVersion(shortVersion: nil, build: nil).displayText == "Version unknown")
        #expect(AppVersion(shortVersion: nil, build: nil).accessibilityLabel == "Version unknown")

        // Whitespace, newlines and other controls never leak into the footer/help text.
        let cleaned = AppVersion(shortVersion: " 0.2.0\n", build: "\t42 ")
        #expect(cleaned.displayText == "0.2.0 (42)")
        #expect(cleaned.accessibilityLabel == "Version 0.2.0, build 42")
        #expect(AppVersion(shortVersion: "  ", build: "\n").displayText == "Version unknown")

        let long = AppVersion(shortVersion: String(repeating: "9", count: 200), build: "1")
        #expect(long.shortVersion?.hasSuffix("…") == true)
        #expect(long.shortVersion?.count == 65)
    }

    @Test func testLaunchAtLoginStatusIsTruthfulAndNonFatal() {
        #expect(LaunchAtLoginStatus.enabled.isEnabled)
        for status: LaunchAtLoginStatus in [.notRegistered, .requiresApproval, .notFound, .unknown] {
            #expect(!status.isEnabled)
            #expect(!status.helpText().isEmpty)
        }
        #expect(LaunchAtLoginStatus.enabled.helpText().contains("starts automatically"))
        #expect(LaunchAtLoginStatus.requiresApproval.helpText().contains("Login Items"))
        #expect(LaunchAtLoginStatus.requiresApproval.noticeText() != nil)
        #expect(LaunchAtLoginStatus.requiresApproval.noticeText()?.contains("requires approval") == true)
        #expect(LaunchAtLoginStatus.notRegistered.noticeText() == nil)
        #expect(LaunchAtLoginStatus.enabled.noticeText() == nil)

        // A failure is surfaced in help/notice and sanitized, even when the system status says
        // the item is still enabled (for example a failed unregister).
        let failure = "Operation not permitted:\n cannot change login item"
        let help = LaunchAtLoginStatus.enabled.helpText(failure: failure)
        #expect(help.contains("failed"))
        #expect(help.contains("Operation not permitted: cannot change login item"))
        #expect(!help.contains("\n"))
        #expect(LaunchAtLoginStatus.enabled.noticeText(failure: failure)?.contains("failed") == true)
        #expect(LaunchAtLoginStatus.notRegistered.helpText(failure: "   ") == LaunchAtLoginStatus.notRegistered.helpText())
    }
}
