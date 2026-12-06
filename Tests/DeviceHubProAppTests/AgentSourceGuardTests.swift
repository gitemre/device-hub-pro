import DeviceHubProMCP
import Foundation
import XCTest

/// Source guards pinning MCP/CLI and Phase 2 Agent boundaries:
/// - `DeviceHubProMCP` and `DeviceHubProCLI` stay dependency-free of
///   `DeviceHubProKit`, never call `Task.sleep(for:)` (native async ODR), and
///   never shell out to `adb`, `simctl`, `devicectl`, `xcrun`, or `osascript`.
/// - `Sources/DeviceHubProApp/Agent/` permanently forbids direct physical
///   client construction, destructive physical management (`reboot`, `unpair`,
///   `pair`, `sysdiagnose`), `osascript`, raw `adb.shell(`, XCTest runner
///   launchers, private FastInput helper internals, and non-hermetic globals.
final class AgentSourceGuardTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private func codeLines(under folder: String) throws -> [(file: String, number: Int, text: String)] {
        let dir = Self.root.appendingPathComponent(folder, isDirectory: true)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil))
        var result: [(String, Int, String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(Self.root.path.count + 1))
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, rawLine) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
                let line = String(rawLine)
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*") { continue }
                result.append((relative, index + 1, line))
            }
        }
        XCTAssertFalse(result.isEmpty, "Expected Swift files under \(folder)")
        return result
    }

    func testMCPAndCLITargetsStayIsolatedAndODRSafe() throws {
        let forbidden = [
            "import DeviceHubProKit",
            "Task.sleep(for:",
            "osascript",
            "xcrun",
            "devicectl",
            "simctl",
            "AdbClient",
            "Process(",
            "Bundle.module",
        ]
        var offenders: [String] = []
        for folder in ["Sources/DeviceHubProMCP", "Sources/DeviceHubProCLI"] {
            for line in try codeLines(under: folder) {
                for word in forbidden where line.text.contains(word) {
                    offenders.append("\(line.file):\(line.number): contains '\(word)'")
                }
            }
        }
        XCTAssertEqual(offenders, [])
    }

    func testPhase2AppAgentFolderHonorsPermanentSecurityBoundaries() throws {
        let permanentlyForbidden = [
            "makeDevicectlPhysicalClient(",
            "makePhysicalDeviceLister(",
            "reboot(",
            "unpair(",
            "pair(",
            "sysdiagnose(",
            "adb.shell(",
            "osascript",
            "XcodebuildRunnerLauncher",
            "PhysicalControlSession.live(",
            "TunnelLeaseKeeper",
            "FastInputBuilder",
            "ProcessFastInputChild",
            "consoleCommandLine",
            "ProblemReportInputs.live(",
            "UserDefaults.standard",
        ]
        var offenders: [String] = []
        for line in try codeLines(under: "Sources/DeviceHubProApp/Agent") {
            for word in permanentlyForbidden where line.text.contains(word) {
                offenders.append("\(line.file):\(line.number): contains '\(word)'")
            }
        }
        XCTAssertEqual(offenders, [])
    }

    func testDispatcherChecksControlPermissionGateCentralized() throws {
        let dispatcherURL = Self.root.appendingPathComponent(
            "Sources/DeviceHubProApp/Agent/AgentToolDispatcher.swift"
        )
        let source = try String(contentsOf: dispatcherURL, encoding: .utf8)
        XCTAssertTrue(source.contains("tool.requiresControlPermission"))
        XCTAssertTrue(source.contains("model.preferences.mcpAllowControlActions"))
        XCTAssertEqual(AgentToolName.allCases.filter(\.requiresControlPermission).count, 17)
    }
}
