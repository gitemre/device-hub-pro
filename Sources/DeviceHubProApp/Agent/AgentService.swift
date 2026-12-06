import DeviceHubProKit
import DeviceHubProMCP
import Foundation
import Observation

/// Manages the lifecycle of Device Hub Pro's local Unix domain socket server
/// for AI Agents (`dhp mcp` and `dhp` CLI).
///
/// - Off by default (`AppPreferences.mcpServerEnabled == false`): when off,
///   no socket is created, no lock file is touched, and no background task runs.
/// - Inert when `socketURL == nil` (all hermetic unit tests unless a test
///   explicitly passes a temporary socket URL).
@MainActor
@Observable
final class AgentService {
    private(set) var isListening = false
    private(set) var connectedClients: [ConnectedAgentClient] = []
    private(set) var lastError: String?

    @ObservationIgnored let socketURL: URL?
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let serverVersion: String
    @ObservationIgnored private var server: LocalSocketServer?
    @ObservationIgnored private var toolHandler: LocalSocketServer.ToolHandler?
    @ObservationIgnored private var isStoppedForQuit = false

    init(
        socketURL: URL?,
        preferences: AppPreferences,
        serverVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.2.0"
    ) {
        self.socketURL = socketURL
        self.preferences = preferences
        self.serverVersion = serverVersion == "0.0.0" ? "1.2.0" : serverVersion
    }

    func setToolHandler(_ handler: @escaping LocalSocketServer.ToolHandler) {
        self.toolHandler = handler
    }

    /// Turns the AI Agents server on or off and persists the preference.
    func setEnabled(_ enabled: Bool) {
        preferences.setMcpServerEnabled(enabled)
        applyPreferences()
    }

    /// Starts or stops the local socket server to match `preferences.mcpServerEnabled`.
    func applyPreferences() {
        guard !isStoppedForQuit else { return }
        if preferences.mcpServerEnabled {
            startIfNeeded()
        } else {
            stopServer()
            lastError = nil
        }
    }

    /// Synchronous shutdown hook for `prepareForTermination` and `terminationBackstop`.
    func stopSynchronously() {
        isStoppedForQuit = true
        stopServer()
    }

    private func startIfNeeded() {
        guard server == nil else { return }
        guard let socketURL, let toolHandler else { return }

        let instance = LocalSocketServer(
            socketURL: socketURL,
            serverVersion: serverVersion,
            onClientsChanged: { [weak self] clients in
                Task { @MainActor [weak self] in
                    self?.connectedClients = clients
                }
            },
            toolHandler: toolHandler
        )
        do {
            try instance.start()
            server = instance
            isListening = true
            lastError = nil
        } catch {
            instance.stop()
            isListening = false
            connectedClients = []
            lastError = "\(error)"
        }
    }

    private func stopServer() {
        if let active = server {
            server = nil
            active.stop()
        }
        isListening = false
        connectedClients = []
    }
}
