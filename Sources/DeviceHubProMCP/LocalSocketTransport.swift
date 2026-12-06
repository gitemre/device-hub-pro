import Darwin
import Foundation
import os

/// Resolves the canonical local Unix domain socket path for Device Hub Pro's
/// AI Agents server, respecting macOS's 104-byte `sockaddr_un.sun_path` limit.
public enum AgentSocketPaths {
    /// Environment override used by hermetic tests and advanced local setups.
    public static let environmentVariable = "DHP_AGENT_SOCKET"
    /// Conservative UTF-8 byte ceiling under Darwin's 104-byte `sun_path`
    /// (leaving room for the trailing NUL and sibling `agent.lock`).
    public static let maxSafePathBytes = 100

    /// The canonical socket URL for the current user:
    /// 1. `DHP_AGENT_SOCKET` when set and non-empty.
    /// 2. `~/Library/Application Support/DeviceHubPro/mcp/agent.sock` if <= 100 bytes.
    /// 3. Darwin's per-user `0700` temp directory (`_CS_DARWIN_USER_TEMP_DIR`) +
    ///    `DeviceHubPro-mcp/agent.sock` otherwise.
    public static func defaultSocketURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let override = environment[environmentVariable]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        let primary = homeDirectory
            .appendingPathComponent("Library/Application Support/DeviceHubPro/mcp", isDirectory: true)
            .appendingPathComponent("agent.sock")
        if primary.path.utf8.count <= maxSafePathBytes {
            return primary
        }
        if let darwinTemp = darwinUserTempDirectory() {
            return darwinTemp
                .appendingPathComponent("DeviceHubPro-mcp", isDirectory: true)
                .appendingPathComponent("agent.sock")
        }
        return URL(fileURLWithPath: "/tmp/dhp-\(getuid())/a.sock")
    }

    /// Sibling lockfile used with `flock` to prevent two instances from racing
    /// on unlinking or binding the same socket.
    public static func lockFileURL(for socketURL: URL) -> URL {
        socketURL.deletingLastPathComponent().appendingPathComponent("agent.lock")
    }

    /// Darwin's per-user `0700` temporary directory (consistent between GUI
    /// apps and terminal shells regardless of `$TMPDIR` overrides).
    public static func darwinUserTempDirectory() -> URL? {
        let required = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard required > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: required)
        let written = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard written > 1 else { return nil }
        let path = buffer.withUnsafeBufferPointer { ptr -> String in
            let bytes = ptr.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(decoding: bytes, as: UTF8.self)
        }
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

/// Errors raised by `LocalSocketServer` and `LocalSocketClient`.
public enum LocalSocketError: Error, Equatable, CustomStringConvertible {
    case pathTooLong(Int)
    case insecureDirectory(String)
    case alreadyInUse
    case notRunning(String)
    case socketFailed(operation: String, errno: Int32)
    case disconnected
    case timeout
    case protocolError(String)

    public var description: String {
        switch self {
        case .pathTooLong(let count):
            return "Socket path is \(count) bytes (max 103 bytes on macOS)"
        case .insecureDirectory(let detail):
            return "Refused insecure socket directory: \(detail)"
        case .alreadyInUse:
            return "Another Device Hub Pro instance is already serving AI Agents"
        case .notRunning(let path):
            return "Could not connect to Device Hub Pro at \(path)"
        case .socketFailed(let operation, let code):
            let message = String(cString: strerror(code))
            return "\(operation) failed (\(code)): \(message)"
        case .disconnected:
            return "Connection to Device Hub Pro closed"
        case .timeout:
            return "Request timed out waiting for Device Hub Pro"
        case .protocolError(let detail):
            return "IPC protocol error: \(detail)"
        }
    }
}

// MARK: - Low-level POSIX Helpers

private enum SocketPOSIX {
    static func makeAddress(path: String) throws -> (addr: sockaddr_un, length: socklen_t) {
        let utf8 = Array(path.utf8)
        var addr = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < capacity else {
            throw LocalSocketError.pathTooLong(utf8.count)
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in utf8.enumerated() {
                raw[index] = byte
            }
        }
        return (addr, socklen_t(MemoryLayout<sockaddr_un>.size))
    }

