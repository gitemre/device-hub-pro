import CoreGraphics
import DeviceHubProKit
import DeviceHubProMCP
import Foundation

/// Dispatches Phase 1 (read-only "See") and Phase 2 ("Act") MCP & CLI tool
/// calls against `AppModel` and `WorkspaceRegistry`, respecting all opt-in,
/// control-permission, concurrency, and privacy gates.
@MainActor
final class AgentToolDispatcher {
    nonisolated private static let maxScreenshotBase64Bytes = 4_500_000
    nonisolated private static let maxCrashExcerptBytes = 8 * 1024
    nonisolated private static let maxPhysicalCrashReadBytes = 512 * 1024
    nonisolated private static let maxConcurrentHeavyCalls = 4
    nonisolated private static let maxConcurrentLifecycleCalls = 2

    private weak var model: AppModel?
    private let crashScanner = SimulatorCrashReportScanner()
    private let replayBaseDirectory: URL
    let heavyGate = AsyncConcurrencyGate(limit: maxConcurrentHeavyCalls)
    let lifecycleGate = AsyncConcurrencyGate(limit: maxConcurrentLifecycleCalls)
    private var deviceGates: [String: AsyncConcurrencyGate] = [:]
    /// Per-device serialization for UI tree dumps (prevents Android
    /// `UiAutomationService` singleton collisions and redundant overlapping AX
    /// walks). Always acquired strictly inside `heavyGate` (lock order:
    /// `deviceGates` → `heavyGate` → `uiTreeGates`), and never held across
    /// `wait_for_element` / `tap_element` poll sleeps.
    private var uiTreeGates: [String: AsyncConcurrencyGate] = [:]
    private var inFlightDoctor: Task<MCPCallToolResult, Never>?

    init(
        model: AppModel,
        replayBaseDirectory: URL? = nil
    ) {
        self.model = model
        self.replayBaseDirectory = replayBaseDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent("DeviceHubPro/agent-replays", isDirectory: true)
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("DeviceHubPro-agent-replays", isDirectory: true)
    }

