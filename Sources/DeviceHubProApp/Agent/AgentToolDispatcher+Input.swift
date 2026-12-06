import DeviceHubProKit
import DeviceHubProMCP
import Foundation

/// Coordinate conversion helper for `tap` and `swipe`.
///
/// Supports three clean caller inputs:
/// - `coordinate_space == "normalized"`: `(0.0...1.0)` ratios scaled to `(displayWidth, displayHeight)`.
/// - `reference_width` & `reference_height`: pixel coordinates from a resized screenshot scaled to `(displayWidth, displayHeight)`.
/// - `coordinate_space == "device"` (default): upright logical display pixels directly.
struct AgentCoordinateMapper: Sendable {
    enum Space: String, Sendable {
        case device
        case normalized
    }

    enum MappingError: Error, Equatable, CustomStringConvertible {
        case invalidSpace(String)
        case incompleteReferenceSize
        case invalidReferenceSize
        case invalidDisplaySize
        case nonFiniteCoordinate(String)
        case outOfRange(name: String, value: Double, max: Double)

        var description: String {
            switch self {
            case .invalidSpace(let raw):
                return "Invalid coordinate_space '\(raw)'. Expected 'device' or 'normalized'."
            case .incompleteReferenceSize:
                return "reference_width and reference_height must both be provided together."
            case .invalidReferenceSize:
                return "reference_width and reference_height must be finite numbers greater than 0."
            case .invalidDisplaySize:
                return "Could not determine the device's display dimensions to scale coordinates."
            case .nonFiniteCoordinate(let name):
                return "Coordinate '\(name)' must be a finite number."
            case .outOfRange(let name, let value, let max):
                return "Coordinate '\(name)' (\(value)) is outside 0...\(max)."
            }
        }
    }

    let space: Space
    let referenceWidth: Double?
    let referenceHeight: Double?

    init(arguments: [String: JSONValue]) throws {
        let rawSpace = (arguments.string("coordinate_space") ?? "device").lowercased()
        guard let space = Space(rawValue: rawSpace) else {
            throw MappingError.invalidSpace(rawSpace)
        }
        let refW = arguments.double("reference_width")
        let refH = arguments.double("reference_height")
        if (refW == nil) != (refH == nil) {
            throw MappingError.incompleteReferenceSize
        }
        if let refW, let refH {
            guard refW.isFinite, refH.isFinite, refW > 0, refH > 0 else {
                throw MappingError.invalidReferenceSize
            }
        }
        self.space = space
        self.referenceWidth = refW
        self.referenceHeight = refH
    }

    func resolvePoint(
        x: Double,
        y: Double,
        xName: String = "x",
        yName: String = "y",
        displayWidth: Int,
        displayHeight: Int
    ) throws -> (x: Double, y: Double) {
        guard x.isFinite else { throw MappingError.nonFiniteCoordinate(xName) }
        guard y.isFinite else { throw MappingError.nonFiniteCoordinate(yName) }
        guard displayWidth > 0, displayHeight > 0 else {
            throw MappingError.invalidDisplaySize
        }

        let maxW = Double(displayWidth - 1)
        let maxH = Double(displayHeight - 1)

        switch space {
        case .normalized:
            guard x >= 0, x <= 1 else { throw MappingError.outOfRange(name: xName, value: x, max: 1) }
            guard y >= 0, y <= 1 else { throw MappingError.outOfRange(name: yName, value: y, max: 1) }
            let px = min(maxW, max(0, x * Double(displayWidth)))
            let py = min(maxH, max(0, y * Double(displayHeight)))
            return (px, py)

        case .device:
            if let refW = referenceWidth, let refH = referenceHeight {
                guard x >= 0, x <= refW else { throw MappingError.outOfRange(name: xName, value: x, max: refW) }
                guard y >= 0, y <= refH else { throw MappingError.outOfRange(name: yName, value: y, max: refH) }
                let px = min(maxW, max(0, (x / refW) * Double(displayWidth)))
                let py = min(maxH, max(0, (y / refH) * Double(displayHeight)))
                return (px, py)
            }
            guard x >= 0, x <= Double(displayWidth) else {
                throw MappingError.outOfRange(name: xName, value: x, max: Double(displayWidth))
            }
            guard y >= 0, y <= Double(displayHeight) else {
                throw MappingError.outOfRange(name: yName, value: y, max: Double(displayHeight))
            }
            return (min(maxW, max(0, x)), min(maxH, max(0, y)))
        }
    }
}

