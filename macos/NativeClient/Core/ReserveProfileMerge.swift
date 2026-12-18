import CoreFoundation
import Foundation

public enum ReserveProfileMerge {
    private static let mainVPN = "VPN (MAIN)"
    private static let reserveVPN = "VPN (RESERV)"
    private static let bestVPN = "BEST VPN"
    private static let prefix = "RESERV / "
    private static let builtins: Set<String> = ["DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE"]
    private static let includeAllKeys = ["include-all", "include-all-proxies", "include-all-providers"]

    public static func name(_ name: String) -> String {
        builtins.contains(name) ? name : prefix + name
    }

    public static func target(configuration: [String: Any], rules: [String]) -> String? {
        let profileRules = rules.isEmpty
            ? configuration["rules"] as? [String] ?? configuration["rule"] as? [String] ?? []
            : rules
        for rule in profileRules.reversed() {
            let parts = rule.components(separatedBy: ",")
            guard parts.count >= 2, parts[0].trimmingCharacters(in: .whitespacesAndNewlines) == "MATCH" else {
                continue
            }
            let target = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if target != "DIRECT", !target.hasPrefix("REJECT") { return target }
            break
        }
        for case let group as [String: Any] in configuration["proxy-groups"] as? [Any] ?? [] {
            if group["type"] as? String == "select", let value = group["name"], !(value is NSNull) {
                return stringValue(value)
            }
        }
        return nil
    }

    public static func selections(
        main: [String: String], reserve: [String: String], reserveOverrides: [String: String] = [:]
    ) -> [String: String] {
        var result = main
        for (group, proxy) in reserve.merging(reserveOverrides, uniquingKeysWith: { _, override in override }) {
            result[name(group)] = name(proxy)
        }
        return result
    }

    public static func merge(
        main: [String: Any], reserve: [String: Any], mainTarget: String, reserveTarget: String
    ) throws -> [String: Any] {
        guard mainTarget != "GLOBAL", reserveTarget != "GLOBAL" else {
            throw InvalidProfile("Для двух VPN нужен профиль с отдельной VPN-группой вместо MATCH,GLOBAL")
        }

        let mainGroups = try field("proxy-groups", in: main, default: [[String: Any]]())
        let mainProxies = try field("proxies", in: main, default: [Any]())
        var providers = try field("proxy-providers", in: main, default: [String: Any]())
        let reserveGroups = try field("proxy-groups", in: reserve, default: [[String: Any]]())
        let reserveProxies = try field("proxies", in: reserve, default: [[String: Any]]())
        let reserveProviders = try field("proxy-providers", in: reserve, default: [String: [String: Any]]())

        let imported = reserveProxies + reserveGroups
        if !reserveGroups.contains(where: { $0["name"] as? String == "GLOBAL" }) {
            for item in imported + Array(reserveProviders.values) {
                let override = try field("override", in: item, default: [String: Any]())
                let proxies = try field("proxies", in: item, default: [Any]())
                let references = [item["proxy"], item["dialer-proxy"], override["dialer-proxy"]]
                if references.contains(where: { $0 as? String == "GLOBAL" }) ||
                    proxies.contains(where: { $0 as? String == "GLOBAL" }) {
                    throw InvalidProfile("Резервный профиль ссылается на неявный GLOBAL. Укажите VPN-группу или DIRECT.")
                }
            }
        }

        let mainNodes = mainProxies.compactMap { $0 as? [String: Any] }
        let mainNames = Set((mainGroups + mainNodes).compactMap { $0["name"] as? String })
        let generatedNames = [mainVPN, reserveVPN, bestVPN]
        let occupied = mainNames.union(providers.keys).union(builtins).union(generatedNames).union(["GLOBAL"])
        guard !occupied.contains(where: { $0.hasPrefix(prefix) || $0.hasPrefix(bestVPN + " / ") }) else {
            throw InvalidProfile("Основной профиль использует зарезервированные имена CustomVPN")
        }
        var importedNames: Set<String> = []
        for item in imported {
            guard let originalName = item["name"] as? String else {
                throw InvalidProfile("У резервного узла или группы нет имени")
            }
            let namespaced = name(originalName)
            guard !occupied.contains(namespaced), importedNames.insert(namespaced).inserted else {
                throw InvalidProfile("Конфликт имени резервного VPN: \(namespaced)")
            }
        }
        guard importedNames.contains(name(reserveTarget)) || !reserveProviders.isEmpty else {
            throw InvalidProfile("Не найден выход резервного VPN")
        }
        if let reserved = generatedNames.first(where: { mainNames.contains($0) }) {
            throw InvalidProfile("Имя «\(reserved)» зарезервировано CustomVPN")
        }

        // Go serializes provider maps by key. Keep that order when expanding them into group lists.
        let reserveProviderEntries = reserveProviders.sorted { $0.key < $1.key }
        for (key, original) in reserveProviderEntries {
            let namespaced = name(key)
            guard providers[namespaced] == nil else {
                throw InvalidProfile("Конфликт provider: \(namespaced)")
            }
            var provider = original
            var override = try field("override", in: provider, default: [String: Any]())
            let additionalPrefix = override["additional-prefix"] ?? NSNull()
            override["additional-prefix"] = prefix + (additionalPrefix is NSNull ? "" : stringValue(additionalPrefix))
            rewrite("dialer-proxy", in: &override)
            provider["override"] = override
            rewrite("proxy", in: &provider)
            rewrite("dialer-proxy", in: &provider)
            providers[namespaced] = provider
        }

        let namespacedProxies = reserveProxies.map { item in
            var proxy = item
            rewrite("name", in: &proxy)
            rewrite("dialer-proxy", in: &proxy)
            return proxy
        }
        let reserveNodeNames = namespacedProxies.compactMap { $0["name"] as? String }
        let reserveProviderNames = reserveProviderEntries.map { name($0.key) }
        let namespacedGroups = try reserveGroups.map { item in
            var group = item
            rewrite("name", in: &group)
            for key in ["filter", "exclude-filter"] {
                if let pattern = group[key] as? String, !pattern.isEmpty {
                    group[key] = try reserveFilterPattern(pattern)
                }
            }
            var proxies = try field("proxies", in: group, default: [Any]()).map { name(stringValue($0)) }
            var uses = try field("use", in: group, default: [Any]()).map { name(stringValue($0)) }
            if includesAll("include-all-proxies", in: group) { proxies += reserveNodeNames }
            if includesAll("include-all-providers", in: group) { uses += reserveProviderNames }
            group["proxies"] = orderedUnique(proxies)
            if !uses.isEmpty { group["use"] = orderedUnique(uses) }
            for key in includeAllKeys { group.removeValue(forKey: key) }
            return group
        }

        let mainProviderNames = providers.keys.filter { !$0.hasPrefix(prefix) }.sorted()
        let scopedMainGroups = try mainGroups.map { item in
            var group = item
            if includesAll("include-all-proxies", in: group) {
                let proxies = try field("proxies", in: group, default: [Any]())
                group["proxies"] = orderedUnique(proxies + mainNodes.map { $0["name"] ?? NSNull() })
            }
            if includesAll("include-all-providers", in: group) {
                let uses = try field("use", in: group, default: [Any]())
                group["use"] = orderedUnique(uses + mainProviderNames)
            }
            for key in includeAllKeys { group.removeValue(forKey: key) }
            return group
        }

        var result = main
        result["proxies"] = mainProxies + namespacedProxies
        result["proxy-providers"] = providers
        result["proxy-groups"] = scopedMainGroups + namespacedGroups + [
            ["name": mainVPN, "type": "select", "proxies": [mainTarget], "hidden": true],
            ["name": reserveVPN, "type": "select", "proxies": [name(reserveTarget)], "hidden": true],
            bestGroup(name: bestVPN, url: "https://www.gstatic.com/generate_204"),
        ]
        return result
    }

