# AI Agents (MCP & CLI)

Device Hub Pro includes a built-in **Model Context Protocol (MCP)** server (`dhp mcp`) and a companion **`dhp` CLI** inside the app bundle. Any MCP-compatible coding agent — Claude Code, Cursor, Codex, Qwen Code, Antigravity, Gemini CLI, Windsurf, or Cline — can inspect and drive your Android emulators, Android phones, iOS simulators, and enabled physical iPhones over a local per-user Unix domain socket.

Everything runs locally on your Mac, is **off by default**, and sends no telemetry.

---

## Quick Setup (30 Seconds)

1. Open **Device Hub Pro** (move `Device Hub Pro.app` to `/Applications` or `~/Applications` first so paths stay stable across updates).
2. Open **Settings (`⌘,`) ▸ AI Agents (MCP & CLI)** and enable:
   - **Allow AI agents to inspect devices (MCP & CLI)** — read-only inspection (`list_devices`, `screenshot`, `get_ui_tree`, `wait_for_element`, `get_logs`, `get_crash_reports`, `save_replay`, `doctor`).
   - **Allow AI agents to control devices** *(optional)* — interactive input, app lifecycle, virtual device boot/shutdown, and device controls.
   - **Include physical devices** *(optional)* — exposes connected Android phones and physical iPhones already enabled via **Use This Device…**.
3. Click **Copy Setup Prompt** in Settings (or copy the universal prompt below) and paste it into your AI coding agent:

```text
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
{
  "mcpServers": {
    "device-hub-pro": {
      "command": "<ABSOLUTE_PATH_TO_DHP>",
      "args": ["mcp"]
    }
  }
}
3. Run `"<ABSOLUTE_PATH_TO_DHP>" doctor --json` (quoted for spaces) to verify Device Hub Pro is running and listening.
4. If you need a reload or restart to pick up the new MCP server, tell me clearly; otherwise call `list_devices` via the `device-hub-pro` MCP server to confirm it works.
5. Briefly tell me if I still need to enable read-only inspection, control actions, or physical devices in **Device Hub Pro ▸ Settings ▸ AI Agents (MCP & CLI)**. Do not change macOS system settings or interact with any physical phone without asking me first.
```

### Manual Client Configuration

If you prefer manual setup (replace `/Applications/Device Hub Pro.app` if installed elsewhere):

- **Claude Code:**
  ```bash
  claude mcp add --transport stdio device-hub-pro -- "/Applications/Device Hub Pro.app/Contents/MacOS/dhp" mcp
  ```
- **Qwen Code:**
  ```bash
  qwen mcp add --scope user --transport stdio device-hub-pro "/Applications/Device Hub Pro.app/Contents/MacOS/dhp" mcp
  ```
- **Cursor / Claude Desktop / Windsurf / Antigravity / Codex (JSON):**
  ```json
  {
    "mcpServers": {
      "device-hub-pro": {
        "command": "/Applications/Device Hub Pro.app/Contents/MacOS/dhp",
        "args": ["mcp"]
      }
    }
  }
  ```
- **Standalone `dhp` CLI & Agent Skill (`SKILL.md`):**
  - Click **Install dhp CLI** in Settings to symlink `dhp` without root into `/opt/homebrew/bin` (Apple Silicon), `/usr/local/bin` (Intel), or `~/.local/bin`.
  - Click **Install SKILL.md** to install the embedded skill for Claude Code (`~/.claude/skills/device-hub-pro/SKILL.md`) or cross-agent tools (`~/.agents/skills/device-hub-pro/SKILL.md`).

---

## Using MCP After Setup

### Built-in MCP Slash Prompts

The `device-hub-pro` server implements MCP `prompts/list` and `prompts/get`. Clients that surface MCP prompts (such as Claude Code, Cursor, Qwen Code, and Codex) expose five ready-to-run workflows:

