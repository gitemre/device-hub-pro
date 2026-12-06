import CoreGraphics
import Foundation
import XCTest
@testable import DeviceHubProKit

final class AgentPhase3UITreeTests: XCTestCase {

    // MARK: - Android XML Parser, Redaction, Control Bytes, XXE, & Bounds

    func testAndroidParserHandlesMultiRootSignedBoundsControlBytesAndPasswordRedaction() throws {
        // Includes illegal XML 1.0 control bytes (0x07, 0x0B), multi-root API 30+ nodes,
        // signed negative off-screen RecyclerView bounds, ancestor disabled propagation,
        // and password="true" with a nested child node.
        let xmlString = """
        <?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
        <hierarchy rotation="0">
          <node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.example.app" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[0,0][1080,2400]">
            <node index="0" text="Welcome\u{0007} Home" resource-id="com.example.app:id/title" class="android.widget.TextView" package="com.example.app" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[40,120][600,200]" />
            <node index="1" text="SuperSecret123!" hint="Password" resource-id="com.example.app:id/password_input" class="android.widget.EditText" package="com.example.app" content-desc="Password field" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="true" scrollable="false" long-clickable="true" password="true" selected="false" bounds="[40,300][1040,420]">
              <node index="0" text="SuperSecret123!" resource-id="" class="android.widget.TextView" package="com.example.app" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[40,300][1040,420]" />
            </node>
            <node index="2" text="" resource-id="com.example.app:id/disabled_btn_group" class="android.widget.LinearLayout" package="com.example.app" content-desc="" checkable="false" checked="false" clickable="true" enabled="false" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[40,500][1040,620]">
              <node index="0" text="Submit" resource-id="" class="android.widget.TextView" package="com.example.app" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[400,520][680,600]" />
            </node>
            <node index="3" text="Offscreen Card" resource-id="com.example.app:id/offscreen" class="android.widget.Button" package="com.example.app" content-desc="" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[-1080,800][-100,950]" />
          </node>
          <node index="1" text="Allow" resource-id="com.android.permissioncontroller:id/permission_allow_button" class="android.widget.Button" package="com.android.permissioncontroller" content-desc="" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[100,1800][980,1920]" />
        </hierarchy>
        """

        let snapshot = try AndroidUITreeParser.parse(
            xmlData: Data(xmlString.utf8),
            displayWidth: 1080,
            displayHeight: 2400
        )

        XCTAssertEqual(snapshot.platform, "android")
        XCTAssertEqual(snapshot.roots.count, 2, "Should preserve multiple top-level API 30+ <node> roots")
        XCTAssertEqual(snapshot.totalVisited, 8)

        // Control byte stripped cleanly.
        let title = snapshot.roots[0].children[0]
        XCTAssertEqual(title.text, "Welcome Home")
        XCTAssertEqual(title.role, .staticText)

        // Password redacted at parse time (including inherited child node) — oracle impossible!
        let pwd = snapshot.roots[0].children[1]
        XCTAssertEqual(pwd.role, .secureTextField)
        XCTAssertTrue(pwd.secure)
        XCTAssertEqual(pwd.text, UIElementTextSanitizer.redactedPlaceholder)
        XCTAssertEqual(pwd.label, "Password field", "Label stays intact so tap_element(label:) works")
        XCTAssertEqual(pwd.placeholder, "Password")
        XCTAssertEqual(pwd.children[0].text, UIElementTextSanitizer.redactedPlaceholder)
        XCTAssertTrue(pwd.children[0].secure)

        let secretSelector = try UIElementSelector(text: "SuperSecret123")
        XCTAssertTrue(
            UIElementMatcher.findMatches(in: snapshot, selector: secretSelector).isEmpty,
            "Redacted passwords must never be matchable via selector oracle"
        )
        XCTAssertFalse(UIElementMatcher.matchesQuery(pwd, query: "SuperSecret"))

        // Ancestor disabled state propagates top-down to child TextView.
        let disabledGroup = snapshot.roots[0].children[2]
        XCTAssertFalse(disabledGroup.effectiveEnabled)
        XCTAssertFalse(disabledGroup.children[0].effectiveEnabled)

        // Signed negative bounds parsed cleanly and clipped to nil (off-screen).
        let offscreen = snapshot.roots[0].children[3]
        XCTAssertEqual(offscreen.bounds, UIElementBounds(x: -1080, y: 800, width: 980, height: 150))
        XCTAssertNil(offscreen.bounds?.clipped(displayWidth: 1080, displayHeight: 2400))

        // Second top-level root (system permission dialog).
        XCTAssertEqual(snapshot.roots[1].text, "Allow")
        XCTAssertEqual(snapshot.roots[1].role, .button)
    }

