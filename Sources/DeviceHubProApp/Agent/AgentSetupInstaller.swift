import Darwin
import DeviceHubProMCP
import Foundation

/// Installs/uninstalls the `dhp` CLI symlink and embedded `SKILL.md` on
/// explicit user clicks in Settings ▸ AI Agents (never runs automatically).
enum AgentSetupInstaller {
    struct InstallOutcome: Equatable, Sendable {
        let installedPath: String
        let pathHint: String?
    }

    enum InstallError: Error, Equatable, CustomStringConvertible {
        case appTranslocated(String)
        case cliBinaryMissing(String)
        case targetConflict(String)
        case ioFailed(String)

        var description: String {
            switch self {
            case .appTranslocated(let reason): return reason
            case .cliBinaryMissing(let path):
                return "Could not find the bundled dhp binary at \(path). Build or package Device Hub Pro first."
            case .targetConflict(let path):
                return "Refused to overwrite existing file at \(path) because it does not belong to Device Hub Pro."
            case .ioFailed(let message):
                return message
            }
        }
    }

    enum SkillDestination: String, CaseIterable, Identifiable, Sendable {
        case claudeCode
        case crossAgent

        var id: String { rawValue }

        var label: String {
            switch self {
            case .claudeCode: return "Claude Code (~/.claude/skills)"
            case .crossAgent: return "Codex / Agents (~/.agents/skills)"
            }
        }

        func skillFileURL(homeDirectory: URL) -> URL {
            switch self {
            case .claudeCode:
                return homeDirectory
                    .appendingPathComponent(".claude/skills/device-hub-pro", isDirectory: true)
                    .appendingPathComponent("SKILL.md")
            case .crossAgent:
                return homeDirectory
                    .appendingPathComponent(".agents/skills/device-hub-pro", isDirectory: true)
                    .appendingPathComponent("SKILL.md")
            }
        }
    }

    /// Detects macOS App Translocation or running directly from a mounted DMG
    /// volume, where installed symlinks or absolute MCP paths break on eject/reboot.
    static func relocationWarning(bundlePath: String) -> String? {
        if bundlePath.contains("/AppTranslocation/") {
            return "Device Hub Pro is running from a temporary App Translocation path. Move Device Hub Pro.app to /Applications first so installed CLI and MCP paths stay valid."
        }
        if bundlePath.hasPrefix("/Volumes/") {
            return "Device Hub Pro is running from a mounted volume (\(bundlePath)). Drag Device Hub Pro.app to /Applications before installing the CLI or copying MCP configs."
        }
        return nil
    }

    /// Locates the `dhp` executable beside the running app binary:
    /// - Packaged `.app`: `<App>.app/Contents/MacOS/dhp`
    /// - Dev build (`.build/debug/DeviceHubPro`): `<binDir>/dhp`
    static func bundledCLIURL(
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        fileManager: FileManager = .default
    ) -> URL {
        if bundleURL.pathExtension == "app" {
            let packaged = bundleURL.appendingPathComponent("Contents/MacOS/dhp")
            if fileManager.isExecutableFile(atPath: packaged.path) {
                return packaged
            }
        }
        if let executableURL {
            let sibling = executableURL.deletingLastPathComponent().appendingPathComponent("dhp")
            if fileManager.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        return URL(fileURLWithPath: AgentSetupTemplates.defaultCLIPath)
    }

    /// Chooses a non-root writable install directory for the `dhp` symlink:
    /// prefers `/opt/homebrew/bin` (Apple Silicon Homebrew) if it exists and is
    /// writable, then `/usr/local/bin` (Intel Macs), and otherwise falls back
    /// to `~/.local/bin` (no root required).
    static func preferredInstallDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        homebrewBin: URL = URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
        localBin: URL = URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
        fileManager: FileManager = .default
    ) -> URL {
        for candidate in [homebrewBin, localBin] {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: candidate.path, isDirectory: &isDir),
               isDir.boolValue,
               fileManager.isWritableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return homeDirectory.appendingPathComponent(".local/bin", isDirectory: true)
    }

    /// Creates or updates the `dhp` symlink without root privileges and without
    /// overwriting any unrelated binary.
    static func installCLISymlink(
        sourceCLI: URL,
        bundlePath: String,
        targetDirectory: URL,
        pathEnvironment: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
        fileManager: FileManager = .default
    ) throws -> InstallOutcome {
        if let warning = relocationWarning(bundlePath: bundlePath) {
            throw InstallError.appTranslocated(warning)
        }
        guard fileManager.isExecutableFile(atPath: sourceCLI.path) else {
            throw InstallError.cliBinaryMissing(sourceCLI.path)
        }
        do {
            try fileManager.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        } catch {
            throw InstallError.ioFailed("Could not create \(targetDirectory.path): \(error.localizedDescription)")
        }

        let destination = targetDirectory.appendingPathComponent("dhp")
        var st = stat()
        if lstat(destination.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFLNK else {
                throw InstallError.targetConflict(destination.path)
            }
            let existingTarget = (try? fileManager.destinationOfSymbolicLink(atPath: destination.path)) ?? ""
            guard isOwnedCLITarget(existingTarget, sourcePath: sourceCLI.path) else {
                throw InstallError.targetConflict(destination.path)
            }
            do {
                try fileManager.removeItem(at: destination)
            } catch {
                throw InstallError.ioFailed("Could not update symlink at \(destination.path): \(error.localizedDescription)")
            }
        }

        do {
            try fileManager.createSymbolicLink(at: destination, withDestinationURL: sourceCLI)
        } catch {
            throw InstallError.ioFailed("Could not create symlink at \(destination.path): \(error.localizedDescription)")
        }

        let pathEntries = pathEnvironment.split(separator: ":").map {
            (String($0) as NSString).expandingTildeInPath
        }
        let inPath = pathEntries.contains(targetDirectory.path)
        let hint = inPath ? nil : "Add \(targetDirectory.path) to your shell PATH: export PATH=\"\(targetDirectory.path):$PATH\""
        return InstallOutcome(installedPath: destination.path, pathHint: hint)
    }

    /// Writes the embedded `SKILL.md` to the chosen destination without
    /// following a symlink at the final file component.
    static func installSkill(
        destination: SkillDestination,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) throws -> URL {
        let targetFile = destination.skillFileURL(homeDirectory: homeDirectory)
        let folder = targetFile.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw InstallError.ioFailed("Could not create \(folder.path): \(error.localizedDescription)")
        }

        var st = stat()
        if lstat(targetFile.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
            throw InstallError.targetConflict(targetFile.path)
        }

        let fd = open(targetFile.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw InstallError.ioFailed("Could not write \(targetFile.path) (errno \(errno)).")
        }
        defer { close(fd) }

        let bytes = Data(AgentSetupTemplates.skillMarkdown.utf8)
        let wroteAll = bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(fd, base + offset, bytes.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard wroteAll else {
            throw InstallError.ioFailed("Failed while writing \(targetFile.path).")
        }
        return targetFile
    }

    /// Whether an existing symlink points to a `dhp` binary owned by Device Hub Pro.
    static func isOwnedCLITarget(_ linkDestination: String, sourcePath: String) -> Bool {
        if linkDestination == sourcePath { return true }
        return linkDestination.hasSuffix("/Device Hub Pro.app/Contents/MacOS/dhp")
            || linkDestination.contains("/device-hub-pro/.build/") && linkDestination.hasSuffix("/dhp")
    }
}