    static func configureDescriptor(_ fd: Int32) throws {
        // Prevent detached child processes (such as QEMU emulators) from
        // inheriting the listening socket or client descriptors.
        let fdFlags = fcntl(fd, F_GETFD)
        guard fdFlags >= 0, fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC) == 0 else {
            throw LocalSocketError.socketFailed(operation: "fcntl(FD_CLOEXEC)", errno: errno)
        }
        let statusFlags = fcntl(fd, F_GETFL)
        guard statusFlags >= 0, fcntl(fd, F_SETFL, statusFlags | O_NONBLOCK) == 0 else {
            throw LocalSocketError.socketFailed(operation: "fcntl(O_NONBLOCK)", errno: errno)
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Creates (if needed) and strictly verifies a `0700` directory owned by
    /// the current user without following symlinks on the final component.
    static func ensurePrivateDirectory(at url: URL) throws {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let mkdirResult = mkdir(url.path, 0o700)
        if mkdirResult != 0 && errno != EEXIST {
            throw LocalSocketError.socketFailed(operation: "mkdir", errno: errno)
        }
        let dirFD = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw LocalSocketError.insecureDirectory("could not open \(url.path) as a non-symlink directory (errno \(errno))")
        }
        defer { close(dirFD) }
        var st = stat()
        guard fstat(dirFD, &st) == 0 else {
            throw LocalSocketError.socketFailed(operation: "fstat", errno: errno)
        }
        guard st.st_uid == getuid() else {
            throw LocalSocketError.insecureDirectory("directory is not owned by the current user")
        }
        if (st.st_mode & 0o077) != 0 {
            guard fchmod(dirFD, 0o700) == 0 else {
                throw LocalSocketError.insecureDirectory("could not tighten permissions to 0700")
            }
        }
    }

    /// Removes `url` only if `lstat` confirms it is a Unix domain socket owned
    /// by the current user (never unlinks arbitrary files or symlinks).
    static func unlinkOwnedSocketIfPresent(at url: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            if errno == ENOENT { return }
            throw LocalSocketError.socketFailed(operation: "lstat", errno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else {
            throw LocalSocketError.insecureDirectory("existing path at \(url.path) is not a socket")
        }
        guard st.st_uid == getuid() else {
            throw LocalSocketError.insecureDirectory("existing socket at \(url.path) is owned by another user")
        }
        if unlink(url.path) != 0 && errno != ENOENT {
            throw LocalSocketError.socketFailed(operation: "unlink", errno: errno)
        }
    }

    /// Verifies that the connected Unix socket peer runs under the same euid.
    static func peerMatchesCurrentUser(_ fd: Int32) -> Bool {
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0 else { return false }
        return euid == geteuid()
    }
}

// MARK: - LocalSocketServer

/// Non-blocking Unix domain socket server running all I/O on a dedicated
/// serial `DispatchQueue` so Swift's cooperative thread pool is never blocked.
public final class LocalSocketServer: @unchecked Sendable {
    public typealias ToolHandler = @Sendable (_ name: String, _ arguments: [String: JSONValue]) async -> MCPCallToolResult
    public typealias ClientsChangedHandler = @Sendable ([ConnectedAgentClient]) -> Void

    public static let maxClients = 16

    public let socketURL: URL
    private let serverVersion: String
    private let toolHandler: ToolHandler
    private let onClientsChanged: ClientsChangedHandler?

