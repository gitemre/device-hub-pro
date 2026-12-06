@testable import DeviceHubProKit
import Foundation
import XCTest

final class AgentPhase2KitTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-phase2-kit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - Hardening: SimctlClient & AdbClient & ApkInstallSet & SimulatorAppArchive

    func testSimctlLaunchAndTerminateRejectFlagInjectedBundleIDs() async throws {
        let markerFile = tempDir.appendingPathComponent("simctl-invoked")
        let fakeSimctl = try makeExecutableScript(
            named: "fake-simctl",
            body: """
            #!/bin/sh
            echo "$@" >> "\(markerFile.path)"
            exit 0
            """
        )
        let simctl = SimctlClient(simctlURL: fakeSimctl)
        let udid = UUID().uuidString

        for badID in ["--wait-for-debugger", "-v", "", "com.example bad", "com.example\nfoo"] {
            do {
                _ = try await simctl.launch(udid: udid, bundleIdentifier: badID)
                XCTFail("Expected launch to reject bundle ID '\(badID)'")
            } catch {}

            do {
                try await simctl.terminate(udid: udid, bundleIdentifier: badID)
                XCTFail("Expected terminate to reject bundle ID '\(badID)'")
            } catch {}

            do {
                _ = try await simctl.appInfo(udid: udid, bundleIdentifier: badID)
                XCTFail("Expected appInfo to reject bundle ID '\(badID)'")
            } catch {}
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: markerFile.path),
            "simctl must never be spawned for invalid bundle identifiers"
        )
    }

    func testAdbPackageMethodsRejectFlagInjectionAndInvalidNames() async throws {
        let markerFile = tempDir.appendingPathComponent("adb-invoked")
        let fakeAdb = try makeExecutableScript(
            named: "fake-adb",
            body: """
            #!/bin/sh
            echo "$@" >> "\(markerFile.path)"
            exit 0
            """
        )
        let adb = AdbClient(adbURL: fakeAdb)

        for badPkg in ["-k", "--user", "", ".leading.dot", "com.example;rm", "com.example foo"] {
            do {
                try await adb.uninstallApp(serial: "emulator-5554", package: badPkg)
                XCTFail("Expected uninstallApp to reject '\(badPkg)'")
            } catch {}

            do {
                try await adb.launchApp(serial: "emulator-5554", package: badPkg)
                XCTFail("Expected launchApp to reject '\(badPkg)'")
            } catch {}

            do {
                try await adb.forceStop(serial: "emulator-5554", package: badPkg)
                XCTFail("Expected forceStop to reject '\(badPkg)'")
            } catch {}

            do {
                try await adb.clearData(serial: "emulator-5554", package: badPkg)
                XCTFail("Expected clearData to reject '\(badPkg)'")
            } catch {}
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: markerFile.path),
            "adb must never be spawned for invalid package names"
        )
    }

    func testApkInstallSetRejectsZipSlipTraversalInToc() async throws {
        // Construct a valid protobuf BuildApksResult whose split path attempts
        // to escape the archive extraction directory via `../outside.apk`.
        var splitDesc = Android_Bundle_ApkDescription()
        splitDesc.path = "../outside.apk"
        splitDesc.splitApkMetadata = Android_Bundle_SplitApkMetadata()

        var apkSet = Android_Bundle_ApkSet()
        apkSet.apkDescription = [splitDesc]

        var variant = Android_Bundle_Variant()
        variant.variantNumber = 0
        variant.apkSet = [apkSet]

        var result = Android_Bundle_BuildApksResult()
        result.variant = [variant]
        let tocData = try result.serializedData()

        let extractDir = tempDir.appendingPathComponent("extract", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        try tocData.write(to: extractDir.appendingPathComponent("toc.pb"))
        try Data("fake".utf8).write(to: tempDir.appendingPathComponent("outside.apk"))

        do {
            _ = try await ApkInstallSet.archiveApks(
                in: extractDir,
                archiveName: "malicious.apks",
                deviceSdk: { 35 }
            )
            XCTFail("Expected zip-slip traversal in toc.pb to be rejected")
        } catch let error as AdbError {
            XCTAssertTrue("\(error)".contains("escapes"), "Unexpected error: \(error)")
        }
    }

    func testSimulatorAppArchiveExtractRejectsRelativePaths() async {
        let badArchive = URL(string: "relative/app.ipa")!
        do {
            _ = try await SimulatorAppArchive.extract(badArchive, into: tempDir)
            XCTFail("Expected relative archive URL to be rejected")
        } catch let error as SimulatorAppArchive.Failure {
            XCTAssertTrue("\(error)".contains("absolute"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // MARK: - Android Agent Input Helpers

    func testAdbTapLongPressSwipeTypeTextAndPermission() async throws {
        let logFile = tempDir.appendingPathComponent("adb-calls.log")
        let fakeAdb = try makeExecutableScript(
            named: "fake-adb-input",
            body: """
            #!/bin/sh
            printf '%s\n' "$*" >> "\(logFile.path)"
            exit 0
            """
        )
        let adb = AdbClient(adbURL: fakeAdb)

        try await adb.tap(serial: "emulator-5554", x: 120, y: 340, durationMs: 0, count: 2)
        try await adb.tap(serial: "emulator-5554", x: 50, y: 60, durationMs: 600, count: 1)
        try await adb.swipe(serial: "emulator-5554", fromX: 100, fromY: 800, toX: 100, toY: 200, durationMs: 250)
        let typed = try await adb.typeText(serial: "emulator-5554", text: "hi 100%s", submit: true)
        XCTAssertEqual(typed.charactersTyped, 8)
        XCTAssertFalse(typed.usedClipboardFallback)
        XCTAssertTrue(typed.submitted)

        try await adb.setPermission(
            serial: "emulator-5554",
            package: "com.example.app",
            action: .grant,
            permission: "android.permission.CAMERA"
        )

        let lines = try String(contentsOf: logFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        XCTAssertTrue(lines.contains("-s emulator-5554 shell input tap 120 340"))
        XCTAssertTrue(lines.contains("-s emulator-5554 shell input swipe 50 60 50 60 600"))
        XCTAssertTrue(lines.contains("-s emulator-5554 shell input swipe 100 800 100 200 250"))
        XCTAssertTrue(lines.contains("-s emulator-5554 shell input keyevent 66"))
        XCTAssertTrue(lines.contains("-s emulator-5554 shell pm grant com.example.app android.permission.CAMERA"))

        // Invalid permission name must throw before invoking adb.
        do {
            try await adb.setPermission(
                serial: "emulator-5554",
                package: "com.example.app",
                action: .grant,
                permission: "--bad-flag"
            )
            XCTFail("Expected invalid permission to throw")
        } catch let error as AdbAgentInputError {
            XCTAssertEqual(error, .invalidPermission("--bad-flag"))
        }

        // Non-ASCII without gRPC port must fail explicitly instead of silently dropping characters.
        do {
            _ = try await adb.typeText(serial: "emulator-5554", text: "merhaba ğüşöçı", emulatorGrpcPort: nil)
            XCTFail("Expected non-ASCII without emulator gRPC port to throw")
        } catch let error as AdbAgentInputError {
            XCTAssertEqual(error, .nonASCIIRequiresEmulatorClipboard)
        }
    }

    func testAdbTapDetectsXiaomiInjectEventsSecurityException() async throws {
        let fakeAdb = try makeExecutableScript(
            named: "fake-adb-xiaomi",
            body: """
            #!/bin/sh
            echo "java.lang.SecurityException: Injecting input events requires the caller (or the source of the instrumentation, if any) to have the INJECT_EVENTS permission." >&2
            exit 0
            """
        )
        let adb = AdbClient(adbURL: fakeAdb)
        do {
            try await adb.tap(serial: "MIUI123", x: 100, y: 100)
            XCTFail("Expected Xiaomi INJECT_EVENTS error")
        } catch let error as AdbAgentInputError {
            XCTAssertEqual(error, .xiaomiInputBlocked)
        }
    }

    // MARK: - iOS Simulator Direct Input (Off-MainActor + Rotation + Foldable + Pool)

    @MainActor
    func testSimulatorDirectInputRunsOffMainThreadFlushesAndRespectsRotationAndDigitizerTarget() async throws {
        var config = FakeSimulatorBridge.Configuration()
        // Landscape counterClockwise (uiOrientation = 4), native 1000x2000 -> displayed 2000x1000.
        config.properties = SimulatorScreenProperties(
            screenType: 0,
            screenID: 3,
            uiOrientation: 4,
            pixelWidth: 1000,
            pixelHeight: 2000
        )
        let pool = SimulatorInputPool()
        let bridge = FakeSimulatorBridge(config, inputPool: pool)
        let direct = SimulatorDirectInput(bridge: bridge)
        let address = SimulatorAddress(udid: UUID().uuidString)
        let panel = SimulatorSessionPanel(screenID: 3, digitizerTarget: 3)

        let geometry = await direct.readGeometry(address: address, panel: panel)
        XCTAssertEqual(geometry.rotation, .counterClockwise)
        XCTAssertEqual(geometry.displayWidth, 2000)
        XCTAssertEqual(geometry.displayHeight, 1000)

        try await direct.tap(
            address: address,
            panel: panel,
            displayX: 500,
            displayY: 250,
            displayWidth: geometry.displayWidth,
            displayHeight: geometry.displayHeight,
            rotation: geometry.rotation,
            durationMs: 0,
            count: 1
        )

        // Second call should reuse the parked input channel from the pool.
        let typed = try await direct.typeText(
            address: address,
            panel: panel,
            text: "ab",
            submit: true,
            keyboardLayout: .usQWERTY
        )
        XCTAssertEqual(typed.charactersTyped, 2)
        XCTAssertEqual(typed.layout, .usQWERTY)
        XCTAssertTrue(typed.submitted)

        XCTAssertEqual(bridge.mainThreadCalls, 0, "SimBridge must NEVER be touched on the main thread")
        XCTAssertEqual(bridge.inputs.count, 1, "Second call must reuse pooled SimulatorInputBridging")
        let input = try XCTUnwrap(bridge.inputs.first)
        XCTAssertEqual(input.digitizerTarget, 3, "Foldable inner digitizerTarget must be set")
        XCTAssertEqual(input.flushes.count, 2, "Every gesture/type call must flush HID events")

        // Verify counterClockwise rotation transformed displayed (500/2000=0.25, 250/1000=0.25)
        // into native portrait ratios (1 - v = 0.75, u = 0.25).
        if case .touch(let x, let y, let phase)? = input.sent.first {
            XCTAssertEqual(phase, .began)
            XCTAssertEqual(x, 0.75, accuracy: 0.01)
            XCTAssertEqual(y, 0.25, accuracy: 0.01)
        } else {
            XCTFail("Expected initial .touch(.began) event, got \(String(describing: input.sent.first))")
        }

        // Unmapped non-ASCII characters (emoji) must fail cleanly up front
        // without sending half-typed keystrokes.
        let sentBefore = input.sent.count
        do {
            _ = try await direct.typeText(
                address: address,
                panel: panel,
                text: "hi 🚀",
                keyboardLayout: .usQWERTY
            )
            XCTFail("Expected unmapped emoji to be rejected cleanly")
        } catch let error as SimulatorDirectInputError {
            if case .unsupportedCharacters(let sample, let layout) = error {
                XCTAssertEqual(sample, "🚀")
                XCTAssertEqual(layout, .usQWERTY)
            } else {
                XCTFail("Unexpected SimulatorDirectInputError: \(error)")
            }
        }
        XCTAssertEqual(input.sent.count, sentBefore, "Must not send partial keystrokes before rejecting unmapped text")
    }

    // MARK: - Helpers

    private func makeExecutableScript(named name: String, body: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}
