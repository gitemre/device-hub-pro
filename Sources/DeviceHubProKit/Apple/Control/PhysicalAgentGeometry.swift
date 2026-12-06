import CoreGraphics
import Foundation

/// Pure coordinate and orientation geometry mapper for physical iPhone AI agent
/// interactions (`tap`, `swipe`, `get_ui_tree`, `tap_element`) across all three
/// view modes (`.nativeLive`, `.live`, `.screenshots`) and all four device poses.
///
/// Guarantees round-trip consistency between upright stage pixels (matching
/// `screenshot`'s `input_width × input_height`), Fast Input's normalized portrait
/// panel coordinates (`0...1`), and the public XCTest runner's interface points.
public struct PhysicalAgentGeometry: Sendable, Equatable {
    /// Upright stage dimensions in pixels (matching `screenshot`).
    public let displayWidth: Int
    public let displayHeight: Int
    /// How the active view delivers frames.
    public let viewKind: PhysicalViewKind
    /// Known device/stage pose (`.nativeLive` tracker, runner reading, or rotation).
    public let stagePose: PhysicalControlOrientation?
    /// Whether the foreground app's interface itself is currently landscape.
    public let interfaceIsLandscape: Bool
    /// The phone's portrait point size (width <= height), when known from the runner.
    public let portraitPoints: CGSize?

    public init(
        displayWidth: Int,
        displayHeight: Int,
        viewKind: PhysicalViewKind,
        stagePose: PhysicalControlOrientation?,
        interfaceIsLandscape: Bool,
        portraitPoints: CGSize? = nil
    ) {
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.viewKind = viewKind
        self.stagePose = stagePose
        self.interfaceIsLandscape = interfaceIsLandscape
        self.portraitPoints = portraitPoints
    }

    public var frameSize: CGSize {
        CGSize(width: displayWidth, height: displayHeight)
    }

    /// Inverse of `FastInputPanelMapping.Rotation.apply(_:)`: turns a normalized
    /// portrait panel point back into the normalized upright stage point.
    public static func inverseApply(
        _ rotation: FastInputPanelMapping.Rotation,
        to panelPoint: CGPoint
    ) -> CGPoint {
        switch rotation {
        case .identity:
            return panelPoint
        case .clockwise90:
            return CGPoint(x: panelPoint.y, y: 1 - panelPoint.x)
        case .counterClockwise90:
            return CGPoint(x: 1 - panelPoint.y, y: panelPoint.x)
        case .turn180:
            return CGPoint(x: 1 - panelPoint.x, y: 1 - panelPoint.y)
        }
    }

    /// Maps an upright stage pixel point `(0..<displayWidth, 0..<displayHeight)`
    /// into normalized portrait touch-panel coordinates `(0...1, 0...1)` for
    /// Fast Input. Returns `nil` when the stage is landscape without a known
    /// pose (refuses to guess `.landscapeLeft` vs `.landscapeRight`) or when the
    /// frame aspect contradicts `stagePose`.
    public func stageToFastPanel(_ point: CGPoint) -> CGPoint? {
        guard displayWidth > 0, displayHeight > 0,
              point.x.isFinite, point.y.isFinite else { return nil }
        let u = min(max(Double(point.x) / Double(displayWidth), 0), 1)
        let v = min(max(Double(point.y) / Double(displayHeight), 0), 1)
        let normalized = CGPoint(x: u, y: v)

        if let pose = stagePose, let rotation = FastInputPanelMapping.rotation(for: pose) {
            guard FastInputPanelMapping.frame(frameSize, fits: pose) else { return nil }
            return rotation.apply(normalized)
        }
        // Without a known pose, only portrait frames safely map as identity.
        guard displayWidth <= displayHeight else { return nil }
        return normalized
    }

    /// The rotation needed between the upright stage picture and a portrait-locked
    /// XCTest interface (Home Screen, portrait-only app, or Face ID upside-down
    /// where `.nativeLive` turned the stage picture while UIKit kept portrait).
    private func nativeStageUnrotation(interfaceIsPortrait: Bool) -> FastInputPanelMapping.Rotation? {
        guard viewKind == .nativeLive, interfaceIsPortrait, let pose = stagePose else { return nil }
        switch pose {
        case .landscapeLeft, .landscapeRight:
            guard FastInputPanelMapping.frame(frameSize, fits: pose) else { return nil }
            return FastInputPanelMapping.rotation(for: pose)
        case .portraitUpsideDown:
            guard FastInputPanelMapping.frame(frameSize, fits: pose) else { return nil }
            return .turn180
        case .portrait, .faceUp, .faceDown, .unknown:
            return nil
        }
    }

