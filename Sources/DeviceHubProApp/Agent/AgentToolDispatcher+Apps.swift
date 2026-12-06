import DeviceHubProKit
import DeviceHubProMCP
import Foundation

/// Validation helpers for Phase 2 app installation paths and `open_url` schemes.
enum AgentAppValidation {
    private static let globallyBlockedSchemes: Set<String> = [
        "file", "content", "javascript", "data",
    ]
    private static let physicalBlockedSchemes: Set<String> = [
        "tel", "sms", "smsto", "mms", "mmsto", "facetime", "facetime-audio", "intent",
    ]

    enum ValidationError: Error, Equatable, CustomStringConvertible {
        case missingPath
        case nonAbsolutePath(String)
        case pathNotFound(String)
        case unsupportedPackageType(String)
        case invalidURL(String)
        case blockedScheme(String)

        var description: String {
            switch self {
            case .missingPath:
                return "Missing required parameter 'path'."
            case .nonAbsolutePath(let raw):
                return "Install path '\(raw)' must be an absolute local file path starting with '/'."
            case .pathNotFound(let path):
                return "No file or app bundle exists at '\(path)'."
            case .unsupportedPackageType(let detail):
                return detail
            case .invalidURL(let detail):
                return detail
            case .blockedScheme(let scheme):
                return "URL scheme '\(scheme):' is blocked for AI agents."
            }
        }
    }

    static func validateInstallPath(_ raw: String?, platform: String) throws -> URL {
        guard let raw else { throw ValidationError.missingPath }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ValidationError.missingPath }
        guard trimmed.hasPrefix("/"), !trimmed.hasPrefix("-") else {
            throw ValidationError.nonAbsolutePath(trimmed)
        }
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        guard url.path.hasPrefix("/"), !url.path.hasPrefix("-") else {
            throw ValidationError.nonAbsolutePath(trimmed)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw ValidationError.pathNotFound(url.path)
        }

        let ext = url.pathExtension.lowercased()
        if platform == "android" {
            if isDir.boolValue {
                let entries = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
                guard entries.contains(where: { $0.lowercased().hasSuffix(".apk") }) else {
                    throw ValidationError.unsupportedPackageType(
                        "Directory '\(url.lastPathComponent)' contains no .apk files."
                    )
                }
            } else if ext != "apk" && ext != "apks" {
                throw ValidationError.unsupportedPackageType(
                    "Android install expects a .apk file, .apks archive, or split-APK directory (got '.\(ext)')."
                )
            }
        } else {
            if ext == "app" {
                guard isDir.boolValue else {
                    throw ValidationError.unsupportedPackageType("'\(url.lastPathComponent)' is not a .app directory bundle.")
                }
            } else if ext == "ipa" {
                guard !isDir.boolValue else {
                    throw ValidationError.unsupportedPackageType("'\(url.lastPathComponent)' is a directory, not an .ipa file.")
                }
            } else {
                throw ValidationError.unsupportedPackageType(
                    "iOS install expects a .app bundle or .ipa archive (got '.\(ext)')."
                )
            }
        }
        return url
    }

    static func validateOpenURL(_ raw: String?, isPhysical: Bool) throws -> URL {
        guard let raw else {
            throw ValidationError.invalidURL("Missing required parameter 'url'.")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ValidationError.invalidURL("Parameter 'url' must not be empty.")
        }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw ValidationError.invalidURL("URL contains invalid control characters.")
        }
        guard let url = URL(string: trimmed), let rawScheme = url.scheme, !rawScheme.isEmpty else {
            throw ValidationError.invalidURL("URL '\(trimmed)' must include a valid scheme (e.g. https:// or myapp://).")
        }
        let scheme = rawScheme.lowercased()
        if globallyBlockedSchemes.contains(scheme) {
            throw ValidationError.blockedScheme(scheme)
        }
        if isPhysical && physicalBlockedSchemes.contains(scheme) {
            throw ValidationError.blockedScheme(scheme)
        }
        return url
    }
}

