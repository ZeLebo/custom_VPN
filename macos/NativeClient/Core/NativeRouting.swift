import Foundation

public enum NativeRoutingError: Error, LocalizedError, Equatable {
    case invalidSiteRule(String)
    case invalidSiteDomain(String)
    case invalidSiteRoute(String)
    case missingVpnTarget(domain: String)
    case zapretUnavailable(domain: String)
    case duplicateGroupName(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSiteRule(let message):
            return message
        case .invalidSiteDomain(let message):
            return message
        case .invalidSiteRoute(let route):
            return "Неизвестный маршрут сайта: \(route)"
        case .missingVpnTarget(let domain):
            return "В профиле нет VPN-группы для \(domain)"
        case .zapretUnavailable(let domain):
            return "Zapret недоступен для \(domain)"
        case .duplicateGroupName(let name):
            return "Имя группы «\(name)» уже занято в профиле"
        }
    }
}

public enum NativeRouting {
    public static let mainVpnGroup = "VPN (MAIN)"
    public static let reserveVpnGroup = "VPN (RESERV)"
    public static let bestVpnGroup = "BEST VPN"
    public static let reservePrefix = "RESERV / "

    // MARK: - Internal Models

    enum ServicePath: Equatable {
        case zapret
        case vpn

        static func parse(_ raw: String) -> ServicePath {
            let key = normalizeRouteToken(raw, prefix: "servicepath.")
            switch key {
            case "zapret", "direct", "zapret → vpn", "zapret -> vpn":
                return .zapret
            default:
                return .vpn
            }
        }
    }

    enum SiteRoute: String, Equatable {
        case direct
        case vpn
        case reserve
        case best
        case zapret
        case block

        static func parse(_ raw: String) throws -> SiteRoute {
            let key = normalizeRouteToken(raw, prefix: "siteroute.")
            switch key {
            case "direct":
                return .direct
            case "vpn", "vpn (main)", "main", "vpn_main", "vpn-main", "proxy":
                return .vpn
            case "reserve", "vpn (reserv)", "vpn (reserve)", "reserv", "vpn_reserve", "vpn-reserve", "vpn_reserv", "vpn-reserv":
                return .reserve
            case "best", "best vpn", "best_vpn", "best-vpn":
                return .best
            case "zapret", "zapret → vpn", "zapret -> vpn":
                return .zapret
            case "block", "reject":
                return .block
            default:
                throw NativeRoutingError.invalidSiteRoute(raw)
            }
        }

        var requiresVpnTarget: Bool {
            switch self {
            case .vpn, .reserve, .best, .zapret:
                return true
            case .direct, .block:
                return false
            }
        }

        var controllerRouteName: String {
            switch self {
            case .reserve, .best:
                return "vpn"
            default:
                return rawValue
            }
        }
    }

    enum AppRoute: String, Equatable {
        case direct
        case vpn
        case reserve
        case best
        case block

        static func parse(_ raw: String?) -> AppRoute {
            guard let raw else { return .vpn }
            let key = normalizeRouteToken(raw, prefix: "approute.")
            switch key {
            case "direct":
                return .direct
            case "vpn", "vpn (main)", "main", "vpn_main", "vpn-main", "proxy":
                return .vpn
            case "reserve", "vpn (reserv)", "vpn (reserve)", "reserv", "vpn_reserve", "vpn-reserve", "vpn_reserv", "vpn-reserv":
                return .reserve
            case "best", "best vpn", "best_vpn", "best-vpn":
                return .best
            case "block", "reject":
                return .block
            default:
                return .vpn
            }
        }

        var requiresVpnTarget: Bool {
            switch self {
            case .vpn, .reserve, .best:
                return true
            case .direct, .block:
                return false
            }
        }
    }

    struct SiteRule: Equatable {
        let domain: String
        let route: SiteRoute
    }

    struct AppRule: Equatable {
        let app: String
        let route: AppRoute

        var isWildcard: Bool {
            app.contains("*") || app.contains("?")
        }

        var isBundle: Bool {
            app.hasSuffix(".app") && !isWildcard
        }

        var payload: String {
            if isBundle {
                return "PROCESS-PATH-WILDCARD,\(app)/*"
            }
            if app.hasPrefix("/") {
                return isWildcard ? "PROCESS-PATH-WILDCARD,\(app)" : "PROCESS-PATH,\(app)"
            }
            return isWildcard ? "PROCESS-NAME-WILDCARD,\(app)" : "PROCESS-NAME,\(app)"
        }
    }

    public struct ZapretService {
        public let name: String
        public let testUrl: String
        let rules: [String]

        var group: String { "Zapret \(name)" }
        var vpnGroup: String { "\(NativeRouting.bestVpnGroup) / \(name)" }
    }

    struct SiteEntry {
        let payload: String
        let rule: SiteRule
    }

    // MARK: - Built-in Services

