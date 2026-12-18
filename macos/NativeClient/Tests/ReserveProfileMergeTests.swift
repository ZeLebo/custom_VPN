import Foundation
import XCTest
import NativeCore

final class ReserveProfileMergeTests: XCTestCase {
    func testTargetUsesLastMatchAndFallsBackToFirstSelector() {
        let configuration: [String: Any] = ["proxy-groups": [
            ["name": "Automatic", "type": "url-test"],
            ["type": "select"],
            ["name": "First", "type": "select"],
            ["name": "Second", "type": "select"],
        ]]
        XCTAssertEqual(ReserveProfileMerge.target(configuration: configuration, rules: [
            "MATCH,Old", " MATCH , New ,ignored", "DOMAIN,test.example,DIRECT", "MATCH",
        ]), "New")
        for action in ["DIRECT", "REJECT", "REJECT-DROP"] {
            XCTAssertEqual(ReserveProfileMerge.target(configuration: configuration, rules: [
                "MATCH,Old", "MATCH,\(action)",
            ]), "First")
        }
        XCTAssertEqual(ReserveProfileMerge.target(configuration: [:], rules: ["MATCH,GLOBAL"]), "GLOBAL")
        XCTAssertNil(ReserveProfileMerge.target(configuration: [:], rules: []))
    }

    func testMergePreservesBothSupportedMainRuleRepresentationsAndOtherSettings() throws {
        for key in ["rule", "rules"] {
            var main = profile(host: "main.example")
            let rules = ["DOMAIN,test.example,DIRECT", "MATCH,VPN"]
            main[key] = rules
            var reserve = profile(host: "reserve.example")
            reserve[key] = ["MATCH,ReserveOnly"]
            let originalMain = try json(main)
            let originalReserve = try json(reserve)
            XCTAssertEqual(ReserveProfileMerge.target(configuration: main, rules: []), "VPN")
            XCTAssertEqual(ReserveProfileMerge.target(configuration: reserve, rules: []), "ReserveOnly")
            XCTAssertEqual(ReserveProfileMerge.target(configuration: main, rules: ["MATCH,Explicit"]), "Explicit")

            let merged = try ReserveProfileMerge.merge(
                main: XCTUnwrap(try JSONSerialization.jsonObject(with: originalMain) as? [String: Any]),
                reserve: XCTUnwrap(try JSONSerialization.jsonObject(with: originalReserve) as? [String: Any]),
                mainTarget: "VPN", reserveTarget: "VPN"
            )
            XCTAssertEqual(merged[key] as? [String], rules)
            XCTAssertNil(merged[key == "rule" ? "rules" : "rule"])
            for setting in ["dns", "tun", "listeners", "sub-rules"] {
                XCTAssertEqual(try json([setting: XCTUnwrap(merged[setting])]), try json([setting: XCTUnwrap(main[setting])]))
            }
            XCTAssertEqual(try json(main), originalMain)
            XCTAssertEqual(try json(reserve), originalReserve)
            let proxies = try XCTUnwrap(merged["proxies"] as? [[String: Any]])
            XCTAssertEqual(proxies.compactMap { $0["name"] as? String }, ["node", "RESERV / node"])
            let groups = try XCTUnwrap(merged["proxy-groups"] as? [[String: Any]])
            XCTAssertEqual(groups.compactMap { $0["name"] as? String }, [
                "VPN", "RESERV / VPN", "VPN (MAIN)", "VPN (RESERV)", "BEST VPN",
            ])
            XCTAssertEqual(groups[2]["proxies"] as? [String], ["VPN"])
            XCTAssertEqual(groups[3]["proxies"] as? [String], ["RESERV / VPN"])
            XCTAssertEqual(groups[2]["hidden"] as? Bool, true)
            XCTAssertEqual(groups[3]["hidden"] as? Bool, true)
            XCTAssertEqual(groups[4]["url"] as? String, "https://www.gstatic.com/generate_204")
        }
    }