// MARK: - Phase 2 App Lifecycle & Deep Link Handlers

extension AgentToolDispatcher {
    func handleInstallApp(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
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
            let packageURL: URL
            do {
                packageURL = try AgentAppValidation.validateInstallPath(arguments.string("path"), platform: "android")
            } catch {
                return .error("\(error)")
            }
            let options = AdbClient.InstallOptions(
                replaceExisting: arguments.bool("replace") ?? true,
                allowTestPackages: true,
                allowDowngrade: arguments.bool("allow_downgrade") ?? false
            )
            do {
                try await adb.install(serial: device.serial, apkURL: packageURL, options: options)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "installed_path": .string(packageURL.path),
                    "replace": .bool(options.replaceExisting),
                    "allow_downgrade": .bool(options.allowDowngrade),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to install '\(packageURL.lastPathComponent)': \(error)")
            }

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            guard let simctl = model.simulators.simctl else {
                return .error("Xcode simulator tools are not available.")
            }
            let inputURL: URL
            do {
                inputURL = try AgentAppValidation.validateInstallPath(arguments.string("path"), platform: "ios")
            } catch {
                return .error("\(error)")
            }
            var tempExtractDir: URL?
            defer {
                if let tempExtractDir { try? FileManager.default.removeItem(at: tempExtractDir) }
            }
            do {
                let appURL: URL
                if inputURL.pathExtension.lowercased() == "ipa" {
                    let temp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("dhp-agent-ipa-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                    tempExtractDir = temp
                    appURL = try await SimulatorAppArchive.extract(inputURL, into: temp)
                } else {
                    appURL = inputURL
                }
                let plistURL = appURL.appendingPathComponent("Info.plist")
                let bundle = (try? Data(contentsOf: plistURL)).flatMap(SimulatorAppBundle.parse(infoPlist:))
                if let build = bundle?.build, !build.isSimulator {
                    return .error("'\(appURL.lastPathComponent)' is a physical device build (\(build.platform.rawValue)), not a simulator build.")
                }
                try await simctl.install(udid: entry.udid, app: appURL)
                var payload: [String: JSONValue] = [
                    "device_id": .string(resolved.deviceID),
                    "installed_path": .string(inputURL.path),
                ]
                if let bundleID = bundle?.bundleIdentifier {
                    payload["app_id"] = .string(bundleID)
                }
                return .json(payload)
            } catch {
                return .error("Failed to install '\(inputURL.lastPathComponent)' on simulator '\(entry.name)': \(error)")
            }

        case .iosPhysical(let entry):
            guard entry.canUseClient else {
                return .error("Physical device '\(entry.name)' is \(entry.stateLabel.lowercased()), not ready.")
            }
            let inputURL: URL
            do {
                inputURL = try AgentAppValidation.validateInstallPath(arguments.string("path"), platform: "ios")
            } catch {
                return .error("\(error)")
            }
            guard let client = await model.physicalInventory.client(for: entry.udid) else {
                return .error("Physical device '\(entry.name)' is not currently reachable.")
            }
            var tempExtractDir: URL?
            defer {
                if let tempExtractDir { try? FileManager.default.removeItem(at: tempExtractDir) }
            }
            do {
                let appURL: URL
                if inputURL.pathExtension.lowercased() == "ipa" {
                    let temp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("dhp-agent-ipa-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                    tempExtractDir = temp
                    appURL = try await SimulatorAppArchive.extract(inputURL, into: temp)
                } else {
                    appURL = inputURL
                }
                let plistURL = appURL.appendingPathComponent("Info.plist")
                let bundle = (try? Data(contentsOf: plistURL)).flatMap(SimulatorAppBundle.parse(infoPlist:))
                if let build = bundle?.build, build.isSimulator {
                    return .error("'\(appURL.lastPathComponent)' is a simulator build and cannot be installed on physical device '\(entry.name)'.")
                }
                let installed = try await client.installApp(at: appURL).value
                var payload: [String: JSONValue] = [
                    "device_id": .string(resolved.deviceID),
                    "installed_path": .string(inputURL.path),
                ]
                if let bundleID = installed.installedApplications.first?.bundleID ?? bundle?.bundleIdentifier {
                    payload["app_id"] = .string(bundleID)
                    model.registry.owner(of: .physicalApple(entry.udid))?
                        .physicalControl.invalidateRunnerCandidates(prioritizing: bundleID)
                } else {
                    model.registry.owner(of: .physicalApple(entry.udid))?
                        .physicalControl.invalidateRunnerCandidates(prioritizing: nil)
                }
                return .json(payload)
            } catch {
                return .error("Failed to install '\(inputURL.lastPathComponent)' on '\(entry.name)': \(error)")
            }
        }
    }

    func handleUninstallApp(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let appID = arguments.string("app_id"), !appID.isEmpty else {
            return .error("uninstall_app requires a non-empty 'app_id'.")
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
            do {
                try AdbClient.validatePackageName(appID)
                try await adb.uninstallApp(serial: device.serial, package: appID)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "uninstalled": .bool(true),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to uninstall '\(appID)': \(error)")
            }

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            guard let simctl = model.simulators.simctl else {
                return .error("Xcode simulator tools are not available.")
            }
            do {
                try SimctlClient.validateBundleIdentifier(appID)
                try await simctl.uninstall(udid: entry.udid, bundleIdentifier: appID)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "uninstalled": .bool(true),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to uninstall '\(appID)' from '\(entry.name)': \(error)")
            }

        case .iosPhysical(let entry):
            guard entry.canUseClient else {
                return .error("Physical device '\(entry.name)' is \(entry.stateLabel.lowercased()), not ready.")
            }
            guard let client = await model.physicalInventory.client(for: entry.udid) else {
                return .error("Physical device '\(entry.name)' is not currently reachable.")
            }
            do {
                try SimctlClient.validateBundleIdentifier(appID)
                _ = try await client.uninstallApp(bundleID: appID)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "uninstalled": .bool(true),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to uninstall '\(appID)' from '\(entry.name)': \(error)")
            }
        }
    }

    func handleLaunchApp(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let appID = arguments.string("app_id"), !appID.isEmpty else {
            return .error("launch_app requires a non-empty 'app_id'.")
        }
        let terminateRunning = arguments.bool("terminate_running") ?? false
        let launchArgs = arguments.stringArray("arguments") ?? []
        if arguments["arguments"] != nil && arguments.stringArray("arguments") == nil {
            return .error("'arguments' must be an array of strings.")
        }
        var envVars: [SimulatorLaunchOptions.Variable] = []
        if let rawEnv = arguments["environment"] {
            guard let envObj = rawEnv.objectValue else {
                return .error("'environment' must be an object mapping string keys to string values.")
            }
            for key in envObj.keys.sorted() {
                guard let val = envObj[key]?.stringValue else {
                    return .error("Environment variable '\(key)' must have a string value.")
                }
                envVars.append(SimulatorLaunchOptions.Variable(key: key, value: val))
            }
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
            if !launchArgs.isEmpty || !envVars.isEmpty {
                return .error("launch_app arguments and environment variables are only supported on iOS.")
            }
            do {
                try AdbClient.validatePackageName(appID)
                if terminateRunning {
                    try? await adb.forceStop(serial: device.serial, package: appID)
                }
                try await adb.launchApp(serial: device.serial, package: appID)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "launched": .bool(true),
                    "terminated_existing": .bool(terminateRunning),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to launch '\(appID)': \(error)")
            }

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            guard let simctl = model.simulators.simctl else {
                return .error("Xcode simulator tools are not available.")
            }
            do {
                try SimctlClient.validateBundleIdentifier(appID)
                let pid: Int
                if !launchArgs.isEmpty || !envVars.isEmpty {
                    let options = SimulatorLaunchOptions(
                        arguments: launchArgs,
                        environment: envVars,
                        waitForDebugger: false,
                        terminateRunning: terminateRunning
                    )
                    pid = try await simctl.launch(udid: entry.udid, bundleIdentifier: appID, options: options)
                } else {
                    pid = try await simctl.launch(
                        udid: entry.udid,
                        bundleIdentifier: appID,
                        terminateRunning: terminateRunning
                    )
                }
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "launched": .bool(true),
                    "pid": .int(Int64(pid)),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to launch '\(appID)' on '\(entry.name)': \(error)")
            }

        case .iosPhysical(let entry):
            guard entry.canUseClient else {
                return .error("Physical device '\(entry.name)' is \(entry.stateLabel.lowercased()), not ready.")
            }
            if !envVars.isEmpty {
                return .error("Custom launch environment variables are not supported on physical iPhones.")
            }
            if let badArg = launchArgs.first(where: { $0.hasPrefix("-") }) {
                return .error("Launch argument '\(badArg)' starting with '-' is refused on physical iPhones.")
            }
            guard let client = await model.physicalInventory.client(for: entry.udid) else {
                return .error("Physical device '\(entry.name)' is not currently reachable.")
            }
            do {
                try SimctlClient.validateBundleIdentifier(appID)
                let launched = try await client.launchApp(
                    bundleID: appID,
                    terminateExisting: terminateRunning,
                    arguments: launchArgs
                ).value
                model.registry.owner(of: .physicalApple(entry.udid))?
                    .physicalControl.invalidateRunnerCandidates(prioritizing: appID)
                var payload: [String: JSONValue] = [
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "launched": .bool(true),
                ]
                if launched.processIdentifier > 0 {
                    payload["pid"] = .int(Int64(launched.processIdentifier))
                }
                return .json(payload)
            } catch {
                return .error("Failed to launch '\(appID)' on '\(entry.name)': \(error)")
            }
        }
    }

    func handleTerminateApp(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let appID = arguments.string("app_id"), !appID.isEmpty else {
            return .error("terminate_app requires a non-empty 'app_id'.")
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
            do {
                try AdbClient.validatePackageName(appID)
                try await adb.forceStop(serial: device.serial, package: appID)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "terminated": .bool(true),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to stop '\(appID)': \(error)")
            }

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped.")
            }
            guard let simctl = model.simulators.simctl else {
                return .error("Xcode simulator tools are not available.")
            }
            do {
                try SimctlClient.validateBundleIdentifier(appID)
                try await simctl.terminate(udid: entry.udid, bundleIdentifier: appID)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "terminated": .bool(true),
                ] as [String: JSONValue])
            } catch let failure as SimctlFailure where failure.kind == .notFound {
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "terminated": .bool(false),
                    "note": .string("App was not running."),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to terminate '\(appID)' on '\(entry.name)': \(error)")
            }

