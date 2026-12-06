import Foundation

/// Built-in MCP workflow prompts exposed via `prompts/list` and `prompts/get`
/// (surfaced as slash commands in MCP clients such as Claude Code, Cursor,
/// Qwen Code, and Codex).
public enum AgentPromptCatalog {
    public enum PromptLookupError: Error, Equatable, CustomStringConvertible {
        case unknownPrompt(String)
        case missingRequiredArgument(prompt: String, argument: String)

        public var description: String {
            switch self {
            case .unknownPrompt(let name):
                return "Unknown prompt: \(name)"
            case .missingRequiredArgument(let prompt, let argument):
                return "Prompt '\(prompt)' requires non-empty argument '\(argument)'."
            }
        }
    }

    public static let prompts: [MCPPromptDefinition] = [
        MCPPromptDefinition(
            name: "inspect_device",
            title: "Inspect Active Device",
            description: "Read-only overview of the currently selected or specified device: health, device info, compact screenshot, and interactive UI tree.",
            arguments: [
                MCPPromptArgument(
                    name: "device_id",
                    description: "Optional explicit device_id from list_devices. Omit to inspect the currently selected or mirrored device.",
                    required: false
                ),
            ]
        ),
        MCPPromptDefinition(
            name: "triage_crash",
            title: "Triage Crash & Error Logs",
            description: "Collect crash reports, recent error/warning logs, and a compact screenshot for an app to diagnose a failure.",
            arguments: [
                MCPPromptArgument(
                    name: "app_id",
                    description: "Optional Android package name or iOS bundle identifier to filter logs and crashes.",
                    required: false
                ),
                MCPPromptArgument(
                    name: "device_id",
                    description: "Optional explicit device_id from list_devices.",
                    required: false
                ),
            ]
        ),
        MCPPromptDefinition(
            name: "verify_ui_flow",
            title: "Verify UI Flow",
            description: "Drive and verify a user flow using semantic UI inspection (get_ui_tree, tap_element, type_text, wait_for_element).",
            arguments: [
                MCPPromptArgument(
                    name: "goal",
                    description: "What flow to execute and verify (e.g. 'Sign in and confirm the home feed loads').",
                    required: true
                ),
                MCPPromptArgument(
                    name: "app_id",
                    description: "Optional package name or bundle identifier to launch fresh before starting.",
                    required: false
                ),
                MCPPromptArgument(
                    name: "device_id",
                    description: "Optional explicit device_id from list_devices.",
                    required: false
                ),
            ]
        ),
        MCPPromptDefinition(
            name: "audit_dark_and_landscape",
            title: "Audit Dark Mode & Landscape Layout",
            description: "Check the current screen across Light/Dark appearance and Portrait/Landscape orientation, report layout issues, and restore original settings.",
            arguments: [
                MCPPromptArgument(
                    name: "app_id",
                    description: "Optional package name or bundle identifier to ensure is in the foreground.",
                    required: false
                ),
                MCPPromptArgument(
                    name: "device_id",
                    description: "Optional explicit device_id from list_devices.",
                    required: false
                ),
            ]
        ),
        MCPPromptDefinition(
            name: "reproduce_with_replay",
            title: "Reproduce Bug with Replay Clip",
            description: "Run reproduction steps on a running device, immediately capture a rolling replay clip (save_replay), and gather matching logs and a screenshot.",
            arguments: [
                MCPPromptArgument(
                    name: "steps",
                    description: "Steps to reproduce the issue on the device.",
                    required: true
                ),
                MCPPromptArgument(
                    name: "app_id",
                    description: "Optional package name or bundle identifier to launch and filter logs for.",
                    required: false
                ),
                MCPPromptArgument(
                    name: "device_id",
                    description: "Optional explicit device_id from list_devices.",
                    required: false
                ),
            ]
        ),
    ]

