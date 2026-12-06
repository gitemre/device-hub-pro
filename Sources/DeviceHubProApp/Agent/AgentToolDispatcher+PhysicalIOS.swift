import CoreGraphics
import DeviceHubProKit
import DeviceHubProMCP
import Foundation

// MARK: - Phase 4: Physical iPhone Interactive Input & UI Tree Dispatch

extension AgentToolDispatcher {
    enum PhysicalAgentGateError: Error, CustomStringConvertible {
        case nonRetryable(String)
        case retryable(String)

        var isRetryable: Bool {
            if case .retryable = self { return true }
            return false
        }

        var description: String {
            switch self {
            case .nonRetryable(let msg), .retryable(let msg): return msg
            }
        }
    }

    struct PhysicalAgentContext {
        let entry: ApplePhysicalEntry
        let owner: DeviceWorkspace
        let viewSession: any PhysicalViewSession
        let geometry: PhysicalAgentGeometry
    }

    /// Enforces the full 5-layer physical iPhone consent & visibility gate:
    /// enabled & ready device + active, selected, visible Device Hub Pro window
    /// showing this iPhone's live view/preview with a valid upright frame size.
    func resolvePhysicalAgentContext(
        for entry: ApplePhysicalEntry,
        model: AppModel,
        waitForAutoStart: Bool = true
    ) async throws -> PhysicalAgentContext {
        guard entry.isEnabled, entry.state == .ready else {
            throw PhysicalAgentGateError.nonRetryable(
                "Physical device '\(entry.name)' is \(entry.stateLabel.lowercased()), not ready."
            )
        }
        guard let owner = model.registry.owner(of: .physicalApple(entry.udid)),
              owner.context.isPhysicalView,
              owner.contextIsSelection,
              owner.selectedDeviceHasSession,
              owner.window.isStageVisible,
              let viewSession = owner.physicalLive.session(for: entry.udid) else {
            throw PhysicalAgentGateError.nonRetryable(
                "Select '\(entry.name)' in a visible Device Hub Pro window so its live view is showing before sending interactive input or inspecting its UI tree."
            )
        }

        if waitForAutoStart {
            await owner.physicalControl.waitForAutoStartIfNeeded()
            // Re-verify after waiting in case the user closed or switched windows.
            guard owner.context.isPhysicalView,
                  owner.contextIsSelection,
                  owner.selectedDeviceHasSession,
                  owner.window.isStageVisible,
                  let freshSession = owner.physicalLive.session(for: entry.udid) else {
                throw PhysicalAgentGateError.nonRetryable(
                    "'\(entry.name)' is no longer visibly open in Device Hub Pro."
                )
            }
            return try makePhysicalAgentContext(entry: entry, owner: owner, viewSession: freshSession)
        }

        return try makePhysicalAgentContext(entry: entry, owner: owner, viewSession: viewSession)
    }

    private func makePhysicalAgentContext(
        entry: ApplePhysicalEntry,
        owner: DeviceWorkspace,
        viewSession: any PhysicalViewSession
    ) throws -> PhysicalAgentContext {
        guard let frameSize = viewSession.frames.currentSize,
              frameSize.width > 0, frameSize.height > 0 else {
            throw PhysicalAgentGateError.retryable(
                "Waiting for the first screen frame from '\(entry.name)'."
            )
        }
        let stagePose = viewSession.stagePose ?? owner.physicalControl.orientation
        let interfaceIsLandscape = viewSession.viewKind == .nativeLive
            ? viewSession.interfaceIsLandscape
            : (frameSize.width > frameSize.height)

        let geometry = PhysicalAgentGeometry(
            displayWidth: frameSize.width,
            displayHeight: frameSize.height,
            viewKind: viewSession.viewKind,
            stagePose: stagePose,
            interfaceIsLandscape: interfaceIsLandscape,
            portraitPoints: nil
        )
        return PhysicalAgentContext(
            entry: entry,
            owner: owner,
            viewSession: viewSession,
            geometry: geometry
        )
    }