    public static func bestGroup(name: String, url: String) -> [String: Any] {
        [
            "name": name, "type": "url-test", "proxies": [mainVPN, reserveVPN], "url": url,
            "interval": 120, "timeout": 5000, "tolerance": 100, "expected-status": "200-299",
            "lazy": false, "hidden": true,
        ]
    }

    private static func reserveFilterPattern(_ pattern: String) throws -> String {
        let escapedPrefix = prefix.replacingOccurrences(of: " ", with: #"\x20"#)
        let anchor = "(?<=\\A\(escapedPrefix))"
        // Mihomo compiles each backtick-separated pattern with regexp2.
        return try pattern.components(separatedBy: "`").map { part in
            guard part.range(of: #"\(\?[a-z-]*m"#, options: .regularExpression) == nil else {
                throw InvalidProfile("Многострочный фильтр резервного профиля не поддерживается")
            }
            var rewritten = ""
            var scalars = part.unicodeScalars.makeIterator()
            var inClass = false
            while let scalar = scalars.next() {
                switch scalar {
                case "\\":
                    if let next = scalars.next() {
                        if !inClass, next == "A" || next == "G" {
                            rewritten += anchor
                        } else {
                            rewritten.unicodeScalars.append(scalar)
                            rewritten.unicodeScalars.append(next)
                        }
                    } else {
                        rewritten.unicodeScalars.append(scalar)
                    }
                case "^" where !inClass:
                    rewritten += anchor
                default:
                    if scalar == "[" { inClass = true }
                    if scalar == "]" { inClass = false }
                    rewritten.unicodeScalars.append(scalar)
                }
            }
            return "\\A\(escapedPrefix)(?s:.*?)(?:\(rewritten))"
        }.joined(separator: "`")
    }

    private static func field<Value>(_ key: String, in item: [String: Any], default fallback: Value) throws -> Value {
        guard let value = item[key], !(value is NSNull) else { return fallback }
        guard let typed = value as? Value else { throw InvalidProfile("Неверный формат поля «\(key)»") }
        return typed
    }

    private static func rewrite(_ key: String, in item: inout [String: Any]) {
        if let value = item[key] as? String { item[key] = name(value) }
    }

    private static func includesAll(_ key: String, in group: [String: Any]) -> Bool {
        ["include-all", key].contains { key in
            guard let value = group[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                return false
            }
            return value.boolValue
        }
    }

    private static func stringValue(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? "true" : "false"
        }
        return String(describing: value)
    }

    private static func orderedUnique<Element>(_ values: [Element]) -> [Element] {
        NSOrderedSet(array: values).array.compactMap { $0 as? Element }
    }

    private struct InvalidProfile: LocalizedError {
        let errorDescription: String?

        init(_ reason: String) { errorDescription = reason }
    }
}
