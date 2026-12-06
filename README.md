<p align="center">
  <img src="docs/assets/icon-256.png" width="128" height="128" alt="Device Hub Pro icon">
</p>

<h1 align="center">Device Hub Pro</h1>

<p align="center">
  Android and iOS devices, side by side on your Mac.<br>
  Free and open source.
</p>

<p align="center">
  <a href="https://github.com/gitemre/device-hub-pro/releases/latest"><b>Download</b></a> ·
  <a href="https://gitemre.github.io/device-hub-pro/">Website</a> ·
  <a href="docs/features.md">Features</a> ·
  <a href="docs/ai-agents.md">AI Agents (MCP &amp; CLI)</a> ·
  <a href="docs/troubleshooting.md">Help</a>
</p>

<p align="center">
  <img src="docs/assets/iphone-duo-360.gif" alt="An iPhone Duo simulator in 3D, held landscape: the hinge slider folds it from 170 to 130 degrees while the sample app's sky moves from noon to golden hour, then it turns all the way round, closes and turns round again, and switches to the Laptop and Tent postures" width="560"><br>
  <sub>iPhone Duo in 3D: drag the hinge, turn it all the way round, switch postures. The app is Daybreak, a sample in <a href="ios/duo">ios/duo</a>.</sub>
</p>

<p align="center">
  <img src="docs/assets/hero.png" alt="Two Device Hub Pro windows: a Pixel emulator with the Controls panel, and an iPhone simulator in dark mode" width="900">
</p>

<p align="center">
  <img src="docs/assets/demo.gif" alt="Switching from the Pixel emulator to the iPhone simulator and turning on dark mode from the Controls panel" width="760"><br>
  <sub>Pick a device, change a setting, see it on the device at once.</sub>
</p>

<table>
  <tr>
    <td width="50%"><img src="docs/assets/card-controls.png" alt="The Controls panel next to a Pixel emulator"><br><b>Controls</b> · network, battery, location, appearance and more, read back from the device</td>
    <td width="50%"><img src="docs/assets/card-logs.png" alt="Live logs next to the device"><br><b>Logs</b> · live, filtered by app, level or text, next to the device</td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/assets/card-catalog.png" alt="The Pixel device catalog"><br><b>Emulators</b> · create any Pixel from the catalog; images download in the background</td>
    <td width="50%"><img src="docs/assets/card-pair.png" alt="Pairing an Android phone with a QR code"><br><b>Wireless</b> · pair an Android phone by QR code and keep it on Wi-Fi</td>
  </tr>
</table>

## What it does

- 📱 **All your devices in one list:** emulators, Android phones, iOS simulators, iPhones
- 🪟 **Split View:** run two devices side by side in one window (`⌥⌘S`) with a resizable divider
- 🪞 **Mirror and control:** up to 60 fps, click, type, rotate, hardware buttons
- 🎛️ **Change device settings:** dark mode, text size, network, battery, location, language…
- 📸 **Capture:** screenshots, screen recordings, logs, crash reports
- 📦 **Manage apps:** drag and drop to install, launch, clear data, open deep links
- 🤖 **AI Agents (MCP & CLI):** built-in local MCP server (`dhp mcp`) and `dhp` CLI for Android and iOS ([guide](docs/ai-agents.md))
- 🧰 **No Android Studio needed:** the app installs Google's tools for you

## AI Agents (MCP & CLI)

Device Hub Pro ships with a local MCP server and the bundled `dhp` CLI (27 tools and 5 workflow prompts) so Claude Code, Cursor, Codex, Antigravity, Qwen Code, Gemini CLI, or any stdio MCP client can inspect UI trees, tap elements by label, take screenshots, read logs and crashes, install apps, and toggle Controls on Android and iOS devices.

1. Open **Settings ▸ AI Agents** and turn on the local MCP server (off by default)
2. Click **Copy Setup Prompt** and paste it into your coding agent (or install the `dhp` CLI / Agent Skill in one click)
3. Ask your agent to inspect a device, check logs, or verify a screen

Everything runs locally over an authenticated Unix socket with per-platform read/control toggles, automatic password/OTP redaction, and a visible-window consent gate for physical iPhones. See [docs/ai-agents.md](docs/ai-agents.md) for the full tool list and manual config.

## Install

1. [Download the latest `.dmg`](https://github.com/gitemre/device-hub-pro/releases/latest)
2. Drag **Device Hub Pro** to Applications
3. Open it. Updates arrive inside the app.

<details>
<summary>Build from source</summary>

Requires macOS 15+ and Xcode (Swift 6.1+):

```sh
git clone https://github.com/gitemre/device-hub-pro.git
cd device-hub-pro
swift build
.build/debug/DeviceHubPro
```

</details>

## Requirements

- macOS 15 or later on an Apple silicon Mac
- **Android:** nothing; the first launch sets it up
- **iOS:** Xcode. Touch and keyboard input for simulators is verified with Xcode 27 (macOS 26.6 or later); with an older Xcode the simulator shows view-only
- **iPhone (optional):** turn it on in Settings; pair the phone in Xcode and switch on Developer Mode ([details](docs/features.md#everything-it-does))

## Good to know

- 🔒 **No tracking:** no accounts, analytics or telemetry.
- ⚠️ **Some iOS features use private Apple interfaces** (simulator touch and UI tree, iPhone fast input and live view). Each can be turned off, and a macOS or Xcode update may break them for a while.

## More

[Website](https://gitemre.github.io/device-hub-pro/) · [Features](docs/features.md) · [AI Agents (MCP & CLI)](docs/ai-agents.md) · [Troubleshooting](docs/troubleshooting.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)

MIT License · © 2026 Emre Özturk and contributors