    /// Ensures the public XCTest runner is ready for UI tree inspection on a
    /// physical iPhone. Enforces strict read-only guarantees: if the runner is
    /// already running, read-only calls (`get_ui_tree`, `wait_for_element`)
    /// succeed without `mcpAllowControlActions`; starting/building/installing the
    /// runner onto the phone requires `mcpAllowControlActions == true`.
    func ensurePhysicalUITreeRunner(
        for entry: ApplePhysicalEntry,
        model: AppModel
    ) async throws -> (context: PhysicalAgentContext, runner: any PhysicalControlling) {
        let context = try await resolvePhysicalAgentContext(for: entry, model: model)
        if !context.owner.physicalControl.isRunnerReady && !model.preferences.mcpAllowControlActions {
            throw PhysicalAgentGateError.nonRetryable(
                "Starting the signed XCTest UI-inspection runner on physical iPhone '\(entry.name)' requires Settings ▸ AI Agents (MCP & CLI) ▸ Allow AI agents to control devices."
            )
        }
        let runner: any PhysicalControlling
        do {
            runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PhysicalControlError {
            throw classifyPhysicalRunnerError(error)
        } catch {
            throw PhysicalAgentGateError.nonRetryable("\(error)")
        }

        // Re-verify visible-window consent after a potentially long runner build/start.
        let freshContext = try await resolvePhysicalAgentContext(for: entry, model: model, waitForAutoStart: false)
        return (freshContext, runner)
    }

    private func classifyPhysicalRunnerError(_ error: PhysicalControlError) -> PhysicalAgentGateError {
        switch error {
        case .busy, .runnerRestarted, .requestTimedOut:
            return .retryable(error.description)
        default:
            return .nonRetryable(error.description)
        }
    }

    // MARK: - Physical Tap

    func performPhysicalTap(
        deviceID: String,
        entry: ApplePhysicalEntry,
        rawX: Double,
        rawY: Double,
        mapper: AgentCoordinateMapper,
        durationMs: Int,
        count: Int,
        model: AppModel
    ) async -> MCPCallToolResult {
        let context: PhysicalAgentContext
        do {
            context = try await resolvePhysicalAgentContext(for: entry, model: model)
        } catch {
            return .error("\(error)")
        }

        let mapped: (x: Double, y: Double)
        do {
            mapped = try mapper.resolvePoint(
                x: rawX, y: rawY,
                displayWidth: context.geometry.displayWidth,
                displayHeight: context.geometry.displayHeight
            )
        } catch {
            return .error("\(error)")
        }

        do {
            let backend = try await executePhysicalTapPoint(
                point: CGPoint(x: mapped.x, y: mapped.y),
                context: context,
                rootPointsSize: nil,
                durationMs: durationMs,
                count: count
            )
            return .json([
                "device_id": .string(deviceID),
                "x": .int(Int64(mapped.x.rounded())),
                "y": .int(Int64(mapped.y.rounded())),
                "display_width": .int(Int64(context.geometry.displayWidth)),
                "display_height": .int(Int64(context.geometry.displayHeight)),
                "duration_ms": .int(Int64(durationMs)),
                "count": .int(Int64(count)),
                "backend": .string(backend),
            ] as [String: JSONValue])
        } catch is CancellationError {
            return .error("Request was cancelled.")
        } catch {
            return .error("Tap failed on '\(entry.name)': \(error)")
        }
    }

    /// Executes a tap at upright stage pixel `point` on `context`, preferring
    /// Fast Input (~20ms, zero Team ID) when active and orientation-unambiguous,
    /// and falling back to the public XCTest runner otherwise.
    func executePhysicalTapPoint(
        point: CGPoint,
        context: PhysicalAgentContext,
        rootPointsSize: CGSize?,
        durationMs: Int,
        count: Int
    ) async throws -> String {
        let normalizedStage = CGPoint(
            x: min(max(Double(point.x) / Double(context.geometry.displayWidth), 0), 1),
            y: min(max(Double(point.y) / Double(context.geometry.displayHeight), 0), 1)
        )

        if let fast = context.owner.physicalControl.fastInput,
           !context.owner.physicalControl.hasActiveUserTouch,
           let panelPoint = context.geometry.stageToFastPanel(point) {
            let holdMs = max(10, min(5000, durationMs == 0 ? 10 : durationMs))
            context.owner.physicalControl.flashAgentTouchFeedback(normalizedPoint: normalizedStage)
            do {
                for tapIndex in 0..<count {
                    if tapIndex > 0 {
                        try await Task.sleep(for: .milliseconds(60))
                    }
                    try await fast.tap(panelPoint, holdMs: holdMs)
                }
                return "fast_input"
            } catch let error as FastInputError {
                context.owner.physicalControl.noteAgentFastInputFailure(error)
                throw error
            }
        }

        let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: context.entry.udid)
        let portrait = await runner.portraitSize()
        let runnerGeometry = PhysicalAgentGeometry(
            displayWidth: context.geometry.displayWidth,
            displayHeight: context.geometry.displayHeight,
            viewKind: context.geometry.viewKind,
            stagePose: context.geometry.stagePose,
            interfaceIsLandscape: context.geometry.interfaceIsLandscape,
            portraitPoints: portrait
        )
        guard let runnerPoint = runnerGeometry.stageToRunnerPoints(point, rootPointsSize: rootPointsSize) else {
            throw PhysicalControlError.notReady
        }
        context.owner.physicalControl.flashAgentTouchFeedback(normalizedPoint: normalizedStage)
        let holdSeconds = durationMs > 0 ? Double(durationMs) / 1000.0 : 0
        try await runner.tap(runnerPoint, hold: holdSeconds, count: count)
        return "xctest_runner"
    }

