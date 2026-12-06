import CoreGraphics
import Foundation
import XCTest
@testable import DeviceHubProKit

final class AgentPhase4PhysicalControlTests: XCTestCase {
    // MARK: - 1. PhysicalAgentGeometry Exhaustive Coordinate & Orientation Matrix

    func testGeometryPortraitRoundTripAcrossAllViewKinds() throws {
        for viewKind: PhysicalViewKind in [.nativeLive, .liveCapture, .screenshots] {
            let geom = PhysicalAgentGeometry(
                displayWidth: 1170,
                displayHeight: 2532,
                viewKind: viewKind,
                stagePose: .portrait,
                interfaceIsLandscape: false,
                portraitPoints: CGSize(width: 390, height: 844)
            )
            // Button at (100, 200, 190, 44) pt -> center (195, 222) pt -> (585, 666) px
            let bounds = try XCTUnwrap(
                geom.runnerRectToStagePixels(CGRect(x: 100, y: 200, width: 190, height: 44), rootPointsSize: CGSize(width: 390, height: 844))
            )
            XCTAssertEqual(bounds, UIElementBounds(x: 300, y: 600, width: 570, height: 132))
            let center = CGPoint(x: bounds.center.x, y: bounds.center.y)

            let panel = try XCTUnwrap(geom.stageToFastPanel(center))
            XCTAssertEqual(panel.x, 0.5, accuracy: 0.002)
            XCTAssertEqual(panel.y, 222.0 / 844.0, accuracy: 0.002)

            let runnerPt = try XCTUnwrap(geom.stageToRunnerPoints(center, rootPointsSize: CGSize(width: 390, height: 844)))
            XCTAssertEqual(runnerPt.x, 195, accuracy: 1.0)
            XCTAssertEqual(runnerPt.y, 222, accuracy: 1.0)
        }
    }

    func testGeometryNativeLiveRotatedPortraitLockedAppRoundTripsExactly() throws {
        // Home screen / portrait-only app (390x844 pt) shown rotated on .nativeLive stage (2532x1170 px)
        for pose: PhysicalControlOrientation in [.landscapeLeft, .landscapeRight] {
            let geom = PhysicalAgentGeometry(
                displayWidth: 2532,
                displayHeight: 1170,
                viewKind: .nativeLive,
                stagePose: pose,
                interfaceIsLandscape: false,
                portraitPoints: CGSize(width: 390, height: 844)
            )
            let origRect = CGRect(x: 40, y: 120, width: 100, height: 60) // center (90, 150) pt
            let stageBounds = try XCTUnwrap(
                geom.runnerRectToStagePixels(origRect, rootPointsSize: CGSize(width: 390, height: 844))
            )
            let stageCenter = CGPoint(x: stageBounds.center.x, y: stageBounds.center.y)

            // Fast Input panel point must round-trip to normalized portrait (90/390, 150/844)!
            let panel = try XCTUnwrap(geom.stageToFastPanel(stageCenter))
            XCTAssertEqual(panel.x, 90.0 / 390.0, accuracy: 0.005, "pose \(pose)")
            XCTAssertEqual(panel.y, 150.0 / 844.0, accuracy: 0.005, "pose \(pose)")

            // XCTest runner fallback must ALSO round-trip back to portrait (90, 150) pt (not swapped 844x390)!
            let runnerPt = try XCTUnwrap(geom.stageToRunnerPoints(stageCenter, rootPointsSize: CGSize(width: 390, height: 844)))
            XCTAssertEqual(runnerPt.x, 90.0, accuracy: 2.0, "pose \(pose)")
            XCTAssertEqual(runnerPt.y, 150.0, accuracy: 2.0, "pose \(pose)")
        }
    }

