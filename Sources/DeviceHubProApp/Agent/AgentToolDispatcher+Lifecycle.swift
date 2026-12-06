import DeviceHubProKit
import DeviceHubProMCP
import Foundation

// MARK: - Phase 2 Device Lifecycle Handlers (Virtual Devices Only)

extension AgentToolDispatcher {
    func handleBootDevice(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        let coldBoot = arguments.bool("cold_boot") ?? false
        let waitUntilReady = arguments.bool("wait_until_ready") ?? true

        switch resolved {
        case .androidOnline(let device, let avdName):
            guard device.isEmulator else {
                return .error("boot_device only applies to virtual devices (Android AVDs and iOS simulators), not physical phones.")
            }
            var payload: [String: JSONValue] = [
                "device_id": .string("android:\(device.serial)"),
                "state": .string("running"),
                "already_running": .bool(true),
            ]
            if let avdName { payload["avd_name"] = .string(avdName) }
            return .json(payload)

        case .androidStoppedAvd(let card):
            guard let manager = model.emulatorManager else {
                return .error("Android emulator binary is not configured or unavailable.")
            }
            guard let adb = model.adbClient, adb.isResolved else {
                return .error("Android adb is not available.")
            }
            guard model.boot.claim(card.name) else {
                return .error("Android AVD '\(card.name)' is already starting.")
            }

            if !waitUntilReady {
                let avdName = card.name
                Task { @MainActor in
                    defer { model.boot.finish(avdName) }
                    _ = await model.boot.bootEmulator(
                        avd: avdName,
                        coldBoot: coldBoot,
                        manager: manager,
                        adbClient: adb,
                        launched: { model.boot.markBooting(avdName) },
                        progress: { _ in }
                    )
                    model.boot.markBooted(avdName)
                    await model.refreshAndroid()
                }
                return .json([
                    "device_id": .string("android-avd:\(card.name)"),
                    "avd_name": .string(card.name),
                    "state": .string("booting"),
                    "already_running": .bool(false),
                ] as [String: JSONValue])
            }

            defer { model.boot.finish(card.name) }
            let outcome = await model.boot.bootEmulator(
                avd: card.name,
                coldBoot: coldBoot,
                manager: manager,
                adbClient: adb,
                launched: { model.boot.markBooting(card.name) },
                progress: { _ in }
            )
            switch outcome {
            case .booted(let serial, let port):
                model.boot.markBooted(card.name)
                await model.refreshAndroid()
                return .json([
                    "device_id": .string("android:\(serial)"),
                    "avd_name": .string(card.name),
                    "grpc_port": .int(Int64(port)),
                    "state": .string("running"),
                    "already_running": .bool(false),
                ] as [String: JSONValue])
            case .stoppedByUser:
                return .error("Boot of '\(card.name)' was cancelled or stopped before completion.")
            case .failed(let message, let details):
                let full = details.map { "\(message)\n\($0)" } ?? message
                return .error("Failed to boot '\(card.name)': \(full)")
            }

        case .iosSimulator(let entry):
            if entry.device.isBooted {
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "name": .string(entry.name),
                    "state": .string("running"),
                    "already_running": .bool(true),
                ] as [String: JSONValue])
            }
            guard entry.isAvailable else {
                return .error("iOS simulator '\(entry.name)' is not available for booting.")
            }
            if !waitUntilReady {
                guard let simctl = model.simulators.simctl else {
                    return .error("Xcode simulator tools are not available.")
                }
                let tz = model.preferences.simulatorTimeZones[entry.udid]
                do {
                    try await simctl.boot(udid: entry.udid, timeZone: tz)
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "name": .string(entry.name),
                        "state": .string("booting"),
                        "already_running": .bool(false),
                    ] as [String: JSONValue])
                } catch {
                    return .error("Failed to start iOS simulator '\(entry.name)': \(error)")
                }
            }

            let ready = await model.simulatorLifecycle.boot(entry.udid)
            guard ready else {
                if Task.isCancelled {
                    return .error("Boot of iOS simulator '\(entry.name)' was cancelled.")
                }
                return .error("iOS simulator '\(entry.name)' failed to finish booting.")
            }
            return .json([
                "device_id": .string(resolved.deviceID),
                "name": .string(entry.name),
                "state": .string("running"),
                "already_running": .bool(false),
            ] as [String: JSONValue])

        case .iosPhysical:
            return .error("boot_device only applies to virtual devices (Android AVDs and iOS simulators), not physical iPhones.")
        }
    }

    func handleShutdownDevice(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        switch resolved {
        case .androidStoppedAvd(let card):
            return .json([
                "device_id": .string(resolved.deviceID),
                "avd_name": .string(card.name),
                "state": .string("stopped"),
                "already_stopped": .bool(true),
            ] as [String: JSONValue])

        case .androidOnline(let device, let avdName):
            guard device.isEmulator else {
                return .error("shutdown_device only applies to virtual devices (Android emulators and iOS simulators), not physical phones.")
            }
            var resolvedAvd = avdName
            if resolvedAvd == nil {
                resolvedAvd = await model.inventory.avdName(of: device)
            }
            if resolvedAvd == nil, let adb = model.adbClient, adb.isResolved {
                resolvedAvd = try? await adb.avdName(serial: device.serial)
            }
            guard let targetAvd = resolvedAvd, !targetAvd.isEmpty else {
                return .error("Could not resolve AVD name for running emulator '\(device.serial)' to shut it down safely.")
            }
            do {
                let outcome = try await model.stopEmulatorForAgent(avd: targetAvd, serialHint: device.serial)
                switch outcome {
                case .notRunning:
                    return .json([
                        "device_id": .string("android-avd:\(targetAvd)"),
                        "avd_name": .string(targetAvd),
                        "state": .string("stopped"),
                        "already_stopped": .bool(true),
                    ] as [String: JSONValue])
                case .stopped(let gracefully):
                    return .json([
                        "device_id": .string("android-avd:\(targetAvd)"),
                        "avd_name": .string(targetAvd),
                        "state": .string("stopped"),
                        "graceful": .bool(gracefully),
                        "already_stopped": .bool(false),
                    ] as [String: JSONValue])
                }
            } catch {
                return .error("Failed to shut down '\(targetAvd)': \(error)")
            }

        case .iosSimulator(let entry):
            if !entry.device.isBooted {
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "name": .string(entry.name),
                    "state": .string("stopped"),
                    "already_stopped": .bool(true),
                ] as [String: JSONValue])
            }
            let ok = await model.simulatorLifecycle.shutDown(entry.udid)
            guard ok else {
                return .error("Failed to shut down iOS simulator '\(entry.name)'.")
            }
            return .json([
                "device_id": .string(resolved.deviceID),
                "name": .string(entry.name),
                "state": .string("stopped"),
                "already_stopped": .bool(false),
            ] as [String: JSONValue])

        case .iosPhysical:
            return .error("shutdown_device only applies to virtual devices (Android emulators and iOS simulators), not physical iPhones.")
        }
    }
}
