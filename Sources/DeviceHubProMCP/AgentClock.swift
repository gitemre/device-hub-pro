import Foundation

/// Delay helper for `DeviceHubProMCP` and `DeviceHubProCLI`.
///
/// Calls `ContinuousClock().sleep(until:tolerance:)` directly rather than
/// `Task.sleep(for:)` so this module never emits a weak specialization of
/// `Clock.sleep(for:)` that could collide under `--build-system native`
/// (see `docs/native-build-async-odr.md`) and never conflicts with
/// `DeviceHubProKit`'s `package static func Task.sleep(for:)` overload.
public enum AgentDelay {
    public static func wait(_ duration: Duration) async throws {
        try await ContinuousClock().sleep(until: .now + duration, tolerance: nil)
    }
}