    func testGeometryNativeLiveFaceIDPortraitUpsideDownRoundTrips180Degrees() throws {
        // Face ID iPhone held upside down: .nativeLive flips stage 180 deg (1170x2532 px),
        // while UIKit interface stays upright portrait (390x844 pt).
        let geom = PhysicalAgentGeometry(
            displayWidth: 1170,
            displayHeight: 2532,
            viewKind: .nativeLive,
            stagePose: .portraitUpsideDown,
            interfaceIsLandscape: false,
            portraitPoints: CGSize(width: 390, height: 844)
        )
        let origRect = CGRect(x: 50, y: 100, width: 100, height: 40) // center (100, 120) pt -> top-left quadrant
        let stageBounds = try XCTUnwrap(
            geom.runnerRectToStagePixels(origRect, rootPointsSize: CGSize(width: 390, height: 844))
        )
        // On a 180-deg flipped stage, top-left element appears in bottom-right quadrant.
        XCTAssertGreaterThan(stageBounds.center.x, 1170 / 2)
        XCTAssertGreaterThan(stageBounds.center.y, 2532 / 2)

        let stageCenter = CGPoint(x: stageBounds.center.x, y: stageBounds.center.y)
        let panel = try XCTUnwrap(geom.stageToFastPanel(stageCenter))
        XCTAssertEqual(panel.x, 100.0 / 390.0, accuracy: 0.005)
        XCTAssertEqual(panel.y, 120.0 / 844.0, accuracy: 0.005)

        let runnerPt = try XCTUnwrap(geom.stageToRunnerPoints(stageCenter, rootPointsSize: CGSize(width: 390, height: 844)))
        XCTAssertEqual(runnerPt.x, 100.0, accuracy: 2.0)
        XCTAssertEqual(runnerPt.y, 120.0, accuracy: 2.0)
    }

    func testGeometryNativeLiveRotatingLandscapeAppDirectScales() throws {
        let geom = PhysicalAgentGeometry(
            displayWidth: 2532,
            displayHeight: 1170,
            viewKind: .nativeLive,
            stagePose: .landscapeLeft,
            interfaceIsLandscape: true,
            portraitPoints: CGSize(width: 390, height: 844)
        )
        let origRect = CGRect(x: 200, y: 100, width: 120, height: 60) // center (260, 130) pt in 844x390 landscape
        let bounds = try XCTUnwrap(
            geom.runnerRectToStagePixels(origRect, rootPointsSize: CGSize(width: 844, height: 390))
        )
        XCTAssertEqual(bounds, UIElementBounds(x: 600, y: 300, width: 360, height: 180))

        let stageCenter = CGPoint(x: bounds.center.x, y: bounds.center.y)
        let runnerPt = try XCTUnwrap(geom.stageToRunnerPoints(stageCenter, rootPointsSize: CGSize(width: 844, height: 390)))
        XCTAssertEqual(runnerPt.x, 260, accuracy: 1.0)
        XCTAssertEqual(runnerPt.y, 130, accuracy: 1.0)

        // Fast Input maps landscapeLeft via clockwise90: (u, v) -> (1 - v, u)
        let panel = try XCTUnwrap(geom.stageToFastPanel(stageCenter))
        XCTAssertEqual(panel.x, 1.0 - (130.0 / 390.0), accuracy: 0.005)
        XCTAssertEqual(panel.y, 260.0 / 844.0, accuracy: 0.005)
    }

    func testGeometryAmbiguousLandscapeWithoutPoseRefusesFastInputButAllowsRunner() throws {
        let geom = PhysicalAgentGeometry(
            displayWidth: 2532,
            displayHeight: 1170,
            viewKind: .liveCapture,
            stagePose: nil,
            interfaceIsLandscape: true,
            portraitPoints: CGSize(width: 390, height: 844)
        )
        XCTAssertNil(geom.stageToFastPanel(CGPoint(x: 500, y: 500)), "Must not guess landscapeLeft vs landscapeRight")
        let runnerPt = try XCTUnwrap(geom.stageToRunnerPoints(CGPoint(x: 1266, y: 585)))
        XCTAssertEqual(runnerPt.x, 422, accuracy: 1.0)
        XCTAssertEqual(runnerPt.y, 195, accuracy: 1.0)
    }

    // MARK: - 2. PhysicalControlUITreeParser Redaction, OTP Stripping & Matching

