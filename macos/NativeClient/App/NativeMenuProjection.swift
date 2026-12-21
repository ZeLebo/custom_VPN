import Foundation
import NativeCore

struct NativeMenuProjection {
    var revision = 0
    var page = "home"
    var profiles: [[String: Any]] = []
    var currentProfile: String?
    var reserveProfile: String?
    var reserveEnabled = false
    var proxies: [String: CoreEngine.Proxy] = [:]
    var config: [String: Any] = [:]
    var siteRules: [[String: Any]] = []
    var appRules: [[String: Any]] = []
    var onlyListed = false
    var localPort: UInt16?
    var connectionStartedAt: TimeInterval?
    var systemProxy = false
    var tun = false
    var blockAds = true
    var busy = false
    var zapretAvailable = false
    var zapretRunning = false
    var strategy = ""
    var strategies: [[String: String]] = []
    var ipset = "none"
    var automatic = false
    var manualRoutes: [String: String] = [:]
    var results: [String: Int] = [:]
    var pingingSlot: String?
    var application: [String: Bool] = [:]
    var autoLaunch = false
    var appearance = "system"
    var accent: UInt32?
    var startPage = "home"
    var tools: [[String: String]] = []

    func snapshot() -> [String: Any] {
        let isRunning = localPort != nil
        let mode = config["mode"] as? String ?? "rule"
        let mainGroups = groupRows(reserve: false)
        let reserveGroups = groupRows(reserve: true)
        return [
            "protocolVersion": 1, "revision": revision, "initialized": true, "legacyVisible": false,
            "page": page, "vpnRunning": isRunning, "vpnBusy": busy,
            "elapsed": "", "connectionStartedAt": connectionStartedAt as Any? ?? NSNull(),
            "zapretAvailable": zapretAvailable, "zapretKnown": zapretAvailable, "zapretRunning": zapretRunning, "zapretBusy": false,
            "mode": mode, "systemProxy": systemProxy, "tun": tun, "blockAds": blockAds, "automatic": automatic,
            "rulesBusy": busy, "routeBusy": false, "nodeBusy": pingingSlot != nil, "pingingSlot": optional(pingingSlot), "checking": false, "testing": false,
            "progress": "", "strategy": strategy, "strategyTitle": strategies.first { $0["id"] == strategy }?["name"] ?? strategy, "ipset": ipset,
            "strategies": strategies, "zapretMaintenance": false, "scores": [], "best": [],
            "checks": NativeRouting.zapretServices.map { ["name": $0.name, "result": result("\($0.name)/zapret")] },
            "currentProfileId": optional(currentProfile),
            "profiles": profiles, "groups": mainGroups, "reserveEnabled": reserveEnabled,
            "vpnSlots": [slot("main", name: "MAIN", enabled: isRunning, profile: currentProfile, groups: mainGroups),
                         slot("reserve", name: "RESERV", enabled: reserveEnabled, profile: reserveProfile, groups: reserveGroups)],
            "siteRouteOptions": routeOptions(site: true), "appRouteOptions": routeOptions(site: false),
            "routes": serviceRows(isRunning: isRunning),
            "sites": siteRules.compactMap { ruleRow($0, key: "domain") },
            "apps": appRules.compactMap { ruleRow($0, key: "app") },
            "onlyListed": onlyListed, "runtimeRules": runtimeRuleRows(),
            "accent": accent as Any? ?? NSNull(), "appearance": appearance, "autoLaunch": autoLaunch,
            "startPage": startPage, "application": applicationSettings(),
            "applicationOptions": ["autoRun", "overrideProviderSettings", "sendDeviceHeaders"], "locales": [], "tools": tools
        ]
    }

    static func lastUpdate(in source: [String: Any]) -> Date? {
        guard let timestamp = source["lastUpdateDate"] as? String else { return nil }
        return updateDateParsers.lazy.compactMap { $0.date(from: timestamp) }.first
    }

    static func profileCard(id: String, label: String?, source: [String: Any], updated: Date? = nil) -> [String: Any] {
        let info = source["subscriptionInfo"] as? [String: Any] ?? [:]
        let total = (info["total"] as? NSNumber)?.doubleValue ?? 0
        let sent = max(0, (info["upload"] as? NSNumber)?.doubleValue ?? 0)
        let received = max(0, (info["download"] as? NSNumber)?.doubleValue ?? 0)
        let expires = (info["expire"] as? NSNumber)?.doubleValue ?? 0
        var row: [String: Any] = ["id": id, "name": label ?? id, "updating": false, "expires": "Без срока действия"]
        if total > 0 {
            row["usage"] = "\(traffic(sent + received)) / \(traffic(total))"
            row["fraction"] = min(1, (sent + received) / total)
        }
        if expires > 0 {
            row["expires"] = "До \(expiryDateFormatter.string(from: Date(timeIntervalSince1970: expires)))"
        }
        if let updated = updated ?? lastUpdate(in: source) {
            row["updated"] = updateDateFormatter.string(from: updated)
        }
        return row
    }

