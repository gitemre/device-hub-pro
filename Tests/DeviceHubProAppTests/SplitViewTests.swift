import AppKit
import XCTest
@testable import DeviceHubProApp
@testable import DeviceHubProKit

/// The split view: one window's two workspaces, the active pane the
/// window acts on, the divider's math and persistence, and the teardown
/// paths (the toggle, the window close, quit).
@MainActor
final class SplitViewTests: XCTestCase {
    /// A model built with `DHP_MULTIWINDOW=1`, the split's gate.
    private func multiWindowModel() -> AppModel {
        AppModel.testing(launch: LaunchOptions(environment: ["DHP_MULTIWINDOW": "1"]))
    }

    private func makeSplit(_ model: AppModel) -> SplitViewModel {
        SplitViewModel(primary: model.workspace, defaults: model.services.environment.defaults)
    }

    /// Starts an emulator session with a gRPC port, so `shouldPlayInAppAudio`
    /// has something to play.
    @discardableResult
    private func beginEmulatorSession(_ workspace: DeviceWorkspace, serial: String, port: Int) -> FakeMirrorSession {
        let session = FakeMirrorSession()
        workspace.beginMirrorSession(
            session, device: .android(serial), port: port,
            capabilities: .android(emulatorGrpc: true)
        )
        return session
    }

    // MARK: - Opening and closing

    /// Open registers a second workspace beside the window's own; close
    /// tears its session down and unregisters it, releasing its claims.
    func testOpenSplitRegistersASecondWorkspaceAndCloseTearsItDown() {
        let model = multiWindowModel()
        let split = makeSplit(model)
        XCTAssertFalse(split.isSplit)
        XCTAssertTrue(split.activeWorkspace === model.workspace)

        split.openSplit(selection: nil, model: model)
        let second = try? XCTUnwrap(split.second)
        XCTAssertNotNil(second)
        XCTAssertTrue(split.isSplit)
        XCTAssertTrue(model.registry.workspaces.contains { $0 === second })
        XCTAssertTrue(second?.registry === model.registry)

        let phone = DeviceRef.android("HT4CWJT01234")
        second?.beginMirrorSession(FakeMirrorSession(), device: phone, port: nil, capabilities: .android(emulatorGrpc: false))
        XCTAssertTrue(model.registry.owner(of: phone) === second)

        split.closeSplit()
        XCTAssertNil(split.second)
        XCTAssertFalse(split.isSplit)
        XCTAssertFalse(model.registry.workspaces.contains { $0 === second })
        XCTAssertNil(model.registry.owner(of: phone), "the closed pane's claim goes with it")
        XCTAssertNil(second?.mirror.session)
        XCTAssertTrue(split.activeWorkspace === model.workspace)
        XCTAssertEqual(model.registry.focusedID, model.workspace.id)
    }

    /// Opening activates the new pane: the registry's focused workspace is
    /// the second's, the same mechanism a key window uses.
    func testOpenSplitActivatesTheSecondaryPane() {
        let model = multiWindowModel()
        let split = makeSplit(model)

        split.openSplit(selection: .avd("Pixel_9_API_35"), model: model)

        XCTAssertEqual(split.activePane, .secondary)
        XCTAssertTrue(split.activeWorkspace === split.second)
        XCTAssertEqual(model.registry.focusedID, split.second?.id)
        XCTAssertEqual(split.second?.deviceSelection, .avd("Pixel_9_API_35"))
    }

    /// The flag off: the window keeps its one workspace.
    func testFlagOffRefusesSplit() {
        let model = AppModel.testing()
        let split = makeSplit(model)

        split.openSplit(selection: nil, model: model)

        XCTAssertNil(split.second)
        XCTAssertEqual(model.registry.workspaces.map(\.id), [model.workspace.id])
    }

    /// Closing the split leaves the primary's own session running.
    func testCloseSplitKeepsThePrimarySession() {
        let model = multiWindowModel()
        let split = makeSplit(model)
        let session = beginEmulatorSession(model.workspace, serial: "emulator-5554", port: 5001)

        split.openSplit(selection: nil, model: model)
        split.closeSplit()

        XCTAssertTrue(model.workspace.mirror.session === session)
        XCTAssertTrue(session.isRunning)
    }

    /// The window close's path: no confirmation (the delegate already
    /// asked), the second pane's session ends and its claim frees.
    func testTearDownSecondForWindowCloseReleasesClaims() {
        let model = multiWindowModel()
        let split = makeSplit(model)
        split.openSplit(selection: nil, model: model)
        let second = split.second
        let phone = DeviceRef.android("HT4CWJT01234")
        second?.beginMirrorSession(FakeMirrorSession(), device: phone, port: nil, capabilities: .android(emulatorGrpc: false))

        split.tearDownSecondForWindowClose()

        XCTAssertNil(split.second)
        XCTAssertNil(second?.mirror.session)
        XCTAssertNil(model.registry.owner(of: phone))
    }

