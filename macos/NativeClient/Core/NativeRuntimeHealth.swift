import Foundation

/// Cheap local checks while healthy. Confirm a failure twice, including the TUN route.
public struct NativeRuntimeHealth {
    private var failures = 0
    private var healthyChecks = 0

    public init() {}

    public var delaySeconds: UInt64 { failures == 0 ? 5 : 1 }
    public var checkRoutes: Bool { failures > 0 || healthyChecks == 11 }

    public enum Action { case healthy, confirm, restart }

    public mutating func record(alive: Bool) -> Action {
        if alive {
            healthyChecks = checkRoutes ? 0 : healthyChecks + 1
            failures = 0
            return .healthy
        }
        failures += 1
        guard failures >= 3 else { return .confirm }
        self = Self()
        return .restart
    }

    @MainActor
    public static func reconnect(
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0 * 1_000_000_000) },
        start: () async throws -> Void
    ) async throws {
        for delay: UInt64 in [2, 5] {
            try Task.checkCancellation()
            do { return try await start() }
            catch is CancellationError { throw CancellationError() }
            catch { try await sleep(delay) }
        }
        try Task.checkCancellation()
        try await start()
    }
}