| Prompt | Arguments | What it does |
|---|---|---|
| `inspect_device` | `device_id` *(optional)* | Read-only overview: `list_devices`, `get_device_info`, compact `screenshot`, and interactive `get_ui_tree`. |
| `triage_crash` | `app_id`, `device_id` *(optional)* | Collects `get_crash_reports`, `get_logs(level: "warn")`, and a screenshot, then correlates with workspace code. |
| `verify_ui_flow` | `goal` *(required)*, `app_id`, `device_id` | Launches/attaches to an app and drives + verifies a user flow using semantic targeting (`get_ui_tree`, `tap_element`, `type_text`, `wait_for_element`). |
| `audit_dark_and_landscape` | `app_id`, `device_id` *(optional)* | Tests Light/Dark mode and Portrait/Landscape orientation, reports layout issues, and restores original settings. |
| `reproduce_with_replay` | `steps` *(required)*, `app_id`, `device_id` | Runs reproduction steps, saves a rolling video clip via `save_replay`, and collects logs + screenshot. |

### Real-World Prompt Recipes

You can also ask your agent in plain language (also available as one-click **Example Prompts** inside Settings ▸ AI Agents):

- **Inspect what is on screen:**
  > *"List my connected devices in Device Hub Pro, capture a compact screenshot of the selected device, and inspect its interactive UI elements."*
- **Crash & error triage:**
  > *"Use Device Hub Pro to pull the latest crash report, recent error logs, and a screenshot from my running device, then explain the root cause in this codebase and propose a minimal fix."*
- **End-to-end UI flow verification:**
  > *"Build and install my app onto the running simulator/emulator via Device Hub Pro, complete the sign-in flow using `get_ui_tree` and `tap_element`, and verify the home feed appears with `wait_for_element`."*
- **Theme & orientation layout audit:**
  > *"Check the current app screen in Device Hub Pro across Light and Dark mode and Portrait and Landscape orientations, report any clipped or overlapping UI, and restore Light + Portrait afterwards."*
- **Environment & edge-case simulation:**
  > *"Set the device location to 41.0082, 28.9784, turn on airplane mode, open deep link `myapp://sync`, verify the offline banner appears, then restore Wi-Fi and clear the simulated location."*
- **Video bug evidence:**
  > *"Reproduce the checkout crash on the running emulator, call `save_replay` right after it fails, and attach the saved MP4 path and matching error logs."*

### Using the `dhp` CLI Directly (Scripts & CI)

Every MCP tool has an equivalent `dhp` CLI subcommand with `--json` output, so shell scripts or token-lean agents can drive devices without keeping an MCP session open:

```bash
# Inspect
dhp doctor --json
dhp devices --json
dhp info android:emulator-5554 --json
dhp screenshot android:emulator-5554 --out /tmp/screen.png --max-dim 1080
dhp ui-tree android:emulator-5554 --interactive --json
dhp logs android:emulator-5554 --level warn --limit 100 --json
dhp crashes ios-sim:<UDID> --limit 5 --json
dhp replay android:emulator-5554 --out /tmp/repro.mp4

# Control & Semantic Targeting
dhp launch android:emulator-5554 com.example.app --terminate-running
dhp tap-element android:emulator-5554 --text "Sign In" --role button --wait-ms 5000
dhp type android:emulator-5554 "user@example.com" --submit
dhp wait android:emulator-5554 --text "Welcome" --wait-ms 10000
dhp set-settings ios-sim:<UDID> --appearance dark --orientation landscape_left
dhp location ios-sim:<UDID> --lat 37.7749 --lon -122.4194
dhp clipboard ios-sim:<UDID> set "verification-code-123"
dhp button ios-sim:<UDID> home
```

Run `dhp --help` for the full flag reference.

---

## Tool & Platform Reference

All **27 tools** share explicit `device_id` prefixes discovered via `list_devices` (`android:<serial>`, `android-avd:<avd>`, `ios-sim:<UDID>`, `ios-device:<UDID>`). Implicit selectors like `booted`, `all`, or `default` are always refused.

### Inspect (10 read-only tools)

