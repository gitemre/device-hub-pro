import Foundation

/// Client setup snippets and the embedded Agent Skill (`SKILL.md`).
///
/// Embedded as Swift string constants rather than SwiftPM `.bundle` resources so
/// `Contents/MacOS/dhp` works identically from a packaged `.app`, a symlink on
/// `$PATH`, `.build/debug/dhp`, or `swift test` without ever calling
/// `Bundle.module`.
public enum AgentSetupTemplates {
    /// Default installed path inside `/Applications`.
    public static let defaultCLIPath = "/Applications/Device Hub Pro.app/Contents/MacOS/dhp"

    /// Shell-safe quoted Claude Code setup command.
    public static func claudeCodeCommand(cliPath: String = defaultCLIPath) -> String {
        let escaped = cliPath.replacingOccurrences(of: "\"", with: "\\\"")
        return "claude mcp add --transport stdio device-hub-pro -- \"\(escaped)\" mcp"
    }

    /// Standard `mcpServers` JSON snippet for Cursor, Claude Desktop, and Codex
    /// (uses the absolute path so GUI apps do not rely on shell `$PATH`).
    public static func mcpJSONConfig(cliPath: String = defaultCLIPath) -> String {
        let config: [String: JSONValue] = [
            "mcpServers": .object([
                "device-hub-pro": .object([
                    "command": .string(cliPath),
                    "args": .array([.string("mcp")]),
                ]),
            ]),
        ]
        return (try? JSONValue.encodePrettyJSON(config)) ?? "{}"
    }

    /// Machine-independent, self-contained setup prompt that users can paste
    /// directly into any AI coding agent (Claude Code, Cursor, Codex, Qwen Code,
    /// Antigravity, Gemini CLI, Windsurf, etc.) on any Mac — containing zero
    /// user-specific paths — so the agent locates `dhp`, registers the
    /// `device-hub-pro` stdio MCP server safely, and verifies connectivity.
    public static func agentSetupPrompt() -> String {
        return """
        Set up the Device Hub Pro MCP server (`device-hub-pro`, stdio transport) for this AI client on this Mac so you can inspect and control my Android and iOS devices.

        Please do the following:
        1. Locate the `dhp` executable inside Device Hub Pro on this Mac by checking in order (stop at the first executable found):
           - `/Applications/Device Hub Pro.app/Contents/MacOS/dhp`
           - `$HOME/Applications/Device Hub Pro.app/Contents/MacOS/dhp`
           - `command -v dhp` (if installed on PATH; resolve symlinks if needed)
           - The currently running `DeviceHubPro` process (`ps -ax -o comm=` → sibling `dhp` in the same `Contents/MacOS/` directory)
           - Spotlight: `mdfind 'kMDItemCFBundleIdentifier == "io.github.gitemre.devicehubpro"'` → append `/Contents/MacOS/dhp`
           If none of those exist, ask me where `Device Hub Pro.app` is installed before proceeding.
        2. Register `device-hub-pro` in your own MCP configuration using that absolute path as `command` and `["mcp"]` as `args`. Merge with any existing servers — never overwrite or remove existing servers or secrets. Standard `mcpServers` JSON shape (adapt if this client uses TOML or a CLI command such as `claude mcp add` or `qwen mcp add`):
        ```json
        {
          "mcpServers": {
            "device-hub-pro": {
              "command": "<ABSOLUTE_PATH_TO_DHP>",
              "args": ["mcp"]
            }
          }
        }
        ```
        3. Run `"<ABSOLUTE_PATH_TO_DHP>" doctor --json` (quoted for spaces) to verify Device Hub Pro is running and listening.
        4. If you need a reload or restart to pick up the new MCP server, tell me clearly; otherwise call `list_devices` via the `device-hub-pro` MCP server to confirm it works.
        5. Briefly tell me if I still need to enable read-only inspection, control actions, or physical devices in **Device Hub Pro ▸ Settings ▸ AI Agents (MCP & CLI)**. Do not change macOS system settings or interact with any physical phone without asking me first.
        """
    }

    /// Public GitHub guide URL opened by Settings ▸ AI Agents ▸ Open Guide.
    public static let guideURL = URL(string: "https://github.com/gitemre/device-hub-pro/blob/main/docs/ai-agents.md")!

    /// Short copy-pasteable post-setup example prompts shown in Settings and docs.
    public struct UsageExample: Sendable, Equatable, Identifiable {
        public let id: String
        public let title: String
        public let prompt: String

