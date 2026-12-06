import DeviceHubProKit
import DeviceHubProMCP
import Foundation

/// Parsed explicit target identifier passed to device-scoped MCP/CLI tools.
///
/// Format:
/// - `android:<serial>` (online adb emulator or opted-in physical Android phone)
/// - `android-avd:<name>` (installed AVD by name; resolves to its running serial when booted)
/// - `ios-sim:<UDID>` (CoreSimulator simulator by UUID)
/// - `ios-device:<UDID>` (physical Apple device, triple-gated by preferences + per-UDID enablement)
enum AgentDeviceID: Equatable, Sendable {
    case androidSerial(String)
    case androidAvd(String)
    case iosSimulator(String)
    case iosDevice(String)

    /// Implicit selectors refused everywhere (matching `SimctlClient`).
    private static let implicitSelectors: Set<String> = [
        "booted", "booted_phone", "booted_ipad", "booted_tv", "booted_watch", "booted_vision",
        "all", "unavailable", "any", "default", "first", "active", "current",
    ]

    enum ParseError: Error, Equatable, CustomStringConvertible {
        case missing
        case implicitSelector(String)
        case invalidFormat(String)

        var description: String {
            switch self {
            case .missing:
                return "Missing required parameter 'device_id'. Call list_devices first to obtain an explicit device_id."
            case .implicitSelector(let token):
                return "Implicit device selector '\(token)' is refused. Call list_devices and pass an explicit device_id."
            case .invalidFormat(let raw):
                return "Invalid device_id '\(raw)'. Expected android:<serial>, android-avd:<name>, ios-sim:<UDID>, or ios-device:<UDID>."
            }
        }
    }

    static func parse(_ raw: String?) throws -> AgentDeviceID {
        guard let raw else { throw ParseError.missing }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ParseError.missing }

        let lowered = trimmed.lowercased()
        if implicitSelectors.contains(lowered) {
            throw ParseError.implicitSelector(trimmed)
        }

        // Wireless Android serials contain colons (e.g. `192.168.1.10:41473` or `[fe80::1]:5555`),
        // so split only on the first colon.
        let parts = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw ParseError.invalidFormat(trimmed)
        }
        let prefix = parts[0].lowercased()
        let value = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw ParseError.invalidFormat(trimmed)
        }
        if implicitSelectors.contains(value.lowercased()) {
            throw ParseError.implicitSelector(trimmed)
        }

        switch prefix {
        case "android":
            return .androidSerial(value)
        case "android-avd":
            return .androidAvd(value)
        case "ios-sim":
            guard let uuid = UUID(uuidString: value) else {
                throw ParseError.invalidFormat(trimmed)
            }
            return .iosSimulator(uuid.uuidString)
        case "ios-device":
            let normalized = PhysicalDeviceOptIn.normalize(value)
            guard !normalized.isEmpty else {
                throw ParseError.invalidFormat(trimmed)
            }
            return .iosDevice(normalized)
        default:
            throw ParseError.invalidFormat(trimmed)
        }
    }

    var formatted: String {
        switch self {
        case .androidSerial(let serial): return "android:\(serial)"
        case .androidAvd(let name): return "android-avd:\(name)"
        case .iosSimulator(let udid): return "ios-sim:\(udid)"
        case .iosDevice(let udid): return "ios-device:\(udid)"
        }
    }
}

/// Verified device resolved against Device Hub Pro's live inventories and
/// opt-in physical device gates. No tool ever passes an unverified caller
/// string straight to adb, simctl, or devicectl.
enum ResolvedAgentDevice {
    case androidOnline(device: AndroidDevice, avdName: String?)
    case androidStoppedAvd(card: AvdCard)
    case iosSimulator(entry: SimulatorEntry)
    case iosPhysical(entry: ApplePhysicalEntry)

    var deviceID: String {
        switch self {
        case .androidOnline(let device, _): return "android:\(device.serial)"
        case .androidStoppedAvd(let card): return "android-avd:\(card.name)"
        case .iosSimulator(let entry): return "ios-sim:\(entry.udid)"
        case .iosPhysical(let entry): return "ios-device:\(entry.udid)"
        }
    }
}

