import Foundation

/// The same candidates drive display, selection and latency checks for a VPN slot.
public struct NativeVPNServerList {
    public let names: [String]
    public let selected: String?
    public let selector: String?

    public init?(config: [String: Any], proxies: [String: CoreEngine.Proxy], reserve: Bool) {
        let root: String?
        if reserve {
            root = proxies[NativeRouting.reserveVpnGroup]?.now
        } else if config["mode"] as? String == "global" {
            root = "GLOBAL"
        } else if let main = proxies[NativeRouting.mainVpnGroup]?.now {
            root = main
        } else {
            let rules = config["rule"] as? [String] ?? config["rules"] as? [String] ?? []
            root = NativeRouting.vpnTarget(for: config, rules: rules)
        }
        guard let root, let group = proxies[root] else { return nil }

        let hidden = Set((config["proxy-groups"] as? [[String: Any]] ?? []).compactMap {
            $0["hidden"] as? Bool == true ? $0["name"] as? String : nil
        })
        let members = group.all ?? [root]
        let all = Set(members)
        let excluded = ["DIRECT", "BLOCK", "REJECT", "REJECT-DROP", "REJECTDROP", "PASS", "PASS-RULE",
                        "PASSRULE", "COMPATIBLE", "REMATCH"]
        let names = members.filter { name in
            guard name.hasPrefix(NativeRouting.reservePrefix) == reserve, let proxy = proxies[name],
                  !hidden.contains(name), !excluded.contains(proxy.type.uppercased()),
                  !excluded.contains(Self.label(name).uppercased()),
                  name != NativeRouting.mainVpnGroup, name != NativeRouting.reserveVpnGroup,
                  name != NativeRouting.bestVpnGroup, !name.hasPrefix("BEST VPN / "), !name.hasPrefix("Zapret ") else { return false }
            // GLOBAL lists both the profile selector and its individual servers.
            if root == "GLOBAL", proxy.type == "Selector", let children = proxy.all,
               children.allSatisfy(all.contains) { return false }
            return true
        }
        guard !names.isEmpty else { return nil }
        self.names = names
        selector = group.type == "Selector" ? root : nil
        var current = group.now ?? root
        var visited = Set<String>()
        while !names.contains(current), visited.insert(current).inserted,
              let child = proxies[current], child.type == "Selector", let next = child.now {
            current = next
        }
        selected = names.contains(current) ? current : nil
    }

    public static func label(_ name: String) -> String {
        name.hasPrefix(NativeRouting.reservePrefix) ? String(name.dropFirst(NativeRouting.reservePrefix.count)) : name
    }

    /// Picks a replacement server from `favorites` using measured `delays` (ms, <= 0 means timeout).
    /// Switches immediately if `current` is outside favorites or timed out; otherwise requires a
    /// noticeable speedup (>= 40 ms and >= 25% faster) to avoid flapping live connections.
    public static func bestFavoriteCandidate(
        favorites: [String],
        current: String?,
        delays: [String: Int],
        minDeltaMs: Int = 40,
        minImprovementRatio: Double = 0.25
    ) -> (name: String, delay: Int)? {
        guard let best = favorites
            .compactMap({ name -> (name: String, delay: Int)? in
                guard let ms = delays[name], ms > 0 else { return nil }
                return (name, ms)
            })
            .min(by: { $0.delay < $1.delay }) else {
            return nil
        }
        guard let current, favorites.contains(current) else {
            return best
        }
        if current == best.name { return nil }
        guard let currentDelay = delays[current], currentDelay > 0 else {
            return best
        }
        let improvement = currentDelay - best.delay
        let threshold = max(minDeltaMs, Int((Double(currentDelay) * minImprovementRatio).rounded(.up)))
        return improvement >= threshold ? best : nil
    }
}