    public static let zapretServices: [ZapretService] = [
        ZapretService(
            name: "YouTube",
            testUrl: "https://www.youtube.com/generate_204",
            rules: [
                "DOMAIN-SUFFIX,youtube.com",
                "DOMAIN-SUFFIX,youtu.be",
                "DOMAIN-SUFFIX,youtube-nocookie.com",
                "DOMAIN-SUFFIX,youtubekids.com",
                "DOMAIN-SUFFIX,googlevideo.com",
                "DOMAIN-SUFFIX,ytimg.com",
                "DOMAIN-SUFFIX,ggpht.com",
                "DOMAIN-SUFFIX,youtubei.googleapis.com",
                "DOMAIN-SUFFIX,youtube.googleapis.com",
                "DOMAIN-SUFFIX,youtubeembeddedplayer.googleapis.com",
                "DOMAIN-SUFFIX,jnn-pa.googleapis.com",
                "DOMAIN-SUFFIX,wide-youtube.l.google.com",
                "DOMAIN-SUFFIX,youtube-ui.l.google.com",
                "DOMAIN-SUFFIX,ytimg.l.google.com",
                "DOMAIN-SUFFIX,yt-video-upload.l.google.com",
                "DOMAIN,yt3.googleusercontent.com",
            ]
        ),
        ZapretService(
            name: "Discord",
            testUrl: "https://discord.com/api/v9/gateway",
            rules: [
                "DOMAIN-SUFFIX,dis.gd",
                "DOMAIN-SUFFIX,discord.app",
                "DOMAIN-SUFFIX,discord.co",
                "DOMAIN-SUFFIX,discord.com",
                "DOMAIN-SUFFIX,discord.design",
                "DOMAIN-SUFFIX,discord.dev",
                "DOMAIN-SUFFIX,discord.gift",
                "DOMAIN-SUFFIX,discord.gifts",
                "DOMAIN-SUFFIX,discord.gg",
                "DOMAIN-SUFFIX,discord.media",
                "DOMAIN-SUFFIX,discord.new",
                "DOMAIN-SUFFIX,discord.store",
                "DOMAIN-SUFFIX,discord.status",
                "DOMAIN-SUFFIX,discord-activities.com",
                "DOMAIN-SUFFIX,discordactivities.com",
                "DOMAIN-SUFFIX,discordapp.com",
                "DOMAIN-SUFFIX,discordapp.net",
                "DOMAIN-SUFFIX,discordcdn.com",
                "DOMAIN-SUFFIX,discordmerch.com",
                "DOMAIN-SUFFIX,discordpartygames.com",
                "DOMAIN-SUFFIX,discordsays.com",
                "DOMAIN-SUFFIX,discordsez.com",
                "DOMAIN-SUFFIX,discordstatus.com",
                "DOMAIN,discord-attachments-uploads-prd.storage.googleapis.com",
                "AND,((NETWORK,UDP),(DST-PORT,50000-50100))",
                "AND,((NETWORK,UDP),(DST-PORT,19294-19344))",
            ]
        ),
    ]

    // MARK: - Public API