| MCP Tool | `dhp` CLI | Purpose |
|---|---|---|
| `doctor` | `dhp doctor` | App health, socket status, active permissions, Android/Xcode tooling readiness |
| `list_devices` | `dhp devices` | Explicit device IDs, running/stopped state, `is_selected`, `is_mirrored`, `capabilities` |
| `get_device_info` | `dhp info <id>` | Model, OS, live screen size, live `lock_state` (iPhone), fold state, control readiness |
| `screenshot` | `dhp screenshot <id>` | Upright PNG/JPEG scaled to `max_dimension` (default `1080`) with `input_width`/`input_height` |
| `get_ui_tree` | `dhp ui-tree <id>` | Cross-platform accessibility/UI hierarchy (`flat` or `tree`, `interactive_only`, `query`) |
| `wait_for_element` | `dhp wait <id>` | Poll UI tree until a selector is `present` or `absent` |
| `list_apps` | `dhp apps <id>` | Installed apps (`user`, `system`, `all`, `query`) |
| `get_logs` | `dhp logs <id>` | Recent device/app logs filtered by `app_id`, `level`, `query`, `since` |
| `get_crash_reports` | `dhp crashes <id>` | Crash reports list or full report body by `report_id` |
| `save_replay` | `dhp replay <id>` | Save rolling screen-buffer replay video (`.mp4`) |

### Control (17 tools — requires *Allow AI agents to control devices*)

| MCP Tool | `dhp` CLI | Purpose |
|---|---|---|
| `tap` | `dhp tap <id> <x> <y>` | Single/multi tap (`count: 1..3`) or long press (`duration_ms`) in `device` or `normalized` space |
| `tap_element` | `dhp tap-element <id>` | Semantic selector tap (`text`, `label`, `id`, `role`, `exact`, `index`, `fail_if_ambiguous`, `timeout_ms`) |
| `swipe` | `dhp swipe <id> ...` | Drag / scroll gesture with `duration_ms` |
| `type_text` | `dhp type <id> <text>` | Type into focused field (`submit: true` presses Enter/Return) |
| `press_button` | `dhp button <id> <btn>` | Hardware/navigation keys (`home`, `back`, `recents`, `app_switcher`, `volume_up`, `volume_down`, `power`, `lock`, `wake`, `siri`, `enter`, `delete`, `escape`, `tab`) |
| `install_app` | `dhp install <id> <path>` | Install `.apk`/`.aab`/split APK or `.app`/`.ipa` |
| `uninstall_app` | `dhp uninstall <id> <app>` | Uninstall app by package/bundle ID |
| `launch_app` | `dhp launch <id> <app>` | Launch app (`terminate_running`, args, env) |
| `terminate_app` | `dhp terminate <id> <app>` | Force-stop/terminate app |
| `clear_app_data` | `dhp clear-data <id> <app>` | Clear Android app data (`pm clear`) |
| `open_url` | `dhp open-url <id> <url>` | Open deep link / universal link |
| `boot_device` | `dhp boot <id>` | Boot stopped Android AVD or iOS Simulator |
| `shutdown_device` | `dhp shutdown <id>` | Shut down running Android emulator or iOS Simulator |
| `set_device_settings` | `dhp set-settings <id>` | Appearance, orientation, clean status bar, text size, accessibility flags, foldable posture/hinge, Android network/battery |
| `set_location` | `dhp location <id>` | Set or clear simulated GPS coordinates |
| `clipboard` | `dhp clipboard <id>` | Read or write device clipboard |
| `simulate_event` | `dhp simulate <id>` | Push notification, Face ID/Touch ID biometric, memory warning, runtime permissions |

### Platform Support Matrix