// MARK: - Phase 2 Input & Interaction Handlers

extension AgentToolDispatcher {
    func handleTap(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let rawX = arguments.double("x"), let rawY = arguments.double("y") else {
            return .error("tap requires numeric 'x' and 'y' parameters.")
        }
        let durationMs = arguments.int("duration_ms") ?? 0
        guard (0...5000).contains(durationMs) else {
            return .error("duration_ms must be between 0 and 5000.")
        }
        let count = arguments.int("count") ?? 1
        guard (1...3).contains(count) else {
            return .error("count must be between 1 and 3.")
        }

        let mapper: AgentCoordinateMapper
        do {
            mapper = try AgentCoordinateMapper(arguments: arguments)
        } catch {
            return .error("\(error)")
        }

        switch resolved {
        case .androidStoppedAvd(let card):
            return .error("Android AVD '\(card.name)' is stopped. Boot it first with boot_device.")

        case .androidOnline(let device, _):
            guard device.isOnline else {
                return .error("Android device '\(device.serial)' is \(device.state), not online.")
            }
            guard let adb = model.adbClient, adb.isResolved else {
                return .error("Android adb is not available.")
            }
            guard let size = await androidLogicalDisplaySize(device: device, model: model) else {
                return .error("Could not determine Android display size for '\(device.serial)'.")
            }
            let mapped: (x: Double, y: Double)
            do {
                mapped = try mapper.resolvePoint(
                    x: rawX, y: rawY, displayWidth: size.width, displayHeight: size.height
                )
            } catch {
                return .error("\(error)")
            }
            let wakefulness = await adb.wakefulness(serial: device.serial)
            do {
                try await adb.tap(
                    serial: device.serial,
                    x: Int(mapped.x.rounded()),
                    y: Int(mapped.y.rounded()),
                    durationMs: durationMs,
                    count: count
                )
            } catch {
                return .error("Tap failed on '\(device.serial)': \(error)")
            }
            var payload: [String: JSONValue] = [
                "device_id": .string(resolved.deviceID),
                "x": .int(Int64(mapped.x.rounded())),
                "y": .int(Int64(mapped.y.rounded())),
                "display_width": .int(Int64(size.width)),
                "display_height": .int(Int64(size.height)),
                "duration_ms": .int(Int64(durationMs)),
                "count": .int(Int64(count)),
            ]
            if let wakefulness, wakefulness != .awake {
                payload["warning"] = .string("Device screen is currently \(wakefulness.rawValue); send press_button('wake') if the tap had no visible effect.")
            }
            return .json(payload)

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            guard let target = await resolveSimulatorInputTarget(for: entry, model: model) else {
                return .error("iOS simulator interactive input bridge is unavailable for '\(entry.name)'.")
            }
            let mapped: (x: Double, y: Double)
            do {
                mapped = try mapper.resolvePoint(
                    x: rawX, y: rawY,
                    displayWidth: target.geometry.displayWidth,
                    displayHeight: target.geometry.displayHeight
                )
            } catch {
                return .error("\(error)")
            }
            do {
                switch target.route {
                case .liveSession(let session):
                    try await session.performTap(
                        displayX: mapped.x,
                        displayY: mapped.y,
                        displayWidth: target.geometry.displayWidth,
                        displayHeight: target.geometry.displayHeight,
                        rotation: target.geometry.rotation,
                        durationMs: durationMs,
                        count: count
                    )
                case .direct(let direct, let address, let panel):
                    try await direct.tap(
                        address: address,
                        panel: panel,
                        displayX: mapped.x,
                        displayY: mapped.y,
                        displayWidth: target.geometry.displayWidth,
                        displayHeight: target.geometry.displayHeight,
                        rotation: target.geometry.rotation,
                        durationMs: durationMs,
                        count: count
                    )
                }
            } catch {
                return .error("Tap failed on '\(entry.name)': \(error)")
            }
            return .json([
                "device_id": .string(resolved.deviceID),
                "x": .int(Int64(mapped.x.rounded())),
                "y": .int(Int64(mapped.y.rounded())),
                "display_width": .int(Int64(target.geometry.displayWidth)),
                "display_height": .int(Int64(target.geometry.displayHeight)),
                "duration_ms": .int(Int64(durationMs)),
                "count": .int(Int64(count)),
            ] as [String: JSONValue])

        case .iosPhysical(let entry):
            return await performPhysicalTap(
                deviceID: resolved.deviceID,
                entry: entry,
                rawX: rawX,
                rawY: rawY,
                mapper: mapper,
                durationMs: durationMs,
                count: count,
                model: model
            )
        }
    }

