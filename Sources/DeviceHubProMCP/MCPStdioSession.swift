import Foundation
import os

/// Full-duplex Model Context Protocol (MCP) stdio session used by `dhp mcp`.
///
/// - Handles `initialize`, `notifications/initialized`, `ping`, and `tools/list`
///   locally so MCP clients remain healthy even before Device Hub Pro opens or
///   while it restarts.
/// - Dispatches `tools/call` concurrently via `toolCaller` (normally backed by
///   `LocalSocketClient`), forwarding `notifications/cancelled` to cancel the
///   in-flight Swift `Task` immediately without blocking incoming `ping` or
///   other requests.
/// - Encodes every response as strict single-line NDJSON through `emitLine`.
public final class MCPStdioSession: @unchecked Sendable {
    public typealias ToolCaller = @Sendable (_ requestID: String, _ name: String, _ arguments: [String: JSONValue]) async -> MCPCallToolResult
    public typealias ClientConnectedHook = @Sendable (_ clientInfo: MCPImplementationInfo) async -> Void
    public typealias LineEmitter = @Sendable (String) -> Void

    private let serverInfo: MCPImplementationInfo
    private let tools: [MCPToolDefinition]
    private let prompts: [MCPPromptDefinition]
    private let toolCaller: ToolCaller
    private let onClientInitialized: ClientConnectedHook?
    private let emitLine: LineEmitter

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var inFlight: [String: Task<Void, Never>] = [:]
        var clientInfo: MCPImplementationInfo?
    }

    public init(
        serverVersion: String,
        tools: [MCPToolDefinition] = AgentToolCatalog.tools,
        prompts: [MCPPromptDefinition] = AgentPromptCatalog.prompts,
        onClientInitialized: ClientConnectedHook? = nil,
        toolCaller: @escaping ToolCaller,
        emitLine: @escaping LineEmitter
    ) {
        self.serverInfo = MCPImplementationInfo(name: "device-hub-pro", version: serverVersion)
        self.tools = tools
        self.prompts = prompts
        self.onClientInitialized = onClientInitialized
        self.toolCaller = toolCaller
        self.emitLine = emitLine
    }

    /// Handles one incoming UTF-8 NDJSON line from stdin without blocking
    /// subsequent lines. Returns immediately after scheduling async work.
    public func handleIncomingLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let request: JSONRPCRequest
        do {
            request = try JSONDecoder().decode(JSONRPCRequest.self, from: Data(trimmed.utf8))
        } catch {
            emitResponse(JSONRPCResponse(
                id: nil,
                error: JSONRPCError(
                    code: JSONRPCErrorCode.parseError,
                    message: "Invalid JSON-RPC message: \(error.localizedDescription)"
                )
            ))
            return
        }

        guard request.jsonrpc == "2.0" else {
            if let id = request.id {
                emitResponse(JSONRPCResponse(
                    id: id,
                    error: JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "Expected jsonrpc 2.0")
                ))
            }
            return
        }

        // Notifications have no `id` and MUST NEVER receive a JSON-RPC response.
        if request.isNotification {
            handleNotification(request)
            return
        }

        guard let id = request.id else { return }

        switch request.method {
        case "initialize":
            handleInitialize(id: id, params: request.params)
        case "ping":
            emitResponse(JSONRPCResponse(id: id, result: .object([:])))
        case "tools/list":
            handleToolsList(id: id)
        case "tools/call":
            handleToolsCall(id: id, params: request.params)
        case "prompts/list":
            handlePromptsList(id: id)
        case "prompts/get":
            handlePromptsGet(id: id, params: request.params)
        default:
            emitResponse(JSONRPCResponse(
                id: id,
                error: JSONRPCError(
                    code: JSONRPCErrorCode.methodNotFound,
                    message: "Unknown method: \(request.method)"
                )
            ))
        }
    }

    /// Cancels all in-flight tool invocations (called on stdin EOF).
    public func cancelAll() {
        let tasks = stateLock.withLock { state -> [Task<Void, Never>] in
            let current = Array(state.inFlight.values)
            state.inFlight.removeAll()
            return current
        }
        for task in tasks {
            task.cancel()
        }
    }

    /// Waits for all currently scheduled tool invocations to finish (useful in
    /// unit tests and graceful shutdown).
    public func waitForInFlight() async {
        while true {
            let tasks = stateLock.withLock { Array($0.inFlight.values) }
            if tasks.isEmpty { return }
            for task in tasks {
                await task.value
            }
        }
    }

    // MARK: - Method Handlers

    private func handleNotification(_ request: JSONRPCRequest) {
        switch request.method {
        case "notifications/initialized":
            break
        case "notifications/cancelled":
            let cancelKey: String?
            if let obj = request.params?.objectValue, let rawID = obj["requestId"] {
                switch rawID {
                case .string(let s): cancelKey = s
                case .int(let n): cancelKey = String(n)
                default: cancelKey = nil
                }
            } else {
                cancelKey = nil
            }
            if let cancelKey {
                let task = stateLock.withLock { $0.inFlight.removeValue(forKey: cancelKey) }
                task?.cancel()
            }
        default:
            break
        }
    }

    private func handleInitialize(id: JSONRPCID, params: JSONValue?) {
        let paramsObj = params?.objectValue
        let requestedVersion = paramsObj?.string("protocolVersion")
        let negotiated = MCPProtocolVersion.negotiate(requested: requestedVersion)

        if let infoObj = paramsObj?["clientInfo"]?.objectValue,
           let name = infoObj.string("name") {
            let version = infoObj.string("version") ?? ""
            let info = MCPImplementationInfo(name: name, version: version)
            stateLock.withLock { $0.clientInfo = info }
            if let hook = onClientInitialized {
                Task { await hook(info) }
            }
        }

        let result: JSONValue = .object([
            "protocolVersion": .string(negotiated),
            "capabilities": .object([
                "tools": .object([
                    "listChanged": .bool(false),
                ]),
                "prompts": .object([
                    "listChanged": .bool(false),
                ]),
            ]),
            "serverInfo": .object([
                "name": .string(serverInfo.name),
                "version": .string(serverInfo.version),
            ]),
            "instructions": .string(
                "Device Hub Pro manages Android emulators/phones and iOS simulators/iPhones on this Mac. Always call list_devices first to discover explicit device_id values (never pass implicit selectors such as booted or all). Prefer get_ui_tree, tap_element, and wait_for_element for fast, accurate semantic inspection, tapping, and synchronization before falling back to screenshot + pixel tap. On physical iPhones, interactive input and UI inspection require the phone to be visibly open in a Device Hub Pro window (Fast Input handles touch/swipe/buttons; the signed XCTest runner handles typing, Siri, and UI trees). For coordinate-based tap/swipe from a screenshot, pass coordinate_space='normalized' (0...1) or include reference_width and reference_height matching screenshot returned_width/returned_height. Control tools require Settings ▸ AI Agents (MCP & CLI) ▸ Allow AI agents to control devices."
            ),
        ])
        emitResponse(JSONRPCResponse(id: id, result: result))
    }

    private func handleToolsList(id: JSONRPCID) {
        do {
            let encoded = try JSONEncoder().encode(tools)
            let toolsValue = try JSONDecoder().decode(JSONValue.self, from: encoded)
            emitResponse(JSONRPCResponse(
                id: id,
                result: .object(["tools": toolsValue])
            ))
        } catch {
            emitResponse(JSONRPCResponse(
                id: id,
                error: JSONRPCError(
                    code: JSONRPCErrorCode.internalError,
                    message: "Could not serialize tool catalog: \(error.localizedDescription)"
                )
            ))
        }
    }

    private func handlePromptsList(id: JSONRPCID) {
        do {
            let encoded = try JSONEncoder().encode(prompts)
            let promptsValue = try JSONDecoder().decode(JSONValue.self, from: encoded)
            emitResponse(JSONRPCResponse(
                id: id,
                result: .object(["prompts": promptsValue])
            ))
        } catch {
            emitResponse(JSONRPCResponse(
                id: id,
                error: JSONRPCError(
                    code: JSONRPCErrorCode.internalError,
                    message: "Could not serialize prompt catalog: \(error.localizedDescription)"
                )
            ))
        }
    }

    private func handlePromptsGet(id: JSONRPCID, params: JSONValue?) {
        guard let obj = params?.objectValue, let name = obj.string("name"), !name.isEmpty else {
            emitResponse(JSONRPCResponse(
                id: id,
                error: JSONRPCError(
                    code: JSONRPCErrorCode.invalidParams,
                    message: "prompts/get requires a non-empty 'name' string"
                )
            ))
            return
        }

        var stringArgs: [String: String] = [:]
        if let rawArgs = obj["arguments"] {
            guard let dict = rawArgs.objectValue else {
                emitResponse(JSONRPCResponse(
                    id: id,
                    error: JSONRPCError(
                        code: JSONRPCErrorCode.invalidParams,
                        message: "prompts/get 'arguments' must be a JSON object"
                    )
                ))
                return
            }
            for (k, v) in dict {
                switch v {
                case .string(let s): stringArgs[k] = s
                case .int(let n): stringArgs[k] = String(n)
                case .double(let d): stringArgs[k] = String(d)
                case .bool(let b): stringArgs[k] = b ? "true" : "false"
                case .null: break
                default:
                    emitResponse(JSONRPCResponse(
                        id: id,
                        error: JSONRPCError(
                            code: JSONRPCErrorCode.invalidParams,
                            message: "prompts/get argument '\(k)' must be a string"
                        )
                    ))
                    return
                }
            }
        }

        guard prompts.contains(where: { $0.name == name }) else {
            emitResponse(JSONRPCResponse(
                id: id,
                error: JSONRPCError(
                    code: JSONRPCErrorCode.invalidParams,
                    message: "Unknown prompt: \(name)"
                )
            ))
            return
        }

        do {
            let rendered = try AgentPromptCatalog.render(name: name, arguments: stringArgs)
            let data = try JSONEncoder().encode(rendered)
            let value = try JSONDecoder().decode(JSONValue.self, from: data)
            emitResponse(JSONRPCResponse(id: id, result: value))
        } catch let error as AgentPromptCatalog.PromptLookupError {
            emitResponse(JSONRPCResponse(
                id: id,
                error: JSONRPCError(
                    code: JSONRPCErrorCode.invalidParams,
                    message: error.description
                )
            ))
        } catch {
            emitResponse(JSONRPCResponse(
                id: id,
                error: JSONRPCError(
                    code: JSONRPCErrorCode.internalError,
                    message: "Could not encode prompt result: \(error.localizedDescription)"
                )
            ))
        }
    }

    private func handleToolsCall(id: JSONRPCID, params: JSONValue?) {
        guard let obj = params?.objectValue, let name = obj.string("name"), !name.isEmpty else {
            emitResponse(JSONRPCResponse(
                id: id,
                error: JSONRPCError(
                    code: JSONRPCErrorCode.invalidParams,
                    message: "tools/call requires a non-empty 'name' string"
                )
            ))
            return
        }

        guard tools.contains(where: { $0.name == name }) else {
            emitResponse(JSONRPCResponse(
                id: id,
                error: JSONRPCError(
                    code: JSONRPCErrorCode.invalidParams,
                    message: "Unknown tool: \(name)"
                )
            ))
            return
        }

        let arguments: [String: JSONValue]
        if let rawArgs = obj["arguments"] {
            guard let dict = rawArgs.objectValue else {
                emitResponse(JSONRPCResponse(
                    id: id,
                    error: JSONRPCError(
                        code: JSONRPCErrorCode.invalidParams,
                        message: "tools/call 'arguments' must be a JSON object"
                    )
                ))
                return
            }
            arguments = dict
        } else {
            arguments = [:]
        }

        let key = id.description
        let caller = toolCaller
        let task = Task { [weak self] in
            let result = await caller(key, name, arguments)
            guard let self else { return }
            let stillActive = self.stateLock.withLock { state -> Bool in
                state.inFlight.removeValue(forKey: key) != nil
            }
            guard stillActive, !Task.isCancelled else { return }
            do {
                let data = try JSONEncoder().encode(result)
                let value = try JSONDecoder().decode(JSONValue.self, from: data)
                self.emitResponse(JSONRPCResponse(id: id, result: value))
            } catch {
                self.emitResponse(JSONRPCResponse(
                    id: id,
                    error: JSONRPCError(
                        code: JSONRPCErrorCode.internalError,
                        message: "Could not encode tool result: \(error.localizedDescription)"
                    )
                ))
            }
        }

        let previous = stateLock.withLock { state -> Task<Void, Never>? in
            let prev = state.inFlight[key]
            state.inFlight[key] = task
            return prev
        }
        previous?.cancel()
    }

    private func emitResponse(_ response: JSONRPCResponse) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(response) else { return }
        let line = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        emitLine(line)
    }
}