        public init(id: String, title: String, prompt: String) {
            self.id = id
            self.title = title
            self.prompt = prompt
        }
    }

    public static let usageExamples: [UsageExample] = [
        UsageExample(
            id: "inspect",
            title: "Inspect Screen",
            prompt: "List my connected devices in Device Hub Pro, capture a compact screenshot of the selected device, and inspect its interactive UI elements."
        ),
        UsageExample(
            id: "triage",
            title: "Triage Crash",
            prompt: "Use Device Hub Pro to pull the latest crash report, recent error logs, and a screenshot from my running device, then explain the root cause in this codebase."
        ),
        UsageExample(
            id: "flow",
            title: "Test UI Flow",
            prompt: "Launch my app on the running device via Device Hub Pro, complete the sign-in flow using get_ui_tree and tap_element, and verify the next screen appears with wait_for_element."
        ),
        UsageExample(
            id: "audit",
            title: "Dark & Landscape",
            prompt: "Check the current app screen in Device Hub Pro across Light and Dark mode and Portrait and Landscape orientations, report any clipped or overlapping UI, and restore Light + Portrait afterwards."
        ),
    ]

    /// Embedded `SKILL.md` for coding agents that prefer token-lean CLI calls
    /// (`dhp`) or want usage conventions alongside the MCP server.
    public static let skillMarkdown: String = #"""
---
name: device-hub-pro
description: Inspect and control Android emulators, iOS simulators, and enabled physical devices via Device Hub Pro (UI/accessibility trees, semantic element targeting & waits, screenshots, tap/swipe/type/buttons, app lifecycle, boot/shutdown, device controls, logs, crash reports, replay clips, diagnostics).
---

# Device Hub Pro (`dhp`)

Use Device Hub Pro to inspect and control Android and iOS devices managed on this Mac.
Both the `device-hub-pro` MCP server and the `dhp` CLI expose the same 27 tools.

## Prerequisites

1. Open **Device Hub Pro**.
2. Enable **Settings ▸ AI Agents (MCP & CLI) ▸ Allow AI agents to inspect devices** for read-only inspection (including `get_ui_tree` and `wait_for_element`).
3. Enable **Allow AI agents to control devices** for input (`tap`, `tap_element`, `swipe`, `type_text`, `press_button`), app lifecycle, virtual device boot/shutdown, and device controls.
4. Physical devices are hidden by default; enable **Include physical devices** only when explicitly needed.

## Core Rules

- Always discover explicit device IDs first (`dhp devices --json` or `list_devices`).
- Never pass implicit selectors such as `booted`, `all`, or `default` as a `device_id`.
- Respect `is_selected` and `is_mirrored` in `list_devices` to identify what the user is currently viewing.
- Prefer `get_ui_tree` (`--interactive`), `tap_element`, and `wait_for_element` over guessing pixel coordinates from screenshots (works on Android devices, iOS simulators, and visibly open physical iPhones).
- Prefer `max_dimension` <= `1080` (or `format: jpeg`) for screenshots to keep image payloads compact.
- When tapping or swiping from a screenshot, pass `coordinate_space: "normalized"` (`0...1`) or pass `reference_width`/`reference_height` matching `screenshot`'s `returned_width`/`returned_height` so Device Hub Pro scales accurately across resized frames and rotated displays.
- Physical iPhone interactive input (`tap`, `swipe`, `type_text`, `press_button`) and UI inspection (`get_ui_tree`, `tap_element`, `wait_for_element`) require the iPhone to be enabled with "Use This Device…", visibly selected/open in a Device Hub Pro window, and (for mutating actions or starting the signed XCTest runner) **Allow AI agents to control devices**. Fast Input handles touch/swipe/buttons; the signed XCTest runner handles typing, Siri, and UI trees. Destructive management (`reboot`, `unpair`, `pair`, `sysdiagnose`) always remains disabled.

## CLI Quick Reference

```bash
# Phase 1 — Inspect ("See")
dhp doctor --json
dhp devices --json
dhp devices --platform android --state running --json
dhp info <device_id> --json
dhp screenshot <device_id> --out /tmp/screen.png --max-dim 1080
dhp apps <device_id> --scope user --json
dhp logs <device_id> --level warn --limit 100 --json
dhp crashes <device_id> --limit 10 --json
dhp replay <device_id> --out /tmp/repro.mp4

# Phase 2 — Control ("Act")
dhp tap <device_id> 0.5 0.5 --space normalized
dhp tap <device_id> 240 520 --ref-w 498 --ref-h 1080 --duration-ms 600
dhp swipe <device_id> 0.5 0.8 0.5 0.2 --space normalized --duration-ms 300
dhp type <device_id> "hello@example.com" --submit
dhp button <device_id> home
dhp install <device_id> /abs/path/to/app.apk
dhp uninstall <device_id> com.example.app
dhp launch <device_id> com.example.app --terminate-running
dhp terminate <device_id> com.example.app
dhp clear-data <device_id> com.example.app
dhp open-url <device_id> "myapp://checkout"
dhp boot android-avd:Pixel_9
dhp shutdown android:emulator-5554
dhp set-settings <device_id> --appearance dark --orientation landscape_left --clean-status-bar on
dhp location <device_id> --lat 37.7749 --lon -122.4194
dhp clipboard <device_id> get
dhp clipboard <device_id> set "verification-code-123"
dhp simulate <device_id> push_notification --app com.example.app --title "Alert" --body "Hello"
dhp simulate <device_id> biometric --match true
dhp simulate <device_id> memory_warning --app com.example.app
dhp simulate <device_id> permission --app com.example.app --action grant --service location

# Phase 3 — UI Tree & Semantic Element Targeting ("Inspect & Target")
dhp ui-tree <device_id> --interactive --json
dhp ui-tree <device_id> --query "Sign In" --format tree --json
dhp tap-element <device_id> --text "Continue" --role button --wait-ms 5000
dhp tap-element <device_id> --id login_button --fail-if-ambiguous
dhp wait <device_id> --text "Welcome" --wait-ms 10000
dhp wait <device_id> --id loading_spinner --state absent --wait-ms 10000
```

## MCP Tool Mapping

| CLI | MCP Tool |
|---|---|
| `dhp doctor` | `doctor` |
| `dhp devices` | `list_devices` |
| `dhp info <id>` | `get_device_info` |
| `dhp screenshot <id>` | `screenshot` |
| `dhp apps <id>` | `list_apps` |
| `dhp logs <id>` | `get_logs` |
| `dhp crashes <id>` | `get_crash_reports` |
| `dhp replay <id>` | `save_replay` |
| `dhp tap <id> <x> <y>` | `tap` |
| `dhp swipe <id> <x1> <y1> <x2> <y2>` | `swipe` |
| `dhp type <id> <text>` | `type_text` |
| `dhp button <id> <name>` | `press_button` |
| `dhp install <id> <path>` | `install_app` |
| `dhp uninstall <id> <app>` | `uninstall_app` |
| `dhp launch <id> <app>` | `launch_app` |
| `dhp terminate <id> <app>` | `terminate_app` |
| `dhp clear-data <id> <app>` | `clear_app_data` |
| `dhp open-url <id> <url>` | `open_url` |
| `dhp boot <id>` | `boot_device` |
| `dhp shutdown <id>` | `shutdown_device` |
| `dhp set-settings <id> ...` | `set_device_settings` |
| `dhp location <id> ...` | `set_location` |
| `dhp clipboard <id> ...` | `clipboard` |
| `dhp simulate <id> ...` | `simulate_event` |
| `dhp ui-tree <id> ...` | `get_ui_tree` |
| `dhp tap-element <id> ...` | `tap_element` |
| `dhp wait <id> ...` | `wait_for_element` |

## Recommended Workflows

- **Inspect before acting:** `list_devices` → `get_device_info` → `get_ui_tree(interactive_only: true)` (or `screenshot` with `max_dimension: 1080`).
- **Crash & error triage:** `get_crash_reports` + `get_logs(level: "warn")` + `screenshot` → correlate with workspace source.
- **Reliable UI flow verification:** `launch_app(terminate_running: true)` → `get_ui_tree` → `tap_element` / `type_text` → `wait_for_element` (re-query after keyboard opens or navigation shifts coordinates).
- **Theme & orientation audit:** `set_device_settings(appearance: "dark")` / `orientation: "landscape_left"` → `screenshot` + `get_ui_tree` → always restore original appearance and `portrait`.
- **Repro with video evidence:** run repro steps → `save_replay` immediately after failure → attach logs and screenshot.
- **Built-in MCP prompts:** clients supporting MCP prompts also expose `inspect_device`, `triage_crash`, `verify_ui_flow`, `audit_dark_and_landscape`, and `reproduce_with_replay` via `prompts/list`.
"""#
}