    // MARK: - Physical Swipe

    func performPhysicalSwipe(
        deviceID: String,
        entry: ApplePhysicalEntry,
        rawFromX: Double,
        rawFromY: Double,
        rawToX: Double,
        rawToY: Double,
        mapper: AgentCoordinateMapper,
        durationMs: Int,
        model: AppModel
    ) async -> MCPCallToolResult {
        let context: PhysicalAgentContext
        do {
            context = try await resolvePhysicalAgentContext(for: entry, model: model)
        } catch {
            return .error("\(error)")
        }

        let start: (x: Double, y: Double)
        let end: (x: Double, y: Double)
        do {
            start = try mapper.resolvePoint(
                x: rawFromX, y: rawFromY, xName: "from_x", yName: "from_y",
                displayWidth: context.geometry.displayWidth,
                displayHeight: context.geometry.displayHeight
            )
            end = try mapper.resolvePoint(
                x: rawToX, y: rawToY, xName: "to_x", yName: "to_y",
                displayWidth: context.geometry.displayWidth,
                displayHeight: context.geometry.displayHeight
            )
        } catch {
            return .error("\(error)")
        }

        let startPt = CGPoint(x: start.x, y: start.y)
        let endPt = CGPoint(x: end.x, y: end.y)

        if let fast = context.owner.physicalControl.fastInput,
           !context.owner.physicalControl.hasActiveUserTouch,
           let panelStart = context.geometry.stageToFastPanel(startPt),
           let panelEnd = context.geometry.stageToFastPanel(endPt) {
            // Fast Input's `edge` verb targets the physical portrait panel's bottom edge only.
            let useEdge = panelStart.y >= 0.98
            do {
                try await fast.performSwipe(
                    from: panelStart,
                    to: panelEnd,
                    durationMs: durationMs,
                    useEdge: useEdge
                )
                return .json([
                    "device_id": .string(deviceID),
                    "from_x": .int(Int64(start.x.rounded())),
                    "from_y": .int(Int64(start.y.rounded())),
                    "to_x": .int(Int64(end.x.rounded())),
                    "to_y": .int(Int64(end.y.rounded())),
                    "display_width": .int(Int64(context.geometry.displayWidth)),
                    "display_height": .int(Int64(context.geometry.displayHeight)),
                    "duration_ms": .int(Int64(durationMs)),
                    "backend": .string("fast_input"),
                ] as [String: JSONValue])
            } catch is CancellationError {
                return .error("Request was cancelled.")
            } catch let error as FastInputError {
                context.owner.physicalControl.noteAgentFastInputFailure(error)
                return .error("Swipe failed on '\(entry.name)': \(error)")
            } catch {
                return .error("Swipe failed on '\(entry.name)': \(error)")
            }
        }

        do {
            let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
            let portrait = await runner.portraitSize()
            let runnerGeometry = PhysicalAgentGeometry(
                displayWidth: context.geometry.displayWidth,
                displayHeight: context.geometry.displayHeight,
                viewKind: context.geometry.viewKind,
                stagePose: context.geometry.stagePose,
                interfaceIsLandscape: context.geometry.interfaceIsLandscape,
                portraitPoints: portrait
            )
            guard let runnerFrom = runnerGeometry.stageToRunnerPoints(startPt),
                  let runnerTo = runnerGeometry.stageToRunnerPoints(endPt) else {
                return .error("Could not map swipe coordinates for '\(entry.name)'.")
            }
            try await runner.swipe(from: runnerFrom, to: runnerTo, duration: Double(durationMs) / 1000.0)
            return .json([
                "device_id": .string(deviceID),
                "from_x": .int(Int64(start.x.rounded())),
                "from_y": .int(Int64(start.y.rounded())),
                "to_x": .int(Int64(end.x.rounded())),
                "to_y": .int(Int64(end.y.rounded())),
                "display_width": .int(Int64(context.geometry.displayWidth)),
                "display_height": .int(Int64(context.geometry.displayHeight)),
                "duration_ms": .int(Int64(durationMs)),
                "backend": .string("xctest_runner"),
            ] as [String: JSONValue])
        } catch is CancellationError {
            return .error("Request was cancelled.")
        } catch {
            return .error("Swipe failed on '\(entry.name)': \(error)")
        }
    }

