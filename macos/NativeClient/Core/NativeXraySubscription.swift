import CoreFoundation
import Foundation

public enum NativeXraySubscription {
    private typealias Object = [String: Any]

    public static func convertIfNeeded(_ data: Data) throws -> Data? {
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let trimmed = text.drop(while: { $0.isWhitespace || $0 == "\u{FEFF}" })
        guard trimmed.first == "[",
              let configs = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [Any],
              !hasTrailingComma(trimmed) else {
            return nil
        }

        let group = "Proxy"
        // Keep the selector and Mihomo's built-in names available.
        var occupied: Set<String> = [group, "DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE", "PASS", "PASS-RULE", "GLOBAL"]
        var nextSuffix: [String: Int] = [:]
        var proxies: [Object] = []
        var members: [String] = []
        for case let config as Object in configs {
            guard let outbounds = config["outbounds"] as? [Any] else { continue }
            let remarks = value(config["remarks"]).map(string) ?? group
            for case let outbound as Object in outbounds {
                guard var proxy = makeProxy(outbound) else { continue }
                var name = remarks
                if occupied.contains(name) {
                    var suffix = nextSuffix[remarks, default: 2]
                    repeat {
                        name = "\(remarks) \(suffix)"
                        suffix += 1
                    } while occupied.contains(name)
                    nextSuffix[remarks] = suffix
                }
                occupied.insert(name)
                proxy["name"] = name
                proxies.append(proxy)
                members.append(name)
            }
        }
        guard !proxies.isEmpty else { return nil }
        let configuration: Object = [
            "proxies": proxies,
            "proxy-groups": [["name": group, "type": "select", "proxies": members]],
            "rules": ["MATCH,\(group)"],
        ]
        // The core's YAML decoder rejects JSON's optional escaped slashes.
        return try JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func makeProxy(_ outbound: Object) -> Object? {
        guard let protocolName = outbound["protocol"] as? String,
              let settings = outbound["settings"] as? Object else { return nil }

        var proxy: Object = ["type": protocolName, "udp": true]
        let server: Object
        switch protocolName {
        case "vless", "vmess":
            guard let endpoint = firstObject(settings["vnext"]),
                  let user = firstObject(endpoint["users"]) else { return nil }
            server = endpoint
            proxy["uuid"] = user["id"] ?? NSNull()
            if protocolName == "vless" {
                proxy["flow"] = nonEmpty(user["flow"])
                proxy["packet-encoding"] = nonEmpty(settings["packetEncoding"])
            } else {
                proxy["alterId"] = value(user["alterId"]) ?? 0
                proxy["cipher"] = nonEmpty(user["security"]) ?? "auto"
            }
        case "trojan", "shadowsocks":
            guard let endpoint = firstObject(settings["servers"]) else { return nil }
            server = endpoint
            proxy["password"] = server["password"] ?? NSNull()
            if protocolName == "shadowsocks" {
                proxy["type"] = "ss"
                proxy["cipher"] = server["method"] ?? NSNull()
            }
        default:
            return nil
        }

        proxy["server"] = server["address"] ?? NSNull()
        proxy["port"] = server["port"] ?? NSNull()
        if let stream = outbound["streamSettings"] as? Object,
           !applyStream(stream, to: &proxy, protocolName: protocolName) { return nil }
        return proxy
    }

    private static func applyStream(_ stream: Object, to proxy: inout Object, protocolName: String) -> Bool {
        let isTrojan = protocolName == "trojan"
        let serverNameKey = isTrojan ? "sni" : "servername"
        switch (value(stream["security"]) ?? "none") as? String {
        case "none", "":
            break
        case "tls":
            let tls = stream["tlsSettings"] as? Object ?? [:]
            if !isTrojan { proxy["tls"] = true }
            proxy[serverNameKey] = nonEmpty(tls["serverName"])
            proxy["client-fingerprint"] = nonEmpty(tls["fingerprint"])
            if boolean(tls["allowInsecure"]) { proxy["skip-cert-verify"] = true }
            if let alpn = tls["alpn"] as? [Any], !alpn.isEmpty { proxy["alpn"] = alpn }
        case "reality":
            let reality = stream["realitySettings"] as? Object ?? [:]
            if !isTrojan { proxy["tls"] = true }
            proxy[serverNameKey] = nonEmpty(reality["serverName"])
            proxy["client-fingerprint"] = nonEmpty(reality["fingerprint"]) ?? "chrome"
            var options: Object = ["public-key": reality["publicKey"] ?? NSNull()]
            options["short-id"] = nonEmpty(reality["shortId"])
            proxy["reality-opts"] = options
        default:
            return false
        }

        switch (value(stream["network"]) ?? "tcp") as? String {
        case "tcp", "raw":
            let tcp = (value(stream["tcpSettings"]) ?? stream["rawSettings"]) as? Object
            let header = tcp?["header"] as? Object
            if let type = value(header?["type"]), type as? String != "none" { return false }
        case "ws":
            let ws = stream["wsSettings"] as? Object ?? [:]
            let host = value(ws["host"]) ?? (ws["headers"] as? Object)?["Host"]
            proxy["network"] = "ws"
            proxy["ws-opts"] = webSocketOptions(ws, host: host)
        case "httpupgrade":
            let upgrade = stream["httpupgradeSettings"] as? Object ?? [:]
            var options = webSocketOptions(upgrade, host: upgrade["host"])
            options["v2ray-http-upgrade"] = true
            proxy["network"] = "ws"
            proxy["ws-opts"] = options
        case "grpc":
            let grpc = stream["grpcSettings"] as? Object
            proxy["network"] = "grpc"
            proxy["grpc-opts"] = ["grpc-service-name": value(grpc?["serviceName"]) ?? ""]
        case "xhttp", "splithttp":
            guard protocolName == "vless" else { return false }
            let xhttp = (value(stream["xhttpSettings"]) ?? stream["splithttpSettings"]) as? Object ?? [:]
            proxy["network"] = "xhttp"
            proxy["xhttp-opts"] = xhttpOptions(xhttp)
        default:
            return false
        }
        return true
    }

    private static func webSocketOptions(_ transport: Object, host: Any?) -> Object {
        var options: Object = ["path": value(transport["path"]) ?? "/"]
        if let host = nonEmpty(host) { options["headers"] = ["Host": host] }
        return options
    }

    private static func xhttpOptions(_ settings: Object) -> Object {
        let extra = settings["extra"] as? Object ?? [:]
        func pick(_ key: String) -> Any? { value(settings[key]) ?? value(extra[key]) }

        var options: Object = ["path": pick("path") ?? "/"]
        options["host"] = nonEmpty(pick("host"))
        options["mode"] = nonEmpty(pick("mode"))
        options["headers"] = pick("headers") as? Object
        if boolean(pick("noGRPCHeader")) { options["no-grpc-header"] = true }
        for (from, to) in [
            ("xPaddingBytes", "x-padding-bytes"),
            ("scMaxEachPostBytes", "sc-max-each-post-bytes"),
            ("scMinPostsIntervalMs", "sc-min-posts-interval-ms"),
        ] {
            if let entry = pick(from) { options[to] = range(entry) }
        }
        if let xmux = pick("xmux") as? Object {
            var reuse: Object = [:]
            for (from, to) in [
                ("maxConcurrency", "max-concurrency"), ("maxConnections", "max-connections"),
                ("cMaxReuseTimes", "c-max-reuse-times"), ("hMaxRequestTimes", "h-max-request-times"),
                ("hMaxReusableSecs", "h-max-reusable-secs"),
            ] {
                if let entry = value(xmux[from]) { reuse[to] = range(entry) }
            }
            if let period = xmux["hKeepAlivePeriod"] as? NSNumber, CFGetTypeID(period) != CFBooleanGetTypeID() {
                reuse["h-keep-alive-period"] = period
            }
            options["reuse-settings"] = reuse
        }
        return options
    }

    private static func range(_ entry: Any) -> String {
        guard let bounds = entry as? Object else { return string(entry) }
        let from = bounds["from"] ?? NSNull()
        return "\(string(from))-\(string(value(bounds["to"]) ?? from))"
    }

    private static func firstObject(_ list: Any?) -> Object? {
        (list as? [Any])?.first as? Object
    }

    private static func hasTrailingComma(_ json: Substring) -> Bool {
        // Foundation accepts trailing commas, which the Dart importer rejects.
        var insideString = false
        var escaped = false
        var afterComma = false
        for byte in json.utf8 {
            if insideString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    insideString = false
                }
                continue
            }
            switch byte {
            case 0x09, 0x0A, 0x0D, 0x20: continue
            case 0x5D where afterComma, 0x7D where afterComma: return true
            default: break
            }
            insideString = byte == 0x22
            afterComma = byte == 0x2C
        }
        return false
    }

    private static func boolean(_ entry: Any?) -> Bool {
        guard let number = entry as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    private static func value(_ entry: Any?) -> Any? {
        entry is NSNull ? nil : entry
    }

    private static func nonEmpty(_ entry: Any?) -> Any? {
        guard let entry = value(entry), (entry as? String) != "" else { return nil }
        return entry
    }

    private static func string(_ entry: Any) -> String {
        if entry is NSNull { return "null" }
        if let number = entry as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? "true" : "false"
        }
        if let items = entry as? [Any] { return "[\(items.map(string).joined(separator: ", "))]" }
        if let map = entry as? Object {
            let pairs = map.sorted { $0.key < $1.key }.map { "\($0.key): \(string($0.value))" }
            return "{\(pairs.joined(separator: ", "))}"
        }
        return String(describing: entry)
    }
}
