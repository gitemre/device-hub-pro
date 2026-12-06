import Darwin
import DeviceHubProMCP
import Foundation
import os
import XCTest

final class LocalSocketTransportTests: XCTestCase {
    private func makeShortSocketDir() throws -> URL {
        // Keep path well below macOS's 104-byte sockaddr_un.sun_path limit.
        let base = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("dhp-t-\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: base)
        }
        return base
    }

    func testServerCreatesPrivatePermissionsCleansUpAndHandlesRoundTrip() async throws {
        let dir = try makeShortSocketDir()
        let socketURL = dir.appendingPathComponent("a.sock")

        let server = LocalSocketServer(
            socketURL: socketURL,
            serverVersion: "1.2.0"
        ) { name, args in
            let echo = args.string("msg") ?? ""
            return .text("ran:\(name):\(echo)")
        }

        try server.start()
        defer { server.stop() }

        // Directory is 0700, socket is 0600, owned by current user.
        var dirStat = stat()
        XCTAssertEqual(lstat(dir.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700)
        XCTAssertEqual(dirStat.st_uid, getuid())

        var sockStat = stat()
        XCTAssertEqual(lstat(socketURL.path, &sockStat), 0)
        XCTAssertEqual(sockStat.st_mode & S_IFMT, S_IFSOCK)
        XCTAssertEqual(sockStat.st_mode & 0o777, 0o600)

        let client = LocalSocketClient(
            socketURL: socketURL,
            clientName: "TestClient",
            clientVersion: "0.1",
            mode: .mcp
        )
        defer { client.disconnect() }

        try await client.ping()
        let result = try await client.callTool(name: "doctor", arguments: ["msg": .string("hello")])
        XCTAssertEqual(result, .text("ran:doctor:hello"))

        // Server tracks connected client name.
        try await AgentDelay.wait(.milliseconds(50))
        let connected = server.connectedClients()
        XCTAssertEqual(connected.count, 1)
        XCTAssertEqual(connected.first?.name, "TestClient")
        XCTAssertEqual(connected.first?.mode, .mcp)

        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
    }

    func testSecondServerRefusesToHijackActiveLock() throws {
        let dir = try makeShortSocketDir()
        let socketURL = dir.appendingPathComponent("a.sock")

        let first = LocalSocketServer(socketURL: socketURL, serverVersion: "1.2.0") { _, _ in .text("1") }
        try first.start()
        defer { first.stop() }

        let second = LocalSocketServer(socketURL: socketURL, serverVersion: "1.2.0") { _, _ in .text("2") }
        XCTAssertThrowsError(try second.start()) { error in
            XCTAssertEqual(error as? LocalSocketError, .alreadyInUse)
        }
        // First server's socket is still intact.
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketURL.path))
    }

    func testConcurrentMultiplexedCallsAndCancellation() async throws {
        let dir = try makeShortSocketDir()
        let socketURL = dir.appendingPathComponent("a.sock")

        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)

        let server = LocalSocketServer(socketURL: socketURL, serverVersion: "1.2.0") { name, _ in
            if name == "slow" {
                do {
                    try await AgentDelay.wait(.seconds(10))
                    return .text("finished")
                } catch {
                    cancelledFlag.withLock { $0 = true }
                    return .error("cancelled")
                }
            }
            return .text("fast-ok")
        }
        try server.start()
        defer { server.stop() }

        let client = LocalSocketClient(
            socketURL: socketURL,
            clientName: "MultiplexTest",
            clientVersion: "1.0",
            mode: .mcp
        )
        defer { client.disconnect() }

        let slowTask = Task {
            try await client.callTool(id: "slow-1", name: "slow", arguments: [:])
        }

        // Fast call completes immediately while slow call is in flight.
        let fastResult = try await client.callTool(id: "fast-1", name: "fast", arguments: [:])
        XCTAssertEqual(fastResult, .text("fast-ok"))

        // Cancel slow call and verify server-side Task is cancelled promptly.
        slowTask.cancel()
        _ = await slowTask.result
        try await AgentDelay.wait(.milliseconds(100))
        XCTAssertTrue(cancelledFlag.withLock { $0 }, "Server tool task must cancel when client cancels")
    }

    func testSocketPathFallbackRespectsSunPathLimit() {
        let longHome = URL(fileURLWithPath: "/Users/" + String(repeating: "a", count: 80), isDirectory: true)
        let resolved = AgentSocketPaths.defaultSocketURL(environment: [:], homeDirectory: longHome)
        XCTAssertLessThanOrEqual(resolved.path.utf8.count, AgentSocketPaths.maxSafePathBytes)

        let override = AgentSocketPaths.defaultSocketURL(
            environment: [AgentSocketPaths.environmentVariable: "/tmp/custom-dhp.sock"],
            homeDirectory: longHome
        )
        XCTAssertEqual(override.path, "/tmp/custom-dhp.sock")
    }
}