    public static func compose(
        configuration: [String: Any],
        siteRules: [[String: Any]],
        appRules: [[String: Any]],
        onlyListed: Bool,
        zapretAvailable: Bool,
        zapretRunning: Bool,
        automatic: Bool,
        manualRoutes: [String: String],
        dependencies: [String: Any] = [:],
        blockAds: Bool = false
    ) throws -> [String: Any] {
        var output = configuration
        let profileRules = extractProfileRules(from: configuration)
        let parsedSites = try parseSiteRules(siteRules)
        let parsedApps = parseAppRules(appRules)
        let dependencyStore = DependencyStore(raw: dependencies)

        let aliases = configuration["proxies"] as? [[String: Any]] ?? []
        let mainTarget = Self.vpnTarget(for: configuration, rules: profileRules).map { target in
            let type = aliases.first { $0["name"] as? String == target }?["type"] as? String
            if ["COMPATIBLE", "PASS", "PASS-RULE"].contains(target)
                || ["direct", "compatible", "pass", "pass-rule", "rematch"].contains(type?.lowercased() ?? "") {
                return "REJECT"
            }
            return target
        }
        var groups = (output["proxy-groups"] as? [Any]) ?? []
        let reserveEnabled = hasReserveVpn(in: groups)
        var generatedFallbacks = Set<String>()

        var vpnTargets = Set<String>()
        func appendRule(_ payload: String, to target: String, in rules: inout [String]) {
            rules.append("\(payload),\(target)")
            guard target != "DIRECT", target != "REJECT", !generatedFallbacks.contains(target) else { return }
            vpnTargets.insert(target)
            // Mihomo skips a matched adapter if it cannot carry UDP. Stop before MATCH,DIRECT.
            rules.append("\(payload),REJECT")
        }

        func serviceVpnTarget(_ service: ZapretService) -> String {
            routeVpnTarget(
                route: "best",
                groups: &groups,
                reserveEnabled: reserveEnabled,
                mainTarget: mainTarget,
                site: service.name,
                healthUrl: service.testUrl
            )!
        }

        func addFallback(name: String, url: String, target: String) throws {
            guard generatedFallbacks.insert(name).inserted else { return }
            if hasGroup(named: name, in: groups) {
                throw NativeRoutingError.duplicateGroupName(name)
            }
            vpnTargets.insert(target)
            groups.append(makeFallbackGroup(name: name, url: url, target: target))
        }

        // 1. Built-in service rules (YouTube, Discord incl. media/voice)
        var composedServiceRules: [String] = []
        if zapretAvailable || !manualRoutes.isEmpty {
            for service in zapretServices {
                if mainTarget == nil && manualPath(for: service.name, in: manualRoutes) != .vpn { continue }
                let serviceVpn = mainTarget == nil ? "REJECT" : serviceVpnTarget(service)
                let target: String
                if automatic && zapretAvailable && zapretRunning {
                    try addFallback(name: service.group, url: service.testUrl, target: serviceVpn)
                    target = service.group
                } else if zapretAvailable && zapretRunning && manualPath(for: service.name, in: manualRoutes) == .zapret {
                    target = "DIRECT"
                } else {
                    target = serviceVpn
                }
                for payload in service.rules { appendRule(payload, to: target, in: &composedServiceRules) }
            }
        }

        // 2. Explicit site overrides (expanded & sorted by specificity)
        var composedSiteRules: [String] = []
        var bestAppTargets: [String: String] = [:]
        for entry in siteEntries(for: parsedSites) {
            let site = entry.rule
            if site.route.requiresVpnTarget && mainTarget == nil {
                throw NativeRoutingError.missingVpnTarget(domain: site.domain)
            }
            if site.route == .zapret {
                guard zapretAvailable else {
                    throw NativeRoutingError.zapretUnavailable(domain: site.domain)
                }
                let matchedService = Self.service(for: site.domain)
                let fallbackTarget: String
                if let matchedService {
                    fallbackTarget = serviceVpnTarget(matchedService)
                } else {
                    fallbackTarget = mainTarget!
                }
                try addFallback(
                    name: zapretGroup(forDomain: site.domain),
                    url: matchedService?.testUrl ?? "https://\(site.domain)/",
                    target: fallbackTarget
                )
            }
            let target: String
            switch site.route {
            case .vpn:
                target = mainTarget!
            case .reserve, .best:
                target = routeVpnTarget(
                    route: site.route.rawValue,
                    groups: &groups,
                    reserveEnabled: reserveEnabled,
                    mainTarget: mainTarget,
                    site: site.domain,
                    healthUrl: dependencyStore.healthUrl(for: site.domain),
                    interval: dependencyStore.healthInterval(for: site.domain)
                )!
                if site.route == .best {
                    for app in dependencyStore.bestApps(for: site.domain) where bestAppTargets[app] == nil {
                        bestAppTargets[app] = target
                    }
                }
            case .direct:
                target = "DIRECT"
            case .block:
                target = "REJECT"
            case .zapret:
                target = zapretGroup(forDomain: site.domain)
            }
            appendRule(entry.payload, to: target, in: &composedSiteRules)
        }

        // 3. Inferred site dependencies
        var dependencyRules: [String] = []
        if !dependencyStore.isEmpty {
            let conflicts = dependencyStore.dependencyConflicts(for: parsedSites, reserveEnabled: reserveEnabled)
            var claimed = Set<String>()
            for site in parsedSites {
                if site.route == .block { continue }
                let target: String?
                switch site.route {
                case .direct:
                    target = "DIRECT"
                case .zapret:
                    target = zapretGroup(forDomain: site.domain)
                default:
                    target = routeVpnTarget(
                        route: site.route.rawValue,
                        groups: &groups,
                        reserveEnabled: reserveEnabled,
                        mainTarget: mainTarget,
                        site: site.domain,
                        healthUrl: dependencyStore.healthUrl(for: site.domain)
                    )
                }
                guard let resolved = target, resolved != "REJECT" else { continue }
                for host in dependencyStore.hosts(for: site.domain) {
                    guard !isServiceHost(host), !conflicts.unresolved.contains(host) else { continue }
                    if conflicts.sharedVPN.contains(host) {
                        if let sharedTarget = reserveEnabled ? Self.bestVpnGroup : mainTarget,
                           claimed.insert(host).inserted {
                            appendRule("DOMAIN,\(host)", to: sharedTarget, in: &dependencyRules)
                        }
                    } else if claimed.insert(host).inserted {
                        appendRule("DOMAIN,\(host)", to: resolved, in: &dependencyRules)
                    }
                }
            }
        }

        // 4. App rules + inferred dependencies + profile/onlyListed tail
        let orderedApps = orderAppRules(parsedApps)
        var patchedAppRules: [String] = []
        if !orderedApps.isEmpty || onlyListed {
            for rule in orderedApps {
                guard !rule.app.isEmpty, !rule.app.contains(",") else { continue }
                if rule.route.requiresVpnTarget && mainTarget == nil {
                    patchedAppRules.append("\(rule.payload),REJECT")
                    continue
                }
                let target: String
                switch rule.route {
                case .vpn:
                    target = mainTarget!
                case .reserve, .best:
                    let shared = rule.route == .best ? bestAppTargets[rule.app] : nil
                    target = shared ?? routeVpnTarget(
                        route: rule.route.rawValue,
                        groups: &groups,
                        reserveEnabled: reserveEnabled,
                        mainTarget: mainTarget
                    )!
                case .direct:
                    target = "DIRECT"
                case .block:
                    target = "REJECT"
                }
                appendRule(rule.payload, to: target, in: &patchedAppRules)
            }
            if !patchedAppRules.isEmpty, (output["find-process-mode"] as? String) == "off" {
                output["find-process-mode"] = "strict"
            }
        }

        var finalRules: [String] = []
        finalRules.reserveCapacity(
            composedSiteRules.count
                + composedServiceRules.count
                + (blockAds ? 1 : 0)
                + patchedAppRules.count
                + dependencyRules.count
                + (onlyListed ? 1 : profileRules.count)
        )
        finalRules.append(contentsOf: composedSiteRules)
        finalRules.append(contentsOf: composedServiceRules)
        if blockAds {
            finalRules.append("GEOSITE,category-ads-all,REJECT")
        }
        finalRules.append(contentsOf: patchedAppRules)
        finalRules.append(contentsOf: dependencyRules)
        if onlyListed {
            finalRules.append("MATCH,DIRECT")
        } else {
            finalRules.append(contentsOf: profileRules)
        }

        protectVPNGroups(&groups, targets: vpnTargets)
        output["proxy-groups"] = groups
        output["rule"] = finalRules
        output.removeValue(forKey: "rules")
        return output
    }

