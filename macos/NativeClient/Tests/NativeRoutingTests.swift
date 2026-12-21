import Foundation
import XCTest
@testable import NativeCore

final class NativeRoutingTests: XCTestCase {

    // MARK: - Fixtures

    private func baseConfig(
        rules: [String] = ["GEOIP,RU,DIRECT", "MATCH,Proxy"],
        useRulesKey: Bool = false,
        groups: [[String: Any]]? = nil,
        findProcessMode: String? = nil
    ) -> [String: Any] {
        var config: [String: Any] = [
            "proxy-groups": groups ?? [
                ["name": "Proxy", "type": "select", "proxies": ["Node-1"]],
            ],
        ]
        if useRulesKey {
            config["rules"] = rules
        } else {
            config["rule"] = rules
        }
        if let findProcessMode {
            config["find-process-mode"] = findProcessMode
        }
        return config
    }

    private func mergedReserveConfig(
        rules: [String] = ["GEOIP,RU,DIRECT", "MATCH,Proxy"],
        findProcessMode: String? = nil
    ) -> [String: Any] {
        baseConfig(
            rules: rules,
            groups: [
                ["name": "Proxy", "type": "select", "proxies": ["Node-1"]],
                ["name": "RESERV / Proxy", "type": "select", "proxies": ["RESERV / Node-2"]],
                ["name": NativeRouting.mainVpnGroup, "type": "select", "proxies": ["Proxy"], "hidden": true],
                ["name": NativeRouting.reserveVpnGroup, "type": "select", "proxies": ["RESERV / Proxy"], "hidden": true],
                [
                    "name": NativeRouting.bestVpnGroup,
                    "type": "url-test",
                    "proxies": [NativeRouting.mainVpnGroup, NativeRouting.reserveVpnGroup],
                    "url": "https://www.gstatic.com/generate_204",
                    "interval": 120,
                    "timeout": 5000,
                    "tolerance": 100,
                    "expected-status": "200-299",
                    "lazy": false,
                    "hidden": true,
                ],
            ],
            findProcessMode: findProcessMode
        )
    }