    func testUITreeParserRedactsSecureFieldsDescendantsAndKeyboardOTPAutoFill() throws {
        let response = PhysicalControlUITreeResponse(
            ref: "com.example.login",
            orientation: "portrait",
            rootWidth: 390,
            rootHeight: 844,
            scale: 3.0,
            totalVisited: 8,
            truncated: false,
            elapsedMs: 42,
            roots: [
                PhysicalControlUITreeNode(
                    type: "application",
                    label: "LoginApp",
                    frame: [0, 0, 390, 844],
                    children: [
                        PhysicalControlUITreeNode(
                            type: "secureTextField",
                            id: "password_input",
                            label: "Password",
                            value: "••••••",
                            placeholder: "Enter password",
                            frame: [20, 200, 350, 44],
                            focused: true,
                            children: [
                                PhysicalControlUITreeNode(
                                    type: "staticText",
                                    label: "SuperSecret123",
                                    title: "SuperSecret123",
                                    value: "SuperSecret123",
                                    frame: [20, 200, 200, 44]
                                ),
                            ]
                        ),
                        PhysicalControlUITreeNode(
                            type: "switch",
                            id: "remember_me",
                            label: "Remember Me",
                            value: "1",
                            frame: [20, 260, 51, 31]
                        ),
                        PhysicalControlUITreeNode(
                            type: "button",
                            id: "sign_in",
                            label: "Sign In",
                            frame: [20, 320, 350, 50]
                        ),
                        PhysicalControlUITreeNode(
                            type: "keyboard",
                            frame: [0, 520, 390, 324],
                            children: [
                                // QuickType / SMS 2FA OTP AutoFill suggestion bar (non-key node inside keyboard!)
                                PhysicalControlUITreeNode(
                                    type: "button",
                                    label: "From Messages: 482910",
                                    title: "482910",
                                    value: "482910",
                                    frame: [10, 520, 370, 40]
                                ),
                                // Structural Done button remains targetable
                                PhysicalControlUITreeNode(
                                    type: "button",
                                    id: "Done",
                                    label: "Done",
                                    frame: [310, 520, 70, 40]
                                ),
                                // Active keyboard key while secure field is focused suppresses value
                                PhysicalControlUITreeNode(
                                    type: "key",
                                    id: "a",
                                    label: "a",
                                    value: "pressed-a",
                                    frame: [10, 600, 35, 42]
                                ),
                            ]
                        ),
                    ]
                ),
                // Multi-root SpringBoard system alert
                PhysicalControlUITreeNode(
                    type: "alert",
                    label: "Allow Notifications",
                    frame: [60, 300, 270, 140],
                    children: [
                        PhysicalControlUITreeNode(type: "button", label: "Allow", frame: [195, 396, 135, 44]),
                    ]
                ),
            ]
        )

        let snapshot = PhysicalControlUITreeParser.toSnapshot(response, geometry: nil)
        XCTAssertEqual(snapshot.platform, "ios")
        XCTAssertEqual(snapshot.displayWidth, 1170)
        XCTAssertEqual(snapshot.displayHeight, 2532)
        XCTAssertEqual(snapshot.roots.count, 2)

        let formatted = UIElementTreeFormatter.format(
            snapshot: snapshot,
            format: .flat,
            interactiveOnly: false,
            query: nil,
            maxDepth: 25,
            maxNodes: 150,
            includeBounds: true
        )
        let encoded = String(decoding: try JSONEncoder().encode(formatted.nodes), as: UTF8.self)
        XCTAssertFalse(encoded.contains("••••••"), "Bullet count must never leak password length")
        XCTAssertFalse(encoded.contains("SuperSecret123"), "Secure descendant text must be redacted")
        XCTAssertFalse(encoded.contains("482910"), "SMS 2FA OTP AutoFill must be stripped")
        XCTAssertFalse(encoded.contains("From Messages"), "QuickType AutoFill label must be stripped")
        XCTAssertFalse(encoded.contains("pressed-a"), "Active key value must be suppressed during secure entry")

        // Non-secret metadata & controls remain fully targetable
        let passwordMatches = UIElementMatcher.findMatches(in: snapshot, selector: try UIElementSelector(id: "password_input"))
        XCTAssertEqual(passwordMatches.count, 1)
        XCTAssertEqual(passwordMatches[0].node.role, .secureTextField)
        XCTAssertEqual(passwordMatches[0].node.label, "Password")
        XCTAssertEqual(passwordMatches[0].node.placeholder, "Enter password")
        XCTAssertEqual(passwordMatches[0].node.value, UIElementTextSanitizer.redactedPlaceholder)

        let switchMatches = UIElementMatcher.findMatches(in: snapshot, selector: try UIElementSelector(id: "remember_me"))
        XCTAssertEqual(switchMatches.first?.node.checked, true)

        let allowMatches = UIElementMatcher.findMatches(in: snapshot, selector: try UIElementSelector(label: "Allow", role: "button"))
        XCTAssertEqual(allowMatches.count, 1)

        let doneMatches = UIElementMatcher.findMatches(in: snapshot, selector: try UIElementSelector(label: "Done", role: "button"))
        XCTAssertEqual(doneMatches.count, 1)
    }

