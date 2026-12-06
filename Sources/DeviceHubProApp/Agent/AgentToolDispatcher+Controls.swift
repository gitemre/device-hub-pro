import DeviceHubProKit
import DeviceHubProMCP
import Foundation

// MARK: - Phase 2 Device Controls, Location, Clipboard & Simulation Handlers

extension AgentToolDispatcher {
    private static let settingKeys: [String] = [
        "appearance", "orientation", "clean_status_bar", "text_size",
        "reduce_motion", "increase_contrast", "show_borders", "slow_animations",
        "fold_posture", "hinge_angle", "wifi", "airplane_mode", "mobile_data",
        "battery_level", "battery_charging",
    ]

    func handleSetDeviceSettings(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        let requested = Self.settingKeys.filter { arguments[$0] != nil }
        guard !requested.isEmpty else {
            return .error("set_device_settings requires at least one setting parameter (e.g. appearance, orientation, clean_status_bar, text_size, fold_posture, wifi, battery_level).")
        }

        switch resolved {
        case .androidStoppedAvd(let card):
            return .error("Android AVD '\(card.name)' is stopped. Boot it first with boot_device.")

        case .androidOnline(let device, let avdName):
            guard device.isOnline else {
                return .error("Android device '\(device.serial)' is \(device.state), not online.")
            }
            guard let adb = model.adbClient, adb.isResolved else {
                return .error("Android adb is not available.")
            }
            return await applyAndroidSettings(
                device: device,
                avdName: avdName,
                adb: adb,
                arguments: arguments,
                model: model
            )

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            guard let simctl = model.simulators.simctl else {
                return .error("Xcode simulator tools are not available.")
            }
            return await applySimulatorSettings(
                entry: entry,
                simctl: simctl,
                arguments: arguments,
                model: model
            )

        case .iosPhysical(let entry):
            guard entry.canUseClient else {
                return .error("Physical device '\(entry.name)' is \(entry.stateLabel.lowercased()), not ready.")
            }
            guard let client = await model.physicalInventory.client(for: entry.udid) else {
                return .error("Physical device '\(entry.name)' is not currently reachable.")
            }
            return await applyPhysicalIOSSettings(
                entry: entry,
                client: client,
                arguments: arguments,
                model: model
            )
        }
    }

    // MARK: Android Settings