enum AgentTargetResolutionError: Error, CustomStringConvertible {
    case physicalDevicesDisabled
    case notFound(String)
    case notRunning(String)
    case physicalDeviceNotEnabled(String)

    var description: String {
        switch self {
        case .physicalDevicesDisabled:
            return "Physical device access is turned off for AI agents. Enable Settings ▸ AI Agents (MCP & CLI) ▸ Include physical devices to inspect connected phones."
        case .notFound(let id):
            return "Device '\(id)' was not found in Device Hub Pro's current inventory. Call list_devices to see available devices."
        case .notRunning(let detail):
            return detail
        case .physicalDeviceNotEnabled(let id):
            return "Physical Apple device '\(id)' is not enabled in Device Hub Pro. Enable Settings ▸ Physical Apple devices and choose 'Use This Device…' in the sidebar first."
        }
    }
}

@MainActor
enum AgentTargetResolver {
    static func resolve(_ parsed: AgentDeviceID, in model: AppModel) throws -> ResolvedAgentDevice {
        let allowPhysical = model.preferences.mcpAllowPhysicalDevices

        switch parsed {
        case .androidSerial(let rawSerial):
            // Resolve alias only when physical devices are allowed (aliases map
            // multiple transports of the same physical phone).
            let canonicalSerial = allowPhysical
                ? (model.inventory.serialAliases[rawSerial] ?? rawSerial)
                : rawSerial
            guard let device = model.inventory.realDevices.first(where: { $0.serial == canonicalSerial }) else {
                // If physical devices are disallowed, check whether a hidden
                // physical phone matched by alias/serial to give a clear hint
                // without leaking device details.
                if !allowPhysical,
                   let alias = model.inventory.serialAliases[rawSerial],
                   model.inventory.realDevices.contains(where: { $0.serial == alias && !$0.isEmulator }) {
                    throw AgentTargetResolutionError.physicalDevicesDisabled
                }
                throw AgentTargetResolutionError.notFound(parsed.formatted)
            }
            if !device.isEmulator && !allowPhysical {
                throw AgentTargetResolutionError.physicalDevicesDisabled
            }
            let avdName = model.inventory.avdNamesBySerial[device.serial]?.avd
                ?? model.catalog.avdCards.first(where: { $0.serial == device.serial })?.name
            return .androidOnline(device: device, avdName: avdName)

        case .androidAvd(let name):
            // If this AVD is currently running, resolve transparently to its online emulator.
            if let runningCard = model.catalog.avdCards.first(where: { $0.name == name }),
               let serial = runningCard.serial,
               let device = model.inventory.realDevices.first(where: { $0.serial == serial }) {
                return .androidOnline(device: device, avdName: runningCard.name)
            }
            if let pair = model.inventory.avdNamesBySerial.first(where: { $0.value.avd == name }),
               let device = model.inventory.realDevices.first(where: { $0.serial == pair.key }) {
                return .androidOnline(device: device, avdName: name)
            }
            guard let card = model.catalog.avdCards.first(where: { $0.name == name }) else {
                throw AgentTargetResolutionError.notFound(parsed.formatted)
            }
            return .androidStoppedAvd(card: card)

        case .iosSimulator(let udid):
            guard let entry = model.simulators.entry(udid: udid) else {
                throw AgentTargetResolutionError.notFound(parsed.formatted)
            }
            return .iosSimulator(entry: entry)

        case .iosDevice(let udid):
            guard allowPhysical else {
                throw AgentTargetResolutionError.physicalDevicesDisabled
            }
            guard model.physicalInventory.isShowing,
                  let entry = model.physicalInventory.entry(udid: udid),
                  entry.isEnabled else {
                throw AgentTargetResolutionError.physicalDeviceNotEnabled(parsed.formatted)
            }
            return .iosPhysical(entry: entry)
        }
    }
}