    // MARK: - Physical Type Text

    func performPhysicalTypeText(
        deviceID: String,
        entry: ApplePhysicalEntry,
        text: String,
        submit: Bool,
        model: AppModel
    ) async -> MCPCallToolResult {
        let context: PhysicalAgentContext
        do {
            context = try await resolvePhysicalAgentContext(for: entry, model: model)
        } catch {
            return .error("\(error)")
        }

        do {
            let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
            // Re-verify visible-window consent after runner startup.
            _ = try await resolvePhysicalAgentContext(for: entry, model: model, waitForAutoStart: false)
            let payloadText = submit ? text + "\n" : text
            try await runner.typeAuto(payloadText)
            return .json([
                "device_id": .string(deviceID),
                "characters_typed": .int(Int64(text.count)),
                "submitted": .bool(submit),
                "backend": .string("xctest_runner"),
            ] as [String: JSONValue])
        } catch is CancellationError {
            return .error("Request was cancelled.")
        } catch {
            return .error("Typing failed on '\(entry.name)': \(error)")
        }
    }

    // MARK: - Physical Press Button

    func performPhysicalPressButton(
        deviceID: String,
        entry: ApplePhysicalEntry,
        button: String,
        longPress: Bool,
        model: AppModel
    ) async -> MCPCallToolResult {
        switch button {
        case "back", "recents", "shake":
            return .error("Button '\(button)' is not supported on physical iPhones (use 'home' or 'app_switcher').")
        case "home", "app_switcher", "volume_up", "volume_down",
             "power", "lock", "wake", "siri",
             "enter", "delete", "escape", "tab":
            break
        default:
            return .error("Unknown button '\(button)'.")
        }

        let context: PhysicalAgentContext
        do {
            context = try await resolvePhysicalAgentContext(for: entry, model: model)
        } catch {
            return .error("\(error)")
        }

        // Siri always uses public XCUISiriService via the XCTest runner (AGENTS.md).
        if button == "siri" {
            do {
                let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
                try await runner.activateSiri(text: nil)
                return .json([
                    "device_id": .string(deviceID),
                    "button": .string(button),
                    "long_press": .bool(longPress),
                    "backend": .string("xctest_runner"),
                ] as [String: JSONValue])
            } catch is CancellationError {
                return .error("Request was cancelled.")
            } catch {
                return .error("Button 'siri' failed on '\(entry.name)': \(error)")
            }
        }

        // For `wake` and `lock`, check lock state first so toggling Side never
        // accidentally locks an already-unlocked phone on `wake`.
        if button == "wake" || button == "lock" {
            if let client = await model.physicalInventory.client(for: entry.udid),
               let lockState = try? await client.lockState().value {
                if button == "wake" && lockState.passcodeRequired == false {
                    return .json([
                        "device_id": .string(deviceID),
                        "button": .string(button),
                        "already_unlocked": .bool(true),
                        "note": .string("Device is already unlocked; Side button was not toggled."),
                    ] as [String: JSONValue])
                }
                if button == "lock" && lockState.passcodeRequired == true {
                    return .json([
                        "device_id": .string(deviceID),
                        "button": .string(button),
                        "already_locked": .bool(true),
                    ] as [String: JSONValue])
                }
            }
        }

        // Fast Input path for hardware buttons & layout-independent control keys.
        if let fast = context.owner.physicalControl.fastInput {
            let holdMs = longPress ? 800 : 60
            do {
                switch button {
                case "home":
                    if longPress {
                        let code = SimulatorHardwareButton.home.hidCode
                        try await fast.pressHID(page: code.page, usage: code.usage, holdMs: holdMs)
                    } else {
                        try await fast.button(.home)
                    }
                case "app_switcher":
                    try await fast.appSwitcher()
                case "volume_up":
                    if longPress {
                        let code = SimulatorHardwareButton.volumeUp.hidCode
                        try await fast.pressHID(page: code.page, usage: code.usage, holdMs: holdMs)
                    } else {
                        try await fast.button(.volumeUp)
                    }
                case "volume_down":
                    if longPress {
                        let code = SimulatorHardwareButton.volumeDown.hidCode
                        try await fast.pressHID(page: code.page, usage: code.usage, holdMs: holdMs)
                    } else {
                        try await fast.button(.volumeDown)
                    }
                case "power", "lock", "wake":
                    let code = SimulatorHardwareButton.side.hidCode
                    try await fast.pressHID(page: code.page, usage: code.usage, holdMs: button == "power" ? holdMs : 60)
                case "enter":
                    try await fast.key(usage: 0x28, action: .tap)
                case "delete":
                    try await fast.key(usage: 0x2A, action: .tap)
                case "escape":
                    try await fast.key(usage: 0x29, action: .tap)
                case "tab":
                    try await fast.key(usage: 0x2B, action: .tap)
                default:
                    break
                }
                return .json([
                    "device_id": .string(deviceID),
                    "button": .string(button),
                    "long_press": .bool(longPress),
                    "backend": .string("fast_input"),
                ] as [String: JSONValue])
            } catch is CancellationError {
                return .error("Request was cancelled.")
            } catch FastInputError.commandFailed(7, _) {
                // Button/keyboard socket unavailable: session ended, clear fast path and fall through to XCTest runner.
                context.owner.physicalControl.noteAgentFastInputFailure(
                    .commandFailed(code: 7, message: "fast input button/keyboard service unavailable")
                )
            } catch let error as FastInputError {
                context.owner.physicalControl.noteAgentFastInputFailure(error)
                return .error("Button '\(button)' failed on '\(entry.name)': \(error)")
            } catch {
                return .error("Button '\(button)' failed on '\(entry.name)': \(error)")
            }
        }

        // XCTest runner fallback for buttons supported by public XCTest API.
        do {
            switch button {
            case "home":
                let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
                try await runner.press(.home)
            case "volume_up":
                let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
                try await runner.press(.volumeUp)
            case "volume_down":
                let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
                try await runner.press(.volumeDown)
            case "app_switcher":
                let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
                try await runner.showAppSwitcher()
            case "enter":
                let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
                try await runner.typeAuto("\n")
            case "delete":
                let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
                try await runner.typeAuto("\u{8}")
            case "tab":
                let runner = try await context.owner.physicalControl.ensureRunnerForAgent(udid: entry.udid)
                try await runner.typeAuto("\t")
            case "power", "lock", "wake", "escape":
                return .error("Button '\(button)' on physical iPhone '\(entry.name)' requires Fast Input to be active.")
            default:
                return .error("Button '\(button)' is not supported on physical iPhones.")
            }
            return .json([
                "device_id": .string(deviceID),
                "button": .string(button),
                "long_press": .bool(longPress),
                "backend": .string("xctest_runner"),
            ] as [String: JSONValue])
        } catch is CancellationError {
            return .error("Request was cancelled.")
        } catch {
            return .error("Button '\(button)' failed on '\(entry.name)': \(error)")
        }
    }

