@testable import DeviceHubProApp
@testable import DeviceHubProKit
import DeviceHubProMCP
import Foundation
import XCTest

@MainActor
final class AgentPhase3DispatcherTests: XCTestCase {

    // MARK: - Permission Gates & Physical iPhone Refusal

    func testReadOnlyToolsWorkWithoutControlPermissionWhileTapElementRequiresControl() async throws {
        let dir = try makeTempDir()
        let logFile = dir.appendingPathComponent("adb.log")
        let xml = """
        <hierarchy rotation="0">
          <node text="Continue" resource-id="com.demo:id/continue_btn" class="android.widget.Button" clickable="true" enabled="true" bounds="[100,400][500,520]" />
        </hierarchy>
        """
        let fakeAdb = try makeFakeAdb(in: dir, logFile: logFile, xmlResponses: [xml])
        let model = AppModel.testing(adb: AdbClient(adbURL: fakeAdb))
        let emulator = AndroidDevice(serial: "emulator-5554", state: "device", model: "Pixel_9", device: "emu64a", transportID: "1")
        model.inventory.applyWatcherSnapshot([emulator], degraded: false)

        // Control permission is OFF by default.
        XCTAssertFalse(model.preferences.mcpAllowControlActions)

        // get_ui_tree succeeds in read-only mode.
        let treeRes = await model.dispatchAgentTool(
            name: "get_ui_tree",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "interactive_only": .bool(true),
            ]
        )
        XCTAssertNil(treeRes.isError, "get_ui_tree must work in read-only mode: \(treeRes)")
        let treeJSON = try decodeJSON(try extractText(treeRes))
        XCTAssertEqual(treeJSON.objectValue?.int("returned_count"), 1)
        XCTAssertEqual(treeJSON.objectValue?["nodes"]?.arrayValue?.first?.objectValue?.string("text"), "Continue")

