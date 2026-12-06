import CoreGraphics
import Foundation

/// Errors thrown while reading or transforming an iOS Simulator accessibility tree.
public enum SimulatorAccessibilityReaderError: Error, Sendable, Equatable, CustomStringConvertible {
    case disabledByEnvironment
    case bridgeError(SimulatorBridgeError)

    public var description: String {
        switch self {
        case .disabledByEnvironment:
            return "iOS simulator accessibility inspection is disabled by environment kill switch (DHP_DISABLE_SIMULATOR_ACCESSIBILITY or DHP_DISABLE_SIMBRIDGE)."
        case .bridgeError(let error):
            return "iOS simulator accessibility read failed: \(error.message)"
        }
    }
}

/// Off-MainActor, cancellation-aware iOS Simulator accessibility tree reader
/// that normalizes `SimulatorAccessibilityBridging` snapshots into the unified
/// `UIElementTreeSnapshot` coordinate and role space.
public final class SimulatorAccessibilityReader: Sendable {
    private let bridge: any SimulatorBridging
    /// Concurrent queue so a slow read on Simulator A never head-of-line blocks
    /// Simulator B, while keeping synchronous XPC waits off `@MainActor` and
    /// Swift's cooperative thread pool.
    private let queue = DispatchQueue(
        label: "com.devicehubpro.simulator-accessibility",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public init(bridge: any SimulatorBridging) {
        self.bridge = bridge
    }

    public func readUITree(
        address: SimulatorAddress,
        geometry: SimulatorDirectInput.Geometry,
        scale: Double?,
        displayID: UInt32 = 0,
        maxDepth: Int = 50,
        maxTraversalNodes: Int = 1500,
        elementTimeout: TimeInterval = 5.0,
        queryTimeout: TimeInterval = 10.0,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> UIElementTreeSnapshot {
        if SimulatorAccessibility.isDisabled(environment: environment) {
            throw SimulatorAccessibilityReaderError.disabledByEnvironment
        }
        try Task.checkCancellation()

        let bridge = self.bridge
        let reader: any SimulatorAccessibilityBridging
        do {
            reader = try await runOnQueue {
                try bridge.makeAccessibility(for: address)
            }
        } catch let error as SimulatorBridgeError {
            throw SimulatorAccessibilityReaderError.bridgeError(error)
        }

        let cancelHandle = reader.makeCancelHandle()
        let rawSnapshot: SimulatorAccessibilitySnapshot
        do {
            rawSnapshot = try await withTaskCancellationHandler {
                try await runOnQueue {
                    try reader.readFrontmostTree(
                        displayID: displayID,
                        maxDepth: maxDepth,
                        maxNodes: maxTraversalNodes,
                        elementTimeout: elementTimeout,
                        queryTimeout: queryTimeout,
                        cancelHandle: cancelHandle
                    )
                }
            } onCancel: {
                // Main-queue-safe: immediately cancels the active XPC connection.
                cancelHandle.cancel()
            }
        } catch let error as SimulatorBridgeError {
            if error.kind == .cancelled || Task.isCancelled {
                throw CancellationError()
            }
            throw SimulatorAccessibilityReaderError.bridgeError(error)
        }

        return Self.normalize(
            snapshot: rawSnapshot,
            geometry: geometry,
            authoritativeScale: scale
        )
    }

    // MARK: - Normalization, Redaction, & Coordinate Mapping

    /// Converts a raw `SimulatorAccessibilitySnapshot` (points) into our unified
    /// `UIElementTreeSnapshot` (upright display pixels, normalized roles, redacted secrets).
    public static func normalize(
        snapshot: SimulatorAccessibilitySnapshot,
        geometry: SimulatorDirectInput.Geometry,
        authoritativeScale: Double?
    ) -> UIElementTreeSnapshot {
        let rootFrame = snapshot.roots.first?.frame
        let scale = resolveScale(
            authoritativeScale: authoritativeScale,
            geometry: geometry,
            rootFrame: rootFrame
        )
        let usesPortraitFixedFrames = detectPortraitFixedFrames(
            geometry: geometry,
            scale: scale,
            rootFrame: rootFrame
        )

        let normalizedRoots = snapshot.roots.map {
            normalizeNode(
                $0,
                parentEffectiveEnabled: true,
                parentSecure: false,
                geometry: geometry,
                scale: scale,
                usesPortraitFixedFrames: usesPortraitFixedFrames
            )
        }
        return UIElementTreeSnapshot(
            platform: "ios",
            displayWidth: geometry.displayWidth,
            displayHeight: geometry.displayHeight,
            roots: normalizedRoots,
            totalVisited: snapshot.visitedCount,
            truncated: snapshot.truncated,
            elapsedMs: max(0, Int(snapshot.elapsedMilliseconds.rounded()))
        )
    }

    /// Resolves pixels-per-point cleanly from `SimulatorDisplayProfile.scale`
    /// without ever dividing blindly by `rootFrame` (which can be `CGRectZero`
    /// or a partial alert frame).
    public static func resolveScale(
        authoritativeScale: Double?,
        geometry: SimulatorDirectInput.Geometry,
        rootFrame: CGRect?
    ) -> Double {
        if let authoritativeScale, authoritativeScale.isFinite, authoritativeScale >= 1.0, authoritativeScale <= 4.0 {
            return authoritativeScale
        }
        let native = nativePixelSize(for: geometry)
        if let rootFrame,
           rootFrame.width.isFinite, rootFrame.height.isFinite,
           rootFrame.width >= 100, rootFrame.height >= 100 {
            for candidate in [3.0, 2.0, 1.0] {
                let uprightMatch = abs(Double(geometry.displayWidth) / candidate - Double(rootFrame.width)) <= 4.0
                    && abs(Double(geometry.displayHeight) / candidate - Double(rootFrame.height)) <= 4.0
                let nativeMatch = abs(Double(native.width) / candidate - Double(rootFrame.width)) <= 4.0
                    && abs(Double(native.height) / candidate - Double(rootFrame.height)) <= 4.0
                if uprightMatch || nativeMatch {
                    return candidate
                }
            }
        }
        return min(geometry.displayWidth, geometry.displayHeight) >= 1000 ? 3.0 : 2.0
    }

    /// Determines whether AX point frames are reported in the panel's native
    /// portrait coordinates (requiring `SimulatorFrameRotation.displayPixel`)
    /// rather than already-rotated upright interface points.
    public static func detectPortraitFixedFrames(
        geometry: SimulatorDirectInput.Geometry,
        scale: Double,
        rootFrame: CGRect?
    ) -> Bool {
        guard geometry.rotation.swapsAxes else { return false }
        guard let rootFrame,
              rootFrame.width.isFinite, rootFrame.height.isFinite,
              rootFrame.width >= 100, rootFrame.height >= 100 else {
            return false
        }
        let native = nativePixelSize(for: geometry)
        let expectedNativeW = Double(native.width) / scale
        let expectedNativeH = Double(native.height) / scale
        let expectedDisplayW = Double(geometry.displayWidth) / scale
        let expectedDisplayH = Double(geometry.displayHeight) / scale

        let nativeDiff = abs(Double(rootFrame.width) - expectedNativeW) + abs(Double(rootFrame.height) - expectedNativeH)
        let displayDiff = abs(Double(rootFrame.width) - expectedDisplayW) + abs(Double(rootFrame.height) - expectedDisplayH)
        return nativeDiff + 8.0 < displayDiff
    }

    /// Transforms one sanitized AX point rect into upright display pixels
    /// matching Phase 2 `tap` / `swipe` / `screenshot` `input_width × input_height`.
    public static func transformFrame(
        _ frame: CGRect?,
        geometry: SimulatorDirectInput.Geometry,
        scale: Double,
        usesPortraitFixedFrames: Bool
    ) -> UIElementBounds? {
        guard let frame,
              !frame.isNull, !frame.isInfinite,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.size.width.isFinite, frame.size.height.isFinite,
              frame.size.width >= 0, frame.size.height >= 0 else {
            return nil
        }

        if usesPortraitFixedFrames && geometry.rotation.swapsAxes {
            let native = nativePixelSize(for: geometry)
            let nx1 = Int((Double(frame.minX) * scale).rounded())
            let ny1 = Int((Double(frame.minY) * scale).rounded())
            let nx2 = Int((Double(frame.maxX) * scale).rounded())
            let ny2 = Int((Double(frame.maxY) * scale).rounded())
            let p1 = geometry.rotation.displayPixel(
                nativeX: nx1, nativeY: ny1, nativeWidth: native.width, nativeHeight: native.height
            )
            let p2 = geometry.rotation.displayPixel(
                nativeX: max(nx1, nx2 - 1), nativeY: max(ny1, ny2 - 1), nativeWidth: native.width, nativeHeight: native.height
            )
            let minX = min(p1.x, p2.x)
            let minY = min(p1.y, p2.y)
            let maxX = max(p1.x, p2.x) + (nx2 > nx1 ? 1 : 0)
            let maxY = max(p1.y, p2.y) + (ny2 > ny1 ? 1 : 0)
            return UIElementBounds(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
        }

        let x = Int((Double(frame.origin.x) * scale).rounded())
        let y = Int((Double(frame.origin.y) * scale).rounded())
        let width = Int((Double(frame.size.width) * scale).rounded())
        let height = Int((Double(frame.size.height) * scale).rounded())
        return UIElementBounds(x: x, y: y, width: max(0, width), height: max(0, height))
    }

    private static func nativePixelSize(for geometry: SimulatorDirectInput.Geometry) -> (width: Int, height: Int) {
        geometry.rotation.swapsAxes
            ? (geometry.displayHeight, geometry.displayWidth)
            : (geometry.displayWidth, geometry.displayHeight)
    }

    private static func normalizeNode(
        _ node: SimulatorAccessibilityNode,
        parentEffectiveEnabled: Bool,
        parentSecure: Bool,
        geometry: SimulatorDirectInput.Geometry,
        scale: Double,
        usesPortraitFixedFrames: Bool
    ) -> UIElementNode {
        // Subrole 5 is BridgeAXTranslatorSubrole.secureTextField (MIT facebook/idb).
        let isSecure = parentSecure || node.secure || node.subroleCode == 5
        let effectiveEnabled = parentEffectiveEnabled && node.enabled
        let mapped = mapRole(
            roleCode: node.roleCode,
            subroleCode: node.subroleCode,
            isRemoteElement: node.isRemoteElement,
            isSecure: isSecure
        )
        let bounds = transformFrame(
            node.frame,
            geometry: geometry,
            scale: scale,
            usesPortraitFixedFrames: usesPortraitFixedFrames
        )

        let checked: Bool? = {
            if mapped.role == .toggleSwitch || mapped.role == .checkbox || mapped.role == .radioButton {
                if let val = node.value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                    if val == "1" || val == "true" || val == "on" { return true }
                    if val == "0" || val == "false" || val == "off" { return false }
                }
                return node.selected
            }
            return nil
        }()

        // For static text elements, surface non-empty value as `text` if `label` is absent.
        let text: String? = {
            if mapped.role == .staticText {
                return node.label ?? node.value
            }
            if mapped.role == .textField || mapped.role == .secureTextField || mapped.role == .searchField {
                return node.value
            }
            return nil
        }()

        let normalizedChildren = node.children.map {
            normalizeNode(
                $0,
                parentEffectiveEnabled: effectiveEnabled,
                parentSecure: isSecure,
                geometry: geometry,
                scale: scale,
                usesPortraitFixedFrames: usesPortraitFixedFrames
            )
        }

        return UIElementNode(
            role: mapped.role,
            rawRole: mapped.rawRole,
            text: text,
            label: node.label,
            identifier: node.identifier,
            value: node.value,
            placeholder: node.placeholder,
            help: node.help,
            enabled: node.enabled,
            effectiveEnabled: effectiveEnabled,
            clickable: mapped.role.isInteractiveByRole,
            scrollable: mapped.role == .scrollView || mapped.role == .webView,
            focused: node.focused,
            selected: node.selected,
            checked: checked,
            expanded: node.expanded ? true : nil,
            secure: isSecure,
            bounds: bounds,
            children: normalizedChildren
        )
    }

    /// Maps MIT `facebook/idb` `BridgeAXTranslatorRole` (1–21) and
    /// `BridgeAXTranslatorSubrole` (1–6) to canonical `UIElementRole` + AppKit `AX*` name.
    public static func mapRole(
        roleCode: Int,
        subroleCode: Int,
        isRemoteElement: Bool,
        isSecure: Bool
    ) -> (role: UIElementRole, rawRole: String?) {
        if isSecure {
            return (.secureTextField, "AXSecureTextField")
        }
        switch subroleCode {
        case 1: return (.searchField, "AXSearchField")
        case 2: return (.tab, "AXTabButton")
        case 3: return (.toggleSwitch, "AXSwitch")
        case 5: return (.secureTextField, "AXSecureTextField")
        default: break
        }
        if isRemoteElement {
            return (.group, "AXGroup")
        }
        switch roleCode {
        case 1: return (.application, "AXApplication")
        case 2: return (.button, "AXButton")
        case 3: return (.checkbox, "AXCheckBox")
        case 4: return (.generic, "AXGenericElement")
        case 5: return (.group, "AXGroup")
        case 6: return (.heading, "AXHeading")
        case 7: return (.image, "AXImage")
        case 8: return (.link, "AXLink")
        case 9: return (.radioButton, "AXRadioButton")
        case 10: return (.scrollView, "AXScrollArea")
        case 11: return (.scrollView, "AXScrollBar")
        case 12: return (.tabBar, "AXTabGroup")
        case 13: return (.slider, "AXSlider")
        case 14: return (.staticText, "AXStaticText")
        case 15: return (.textField, "AXTextField")
        case 16: return (.webView, "AXWebArea")
        case 17: return (.textField, "AXTextArea")
        case 18: return (.group, "AXSplitter")
        case 19: return (.button, "AXPopUpButton")
        case 20: return (.sheet, "AXSheet")
        case 21: return (.list, "AXGrid")
        default: return (.other, roleCode > 0 ? "AXUnknown(\(roleCode))" : nil)
        }
    }

    private func runOnQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try body() })
            }
        }
    }
}