    func dispatch(name: String, arguments: [String: JSONValue]) async -> MCPCallToolResult {
        guard let model else {
            return .error("Device Hub Pro is shutting down.")
        }
        guard let tool = AgentToolName(rawValue: name) else {
            return .error("Unknown tool '\(name)'.")
        }

        if tool.requiresControlPermission {
            guard model.preferences.mcpAllowControlActions else {
                return .error(
                    "Device control is turned off for AI agents. Enable Settings ▸ AI Agents (MCP & CLI) ▸ Allow AI agents to control devices."
                )
            }
        }

        switch tool {
        // Phase 1 — See
        case .doctor:
            return await handleDoctor(model: model)
        case .listDevices:
            return await handleListDevices(arguments: arguments, model: model)
        case .getDeviceInfo:
            return await handleGetDeviceInfo(arguments: arguments, model: model)
        case .screenshot:
            return await runWithGate(heavyGate) {
                await self.handleScreenshot(arguments: arguments, model: model)
            }
        case .listApps:
            return await runWithGate(heavyGate) {
                await self.handleListApps(arguments: arguments, model: model)
            }
        case .getLogs:
            return await runWithGate(heavyGate) {
                await self.handleGetLogs(arguments: arguments, model: model)
            }
        case .getCrashReports:
            return await runWithGate(heavyGate) {
                await self.handleGetCrashReports(arguments: arguments, model: model)
            }
        case .saveReplay:
            return await runWithGate(heavyGate) {
                await self.handleSaveReplay(arguments: arguments, model: model)
            }

        // Phase 2 — Input & Interaction (serialized per device)
        case .tap:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleTap(resolved: resolved, arguments: arguments, model: model)
            }
        case .swipe:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleSwipe(resolved: resolved, arguments: arguments, model: model)
            }
        case .typeText:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleTypeText(resolved: resolved, arguments: arguments, model: model)
            }
        case .pressButton:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handlePressButton(resolved: resolved, arguments: arguments, model: model)
            }

        // Phase 2 — App Lifecycle & Deep Links
        case .installApp:
            return await runWithGate(lifecycleGate) {
                await self.runSerializedForDevice(arguments: arguments, model: model) { resolved in
                    await self.handleInstallApp(resolved: resolved, arguments: arguments, model: model)
                }
            }
        case .uninstallApp:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleUninstallApp(resolved: resolved, arguments: arguments, model: model)
            }
        case .launchApp:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleLaunchApp(resolved: resolved, arguments: arguments, model: model)
            }
        case .terminateApp:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleTerminateApp(resolved: resolved, arguments: arguments, model: model)
            }
        case .clearAppData:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleClearAppData(resolved: resolved, arguments: arguments, model: model)
            }
        case .openURL:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleOpenURL(resolved: resolved, arguments: arguments, model: model)
            }

        // Phase 2 — Device Lifecycle (separate lifecycleGate so boots never starve reads)
        case .bootDevice:
            return await runWithGate(lifecycleGate) {
                await self.runSerializedForDevice(arguments: arguments, model: model) { resolved in
                    await self.handleBootDevice(resolved: resolved, arguments: arguments, model: model)
                }
            }
        case .shutdownDevice:
            return await runWithGate(lifecycleGate) {
                await self.runSerializedForDevice(arguments: arguments, model: model) { resolved in
                    await self.handleShutdownDevice(resolved: resolved, arguments: arguments, model: model)
                }
            }

        // Phase 2 — Device Controls & Environment Simulation
        case .setDeviceSettings:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleSetDeviceSettings(resolved: resolved, arguments: arguments, model: model)
            }
        case .setLocation:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleSetLocation(resolved: resolved, arguments: arguments, model: model)
            }
        case .clipboard:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleClipboard(resolved: resolved, arguments: arguments, model: model)
            }
        case .simulateEvent:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleSimulateEvent(resolved: resolved, arguments: arguments, model: model)
            }

        // Phase 3 — Inspect & Target (UI Tree & Semantic Element Targeting)
        case .getUITree:
            return await handleGetUITree(arguments: arguments, model: model)
        case .tapElement:
            return await runSerializedForDevice(arguments: arguments, model: model) { resolved in
                await self.handleTapElement(resolved: resolved, arguments: arguments, model: model)
            }
        case .waitForElement:
            return await handleWaitForElement(arguments: arguments, model: model)
        }
    }

    // MARK: - Shared Concurrency & Resolution Helpers

    /// Acquires `heavyGate` then per-device `uiTreeGates[deviceID]` strictly in
    /// order (`deviceGates` → `heavyGate` → `uiTreeGates`), ensuring single-flight
    /// UI tree dumps per device without holding locks across poll sleeps.
    func runUITreeDump<T>(
        deviceID: String,
        operation: () async throws -> T
    ) async throws -> T {
        try await heavyGate.withPermit {
            let gate: AsyncConcurrencyGate
            if let existing = self.uiTreeGates[deviceID] {
                gate = existing
            } else {
                let created = AsyncConcurrencyGate(limit: 1)
                self.uiTreeGates[deviceID] = created
                gate = created
            }
            defer {
                if gate.isIdle {
                    self.uiTreeGates[deviceID] = nil
                }
            }
            return try await gate.withPermit(operation)
        }
    }

    func isSimulatorAccessibilityAvailable(
        in model: AppModel,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !SimulatorAccessibility.isDisabled(environment: environment)
            && model.simulators.bridgeVerdict().allowsBridge
            && !model.simulators.bridgeIsStale()
            && model.simulators.bridge != nil
    }

    func runWithGate(
        _ gate: AsyncConcurrencyGate,
        operation: () async -> MCPCallToolResult
    ) async -> MCPCallToolResult {
        do {
            return try await gate.withPermit(operation)
        } catch is CancellationError {
            return .error("Request was cancelled.")
        } catch {
            return .error("\(error)")
        }
    }

    func runSerializedForDevice(
        arguments: [String: JSONValue],
        model: AppModel,
        operation: (ResolvedAgentDevice) async -> MCPCallToolResult
    ) async -> MCPCallToolResult {
        let parsed: AgentDeviceID
        let initialResolved: ResolvedAgentDevice
        do {
            parsed = try AgentDeviceID.parse(arguments.string("device_id"))
            initialResolved = try AgentTargetResolver.resolve(parsed, in: model)
        } catch {
            return .error("\(error)")
        }

        let gateKey = initialResolved.deviceID
        let gate: AsyncConcurrencyGate
        if let existing = deviceGates[gateKey] {
            gate = existing
        } else {
            let created = AsyncConcurrencyGate(limit: 1)
            deviceGates[gateKey] = created
            gate = created
        }

        let result = await runWithGate(gate) {
            // Re-resolve after acquiring the per-device lock in case a preceding
            // boot/shutdown changed the device's state.
            let fresh: ResolvedAgentDevice
            do {
                fresh = try AgentTargetResolver.resolve(parsed, in: model)
            } catch {
                return .error("\(error)")
            }
            return await operation(fresh)
        }

        if gate.isIdle {
            deviceGates[gateKey] = nil
        }
        return result
    }

    func resolveEmulatorGrpcPort(for device: AndroidDevice, model: AppModel) async -> Int? {
        guard device.isEmulator else { return nil }
        if case .success(let port) = await model.grpcPorts.resolveGrpcPort(for: device) {
            return port
        }
        return nil
    }

    func makeAppleControlsBackend(
        for entry: SimulatorEntry,
        simctl: SimctlClient,
        model: AppModel,
        usesDevicectl: Bool
    ) async -> AppleControlsBackend? {
        var devicectl: DevicectlClient?
        var dataDirectory: URL?
        if let path = entry.device.dataPath {
            dataDirectory = URL(fileURLWithPath: path, isDirectory: true)
        }
        if usesDevicectl {
            if !model.simulators.devicectlReady {
                _ = await model.simulators.probeDevicectlIfNeeded(udid: entry.udid)
            }
            if model.simulators.devicectlReady, let toolchain = model.simulators.toolchain {
                devicectl = try? toolchain.makeDevicectlClient(for: entry.device)
            }
        }
        return try? AppleControlsBackend(
            udid: entry.udid,
            simctl: simctl,
            devicectl: devicectl,
            dataDirectory: dataDirectory
        )
    }

    func androidLogicalDisplaySize(
        device: AndroidDevice,
        model: AppModel,
        fallbackWidth: Int? = nil,
        fallbackHeight: Int? = nil
    ) async -> (width: Int, height: Int)? {
        if let adb = model.adbClient, adb.isResolved,
           let natural = await adb.naturalDisplaySize(serial: device.serial) {
            let rotation = await adb.displayRotation(serial: device.serial) ?? 0
            let swaps = (rotation % 2) != 0
            return swaps ? (natural.height, natural.width) : natural
        }
        if let fallbackWidth, let fallbackHeight, fallbackWidth > 0, fallbackHeight > 0 {
            return (fallbackWidth, fallbackHeight)
        }
        return nil
    }

    // MARK: - 1. doctor

    private func handleDoctor(model: AppModel) async -> MCPCallToolResult {
        if let running = inFlightDoctor {
            return await running.value
        }
        let task = Task { @MainActor [weak self, weak model] () -> MCPCallToolResult in
            guard let self, let model else { return .error("Device Hub Pro is shutting down.") }
            return await self.collectDoctorReport(model: model)
        }
        inFlightDoctor = task
        let result = await task.value
        inFlightDoctor = nil
        return result
    }

    private func collectDoctorReport(model: AppModel) async -> MCPCallToolResult {
        let inputs = model.problemReportInputs()
        var appState = model.problemReportState()
        let allowPhysical = model.preferences.mcpAllowPhysicalDevices

        // Respect mcpAllowPhysicalDevices strictly: hide physical devices and
        // physical counts from doctor output when disallowed.
        if !allowPhysical {
            appState.devices = appState.devices.filter(\.isEmulator)
            appState.androidVersions = [:]
            appState.preferences.showPhysicalAppleDevices = false
            appState.preferences.enabledPhysicalDeviceCount = 0
        }

        let problemStore = model.services.environment.recentProblems
        let prepared = await ProblemReportBuilder.prepare(
            inputs: inputs,
            appState: appState,
            subject: nil,
            recentProblems: problemStore.entries(),
            recentIdentifiers: problemStore.identifiers()
        )

        struct FindingDTO: Encodable {
            let id: String
            let confidence: String
            let title: String
            let explanation: String
            let fix: String
        }
        struct ClientDTO: Encodable {
            let name: String
            let version: String
            let mode: String
        }
        struct MCPStatusDTO: Encodable {
            let listening: Bool
            let socket_path: String?
            let allow_control_actions: Bool
            let allow_physical_devices: Bool
            let connected_clients: [ClientDTO]
        }
        struct DoctorDTO: Encodable {
            let connected: Bool
            let healthy: Bool
            let app_version: String
            let privacy_note: String
            let mcp: MCPStatusDTO
            let android_adb_available: Bool
            let apple_tooling_tier: String
            let simulator_accessibility_available: Bool
            let findings: [FindingDTO]
        }

        let findings = prepared.findings.map {
            FindingDTO(
                id: $0.id,
                confidence: $0.confidence.rawValue,
                title: $0.title,
                explanation: $0.explanation,
                fix: $0.fix
            )
        }
        let clients = model.agentService.connectedClients.map {
            ClientDTO(name: $0.name, version: $0.version, mode: $0.mode.rawValue)
        }
        let dto = DoctorDTO(
            connected: true,
            healthy: !findings.contains(where: { $0.confidence == "confirmed" }),
            app_version: prepared.report.app.version ?? "unknown",
            privacy_note: "Identifiers inside diagnostic findings are scrubbed. Call list_devices for actionable device_id values.",
            mcp: MCPStatusDTO(
                listening: model.agentService.isListening,
                socket_path: model.agentService.socketURL?.path,
                allow_control_actions: model.preferences.mcpAllowControlActions,
                allow_physical_devices: allowPhysical,
                connected_clients: clients
            ),
            android_adb_available: model.adbIsAvailable,
            apple_tooling_tier: model.simulators.tooling.tier.description,
            simulator_accessibility_available: isSimulatorAccessibilityAvailable(in: model),
            findings: findings
        )
        return .json(dto)
    }

    // MARK: - 2. list_devices

    private func handleListDevices(arguments: [String: JSONValue], model: AppModel) async -> MCPCallToolResult {
        let platformFilter = arguments.string("platform")?.lowercased()
        if let platformFilter, platformFilter != "android" && platformFilter != "ios" {
            return .error("Invalid platform '\(platformFilter)'. Expected 'android' or 'ios'.")
        }
        let stateFilter = (arguments.string("state") ?? "all").lowercased()
        if !["running", "stopped", "all"].contains(stateFilter) {
            return .error("Invalid state '\(stateFilter)'. Expected 'running', 'stopped', or 'all'.")
        }
        let includeHidden = arguments.bool("include_hidden") ?? false
        let shouldRefresh = arguments.bool("refresh") ?? false
        let allowPhysical = model.preferences.mcpAllowPhysicalDevices

        if shouldRefresh {
            if platformFilter != "ios" {
                await model.refreshAndroid()
            }
            if platformFilter != "android" {
                if allowPhysical && model.physicalInventory.isShowing {
                    await model.physicalInventory.refreshNow()
                }
            }
        }

        struct DeviceEntryDTO: Encodable {
            let device_id: String
            let platform: String
            let kind: String
            let name: String
            let model: String?
            let os: String?
            let state: String
            let avd_name: String?
            let is_selected: Bool
            let is_mirrored: Bool
            let capabilities: [String]
        }

        let focusedSelection = model.registry.focused?.deviceSelection
        var items: [DeviceEntryDTO] = []

        // Android online devices + stopped AVDs (deduplicated).
        if platformFilter == nil || platformFilter == "android" {
            var runningAvdNames = Set<String>()
            var runningSerials = Set<String>()

            for device in model.inventory.realDevices {
                if !device.isEmulator && !allowPhysical { continue }
                runningSerials.insert(device.serial)

                let avdName = model.inventory.avdNamesBySerial[device.serial]?.avd
                    ?? model.catalog.avdCards.first(where: { $0.serial == device.serial })?.name
                if let avdName { runningAvdNames.insert(avdName) }

                let card = avdName.flatMap { name in model.catalog.avdCards.first(where: { $0.name == name }) }
                let info = model.inventory.deviceInfos[device.serial]
                let displayName = card?.displayName
                    ?? info?.marketName
                    ?? device.model
                    ?? avdName
                    ?? device.serial

                let runState: String
                switch device.state {
                case "device": runState = "running"
                case "offline": runState = "offline"
                case "unauthorized": runState = "unauthorized"
                default: runState = device.state
                }

                let isRunning = device.isOnline
                if stateFilter == "running" && !isRunning { continue }
                if stateFilter == "stopped" && isRunning { continue }

                let isSelected: Bool = {
                    if case .device(let s)? = focusedSelection, s == device.serial { return true }
                    if let avdName, case .avd(let n)? = focusedSelection, n == avdName { return true }
                    return false
                }()
                let owner = model.registry.owner(of: .android(device.serial))
                let isMirrored = owner?.mirror.session != nil && owner?.context.device == .android(device.serial)

                let osText: String? = {
                    if let info, !info.androidVersion.isEmpty {
                        return "Android \(info.androidVersion) (API \(info.apiLevel))"
                    }
                    return card?.osDetailTitle ?? card?.osTitle
                }()

                var caps = ["info", "screenshot", "ui_tree", "apps", "logs", "crashes"]
                if isMirrored && owner?.media.canSaveReplayNow == true {
                    caps.append("replay")
                }

                items.append(DeviceEntryDTO(
                    device_id: "android:\(device.serial)",
                    platform: "android",
                    kind: device.isEmulator ? "emulator" : "physical",
                    name: displayName,
                    model: info?.model ?? device.model,
                    os: osText,
                    state: runState,
                    avd_name: avdName,
                    is_selected: isSelected,
                    is_mirrored: isMirrored,
                    capabilities: isRunning ? caps : ["info"]
                ))
            }

            if stateFilter != "running" {
                for card in model.catalog.avdCards {
                    if runningAvdNames.contains(card.name) { continue }
                    if let serial = card.serial, runningSerials.contains(serial) { continue }
                    let isSelected: Bool
                    if case .avd(let n)? = focusedSelection, n == card.name {
                        isSelected = true
                    } else {
                        isSelected = false
                    }
                    items.append(DeviceEntryDTO(
                        device_id: "android-avd:\(card.name)",
                        platform: "android",
                        kind: "emulator",
                        name: card.displayName,
                        model: card.skin?.name,
                        os: card.osDetailTitle ?? card.osTitle,
                        state: card.isRunning ? "booting" : "stopped",
                        avd_name: card.name,
                        is_selected: isSelected,
                        is_mirrored: false,
                        capabilities: ["info"]
                    ))
                }
            }
        }

        // iOS Simulators.
        if platformFilter == nil || platformFilter == "ios" {
            let simEntries = includeHidden ? model.simulators.simulators : model.simulators.visibleSimulators
            for entry in simEntries {
                let isBooted = entry.device.isBooted
                if stateFilter == "running" && !isBooted { continue }
                if stateFilter == "stopped" && isBooted { continue }

                let isSelected: Bool
                if case .simulator(let u)? = focusedSelection, u == entry.udid {
                    isSelected = true
                } else {
                    isSelected = false
                }
                let owner = model.registry.owner(of: .apple(entry.udid))
                let isMirrored = owner?.mirror.session != nil
                    && owner?.context.device == .apple(entry.udid)
                    && owner?.context.isPhysicalView == false

                var caps = ["info", "crashes"]
                if isBooted {
                    caps.append("screenshot")
                    if isSimulatorAccessibilityAvailable(in: model) {
                        caps.append("ui_tree")
                    }
                    caps.append(contentsOf: ["apps", "logs"])
                    if isMirrored && owner?.media.canSaveReplayNow == true {
                        caps.append("replay")
                    }
                }

                items.append(DeviceEntryDTO(
                    device_id: "ios-sim:\(entry.udid)",
                    platform: "ios",
                    kind: "simulator",
                    name: entry.name,
                    model: entry.modelName,
                    os: entry.osLabel,
                    state: isBooted ? "running" : "stopped",
                    avd_name: nil,
                    is_selected: isSelected,
                    is_mirrored: isMirrored,
                    capabilities: caps
                ))
            }

            // Physical Apple devices — triple-gated!
            if allowPhysical && model.physicalInventory.isShowing {
                for entry in model.physicalInventory.entries where entry.isEnabled {
                    let isReady = entry.state == .ready
                    if stateFilter == "running" && !isReady { continue }
                    if stateFilter == "stopped" && isReady { continue }

                    let isSelected: Bool
                    if case .physicalApple(let u)? = focusedSelection, u == entry.udid {
                        isSelected = true
                    } else {
                        isSelected = false
                    }
                    let owner = model.registry.owner(of: .physicalApple(entry.udid))
                    let isMirrored = owner?.mirror.session != nil && owner?.context.isPhysicalView == true
                    let isVisiblyOpen = isMirrored
                        && isReady
                        && owner?.contextIsSelection == true
                        && owner?.selectedDeviceHasSession == true
                        && owner?.window.isStageVisible == true
                        && owner?.physicalLive.session(for: entry.udid) != nil

                    var caps = ["info"]
                    if entry.canUseClient {
                        caps.append(contentsOf: ["apps", "crashes"])
                        if model.physicalDevices.isSupported(.screenshot, udid: entry.udid) {
                            caps.append("screenshot")
                        }
                        if findPhysicalLogStream(udid: entry.udid, in: model) != nil {
                            caps.append("logs")
                        }
                        if isVisiblyOpen {
                            caps.append("input")
                            if owner?.physicalControl.isRunnerReady == true
                                || (model.preferences.mcpAllowControlActions && owner?.physicalControl.runnerAvailable() == true) {
                                caps.append("ui_tree")
                            }
                        }
                    }

                    items.append(DeviceEntryDTO(
                        device_id: "ios-device:\(entry.udid)",
                        platform: "ios",
                        kind: "physical",
                        name: entry.name,
                        model: entry.modelName,
                        os: entry.osLabel,
                        state: isReady ? "running" : entry.stateLabel.lowercased(),
                        avd_name: nil,
                        is_selected: isSelected,
                        is_mirrored: isMirrored,
                        capabilities: caps
                    ))
                }
            }
        }

        struct ListDevicesResponse: Encodable {
            let count: Int
            let physical_devices_enabled: Bool
            let devices: [DeviceEntryDTO]
        }

        return .json(ListDevicesResponse(
            count: items.count,
            physical_devices_enabled: allowPhysical,
            devices: items
        ))
    }

    // MARK: - 3. get_device_info

    private func handleGetDeviceInfo(arguments: [String: JSONValue], model: AppModel) async -> MCPCallToolResult {
        let resolved: ResolvedAgentDevice
        do {
            let parsed = try AgentDeviceID.parse(arguments.string("device_id"))
            resolved = try AgentTargetResolver.resolve(parsed, in: model)
        } catch {
            return .error("\(error)")
        }

        switch resolved {
        case .androidOnline(let device, let avdName):
            if model.inventory.deviceInfos[device.serial] == nil && device.isOnline {
                await model.inventory.loadInfo(for: device)
            }
            let info = model.inventory.deviceInfos[device.serial]
            let owner = model.registry.owner(of: .android(device.serial))
            let session = owner?.mirror.session
            let stats = await session?.stats()
            let shapes = owner?.mirror.liveDisplayShapes ?? []

            var payload: [String: JSONValue] = [
                "device_id": .string("android:\(device.serial)"),
                "platform": .string("android"),
                "kind": .string(device.isEmulator ? "emulator" : "physical"),
                "state": .string(device.isOnline ? "running" : device.state),
                "is_mirrored": .bool(session != nil),
            ]
            if let avdName { payload["avd_name"] = .string(avdName) }
            if let info {
                payload["model"] = .string(info.model)
                payload["manufacturer"] = .string(info.manufacturer)
                payload["android_version"] = .string(info.androidVersion)
                payload["api_level"] = .string(info.apiLevel)
                payload["abi"] = .string(info.abi)
                payload["form_factor"] = .string(String(describing: info.formFactor))
                if let market = info.marketName { payload["market_name"] = .string(market) }
            } else if let m = device.model {
                payload["model"] = .string(m)
            }
            if let frame = session?.frames.current {
                let upright = TextureRotation.uprightSize(
                    posedWidth: frame.width,
                    posedHeight: frame.height,
                    rotation: frame.rotation
                )
                payload["screen_width"] = .int(Int64(upright.width))
                payload["screen_height"] = .int(Int64(upright.height))
                payload["rotation_quarter_turns"] = .int(Int64(TextureRotation.normalized(frame.rotation)))
            } else if let primary = shapes.first {
                payload["screen_width"] = .int(Int64(primary.naturalSize.width))
                payload["screen_height"] = .int(Int64(primary.naturalSize.height))
            }
            if let stats {
                payload["mirror_fps"] = .double(stats.fps)
            }
            return .json(payload)

        case .androidStoppedAvd(let card):
            var payload: [String: JSONValue] = [
                "device_id": .string("android-avd:\(card.name)"),
                "platform": .string("android"),
                "kind": .string("emulator"),
                "name": .string(card.displayName),
                "avd_name": .string(card.name),
                "state": .string(card.isRunning ? "booting" : "stopped"),
                "is_foldable": .bool(card.isFoldable),
                "is_mirrored": .bool(false),
            ]
            if let os = card.osDetailTitle ?? card.osTitle { payload["os"] = .string(os) }
            if let target = card.target { payload["target"] = .string(target) }
            return .json(payload)

        case .iosSimulator(let entry):
            if let typeID = entry.deviceTypeIdentifier, model.simulators.displayShapes[typeID] == nil {
                await model.simulators.loadDisplayShape(for: entry)
            }
            let owner = model.registry.owner(of: .apple(entry.udid))
            let isMirrored = owner?.mirror.session != nil && owner?.context.isPhysicalView == false
            let foldRecord = model.simulators.folds.record(of: entry.udid)
            let isFoldable = entry.deviceTypeIdentifier.flatMap { model.simulators.foldables[$0] } != nil

            var payload: [String: JSONValue] = [
                "device_id": .string("ios-sim:\(entry.udid)"),
                "platform": .string("ios"),
                "kind": .string("simulator"),
                "name": .string(entry.name),
                "state": .string(entry.device.isBooted ? "running" : "stopped"),
                "is_available": .bool(entry.isAvailable),
                "is_mirrored": .bool(isMirrored),
                "is_foldable": .bool(isFoldable),
            ]
            if let modelName = entry.modelName { payload["model"] = .string(modelName) }
            if let modelID = entry.modelIdentifier { payload["model_identifier"] = .string(modelID) }
            if let os = entry.osLabel { payload["os"] = .string(os) }
            if let build = entry.osBuild { payload["os_build"] = .string(build) }
            if let typeID = entry.deviceTypeIdentifier,
               let shapeOpt = model.simulators.displayShapes[typeID],
               let shape = shapeOpt {
                payload["screen_width"] = .int(Int64(shape.naturalSize.width))
                payload["screen_height"] = .int(Int64(shape.naturalSize.height))
            }
            if isFoldable {
                payload["fold_hinge_angle"] = .double(foldRecord.angle)
                payload["fold_lit_panel"] = .string(foldRecord.panel == .inner ? "inner" : "outer")
            }
            return .json(payload)

        case .iosPhysical(let entry):
            let liveLockState: String?
            if model.physicalDevices.infos[entry.udid] == nil && entry.canUseClient {
                await model.physicalDevices.refreshInfo(udid: entry.udid)
                liveLockState = model.physicalDevices.infos[entry.udid]?.lockState
            } else if entry.canUseClient {
                liveLockState = await model.physicalDevices.refreshLockState(udid: entry.udid)
            } else {
                liveLockState = model.physicalDevices.infos[entry.udid]?.lockState
            }
            let info = model.physicalDevices.infos[entry.udid]
            let owner = model.registry.owner(of: .physicalApple(entry.udid))
            let isMirrored = owner?.mirror.session != nil && owner?.context.isPhysicalView == true
            let viewSession = owner?.physicalLive.session(for: entry.udid)
            let isVisiblyOpen = isMirrored
                && entry.state == .ready
                && owner?.contextIsSelection == true
                && owner?.selectedDeviceHasSession == true
                && owner?.window.isStageVisible == true
                && viewSession != nil
            let fastActive = owner?.physicalControl.isFastInputReady ?? false
            let runnerReady = owner?.physicalControl.isRunnerReady ?? false
            let uiTreeAvailable = isVisiblyOpen
                && (runnerReady || (model.preferences.mcpAllowControlActions && owner?.physicalControl.runnerAvailable() == true))

            // Intentionally omits team ID, tunnel addresses, and control runner tokens.
            var payload: [String: JSONValue] = [
                "device_id": .string("ios-device:\(entry.udid)"),
                "platform": .string("ios"),
                "kind": .string("physical"),
                "name": .string(info?.name ?? entry.name),
                "state": .string(entry.state == .ready ? "running" : entry.stateLabel.lowercased()),
                "is_mirrored": .bool(isMirrored),
                "interactive_control_available": .bool(isVisiblyOpen),
                "fast_input_active": .bool(fastActive),
                "control_runner_ready": .bool(runnerReady),
                "signing_team_configured": .bool(model.preferences.validPhysicalControlTeamID != nil),
                "ui_tree_available": .bool(uiTreeAvailable),
            ]
            if let m = info?.marketingName ?? entry.modelName { payload["model"] = .string(m) }
            if let id = info?.modelIdentifier { payload["model_identifier"] = .string(id) }
            if let os = info?.os ?? entry.osLabel { payload["os"] = .string(os) }
            if let transport = info?.transport { payload["transport"] = .string(transport) }
            if let lock = liveLockState ?? info?.lockState { payload["lock_state"] = .string(lock) }
            if let screen = info?.screenSize { payload["screen_size"] = .string(screen) }
            if let frameSize = viewSession?.frames.currentSize, frameSize.width > 0, frameSize.height > 0 {
                payload["screen_width"] = .int(Int64(frameSize.width))
                payload["screen_height"] = .int(Int64(frameSize.height))
            }
            return .json(payload)
        }
    }

    // MARK: - 4. screenshot

    private func handleScreenshot(arguments: [String: JSONValue], model: AppModel) async -> MCPCallToolResult {
        let resolved: ResolvedAgentDevice
        do {
            let parsed = try AgentDeviceID.parse(arguments.string("device_id"))
            resolved = try AgentTargetResolver.resolve(parsed, in: model)
        } catch {
            return .error("\(error)")
        }

        let formatRaw = (arguments.string("format") ?? "png").lowercased()
        guard let requestedFormat = FrameImage.EncodedFormat(rawValue: formatRaw) else {
            return .error("Invalid format '\(formatRaw)'. Expected 'png' or 'jpeg'.")
        }
        let rawMaxDim = arguments.int("max_dimension") ?? 1080
        let maxDim: Int? = rawMaxDim == 0 ? nil : max(256, min(rawMaxDim, 4096))
        let quality = min(1.0, max(0.1, arguments.double("quality") ?? 0.85))

        enum RawCapture {
            case liveFrame(Frame, source: String)
            case pngData(Data, source: String)
        }

        let capture: RawCapture
        do {
            switch resolved {
            case .androidStoppedAvd(let card):
                return .error("Android AVD '\(card.name)' is not running. Start the emulator first.")

            case .androidOnline(let device, _):
                guard device.isOnline else {
                    return .error("Android device '\(device.serial)' is \(device.state), not online.")
                }
                let owner = model.registry.owner(of: .android(device.serial))
                if let session = owner?.mirror.session,
                   !session.frames.isPaused,
                   let frame = session.frames.current {
                    capture = .liveFrame(frame, source: "live_frame")
                } else {
                    guard let adb = model.adbClient, adb.isResolved else {
                        return .error("Android adb is not available.")
                    }
                    let png = try await adb.screenshot(serial: device.serial)
                    capture = .pngData(png, source: "adb")
                }

            case .iosSimulator(let entry):
                guard entry.device.isBooted else {
                    return .error("iOS simulator '\(entry.name)' is stopped. Boot the simulator first.")
                }
                let owner = model.registry.owner(of: .apple(entry.udid))
                if let session = owner?.mirror.session as? any SimulatorSessionControlling,
                   owner?.context.isPhysicalView == false,
                   session.isLiveCanvas,
                   !session.frames.isPaused,
                   let frame = session.frames.current {
                    capture = .liveFrame(frame, source: "live_frame")
                } else {
                    guard let simctl = model.simulators.simctl else {
                        return .error("Xcode simulator tools (simctl) are not available.")
                    }
                    let png = try await SimulatorCanvasController.simctlScreenshot(
                        udid: entry.udid,
                        simctl: simctl,
                        display: model.simulators.captureDisplay(udid: entry.udid)
                    )
                    capture = .pngData(png, source: "simctl")
                }

            case .iosPhysical(let entry):
                guard entry.canUseClient else {
                    return .error("Physical device '\(entry.name)' is \(entry.stateLabel.lowercased()), not ready.")
                }
                let owner = model.registry.owner(of: .physicalApple(entry.udid))
                if let session = owner?.mirror.session,
                   owner?.context.isPhysicalView == true,
                   owner?.physicalLive.plan.mode.isLive == true,
                   !session.frames.isPaused,
                   let frame = session.frames.current {
                    capture = .liveFrame(frame, source: "live_frame")
                } else {
                    guard model.physicalDevices.isSupported(.screenshot, udid: entry.udid) else {
                        return .error("Screenshots are not supported by '\(entry.name)'.")
                    }
                    guard let client = await model.physicalInventory.client(for: entry.udid) else {
                        return .error("Physical device '\(entry.name)' is not currently reachable.")
                    }
                    let tempFile = FileManager.default.temporaryDirectory
                        .appendingPathComponent("dhp-agent-shot-\(UUID().uuidString).png")
                    defer { try? FileManager.default.removeItem(at: tempFile) }
                    do {
                        _ = try await client.screenshot(to: tempFile)
                        let png = try Data(contentsOf: tempFile)
                        capture = .pngData(png, source: "devicectl")
                    } catch {
                        if case DevicectlPhysicalError.unsupportedCapability = error {
                            model.physicalDevices.noteUnsupported(.screenshot, udid: entry.udid)
                        }
                        throw error
                    }
                }
            }
        } catch {
            return .error("Failed to capture screenshot: \(error)")
        }

        // Encode off the main actor.
        struct EncodedResult: Sendable {
            let data: Data
            let format: FrameImage.EncodedFormat
            let originalWidth: Int
            let originalHeight: Int
            let width: Int
            let height: Int
            let source: String
            let fellBackToJPEG: Bool
        }

        let encoded: EncodedResult? = await Task.detached(priority: .userInitiated) {
            let cgImage: CGImage?
            let sourceName: String
            switch capture {
            case .liveFrame(let frame, let source):
                cgImage = FrameImage.uprightCGImage(from: frame)
                sourceName = source
            case .pngData(let png, let source):
                cgImage = FrameImage.cgImage(fromImageData: png)
                sourceName = source
            }
            guard let image = cgImage else { return nil }
            let origW = image.width
            let origH = image.height
            guard let primary = FrameImage.encode(
                image,
                format: requestedFormat,
                maxDimension: maxDim,
                jpegQuality: quality
            ) else { return nil }

            // Guard LLM vision 5 MB payload limits (base64 expands by ~4/3).
            let base64Estimate = ((primary.data.count + 2) / 3) * 4
            if requestedFormat == .png && base64Estimate > Self.maxScreenshotBase64Bytes,
               let fallback = FrameImage.encode(image, format: .jpeg, maxDimension: maxDim, jpegQuality: 0.85) {
                return EncodedResult(
                    data: fallback.data,
                    format: .jpeg,
                    originalWidth: origW,
                    originalHeight: origH,
                    width: fallback.width,
                    height: fallback.height,
                    source: sourceName,
                    fellBackToJPEG: true
                )
            }
            return EncodedResult(
                data: primary.data,
                format: requestedFormat,
                originalWidth: origW,
                originalHeight: origH,
                width: primary.width,
                height: primary.height,
                source: sourceName,
                fellBackToJPEG: false
            )
        }.value

        guard let encoded else {
            return .error("Could not decode or encode screenshot image.")
        }

        let base64 = encoded.data.base64EncodedString()
        if base64.utf8.count > Self.maxScreenshotBase64Bytes {
            return .error("Encoded screenshot (\(encoded.data.count) bytes) exceeds the 4.5 MB LLM image cap. Retry with a smaller max_dimension (e.g. 1080) or format='jpeg'.")
        }

        let inputSize: (width: Int, height: Int)
        if case .androidOnline(let device, _) = resolved,
           let logical = await androidLogicalDisplaySize(
               device: device,
               model: model,
               fallbackWidth: encoded.originalWidth,
               fallbackHeight: encoded.originalHeight
           ) {
            inputSize = logical
        } else {
            inputSize = (encoded.originalWidth, encoded.originalHeight)
        }

        let scale = encoded.originalWidth > 0
            ? Double(encoded.width) / Double(encoded.originalWidth)
            : 1.0
        var metadata: [String: JSONValue] = [
            "device_id": .string(resolved.deviceID),
            "format": .string(encoded.format.rawValue),
            "mime_type": .string(encoded.format.mimeType),
            "original_width": .int(Int64(encoded.originalWidth)),
            "original_height": .int(Int64(encoded.originalHeight)),
            "returned_width": .int(Int64(encoded.width)),
            "returned_height": .int(Int64(encoded.height)),
            "input_width": .int(Int64(inputSize.width)),
            "input_height": .int(Int64(inputSize.height)),
            "scale": .double((scale * 1000).rounded() / 1000),
            "orientation": .string(encoded.width > encoded.height ? "landscape" : "portrait"),
            "source": .string(encoded.source),
            "bytes": .int(Int64(encoded.data.count)),
        ]
        if encoded.fellBackToJPEG {
            metadata["note"] = .string("PNG exceeded 4.5 MB limit; automatically encoded as JPEG.")
        }
        let metadataJSON = (try? JSONValue.encodeCompactJSON(metadata)) ?? "{}"
        return MCPCallToolResult(
            content: [
                .image(data: base64, mimeType: encoded.format.mimeType),
                .text(metadataJSON),
            ],
            isError: nil
        )
    }

    // MARK: - 5. list_apps

    private func handleListApps(arguments: [String: JSONValue], model: AppModel) async -> MCPCallToolResult {
        let resolved: ResolvedAgentDevice
        do {
            let parsed = try AgentDeviceID.parse(arguments.string("device_id"))
            resolved = try AgentTargetResolver.resolve(parsed, in: model)
        } catch {
            return .error("\(error)")
        }

        let scope = (arguments.string("scope") ?? "user").lowercased()
        guard ["user", "system", "all"].contains(scope) else {
            return .error("Invalid scope '\(scope)'. Expected 'user', 'system', or 'all'.")
        }
        let query = arguments.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        struct AppDTO: Encodable {
            let app_id: String
            let name: String?
            let version: String?
            let is_user_app: Bool
        }

        do {
            var apps: [AppDTO] = []
            switch resolved {
            case .androidStoppedAvd(let card):
                return .error("Android AVD '\(card.name)' is not running.")

            case .androidOnline(let device, _):
                guard device.isOnline else {
                    return .error("Android device '\(device.serial)' is \(device.state), not online.")
                }
                guard let adb = model.adbClient, adb.isResolved else {
                    return .error("Android adb is not available.")
                }
                if scope == "user" {
                    let userPkgs = try await adb.listPackagesDetailed(serial: device.serial, includeSystem: false)
                    apps = userPkgs.map {
                        AppDTO(app_id: $0.id, name: nil, version: $0.versionCode, is_user_app: true)
                    }
                } else {
                    async let allTask = adb.listPackagesDetailed(serial: device.serial, includeSystem: true)
                    async let userIDsTask = adb.listPackages(serial: device.serial, thirdPartyOnly: true)
                    let allPkgs = try await allTask
                    let userSet = Set((try? await userIDsTask) ?? [])
                    apps = allPkgs.compactMap { pkg in
                        let isUser = userSet.contains(pkg.id)
                        if scope == "system" && isUser { return nil }
                        return AppDTO(app_id: pkg.id, name: nil, version: pkg.versionCode, is_user_app: isUser)
                    }
                }

            case .iosSimulator(let entry):
                guard entry.device.isBooted else {
                    return .error("iOS simulator '\(entry.name)' is stopped.")
                }
                guard let simctl = model.simulators.simctl else {
                    return .error("Xcode simulator tools (simctl) are not available.")
                }
                let listed = try await simctl.listApps(udid: entry.udid)
                apps = listed.compactMap { app in
                    let isUser = app.isUserApp || app.isDeveloperApp
                    if scope == "user" && !isUser { return nil }
                    if scope == "system" && isUser { return nil }
                    return AppDTO(
                        app_id: app.bundleIdentifier,
                        name: app.title,
                        version: app.shortVersion ?? app.version,
                        is_user_app: isUser
                    )
                }

            case .iosPhysical(let entry):
                guard entry.canUseClient, let client = await model.physicalInventory.client(for: entry.udid) else {
                    return .error("Physical device '\(entry.name)' is not ready or reachable.")
                }
                let result = try await client.apps(includeAll: scope != "user")
                apps = result.value.apps.compactMap { app in
                    let isUser = (app.defaultApp != true) && (app.internalApp != true)
                    if scope == "user" && !isUser { return nil }
                    if scope == "system" && isUser { return nil }
                    return AppDTO(
                        app_id: app.bundleIdentifier,
                        name: app.name,
                        version: app.version ?? app.bundleVersion,
                        is_user_app: isUser
                    )
                }
            }

            if let query, !query.isEmpty {
                apps = apps.filter { app in
                    app.app_id.lowercased().contains(query)
                        || (app.name?.lowercased().contains(query) ?? false)
                }
            }
            apps.sort { $0.app_id.localizedCaseInsensitiveCompare($1.app_id) == .orderedAscending }

            struct Response: Encodable {
                let device_id: String
                let scope: String
                let count: Int
                let apps: [AppDTO]
            }
            return .json(Response(device_id: resolved.deviceID, scope: scope, count: apps.count, apps: apps))
        } catch {
            return .error("Failed to list apps: \(error)")
        }
    }

    // MARK: - 6. get_logs

    private func handleGetLogs(arguments: [String: JSONValue], model: AppModel) async -> MCPCallToolResult {
        let resolved: ResolvedAgentDevice
        do {
            let parsed = try AgentDeviceID.parse(arguments.string("device_id"))
            resolved = try AgentTargetResolver.resolve(parsed, in: model)
        } catch {
            return .error("\(error)")
        }

        let appID = arguments.string("app_id")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let levelStr = (arguments.string("level") ?? "info").lowercased()
        guard let minLevel = parseLogLevel(levelStr) else {
            return .error("Invalid level '\(levelStr)'. Expected verbose, debug, info, warn, error, or fatal.")
        }
        let query = arguments.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let limit = max(1, min(arguments.int("limit") ?? 100, 500))
        let sinceSeconds = max(1, min(arguments.int("since_seconds") ?? 15, 300))

        struct EntryDTO: Encodable {
            let timestamp: String
            let level: String
            let pid: Int
            let tag: String
            let subsystem: String?
            let message: String
        }
        struct LogsResponse: Encodable {
            let device_id: String
            let source: String
            let truncated: Bool
            let count: Int
            let entries: [EntryDTO]
        }

        do {
            var entries: [LogcatEntry] = []
            var source = "snapshot"
            var truncated = false

            switch resolved {
            case .androidStoppedAvd(let card):
                return .error("Android AVD '\(card.name)' is not running.")

            case .androidOnline(let device, _):
                guard device.isOnline else {
                    return .error("Android device '\(device.serial)' is \(device.state), not online.")
                }
                guard let adb = model.adbClient, adb.isResolved else {
                    return .error("Android adb is not available.")
                }
                // Always take a fresh snapshot rather than trusting a potentially
                // suspended, paused, or package-filtered UI LogcatController.
                let fetchLines = max(limit * 4, 400)
                let raw = try await adb.logcatDump(serial: device.serial, lines: min(fetchLines, 2000))
                entries = parseLogcatLines(raw)
                source = "adb_logcat"

                if let appID, !appID.isEmpty {
                    let needle = appID.lowercased()
                    // Resolve live PID if possible, else filter tag/message.
                    entries = entries.filter { entry in
                        entry.tag.lowercased().contains(needle)
                            || entry.message.lowercased().contains(needle)
                    }
                }

            case .iosSimulator(let entry):
                guard entry.device.isBooted else {
                    return .error("iOS simulator '\(entry.name)' is stopped.")
                }
                guard let simctl = model.simulators.simctl else {
                    return .error("Xcode simulator tools (simctl) are not available.")
                }

                var predicate: String?
                if let appID, !appID.isEmpty {
                    // Resolve bundle ID -> CFBundleExecutable when installed, else
                    // treat app_id directly as process name.
                    let apps = (try? await simctl.listApps(udid: entry.udid)) ?? []
                    let processName = apps.first(where: { $0.bundleIdentifier == appID })?.executable ?? appID
                    predicate = SimulatorLogStream.processPredicate(processName)
                }

                let includeDebug = minLevel.severity <= LogcatLevel.debug.severity
                let includeInfo = minLevel.severity <= LogcatLevel.info.severity
                let fetched = try await simctl.logShow(
                    udid: entry.udid,
                    lastSeconds: sinceSeconds,
                    includeInfo: includeInfo,
                    includeDebug: includeDebug,
                    predicate: predicate,
                    limit: max(limit * 2, 400)
                )
                entries = fetched.entries.map(\.logcatEntry)
                truncated = fetched.truncated
                source = "simctl_log_show"

            case .iosPhysical(let entry):
                // Read-only invariant: never auto-launch an app on a physical iPhone.
                guard let stream = findPhysicalLogStream(udid: entry.udid, in: model) else {
                    return .error("No active log stream for physical device '\(entry.name)'. Open the Log pane in Device Hub Pro and press Launch & Stream for an app first.")
                }
                entries = stream.snapshot()
                source = "active_physical_stream"
                if let appID, !appID.isEmpty, stream.bundleID != appID {
                    let needle = appID.lowercased()
                    entries = entries.filter {
                        $0.tag.lowercased().contains(needle) || $0.message.lowercased().contains(needle)
                    }
                }
            }

            entries = entries.filter { $0.level.severity >= minLevel.severity }
            if let query, !query.isEmpty {
                entries = entries.filter { entry in
                    entry.tag.lowercased().contains(query)
                        || entry.subsystem.lowercased().contains(query)
                        || entry.message.lowercased().contains(query)
                }
            }

            if entries.count > limit {
                truncated = true
                entries = Array(entries.suffix(limit))
            }

            let dto = entries.map { entry in
                EntryDTO(
                    timestamp: entry.timestamp,
                    level: entry.level.label.lowercased(),
                    pid: entry.pid,
                    tag: entry.tag,
                    subsystem: entry.subsystem.isEmpty ? nil : entry.subsystem,
                    message: entry.message
                )
            }
            return .json(LogsResponse(
                device_id: resolved.deviceID,
                source: source,
                truncated: truncated,
                count: dto.count,
                entries: dto
            ))
        } catch {
            return .error("Failed to read logs: \(error)")
        }
    }

    // MARK: - 7. get_crash_reports

    private func handleGetCrashReports(arguments: [String: JSONValue], model: AppModel) async -> MCPCallToolResult {
        let resolved: ResolvedAgentDevice
        do {
            let parsed = try AgentDeviceID.parse(arguments.string("device_id"))
            resolved = try AgentTargetResolver.resolve(parsed, in: model)
        } catch {
            return .error("\(error)")
        }

        let appID = arguments.string("app_id")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kindFilter = (arguments.string("kind") ?? "crashes").lowercased()
        guard ["crashes", "all"].contains(kindFilter) else {
            return .error("Invalid kind '\(kindFilter)'. Expected 'crashes' or 'all'.")
        }
        let limit = max(1, min(arguments.int("limit") ?? 10, 50))
        let requestedReportID = arguments.string("report_id")?.trimmingCharacters(in: .whitespacesAndNewlines)

        struct CrashDTO: Encodable {
            let id: String
            let process: String
            let bundle_id: String?
            let time: String?
            let exception: String?
            let excerpt: String?
        }
        struct CrashResponse: Encodable {
            let device_id: String
            let count: Int
            let reports: [CrashDTO]
        }

        let iso = ISO8601DateFormatter()

        do {
            switch resolved {
            case .androidStoppedAvd(let card):
                return .error("Android AVD '\(card.name)' is not running.")

            case .androidOnline(let device, _):
                guard device.isOnline else {
                    return .error("Android device '\(device.serial)' is \(device.state), not online.")
                }
                guard let adb = model.adbClient, adb.isResolved else {
                    return .error("Android adb is not available.")
                }
                let dump = try await adb.logcatCrashDump(serial: device.serial, lines: 400)
                let entries = parseLogcatLines(dump)
                var blocks = groupAndroidCrashBlocks(entries)
                if let appID, !appID.isEmpty {
                    blocks = blocks.filter {
                        $0.process.lowercased().contains(appID) || $0.body.lowercased().contains(appID)
                    }
                }
                if let requestedReportID, !requestedReportID.isEmpty {
                    blocks = blocks.filter { $0.id == requestedReportID }
                }
                let sliced = Array(blocks.suffix(limit).reversed())
                let dtos = sliced.map { block in
                    CrashDTO(
                        id: block.id,
                        process: block.process,
                        bundle_id: nil,
                        time: block.timestamp,
                        exception: block.summary,
                        excerpt: requestedReportID != nil ? Self.cappedExcerpt(block.body) : nil
                    )
                }
                return .json(CrashResponse(device_id: resolved.deviceID, count: dtos.count, reports: dtos))

            case .iosSimulator(let entry):
                guard let folder = model.simulators.diagnosticReportsDirectory else {
                    return .json(CrashResponse(device_id: resolved.deviceID, count: 0, reports: []))
                }
                let scan = await crashScanner.scan(folders: [folder])
                var matched = scan.reports.filter { $0.udid == entry.udid }
                if let appID, !appID.isEmpty {
                    matched = matched.filter { report in
                        report.process.lowercased().contains(appID)
                            || (report.bundleIdentifier?.lowercased().contains(appID) ?? false)
                    }
                }
                matched.sort { $0.time > $1.time }

                if let requestedReportID, !requestedReportID.isEmpty {
                    guard let target = matched.first(where: { $0.url.lastPathComponent == requestedReportID || $0.incidentID == requestedReportID }) else {
                        return .error("Crash report '\(requestedReportID)' was not found for simulator '\(entry.name)'.")
                    }
                    let excerpt = Self.readCappedTextFile(at: target.url, maxBytes: Self.maxCrashExcerptBytes)
                    let dto = CrashDTO(
                        id: target.url.lastPathComponent,
                        process: target.process,
                        bundle_id: target.bundleIdentifier,
                        time: iso.string(from: target.time),
                        exception: target.exceptionSummary,
                        excerpt: excerpt
                    )
                    return .json(CrashResponse(device_id: resolved.deviceID, count: 1, reports: [dto]))
                }

                let dtos = matched.prefix(limit).map { report in
                    CrashDTO(
                        id: report.url.lastPathComponent,
                        process: report.process,
                        bundle_id: report.bundleIdentifier,
                        time: iso.string(from: report.time),
                        exception: report.exceptionSummary,
                        excerpt: nil
                    )
                }
                return .json(CrashResponse(device_id: resolved.deviceID, count: dtos.count, reports: dtos))

            case .iosPhysical(let entry):
                guard entry.canUseClient, let client = await model.physicalInventory.client(for: entry.udid) else {
                    return .error("Physical device '\(entry.name)' is not ready or reachable.")
                }
                let files = try await client.listFiles(domain: .systemCrashLogs).value.files
                var logs = PhysicalCrashLogList.logs(from: files)
                if kindFilter == "crashes" {
                    logs = logs.filter { $0.kind == .crashes }
                }
                if let appID, !appID.isEmpty {
                    logs = logs.filter { $0.process.lowercased().contains(appID) }
                }

                if let requestedReportID, !requestedReportID.isEmpty {
                    guard let target = logs.first(where: { $0.relativePath == requestedReportID || $0.fileName == requestedReportID }),
                          !target.relativePath.isEmpty,
                          !target.relativePath.hasPrefix("/"),
                          !target.relativePath.split(separator: "/").contains("..") else {
                        return .error("Crash report '\(requestedReportID)' was not found on '\(entry.name)'.")
                    }
                    let tempFile = FileManager.default.temporaryDirectory
                        .appendingPathComponent("dhp-agent-crash-\(UUID().uuidString).ips")
                    defer { try? FileManager.default.removeItem(at: tempFile) }
                    _ = try await client.copyFrom(
                        domain: .systemCrashLogs,
                        source: target.relativePath,
                        to: tempFile
                    )
                    let excerpt = Self.readCappedTextFile(at: tempFile, maxBytes: Self.maxCrashExcerptBytes)
                    let dto = CrashDTO(
                        id: target.relativePath,
                        process: target.process,
                        bundle_id: nil,
                        time: target.when.map { iso.string(from: $0) },
                        exception: target.kind?.label,
                        excerpt: excerpt
                    )
                    return .json(CrashResponse(device_id: resolved.deviceID, count: 1, reports: [dto]))
                }

                let dtos = logs.prefix(limit).map { log in
                    CrashDTO(
                        id: log.relativePath,
                        process: log.process,
                        bundle_id: nil,
                        time: log.when.map { iso.string(from: $0) },
                        exception: log.kind?.label,
                        excerpt: nil
                    )
                }
                return .json(CrashResponse(device_id: resolved.deviceID, count: dtos.count, reports: dtos))
            }
        } catch {
            return .error("Failed to read crash reports: \(error)")
        }
    }

    // MARK: - 8. save_replay

    private func handleSaveReplay(arguments: [String: JSONValue], model: AppModel) async -> MCPCallToolResult {
        let resolved: ResolvedAgentDevice
        do {
            let parsed = try AgentDeviceID.parse(arguments.string("device_id"))
            resolved = try AgentTargetResolver.resolve(parsed, in: model)
        } catch {
            return .error("\(error)")
        }

        guard model.preferences.replayEnabled else {
            return .error("Replay buffer is disabled in Device Hub Pro (Settings ▸ Replay ▸ Keep a replay buffer).")
        }

        let owner: DeviceWorkspace?
        switch resolved {
        case .androidStoppedAvd(let card):
            return .error("Android AVD '\(card.name)' is not running.")
        case .androidOnline(let device, _):
            owner = model.registry.owner(of: .android(device.serial))
        case .iosSimulator(let entry):
            owner = model.registry.owner(of: .apple(entry.udid))
        case .iosPhysical:
            return .error("Physical Apple devices do not keep a rolling replay buffer.")
        }

        guard let owner, owner.mirror.session != nil else {
            return .error("Device '\(resolved.deviceID)' is not currently mirrored in a Device Hub Pro window. Select it in Device Hub Pro first to fill its replay buffer.")
        }
        guard owner.media.offersReplay else {
            return .error("Replay buffer is unavailable for '\(resolved.deviceID)' (view-only simulator canvases do not keep a replay ring).")
        }
        guard let buffer = owner.media.replayBuffer else {
            return .error("Replay buffer has not initialized yet for '\(resolved.deviceID)'.")
        }
        let retained = buffer.retainedSeconds
        guard retained > 0 else {
            return .error("Replay buffer for '\(resolved.deviceID)' is empty (the buffer pauses while the Device Hub Pro window is minimized or hidden).")
        }

        // Write into a unique private cache subdirectory so concurrent calls in
        // the same second never collide on filename and the user's Desktop is untouched.
        let runDirectory = replayBaseDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: runDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let savedURL = try await buffer.saveClip(to: runDirectory)
            Self.pruneOldReplays(in: replayBaseDirectory, maxAge: 24 * 60 * 60)
            let size = (try? FileManager.default.attributesOfItem(atPath: savedURL.path)[.size] as? Int64) ?? 0
            struct ReplayDTO: Encodable {
                let device_id: String
                let saved_path: String
                let duration_seconds: Double
                let bytes: Int64
            }
            return .json(ReplayDTO(
                device_id: resolved.deviceID,
                saved_path: savedURL.path,
                duration_seconds: (retained * 10).rounded() / 10,
                bytes: size
            ))
        } catch {
            try? FileManager.default.removeItem(at: runDirectory)
            return .error("Failed to save replay clip: \(error)")
        }
    }

    // MARK: - Helpers

    private func findPhysicalLogStream(udid: String, in model: AppModel) -> PhysicalConsoleLogStream? {
        for workspace in model.registry.workspaces {
            if workspace.logcat.physicalLogUDID == udid, let stream = workspace.logcat.physicalLogStream {
                return stream
            }
        }
        return nil
    }

    private func parseLogLevel(_ raw: String) -> LogcatLevel? {
        switch raw {
        case "v", "verbose": return .verbose
        case "d", "debug": return .debug
        case "i", "info": return .info
        case "w", "warn", "warning": return .warning
        case "e", "error": return .error
        case "f", "fatal": return .fatal
        default: return nil
        }
    }

    private func parseLogcatLines(_ text: String) -> [LogcatEntry] {
        var entries: [LogcatEntry] = []
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if LogcatParser.isBufferMarker(line) { continue }
            switch LogcatParser.parse(line) {
            case .entry(let entry):
                entries.append(entry)
            case .continuation(let cont):
                if !entries.isEmpty {
                    entries[entries.count - 1].message += "\n" + cont
                }
            case .unparsed:
                break
            }
        }
        return entries
    }

    private struct AndroidCrashBlock {
        let id: String
        let timestamp: String
        let process: String
        let summary: String
        let body: String
    }

    private func groupAndroidCrashBlocks(_ entries: [LogcatEntry]) -> [AndroidCrashBlock] {
        var blocks: [AndroidCrashBlock] = []
        var currentLines: [String] = []
        var currentTimestamp = ""
        var currentProcess = "Unknown"
        var currentSummary = "Crash"
        var currentPID = 0

        func flush() {
            guard !currentLines.isEmpty else { return }
            let index = blocks.count + 1
            blocks.append(AndroidCrashBlock(
                id: "android-crash-\(index)-\(currentPID)",
                timestamp: currentTimestamp,
                process: currentProcess,
                summary: currentSummary,
                body: currentLines.joined(separator: "\n")
            ))
            currentLines.removeAll()
        }

        for entry in entries {
            let startsNew = entry.isCrash || (currentLines.isEmpty) || (entry.pid != currentPID && entry.tag == "AndroidRuntime")
            if startsNew && !currentLines.isEmpty {
                flush()
            }
            if currentLines.isEmpty {
                currentTimestamp = entry.timestamp
                currentPID = entry.pid
                currentProcess = entry.tag.isEmpty ? "pid-\(entry.pid)" : entry.tag
                currentSummary = entry.message
            }
            if entry.message.hasPrefix("Process:") {
                let parts = entry.message.dropFirst("Process:".count).split(separator: ",")
                if let name = parts.first?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                    currentProcess = name
                }
            }
            currentLines.append("\(entry.timestamp) \(entry.level.rawValue)/\(entry.tag)(\(entry.pid)): \(entry.message)")
        }
        flush()
        return blocks
    }

    private static func cappedExcerpt(_ text: String) -> String {
        let utf8 = text.utf8
        if utf8.count <= maxCrashExcerptBytes { return text }
        let prefix = String(decoding: Data(utf8.prefix(maxCrashExcerptBytes)), as: UTF8.self)
        return prefix + "\n… [truncated at \(maxCrashExcerptBytes) bytes]"
    }

    private static func readCappedTextFile(at url: URL, maxBytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let limit = min(maxBytes, maxPhysicalCrashReadBytes)
        let data = (try? handle.read(upToCount: limit + 1)) ?? Data()
        if data.count > limit {
            let text = String(decoding: data.prefix(limit), as: UTF8.self)
            return text + "\n… [truncated at \(limit) bytes]"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func pruneOldReplays(in baseDirectory: URL, maxAge: TimeInterval) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for item in items {
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff {
                try? fm.removeItem(at: item)
            }
        }
    }
}

/// Cancellation-aware async semaphore limiting concurrent tool executions
/// (used globally for heavy/lifecycle gates and per-device with `limit: 1`).
@MainActor
final class AsyncConcurrencyGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let limit: Int
    private var active = 0
    private var waiters: [Waiter] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    var isIdle: Bool {
        active == 0 && waiters.isEmpty
    }

    func withPermit<T>(_ operation: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async throws {
        if Task.isCancelled { throw CancellationError() }
        if active < limit {
            active += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: id)
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: index)
        removed.continuation.resume(throwing: CancellationError())
    }

    private func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
            return
        }
        active = max(0, active - 1)
    }
}