    private let ioQueue = DispatchQueue(label: "io.github.gitemre.devicehubpro.agent-socket-server", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var lockFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clients: [String: ClientConnection] = [:]
    private var isStopped = false

    public init(
        socketURL: URL,
        serverVersion: String,
        onClientsChanged: ClientsChangedHandler? = nil,
        toolHandler: @escaping ToolHandler
    ) {
        self.socketURL = socketURL
        self.serverVersion = serverVersion
        self.onClientsChanged = onClientsChanged
        self.toolHandler = toolHandler
    }

    deinit {
        stop()
    }

    /// Creates the `0700` directory, acquires the advisory lock, binds the
    /// `0600` Unix socket, and starts accepting same-UID clients.
    public func start() throws {
        try ioQueue.sync {
            try startOnQueue()
        }
    }

    /// Synchronously closes the listening socket, cancels every active client
    /// and its in-flight tool tasks, removes the socket file, and releases the
    /// advisory lock. Safe to call from `prepareForTermination` and
    /// `terminationBackstop`; idempotent.
    public func stop() {
        ioQueue.sync {
            stopOnQueue()
        }
    }

    /// Snapshot of currently connected clients.
    public func connectedClients() -> [ConnectedAgentClient] {
        ioQueue.sync {
            currentClientsSnapshotOnQueue()
        }
    }

    // MARK: - Queue-confined lifecycle

    private func startOnQueue() throws {
        guard listenFD < 0 else { return }
        isStopped = false

        let directory = socketURL.deletingLastPathComponent()
        try SocketPOSIX.ensurePrivateDirectory(at: directory)

        let lockURL = AgentSocketPaths.lockFileURL(for: socketURL)
        let openedLock = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard openedLock >= 0 else {
            throw LocalSocketError.socketFailed(operation: "open(agent.lock)", errno: errno)
        }
        guard flock(openedLock, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(openedLock)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw LocalSocketError.alreadyInUse
            }
            throw LocalSocketError.socketFailed(operation: "flock", errno: code)
        }
        lockFD = openedLock

        do {
            try SocketPOSIX.unlinkOwnedSocketIfPresent(at: socketURL)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw LocalSocketError.socketFailed(operation: "socket", errno: errno)
            }
            do {
                try SocketPOSIX.configureDescriptor(fd)
                var (addr, addrLen) = try SocketPOSIX.makeAddress(path: socketURL.path)
                let bindResult = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        bind(fd, sockPtr, addrLen)
                    }
                }
                guard bindResult == 0 else {
                    throw LocalSocketError.socketFailed(operation: "bind", errno: errno)
                }
                _ = chmod(socketURL.path, 0o600)
                guard listen(fd, Int32(Self.maxClients)) == 0 else {
                    throw LocalSocketError.socketFailed(operation: "listen", errno: errno)
                }
            } catch {
                close(fd)
                throw error
            }