    public static func controllerSettings(
        siteRules: [[String: Any]],
        dependencies: [String: Any],
        reserveEnabled: Bool
    ) throws -> [String: Any] {
        let parsedSites = try parseSiteRules(siteRules)
        let dependencyStore = DependencyStore(raw: dependencies)
        let conflicts = dependencyStore.dependencyConflicts(for: parsedSites, reserveEnabled: reserveEnabled)

        var inferred: [SiteRule] = []
        var claimedInferred = Set<String>()
        if !dependencyStore.isEmpty {
            for site in parsedSites {
                guard site.route != .block, site.route != .reserve || reserveEnabled else { continue }
                for host in dependencyStore.hosts(for: site.domain) {
                    let coveredBySite = parsedSites.contains {
                        host == $0.domain || host.hasSuffix(".\($0.domain)")
                    }
                    guard !isServiceHost(host),
                          !conflicts.unresolved.contains(host),
                          !coveredBySite,
                          claimedInferred.insert(host).inserted else { continue }
                    let route: SiteRoute = conflicts.sharedVPN.contains(host) ? .vpn : site.route
                    inferred.append(SiteRule(domain: host, route: route))
                }
            }
        }

        let entries = siteEntries(for: parsedSites)

        var controllerSites: [[String: Any]] = []
        for entry in entries where entry.payload.hasPrefix("DOMAIN") {
            let parts = entry.payload.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            controllerSites.append([
                "host": String(parts[1]),
                "exact": entry.payload.hasPrefix("DOMAIN,"),
                "route": entry.rule.route.controllerRouteName,
            ])
        }
        for site in inferred {
            controllerSites.append([
                "host": site.domain,
                "exact": true,
                "route": site.route.controllerRouteName,
            ])
        }

        var customHosts: [String] = []
        for site in parsedSites + inferred {
            if site.route == .zapret && service(for: site.domain) == nil {
                customHosts.append(site.domain)
            }
        }

        var udpBypassPorts: [[String: Int]] = []
        for entry in entries where entry.payload.hasPrefix("AND,") && entry.rule.route != .zapret {
            if let range = parseUdpPortRange(entry.payload) {
                udpBypassPorts.append(["first": range.first, "last": range.last])
            }
        }

        return [
            "sites": controllerSites,
            "customHosts": customHosts,
            "udpBypassPorts": udpBypassPorts,
        ]
    }

    public static func routingSelections(
        configuration: [String: Any],
        saved: [String: String],
        siteRules: [[String: Any]]
    ) throws -> [String: String] {
        let parsedSites = try parseSiteRules(siteRules)
        var generated = Set(zapretServices.map(\.group))
        for site in parsedSites where site.route == .zapret {
            generated.insert(zapretGroup(forDomain: site.domain))
        }

        var automatic = Set<String>()
        if let groups = configuration["proxy-groups"] as? [Any] {
            for item in groups {
                guard let group = item as? [String: Any],
                      (group["type"] as? String) == "fallback",
                      let name = group["name"] as? String,
                      generated.contains(name) else { continue }
                automatic.insert(name)
            }
        }

        return saved.filter { !automatic.contains($0.key) }
    }

