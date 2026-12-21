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
}