    /// A log focus on the primary ends when the split opens: it hides the
    /// sidebar window-wide and cannot be offered per pane.
    func testOpenSplitExitsLogFocus() {
        let model = multiWindowModel()
        let split = makeSplit(model)
        model.workspace.window.enterLogFocus()
        XCTAssertTrue(model.workspace.window.isLogFocus)

        split.openSplit(selection: nil, model: model)

        XCTAssertFalse(model.workspace.window.isLogFocus)
    }

    // MARK: - The active pane

    /// Activation moves the registry's focus both ways.
    func testActivateMovesTheRegistryFocus() {
        let model = multiWindowModel()
        let split = makeSplit(model)
        split.openSplit(selection: nil, model: model)
        let second = split.second

        split.activate(.primary)
        XCTAssertEqual(split.activePane, .primary)
        XCTAssertTrue(split.activeWorkspace === model.workspace)
        XCTAssertEqual(model.registry.focusedID, model.workspace.id)

        split.activate(.secondary)
        XCTAssertEqual(split.activePane, .secondary)
        XCTAssertTrue(split.activeWorkspace === second)
        XCTAssertEqual(model.registry.focusedID, second?.id)
    }

    /// "Open in Split" with the split already open puts the row in the
    /// inactive pane and activates it.
    func testOpenOrFocusPutsTheRowInTheInactivePane() {
        let model = multiWindowModel()
        let split = makeSplit(model)
        split.openSplit(selection: nil, model: model)
        XCTAssertEqual(split.activePane, .secondary)

        split.openOrFocus(selection: .avd("Pixel_9_API_35"), model: model)

        XCTAssertEqual(split.activePane, .primary)
        XCTAssertEqual(model.workspace.deviceSelection, .avd("Pixel_9_API_35"))
        XCTAssertEqual(model.registry.focusedID, model.workspace.id)
    }

    /// The pane lookup the placeholder and the click monitor read.
    func testPaneOfWorkspace() {
        let model = multiWindowModel()
        let split = makeSplit(model)
        XCTAssertEqual(split.pane(of: model.workspace), .primary)
        XCTAssertNil(split.pane(of: DeviceWorkspace(services: model.services)))

        split.openSplit(selection: nil, model: model)
        XCTAssertEqual(split.pane(of: split.second!), .secondary)
    }

    // MARK: - One session per device

    /// The claim rule holds across the panes: a device one pane's session
    /// owns is refused to the other, exactly as across windows.
    func testTheSameDeviceCannotBeClaimedByBothPanes() {
        let model = multiWindowModel()
        let split = makeSplit(model)
        split.openSplit(selection: nil, model: model)
        let second = split.second!
        let phone = DeviceRef.android("HT4CWJT01234")

        XCTAssertTrue(model.workspace.beginMirrorSession(
            FakeMirrorSession(), device: phone, port: nil, capabilities: .android(emulatorGrpc: false)
        ))
        XCTAssertFalse(second.beginMirrorSession(
            FakeMirrorSession(), device: phone, port: nil, capabilities: .android(emulatorGrpc: false)
        ))
        XCTAssertTrue(model.registry.owner(of: phone) === model.workspace)
        XCTAssertNil(second.mirror.session, "the refused pane keeps no session")
    }

    // MARK: - Audio and the soft keyboard follow the active pane

    /// Only the active pane's in-app audio plays; activating the other
    /// moves it without touching either session.
    func testOnlyTheActivePaneShouldPlayInAppAudio() {
        let model = multiWindowModel()
        model.setEmulatorAudioMode(.inApp)
        let split = makeSplit(model)
        split.openSplit(selection: nil, model: model)
        let second = split.second!
        beginEmulatorSession(model.workspace, serial: "serial-a", port: 5001)
        beginEmulatorSession(second, serial: "serial-b", port: 5002)

        split.activate(.primary)
        XCTAssertTrue(model.workspace.shouldPlayInAppAudio)
        XCTAssertFalse(second.shouldPlayInAppAudio)

        split.activate(.secondary)
        XCTAssertFalse(model.workspace.shouldPlayInAppAudio)
        XCTAssertTrue(second.shouldPlayInAppAudio)
        XCTAssertNotNil(model.workspace.mirror.session)
        XCTAssertNotNil(second.mirror.session)
    }