    private func applyAndroidSettings(
        device: AndroidDevice,
        avdName: String?,
        adb: AdbClient,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        var applied: [String: JSONValue] = [:]
        var errors: [String: String] = [:]
        var cachedGrpcPort: Int??

        func grpcPort() async -> Int? {
            if let cached = cachedGrpcPort { return cached }
            let resolvedPort = await resolveEmulatorGrpcPort(for: device, model: model)
            cachedGrpcPort = resolvedPort
            return resolvedPort
        }

        if let raw = arguments.string("appearance") {
            if let mode = AppearanceMode(rawValue: raw.lowercased()) {
                do {
                    try await adb.setAppearanceMode(serial: device.serial, mode)
                    applied["appearance"] = .string(mode.rawValue)
                } catch {
                    errors["appearance"] = "\(error)"
                }
            } else {
                errors["appearance"] = "Invalid appearance '\(raw)'. Expected light, dark, or system."
            }
        }

        if let raw = arguments.string("orientation") {
            if let turns = Self.androidTurns(forOrientation: raw) {
                if device.isEmulator {
                    if let port = await grpcPort() {
                        let degrees = Float(turns * 90)
                        if await EmulatorControls.setRotation(port: port, degrees: degrees) {
                            applied["orientation"] = .string(raw.lowercased())
                        } else {
                            errors["orientation"] = "Could not set emulator rotation over gRPC."
                        }
                    } else {
                        errors["orientation"] = "Emulator gRPC control port is unavailable."
                    }
                } else {
                    // Persist original phone rotation settings so auto-rotate is
                    // restored on disconnect / next session.
                    let store = AndroidRotationRecordStore(defaults: model.services.environment.defaults)
                    if store.record(for: device.serial) == nil,
                       let saved = await AndroidPhoneRotation.read(adb: adb, serial: device.serial) {
                        store.set(saved, for: device.serial)
                    }
                    do {
                        try await AndroidPhoneRotation.lock(adb: adb, serial: device.serial, turns: turns)
                        applied["orientation"] = .string(raw.lowercased())
                    } catch {
                        errors["orientation"] = "\(error)"
                    }
                }
            } else {
                errors["orientation"] = "Invalid orientation '\(raw)'."
            }
        }

        if let enabled = arguments.bool("clean_status_bar") {
            let store = StatusBarDemoRecordStore(defaults: model.services.environment.defaults)
            let recordKey = avdName ?? device.serial
            do {
                var records = store.load()
                if enabled {
                    let before = try await adb.statusBarDemo(serial: device.serial)
                    if records[recordKey] == nil {
                        let original = StatusBarDemoOriginal(
                            allowedRaw: before.allowedRaw,
                            onRaw: before.onRaw,
                            wasInDemoMode: before.controller?.isInDemoMode ?? before.isOnKey
                        )
                        records[recordKey] = StatusBarDemoRecord(original)
                        if !DeviceConditionsController.isEmulatorSerial(recordKey) {
                            store.save(records)
                        }
                    }
                    let expectsController = before.controller != nil
                    let afterAllow = try await adb.allowStatusBarDemo(
                        serial: device.serial,
                        expectsController: expectsController
                    )
                    let commands = StatusBarPreset.screenshot.commands(
                        apiLevel: afterAllow.apiLevel,
                        handlesNotifications: afterAllow.controller?.handles("notifications") ?? true
                    )
                    _ = try await adb.enterStatusBarDemo(
                        serial: device.serial,
                        commands: commands,
                        expectsController: expectsController
                    )
                    applied["clean_status_bar"] = .bool(true)
                } else {
                    let before = try await adb.statusBarDemo(serial: device.serial)
                    let original = records[recordKey]?.original ?? StatusBarDemoOriginal(
                        allowedRaw: nil,
                        onRaw: nil,
                        wasInDemoMode: false
                    )
                    _ = try await adb.exitStatusBarDemo(
                        serial: device.serial,
                        original: original,
                        realignBattery: true,
                        expectsController: before.controller != nil
                    )
                    records[recordKey] = nil
                    if !DeviceConditionsController.isEmulatorSerial(recordKey) {
                        store.save(records)
                    }
                    applied["clean_status_bar"] = .bool(false)
                }
            } catch {
                errors["clean_status_bar"] = "\(error)"
            }
        }

        if let raw = arguments.string("text_size") {
            if let scale = Self.androidFontScale(forTextSize: raw) {
                do {
                    try await adb.setFontScale(serial: device.serial, scale: scale)
                    applied["text_size"] = .string(raw.lowercased())
                } catch {
                    errors["text_size"] = "\(error)"
                }
            } else {
                errors["text_size"] = "Invalid text_size '\(raw)'."
            }
        }

        if let enabled = arguments.bool("reduce_motion") {
            do {
                try await adb.setReduceMotion(serial: device.serial, enabled: enabled, restoring: nil)
                applied["reduce_motion"] = .bool(enabled)
            } catch {
                errors["reduce_motion"] = "\(error)"
            }
        }

        if let enabled = arguments.bool("increase_contrast") {
            do {
                try await adb.setHighTextContrast(serial: device.serial, enabled: enabled)
                applied["increase_contrast"] = .bool(enabled)
            } catch {
                errors["increase_contrast"] = "\(error)"
            }
        }

        if let enabled = arguments.bool("show_borders") {
            do {
                try await adb.setDebugLayout(serial: device.serial, enabled: enabled)
                applied["show_borders"] = .bool(enabled)
            } catch {
                errors["show_borders"] = "\(error)"
            }
        }

        if arguments["slow_animations"] != nil {
            errors["slow_animations"] = "slow_animations is only supported on iOS simulators."
        }

        // Foldable posture / hinge angle (foldable Android emulators only).
        let requestedPosture = arguments.string("fold_posture")
        let requestedAngle = arguments.double("hinge_angle")
        if requestedPosture != nil || requestedAngle != nil {
            if !device.isEmulator {
                if requestedPosture != nil { errors["fold_posture"] = "Foldable controls are only supported on foldable emulators." }
                if requestedAngle != nil { errors["hinge_angle"] = "Foldable controls are only supported on foldable emulators." }
            } else {
                let resolvedAvd = avdName ?? model.inventory.avdNamesBySerial[device.serial]?.avd
                let isFoldable = resolvedAvd.map { AvdConfig.hingeCount(avdName: $0) > 0 } ?? false
                if !isFoldable {
                    if requestedPosture != nil { errors["fold_posture"] = "This Android emulator is not a foldable AVD." }
                    if requestedAngle != nil { errors["hinge_angle"] = "This Android emulator is not a foldable AVD." }
                } else if let port = await grpcPort() {
                    if let rawPosture = requestedPosture {
                        switch rawPosture.lowercased() {
                        case "closed":
                            if await EmulatorControls.setPosture(port: port, posture: .closed) {
                                applied["fold_posture"] = .string("closed")
                            } else {
                                errors["fold_posture"] = "Failed to set posture over gRPC."
                            }
                        case "half_opened":
                            if await EmulatorControls.setPosture(port: port, posture: .halfOpened) {
                                applied["fold_posture"] = .string("half_opened")
                            } else {
                                errors["fold_posture"] = "Failed to set posture over gRPC."
                            }
                        case "opened":
                            if await EmulatorControls.setPosture(port: port, posture: .opened) {
                                applied["fold_posture"] = .string("opened")
                            } else {
                                errors["fold_posture"] = "Failed to set posture over gRPC."
                            }
                        case "laptop", "tent":
                            errors["fold_posture"] = "Posture '\(rawPosture)' is only supported on foldable iOS simulators."
                        default:
                            errors["fold_posture"] = "Invalid fold_posture '\(rawPosture)'."
                        }
                    }
                    if let angle = requestedAngle {
                        guard angle.isFinite, (0...180).contains(angle) else {
                            errors["hinge_angle"] = "hinge_angle must be between 0 and 180."
                            return Self.settingsResult(deviceID: "android:\(device.serial)", applied: applied, errors: errors)
                        }
                        // Ensure inner display wakes when moving out of closed posture.
                        if requestedPosture == nil {
                            let impliedPosture: PostureKind = angle < 30 ? .closed : (angle >= 150 ? .opened : .halfOpened)
                            _ = await EmulatorControls.setPosture(port: port, posture: impliedPosture)
                        }
                        if await EmulatorControls.setHingeAngle(port: port, degrees: angle) {
                            applied["hinge_angle"] = .double(angle)
                        } else {
                            errors["hinge_angle"] = "Failed to set hinge angle over gRPC."
                        }
                    }
                } else {
                    if requestedPosture != nil { errors["fold_posture"] = "Emulator gRPC control port is unavailable." }
                    if requestedAngle != nil { errors["hinge_angle"] = "Emulator gRPC control port is unavailable." }
                }
            }
        }

        let isWireless = AdbClient.isWirelessSerial(device.serial)
        if let enabled = arguments.bool("wifi") {
            if !enabled && isWireless {
                errors["wifi"] = "Refused turning off Wi-Fi on a wireless ADB device (would sever the ADB connection)."
            } else {
                do {
                    try await adb.setWifi(serial: device.serial, enabled: enabled)
                    applied["wifi"] = .bool(enabled)
                } catch {
                    errors["wifi"] = "\(error)"
                }
            }
        }
        if let enabled = arguments.bool("airplane_mode") {
            if enabled && isWireless {
                errors["airplane_mode"] = "Refused enabling Airplane mode on a wireless ADB device (would sever the ADB connection)."
            } else {
                do {
                    try await adb.setAirplaneMode(serial: device.serial, enabled: enabled)
                    applied["airplane_mode"] = .bool(enabled)
                } catch {
                    errors["airplane_mode"] = "\(error)"
                }
            }
        }
        if let enabled = arguments.bool("mobile_data") {
            do {
                try await adb.setMobileData(serial: device.serial, enabled: enabled)
                applied["mobile_data"] = .bool(enabled)
            } catch {
                errors["mobile_data"] = "\(error)"
            }
        }

        let reqBatteryLevel = arguments.int("battery_level")
        let reqBatteryCharging = arguments.bool("battery_charging")
        if reqBatteryLevel != nil || reqBatteryCharging != nil {
            if !device.isEmulator {
                if reqBatteryLevel != nil { errors["battery_level"] = "Battery simulation is only supported on emulators and iOS simulators." }
                if reqBatteryCharging != nil { errors["battery_charging"] = "Battery simulation is only supported on emulators and iOS simulators." }
            } else if let port = await grpcPort() {
                if let level = reqBatteryLevel, !(0...100).contains(level) {
                    errors["battery_level"] = "battery_level must be between 0 and 100."
                } else if let current = await EmulatorControls.battery(port: port) {
                    let level = reqBatteryLevel ?? current.level
                    let charging = reqBatteryCharging ?? current.isCharging
                    if await EmulatorControls.setBattery(port: port, level: level, charging: charging) {
                        if reqBatteryLevel != nil { applied["battery_level"] = .int(Int64(level)) }
                        if reqBatteryCharging != nil { applied["battery_charging"] = .bool(charging) }
                    } else {
                        if reqBatteryLevel != nil { errors["battery_level"] = "Failed to set emulator battery." }
                        if reqBatteryCharging != nil { errors["battery_charging"] = "Failed to set emulator charging state." }
                    }
                } else {
                    if reqBatteryLevel != nil { errors["battery_level"] = "This emulator does not report a simulated battery (e.g. hw.battery=no)." }
                    if reqBatteryCharging != nil { errors["battery_charging"] = "This emulator does not report a simulated battery." }
                }
            } else {
                if reqBatteryLevel != nil { errors["battery_level"] = "Emulator gRPC control port is unavailable." }
                if reqBatteryCharging != nil { errors["battery_charging"] = "Emulator gRPC control port is unavailable." }
            }
        }

        return Self.settingsResult(deviceID: "android:\(device.serial)", applied: applied, errors: errors)
    }