    func testAndroidParserRejectsExternalEntitiesAndOversizedPayload() throws {
        // Oversized XML rejected before XMLParser runs.
        let oversized = Data(repeating: 0x20, count: AndroidUITreeParser.maxRawXMLBytes + 1)
        XCTAssertThrowsError(try AndroidUITreeParser.parse(xmlData: oversized, displayWidth: 1080, displayHeight: 2400)) { error in
            XCTAssertEqual(error as? AdbUITreeError, .payloadTooLarge(oversized.count))
        }

        // XXE attempt must NOT resolve external file.
        let xxeXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE hierarchy [ <!ENTITY secret SYSTEM "file:///etc/hosts"> ]>
        <hierarchy rotation="0">
          <node text="&secret;" class="android.widget.TextView" bounds="[0,0][100,100]" />
        </hierarchy>
        """
        if let parsed = try? AndroidUITreeParser.parse(xmlData: Data(xxeXML.utf8), displayWidth: 1080, displayHeight: 2400) {
            let text = parsed.roots.first?.text ?? ""
            XCTAssertFalse(text.contains("localhost"), "External entities must never be resolved")
        }
    }

    func testAdbDumpUITreeRetriesOnIdleErrorAndAlwaysDeletesTempFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-phase3-kit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logFile = tempDir.appendingPathComponent("adb.log")
        let countFile = tempDir.appendingPathComponent("count.txt")
        let fakeAdb = tempDir.appendingPathComponent("fake-adb")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(logFile.path)"
        case "$*" in
          *"uiautomator dump"*)
            n=0
            if [ -f "\(countFile.path)" ]; then n=$(cat "\(countFile.path)"); fi
            n=$((n + 1))
            echo "$n" > "\(countFile.path)"
            if [ "$n" -eq 1 ]; then
              echo "ERROR: could not get idle state."
              exit 0
            fi
            echo "UI hierchary dumped to: /data/local/tmp/dhp-ui.xml"
            exit 0
            ;;
          *"exec-out cat"*)
            printf '<hierarchy rotation="0"><node text="Continue" class="android.widget.Button" clickable="true" enabled="true" bounds="[100,200][500,300]" /></hierarchy>'
            exit 0
            ;;
          *"rm -f"*)
            exit 0
            ;;
        esac
        exit 0
        """
        try Data(script.utf8).write(to: fakeAdb)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAdb.path)

        let adb = AdbClient(adbURL: fakeAdb)
        let snapshot = try await adb.dumpUITree(
            serial: "emulator-5554",
            displayWidth: 1080,
            displayHeight: 2400,
            retryOnIdleError: true
        )
        XCTAssertEqual(snapshot.roots.count, 1)
        XCTAssertEqual(snapshot.roots[0].text, "Continue")

