import XCTest
@testable import NativeCore

final class NativeVPNServerListTests: XCTestCase {
    private let main = "EU"
    private let reserve = "RESERV / EU"
    private var proxies: [String: CoreEngine.Proxy] {
        let nodes: [(String, String)] = [
            ("DIRECT", "Direct"), ("BLOCK", "Reject"), ("REJECT", "Reject"), ("REJECT-DROP", "RejectDrop"),
            ("Bypass", "Direct"), ("Blocked", "Reject"), ("PASS", "Pass"), ("COMPATIBLE", "Compatible"),
            (main, "Vless"), (reserve, "Vless")
        ]
        let groups: [CoreEngine.Proxy] = [
            .init(name: "Proxy", type: "Selector", now: main, all: [main]),
            .init(name: "RESERV / Proxy", type: "Selector", now: reserve, all: ["DIRECT", "RESERV / Auto", reserve, main]),
            .init(name: "RESERV / Auto", type: "URLTest", now: reserve, all: [reserve]),
            .init(name: "VPN (MAIN)", type: "Selector", now: "Proxy", all: ["Proxy"]),
            .init(name: "VPN (RESERV)", type: "Selector", now: "RESERV / Proxy", all: ["RESERV / Proxy"]),
            .init(name: "BEST VPN", type: "URLTest", now: "VPN (RESERV)", all: ["VPN (MAIN)", "VPN (RESERV)"]),
            .init(name: "BEST VPN / YouTube", type: "URLTest", now: "VPN (MAIN)", all: ["VPN (MAIN)", "VPN (RESERV)"]),
            .init(name: "Zapret YouTube", type: "Fallback", now: "DIRECT", all: ["DIRECT", "BEST VPN / YouTube"])
        ]
        let global = CoreEngine.Proxy(name: "GLOBAL", type: "Selector", now: "Proxy", all: nodes.map(\.0) + groups.map(\.name))
        let all = [global] + groups + nodes.map { CoreEngine.Proxy(name: $0.0, type: $0.1, now: nil, all: nil) }
        return Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
    }

    func testSameProfileBoundariesInGlobalAndOnlyListed() throws {
        for mode in ["global", "rule", "direct"] {
            let config: [String: Any] = ["mode": mode, "rule": ["MATCH,DIRECT"], "proxy-groups": [
                ["name": "RESERV / Proxy", "type": "select"], ["name": "Proxy", "type": "select"],
                ["name": "Zapret YouTube", "type": "fallback", "hidden": true]
            ]]
            let primary = try XCTUnwrap(NativeVPNServerList(config: config, proxies: proxies, reserve: false))
            XCTAssertEqual(primary.names, [main])
            XCTAssertEqual(primary.selected, main)
            XCTAssertEqual(primary.selector, mode == "global" ? "GLOBAL" : "Proxy")
            let backup = try XCTUnwrap(NativeVPNServerList(config: config, proxies: proxies, reserve: true))
            XCTAssertEqual(backup.names, ["RESERV / Auto", reserve])
            XCTAssertEqual(backup.selected, reserve)
            XCTAssertEqual(backup.selector, "RESERV / Proxy")
        }
    }

    func testSingleProfileFiltersAliasesAndKeepsAutomaticGroup() throws {
        var nodes = proxies
        nodes.removeValue(forKey: "VPN (MAIN)")
        nodes.removeValue(forKey: "VPN (RESERV)")
        nodes["Auto"] = .init(name: "Auto", type: "URLTest", now: main, all: [main])
        nodes["Proxy"] = .init(name: "Proxy", type: "Selector", now: "Auto",
                               all: ["Blocked", "DIRECT", "Bypass", "REJECT", "BLOCK", "Auto", main])
        let config = ["rule": ["MATCH,Proxy"]]
        let list = try XCTUnwrap(NativeVPNServerList(config: config, proxies: nodes, reserve: false))
        XCTAssertEqual(list.names, ["Auto", main])
        XCTAssertEqual(list.selected, "Auto")
        XCTAssertNil(NativeVPNServerList(config: config, proxies: nodes, reserve: true))
        nodes["Proxy"] = .init(name: "Proxy", type: "Selector", now: "REJECT", all: ["REJECT"])
        XCTAssertNil(NativeVPNServerList(config: config, proxies: nodes, reserve: false))
    }

    func testBestFavoriteCandidateHandlesFailoverAndHysteresis() {
        let favs = ["A", "B", "C"]
        // Switches immediately when current is outside favorites.
        let outside = NativeVPNServerList.bestFavoriteCandidate(
            favorites: favs, current: "NonFav", delays: ["A": 120, "B": 80, "C": -1]
        )
        XCTAssertEqual(outside?.name, "B")
        XCTAssertEqual(outside?.delay, 80)

        // Switches immediately when current favorite timed out.
        let failover = NativeVPNServerList.bestFavoriteCandidate(
            favorites: favs, current: "A", delays: ["A": -1, "B": 150, "C": 95]
        )
        XCTAssertEqual(failover?.name, "C")

        // Stays on current when improvement is small jitter (< 40 ms / < 25%).
        let jitter = NativeVPNServerList.bestFavoriteCandidate(
            favorites: favs, current: "A", delays: ["A": 100, "B": 82, "C": 140]
        )
        XCTAssertNil(jitter)

        // Switches when another favorite is clearly faster (>= 40 ms and >= 25%).
        let faster = NativeVPNServerList.bestFavoriteCandidate(
            favorites: favs, current: "A", delays: ["A": 220, "B": 90, "C": 180]
        )
        XCTAssertEqual(faster?.name, "B")
        XCTAssertEqual(faster?.delay, 90)

        // Returns nil when no favorites respond.
        let allDead = NativeVPNServerList.bestFavoriteCandidate(
            favorites: favs, current: "A", delays: ["A": -1, "B": -1, "C": 0]
        )
        XCTAssertNil(allDead)
    }
}