    // MARK: iOS Simulator Settings

    private func applySimulatorSettings(
        entry: SimulatorEntry,
        simctl: SimctlClient,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        var applied: [String: JSONValue] = [:]
        var errors: [String: String] = [:]

        let needsDevicectl = arguments["reduce_motion"] != nil
            || arguments["show_borders"] != nil
            || arguments["orientation"] != nil
        let backend = await makeAppleControlsBackend(
            for: entry,
            simctl: simctl,
            model: model,
            usesDevicectl: needsDevicectl
        )

        if let raw = arguments.string("appearance") {
            switch raw.lowercased() {
            case "light", "dark":
                let isDark = raw.lowercased() == "dark"
                do {
                    if let backend {
                        try await backend.apply(.appearance(dark: isDark))
                    } else {
                        try await simctl.setAppearance(udid: entry.udid, isDark ? .dark : .light)
                    }
                    applied["appearance"] = .string(raw.lowercased())
                } catch {
                    errors["appearance"] = "\(error)"
                }
            default:
                errors["appearance"] = "iOS simulator appearance expects 'light' or 'dark' (got '\(raw)')."
            }
        }

        if let raw = arguments.string("orientation") {
            if let (pose, orientation) = Self.simulatorOrientation(for: raw) {
                if let typeID = entry.deviceTypeIdentifier, model.simulators.displayShapes[typeID] == nil {
                    await model.simulators.loadDisplayShape(for: entry)
                }
                if model.simulators.foldPanels(for: entry) != nil,
                   !SimulatorFold.isDisabled(),
                   let sender = model.simulators.foldSender {
                    let address = SimulatorAddress(udid: entry.udid, deviceSetPath: model.simulators.deviceSet?.path)
                    _ = sender.send([.pose(pose)], to: address)
                    model.simulators.noteFold(udid: entry.udid, pose: pose)
                    model.registry.owner(of: .apple(entry.udid))?.simulatorCanvas.settleFoldPose(entry.udid)
                    applied["orientation"] = .string(raw.lowercased())
                } else {
                    do {
                        if let backend, backend.route(.orientation).mechanism != nil {
                            try await backend.apply(.orientation(pose))
                        } else if let bridge = model.simulators.bridge,
                                  model.simulators.bridgeVerdict().allowsBridge,
                                  !model.simulators.bridgeIsStale() {
                            let address = SimulatorAddress(udid: entry.udid, deviceSetPath: model.simulators.deviceSet?.path)
                            let actions = SimulatorHardwareActions(address: address, bridge: bridge, simctl: simctl)
                            _ = try await actions.rotate(to: orientation)
                        } else {
                            throw AppleControlsError.unavailable(.orientation, "Orientation control requires Xcode devicectl or simulator bridge.")
                        }
                        applied["orientation"] = .string(raw.lowercased())
                    } catch {
                        errors["orientation"] = "\(error)"
                    }
                }
            } else {
                errors["orientation"] = "Invalid orientation '\(raw)'."
            }
        }

        if let enabled = arguments.bool("clean_status_bar") {
            do {
                if enabled {
                    try await simctl.overrideStatusBar(udid: entry.udid, SimulatorStatusBarState())
                } else {
                    try await simctl.clearStatusBar(udid: entry.udid)
                }
                applied["clean_status_bar"] = .bool(enabled)
            } catch {
                errors["clean_status_bar"] = "\(error)"
            }
        }

        if let raw = arguments.string("text_size") {
            if let size = Self.simulatorContentSize(forTextSize: raw) {
                do {
                    // simctl ui content_size handles all 12 standard and accessibility sizes in one call.
                    try await simctl.setContentSize(udid: entry.udid, size)
                    applied["text_size"] = .string(raw.lowercased())
                } catch {
                    errors["text_size"] = "\(error)"
                }
            } else {
                errors["text_size"] = "Invalid text_size '\(raw)'."
            }
        }

        if let enabled = arguments.bool("reduce_motion") {
            do {
                guard let backend else { throw AppleControlsError.unavailable(.reduceMotion, "Controls backend unavailable.") }
                try await backend.apply(.reduceMotion(enabled))
                applied["reduce_motion"] = .bool(enabled)
            } catch {
                errors["reduce_motion"] = "\(error)"
            }
        }

        if let enabled = arguments.bool("increase_contrast") {
            do {
                try await simctl.setIncreaseContrast(udid: entry.udid, enabled: enabled)
                applied["increase_contrast"] = .bool(enabled)
            } catch {
                errors["increase_contrast"] = "\(error)"
            }
        }

        if let enabled = arguments.bool("show_borders") {
            do {
                guard let backend else { throw AppleControlsError.unavailable(.showBorders, "Controls backend unavailable.") }
                try await backend.apply(.showBorders(enabled))
                applied["show_borders"] = .bool(enabled)
            } catch {
                errors["show_borders"] = "\(error)"
            }
        }

        if let enabled = arguments.bool("slow_animations") {
            do {
                try await simctl.setSlowAnimations(udid: entry.udid, enabled: enabled)
                applied["slow_animations"] = .bool(enabled)
            } catch {
                errors["slow_animations"] = "\(error)"
            }
        }

        let requestedPosture = arguments.string("fold_posture")
        let requestedAngle = arguments.double("hinge_angle")
        if requestedPosture != nil || requestedAngle != nil {
            if let typeID = entry.deviceTypeIdentifier, model.simulators.displayShapes[typeID] == nil {
                await model.simulators.loadDisplayShape(for: entry)
            }
            guard !SimulatorFold.isDisabled(),
                  model.simulators.foldPanels(for: entry) != nil,
                  let sender = model.simulators.foldSender else {
                if requestedPosture != nil { errors["fold_posture"] = "Foldable controls require a foldable iOS simulator with simulator fold enabled." }
                if requestedAngle != nil { errors["hinge_angle"] = "Foldable controls require a foldable iOS simulator with simulator fold enabled." }
                return Self.settingsResult(deviceID: "ios-sim:\(entry.udid)", applied: applied, errors: errors)
            }
            let address = SimulatorAddress(udid: entry.udid, deviceSetPath: model.simulators.deviceSet?.path)
            let owner = model.registry.owner(of: .apple(entry.udid))

            if let rawPosture = requestedPosture {
                let record = model.simulators.folds.record(of: entry.udid)
                let steps: [SimulatorFoldStep]?
                let heldPose = record.pose ?? .portrait
                switch rawPosture.lowercased() {
                case "closed":
                    steps = SimulatorFold.presetSteps(for: .closed, from: record.angle, held: heldPose)
                case "half_opened":
                    steps = SimulatorFold.presetSteps(for: .halfOpened, from: record.angle, held: heldPose)
                case "opened":
                    steps = SimulatorFold.presetSteps(for: .opened, from: record.angle, held: heldPose)
                case "laptop":
                    steps = SimulatorHeldPosture.laptop.steps(from: record.panel, angle: record.angle)
                case "tent":
                    steps = SimulatorHeldPosture.tent.steps(from: record.panel, angle: record.angle)
                default:
                    steps = nil
                    errors["fold_posture"] = "Invalid fold_posture '\(rawPosture)'."
                }
                if let steps {
                    _ = sender.send(steps, to: address)
                    var panelChanged = false
                    for step in steps {
                        switch step {
                        case .hinge(let deg), .sweep(_, let deg):
                            panelChanged = model.simulators.noteFold(udid: entry.udid, angle: SimulatorFold.sentAngle(deg)) || panelChanged
                        case .pose(let pose):
                            model.simulators.noteFold(udid: entry.udid, pose: pose)
                        case .pause:
                            break
                        }
                    }
                    if panelChanged {
                        owner?.simulatorCanvas.followFold(entry.udid)
                    } else {
                        owner?.simulatorCanvas.settleFoldPose(entry.udid)
                    }
                    applied["fold_posture"] = .string(rawPosture.lowercased())
                }
            }
            if let angle = requestedAngle {
                guard angle.isFinite, (0...180).contains(angle) else {
                    errors["hinge_angle"] = "hinge_angle must be between 0 and 180."
                    return Self.settingsResult(deviceID: "ios-sim:\(entry.udid)", applied: applied, errors: errors)
                }
                let sent = SimulatorFold.sentAngle(angle)
                sender.send(degrees: sent, to: address)
                let changed = model.simulators.noteFold(udid: entry.udid, angle: sent)
                if changed {
                    owner?.simulatorCanvas.followFold(entry.udid)
                }
                applied["hinge_angle"] = .double(sent)
            }
        }

        if arguments["wifi"] != nil { errors["wifi"] = "Network toggles are only supported on Android." }
        if arguments["airplane_mode"] != nil { errors["airplane_mode"] = "Network toggles are only supported on Android." }
        if arguments["mobile_data"] != nil { errors["mobile_data"] = "Network toggles are only supported on Android." }

        let reqLevel = arguments.int("battery_level")
        let reqCharging = arguments.bool("battery_charging")
        if reqLevel != nil || reqCharging != nil {
            let level = reqLevel ?? 100
            guard (0...100).contains(level) else {
                errors["battery_level"] = "battery_level must be between 0 and 100."
                return Self.settingsResult(deviceID: "ios-sim:\(entry.udid)", applied: applied, errors: errors)
            }
            let state: SimulatorBatteryState = (reqCharging ?? false) ? .charging : .discharging
            do {
                try await simctl.overrideStatusBarBattery(udid: entry.udid, level: level, state: state)
                if reqLevel != nil { applied["battery_level"] = .int(Int64(level)) }
                if reqCharging != nil { applied["battery_charging"] = .bool(reqCharging ?? false) }
                applied["battery_note"] = .string("Cosmetic status bar override only on iOS simulators.")
            } catch {
                if reqLevel != nil { errors["battery_level"] = "\(error)" }
                if reqCharging != nil { errors["battery_charging"] = "\(error)" }
            }
        }

        return Self.settingsResult(deviceID: "ios-sim:\(entry.udid)", applied: applied, errors: errors)
    }