    func handleSwipe(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let rawFromX = arguments.double("from_x"),
              let rawFromY = arguments.double("from_y"),
              let rawToX = arguments.double("to_x"),
              let rawToY = arguments.double("to_y") else {
            return .error("swipe requires numeric 'from_x', 'from_y', 'to_x', and 'to_y' parameters.")
        }
        let durationMs = arguments.int("duration_ms") ?? 300
        guard (50...5000).contains(durationMs) else {
            return .error("duration_ms must be between 50 and 5000.")
        }

        let mapper: AgentCoordinateMapper
        do {
            mapper = try AgentCoordinateMapper(arguments: arguments)
        } catch {
            return .error("\(error)")
        }

        switch resolved {
        case .androidStoppedAvd(let card):
            return .error("Android AVD '\(card.name)' is stopped. Boot it first with boot_device.")

        case .androidOnline(let device, _):
            guard device.isOnline else {
                return .error("Android device '\(device.serial)' is \(device.state), not online.")
            }
            guard let adb = model.adbClient, adb.isResolved else {
                return .error("Android adb is not available.")
            }
            guard let size = await androidLogicalDisplaySize(device: device, model: model) else {
                return .error("Could not determine Android display size for '\(device.serial)'.")
            }
            let start: (x: Double, y: Double)
            let end: (x: Double, y: Double)
            do {
                start = try mapper.resolvePoint(
                    x: rawFromX, y: rawFromY, xName: "from_x", yName: "from_y",
                    displayWidth: size.width, displayHeight: size.height
                )
                end = try mapper.resolvePoint(
                    x: rawToX, y: rawToY, xName: "to_x", yName: "to_y",
                    displayWidth: size.width, displayHeight: size.height
                )
            } catch {
                return .error("\(error)")
            }
            do {
                try await adb.swipe(
                    serial: device.serial,
                    fromX: Int(start.x.rounded()),
                    fromY: Int(start.y.rounded()),
                    toX: Int(end.x.rounded()),
                    toY: Int(end.y.rounded()),
                    durationMs: durationMs
                )
            } catch {
                return .error("Swipe failed on '\(device.serial)': \(error)")
            }
            return .json([
                "device_id": .string(resolved.deviceID),
                "from_x": .int(Int64(start.x.rounded())),
                "from_y": .int(Int64(start.y.rounded())),
                "to_x": .int(Int64(end.x.rounded())),
                "to_y": .int(Int64(end.y.rounded())),
                "display_width": .int(Int64(size.width)),
                "display_height": .int(Int64(size.height)),
                "duration_ms": .int(Int64(durationMs)),
            ] as [String: JSONValue])

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            guard let target = await resolveSimulatorInputTarget(for: entry, model: model) else {
                return .error("iOS simulator interactive input bridge is unavailable for '\(entry.name)'.")
            }
            let start: (x: Double, y: Double)
            let end: (x: Double, y: Double)
            do {
                start = try mapper.resolvePoint(
                    x: rawFromX, y: rawFromY, xName: "from_x", yName: "from_y",
                    displayWidth: target.geometry.displayWidth,
                    displayHeight: target.geometry.displayHeight
                )
                end = try mapper.resolvePoint(
                    x: rawToX, y: rawToY, xName: "to_x", yName: "to_y",
                    displayWidth: target.geometry.displayWidth,
                    displayHeight: target.geometry.displayHeight
                )
            } catch {
                return .error("\(error)")
            }
            do {
                switch target.route {
                case .liveSession(let session):
                    try await session.performSwipe(
                        fromX: start.x, fromY: start.y, toX: end.x, toY: end.y,
                        displayWidth: target.geometry.displayWidth,
                        displayHeight: target.geometry.displayHeight,
                        rotation: target.geometry.rotation,
                        durationMs: durationMs
                    )
                case .direct(let direct, let address, let panel):
                    try await direct.swipe(
                        address: address,
                        panel: panel,
                        fromX: start.x, fromY: start.y, toX: end.x, toY: end.y,
                        displayWidth: target.geometry.displayWidth,
                        displayHeight: target.geometry.displayHeight,
                        rotation: target.geometry.rotation,
                        durationMs: durationMs
                    )
                }
            } catch {
                return .error("Swipe failed on '\(entry.name)': \(error)")
            }
            return .json([
                "device_id": .string(resolved.deviceID),
                "from_x": .int(Int64(start.x.rounded())),
                "from_y": .int(Int64(start.y.rounded())),
                "to_x": .int(Int64(end.x.rounded())),
                "to_y": .int(Int64(end.y.rounded())),
                "display_width": .int(Int64(target.geometry.displayWidth)),
                "display_height": .int(Int64(target.geometry.displayHeight)),
                "duration_ms": .int(Int64(durationMs)),
            ] as [String: JSONValue])

        case .iosPhysical(let entry):
            return await performPhysicalSwipe(
                deviceID: resolved.deviceID,
                entry: entry,
                rawFromX: rawFromX,
                rawFromY: rawFromY,
                rawToX: rawToX,
                rawToY: rawToY,
                mapper: mapper,
                durationMs: durationMs,
                model: model
            )
        }
    }

