import Foundation

/// Outcome of typing text on an iOS simulator via direct HID keystrokes.
public struct SimulatorDirectTypeResult: Sendable, Equatable {
    public let charactersTyped: Int
    public let layout: SimulatorKeyboardLayout
    public let submitted: Bool

    public init(charactersTyped: Int, layout: SimulatorKeyboardLayout, submitted: Bool) {
        self.charactersTyped = charactersTyped
        self.layout = layout
        self.submitted = submitted
    }
}

/// Errors thrown by direct (flushed) simulator HID input operations.
public enum SimulatorDirectInputError: Error, Sendable, Equatable, CustomStringConvertible {
    case bridgeUnavailable(String)
    case sessionNotRunning
    case unsupportedCharacters(String, layout: SimulatorKeyboardLayout)

    public var description: String {
        switch self {
        case .bridgeUnavailable(let reason):
            return reason
        case .sessionNotRunning:
            return "The simulator mirror session stopped before input could be delivered."
        case .unsupportedCharacters(let sample, let layout):
            return "Cannot type '\(sample)' on simulator keyboard layout '\(layout.rawValue)': iOS simulator HID input only types characters present on the hardware keyboard layout (and host pasteboard paste is unsupported on iOS 27). Use ASCII text or the clipboard tool."
        }
    }
}

/// Pure HID gesture/keyboard delivery helpers shared between
/// `SimulatorMirrorSession` (live mirrored simulators) and
/// `SimulatorDirectInput` (headless booted simulators).
///
/// Every method must execute off the main queue and ends with `flush(timeout:)`.
enum SimulatorDirectGestures {
    static let flushTimeout: Duration = .seconds(2)

    static func edgeForDisplayPoint(
        x: Double,
        y: Double,
        width: Int,
        height: Int,
        rotation: SimulatorFrameRotation
    ) -> SimulatorTouchEdge {
        let zone = max(8.0, 0.02 * Double(min(width, height)))
        let displayEdge = SimulatorFrameRotation.displayEdge(x: x, y: y, width: width, height: height, zone: zone)
        return rotation.nativeEdge(forDisplayEdge: displayEdge)
    }

    static func sendTouchEvent(
        on input: any SimulatorInputBridging,
        point: SimulatorTouchPoint,
        phase: SimulatorTouchPhase,
        edge: SimulatorTouchEdge
    ) throws {
        if edge == .none {
            try input.send(.touch(x: point.x, y: point.y, phase: phase))
        } else {
            try input.send(.edgeTouch(x: point.x, y: point.y, phase: phase, edge: edge))
        }
    }

    static func tap(
        on input: any SimulatorInputBridging,
        displayX: Double,
        displayY: Double,
        displayWidth: Int,
        displayHeight: Int,
        rotation: SimulatorFrameRotation,
        durationMs: Int,
        count: Int
    ) throws {
        let taps = max(1, min(3, count))
        let holdSeconds = durationMs > 0 ? Double(min(5000, durationMs)) / 1000.0 : 0.03
        let point = rotation.nativeRatio(
            displayX: displayX,
            displayY: displayY,
            displayWidth: displayWidth,
            displayHeight: displayHeight
        )
        let edge = edgeForDisplayPoint(
            x: displayX,
            y: displayY,
            width: displayWidth,
            height: displayHeight,
            rotation: rotation
        )
        for index in 0..<taps {
            try sendTouchEvent(on: input, point: point, phase: .began, edge: edge)
            Thread.sleep(forTimeInterval: holdSeconds)
            try sendTouchEvent(on: input, point: point, phase: .ended, edge: edge)
            if index + 1 < taps {
                Thread.sleep(forTimeInterval: 0.07)
            }
        }
        try input.flush(timeout: flushTimeout)
    }

    static func swipe(
        on input: any SimulatorInputBridging,
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        displayWidth: Int,
        displayHeight: Int,
        rotation: SimulatorFrameRotation,
        durationMs: Int
    ) throws {
        let clampedMs = max(50, min(5000, durationMs))
        let durationSeconds = Double(clampedMs) / 1000.0
        let start = rotation.nativeRatio(
            displayX: fromX,
            displayY: fromY,
            displayWidth: displayWidth,
            displayHeight: displayHeight
        )
        let end = rotation.nativeRatio(
            displayX: toX,
            displayY: toY,
            displayWidth: displayWidth,
            displayHeight: displayHeight
        )
        let edge = edgeForDisplayPoint(
            x: fromX,
            y: fromY,
            width: displayWidth,
            height: displayHeight,
            rotation: rotation
        )
        let steps = max(4, min(60, Int((durationSeconds * 60.0).rounded())))
        let stepDelay = durationSeconds / Double(steps)

        try sendTouchEvent(on: input, point: start, phase: .began, edge: edge)
        for step in 1..<steps {
            Thread.sleep(forTimeInterval: stepDelay)
            let t = Double(step) / Double(steps)
            let current = SimulatorTouchPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            try sendTouchEvent(on: input, point: current, phase: .moved, edge: edge)
        }
        Thread.sleep(forTimeInterval: stepDelay)
        try sendTouchEvent(on: input, point: end, phase: .ended, edge: edge)
        try input.flush(timeout: flushTimeout)
    }

