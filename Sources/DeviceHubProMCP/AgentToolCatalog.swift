import Foundation

/// Canonical MCP tool names across Phase 1 ("See"), Phase 2 ("Act"), and
/// Phase 3 ("Inspect & Target").
public enum AgentToolName: String, CaseIterable, Sendable, Codable {
    // Phase 1 — See (8)
    case doctor = "doctor"
    case listDevices = "list_devices"
    case getDeviceInfo = "get_device_info"
    case screenshot = "screenshot"
    case listApps = "list_apps"
    case getLogs = "get_logs"
    case getCrashReports = "get_crash_reports"
    case saveReplay = "save_replay"

    // Phase 2 — Act: Input & Interaction (4)
    case tap = "tap"
    case swipe = "swipe"
    case typeText = "type_text"
    case pressButton = "press_button"

    // Phase 2 — Act: App Lifecycle & Deep Links (6)
    case installApp = "install_app"
    case uninstallApp = "uninstall_app"
    case launchApp = "launch_app"
    case terminateApp = "terminate_app"
    case clearAppData = "clear_app_data"
    case openURL = "open_url"

    // Phase 2 — Act: Device Lifecycle (2)
    case bootDevice = "boot_device"
    case shutdownDevice = "shutdown_device"

    // Phase 2 — Act: Device Controls & Simulation (4)
    case setDeviceSettings = "set_device_settings"
    case setLocation = "set_location"
    case clipboard = "clipboard"
    case simulateEvent = "simulate_event"

    // Phase 3 — Inspect & Target (3)
    case getUITree = "get_ui_tree"
    case tapElement = "tap_element"
    case waitForElement = "wait_for_element"

    /// True for tools that require `Allow AI agents to control devices`
    /// (`mcpAllowControlActions == true`).
    public var requiresControlPermission: Bool {
        switch self {
        case .doctor, .listDevices, .getDeviceInfo, .screenshot,
             .listApps, .getLogs, .getCrashReports, .saveReplay,
             .getUITree, .waitForElement:
            return false
        case .tap, .swipe, .typeText, .pressButton,
             .installApp, .uninstallApp, .launchApp, .terminateApp,
             .clearAppData, .openURL,
             .bootDevice, .shutdownDevice,
             .setDeviceSettings, .setLocation, .clipboard, .simulateEvent,
             .tapElement:
            return true
        }
    }

    /// True only for read-only, side-effect-free tools that are safe to
    /// auto-retry once if the local IPC socket dropped mid-flight.
    public var isIdempotentReadOnly: Bool {
        switch self {
        case .doctor, .listDevices, .getDeviceInfo, .screenshot,
             .listApps, .getLogs, .getCrashReports,
             .getUITree, .waitForElement:
            return true
        case .saveReplay,
             .tap, .swipe, .typeText, .pressButton,
             .installApp, .uninstallApp, .launchApp, .terminateApp,
             .clearAppData, .openURL,
             .bootDevice, .shutdownDevice,
             .setDeviceSettings, .setLocation, .clipboard, .simulateEvent,
             .tapElement:
            return false
        }
    }

    /// Default client-side IPC timeout for this tool, allowing a 240 s budget for
    /// first-time signed XCTest runner build/install on physical iPhones (`ios-device:`).
    public func defaultTimeout(deviceID: String?) -> Duration {
        if let deviceID, deviceID.hasPrefix("ios-device:") {
            switch self {
            case .tap, .swipe, .typeText, .pressButton, .getUITree, .tapElement, .waitForElement:
                return .seconds(240)
            default:
                break
            }
        }
        return defaultTimeout
    }

    /// Default client-side IPC timeout for this tool.
    public var defaultTimeout: Duration {
        switch self {
        case .bootDevice, .installApp:
            return .seconds(300)
        case .shutdownDevice:
            return .seconds(100)
        case .uninstallApp:
            return .seconds(90)
        case .tapElement:
            return .seconds(75)
        case .saveReplay, .launchApp, .clearAppData, .setDeviceSettings, .waitForElement:
            return .seconds(60)
        case .doctor, .listDevices, .getDeviceInfo, .screenshot,
             .listApps, .getLogs, .getCrashReports, .getUITree,
             .tap, .swipe, .typeText, .pressButton,
             .terminateApp, .openURL, .setLocation, .clipboard, .simulateEvent:
            return .seconds(45)
        }
    }
}