    private func group(named name: String, in config: [String: Any]) -> [String: Any]? {
        let groups = (config["proxy-groups"] as? [[String: Any]]) ?? (config["proxy-groups"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        return groups.first { ($0["name"] as? String) == name }
    }

    private func rules(in config: [String: Any]) -> [String] {
        (config["rule"] as? [String]) ?? []
    }

    // MARK: - Priority & Normalization

    func testPriorityOrderAndRulesKeyNormalization() throws {
        let input = baseConfig(
            rules: ["DOMAIN-SUFFIX,ru,DIRECT", "MATCH,Proxy"],
            useRulesKey: true,
            findProcessMode: "off"
        )
        let output = try NativeRouting.compose(
            configuration: input,
            siteRules: [
                ["domain": "example.com", "route": "vpn"],
                ["domain": "sub.example.com", "route": "direct"],
            ],
            appRules: [
                ["app": "codex*", "route": "vpn"],
                ["app": "codex-cli*", "route": "direct"],
                ["app": "/Applications/Telegram.app", "route": "vpn"],
                ["app": "/usr/bin/curl", "route": "block"],
                ["app": "bad,app", "route": "vpn"],
            ],
            onlyListed: false,
            zapretAvailable: true,
            zapretRunning: true,
            automatic: true,
            manualRoutes: [:],
            dependencies: [
                "example.com": [
                    "hosts": ["cdn.example.net", "router.local", "1.2.3.4", "cdn.discord.com"],
                ],
            ]
        )

        XCTAssertNil(output["rules"])
        XCTAssertEqual(output["find-process-mode"] as? String, "strict")

        let r = rules(in: output)
        let subIdx = try XCTUnwrap(r.firstIndex(of: "DOMAIN-SUFFIX,sub.example.com,DIRECT"))
        let siteIdx = try XCTUnwrap(r.firstIndex(of: "DOMAIN-SUFFIX,example.com,Proxy"))
        let ytIdx = try XCTUnwrap(r.firstIndex(of: "DOMAIN-SUFFIX,youtube.com,Zapret YouTube"))
        let voiceIdx = try XCTUnwrap(r.firstIndex(of: "AND,((NETWORK,UDP),(DST-PORT,50000-50100)),Zapret Discord"))
        let bundleIdx = try XCTUnwrap(r.firstIndex(of: "PROCESS-PATH-WILDCARD,/Applications/Telegram.app/*,Proxy"))
        let curlIdx = try XCTUnwrap(r.firstIndex(of: "PROCESS-PATH,/usr/bin/curl,REJECT"))
        let longWildIdx = try XCTUnwrap(r.firstIndex(of: "PROCESS-NAME-WILDCARD,codex-cli*,DIRECT"))
        let shortWildIdx = try XCTUnwrap(r.firstIndex(of: "PROCESS-NAME-WILDCARD,codex*,Proxy"))
        let depIdx = try XCTUnwrap(r.firstIndex(of: "DOMAIN,cdn.example.net,Proxy"))
        let profileIdx = try XCTUnwrap(r.firstIndex(of: "DOMAIN-SUFFIX,ru,DIRECT"))
        let matchIdx = try XCTUnwrap(r.firstIndex(of: "MATCH,Proxy"))

        XCTAssertLessThan(subIdx, siteIdx)
        XCTAssertLessThan(siteIdx, ytIdx)
        XCTAssertLessThan(ytIdx, voiceIdx)
        XCTAssertLessThan(voiceIdx, bundleIdx)
        XCTAssertLessThan(bundleIdx, curlIdx)
        XCTAssertLessThan(curlIdx, longWildIdx)
        XCTAssertLessThan(longWildIdx, shortWildIdx)
        XCTAssertLessThan(shortWildIdx, depIdx)
        XCTAssertLessThan(depIdx, profileIdx)
        XCTAssertLessThan(profileIdx, matchIdx)

        XCTAssertFalse(r.contains { $0.contains("bad,app") })
        XCTAssertFalse(r.contains { $0.contains("router.local") })
        XCTAssertFalse(r.contains { $0.contains("1.2.3.4") })
        XCTAssertFalse(r.contains { $0.contains("DOMAIN,cdn.discord.com") })
    }

    // MARK: - Built-in Services, Fallback & Reserve

    func testAutomaticFallbackWithReserveUsesServiceChecksAndCommittedParameters() throws {
        let output = try NativeRouting.compose(
            configuration: mergedReserveConfig(),
            siteRules: [],
            appRules: [],
            onlyListed: false,
            zapretAvailable: true,
            zapretRunning: true,
            automatic: true,
            manualRoutes: [:]
        )

        let ytFallback = try XCTUnwrap(group(named: "Zapret YouTube", in: output))
        XCTAssertEqual(ytFallback["type"] as? String, "fallback")
        XCTAssertEqual(ytFallback["proxies"] as? [String], ["DIRECT", "BEST VPN / YouTube"])
        XCTAssertEqual(ytFallback["url"] as? String, "https://www.youtube.com/generate_204")
        XCTAssertEqual(ytFallback["interval"] as? Int, 300)
        XCTAssertEqual(ytFallback["timeout"] as? Int, 3000)
        XCTAssertEqual(ytFallback["lazy"] as? Bool, false)

        let dcFallback = try XCTUnwrap(group(named: "Zapret Discord", in: output))
        XCTAssertEqual(dcFallback["proxies"] as? [String], ["DIRECT", "BEST VPN / Discord"])
        XCTAssertEqual(dcFallback["url"] as? String, "https://discord.com/api/v9/gateway")

        let ytBest = try XCTUnwrap(group(named: "BEST VPN / YouTube", in: output))
        XCTAssertEqual(ytBest["type"] as? String, "url-test")
        XCTAssertEqual(ytBest["proxies"] as? [String], [NativeRouting.mainVpnGroup, NativeRouting.reserveVpnGroup])
        XCTAssertEqual(ytBest["url"] as? String, "https://www.youtube.com/generate_204")
        XCTAssertEqual(ytBest["interval"] as? Int, 120)
        XCTAssertEqual(ytBest["timeout"] as? Int, 5000)
        XCTAssertEqual(ytBest["tolerance"] as? Int, 100)
        XCTAssertEqual(ytBest["expected-status"] as? String, "200-399")
        XCTAssertEqual(ytBest["lazy"] as? Bool, false)
        XCTAssertEqual(ytBest["hidden"] as? Bool, true)

        let dcBest = try XCTUnwrap(group(named: "BEST VPN / Discord", in: output))
        XCTAssertEqual(dcBest["url"] as? String, "https://discord.com/api/v9/gateway")
        XCTAssertEqual(dcBest["expected-status"] as? String, "200-399")

        let r = rules(in: output)
        XCTAssertTrue(r.contains("DOMAIN-SUFFIX,googlevideo.com,Zapret YouTube"))
        XCTAssertTrue(r.contains("DOMAIN,yt3.googleusercontent.com,Zapret YouTube"))
        XCTAssertTrue(r.contains("DOMAIN,discord-attachments-uploads-prd.storage.googleapis.com,Zapret Discord"))
        XCTAssertTrue(r.contains("AND,((NETWORK,UDP),(DST-PORT,50000-50100)),Zapret Discord"))
        XCTAssertTrue(r.contains("AND,((NETWORK,UDP),(DST-PORT,19294-19344)),Zapret Discord"))
    }

    func testManualServiceRoutesAndStoppedZapret() throws {
        let running = try NativeRouting.compose(
            configuration: baseConfig(),
            siteRules: [],
            appRules: [],
            onlyListed: false,
            zapretAvailable: true,
            zapretRunning: true,
            automatic: false,
            manualRoutes: ["YouTube": "ServicePath.zapret", "Discord": "vpn"]
        )
        XCTAssertNil(group(named: "Zapret YouTube", in: running))
        XCTAssertTrue(rules(in: running).contains("DOMAIN-SUFFIX,youtube.com,DIRECT"))
        XCTAssertTrue(rules(in: running).contains("DOMAIN-SUFFIX,discord.com,Proxy"))

        let stopped = try NativeRouting.compose(
            configuration: baseConfig(),
            siteRules: [],
            appRules: [],
            onlyListed: false,
            zapretAvailable: true,
            zapretRunning: false,
            automatic: false,
            manualRoutes: ["YouTube": "zapret"]
        )
        XCTAssertTrue(rules(in: stopped).contains("DOMAIN-SUFFIX,youtube.com,Proxy"))
        XCTAssertTrue(rules(in: stopped).contains("DOMAIN-SUFFIX,discord.com,Proxy"))
    }

    // MARK: - Explicit Site Overrides Over Service Presets

    func testServiceExpansionAndIndividualHostOverride() throws {
        let output = try NativeRouting.compose(
            configuration: baseConfig(),
            siteRules: [
                ["domain": "youtube.com", "route": "direct"],
                ["domain": "googlevideo.com", "route": "vpn"],
                ["domain": "yt3.googleusercontent.com", "route": "block"],
            ],
            appRules: [],
            onlyListed: false,
            zapretAvailable: true,
            zapretRunning: true,
            automatic: true,
            manualRoutes: [:]
        )

        let r = rules(in: output)
        let siteSlice = Array(r.prefix(16))
        XCTAssertTrue(siteSlice.contains("DOMAIN-SUFFIX,youtube.com,DIRECT"))
        XCTAssertTrue(siteSlice.contains("DOMAIN-SUFFIX,googlevideo.com,Proxy"))
        XCTAssertTrue(siteSlice.contains("DOMAIN-SUFFIX,yt3.googleusercontent.com,REJECT"))
        XCTAssertFalse(siteSlice.contains("DOMAIN,yt3.googleusercontent.com,DIRECT"))
    }

    // MARK: - Reserve Disabled vs Enabled Semantics

    func testDisabledReserveRejectsExplicitReserveAndFallsBackBestToMain() throws {
        let output = try NativeRouting.compose(
            configuration: baseConfig(),
            siteRules: [
                ["domain": "res.example.com", "route": "reserve"],
                ["domain": "best.example.com", "route": "best"],
                ["domain": "main.example.com", "route": "vpn"],
            ],
            appRules: [
                ["app": "resapp", "route": "reserve"],
                ["app": "bestapp", "route": "best"],
            ],
            onlyListed: false,
            zapretAvailable: false,
            zapretRunning: false,
            automatic: true,
            manualRoutes: [:],
            dependencies: [
                "res.example.com": ["hosts": ["shared.cdn.net", "res-only.cdn.net"]],
                "best.example.com": ["hosts": ["shared.cdn.net"]],
                "main.example.com": ["hosts": ["shared.cdn.net"]],
            ]
        )

        let r = rules(in: output)
        XCTAssertTrue(r.contains("DOMAIN-SUFFIX,res.example.com,REJECT"))
        XCTAssertTrue(r.contains("DOMAIN-SUFFIX,best.example.com,Proxy"))
        XCTAssertTrue(r.contains("PROCESS-NAME,resapp,REJECT"))
        XCTAssertTrue(r.contains("PROCESS-NAME,bestapp,Proxy"))
        XCTAssertNil(group(named: "BEST VPN / best.example.com", in: output))

        // Disabled reserve site must not emit or conflict dependencies; best == vpn when reserve disabled
        XCTAssertFalse(r.contains { $0.contains("res-only.cdn.net") })
        XCTAssertEqual(r.filter { $0.hasPrefix("DOMAIN,shared.cdn.net,") }, ["DOMAIN,shared.cdn.net,Proxy", "DOMAIN,shared.cdn.net,REJECT"])
    }

    func testEnabledReserveRoutesBestSiteWithSanitizedHealthUrlAndConflictsAcrossBestSites() throws {
        let output = try NativeRouting.compose(
            configuration: mergedReserveConfig(),
            siteRules: [
                ["domain": "a.example.com", "route": "best"],
                ["domain": "b.example.com", "route": "best"],
                ["domain": "r.example.com", "route": "reserve"],
            ],
            appRules: [
                ["app": "bestapp", "route": "best"],
                ["app": "resapp", "route": "reserve"],
            ],
            onlyListed: false,
            zapretAvailable: false,
            zapretRunning: false,
            automatic: true,
            manualRoutes: [:],
            dependencies: [
                "a.example.com": [
                    "hosts": ["shared.cdn.net", "a-only.cdn.net"],
                    "healthUrl": "HTTPS://a-only.cdn.net:443/ping?token=secret#frag",
                ],
                "b.example.com": [
                    "hosts": ["shared.cdn.net"],
                    "healthUrl": "https://unrelated.evil.com/ping",
                ],
            ]
        )

        let aBest = try XCTUnwrap(group(named: "BEST VPN / a.example.com", in: output))
        XCTAssertEqual(aBest["url"] as? String, "https://a-only.cdn.net/ping")
        XCTAssertEqual(aBest["expected-status"] as? String, "200-399")

        let bBest = try XCTUnwrap(group(named: "BEST VPN / b.example.com", in: output))
        XCTAssertEqual(bBest["url"] as? String, "https://b.example.com/")

        let r = rules(in: output)
        XCTAssertTrue(r.contains("DOMAIN-SUFFIX,r.example.com,\(NativeRouting.reserveVpnGroup)"))
        XCTAssertTrue(r.contains("PROCESS-NAME,bestapp,\(NativeRouting.bestVpnGroup)"))
        XCTAssertTrue(r.contains("PROCESS-NAME,resapp,\(NativeRouting.reserveVpnGroup)"))
        XCTAssertTrue(r.contains("DOMAIN,a-only.cdn.net,BEST VPN / a.example.com"))
        // Shared dependency across VPN-routed sites stays inside BEST VPN instead of leaking to DIRECT.
        XCTAssertEqual(
            r.filter { $0.hasPrefix("DOMAIN,shared.cdn.net,") },
            ["DOMAIN,shared.cdn.net,\(NativeRouting.bestVpnGroup)", "DOMAIN,shared.cdn.net,REJECT"]
        )
    }

    func testConflictingVPNDependenciesStayInVPNWhileDirectConflictRemainsUnresolved() throws {
        let deps: [String: Any] = [
            "google.ai": ["hosts": ["shared.google.test", "mixed.direct.test"]],
            "www.reddit.com": ["hosts": ["shared.google.test"]],
            "local.ru": ["hosts": ["mixed.direct.test"]],
        ]
        let sites: [[String: Any]] = [
            ["domain": "google.ai", "route": "reserve"],
            ["domain": "www.reddit.com", "route": "vpn"],
            ["domain": "local.ru", "route": "direct"],
        ]

        let output = try NativeRouting.compose(
            configuration: mergedReserveConfig(),
            siteRules: sites,
            appRules: [],
            onlyListed: true,
            zapretAvailable: false,
            zapretRunning: false,
            automatic: false,
            manualRoutes: [:],
            dependencies: deps
        )
        let r = rules(in: output)
        XCTAssertEqual(
            r.filter { $0.hasPrefix("DOMAIN,shared.google.test,") },
            ["DOMAIN,shared.google.test,\(NativeRouting.bestVpnGroup)", "DOMAIN,shared.google.test,REJECT"]
        )
        XCTAssertFalse(r.contains { $0.contains("mixed.direct.test") })

        let ctrl = try NativeRouting.controllerSettings(siteRules: sites, dependencies: deps, reserveEnabled: true)
        let ctrlSites = try XCTUnwrap(ctrl["sites"] as? [[String: Any]])
        XCTAssertTrue(ctrlSites.contains { ($0["host"] as? String) == "shared.google.test" && ($0["route"] as? String) == "vpn" })
        XCTAssertFalse(ctrlSites.contains { ($0["host"] as? String) == "mixed.direct.test" })
    }

    func testProxyServersExtractsUniqueExternalHosts() {
        let config: [String: Any] = [
            "proxies": [
                ["name": "n1", "type": "vless", "server": "Edge1.Example.org"],
                ["name": "n2", "type": "vless", "server": "edge1.example.org"],
                ["name": "n3", "type": "vless", "server": "203.0.113.10"],
                ["name": "local", "type": "http", "server": "127.0.0.1"],
                ["name": "direct", "type": "direct", "server": "ignored.example.org"],
            ]
        ]
        XCTAssertEqual(NativeRouting.proxyServers(from: config), ["edge1.example.org", "203.0.113.10"])
    }

    func testRuleMatcherEvaluatesDomainsProcessesAndModes() {
        let rules = [
            "DOMAIN-SUFFIX,daily-cloudcode-pa.googleapis.com,VPN (RESERV)",
            "DOMAIN,exact.example.org,Proxy",
            "PROCESS-NAME,agy,VPN (RESERV)",
            "PROCESS-NAME-WILDCARD,codex*,BEST VPN",
            "MATCH,DIRECT",
        ]
        XCTAssertEqual(
            NativeRouting.matchRule(query: "https://daily-cloudcode-pa.googleapis.com/v1", in: rules),
            .init(ruleType: "DOMAIN-SUFFIX", pattern: "daily-cloudcode-pa.googleapis.com", target: "VPN (RESERV)")
        )
        XCTAssertEqual(
            NativeRouting.matchRule(query: "exact.example.org", in: rules)?.target,
            "Proxy"
        )
        XCTAssertEqual(
            NativeRouting.matchRule(query: "agy", in: rules)?.target,
            "VPN (RESERV)"
        )
        XCTAssertEqual(
            NativeRouting.matchRule(query: "codex-code-mode-host", in: rules)?.target,
            "BEST VPN"
        )
        XCTAssertEqual(
            NativeRouting.matchRule(query: "gosuslugi.ru", in: rules)?.target,
            "DIRECT"
        )
        XCTAssertEqual(
            NativeRouting.matchRule(query: "gosuslugi.ru", in: rules, mode: "global")?.target,
            "GLOBAL"
        )
        XCTAssertEqual(
            NativeRouting.matchRule(query: "agy", in: rules, mode: "direct")?.target,
            "DIRECT"
        )
    }

    func testBestAppsCanShareOneSiteProbeWithoutChangingOtherRoutes() throws {
        let output = try NativeRouting.compose(
            configuration: mergedReserveConfig(),
            siteRules: [["domain": "api.example.org", "route": "best"], ["domain": "example.org", "route": "best"]],
            appRules: [
                ["app": "client", "route": "best"], ["app": "helper", "route": "best"],
                ["app": "other", "route": "best"], ["app": "fixed", "route": "reserve"],
            ],
            onlyListed: true, zapretAvailable: false, zapretRunning: false, automatic: false, manualRoutes: [:],
            dependencies: [
                "api.example.org": ["bestApps": ["client", "helper", "fixed"], "healthInterval": 15],
                "example.org": ["healthInterval": -1],
            ]
        )
        let target = "BEST VPN / api.example.org"
        let groups = try XCTUnwrap(output["proxy-groups"] as? [[String: Any]])
        XCTAssertEqual(groups.filter { $0["name"] as? String == target }.count, 1)
        let probe = try XCTUnwrap(group(named: target, in: output))
        XCTAssertEqual(probe["url"] as? String, "https://api.example.org/")
        XCTAssertEqual(probe["interval"] as? Int, 15)
        XCTAssertEqual(probe["lazy"] as? Bool, false)
        XCTAssertEqual(probe["proxies"] as? [String], ["VPN (MAIN)", "VPN (RESERV)"])
        let routes = rules(in: output)
        for match in ["DOMAIN-SUFFIX,api.example.org", "PROCESS-NAME,client", "PROCESS-NAME,helper"] {
            XCTAssertTrue(routes.contains("\(match),\(target)"), match)
        }
        XCTAssertTrue(routes.contains("PROCESS-NAME,other,BEST VPN"))
        XCTAssertTrue(routes.contains("PROCESS-NAME,fixed,VPN (RESERV)"))
        XCTAssertEqual(group(named: "BEST VPN / example.org", in: output)?["interval"] as? Int, 120)
    }

    // MARK: - Duplicate Groups, Old Route Forms & onlyListed

    func testDuplicateFallbackGroupThrowsWhileSameCallDeduplicates() throws {
        let colliding = baseConfig(groups: [
            ["name": "Proxy", "type": "select", "proxies": ["Node-1"]],
            ["name": "Zapret YouTube", "type": "select", "proxies": ["Proxy"]],
        ])
        XCTAssertThrowsError(
            try NativeRouting.compose(
                configuration: colliding,
                siteRules: [],
                appRules: [],
                onlyListed: false,
                zapretAvailable: true,
                zapretRunning: true,
                automatic: true,
                manualRoutes: [:]
            )
        ) { error in
            XCTAssertEqual(error as? NativeRoutingError, .duplicateGroupName("Zapret YouTube"))
        }

        let dedup = try NativeRouting.compose(
            configuration: baseConfig(),
            siteRules: [
                ["domain": "youtube.com", "route": "zapret"],
                ["domain": "youtu.be", "route": "zapret"],
            ],
            appRules: [],
            onlyListed: false,
            zapretAvailable: true,
            zapretRunning: false,
            automatic: false,
            manualRoutes: [:]
        )
        let groups = (dedup["proxy-groups"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        XCTAssertEqual(groups.filter { ($0["name"] as? String) == "Zapret YouTube" }.count, 1)
    }

    func testOldSavedRouteFormsAndOnlyListed() throws {
        let output = try NativeRouting.compose(
            configuration: mergedReserveConfig(),
            siteRules: [
                ["domain": "https://One.Example.com/path", "route": "SiteRoute.vpn"],
                ["domain": "two.example.com", "route": "VPN (RESERV)"],
                ["domain": "three.example.com", "route": "BEST VPN"],
                ["domain": "four.example.com", "route": "Zapret → VPN"],
                ["domain": "five.example.com", "route": "BLOCK"],
            ],
            appRules: [
                ["app": "app1", "route": "AppRoute.direct"],
                ["app": "app2", "route": "VPN (MAIN)"],
                ["app": "app3", "route": "legacy-unknown-defaults-to-vpn"],
            ],
            onlyListed: true,
            zapretAvailable: true,
            zapretRunning: true,
            automatic: false,
            manualRoutes: [:]
        )

        let r = rules(in: output)
        XCTAssertTrue(r.contains("DOMAIN-SUFFIX,one.example.com,Proxy"))
        XCTAssertTrue(r.contains("DOMAIN-SUFFIX,two.example.com,\(NativeRouting.reserveVpnGroup)"))
        XCTAssertTrue(r.contains("DOMAIN-SUFFIX,three.example.com,BEST VPN / three.example.com"))
        XCTAssertTrue(r.contains("DOMAIN-SUFFIX,four.example.com,Zapret four.example.com"))
        XCTAssertTrue(r.contains("DOMAIN-SUFFIX,five.example.com,REJECT"))
        XCTAssertTrue(r.contains("PROCESS-NAME,app1,DIRECT"))
        XCTAssertTrue(r.contains("PROCESS-NAME,app2,Proxy"))
        XCTAssertTrue(r.contains("PROCESS-NAME,app3,Proxy"))
        XCTAssertEqual(r.last, "MATCH,DIRECT")
        XCTAssertFalse(r.contains("GEOIP,RU,DIRECT"))

        let customFallback = try XCTUnwrap(group(named: "Zapret four.example.com", in: output))
        XCTAssertEqual(customFallback["proxies"] as? [String], ["DIRECT", "Proxy"])
        XCTAssertEqual(customFallback["url"] as? String, "https://four.example.com/")
    }

    // MARK: - GLOBAL, DIRECT & Truly Absent VPN Semantics

    func testGlobalAndDirectFallbackSelectorSemantics() throws {
        let globalConfig = baseConfig(rules: ["MATCH,GLOBAL"], groups: [])
        let globalOut = try NativeRouting.compose(
            configuration: globalConfig,
            siteRules: [["domain": "example.com", "route": "vpn"]],
            appRules: [["app": "curl", "route": "vpn"]],
            onlyListed: false,
            zapretAvailable: false,
            zapretRunning: false,
            automatic: false,
            manualRoutes: [:]
        )
        XCTAssertTrue(rules(in: globalOut).contains("DOMAIN-SUFFIX,example.com,GLOBAL"))
        XCTAssertTrue(rules(in: globalOut).contains("PROCESS-NAME,curl,GLOBAL"))

        let directMatchWithSelector = baseConfig(
            rules: ["MATCH,DIRECT"],
            groups: [
                ["name": "Auto", "type": "url-test", "proxies": ["Node-1"]],
                ["name": "MySelector", "type": "select", "proxies": ["Node-1"]],
            ]
        )
        let selectorOut = try NativeRouting.compose(
            configuration: directMatchWithSelector,
            siteRules: [["domain": "example.com", "route": "vpn"]],
            appRules: [],
            onlyListed: false,
            zapretAvailable: false,
            zapretRunning: false,
            automatic: false,
            manualRoutes: [:]
        )
        XCTAssertTrue(rules(in: selectorOut).contains("DOMAIN-SUFFIX,example.com,MySelector"))
    }

    func testTrulyAbsentVpnDoesNotAccidentallyRouteDirect() throws {
        let noVpnConfig = baseConfig(
            rules: ["MATCH,DIRECT"],
            groups: [["name": "AutoOnly", "type": "url-test", "proxies": ["Node-1"]]]
        )

        for route in ["vpn", "reserve", "best", "zapret"] {
            XCTAssertThrowsError(
                try NativeRouting.compose(
                    configuration: noVpnConfig,
                    siteRules: [["domain": "example.com", "route": route]],
                    appRules: [],
                    onlyListed: false,
                    zapretAvailable: true,
                    zapretRunning: true,
                    automatic: true,
                    manualRoutes: [:]
                )
            ) { error in
                XCTAssertEqual(error as? NativeRoutingError, .missingVpnTarget(domain: "example.com"))
            }
        }

        let directAndBlockOut = try NativeRouting.compose(
            configuration: noVpnConfig,
            siteRules: [
                ["domain": "ok.example.com", "route": "direct"],
                ["domain": "no.example.com", "route": "block"],
            ],
            appRules: [
                ["app": "vpn-app", "route": "vpn"],
                ["app": "reserve-app", "route": "reserve"],
                ["app": "best-app", "route": "best"],
                ["app": "direct-app", "route": "direct"],
                ["app": "block-app", "route": "block"],
            ],
            onlyListed: false,
            zapretAvailable: true,
            zapretRunning: true,
            automatic: true,
            manualRoutes: ["YouTube": "zapret"]
        )

        let r = rules(in: directAndBlockOut)
        XCTAssertEqual(
            r,
            [
                "DOMAIN-SUFFIX,no.example.com,REJECT",
                "DOMAIN-SUFFIX,ok.example.com,DIRECT",
                "PROCESS-NAME,vpn-app,REJECT",
                "PROCESS-NAME,reserve-app,REJECT",
                "PROCESS-NAME,best-app,REJECT",
                "PROCESS-NAME,direct-app,DIRECT",
                "PROCESS-NAME,block-app,REJECT",
                "MATCH,DIRECT",
            ]
        )
    }

    func testVPNRuleCannotFallThroughToDirectWhenAdapterSkipsUDP() throws {
        let output = try NativeRouting.compose(
            configuration: mergedReserveConfig(),
            siteRules: [["domain": "api.example", "route": "reserve"], ["domain": "best.example", "route": "best"],
                        ["domain": "local.example", "route": "direct"]],
            appRules: [["app": "agy", "route": "reserve"], ["app": "tool", "route": "vpn"]],
            onlyListed: true, zapretAvailable: true, zapretRunning: true, automatic: false,
            manualRoutes: ["YouTube": "vpn", "Discord": "zapret"]
        )
        let list = rules(in: output)
        for (payload, target) in [
            ("DOMAIN-SUFFIX,api.example", "VPN (RESERV)"), ("DOMAIN-SUFFIX,best.example", "BEST VPN / best.example"),
            ("DOMAIN-SUFFIX,youtube.com", "BEST VPN / YouTube"), ("PROCESS-NAME,agy", "VPN (RESERV)"),
            ("PROCESS-NAME,tool", "Proxy")
        ] {
            let index = try XCTUnwrap(list.firstIndex(of: "\(payload),\(target)"))
            XCTAssertEqual(list[index + 1], "\(payload),REJECT")
        }
        XCTAssertEqual(list.last, "MATCH,DIRECT")
        XCTAssertTrue(list.contains("DOMAIN-SUFFIX,discord.com,DIRECT"))
        XCTAssertFalse(list.contains("DOMAIN-SUFFIX,local.example,REJECT"))
        for name in ["BEST VPN / best.example", "VPN (RESERV)", "RESERV / Proxy", "Proxy"] {
            XCTAssertEqual(group(named: name, in: output)?["empty-fallback"] as? String, "REJECT")
        }
    }

    func testVPNExcludesDirectAliasesAndNestedBypassesWithoutChangingUnrelatedGroups() throws {
        var config = baseConfig(groups: [
            ["name": "Proxy", "type": "select", "proxies": ["Nested", "DIRECT"]],
            ["name": "Nested", "type": "fallback", "proxies": ["Local", "node"], "exclude-type": "SSH", "empty-fallback": "DIRECT"],
            ["name": "Other", "type": "select", "proxies": ["DIRECT"]]
        ])
        config["proxies"] = [["name": "Local", "type": "direct"]]
        func compose() throws -> [String: Any] {
            try NativeRouting.compose(configuration: config, siteRules: [["domain": "example.com", "route": "vpn"]],
                                      appRules: [], onlyListed: true, zapretAvailable: false,
                                      zapretRunning: false, automatic: false, manualRoutes: [:])
        }
        let protected = try compose()
        XCTAssertEqual(group(named: "Nested", in: protected)?["exclude-type"] as? String, "SSH|Direct|Compatible|Pass|PassRule|Rematch")
        XCTAssertEqual(group(named: "Nested", in: protected)?["empty-fallback"] as? String, "REJECT")
        XCTAssertNil(group(named: "Other", in: protected)?["exclude-type"])
        for target in ["Local", "PASS", "COMPATIBLE"] {
            config["rule"] = ["MATCH,\(target)"]
            XCTAssertEqual(try rules(in: compose()), ["DOMAIN-SUFFIX,example.com,REJECT", "MATCH,DIRECT"])
        }
    }

    func testZapretUnavailableThrowsForExplicitZapretSite() {
        XCTAssertThrowsError(
            try NativeRouting.compose(
                configuration: baseConfig(),
                siteRules: [["domain": "example.com", "route": "zapret"]],
                appRules: [],
                onlyListed: false,
                zapretAvailable: false,
                zapretRunning: false,
                automatic: false,
                manualRoutes: [:]
            )
        ) { error in
            XCTAssertEqual(error as? NativeRoutingError, .zapretUnavailable(domain: "example.com"))
        }
    }

    // MARK: - Controller Settings & Routing Selections

    func testControllerSettingsMatchesZapretSiteSettings() throws {
        let settings = try NativeRouting.controllerSettings(
            siteRules: [
                ["domain": "discord.com", "route": "vpn"],
                ["domain": "custom.example.com", "route": "zapret"],
                ["domain": "res.example.com", "route": "reserve"],
                ["domain": "best.example.com", "route": "best"],
            ],
            dependencies: [
                "custom.example.com": ["hosts": ["cdn.custom.net", "discord.media", "shared.net"]],
                "res.example.com": ["hosts": ["res-dep.net", "shared.net"]],
                "best.example.com": ["hosts": ["best-dep.net"]],
            ],
            reserveEnabled: false
        )

        let sites = try XCTUnwrap(settings["sites"] as? [[String: Any]])
        XCTAssertTrue(sites.contains { ($0["host"] as? String) == "discord.com" && ($0["exact"] as? Bool) == false && ($0["route"] as? String) == "vpn" })
        XCTAssertTrue(sites.contains { ($0["host"] as? String) == "discord-attachments-uploads-prd.storage.googleapis.com" && ($0["exact"] as? Bool) == true && ($0["route"] as? String) == "vpn" })
        XCTAssertTrue(sites.contains { ($0["host"] as? String) == "res.example.com" && ($0["route"] as? String) == "vpn" })
        XCTAssertTrue(sites.contains { ($0["host"] as? String) == "best.example.com" && ($0["route"] as? String) == "vpn" })
        XCTAssertTrue(sites.contains { ($0["host"] as? String) == "cdn.custom.net" && ($0["exact"] as? Bool) == true && ($0["route"] as? String) == "zapret" })
        XCTAssertTrue(sites.contains { ($0["host"] as? String) == "shared.net" && ($0["route"] as? String) == "zapret" })
        XCTAssertTrue(sites.contains { ($0["host"] as? String) == "best-dep.net" && ($0["route"] as? String) == "vpn" })
        XCTAssertFalse(sites.contains { ($0["host"] as? String) == "res-dep.net" })

        let customHosts = try XCTUnwrap(settings["customHosts"] as? [String])
        XCTAssertEqual(customHosts, ["custom.example.com", "cdn.custom.net", "shared.net"])

        let udp = try XCTUnwrap(settings["udpBypassPorts"] as? [[String: Int]])
        XCTAssertEqual(
            udp,
            [
                ["first": 50000, "last": 50100],
                ["first": 19294, "last": 19344],
            ]
        )
    }

    func testControllerSettingsOmitsUdpBypassWhenDiscordUsesZapret() throws {
        let settings = try NativeRouting.controllerSettings(
            siteRules: [["domain": "discord.com", "route": "zapret"]],
            dependencies: [:],
            reserveEnabled: true
        )
        let udp = try XCTUnwrap(settings["udpBypassPorts"] as? [[String: Int]])
        XCTAssertTrue(udp.isEmpty)
        let customHosts = try XCTUnwrap(settings["customHosts"] as? [String])
        XCTAssertTrue(customHosts.isEmpty)
    }

    func testRoutingSelectionsDropsGeneratedFallbackGroups() throws {
        let composed = try NativeRouting.compose(
            configuration: baseConfig(),
            siteRules: [["domain": "example.com", "route": "zapret"]],
            appRules: [],
            onlyListed: false,
            zapretAvailable: true,
            zapretRunning: true,
            automatic: true,
            manualRoutes: [:]
        )
        let filtered = try NativeRouting.routingSelections(
            configuration: composed,
            saved: [
                "Proxy": "Node-1",
                "Zapret YouTube": "DIRECT",
                "Zapret example.com": "Proxy",
            ],
            siteRules: [["domain": "example.com", "route": "zapret"]]
        )
        XCTAssertEqual(filtered, ["Proxy": "Node-1"])
    }

    func testDomainValidationRejectsInvalidInputs() {
        XCTAssertEqual(try? NativeRouting.normalizeSiteDomain("https://Sub.Example.COM./path?a=1"), "sub.example.com")
        XCTAssertThrowsError(try NativeRouting.normalizeSiteDomain("192.168.1.1"))
        XCTAssertThrowsError(try NativeRouting.normalizeSiteDomain("localhost"))
        XCTAssertThrowsError(try NativeRouting.normalizeSiteDomain("ftp://example.com"))
        XCTAssertThrowsError(try NativeRouting.normalizeSiteDomain("https://user:pass@example.com"))
        XCTAssertThrowsError(try NativeRouting.normalizeSiteDomain("example.com,DIRECT"))
    }

    func testBlockAdsRulePlacementAndDefaultOff() throws {
        let withAdBlock = try NativeRouting.compose(
            configuration: mergedReserveConfig(),
            siteRules: [
                ["domain": "allow-ads.example.com", "route": "direct"],
            ],
            appRules: [
                ["app": "/Applications/Watched.app", "route": "reserve"],
            ],
            onlyListed: false,
            zapretAvailable: true,
            zapretRunning: true,
            automatic: true,
            manualRoutes: [:],
            dependencies: [
                "allow-ads.example.com": ["hosts": ["dep.example.com"]],
            ],
            blockAds: true
        )
        let r = rules(in: withAdBlock)
        let siteIdx = try XCTUnwrap(r.firstIndex(of: "DOMAIN-SUFFIX,allow-ads.example.com,DIRECT"))
        let ytIdx = try XCTUnwrap(r.firstIndex(of: "DOMAIN-SUFFIX,youtube.com,Zapret YouTube"))
        let adBlockIdx = try XCTUnwrap(r.firstIndex(of: "GEOSITE,category-ads-all,REJECT"))
        let appIdx = try XCTUnwrap(r.firstIndex(of: "PROCESS-PATH-WILDCARD,/Applications/Watched.app/*,\(NativeRouting.reserveVpnGroup)"))
        let depIdx = try XCTUnwrap(r.firstIndex(of: "DOMAIN,dep.example.com,DIRECT"))
        let matchIdx = try XCTUnwrap(r.firstIndex(of: "MATCH,Proxy"))

        XCTAssertLessThan(siteIdx, ytIdx)
        XCTAssertLessThan(ytIdx, adBlockIdx)
        XCTAssertLessThan(adBlockIdx, appIdx)
        XCTAssertLessThan(appIdx, depIdx)
        XCTAssertLessThan(depIdx, matchIdx)

        // Rule tester must ignore GEOSITE cleanly and still match surrounding rules.
        XCTAssertEqual(NativeRouting.matchRule(query: "allow-ads.example.com", in: r)?.target, "DIRECT")
        XCTAssertEqual(NativeRouting.matchRule(query: "/Applications/Watched.app/Contents/MacOS/Watched", in: r)?.target, NativeRouting.reserveVpnGroup)
        XCTAssertEqual(NativeRouting.matchRule(query: "other.example.org", in: r)?.target, "Proxy")

        let withoutAdBlock = try NativeRouting.compose(
            configuration: mergedReserveConfig(),
            siteRules: [["domain": "allow-ads.example.com", "route": "direct"]],
            appRules: [["app": "/Applications/Watched.app", "route": "reserve"]],
            onlyListed: false,
            zapretAvailable: false,
            zapretRunning: false,
            automatic: false,
            manualRoutes: [:]
        )
        XCTAssertFalse(rules(in: withoutAdBlock).contains("GEOSITE,category-ads-all,REJECT"))
    }
}
