import Foundation

/// Action for Android runtime permissions (`pm grant` / `pm revoke`).
public enum AndroidPermissionAction: String, Sendable, Equatable {
    case grant
    case revoke
}

/// Outcome of typing text on an Android device via `AdbClient.typeText`.
public struct AndroidTextTypeResult: Sendable, Equatable {
    public let charactersTyped: Int
    public let usedClipboardFallback: Bool
    public let submitted: Bool
    public let warnings: [String]

    public init(
        charactersTyped: Int,
        usedClipboardFallback: Bool,
        submitted: Bool,
        warnings: [String] = []
    ) {
        self.charactersTyped = charactersTyped
        self.usedClipboardFallback = usedClipboardFallback
        self.submitted = submitted
        self.warnings = warnings
    }
}

/// Errors specific to safe Android input & permission helpers.
public enum AdbAgentInputError: Error, Sendable, Equatable, CustomStringConvertible {
    case xiaomiInputBlocked
    case invalidPermission(String)
    case nonASCIIRequiresEmulatorClipboard
    case emulatorClipboardUnavailable

    public var description: String {
        switch self {
        case .xiaomiInputBlocked:
            return XiaomiInputBlock.bannerText
        case .invalidPermission(let value):
            return "Invalid Android permission name '\(value)'. Expected a dotted permission such as android.permission.ACCESS_FINE_LOCATION."
        case .nonASCIIRequiresEmulatorClipboard:
            return "Non-ASCII text cannot be typed via adb shell input on this Android device without an emulator gRPC clipboard connection. Pass ASCII text or use clipboard + paste."
        case .emulatorClipboardUnavailable:
            return "Could not access the emulator clipboard over gRPC to paste non-ASCII text."
        }
    }
}

extension AdbClient {
    /// Taps (or long-presses when `durationMs > 0`) at upright logical display
    /// coordinates `(x, y)` on an Android device.
    public func tap(
        serial: String,
        x: Int,
        y: Int,
        durationMs: Int = 0,
        count: Int = 1
    ) async throws {
        let taps = max(1, min(3, count))
        let hold = max(0, min(5000, durationMs))
        let gesture: PhysicalGesture = hold > 0
            ? .swipe(fromX: Int32(x), fromY: Int32(y), toX: Int32(x), toY: Int32(y), durationMs: hold)
            : .tap(x: Int32(x), y: Int32(y))
        let arguments = PhysicalInput.arguments(for: gesture, serial: serial)

        for index in 0..<taps {
            try await runInputCommand(arguments)
            if index + 1 < taps {
                try await Task.sleep(for: .milliseconds(70))
            }
        }
    }

    /// Swipes between two upright logical display coordinates on an Android device.
    public func swipe(
        serial: String,
        fromX: Int,
        fromY: Int,
        toX: Int,
        toY: Int,
        durationMs: Int = 300
    ) async throws {
        let clampedDuration = max(50, min(5000, durationMs))
        let arguments = PhysicalInput.arguments(
            for: .swipe(
                fromX: Int32(fromX),
                fromY: Int32(fromY),
                toX: Int32(toX),
                toY: Int32(toY),
                durationMs: clampedDuration
            ),
            serial: serial
        )
        try await runInputCommand(arguments)
    }