    private static func traffic(_ bytes: Double) -> String {
        var value = bytes
        var unit = 0
        while value > 1_024, unit < 4 { value /= 1_024; unit += 1 }
        let text = String(format: "%.2f", value).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
        return "\(text) \(["B", "KB", "MB", "GB", "TB"][unit])"
    }

    private static let expiryDateFormatter = dateFormatter("dd.MM.yyyy")
    private static let updateDateFormatter = dateFormatter("dd.MM HH:mm")
    private static let updateDateParsers = ["yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX", "yyyy-MM-dd'T'HH:mm:ssXXXXX",
                                           "yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss"].map(dateFormatter)

    private static func dateFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    func serverList(reserve: Bool) -> NativeVPNServerList? {
        guard !reserve || reserveEnabled else { return nil }
        return NativeVPNServerList(config: config, proxies: proxies, reserve: reserve)
    }

    private func groupRows(reserve: Bool) -> [[String: Any]] {
        guard let list = serverList(reserve: reserve) else { return [] }
        let selectable = list.selector != nil
        let rows: [[String: Any]] = list.names.map { name in
            let proxy = proxies[name]
            return ["name": name, "label": NativeVPNServerList.label(name),
                    "type": proxy?.type ?? "", "selected": name == list.selected, "selectable": selectable,
                    "delay": results[name] as Any? ?? NSNull(), "activeServer": optional(proxy?.now.map(NativeVPNServerList.label))]
        }
        return [["id": "servers", "selectable": selectable, "servers": rows]]
    }

    private func slot(_ id: String, name: String, enabled: Bool, profile: String?, groups: [[String: Any]]) -> [String: Any] {
        let rows = groups.first?["servers"] as? [[String: Any]] ?? []
        let selected = rows.first { $0["selected"] as? Bool == true }
        return ["id": id, "name": name, "enabled": enabled, "profileId": optional(profile), "server": optional(selected?["label"] as? String), "groups": groups]
    }

    private func serviceRows(isRunning: Bool) -> [[String: Any]] {
        ["YouTube", "Discord"].map { name in
            let manual = manualRoutes[name] ?? "vpn"
            let viaZapret = zapretRunning && (automatic ? proxies["Zapret \(name)"]?.now == "DIRECT" : manual == "zapret")
            let vpnGroup = "BEST VPN / \(name)"
            let slot = proxies[vpnGroup]?.now.flatMap { ["VPN (MAIN)": "MAIN", "VPN (RESERV)": "RESERV"][$0] }
            let paths: [[String: Any]] = [
                ["id": "zapret", "name": "Zapret", "available": zapretRunning,
                 "selected": viaZapret, "selectable": !automatic && zapretRunning, "result": result("\(name)/zapret")],
                ["id": "vpn", "name": proxies[vpnGroup] == nil ? "VPN" : "BEST VPN", "available": isRunning,
                 "selected": isRunning && !viaZapret, "selectable": !automatic && isRunning,
                 "result": result("\(name)/vpn"), "activeSlot": optional(slot)]
            ]
            return ["name": name, "paths": paths]
        }
    }

    private func result(_ key: String) -> String {
        guard let value = results[key] else { return "Не проверен" }
        return value > 0 ? "\(value) мс" : "Тайм-аут"
    }

    private func routeOptions(site: Bool) -> [[String: String]] {
        var routes = [("vpn", "VPN (MAIN)"), ("direct", "DIRECT"), ("block", "BLOCK")]
        if reserveEnabled { routes.insert(contentsOf: [("reserve", "VPN (RESERV)"), ("best", "BEST VPN")], at: 1) }
        if site && zapretAvailable { routes.append(("zapret", "Zapret")) }
        return routes.map { ["id": $0.0, "name": $0.1] }
    }

    private func ruleRow(_ rule: [String: Any], key: String) -> [String: Any]? {
        guard let name = rule[key] as? String, let route = rule["route"] as? String else { return nil }
        return [
            "id": name,
            "name": name,
            "route": route,
            "target": routeOptions(site: key == "domain").first { $0["id"] == route }?["name"] ?? route,
            "enabled": rule["enabled"] as? Bool ?? true,
        ]
    }

    private func runtimeRuleRows() -> [[String: String]] {
        let rules = config["rule"] as? [String] ?? config["rules"] as? [String] ?? []
        return rules.compactMap { rule in
            guard let first = rule.firstIndex(of: ","), let last = rule.lastIndex(of: ",") else { return nil }
            let name = first == last ? "*" : String(rule[rule.index(after: first)..<last])
            return ["type": String(rule[..<first]), "name": name, "target": String(rule[rule.index(after: last)...])]
        }
    }

    private func applicationSettings() -> [String: Bool] {
        let keys = ["autoRun", "silentLaunch", "autoCheckUpdate", "overrideProviderSettings", "closeConnections", "minimizeOnExit", "openLogs", "isAnimateToPage", "zashboardInApp", "sendDeviceHeaders"]
        return Dictionary(uniqueKeysWithValues: keys.map { ($0, application[$0] ?? false) })
    }

    private func optional(_ value: String?) -> Any { value as Any? ?? NSNull() }
}
