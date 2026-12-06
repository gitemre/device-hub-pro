import Darwin
import DeviceHubProMCP
import Foundation
import os

// `dhp`: lightweight CLI and full-duplex stdio MCP bridge for Device Hub Pro.
// Shipped inside `Device Hub Pro.app/Contents/MacOS/dhp`.
// Never prints diagnostics to stdout while running `dhp mcp`.

enum DHPCLI {
    /// Fallback version when running outside a packaged `.app` bundle.
    static let fallbackVersion = "1.2.0"

    static var resolvedVersion: String {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let infoPlist = executable
            .deletingLastPathComponent() // MacOS
            .deletingLastPathComponent() // Contents
            .appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: infoPlist),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let version = plist["CFBundleShortVersionString"] as? String,
           !version.isEmpty,
           version != "0.0.0" {
            return version
        }
        return fallbackVersion
    }

    static let usage = """
    Usage:
      dhp mcp
          Start the Model Context Protocol (MCP) server over stdio.

    Phase 1 — Inspect:
      dhp doctor [--timeout <sec>] [--json]
      dhp devices [--platform android|ios] [--state running|stopped|all]
                  [--include-hidden] [--refresh] [--timeout <sec>] [--json]
      dhp info <device_id> [--timeout <sec>] [--json]
      dhp screenshot <device_id> [--out <path>] [--format png|jpeg]
                     [--max-dim <pixels>] [--quality <0.1..1.0>] [--timeout <sec>] [--json]
      dhp apps <device_id> [--scope user|system|all] [--query <text>] [--timeout <sec>] [--json]
      dhp logs <device_id> [--app <id>] [--level verbose|debug|info|warn|error|fatal]
               [--query <text>] [--limit <N>] [--since <seconds>] [--timeout <sec>] [--json]
      dhp crashes <device_id> [--app <id>] [--kind crashes|all]
                  [--limit <N>] [--report <id>] [--timeout <sec>] [--json]
      dhp replay <device_id> [--out <path>] [--timeout <sec>] [--json]

    Phase 2 — Control (requires Settings ▸ AI Agents ▸ Allow AI agents to control devices):
      dhp tap <device_id> <x> <y> [--duration-ms <ms>] [--count <1..3>]
              [--space device|normalized] [--ref-w <W>] [--ref-h <H>] [--timeout <sec>] [--json]
      dhp swipe <device_id> <x1> <y1> <x2> <y2> [--duration-ms <ms>]
                [--space device|normalized] [--ref-w <W>] [--ref-h <H>] [--timeout <sec>] [--json]
      dhp type <device_id> <text> [--submit] [--timeout <sec>] [--json]
      dhp button <device_id> <button> [--long-press] [--timeout <sec>] [--json]
      dhp install <device_id> <path> [--no-replace] [--allow-downgrade] [--timeout <sec>] [--json]
      dhp uninstall <device_id> <app_id> [--timeout <sec>] [--json]
      dhp launch <device_id> <app_id> [--terminate-running]
                 [--arg <value>]... [--env <KEY=VALUE>]... [--timeout <sec>] [--json]
      dhp terminate <device_id> <app_id> [--timeout <sec>] [--json]
      dhp clear-data <device_id> <app_id> [--timeout <sec>] [--json]
      dhp open-url <device_id> <url> [--app <pkg>] [--no-browsable] [--timeout <sec>] [--json]
      dhp boot <device_id> [--cold] [--no-wait] [--timeout <sec>] [--json]
      dhp shutdown <device_id> [--timeout <sec>] [--json]
      dhp set-settings <device_id> [--appearance light|dark|system]
                       [--orientation portrait|landscape_left|landscape_right|portrait_upside_down]
                       [--clean-status-bar on|off] [--text-size <size>]
                       [--reduce-motion on|off] [--increase-contrast on|off]
                       [--show-borders on|off] [--slow-animations on|off]
                       [--fold-posture closed|half_opened|opened|laptop|tent]
                       [--hinge-angle <0..180>] [--wifi on|off] [--airplane-mode on|off]
                       [--mobile-data on|off] [--battery-level <0..100>]
                       [--battery-charging on|off] [--timeout <sec>] [--json]
      dhp location <device_id> (--lat <deg> --lon <deg> | --clear) [--timeout <sec>] [--json]
      dhp clipboard <device_id> (get | set <text>) [--timeout <sec>] [--json]
      dhp simulate <device_id> <push_notification|biometric|memory_warning|permission>
                   [--app <id>] [--title <t>] [--subtitle <s>] [--body <b>] [--badge <n>]
                   [--payload <json>] [--enrolled on|off] [--match on|off] [--touch-id <n>]
                   [--action grant|revoke|reset] [--service <name>] [--timeout <sec>] [--json]

    Phase 3 — UI Tree & Semantic Element Targeting (Android, iOS Simulator & Physical iPhone):
      dhp ui-tree <device_id> [--interactive] [--query <text>] [--format flat|tree]
                  [--max-depth <1..50>] [--max-nodes <1..500>] [--no-bounds]
                  [--timeout <sec>] [--json]
      dhp tap-element <device_id> [--text <t>] [--label <l>] [--id <id>] [--role <r>]
                      [--exact] [--index <0..100>] [--fail-if-ambiguous] [--allow-disabled]
                      [--duration-ms <0..5000>] [--count <1..3>]
                      [--wait-ms <0..15000>] [--timeout <sec>] [--json]
      dhp wait <device_id> [--text <t>] [--label <l>] [--id <id>] [--role <r>]
               [--exact] [--index <0..100>] [--state present|absent]
               [--wait-ms <100..30000>] [--poll-ms <150..2000>] [--timeout <sec>] [--json]

      dhp --version
      dhp help
    """

    static func run(_ arguments: [String]) async -> Int32 {
        guard let command = arguments.first else {
            writeStderr(usage + "\n")
            return 1
        }
        let rest = Array(arguments.dropFirst())
        switch command {
        case "help", "-h", "--help":
            writeStdout(usage + "\n")
            return 0
        case "--version", "-v", "version":
            writeStdout("dhp \(resolvedVersion)\n")
            return 0
        case "mcp":
            return await runMCPBridge()
        // Phase 1
        case "doctor":
            return await runDoctor(rest)
        case "devices":
            return await runDevices(rest)
        case "info":
            return await runInfo(rest)
        case "screenshot":
            return await runScreenshot(rest)
        case "apps":
            return await runApps(rest)
        case "logs":
            return await runLogs(rest)
        case "crashes":
            return await runCrashes(rest)
        case "replay":
            return await runReplay(rest)
        // Phase 2
        case "tap":
            return await runTap(rest)
        case "swipe":
            return await runSwipe(rest)
        case "type":
            return await runTypeText(rest)
        case "button":
            return await runPressButton(rest)
        case "install":
            return await runInstallApp(rest)
        case "uninstall":
            return await runUninstallApp(rest)
        case "launch":
            return await runLaunchApp(rest)
        case "terminate":
            return await runTerminateApp(rest)
        case "clear-data":
            return await runClearAppData(rest)
        case "open-url":
            return await runOpenURL(rest)
        case "boot":
            return await runBootDevice(rest)
        case "shutdown":
            return await runShutdownDevice(rest)
        case "set-settings":
            return await runSetDeviceSettings(rest)
        case "location":
            return await runSetLocation(rest)
        case "clipboard":
            return await runClipboard(rest)
        case "simulate":
            return await runSimulateEvent(rest)
        // Phase 3
        case "ui-tree":
            return await runUITree(rest)
        case "tap-element":
            return await runTapElement(rest)
        case "wait", "wait-for":
            return await runWaitForElement(rest)
        default:
            writeStderr("Unknown command '\(command)'.\n\n\(usage)\n")
            return 1
        }
    }

    // MARK: - MCP Bridge Mode

    private static func runMCPBridge() async -> Int32 {
        let socketURL = AgentSocketPaths.defaultSocketURL()
        let version = resolvedVersion
        let bridge = MCPClientBridge(socketURL: socketURL, cliVersion: version)
        let stdoutQueue = DispatchQueue(label: "io.github.gitemre.devicehubpro.dhp.stdout")

        let session = MCPStdioSession(
            serverVersion: version,
            onClientInitialized: { info in
                await bridge.setClientInfo(info)
            },
            toolCaller: { requestID, name, arguments in
                await bridge.callTool(id: requestID, name: name, arguments: arguments)
            },
            emitLine: { line in
                stdoutQueue.async {
                    writeAll(fd: STDOUT_FILENO, data: Data((line + "\n").utf8))
                }
            }
        )

        // Read stdin on a dedicated thread/queue so blocking POSIX reads never
        // occupy Swift's cooperative thread pool.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let readerQueue = DispatchQueue(label: "io.github.gitemre.devicehubpro.dhp.stdin", qos: .userInitiated)
            readerQueue.async {
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 65536)
                while true {
                    let count = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
                    if count > 0 {
                        buffer.append(contentsOf: chunk[0..<count])
                        while let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                            let lineData = buffer[buffer.startIndex..<newlineIndex]
                            buffer.removeSubrange(buffer.startIndex...newlineIndex)
                            let line = String(decoding: lineData, as: UTF8.self)
                            session.handleIncomingLine(line)
                        }
                    } else if count == 0 {
                        if !buffer.isEmpty {
                            let line = String(decoding: buffer, as: UTF8.self)
                            session.handleIncomingLine(line)
                        }
                        break
                    } else {
                        if errno == EINTR { continue }
                        break
                    }
                }
                continuation.resume()
            }
        }

        // Drain in-flight requests received before stdin EOF (bounded so a
        // closing MCP host never waits indefinitely on a stalled tool call).
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await session.waitForInFlight()
            }
            group.addTask {
                try? await AgentDelay.wait(.seconds(5))
                session.cancelAll()
            }
            await group.next()
            group.cancelAll()
        }
        session.cancelAll()
        await bridge.disconnect()
        stdoutQueue.sync {}
        return 0
    }

    // MARK: - Phase 1 CLI Subcommands

    private static func runDoctor(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(arguments, valuedFlags: ["--timeout"], booleanFlags: ["--json"])
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .doctor) else {
            return 1
        }
        let jsonOutput = parsed.booleans.contains("--json")
        let socketURL = AgentSocketPaths.defaultSocketURL()
        let client = LocalSocketClient(
            socketURL: socketURL,
            clientName: "dhp",
            clientVersion: resolvedVersion,
            mode: .cli
        )
        defer { client.disconnect() }

        do {
            let result = try await client.callTool(
                name: AgentToolName.doctor.rawValue,
                arguments: [:],
                timeout: timeout
            )
            return emitToolTextResult(result, prettyJSON: !jsonOutput)
        } catch {
            let offline = OfflineDoctor.report(socketURL: socketURL, cliVersion: resolvedVersion, error: error)
            if jsonOutput {
                let text = (try? JSONValue.encodeCompactJSON(offline)) ?? "{}"
                writeStdout(text + "\n")
            } else {
                writeStdout(OfflineDoctor.formatText(offline) + "\n")
            }
            return 2
        }
    }

    private static func runDevices(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--platform", "--state", "--timeout"],
            booleanFlags: ["--include-hidden", "--refresh", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .listDevices) else {
            return 1
        }
        var args: [String: JSONValue] = [:]
        if let platform = parsed.values["--platform"] { args["platform"] = .string(platform) }
        if let state = parsed.values["--state"] { args["state"] = .string(state) }
        if parsed.booleans.contains("--include-hidden") { args["include_hidden"] = .bool(true) }
        if parsed.booleans.contains("--refresh") { args["refresh"] = .bool(true) }
        return await runSimpleTool(
            name: AgentToolName.listDevices.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runInfo(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(arguments, valuedFlags: ["--timeout"], booleanFlags: ["--json"])
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .getDeviceInfo) else {
            return 1
        }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("info requires <device_id>.\n")
            return 1
        }
        return await runSimpleTool(
            name: AgentToolName.getDeviceInfo.rawValue,
            arguments: ["device_id": .string(deviceID)],
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runScreenshot(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--out", "--format", "--max-dim", "--quality", "--timeout"],
            booleanFlags: ["--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .screenshot) else {
            return 1
        }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("screenshot requires <device_id>.\n")
            return 1
        }
        var args: [String: JSONValue] = ["device_id": .string(deviceID)]
        if let format = parsed.values["--format"] { args["format"] = .string(format) }
        if let maxDimStr = parsed.values["--max-dim"] {
            guard let maxDim = Int64(maxDimStr) else {
                writeStderr("--max-dim must be an integer.\n")
                return 1
            }
            args["max_dimension"] = .int(maxDim)
        }
        if let qualityStr = parsed.values["--quality"] {
            guard let quality = Double(qualityStr) else {
                writeStderr("--quality must be a number between 0.1 and 1.0.\n")
                return 1
            }
            args["quality"] = .double(quality)
        }

        let client = LocalSocketClient(
            socketURL: AgentSocketPaths.defaultSocketURL(),
            clientName: "dhp",
            clientVersion: resolvedVersion,
            mode: .cli
        )
        defer { client.disconnect() }

        let result: MCPCallToolResult
        do {
            result = try await client.callTool(
                name: AgentToolName.screenshot.rawValue,
                arguments: args,
                timeout: timeout
            )
        } catch {
            writeStderr("\(OfflineDoctor.connectionHint(error: error))\n")
            return 2
        }

        if result.isError == true {
            return emitToolTextResult(result, prettyJSON: false)
        }

        var base64Image: String?
        var mimeType = "image/png"
        var metadataText: String?
        for item in result.content {
            switch item {
            case .image(let data, let mime):
                base64Image = data
                mimeType = mime
            case .text(let text):
                metadataText = text
            }
        }

        let jsonOutput = parsed.booleans.contains("--json")
        if jsonOutput && parsed.values["--out"] == nil {
            let payload: [String: JSONValue] = [
                "mime_type": .string(mimeType),
                "data": .string(base64Image ?? ""),
                "metadata": metadataText.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) } ?? .null,
            ]
            writeStdout(((try? JSONValue.encodeCompactJSON(payload)) ?? "{}") + "\n")
            return 0
        }

        guard let base64Image, let imageData = Data(base64Encoded: base64Image) else {
            writeStderr("Screenshot response contained no image data.\n")
            return 1
        }

        let ext = mimeType == "image/jpeg" ? "jpg" : "png"
        let destination: URL
        if let outPath = parsed.values["--out"] {
            destination = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
        } else {
            destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("dhp-screenshot-\(UUID().uuidString).\(ext)")
        }

        do {
            try imageData.write(to: destination, options: .atomic)
        } catch {
            writeStderr("Could not write screenshot to \(destination.path): \(error.localizedDescription)\n")
            return 1
        }

        if jsonOutput {
            var metaDict = metadataText
                .flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8)) } ?? [:]
            metaDict["saved_path"] = .string(destination.path)
            metaDict["bytes"] = .int(Int64(imageData.count))
            writeStdout(((try? JSONValue.encodeCompactJSON(metaDict)) ?? "{}") + "\n")
        } else {
            writeStdout("Saved screenshot to \(destination.path) (\(imageData.count) bytes)\n")
        }
        return 0
    }

    private static func runApps(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--scope", "--query", "--timeout"],
            booleanFlags: ["--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .listApps) else {
            return 1
        }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("apps requires <device_id>.\n")
            return 1
        }
        var args: [String: JSONValue] = ["device_id": .string(deviceID)]
        if let scope = parsed.values["--scope"] { args["scope"] = .string(scope) }
        if let query = parsed.values["--query"] { args["query"] = .string(query) }
        return await runSimpleTool(
            name: AgentToolName.listApps.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runLogs(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--app", "--level", "--query", "--limit", "--since", "--timeout"],
            booleanFlags: ["--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .getLogs) else {
            return 1
        }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("logs requires <device_id>.\n")
            return 1
        }
        var args: [String: JSONValue] = ["device_id": .string(deviceID)]
        if let app = parsed.values["--app"] { args["app_id"] = .string(app) }
        if let level = parsed.values["--level"] { args["level"] = .string(level) }
        if let query = parsed.values["--query"] { args["query"] = .string(query) }
        if let limitStr = parsed.values["--limit"] {
            guard let limit = Int64(limitStr) else {
                writeStderr("--limit must be an integer.\n")
                return 1
            }
            args["limit"] = .int(limit)
        }
        if let sinceStr = parsed.values["--since"] {
            guard let since = Int64(sinceStr) else {
                writeStderr("--since must be an integer number of seconds.\n")
                return 1
            }
            args["since_seconds"] = .int(since)
        }
        return await runSimpleTool(
            name: AgentToolName.getLogs.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runCrashes(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--app", "--kind", "--limit", "--report", "--timeout"],
            booleanFlags: ["--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .getCrashReports) else {
            return 1
        }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("crashes requires <device_id>.\n")
            return 1
        }
        var args: [String: JSONValue] = ["device_id": .string(deviceID)]
        if let app = parsed.values["--app"] { args["app_id"] = .string(app) }
        if let kind = parsed.values["--kind"] { args["kind"] = .string(kind) }
        if let limitStr = parsed.values["--limit"] {
            guard let limit = Int64(limitStr) else {
                writeStderr("--limit must be an integer.\n")
                return 1
            }
            args["limit"] = .int(limit)
        }
        if let report = parsed.values["--report"] { args["report_id"] = .string(report) }
        return await runSimpleTool(
            name: AgentToolName.getCrashReports.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runReplay(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(arguments, valuedFlags: ["--out", "--timeout"], booleanFlags: ["--json"])
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .saveReplay) else {
            return 1
        }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("replay requires <device_id>.\n")
            return 1
        }
        let client = LocalSocketClient(
            socketURL: AgentSocketPaths.defaultSocketURL(),
            clientName: "dhp",
            clientVersion: resolvedVersion,
            mode: .cli
        )
        defer { client.disconnect() }

        let result: MCPCallToolResult
        do {
            result = try await client.callTool(
                name: AgentToolName.saveReplay.rawValue,
                arguments: ["device_id": .string(deviceID)],
                timeout: timeout
            )
        } catch {
            writeStderr("\(OfflineDoctor.connectionHint(error: error))\n")
            return 2
        }

        if result.isError == true {
            return emitToolTextResult(result, prettyJSON: false)
        }

        if let outPath = parsed.values["--out"],
           case .text(let rawText)? = result.content.first,
           var payload = try? JSONDecoder().decode([String: JSONValue].self, from: Data(rawText.utf8)),
           let savedPath = payload.string("saved_path") {
            let source = URL(fileURLWithPath: savedPath)
            let dest = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
            do {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: source, to: dest)
                payload["saved_path"] = .string(dest.path)
                let output = parsed.booleans.contains("--json")
                    ? (try? JSONValue.encodeCompactJSON(payload)) ?? rawText
                    : (try? JSONValue.encodePrettyJSON(payload)) ?? rawText
                writeStdout(output + "\n")
                return 0
            } catch {
                writeStderr("Replay saved at \(source.path), but copying to \(dest.path) failed: \(error.localizedDescription)\n")
                return 1
            }
        }

        return emitToolTextResult(result, prettyJSON: !parsed.booleans.contains("--json"))
    }

    // MARK: - Phase 2 CLI Subcommands

    private static func runTap(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--duration-ms", "--count", "--space", "--ref-w", "--ref-h", "--timeout"],
            booleanFlags: ["--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .tap, deviceID: parsed.positionals.first) else { return 1 }
        guard parsed.positionals.count >= 3,
              let x = Double(parsed.positionals[1]),
              let y = Double(parsed.positionals[2]) else {
            writeStderr("tap requires <device_id> <x> <y>.\n")
            return 1
        }
        var args: [String: JSONValue] = [
            "device_id": .string(parsed.positionals[0]),
            "x": .double(x),
            "y": .double(y),
        ]
        if let dur = parsed.values["--duration-ms"] {
            guard let ms = Int64(dur) else {
                writeStderr("--duration-ms must be an integer.\n")
                return 1
            }
            args["duration_ms"] = .int(ms)
        }
        if let countStr = parsed.values["--count"] {
            guard let count = Int64(countStr) else {
                writeStderr("--count must be an integer.\n")
                return 1
            }
            args["count"] = .int(count)
        }
        if let space = parsed.values["--space"] { args["coordinate_space"] = .string(space) }
        if let refW = parsed.values["--ref-w"] {
            guard let w = Double(refW) else {
                writeStderr("--ref-w must be a number.\n")
                return 1
            }
            args["reference_width"] = .double(w)
        }
        if let refH = parsed.values["--ref-h"] {
            guard let h = Double(refH) else {
                writeStderr("--ref-h must be a number.\n")
                return 1
            }
            args["reference_height"] = .double(h)
        }
        return await runSimpleTool(
            name: AgentToolName.tap.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runSwipe(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--duration-ms", "--space", "--ref-w", "--ref-h", "--timeout"],
            booleanFlags: ["--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .swipe, deviceID: parsed.positionals.first) else { return 1 }
        guard parsed.positionals.count >= 5,
              let x1 = Double(parsed.positionals[1]),
              let y1 = Double(parsed.positionals[2]),
              let x2 = Double(parsed.positionals[3]),
              let y2 = Double(parsed.positionals[4]) else {
            writeStderr("swipe requires <device_id> <from_x> <from_y> <to_x> <to_y>.\n")
            return 1
        }
        var args: [String: JSONValue] = [
            "device_id": .string(parsed.positionals[0]),
            "from_x": .double(x1),
            "from_y": .double(y1),
            "to_x": .double(x2),
            "to_y": .double(y2),
        ]
        if let dur = parsed.values["--duration-ms"] {
            guard let ms = Int64(dur) else {
                writeStderr("--duration-ms must be an integer.\n")
                return 1
            }
            args["duration_ms"] = .int(ms)
        }
        if let space = parsed.values["--space"] { args["coordinate_space"] = .string(space) }
        if let refW = parsed.values["--ref-w"] {
            guard let w = Double(refW) else {
                writeStderr("--ref-w must be a number.\n")
                return 1
            }
            args["reference_width"] = .double(w)
        }
        if let refH = parsed.values["--ref-h"] {
            guard let h = Double(refH) else {
                writeStderr("--ref-h must be a number.\n")
                return 1
            }
            args["reference_height"] = .double(h)
        }
        return await runSimpleTool(
            name: AgentToolName.swipe.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runTypeText(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--timeout"],
            booleanFlags: ["--submit", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .typeText, deviceID: parsed.positionals.first) else { return 1 }
        guard parsed.positionals.count >= 2 else {
            writeStderr("type requires <device_id> <text>.\n")
            return 1
        }
        var args: [String: JSONValue] = [
            "device_id": .string(parsed.positionals[0]),
            "text": .string(parsed.positionals[1]),
        ]
        if parsed.booleans.contains("--submit") { args["submit"] = .bool(true) }
        return await runSimpleTool(
            name: AgentToolName.typeText.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runPressButton(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--timeout"],
            booleanFlags: ["--long-press", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .pressButton, deviceID: parsed.positionals.first) else { return 1 }
        guard parsed.positionals.count >= 2 else {
            writeStderr("button requires <device_id> <button>.\n")
            return 1
        }
        var args: [String: JSONValue] = [
            "device_id": .string(parsed.positionals[0]),
            "button": .string(parsed.positionals[1]),
        ]
        if parsed.booleans.contains("--long-press") { args["long_press"] = .bool(true) }
        return await runSimpleTool(
            name: AgentToolName.pressButton.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runInstallApp(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--timeout"],
            booleanFlags: ["--no-replace", "--allow-downgrade", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .installApp) else { return 1 }
        guard parsed.positionals.count >= 2 else {
            writeStderr("install requires <device_id> <path>.\n")
            return 1
        }
        let expanded = (parsed.positionals[1] as NSString).expandingTildeInPath
        let absPath = URL(fileURLWithPath: expanded).standardizedFileURL.path
        var args: [String: JSONValue] = [
            "device_id": .string(parsed.positionals[0]),
            "path": .string(absPath),
        ]
        if parsed.booleans.contains("--no-replace") { args["replace"] = .bool(false) }
        if parsed.booleans.contains("--allow-downgrade") { args["allow_downgrade"] = .bool(true) }
        return await runSimpleTool(
            name: AgentToolName.installApp.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runUninstallApp(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(arguments, valuedFlags: ["--timeout"], booleanFlags: ["--json"])
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .uninstallApp) else { return 1 }
        guard parsed.positionals.count >= 2 else {
            writeStderr("uninstall requires <device_id> <app_id>.\n")
            return 1
        }
        return await runSimpleTool(
            name: AgentToolName.uninstallApp.rawValue,
            arguments: [
                "device_id": .string(parsed.positionals[0]),
                "app_id": .string(parsed.positionals[1]),
            ],
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runLaunchApp(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--timeout"],
            multiValuedFlags: ["--arg", "--env"],
            booleanFlags: ["--terminate-running", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .launchApp) else { return 1 }
        guard parsed.positionals.count >= 2 else {
            writeStderr("launch requires <device_id> <app_id>.\n")
            return 1
        }
        var args: [String: JSONValue] = [
            "device_id": .string(parsed.positionals[0]),
            "app_id": .string(parsed.positionals[1]),
        ]
        if parsed.booleans.contains("--terminate-running") {
            args["terminate_running"] = .bool(true)
        }
        if let launchArgs = parsed.multiValues["--arg"], !launchArgs.isEmpty {
            args["arguments"] = .array(launchArgs.map(JSONValue.string))
        }
        if let envPairs = parsed.multiValues["--env"], !envPairs.isEmpty {
            var envDict: [String: JSONValue] = [:]
            for pair in envPairs {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, !parts[0].isEmpty else {
                    writeStderr("--env expects KEY=VALUE (got '\(pair)').\n")
                    return 1
                }
                envDict[String(parts[0])] = .string(String(parts[1]))
            }
            args["environment"] = .object(envDict)
        }
        return await runSimpleTool(
            name: AgentToolName.launchApp.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runTerminateApp(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(arguments, valuedFlags: ["--timeout"], booleanFlags: ["--json"])
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .terminateApp) else { return 1 }
        guard parsed.positionals.count >= 2 else {
            writeStderr("terminate requires <device_id> <app_id>.\n")
            return 1
        }
        return await runSimpleTool(
            name: AgentToolName.terminateApp.rawValue,
            arguments: [
                "device_id": .string(parsed.positionals[0]),
                "app_id": .string(parsed.positionals[1]),
            ],
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runClearAppData(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(arguments, valuedFlags: ["--timeout"], booleanFlags: ["--json"])
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .clearAppData) else { return 1 }
        guard parsed.positionals.count >= 2 else {
            writeStderr("clear-data requires <device_id> <app_id>.\n")
            return 1
        }
        return await runSimpleTool(
            name: AgentToolName.clearAppData.rawValue,
            arguments: [
                "device_id": .string(parsed.positionals[0]),
                "app_id": .string(parsed.positionals[1]),
            ],
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runOpenURL(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--app", "--timeout"],
            booleanFlags: ["--no-browsable", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .openURL) else { return 1 }
        guard parsed.positionals.count >= 2 else {
            writeStderr("open-url requires <device_id> <url>.\n")
            return 1
        }
        var args: [String: JSONValue] = [
            "device_id": .string(parsed.positionals[0]),
            "url": .string(parsed.positionals[1]),
        ]
        if let app = parsed.values["--app"] { args["app_id"] = .string(app) }
        if parsed.booleans.contains("--no-browsable") { args["browsable"] = .bool(false) }
        return await runSimpleTool(
            name: AgentToolName.openURL.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runBootDevice(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--timeout"],
            booleanFlags: ["--cold", "--no-wait", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .bootDevice) else { return 1 }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("boot requires <device_id>.\n")
            return 1
        }
        var args: [String: JSONValue] = ["device_id": .string(deviceID)]
        if parsed.booleans.contains("--cold") { args["cold_boot"] = .bool(true) }
        if parsed.booleans.contains("--no-wait") { args["wait_until_ready"] = .bool(false) }
        return await runSimpleTool(
            name: AgentToolName.bootDevice.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runShutdownDevice(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(arguments, valuedFlags: ["--timeout"], booleanFlags: ["--json"])
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .shutdownDevice) else { return 1 }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("shutdown requires <device_id>.\n")
            return 1
        }
        return await runSimpleTool(
            name: AgentToolName.shutdownDevice.rawValue,
            arguments: ["device_id": .string(deviceID)],
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runSetDeviceSettings(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: [
                "--appearance", "--orientation", "--clean-status-bar", "--text-size",
                "--reduce-motion", "--increase-contrast", "--show-borders", "--slow-animations",
                "--fold-posture", "--hinge-angle", "--wifi", "--airplane-mode",
                "--mobile-data", "--battery-level", "--battery-charging", "--timeout",
            ],
            booleanFlags: ["--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .setDeviceSettings) else { return 1 }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("set-settings requires <device_id>.\n")
            return 1
        }

        var args: [String: JSONValue] = ["device_id": .string(deviceID)]
        if let v = parsed.values["--appearance"] { args["appearance"] = .string(v) }
        if let v = parsed.values["--orientation"] { args["orientation"] = .string(v) }
        if let v = parsed.values["--text-size"] { args["text_size"] = .string(v) }
        if let v = parsed.values["--fold-posture"] { args["fold_posture"] = .string(v) }

        let boolMappings: [(flag: String, key: String)] = [
            ("--clean-status-bar", "clean_status_bar"),
            ("--reduce-motion", "reduce_motion"),
            ("--increase-contrast", "increase_contrast"),
            ("--show-borders", "show_borders"),
            ("--slow-animations", "slow_animations"),
            ("--wifi", "wifi"),
            ("--airplane-mode", "airplane_mode"),
            ("--mobile-data", "mobile_data"),
            ("--battery-charging", "battery_charging"),
        ]
        for (flag, key) in boolMappings {
            if let raw = parsed.values[flag] {
                guard let value = parseBoolToken(raw) else {
                    writeStderr("\(flag) expects on|off or true|false (got '\(raw)').\n")
                    return 1
                }
                args[key] = .bool(value)
            }
        }
        if let angleStr = parsed.values["--hinge-angle"] {
            guard let angle = Double(angleStr) else {
                writeStderr("--hinge-angle must be a number between 0 and 180.\n")
                return 1
            }
            args["hinge_angle"] = .double(angle)
        }
        if let batteryStr = parsed.values["--battery-level"] {
            guard let level = Int64(batteryStr) else {
                writeStderr("--battery-level must be an integer between 0 and 100.\n")
                return 1
            }
            args["battery_level"] = .int(level)
        }

        return await runSimpleTool(
            name: AgentToolName.setDeviceSettings.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runSetLocation(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--lat", "--lon", "--timeout"],
            booleanFlags: ["--clear", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .setLocation) else { return 1 }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("location requires <device_id>.\n")
            return 1
        }
        var args: [String: JSONValue] = ["device_id": .string(deviceID)]
        if parsed.booleans.contains("--clear") {
            args["clear"] = .bool(true)
        } else {
            guard let latStr = parsed.values["--lat"], let lonStr = parsed.values["--lon"],
                  let lat = Double(latStr), let lon = Double(lonStr) else {
                writeStderr("location requires --lat <deg> --lon <deg> or --clear.\n")
                return 1
            }
            args["latitude"] = .double(lat)
            args["longitude"] = .double(lon)
        }
        return await runSimpleTool(
            name: AgentToolName.setLocation.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runClipboard(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(arguments, valuedFlags: ["--timeout"], booleanFlags: ["--json"])
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .clipboard) else { return 1 }
        guard parsed.positionals.count >= 2 else {
            writeStderr("clipboard requires <device_id> <get|set> [text].\n")
            return 1
        }
        let action = parsed.positionals[1].lowercased()
        var args: [String: JSONValue] = [
            "device_id": .string(parsed.positionals[0]),
            "action": .string(action),
        ]
        if action == "set" {
            guard parsed.positionals.count >= 3 else {
                writeStderr("clipboard set requires <text>.\n")
                return 1
            }
            args["text"] = .string(parsed.positionals[2])
        }
        return await runSimpleTool(
            name: AgentToolName.clipboard.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runSimulateEvent(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: [
                "--app", "--title", "--subtitle", "--body", "--badge", "--payload",
                "--enrolled", "--match", "--touch-id", "--action", "--service", "--timeout",
            ],
            booleanFlags: ["--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .simulateEvent) else { return 1 }
        guard parsed.positionals.count >= 2 else {
            writeStderr("simulate requires <device_id> <push_notification|biometric|memory_warning|permission>.\n")
            return 1
        }
        var args: [String: JSONValue] = [
            "device_id": .string(parsed.positionals[0]),
            "kind": .string(parsed.positionals[1]),
        ]
        if let v = parsed.values["--app"] { args["app_id"] = .string(v) }
        if let v = parsed.values["--title"] { args["title"] = .string(v) }
        if let v = parsed.values["--subtitle"] { args["subtitle"] = .string(v) }
        if let v = parsed.values["--body"] { args["body"] = .string(v) }
        if let badgeStr = parsed.values["--badge"] {
            guard let badge = Int64(badgeStr) else {
                writeStderr("--badge must be an integer.\n")
                return 1
            }
            args["badge"] = .int(badge)
        }
        if let payloadStr = parsed.values["--payload"] {
            guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: Data(payloadStr.utf8)),
                  decoded.objectValue != nil else {
                writeStderr("--payload must be a valid JSON object.\n")
                return 1
            }
            args["payload"] = decoded
        }
        if let enrolledStr = parsed.values["--enrolled"] {
            guard let enrolled = parseBoolToken(enrolledStr) else {
                writeStderr("--enrolled expects on|off or true|false.\n")
                return 1
            }
            args["enrolled"] = .bool(enrolled)
        }
        if let matchStr = parsed.values["--match"] {
            guard let match = parseBoolToken(matchStr) else {
                writeStderr("--match expects on|off or true|false.\n")
                return 1
            }
            args["match"] = .bool(match)
        }
        if let touchIDStr = parsed.values["--touch-id"] {
            guard let touchID = Int64(touchIDStr) else {
                writeStderr("--touch-id must be an integer.\n")
                return 1
            }
            args["touch_id"] = .int(touchID)
        }
        if let v = parsed.values["--action"] { args["permission_action"] = .string(v) }
        if let v = parsed.values["--service"] { args["permission_service"] = .string(v) }

        return await runSimpleTool(
            name: AgentToolName.simulateEvent.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    // MARK: - Phase 3: UI Tree & Semantic Targeting

    private static func runUITree(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: ["--query", "--format", "--max-depth", "--max-nodes", "--timeout"],
            booleanFlags: ["--interactive", "--no-bounds", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("Usage: dhp ui-tree <device_id> [--interactive] [--query <text>] [--format flat|tree] [--max-depth <n>] [--max-nodes <n>] [--no-bounds] [--timeout <sec>] [--json]\n")
            return 1
        }
        guard let timeout = parseTimeout(parsed.values["--timeout"], defaultFor: .getUITree, deviceID: deviceID) else {
            return 1
        }

        var args: [String: JSONValue] = ["device_id": .string(deviceID)]
        if parsed.booleans.contains("--interactive") { args["interactive_only"] = .bool(true) }
        if let query = parsed.values["--query"] { args["query"] = .string(query) }
        if let format = parsed.values["--format"] { args["format"] = .string(format) }
        if let maxDepthRaw = parsed.values["--max-depth"] {
            guard let maxDepth = Int64(maxDepthRaw) else {
                writeStderr("--max-depth must be an integer.\n")
                return 1
            }
            args["max_depth"] = .int(maxDepth)
        }
        if let maxNodesRaw = parsed.values["--max-nodes"] {
            guard let maxNodes = Int64(maxNodesRaw) else {
                writeStderr("--max-nodes must be an integer.\n")
                return 1
            }
            args["max_nodes"] = .int(maxNodes)
        }
        if parsed.booleans.contains("--no-bounds") { args["include_bounds"] = .bool(false) }

        return await runSimpleTool(
            name: AgentToolName.getUITree.rawValue,
            arguments: args,
            timeout: timeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runTapElement(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: [
                "--text", "--label", "--id", "--role", "--index",
                "--duration-ms", "--count", "--wait-ms", "--timeout-ms", "--timeout",
            ],
            booleanFlags: ["--exact", "--fail-if-ambiguous", "--allow-disabled", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("Usage: dhp tap-element <device_id> [--text <t>] [--label <l>] [--id <id>] [--role <r>] [--exact] [--index <n>] [--fail-if-ambiguous] [--allow-disabled] [--duration-ms <ms>] [--count <1..3>] [--wait-ms <ms>] [--timeout <sec>] [--json]\n")
            return 1
        }
        guard let explicitOrDefaultTimeout = parseTimeout(parsed.values["--timeout"], defaultFor: .tapElement, deviceID: deviceID) else {
            return 1
        }

        var args: [String: JSONValue] = ["device_id": .string(deviceID)]
        if let v = parsed.values["--text"] { args["text"] = .string(v) }
        if let v = parsed.values["--label"] { args["label"] = .string(v) }
        if let v = parsed.values["--id"] { args["id"] = .string(v) }
        if let v = parsed.values["--role"] { args["role"] = .string(v) }
        if parsed.booleans.contains("--exact") { args["exact"] = .bool(true) }
        if parsed.booleans.contains("--fail-if-ambiguous") { args["fail_if_ambiguous"] = .bool(true) }
        if parsed.booleans.contains("--allow-disabled") { args["require_enabled"] = .bool(false) }
        if let rawIndex = parsed.values["--index"] {
            guard let idx = Int64(rawIndex) else {
                writeStderr("--index must be an integer.\n")
                return 1
            }
            args["index"] = .int(idx)
        }
        if let rawDuration = parsed.values["--duration-ms"] {
            guard let duration = Int64(rawDuration) else {
                writeStderr("--duration-ms must be an integer.\n")
                return 1
            }
            args["duration_ms"] = .int(duration)
        }
        if let rawCount = parsed.values["--count"] {
            guard let count = Int64(rawCount) else {
                writeStderr("--count must be an integer.\n")
                return 1
            }
            args["count"] = .int(count)
        }
        var ipcTimeout = explicitOrDefaultTimeout
        if let rawWait = parsed.values["--wait-ms"] ?? parsed.values["--timeout-ms"] {
            guard let waitMs = Int64(rawWait) else {
                writeStderr("--wait-ms must be an integer.\n")
                return 1
            }
            args["timeout_ms"] = .int(waitMs)
            if parsed.values["--timeout"] == nil {
                let minSeconds = Int(ceil(Double(max(0, waitMs)) / 1000.0)) + 60
                ipcTimeout = max(ipcTimeout, .seconds(minSeconds))
            }
        }

        return await runSimpleTool(
            name: AgentToolName.tapElement.rawValue,
            arguments: args,
            timeout: ipcTimeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    private static func runWaitForElement(_ arguments: [String]) async -> Int32 {
        let parsed = parseFlags(
            arguments,
            valuedFlags: [
                "--text", "--label", "--id", "--role", "--index",
                "--state", "--wait-ms", "--timeout-ms", "--poll-ms", "--timeout",
            ],
            booleanFlags: ["--exact", "--json"]
        )
        if let err = parsed.error {
            writeStderr("\(err)\n")
            return 1
        }
        guard let deviceID = parsed.positionals.first else {
            writeStderr("Usage: dhp wait <device_id> [--text <t>] [--label <l>] [--id <id>] [--role <r>] [--exact] [--index <n>] [--state present|absent] [--wait-ms <ms>] [--poll-ms <ms>] [--timeout <sec>] [--json]\n")
            return 1
        }
        guard let explicitOrDefaultTimeout = parseTimeout(parsed.values["--timeout"], defaultFor: .waitForElement, deviceID: deviceID) else {
            return 1
        }

        var args: [String: JSONValue] = ["device_id": .string(deviceID)]
        if let v = parsed.values["--text"] { args["text"] = .string(v) }
        if let v = parsed.values["--label"] { args["label"] = .string(v) }
        if let v = parsed.values["--id"] { args["id"] = .string(v) }
        if let v = parsed.values["--role"] { args["role"] = .string(v) }
        if parsed.booleans.contains("--exact") { args["exact"] = .bool(true) }
        if let rawIndex = parsed.values["--index"] {
            guard let idx = Int64(rawIndex) else {
                writeStderr("--index must be an integer.\n")
                return 1
            }
            args["index"] = .int(idx)
        }
        if let state = parsed.values["--state"] { args["state"] = .string(state) }
        var ipcTimeout = explicitOrDefaultTimeout
        if let rawWait = parsed.values["--wait-ms"] ?? parsed.values["--timeout-ms"] {
            guard let waitMs = Int64(rawWait) else {
                writeStderr("--wait-ms must be an integer.\n")
                return 1
            }
            args["timeout_ms"] = .int(waitMs)
            if parsed.values["--timeout"] == nil {
                let minSeconds = Int(ceil(Double(max(0, waitMs)) / 1000.0)) + 35
                ipcTimeout = max(ipcTimeout, .seconds(minSeconds))
            }
        }
        if let rawPoll = parsed.values["--poll-ms"] {
            guard let pollMs = Int64(rawPoll) else {
                writeStderr("--poll-ms must be an integer.\n")
                return 1
            }
            args["poll_interval_ms"] = .int(pollMs)
        }

        return await runSimpleTool(
            name: AgentToolName.waitForElement.rawValue,
            arguments: args,
            timeout: ipcTimeout,
            prettyJSON: !parsed.booleans.contains("--json")
        )
    }

    // MARK: - Shared Helpers

    private static func runSimpleTool(
        name: String,
        arguments: [String: JSONValue],
        timeout: Duration,
        prettyJSON: Bool
    ) async -> Int32 {
        let client = LocalSocketClient(
            socketURL: AgentSocketPaths.defaultSocketURL(),
            clientName: "dhp",
            clientVersion: resolvedVersion,
            mode: .cli
        )
        defer { client.disconnect() }

        do {
            let result = try await client.callTool(name: name, arguments: arguments, timeout: timeout)
            return emitToolTextResult(result, prettyJSON: prettyJSON)
        } catch {
            writeStderr("\(OfflineDoctor.connectionHint(error: error))\n")
            return 2
        }
    }

    private static func parseTimeout(
        _ raw: String?,
        defaultFor tool: AgentToolName,
        deviceID: String? = nil
    ) -> Duration? {
        guard let raw else { return tool.defaultTimeout(deviceID: deviceID) }
        guard let seconds = Int(raw), seconds >= 1, seconds <= 600 else {
            writeStderr("--timeout must be an integer number of seconds between 1 and 600.\n")
            return nil
        }
        return .seconds(seconds)
    }

    private static func parseBoolToken(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "on", "yes": return true
        case "0", "false", "off", "no": return false
        default: return nil
        }
    }

    private static func emitToolTextResult(_ result: MCPCallToolResult, prettyJSON: Bool) -> Int32 {
        let texts = result.content.compactMap { item -> String? in
            if case .text(let value) = item { return value }
            return nil
        }
        let combined = texts.joined(separator: "\n")
        if result.isError == true {
            writeStderr(combined + "\n")
            return 1
        }
        if prettyJSON,
           let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(combined.utf8)),
           let pretty = try? JSONValue.encodePrettyJSON(parsed) {
            writeStdout(pretty + "\n")
        } else {
            writeStdout(combined + "\n")
        }
        return 0
    }

    // MARK: - Argument Parsing & Raw I/O

    private struct ParsedFlags {
        var positionals: [String] = []
        var values: [String: String] = [:]
        var multiValues: [String: [String]] = [:]
        var booleans: Set<String> = []
        var error: String?
    }

    private static func parseFlags(
        _ arguments: [String],
        valuedFlags: Set<String>,
        multiValuedFlags: Set<String> = [],
        booleanFlags: Set<String>
    ) -> ParsedFlags {
        var result = ParsedFlags()
        var index = 0
        var acceptOptions = true
        while index < arguments.count {
            let arg = arguments[index]
            if acceptOptions && arg == "--" {
                acceptOptions = false
                index += 1
                continue
            }
            if acceptOptions && booleanFlags.contains(arg) {
                result.booleans.insert(arg)
                index += 1
            } else if acceptOptions && valuedFlags.contains(arg) {
                guard index + 1 < arguments.count else {
                    result.error = "\(arg) requires a value."
                    return result
                }
                result.values[arg] = arguments[index + 1]
                index += 2
            } else if acceptOptions && multiValuedFlags.contains(arg) {
                guard index + 1 < arguments.count else {
                    result.error = "\(arg) requires a value."
                    return result
                }
                result.multiValues[arg, default: []].append(arguments[index + 1])
                index += 2
            } else if acceptOptions && arg.hasPrefix("-") {
                result.error = "Unknown option: \(arg)"
                return result
            } else {
                result.positionals.append(arg)
                index += 1
            }
        }
        return result
    }

    private static func writeStdout(_ text: String) {
        writeAll(fd: STDOUT_FILENO, data: Data(text.utf8))
    }

    private static func writeStderr(_ text: String) {
        writeAll(fd: STDERR_FILENO, data: Data(text.utf8))
    }

    private static func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base + offset, data.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }
}

// MARK: - Persistent Auto-Reconnecting Bridge Actor

private actor MCPClientBridge {
    private let socketURL: URL
    private let cliVersion: String
    private var clientName = "MCP Client"
    private var clientVersion = ""
    private var client: LocalSocketClient?

    init(socketURL: URL, cliVersion: String) {
        self.socketURL = socketURL
        self.cliVersion = cliVersion
    }

    func setClientInfo(_ info: MCPImplementationInfo) async {
        clientName = info.name
        clientVersion = info.version
        client?.disconnect()
        let fresh = makeClient()
        client = fresh
        // Best-effort eager connect so Settings immediately shows the connected
        // client when Device Hub Pro is already open.
        try? await fresh.ensureConnected()
    }

    func callTool(id: String, name: String, arguments: [String: JSONValue]) async -> MCPCallToolResult {
        let activeClient = client ?? {
            let created = makeClient()
            client = created
            return created
        }()
        let timeout = AgentToolCatalog.defaultTimeout(for: name, arguments: arguments)

        do {
            return try await activeClient.callTool(
                id: id,
                name: name,
                arguments: arguments,
                timeout: timeout
            )
        } catch {
            if case LocalSocketError.disconnected = error {
                activeClient.disconnect()
                // Only auto-retry idempotent read-only tools; mutating/control
                // tools must never be silently re-executed after a mid-flight drop.
                if AgentToolCatalog.isIdempotentReadOnly(name),
                   let retried = try? await activeClient.callTool(
                       id: id,
                       name: name,
                       arguments: arguments,
                       timeout: timeout
                   ) {
                    return retried
                }
                if !AgentToolCatalog.isIdempotentReadOnly(name) {
                    return .error(
                        "Connection to Device Hub Pro dropped while executing '\(name)'. The operation was not automatically retried to avoid duplicate side effects."
                    )
                }
            }
            if name == AgentToolName.doctor.rawValue {
                let offline = OfflineDoctor.report(socketURL: socketURL, cliVersion: cliVersion, error: error)
                return .json(offline)
            }
            return .error(OfflineDoctor.connectionHint(error: error))
        }
    }

    func disconnect() {
        client?.disconnect()
        client = nil
    }

    private func makeClient() -> LocalSocketClient {
        LocalSocketClient(
            socketURL: socketURL,
            clientName: clientName,
            clientVersion: clientVersion.isEmpty ? cliVersion : clientVersion,
            mode: .mcp
        )
    }
}

// MARK: - Offline Doctor Fallback

private enum OfflineDoctor {
    struct Report: Encodable {
        let connected: Bool
        let healthy: Bool
        let cli_version: String
        let socket_path: String
        let socket_exists: Bool
        let app_installed_in_applications: Bool
        let error: String
        let hint: String
    }

    static func report(socketURL: URL, cliVersion: String, error: Error) -> Report {
        let fm = FileManager.default
        let socketExists = fm.fileExists(atPath: socketURL.path)
        let userAppsPath = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Device Hub Pro.app").path
        let appInstalled = fm.fileExists(atPath: "/Applications/Device Hub Pro.app")
            || fm.fileExists(atPath: userAppsPath)
        return Report(
            connected: false,
            healthy: false,
            cli_version: cliVersion,
            socket_path: socketURL.path,
            socket_exists: socketExists,
            app_installed_in_applications: appInstalled,
            error: "\(error)",
            hint: connectionHint(error: error)
        )
    }

    static func connectionHint(error: Error) -> String {
        switch error {
        case LocalSocketError.notRunning:
            return "Could not connect to Device Hub Pro. Make sure Device Hub Pro is open and Settings ▸ AI Agents (MCP & CLI) ▸ Allow AI agents to inspect devices is enabled."
        default:
            return "\(error)"
        }
    }

    static func formatText(_ report: Report) -> String {
        """
        Device Hub Pro Doctor (offline)
          CLI version:   \(report.cli_version)
          Connected:     no
          Socket path:   \(report.socket_path) (\(report.socket_exists ? "present" : "not found"))
          App installed: \(report.app_installed_in_applications ? "/Applications/Device Hub Pro.app" : "not in /Applications")
          Hint:          \(report.hint)
        """
    }
}

// Synchronous entry point (no `async_Main` weak AFP thunk emitted, keeping
// `Scripts/check-async-odr.sh` clean across all executable targets).
signal(SIGPIPE, SIG_IGN)
Task {
    let exitCode = await DHPCLI.run(Array(CommandLine.arguments.dropFirst()))
    Foundation.exit(exitCode)
}
dispatchMain()