    // MARK: Physical iPhone Settings

    private func applyPhysicalIOSSettings(
        entry: ApplePhysicalEntry,
        client: DevicectlPhysicalClient,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        var applied: [String: JSONValue] = [:]
        var errors: [String: String] = [:]

        let capabilities: ApplePhysicalControlsCapabilities
        do {
            capabilities = ApplePhysicalControlsCapabilities(details: try await client.details().value)
        } catch {
            return .error("Could not read capabilities of physical device '\(entry.name)': \(error)")
        }
        let backend = ApplePhysicalControlsBackend(client: client, capabilities: capabilities)

        if let raw = arguments.string("appearance") {
            switch raw.lowercased() {
            case "light", "dark":
                do {
                    try await backend.apply(.appearance(dark: raw.lowercased() == "dark"))
                    applied["appearance"] = .string(raw.lowercased())
                } catch {
                    errors["appearance"] = "\(error)"
                }
            default:
                errors["appearance"] = "Physical iPhone appearance expects 'light' or 'dark'."
            }
        }

        if let raw = arguments.string("orientation") {
            if let (pose, _) = Self.simulatorOrientation(for: raw) {
                do {
                    _ = try await client.setOrientation(pose)
                    if let controlOrientation = PhysicalControlOrientation(rawValue: pose.rawValue),
                       let owner = model.registry.owner(of: .physicalApple(entry.udid)) {
                        owner.physicalControl.noteExternalOrientation(controlOrientation)
                        if let viewSession = owner.physicalLive.session(for: entry.udid),
                           viewSession.viewKind == .nativeLive {
                            await viewSession.noteTurn(to: controlOrientation)
                        }
                    }
                    applied["orientation"] = .string(raw.lowercased())
                } catch {
                    errors["orientation"] = "\(error)"
                }
            } else {
                errors["orientation"] = "Invalid orientation '\(raw)'."
            }
        }

        if let raw = arguments.string("text_size") {
            if let size = Self.simulatorContentSize(forTextSize: raw) {
                do {
                    try await backend.apply(.textSize(size))
                    applied["text_size"] = .string(raw.lowercased())
                } catch {
                    errors["text_size"] = "\(error)"
                }
            } else {
                errors["text_size"] = "Invalid text_size '\(raw)'."
            }
        }

        if let enabled = arguments.bool("reduce_motion") {
            do {
                try await backend.apply(.reduceMotion(enabled))
                applied["reduce_motion"] = .bool(enabled)
            } catch {
                errors["reduce_motion"] = "\(error)"
            }
        }

        if let enabled = arguments.bool("increase_contrast") {
            do {
                try await backend.apply(.increaseContrast(enabled))
                applied["increase_contrast"] = .bool(enabled)
            } catch {
                errors["increase_contrast"] = "\(error)"
            }
        }

        if let enabled = arguments.bool("show_borders") {
            do {
                try await backend.apply(.showBorders(enabled))
                applied["show_borders"] = .bool(enabled)
            } catch {
                errors["show_borders"] = "\(error)"
            }
        }

        let unsupported: [(String, String)] = [
            ("clean_status_bar", "clean_status_bar is not supported on physical iPhones."),
            ("slow_animations", "slow_animations is only supported on iOS simulators."),
            ("fold_posture", "fold_posture is not supported on physical iPhones."),
            ("hinge_angle", "hinge_angle is not supported on physical iPhones."),
            ("wifi", "Network toggles are only supported on Android."),
            ("airplane_mode", "Network toggles are only supported on Android."),
            ("mobile_data", "Network toggles are only supported on Android."),
            ("battery_level", "Battery simulation is not supported on physical iPhones."),
            ("battery_charging", "Battery simulation is not supported on physical iPhones."),
        ]
        for (key, message) in unsupported where arguments[key] != nil {
            errors[key] = message
        }

        return Self.settingsResult(deviceID: "ios-device:\(entry.udid)", applied: applied, errors: errors)
    }

