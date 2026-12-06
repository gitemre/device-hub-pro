@testable import DeviceHubProApp
@testable import DeviceHubProKit
import DeviceHubProMCP
import Foundation
import XCTest

@MainActor
final class AgentPhase2DispatcherTests: XCTestCase {
    // MARK: - Opt-in Control Permission Gate

    func testAllControlToolsAreRefusedWhenControlPermissionIsOff() async throws {
        let model = AppModel.testing()
        XCTAssertFalse(model.preferences.mcpAllowControlActions)

        let controlTools = AgentToolName.allCases.filter(\.requiresControlPermission)
        XCTAssertEqual(controlTools.count, 17)

        for tool in controlTools {
            let result = await model.dispatchAgentTool(
                name: tool.rawValue,
                arguments: ["device_id": .string("android:emulator-5554")]
            )
            XCTAssertEqual(result.isError, true, "\(tool.rawValue) must fail while mcpAllowControlActions is false")
            let text = try extractText(result)
            XCTAssertTrue(
                text.contains("Allow AI agents to control devices"),
                "\(tool.rawValue) should explain how to enable control actions, got: \(text)"
            )
        }

        // Doctor remains callable in read-only mode and reports allow_control_actions = false.
        let doctor = await model.dispatchAgentTool(name: "doctor")
        XCTAssertNil(doctor.isError)
        let doctorJSON = try decodeJSON(try extractText(doctor))
        XCTAssertEqual(doctorJSON.objectValue?["mcp"]?.objectValue?.bool("allow_control_actions"), false)
    }

    // MARK: - Coordinate Mapper

    func testCoordinateMapperScalesNormalizedReferenceAndDeviceCoordinates() throws {
        let normMapper = try AgentCoordinateMapper(arguments: ["coordinate_space": .string("normalized")])
        let normPt = try normMapper.resolvePoint(x: 0.5, y: 0.25, displayWidth: 1080, displayHeight: 2400)
        XCTAssertEqual(normPt.x, 540, accuracy: 0.01)
        XCTAssertEqual(normPt.y, 600, accuracy: 0.01)
        XCTAssertThrowsError(try normMapper.resolvePoint(x: 1.2, y: 0.5, displayWidth: 1080, displayHeight: 2400))

        let refMapper = try AgentCoordinateMapper(arguments: [
            "reference_width": .double(486),
            "reference_height": .double(1080),
        ])
        let refPt = try refMapper.resolvePoint(x: 243, y: 540, displayWidth: 1080, displayHeight: 2400)
        XCTAssertEqual(refPt.x, 540, accuracy: 0.5)
        XCTAssertEqual(refPt.y, 1200, accuracy: 0.5)

        XCTAssertThrowsError(try AgentCoordinateMapper(arguments: ["reference_width": .double(500)]))

        let devMapper = try AgentCoordinateMapper(arguments: [:])
        XCTAssertThrowsError(try devMapper.resolvePoint(x: 2000, y: 100, displayWidth: 1080, displayHeight: 2400))
    }

    // MARK: - Path & URL Scheme Validation

    func testOpenURLValidationBlocksUnsafeSchemesGloballyAndCarrierSchemesOnPhysicalDevices() throws {
        XCTAssertEqual(
            try AgentAppValidation.validateOpenURL("https://example.com/path", isPhysical: true).absoluteString,
            "https://example.com/path"
        )
        XCTAssertEqual(
            try AgentAppValidation.validateOpenURL("myapp://checkout?id=1", isPhysical: true).absoluteString,
            "myapp://checkout?id=1"
        )

        for blocked in ["file:///etc/passwd", "content://contacts/people", "javascript:alert(1)", "data:text/html,hi"] {
            XCTAssertThrowsError(
                try AgentAppValidation.validateOpenURL(blocked, isPhysical: false),
                "Should block \(blocked) on virtual devices"
            )
            XCTAssertThrowsError(
                try AgentAppValidation.validateOpenURL(blocked, isPhysical: true),
                "Should block \(blocked) on physical devices"
            )
        }

        for physicalBlocked in ["tel:+15551234567", "sms:+15551234567", "intent://scan/#Intent;end"] {
            XCTAssertThrowsError(
                try AgentAppValidation.validateOpenURL(physicalBlocked, isPhysical: true),
                "Should block \(physicalBlocked) on physical devices"
            )
        }
    }