        let log = try String(contentsOf: logFile, encoding: .utf8)
        let rmCalls = log.split(separator: "\n").filter { $0.contains("rm -f /data/local/tmp/dhp-ui-") }
        XCTAssertEqual(rmCalls.count, 2, "Every dump attempt (failed idle attempt + successful attempt) must clean up its remote XML file")
    }

    func testAdbDumpUITreeDetectsNullRootNode() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-phase3-null-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeAdb = tempDir.appendingPathComponent("fake-adb")
        let script = """
        #!/bin/sh
        case "$*" in
          *"uiautomator dump"*)
            echo "ERROR: null root node returned by UiTestAutomationBridge." >&2
            exit 0
            ;;
        esac
        exit 0
        """
        try Data(script.utf8).write(to: fakeAdb)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAdb.path)

        let adb = AdbClient(adbURL: fakeAdb)
        do {
            _ = try await adb.dumpUITree(serial: "emulator-5554", displayWidth: 1080, displayHeight: 2400)
            XCTFail("Expected nullRootNode error")
        } catch let error as AdbUITreeError {
            if case .nullRootNode = error {
                // Expected
            } else {
                XCTFail("Unexpected AdbUITreeError: \(error)")
            }
        }
    }

    // MARK: - iOS Simulator Accessibility Normalization, Coordinates, Kill Switches & Cancellation

    func testSimulatorAccessibilityNormalizesScaleCoordinatesAlertsAndRedaction() throws {
        // Root reports CGRectZero (common on iOS!), plus an alert root, a non-finite
        // element, and a SecureTextField with a nested child carrying a secret value.
        let appRoot = SimulatorAccessibilityNode(
            pid: 100,
            objectID: 1,
            frame: .zero,
            roleCode: 1,
            label: "DemoApp",
            children: [
                SimulatorAccessibilityNode(
                    pid: 100,
                    objectID: 2,
                    frame: CGRect(x: 20, y: 100, width: 362, height: 50),
                    roleCode: 2,
                    label: "Sign In",
                    identifier: "sign_in_btn",
                    enabled: true
                ),
                SimulatorAccessibilityNode(
                    pid: 100,
                    objectID: 3,
                    frame: CGRect(x: 20, y: 200, width: 362, height: 44),
                    roleCode: 15,
                    subroleCode: 5, // SecureTextField
                    label: "Password",
                    value: "MyTopSecret",
                    identifier: "password_field",
                    children: [
                        SimulatorAccessibilityNode(
                            pid: 100,
                            objectID: 4,
                            frame: CGRect(x: 20, y: 200, width: 362, height: 44),
                            roleCode: 14,
                            value: "MyTopSecret"
                        ),
                    ]
                ),
                SimulatorAccessibilityNode(
                    pid: 100,
                    objectID: 5,
                    frame: CGRect(x: CGFloat.nan, y: 10, width: 50, height: 50),
                    roleCode: 14,
                    label: "Corrupt Frame Node"
                ),
            ]
        )
        let alertRoot = SimulatorAccessibilityNode(
            pid: 50,
            objectID: 9,
            frame: CGRect(x: 40, y: 300, width: 322, height: 180),
            roleCode: 5,
            label: "Allow Notifications",
            children: [
                SimulatorAccessibilityNode(
                    pid: 50,
                    objectID: 10,
                    frame: CGRect(x: 200, y: 420, width: 140, height: 44),
                    roleCode: 2,
                    label: "Allow"
                ),
            ]
        )
        let raw = SimulatorAccessibilitySnapshot(roots: [appRoot, alertRoot], visitedCount: 7, truncated: false, elapsedMilliseconds: 18.4)
        let geometry = SimulatorDirectInput.Geometry(displayWidth: 1206, displayHeight: 2622, rotation: .upright)

        let normalized = SimulatorAccessibilityReader.normalize(
            snapshot: raw,
            geometry: geometry,
            authoritativeScale: 3.0
        )

        XCTAssertEqual(normalized.platform, "ios")
        XCTAssertEqual(normalized.roots.count, 2, "Must preserve both app and system alert roots")

        // Button scaled cleanly by authoritative 3.0x despite root having CGRectZero!
        let button = normalized.roots[0].children[0]
        XCTAssertEqual(button.role, .button)
        XCTAssertEqual(button.bounds, UIElementBounds(x: 60, y: 300, width: 1086, height: 150))

        // Secure field and its nested child are both redacted.
        let secureField = normalized.roots[0].children[1]
        XCTAssertEqual(secureField.role, .secureTextField)
        XCTAssertTrue(secureField.secure)
        XCTAssertEqual(secureField.value, UIElementTextSanitizer.redactedPlaceholder)
        XCTAssertEqual(secureField.text, UIElementTextSanitizer.redactedPlaceholder)
        XCTAssertEqual(secureField.label, "Password")
        XCTAssertEqual(secureField.children[0].value, UIElementTextSanitizer.redactedPlaceholder)
        XCTAssertTrue(secureField.children[0].secure)

        // Non-finite NaN rect sanitized to nil (never breaks JSONEncoder).
        XCTAssertNil(normalized.roots[0].children[2].bounds)
    }

    func testSimulatorAccessibilityTransformsPortraitFixedFramesInLandscape() {
        // Landscape counterClockwise (uiOrientation = 4): native portrait 1206x2622 -> display 2622x1206.
        let geometry = SimulatorDirectInput.Geometry(displayWidth: 2622, displayHeight: 1206, rotation: .counterClockwise)
        // Root reports portrait-fixed point frame (402 x 874 @ 3x).
        let rootFrame = CGRect(x: 0, y: 0, width: 402, height: 874)
        XCTAssertTrue(
            SimulatorAccessibilityReader.detectPortraitFixedFrames(
                geometry: geometry, scale: 3.0, rootFrame: rootFrame
            )
        )

        // Native portrait point (x=0, y=0, w=100, h=50) -> native pixels (0..300, 0..150).
        // Under .counterClockwise: displayPixel(nx, ny) = (ny, nativeWidth - 1 - nx)
        // -> x in [0, 150], y in [1206 - 300, 1206] = [906, 1206].
        let transformed = SimulatorAccessibilityReader.transformFrame(
            CGRect(x: 0, y: 0, width: 100, height: 50),
            geometry: geometry,
            scale: 3.0,
            usesPortraitFixedFrames: true
        )
        XCTAssertEqual(transformed, UIElementBounds(x: 0, y: 906, width: 150, height: 300))

        // Whereas if root reports already-upright landscape points (874 x 402 @ 3x):
        let uprightRoot = CGRect(x: 0, y: 0, width: 874, height: 402)
        XCTAssertFalse(
            SimulatorAccessibilityReader.detectPortraitFixedFrames(
                geometry: geometry, scale: 3.0, rootFrame: uprightRoot
            )
        )
        let direct = SimulatorAccessibilityReader.transformFrame(
            CGRect(x: 10, y: 20, width: 100, height: 50),
            geometry: geometry,
            scale: 3.0,
            usesPortraitFixedFrames: false
        )
        XCTAssertEqual(direct, UIElementBounds(x: 30, y: 60, width: 300, height: 150))
    }

    func testSimulatorAccessibilityKillSwitchesAndOffMainCancellation() async throws {
        XCTAssertTrue(SimulatorAccessibility.isDisabled(environment: ["DHP_DISABLE_SIMULATOR_ACCESSIBILITY": "1"]))
        XCTAssertTrue(SimulatorAccessibility.isDisabled(environment: ["DHP_DISABLE_SIMBRIDGE": "1"]))
        XCTAssertFalse(SimulatorAccessibility.isDisabled(environment: [:]))

        var config = FakeSimulatorBridge.Configuration()
        config.accessibilityReadDelay = 1.5
        let bridge = FakeSimulatorBridge(config)
        let reader = SimulatorAccessibilityReader(bridge: bridge)
        let address = SimulatorAddress(udid: "00000000-0000-4000-8000-000000000001")
        let geometry = SimulatorDirectInput.Geometry(displayWidth: 1206, displayHeight: 2622, rotation: .upright)

        // Kill switch rejects before touching bridge.
        do {
            _ = try await reader.readUITree(
                address: address,
                geometry: geometry,
                scale: 3.0,
                environment: ["DHP_DISABLE_SIMULATOR_ACCESSIBILITY": "1"]
            )
            XCTFail("Expected disabledByEnvironment")
        } catch let error as SimulatorAccessibilityReaderError {
            XCTAssertEqual(error, .disabledByEnvironment)
        }
        XCTAssertEqual(bridge.accessibilityReaders.count, 0)

        // Cancellation from MainActor completes rapidly and keeps mainThreadCalls == 0.
        let task = Task { @MainActor in
            try await reader.readUITree(address: address, geometry: geometry, scale: 3.0, environment: [:])
        }
        try await Task.sleep(for: .milliseconds(60))
        let cancelStart = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        let elapsed = ContinuousClock.now - cancelStart
        XCTAssertLessThan(elapsed, .milliseconds(500), "Cancellation should wake the read promptly")
        XCTAssertEqual(bridge.mainThreadCalls, 0, "Bridge must never be called on the main thread")
    }

    // MARK: - Unified Selector Matching, Deduplication, Hoisting & Truncation

    func testSelectorValidationCrossPlatformTextRoleExactAndAncestorDedup() throws {
        // Empty / whitespace selector rejected.
        XCTAssertThrowsError(try UIElementSelector()) { error in
            XCTAssertEqual(error as? UIElementSelectorError, .emptySelector)
        }
        XCTAssertThrowsError(try UIElementSelector(text: "   ")) { error in
            XCTAssertEqual(error as? UIElementSelectorError, .emptySelector)
        }
        XCTAssertThrowsError(try UIElementSelector(text: "OK", index: -1))

        // Role matching is exact (normalized), never substring ("text" must not match "text_field").
        let textField = UIElementNode(role: .textField, identifier: "com.demo:id/email_input", placeholder: "Email", bounds: UIElementBounds(x: 10, y: 10, width: 200, height: 50))
        let clickableButtonRow = UIElementNode(
            role: .group,
            clickable: true,
            bounds: UIElementBounds(x: 0, y: 100, width: 400, height: 80),
            children: [
                UIElementNode(role: .staticText, text: "Continue", bounds: UIElementBounds(x: 50, y: 120, width: 100, height: 40)),
            ]
        )
        let iosButton = UIElementNode(role: .button, label: "Continue", identifier: "continue_btn", bounds: UIElementBounds(x: 0, y: 200, width: 400, height: 80))
        let snapshot = UIElementTreeSnapshot(
            platform: "android",
            displayWidth: 1080,
            displayHeight: 2400,
            roots: [textField, clickableButtonRow, iosButton],
            totalVisited: 4,
            truncated: false,
            elapsedMs: 10
        )

        // Role alias "edittext" -> .textField; "text" -> .staticText (must NOT match .textField!).
        let editRole = try UIElementSelector(role: "edittext")
        XCTAssertEqual(UIElementMatcher.findMatches(in: snapshot, selector: editRole).count, 1)
        let staticTextRole = try UIElementSelector(role: "text")
        XCTAssertEqual(UIElementMatcher.findMatches(in: snapshot, selector: staticTextRole).map(\.node.role), [.staticText])

        // Android short resource-id suffix works without package prefix.
        let shortID = try UIElementSelector(id: "email_input", exact: true)
        XCTAssertEqual(UIElementMatcher.findMatches(in: snapshot, selector: shortID).count, 1)

        // Cross-platform text selector matches both Android clickable container+child AND iOS label button,
        // and deduplicateAncestors collapses the clickable container + inner TextView into 1 target!
        let continueSel = try UIElementSelector(text: "Continue", exact: true)
        let rawMatches = UIElementMatcher.findMatches(in: snapshot, selector: continueSel, deduplicateAncestors: false)
        XCTAssertEqual(rawMatches.count, 3)
        let dedupMatches = UIElementMatcher.findMatches(in: snapshot, selector: continueSel, deduplicateAncestors: true)
        XCTAssertEqual(dedupMatches.count, 2, "Clickable container + child TextView should deduplicate to 1 match")
        XCTAssertTrue(dedupMatches[0].node.clickable)
    }

    func testTreeFormatHoistsMatchingDescendantsAndCapsLongText() {
        let longText = String(repeating: "a", count: 900)
        let leaf = UIElementNode(role: .button, text: longText, bounds: UIElementBounds(x: 10, y: 10, width: 100, height: 40))
        XCTAssertEqual(leaf.text?.count, UIElementTextSanitizer.maxFieldLength + 1, "Long text capped at 512 + ellipsis")

        let wrapper = UIElementNode(role: .group, children: [leaf])
        let snapshot = UIElementTreeSnapshot(
            platform: "ios",
            displayWidth: 1000,
            displayHeight: 2000,
            roots: [wrapper],
            totalVisited: 2,
            truncated: false,
            elapsedMs: 5
        )
        let formatted = UIElementTreeFormatter.format(
            snapshot: snapshot,
            format: .tree,
            interactiveOnly: true,
            query: nil,
            maxDepth: 10,
            maxNodes: 50,
            includeBounds: true
        )
        XCTAssertEqual(formatted.returnedCount, 1)
        XCTAssertEqual(formatted.nodes.first?.role, "button", "Matching child must be hoisted when non-matching wrapper is filtered out")
    }
}