    func testUITreeParserRejectsOversizedPayload() {
        let huge = Data(repeating: 0x20, count: PhysicalControlUITreeParser.maxResponseBytes + 1)
        XCTAssertThrowsError(try PhysicalControlUITreeParser.decode(data: huge)) { error in
            guard case PhysicalControlError.badResponse = error else {
                XCTFail("Expected badResponse, got \(error)")
                return
            }
        }
    }

    // MARK: - 3. PhysicalControlSession Phase 4 Hardening

    func testTreeTimeoutDoesNotKillAliveRunnerSession() async throws {
        let harness = ControlHarness.make()
        let shouldTimeout = LockedBox(true)
        harness.transport.setHandler { request in
            if request.path == "/tree" {
                if shouldTimeout.get() {
                    throw PhysicalControlError.requestTimedOut
                }
                return FakeControlTransport.json([
                    "ok": true,
                    "ref": "com.example.app",
                    "orientation": "portrait",
                    "rootWidth": 390,
                    "rootHeight": 844,
                    "scale": 3,
                    "totalVisited": 1,
                    "truncated": false,
                    "elapsedMs": 12,
                    "roots": [["type": "application", "frame": [0, 0, 390, 844]]],
                ])
            }
            return try await FakeControlTransport.defaultHandler(request)
        }
        try await harness.session.start()

        do {
            _ = try await harness.session.uiTree()
            XCTFail("Expected requestTimedOut")
        } catch let error as PhysicalControlError {
            XCTAssertEqual(error, .requestTimedOut)
            XCTAssertTrue(error.isSoft)
        }

        // Runner must STILL be ready (never aborted on a per-request timeout while alive!).
        let snap = await harness.session.snapshot()
        XCTAssertEqual(snap.state, .ready)

        shouldTimeout.set(false)
        let tree = try await harness.session.uiTree()
        XCTAssertEqual(tree.ref, "com.example.app")
        await harness.session.stop()
    }

    func testTree404MapsToSoftUnsupportedWithoutEndingSession() async throws {
        let harness = ControlHarness.make()
        harness.transport.setHandler { request in
            if request.path == "/tree" {
                return FakeControlTransport.json(["error": "not found"], status: 404)
            }
            return try await FakeControlTransport.defaultHandler(request)
        }
        try await harness.session.start()

        do {
            _ = try await harness.session.uiTree()
            XCTFail("Expected unsupported")
        } catch let error as PhysicalControlError {
            guard case .unsupported = error else {
                XCTFail("Expected unsupported, got \(error)")
                return
            }
        }
        let snap = await harness.session.snapshot()
        XCTAssertEqual(snap.state, .ready)
        await harness.session.stop()
    }

