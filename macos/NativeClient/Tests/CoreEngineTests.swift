import Darwin
import Foundation
import XCTest
@testable import NativeCore

final class CoreEngineTests: XCTestCase {
    func testFreshHomesUseIndependentCopiesOfBundledGeoData() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let core = root.appendingPathComponent("CustomVPN.app/Contents/MacOS/FlClashCore")
        let source = try XCTUnwrap(CoreEngine.bundledGeoData(for: core))
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        let original = Data("fixture".utf8)
        for file in ["GeoSite.dat", "GeoIP.dat", "geoip.metadb", "ASN.mmdb"] {
            try original.write(to: source.appendingPathComponent(file))
        }
        for name in ["first", "replacement"] {
            let home = root.appendingPathComponent(name)
            try files.createDirectory(at: home, withIntermediateDirectories: false)
            try CoreEngine.prepareGeoData(from: source, in: home)
            let site = home.appendingPathComponent("GeoSite.dat")
            XCTAssertEqual(try Data(contentsOf: site), original)
            try Data("changed".utf8).write(to: site)
        }
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("GeoSite.dat")), original)
    }

    func testMissingGeoSiteStopsBeforeStartingCoreOrActivatingProxy() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let core = root.appendingPathComponent("Incomplete.app/Contents/MacOS/FlClashCore")
        let runs = root.appendingPathComponent("runs")
        let runtime = NativeLocalRuntime(executable: core, directory: runs)
        do {
            _ = try await runtime.replace(configuration: Data(#"{"rule":["MATCH,REJECT"]}"#.utf8)) { _, _ in
                XCTFail("An incomplete package must not change the network")
            }
            XCTFail("Expected a local GeoSite error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("GeoSite.dat"))
        }
        await runtime.shutdown()
        XCTAssertTrue(try files.contentsOfDirectory(atPath: runs.path).isEmpty)
    }

    func testRealCoreLoadsConfigAndChangesSelectorOverUnixSocket() async throws {
        guard let executablePath = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let check = try await LocalCoreCheck.connect(executable: URL(fileURLWithPath: executablePath))
        do {
            let initial = try await check.engine.proxies()[LocalCoreCheck.group]?.now
            XCTAssertEqual(initial, "DIRECT")
            try await check.engine.select(proxy: "REJECT", in: LocalCoreCheck.group)
            let selected = try await check.engine.proxies()[LocalCoreCheck.group]?.now
            XCTAssertEqual(selected, "REJECT")
            let connections = try await check.engine.connections()
            XCTAssertTrue(connections.isEmpty)
            let closed = try await check.engine.closeConnection("missing")
            XCTAssertFalse(closed)
            let closedAll = try await check.engine.closeConnections()
            XCTAssertTrue(closedAll)
            do {
                try await check.engine.select(proxy: "missing", in: LocalCoreCheck.group)
                XCTFail("Mihomo must reject a proxy outside the selector")
            } catch {
                let unchanged = try await check.engine.proxies()[LocalCoreCheck.group]?.now
                XCTAssertEqual(unchanged, "REJECT")
            }
        } catch {
            await check.close()
            throw error
        }
        await check.close()
    }

    func testRealCoreExcludesDirectAndRejectsEmptyVPNGroup() async throws {
        guard let executable = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let check = try await LocalCoreCheck.connect(executable: URL(fileURLWithPath: executable))
        do {
            let config = try NativeRouting.compose(
                configuration: [
                    "mode": "rule", "rule": ["MATCH,Proxy"],
                    "proxies": [["name": "alias", "type": "direct"],
                                ["name": "node", "type": "http", "server": "127.0.0.1", "port": 1]],
                    "proxy-groups": [
                        ["name": "Proxy", "type": "select", "proxies": ["DIRECT", "alias", "PASS", "node", "Nested"]],
                        ["name": "Nested", "type": "select", "proxies": ["DIRECT", "COMPATIBLE"]]
                    ]
                ],
                siteRules: [["domain": "protected.test", "route": "vpn"]], appRules: [],
                onlyListed: true, zapretAvailable: false, zapretRunning: false, automatic: false, manualRoutes: [:]
            )
            try await check.engine.configure(JSONSerialization.data(withJSONObject: config), selected: ["Proxy": "DIRECT"])
            let groups = try await check.engine.proxies()
            XCTAssertEqual(groups["Proxy"]?.all, ["node", "Nested"])
            XCTAssertEqual(groups["Proxy"]?.now, "node")
            XCTAssertEqual(groups["Nested"]?.now, "REJECT")
        } catch {
            await check.close()
            throw error
        }
        await check.close()
    }

    func testDelaysMapsElementFailureToNilWithoutBreakingBatchOrSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CoreEngineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("fake-core-delays")
        let script = """
        #!/usr/bin/env python3
        import json, socket, sys

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sys.argv[1])

        buf = b""
        while True:
            while b"\\n" not in buf:
                chunk = sock.recv(4096)
                if not chunk:
                    sys.exit(0)
                buf += chunk
            line, buf = buf.split(b"\\n", 1)
            req = json.loads(line.decode("utf-8"))
            method = req["method"]
            if method == "initClash":
                reply = {"id": req["id"], "method": method, "data": True, "code": 0}
            elif method == "asyncTestDelay":
                payload = json.loads(req["data"])
                name = payload["proxy-name"]
                if name == "bad-node":
                    reply = {"id": req["id"], "method": method, "data": "proxy error", "code": 1}
                elif name == "good-node":
                    reply = {"id": req["id"], "method": method, "data": json.dumps({"value": 42}), "code": 0}
                else:
                    reply = {"id": req["id"], "method": method, "data": json.dumps({"value": 0}), "code": 0}
            elif method == "getTraffic":
                reply = {"id": req["id"], "method": method, "data": json.dumps({"up": 12, "down": 34}), "code": 0}
            else:
                reply = {"id": req["id"], "method": method, "data": "", "code": 0}
            sock.sendall((json.dumps(reply) + "\\n").encode("utf-8"))
        """
        try Data(script.utf8).write(to: executable)
        XCTAssertEqual(Darwin.chmod(executable.path, mode_t(0o700)), 0)

        let engine = try await CoreEngine.launch(executable: executable, homeDirectory: home, parseOnly: true)
        let streamed = LockedDelayMap()
        let results = try await engine.delays(
            proxies: ["bad-node", "good-node", "zero-node"],
            url: "https://example.test",
            concurrency: 4
        ) { name, delay in
            streamed.set(name, delay)
        }

        XCTAssertEqual(Set(results.keys), ["bad-node", "good-node", "zero-node"])
        XCTAssertNil(results["bad-node"] ?? nil)
        XCTAssertEqual(results["good-node"] ?? nil, 42)
        XCTAssertNil(results["zero-node"] ?? nil)
        let streamedSnapshot = streamed.snapshot
        XCTAssertEqual(Set(streamedSnapshot.keys), ["bad-node", "good-node", "zero-node"])
        XCTAssertEqual(streamedSnapshot["good-node"] ?? nil, 42)

        let traffic = try await engine.traffic()
        XCTAssertEqual(traffic, CoreEngine.Traffic(up: 12, down: 34))
        await engine.close()
    }

    func testRealCoreDelaysRunsBatchInParallel() async throws {
        guard let executable = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let check = try await LocalCoreCheck.connect(executable: URL(fileURLWithPath: executable))
        do {
            let names = ["missing-1", "missing-2", "missing-3", "missing-4"]
            let results = try await check.engine.delays(proxies: names, url: "http://127.0.0.1:1/", concurrency: 4)
            XCTAssertEqual(Set(results.keys), Set(names))
            for name in names {
                XCTAssertNil(results[name] ?? nil)
            }
            let traffic = try await check.engine.traffic()
            XCTAssertGreaterThanOrEqual(traffic.up, 0)
            XCTAssertGreaterThanOrEqual(traffic.down, 0)
        } catch {
            await check.close()
            throw error
        }
        await check.close()
    }

    func testRealCoreAcceptsBlockAdsGeositeRuleWithBundledGeoSite() async throws {
        guard let executablePath = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let executable = URL(fileURLWithPath: executablePath)
        let repoGeoData = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("assets/data", isDirectory: true)
        let geoSource = CoreEngine.bundledGeoData(for: executable) ?? repoGeoData
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("CoreEngineAdBlock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        try CoreEngine.prepareGeoData(from: geoSource, in: home)

        let engine = try await CoreEngine.launch(executable: executable, homeDirectory: home)
        do {
            let config = try NativeRouting.compose(
                configuration: [
                    "mode": "rule",
                    "log-level": "error",
                    "allow-lan": false,
                    "mixed-port": 0,
                    "tun": ["enable": false],
                    "geox-url": [
                        "geosite": "http://127.0.0.1:1/geosite",
                        "geoip": "http://127.0.0.1:1/geoip",
                        "mmdb": "http://127.0.0.1:1/mmdb",
                        "asn": "http://127.0.0.1:1/asn",
                    ],
                    "proxy-groups": [
                        ["name": "Proxy", "type": "select", "proxies": ["DIRECT", "REJECT"]],
                    ],
                    "rule": ["MATCH,Proxy"],
                ],
                siteRules: [["domain": "example.com", "route": "direct"]],
                appRules: [],
                onlyListed: false,
                zapretAvailable: false,
                zapretRunning: false,
                automatic: false,
                manualRoutes: [:],
                blockAds: true
            )
            let compiledRules = try XCTUnwrap(config["rule"] as? [String])
            XCTAssertTrue(compiledRules.contains("GEOSITE,category-ads-all,REJECT"))
            try await engine.configure(JSONSerialization.data(withJSONObject: config))
            let proxies = try await engine.proxies()
            XCTAssertNotNil(proxies["Proxy"])
        } catch {
            await engine.close()
            throw error
        }
        await engine.close()
    }
}

private final class LockedDelayMap: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Int?] = [:]

    var snapshot: [String: Int?] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    func set(_ key: String, _ value: Int?) {
        lock.lock()
        values[key] = value
        lock.unlock()
    }
}