            listenFD = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
            source.setEventHandler { [weak self] in
                self?.acceptPendingOnQueue()
            }
            source.setCancelHandler {
                close(fd)
            }
            acceptSource = source
            source.resume()
        } catch {
            releaseLockOnQueue()
            throw error
        }
    }

    private func stopOnQueue() {
        guard !isStopped || listenFD >= 0 || lockFD >= 0 || !clients.isEmpty else { return }
        isStopped = true

        if let source = acceptSource {
            acceptSource = nil
            listenFD = -1
            source.cancel()
        } else if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }

        let active = Array(clients.values)
        clients.removeAll()
        for connection in active {
            connection.closeOnQueue()
        }
        notifyClientsChangedOnQueue()

        try? SocketPOSIX.unlinkOwnedSocketIfPresent(at: socketURL)
        releaseLockOnQueue()
    }

    private func releaseLockOnQueue() {
        if lockFD >= 0 {
            let lockURL = AgentSocketPaths.lockFileURL(for: socketURL)
            _ = unlink(lockURL.path)
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
            lockFD = -1
        }
    }

    private func acceptPendingOnQueue() {
        guard listenFD >= 0, !isStopped else { return }
        while true {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                let code = errno
                if code == EINTR { continue }
                // EAGAIN / EWOULDBLOCK: drained all pending connections.
                return
            }

            guard SocketPOSIX.peerMatchesCurrentUser(clientFD) else {
                close(clientFD)
                continue
            }
            guard clients.count < Self.maxClients else {
                close(clientFD)
                continue
            }
            do {
                try SocketPOSIX.configureDescriptor(clientFD)
            } catch {
                close(clientFD)
                continue
            }

            let clientID = UUID().uuidString
            let connection = ClientConnection(
                id: clientID,
                fd: clientFD,
                queue: ioQueue,
                serverVersion: serverVersion,
                toolHandler: toolHandler,
                onMetadataChanged: { [weak self] in
                    self?.notifyClientsChangedOnQueue()
                },
                onClosed: { [weak self] closedID in
                    guard let self else { return }
                    self.clients.removeValue(forKey: closedID)
                    self.notifyClientsChangedOnQueue()
                }
            )
            clients[clientID] = connection
            connection.startOnQueue()
            notifyClientsChangedOnQueue()
        }
    }

    private func currentClientsSnapshotOnQueue() -> [ConnectedAgentClient] {
        clients.values
            .map(\.snapshot)
            .sorted { $0.connectedAt < $1.connectedAt }
    }

    private func notifyClientsChangedOnQueue() {
        guard let onClientsChanged else { return }
        let snapshot = currentClientsSnapshotOnQueue()
        onClientsChanged(snapshot)
    }

    // MARK: - Per-Client Connection

    private final class ClientConnection: @unchecked Sendable {
        let id: String
        private let fd: Int32
        private let queue: DispatchQueue
        private let serverVersion: String
        private let toolHandler: ToolHandler
        private let onMetadataChanged: () -> Void
        private let onClosed: (String) -> Void

        private var readSource: DispatchSourceRead?
        private var writeSource: DispatchSourceWrite?
        private var writeSourceResumed = false
        private var frameBuffer = AgentIPCFrameBuffer(maxBytes: AgentIPCFraming.maxRequestBytes)
        private var writeQueue: [Data] = []
        private var writeOffset = 0
        private var inFlightTasks: [String: Task<Void, Never>] = [:]
        private var isClosed = false

        private(set) var snapshot: ConnectedAgentClient

        init(
            id: String,
            fd: Int32,
            queue: DispatchQueue,
            serverVersion: String,
            toolHandler: @escaping ToolHandler,
            onMetadataChanged: @escaping () -> Void,
            onClosed: @escaping (String) -> Void
        ) {
            self.id = id
            self.fd = fd
            self.queue = queue
            self.serverVersion = serverVersion
            self.toolHandler = toolHandler
            self.onMetadataChanged = onMetadataChanged
            self.onClosed = onClosed
            self.snapshot = ConnectedAgentClient(
                id: id,
                name: "Connecting",
                version: "",
                mode: .cli
            )
        }

        func startOnQueue() {
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            reader.setEventHandler { [weak self] in
                self?.readAvailableOnQueue()
            }
            reader.setCancelHandler { [fd] in
                close(fd)
            }
            readSource = reader

            let writer = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            writer.setEventHandler { [weak self] in
                self?.flushWritesOnQueue()
            }
            writeSource = writer

            reader.resume()
        }

        func closeOnQueue() {
            guard !isClosed else { return }
            isClosed = true

            for task in inFlightTasks.values {
                task.cancel()
            }
            inFlightTasks.removeAll()
            writeQueue.removeAll()

            if let writer = writeSource {
                writeSource = nil
                if !writeSourceResumed {
                    writer.resume()
                    writeSourceResumed = true
                }
                writer.cancel()
            }
            if let reader = readSource {
                readSource = nil
                reader.cancel()
            }
            onClosed(id)
        }

        private func readAvailableOnQueue() {
            guard !isClosed else { return }
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count > 0 {
                    do {
                        let frames = try frameBuffer.append(Data(chunk[0..<count]))
                        for frame in frames {
                            handleFrameOnQueue(frame)
                        }
                    } catch {
                        sendOnQueue(.protocolError(id: nil, code: JSONRPCErrorCode.invalidRequest, message: "\(error)"))
                        closeOnQueue()
                        return
                    }
                } else if count == 0 {
                    closeOnQueue()
                    return
                } else {
                    let code = errno
                    if code == EINTR { continue }
                    if code == EAGAIN || code == EWOULDBLOCK { return }
                    closeOnQueue()
                    return
                }
            }
        }

        private func handleFrameOnQueue(_ data: Data) {
            let request: AgentIPCRequest
            do {
                request = try JSONDecoder().decode(AgentIPCRequest.self, from: data)
            } catch {
                sendOnQueue(.protocolError(
                    id: nil,
                    code: JSONRPCErrorCode.parseError,
                    message: "Invalid IPC JSON: \(error.localizedDescription)"
                ))
                return
            }

            switch request {
            case .hello(let clientName, let clientVersion, let mode):
                snapshot = ConnectedAgentClient(
                    id: id,
                    name: clientName.isEmpty ? "Agent" : clientName,
                    version: clientVersion,
                    mode: mode,
                    connectedAt: snapshot.connectedAt
                )
                onMetadataChanged()
                sendOnQueue(.helloAck(
                    serverVersion: serverVersion,
                    protocolVersion: MCPProtocolVersion.latest
                ))

            case .ping(let requestID):
                sendOnQueue(.pong(id: requestID))

            case .cancel(let requestID):
                if let task = inFlightTasks.removeValue(forKey: requestID) {
                    task.cancel()
                }

            case .callTool(let requestID, let name, let arguments):
                if let existing = inFlightTasks.removeValue(forKey: requestID) {
                    existing.cancel()
                }
                let handler = toolHandler
                let task = Task { [weak self] in
                    let result = await handler(name, arguments)
                    guard let self else { return }
                    self.queue.async {
                        guard !self.isClosed else { return }
                        self.inFlightTasks.removeValue(forKey: requestID)
                        guard !Task.isCancelled else { return }
                        self.sendOnQueue(.toolResult(id: requestID, result: result))
                    }
                }
                inFlightTasks[requestID] = task
            }
        }

        private func sendOnQueue(_ response: AgentIPCResponse) {
            guard !isClosed else { return }
            do {
                let framed = try AgentIPCFraming.encode(response, maxBytes: AgentIPCFraming.maxResponseBytes)
                writeQueue.append(framed)
                flushWritesOnQueue()
            } catch {
                // Fall back to a small error response if encoding exceeded cap.
                if let fallback = try? AgentIPCFraming.encode(
                    AgentIPCResponse.protocolError(id: nil, code: JSONRPCErrorCode.internalError, message: "\(error)"),
                    maxBytes: AgentIPCFraming.maxResponseBytes
                ) {
                    writeQueue.append(fallback)
                    flushWritesOnQueue()
                }
            }
        }

        private func flushWritesOnQueue() {
            guard !isClosed else { return }
            while !writeQueue.isEmpty {
                let current = writeQueue[0]
                let remaining = current.count - writeOffset
                if remaining <= 0 {
                    writeQueue.removeFirst()
                    writeOffset = 0
                    continue
                }
                let written = current.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.write(fd, base + writeOffset, remaining)
                }
                if written > 0 {
                    writeOffset += written
                    if writeOffset >= current.count {
                        writeQueue.removeFirst()
                        writeOffset = 0
                    }
                } else if written < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    if code == EAGAIN || code == EWOULDBLOCK {
                        resumeWriteSourceIfNeededOnQueue()
                        return
                    }
                    closeOnQueue()
                    return
                } else {
                    resumeWriteSourceIfNeededOnQueue()
                    return
                }
            }
            suspendWriteSourceIfNeededOnQueue()
        }

        private func resumeWriteSourceIfNeededOnQueue() {
            guard let writer = writeSource, !writeSourceResumed else { return }
            writer.resume()
            writeSourceResumed = true
        }

        private func suspendWriteSourceIfNeededOnQueue() {
            guard let writer = writeSource, writeSourceResumed else { return }
            writer.suspend()
            writeSourceResumed = false
        }
    }
}

