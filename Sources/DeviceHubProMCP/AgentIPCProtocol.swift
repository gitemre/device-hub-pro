import Foundation

/// How a peer connected over the local IPC socket.
public enum AgentClientMode: String, Sendable, Equatable, Codable {
    case mcp
    case cli
}

/// Snapshot of a connected client for Settings UI and `doctor`.
public struct ConnectedAgentClient: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let name: String
    public let version: String
    public let mode: AgentClientMode
    public let connectedAt: Date

    public init(
        id: String,
        name: String,
        version: String,
        mode: AgentClientMode,
        connectedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.mode = mode
        self.connectedAt = connectedAt
    }
}

/// Messages sent from `dhp` (CLI or `dhp mcp`) to `DeviceHubProApp` over the
/// local Unix domain socket.
public enum AgentIPCRequest: Sendable, Equatable, Codable {
    case hello(clientName: String, clientVersion: String, mode: AgentClientMode)
    case ping(id: String)
    case callTool(id: String, name: String, arguments: [String: JSONValue])
    case cancel(id: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case id
        case clientName
        case clientVersion
        case mode
        case name
        case arguments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "hello":
            self = .hello(
                clientName: try container.decode(String.self, forKey: .clientName),
                clientVersion: try container.decode(String.self, forKey: .clientVersion),
                mode: try container.decode(AgentClientMode.self, forKey: .mode)
            )
        case "ping":
            self = .ping(id: try container.decode(String.self, forKey: .id))
        case "call_tool":
            self = .callTool(
                id: try container.decode(String.self, forKey: .id),
                name: try container.decode(String.self, forKey: .name),
                arguments: try container.decodeIfPresent([String: JSONValue].self, forKey: .arguments) ?? [:]
            )
        case "cancel":
            self = .cancel(id: try container.decode(String.self, forKey: .id))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown IPC request type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let name, let version, let mode):
            try container.encode("hello", forKey: .type)
            try container.encode(name, forKey: .clientName)
            try container.encode(version, forKey: .clientVersion)
            try container.encode(mode, forKey: .mode)
        case .ping(let id):
            try container.encode("ping", forKey: .type)
            try container.encode(id, forKey: .id)
        case .callTool(let id, let name, let arguments):
            try container.encode("call_tool", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(arguments, forKey: .arguments)
        case .cancel(let id):
            try container.encode("cancel", forKey: .type)
            try container.encode(id, forKey: .id)
        }
    }
}

/// Messages sent from `DeviceHubProApp` back to `dhp` over the local socket.
public enum AgentIPCResponse: Sendable, Equatable, Codable {
    case helloAck(serverVersion: String, protocolVersion: String)
    case pong(id: String)
    case toolResult(id: String, result: MCPCallToolResult)
    case protocolError(id: String?, code: Int, message: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case id
        case serverVersion
        case protocolVersion
        case result
        case code
        case message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "hello_ack":
            self = .helloAck(
                serverVersion: try container.decode(String.self, forKey: .serverVersion),
                protocolVersion: try container.decode(String.self, forKey: .protocolVersion)
            )
        case "pong":
            self = .pong(id: try container.decode(String.self, forKey: .id))
        case "tool_result":
            self = .toolResult(
                id: try container.decode(String.self, forKey: .id),
                result: try container.decode(MCPCallToolResult.self, forKey: .result)
            )
        case "protocol_error":
            self = .protocolError(
                id: try container.decodeIfPresent(String.self, forKey: .id),
                code: try container.decode(Int.self, forKey: .code),
                message: try container.decode(String.self, forKey: .message)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown IPC response type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .helloAck(let serverVersion, let protocolVersion):
            try container.encode("hello_ack", forKey: .type)
            try container.encode(serverVersion, forKey: .serverVersion)
            try container.encode(protocolVersion, forKey: .protocolVersion)
        case .pong(let id):
            try container.encode("pong", forKey: .type)
            try container.encode(id, forKey: .id)
        case .toolResult(let id, let result):
            try container.encode("tool_result", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(result, forKey: .result)
        case .protocolError(let id, let code, let message):
            try container.encode("protocol_error", forKey: .type)
            try container.encodeIfPresent(id, forKey: .id)
            try container.encode(code, forKey: .code)
            try container.encode(message, forKey: .message)
        }
    }
}

/// 4-byte big-endian length-prefixed framing for local Unix domain sockets.
/// Enforces maximum payload size before allocating a frame buffer.
public enum AgentIPCFraming {
    /// Maximum client-to-server payload: 1 MiB.
    public static let maxRequestBytes = 1 * 1024 * 1024
    /// Maximum server-to-client payload: 16 MiB (accommodates screenshots + logs).
    public static let maxResponseBytes = 16 * 1024 * 1024

    public enum FramingError: Error, Equatable, CustomStringConvertible {
        case payloadTooLarge(size: Int, limit: Int)
        case invalidLength

        public var description: String {
            switch self {
            case .payloadTooLarge(let size, let limit):
                return "IPC frame of \(size) bytes exceeds limit of \(limit) bytes"
            case .invalidLength:
                return "IPC frame declared zero length"
            }
        }
    }

    public static func encode<T: Encodable>(_ message: T, maxBytes: Int) throws -> Data {
        let payload = try JSONEncoder().encode(message)
        guard payload.count > 0 else { throw FramingError.invalidLength }
        guard payload.count <= maxBytes else {
            throw FramingError.payloadTooLarge(size: payload.count, limit: maxBytes)
        }
        var header = UInt32(payload.count).bigEndian
        var framed = Data(capacity: 4 + payload.count)
        withUnsafeBytes(of: &header) { framed.append(contentsOf: $0) }
        framed.append(payload)
        return framed
    }
}

/// Incremental decoder for 4-byte big-endian length-prefixed frames.
public struct AgentIPCFrameBuffer: Sendable {
    private var storage = Data()
    public let maxBytes: Int

    public init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    /// Appends raw socket bytes and extracts any complete frames.
    /// Throws immediately if a frame header declares a size exceeding `maxBytes`
    /// without waiting to buffer the oversized payload.
    public mutating func append(_ chunk: Data) throws -> [Data] {
        storage.append(chunk)
        var frames: [Data] = []
        while storage.count >= 4 {
            let length = storage.withUnsafeBytes { raw -> UInt32 in
                let b0 = UInt32(raw[0]) << 24
                let b1 = UInt32(raw[1]) << 16
                let b2 = UInt32(raw[2]) << 8
                let b3 = UInt32(raw[3])
                return b0 | b1 | b2 | b3
            }
            guard length > 0 else {
                throw AgentIPCFraming.FramingError.invalidLength
            }
            let frameLength = Int(length)
            guard frameLength <= maxBytes else {
                throw AgentIPCFraming.FramingError.payloadTooLarge(size: frameLength, limit: maxBytes)
            }
            guard storage.count >= 4 + frameLength else { break }
            let start = storage.startIndex + 4
            let end = start + frameLength
            frames.append(Data(storage[start..<end]))
            storage.removeSubrange(storage.startIndex..<end)
        }
        return frames
    }
}
