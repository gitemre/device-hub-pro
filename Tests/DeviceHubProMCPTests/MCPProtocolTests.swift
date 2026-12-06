import DeviceHubProMCP
import XCTest

final class MCPProtocolTests: XCTestCase {
    func testProtocolVersionNegotiation() {
        XCTAssertEqual(MCPProtocolVersion.negotiate(requested: "2025-06-18"), "2025-06-18")
        XCTAssertEqual(MCPProtocolVersion.negotiate(requested: "2025-03-26"), "2025-03-26")
        XCTAssertEqual(MCPProtocolVersion.negotiate(requested: "2024-11-05"), "2024-11-05")
        XCTAssertEqual(MCPProtocolVersion.negotiate(requested: "2099-01-01"), MCPProtocolVersion.latest)
        XCTAssertEqual(MCPProtocolVersion.negotiate(requested: nil), MCPProtocolVersion.latest)
    }

    func testJSONRPCIDSupportsBothInt64AndString() throws {
        let intReq = try JSONDecoder().decode(
            JSONRPCRequest.self,
            from: Data(#"{"jsonrpc":"2.0","id":42,"method":"ping"}"#.utf8)
        )
        XCTAssertEqual(intReq.id, .int(42))
        XCTAssertFalse(intReq.isNotification)

        let strReq = try JSONDecoder().decode(
            JSONRPCRequest.self,
            from: Data(#"{"jsonrpc":"2.0","id":"req-abc","method":"ping"}"#.utf8)
        )
        XCTAssertEqual(strReq.id, .string("req-abc"))
        XCTAssertFalse(strReq.isNotification)

        let notif = try JSONDecoder().decode(
            JSONRPCRequest.self,
            from: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        )
        XCTAssertNil(notif.id)
        XCTAssertTrue(notif.isNotification)
    }

    func testToolCatalogHasAllTwentySevenToolsWithStrictSchemas() {
        let names = AgentToolCatalog.tools.map(\.name)
        XCTAssertEqual(names, [
            // Phase 1 (8)
            "doctor",
            "list_devices",
            "get_device_info",
            "screenshot",
            "list_apps",
            "get_logs",
            "get_crash_reports",
            "save_replay",
            // Phase 2 (16)
            "tap",
            "swipe",
            "type_text",
            "press_button",
            "install_app",
            "uninstall_app",
            "launch_app",
            "terminate_app",
            "clear_app_data",
            "open_url",
            "boot_device",
            "shutdown_device",
            "set_device_settings",
            "set_location",
            "clipboard",
            "simulate_event",
            // Phase 3 (3)
            "get_ui_tree",
            "tap_element",
            "wait_for_element",
        ])
        XCTAssertEqual(AgentToolCatalog.tools.count, AgentToolName.allCases.count)

        let destructiveTools: Set<String> = ["uninstall_app", "clear_app_data"]
        let readOnlyTools: Set<String> = [
            "doctor", "list_devices", "get_device_info", "screenshot",
            "list_apps", "get_logs", "get_crash_reports",
            "get_ui_tree", "wait_for_element",
        ]

        for tool in AgentToolCatalog.tools {
            guard let schema = tool.inputSchema.objectValue else {
                XCTFail("Missing object schema for \(tool.name)")
                continue
            }
            XCTAssertEqual(schema.string("type"), "object", tool.name)
            XCTAssertEqual(schema.bool("additionalProperties"), false, "\(tool.name) must set additionalProperties=false")
            XCTAssertNotNil(schema["properties"]?.objectValue, tool.name)

            XCTAssertEqual(
                tool.annotations.destructiveHint,
                destructiveTools.contains(tool.name),
                "\(tool.name) destructiveHint mismatch"
            )
            XCTAssertEqual(
                tool.annotations.readOnlyHint,
                readOnlyTools.contains(tool.name),
                "\(tool.name) readOnlyHint mismatch"
            )
            XCTAssertEqual(
                AgentToolCatalog.isIdempotentReadOnly(tool.name),
                readOnlyTools.contains(tool.name),
                "Only pure read-only tools may be auto-retried on socket drop: \(tool.name)"
            )
        }
    }

    func testPerToolTimeoutsAndControlPermissions() {
        XCTAssertEqual(AgentToolCatalog.defaultTimeout(for: "boot_device"), .seconds(300))
        XCTAssertEqual(AgentToolCatalog.defaultTimeout(for: "install_app"), .seconds(300))
        XCTAssertEqual(AgentToolCatalog.defaultTimeout(for: "shutdown_device"), .seconds(100))
        XCTAssertEqual(AgentToolCatalog.defaultTimeout(for: "uninstall_app"), .seconds(90))
        XCTAssertEqual(AgentToolCatalog.defaultTimeout(for: "tap_element"), .seconds(75))
        XCTAssertEqual(AgentToolCatalog.defaultTimeout(for: "wait_for_element"), .seconds(60))
        XCTAssertEqual(AgentToolCatalog.defaultTimeout(for: "get_ui_tree"), .seconds(45))
        XCTAssertEqual(AgentToolCatalog.defaultTimeout(for: "doctor"), .seconds(45))

        for name in [
            "doctor", "list_devices", "get_device_info", "screenshot",
            "list_apps", "get_logs", "get_crash_reports", "save_replay",
            "get_ui_tree", "wait_for_element",
        ] {
            XCTAssertFalse(AgentToolCatalog.isControlTool(name), "\(name) does not require control permission")
        }
        for name in [
            "tap", "swipe", "type_text", "press_button",
            "install_app", "uninstall_app", "launch_app", "terminate_app",
            "clear_app_data", "open_url",
            "boot_device", "shutdown_device",
            "set_device_settings", "set_location", "clipboard", "simulate_event",
            "tap_element",
        ] {
            XCTAssertTrue(AgentToolCatalog.isControlTool(name), "\(name) must require control permission")
            XCTAssertFalse(AgentToolCatalog.isIdempotentReadOnly(name), "\(name) must never auto-retry on disconnect")
        }
    }

    func testMCPContentEncodesCamelCaseMimeTypeAndImageBlock() throws {
        let result = MCPCallToolResult(
            content: [
                .image(data: "AAAA", mimeType: "image/png"),
                .text("{\"width\":100}"),
            ],
            isError: nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(result)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("\"mimeType\":\"image/png\""))
        XCTAssertTrue(json.contains("\"type\":\"image\""))
        XCTAssertTrue(json.contains("\"type\":\"text\""))
        XCTAssertFalse(json.contains("isError"))

        let decoded = try JSONDecoder().decode(MCPCallToolResult.self, from: data)
        XCTAssertEqual(decoded, result)
    }

    func testIPCFramingRejectsOversizedFrameBeforeBuffering() throws {
        var buffer = AgentIPCFrameBuffer(maxBytes: 128)
        var header = UInt32(256).bigEndian
        let headerData = withUnsafeBytes(of: &header) { Data($0) }
        XCTAssertThrowsError(try buffer.append(headerData)) { error in
            XCTAssertEqual(
                error as? AgentIPCFraming.FramingError,
                .payloadTooLarge(size: 256, limit: 128)
            )
        }
    }

    func testIPCFramingHandlesPartialAndCombinedChunks() throws {
        let m1 = try AgentIPCFraming.encode(AgentIPCRequest.ping(id: "1"), maxBytes: 1024)
        let m2 = try AgentIPCFraming.encode(AgentIPCRequest.ping(id: "2"), maxBytes: 1024)
        var combined = Data()
        combined.append(m1)
        combined.append(m2)

        var buffer = AgentIPCFrameBuffer(maxBytes: 1024)
        let part1 = try buffer.append(Data(combined.prefix(3)))
        XCTAssertTrue(part1.isEmpty)

        let part2 = try buffer.append(Data(combined.dropFirst(3)))
        XCTAssertEqual(part2.count, 2)
        let d1 = try JSONDecoder().decode(AgentIPCRequest.self, from: part2[0])
        let d2 = try JSONDecoder().decode(AgentIPCRequest.self, from: part2[1])
        XCTAssertEqual(d1, .ping(id: "1"))
        XCTAssertEqual(d2, .ping(id: "2"))
    }

    func testPhysicalIPhoneToolsReceiveExtendedRunnerColdStartTimeout() {
        let physicalArgs: [String: JSONValue] = ["device_id": .string("ios-device:00008101-000102030405060E")]
        let simArgs: [String: JSONValue] = ["device_id": .string("ios-sim:11111111-2222-3333-4444-555555555555")]
        let androidArgs: [String: JSONValue] = ["device_id": .string("android:emulator-5554")]

        for tool in ["tap", "swipe", "type_text", "press_button", "get_ui_tree", "tap_element", "wait_for_element"] {
            XCTAssertEqual(
                AgentToolCatalog.defaultTimeout(for: tool, arguments: physicalArgs),
                .seconds(240),
                "\(tool) on physical iPhone should allow 240s for cold runner build/start"
            )
            XCTAssertLessThan(
                AgentToolCatalog.defaultTimeout(for: tool, arguments: simArgs),
                .seconds(240),
                "\(tool) on simulator should keep normal timeout"
            )
            XCTAssertLessThan(
                AgentToolCatalog.defaultTimeout(for: tool, arguments: androidArgs),
                .seconds(240),
                "\(tool) on Android should keep normal timeout"
            )
        }
        // Non-runner tools on physical iPhone keep normal timeout.
        XCTAssertEqual(
            AgentToolCatalog.defaultTimeout(for: "screenshot", arguments: physicalArgs),
            .seconds(45)
        )
    }

    func testAgentSetupPromptIsMachineIndependentAndIncludesDiscoveryAndSafetyGuards() {
        let prompt = AgentSetupTemplates.agentSetupPrompt()
        XCTAssertFalse(prompt.contains("/Users/"), "Setup prompt must never contain a hardcoded /Users/ path")
        XCTAssertTrue(prompt.contains("device-hub-pro"))
        XCTAssertTrue(prompt.contains("/Applications/Device Hub Pro.app/Contents/MacOS/dhp"))
        XCTAssertTrue(prompt.contains("$HOME/Applications/Device Hub Pro.app/Contents/MacOS/dhp"))
        XCTAssertTrue(prompt.contains("io.github.gitemre.devicehubpro"))
        XCTAssertTrue(prompt.contains("\"mcp\""))
        XCTAssertTrue(prompt.contains("doctor --json"))
        XCTAssertTrue(prompt.contains("never overwrite or remove existing servers"))
        XCTAssertTrue(prompt.contains("list_devices"))
        XCTAssertTrue(prompt.contains("without asking me first"))
    }

    func testMCPPromptsListAndGetWorkLocallyAndValidateArguments() async throws {
        final class LineCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var lines: [String] = []
            func append(_ line: String) { lock.withLock { lines.append(line) } }
            func snapshot() -> [String] { lock.withLock { lines } }
        }
        let collector = LineCollector()
        let session = MCPStdioSession(
            serverVersion: "1.2.0",
            toolCaller: { _, _, _ in .text("unused") },
            emitLine: { line in collector.append(line) }
        )

        // 1. initialize advertises prompts capability
        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        // 2. prompts/list returns all 5 built-in prompts
        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":2,"method":"prompts/list"}"#)
        // 3. prompts/get renders verify_ui_flow with arguments
        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":3,"method":"prompts/get","params":{"name":"verify_ui_flow","arguments":{"goal":"Sign in and verify home screen","app_id":"com.example.app"}}}"#)
        // 4. prompts/get rejects missing required argument
        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":4,"method":"prompts/get","params":{"name":"verify_ui_flow","arguments":{}}}"#)
        // 5. prompts/get rejects unknown prompt
        session.handleIncomingLine(#"{"jsonrpc":"2.0","id":5,"method":"prompts/get","params":{"name":"does_not_exist"}}"#)
        await session.waitForInFlight()

        let responses = try collector.snapshot().map { line in
            try JSONDecoder().decode(JSONRPCResponse.self, from: Data(line.utf8))
        }
        let byID = Dictionary(uniqueKeysWithValues: responses.compactMap { r in r.id.map { ($0, r) } })

        // initialize capability check
        let caps = byID[.int(1)]?.result?.objectValue?["capabilities"]?.objectValue
        XCTAssertNotNil(caps?["prompts"], "initialize must advertise capabilities.prompts")

        // prompts/list check
        let listed = byID[.int(2)]?.result?.objectValue?["prompts"]?.arrayValue ?? []
        XCTAssertEqual(listed.count, AgentPromptCatalog.prompts.count)
        let names = Set(listed.compactMap { $0.objectValue?.string("name") })
        XCTAssertEqual(names, ["inspect_device", "triage_crash", "verify_ui_flow", "audit_dark_and_landscape", "reproduce_with_replay"])

        // prompts/get valid check
        let messages = byID[.int(3)]?.result?.objectValue?["messages"]?.arrayValue ?? []
        XCTAssertEqual(messages.count, 1)
        let contentText = messages[0].objectValue?["content"]?.objectValue?.string("text") ?? ""
        XCTAssertTrue(contentText.contains("Sign in and verify home screen"))
        XCTAssertTrue(contentText.contains("com.example.app"))
        XCTAssertTrue(contentText.contains("tap_element"))

        // missing required argument -> -32602
        XCTAssertEqual(byID[.int(4)]?.error?.code, JSONRPCErrorCode.invalidParams)
        // unknown prompt -> -32602
        XCTAssertEqual(byID[.int(5)]?.error?.code, JSONRPCErrorCode.invalidParams)
    }
}
