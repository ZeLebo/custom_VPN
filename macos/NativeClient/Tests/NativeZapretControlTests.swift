import Foundation
import XCTest
@testable import NativeCore

final class NativeZapretControlTests: XCTestCase {
    private var files: ExchangeFiles!

    override func setUpWithError() throws {
        files = try ExchangeFiles()
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: files.root)
    }

    func testReadsAbsentInitialAndIncompatibleStatus() async throws {
        let control = NativeZapretControl(dataDirectory: files.dataDirectory, statusFile: files.statusFile)
        let absent = try await control.readStatus()
        XCTAssertNil(absent)

        try files.writeStatus(#"{"version":1,"id":"","state":"stopped","settings":null,"error":""}"#)
        let initial = try await control.readStatus()
        XCTAssertEqual(initial?.version, 1)
        XCTAssertEqual(initial?.id, "")
        XCTAssertEqual(initial?.state, "stopped")
        XCTAssertNil(initial?.settings)
        XCTAssertEqual(initial?.error, "")

        try files.writeStatus(#"{"version":2}"#)
        await assertControlError(.unsupportedVersion(2)) { _ = try await control.readStatus() }

        try files.writeStatus("{")
        do {
            _ = try await control.readStatus()
            XCTFail("Expected malformed JSON to fail")
        } catch is DecodingError {}
    }

    func testPublishesExactEnvelopeAndIgnoresStaleStatus() async throws {
        let files = try XCTUnwrap(files)
        let clock = ManualClock()
        try files.writeStatus(#"{"version":1,"id":"old","state":"stopped","settings":null,"error":"old error"}"#)
        let control = files.control(clock: clock) {
            let request = try files.request()
            let id = try XCTUnwrap(request["id"] as? String)
            XCTAssertNotNil(id.range(of: #"^[a-zA-Z0-9_-]{1,80}$"#, options: .regularExpression))

            // Fixture keys are spelled independently of the Swift model.
            let expected = Data("""
            {"version":1,"id":"\(id)","settings":{
              "enabled":true,"strategy":"general-simple-fake","ipset":"loaded",
              "sites":[{"host":"sub.example.com","exact":true,"route":"zapret"},
                       {"host":"example.com","exact":false,"route":"direct"}],
              "customHosts":["sub.example.com"],"udpBypassPorts":[{"first":50000,"last":50100}],
              "vpnServers":["192.0.2.1"]
            }}
            """.utf8)
            let actualJSON = try JSONSerialization.data(withJSONObject: request, options: .sortedKeys)
            let expectedJSON = try JSONSerialization.data(
                withJSONObject: JSONSerialization.jsonObject(with: expected), options: .sortedKeys
            )
            XCTAssertEqual(actualJSON, expectedJSON)
            try files.acknowledge(request, state: "running")
        }

        try await control.apply(Self.settings)
        XCTAssertEqual(clock.delays, [100_000_000])
        let status = try await control.readStatus()
        XCTAssertEqual(status?.settings, Self.settings)
        XCTAssertEqual(status?.matches(Self.settings), true)
    }

    func testMatchingIDRequiresBothAppliedStateAndSettings() async throws {
        let files = try XCTUnwrap(files)
        let wrongState = files.control(clock: ManualClock()) {
            try files.acknowledge(files.request(), state: "stopped")
        }
        await assertControlError(.settingsNotApplied) { try await wrongState.apply(Self.settings) }

        let wrongSettings = files.control(clock: ManualClock()) {
            var request = try files.request()
            var settings = try XCTUnwrap(request["settings"] as? [String: Any])
            let sites = try XCTUnwrap(settings["sites"] as? [[String: Any]])
            settings["sites"] = Array(sites.reversed())
            request["settings"] = settings
            try files.acknowledge(request, state: "running")
        }
        await assertControlError(.settingsNotApplied) { try await wrongSettings.apply(Self.settings) }
    }

    func testDeadlineCapsLastPollAndRejectsLateAcknowledgement() async throws {
        let files = try XCTUnwrap(files)
        let clock = ManualClock()
        let control = files.control(clock: clock, timeout: 0.125) {
            if clock.now >= 0.125 {
                try files.acknowledge(files.request(), state: "running")
            }
        }

        await assertControlError(.timedOut) { try await control.apply(Self.settings) }
        XCTAssertEqual(clock.delays, [100_000_000, 25_000_000])
        let lateStatus = try await control.readStatus()
        XCTAssertEqual(lateStatus?.matches(Self.settings), true)
    }

    func testResolveVPNServerIPsFiltersPrivateFakeIPAndPreservesExisting() {
        let resolved = NativeZapretControl.resolveVPNServerIPs(
            hosts: ["edge.example.org", "203.0.113.7", "127.0.0.1", "192.168.1.1"],
            preserving: ["198.51.100.4", "198.18.0.5", "10.0.0.1", "not-an-ip"],
            lookup: { host in
                XCTAssertEqual(host, "edge.example.org")
                return ["198.18.0.22", "198.51.100.9", "172.16.0.5", "203.0.113.7"]
            }
        )
        XCTAssertEqual(resolved, ["198.51.100.4", "198.51.100.9", "203.0.113.7"])
    }

    func testResolveVPNServerIPsFiltersCGNATRange() {
        let resolved = NativeZapretControl.resolveVPNServerIPs(
            hosts: [
                "cgnat.example.org",
                "100.63.255.255",
                "100.64.0.0",
                "100.127.255.255",
                "100.128.0.0",
            ],
            preserving: ["100.64.1.1", "100.100.100.100", "203.0.113.10"],
            lookup: { _ in ["100.64.0.1", "100.127.0.1", "198.51.100.20"] }
        )
        XCTAssertEqual(resolved, ["100.128.0.0", "100.63.255.255", "198.51.100.20", "203.0.113.10"])
    }

    func testResolveVPNServerIPsPrioritizesFreshResolvesAt512Limit() {
        var existing: [String] = []
        for third in 0..<3 {
            for fourth in 1...200 {
                existing.append("1.0.\(third).\(fourth)")
            }
        }
        XCTAssertGreaterThan(existing.count, 512)

        let resolved = NativeZapretControl.resolveVPNServerIPs(
            hosts: ["fresh.example.org", "203.0.113.99"],
            preserving: existing,
            lookup: { _ in ["198.51.100.77", "203.0.113.99"] }
        )
        XCTAssertEqual(resolved.count, 512)
        XCTAssertTrue(resolved.contains("198.51.100.77"))
        XCTAssertTrue(resolved.contains("203.0.113.99"))
        XCTAssertEqual(resolved, resolved.sorted())
    }

    func testWireGuardBypassExcludesFullTunnelSlashOneHalves() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fullTunnelServices: [String: [String: Any]] = [
            "Setup:/Network/Service/wg/Interface": ["SubType": "com.wireguard.macos"],
            "State:/Network/Service/wg/IPv4": [
                "InterfaceName": "utun7",
                "Addresses": ["10.66.66.2"],
                "AdditionalRoutes": [
                    ["DestinationAddress": "0.0.0.0", "SubnetMask": "128.0.0.0"],
                    ["DestinationAddress": "128.0.0.0", "SubnetMask": "128.0.0.0"],
                ],
            ],
            "State:/Network/Service/wg/DNS": [
                "ServerAddresses": ["1.1.1.1"],
                "SupplementalMatchDomains": ["corp.test"],
            ],
        ]
        XCTAssertEqual(WireGuardBypass.exceptions(fullTunnelServices, resolverDirectory: directory), WireGuardBypass.local)

        var mixedServices = fullTunnelServices
        mixedServices["State:/Network/Service/wg/IPv4"] = [
            "InterfaceName": "utun7",
            "Addresses": ["10.66.66.2"],
            "AdditionalRoutes": [
                ["DestinationAddress": "0.0.0.0", "SubnetMask": "128.0.0.0"],
                ["DestinationAddress": "128.0.0.0", "SubnetMask": "128.0.0.0"],
                ["DestinationAddress": "10.44.0.0", "SubnetMask": "255.255.0.0"],
            ],
        ]
        XCTAssertEqual(
            WireGuardBypass.exceptions(mixedServices, resolverDirectory: directory),
            WireGuardBypass.local + ["10.44.0.0/16"]
        )
    }

    func testQueuedUpdateWaitsForRejectionThenAppliesStop() async throws {
        let files = try XCTUnwrap(files)
        let firstPoll = expectation(description: "first request published")
        let (resume, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let control = files.control(clock: ManualClock()) {
            let request = try files.request()
            let settings = try XCTUnwrap(request["settings"] as? [String: Any])
            if settings["enabled"] as? Bool == true {
                firstPoll.fulfill()
                for await _ in resume { break }
                XCTAssertEqual(try files.request()["id"] as? String, request["id"] as? String)
                try files.acknowledge(request, state: "stopped", error: "invalid strategy")
            } else {
                try files.acknowledge(request, state: "stopped")
            }
        }

        let first = await control.enqueue(Self.settings)
        await fulfillment(of: [firstPoll], timeout: 5)
        let startID = try XCTUnwrap(try files.request()["id"] as? String)
        var stopped = Self.settings
        stopped.enabled = false
        let second = await control.enqueue(stopped)
        XCTAssertEqual(try files.request()["id"] as? String, startID)
        continuation.yield(())

        await assertControlError(.rejected("invalid strategy")) { try await first.value }
        try await second.value
        let status = try await control.readStatus()
        XCTAssertNotEqual(status?.id, startID)
        XCTAssertEqual(status?.matches(stopped), true)
    }

    private static let settings = NativeZapretControl.Settings(
        enabled: true, strategy: "general-simple-fake", ipset: "loaded",
        sites: [
            .init(host: "sub.example.com", exact: true, route: "zapret"),
            .init(host: "example.com", exact: false, route: "direct"),
        ],
        customHosts: ["sub.example.com"], udpBypassPorts: [.init(first: 50000, last: 50100)],
        vpnServers: ["192.0.2.1"]
    )

    private func assertControlError(
        _ expected: NativeZapretControl.ControlError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? NativeZapretControl.ControlError, expected, file: file, line: line)
        }
    }
}

private struct ExchangeFiles: Sendable {
    let root: URL
    var dataDirectory: URL { root.appendingPathComponent("user-data", isDirectory: true) }
    var statusFile: URL { root.appendingPathComponent("control-status.json") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func control(
        clock: ManualClock,
        timeout: TimeInterval = 1,
        onPoll: @escaping @Sendable () async throws -> Void
    ) -> NativeZapretControl {
        NativeZapretControl(dataDirectory: dataDirectory, statusFile: statusFile, timeout: timeout, now: { clock.now }) {
            clock.advance(by: $0)
            try await onPoll()
        }
    }

    func request() throws -> [String: Any] {
        let data = try Data(contentsOf: dataDirectory.appendingPathComponent("control-request.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func writeStatus(_ json: String) throws {
        try Data(json.utf8).write(to: statusFile, options: .atomic)
    }

    func acknowledge(_ request: [String: Any], state: String, error: String = "") throws {
        var reply = request
        if !error.isEmpty { reply["settings"] = NSNull() }
        reply["state"] = state
        reply["error"] = error
        try JSONSerialization.data(withJSONObject: reply).write(to: statusFile, options: .atomic)
    }
}

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedDelays: [UInt64] = []

    var delays: [UInt64] { lock.withLock { recordedDelays } }
    var now: TimeInterval { Double(delays.reduce(0, +)) / 1_000_000_000 }

    func advance(by nanoseconds: UInt64) {
        lock.withLock { recordedDelays.append(nanoseconds) }
    }
}
