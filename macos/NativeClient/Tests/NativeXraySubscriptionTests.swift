import Foundation
import XCTest
import NativeCore

final class NativeXraySubscriptionTests: XCTestCase {
    func testNonSubscriptionsFallThroughAndInvalidUTF8Throws() throws {
        for input in ["", "proxies: []\nrules: []", #"{"proxies":[]}"#, "[invalid", "[]", "[null, 1, {}]"] {
            XCTAssertNil(try NativeXraySubscription.convertIfNeeded(Data(input.utf8)), input)
        }
        XCTAssertThrowsError(try NativeXraySubscription.convertIfNeeded(Data([0xFF, 0xFE, 0x00])))
    }

    func testTrailingCommasAreRejectedOnlyOutsideJSONStrings() throws {
        let valid = #"[{"remarks":"escaped \" ,] ,}","outbounds":[{"protocol":"trojan","settings":{"servers":[{}]}}]}]"#
        XCTAssertNotNil(try NativeXraySubscription.convertIfNeeded(Data(valid.utf8)))
        let arrayComma = String(valid.dropLast()) + ",\n]"
        let objectComma = String(valid.dropLast(2)) + ",\n}]"
        XCTAssertNil(try NativeXraySubscription.convertIfNeeded(Data(arrayComma.utf8)))
        XCTAssertNil(try NativeXraySubscription.convertIfNeeded(Data(objectComma.utf8)))
    }

