@testable import DeviceHubProApp
@testable import DeviceHubProKit
import DeviceHubProMCP
import Foundation
import XCTest

@MainActor
final class AgentToolDispatcherTests: XCTestCase {
    func testAgentDeviceIDParsesValidFormatsAndRejectsImplicitSelectors() throws {
        XCTAssertEqual(try AgentDeviceID.parse("android:emulator-5554"), .androidSerial("emulator-5554"))
        // Wireless serials contain colons (host:port and IPv6).
        XCTAssertEqual(
            try AgentDeviceID.parse("android:192.168.1.42:41473"),
            .androidSerial("192.168.1.42:41473")
        )
        XCTAssertEqual(
            try AgentDeviceID.parse("android:[fe80::1]:5555"),
            .androidSerial("[fe80::1]:5555")
        )
        XCTAssertEqual(try AgentDeviceID.parse("android-avd:Pixel_9_Pro"), .androidAvd("Pixel_9_Pro"))

        let udid = "a1b2c3d4-e5f6-4789-abcd-1234567890ef"
        XCTAssertEqual(try AgentDeviceID.parse("ios-sim:\(udid)"), .iosSimulator(udid.uppercased()))
        XCTAssertEqual(try AgentDeviceID.parse("ios-device:00008101-001a"), .iosDevice("00008101-001A"))

        for bad in ["booted", "all", "unavailable", "any", "default", "ios-sim:booted", "android:all"] {
            XCTAssertThrowsError(try AgentDeviceID.parse(bad), "Expected refusal for \(bad)")
        }
        XCTAssertThrowsError(try AgentDeviceID.parse(nil))
        XCTAssertThrowsError(try AgentDeviceID.parse("ios-sim:not-a-uuid"))
    }

    func testPhysicalDevicesAreHiddenAndRefusedByDefault() async throws {
        let model = AppModel.testing()
        let emulator = AndroidDevice(
            serial: "emulator-5554",
            state: "device",
            model: "sdk_gphone64_arm64",
            device: "emu64a",
            transportID: "1"
        )
        let phone = AndroidDevice(
            serial: "R5CT123456A",
            state: "device",
            model: "Pixel_9",
            device: "tokay",
            transportID: "2"
        )
        model.inventory.applyWatcherSnapshot([emulator, phone], degraded: false)

        // Default: mcpAllowPhysicalDevices == false -> only emulator listed.
        let listResult = await model.dispatchAgentTool(name: "list_devices")
        XCTAssertNil(listResult.isError)
        let listText = try extractText(listResult)
        let listJSON = try decodeJSON(listText)
        let devices = listJSON.objectValue?["devices"]?.arrayValue ?? []
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices.first?.objectValue?.string("device_id"), "android:emulator-5554")

        // Addressing the physical phone directly MUST be refused.
        let blockedInfo = await model.dispatchAgentTool(
            name: "get_device_info",
            arguments: ["device_id": .string("android:R5CT123456A")]
        )
        XCTAssertEqual(blockedInfo.isError, true)
        XCTAssertTrue(try extractText(blockedInfo).contains("Physical device access is turned off"))