/// Single source of truth for MCP tool schemas exposed by both `dhp mcp`
/// (locally, even before connecting to the app) and `DeviceHubProApp`.
public enum AgentToolCatalog {
    public static let tools: [MCPToolDefinition] = phase1Tools + phase2Tools + phase3Tools

    public static let phase1Tools: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: AgentToolName.doctor.rawValue,
            description: "Check Device Hub Pro health, connected toolchains (Android SDK, Xcode), AI Agent socket status, control permission status, and scrubbed diagnostic findings. Identifiers inside findings are scrubbed for privacy; call list_devices for actionable device_id values.",
            inputSchema: schema(properties: [:], required: []),
            annotations: MCPToolAnnotations(
                title: "Device Hub Pro Doctor",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.listDevices.rawValue,
            description: "List Android emulators/AVDs, iOS simulators, and (only when explicitly enabled in Settings) physical devices. Returns explicit device_id values and marks devices currently selected or mirrored in Device Hub Pro windows.",
            inputSchema: schema(
                properties: [
                    "platform": enumProperty(
                        ["android", "ios"],
                        description: "Filter by platform (android or ios)."
                    ),
                    "state": enumProperty(
                        ["running", "stopped", "all"],
                        description: "Filter by run state (default: all)."
                    ),
                    "include_hidden": boolProperty(
                        description: "Include unused default and legacy iOS simulators hidden in the sidebar (default: false)."
                    ),
                    "refresh": boolProperty(
                        description: "Trigger an inventory refresh before listing (default: false)."
                    ),
                ],
                required: []
            ),
            annotations: MCPToolAnnotations(
                title: "List Devices",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.getDeviceInfo.rawValue,
            description: "Inspect hardware, OS, display resolution/density, foldable posture, and live mirroring status for an explicit device_id returned by list_devices.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Get Device Info",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.screenshot.rawValue,
            description: "Capture a screenshot of a running device. Returns an image content block plus JSON metadata (original, returned, and logical input dimensions, scale, orientation, capture source). Uses the live frame store when the stage is actively streaming.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "format": enumProperty(
                        ["png", "jpeg"],
                        description: "Image format (default: png; falls back to jpeg if PNG exceeds 4.5 MB)."
                    ),
                    "max_dimension": intProperty(
                        minimum: 0,
                        maximum: 4096,
                        description: "Maximum pixel dimension of the longest edge (default: 1080; 0 for native resolution; non-zero values clamped to 256...4096)."
                    ),
                    "quality": numberProperty(
                        minimum: 0.1,
                        maximum: 1.0,
                        description: "JPEG compression quality between 0.1 and 1.0 (default: 0.85)."
                    ),
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Capture Screenshot",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.listApps.rawValue,
            description: "List installed apps on a running device (package IDs on Android, bundle identifiers on iOS).",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "scope": enumProperty(
                        ["user", "system", "all"],
                        description: "Which apps to list (default: user)."
                    ),
                    "query": stringProperty(
                        description: "Optional case-insensitive substring filter over app ID or name."
                    ),
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "List Installed Apps",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.getLogs.rawValue,
            description: "Read recent log entries from a running device (Android logcat snapshot, iOS simulator unified log snapshot, or an already-active physical iPhone log buffer).",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "app_id": stringProperty(
                        description: "Optional Android package name or iOS bundle identifier / process name filter."
                    ),
                    "level": enumProperty(
                        ["verbose", "debug", "info", "warn", "error", "fatal"],
                        description: "Minimum log level (default: info)."
                    ),
                    "query": stringProperty(
                        description: "Optional case-insensitive substring filter over tag, subsystem, or message."
                    ),
                    "limit": intProperty(
                        minimum: 1,
                        maximum: 500,
                        description: "Maximum entries to return (default: 100, max: 500)."
                    ),
                    "since_seconds": intProperty(
                        minimum: 1,
                        maximum: 300,
                        description: "Lookback window in seconds for iOS simulator unified logs (default: 15, max: 300)."
                    ),
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Read Device Logs",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.getCrashReports.rawValue,
            description: "List recent crash reports for a device (Android crash log buffer, iOS simulator DiagnosticReports, or enabled physical iPhone crash logs). Pass report_id to read a capped excerpt of one report.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "app_id": stringProperty(
                        description: "Optional process name, package name, or bundle identifier filter."
                    ),
                    "kind": enumProperty(
                        ["crashes", "all"],
                        description: "Report kind filter for physical Apple devices (default: crashes)."
                    ),
                    "limit": intProperty(
                        minimum: 1,
                        maximum: 50,
                        description: "Maximum reports to list (default: 10, max: 50)."
                    ),
                    "report_id": stringProperty(
                        description: "Optional report identifier from a prior listing to include a capped text excerpt (up to 8 KB)."
                    ),
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Get Crash Reports",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.saveReplay.rawValue,
            description: "Save the rolling replay buffer (last 15/30/60 seconds) of a currently mirrored device to an MP4 file inside Device Hub Pro's private agent-replays cache folder and return its path.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Save Replay Clip",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false
            )
        ),
    ]

    public static let phase2Tools: [MCPToolDefinition] = [
        // MARK: Input & Interaction
        MCPToolDefinition(
            name: AgentToolName.tap.rawValue,
            description: "Tap, double-tap, or long-press at a point on an Android device, iOS simulator, or visibly open physical iPhone screen. Pass coordinate_space='normalized' (0...1) or provide reference_width/reference_height from the last screenshot for exact scaling. On physical iPhones, uses Fast Input when active or falls back to the signed XCTest runner.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "x": numberProperty(
                        minimum: 0,
                        maximum: 16384,
                        description: "Horizontal coordinate in device pixels, reference screenshot pixels, or normalized 0...1 ratio."
                    ),
                    "y": numberProperty(
                        minimum: 0,
                        maximum: 16384,
                        description: "Vertical coordinate in device pixels, reference screenshot pixels, or normalized 0...1 ratio."
                    ),
                    "duration_ms": intProperty(
                        minimum: 0,
                        maximum: 5000,
                        description: "Press hold duration in milliseconds (default: 0 for tap; 200...5000 for long press)."
                    ),
                    "count": intProperty(
                        minimum: 1,
                        maximum: 3,
                        description: "Tap count (default: 1; use 2 for double tap)."
                    ),
                    "coordinate_space": enumProperty(
                        ["device", "normalized"],
                        description: "Coordinate space: 'device' (upright logical pixels, default) or 'normalized' (0.0...1.0)."
                    ),
                    "reference_width": numberProperty(
                        minimum: 1,
                        maximum: 16384,
                        description: "Optional width of the screenshot image that (x, y) were measured on (e.g. screenshot returned_width)."
                    ),
                    "reference_height": numberProperty(
                        minimum: 1,
                        maximum: 16384,
                        description: "Optional height of the screenshot image that (x, y) were measured on (e.g. screenshot returned_height)."
                    ),
                ],
                required: ["device_id", "x", "y"]
            ),
            annotations: MCPToolAnnotations(
                title: "Tap Screen",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.swipe.rawValue,
            description: "Swipe or drag between two points on an Android device, iOS simulator, or visibly open physical iPhone screen (supports scrolling, pull-to-refresh, and iOS system edge gestures). Pass coordinate_space='normalized' or reference_width/reference_height from the last screenshot for exact scaling.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "from_x": numberProperty(minimum: 0, maximum: 16384, description: "Start X coordinate."),
                    "from_y": numberProperty(minimum: 0, maximum: 16384, description: "Start Y coordinate."),
                    "to_x": numberProperty(minimum: 0, maximum: 16384, description: "End X coordinate."),
                    "to_y": numberProperty(minimum: 0, maximum: 16384, description: "End Y coordinate."),
                    "duration_ms": intProperty(
                        minimum: 50,
                        maximum: 5000,
                        description: "Swipe duration in milliseconds (default: 300)."
                    ),
                    "coordinate_space": enumProperty(
                        ["device", "normalized"],
                        description: "Coordinate space: 'device' (upright logical pixels, default) or 'normalized' (0.0...1.0)."
                    ),
                    "reference_width": numberProperty(
                        minimum: 1,
                        maximum: 16384,
                        description: "Optional width of the screenshot image that coordinates were measured on."
                    ),
                    "reference_height": numberProperty(
                        minimum: 1,
                        maximum: 16384,
                        description: "Optional height of the screenshot image that coordinates were measured on."
                    ),
                ],
                required: ["device_id", "from_x", "from_y", "to_x", "to_y"]
            ),
            annotations: MCPToolAnnotations(
                title: "Swipe Screen",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.typeText.rawValue,
            description: "Type text into the focused input field on an Android device, iOS simulator, or visibly open physical iPhone (via the signed XCTest runner). Optionally presses Return/Enter when submit is true.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "text": stringProperty(description: "Text to type (1...4096 characters)."),
                    "submit": boolProperty(description: "Press Enter/Return after typing (default: false)."),
                ],
                required: ["device_id", "text"]
            ),
            annotations: MCPToolAnnotations(
                title: "Type Text",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.pressButton.rawValue,
            description: "Press a hardware or system navigation button on an Android device, iOS simulator, or visibly open physical iPhone (e.g. home, back, recents, lock, wake, power, volume_up, volume_down, siri, enter, delete, escape, tab, shake, app_switcher).",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "button": enumProperty(
                        [
                            "home", "back", "recents", "power", "lock", "wake",
                            "volume_up", "volume_down", "enter", "delete",
                            "escape", "tab", "shake", "siri", "app_switcher",
                        ],
                        description: "Button or key to press."
                    ),
                    "long_press": boolProperty(description: "Hold the button for a long press when supported (default: false)."),
                ],
                required: ["device_id", "button"]
            ),
            annotations: MCPToolAnnotations(
                title: "Press Hardware Button",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false
            )
        ),

        // MARK: App Lifecycle & Deep Links
        MCPToolDefinition(
            name: AgentToolName.installApp.rawValue,
            description: "Install a local app bundle onto a running device (.apk, .apks, or split-APK directory on Android; .app or .ipa on iOS).",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "path": stringProperty(description: "Absolute local file path on this Mac to the app package (.apk, .apks, split dir, .app, or .ipa)."),
                    "replace": boolProperty(description: "Allow replacing an existing installation on Android (default: true)."),
                    "allow_downgrade": boolProperty(description: "Allow version code downgrade on Android (default: false)."),
                ],
                required: ["device_id", "path"]
            ),
            annotations: MCPToolAnnotations(
                title: "Install App",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.uninstallApp.rawValue,
            description: "Uninstall an app from a running device by Android package name or iOS bundle identifier.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "app_id": stringProperty(description: "Android package name or iOS bundle identifier."),
                ],
                required: ["device_id", "app_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Uninstall App",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.launchApp.rawValue,
            description: "Launch an installed app on a running device by Android package name or iOS bundle identifier.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "app_id": stringProperty(description: "Android package name or iOS bundle identifier."),
                    "terminate_running": boolProperty(description: "Terminate an existing instance before launching (default: false)."),
                    "arguments": stringArrayProperty(description: "Optional launch arguments (iOS simulator or physical iPhone; leading '-' flags are refused on physical iPhones)."),
                    "environment": stringMapProperty(description: "Optional launch environment variables (iOS simulator only)."),
                ],
                required: ["device_id", "app_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Launch App",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.terminateApp.rawValue,
            description: "Stop a running app on a device (force-stop on Android, terminate on iOS).",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "app_id": stringProperty(description: "Android package name or iOS bundle identifier."),
                ],
                required: ["device_id", "app_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Terminate App",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.clearAppData.rawValue,
            description: "Clear an app's stored data and cache on an Android device (pm clear). Not supported on iOS.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "app_id": stringProperty(description: "Android package name."),
                ],
                required: ["device_id", "app_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Clear App Data",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.openURL.rawValue,
            description: "Open a URL or deep link on a running device. Blocks unsafe schemes such as file:// and content://.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "url": stringProperty(description: "URL or deep link URI with an explicit scheme (e.g. https://... or myapp://...)."),
                    "app_id": stringProperty(description: "Optional Android package name to target when opening the link."),
                    "browsable": boolProperty(description: "Include android.intent.category.BROWSABLE on Android (default: true)."),
                ],
                required: ["device_id", "url"]
            ),
            annotations: MCPToolAnnotations(
                title: "Open URL / Deep Link",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false
            )
        ),

        // MARK: Device Lifecycle
        MCPToolDefinition(
            name: AgentToolName.bootDevice.rawValue,
            description: "Boot a stopped Android AVD (android-avd:<name>) or iOS simulator (ios-sim:<UDID>). Refused for physical devices.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "cold_boot": boolProperty(description: "Cold-boot without loading Quick Boot snapshot on Android AVDs (default: false)."),
                    "wait_until_ready": boolProperty(description: "Wait until the OS finishes booting before returning (default: true)."),
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Boot Virtual Device",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.shutdownDevice.rawValue,
            description: "Cleanly shut down a running Android emulator or booted iOS simulator. Refused for physical devices.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Shut Down Virtual Device",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true
            )
        ),

        // MARK: Device Controls & Environment Simulation
        MCPToolDefinition(
            name: AgentToolName.setDeviceSettings.rawValue,
            description: "Apply one or more device settings in a single call (appearance, orientation, clean_status_bar, text_size, reduce_motion, increase_contrast, show_borders, slow_animations, fold_posture, hinge_angle, wifi, airplane_mode, mobile_data, battery_level, battery_charging). Reports per-field applied/error status.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "appearance": enumProperty(
                        ["light", "dark", "system"],
                        description: "UI appearance mode ('system' is Android only)."
                    ),
                    "orientation": enumProperty(
                        ["portrait", "landscape_left", "landscape_right", "portrait_upside_down"],
                        description: "Target device orientation."
                    ),
                    "clean_status_bar": boolProperty(
                        description: "Enable or clear clean demo status bar (Android and iOS simulator)."
                    ),
                    "text_size": enumProperty(
                        [
                            "extra_small", "small", "medium", "large", "extra_large",
                            "xxl", "xxxl", "a11y_m", "a11y_l", "a11y_xl", "a11y_xxl", "a11y_xxxl",
                        ],
                        description: "Dynamic Type / font scale preset mapped cleanly to iOS content size and Android font_scale."
                    ),
                    "reduce_motion": boolProperty(description: "Enable or disable Reduce Motion / animations."),
                    "increase_contrast": boolProperty(description: "Enable or disable Increase Contrast / High Text Contrast."),
                    "show_borders": boolProperty(description: "Enable or disable Show Borders / Android layout bounds."),
                    "slow_animations": boolProperty(description: "Enable or disable Slow Animations (iOS simulator only)."),
                    "fold_posture": enumProperty(
                        ["closed", "half_opened", "opened", "laptop", "tent"],
                        description: "Foldable posture preset (foldable Android emulators and foldable iOS simulators; laptop/tent are iOS foldable only)."
                    ),
                    "hinge_angle": numberProperty(
                        minimum: 0,
                        maximum: 180,
                        description: "Foldable hinge opening angle in degrees (0...180)."
                    ),
                    "wifi": boolProperty(description: "Enable or disable Wi-Fi (Android; turning off refused on wireless ADB phones)."),
                    "airplane_mode": boolProperty(description: "Enable or disable Airplane mode (Android; enabling refused on wireless ADB phones)."),
                    "mobile_data": boolProperty(description: "Enable or disable Mobile data (Android)."),
                    "battery_level": intProperty(
                        minimum: 0,
                        maximum: 100,
                        description: "Simulated battery percentage (Android emulator real battery; iOS simulator cosmetic status bar only)."
                    ),
                    "battery_charging": boolProperty(description: "Simulated charging state (Android emulator or iOS simulator status bar)."),
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Set Device Settings",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.setLocation.rawValue,
            description: "Set simulated GPS coordinates (latitude, longitude) on an Android emulator, iOS simulator, or enabled physical iPhone, or pass clear=true on iOS to restore real/default location.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "latitude": numberProperty(minimum: -90, maximum: 90, description: "Latitude in decimal degrees (-90...90)."),
                    "longitude": numberProperty(minimum: -180, maximum: 180, description: "Longitude in decimal degrees (-180...180)."),
                    "clear": boolProperty(description: "Clear simulated location (iOS only)."),
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Simulate Location",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.clipboard.rawValue,
            description: "Read ('get') or write ('set') text on a running device's clipboard. Requires device control permission for both get and set.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "action": enumProperty(["get", "set"], description: "Whether to read ('get') or write ('set') clipboard text."),
                    "text": stringProperty(description: "UTF-8 text to write when action is 'set' (max 1 MiB)."),
                ],
                required: ["device_id", "action"]
            ),
            annotations: MCPToolAnnotations(
                title: "Device Clipboard",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.simulateEvent.rawValue,
            description: "Trigger a platform simulation event: push_notification (iOS simulator), biometric (Android emulator fingerprint / iOS simulator Face ID or Touch ID), memory_warning (Android app trim-memory / iOS simulator), or permission (grant/revoke/reset on iOS simulator or Android).",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "kind": enumProperty(
                        ["push_notification", "biometric", "memory_warning", "permission"],
                        description: "Simulation event kind."
                    ),
                    "app_id": stringProperty(description: "Target Android package or iOS bundle identifier (required for push_notification, permission, and Android memory_warning)."),
                    "title": stringProperty(description: "Push notification title (push_notification)."),
                    "subtitle": stringProperty(description: "Optional push notification subtitle (push_notification)."),
                    "body": stringProperty(description: "Push notification body text (push_notification)."),
                    "badge": intProperty(minimum: 0, maximum: 99999, description: "Optional push notification badge count."),
                    "payload": objectProperty(description: "Optional custom JSON object for push_notification (must contain 'aps' if title/body are omitted)."),
                    "enrolled": boolProperty(description: "Optional Face ID / Touch ID enrollment state before matching (iOS simulator biometric)."),
                    "match": boolProperty(description: "Whether the biometric attempt succeeds (default: true; false simulates mismatch on iOS simulator)."),
                    "touch_id": intProperty(minimum: 1, maximum: 1000, description: "Optional Android emulator fingerprint finger ID (default: 1)."),
                    "permission_action": enumProperty(
                        ["grant", "revoke", "reset"],
                        description: "Permission action ('reset' is iOS simulator only)."
                    ),
                    "permission_service": stringProperty(
                        description: "Explicit permission name: on iOS simulator one of calendar, contacts-limited, contacts, location, location-always, photos-add, photos, media-library, microphone, motion, reminders, siri (never 'all'); on Android a full android.permission.* name."
                    ),
                ],
                required: ["device_id", "kind"]
            ),
            annotations: MCPToolAnnotations(
                title: "Simulate Device Event",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false
            )
        ),
    ]

    public static let phase3Tools: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: AgentToolName.getUITree.rawValue,
            description: "Inspect the foreground UI / Accessibility hierarchy of an online Android device, booted iOS simulator, or visibly open physical iPhone (via the signed XCTest runner). Returns normalized roles, text, labels, identifiers, interactive flags, and upright logical display pixel bounds (matching tap/swipe). Password fields and iOS keyboard AutoFill/OTP suggestions are redacted before filtering.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "interactive_only": boolProperty(
                        description: "Return only interactive/actionable controls (buttons, inputs, switches, links, clickable or scrollable elements; default: false)."
                    ),
                    "query": stringProperty(
                        description: "Optional case-insensitive substring filter over redacted text, label, identifier, value, placeholder, or role."
                    ),
                    "format": enumProperty(
                        ["flat", "tree"],
                        description: "Output layout: 'flat' (default, compact pre-order list with depth) or 'tree' (nested children)."
                    ),
                    "max_depth": intProperty(
                        minimum: 1,
                        maximum: 50,
                        description: "Maximum hierarchy depth to emit (default: 25, max: 50)."
                    ),
                    "max_nodes": intProperty(
                        minimum: 1,
                        maximum: 500,
                        description: "Maximum number of nodes returned in the payload (default: 150, max: 500)."
                    ),
                    "include_bounds": boolProperty(
                        description: "Include upright logical pixel bounds and tap center coordinates (default: true)."
                    ),
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Inspect UI Tree",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.tapElement.rawValue,
            description: "Find a UI element semantically (by text, label, id, and/or role) on an online Android device, booted iOS simulator, or visibly open physical iPhone and tap its visible center without pixel guessing. Supports optional auto-wait via timeout_ms. Refuses off-screen or zero-sized elements. Requires Settings ▸ AI Agents ▸ Allow AI agents to control devices.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "text": stringProperty(
                        description: "Match visible text or label (cross-platform; matches Android text/label and iOS label/text)."
                    ),
                    "label": stringProperty(
                        description: "Match accessibility label (Android content-desc or iOS AXLabel)."
                    ),
                    "id": stringProperty(
                        description: "Match accessibility identifier or Android resource-id (short suffix after ':id/' is also accepted)."
                    ),
                    "role": stringProperty(
                        description: "Canonical role filter (e.g. button, text_field, secure_text_field, search_field, switch, checkbox, radio_button, static_text, image, link, slider, tab, heading, scroll_view, web_view)."
                    ),
                    "exact": boolProperty(
                        description: "Require exact string match for text/label/id instead of case-insensitive substring matching (default: false)."
                    ),
                    "index": intProperty(
                        minimum: 0,
                        maximum: 100,
                        description: "0-based match index when multiple elements match (default: 0)."
                    ),
                    "fail_if_ambiguous": boolProperty(
                        description: "Fail with candidate summaries if more than one element matches and index was not explicitly specified (default: false)."
                    ),
                    "require_enabled": boolProperty(
                        description: "Require the matched element (and its ancestors) to be enabled before tapping (default: true)."
                    ),
                    "duration_ms": intProperty(
                        minimum: 0,
                        maximum: 5000,
                        description: "Hold duration in milliseconds; 0 for a normal tap, > 0 for long-press (default: 0)."
                    ),
                    "count": intProperty(
                        minimum: 1,
                        maximum: 3,
                        description: "Number of consecutive taps (1 = single tap, 2 = double tap; default: 1)."
                    ),
                    "timeout_ms": intProperty(
                        minimum: 0,
                        maximum: 15000,
                        description: "Optional wait budget in milliseconds to poll until a matching visible element appears before tapping (default: 0)."
                    ),
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Tap Element by Selector",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false
            )
        ),
        MCPToolDefinition(
            name: AgentToolName.waitForElement.rawValue,
            description: "Wait until a UI element matching the selector becomes 'present' (default) or 'absent' on an online Android device, booted iOS simulator, or visibly open physical iPhone (via the signed XCTest runner). Returns structured timeout diagnostics on failure.",
            inputSchema: schema(
                properties: [
                    "device_id": deviceIDProperty,
                    "text": stringProperty(
                        description: "Match visible text or label (cross-platform)."
                    ),
                    "label": stringProperty(
                        description: "Match accessibility label (Android content-desc or iOS AXLabel)."
                    ),
                    "id": stringProperty(
                        description: "Match accessibility identifier or Android resource-id (short suffix after ':id/' is also accepted)."
                    ),
                    "role": stringProperty(
                        description: "Canonical role filter (e.g. button, text_field, static_text, switch, tab)."
                    ),
                    "exact": boolProperty(
                        description: "Require exact string match instead of case-insensitive substring matching (default: false)."
                    ),
                    "index": intProperty(
                        minimum: 0,
                        maximum: 100,
                        description: "0-based match index for 'present' state (default: 0)."
                    ),
                    "state": enumProperty(
                        ["present", "absent"],
                        description: "Condition to wait for: 'present' (default) or 'absent'."
                    ),
                    "timeout_ms": intProperty(
                        minimum: 100,
                        maximum: 30000,
                        description: "Maximum wait time in milliseconds (default: 5000, max: 30000)."
                    ),
                    "poll_interval_ms": intProperty(
                        minimum: 150,
                        maximum: 2000,
                        description: "Polling interval between UI tree checks in milliseconds (default: 400)."
                    ),
                ],
                required: ["device_id"]
            ),
            annotations: MCPToolAnnotations(
                title: "Wait For UI Element",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true
            )
        ),
    ]

    public static func tool(named name: String) -> MCPToolDefinition? {
        tools.first { $0.name == name }
    }

    public static func isControlTool(_ name: String) -> Bool {
        AgentToolName(rawValue: name)?.requiresControlPermission ?? false
    }

    public static func isIdempotentReadOnly(_ name: String) -> Bool {
        AgentToolName(rawValue: name)?.isIdempotentReadOnly ?? false
    }

    public static func defaultTimeout(for name: String, arguments: [String: JSONValue] = [:]) -> Duration {
        guard let tool = AgentToolName(rawValue: name) else { return .seconds(45) }
        return tool.defaultTimeout(deviceID: arguments.string("device_id"))
    }

    public static func defaultTimeout(for name: String, deviceID: String?) -> Duration {
        guard let tool = AgentToolName(rawValue: name) else { return .seconds(45) }
        return tool.defaultTimeout(deviceID: deviceID)
    }

    // MARK: - Schema Builders

    private static let deviceIDProperty: JSONValue = stringProperty(
        description: "Explicit device identifier from list_devices (e.g. android:emulator-5554, android-avd:Pixel_9, ios-sim:<UDID>, ios-device:<UDID>). Implicit selectors like booted or all are refused."
    )

    private static func schema(properties: [String: JSONValue], required: [String]) -> JSONValue {
        var obj: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false),
        ]
        if !required.isEmpty {
            obj["required"] = .array(required.map(JSONValue.string))
        }
        return .object(obj)
    }

    private static func stringProperty(description: String) -> JSONValue {
        .object([
            "type": .string("string"),
            "description": .string(description),
        ])
    }

    private static func boolProperty(description: String) -> JSONValue {
        .object([
            "type": .string("boolean"),
            "description": .string(description),
        ])
    }

    private static func intProperty(minimum: Int64, maximum: Int64, description: String) -> JSONValue {
        .object([
            "type": .string("integer"),
            "minimum": .int(minimum),
            "maximum": .int(maximum),
            "description": .string(description),
        ])
    }

    private static func numberProperty(minimum: Double, maximum: Double, description: String) -> JSONValue {
        .object([
            "type": .string("number"),
            "minimum": .double(minimum),
            "maximum": .double(maximum),
            "description": .string(description),
        ])
    }

    private static func enumProperty(_ values: [String], description: String) -> JSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map(JSONValue.string)),
            "description": .string(description),
        ])
    }

    private static func stringArrayProperty(description: String) -> JSONValue {
        .object([
            "type": .string("array"),
            "items": .object(["type": .string("string")]),
            "description": .string(description),
        ])
    }

    private static func stringMapProperty(description: String) -> JSONValue {
        .object([
            "type": .string("object"),
            "additionalProperties": .object(["type": .string("string")]),
            "description": .string(description),
        ])
    }

    private static func objectProperty(description: String) -> JSONValue {
        .object([
            "type": .string("object"),
            "description": .string(description),
        ])
    }
}
