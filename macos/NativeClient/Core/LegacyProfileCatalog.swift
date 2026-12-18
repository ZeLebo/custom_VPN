import Foundation

public struct LegacyProfileCatalog: Decodable, Sendable {
    public struct Profile: Decodable, Identifiable, Sendable {
        public let id: String
        public let label: String?
    }

    public let currentProfileId: String?
    public let profiles: [Profile]

    public static func openPreferencesCopy(at url: URL) throws -> Self {
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        guard let preferences = plist as? [String: Any],
              let config = preferences["flutter.config"] as? String else {
            throw MissingCustomVPNPreferences()
        }
        return try JSONDecoder().decode(Self.self, from: Data(config.utf8))
    }

    private struct MissingCustomVPNPreferences: LocalizedError {
        var errorDescription: String? { "В копии файла нет настроек CustomVPN" }
    }
}