    func testFourFamiliesMatchDartGolden() throws {
        let input = #"""
        [{"remarks":"東京","outbounds":[
          {"protocol":"vless","settings":{"packetEncoding":"xudp","vnext":[
            {"address":"vless.example","port":443,"users":[
              {"id":"11111111-1111-4111-8111-111111111111","flow":"xtls-rprx-vision"},
              {"id":"ignored"}]}, {"address":"ignored"}]}},
          {"protocol":"vmess","settings":{"vnext":[
            {"address":"vmess.example","port":443,"users":[{"id":"22222222-2222-4222-8222-222222222222"}]}]},
            "streamSettings":{"security":"tls","network":"ws",
              "tlsSettings":{"serverName":"tls.example","allowInsecure":true,"fingerprint":"firefox","alpn":["h2","http/1.1"]},
              "wsSettings":{"path":"/socket","headers":{"Host":"ws.example","Ignored":"value"}}}},
          {"protocol":"trojan","settings":{"servers":[{"address":"trojan.example","port":443,"password":"synthetic-trojan"}]},
            "streamSettings":{"security":"tls","network":"grpc","tlsSettings":{"serverName":"sni.example","allowInsecure":1},
              "grpcSettings":{"serviceName":"rpc"}}},
          {"protocol":"shadowsocks","settings":{"servers":[{"address":"ss.example","port":8388,"method":"aes-128-gcm","password":"synthetic-ss"}]},
            "streamSettings":{"security":"none","network":"raw","rawSettings":{"header":{"type":"none"}}}}]}]
        """#
        let expected = #"""
        {"proxies":[
          {"name":"東京","type":"vless","server":"vless.example","port":443,"uuid":"11111111-1111-4111-8111-111111111111",
            "flow":"xtls-rprx-vision","packet-encoding":"xudp","udp":true},
          {"name":"東京 2","type":"vmess","server":"vmess.example","port":443,"uuid":"22222222-2222-4222-8222-222222222222",
            "alterId":0,"cipher":"auto","udp":true,"tls":true,"servername":"tls.example","skip-cert-verify":true,
            "client-fingerprint":"firefox","alpn":["h2","http/1.1"],"network":"ws","ws-opts":{"path":"/socket","headers":{"Host":"ws.example"}}},
          {"name":"東京 3","type":"trojan","server":"trojan.example","port":443,"password":"synthetic-trojan","udp":true,
            "sni":"sni.example","network":"grpc","grpc-opts":{"grpc-service-name":"rpc"}},
          {"name":"東京 4","type":"ss","server":"ss.example","port":8388,"cipher":"aes-128-gcm","password":"synthetic-ss","udp":true}],
        "proxy-groups":[{"name":"Proxy","type":"select","proxies":["東京","東京 2","東京 3","東京 4"]}],"rules":["MATCH,Proxy"]}
        """#
        try assertGolden("\u{FEFF}\n\t" + input, expected)
    }

    func testRealityAndBothXHTTPNamesMatchDartGolden() throws {
        let input = #"""
        [{"remarks":"XHTTP","outbounds":[
          {"protocol":"vless","settings":{"vnext":[{"address":"xhttp.example","port":443,"users":[{"id":"11111111-1111-4111-8111-111111111111"}]}]},
            "streamSettings":{"security":"reality","realitySettings":{"serverName":"reality.example","publicKey":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","shortId":"abcd","fingerprint":""},
              "network":"xhttp","xhttpSettings":{"path":"/x","host":null,"noGRPCHeader":false,"xPaddingBytes":{"from":12,"to":34},
                "extra":{"path":"/ignored","host":"host.example","mode":"packet-up","noGRPCHeader":true,
                  "headers":{"X-Example":"value"},"xPaddingBytes":999,"scMaxEachPostBytes":"1000-2000","scMinPostsIntervalMs":25,
                  "xmux":{"maxConcurrency":{"from":2},"maxConnections":0,"cMaxReuseTimes":"3-4","hMaxRequestTimes":5,
                    "hMaxReusableSecs":{"from":6,"to":null},"hKeepAlivePeriod":10}}}}},
          {"protocol":"vless","settings":{"vnext":[{"address":"split.example","port":80,"users":[{"id":"11111111-1111-4111-8111-111111111111"}]}]},
            "streamSettings":{"network":"splithttp","splithttpSettings":{"extra":{"noGRPCHeader":true,"xmux":{"hKeepAlivePeriod":true}}}}}]}]
        """#
        let expected = #"""
        {"proxies":[
          {"name":"XHTTP","type":"vless","server":"xhttp.example","port":443,"uuid":"11111111-1111-4111-8111-111111111111","udp":true,
            "tls":true,"servername":"reality.example","client-fingerprint":"chrome",
            "reality-opts":{"public-key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","short-id":"abcd"},"network":"xhttp",
            "xhttp-opts":{"path":"/x","host":"host.example","mode":"packet-up","headers":{"X-Example":"value"},"x-padding-bytes":"12-34",
              "sc-max-each-post-bytes":"1000-2000","sc-min-posts-interval-ms":"25","reuse-settings":{"max-concurrency":"2-2","max-connections":"0",
                "c-max-reuse-times":"3-4","h-max-request-times":"5","h-max-reusable-secs":"6-6","h-keep-alive-period":10}}},
          {"name":"XHTTP 2","type":"vless","server":"split.example","port":80,"uuid":"11111111-1111-4111-8111-111111111111","udp":true,
            "network":"xhttp","xhttp-opts":{"path":"/","no-grpc-header":true,"reuse-settings":{}}}],
        "proxy-groups":[{"name":"Proxy","type":"select","proxies":["XHTTP","XHTTP 2"]}],"rules":["MATCH,Proxy"]}
        """#
        try assertGolden(input, expected)
    }

    func testHTTPUpgradeAndWebSocketHostPrecedenceMatchDartGolden() throws {
        let input = #"""
        [{"remarks":"Streams","outbounds":[
          {"protocol":"vmess","settings":{"vnext":[{"address":"upgrade.example","port":80,"users":[{"id":"22222222-2222-4222-8222-222222222222","alterId":4,"security":"aes-128-gcm"}]}]},
            "streamSettings":{"security":"","network":"httpupgrade","httpupgradeSettings":{"host":"upgrade.example"}}},
          {"protocol":"trojan","settings":{"servers":[{"address":"ws.example","port":443,"password":"synthetic"}]},
            "streamSettings":{"network":"ws","wsSettings":{"host":"preferred.example","headers":{"Host":"ignored"}}}},
          {"protocol":"trojan","settings":{"servers":[{"address":"grpc.example","port":443,"password":"synthetic"}]},
            "streamSettings":{"network":"grpc"}}]}]
        """#
        let expected = #"""
        {"proxies":[
          {"name":"Streams","type":"vmess","server":"upgrade.example","port":80,"uuid":"22222222-2222-4222-8222-222222222222",
            "alterId":4,"cipher":"aes-128-gcm","udp":true,"network":"ws","ws-opts":{"path":"/","headers":{"Host":"upgrade.example"},"v2ray-http-upgrade":true}},
          {"name":"Streams 2","type":"trojan","server":"ws.example","port":443,"password":"synthetic","udp":true,"network":"ws",
            "ws-opts":{"path":"/","headers":{"Host":"preferred.example"}}},
          {"name":"Streams 3","type":"trojan","server":"grpc.example","port":443,"password":"synthetic","udp":true,"network":"grpc",
            "grpc-opts":{"grpc-service-name":""}}],
        "proxy-groups":[{"name":"Proxy","type":"select","proxies":["Streams","Streams 2","Streams 3"]}],"rules":["MATCH,Proxy"]}
        """#
        try assertGolden(input, expected)
    }

    func testUnsupportedOutboundsAreSkippedWithoutConsumingNames() throws {
        let input = #"""
        [false,{"remarks":"Node","outbounds":[null,
          {"protocol":"freedom","settings":{}},
          {"protocol":"vless","settings":{"vnext":[null,{"users":[{}]}]}},
          {"protocol":"vmess","settings":{"vnext":[{"users":[null,{}]}]}},
          {"protocol":"trojan","settings":{"servers":[{}]},"streamSettings":{"network":"xhttp"}},
          {"protocol":"trojan","settings":{"servers":[{}]},"streamSettings":{"network":"kcp"}},
          {"protocol":"trojan","settings":{"servers":[{}]},"streamSettings":{"network":""}},
          {"protocol":"trojan","settings":{"servers":[{}]},"streamSettings":{"security":true}},
          {"protocol":"trojan","settings":{"servers":[{}]},"streamSettings":{"security":"unsupported"}},
          {"protocol":"trojan","settings":{"servers":[{}]},"streamSettings":{"network":"tcp","tcpSettings":{"header":{"type":"http"}}}},
          {"protocol":"trojan","settings":{"servers":[{}]},"streamSettings":{"network":"raw","tcpSettings":null,"rawSettings":{"header":{"type":"http"}}}},
          {"protocol":"trojan","settings":{"servers":[{"address":"valid.example","port":443,"password":"synthetic"}]},"streamSettings":[]}]}]
        """#
        let expected = #"""
        {"proxies":[{"name":"Node","type":"trojan","server":"valid.example","port":443,"password":"synthetic","udp":true}],
        "proxy-groups":[{"name":"Proxy","type":"select","proxies":["Node"]}],"rules":["MATCH,Proxy"]}
        """#
        try assertGolden(input, expected)
        XCTAssertNil(try NativeXraySubscription.convertIfNeeded(Data(#"[{"outbounds":[{"protocol":"blackhole","settings":{}}]}]"#.utf8)))
    }

    func testSelectorAndMihomoBuiltinsCannotCollideWithNodeNames() throws {
        let names: [String?] = ["Proxy 2", nil, "Proxy", "DIRECT", "PASS-RULE", "GLOBAL", "Node", "Node 2", "Node"]
        let configs: [[String: Any]] = names.map { name in
            var config: [String: Any] = ["outbounds": [["protocol": "trojan", "settings": ["servers": [[
                "address": "test.example", "port": 443, "password": "synthetic",
            ]]]]]]
            config["remarks"] = name
            return config
        }
        let output = try XCTUnwrap(NativeXraySubscription.convertIfNeeded(JSONSerialization.data(withJSONObject: configs)))
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        let proxies = try XCTUnwrap(config["proxies"] as? [[String: Any]])
        let groups = try XCTUnwrap(config["proxy-groups"] as? [[String: Any]])
        let expected = ["Proxy 2", "Proxy 3", "Proxy 4", "DIRECT 2", "PASS-RULE 2", "GLOBAL 2", "Node", "Node 2", "Node 3"]
        XCTAssertEqual(proxies.compactMap { $0["name"] as? String }, expected)
        XCTAssertEqual(groups.first?["proxies"] as? [String], expected)
        XCTAssertEqual(config["rules"] as? [String], ["MATCH,Proxy"])
    }

    private func assertGolden(_ input: String, _ expected: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let converted = try XCTUnwrap(NativeXraySubscription.convertIfNeeded(Data(input.utf8)), file: file, line: line)
        XCTAssertFalse(String(decoding: converted, as: UTF8.self).contains(#"\/"#), file: file, line: line)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: converted) as? NSDictionary, file: file, line: line)
        let golden = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSDictionary, file: file, line: line)
        XCTAssertEqual(result, golden, file: file, line: line)
    }
}