    // MARK: - Domain & Target Helpers

    public static func normalizeSiteDomain(_ input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw NativeRoutingError.invalidSiteDomain("Введите домен, например example.com")
        }
        let candidate = (value.contains("://") || value.hasPrefix("//")) ? value : "https://\(value)"
        guard let components = URLComponents(string: candidate) else {
            throw NativeRoutingError.invalidSiteDomain("Введите ссылку http/https или домен")
        }
        if let scheme = components.scheme?.lowercased(), scheme != "http" && scheme != "https" {
            throw NativeRoutingError.invalidSiteDomain("Введите ссылку http/https или домен")
        }
        if !(components.user ?? "").isEmpty || !(components.password ?? "").isEmpty {
            throw NativeRoutingError.invalidSiteDomain("Введите ссылку http/https или домен")
        }
        guard let rawHost = components.host else {
            throw NativeRoutingError.invalidSiteDomain("Введите домен, например example.com")
        }
        var domain = rawHost.lowercased()
        if domain.hasSuffix(".") {
            domain.removeLast()
        }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard domain.count <= 253,
              labels.count >= 2,
              !isIPv4Address(labels),
              labels.allSatisfy(isValidDomainLabel) else {
            throw NativeRoutingError.invalidSiteDomain("Введите домен, например example.com")
        }
        return domain
    }

    public static func vpnTarget(for configuration: [String: Any], rules: [Any]) -> String? {
        for rawRule in rules.reversed() {
            let line = (rawRule as? String) ?? String(describing: rawRule)
            let parts = line.split(separator: ",", omittingEmptySubsequences: false)
            if parts.count >= 2 && parts[0].trimmingCharacters(in: .whitespacesAndNewlines) == "MATCH" {
                let target = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !target.isEmpty && target != "DIRECT" && !target.hasPrefix("REJECT") {
                    return target
                }
                break
            }
        }
        if let groups = configuration["proxy-groups"] as? [Any] {
            for item in groups {
                guard let group = item as? [String: Any],
                      (group["type"] as? String) == "select",
                      let rawName = group["name"] else { continue }
                let name = (rawName as? String) ?? String(describing: rawName)
                if !name.isEmpty {
                    return name
                }
            }
        }
        return nil
    }

    public static func hasReserveVpn(_ configuration: [String: Any]) -> Bool {
        hasReserveVpn(in: (configuration["proxy-groups"] as? [Any]) ?? [])
    }

    public static func zapretGroup(forDomain domain: String) -> String {
        service(for: domain)?.group ?? "Zapret \(domain)"
    }

    public static func proxyServers(from configuration: [String: Any]) -> [String] {
        let excludedTypes: Set<String> = ["direct", "reject", "reject-drop", "pass", "compatible"]
        var seen = Set<String>()
        var servers: [String] = []
        for case let proxy as [String: Any] in configuration["proxies"] as? [Any] ?? [] {
            let type = (proxy["type"] as? String ?? "").lowercased()
            if excludedTypes.contains(type) { continue }
            guard let raw = proxy["server"] as? String else { continue }
            let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !host.isEmpty, host != "localhost", !host.hasPrefix("127."), host != "::1",
                  seen.insert(host).inserted else { continue }
            servers.append(host)
        }
        return servers
    }

    public struct RuleMatch: Equatable, Sendable {
        public let ruleType: String
        public let pattern: String
        public let target: String
    }

    /// Evaluates compiled Mihomo rules against a domain or process query for instant UI diagnostics.
    public static func matchRule(query rawQuery: String, in rules: [String], mode: String = "rule") -> RuleMatch? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if mode == "direct" {
            return RuleMatch(ruleType: "MODE", pattern: "Direct", target: "DIRECT")
        }
        if mode == "global" {
            return RuleMatch(ruleType: "MODE", pattern: "Global", target: "GLOBAL")
        }
        let host = (try? normalizeSiteDomain(trimmed)) ?? trimmed.lowercased()
        let processLower = trimmed.lowercased()

        for rule in rules {
            let parts = rule.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { continue }
            let kind = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if kind == "MATCH" {
                return RuleMatch(ruleType: "MATCH", pattern: "*", target: parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
            }
            guard parts.count >= 3 else { continue }
            let payload = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let target = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
            switch kind {
            case "DOMAIN":
                if host == payload.lowercased() {
                    return RuleMatch(ruleType: kind, pattern: payload, target: target)
                }
            case "DOMAIN-SUFFIX":
                let suffix = payload.lowercased()
                if host == suffix || host.hasSuffix("." + suffix) {
                    return RuleMatch(ruleType: kind, pattern: payload, target: target)
                }
            case "DOMAIN-KEYWORD":
                if host.contains(payload.lowercased()) {
                    return RuleMatch(ruleType: kind, pattern: payload, target: target)
                }
            case "PROCESS-NAME":
                if processLower == payload.lowercased() {
                    return RuleMatch(ruleType: kind, pattern: payload, target: target)
                }
            case "PROCESS-NAME-WILDCARD":
                if wildcardMatches(processLower, pattern: payload.lowercased()) {
                    return RuleMatch(ruleType: kind, pattern: payload, target: target)
                }
            case "PROCESS-PATH":
                if processLower == payload.lowercased() {
                    return RuleMatch(ruleType: kind, pattern: payload, target: target)
                }
            case "PROCESS-PATH-WILDCARD":
                if wildcardMatches(processLower, pattern: payload.lowercased()) {
                    return RuleMatch(ruleType: kind, pattern: payload, target: target)
                }
            default:
                continue
            }
        }
        return nil
    }

    private static func wildcardMatches(_ text: String, pattern: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return text.range(of: "^\(escaped)$", options: .regularExpression) != nil
    }

    // MARK: - Private Helpers

    private static func normalizeRouteToken(_ raw: String, prefix: String) -> String {
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if token.hasPrefix(prefix) {
            token.removeFirst(prefix.count)
        }
        return token
    }

    private static func extractProfileRules(from configuration: [String: Any]) -> [String] {
        let rawList: [Any]
        if let primary = configuration["rule"] as? [Any], !primary.isEmpty {
            rawList = primary
        } else if let fallback = configuration["rules"] as? [Any] {
            rawList = fallback
        } else if let primary = configuration["rule"] as? [Any] {
            rawList = primary
        } else {
            rawList = []
        }
        return rawList.map { ($0 as? String) ?? String(describing: $0) }
    }

    private static func parseSiteRules(_ raw: [[String: Any]]) throws -> [SiteRule] {
        try raw.map { item in
            guard let domainRaw = item["domain"] as? String else {
                throw NativeRoutingError.invalidSiteRule("Отсутствует поле domain в правиле сайта")
            }
            guard let routeRaw = item["route"] as? String else {
                throw NativeRoutingError.invalidSiteRule("Отсутствует поле route для \(domainRaw)")
            }
            let domain = try normalizeSiteDomain(domainRaw)
            let route = try SiteRoute.parse(routeRaw)
            return SiteRule(domain: domain, route: route)
        }
    }

    private static func parseAppRules(_ raw: [[String: Any]]) -> [AppRule] {
        raw.compactMap { item in
            guard let app = item["app"] as? String, !app.isEmpty else { return nil }
            let route = AppRoute.parse(item["route"] as? String)
            return AppRule(app: app, route: route)
        }
    }

    private static func orderAppRules(_ rules: [AppRule]) -> [AppRule] {
        let exact = rules.filter { !$0.isWildcard }
        let wildcards = rules.enumerated()
            .filter { $0.element.isWildcard }
            .sorted { lhs, rhs in
                let lhsLen = lhs.element.app.utf16.count
                let rhsLen = rhs.element.app.utf16.count
                if lhsLen != rhsLen { return lhsLen > rhsLen }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        return exact + wildcards
    }

    private static func manualPath(for serviceName: String, in manualRoutes: [String: String]) -> ServicePath? {
        if let exact = manualRoutes[serviceName] {
            return ServicePath.parse(exact)
        }
        let target = serviceName.lowercased()
        for (key, value) in manualRoutes where key.lowercased() == target {
            return ServicePath.parse(value)
        }
        return nil
    }

    private static func service(for domain: String) -> ZapretService? {
        if domain == "youtube.com" || domain == "youtu.be" {
            return zapretServices[0]
        }
        if domain == "discord.com" || domain == "discord.gg" || domain == "discord.app" {
            return zapretServices[1]
        }
        return nil
    }

    private static func isServiceHost(_ host: String) -> Bool {
        for service in zapretServices {
            for rule in service.rules {
                let parts = rule.split(separator: ",", omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let target = String(parts[1])
                if parts[0] == "DOMAIN" && host == target {
                    return true
                }
                if parts[0] == "DOMAIN-SUFFIX" && (host == target || host.hasSuffix(".\(target)")) {
                    return true
                }
            }
        }
        return false
    }

    private static func siteEntries(for sites: [SiteRule]) -> [SiteEntry] {
        var order: [String] = []
        var map: [String: SiteRule] = [:]

        func put(_ payload: String, _ site: SiteRule) {
            if map[payload] == nil {
                order.append(payload)
            }
            map[payload] = site
        }

        for site in sites {
            if let matchedService = Self.service(for: site.domain) {
                for payload in matchedService.rules {
                    put(payload, site)
                }
            }
        }
        for site in sites {
            let exactKey = "DOMAIN,\(site.domain)"
            if map.removeValue(forKey: exactKey) != nil {
                order.removeAll { $0 == exactKey }
            }
            put("DOMAIN-SUFFIX,\(site.domain)", site)
        }

        let indexed = order.enumerated().compactMap { idx, payload -> (Int, SiteEntry)? in
            guard let rule = map[payload] else { return nil }
            return (idx, SiteEntry(payload: payload, rule: rule))
        }

        return indexed.sorted { lhs, rhs in
            let aParts = lhs.1.payload.split(separator: ",", omittingEmptySubsequences: false)
            let bParts = rhs.1.payload.split(separator: ",", omittingEmptySubsequences: false)
            let aIsAnd = aParts.first == "AND"
            let bIsAnd = bParts.first == "AND"
            if aIsAnd && bIsAnd { return lhs.0 < rhs.0 }
            if aIsAnd { return false }
            if bIsAnd { return true }
            let aLabels = aParts[1].split(separator: ".").count
            let bLabels = bParts[1].split(separator: ".").count
            if aLabels != bLabels { return aLabels > bLabels }
            if aParts[1] != bParts[1] { return aParts[1] < bParts[1] }
            if aParts[0] != bParts[0] { return aParts[0] < bParts[0] }
            return lhs.0 < rhs.0
        }.map(\.1)
    }

    private static func hasReserveVpn(in groups: [Any]) -> Bool {
        hasGroup(named: reserveVpnGroup, in: groups)
    }

    private static func hasGroup(named name: String, in groups: [Any]) -> Bool {
        groups.contains { item in
            guard let group = item as? [String: Any], let groupName = group["name"] as? String else {
                return false
            }
            return groupName == name
        }
    }

    private static func protectVPNGroups(_ groups: inout [Any], targets: Set<String>) {
        // The implicit GLOBAL selector starts with DIRECT. Give VPN rules a node-only selector.
        if targets.contains("GLOBAL") && !hasGroup(named: "GLOBAL", in: groups) {
            groups.append(["name": "GLOBAL", "type": "select", "include-all": true])
        }
        var indexes = [String: Int]()
        for (index, item) in groups.enumerated() {
            if let name = (item as? [String: Any])?["name"] as? String { indexes[name] = index }
        }
        var pending = Array(targets)
        while let name = pending.popLast() {
            guard let index = indexes.removeValue(forKey: name),
                  var group = groups[index] as? [String: Any] else { continue }
            pending += group["proxies"] as? [String] ?? []
            // The core otherwise substitutes COMPATIBLE (direct) when all nodes are filtered out.
            group["empty-fallback"] = "REJECT"
            let excluded = group["exclude-type"] as? String ?? ""
            group["exclude-type"] = [excluded, "Direct|Compatible|Pass|PassRule|Rematch"]
                .filter { !$0.isEmpty }.joined(separator: "|")
            groups[index] = group
        }
    }

    private static func makeFallbackGroup(name: String, url: String, target: String) -> [String: Any] {
        [
            "name": name,
            "type": "fallback",
            "proxies": ["DIRECT", target],
            "url": url,
            "interval": 300,
            "timeout": 3000,
            "lazy": false,
        ]
    }

    private static func makeBestGroup(name: String, url: String, interval: Int) -> [String: Any] {
        [
            "name": name,
            "type": "url-test",
            "proxies": [mainVpnGroup, reserveVpnGroup],
            "url": url,
            "interval": interval,
            "timeout": 5000,
            "tolerance": 100,
            "expected-status": "200-399",
            "lazy": false,
            "hidden": true,
        ]
    }

    private static func routeVpnTarget(
        route: String,
        groups: inout [Any],
        reserveEnabled: Bool,
        mainTarget: String?,
        site: String? = nil,
        healthUrl: String? = nil,
        interval: Int = 120
    ) -> String? {
        switch route {
        case "reserve":
            return reserveEnabled ? reserveVpnGroup : "REJECT"
        case "best":
            guard reserveEnabled else { return mainTarget }
            guard let site else { return bestVpnGroup }
            let name = "\(bestVpnGroup) / \(site)"
            if !hasGroup(named: name, in: groups) {
                groups.append(
                    makeBestGroup(
                        name: name,
                        url: healthUrl ?? "https://\(site)/",
                        interval: interval
                    )
                )
            }
            return name
        default:
            return mainTarget
        }
    }

    private static func isValidDomainLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty && label.count <= 63 else { return false }
        let scalars = label.unicodeScalars
        guard let first = scalars.first, let last = scalars.last,
              isAsciiAlnum(first), isAsciiAlnum(last) else {
            return false
        }
        return scalars.allSatisfy { isAsciiAlnum($0) || $0 == "-" }
    }

    private static func isAsciiAlnum(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x30 && scalar.value <= 0x39)
            || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }

    private static func isIPv4Address(_ labels: [Substring]) -> Bool {
        guard labels.count == 4 else { return false }
        return labels.allSatisfy { label in
            guard !label.isEmpty else { return false }
            let allDigits = label.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
            return allDigits && UInt8(label) != nil
        }
    }

    private static func parseUdpPortRange(_ payload: String) -> (first: Int, last: Int)? {
        guard let marker = payload.range(of: "DST-PORT,") else { return nil }
        let tail = payload[marker.upperBound...]
        let end = tail.firstIndex(of: ")") ?? tail.endIndex
        let parts = tail[..<end].split(separator: "-")
        guard parts.count == 2, let first = Int(parts[0]), let last = Int(parts[1]) else {
            return nil
        }
        return (first, last)
    }

    // MARK: - Dependency Store

    private struct DependencyStore {
        private static let privateSuffixes = [
            ".local", ".localhost", ".lan", ".internal", ".home", ".home.arpa",
        ]

        private let entries: [String: [String: Any]]

        var isEmpty: Bool { entries.isEmpty }

        init(raw: [String: Any]) {
            var normalized: [String: [String: Any]] = [:]
            for (key, value) in raw {
                guard let entry = value as? [String: Any] else { continue }
                let normalizedKey = (try? NativeRouting.normalizeSiteDomain(key)) ?? key.lowercased()
                normalized[normalizedKey] = entry
            }
            self.entries = normalized
        }

        private static func publicHost(_ candidate: String) -> String? {
            guard let host = try? NativeRouting.normalizeSiteDomain(candidate) else { return nil }
            if privateSuffixes.contains(where: { host.hasSuffix($0) }) { return nil }
            return host
        }

        func hosts(for domain: String) -> [String] {
            guard let rawHosts = entries[domain]?["hosts"] as? [Any] else { return [] }
            return rawHosts.compactMap { item -> String? in
                guard let candidate = item as? String else { return nil }
                return Self.publicHost(candidate)
            }
        }

        func bestApps(for domain: String) -> [String] {
            entries[domain]?["bestApps"] as? [String] ?? []
        }

        func healthInterval(for domain: String) -> Int {
            guard let seconds = entries[domain]?["healthInterval"] as? Int,
                  (15...86400).contains(seconds) else { return 120 }
            return seconds
        }

        func healthUrl(for domain: String) -> String? {
            guard let raw = entries[domain]?["healthUrl"] as? String,
                  let components = URLComponents(string: raw),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  (components.user ?? "").isEmpty,
                  (components.password ?? "").isEmpty,
                  let rawHost = components.host?.lowercased(),
                  Self.publicHost(rawHost) != nil else {
                return nil
            }
            guard rawHost == domain
                    || rawHost.hasSuffix(".\(domain)")
                    || hosts(for: domain).contains(rawHost) else {
                return nil
            }
            var sanitized = URLComponents()
            sanitized.scheme = scheme
            sanitized.host = rawHost
            if let port = components.port,
               !((scheme == "http" && port == 80) || (scheme == "https" && port == 443)) {
                sanitized.port = port
            }
            sanitized.percentEncodedPath = components.percentEncodedPath
            return sanitized.string
        }

        struct DependencyConflicts {
            let unresolved: Set<String>
            let sharedVPN: Set<String>
        }

        func dependencyConflicts(for sites: [SiteRule], reserveEnabled: Bool) -> DependencyConflicts {
            var claims: [String: Set<String>] = [:]
            var hasNonVPNClaim: [String: Bool] = [:]
            for site in sites {
                if site.route == .block || (!reserveEnabled && site.route == .reserve) {
                    continue
                }
                let claimKey: String
                let isVPNOnly: Bool
                switch site.route {
                case .best:
                    claimKey = reserveEnabled ? "best:\(site.domain)" : "vpn"
                    isVPNOnly = true
                case .vpn, .reserve:
                    claimKey = site.route.rawValue
                    isVPNOnly = true
                case .zapret:
                    claimKey = "zapret:\(site.domain)"
                    isVPNOnly = false
                case .direct, .block:
                    claimKey = site.route.rawValue
                    isVPNOnly = false
                }
                for host in hosts(for: site.domain) {
                    claims[host, default: []].insert(claimKey)
                    if !isVPNOnly { hasNonVPNClaim[host] = true }
                }
            }

            var unresolved = Set<String>()
            var sharedVPN = Set<String>()
            for (host, routes) in claims where routes.count > 1 {
                let coveredByExplicit = sites.contains {
                    host == $0.domain || host.hasSuffix(".\($0.domain)")
                }
                guard !coveredByExplicit else { continue }
                if hasNonVPNClaim[host] == true {
                    unresolved.insert(host)
                } else {
                    sharedVPN.insert(host)
                }
            }
            return DependencyConflicts(unresolved: unresolved, sharedVPN: sharedVPN)
        }
    }
}