| Capability | Android Emulator | Physical Android | iOS Simulator | Physical iPhone |
|---|:---:|:---:|:---:|:---:|
| `list_devices`, `get_device_info`, `screenshot` | Yes | Yes* | Yes | Yes* |
| `get_ui_tree`, `tap_element`, `wait_for_element` | Yes (`uiautomator`) | Yes* (`uiautomator`) | Yes (AX bridge) | Yes* (visible window + signed XCTest runner) |
| `tap`, `swipe`, `press_button` | Yes | Yes* | Yes | Yes* (visible window; Fast Input / runner fallback) |
| `type_text` | Yes | Yes* | Yes | Yes* (visible window + signed XCTest runner) |
| `install_app`, `launch_app`, `terminate_app`, `open_url` | Yes | Yes* | Yes | Yes* |
| `boot_device`, `shutdown_device` | Yes | — | Yes | — |
| `set_device_settings` (appearance, orientation, accessibility) | Yes | Partial | Yes | Yes* (supported controls) |
| `set_location`, `clipboard` | Yes | Clipboard | Yes | Yes* |
| `get_logs` | Yes | Yes* | Yes | Yes* (when Log pane stream is active) |
| `get_crash_reports` | Yes | Yes* | Yes | Yes* |
| `save_replay` | Yes (mirrored) | Yes* (mirrored) | Yes (mirrored) | — |

*\*Physical devices require **Include physical devices** in Settings ▸ AI Agents. Physical iPhones must also be enabled via **Use This Device…**.*

---

## Security & Privacy Guardrails

- **Local-only IPC:** Uses a per-user Unix socket (`~/Library/Application Support/DeviceHubPro/mcp/agent.sock`, `0700` dir / `0600` socket, with automatic `/tmp/dhp-<uid>/a.sock` fallback for long home paths). No TCP port is opened on your Mac.
- **Explicit opt-in tiers:** Read-only inspect, control actions, and physical devices are separate toggles — all off by default.
- **Physical iPhone visible-window gate:** Interactive input and UI inspection on a physical iPhone only run while that iPhone is unlocked, enabled, selected, and visibly shown in an open Device Hub Pro window. Destructive management (`reboot`, `unpair`, `pair`, `sysdiagnose`) is never exposed to AI agents.
- **Password & OTP redaction:** Secure text fields (`secureTextField` / Android password fields) are redacted to `"[redacted]"` before selector matching or serialization, and iOS keyboard QuickType / SMS-OTP AutoFill suggestions are stripped.
- **Zero secret leaks:** Signing team IDs, CoreDevice tunnel IPv6 addresses, and per-launch runner tokens are never returned by MCP tools or logged.

---

## Best Practices & Troubleshooting

- **Prefer semantic targeting over pixel tapping:** Call `get_ui_tree(interactive_only: true)`, `tap_element`, and `wait_for_element` first. Re-query after tapping a text field because opening the on-screen keyboard shifts element bounds.
- **Coordinate accuracy when using screenshots:** Pass `coordinate_space: "normalized"` (`0...1`) or pass `reference_width`/`reference_height` matching `screenshot`'s `returned_width`/`returned_height`.
- **Keep screenshots compact:** Use `max_dimension: 1080` (or `720` / `format: "jpeg"`) to keep LLM context fast and small.
- **Physical iPhone first-time UI tree / typing startup:** The first `get_ui_tree` or `type_text` builds and installs the signed XCTest runner (`ios/agent`, ~1–2 minutes; later warm starts take a few seconds). Make sure:
  - Xcode is signed in with a development team whose profile covers the iPhone (if multiple teams exist in Keychain, select one once in **Device Hub Pro ▸ Settings ▸ Physical Apple Devices**).
  - The iPhone is **unlocked** and **Developer Mode** + **Settings ▸ Developer ▸ Enable UI Automation** are enabled (on passcode-protected iPhones, iOS may ask once after reboot to authorize UI Automation on the phone screen).
- **Physical iPhone screenshot shows `refreshes about every ~1.4 s`:** Turn **Device ▸ Live View** back on for 60 fps live video frames (`source: "live_frame"`). While Live View is off, `screenshot` captures a fresh on-demand `devicectl` PNG so post-action frames are never stale.
- **CLI not found after clicking Install dhp CLI:** If neither `/opt/homebrew/bin` nor `/usr/local/bin` is writable, `dhp` installs into `~/.local/bin/dhp`. Add `export PATH="$HOME/.local/bin:$PATH"` to your `~/.zshrc` (Settings shows the exact command when needed).