    func handleTypeText(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let text = arguments.string("text"), !text.isEmpty else {
            return .error("type_text requires a non-empty 'text' string.")
        }
        guard text.count <= 4096 else {
            return .error("text exceeds the 4096-character limit.")
        }
        let submit = arguments.bool("submit") ?? false

        switch resolved {
        case .androidStoppedAvd(let card):
            return .error("Android AVD '\(card.name)' is stopped. Boot it first with boot_device.")

        case .androidOnline(let device, _):
            guard device.isOnline else {
                return .error("Android device '\(device.serial)' is \(device.state), not online.")
            }
            guard let adb = model.adbClient, adb.isResolved else {
                return .error("Android adb is not available.")
            }
            let grpcPort = await resolveEmulatorGrpcPort(for: device, model: model)
            do {
                let outcome = try await adb.typeText(
                    serial: device.serial,
                    text: text,
                    submit: submit,
                    emulatorGrpcPort: grpcPort
                )
                var payload: [String: JSONValue] = [
                    "device_id": .string(resolved.deviceID),
                    "characters_typed": .int(Int64(outcome.charactersTyped)),
                    "used_clipboard_fallback": .bool(outcome.usedClipboardFallback),
                    "submitted": .bool(outcome.submitted),
                ]
                if !outcome.warnings.isEmpty {
                    payload["warnings"] = .array(outcome.warnings.map(JSONValue.string))
                }
                return .json(payload)
            } catch {
                return .error("Typing failed on '\(device.serial)': \(error)")
            }

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            guard let target = await resolveSimulatorInputTarget(for: entry, model: model) else {
                return .error("iOS simulator interactive input bridge is unavailable for '\(entry.name)'.")
            }
            do {
                let outcome: SimulatorDirectTypeResult
                switch target.route {
                case .liveSession(let session):
                    outcome = try await session.performTypeText(text, submit: submit)
                case .direct(let direct, let address, let panel):
                    outcome = try await direct.typeText(
                        address: address,
                        panel: panel,
                        text: text,
                        submit: submit
                    )
                }
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "characters_typed": .int(Int64(outcome.charactersTyped)),
                    "keyboard_layout": .string(outcome.layout.rawValue),
                    "submitted": .bool(outcome.submitted),
                ] as [String: JSONValue])
            } catch {
                return .error("Typing failed on '\(entry.name)': \(error)")
            }

