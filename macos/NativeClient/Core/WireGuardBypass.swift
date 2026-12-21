import Foundation
import SystemConfiguration

/// Let macOS resolve split DNS and select the WireGuard route before contacting the proxy.
public enum WireGuardBypass {
    public static let local = ["localhost", "127.0.0.1", "*.local"]

    public static func current() -> [String]? {
        let patterns = ["Setup:/Network/Service/[^/]+/Interface", "State:/Network/Service/[^/]+/IPv4", "State:/Network/Service/[^/]+/DNS"]
        guard let store = SCDynamicStoreCreate(nil, "CustomVPN" as CFString, nil, nil),
              let services = SCDynamicStoreCopyMultiple(store, nil, patterns as CFArray) as? [String: [String: Any]]
        else { return nil }
        return exceptions(services, resolverDirectory: URL(fileURLWithPath: "/etc/resolver"))
    }

    static func exceptions(_ services: [String: [String: Any]], resolverDirectory: URL) -> [String] {
        var networks: [Network] = []
        var bypass = Set<String>()
        func addZone(_ name: String) {
            let zone = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !zone.isEmpty, zone.allSatisfy({ $0.isLetter || $0.isNumber || ".-".contains($0) }) else { return }
            bypass.insert(zone)
            bypass.insert("*.\(zone)")
        }
        for (key, service) in services where service["SubType"] as? String == "com.wireguard.macos" {
            guard let id = key.split(separator: "/").dropLast().last,
                  let state = services["State:/Network/Service/\(id)/IPv4"],
                  (state["InterfaceName"] as? String)?.hasPrefix("utun") == true,
                  let routes = state["AdditionalRoutes"] as? [[String: Any]] else { continue }
            let own = state["Addresses"] as? [String] ?? []
            let start = networks.count
            for route in routes {
                guard let address = route["DestinationAddress"] as? String,
                      let mask = route["SubnetMask"] as? String,
                      let network = Network(address, mask),
                      !(network.mask == .max && own.contains(address)) else { continue }
                networks.append(network)
            }
            if let dns = services["State:/Network/Service/\(id)/DNS"],
               let servers = dns["ServerAddresses"] as? [String],
               servers.contains(where: { ip in networks[start...].contains { $0.contains(ip) } }),
               let zones = dns["SupplementalMatchDomains"] as? [String] {
                for zone in zones { addZone(zone) }
            }
        }
        guard !networks.isEmpty else { return local }
        bypass.formUnion(networks.map(\.cidr))
        let files = try? FileManager.default.contentsOfDirectory(at: resolverDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
        for file in files ?? [] {
            guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true,
                  let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            var zone = file.lastPathComponent
            var matched = false
            for line in text.split(whereSeparator: \.isNewline) {
                let fields = line.split(whereSeparator: \.isWhitespace)
                guard fields.count >= 2 else { continue }
                if fields[0] == "domain" { zone = String(fields[1]) }
                if fields[0] == "nameserver", networks.contains(where: { $0.contains(String(fields[1])) }) {
                    matched = true
                }
            }
            if matched { addZone(zone) }
        }
        return local + bypass.sorted()
    }

    private struct Network {
        let address: UInt32
        let mask: UInt32
        let cidr: String

        init?(_ ip: String, _ subnet: String) {
            guard let ip = Self.parse(ip), let mask = Self.parse(subnet) else { return nil }
            // Never bypass the whole Internet (/0) or split full-tunnel halves (0.0.0.0/1, 128.0.0.0/1).
            guard mask.nonzeroBitCount > 1, (~mask).leadingZeroBitCount == mask.nonzeroBitCount else { return nil }
            self.mask = mask
            address = ip & mask
            let base = [24, 16, 8, 0].map { [address] in String((address >> $0) & 255) }.joined(separator: ".")
            cidr = mask == .max ? base : "\(base)/\(mask.nonzeroBitCount)"
        }

        func contains(_ ip: String) -> Bool {
            guard let ip = Self.parse(ip) else { return false }
            return ip & mask == address
        }

        private static func parse(_ text: String) -> UInt32? {
            var ip = in_addr()
            return inet_pton(AF_INET, text, &ip) == 1 ? UInt32(bigEndian: ip.s_addr) : nil
        }
    }
}
