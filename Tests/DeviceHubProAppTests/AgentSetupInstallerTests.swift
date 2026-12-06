@testable import DeviceHubProApp
import DeviceHubProMCP
import Foundation
import XCTest

final class AgentSetupInstallerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-installer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testRelocationWarningDetectsTranslocationAndMountedVolumes() {
        XCTAssertNotNil(AgentSetupInstaller.relocationWarning(bundlePath: "/private/var/folders/xx/AppTranslocation/ABC/d/Device Hub Pro.app"))
        XCTAssertNotNil(AgentSetupInstaller.relocationWarning(bundlePath: "/Volumes/Device Hub Pro 1.2.0/Device Hub Pro.app"))
        XCTAssertNil(AgentSetupInstaller.relocationWarning(bundlePath: "/Applications/Device Hub Pro.app"))
    }

    func testInstallCLISymlinkCreatesUpdatesAndRefusesForeignFile() throws {
        let dir = try makeTempDir()
        let fakeApp = dir.appendingPathComponent("Device Hub Pro.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)
        let sourceCLI = fakeApp.appendingPathComponent("dhp")
        try "#!/bin/sh\necho ok\n".write(to: sourceCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sourceCLI.path)

        let targetBin = dir.appendingPathComponent("bin", isDirectory: true)

        // Fresh install succeeds and reports PATH hint when targetBin is not on PATH.
        let first = try AgentSetupInstaller.installCLISymlink(
            sourceCLI: sourceCLI,
            bundlePath: "/Applications/Device Hub Pro.app",
            targetDirectory: targetBin,
            pathEnvironment: "/usr/bin:/bin"
        )
        XCTAssertEqual(first.installedPath, targetBin.appendingPathComponent("dhp").path)
        XCTAssertNotNil(first.pathHint)

        // Re-installing over our own symlink succeeds with no PATH hint when on PATH.
        let second = try AgentSetupInstaller.installCLISymlink(
            sourceCLI: sourceCLI,
            bundlePath: "/Applications/Device Hub Pro.app",
            targetDirectory: targetBin,
            pathEnvironment: "\(targetBin.path):/usr/bin"
        )
        XCTAssertNil(second.pathHint)

        // Replacing with an unrelated regular file -> MUST refuse to overwrite.
        let dest = targetBin.appendingPathComponent("dhp")
        try FileManager.default.removeItem(at: dest)
        try "foreign binary".write(to: dest, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try AgentSetupInstaller.installCLISymlink(
            sourceCLI: sourceCLI,
            bundlePath: "/Applications/Device Hub Pro.app",
            targetDirectory: targetBin,
            pathEnvironment: targetBin.path
        )) { error in
            XCTAssertEqual(error as? AgentSetupInstaller.InstallError, .targetConflict(dest.path))
        }
    }

    func testInstallSkillWritesEmbeddedMarkdownAndRefusesSymlinkTarget() throws {
        let home = try makeTempDir()
        let installed = try AgentSetupInstaller.installSkill(destination: .claudeCode, homeDirectory: home)
        let contents = try String(contentsOf: installed, encoding: .utf8)
        XCTAssertEqual(contents, AgentSetupTemplates.skillMarkdown)

        // Replace with a symlink -> MUST refuse via O_NOFOLLOW / lstat check.
        try FileManager.default.removeItem(at: installed)
        let decoy = home.appendingPathComponent("decoy.txt")
        try "untouched".write(to: decoy, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: installed, withDestinationURL: decoy)

        XCTAssertThrowsError(try AgentSetupInstaller.installSkill(destination: .claudeCode, homeDirectory: home)) { error in
            XCTAssertEqual(error as? AgentSetupInstaller.InstallError, .targetConflict(installed.path))
        }
        XCTAssertEqual(try String(contentsOf: decoy, encoding: .utf8), "untouched")
    }

    func testPreferredInstallDirectorySupportsAppleSiliconIntelAndFallback() throws {
        let root = try makeTempDir()
        let home = root.appendingPathComponent("home", isDirectory: true)
        let armBin = root.appendingPathComponent("opt-homebrew-bin", isDirectory: true)
        let intelBin = root.appendingPathComponent("usr-local-bin", isDirectory: true)

        // 1. Neither exists -> ~/.local/bin fallback
        XCTAssertEqual(
            AgentSetupInstaller.preferredInstallDirectory(homeDirectory: home, homebrewBin: armBin, localBin: intelBin),
            home.appendingPathComponent(".local/bin", isDirectory: true)
        )

        // 2. Only Intel /usr/local/bin exists -> chooses it
        try FileManager.default.createDirectory(at: intelBin, withIntermediateDirectories: true)
        XCTAssertEqual(
            AgentSetupInstaller.preferredInstallDirectory(homeDirectory: home, homebrewBin: armBin, localBin: intelBin),
            intelBin
        )

        // 3. Apple Silicon /opt/homebrew/bin also exists -> prefers /opt/homebrew/bin
        try FileManager.default.createDirectory(at: armBin, withIntermediateDirectories: true)
        XCTAssertEqual(
            AgentSetupInstaller.preferredInstallDirectory(homeDirectory: home, homebrewBin: armBin, localBin: intelBin),
            armBin
        )
    }
}
