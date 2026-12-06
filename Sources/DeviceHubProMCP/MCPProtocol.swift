import Foundation

/// Protocol version constants for Model Context Protocol (MCP) stdio framing.
public enum MCPProtocolVersion {
    /// Supported protocol versions, newest first.
    public static let supported: [String] = [
        "2025-06-18",
        "2025-03-26",
        "2024-11-05",
    ]

    public static let latest: String = supported[0]

    /// Negotiates a protocol version: echoes the client's requested version
    /// when supported, otherwise returns our latest supported version.
    public static func negotiate(requested: String?) -> String {
        if let requested, supported.contains(requested) {
            return requested
        }
        return latest
    }
}

/// JSON-RPC 2.0 request/response identifier: either an integer or a string.
public enum JSONRPCID: Sendable, Hashable, Codable, CustomStringConvertible {
    case int(Int64)
    case string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let int = try? container.decode(Int64.self) {
            self = .int(int)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "JSON-RPC id must be an integer or string"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }

    public var description: String {
        switch self {
        case .int(let value): return String(value)
        case .string(let value): return value
        }
    }
}

/// Standard JSON-RPC 2.0 error codes.
public enum JSONRPCErrorCode {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603
}

public struct JSONRPCError: Sendable, Equatable, Codable {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct JSONRPCRequest: Sendable, Equatable, Codable {
    public let jsonrpc: String
    public let id: JSONRPCID?
    public let method: String
    public let params: JSONValue?

    public var isNotification: Bool { id == nil }

    public init(
        jsonrpc: String = "2.0",
        id: JSONRPCID? = nil,
        method: String,
        params: JSONValue? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct JSONRPCResponse: Sendable, Equatable, Codable {
    public let jsonrpc: String
    public let id: JSONRPCID?
    public let result: JSONValue?
    public let error: JSONRPCError?

    public init(id: JSONRPCID, result: JSONValue) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: JSONRPCID?, error: JSONRPCError) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }
}

// MARK: - MCP Domain Types

public struct MCPImplementationInfo: Sendable, Equatable, Codable {
    public let name: String
    public let version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

public struct MCPToolAnnotations: Sendable, Equatable, Codable {
    public let title: String?
    public let readOnlyHint: Bool
    public let destructiveHint: Bool
    public let idempotentHint: Bool
    public let openWorldHint: Bool

    public init(
        title: String? = nil,
        readOnlyHint: Bool,
        destructiveHint: Bool = false,
        idempotentHint: Bool,
        openWorldHint: Bool = false
    ) {
        self.title = title
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }
}

public struct MCPToolDefinition: Sendable, Equatable, Codable {
    public let name: String
    public let description: String
    public let inputSchema: JSONValue
    public let annotations: MCPToolAnnotations

    public init(
        name: String,
        description: String,
        inputSchema: JSONValue,
        annotations: MCPToolAnnotations
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
    }
}

public enum MCPContent: Sendable, Equatable, Codable {
    case text(String)
    case image(data: String, mimeType: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case data
        case mimeType
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "text":
            self = .text(try container.decode(String.self, forKey: .text))
        case "image":
            let data = try container.decode(String.self, forKey: .data)
            let mimeType = try container.decode(String.self, forKey: .mimeType)
            self = .image(data: data, mimeType: mimeType)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unsupported MCP content type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
        case .image(let data, let mimeType):
            try container.encode("image", forKey: .type)
            try container.encode(data, forKey: .data)
            try container.encode(mimeType, forKey: .mimeType)
        }
    }
}

public struct MCPCallToolResult: Sendable, Equatable, Codable {
    public let content: [MCPContent]
    public let isError: Bool?

    public init(content: [MCPContent], isError: Bool? = nil) {
        self.content = content
        self.isError = isError
    }

    public static func text(_ text: String, isError: Bool = false) -> MCPCallToolResult {
        MCPCallToolResult(content: [.text(text)], isError: isError ? true : nil)
    }

    public static func json<T: Encodable>(_ value: T, isError: Bool = false) -> MCPCallToolResult {
        do {
            let text = try JSONValue.encodeCompactJSON(value)
            return MCPCallToolResult(content: [.text(text)], isError: isError ? true : nil)
        } catch {
            return .error("Failed to encode tool result: \(error)")
        }
    }

    public static func error(_ message: String) -> MCPCallToolResult {
        MCPCallToolResult(content: [.text(message)], isError: true)
    }
}

// MARK: - MCP Prompts Types

public struct MCPPromptArgument: Sendable, Equatable, Codable {
    public let name: String
    public let description: String?
    public let required: Bool?

    public init(name: String, description: String? = nil, required: Bool? = nil) {
        self.name = name
        self.description = description
        self.required = required
    }
}

public struct MCPPromptDefinition: Sendable, Equatable, Codable {
    public let name: String
    public let title: String?
    public let description: String
    public let arguments: [MCPPromptArgument]?

    public init(
        name: String,
        title: String? = nil,
        description: String,
        arguments: [MCPPromptArgument]? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.arguments = arguments
    }
}

public struct MCPPromptMessage: Sendable, Equatable, Codable {
    public let role: String
    public let content: MCPContent

    public init(role: String, content: MCPContent) {
        self.role = role
        self.content = content
    }
}

public struct MCPGetPromptResult: Sendable, Equatable, Codable {
    public let description: String?
    public let messages: [MCPPromptMessage]

    public init(description: String? = nil, messages: [MCPPromptMessage]) {
        self.description = description
        self.messages = messages
    }
}
