import DeviceHubProMCP
import os
import XCTest

final class MCPStdioSessionTests: XCTestCase {
    func testInitializeNotificationsToolsListAndUnknownMethod() async throws {
        let emitted = OSAllocatedUnfairLock(initialState: [String]())
        let session = MCPStdioSession(
            serverVersion: "1.2.0",
            toolCaller: { _, _, _ in .text("unused") },
            emitLine: { line in
                emitted.withLock { $0.append(line) }
            }
        )

        // 1. Initialize with 2025-03-26
        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"Claude Code","version":"2.0"}}}"#)
        // 2. Notification MUST produce zero response
        session.handleIncomingLine(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        // 3. Ping with string ID
        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":"p-1","method":"ping"}"#)
        // 4. tools/list
        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        // 5. Unknown method
        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":3,"method":"bogus/method"}"#)

        let lines = emitted.withLock { $0 }
        XCTAssertEqual(lines.count, 4, "Notification must not emit a response")

        // All lines must be single-line NDJSON
        for line in lines {
            XCTAssertFalse(line.contains("\n"))
            XCTAssertFalse(line.contains("\r"))
        }

        let initResp = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(lines[0].utf8))
        XCTAssertEqual(initResp.id, .int(1))
        XCTAssertEqual(initResp.result?.objectValue?.string("protocolVersion"), "2025-03-26")
        XCTAssertEqual(initResp.result?.objectValue?["serverInfo"]?.objectValue?.string("name"), "device-hub-pro")

        let pingResp = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(lines[1].utf8))
        XCTAssertEqual(pingResp.id, .string("p-1"))
        XCTAssertNil(pingResp.error)

        let listResp = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(lines[2].utf8))
        let tools = listResp.result?.objectValue?["tools"]?.arrayValue ?? []
        XCTAssertEqual(tools.count, AgentToolCatalog.tools.count)

        let unknownResp = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(lines[3].utf8))
        XCTAssertEqual(unknownResp.error?.code, JSONRPCErrorCode.methodNotFound)
    }

    func testFullDuplexPingAndCancellationDuringSlowToolCall() async throws {
        let emitted = OSAllocatedUnfairLock(initialState: [String]())
        let cancelled = OSAllocatedUnfairLock(initialState: false)

        let session = MCPStdioSession(
            serverVersion: "1.2.0",
            toolCaller: { _, name, _ in
                if name == "doctor" {
                    do {
                        try await AgentDelay.wait(.seconds(5))
                        return .text("late")
                    } catch {
                        cancelled.withLock { $0 = true }
                        return .error("cancelled")
                    }
                }
                return .text("ok")
            },
            emitLine: { line in
                emitted.withLock { $0.append(line) }
            }
        )

        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":"slow","method":"tools/call","params":{"name":"doctor","arguments":{}}}"#)
        // Ping arrives while slow tool call is running -> must respond immediately.
        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":"ping-now","method":"ping"}"#)

        let immediately = emitted.withLock { $0 }
        XCTAssertEqual(immediately.count, 1)
        let pingResp = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(immediately[0].utf8))
        XCTAssertEqual(pingResp.id, .string("ping-now"))

        // Cancel the slow tool call via MCP notification.
        session.handleIncomingLine(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"slow","reason":"user"}}"#)
        await session.waitForInFlight()
        try await AgentDelay.wait(.milliseconds(50))

        XCTAssertTrue(cancelled.withLock { $0 })
        XCTAssertEqual(emitted.withLock { $0.count }, 1, "Cancelled request must not emit a response")
    }

    func testToolCallReturnsOperationalIsErrorWithoutProtocolError() async throws {
        let emitted = OSAllocatedUnfairLock(initialState: [String]())
        let session = MCPStdioSession(
            serverVersion: "1.2.0",
            toolCaller: { _, _, _ in
                .error("Device Hub Pro is not running.")
            },
            emitLine: { line in
                emitted.withLock { $0.append(line) }
            }
        )

        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"list_devices","arguments":{}}}"#)
        await session.waitForInFlight()

        let lines = emitted.withLock { $0 }
        XCTAssertEqual(lines.count, 1)
        let resp = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(lines[0].utf8))
        XCTAssertNil(resp.error)
        XCTAssertEqual(resp.result?.objectValue?.bool("isError"), true)
    }
}