    public static func render(
        name: String,
        arguments: [String: String]
    ) throws -> MCPGetPromptResult {
        guard let definition = prompts.first(where: { $0.name == name }) else {
            throw PromptLookupError.unknownPrompt(name)
        }

        func optionalArg(_ key: String) -> String? {
            let trimmed = arguments[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }

        func requiredArg(_ key: String) throws -> String {
            guard let value = optionalArg(key) else {
                throw PromptLookupError.missingRequiredArgument(prompt: name, argument: key)
            }
            return value
        }

        let targetLine: String = {
            if let deviceID = optionalArg("device_id") {
                return "Target explicit device `\(deviceID)` (verify it with `list_devices` first)."
            }
            return "Call `list_devices` first and target the currently selected/mirrored running device (never pass implicit selectors such as `booted` or `all`; ask me before booting anything or touching a physical phone)."
        }()

        let promptText: String
        switch name {
        case "inspect_device":
            promptText = """
            Inspect my mobile device using the `device-hub-pro` MCP tools (read-only — do not tap, type, or change settings).

            1. \(targetLine)
            2. Call `get_device_info` to check OS, screen dimensions, lock state, and capabilities.
            3. Capture a compact screenshot (`screenshot` with `max_dimension: 1080`).
            4. If `ui_tree` is supported, call `get_ui_tree` with `interactive_only: true` and `max_nodes: 100`.
            5. Summarize what is currently on screen, key visible controls, and any health warnings.
            """

        case "triage_crash":
            let appFilter = optionalArg("app_id").map { " for app `\($0)`" } ?? ""
            promptText = """
            Triage a crash or runtime error\(appFilter) using the `device-hub-pro` MCP tools.

            1. \(targetLine)
            2. Call `get_crash_reports`\(optionalArg("app_id").map { " (passing `app_id: \"\($0)\"`)" } ?? "") with `limit: 5` and read the newest relevant crash report if any exist.
            3. Call `get_logs` with `level: "warn"`\(optionalArg("app_id").map { " and `app_id: \"\($0)\"`" } ?? "") (`limit: 120`) to collect recent warnings/errors.
            4. Capture one compact `screenshot` (`max_dimension: 1080`) of the current state.
            5. Correlate the crash/log evidence with code in this workspace (if open), explain the likely root cause concisely, and suggest the smallest clean fix.
            """

        case "verify_ui_flow":
            let goal = try requiredArg("goal")
            let appStep = optionalArg("app_id").map {
                "2. Launch `\($0)` fresh with `launch_app` (`terminate_running: true`)."
            } ?? "2. Inspect the currently foreground app (or launch the target app if needed)."
            promptText = """
            Execute and verify this mobile UI flow using the `device-hub-pro` MCP tools:
            > \(goal)

            Rules & steps:
            1. \(targetLine)
            \(appStep)
            3. Prefer `get_ui_tree` (`interactive_only: true`), `tap_element`, `type_text`, and `wait_for_element` over guessing pixel coordinates. Re-query after navigation or keyboard appearance because bounds shift.
            4. If a screen lacks accessibility labels, capture a compact `screenshot` (`max_dimension: 1080`) and tap with `coordinate_space: "normalized"`.
            5. Verify the final expected state with `wait_for_element` or `get_ui_tree` plus one final `screenshot`, and report each step's result and any bugs found.
            """

        case "audit_dark_and_landscape":
            let appStep = optionalArg("app_id").map {
                "2. Ensure `\($0)` is open in the foreground (`launch_app`)."
            } ?? "2. Audit whichever app is currently open in the foreground."
            promptText = """
            Audit the current mobile screen across Light/Dark appearance and Portrait/Landscape orientation using the `device-hub-pro` MCP tools.

            1. \(targetLine)
            \(appStep)
            3. Capture baseline state: `screenshot` (`max_dimension: 1080`) + `get_ui_tree` (`interactive_only: true`).
            4. Switch appearance to `dark` via `set_device_settings`, capture a compact `screenshot`, and check contrast/readability.
            5. Rotate to `landscape_left` via `set_device_settings`, capture a compact `screenshot` + `get_ui_tree`, and check for clipped text, overlapping controls, or off-screen buttons.
            6. Always restore appearance to `light` (or the original appearance) and orientation to `portrait` when finished.
            7. Report concrete visual or accessibility issues found across the 4 states.
            """

        case "reproduce_with_replay":
            let steps = try requiredArg("steps")
            let appStep = optionalArg("app_id").map {
                "2. Launch `\($0)` cleanly via `launch_app` (`terminate_running: true`)."
            } ?? "2. Start from the current foreground screen."
            promptText = """
            Reproduce the following bug on a running device and capture video + log evidence using the `device-hub-pro` MCP tools:
            > \(steps)

            1. \(targetLine)
            \(appStep)
            3. Drive the steps using `get_ui_tree`, `tap_element`, `type_text`, `swipe`, and `wait_for_element`.
            4. Immediately after the issue reproduces (or at the point of failure), call `save_replay` to save the rolling video clip, plus `screenshot` (`max_dimension: 1080`) and `get_logs` (`level: "warn"`\(optionalArg("app_id").map { ", `app_id: \"\($0)\"`" } ?? "")).
            5. Summarize whether the issue reproduced, include the saved replay path, and highlight the key log lines or UI state.
            """

        default:
            throw PromptLookupError.unknownPrompt(name)
        }

        return MCPGetPromptResult(
            description: definition.description,
            messages: [
                MCPPromptMessage(role: "user", content: .text(promptText)),
            ]
        )
    }
}