    func testInstallPathValidationRejectsRelativeMissingAndWrongExtensions() throws {
        let dir = try makeTempDir()
        XCTAssertThrowsError(try AgentAppValidation.validateInstallPath("relative.apk", platform: "android"))
        XCTAssertThrowsError(try AgentAppValidation.validateInstallPath("-flag.apk", platform: "android"))
        XCTAssertThrowsError(try AgentAppValidation.validateInstallPath("/nonexistent/app.apk", platform: "android"))

        let txtFile = dir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: txtFile)
        XCTAssertThrowsError(try AgentAppValidation.validateInstallPath(txtFile.path, platform: "android"))
        XCTAssertThrowsError(try AgentAppValidation.validateInstallPath(txtFile.path, platform: "ios"))

        let apkFile = dir.appendingPathComponent("demo.apk")
        try Data("apk".utf8).write(to: apkFile)
        XCTAssertEqual(
            try AgentAppValidation.validateInstallPath(apkFile.path, platform: "android"),
            apkFile.standardizedFileURL
        )
    }

    // MARK: - Wireless Android Safety & End-to-End Stub Dispatch

    func testWirelessAndroidRefusesDisconnectingWifiAndAirplaneModeWhileApplyingSafeSettings() async throws {
        let dir = try makeTempDir()
        let logFile = dir.appendingPathComponent("wireless-adb.log")
        let fakeAdb = try makeFakeAdb(in: dir, logFile: logFile)
        let model = AppModel.testing(adb: AdbClient(adbURL: fakeAdb))
        model.preferences.setMcpAllowControlActions(true)
        model.preferences.setMcpAllowPhysicalDevices(true)

        let wirelessPhone = AndroidDevice(
            serial: "192.168.1.42:41473",
            state: "device",
            model: "Pixel_9",
            device: "tokay",
            transportID: "7"
        )
        model.inventory.applyWatcherSnapshot([wirelessPhone], degraded: false)

        let result = await model.dispatchAgentTool(
            name: "set_device_settings",
            arguments: [
                "device_id": .string("android:192.168.1.42:41473"),
                "appearance": .string("dark"),
                "wifi": .bool(false),
                "airplane_mode": .bool(true),
                "slow_animations": .bool(true),
            ]
        )
        XCTAssertNil(result.isError, "Partial success should return applied + errors map")
        let json = try decodeJSON(try extractText(result)).objectValue
        XCTAssertEqual(json?["applied"]?.objectValue?.string("appearance"), "dark")
        let errors = json?["errors"]?.objectValue ?? [:]
        XCTAssertTrue((errors.string("wifi") ?? "").contains("wireless ADB"))
        XCTAssertTrue((errors.string("airplane_mode") ?? "").contains("wireless ADB"))
        XCTAssertTrue((errors.string("slow_animations") ?? "").contains("iOS simulators"))
    }

    func testAndroidTapScalesReferenceScreenshotAgainstLogicalDisplaySize() async throws {
        let dir = try makeTempDir()
        let logFile = dir.appendingPathComponent("tap-adb.log")
        let fakeAdb = try makeFakeAdb(in: dir, logFile: logFile)
        let model = AppModel.testing(adb: AdbClient(adbURL: fakeAdb))
        model.preferences.setMcpAllowControlActions(true)

        let emulator = AndroidDevice(
            serial: "emulator-5554",
            state: "device",
            model: "Pixel_9",
            device: "emu64a",
            transportID: "1"
        )
        model.inventory.applyWatcherSnapshot([emulator], degraded: false)

        // Fake adb reports wm size 1080x2400 and rotation 0.
        // Caller taps center of a 540x1200 resized screenshot -> must tap (540, 1200) on 1080x2400!
        let tapResult = await model.dispatchAgentTool(
            name: "tap",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "x": .double(270),
                "y": .double(600),
                "reference_width": .double(540),
                "reference_height": .double(1200),
            ]
        )
        XCTAssertNil(tapResult.isError)
        let payload = try decodeJSON(try extractText(tapResult)).objectValue
        XCTAssertEqual(payload?.int("x"), 540)
        XCTAssertEqual(payload?.int("y"), 1200)
        XCTAssertEqual(payload?.int("display_width"), 1080)
        XCTAssertEqual(payload?.int("display_height"), 2400)

        let calls = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertTrue(calls.contains("input tap 540 1200"), "Expected scaled tap in adb log: \(calls)")
    }

    func testAndroidAppLifecycleAndPermissionDispatchOverStubAdb() async throws {
        let dir = try makeTempDir()
        let logFile = dir.appendingPathComponent("apps-adb.log")
        let fakeAdb = try makeFakeAdb(in: dir, logFile: logFile)
        let model = AppModel.testing(adb: AdbClient(adbURL: fakeAdb))
        model.preferences.setMcpAllowControlActions(true)

        let emulator = AndroidDevice(
            serial: "emulator-5554",
            state: "device",
            model: "Pixel_9",
            device: "emu64a",
            transportID: "1"
        )
        model.inventory.applyWatcherSnapshot([emulator], degraded: false)

        let launch = await model.dispatchAgentTool(
            name: "launch_app",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "app_id": .string("com.example.demo"),
                "terminate_running": .bool(true),
            ]
        )
        XCTAssertNil(launch.isError)

        let terminate = await model.dispatchAgentTool(
            name: "terminate_app",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "app_id": .string("com.example.demo"),
            ]
        )
        XCTAssertNil(terminate.isError)

        let clear = await model.dispatchAgentTool(
            name: "clear_app_data",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "app_id": .string("com.example.demo"),
            ]
        )
        XCTAssertNil(clear.isError)

        let perm = await model.dispatchAgentTool(
            name: "simulate_event",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "kind": .string("permission"),
                "app_id": .string("com.example.demo"),
                "permission_action": .string("grant"),
                "permission_service": .string("android.permission.CAMERA"),
            ]
        )
        XCTAssertNil(perm.isError)

        // Physical Android phone refused for boot_device and shutdown_device
        model.preferences.setMcpAllowPhysicalDevices(true)
        let phone = AndroidDevice(
            serial: "R5CT123456A",
            state: "device",
            model: "Pixel_9",
            device: "tokay",
            transportID: "2"
        )
        model.inventory.applyWatcherSnapshot([emulator, phone], degraded: false)
        let bootPhone = await model.dispatchAgentTool(
            name: "boot_device",
            arguments: ["device_id": .string("android:R5CT123456A")]
        )
        XCTAssertEqual(bootPhone.isError, true)
        let stopPhone = await model.dispatchAgentTool(
            name: "shutdown_device",
            arguments: ["device_id": .string("android:R5CT123456A")]
        )
        XCTAssertEqual(stopPhone.isError, true)
    }

    // MARK: - Concurrency Gate Cancellation

    func testAsyncConcurrencyGateCancelsWaiterCleanlyWithoutLeakingPermit() async throws {
        let gate = AsyncConcurrencyGate(limit: 1)
        let startedFirst = expectation(description: "first task acquired permit")

        let holder = Task { @MainActor in
            try await gate.withPermit {
                startedFirst.fulfill()
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        await fulfillment(of: [startedFirst], timeout: 2.0)

        let cancelledWaiter = Task { @MainActor in
            try await gate.withPermit {
                XCTFail("Cancelled waiter must never execute body")
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        cancelledWaiter.cancel()

        do {
            try await cancelledWaiter.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }

        try await holder.value
        XCTAssertTrue(gate.isIdle, "Gate must return to idle with no leaked permits or waiters")

        let acquiredAfter = try await gate.withPermit { true }
        XCTAssertTrue(acquiredAfter)
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-phase2-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeFakeAdb(in dir: URL, logFile: URL) throws -> URL {
        let url = dir.appendingPathComponent("fake-adb")
        let script = """
        #!/bin/sh
        printf '%s\n' "$*" >> "\(logFile.path)"
        case "$*" in
          *"wm size"*)
            echo "Physical size: 1080x2400"
            ;;
          *"dumpsys display"*)
            echo "mOverrideDisplayInfo=DisplayInfo{..., rotation 0, ...}"
            ;;
          *"dumpsys power"*)
            echo "mWakefulness=Awake"
            ;;
          *"pm clear"*)
            echo "Success"
            ;;
        esac
        exit 0
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func extractText(_ result: MCPCallToolResult) throws -> String {
        for item in result.content {
            if case .text(let text) = item { return text }
        }
        throw XCTSkip("No text content in tool result")
    }

    private func decodeJSON(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }
}