    /// The soft keyboard's target is the active pane's emulator.
    func testSoftKeyboardTargetFollowsTheActivePane() {
        let model = multiWindowModel()
        model.inventory.devices = [
            AndroidDevice(serial: "emulator-5554", state: "device"),
            AndroidDevice(serial: "emulator-5556", state: "device"),
        ]
        let split = makeSplit(model)
        split.openSplit(selection: nil, model: model)
        let second = split.second!
        model.workspace.deviceSelection = .device("emulator-5554")
        second.deviceSelection = .device("emulator-5556")
        beginEmulatorSession(model.workspace, serial: "emulator-5554", port: 5001)
        beginEmulatorSession(second, serial: "emulator-5556", port: 5002)

        split.activate(.primary)
        XCTAssertEqual(model.softKeyboardTarget, "emulator-5554")
        split.activate(.secondary)
        XCTAssertEqual(model.softKeyboardTarget, "emulator-5556")
    }

    // MARK: - Quit

    /// Quit's teardown covers the pane: its session ends with the rest.
    func testQuitStopsThePanesSessionToo() async {
        let model = multiWindowModel()
        let split = makeSplit(model)
        split.openSplit(selection: nil, model: model)
        let second = split.second!
        let primarySession = beginEmulatorSession(model.workspace, serial: "serial-a", port: 5001)
        let paneSession = beginEmulatorSession(second, serial: "serial-b", port: 5002)

        await model.prepareForTermination(timeout: .seconds(6))

        XCTAssertNil(model.workspace.mirror.session)
        XCTAssertNil(second.mirror.session)
        XCTAssertEqual(primarySession.stopCount, 1)
        XCTAssertEqual(paneSession.stopCount, 1)
    }

    // MARK: - The divider

    /// The stored share stays in 0.25…0.75 and survives a relaunch.
    func testDividerFractionClampsAndPersists() {
        let model = multiWindowModel()
        let defaults = model.services.environment.defaults
        let split = makeSplit(model)

        split.dividerFraction = 0.1
        XCTAssertEqual(split.dividerFraction, 0.25)
        split.dividerFraction = 0.9
        XCTAssertEqual(split.dividerFraction, 0.75)
        split.dividerFraction = 0.4
        XCTAssertEqual(defaults.double(forKey: SplitViewModel.fractionKey), 0.4)

        let relaunched = SplitViewModel(primary: model.workspace, defaults: defaults)
        XCTAssertEqual(relaunched.dividerFraction, 0.4)
    }

    /// A fresh install opens in the middle.
    func testDividerDefaultsToTheMiddle() {
        let model = multiWindowModel()
        XCTAssertEqual(makeSplit(model).dividerFraction, 0.5)
    }

    /// The layout's clamp keeps both panes at least the minimum wide while
    /// the area allows it; an area too narrow for two minimums keeps the
    /// middle.
    func testClampedFractionKeepsBothPanesAtLeastTheMinimum() {
        let minPane = SplitViewModel.minPaneWidth
        // 1000 pt: the minimums (280/1000 = 0.28) bind tighter than 0.25/0.75.
        XCTAssertEqual(SplitViewModel.clampedFraction(0.1, total: 1000), minPane / 1000, accuracy: 0.0001)
        XCTAssertEqual(SplitViewModel.clampedFraction(0.9, total: 1000), 1 - minPane / 1000, accuracy: 0.0001)
        XCTAssertEqual(SplitViewModel.clampedFraction(0.5, total: 1000), 0.5)
        // 2000 pt: the stored clamp binds first.
        XCTAssertEqual(SplitViewModel.clampedFraction(0.1, total: 2000), 0.25)
        XCTAssertEqual(SplitViewModel.clampedFraction(0.9, total: 2000), 0.75)
        // Too narrow for two minimum panes: the middle.
        XCTAssertEqual(SplitViewModel.clampedFraction(0.3, total: 2 * minPane), 0.5)
    }

    // MARK: - The click monitor's hit test

    /// The monitor's decision is pure over the recorded frames: a point in
    /// a pane names it, a point outside both (sidebar, toolbar, inspector)
    /// names none.
    func testPaneAtWindowPointHitTestsTheRecordedFrames() {
        let model = multiWindowModel()
        let split = makeSplit(model)
        split.openSplit(selection: nil, model: model)
        split.setFrame(CGRect(x: 0, y: 0, width: 500, height: 800), for: .primary)
        split.setFrame(CGRect(x: 509, y: 0, width: 491, height: 800), for: .secondary)

        XCTAssertEqual(split.pane(atWindowPoint: CGPoint(x: 250, y: 400)), .primary)
        XCTAssertEqual(split.pane(atWindowPoint: CGPoint(x: 750, y: 400)), .secondary)
        XCTAssertNil(split.pane(atWindowPoint: CGPoint(x: 505, y: 400)), "the divider")
        XCTAssertNil(split.pane(atWindowPoint: CGPoint(x: 250, y: 900)), "above the panes")
    }
}