import Foundation
import XCTest
import NativeCore

final class NativeNetworkConfigTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/isolated fixture/Native", isDirectory: true)

    func testMissingAndNullSettingsUseLegacyDefaults() throws {
        let output = try apply(profile: #"{"dns":null}"#, patch: #"{"tun":null,"mixed-port":null}"#)

        try assertJSON(output, equals: #"""
        {
          "mode": "rule",
          "port": 0, "socks-port": 0, "redir-port": 0, "tproxy-port": 0, "mixed-port": 7895,
          "allow-lan": false, "ipv6": true, "find-process-mode": "always",
          "tcp-concurrent": true, "unified-delay": true, "keep-alive-interval": 30, "log-level": "error",
          "interface-name": "", "external-controller": "",
          "external-ui": "/isolated fixture/Native/zashboard", "external-ui-url": "",
          "tun": {
            "enable": true, "device": "CustomVPN", "dns-hijack": ["any:53"], "stack": "mixed",
            "auto-route": true, "route-address": []
          },
          "profile": {"store-selected": false},
          "geodata-loader": "memconservative",
          "geox-url": {
            "geoip": "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat",
            "mmdb": "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb",
            "asn": "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/GeoLite2-ASN.mmdb",
            "geosite": "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat"
          },
          "global-ua": null,
          "hosts": {},
          "dns": {
            "enable": true, "listen": "0.0.0.0:1053", "prefer-h3": false, "use-hosts": true,
            "use-system-hosts": true, "respect-rules": false, "ipv6": true,
            "default-nameserver": ["223.5.5.5"], "enhanced-mode": "fake-ip", "fake-ip-range": "198.18.0.1/16",
            "fake-ip-filter": ["*.lan", "localhost.ptlogin2.qq.com"],
            "nameserver-policy": {
              "www.baidu.com": "114.114.114.114",
              "+.internal.crop.com": "10.0.0.1",
              "geosite:cn": "https://doh.pub/dns-query"
            },
            "nameserver": ["https://doh.pub/dns-query", "https://dns.alidns.com/dns-query", "system://"],
            "fallback": ["tls://8.8.4.4", "tls://1.1.1.1"],
            "proxy-server-nameserver": ["https://doh.pub/dns-query"],
            "fallback-filter": {
              "geoip": true, "geoip-code": "CN", "geosite": ["gfw"], "ipcidr": ["240.0.0.0/4"],
              "domain": ["+.google.com", "+.facebook.com", "+.youtube.com"]
            }
          }
        }
        """#)
    }

    func testNetworkPrecedenceAndMacOSTunForEveryRouteMode() throws {
        let profile = #"""
        {
          "port": 8111, "socks-port": 8112, "redir-port": 8113, "tproxy-port": 8114, "mode": "direct",
          "mixed-port": 0, "allow-lan": false, "ipv6": false, "find-process-mode": "off",
          "log-level": "warning", "unified-delay": false, "tcp-concurrent": false, "keep-alive-interval": 0.9,
          "tun": {"enable": true, "stack": "system", "auto-route": false, "route-address": ["10.0.0.0/8"], "mtu": 1400}
        }
        """#
        let patch = #"""
        {
          "port": 8800, "socks-port": 8801, "redir-port": 8802, "tproxy-port": 8803, "mode": "global",
          "mixed-port": 8899, "allow-lan": true, "ipv6": true, "find-process-mode": "strict",
          "log-level": "info", "unified-delay": true, "tcp-concurrent": true, "keep-alive-interval": 17,
          "tun": {
            "enable": false, "stack": "gvisor", "device": "utun4", "dns-hijack": [],
            "auto-route": false, "route-address": ["192.0.2.0/24"]
          }
        }
        """#

        for routeMode in [nil, "config", "bypassPrivate", "future-mode"] {
            for override in [false, true] {
                let output = try apply(profile: profile, patch: patch, network: override, routeMode: routeMode)
                XCTAssertEqual(output["port"] as? Int, 8800)
                XCTAssertEqual(output["socks-port"] as? Int, 8801)
                XCTAssertEqual(output["redir-port"] as? Int, 8802)
                XCTAssertEqual(output["tproxy-port"] as? Int, 8803)
                XCTAssertEqual(output["mode"] as? String, "global")
                XCTAssertEqual(output["mixed-port"] as? Int, override ? 8899 : 0)
                XCTAssertEqual(output["keep-alive-interval"] as? Int, override ? 17 : 0)
                XCTAssertEqual(output["log-level"] as? String, override ? "info" : "warning")
                XCTAssertEqual(output["find-process-mode"] as? String, override ? "strict" : "off")
                for key in ["allow-lan", "ipv6", "unified-delay", "tcp-concurrent"] {
                    XCTAssertEqual(output[key] as? Bool, override, key)
                }

                let stack = override ? "gvisor" : "system"
                try assertJSON(section("tun", in: output), equals: """
                {
                  "enable": false, "stack": "\(stack)", "device": "utun4", "mtu": 1400,
                  "dns-hijack": [], "auto-route": true, "route-address": []
                }
                """)
            }
        }
    }

    func testEnabledProviderDNSPassesThroughUnlessOverridden() throws {
        let providerDNS = #"{"enable":true,"ipv6":false,"nameserver":["provider"],"nameserver-policy":{"example.org":["one","two"]},"direct-nameserver":["direct"]}"#
        let profile = #"{"dns":\#(providerDNS)}"#
        let patch = #"{"dns":{"nameserver":[],"nameserver-policy":{},"enhanced-mode":"redir-host"}}"#

        let kept = try apply(profile: profile, patch: patch, network: true)
        try assertJSON(section("dns", in: kept), equals: providerDNS)

        let overridden = try apply(profile: profile, patch: patch, dns: true)
        let dns = try section("dns", in: overridden)
        XCTAssertEqual(dns["ipv6"] as? Bool, true)
        XCTAssertEqual(dns["nameserver"] as? [String], [])
        XCTAssertEqual(dns["enhanced-mode"] as? String, "redir-host")
        XCTAssertEqual(dns["direct-nameserver"] as? [String], ["direct"])
        try assertJSON(section("nameserver-policy", in: dns), equals: "{}")
    }

    func testDisabledProviderDNSUsesAppListsAndAppendsSystem() throws {
        let profile = #"{"dns":{"enable":false,"fallback":["provider"],"fallback-filter":{"geoip-code":"US","future":true}}}"#
        let patch = #"""
        {
          "dns": {
            "enable": false, "nameserver": ["one", "system://"], "fallback": [],
            "proxy-server-nameserver": ["proxy"], "default-nameserver": ["bootstrap"],
            "fake-ip-filter": [],
            "nameserver-policy": {"multi": " a,,; b c ", "single": " a; ", "empty": ""},
            "fallback-filter": {"geoip": false, "geosite": [], "ipcidr": ["203.0.113.0/24"]}
          }
        }
        """#

        let output = try apply(profile: profile, patch: patch)
        let dns = try section("dns", in: output)
        XCTAssertEqual(dns["enable"] as? Bool, false)
        XCTAssertEqual(dns["nameserver"] as? [String], ["one", "system://", "system://"])
        XCTAssertEqual(dns["default-nameserver"] as? [String], ["bootstrap"])
        XCTAssertEqual(dns["proxy-server-nameserver"] as? [String], ["proxy"])
        XCTAssertEqual(dns["fallback"] as? [String], [])
        XCTAssertEqual(dns["fake-ip-filter"] as? [String], [])
        try assertJSON(section("nameserver-policy", in: dns), equals: #"{"multi":["a","b","c"],"single":" a; ","empty":""}"#)
        try assertJSON(section("fallback-filter", in: dns), equals: #"""
        {"geoip":false,"geoip-code":"CN","geosite":[],"ipcidr":["203.0.113.0/24"],
         "domain":["+.google.com","+.facebook.com","+.youtube.com"],"future":true}
        """#)
    }

    func testControllerHostsGeodataAndUnrelatedProfileFields() throws {
        let profile = #"""
        {
          "external-controller": " 127.0.0.1:9091 ", "external-ui": " custom-ui ",
          "external-ui-url": "https://example.test/ui.zip", "secret": " key ", "interface-name": "en0",
          "geox-url": {"geoip": "provider", "mmdb": null, "future": "keep"},
          "hosts": {"replace": ["old"], "provider": ["192.0.2.5"]},
          "profile": {"store-selected": true, "store-fake-ip": true},
          "sniffer": {"enable": true, "sniff": {"HTTP": {"ports":[80,"8080-8090"],"override-destination":false}}},
          "rule": ["MATCH,DIRECT"], "proxy-providers": {"p":{"type":"http","path":"provider.yaml"}},
          "rule-providers": {"r":{"type":"http","path":"rule.yaml"}}, "custom": {"nested":[1,null]}
        }
        """#
        let patch = #"""
        {
          "external-controller": "127.0.0.1:9090", "geodata-loader": "standard",
          "geox-url": {"geoip": "app", "mmdb": "app-mmdb"}, "global-ua": "Custom fixture",
          "hosts": {"replace": "192.0.2.1 ; 192.0.2.2,192.0.2.3", "single": "192.0.2.4"},
          "rule": ["MATCH,REJECT"], "custom": "ignore"
        }
        """#

        let input = try decode(profile)
        let output = try NativeNetworkConfig.apply(
            profile: input, patch: decode(patch), overrideNetworkSettings: true, overrideDNS: false,
            routeMode: nil, homeDirectory: home
        )
        XCTAssertEqual(output["external-controller"] as? String, "127.0.0.1:9091")
        XCTAssertEqual(output["external-ui"] as? String, "custom-ui")
        XCTAssertEqual(output["external-ui-url"] as? String, "https://example.test/ui.zip")
        XCTAssertEqual(output["secret"] as? String, " key ")
        XCTAssertEqual(output["interface-name"] as? String, "")
        XCTAssertEqual(output["global-ua"] as? String, "Custom fixture")
        XCTAssertEqual(output["geodata-loader"] as? String, "standard")
        let geo = try section("geox-url", in: output)
        XCTAssertEqual(geo["geoip"] as? String, "provider")
        XCTAssertEqual(geo["mmdb"] as? String, "app-mmdb")
        XCTAssertEqual(geo["future"] as? String, "keep")
        try assertJSON(section("hosts", in: output), equals: #"""
        {"replace":["192.0.2.1","192.0.2.2","192.0.2.3"],"provider":["192.0.2.5"],"single":"192.0.2.4"}
        """#)
        try assertJSON(section("profile", in: output), equals: #"{"store-selected":false,"store-fake-ip":true}"#)
        try assertJSON(section("sniffer", in: output), equals: #"""
        {"enable":true,"sniff":{"HTTP":{"ports":["80","8080-8090"],"override-destination":false}}}
        """#)
        for key in ["rule", "proxy-providers", "rule-providers", "custom"] {
            let actual = try XCTUnwrap(output[key], key)
            let expected = try XCTUnwrap(input[key], key)
            XCTAssertEqual(try json([key: actual]), try json([key: expected]), key)
        }
        try assertJSON(input, equals: profile)
    }

    func testBlankProviderControllerAndNullNetworkSettingsUseAppValues() throws {
        let output = try apply(
            profile: #"{"external-controller":"  ","external-ui":" ","external-ui-url":null,"allow-lan":null,"tun":{"stack":null}}"#,
            patch: #"{"external-controller":"127.0.0.1:9090","allow-lan":true,"tun":{"stack":"system"}}"#
        )
        XCTAssertEqual(output["external-controller"] as? String, "127.0.0.1:9090")
        XCTAssertEqual(output["external-ui"] as? String, "/isolated fixture/Native/zashboard")
        XCTAssertEqual(output["external-ui-url"] as? String, "")
        XCTAssertEqual(output["allow-lan"] as? Bool, true)
        XCTAssertEqual(try section("tun", in: output)["stack"] as? String, "system")
    }

    func testMalformedAppliedValuesFailWithoutCoercingModesOrBooleans() throws {
        for patch in [
            #"{"mode":"future-mode"}"#,
            #"{"tun":{"enable":1}}"#,
            #"{"mixed-port":true}"#,
            #"{"dns":{"fallback-filter":{"ipcidr":[1]}}}"#,
            #"{"external-controller":"open"}"#
        ] {
            XCTAssertThrowsError(try apply(patch: patch), patch)
        }
        let output = try apply(patch: #"{"find-process-mode":"future-mode"}"#)
        XCTAssertEqual(output["find-process-mode"] as? String, "always")
    }

    private func apply(
        profile: String = "{}", patch: String = "{}", network: Bool = false,
        dns: Bool = false, routeMode: String? = nil
    ) throws -> [String: Any] {
        try NativeNetworkConfig.apply(
            profile: decode(profile), patch: decode(patch), overrideNetworkSettings: network,
            overrideDNS: dns, routeMode: routeMode, homeDirectory: home
        )
    }

    private func decode(_ source: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any])
    }

    private func section(_ key: String, in value: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap(value[key] as? [String: Any], key)
    }

    private func json(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted])
    }

    private func assertJSON(
        _ actual: [String: Any], equals expected: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(
            try String(decoding: json(actual), as: UTF8.self),
            try String(decoding: json(decode(expected)), as: UTF8.self),
            file: file, line: line
        )
    }
}
