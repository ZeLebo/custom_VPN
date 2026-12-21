import CryptoKit
import Foundation

public enum NativeProfilePlanner {
    public struct Prepared {
        public let configuration: Data
        public let selections: [String: String]
    }

    public static func prepare(
        main: Data, reserve: Data?, state: NativeProfileState, home: URL,
        mode: String? = nil, zapretAvailable: Bool = false, zapretRunning: Bool = false,
        automatic: Bool = false, manualRoutes: [String: String] = [:], scriptsEvaluated: Bool = false,
        blockAds: Bool = false
    ) throws -> Prepared {
        guard let profile = state.mainProfile else { throw Failure.missingProfile }
        let legacy = try dictionary(state.legacyConfigJSON)
        let activeScript = script(in: legacy)
        if activeScript != nil && !scriptsEvaluated { throw Failure.scriptRequiresEvaluation }

        var config = try dictionary(main)
        let profileOptions = (legacy["profiles"] as? [[String: Any]])?.first { $0["id"] as? String == profile.id }
        if activeScript == nil, let override = profileOptions?["overrideData"] as? [String: Any], override["enable"] as? Bool == true {
            try applyRuleOverride(override, to: &config)
        }

        fixProviderPaths(&config, profile: profile.id, key: "proxy-providers", type: "proxies")
        fixProviderPaths(&config, profile: profile.id, key: "rule-providers", type: "rules")
        if state.reserveSlot.enabled {
            guard let reserve, let reserveID = state.reserveSlot.profileId else { throw Failure.missingReserve }
            var backup = try dictionary(reserve)
            fixProviderPaths(&backup, profile: reserveID, key: "proxy-providers", type: "proxies")
            guard let primaryTarget = ReserveProfileMerge.target(configuration: config, rules: rules(config)),
                  let reserveTarget = ReserveProfileMerge.target(configuration: backup, rules: rules(backup)) else { throw Failure.missingReserve }
            config = try ReserveProfileMerge.merge(main: config, reserve: backup, mainTarget: primaryTarget, reserveTarget: reserveTarget)
        }

        var patch = try dictionary(state.patchClashConfigJSON)
        if let mode { patch["mode"] = mode }
        let app = try dictionary(state.appSettingJSON)
        let network = try dictionary(state.networkPropsJSON)
        config = try NativeNetworkConfig.apply(
            profile: config, patch: patch, overrideNetworkSettings: app["overrideNetworkSettings"] as? Bool ?? false,
            overrideDNS: legacy["overrideDns"] as? Bool ?? false, routeMode: network["routeMode"] as? String, homeDirectory: home
        )
        let sites = state.siteRules.filter(\.enabled).map { ["domain": $0.domain, "route": $0.route] }
        let apps = state.appRules.filter(\.enabled).map { ["app": $0.app, "route": $0.route] }
        config = try NativeRouting.compose(
            configuration: config, siteRules: sites, appRules: apps,
            onlyListed: state.appRulesOnlyListed, zapretAvailable: zapretAvailable, zapretRunning: zapretRunning,
            automatic: automatic, manualRoutes: manualRoutes, dependencies: dictionary(state.siteDependenciesJSON),
            blockAds: blockAds
        )
        let selected = ReserveProfileMerge.selections(main: profile.selectedMap, reserve: state.reserveSlot.enabled ? state.reserveSlot.selectedMap : [:])
        let selections = try NativeRouting.routingSelections(configuration: config, saved: selected, siteRules: sites)
        return Prepared(configuration: try JSONSerialization.data(withJSONObject: config), selections: selections)
    }

    public static func script(in state: NativeProfileState) throws -> String? { script(in: try dictionary(state.legacyConfigJSON)) }

    private static func script(in legacy: [String: Any]) -> String? {
        let scripts = legacy["scriptProps"] as? [String: Any] ?? [:]
        guard let identifier = scripts["currentId"] as? String,
              let entries = scripts["scripts"] as? [[String: Any]] else { return nil }
        return entries.first { $0["id"] as? String == identifier }?["content"] as? String
    }

    private static func fixProviderPaths(_ config: inout [String: Any], profile: String, key: String, type: String) {
        guard var providers = config[key] as? [String: [String: Any]] else { return }
        for (name, entry) in providers where entry["type"] as? String == "http" {
            guard let url = entry["url"] as? String else { continue }
            let key = Insecure.MD5.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
            providers[name]?["path"] = "profiles/providers/\(profile)/\(type)/\(key)"
        }
        config[key] = providers
    }

    private static func applyRuleOverride(_ override: [String: Any], to config: inout [String: Any]) throws {
        guard let rule = override["rule"] as? [String: Any] else { return }
        let replaces = rule["type"] as? String == "override"
        let stored = rule[replaces ? "overrideRules" : "addedRules"] ?? []
        guard let entries = stored as? [[String: Any]] else { throw Failure.invalidProfile }
        let items = entries.compactMap { $0["value"] as? String }
        guard items.count == entries.count else { throw Failure.invalidProfile }
        let base = rules(config)
        config.removeValue(forKey: "rules")
        config["rule"] = replaces ? items : items + base
    }

    private static func rules(_ config: [String: Any]) -> [String] {
        config["rule"] as? [String] ?? config["rules"] as? [String] ?? []
    }

    private static func dictionary(_ data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalidProfile }
        return object
    }

    private enum Failure: LocalizedError {
        case invalidProfile, missingProfile, missingReserve, scriptRequiresEvaluation
        var errorDescription: String? {
            switch self {
            case .invalidProfile: return "Профиль содержит несовместимые настройки"
            case .missingProfile: return "Выберите профиль MAIN"
            case .missingReserve: return "В одном из профилей нет VPN-выхода"
            case .scriptRequiresEvaluation: return "В профиле включён скрипт, который нативный клиент ещё не применяет"
            }
        }
    }
}