    static func typeText(
        on input: any SimulatorInputBridging,
        text: String,
        layout: SimulatorKeyboardLayout,
        submit: Bool
    ) throws -> SimulatorDirectTypeResult {
        let steps = SimulatorKeyboard.steps(for: text, layout: layout)
        // Reject unmapped characters up front rather than half-typing or relying
        // on the broken iOS 27 host pasteboard workaround.
        for step in steps {
            if case .paste(let unmapped) = step {
                throw SimulatorDirectInputError.unsupportedCharacters(unmapped, layout: layout)
            }
        }
        for step in steps {
            if case .stroke(let stroke) = step {
                for event in stroke.events {
                    try input.send(event)
                }
            }
        }
        if submit {
            for event in SimulatorKeyStroke(usage: 0x28).events {
                try input.send(event)
            }
        }
        try input.flush(timeout: flushTimeout)
        return SimulatorDirectTypeResult(
            charactersTyped: text.count,
            layout: layout,
            submitted: submit
        )
    }

    static func pressButton(
        on input: any SimulatorInputBridging,
        button: SimulatorHardwareButton,
        holdSeconds: Double,
        count: Int
    ) throws {
        let presses = max(1, min(2, count))
        for index in 0..<presses {
            try input.send(.button(button, isDown: true))
            Thread.sleep(forTimeInterval: max(0.03, holdSeconds))
            try input.send(.button(button, isDown: false))
            if index + 1 < presses {
                Thread.sleep(forTimeInterval: 0.06)
            }
        }
        try input.flush(timeout: flushTimeout)
    }

    static func pressKey(
        on input: any SimulatorInputBridging,
        usage: UInt32
    ) throws {
        for event in SimulatorKeyStroke(usage: usage).events {
            try input.send(event)
        }
        try input.flush(timeout: flushTimeout)
    }
}

/// Off-MainActor, serial-queue HID input coordinator for booted iOS simulators
/// that are not currently mirrored in a live `SimulatorMirrorSession`.
///
/// Borrows and re-parks `SimulatorInputBridging` channels through
/// `bridge.inputPool` so consecutive calls avoid re-running the dtuhidd connect
/// handshake, queries live `uiOrientation` via `SimulatorScreenBridging`,
/// targets the active foldable panel (`digitizerTarget`), and always calls
/// `flush(timeout:)` before returning.
public final class SimulatorDirectInput: Sendable {
    public struct Geometry: Sendable, Equatable {
        public let displayWidth: Int
        public let displayHeight: Int
        public let rotation: SimulatorFrameRotation

        public init(displayWidth: Int, displayHeight: Int, rotation: SimulatorFrameRotation) {
            self.displayWidth = displayWidth
            self.displayHeight = displayHeight
            self.rotation = rotation
        }
    }

    private let bridge: any SimulatorBridging
    private let queue = DispatchQueue(label: "com.devicehubpro.simulator-direct-input", qos: .userInitiated)

    public init(bridge: any SimulatorBridging) {
        self.bridge = bridge
    }

    /// Reads the simulator panel's current upright display dimensions and
    /// interface rotation from CoreSimulator off the main queue.
    public func readGeometry(
        address: SimulatorAddress,
        panel: SimulatorSessionPanel = .main,
        fallbackNativeSize: (width: Int, height: Int)? = nil
    ) async -> Geometry {
        let bridge = self.bridge
        return await runNonThrowing {
            Self.queryGeometry(bridge: bridge, address: address, panel: panel, fallbackNativeSize: fallbackNativeSize)
        }
    }

    public func tap(
        address: SimulatorAddress,
        panel: SimulatorSessionPanel = .main,
        displayX: Double,
        displayY: Double,
        displayWidth: Int,
        displayHeight: Int,
        rotation: SimulatorFrameRotation,
        durationMs: Int = 0,
        count: Int = 1
    ) async throws {
        let bridge = self.bridge
        try await run {
            try Self.withInput(bridge: bridge, address: address, panel: panel) { input in
                try SimulatorDirectGestures.tap(
                    on: input,
                    displayX: displayX,
                    displayY: displayY,
                    displayWidth: displayWidth,
                    displayHeight: displayHeight,
                    rotation: rotation,
                    durationMs: durationMs,
                    count: count
                )
            }
        }
    }

