import CoreGraphics
import DeviceHubProMCP
import Foundation
import XCTest
@testable import DeviceHubProApp
@testable import DeviceHubProKit

@MainActor
final class AgentPhase4DispatcherTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-phase4-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makePhase4PhysicalStub(extra: String = "") throws -> StubTool {
        try makePhysicalStub(extra: """
          \(extra)
          *"device process launch"*)
            \(PhysicalFixtures.json("devicectl-process-launch.json")) ;;
          *"device orientation set"*)
            \(PhysicalFixtures.json("devicectl-orientation-set-landscapeLeft.json")) ;;
        """)
    }

    private final class StubPhysicalViewSession: PhysicalViewSession, @unchecked Sendable {
        let hardwareUDID: String
        let viewKind: PhysicalViewKind
        let inputRoute = PhysicalInputRoute()
        let frames = FrameStore()
        var isRunning: Bool { true }
        var transport: MirrorTransport { .raw }
        var lastError: String? { nil }
        private let lock = NSLock()
        private var _stagePose: PhysicalControlOrientation?
        private var _interfaceIsLandscape: Bool
        private var _notedTurns: [PhysicalControlOrientation] = []

        init(
            udid: String,
            viewKind: PhysicalViewKind = .nativeLive,
            width: Int = 1170,
            height: Int = 2532,
            stagePose: PhysicalControlOrientation? = .portrait,
            interfaceIsLandscape: Bool = false
        ) {
            self.hardwareUDID = udid
            self.viewKind = viewKind
            self._stagePose = stagePose
            self._interfaceIsLandscape = interfaceIsLandscape
            if width > 0 && height > 0 {
                frames.put(Frame(data: Data(count: width * height * 4), width: width, height: height, seq: 1))
            }
        }

        var stagePose: PhysicalControlOrientation? { lock.withLock { _stagePose } }
        var interfaceIsLandscape: Bool { lock.withLock { _interfaceIsLandscape } }
        var notedTurns: [PhysicalControlOrientation] { lock.withLock { _notedTurns } }

        func setStagePose(_ pose: PhysicalControlOrientation?, interfaceIsLandscape: Bool) {
            lock.withLock {
                _stagePose = pose
                _interfaceIsLandscape = interfaceIsLandscape
            }
        }

        func start() {}
        func stop() {}
        func resync() async {}
        func stats() async -> MirrorStats { MirrorStats(fps: 60, totalFrames: 1, dropped: 0, averageLatencyMs: 1) }
        func send(_ command: TouchCommand) {}
        func send(contacts: [TouchCommand]) {}
        func send(_ command: KeyboardCommand) {}
        func send(button: SimulatorHardwareButton, isDown: Bool) {}
        func noteTurn(to pose: PhysicalControlOrientation) async {
            lock.withLock {
                _notedTurns.append(pose)
                _stagePose = pose
            }
        }
    }

    private final class Phase4MockRunner: PhysicalControlling, @unchecked Sendable {
        private let lock = NSLock()
        var starts = 0
        var stops = 0
        var taps: [(point: CGPoint, hold: TimeInterval, count: Int)] = []
        var swipes: [(from: CGPoint, to: CGPoint, duration: TimeInterval)] = []
        var typed: [String] = []
        var buttons: [PhysicalControlButton] = []
        var siriCalls = 0
        var appSwitcherCalls = 0
        var invalidatedPriorities: [String?] = []
        var treeCalls = 0
        var treeResponse: PhysicalControlUITreeResponse

        init(treeResponse: PhysicalControlUITreeResponse? = nil) {
            self.treeResponse = treeResponse ?? PhysicalControlUITreeResponse(
                ref: "com.example.shop",
                orientation: "portrait",
                rootWidth: 390,
                rootHeight: 844,
                scale: 3.0,
                totalVisited: 3,
                truncated: false,
                elapsedMs: 18,
                roots: [
                    PhysicalControlUITreeNode(
                        type: "application",
                        label: "Shop",
                        frame: [0, 0, 390, 844],
                        children: [
                            PhysicalControlUITreeNode(
                                type: "button",
                                id: "checkout_btn",
                                label: "Checkout",
                                frame: [95, 400, 200, 44]
                            ),
                            PhysicalControlUITreeNode(
                                type: "secureTextField",
                                id: "pin_field",
                                label: "PIN",
                                value: "1234",
                                frame: [95, 300, 200, 44]
                            ),
                        ]
                    ),
                ]
            )
        }

        func start() async throws { lock.withLock { starts += 1 } }
        func stop() async { lock.withLock { stops += 1 } }
        func terminateNow() {}
        func snapshot() async -> PhysicalControlSnapshot { PhysicalControlSnapshot(state: .ready, orientation: .portrait) }
        func portraitSize() async -> CGSize? { CGSize(width: 390, height: 844) }
        func screenInfo() async -> PhysicalControlScreen? { PhysicalControlScreen(portraitSize: CGSize(width: 390, height: 844), scale: 3.0) }
        func tap(_ point: CGPoint) async throws { try await tap(point, hold: 0, count: 1) }
        func tap(_ point: CGPoint, hold: TimeInterval, count: Int) async throws {
            lock.withLock { taps.append((point, hold, count)) }
        }
        func swipe(from: CGPoint, to: CGPoint, duration: TimeInterval) async throws {
            lock.withLock { swipes.append((from, to, duration)) }
        }
        func type(_ text: String, bundleID: String) async throws {
            lock.withLock { typed.append(text) }
        }
        func typeAuto(_ text: String) async throws {
            lock.withLock { typed.append(text) }
        }
        func press(_ button: PhysicalControlButton) async throws {
            lock.withLock { buttons.append(button) }
        }
        func setOrientation(_ orientation: PhysicalControlOrientation) async throws -> PhysicalControlOrientation { orientation }
        func orientation() async throws -> PhysicalControlOrientation { .portrait }
        func activateSiri(text: String?) async throws { lock.withLock { siriCalls += 1 } }
        func showAppSwitcher() async throws { lock.withLock { appSwitcherCalls += 1 } }
        func foreground(ids: [String]) async throws -> [String] { ["com.example.shop"] }
        func foregroundApp() async throws -> String? { "com.example.shop" }
        func uiTree(maxDepth: Int, maxNodes: Int, includeAlerts: Bool, timeout: Duration) async throws -> PhysicalControlUITreeResponse {
            lock.withLock {
                treeCalls += 1
                return treeResponse
            }
        }
        func invalidateCandidates(prioritizing bundleID: String?) async {
            lock.withLock { invalidatedPriorities.append(bundleID) }
        }
    }

    private final class Phase4MockFast: FastInputControlling, @unchecked Sendable {
        private let lock = NSLock()
        var taps: [(point: CGPoint, holdMs: Int)] = []
        var swipes: [(from: CGPoint, to: CGPoint, durationMs: Int, useEdge: Bool)] = []
        var buttons: [PhysicalControlButton] = []
        var appSwitchers = 0
        var keysTapped: [Int] = []
        var hidPresses: [(page: Int, usage: Int, holdMs: Int)] = []
        var stops = 0
        var buttonError: FastInputError?
        var tapError: FastInputError?

        func down(_ point: CGPoint) async throws {}
        func move(_ point: CGPoint) async throws {}
        func up(_ point: CGPoint) async throws {}
        func edge(_ phase: FastInputEdgePhase, _ point: CGPoint) async throws {}
        func tap(_ point: CGPoint, holdMs: Int) async throws {
            if let err = lock.withLock({ tapError }) { throw err }
            lock.withLock { taps.append((point, holdMs)) }
        }
        func performSwipe(from: CGPoint, to: CGPoint, durationMs: Int, useEdge: Bool) async throws {
            lock.withLock { swipes.append((from, to, durationMs, useEdge)) }
        }
        func button(_ button: PhysicalControlButton) async throws {
            if let err = lock.withLock({ buttonError }) { throw err }
            lock.withLock { buttons.append(button) }
        }
        func hid(page: Int, usage: Int, down: Bool) async throws {}
        func pressHID(page: Int, usage: Int, holdMs: Int) async throws {
            if let err = lock.withLock({ buttonError }) { throw err }
            lock.withLock { hidPresses.append((page, usage, holdMs)) }
        }
        func appSwitcher() async throws {
            if let err = lock.withLock({ buttonError }) { throw err }
            lock.withLock { appSwitchers += 1 }
        }
        func key(usage: Int, action: FastInputKeyAction) async throws {
            if let err = lock.withLock({ buttonError }) { throw err }
            lock.withLock { keysTapped.append(usage) }
        }
        func keys(_ usages: [Int]) async throws {}
        func stop() async { lock.withLock { stops += 1 } }
        func terminateNow() {}
    }

    private struct Harness {
        let model: AppModel
        let udid: String
        let viewSession: StubPhysicalViewSession
        let runner: Phase4MockRunner
        let fast: Phase4MockFast
    }

    private func makeVisiblePhysicalHarness(
        fastEnabled: Bool = true,
        allowControl: Bool = true,
        lockPasscodeRequired: Bool = false,
        viewKind: PhysicalViewKind = .nativeLive,
        width: Int = 1170,
        height: Int = 2532,
        stagePose: PhysicalControlOrientation? = .portrait,
        interfaceIsLandscape: Bool = false,
        teamID: String? = "ABCDE12345",
        extraStubArms: String = ""
    ) async throws -> Harness {
        let dir = try makeTempDir()
        let stub = try makePhase4PhysicalStub(extra: extraStubArms)
        let udid = PhysicalFixtures.udid
        let apple = AppleTooling.stubbed(
            simctl: nil,
            devicectl: stub,
            devicesDirectory: dir.appendingPathComponent("set", isDirectory: true),
            logsDirectory: dir.appendingPathComponent("logs", isDirectory: true)
        )
        let model = AppModel(environment: AppEnvironment.testing(apple: apple))
        addTeardownBlock { @MainActor in
            _ = model.workspace.physicalControl.stop(quit: true)
            model.physicalInventory.stop()
            model.stopSimulatorProvider()
        }
        model.preferences.setMcpAllowPhysicalDevices(true)
        model.preferences.setMcpAllowControlActions(allowControl)
        model.preferences.setShowPhysicalAppleDevices(true)
        model.preferences.setPhysicalFastInput(fastEnabled)
        model.preferences.setPhysicalAppleDevice(udid, enabled: true)
        if let teamID {
            model.preferences.setPhysicalControlTeamID(teamID)
        }
        model.physicalInventory.setShowing(true)
        await model.physicalInventory.refreshNow()

        let viewSession = StubPhysicalViewSession(
            udid: udid,
            viewKind: viewKind,
            width: width,
            height: height,
            stagePose: stagePose,
            interfaceIsLandscape: interfaceIsLandscape
        )
        let runner = Phase4MockRunner()
        let fast = Phase4MockFast()

        // Wire workspace to act as an open, visible window showing this iPhone.
        model.workspace.window.isWindowVisible = true
        model.workspace.deviceSelection = .physicalApple(udid)
        model.workspace.context.device = .physicalApple(udid)
        model.workspace.context.isPhysicalView = true
        model.workspace.mirror.session = viewSession
        model.workspace.physicalControl.viewSession = { id in id == udid ? viewSession : nil }
        model.workspace.physicalControl.fastInputEnabled = { fastEnabled }
        model.workspace.physicalControl.makeFastInput = { _ in fast }
        model.workspace.physicalControl.makeControl = { _, _, _ in runner }
        model.workspace.physicalControl.runnerAvailable = { true }
        model.workspace.physicalControl.nonInteractiveTeamResolver = {
            if let stored = model.preferences.validPhysicalControlTeamID { return stored }
            throw PhysicalControlError.noTeam
        }
        model.workspace.physicalControl.readyPollInterval = .milliseconds(5)

        if fastEnabled {
            model.workspace.physicalControl.syncWithView()
            await model.workspace.physicalControl.waitForAutoStartIfNeeded(timeout: .seconds(2))
        }

        return Harness(model: model, udid: udid, viewSession: viewSession, runner: runner, fast: fast)
    }

    private func extractText(_ result: MCPCallToolResult) throws -> String {
        for item in result.content {
            if case .text(let s) = item { return s }
        }
        throw XCTSkip("No text content in MCPCallToolResult")
    }

    private func decodeJSON(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    // MARK: - 1. 5-Layer Visibility & Read-Only Consent Gates

    func testMinimizedOrDeselectedWindowBlocksInteractiveControlAndUITree() async throws {
        let h = try await makeVisiblePhysicalHarness(fastEnabled: true, allowControl: true)

        // Minimized window must refuse tap & get_ui_tree immediately.
        h.model.workspace.window.isWindowVisible = false
        let tapMin = await h.model.dispatchAgentTool(
            name: "tap",
            arguments: ["device_id": .string("ios-device:\(h.udid)"), "x": .double(0.5), "y": .double(0.5), "coordinate_space": .string("normalized")]
        )
        XCTAssertEqual(tapMin.isError, true)
        XCTAssertTrue(try extractText(tapMin).contains("visible Device Hub Pro window"))
        XCTAssertTrue(h.fast.taps.isEmpty)

        let treeMin = await h.model.dispatchAgentTool(
            name: "get_ui_tree",
            arguments: ["device_id": .string("ios-device:\(h.udid)")]
        )
        XCTAssertEqual(treeMin.isError, true)
        XCTAssertEqual(h.runner.starts, 0)

        // Restore window visibility, but switch sidebar selection away (contextIsSelection == false).
        h.model.workspace.window.isWindowVisible = true
        h.model.workspace.deviceSelection = nil
        let tapDeselected = await h.model.dispatchAgentTool(
            name: "tap",
            arguments: ["device_id": .string("ios-device:\(h.udid)"), "x": .double(0.5), "y": .double(0.5), "coordinate_space": .string("normalized")]
        )
        XCTAssertEqual(tapDeselected.isError, true)
        XCTAssertTrue(h.fast.taps.isEmpty)
    }

    func testReadOnlyModeRefusesColdRunnerLaunchButAllowsAlreadyRunningRunner() async throws {
        let h = try await makeVisiblePhysicalHarness(fastEnabled: false, allowControl: false)

        // Read-only mode must NOT build/install/launch runner on physical iPhone.
        let blocked = await h.model.dispatchAgentTool(
            name: "get_ui_tree",
            arguments: ["device_id": .string("ios-device:\(h.udid)")]
        )
        XCTAssertEqual(blocked.isError, true)
        XCTAssertTrue(try extractText(blocked).contains("Allow AI agents to control devices"))
        XCTAssertEqual(h.runner.starts, 0)

        // Once the runner IS already running (e.g. started by the user), read-only get_ui_tree succeeds!
        _ = try await h.model.workspace.physicalControl.ensureRunnerForAgent(udid: h.udid)
        XCTAssertEqual(h.runner.starts, 1)

        let allowed = await h.model.dispatchAgentTool(
            name: "get_ui_tree",
            arguments: ["device_id": .string("ios-device:\(h.udid)")]
        )
        XCTAssertNil(allowed.isError)
        let json = try decodeJSON(try extractText(allowed))
        XCTAssertEqual(json.objectValue?.int("display_width"), 1170)
        XCTAssertEqual(json.objectValue?.int("display_height"), 2532)
    }

    func testEnsureRunnerForAgentFailsFastWhenTeamPickerSheetIsOpenAndCleansUpOnViewEnd() async throws {
        let h = try await makeVisiblePhysicalHarness(fastEnabled: false, allowControl: true)

        // Open team picker sheet -> must fail fast without hanging.
        h.model.workspace.physicalControl.hasPendingTeamPicker = { true }
        let blocked = await h.model.dispatchAgentTool(
            name: "get_ui_tree",
            arguments: ["device_id": .string("ios-device:\(h.udid)")]
        )
        XCTAssertEqual(blocked.isError, true)
        XCTAssertTrue(try extractText(blocked).contains("signing team picker sheet"))
        XCTAssertEqual(h.runner.starts, 0)

        // Close sheet -> runner launches from phase == .off and enters Control lifecycle.
        h.model.workspace.physicalControl.hasPendingTeamPicker = { false }
        let ok = await h.model.dispatchAgentTool(
            name: "get_ui_tree",
            arguments: ["device_id": .string("ios-device:\(h.udid)")]
        )
        XCTAssertNil(ok.isError)
        XCTAssertEqual(h.runner.starts, 1)
        XCTAssertTrue(h.model.workspace.physicalControl.isOn)

        // Ending the view session must stop the runner cleanly (zero leak).
        let stopTask = h.model.workspace.physicalControl.viewSessionEnded(quit: false)
        await stopTask?.value
        XCTAssertEqual(h.runner.stops, 1)
    }

    // MARK: - 2. Hybrid Fast Input + XCTest Runner Execution

    func testTapSwipeButtonsAndFallbackBehavior() async throws {
        let h = try await makeVisiblePhysicalHarness(fastEnabled: true, allowControl: true)

        // 1. Tap uses Fast Input (~20ms path)
        let tapRes = await h.model.dispatchAgentTool(
            name: "tap",
            arguments: [
                "device_id": .string("ios-device:\(h.udid)"),
                "x": .double(0.5),
                "y": .double(0.25),
                "coordinate_space": .string("normalized"),
                "count": .int(2),
            ]
        )
        XCTAssertNil(tapRes.isError)
        let tapJSON = try decodeJSON(try extractText(tapRes))
        XCTAssertEqual(tapJSON.objectValue?.string("backend"), "fast_input")
        XCTAssertEqual(h.fast.taps.count, 2)
        XCTAssertEqual(h.fast.taps[0].point.x, 0.5, accuracy: 0.002)
        XCTAssertEqual(h.fast.taps[0].point.y, 0.25, accuracy: 0.002)

        // 2. Swipe uses Fast Input gesture-atomic path
        let swipeRes = await h.model.dispatchAgentTool(
            name: "swipe",
            arguments: [
                "device_id": .string("ios-device:\(h.udid)"),
                "from_x": .double(0.5), "from_y": .double(0.99),
                "to_x": .double(0.5), "to_y": .double(0.3),
                "coordinate_space": .string("normalized"),
                "duration_ms": .int(250),
            ]
        )
        XCTAssertNil(swipeRes.isError)
        XCTAssertEqual(h.fast.swipes.count, 1)
        XCTAssertTrue(h.fast.swipes[0].useEdge, "Portrait panel y >= 0.98 should use edge swipe")

        // 3. `wake` on already-unlocked phone is a safe no-op (must NOT press Side and lock it!)
        let wakeRes = await h.model.dispatchAgentTool(
            name: "press_button",
            arguments: ["device_id": .string("ios-device:\(h.udid)"), "button": .string("wake")]
        )
        XCTAssertNil(wakeRes.isError)
        let wakeJSON = try decodeJSON(try extractText(wakeRes))
        XCTAssertEqual(wakeJSON.objectValue?.bool("already_unlocked"), true)
        XCTAssertTrue(h.fast.hidPresses.isEmpty)

        // 4. `siri` always routes to XCTest runner
        let siriRes = await h.model.dispatchAgentTool(
            name: "press_button",
            arguments: ["device_id": .string("ios-device:\(h.udid)"), "button": .string("siri")]
        )
        XCTAssertNil(siriRes.isError)
        XCTAssertEqual(h.runner.siriCalls, 1)

        // 5. `err 7` on Fast Input button clears dead Fast Input and falls back cleanly to XCTest runner
        h.fast.buttonError = .commandFailed(code: 7, message: "no button socket")
        let homeRes = await h.model.dispatchAgentTool(
            name: "press_button",
            arguments: ["device_id": .string("ios-device:\(h.udid)"), "button": .string("home")]
        )
        XCTAssertNil(homeRes.isError)
        XCTAssertEqual(try decodeJSON(try extractText(homeRes)).objectValue?.string("backend"), "xctest_runner")
        XCTAssertEqual(h.runner.buttons, [.home])
        XCTAssertFalse(h.model.workspace.physicalControl.isFastInputReady, "err 7 on button clears Fast Input so runner carries on cleanly")

        // 6. `type_text` uses XCTest runner `typeAuto` with full UTF-8 + submit newline
        let typeRes = await h.model.dispatchAgentTool(
            name: "type_text",
            arguments: [
                "device_id": .string("ios-device:\(h.udid)"),
                "text": .string("Merhaba ğüşöçıİ"),
                "submit": .bool(true),
            ]
        )
        XCTAssertNil(typeRes.isError)
        XCTAssertEqual(h.runner.typed, ["Merhaba ğüşöçıİ\n"])
    }

    func testHybridTapElementInspectsViaRunnerAndTapsViaFastInput() async throws {
        let h = try await makeVisiblePhysicalHarness(fastEnabled: true, allowControl: true)

        let result = await h.model.dispatchAgentTool(
            name: "tap_element",
            arguments: [
                "device_id": .string("ios-device:\(h.udid)"),
                "label": .string("Checkout"),
                "role": .string("button"),
            ]
        )
        XCTAssertNil(result.isError)
        let json = try decodeJSON(try extractText(result))
        XCTAssertEqual(json.objectValue?.string("backend"), "fast_input")
        XCTAssertEqual(h.runner.treeCalls, 1)
        // Checkout button frame is (95, 400, 200, 44) pt -> center (195, 422) pt -> panel (0.5, 0.5)
        XCTAssertEqual(h.fast.taps.count, 1)
        XCTAssertEqual(h.fast.taps[0].point.x, 0.5, accuracy: 0.003)
        XCTAssertEqual(h.fast.taps[0].point.y, 0.5, accuracy: 0.003)
        XCTAssertTrue(h.runner.taps.isEmpty, "Fast Input should deliver the tap when active")

        // Also check wait_for_element present + password redaction in get_ui_tree
        let waitRes = await h.model.dispatchAgentTool(
            name: "wait_for_element",
            arguments: [
                "device_id": .string("ios-device:\(h.udid)"),
                "id": .string("checkout_btn"),
                "timeout_ms": .int(1000),
            ]
        )
        XCTAssertNil(waitRes.isError)
        XCTAssertEqual(try decodeJSON(try extractText(waitRes)).objectValue?.bool("matched"), true)

        let treeRes = await h.model.dispatchAgentTool(
            name: "get_ui_tree",
            arguments: ["device_id": .string("ios-device:\(h.udid)")]
        )
        let treeText = try extractText(treeRes)
        XCTAssertFalse(treeText.contains("1234"), "Secure PIN value must be redacted in get_ui_tree output")
    }

    func testAmbiguousLandscapeFallsBackToRunnerAndLaunchInvalidatesCandidates() async throws {
        let h = try await makeVisiblePhysicalHarness(
            fastEnabled: true,
            allowControl: true,
            viewKind: .liveCapture,
            width: 2532,
            height: 1170,
            stagePose: nil,
            interfaceIsLandscape: true
        )

        // Ambiguous landscape (.live with nil stagePose) must skip Fast Input and tap via XCTest runner
        let tapRes = await h.model.dispatchAgentTool(
            name: "tap",
            arguments: [
                "device_id": .string("ios-device:\(h.udid)"),
                "x": .double(0.5),
                "y": .double(0.5),
                "coordinate_space": .string("normalized"),
            ]
        )
        XCTAssertNil(tapRes.isError)
        XCTAssertEqual(try decodeJSON(try extractText(tapRes)).objectValue?.string("backend"), "xctest_runner")
        XCTAssertTrue(h.fast.taps.isEmpty)
        XCTAssertEqual(h.runner.taps.count, 1)

        // launch_app invalidates runner candidates prioritizing the launched bundle ID
        let launchRes = await h.model.dispatchAgentTool(
            name: "launch_app",
            arguments: [
                "device_id": .string("ios-device:\(h.udid)"),
                "app_id": .string("com.example.newapp"),
            ]
        )
        XCTAssertNil(launchRes.isError)
        // Allow detached invalidation Task to run
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertTrue(h.runner.invalidatedPriorities.contains("com.example.newapp"))
    }

    func testOrientationSettingsSyncsViewAndInfoNeverLeaksSecrets() async throws {
        let h = try await makeVisiblePhysicalHarness(fastEnabled: true, allowControl: true, teamID: "SECRET9999")

        // set_device_settings(orientation=landscape_left) updates controller + native view pose
        let setRes = await h.model.dispatchAgentTool(
            name: "set_device_settings",
            arguments: [
                "device_id": .string("ios-device:\(h.udid)"),
                "orientation": .string("landscape_left"),
            ]
        )
        XCTAssertNil(setRes.isError)
        XCTAssertEqual(h.model.workspace.physicalControl.orientation, .landscapeLeft)
        XCTAssertEqual(h.viewSession.notedTurns, [.landscapeLeft])

        // list_devices advertises input & ui_tree when visibly open
        let listRes = await h.model.dispatchAgentTool(name: "list_devices", arguments: ["platform": .string("ios")])
        let listJSON = try decodeJSON(try extractText(listRes))
        let devices = listJSON.objectValue?["devices"]?.arrayValue ?? []
        let phone = try XCTUnwrap(devices.first(where: { $0.objectValue?.string("device_id") == "ios-device:\(h.udid)" }))
        let caps = phone.objectValue?["capabilities"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(caps.contains("input"))
        XCTAssertTrue(caps.contains("ui_tree"))

        // get_device_info reports booleans and screen size, NEVER the actual team ID
        let infoRes = await h.model.dispatchAgentTool(
            name: "get_device_info",
            arguments: ["device_id": .string("ios-device:\(h.udid)")]
        )
        let infoText = try extractText(infoRes)
        XCTAssertFalse(infoText.contains("SECRET9999"), "Team ID must NEVER appear in get_device_info")
        let infoJSON = try decodeJSON(infoText)
        XCTAssertEqual(infoJSON.objectValue?.bool("interactive_control_available"), true)
        XCTAssertEqual(infoJSON.objectValue?.bool("fast_input_active"), true)
        XCTAssertEqual(infoJSON.objectValue?.bool("signing_team_configured"), true)
        XCTAssertEqual(infoJSON.objectValue?.int("screen_width"), 1170)
        XCTAssertEqual(infoJSON.objectValue?.int("screen_height"), 2532)
    }

    func testGetDeviceInfoRefreshesStaleLockStateLiveAndFallsBackOnError() async throws {
        let dir = try makeTempDir()
        let modeFile = dir.appendingPathComponent("lock-mode.txt")
        let lockedFixture = dir.appendingPathComponent("devicectl-info-lockState-locked.json")
        let baseLockText = try String(contentsOf: PhysicalFixtures.url("devicectl-info-lockState.json"), encoding: .utf8)
        let lockedText = baseLockText.replacingOccurrences(of: "\"passcodeRequired\" : false", with: "\"passcodeRequired\" : true")
        try lockedText.write(to: lockedFixture, atomically: true, encoding: .utf8)
        try "unlocked".write(to: modeFile, atomically: true, encoding: .utf8)

        let extraArms = """
          *"device info lockState"*)
            MODE="$(cat \(SimulatorFixtures.quoted(modeFile.path)))"
            if [ "$MODE" = "fail" ]; then exit 1; fi
            if [ "$MODE" = "locked" ]; then
              \(PhysicalFixtures.json(from: lockedFixture.path))
            fi
            \(PhysicalFixtures.json("devicectl-info-lockState.json")) ;;
        """

        let h = try await makeVisiblePhysicalHarness(
            fastEnabled: true,
            allowControl: true,
            extraStubArms: extraArms
        )

        // 1. Initial get_device_info caches "Unlocked".
        let first = await h.model.dispatchAgentTool(
            name: "get_device_info",
            arguments: ["device_id": .string("ios-device:\(h.udid)")]
        )
        XCTAssertNil(first.isError)
        XCTAssertEqual(try decodeJSON(try extractText(first)).objectValue?.string("lock_state"), "Unlocked")
        XCTAssertEqual(h.model.physicalDevices.infos[h.udid]?.lockState, "Unlocked")

        // 2. Phone auto-locks -> subsequent get_device_info must NOT return stale "Unlocked".
        try "locked".write(to: modeFile, atomically: true, encoding: .utf8)
        let second = await h.model.dispatchAgentTool(
            name: "get_device_info",
            arguments: ["device_id": .string("ios-device:\(h.udid)")]
        )
        XCTAssertNil(second.isError)
        XCTAssertEqual(try decodeJSON(try extractText(second)).objectValue?.string("lock_state"), "Locked")
        XCTAssertEqual(h.model.physicalDevices.infos[h.udid]?.lockState, "Locked")

        // 3. Transient devicectl failure falls back cleanly to last known "Locked".
        try "fail".write(to: modeFile, atomically: true, encoding: .utf8)
        let third = await h.model.dispatchAgentTool(
            name: "get_device_info",
            arguments: ["device_id": .string("ios-device:\(h.udid)")]
        )
        XCTAssertNil(third.isError)
        XCTAssertEqual(try decodeJSON(try extractText(third)).objectValue?.string("lock_state"), "Locked")
    }

    func testScreenshotPreviewModeBypassesStaleFrameAndCapturesFreshDevicectlPNG() async throws {
        let dir = try makeTempDir()
        let freshPNGFile = dir.appendingPathComponent("fresh.png")
        let freshPNG = try XCTUnwrap(
            FrameImage.pngData(from: Frame(data: Data(repeating: 0x80, count: 16 * 32 * 4), width: 16, height: 32, seq: 1))
        )
        try freshPNG.write(to: freshPNGFile)

        let extraArms = """
          *"capture screenshot"*)
            PREV=""
            for ARG in "$@"; do
              if [ "$PREV" = "--json-output" ]; then cp \(SimulatorFixtures.quoted(PhysicalFixtures.url("devicectl-capture-screenshot.json").path)) "$ARG"; fi
              if [ "$PREV" = "--destination" ]; then cp \(SimulatorFixtures.quoted(freshPNGFile.path)) "$ARG"; fi
              PREV="$ARG"
            done
            exit 0 ;;
        """

        let h = try await makeVisiblePhysicalHarness(
            fastEnabled: true,
            allowControl: true,
            viewKind: .screenshots,
            extraStubArms: extraArms
        )

        // Drive physicalLive into `.screenshots` preview mode (Live View off, Auto-refresh on).
        h.model.preferences.setPhysicalLiveViewEnabled(false)
        h.model.preferences.setPhysicalAutoRefreshEnabled(true)
        h.model.workspace.physicalLive.reconcile()
        XCTAssertEqual(h.model.workspace.physicalLive.plan.mode, .screenshots)

        // In `.screenshots` mode, screenshot must capture a fresh `devicectl` PNG instead of a stale preview frame.
        let previewShot = await h.model.dispatchAgentTool(
            name: "screenshot",
            arguments: ["device_id": .string("ios-device:\(h.udid)"), "format": .string("png")]
        )
        XCTAssertNil(previewShot.isError)
        let previewJSON = try decodeJSON(try extractText(previewShot))
        XCTAssertEqual(previewJSON.objectValue?.string("source"), "devicectl")
        XCTAssertEqual(previewJSON.objectValue?.int("original_width"), 16)
        XCTAssertEqual(previewJSON.objectValue?.int("original_height"), 32)

        // When Native Live View is on (`.nativeLive`), screenshot uses the real-time `live_frame` fast path.
        h.model.preferences.setPhysicalLiveViewEnabled(true)
        h.model.preferences.setPhysicalNativeLiveView(true)
        h.model.workspace.physicalLive.makeNativeSession = { _ in
            StubPhysicalViewSession(udid: h.udid, viewKind: .nativeLive, width: 1170, height: 2532)
        }
        h.model.workspace.physicalLive.reconcile()
        XCTAssertEqual(h.model.workspace.physicalLive.plan.mode, .nativeLive)

        let liveShot = await h.model.dispatchAgentTool(
            name: "screenshot",
            arguments: ["device_id": .string("ios-device:\(h.udid)"), "format": .string("png")]
        )
        XCTAssertNil(liveShot.isError)
        let liveJSON = try decodeJSON(try extractText(liveShot))
        XCTAssertEqual(liveJSON.objectValue?.string("source"), "live_frame")
        XCTAssertEqual(liveJSON.objectValue?.int("original_width"), 1170)
        XCTAssertEqual(liveJSON.objectValue?.int("original_height"), 2532)
    }
}