    // MARK: - set_location

    func handleSetLocation(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        let shouldClear = arguments.bool("clear") ?? false
        let lat = arguments.double("latitude")
        let lon = arguments.double("longitude")

        if !shouldClear {
            guard let lat, let lon, lat.isFinite, lon.isFinite,
                  (-90...90).contains(lat), (-180...180).contains(lon) else {
                return .error("set_location requires valid 'latitude' (-90...90) and 'longitude' (-180...180), or clear=true on iOS.")
            }
        }

        switch resolved {
        case .androidStoppedAvd(let card):
            return .error("Android AVD '\(card.name)' is stopped. Boot it first with boot_device.")

        case .androidOnline(let device, _):
            guard device.isEmulator else {
                return .error("GPS location simulation is only supported on Android emulators, iOS simulators, and enabled physical iPhones.")
            }
            guard !shouldClear else {
                return .error("Clearing simulated location is only supported on iOS; on Android emulators pass new latitude and longitude.")
            }
            guard let port = await resolveEmulatorGrpcPort(for: device, model: model) else {
                return .error("Emulator gRPC control port is unavailable for '\(device.serial)'.")
            }
            guard let lat, let lon else { return .error("Missing latitude/longitude.") }
            guard await EmulatorControls.setLocation(port: port, latitude: lat, longitude: lon) else {
                return .error("Failed to set GPS location on emulator '\(device.serial)'.")
            }
            return .json([
                "device_id": .string(resolved.deviceID),
                "latitude": .double(lat),
                "longitude": .double(lon),
            ] as [String: JSONValue])

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            guard let simctl = model.simulators.simctl else {
                return .error("Xcode simulator tools are not available.")
            }
            do {
                if shouldClear {
                    try await simctl.clearLocation(udid: entry.udid)
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "cleared": .bool(true),
                    ] as [String: JSONValue])
                }
                guard let lat, let lon else { return .error("Missing latitude/longitude.") }
                try await simctl.setLocation(udid: entry.udid, latitude: lat, longitude: lon)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "latitude": .double(lat),
                    "longitude": .double(lon),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to update location on '\(entry.name)': \(error)")
            }