        // Opt-in turns physical Android phone visible.
        model.preferences.setMcpAllowPhysicalDevices(true)
        let listAllowed = await model.dispatchAgentTool(name: "list_devices")
        let allowedDevices = try decodeJSON(try extractText(listAllowed)).objectValue?["devices"]?.arrayValue ?? []
        XCTAssertEqual(allowedDevices.count, 2)
    }

    func testListDevicesDeduplicatesRunningAvdAndMarksSelectionAndMirror() async throws {
        let model = AppModel.testing()
        let emulator = AndroidDevice(
            serial: "emulator-5554",
            state: "device",
            model: "Pixel 9",
            device: "emu64a",
            transportID: "1"
        )
        model.inventory.applyWatcherSnapshot([emulator], degraded: false)
        model.inventory.avdNamesBySerial["emulator-5554"] = (transportID: "1", avd: "Pixel_9")
        model.catalog.avdCards = [
            AvdCard(name: "Pixel_9", displayName: "Pixel 9", target: "android-36", skin: nil, isRunning: true, serial: "emulator-5554"),
            AvdCard(name: "Pixel_8", displayName: "Pixel 8", target: "android-35", skin: nil, isRunning: false, serial: nil),
        ]
        model.registry.focused?.deviceSelection = .device("emulator-5554")

        let result = await model.dispatchAgentTool(name: "list_devices")
        let devices = try decodeJSON(try extractText(result)).objectValue?["devices"]?.arrayValue ?? []
        XCTAssertEqual(devices.count, 2, "Running AVD must not be duplicated")

        let running = devices.first { $0.objectValue?.string("device_id") == "android:emulator-5554" }?.objectValue
        XCTAssertEqual(running?.string("avd_name"), "Pixel_9")
        XCTAssertEqual(running?.bool("is_selected"), true)

        let stopped = devices.first { $0.objectValue?.string("device_id") == "android-avd:Pixel_8" }?.objectValue
        XCTAssertEqual(stopped?.string("state"), "stopped")
        XCTAssertEqual(stopped?.bool("is_selected"), false)
    }

    func testScreenshotUsesLiveFrameWhenUnpausedAndFallsBackToAdbWhenPaused() async throws {
        // Prepare a tiny valid 4x4 PNG for stub adb screencap fallback.
        let fallbackFrame = Frame(data: Data(repeating: 0x33, count: 4 * 4 * 4), width: 4, height: 4, seq: 0)
        let fallbackPNG = try XCTUnwrap(FrameImage.pngData(from: fallbackFrame))
        let pngFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-stub-shot-\(UUID().uuidString).png")
        try fallbackPNG.write(to: pngFile)
        addTeardownBlock { try? FileManager.default.removeItem(at: pngFile) }

        let stub = try makeStubAdb(arms: """
        *"screencap"*)
            cat "\(pngFile.path)"
            exit 0
            ;;
        """)
        let model = AppModel.testing(adb: stub.client)
        let emulator = AndroidDevice(
            serial: "emulator-5554",
            state: "device",
            model: "Pixel",
            device: "emu",
            transportID: "1"
        )
        model.inventory.applyWatcherSnapshot([emulator], degraded: false)

        let fakeSession = FakeMirrorSession()
        // 64x128 posed frame rotated 90° -> upright should be 128x64!
        let posedBytes = Data(repeating: 0xAA, count: 64 * 128 * 4)
        fakeSession.frames.put(Frame(data: posedBytes, width: 64, height: 128, seq: 1, rotation: 1))
        let ws = try XCTUnwrap(model.registry.focused)
        ws.beginMirrorSession(fakeSession, device: .android("emulator-5554"), port: nil, capabilities: [.mirror])

        // 1. Live unpaused stream -> fast path from FrameStore, uprighted to 128x64.
        let liveShot = await model.dispatchAgentTool(
            name: "screenshot",
            arguments: ["device_id": .string("android:emulator-5554"), "max_dimension": .int(0)]
        )
        XCTAssertNil(liveShot.isError)
        XCTAssertEqual(liveShot.content.count, 2)
        if case .image(let base64, let mime) = liveShot.content[0] {
            XCTAssertEqual(mime, "image/png")
            XCTAssertFalse(base64.isEmpty)
        } else {
            XCTFail("Expected image block first")
        }
        if case .text(let metaText) = liveShot.content[1] {
            let meta = try decodeJSON(metaText).objectValue
            XCTAssertEqual(meta?.string("source"), "live_frame")
            XCTAssertEqual(meta?.int("original_width"), 128)
            XCTAssertEqual(meta?.int("original_height"), 64)
            XCTAssertEqual(meta?.string("orientation"), "landscape")
        } else {
            XCTFail("Expected metadata text block second")
        }

        // 2. Paused stream (hidden/occluded window) -> MUST fall back to fresh adb capture (4x4).
        fakeSession.frames.isPaused = true
        let fallbackShot = await model.dispatchAgentTool(
            name: "screenshot",
            arguments: ["device_id": .string("android:emulator-5554"), "max_dimension": .int(0)]
        )
        XCTAssertNil(fallbackShot.isError)
        if case .text(let metaText) = fallbackShot.content[1] {
            let meta = try decodeJSON(metaText).objectValue
            XCTAssertEqual(meta?.string("source"), "adb")
            XCTAssertEqual(meta?.int("original_width"), 4)
            XCTAssertEqual(meta?.int("original_height"), 4)
        } else {
            XCTFail("Expected fallback metadata text")
        }
    }

    func testDoctorFiltersOutPhysicalDevicesWhenDisallowed() async throws {
        let model = AppModel.testing()
        let phone = AndroidDevice(
            serial: "R5CT999",
            state: "device",
            model: "PersonalPhone",
            device: "personal",
            transportID: "9"
        )
        model.inventory.applyWatcherSnapshot([phone], degraded: false)

        let result = await model.dispatchAgentTool(name: "doctor")
        XCTAssertNil(result.isError)
        let json = try decodeJSON(try extractText(result)).objectValue
        XCTAssertEqual(json?.bool("connected"), true)
        XCTAssertEqual(json?["mcp"]?.objectValue?.bool("allow_physical_devices"), false)
    }

    func testAgentServiceIsOffByDefaultAndStartsStopsCleanlyWhenEnabled() async throws {
        let shortDir = URL(fileURLWithPath: "/tmp/dhp-app-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: shortDir) }
        let socketURL = shortDir.appendingPathComponent("a.sock")

        var env = AppEnvironment.testing()
        env.agentSocketURL = socketURL
        let model = AppModel(environment: env)

        // Default preference is off -> applyPreferences opens nothing.
        model.agentService.applyPreferences()
        XCTAssertFalse(model.agentService.isListening)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))

        // Enabling starts listening and serves real LocalSocketClient requests.
        model.agentService.setEnabled(true)
        XCTAssertTrue(model.agentService.isListening)
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketURL.path))

        let client = LocalSocketClient(
            socketURL: socketURL,
            clientName: "EndToEndTest",
            clientVersion: "1.0",
            mode: .cli
        )
        defer { client.disconnect() }

        let result = try await client.callTool(name: "list_devices", arguments: [:])
        XCTAssertNil(result.isError)

        // Synchronous termination cleanup stops and unlinks socket.
        model.agentService.stopSynchronously()
        XCTAssertFalse(model.agentService.isListening)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
    }

    // MARK: - Helpers

    private func extractText(_ result: MCPCallToolResult) throws -> String {
        for item in result.content {
            if case .text(let value) = item { return value }
        }
        throw XCTSkip("No text content in result")
    }

    private func decodeJSON(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }
}