        case .iosPhysical(let entry):
            guard entry.canUseClient else {
                return .error("Physical device '\(entry.name)' is \(entry.stateLabel.lowercased()), not ready.")
            }
            guard let client = await model.physicalInventory.client(for: entry.udid) else {
                return .error("Physical device '\(entry.name)' is not currently reachable.")
            }
            do {
                try SimctlClient.validateBundleIdentifier(appID)
                let apps = try await client.apps(includeAll: true).value.apps
                guard let matched = apps.first(where: { $0.bundleIdentifier == appID }) else {
                    return .error("App '\(appID)' is not installed on '\(entry.name)'.")
                }
                let physicalApp = PhysicalApp(matched)
                let processes = try await client.processes().value.runningProcesses
                let pids = PhysicalApp.pids(of: physicalApp, in: processes)
                guard !pids.isEmpty else {
                    return .json([
                        "device_id": .string(resolved.deviceID),
                        "app_id": .string(appID),
                        "terminated": .bool(false),
                        "note": .string("App was not running."),
                    ] as [String: JSONValue])
                }
                var terminatedPIDs: [Int64] = []
                for pid in pids {
                    do {
                        _ = try await client.terminate(pid: pid)
                        terminatedPIDs.append(Int64(pid))
                    } catch {
                        // Process may have exited between listing and signal.
                        let message = "\(error)"
                        if message.range(of: "failedToSendSignal", options: .caseInsensitive) != nil
                            || message.range(of: "No such process", options: .caseInsensitive) != nil {
                            continue
                        }
                        throw error
                    }
                }
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "terminated": .bool(!terminatedPIDs.isEmpty),
                    "pids": .array(terminatedPIDs.map(JSONValue.int)),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to terminate '\(appID)' on '\(entry.name)': \(error)")
            }
        }
    }

    func handleClearAppData(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        guard let appID = arguments.string("app_id"), !appID.isEmpty else {
            return .error("clear_app_data requires a non-empty 'app_id'.")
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
            do {
                try AdbClient.validatePackageName(appID)
                try await adb.clearData(serial: device.serial, package: appID)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "app_id": .string(appID),
                    "cleared": .bool(true),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to clear data for '\(appID)': \(error)")
            }

        case .iosSimulator, .iosPhysical:
            return .error("clear_app_data is only supported on Android (on iOS, uninstall and reinstall the app).")
        }
    }

    func handleOpenURL(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        let isPhysical: Bool
        switch resolved {
        case .androidOnline(let device, _): isPhysical = !device.isEmulator
        case .iosPhysical: isPhysical = true
        case .androidStoppedAvd, .iosSimulator: isPhysical = false
        }

        let validatedURL: URL
        do {
            validatedURL = try AgentAppValidation.validateOpenURL(arguments.string("url"), isPhysical: isPhysical)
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
            let targetPackage = arguments.string("app_id")
            let browsable = arguments.bool("browsable") ?? true
            let apiLevel = model.inventory.deviceInfos[device.serial].flatMap { Int($0.apiLevel) }
            do {
                if let targetPackage { try AdbClient.validatePackageName(targetPackage) }
                let request = try LinkRequest(
                    validatedURL.absoluteString,
                    browsable: browsable,
                    package: targetPackage,
                    apiLevel: apiLevel
                )
                let launch = try await adb.openLink(serial: device.serial, request, apiLevel: apiLevel)
                var payload: [String: JSONValue] = [
                    "device_id": .string(resolved.deviceID),
                    "url": .string(validatedURL.absoluteString),
                    "outcome": .string(String(describing: launch.outcome)),
                ]
                if let activity = launch.activity {
                    payload["activity"] = .string(activity.description)
                }
                return .json(payload)
            } catch {
                return .error("Failed to open URL on '\(device.serial)': \(error)")
            }

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                return .error("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            guard let simctl = model.simulators.simctl else {
                return .error("Xcode simulator tools are not available.")
            }
            do {
                let checkedURL = try SimctlClient.readLink(validatedURL.absoluteString).get()
                try await simctl.openURL(udid: entry.udid, url: checkedURL)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "url": .string(checkedURL.absoluteString),
                    "opened": .bool(true),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to open URL on '\(entry.name)': \(error)")
            }

        case .iosPhysical(let entry):
            guard entry.canUseClient else {
                return .error("Physical device '\(entry.name)' is \(entry.stateLabel.lowercased()), not ready.")
            }
            guard let client = await model.physicalInventory.client(for: entry.udid) else {
                return .error("Physical device '\(entry.name)' is not currently reachable.")
            }
            do {
                _ = try await client.openURL(validatedURL)
                return .json([
                    "device_id": .string(resolved.deviceID),
                    "url": .string(validatedURL.absoluteString),
                    "opened": .bool(true),
                ] as [String: JSONValue])
            } catch {
                return .error("Failed to open URL on '\(entry.name)': \(error)")
            }
        }
    }
}