    func testIncludeAllAndProviderOverridesStayScopedToTheirProfile() throws {
        let main: [String: Any] = [
            "proxies": [["name": "node"], ["name": "second"]],
            "proxy-groups": [["name": "VPN", "include-all": true, "proxies": ["node"], "use": ["pool"]]],
            "proxy-providers": ["pool": ["url": "https://main.example/sub"], "main-only": ["type": "file"]],
        ]
        let reserve: [String: Any] = [
            "proxies": [["name": "node"], ["name": "chain", "dialer-proxy": "node"]],
            "proxy-groups": [
                ["name": "VPN", "include-all-proxies": true, "include-all-providers": true,
                 "proxies": ["DIRECT", "node"], "use": ["pool"]],
                ["name": "NumericFlag", "include-all": 1],
            ],
            "proxy-providers": [
                "pool": ["url": "https://reserve.example/sub", "path": "/tmp/reserve-cache", "proxy": "VPN",
                         "dialer-proxy": "DIRECT", "override": ["additional-prefix": "EU ", "dialer-proxy": "chain"]],
                "reserve-only": ["type": "file"],
            ],
        ]
        let merged = try ReserveProfileMerge.merge(main: main, reserve: reserve, mainTarget: "VPN", reserveTarget: "VPN")
        let groups = try XCTUnwrap(merged["proxy-groups"] as? [[String: Any]])
        XCTAssertEqual(groups[0]["proxies"] as? [String], ["node", "second"])
        XCTAssertEqual(groups[0]["use"] as? [String], ["pool", "main-only"])
        XCTAssertEqual(groups[1]["proxies"] as? [String], ["DIRECT", "RESERV / node", "RESERV / chain"])
        XCTAssertEqual(groups[1]["use"] as? [String], ["RESERV / pool", "RESERV / reserve-only"])
        XCTAssertEqual(groups[2]["proxies"] as? [String], [])
        XCTAssertNil(groups[2]["use"])
        for group in groups.prefix(3) {
            for flag in ["include-all", "include-all-proxies", "include-all-providers"] {
                XCTAssertNil(group[flag])
            }
        }
        let proxies = try XCTUnwrap(merged["proxies"] as? [[String: Any]])
        XCTAssertEqual(proxies.last?["dialer-proxy"] as? String, "RESERV / node")
        let providers = try XCTUnwrap(merged["proxy-providers"] as? [String: [String: Any]])
        let provider = try XCTUnwrap(providers["RESERV / pool"])
        XCTAssertEqual(providers["pool"]?["url"] as? String, "https://main.example/sub")
        XCTAssertEqual(provider["url"] as? String, "https://reserve.example/sub")
        XCTAssertEqual(provider["path"] as? String, "/tmp/reserve-cache")
        XCTAssertEqual(provider["proxy"] as? String, "RESERV / VPN")
        XCTAssertEqual(provider["dialer-proxy"] as? String, "DIRECT")
        XCTAssertEqual(provider["override"] as? [String: String], [
            "additional-prefix": "RESERV / EU ", "dialer-proxy": "RESERV / chain",
        ])
        XCTAssertEqual(providers["RESERV / reserve-only"]?["override"] as? [String: String], [
            "additional-prefix": "RESERV / ",
        ])
    }