    /// Types UTF-8 text into the focused Android input field.
    ///
    /// Printable ASCII, `\n`, and `\t` go through `AdbTextInput.commands`
    /// (`adb shell input text` / keyevent). When `text` contains non-ASCII
    /// characters and an `emulatorGrpcPort` is available, borrows the emulator
    /// clipboard, pastes via `AdbTextInput.pasteCommand`, and restores the
    /// previous clipboard text.
    public func typeText(
        serial: String,
        text: String,
        submit: Bool = false,
        emulatorGrpcPort: Int? = nil
    ) async throws -> AndroidTextTypeResult {
        let isPlainAdbASCII = text.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x20 && scalar.value <= 0x7E) || scalar == "\n" || scalar == "\t"
        }

        var usedClipboard = false
        var warnings: [String] = []

        if isPlainAdbASCII {
            for command in AdbTextInput.commands(typing: text) {
                try await runInputCommand(["-s", serial, "shell"] + command)
            }
        } else if let port = emulatorGrpcPort {
            let previous = await EmulatorControls.clipboard(port: port)
            guard await EmulatorControls.setClipboard(port: port, text: text) else {
                throw AdbAgentInputError.emulatorClipboardUnavailable
            }
            var restored = false
            defer {
                if !restored, let previous {
                    Task {
                        _ = await EmulatorControls.setClipboard(port: port, text: previous)
                    }
                }
            }
            let level = try? await sdkLevel(serial: serial)
            let paste = AdbTextInput.pasteCommand(sdkLevel: level)
            try await runInputCommand(["-s", serial, "shell"] + paste)
            try? await Task.sleep(for: .milliseconds(120))
            if let previous {
                _ = await EmulatorControls.setClipboard(port: port, text: previous)
                restored = true
            }
            usedClipboard = true
        } else {
            throw AdbAgentInputError.nonASCIIRequiresEmulatorClipboard
        }

        if submit {
            try await runInputCommand(["-s", serial, "shell", "input", "keyevent", "\(AdbTextInput.enterKeyCode)"])
        }

        if !text.isEmpty && isPlainAdbASCII && text.contains("\r") {
            warnings.append("Carriage return characters were omitted.")
        }

        return AndroidTextTypeResult(
            charactersTyped: text.count,
            usedClipboardFallback: usedClipboard,
            submitted: submit,
            warnings: warnings
        )
    }

    /// Validates an Android runtime permission name (e.g.
    /// `android.permission.ACCESS_FINE_LOCATION`).
    public static func validateAndroidPermission(_ permission: String) throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._")
        guard !permission.isEmpty,
              permission.count <= 200,
              !permission.hasPrefix("."),
              !permission.hasPrefix("-"),
              permission.contains("."),
              permission.unicodeScalars.allSatisfy(allowed.contains)
        else {
            throw AdbAgentInputError.invalidPermission(permission)
        }
    }

    /// Grants or revokes a runtime permission for `package` (`pm grant|revoke`).
    public func setPermission(
        serial: String,
        package: String,
        action: AndroidPermissionAction,
        permission: String
    ) async throws {
        try Self.validatePackageName(package)
        try Self.validateAndroidPermission(permission)
        let arguments = ["-s", serial, "shell", "pm", action.rawValue, package, permission]
        let result = try await execute(arguments)
        let combined = (result.standardOutputText + "\n" + result.standardErrorText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let failed = result.exitCode != 0
            || combined.localizedCaseInsensitiveContains("Exception")
            || combined.localizedCaseInsensitiveContains("Unknown permission")
            || combined.localizedCaseInsensitiveContains("not a changeable permission")
            || combined.localizedCaseInsensitiveContains("Operation not allowed")
            || combined.localizedCaseInsensitiveContains("Unknown package")
        guard !failed else {
            throw AdbError.commandFailed(
                arguments: arguments,
                exitCode: result.exitCode,
                message: combined.isEmpty ? "pm \(action.rawValue) failed" : combined
            )
        }
    }

    /// Checks whether a Xiaomi / MIUI / HyperOS device blocks adb input injection.
    public func isXiaomiInputBlocked(serial: String) async -> Bool {
        guard let output = try? await shell(serial: serial, [XiaomiInputBlock.probeScript]) else {
            return false
        }
        return XiaomiInputBlock.isBlocked(probeOutput: output) ?? false
    }

    private func runInputCommand(_ arguments: [String]) async throws {
        let result = try await execute(arguments)
        let combined = (result.standardOutputText + "\n" + result.standardErrorText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if combined.contains("INJECT_EVENTS")
            || (combined.contains("SecurityException") && combined.localizedCaseInsensitiveContains("inject")) {
            throw AdbAgentInputError.xiaomiInputBlocked
        }
        guard result.exitCode == 0 else {
            throw AdbError.commandFailed(
                arguments: arguments,
                exitCode: result.exitCode,
                message: combined.isEmpty ? "adb input failed" : combined
            )
        }
    }
}