// MARK: - LocalSocketClient

/// Multiplexed, auto-reconnecting non-blocking Unix domain socket client used
/// by `dhp` (both CLI subcommands and `dhp mcp`).
public final class LocalSocketClient: @unchecked Sendable {
    public let socketURL: URL
    private let clientName: String
    private let clientVersion: String
    private let mode: AgentClientMode

    private let ioQueue = DispatchQueue(label: "io.github.gitemre.devicehubpro.agent-socket-client", qos: .userInitiated)
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeSourceResumed = false
    private var frameBuffer = AgentIPCFrameBuffer(maxBytes: AgentIPCFraming.maxResponseBytes)
    private var writeQueue: [Data] = []
    private var writeOffset = 0
    private var pending: [String: CheckedContinuation<AgentIPCResponse, Error>] = [:]
    private var timeouts: [String: DispatchWorkItem] = [:]
    private var serverVersion: String?

    public init(
        socketURL: URL = AgentSocketPaths.defaultSocketURL(),
        clientName: String,
        clientVersion: String,
        mode: AgentClientMode
    ) {
        self.socketURL = socketURL
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.mode = mode
    }

    deinit {
        disconnect()
    }

    /// Connects (if not already connected) and sends `hello`.
    public func ensureConnected() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ioQueue.async {
                if self.fd >= 0 {
                    continuation.resume()
                    return
                }
                do {
                    try self.connectOnQueue()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Closes the socket and fails any pending continuations.
    public func disconnect() {
        ioQueue.sync {
            disconnectOnQueue(error: LocalSocketError.disconnected)
        }
    }

    /// Sends a tool call over the multiplexed connection and awaits its result.
    /// Automatically forwards Swift task cancellation as an IPC `cancel` frame.
    public func callTool(
        id: String = UUID().uuidString,
        name: String,
        arguments: [String: JSONValue] = [:],
        timeout: Duration = .seconds(45)
    ) async throws -> MCPCallToolResult {
        try await ensureConnected()
        let response = try await sendRequest(
            .callTool(id: id, name: name, arguments: arguments),
            requestID: id,
            timeout: timeout
        )
        switch response {
        case .toolResult(_, let result):
            return result
        case .protocolError(_, _, let message):
            throw LocalSocketError.protocolError(message)
        case .helloAck, .pong:
            throw LocalSocketError.protocolError("Unexpected response to call_tool")
        }
    }

    /// Sends a ping over the local socket.
    public func ping(timeout: Duration = .seconds(5)) async throws {
        try await ensureConnected()
        let id = UUID().uuidString
        let response = try await sendRequest(.ping(id: id), requestID: id, timeout: timeout)
        if case .pong = response { return }
        throw LocalSocketError.protocolError("Unexpected response to ping")
    }

    /// Cancels an in-flight remote request by ID without waiting for a reply.
    public func cancelRequest(id: String) {
        ioQueue.async {
            self.timeouts.removeValue(forKey: id)?.cancel()
            if let continuation = self.pending.removeValue(forKey: id) {
                continuation.resume(throwing: CancellationError())
            }
            guard self.fd >= 0 else { return }
            self.enqueueOnQueue(.cancel(id: id))
        }
    }

    // MARK: - Private I/O

    private func sendRequest(
        _ request: AgentIPCRequest,
        requestID: String,
        timeout: Duration
    ) async throws -> AgentIPCResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AgentIPCResponse, Error>) in
                ioQueue.async { [weak self] in
                    guard let self, self.fd >= 0 else {
                        continuation.resume(throwing: LocalSocketError.disconnected)
                        return
                    }
                    self.pending[requestID] = continuation
                    self.enqueueOnQueue(request)

                    let timeoutWork = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.timeouts.removeValue(forKey: requestID)
                        if let timedOut = self.pending.removeValue(forKey: requestID) {
                            self.enqueueOnQueue(.cancel(id: requestID))
                            timedOut.resume(throwing: LocalSocketError.timeout)
                        }
                    }
                    self.timeouts[requestID] = timeoutWork
                    let millis = max(1, Int(timeout.components.seconds * 1000 + timeout.components.attoseconds / 1_000_000_000_000_000))
                    self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(millis), execute: timeoutWork)
                }
            }
        } onCancel: {
            self.cancelRequest(id: requestID)
        }
    }

    private func connectOnQueue() throws {
        var st = stat()
        guard lstat(socketURL.path, &st) == 0 else {
            throw LocalSocketError.notRunning(socketURL.path)
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == getuid() else {
            throw LocalSocketError.insecureDirectory("socket at \(socketURL.path) is not an owned Unix socket")
        }

        let newFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard newFD >= 0 else {
            throw LocalSocketError.socketFailed(operation: "socket", errno: errno)
        }

        // Configure FD_CLOEXEC and SO_NOSIGPIPE before connecting; keep
        // connect() blocking briefly (local AF_UNIX connects immediately in
        // kernel space) then switch to O_NONBLOCK for DispatchSource I/O.
        let fdFlags = fcntl(newFD, F_GETFD)
        _ = fcntl(newFD, F_SETFD, fdFlags | FD_CLOEXEC)
        var one: Int32 = 1
        _ = setsockopt(newFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var (addr, addrLen) = try SocketPOSIX.makeAddress(path: socketURL.path)
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(newFD, sockPtr, addrLen)
            }
        }
        guard result == 0 else {
            let code = errno
            close(newFD)
            if code == ECONNREFUSED || code == ENOENT {
                throw LocalSocketError.notRunning(socketURL.path)
            }
            throw LocalSocketError.socketFailed(operation: "connect", errno: code)
        }

        guard SocketPOSIX.peerMatchesCurrentUser(newFD) else {
            close(newFD)
            throw LocalSocketError.insecureDirectory("peer socket is owned by another user")
        }

        do {
            try SocketPOSIX.configureDescriptor(newFD)
        } catch {
            close(newFD)
            throw error
        }

        fd = newFD
        frameBuffer = AgentIPCFrameBuffer(maxBytes: AgentIPCFraming.maxResponseBytes)
        writeQueue.removeAll()
        writeOffset = 0

        let reader = DispatchSource.makeReadSource(fileDescriptor: newFD, queue: ioQueue)
        reader.setEventHandler { [weak self] in
            self?.readAvailableOnQueue()
        }
        reader.setCancelHandler { [newFD] in
            close(newFD)
        }
        readSource = reader

        let writer = DispatchSource.makeWriteSource(fileDescriptor: newFD, queue: ioQueue)
        writer.setEventHandler { [weak self] in
            self?.flushWritesOnQueue()
        }
        writeSource = writer

        reader.resume()

        // Announce identity right after connect.
        enqueueOnQueue(.hello(
            clientName: clientName,
            clientVersion: clientVersion,
            mode: mode
        ))
    }

    private func disconnectOnQueue(error: Error) {
        if let writer = writeSource {
            writeSource = nil
            if !writeSourceResumed {
                writer.resume()
                writeSourceResumed = true
            }
            writer.cancel()
        }
        if let reader = readSource {
            readSource = nil
            fd = -1
            reader.cancel()
        } else if fd >= 0 {
            close(fd)
            fd = -1
        }
        writeQueue.removeAll()
        writeOffset = 0
        let activeTimeouts = timeouts
        timeouts.removeAll()
        for work in activeTimeouts.values { work.cancel() }
        let inflight = pending
        pending.removeAll()
        for continuation in inflight.values {
            continuation.resume(throwing: error)
        }
    }

    private func readAvailableOnQueue() {
        guard fd >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                do {
                    let frames = try frameBuffer.append(Data(chunk[0..<count]))
                    for frame in frames {
                        handleResponseFrameOnQueue(frame)
                    }
                } catch {
                    disconnectOnQueue(error: LocalSocketError.protocolError("\(error)"))
                    return
                }
            } else if count == 0 {
                disconnectOnQueue(error: LocalSocketError.disconnected)
                return
            } else {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK { return }
                disconnectOnQueue(error: LocalSocketError.socketFailed(operation: "read", errno: code))
                return
            }
        }
    }

    private func handleResponseFrameOnQueue(_ data: Data) {
        guard let response = try? JSONDecoder().decode(AgentIPCResponse.self, from: data) else {
            return
        }
        switch response {
        case .helloAck(let version, _):
            serverVersion = version
        case .pong(let id), .toolResult(let id, _):
            timeouts.removeValue(forKey: id)?.cancel()
            if let continuation = pending.removeValue(forKey: id) {
                continuation.resume(returning: response)
            }
        case .protocolError(let id, _, let message):
            if let id {
                timeouts.removeValue(forKey: id)?.cancel()
                if let continuation = pending.removeValue(forKey: id) {
                    continuation.resume(returning: response)
                }
            } else {
                disconnectOnQueue(error: LocalSocketError.protocolError(message))
            }
        }
    }

    private func enqueueOnQueue(_ request: AgentIPCRequest) {
        guard fd >= 0 else { return }
        do {
            let framed = try AgentIPCFraming.encode(request, maxBytes: AgentIPCFraming.maxRequestBytes)
            writeQueue.append(framed)
            flushWritesOnQueue()
        } catch {
            disconnectOnQueue(error: error)
        }
    }

    private func flushWritesOnQueue() {
        guard fd >= 0 else { return }
        while !writeQueue.isEmpty {
            let current = writeQueue[0]
            let remaining = current.count - writeOffset
            if remaining <= 0 {
                writeQueue.removeFirst()
                writeOffset = 0
                continue
            }
            let written = current.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(fd, base + writeOffset, remaining)
            }
            if written > 0 {
                writeOffset += written
                if writeOffset >= current.count {
                    writeQueue.removeFirst()
                    writeOffset = 0
                }
            } else if written < 0 {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK {
                    if let writer = writeSource, !writeSourceResumed {
                        writer.resume()
                        writeSourceResumed = true
                    }
                    return
                }
                disconnectOnQueue(error: LocalSocketError.socketFailed(operation: "write", errno: code))
                return
            } else {
                if let writer = writeSource, !writeSourceResumed {
                    writer.resume()
                    writeSourceResumed = true
                }
                return
            }
        }
        if let writer = writeSource, writeSourceResumed {
            writer.suspend()
            writeSourceResumed = false
        }
    }
}