        case .iosPhysical(let entry):
            guard entry.canUseClient else {
                return .error("Physical device '\(entry.name)' is \(entry.stateLabel.lowercased()), not ready.")
            }
            guard let client = await model.physicalInventory.client(for: entry.udid) else {
                return .error("Physical device '\(entry.name)' is not currently reachable.")
            }
            do {
                let capabilities = ApplePhysicalControlsCapabilities(details: try await client.details().value)
                let backend = ApplePhysicalControlsBackend(client: client, capabilities: capabilities)
                if shouldClear {
                    try await backend.apply(.clearLocation)
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "cleared": .bool(true),
                    ] as [String: JSONValue])
                }
                guard let lat, let lon else { return .error("Missing latitude/longitude.") }
                try await backend.apply(.location(latitude: lat, longitude: lon))
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "latitude": .double(lat),
                    "longitude": .double(lon),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to update location on '\(entry.name)': \(error)")
            }
        }
    }

    // MARK: - clipboard

    func handleClipboard(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let action = arguments.string("action")?.lowercased(),
              action == "get" || action == "set" else {
            return .error("clipboard requires action 'get' or 'set'.")
        }
        let text = arguments.string("text")
        if action == "set" {
            guard let text else {
                return .error("clipboard action 'set' requires a 'text' string.")
            }
            guard text.utf8.count <= 1_048_576 else {
                return .error("Clipboard text exceeds the 1 MiB limit.")
            }
        }

        switch resolved {
        case .androidStoppedAvd(let card):
            return .error("Android AVD '\(card.name)' is stopped. Boot it first with boot_device.")

        case .androidOnline(let device, _):
            guard device.isOnline else {
                return .error("Android device '\(device.serial)' is \(device.state), not online.")
            }
            if device.isEmulator {
                guard let port = await resolveEmulatorGrpcPort(for: device, model: model) else {
                    return .error("Emulator gRPC control port is unavailable for '\(device.serial)'.")
                }
                if action == "get" {
                    guard let current = await EmulatorControls.clipboard(port: port) else {
                        return .error("Could not read clipboard from emulator '\(device.serial)'.")
                    }
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "action": .string("get"),
                        "text": .string(current),
                    ] as [String: JSONValue])
                } else {
                    guard let text, await EmulatorControls.setClipboard(port: port, text: text) else {
                        return .error("Could not write clipboard on emulator '\(device.serial)'.")
                    }
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "action": .string("set"),
                        "bytes": .int(Int64(text.utf8.count)),
                    ] as [String: JSONValue])
                }
            } else {
                if action == "get" {
                    return .error("Live clipboard reading is not supported on physical Android devices.")
                }
                let owner = model.registry.owner(of: .android(device.serial))
                guard let physicalSession = owner?.mirror.session as? PhysicalMirrorSession,
                      physicalSession.usesControlSocket,
                      let text else {
                    return .error("Setting clipboard on a physical Android phone requires it to be actively mirrored with scrcpy control enabled.")
                }
                physicalSession.setDeviceClipboard(text, paste: false)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "action": .string("set"),
                    "bytes": .int(Int64(text.utf8.count)),
                ] as [String: JSONValue])
            }

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            guard let simctl = model.simulators.simctl else {
                return .error("Xcode simulator tools are not available.")
            }
            do {
                if action == "get" {
                    let current = try await simctl.pasteboard(udid: entry.udid)
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "action": .string("get"),
                        "text": .string(current),
                    ] as [String: JSONValue])
                } else {
                    guard let text else { return .error("Missing text.") }
                    try await simctl.setPasteboard(udid: entry.udid, text: text)
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "action": .string("set"),
                        "bytes": .int(Int64(text.utf8.count)),
                    ] as [String: JSONValue])
                }
            } catch {
                return .error("Clipboard \(action) failed on '\(entry.name)': \(error)")
            }

        case .iosPhysical(let entry):
            guard entry.canUseClient else {
                return .error("Physical device '\(entry.name)' is \(entry.stateLabel.lowercased()), not ready.")
            }
            guard let client = await model.physicalInventory.client(for: entry.udid) else {
                return .error("Physical device '\(entry.name)' is not currently reachable.")
            }
            do {
                let capabilities = ApplePhysicalControlsCapabilities(details: try await client.details().value)
                guard capabilities.lists(.pasteboard) else {
                    return .error("Physical device '\(entry.name)' does not advertise pasteboard support.")
                }
                if action == "get" {
                    let current = try await client.pasteboardText()
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "action": .string("get"),
                        "text": .string(current.text),
                    ] as [String: JSONValue])
                } else {
                    guard let text, !text.isEmpty else {
                        return .error("Physical iPhone clipboard 'set' requires non-empty text.")
                    }
                    try await client.copyToPasteboard(text)
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "action": .string("set"),
                        "bytes": .int(Int64(text.utf8.count)),
                    ] as [String: JSONValue])
                }
            } catch {
                return .error("Clipboard \(action) failed on '\(entry.name)': \(error)")
            }
        }
    }

    // MARK: - simulate_event

    func handleSimulateEvent(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let kind = arguments.string("kind")?.lowercased() else {
            return .error("simulate_event requires 'kind' (push_notification, biometric, memory_warning, or permission).")
        }

        switch kind {
        case "push_notification":
            return await handleSimulatePush(resolved: resolved, arguments: arguments, model: model)
        case "biometric":
            return await handleSimulateBiometric(resolved: resolved, arguments: arguments, model: model)
        case "memory_warning":
            return await handleSimulateMemoryWarning(resolved: resolved, arguments: arguments, model: model)
        case "permission":
            return await handleSimulatePermission(resolved: resolved, arguments: arguments, model: model)
        default:
            return .error("Invalid simulate_event kind '\(kind)'. Expected push_notification, biometric, memory_warning, or permission.")
        }
    }

    private func handleSimulatePush(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard case .iosSimulator(let entry) = resolved else {
            return .error("push_notification simulation is only supported on booted iOS simulators.")
        }
        guard entry.device.isBooted else {
            return .error("iOS simulator '\(entry.name)' is stopped.")
        }
        guard let simctl = model.simulators.simctl else {
            return .error("Xcode simulator tools are not available.")
        }
        guard let appID = arguments.string("app_id"), !appID.isEmpty else {
            return .error("push_notification requires 'app_id' (iOS bundle identifier).")
        }

        let payloadText: String
        if let custom = arguments.object("payload") {
            guard let encoded = try? JSONValue.encodeCompactJSON(JSONValue.object(custom)) else {
                return .error("Could not encode push notification payload.")
            }
            payloadText = encoded
        } else {
            let title = arguments.string("title")
            let subtitle = arguments.string("subtitle")
            let body = arguments.string("body")
            let badge = arguments.int("badge")
            guard title != nil || body != nil || badge != nil else {
                return .error("push_notification requires 'payload' or at least one of 'title', 'body', or 'badge'.")
            }
            var alert: [String: JSONValue] = [:]
            if let title { alert["title"] = .string(title) }
            if let subtitle { alert["subtitle"] = .string(subtitle) }
            if let body { alert["body"] = .string(body) }
            var aps: [String: JSONValue] = ["sound": .string("default")]
            if !alert.isEmpty { aps["alert"] = .object(alert) }
            if let badge { aps["badge"] = .int(Int64(badge)) }
            let root: [String: JSONValue] = ["aps": .object(aps)]
            guard let encoded = try? JSONValue.encodeCompactJSON(JSONValue.object(root)) else {
                return .error("Could not build push notification JSON.")
            }
            payloadText = encoded
        }

        do {
            try SimctlClient.validateBundleIdentifier(appID)
            let payload = try SimulatorPushPayload(payloadText)
            let output = try await simctl.push(udid: entry.udid, bundleIdentifier: appID, payload: payload)
            return .json([
                "device_id": .string(resolved.deviceID),
                "kind": .string("push_notification"),
                "app_id": .string(appID),
                "sent": .bool(true),
                "detail": .string(output.trimmingCharacters(in: .whitespacesAndNewlines)),
            ] as [String: JSONValue])
        } catch {
            return .error("Push notification failed on '\(entry.name)': \(error)")
        }
    }

    private func handleSimulateBiometric(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        let match = arguments.bool("match") ?? true
        let enrolled = arguments.bool("enrolled")

        switch resolved {
        case .androidOnline(let device, _) where device.isEmulator:
            guard match else {
                return .error("Android emulator fingerprint simulation only supports positive touch events (match=true).")
            }
            guard let port = await resolveEmulatorGrpcPort(for: device, model: model) else {
                return .error("Emulator gRPC control port is unavailable for '\(device.serial)'.")
            }
            let touchID = Int32(max(1, min(1000, arguments.int("touch_id") ?? 1)))
            let touched = await EmulatorDeviceControls.sendFingerprint(port: port, touching: true, touchId: touchID)
            try? await Task.sleep(for: .milliseconds(100))
            _ = await EmulatorDeviceControls.sendFingerprint(port: port, touching: false, touchId: touchID)
            guard touched else {
                return .error("Failed to send fingerprint touch to emulator '\(device.serial)'.")
            }
            return .json([
                "device_id": .string(resolved.deviceID),
                "kind": .string("biometric"),
                "touch_id": .int(Int64(touchID)),
                "match": .bool(true),
            ] as [String: JSONValue])

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped.")
            }
            guard let simctl = model.simulators.simctl else {
                return .error("Xcode simulator tools are not available.")
            }
            guard let backend = await makeAppleControlsBackend(
                for: entry,
                simctl: simctl,
                model: model,
                usesDevicectl: true
            ) else {
                return .error("Biometric simulation requires Xcode CoreDevice tooling on default-set simulators.")
            }
            do {
                if let enrolled {
                    try await backend.apply(.biometricsEnrolled(enrolled))
                }
                if arguments["match"] != nil || enrolled == nil {
                    try await backend.apply(.biometricMatch(success: match))
                }
                var payload: [String: JSONValue] = [
                    "device_id": .string(resolved.deviceID),
                    "kind": .string("biometric"),
                    "match": .bool(match),
                ]
                if let enrolled { payload["enrolled"] = .bool(enrolled) }
                return .json(payload)
            } catch {
                return .error("Biometric simulation failed on '\(entry.name)': \(error)")
            }

        default:
            return .error("Biometric simulation is only supported on running Android emulators and booted iOS simulators.")
        }
    }

    private func handleSimulateMemoryWarning(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        switch resolved {
        case .androidStoppedAvd(let card):
            return .error("Android AVD '\(card.name)' is stopped.")

        case .androidOnline(let device, _):
            guard device.isOnline else {
                return .error("Android device '\(device.serial)' is \(device.state), not online.")
            }
            guard let adb = model.adbClient, adb.isResolved else {
                return .error("Android adb is not available.")
            }
            guard let appID = arguments.string("app_id"), !appID.isEmpty else {
                return .error("Android memory_warning requires 'app_id' (target package name).")
            }
            do {
                try AdbClient.validatePackageName(appID)
                try await adb.sendTrimMemory(serial: device.serial, package: appID, level: .runningCritical)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "kind": .string("memory_warning"),
                    "app_id": .string(appID),
                    "level": .string(TrimMemoryLevel.runningCritical.commandToken),
                ] as [String: JSONValue])
            } catch {
                return .error("Memory warning failed for '\(appID)': \(error)")
            }

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped.")
            }
            guard let dataPath = entry.device.dataPath else {
                return .error("Could not locate data directory for simulator '\(entry.name)'.")
            }
            do {
                try SimulatorDebugActions.simulateMemoryWarning(
                    dataDirectory: URL(fileURLWithPath: dataPath, isDirectory: true)
                )
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "kind": .string("memory_warning"),
                    "sent": .bool(true),
                ] as [String: JSONValue])
            } catch {
                return .error("Memory warning failed on '\(entry.name)': \(error)")
            }

        case .iosPhysical:
            return .error("Memory warning simulation is not supported on physical iPhones.")
        }
    }

    private func handleSimulatePermission(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let appID = arguments.string("app_id"), !appID.isEmpty else {
            return .error("permission simulation requires 'app_id'.")
        }
        guard let rawAction = arguments.string("permission_action")?.lowercased(), !rawAction.isEmpty else {
            return .error("permission simulation requires 'permission_action' (grant, revoke, or reset).")
        }
        guard let rawService = arguments.string("permission_service"), !rawService.isEmpty else {
            return .error("permission simulation requires an explicit 'permission_service'.")
        }

        switch resolved {
        case .androidStoppedAvd(let card):
            return .error("Android AVD '\(card.name)' is stopped.")

        case .androidOnline(let device, _):
            guard device.isOnline else {
                return .error("Android device '\(device.serial)' is \(device.state), not online.")
            }
            guard let adb = model.adbClient, adb.isResolved else {
                return .error("Android adb is not available.")
            }
            guard let action = AndroidPermissionAction(rawValue: rawAction) else {
                return .error("Android permission_action expects 'grant' or 'revoke' ('reset' is iOS simulator only).")
            }
            do {
                try await adb.setPermission(
                    serial: device.serial,
                    package: appID,
                    action: action,
                    permission: rawService
                )
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "kind": .string("permission"),
                    "app_id": .string(appID),
                    "action": .string(action.rawValue),
                    "permission": .string(rawService),
                ] as [String: JSONValue])
            } catch {
                return .error("Permission update failed on '\(device.serial)': \(error)")
            }

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped.")
            }
            guard let simctl = model.simulators.simctl else {
                return .error("Xcode simulator tools are not available.")
            }
            guard let action = SimulatorPrivacyAction(rawValue: rawAction) else {
                return .error("Invalid permission_action '\(rawAction)'. Expected grant, revoke, or reset.")
            }
            guard let service = SimulatorPrivacyService(rawValue: rawService.lowercased()) else {
                let valid = SimulatorPrivacyService.allCases.map(\.rawValue).joined(separator: ", ")
                return .error("Invalid iOS simulator permission_service '\(rawService)'. Expected one of: \(valid).")
            }
            do {
                try SimctlClient.validateBundleIdentifier(appID)
                try await simctl.setPrivacy(udid: entry.udid, action, service: service, bundleIdentifier: appID)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "kind": .string("permission"),
                    "app_id": .string(appID),
                    "action": .string(action.rawValue),
                    "service": .string(service.rawValue),
                ] as [String: JSONValue])
            } catch {
                return .error("Permission update failed on '\(entry.name)': \(error)")
            }

        case .iosPhysical:
            return .error("Permission simulation is not supported on physical iPhones.")
        }
    }

    // MARK: - Mapping Helpers

    private static func settingsResult(
        deviceID: String,
        applied: [String: JSONValue],
        errors: [String: String]
    ) -> MCPCallToolResult {
        var payload: [String: JSONValue] = [
            "device_id": .string(deviceID),
            "applied": .object(applied),
        ]
        if !errors.isEmpty {
            payload["errors"] = .object(errors.mapValues(JSONValue.string))
        }
        let allFailed = applied.isEmpty && !errors.isEmpty
        if allFailed {
            let summary = errors.sorted(by: { $0.key < $1.key })
                .map { "\($0.key): \($0.value)" }
                .joined(separator: "; ")
            return .error("Failed to apply device settings on \(deviceID): \(summary)")
        }
        return .json(payload)
    }

    static func androidTurns(forOrientation raw: String) -> Int? {
        switch raw.lowercased() {
        case "portrait": return 0
        case "landscape_left": return 1
        case "portrait_upside_down": return 2
        case "landscape_right": return 3
        default: return nil
        }
    }

    static func simulatorOrientation(for raw: String) -> (SimulatorDevicePose, SimulatorOrientation)? {
        switch raw.lowercased() {
        case "portrait": return (.portrait, .portrait)
        case "landscape_left": return (.landscapeLeft, .landscapeLeft)
        case "landscape_right": return (.landscapeRight, .landscapeRight)
        case "portrait_upside_down": return (.portraitUpsideDown, .portraitUpsideDown)
        default: return nil
        }
    }

    static func simulatorContentSize(forTextSize raw: String) -> SimulatorContentSize? {
        switch raw.lowercased() {
        case "extra_small": return .extraSmall
        case "small": return .small
        case "medium": return .medium
        case "large": return .large
        case "extra_large": return .extraLarge
        case "xxl": return .extraExtraLarge
        case "xxxl": return .extraExtraExtraLarge
        case "a11y_m": return .accessibilityMedium
        case "a11y_l": return .accessibilityLarge
        case "a11y_xl": return .accessibilityExtraLarge
        case "a11y_xxl": return .accessibilityExtraExtraLarge
        case "a11y_xxxl": return .accessibilityExtraExtraExtraLarge
        default: return nil
        }
    }

    static func androidFontScale(forTextSize raw: String) -> Double? {
        switch raw.lowercased() {
        case "extra_small", "small": return FontScaleStep.small.rawValue
        case "medium", "large": return FontScaleStep.standard.rawValue
        case "extra_large": return FontScaleStep.large.rawValue
        case "xxl", "xxxl": return FontScaleStep.largest.rawValue
        case "a11y_m", "a11y_l": return FontScaleStep.percent150.rawValue
        case "a11y_xl", "a11y_xxl": return FontScaleStep.percent180.rawValue
        case "a11y_xxxl": return FontScaleStep.percent200.rawValue
        default: return nil
        }
    }
}