    public func swipe(
        address: SimulatorAddress,
        panel: SimulatorSessionPanel = .main,
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        displayWidth: Int,
        displayHeight: Int,
        rotation: SimulatorFrameRotation,
        durationMs: Int = 300
    ) async throws {
        let bridge = self.bridge
        try await run {
            try Self.withInput(bridge: bridge, address: address, panel: panel) { input in
                try SimulatorDirectGestures.swipe(
                    on: input,
                    fromX: fromX,
                    fromY: fromY,
                    toX: toX,
                    toY: toY,
                    displayWidth: displayWidth,
                    displayHeight: displayHeight,
                    rotation: rotation,
                    durationMs: durationMs
                )
            }
        }
    }

    public func typeText(
        address: SimulatorAddress,
        panel: SimulatorSessionPanel = .main,
        text: String,
        submit: Bool = false,
        keyboardLayout: SimulatorKeyboardLayout? = nil
    ) async throws -> SimulatorDirectTypeResult {
        let bridge = self.bridge
        return try await run {
            let deviceSet = address.deviceSetPath.map { URL(fileURLWithPath: $0) }
            let layout = keyboardLayout
                ?? SimulatorKeyboard.layout(udid: address.udid, deviceSet: deviceSet)
                ?? .usQWERTY
            return try Self.withInput(bridge: bridge, address: address, panel: panel) { input in
                try SimulatorDirectGestures.typeText(
                    on: input,
                    text: text,
                    layout: layout,
                    submit: submit
                )
            }
        }
    }

    public func pressButton(
        address: SimulatorAddress,
        panel: SimulatorSessionPanel = .main,
        button: SimulatorHardwareButton,
        hold: Duration = SimulatorHardwareActions.defaultPress,
        count: Int = 1
    ) async throws {
        let bridge = self.bridge
        let holdSeconds = Double(hold.components.seconds) + Double(hold.components.attoseconds) / 1e18
        try await run {
            try Self.withInput(bridge: bridge, address: address, panel: panel) { input in
                try SimulatorDirectGestures.pressButton(
                    on: input,
                    button: button,
                    holdSeconds: holdSeconds,
                    count: count
                )
            }
        }
    }

    public func pressKey(
        address: SimulatorAddress,
        panel: SimulatorSessionPanel = .main,
        usage: UInt32
    ) async throws {
        let bridge = self.bridge
        try await run {
            try Self.withInput(bridge: bridge, address: address, panel: panel) { input in
                try SimulatorDirectGestures.pressKey(on: input, usage: usage)
            }
        }
    }

    // MARK: - Queue Helpers

    private static func queryGeometry(
        bridge: any SimulatorBridging,
        address: SimulatorAddress,
        panel: SimulatorSessionPanel,
        fallbackNativeSize: (width: Int, height: Int)?
    ) -> Geometry {
        if let screen = try? bridge.makeScreen(for: address, screenID: panel.screenID),
           let properties = try? screen.currentProperties() {
            let rotation = SimulatorFrameRotation(uiOrientation: properties.uiOrientation)
            let nativeW = properties.pixelWidth > 0 ? properties.pixelWidth : (fallbackNativeSize?.width ?? 0)
            let nativeH = properties.pixelHeight > 0 ? properties.pixelHeight : (fallbackNativeSize?.height ?? 0)
            let displayed = rotation.displaySize(nativeWidth: nativeW, nativeHeight: nativeH)
            return Geometry(displayWidth: displayed.width, displayHeight: displayed.height, rotation: rotation)
        }
        return Geometry(
            displayWidth: fallbackNativeSize?.width ?? 0,
            displayHeight: fallbackNativeSize?.height ?? 0,
            rotation: .upright
        )
    }

    private static func withInput<T>(
        bridge: any SimulatorBridging,
        address: SimulatorAddress,
        panel: SimulatorSessionPanel,
        body: (any SimulatorInputBridging) throws -> T
    ) throws -> T {
        let input = bridge.inputPool?.take(for: address) ?? bridge.makeInput(for: address)
        input.setDigitizerTarget(panel.digitizerTarget)
        var succeeded = false
        defer {
            if succeeded, input.isConnected, let pool = bridge.inputPool {
                pool.park(input, for: address)
            } else {
                input.disconnect()
            }
        }
        let value = try body(input)
        succeeded = true
        return value
    }

    private func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try body() })
            }
        }
    }

    private func runNonThrowing<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: body())
            }
        }
    }
}
