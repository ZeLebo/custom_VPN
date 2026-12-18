import Foundation
import XCTest
@testable import NativeCore

final class NativeRuntimeHealthTests: XCTestCase {
    func testSingleMissOrInterruptedSequenceNeverRestartsVPN() {
        var health = NativeRuntimeHealth()
        for _ in 0..<11 {
            XCTAssertFalse(health.checkRoutes)
            XCTAssertEqual(health.delaySeconds, 5)
            XCTAssertEqual(health.record(alive: true), .healthy)
        }
        XCTAssertTrue(health.checkRoutes)
        XCTAssertEqual(health.record(alive: false), .confirm)
        XCTAssertEqual(health.delaySeconds, 1)
        XCTAssertTrue(health.checkRoutes)
        XCTAssertEqual(health.record(alive: true), .healthy)
        XCTAssertFalse(health.checkRoutes)
        XCTAssertEqual(health.record(alive: false), .confirm)
        XCTAssertEqual(health.record(alive: false), .confirm)
        XCTAssertEqual(health.record(alive: false), .restart)
        XCTAssertEqual(health.delaySeconds, 5)
    }

    @MainActor
    func testBoundedRecoveryAndCancellation() async throws {
        enum Failure: Error { case offline }
        var delays = [UInt64]()
        var attempts = 0
        do {
            try await NativeRuntimeHealth.reconnect(sleep: { delays.append($0) }) {
                attempts += 1
                throw Failure.offline
            }
            XCTFail("An exhausted retry budget must propagate the error")
        } catch Failure.offline {}
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(delays, [2, 5])
        attempts = 0
        do {
            try await NativeRuntimeHealth.reconnect(sleep: { _ in throw CancellationError() }) {
                attempts += 1
                throw Failure.offline
            }
            XCTFail("A cancelled wait must stop reconnecting")
        } catch is CancellationError {}
        XCTAssertEqual(attempts, 1)
    }

    @MainActor
    func testReconnectRestartsAStoppedLocalCore() async throws {
        guard let executable = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to a local unprivileged core")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = NativeLocalRuntime(executable: URL(fileURLWithPath: executable), directory: directory)
        let config = Data(#"{"mode":"rule","rule":["MATCH,REJECT"]}"#.utf8)
        do {
            _ = try await runtime.replace(configuration: config)
            await runtime.stop()
            var health = NativeRuntimeHealth()
            for expected in [NativeRuntimeHealth.Action.confirm, .confirm, .restart] {
                let port = await runtime.activePort(checkTunnelRoutes: health.checkRoutes)
                XCTAssertEqual(health.record(alive: port != nil), expected)
            }
            var starts = 0
            try await NativeRuntimeHealth.reconnect(sleep: { _ in }) {
                starts += 1
                if starts == 1 { throw CocoaError(.fileReadUnknown) }
                _ = try await runtime.replace(configuration: config)
            }
            let active = await runtime.activePort()
            XCTAssertNotNil(active)
            XCTAssertEqual(starts, 2)
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
    }

    func testTunnelDoesNotExposeDNSOnLANOrAddAListener() throws {
        for (input, expected) in [("0.0.0.0:1053", "127.0.0.1:1053"), ("[::]:5353", "127.0.0.1:5353"), ("", "")] {
            let data = Data(#"{"dns":{"enable":true,"listen":"\#(input)"}}"#.utf8)
            let scoped = try NativeLocalRuntime.isolatedConfiguration(data, port: 7890, tunnel: true)
            let config = try XCTUnwrap(JSONSerialization.jsonObject(with: scoped) as? [String: Any])
            XCTAssertEqual((config["dns"] as? [String: Any])?["listen"] as? String, expected)
        }
    }
}
