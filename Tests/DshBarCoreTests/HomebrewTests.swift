import Foundation
import Testing
@testable import DshBarCore

@Suite
struct HomebrewTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dshbar-homebrew-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    @Test func testDetectManualWhenNoCaskroomReceipt() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let caskroom = directory.appendingPathComponent("Caskroom")
        try FileManager.default.createDirectory(at: caskroom, withIntermediateDirectories: true)
        #expect(HomebrewCask.detect(environment: [:], caskroomDirectories: [caskroom.path]) == .manual)
        #expect(!InstallKind.manual.isHomebrew)
        #expect(InstallKind.manual.installedCaskVersion == nil)
    }

    @Test func testDetectHomebrewReceiptAndVersion() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let caskDir = directory.appendingPathComponent("Caskroom/dshbar")
        let metadata = caskDir.appendingPathComponent(".metadata")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: metadata.appendingPathComponent("0.3.0"), withIntermediateDirectories: true)
        try Data(#"{"homebrew_version":"7.0.21","source":{"tap":"riesbri/tap","version":"0.3.0"}}"#.utf8)
            .write(to: metadata.appendingPathComponent("INSTALL_RECEIPT.json"))
        let kind = HomebrewCask.detect(environment: [:], caskroomDirectories: [directory.appendingPathComponent("Caskroom").path])
        #expect(kind == .homebrew(version: "0.3.0"))
        #expect(kind.isHomebrew)
        #expect(kind.installedCaskVersion == "0.3.0")
    }

    @Test func testReceiptFallbackAndMalformedReceipt() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let metadata = directory.appendingPathComponent(".metadata")
        try FileManager.default.createDirectory(at: metadata.appendingPathComponent("0.10.0"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: metadata.appendingPathComponent("0.9.0"), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: metadata.appendingPathComponent("INSTALL_RECEIPT.json"))
        #expect(HomebrewCask.installedVersion(in: directory) == "0.10.0")

        let noReceipt = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: noReceipt) }
        #expect(HomebrewCask.installedVersion(in: noReceipt) == nil)
    }

    @Test func testEnvironmentOverrideAndNonDirectoriesIgnored() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first")
        let second = directory.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        let caskDir = second.appendingPathComponent("dshbar")
        try FileManager.default.createDirectory(at: caskDir.appendingPathComponent(".metadata"), withIntermediateDirectories: true)
        #expect(HomebrewCask.detect(environment: ["DSHBAR_CASKROOM_DIR": "\(first):\(second)"])
            == .homebrew(version: nil))

        // A regular file or symlink at the token slot is not a directory receipt.
        let fake = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fake) }
        try Data().write(to: fake.appendingPathComponent("dshbar"))
        #expect(HomebrewCask.detect(environment: [:], caskroomDirectories: [fake.path]) == .manual)
    }

    @Test func testExactlyOneUpdaterPerInstallKind() {
        #expect(HomebrewCask.updateController(for: .manual) == .manualReleaseCheck)
        #expect(HomebrewCask.updateController(for: .homebrew(version: "0.3.0")) == .homebrewCask)
    }

    @Test func testUpgradeCommandAndRelaunchAreFixedAndInjected() {
        #expect(HomebrewUpgrade.arguments == ["upgrade", "--cask", "dshbar"])
        #expect(HomebrewUpgrade.executableCandidates(environment: [:]) == ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"])
        #expect(HomebrewUpgrade.executableCandidates(environment: ["DSHBAR_BREW": "/tmp/custom brew"])
            == ["/tmp/custom brew", "/opt/homebrew/bin/brew", "/usr/local/bin/brew"])
        #expect(HomebrewUpgrade.executable(environment: [:], isExecutable: { $0 == "/usr/local/bin/brew" }) == "/usr/local/bin/brew")
        #expect(HomebrewUpgrade.executable(environment: [:], isExecutable: { _ in false }) == nil)
        let relaunch = HomebrewUpgrade.relaunchInvocation(bundlePath: "/Applications/DshBar.app")
        #expect(relaunch.executable == "/bin/sh")
        #expect(relaunch.arguments.first == "-c")
        #expect(relaunch.arguments.last == "/Applications/DshBar.app")
        #expect(!relaunch.arguments[1].contains("/Applications"))
    }

    @Test func testUpgradeState() {
        #expect(HomebrewUpgradeState.idle.isRunning == false)
        #expect(HomebrewUpgradeState.running.isRunning == true)
        #expect(HomebrewUpgradeState.failed("boom").notice == "boom")
        #expect(HomebrewUpgradeState.idle.notice == nil)
    }
}