        case .iosPhysical(let entry):
            return await performPhysicalTypeText(
                deviceID: resolved.deviceID,
                entry: entry,
                text: text,
                submit: submit,
                model: model
            )
        }
    }

    func handlePressButton(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let button = arguments.string("button")?.lowercased(), !button.isEmpty else {
            return .error("press_button requires a 'button' name.")
        }
        let longPress = arguments.bool("long_press") ?? false

        switch resolved {
        case .androidStoppedAvd(let card):
            return .error("Android AVD '\(card.name)' is stopped. Boot it first with boot_device.")

        case .androidOnline(let device, _):
            guard device.isOnline else {
                return .error("Android device '\(device.serial)' is \(device.state), not online.")
            }
            guard let adb = model.adbClient, adb.isResolved else {
                return .error("Android adb is not available.")
            }
            do {
                switch button {
                case "home":
                    try await adb.sendKey(serial: device.serial, keyCode: NavigationKey.home.androidKeyCode, longPress: longPress)
                case "back":
                    try await adb.sendKey(serial: device.serial, keyCode: NavigationKey.back.androidKeyCode, longPress: longPress)
                case "recents", "app_switcher":
                    try await adb.sendKey(serial: device.serial, keyCode: NavigationKey.recents.androidKeyCode, longPress: longPress)
                case "power":
                    try await adb.sendKey(serial: device.serial, keyCode: HardwareKey.power.androidKeyCode, longPress: longPress)
                case "lock":
                    try await adb.sendKey(serial: device.serial, keyCode: 223, longPress: false) // KEYCODE_SLEEP
                case "wake":
                    // Never auto-dismiss keyguard on physical phones.
                    try await adb.wakeScreen(serial: device.serial, dismissKeyguard: device.isEmulator)
                case "volume_up":
                    try await adb.sendKey(serial: device.serial, keyCode: HardwareKey.volumeUp.androidKeyCode, longPress: longPress)
                case "volume_down":
                    try await adb.sendKey(serial: device.serial, keyCode: HardwareKey.volumeDown.androidKeyCode, longPress: longPress)
                case "enter":
                    try await adb.sendKey(serial: device.serial, keyCode: AdbTextInput.enterKeyCode, longPress: longPress)
                case "delete":
                    try await adb.sendKey(serial: device.serial, keyCode: 67, longPress: longPress) // KEYCODE_DEL
                case "escape":
                    try await adb.sendKey(serial: device.serial, keyCode: 111, longPress: longPress) // KEYCODE_ESCAPE
                case "tab":
                    try await adb.sendKey(serial: device.serial, keyCode: AdbTextInput.tabKeyCode, longPress: longPress)
                case "shake", "siri":
                    return .error("Button '\(button)' is not supported on Android.")
                default:
                    return .error("Unknown button '\(button)'.")
                }
            } catch {
                return .error("Button '\(button)' failed on '\(device.serial)': \(error)")
            }
            return .json([
                "device_id": .string(resolved.deviceID),
                "button": .string(button),
                "long_press": .bool(longPress),
            ] as [String: JSONValue])

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            if button == "shake" {
                guard let simctl = model.simulators.simctl else {
                    return .error("Xcode simulator tools are not available.")
                }
                do {
                    try await simctl.postDarwinNotification(
                        udid: entry.udid,
                        name: SimulatorHardwareActions.shakeNotification
                    )
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "button": .string(button),
                    ] as [String: JSONValue])
                } catch {
                    return .error("Shake failed on '\(entry.name)': \(error)")
                }
            }

            guard let target = await resolveSimulatorInputTarget(for: entry, model: model) else {
                return .error("iOS simulator interactive input bridge is unavailable for '\(entry.name)'.")
            }
            let hold: Duration = longPress ? .milliseconds(800) : SimulatorHardwareActions.defaultPress

            do {
                switch button {
                case "home":
                    try await sendSimulatorButton(.home, hold: hold, count: 1, target: target)
                case "app_switcher":
                    try await sendSimulatorButton(.home, hold: .milliseconds(60), count: 2, target: target)
                case "power", "lock", "wake":
                    try await sendSimulatorButton(.side, hold: hold, count: 1, target: target)
                case "volume_up":
                    try await sendSimulatorButton(.volumeUp, hold: hold, count: 1, target: target)
                case "volume_down":
                    try await sendSimulatorButton(.volumeDown, hold: hold, count: 1, target: target)
                case "siri":
                    try await sendSimulatorButton(.siri, hold: longPress ? .milliseconds(1500) : .milliseconds(500), count: 1, target: target)
                case "enter":
                    try await sendSimulatorKey(0x28, target: target)
                case "delete":
                    try await sendSimulatorKey(0x2A, target: target)
                case "escape":
                    try await sendSimulatorKey(0x29, target: target)
                case "tab":
                    try await sendSimulatorKey(0x2B, target: target)
                case "back", "recents":
                    return .error("Button '\(button)' is not supported on iOS simulators (use 'home' or 'app_switcher').")
                default:
                    return .error("Unknown button '\(button)'.")
                }
            } catch {
                return .error("Button '\(button)' failed on '\(entry.name)': \(error)")
            }
            return .json([
                "device_id": .string(resolved.deviceID),
                "button": .string(button),
                "long_press": .bool(longPress),
            ] as [String: JSONValue])

        case .iosPhysical(let entry):
            return await performPhysicalPressButton(
                deviceID: resolved.deviceID,
                entry: entry,
                button: button,
                longPress: longPress,
                model: model
            )
        }
    }

    // MARK: - Simulator Input Routing Helpers

    struct SimulatorInputTarget {
        enum Route {
            case liveSession(SimulatorMirrorSession)
            case direct(SimulatorDirectInput, SimulatorAddress, SimulatorSessionPanel)
        }
        let route: Route
        let geometry: SimulatorDirectInput.Geometry
    }

    func resolveSimulatorInputTarget(
        for entry: SimulatorEntry,
        model: AppModel
    ) async -> SimulatorInputTarget? {
        // Ensure foldable panel metadata is loaded so digitizerTarget targets
        // the currently lit panel (outer vs inner on iPhone Duo).
        if let typeID = entry.deviceTypeIdentifier, model.simulators.displayShapes[typeID] == nil {
            await model.simulators.loadDisplayShape(for: entry)
        }
        let owner = model.registry.owner(of: .apple(entry.udid))
        if let session = owner?.mirror.session as? SimulatorMirrorSession,
           owner?.context.isPhysicalView == false,
           session.isRunning {
            if let published = session.publishedDisplayGeometry,
               published.displayWidth > 0, published.displayHeight > 0 {
                return SimulatorInputTarget(route: .liveSession(session), geometry: published)
            }
        }

        guard model.simulators.bridgeVerdict().allowsBridge,
              !model.simulators.bridgeIsStale(),
              let bridge = model.simulators.bridge else {
            return nil
        }

        let address = SimulatorAddress(
            udid: entry.udid,
            deviceSetPath: model.simulators.deviceSet?.path
        )
        let panel = model.simulators.sessionPanel(for: entry)
        let fallbackShape = model.simulators.displayShape(for: entry)
        let fallbackSize = fallbackShape.map { (width: Int($0.naturalSize.width), height: Int($0.naturalSize.height)) }
        let direct = SimulatorDirectInput(bridge: bridge)
        let geometry = await direct.readGeometry(
            address: address,
            panel: panel,
            fallbackNativeSize: fallbackSize
        )
        return SimulatorInputTarget(route: .direct(direct, address, panel), geometry: geometry)
    }

    private func sendSimulatorButton(
        _ button: SimulatorHardwareButton,
        hold: Duration,
        count: Int,
        target: SimulatorInputTarget
    ) async throws {
        switch target.route {
        case .liveSession(let session):
            try await session.performButton(button, hold: hold, count: count)
        case .direct(let direct, let address, let panel):
            try await direct.pressButton(address: address, panel: panel, button: button, hold: hold, count: count)
        }
    }

    private func sendSimulatorKey(_ usage: UInt32, target: SimulatorInputTarget) async throws {
        switch target.route {
        case .liveSession(let session):
            try await session.performKey(usage: usage)
        case .direct(let direct, let address, let panel):
            try await direct.pressKey(address: address, panel: panel, usage: usage)
        }
    }
}
