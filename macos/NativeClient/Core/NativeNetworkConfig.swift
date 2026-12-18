import CoreFoundation
import Foundation

public enum NativeNetworkConfig {
    /// Applies the desktop overlays to a core profile using the decoded
    /// `flutter.config.patchClashConfig` object and its sibling settings.
    public static func apply(
        profile: [String: Any],
        patch: [String: Any],
        overrideNetworkSettings: Bool,
        overrideDNS: Bool,
        routeMode _: String?,
        homeDirectory: URL
    ) throws -> [String: Any] {
        let provider = Fields(profile, path: "profile")
        let app = Fields(patch, path: "patch")
        var result = profile

        func networkValue<T>(_ key: String, or fallback: T) throws -> Any {
            if !overrideNetworkSettings, let value: T = try provider.optional(key) {
                return value
            }
            return try app.value(key, or: fallback)
        }

        for key in ["port", "socks-port", "redir-port", "tproxy-port"] {
            result[key] = try app.value(key, or: 0)
        }
        result["mode"] = try app.choice("mode", or: "rule", in: ["rule", "global", "direct"])
        result["allow-lan"] = try networkValue("allow-lan", or: false)
        result["ipv6"] = try networkValue("ipv6", or: true)
        result["mixed-port"] = try networkValue("mixed-port", or: 7895)
        result["tcp-concurrent"] = try networkValue("tcp-concurrent", or: true)
        result["unified-delay"] = try networkValue("unified-delay", or: true)
        result["keep-alive-interval"] = try networkValue("keep-alive-interval", or: 30)

        if overrideNetworkSettings || provider.present("find-process-mode") == nil {
            let mode = try app.read("find-process-mode", or: "always")
            result["find-process-mode"] = ["always", "off", "strict"].contains(mode) ? mode : "always"
        }
        if overrideNetworkSettings || provider.present("log-level") == nil {
            result["log-level"] = try app.choice(
                "log-level", or: "error", in: ["debug", "info", "warning", "error", "silent", "app"]
            )
        }

        let controller = try provider.read("external-controller", or: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        result["external-controller"] = try controller.isEmpty
            ? app.choice("external-controller", or: "", in: ["", "127.0.0.1:9090"])
            : controller
        let ui = try provider.read("external-ui", or: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        result["external-ui"] = ui.isEmpty
            ? homeDirectory.appendingPathComponent("zashboard", isDirectory: true).path
            : ui
        result["external-ui-url"] = provider.present("external-ui-url") ?? ""
        result["interface-name"] = ""

        var tun = try provider.section("tun").values
        let appTun = try app.section("tun")
        tun["enable"] = try appTun.value("enable", or: true)
        tun["device"] = try appTun.value("device", or: "CustomVPN")
        tun["dns-hijack"] = try appTun.value("dns-hijack", or: ["any:53"])
        if overrideNetworkSettings || tun["stack"] == nil || tun["stack"] is NSNull {
            tun["stack"] = try appTun.choice("stack", or: "mixed", in: ["gvisor", "system", "mixed"])
        }
        // Dart's desktop branch returns these values for both legacy route modes.
        tun["auto-route"] = true
        tun["route-address"] = [String]()
        result["tun"] = tun

        var profileOptions = try provider.section("profile").values
        profileOptions["store-selected"] = false
        result["profile"] = profileOptions

        result["geodata-loader"] = try app.choice(
            "geodata-loader", or: "memconservative", in: ["standard", "memconservative"]
        )
        let appGeo = try app.section("geox-url")
        let providerGeo = try provider.section("geox-url")
        var geo = providerGeo.values
        let geoBase = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/"
        let geoFiles = [
            "geoip": "geoip.dat", "mmdb": "geoip.metadb",
            "asn": "GeoLite2-ASN.mmdb", "geosite": "geosite.dat"
        ]
        for (key, file) in geoFiles where providerGeo.present(key) == nil {
            geo[key] = try appGeo.value(key, or: geoBase + file)
        }
        result["geox-url"] = geo
        let globalUA: String? = try app.optional("global-ua")
        result["global-ua"] = globalUA.map { $0 as Any } ?? NSNull()

        var hosts = try provider.section("hosts").values
        let appHosts = try app.read("hosts", or: [String: String]())
        hosts.merge(appHosts.mapValues(splitList)) { _, appValue in appValue }
        result["hosts"] = hosts

        let providerDNS = try provider.section("dns")
        let providerDNSEnabled = try providerDNS.read("enable", or: false)
        if overrideDNS || !providerDNSEnabled {
            result["dns"] = try dnsOverlay(
                provider: providerDNS, app: app.section("dns"), appendSystem: !providerDNSEnabled
            )
        }
        normalizeSnifferPorts(&result)
        return result
    }

    private static func dnsOverlay(
        provider: Fields, app: Fields, appendSystem: Bool
    ) throws -> [String: Any] {
        var dns = provider.values
        dns["enable"] = try app.value("enable", or: true)
        dns["listen"] = try app.value("listen", or: "0.0.0.0:1053")
        dns["enhanced-mode"] = try app.choice(
            "enhanced-mode", or: "fake-ip", in: ["normal", "fake-ip", "redir-host", "hosts"]
        )
        dns["fake-ip-range"] = try app.value("fake-ip-range", or: "198.18.0.1/16")
        for key in ["use-hosts", "use-system-hosts", "ipv6"] {
            dns[key] = try app.value(key, or: true)
        }
        for key in ["prefer-h3", "respect-rules"] {
            dns[key] = try app.value(key, or: false)
        }
        let doh = "https://doh.pub/dns-query"
        dns["default-nameserver"] = try app.value("default-nameserver", or: ["223.5.5.5"])
        dns["fake-ip-filter"] = try app.value("fake-ip-filter", or: ["*.lan", "localhost.ptlogin2.qq.com"])
        dns["fallback"] = try app.value("fallback", or: ["tls://8.8.4.4", "tls://1.1.1.1"])
        dns["proxy-server-nameserver"] = try app.value("proxy-server-nameserver", or: [doh])
        var nameservers = try app.read("nameserver", or: [doh, "https://dns.alidns.com/dns-query"])
        if appendSystem {
            nameservers.append("system://")
        }
        dns["nameserver"] = nameservers
        let policy = try app.read("nameserver-policy", or: [
            "www.baidu.com": "114.114.114.114",
            "+.internal.crop.com": "10.0.0.1",
            "geosite:cn": doh
        ])
        dns["nameserver-policy"] = policy.mapValues(splitList)

        let appFilter = try app.section("fallback-filter")
        var filter = try provider.section("fallback-filter").values
        filter["geoip"] = try appFilter.value("geoip", or: true)
        filter["geoip-code"] = try appFilter.value("geoip-code", or: "CN")
        filter["geosite"] = try appFilter.value("geosite", or: ["gfw"])
        filter["ipcidr"] = try appFilter.value("ipcidr", or: ["240.0.0.0/4"])
        filter["domain"] = try appFilter.value("domain", or: ["+.google.com", "+.facebook.com", "+.youtube.com"])
        dns["fallback-filter"] = filter
        return dns
    }

    private static func splitList(_ value: String) -> Any {
        let parts = value.split { $0 == "," || $0 == " " || $0 == ";" }.map(String.init)
        return parts.count > 1 ? parts : value
    }

    private static func normalizeSnifferPorts(_ config: inout [String: Any]) {
        guard var sniffer = config["sniffer"] as? [String: Any],
              var sniff = sniffer["sniff"] as? [String: Any] else { return }
        for (protocolName, value) in sniff {
            guard var entry = value as? [String: Any], let ports = entry["ports"] as? [Any] else { continue }
            entry["ports"] = ports.map { port in
                if port is NSNull { return "null" }
                if let number = port as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                    return number.boolValue ? "true" : "false"
                }
                return String(describing: port)
            }
            sniff[protocolName] = entry
        }
        sniffer["sniff"] = sniff
        config["sniffer"] = sniffer
    }

    private struct Fields {
        let values: [String: Any]
        let path: String

        init(_ values: [String: Any], path: String) {
            self.values = values
            self.path = path
        }

        func present(_ key: String) -> Any? {
            guard let value = values[key], !(value is NSNull) else { return nil }
            return value
        }

        func optional<T>(_ key: String) throws -> T? {
            guard let raw = present(key) else { return nil }
            // NSNumber bridges JSON numbers and booleans to each other's Swift types.
            if T.self == Int.self || T.self == Bool.self {
                guard let number = raw as? NSNumber else { throw InvalidField(path: "\(path).\(key)") }
                let isBoolean = CFGetTypeID(number) == CFBooleanGetTypeID()
                if T.self == Bool.self, isBoolean { return number.boolValue as? T }
                if T.self == Int.self, !isBoolean {
                    // Dart uses num.toInt() for ports and keep-alive-interval.
                    if let exact = raw as? T { return exact }
                    if let integer = Int(exactly: number.doubleValue.rounded(.towardZero)) {
                        return integer as? T
                    }
                }
                throw InvalidField(path: "\(path).\(key)")
            }
            guard let value = raw as? T else { throw InvalidField(path: "\(path).\(key)") }
            return value
        }

        func read<T>(_ key: String, or fallback: T) throws -> T {
            try optional(key) ?? fallback
        }

        // Erase the type after validation, so dictionary assignment cannot infer T as Any.
        func value<T>(_ key: String, or fallback: T) throws -> Any {
            try read(key, or: fallback)
        }

        func section(_ key: String) throws -> Fields {
            Fields(try read(key, or: [:]), path: "\(path).\(key)")
        }

        func choice(_ key: String, or fallback: String, in choices: [String]) throws -> String {
            let choice = try read(key, or: fallback)
            guard choices.contains(choice) else { throw InvalidField(path: "\(path).\(key)") }
            return choice
        }
    }

    private struct InvalidField: LocalizedError {
        let path: String
        var errorDescription: String? { "Invalid network configuration field '\(path)'." }
    }
}