    func testFiltersRetainAnchorsEscapesAndBacktickAlternatives() throws {
        let reserve: [String: Any] = ["proxy-groups": [[
            "name": "VPN",
            "filter": #"(?i)^us|Germany$`\AUS`\GUS`(?<=^US )fast"#,
            "exclude-filter": #"[^A-Z]|\^literal|(US) \1"#,
        ]]]
        let merged = try ReserveProfileMerge.merge(main: [:], reserve: reserve, mainTarget: "VPN", reserveTarget: "VPN")
        let group = try XCTUnwrap((merged["proxy-groups"] as? [[String: Any]])?.first)
        let anchor = #"(?<=\ARESERV\x20/\x20)"#
        let wrapper = #"\ARESERV\x20/\x20(?s:.*?)(?:"#
        XCTAssertEqual(group["filter"] as? String, [
            wrapper + "(?i)" + anchor + "us|Germany$)",
            wrapper + anchor + "US)", wrapper + anchor + "US)",
            wrapper + "(?<=" + anchor + "US )fast)",
        ].joined(separator: "`"))
        XCTAssertEqual(group["exclude-filter"] as? String, wrapper + #"[^A-Z]|\^literal|(US) \1)"#)
        for field in ["filter", "exclude-filter"] {
            XCTAssertThrowsError(try ReserveProfileMerge.merge(
                main: [:], reserve: ["proxy-groups": [["name": "VPN", field: "US`(?im:^EU)"]]],
                mainTarget: "VPN", reserveTarget: "VPN"
            ))
        }
    }

    func testRejectsReservedNamesDuplicateImportsAndMissingReserveExit() throws {
        let profile = profile(host: "example.test")
        for name in ["RESERV / node", "BEST VPN / site", "VPN (MAIN)", "VPN (RESERV)", "BEST VPN"] {
            XCTAssertThrowsError(try ReserveProfileMerge.merge(
                main: ["proxies": [["name": name]]], reserve: profile, mainTarget: "VPN", reserveTarget: "VPN"
            ), name)
        }
        for reserve: [String: Any] in [
            ["proxies": [["name": "VPN"]], "proxy-groups": [["name": "VPN"]]],
            ["proxies": [["name": "DIRECT"]]], ["proxies": [["type": "socks5"]]], [:],
        ] {
            XCTAssertThrowsError(try ReserveProfileMerge.merge(
                main: profile, reserve: reserve, mainTarget: "VPN", reserveTarget: "VPN"
            ))
        }
        let provider: [String: Any] = ["proxy-providers": ["DIRECT": ["type": "file"]]]
        XCTAssertNoThrow(try ReserveProfileMerge.merge(main: profile, reserve: provider, mainTarget: "VPN", reserveTarget: "dynamic"))
        XCTAssertThrowsError(try ReserveProfileMerge.merge(main: provider, reserve: provider, mainTarget: "VPN", reserveTarget: "dynamic"))
    }

    func testGlobalMustBeAnExplicitReserveGroupAndCannotBeASlotTarget() throws {
        let profile = profile(host: "example.test")
        for (main, reserve) in [("GLOBAL", "VPN"), ("VPN", "GLOBAL")] {
            XCTAssertThrowsError(try ReserveProfileMerge.merge(main: profile, reserve: profile, mainTarget: main, reserveTarget: reserve))
        }
        let groups: [[String: Any]] = [["name": "VPN", "proxies": ["GLOBAL"]]]
        for reserve: [String: Any] in [
            ["proxy-groups": groups],
            ["proxies": [["name": "VPN", "dialer-proxy": "GLOBAL"]]],
            ["proxy-providers": ["pool": ["proxy": "GLOBAL"]]],
            ["proxy-providers": ["pool": ["override": ["dialer-proxy": "GLOBAL"]]]],
        ] {
            XCTAssertThrowsError(try ReserveProfileMerge.merge(main: profile, reserve: reserve, mainTarget: "VPN", reserveTarget: "VPN"))
        }
        let merged = try ReserveProfileMerge.merge(
            main: [:], reserve: ["proxy-groups": groups + [["name": "GLOBAL", "proxies": ["DIRECT"]]]],
            mainTarget: "VPN", reserveTarget: "VPN"
        )
        let imported = try XCTUnwrap(merged["proxy-groups"] as? [[String: Any]])
        XCTAssertEqual(imported[0]["proxies"] as? [String], ["RESERV / GLOBAL"])
        XCTAssertEqual(imported[1]["name"] as? String, "RESERV / GLOBAL")
    }

    func testBestGroupMatchesDartHealthCheckDefaults() throws {
        let url = "https://example.test/health"
        let group = ReserveProfileMerge.bestGroup(name: "BEST VPN / example.test", url: url)
        XCTAssertEqual(try json(group), try json([
            "name": "BEST VPN / example.test", "type": "url-test", "proxies": ["VPN (MAIN)", "VPN (RESERV)"],
            "url": url, "interval": 120, "timeout": 5000, "tolerance": 100, "expected-status": "200-299",
            "lazy": false, "hidden": true,
        ]))
    }

    func testSavedReserveSelectionsNamespaceKeysAndValuesWithSlotOverrides() {
        for builtin in ["DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE"] {
            XCTAssertEqual(ReserveProfileMerge.name(builtin), builtin)
        }
        XCTAssertEqual(ReserveProfileMerge.name("direct"), "RESERV / direct")
        XCTAssertEqual(ReserveProfileMerge.name("RESERV / node"), "RESERV / RESERV / node")
        XCTAssertEqual(ReserveProfileMerge.selections(
            main: ["VPN": "main-node"], reserve: ["VPN": "default-node", "Other": "node"],
            reserveOverrides: ["VPN": "DIRECT", "Extra": "REJECT-DROP"]
        ), ["VPN": "main-node", "RESERV / VPN": "DIRECT", "RESERV / Other": "RESERV / node", "RESERV / Extra": "REJECT-DROP"])
    }

    private func profile(host: String) -> [String: Any] {
        [
            "proxies": [["name": "node", "type": "socks5", "server": host, "port": 1080]],
            "proxy-groups": [["name": "VPN", "type": "select", "proxies": ["node"]]],
            "dns": ["nameserver": [host]], "tun": ["device": host],
            "listeners": [["name": host]], "sub-rules": [host: ["MATCH,DIRECT"]], "proxy-providers": NSNull(),
        ]
    }

    private func json(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }
}