    // MARK: - Physical UI Tree Fetch

    func fetchPhysicalUITree(
        deviceID: String,
        entry: ApplePhysicalEntry,
        model: AppModel,
        maxDepth: Int,
        maxTraversalNodes: Int,
        timeout: Duration
    ) async throws -> (snapshot: UIElementTreeSnapshot, rootPointsSize: CGSize) {
        // Ensure runner BEFORE acquiring global heavyGate / uiTreeGates so cold
        // xcodebuild never starves other devices' reads.
        let (context, runner) = try await ensurePhysicalUITreeRunner(for: entry, model: model)
        let effectiveTimeout = max(.seconds(12), timeout)
        let portrait = await runner.portraitSize()
        let geometry = PhysicalAgentGeometry(
            displayWidth: context.geometry.displayWidth,
            displayHeight: context.geometry.displayHeight,
            viewKind: context.geometry.viewKind,
            stagePose: context.geometry.stagePose,
            interfaceIsLandscape: context.geometry.interfaceIsLandscape,
            portraitPoints: portrait
        )

        let response: PhysicalControlUITreeResponse
        do {
            response = try await runUITreeDump(deviceID: deviceID) {
                try await runner.uiTree(
                    maxDepth: maxDepth,
                    maxNodes: maxTraversalNodes,
                    includeAlerts: true,
                    timeout: effectiveTimeout
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PhysicalControlError {
            throw classifyPhysicalRunnerError(error)
        } catch {
            throw PhysicalAgentGateError.retryable("\(error)")
        }

        let snapshot = PhysicalControlUITreeParser.toSnapshot(response, geometry: geometry)
        return (snapshot, response.rootPointsSize)
    }
}