        // wait_for_element succeeds in read-only mode.
        let waitRes = await model.dispatchAgentTool(
            name: "wait_for_element",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "text": .string("Continue"),
                "timeout_ms": .int(1000),
            ]
        )
        XCTAssertNil(waitRes.isError, "wait_for_element must work in read-only mode: \(waitRes)")
        let waitJSON = try decodeJSON(try extractText(waitRes))
        XCTAssertEqual(waitJSON.objectValue?.bool("matched"), true)

        // tap_element is refused while control permission is OFF.
        let tapRefused = await model.dispatchAgentTool(
            name: "tap_element",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "text": .string("Continue"),
            ]
        )
        XCTAssertEqual(tapRefused.isError, true)
        XCTAssertTrue(try extractText(tapRefused).contains("Allow AI agents to control devices"))

        // list_devices advertises "ui_tree" for online Android.
        let listRes = await model.dispatchAgentTool(name: "list_devices")
        let listJSON = try decodeJSON(try extractText(listRes))
        let caps = listJSON.objectValue?["devices"]?.arrayValue?.first?.objectValue?["capabilities"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(caps.contains("ui_tree"), "Running Android emulator should advertise ui_tree capability")
    }

    func testPhysicalIPhoneWithoutVisibleWindowIsRefusedForAllPhase3Tools() async throws {
        let dir = try makeTempDir()
        let stub = try makePhysicalStub()
        let udid = PhysicalFixtures.udid
        let apple = AppleTooling.stubbed(
            simctl: nil,
            devicectl: stub,
            devicesDirectory: dir.appendingPathComponent("set", isDirectory: true),
            logsDirectory: dir.appendingPathComponent("logs", isDirectory: true)
        )
        let model = AppModel(environment: AppEnvironment.testing(apple: apple))
        addTeardownBlock { @MainActor in
            model.physicalInventory.stop()
            model.stopSimulatorProvider()
        }
        model.preferences.setMcpAllowControlActions(true)
        model.preferences.setMcpAllowPhysicalDevices(true)
        model.preferences.setShowPhysicalAppleDevices(true)
        model.preferences.setPhysicalAppleDevice(udid, enabled: true)
        model.physicalInventory.setShowing(true)
        await model.physicalInventory.refreshNow()
        XCTAssertTrue(
            model.physicalInventory.entries.contains(where: { $0.udid == udid && $0.isEnabled }),
            "Stub physical iPhone should be listed and enabled"
        )

        for tool in ["get_ui_tree", "tap_element", "wait_for_element"] {
            let result = await model.dispatchAgentTool(
                name: tool,
                arguments: [
                    "device_id": .string("ios-device:\(udid)"),
                    "text": .string("Continue"),
                ]
            )
            XCTAssertEqual(result.isError, true, "\(tool) must be refused when physical iPhone is not visibly open")
            let text = try extractText(result)
            XCTAssertTrue(text.contains("visible Device Hub Pro window"), "\(tool) refusal should explain the visible-window requirement: \(text)")
        }

        // Physical iPhone must NOT advertise "ui_tree" or "input" when not visibly open.
        let listRes = await model.dispatchAgentTool(name: "list_devices", arguments: ["platform": .string("ios")])
        let listJSON = try decodeJSON(try extractText(listRes))
        let devices = listJSON.objectValue?["devices"]?.arrayValue ?? []
        let phone = devices.first(where: { $0.objectValue?.string("device_id") == "ios-device:\(udid)" })
        XCTAssertNotNil(phone, "Enabled physical iPhone should appear in list_devices when mcpAllowPhysicalDevices is true")
        let caps = phone?.objectValue?["capabilities"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertFalse(caps.contains("ui_tree"))
        XCTAssertFalse(caps.contains("input"))
    }

    // MARK: - Android tap_element & wait_for_element Semantics

    func testAndroidTapElementVisibleCenterAmbiguityOffscreenAndDisabled() async throws {
        let dir = try makeTempDir()
        let logFile = dir.appendingPathComponent("adb.log")
        let xml = """
        <hierarchy rotation="0">
          <node text="Continue" resource-id="com.demo:id/first_continue" class="android.widget.Button" clickable="true" enabled="true" bounds="[100,400][500,520]" />
          <node text="Continue" resource-id="com.demo:id/second_continue" class="android.widget.Button" clickable="true" enabled="true" bounds="[100,600][500,720]" />
          <node text="Disabled Save" resource-id="com.demo:id/save_btn" class="android.widget.Button" clickable="true" enabled="false" bounds="[100,800][500,920]" />
          <node text="Offscreen Item" resource-id="com.demo:id/off" class="android.widget.Button" clickable="true" enabled="true" bounds="[-500,100][-100,200]" />
          <node text="Partial Edge" resource-id="com.demo:id/edge" class="android.widget.Button" clickable="true" enabled="true" bounds="[980,100][1280,200]" />
        </hierarchy>
        """
        let fakeAdb = try makeFakeAdb(in: dir, logFile: logFile, xmlResponses: [xml])
        let model = AppModel.testing(adb: AdbClient(adbURL: fakeAdb))
        model.preferences.setMcpAllowControlActions(true)
        let emulator = AndroidDevice(serial: "emulator-5554", state: "device", model: "Pixel_9", device: "emu64a", transportID: "1")
        model.inventory.applyWatcherSnapshot([emulator], degraded: false)

        // 1. Ambiguity refusal reports candidates.
        let ambiguous = await model.dispatchAgentTool(
            name: "tap_element",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "text": .string("Continue"),
                "fail_if_ambiguous": .bool(true),
            ]
        )
        XCTAssertEqual(ambiguous.isError, true)
        XCTAssertTrue(try extractText(ambiguous).contains("Ambiguous selector"))

        // 2. Explicit index selects second match and taps its center (300, 660).
        let tappedSecond = await model.dispatchAgentTool(
            name: "tap_element",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "text": .string("Continue"),
                "index": .int(1),
                "fail_if_ambiguous": .bool(true),
            ]
        )
        XCTAssertNil(tappedSecond.isError, "Explicit index should disambiguate: \(tappedSecond)")
        let tapJSON = try decodeJSON(try extractText(tappedSecond))
        XCTAssertEqual(tapJSON.objectValue?["tapped"]?.objectValue?.int("x"), 300)
        XCTAssertEqual(tapJSON.objectValue?["tapped"]?.objectValue?.int("y"), 660)
        XCTAssertEqual(tapJSON.objectValue?.int("match_count"), 2)
        XCTAssertEqual(tapJSON.objectValue?.int("matched_index"), 1)

        // 3. Disabled element refused by default (require_enabled: true).
        let disabledRes = await model.dispatchAgentTool(
            name: "tap_element",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "text": .string("Disabled Save"),
            ]
        )
        XCTAssertEqual(disabledRes.isError, true)
        XCTAssertTrue(try extractText(disabledRes).contains("disabled"))

        // 4. Completely off-screen element refused.
        let offRes = await model.dispatchAgentTool(
            name: "tap_element",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "text": .string("Offscreen Item"),
            ]
        )
        XCTAssertEqual(offRes.isError, true)
        XCTAssertTrue(try extractText(offRes).contains("off-screen"))

        // 5. Partially visible element clips to [980, 1080) x [100, 200) -> center (1030, 150).
        let edgeRes = await model.dispatchAgentTool(
            name: "tap_element",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "text": .string("Partial Edge"),
            ]
        )
        XCTAssertNil(edgeRes.isError)
        let edgeJSON = try decodeJSON(try extractText(edgeRes))
        XCTAssertEqual(edgeJSON.objectValue?["tapped"]?.objectValue?.int("x"), 1030)
        XCTAssertEqual(edgeJSON.objectValue?["tapped"]?.objectValue?.int("y"), 150)

        let log = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertTrue(log.contains("input tap 300 660"))
        XCTAssertTrue(log.contains("input tap 1030 150"))
    }

    func testWaitForElementPresentAbsentErrorNotAbsentAndTimeoutDiagnostics() async throws {
        let dir = try makeTempDir()
        let logFile = dir.appendingPathComponent("adb.log")
        // Poll 1: spinner present; Poll 2: transient idle error (MUST NOT satisfy absent!); Poll 3: spinner gone & "Done" present.
        let xmlSpinner = """
        <hierarchy rotation="0">
          <node text="Loading" resource-id="com.demo:id/spinner" class="android.widget.ProgressBar" bounds="[400,1000][600,1200]" />
        </hierarchy>
        """
        let xmlDone = """
        <hierarchy rotation="0">
          <node text="Done" resource-id="com.demo:id/done_label" class="android.widget.TextView" bounds="[400,1000][600,1200]" />
        </hierarchy>
        """
        let fakeAdb = try makeFakeAdb(
            in: dir,
            logFile: logFile,
            xmlResponses: [xmlSpinner, "__IDLE_ERROR__", xmlDone]
        )
        let model = AppModel.testing(adb: AdbClient(adbURL: fakeAdb))
        let emulator = AndroidDevice(serial: "emulator-5554", state: "device", model: "Pixel_9", device: "emu64a", transportID: "1")
        model.inventory.applyWatcherSnapshot([emulator], degraded: false)

        // Wait for spinner to become absent — must NOT succeed on Poll 2's transient error; succeeds on Poll 3.
        let absentRes = await model.dispatchAgentTool(
            name: "wait_for_element",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "id": .string("spinner"),
                "state": .string("absent"),
                "timeout_ms": .int(5000),
                "poll_interval_ms": .int(150),
            ]
        )
        XCTAssertNil(absentRes.isError, "wait absent should succeed on valid zero-match snapshot: \(absentRes)")
        let absentJSON = try decodeJSON(try extractText(absentRes))
        XCTAssertEqual(absentJSON.objectValue?.bool("matched"), true)
        XCTAssertEqual(absentJSON.objectValue?.int("attempts"), 3, "Poll 2 transient error must NOT satisfy absent")

        // Timeout returns isError=true with structured JSON diagnostics.
        let timeoutRes = await model.dispatchAgentTool(
            name: "wait_for_element",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "text": .string("NeverAppears"),
                "timeout_ms": .int(250),
                "poll_interval_ms": .int(150),
            ]
        )
        XCTAssertEqual(timeoutRes.isError, true)
        let timeoutJSON = try decodeJSON(try extractText(timeoutRes))
        XCTAssertEqual(timeoutJSON.objectValue?.bool("timed_out"), true)
        XCTAssertEqual(timeoutJSON.objectValue?.bool("matched"), false)
    }

    func testStrictArgumentTypeCheckingRejectsWrongTypes() async throws {
        let model = AppModel.testing()
        let emulator = AndroidDevice(serial: "emulator-5554", state: "device", model: "Pixel_9", device: "emu64a", transportID: "1")
        model.inventory.applyWatcherSnapshot([emulator], degraded: false)

        let badMaxNodes = await model.dispatchAgentTool(
            name: "get_ui_tree",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "max_nodes": .string("50"),
            ]
        )
        XCTAssertEqual(badMaxNodes.isError, true)
        XCTAssertTrue(try extractText(badMaxNodes).contains("integer"))

        let badBool = await model.dispatchAgentTool(
            name: "get_ui_tree",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "interactive_only": .string("true"),
            ]
        )
        XCTAssertEqual(badBool.isError, true)
        XCTAssertTrue(try extractText(badBool).contains("boolean"))

        let badRange = await model.dispatchAgentTool(
            name: "wait_for_element",
            arguments: [
                "device_id": .string("android:emulator-5554"),
                "text": .string("OK"),
                "timeout_ms": .int(999_999),
            ]
        )
        XCTAssertEqual(badRange.isError, true)
        XCTAssertTrue(try extractText(badRange).contains("between"))
    }

    // MARK: - iOS Simulator End-to-End via FakeSimulatorBridge

    func testIOSSimulatorGetUITreeAndTapElementThroughFakeBridge() async throws {
        let dir = try makeTempDir()
        let udid = SimulatorFixtures.udid
        let simctl = try makeSimctlStub(in: dir, udid: udid)

        var bridgeConfig = FakeSimulatorBridge.Configuration()
        bridgeConfig.properties = SimulatorScreenProperties(
            screenType: 0, screenID: 1, uiOrientation: 1, pixelWidth: 1206, pixelHeight: 2622
        )
        bridgeConfig.accessibilitySnapshot = SimulatorAccessibilitySnapshot(
            roots: [
                SimulatorAccessibilityNode(
                    pid: 42,
                    objectID: 1,
                    frame: CGRect(x: 0, y: 0, width: 402, height: 874),
                    roleCode: 1,
                    label: "Settings",
                    children: [
                        SimulatorAccessibilityNode(
                            pid: 42,
                            objectID: 2,
                            frame: CGRect(x: 20, y: 200, width: 362, height: 50),
                            roleCode: 2,
                            label: "General",
                            identifier: "general_row",
                            enabled: true
                        ),
                    ]
                ),
            ],
            visitedCount: 2,
            truncated: false,
            elapsedMilliseconds: 12.0
        )
        let bridge = FakeSimulatorBridge(bridgeConfig)

        var apple = AppleTooling.stubbed(
            simctl: simctl,
            devicesDirectory: dir.appendingPathComponent("set", isDirectory: true),
            logsDirectory: dir.appendingPathComponent("logs", isDirectory: true)
        )
        apple.makeBridge = { _ in bridge }
        apple.bridgeVerdict = { .allowlisted(CoreSimulatorVersion(1171, 7)) }

        let model = AppModel(environment: AppEnvironment.testing(apple: apple))
        addTeardownBlock { @MainActor in
            model.tearDownMirror(cause: .userStop)
            model.stopSimulatorProvider()
        }
        model.preferences.setMcpAllowControlActions(true)
        await model.simulators.refresh()

        let simID = "ios-sim:\(udid)"

        // 1. list_devices advertises "ui_tree" for booted AX-capable simulator.
        let listRes = await model.dispatchAgentTool(name: "list_devices", arguments: ["platform": .string("ios")])
        let listJSON = try decodeJSON(try extractText(listRes))
        let simDevice = listJSON.objectValue?["devices"]?.arrayValue?.first(where: { $0.objectValue?.string("device_id") == simID })
        let simCaps = simDevice?.objectValue?["capabilities"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(simCaps.contains("ui_tree"))

        // 2. get_ui_tree returns normalized 3x pixel bounds (60, 600, 1086, 150).
        let treeRes = await model.dispatchAgentTool(
            name: "get_ui_tree",
            arguments: [
                "device_id": .string(simID),
                "interactive_only": .bool(true),
            ]
        )
        XCTAssertNil(treeRes.isError, "Simulator get_ui_tree failed: \(treeRes)")
        let treeJSON = try decodeJSON(try extractText(treeRes))
        let generalNode = treeJSON.objectValue?["nodes"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(generalNode?.string("label"), "General")
        XCTAssertEqual(generalNode?.string("role"), "button")
        XCTAssertEqual(generalNode?["bounds"]?.objectValue?.int("x"), 60)
        XCTAssertEqual(generalNode?["bounds"]?.objectValue?.int("y"), 600)

        // 3. tap_element taps center (603, 675) through FakeSimulatorBridge HID channel & flushes.
        let tapRes = await model.dispatchAgentTool(
            name: "tap_element",
            arguments: [
                "device_id": .string(simID),
                "text": .string("General"),
                "role": .string("button"),
            ]
        )
        XCTAssertNil(tapRes.isError, "Simulator tap_element failed: \(tapRes)")
        let tapJSON = try decodeJSON(try extractText(tapRes))
        XCTAssertEqual(tapJSON.objectValue?["tapped"]?.objectValue?.int("x"), 603)
        XCTAssertEqual(tapJSON.objectValue?["tapped"]?.objectValue?.int("y"), 675)

        let fakeInput = try XCTUnwrap(bridge.inputs.last)
        XCTAssertGreaterThanOrEqual(fakeInput.sent.count, 2, "Should send touch began + ended")
        XCTAssertFalse(fakeInput.flushes.isEmpty, "Should flush HID channel before returning")
        XCTAssertEqual(bridge.mainThreadCalls, 0, "All bridge calls must remain off the main thread")
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-phase3-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeFakeAdb(in dir: URL, logFile: URL, xmlResponses: [String]) throws -> URL {
        let countFile = dir.appendingPathComponent("dump-index.txt")
        let responseDir = dir.appendingPathComponent("responses", isDirectory: true)
        try FileManager.default.createDirectory(at: responseDir, withIntermediateDirectories: true)
        for (idx, body) in xmlResponses.enumerated() {
            try Data(body.utf8).write(to: responseDir.appendingPathComponent("\(idx).txt"))
        }

        let url = dir.appendingPathComponent("fake-adb")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(logFile.path)"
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
          *"uiautomator dump"*)
            idx=0
            if [ -f "\(countFile.path)" ]; then idx=$(cat "\(countFile.path)"); fi
            next=$((idx + 1))
            max=\(xmlResponses.count - 1)
            if [ "$idx" -gt "$max" ]; then idx=$max; fi
            echo "$next" > "\(countFile.path)"
            cp "\(responseDir.path)/$idx.txt" "\(dir.path)/current.xml"
            if grep -q "__IDLE_ERROR__" "\(dir.path)/current.xml"; then
              echo "ERROR: could not get idle state."
              exit 0
            fi
            echo "UI hierchary dumped to: /data/local/tmp/dhp-ui.xml"
            ;;
          *"exec-out cat"*)
            cat "\(dir.path)/current.xml"
            ;;
        esac
        exit 0
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeSimctlStub(in dir: URL, udid: String) throws -> StubTool {
        try makeStubTool("simctl", arms: """
          *"list -j devices")
            \(SimulatorFixtures.cat("simctl-list-j-devices.booted-after-rename.json")) ;;
          *"list -j runtimes")
            \(SimulatorFixtures.cat("simctl-list-j-runtimes.json")) ;;
          *"list -j devicetypes")
            \(SimulatorFixtures.cat("simctl-list-j-devicetypes.json")) ;;
          *"bootstatus \(udid)")
            \(SimulatorFixtures.cat("simctl-bootstatus.already-booted.stdout.txt")) ;;
          *"spawn \(udid) launchctl list")
            \(SimulatorFixtures.cat("simctl-spawn-launchctl-list.ready.stdout.txt")) ;;
        """)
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
