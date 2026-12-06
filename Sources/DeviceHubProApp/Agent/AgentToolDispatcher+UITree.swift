import CoreGraphics
import DeviceHubProKit
import DeviceHubProMCP
import Foundation

// MARK: - Phase 3 & 4: UI Tree & Semantic Element Targeting

extension AgentToolDispatcher {
    private static let defaultTraversalMaxNodes = 1500
    private static let defaultTraversalMaxDepth = 50

    // MARK: - 25. get_ui_tree

    func handleGetUITree(
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        let resolved: ResolvedAgentDevice
        do {
            let parsed = try AgentDeviceID.parse(arguments.string("device_id"))
            resolved = try AgentTargetResolver.resolve(parsed, in: model)
        } catch {
            return .error("\(error)")
        }

        let interactiveOnly: Bool
        let query: String?
        let outputFormat: UIElementTreeOutputFormat
        let maxDepth: Int
        let maxNodes: Int
        let includeBounds: Bool
        do {
            interactiveOnly = try strictBool(arguments, key: "interactive_only", default: false)
            query = try strictOptionalString(arguments, key: "query")
            let rawFormat = (try strictOptionalString(arguments, key: "format") ?? "flat").lowercased()
            guard let parsedFormat = UIElementTreeOutputFormat(rawValue: rawFormat) else {
                return .error("Invalid format '\(rawFormat)'. Expected 'flat' or 'tree'.")
            }
            outputFormat = parsedFormat
            maxDepth = try strictInt(arguments, key: "max_depth", default: 25, range: 1...50)
            maxNodes = try strictInt(arguments, key: "max_nodes", default: 150, range: 1...500)
            includeBounds = try strictBool(arguments, key: "include_bounds", default: true)
        } catch {
            return .error("\(error)")
        }

        let isFiltered = interactiveOnly || (query?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        let traversalDepth = isFiltered ? Self.defaultTraversalMaxDepth : maxDepth
        let screenCache = SimulatorScreenHandleCache()

        let fetched: FetchedUITree
        do {
            fetched = try await fetchUITreeSnapshot(
                resolved: resolved,
                model: model,
                maxDepth: traversalDepth,
                maxTraversalNodes: Self.defaultTraversalMaxNodes,
                timeout: .seconds(12),
                retryOnIdleError: true,
                screenCache: screenCache
            )
        } catch is CancellationError {
            return .error("Request was cancelled.")
        } catch {
            return .error("\(error)")
        }

        let formatted = UIElementTreeFormatter.format(
            snapshot: fetched.snapshot,
            format: outputFormat,
            interactiveOnly: interactiveOnly,
            query: query,
            maxDepth: maxDepth,
            maxNodes: maxNodes,
            includeBounds: includeBounds
        )

        struct GetUITreeResponseDTO: Encodable {
            let device_id: String
            let platform: String
            let format: String
            let display_width: Int
            let display_height: Int
            let total_visited: Int
            let returned_count: Int
            let truncated: Bool
            let elapsed_ms: Int
            let nodes: [UIElementNodeDTO]
        }

        return .json(GetUITreeResponseDTO(
            device_id: resolved.deviceID,
            platform: fetched.snapshot.platform,
            format: outputFormat.rawValue,
            display_width: fetched.snapshot.displayWidth,
            display_height: fetched.snapshot.displayHeight,
            total_visited: fetched.snapshot.totalVisited,
            returned_count: formatted.returnedCount,
            truncated: formatted.truncated,
            elapsed_ms: fetched.snapshot.elapsedMs,
            nodes: formatted.nodes
        ))
    }

    // MARK: - 26. tap_element

    func handleTapElement(
        resolved: ResolvedAgentDevice,
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        let parsedID: AgentDeviceID
        do {
            parsedID = try AgentDeviceID.parse(resolved.deviceID)
        } catch {
            return .error("\(error)")
        }

        let selector: UIElementSelector
        let hasExplicitIndex = arguments["index"] != nil
        let failIfAmbiguous: Bool
        let requireEnabled: Bool
        let durationMs: Int
        let count: Int
        let timeoutMs: Int
        do {
            selector = try parseSelector(arguments: arguments)
            failIfAmbiguous = try strictBool(arguments, key: "fail_if_ambiguous", default: false)
            requireEnabled = try strictBool(arguments, key: "require_enabled", default: true)
            durationMs = try strictInt(arguments, key: "duration_ms", default: 0, range: 0...5000)
            count = try strictInt(arguments, key: "count", default: 1, range: 1...3)
            timeoutMs = try strictInt(arguments, key: "timeout_ms", default: 0, range: 0...15000)
        } catch {
            return .error("\(error)")
        }

        // Warm up the physical iPhone runner BEFORE starting the poll deadline so
        // a cold first-time runner build/launch does not consume `timeout_ms`.
        if case .iosPhysical(let entry) = resolved {
            do {
                _ = try await ensurePhysicalUITreeRunner(for: entry, model: model)
            } catch is CancellationError {
                return .error("Request was cancelled.")
            } catch {
                return .error("\(error)")
            }
        }

        let start = ContinuousClock.now
        let deadline = start + .milliseconds(timeoutMs)
        let pollInterval: Duration = .milliseconds(400)
        let screenCache = SimulatorScreenHandleCache()

        var lastFailureReason: String?
        var attempts = 0

        while true {
            if Task.isCancelled {
                return .error("Request was cancelled.")
            }
            guard model.preferences.mcpAllowControlActions else {
                return .error(
                    "Device control is turned off for AI agents. Enable Settings ▸ AI Agents (MCP & CLI) ▸ Allow AI agents to control devices."
                )
            }
            let currentResolved: ResolvedAgentDevice
            do {
                currentResolved = try AgentTargetResolver.resolve(parsedID, in: model)
            } catch {
                return .error("\(error)")
            }

            attempts += 1
            let now = ContinuousClock.now
            let remaining = deadline - now
            let dumpTimeout: Duration = timeoutMs > 0
                ? max(.seconds(2), min(.seconds(10), remaining + .seconds(2)))
                : .seconds(12)

            let fetched: FetchedUITree
            do {
                fetched = try await fetchUITreeSnapshot(
                    resolved: currentResolved,
                    model: model,
                    maxDepth: Self.defaultTraversalMaxDepth,
                    maxTraversalNodes: Self.defaultTraversalMaxNodes,
                    timeout: dumpTimeout,
                    retryOnIdleError: timeoutMs == 0,
                    screenCache: screenCache
                )
            } catch is CancellationError {
                return .error("Request was cancelled.")
            } catch let error as UITreeFetchError where !error.isRetryable {
                return .error("\(error)")
            } catch {
                lastFailureReason = "\(error)"
                if timeoutMs == 0 || ContinuousClock.now >= deadline {
                    return .error(lastFailureReason!)
                }
                do {
                    try await Task.sleep(for: min(pollInterval, max(.milliseconds(50), deadline - ContinuousClock.now)))
                } catch {
                    return .error("Request was cancelled.")
                }
                continue
            }

            let matches = UIElementMatcher.findMatches(
                in: fetched.snapshot,
                selector: selector,
                deduplicateAncestors: true
            )

            if matches.isEmpty {
                lastFailureReason = "No UI element matching \(selector.summaryDescription) was found on '\(currentResolved.deviceID)'."
            } else if failIfAmbiguous && !hasExplicitIndex && matches.count > 1 {
                let candidates = matches.prefix(5).enumerated().map { idx, match in
                    let label = match.node.text ?? match.node.label ?? match.node.identifier ?? "(unlabelled)"
                    let boundsText = match.node.bounds.map { "(\($0.x),\($0.y) \($0.width)x\($0.height))" } ?? "(no bounds)"
                    return "[\(idx)] \(match.node.role.rawValue) '\(label)' \(boundsText)"
                }.joined(separator: "; ")
                return .error(
                    "Ambiguous selector (\(selector.summaryDescription)): \(matches.count) elements matched. Specify 'index' or narrow the selector. Candidates: \(candidates)"
                )
            } else if selector.index >= matches.count {
                lastFailureReason = "Selector (\(selector.summaryDescription)) matched \(matches.count) element(s), but index \(selector.index) is out of range."
            } else {
                let chosen = matches[selector.index]
                if requireEnabled && !chosen.node.effectiveEnabled {
                    lastFailureReason = "Matched element (\(selector.summaryDescription)) is currently disabled (pass require_enabled=false to force tap)."
                } else if let visible = chosen.node.bounds?.clipped(
                    displayWidth: fetched.snapshot.displayWidth,
                    displayHeight: fetched.snapshot.displayHeight
                ) {
                    // Re-resolve one last time before dispatching the tap (zero TOCTOU).
                    guard model.preferences.mcpAllowControlActions else {
                        return .error(
                            "Device control is turned off for AI agents. Enable Settings ▸ AI Agents (MCP & CLI) ▸ Allow AI agents to control devices."
                        )
                    }
                    let finalResolved: ResolvedAgentDevice
                    do {
                        finalResolved = try AgentTargetResolver.resolve(parsedID, in: model)
                    } catch {
                        return .error("\(error)")
                    }
                    let point = visible.center
                    let waitedMs = elapsedMilliseconds(since: start)
                    return await executeTapOnMatchedElement(
                        resolved: finalResolved,
                        point: point,
                        snapshot: fetched.snapshot,
                        simulatorGeometry: fetched.simulatorGeometry,
                        physicalRootPointsSize: fetched.physicalRootPointsSize,
                        matchCount: matches.count,
                        matchedIndex: selector.index,
                        matchedNode: chosen.node,
                        durationMs: durationMs,
                        count: count,
                        waitedMs: waitedMs,
                        model: model
                    )
                } else {
                    lastFailureReason = "Matched element (\(selector.summaryDescription)) is off-screen or zero-sized; scroll it into view first."
                }
            }

            if timeoutMs == 0 || ContinuousClock.now >= deadline {
                let waitedMs = elapsedMilliseconds(since: start)
                let suffix = timeoutMs > 0 ? " (after \(waitedMs) ms, \(attempts) check(s))" : ""
                return .error((lastFailureReason ?? "Element not found.") + suffix)
            }

            let sleepDuration = min(pollInterval, max(.milliseconds(50), deadline - ContinuousClock.now))
            do {
                try await Task.sleep(for: sleepDuration)
            } catch {
                return .error("Request was cancelled.")
            }
        }
    }

    // MARK: - 27. wait_for_element

    func handleWaitForElement(
        arguments: [String: JSONValue],
        model: AppModel
    ) async -> MCPCallToolResult {
        let parsedID: AgentDeviceID
        let initialResolved: ResolvedAgentDevice
        do {
            parsedID = try AgentDeviceID.parse(arguments.string("device_id"))
            initialResolved = try AgentTargetResolver.resolve(parsedID, in: model)
        } catch {
            return .error("\(error)")
        }

        let selector: UIElementSelector
        let wantedState: String
        let timeoutMs: Int
        let pollIntervalMs: Int
        do {
            selector = try parseSelector(arguments: arguments)
            wantedState = (try strictOptionalString(arguments, key: "state") ?? "present").lowercased()
            guard wantedState == "present" || wantedState == "absent" else {
                return .error("Invalid state '\(wantedState)'. Expected 'present' or 'absent'.")
            }
            timeoutMs = try strictInt(arguments, key: "timeout_ms", default: 5000, range: 100...30000)
            pollIntervalMs = try strictInt(arguments, key: "poll_interval_ms", default: 400, range: 150...2000)
        } catch {
            return .error("\(error)")
        }

        // Warm up the physical iPhone runner BEFORE starting the poll deadline so
        // a cold first-time runner build/launch does not consume `timeout_ms`.
        if case .iosPhysical(let entry) = initialResolved {
            do {
                _ = try await ensurePhysicalUITreeRunner(for: entry, model: model)
            } catch is CancellationError {
                return .error("Request was cancelled.")
            } catch {
                return .error("\(error)")
            }
        }

        let start = ContinuousClock.now
        let deadline = start + .milliseconds(timeoutMs)
        let pollInterval: Duration = .milliseconds(pollIntervalMs)
        let screenCache = SimulatorScreenHandleCache()

        var attempts = 0
        var lastMatchCount = 0
        var lastError: String?

        struct WaitSuccessDTO: Encodable {
            let device_id: String
            let matched: Bool
            let state: String
            let elapsed_ms: Int
            let attempts: Int
            let match_count: Int
            let element: UIElementNodeDTO?
        }

        struct WaitTimeoutDTO: Encodable {
            let device_id: String
            let matched: Bool
            let timed_out: Bool
            let state: String
            let elapsed_ms: Int
            let attempts: Int
            let last_match_count: Int
            let last_error: String?
            let message: String
        }

        while true {
            if Task.isCancelled {
                return .error("Request was cancelled.")
            }

            let resolved: ResolvedAgentDevice
            do {
                resolved = try AgentTargetResolver.resolve(parsedID, in: model)
            } catch {
                return .error("\(error)")
            }

            attempts += 1
            let remaining = deadline - ContinuousClock.now
            let dumpTimeout = max(.seconds(2), min(.seconds(10), remaining + .seconds(2)))

            do {
                let fetched = try await fetchUITreeSnapshot(
                    resolved: resolved,
                    model: model,
                    maxDepth: Self.defaultTraversalMaxDepth,
                    maxTraversalNodes: Self.defaultTraversalMaxNodes,
                    timeout: dumpTimeout,
                    retryOnIdleError: false,
                    screenCache: screenCache
                )
                lastError = nil
                let matches = UIElementMatcher.findMatches(
                    in: fetched.snapshot,
                    selector: selector,
                    deduplicateAncestors: false
                )
                lastMatchCount = matches.count

                if wantedState == "present" {
                    if selector.index < matches.count {
                        let matched = matches[selector.index]
                        return .json(WaitSuccessDTO(
                            device_id: resolved.deviceID,
                            matched: true,
                            state: wantedState,
                            elapsed_ms: elapsedMilliseconds(since: start),
                            attempts: attempts,
                            match_count: matches.count,
                            element: UIElementNodeDTO(node: matched.node, depth: matched.depth, includeBounds: true)
                        ))
                    }
                } else {
                    // Only a valid snapshot with zero matches satisfies 'absent';
                    // transient dump failures never count as absent.
                    if matches.isEmpty {
                        return .json(WaitSuccessDTO(
                            device_id: resolved.deviceID,
                            matched: true,
                            state: wantedState,
                            elapsed_ms: elapsedMilliseconds(since: start),
                            attempts: attempts,
                            match_count: 0,
                            element: nil
                        ))
                    }
                }
            } catch is CancellationError {
                return .error("Request was cancelled.")
            } catch let error as UITreeFetchError where !error.isRetryable {
                return .error("\(error)")
            } catch {
                lastError = "\(error)"
            }

            if ContinuousClock.now >= deadline {
                let elapsed = elapsedMilliseconds(since: start)
                var message = "Timed out after \(elapsed) ms waiting for element (\(selector.summaryDescription)) to become \(wantedState) on '\(initialResolved.deviceID)'."
                if let lastError {
                    message += " Last error: \(lastError)"
                }
                return .json(WaitTimeoutDTO(
                    device_id: initialResolved.deviceID,
                    matched: false,
                    timed_out: true,
                    state: wantedState,
                    elapsed_ms: elapsed,
                    attempts: attempts,
                    last_match_count: lastMatchCount,
                    last_error: lastError,
                    message: message
                ), isError: true)
            }

            let sleepDuration = min(pollInterval, max(.milliseconds(50), deadline - ContinuousClock.now))
            do {
                try await Task.sleep(for: sleepDuration)
            } catch {
                return .error("Request was cancelled.")
            }
        }
    }

    // MARK: - Shared UI Tree Fetch & Tap Execution

    private enum UITreeFetchError: Error, CustomStringConvertible {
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

    private struct FetchedUITree {
        let snapshot: UIElementTreeSnapshot
        let simulatorGeometry: SimulatorDirectInput.Geometry?
        let physicalRootPointsSize: CGSize?
    }

    /// Reuses a resolved `SimulatorScreenBridging` handle across iterations of
    /// a `wait_for_element` or `tap_element` poll loop so each poll calls fast
    /// `currentProperties()` instead of repeating `SimDeviceSet` resolution.
    private final class SimulatorScreenHandleCache: @unchecked Sendable {
        private var cachedKey: (udid: String, screenID: UInt32)?
        private var cachedScreen: (any SimulatorScreenBridging)?
        private let queue = DispatchQueue(label: "com.devicehubpro.agent.ui-tree-geometry", qos: .userInitiated)

        func readGeometry(
            bridge: any SimulatorBridging,
            address: SimulatorAddress,
            panel: SimulatorSessionPanel,
            fallbackNativeSize: (width: Int, height: Int)?
        ) async -> SimulatorDirectInput.Geometry {
            await withCheckedContinuation { continuation in
                queue.async { [self] in
                    let screen: (any SimulatorScreenBridging)?
                    if let cachedKey, cachedKey.udid == address.udid, cachedKey.screenID == panel.screenID, let existing = cachedScreen {
                        screen = existing
                    } else if let fresh = try? bridge.makeScreen(for: address, screenID: panel.screenID) {
                        self.cachedKey = (address.udid, panel.screenID)
                        self.cachedScreen = fresh
                        screen = fresh
                    } else {
                        screen = nil
                    }
                    if let screen, let props = try? screen.currentProperties() {
                        let rotation = SimulatorFrameRotation(uiOrientation: props.uiOrientation)
                        let nativeW = props.pixelWidth > 0 ? props.pixelWidth : (fallbackNativeSize?.width ?? 0)
                        let nativeH = props.pixelHeight > 0 ? props.pixelHeight : (fallbackNativeSize?.height ?? 0)
                        let displayed = rotation.displaySize(nativeWidth: nativeW, nativeHeight: nativeH)
                        continuation.resume(returning: SimulatorDirectInput.Geometry(
                            displayWidth: displayed.width,
                            displayHeight: displayed.height,
                            rotation: rotation
                        ))
                        return
                    }
                    continuation.resume(returning: SimulatorDirectInput.Geometry(
                        displayWidth: fallbackNativeSize?.width ?? 0,
                        displayHeight: fallbackNativeSize?.height ?? 0,
                        rotation: .upright
                    ))
                }
            }
        }
    }

    private func fetchUITreeSnapshot(
        resolved: ResolvedAgentDevice,
        model: AppModel,
        maxDepth: Int,
        maxTraversalNodes: Int,
        timeout: Duration,
        retryOnIdleError: Bool,
        screenCache: SimulatorScreenHandleCache
    ) async throws -> FetchedUITree {
        switch resolved {
        case .androidStoppedAvd(let card):
            throw UITreeFetchError.nonRetryable("Android AVD '\(card.name)' is stopped. Boot it first with boot_device.")

        case .androidOnline(let device, _):
            guard device.isOnline else {
                throw UITreeFetchError.nonRetryable("Android device '\(device.serial)' is \(device.state), not online.")
            }
            guard let adb = model.adbClient, adb.isResolved else {
                throw UITreeFetchError.nonRetryable("Android adb is not available.")
            }
            guard let size = await androidLogicalDisplaySize(device: device, model: model) else {
                throw UITreeFetchError.nonRetryable("Could not determine Android display size for '\(device.serial)'.")
            }
            let snapshot: UIElementTreeSnapshot
            do {
                snapshot = try await runUITreeDump(deviceID: resolved.deviceID) {
                    try await adb.dumpUITree(
                        serial: device.serial,
                        displayWidth: size.width,
                        displayHeight: size.height,
                        maxDepth: maxDepth,
                        maxTraversalNodes: maxTraversalNodes,
                        timeout: timeout,
                        retryOnIdleError: retryOnIdleError
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw UITreeFetchError.retryable("\(error)")
            }
            return FetchedUITree(snapshot: snapshot, simulatorGeometry: nil, physicalRootPointsSize: nil)

        case .iosSimulator(let entry):
            guard entry.device.isBooted else {
                throw UITreeFetchError.nonRetryable("iOS simulator '\(entry.name)' is stopped. Boot it first with boot_device.")
            }
            if SimulatorAccessibility.isDisabled() {
                throw UITreeFetchError.nonRetryable(SimulatorAccessibilityReaderError.disabledByEnvironment.description)
            }
            guard model.simulators.bridgeVerdict().allowsBridge,
                  !model.simulators.bridgeIsStale(),
                  let bridge = model.simulators.bridge else {
                throw UITreeFetchError.nonRetryable("iOS simulator accessibility bridge is not ready for '\(entry.name)'.")
            }

            if let typeID = entry.deviceTypeIdentifier, model.simulators.displayShapes[typeID] == nil {
                await model.simulators.loadDisplayShape(for: entry)
            }

            let address = SimulatorAddress(
                udid: entry.udid,
                deviceSetPath: model.simulators.deviceSet?.path
            )
            let panel = model.simulators.sessionPanel(for: entry)
            let scale = model.simulators.displayScale(for: entry)

            // Read fresh geometry: prefer active mirror session's live published
            // geometry, else cached SimScreen.currentProperties().
            let geometry: SimulatorDirectInput.Geometry
            let owner = model.registry.owner(of: .apple(entry.udid))
            if let session = owner?.mirror.session as? SimulatorMirrorSession,
               owner?.context.isPhysicalView == false,
               session.isRunning,
               let published = session.publishedDisplayGeometry,
               published.displayWidth > 0, published.displayHeight > 0 {
                geometry = published
            } else {
                let fallbackShape = model.simulators.displayShape(for: entry)
                let fallbackSize = fallbackShape.map { (width: Int($0.naturalSize.width), height: Int($0.naturalSize.height)) }
                geometry = await screenCache.readGeometry(
                    bridge: bridge,
                    address: address,
                    panel: panel,
                    fallbackNativeSize: fallbackSize
                )
            }

            guard geometry.displayWidth > 0, geometry.displayHeight > 0 else {
                throw UITreeFetchError.retryable("Could not determine display dimensions for iOS simulator '\(entry.name)'.")
            }

            let timeoutSeconds = max(1.0, min(10.0, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18))
            let reader = SimulatorAccessibilityReader(bridge: bridge)
            let snapshot: UIElementTreeSnapshot
            do {
                snapshot = try await runUITreeDump(deviceID: resolved.deviceID) {
                    try await reader.readUITree(
                        address: address,
                        geometry: geometry,
                        scale: scale,
                        displayID: 0,
                        maxDepth: maxDepth,
                        maxTraversalNodes: maxTraversalNodes,
                        elementTimeout: 5.0,
                        queryTimeout: timeoutSeconds
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as SimulatorAccessibilityReaderError {
                if case .disabledByEnvironment = error {
                    throw UITreeFetchError.nonRetryable(error.description)
                }
                if case .bridgeError(let bridgeErr) = error,
                   bridgeErr.kind == .apiUnavailable || bridgeErr.kind == .loadFailed || bridgeErr.kind == .deviceNotFound || bridgeErr.kind == .deviceNotBooted {
                    throw UITreeFetchError.nonRetryable(error.description)
                }
                throw UITreeFetchError.retryable(error.description)
            } catch {
                throw UITreeFetchError.retryable("\(error)")
            }
            return FetchedUITree(snapshot: snapshot, simulatorGeometry: geometry, physicalRootPointsSize: nil)

        case .iosPhysical(let entry):
            do {
                let result = try await fetchPhysicalUITree(
                    deviceID: resolved.deviceID,
                    entry: entry,
                    model: model,
                    maxDepth: maxDepth,
                    maxTraversalNodes: maxTraversalNodes,
                    timeout: timeout
                )
                return FetchedUITree(
                    snapshot: result.snapshot,
                    simulatorGeometry: nil,
                    physicalRootPointsSize: result.rootPointsSize
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as PhysicalAgentGateError {
                throw error.isRetryable
                    ? UITreeFetchError.retryable(error.description)
                    : UITreeFetchError.nonRetryable(error.description)
            } catch {
                throw UITreeFetchError.retryable("\(error)")
            }
        }
    }

    private func executeTapOnMatchedElement(
        resolved: ResolvedAgentDevice,
        point: UIElementPoint,
        snapshot: UIElementTreeSnapshot,
        simulatorGeometry: SimulatorDirectInput.Geometry?,
        physicalRootPointsSize: CGSize?,
        matchCount: Int,
        matchedIndex: Int,
        matchedNode: UIElementNode,
        durationMs: Int,
        count: Int,
        waitedMs: Int,
        model: AppModel
    ) async -> MCPCallToolResult {
        struct TapElementResponseDTO: Encodable {
            let device_id: String
            let tapped: UIElementPoint
            let display_width: Int
            let display_height: Int
            let duration_ms: Int
            let count: Int
            let match_count: Int
            let matched_index: Int
            let waited_ms: Int
            let element: UIElementNodeDTO
            let backend: String?
            let warning: String?
        }

        var warning: String?
        var backend: String?

        switch resolved {
        case .androidOnline(let device, _):
            guard let adb = model.adbClient, adb.isResolved else {
                return .error("Android adb is not available.")
            }
            let wakefulness = await adb.wakefulness(serial: device.serial)
            do {
                try await adb.tap(
                    serial: device.serial,
                    x: point.x,
                    y: point.y,
                    durationMs: durationMs,
                    count: count
                )
            } catch {
                return .error("Tap failed on '\(device.serial)': \(error)")
            }
            if let wakefulness, wakefulness != .awake {
                warning = "Device screen is currently \(wakefulness.rawValue); send press_button('wake') if the tap had no visible effect."
            }

        case .iosSimulator(let entry):
            guard let target = await resolveSimulatorInputTarget(for: entry, model: model) else {
                return .error("iOS simulator interactive input bridge is unavailable for '\(entry.name)'.")
            }
            let effectiveGeometry = simulatorGeometry ?? target.geometry
            do {
                switch target.route {
                case .liveSession(let session):
                    try await session.performTap(
                        displayX: Double(point.x),
                        displayY: Double(point.y),
                        displayWidth: effectiveGeometry.displayWidth,
                        displayHeight: effectiveGeometry.displayHeight,
                        rotation: effectiveGeometry.rotation,
                        durationMs: durationMs,
                        count: count
                    )
                case .direct(let direct, let address, let panel):
                    try await direct.tap(
                        address: address,
                        panel: panel,
                        displayX: Double(point.x),
                        displayY: Double(point.y),
                        displayWidth: effectiveGeometry.displayWidth,
                        displayHeight: effectiveGeometry.displayHeight,
                        rotation: effectiveGeometry.rotation,
                        durationMs: durationMs,
                        count: count
                    )
                }
            } catch {
                return .error("Tap failed on '\(entry.name)': \(error)")
            }

        case .iosPhysical(let entry):
            do {
                let context = try await resolvePhysicalAgentContext(
                    for: entry,
                    model: model,
                    waitForAutoStart: false
                )
                backend = try await executePhysicalTapPoint(
                    point: CGPoint(x: Double(point.x), y: Double(point.y)),
                    context: context,
                    rootPointsSize: physicalRootPointsSize,
                    durationMs: durationMs,
                    count: count
                )
            } catch is CancellationError {
                return .error("Request was cancelled.")
            } catch {
                return .error("Tap failed on '\(entry.name)': \(error)")
            }

        case .androidStoppedAvd:
            return .error("Device '\(resolved.deviceID)' cannot receive element taps.")
        }

        return .json(TapElementResponseDTO(
            device_id: resolved.deviceID,
            tapped: point,
            display_width: snapshot.displayWidth,
            display_height: snapshot.displayHeight,
            duration_ms: durationMs,
            count: count,
            match_count: matchCount,
            matched_index: matchedIndex,
            waited_ms: waitedMs,
            element: UIElementNodeDTO(node: matchedNode, includeBounds: true),
            backend: backend,
            warning: warning
        ))
    }

    // MARK: - Strict Argument Validation Helpers

    private enum ArgumentValidationError: Error, CustomStringConvertible {
        case wrongType(key: String, expected: String)
        case outOfRange(key: String, value: Int, range: ClosedRange<Int>)

        var description: String {
            switch self {
            case .wrongType(let key, let expected):
                return "Parameter '\(key)' must be a \(expected)."
            case .outOfRange(let key, let value, let range):
                return "Parameter '\(key)' (\(value)) must be between \(range.lowerBound) and \(range.upperBound)."
            }
        }
    }

    private func strictOptionalString(_ arguments: [String: JSONValue], key: String) throws -> String? {
        guard let raw = arguments[key] else { return nil }
        if case .null = raw { return nil }
        guard case .string(let value) = raw else {
            throw ArgumentValidationError.wrongType(key: key, expected: "string")
        }
        return value
    }

    private func strictBool(_ arguments: [String: JSONValue], key: String, default fallback: Bool) throws -> Bool {
        guard let raw = arguments[key] else { return fallback }
        if case .null = raw { return fallback }
        guard case .bool(let value) = raw else {
            throw ArgumentValidationError.wrongType(key: key, expected: "boolean")
        }
        return value
    }

    private func strictInt(
        _ arguments: [String: JSONValue],
        key: String,
        default fallback: Int,
        range: ClosedRange<Int>
    ) throws -> Int {
        guard let raw = arguments[key] else { return fallback }
        if case .null = raw { return fallback }
        guard case .int(let value) = raw else {
            throw ArgumentValidationError.wrongType(key: key, expected: "integer")
        }
        let intVal = Int(value)
        guard range.contains(intVal) else {
            throw ArgumentValidationError.outOfRange(key: key, value: intVal, range: range)
        }
        return intVal
    }

    private func parseSelector(arguments: [String: JSONValue]) throws -> UIElementSelector {
        let text = try strictOptionalString(arguments, key: "text")
        let label = try strictOptionalString(arguments, key: "label")
        let id = try strictOptionalString(arguments, key: "id")
        let role = try strictOptionalString(arguments, key: "role")
        let exact = try strictBool(arguments, key: "exact", default: false)
        let index = try strictInt(arguments, key: "index", default: 0, range: 0...100)
        return try UIElementSelector(
            text: text,
            label: label,
            id: id,
            role: role,
            exact: exact,
            index: index
        )
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return max(
            0,
            Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        )
    }
}