    /// Maps an upright stage pixel point into the public XCTest runner's interface
    /// coordinates (points). Handles both rotating interfaces AND portrait-locked
    /// apps rotated by `.nativeLive` (including Face ID `.portraitUpsideDown`).
    public func stageToRunnerPoints(
        _ point: CGPoint,
        rootPointsSize: CGSize? = nil
    ) -> CGPoint? {
        guard displayWidth > 0, displayHeight > 0,
              point.x.isFinite, point.y.isFinite else { return nil }
        let u = min(max(Double(point.x) / Double(displayWidth), 0), 1)
        let v = min(max(Double(point.y) / Double(displayHeight), 0), 1)
        let normalized = CGPoint(x: u, y: v)

        let effectivePortrait: CGSize? = {
            if let root = rootPointsSize, root.width > 0, root.height > 0 {
                return CGSize(width: min(root.width, root.height), height: max(root.width, root.height))
            }
            return portraitPoints
        }()

        let interfacePortrait: Bool = {
            if let root = rootPointsSize, root.width > 0, root.height > 0 {
                return root.width <= root.height
            }
            return !interfaceIsLandscape
        }()

        if let rotation = nativeStageUnrotation(interfaceIsPortrait: interfacePortrait) {
            guard let portrait = effectivePortrait, portrait.width > 0, portrait.height > 0 else { return nil }
            let panel = rotation.apply(normalized)
            let px = min(max(Double(panel.x) * Double(portrait.width), 0), Double(portrait.width) - 1)
            let py = min(max(Double(panel.y) * Double(portrait.height), 0), Double(portrait.height) - 1)
            return CGPoint(x: px, y: py)
        }

        // Standard path: app interface orientation matches the upright stage frame.
        let targetSize: CGSize
        if let root = rootPointsSize, root.width > 0, root.height > 0,
           (root.width > root.height) == (displayWidth > displayHeight) {
            targetSize = root
        } else if let portrait = effectivePortrait, portrait.width > 0, portrait.height > 0 {
            targetSize = PhysicalControlGeometry.interfaceSize(portrait: portrait, frame: frameSize)
        } else {
            return nil
        }

        let px = min(max(u * Double(targetSize.width), 0), Double(targetSize.width) - 1)
        let py = min(max(v * Double(targetSize.height), 0), Double(targetSize.height) - 1)
        return CGPoint(x: px, y: py)
    }

    /// Projects an `XCUIElementSnapshot` point rectangle (in the app's interface
    /// space `rootPointsSize`) into upright stage pixel bounds matching `screenshot`.
    public func runnerRectToStagePixels(
        _ rect: CGRect,
        rootPointsSize: CGSize
    ) -> UIElementBounds? {
        guard displayWidth > 0, displayHeight > 0,
              rootPointsSize.width > 0, rootPointsSize.height > 0,
              !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0
        else { return nil }

        let rootIsPortrait = rootPointsSize.width <= rootPointsSize.height
        if let rotation = nativeStageUnrotation(interfaceIsPortrait: rootIsPortrait) {
            let x0 = Double(rect.minX) / Double(rootPointsSize.width)
            let y0 = Double(rect.minY) / Double(rootPointsSize.height)
            let x1 = Double(rect.maxX) / Double(rootPointsSize.width)
            let y1 = Double(rect.maxY) / Double(rootPointsSize.height)
            let corners = [
                CGPoint(x: x0, y: y0),
                CGPoint(x: x1, y: y0),
                CGPoint(x: x0, y: y1),
                CGPoint(x: x1, y: y1),
            ].map { Self.inverseApply(rotation, to: $0) }

            let minU = corners.map { Double($0.x) }.min() ?? 0
            let maxU = corners.map { Double($0.x) }.max() ?? 0
            let minV = corners.map { Double($0.y) }.min() ?? 0
            let maxV = corners.map { Double($0.y) }.max() ?? 0

            let left = Int((minU * Double(displayWidth)).rounded())
            let top = Int((minV * Double(displayHeight)).rounded())
            let right = Int((maxU * Double(displayWidth)).rounded())
            let bottom = Int((maxV * Double(displayHeight)).rounded())
            return UIElementBounds(
                x: left,
                y: top,
                width: max(1, right - left),
                height: max(1, bottom - top)
            )
        }

        let scaleX = Double(displayWidth) / Double(rootPointsSize.width)
        let scaleY = Double(displayHeight) / Double(rootPointsSize.height)
        let left = Int((Double(rect.minX) * scaleX).rounded())
        let top = Int((Double(rect.minY) * scaleY).rounded())
        let right = Int((Double(rect.maxX) * scaleX).rounded())
        let bottom = Int((Double(rect.maxY) * scaleY).rounded())
        return UIElementBounds(
            x: left,
            y: top,
            width: max(1, right - left),
            height: max(1, bottom - top)
        )
    }
}