    func testInvalidateCandidatesPrioritizesNewlyLaunchedAppAndTypeAutoUsesSingleRTT() async throws {
        let harness = ControlHarness.make(candidates: ["com.apple.Preferences", "com.example.old"])
        harness.transport.setHandler { request in
            if request.path == "/type" {
                return FakeControlTransport.json(["ok": true, "chars": 5, "ref": "com.example.fresh"])
            }
            if request.path == "/tree" {
                return FakeControlTransport.json([
                    "ok": true, "ref": "com.example.fresh", "orientation": "portrait",
                    "rootWidth": 390, "rootHeight": 844, "scale": 3, "totalVisited": 1,
                    "truncated": false, "elapsedMs": 5, "roots": [],
                ])
            }
            return try await FakeControlTransport.defaultHandler(request)
        }
        try await harness.session.start()

        await harness.session.invalidateCandidates(prioritizing: "com.example.fresh")
        try await harness.session.typeAuto("hello")

        // Zero separate GET /foreground calls; POST /type received refs with prioritized app first.
        XCTAssertTrue(harness.transport.requests(path: "/foreground").isEmpty)
        let typeReq = try XCTUnwrap(harness.transport.requests(path: "/type").last)
        let typeBody = try XCTUnwrap(
            typeReq.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        let sentRefs = typeBody["refs"] as? [String] ?? []
        XCTAssertEqual(sentRefs.first, "com.example.fresh")

        _ = try await harness.session.uiTree()
        let treeReq = try XCTUnwrap(harness.transport.requests(path: "/tree").last)
        let treeBody = try XCTUnwrap(
            treeReq.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        XCTAssertEqual((treeBody["refs"] as? [String])?.first, "com.example.fresh")
        await harness.session.stop()
    }

    func testCheckHealthSendsKeepAliveStatusWhenIdlePastInterval() async throws {
        var timing = ControlHarness.fastTiming
        timing.keepAliveInterval = .milliseconds(15)
        let harness = ControlHarness.make(timing: timing)
        try await harness.session.start()

        let before = harness.transport.requests(path: "/status").count
        try await Task.sleep(for: .milliseconds(30))
        await harness.session.checkHealth()
        let after = harness.transport.requests(path: "/status").count
        XCTAssertEqual(after, before + 1, "checkHealth should send GET /status keep-alive after keepAliveInterval")
        await harness.session.stop()
    }

    // MARK: - 4. FastInputSession Phase 4 Hardening

    func testFastInputEdgeErr7FallsBackToTouchWithoutKillingSession() async throws {
        let child = FakeFastChild(startup: ["ready 0x101"]) { line in
            if line.hasPrefix("edge ") {
                return ["err 7 no digitizer socket"]
            }
            return ["ok"]
        }
        let launcher = FakeFastLauncher(children: [child])
        let session = FastInputSession(
            coreDeviceIdentifier: "00000000-1111-2222-3333-444444444444",
            helperURL: URL(fileURLWithPath: "/tmp/fake-helper"),
            launcher: launcher,
            lease: FakeLease()
        )
        try await session.start()

        // Edge swipe hitting err 7 automatically falls back to normal down/move/up without killing session.
        try await session.performSwipe(
            from: CGPoint(x: 0.5, y: 0.99),
            to: CGPoint(x: 0.5, y: 0.4),
            durationMs: 120,
            useEdge: true
        )
        XCTAssertTrue(child.written.contains(where: { $0.hasPrefix("edge down") }))
        XCTAssertTrue(child.written.contains(where: { $0.hasPrefix("down ") }))
        XCTAssertTrue(child.written.contains(where: { $0.hasPrefix("up ") }))

        // Touchscreen tap still works cleanly afterwards!
        try await session.tap(CGPoint(x: 0.5, y: 0.5), holdMs: 10)
        XCTAssertTrue(child.written.contains("tap 0.50000 0.50000 10"))
        await session.stop()
    }

    func testFastInputCancelledSwipeAndPressHIDGuaranteeRelease() async throws {
        let child = FakeFastChild(startup: ["ready 0x101"])
        let launcher = FakeFastLauncher(children: [child])
        let sleeper = ManualSleeper()
        let session = FastInputSession(
            coreDeviceIdentifier: "00000000-1111-2222-3333-444444444444",
            helperURL: URL(fileURLWithPath: "/tmp/fake-helper"),
            launcher: launcher,
            lease: FakeLease(),
            sleep: { try await sleeper.sleep($0) }
        )
        try await session.start()

        // 1. Cancel mid-swipe -> MUST still write `up`!
        let swipeTask = Task {
            try await session.performSwipe(
                from: CGPoint(x: 0.5, y: 0.8),
                to: CGPoint(x: 0.5, y: 0.2),
                durationMs: 200,
                useEdge: false
            )
        }
        while sleeper.durations.isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
        swipeTask.cancel()
        _ = await swipeTask.result
        XCTAssertTrue(child.written.contains(where: { $0.hasPrefix("down ") }))
        XCTAssertTrue(child.written.contains(where: { $0.hasPrefix("up ") }), "Cancelled swipe must always release finger")

        // 2. Cancel mid-HID hold -> MUST still write `hid ... up`!
        let sleepCountBeforeHID = sleeper.durations.count
        let hidTask = Task {
            try await session.pressHID(page: 0x0C, usage: 0x30, holdMs: 500)
        }
        while sleeper.durations.count <= sleepCountBeforeHID {
            try await Task.sleep(for: .milliseconds(2))
        }
        hidTask.cancel()
        _ = await hidTask.result
        XCTAssertTrue(child.written.contains("hid c 30 down"))
        XCTAssertTrue(child.written.contains("hid c 30 up"), "Cancelled pressHID must always release Side button")

        await session.stop()
    }

    func testPhysicalTreeTextFieldValueMatchingSpringBoardIconsAndFilteredTruncation() throws {
        let response = PhysicalControlUITreeResponse(
            ref: "com.apple.springboard",
            orientation: "portrait",
            rootWidth: 390,
            rootHeight: 844,
            scale: 3.0,
            totalVisited: 8,
            truncated: false,
            elapsedMs: 25,
            roots: [
                PhysicalControlUITreeNode(
                    type: "application",
                    frame: [0, 0, 390, 844],
                    children: [
                        PhysicalControlUITreeNode(
                            type: "textField",
                            id: "field",
                            value: "recovered-ok",
                            placeholder: "type here",
                            frame: [16, 400, 358, 34],
                            enabled: true
                        ),
                        PhysicalControlUITreeNode(
                            type: "secureTextField",
                            id: "pin",
                            value: "top-secret-pin",
                            frame: [16, 450, 358, 34],
                            enabled: true,
                            secure: true
                        ),
                        PhysicalControlUITreeNode(
                            type: "icon",
                            id: "Safari",
                            label: "Safari",
                            frame: [116, 750, 68, 68],
                            enabled: true
                        ),
                        // Deep non-interactive wrapper subtree below maxDepth=2
                        PhysicalControlUITreeNode(
                            type: "group",
                            frame: [0, 0, 390, 844],
                            children: [
                                PhysicalControlUITreeNode(
                                    type: "other",
                                    frame: [0, 0, 390, 844],
                                    children: [
                                        PhysicalControlUITreeNode(
                                            type: "staticText",
                                            label: "deep non-interactive label",
                                            frame: [0, 0, 100, 20]
                                        ),
                                    ]
                                ),
                            ]
                        ),
                    ]
                ),
            ]
        )

        let snapshot = PhysicalControlUITreeParser.toSnapshot(response, geometry: nil)

        // 1. wait_for_element(text:) / tap_element(text:) matches non-secure textField value on iOS
        let fieldMatches = UIElementMatcher.findMatches(
            in: snapshot,
            selector: try UIElementSelector(text: "recovered-ok", exact: true)
        )
        XCTAssertEqual(fieldMatches.count, 1)
        XCTAssertEqual(fieldMatches.first?.node.identifier, "field")
        XCTAssertEqual(fieldMatches.first?.node.text, "recovered-ok")

        // Secure field must NEVER match its secret value!
        let secretMatches = UIElementMatcher.findMatches(
            in: snapshot,
            selector: try UIElementSelector(text: "top-secret-pin")
        )
        XCTAssertTrue(secretMatches.isEmpty)

        // 2. SpringBoard app icons (`XCUIElementTypeIcon`) are interactive buttons
        let safariMatches = UIElementMatcher.findMatches(
            in: snapshot,
            selector: try UIElementSelector(text: "Safari", role: "button", exact: true)
        )
        XCTAssertEqual(safariMatches.count, 1)
        XCTAssertEqual(safariMatches.first?.node.rawRole, "XCUIElementTypeIcon")
        XCTAssertEqual(safariMatches.first?.node.interactive, true)
        XCTAssertEqual(safariMatches.first?.node.clickable, true)

        // 3. Filtered format does NOT falsely set truncated=true for deep non-matching subtrees
        let formatted = UIElementTreeFormatter.format(
            snapshot: snapshot,
            format: .flat,
            interactiveOnly: true,
            query: nil,
            maxDepth: 2,
            maxNodes: 25,
            includeBounds: true
        )
        XCTAssertEqual(formatted.returnedCount, 3) // field, pin, Safari icon
        XCTAssertFalse(formatted.truncated, "Deep non-interactive nodes must not trigger truncated=true under interactive_only")
        XCTAssertTrue(formatted.nodes.contains(where: { $0.identifier == "Safari" && $0.role == "button" }))

        // And unfiltered flat format with maxDepth=2 DOES report truncated=true because staticText at depth 3 was omitted
        let unfiltered = UIElementTreeFormatter.format(
            snapshot: snapshot,
            format: .flat,
            interactiveOnly: false,
            query: nil,
            maxDepth: 2,
            maxNodes: 25,
            includeBounds: true
        )
        XCTAssertTrue(unfiltered.truncated)
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
}
