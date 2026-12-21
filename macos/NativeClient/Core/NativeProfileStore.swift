import Darwin
import Foundation

public struct NativeProfileState: Sendable {
    public struct Profile: Codable, Identifiable, Sendable {
        public let id: String
        public let label: String?
        public let url: String
        public let selectedMap: [String: String]

        fileprivate init(id: String, label: String?, url: String = "", selectedMap: [String: String] = [:]) {
            self.id = id
            self.label = label
            self.url = url
            self.selectedMap = selectedMap
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                id: try values.decode(String.self, forKey: .id),
                label: try values.decodeIfPresent(String.self, forKey: .label),
                url: try values.decodeIfPresent(String.self, forKey: .url) ?? "",
                selectedMap: try values.decodeIfPresent([String: String].self, forKey: .selectedMap) ?? [:]
            )
        }
    }

    public struct ReserveSlot: Sendable {
        public let profileId: String?
        public let enabled: Bool
        public let selections: [String: [String: String]]

        public var selectedMap: [String: String] {
            profileId.flatMap { selections[$0] } ?? [:]
        }
    }

    public struct SiteRule: Codable, Equatable, Sendable {
        public let domain: String
        public let route: String
        public let enabled: Bool

        public init(domain: String, route: String, enabled: Bool = true) {
            self.domain = domain
            self.route = route
            self.enabled = enabled
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                domain: try values.decode(String.self, forKey: .domain),
                route: try values.decode(String.self, forKey: .route),
                enabled: try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            )
        }
    }

    public struct AppRule: Codable, Equatable, Sendable {
        public let app: String
        public let route: String
        public let enabled: Bool

        public init(app: String, route: String, enabled: Bool = true) {
            self.app = app
            self.route = route
            self.enabled = enabled
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                app: try values.decode(String.self, forKey: .app),
                route: try values.decode(String.self, forKey: .route),
                enabled: try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            )
        }
    }

    public let currentProfileId: String?
    public let profiles: [Profile]
    public let subscriptionUpdates: [String: Date]
    public var mainProfile: Profile? { profiles.first { $0.id == currentProfileId } }
    public let profileYAMLURLs: [String: URL]
    public let providerCacheDirectory: URL?
    public let reserveSlot: ReserveSlot
    public let siteRules: [SiteRule]
    public let appRules: [AppRule]
    public let appRulesOnlyListed: Bool
    public let overrideNetworkSettings: Bool
    public let overrideDNS: Bool
    public let sendDeviceHeaders: Bool
    public let webDAV: NativeWebDAV?

    /// The original flutter.config payload. Native edits are exposed through the typed fields.
    public let legacyConfigJSON: Data?
    public let appSettingJSON: Data?
    public let networkPropsJSON: Data?
    public let vpnPropsJSON: Data?
    public let patchClashConfigJSON: Data?
    public let vpnSlotsJSON: Data?
    public let siteRulesJSON: Data?
    public let appRulesJSON: Data?
    public let siteDependenciesJSON: Data?
}

public struct NativeProfileStore: Sendable {
    public enum StoreError: Error, Equatable {
        case localFileRequired
        case destinationExists
        case missingLegacyConfig
        case invalidJSON
        case missingState
        case missingDirectory
        case invalidProfileID
        case duplicateProfileID
        case unknownProfile
        case reserveProfileRequired
        case unsafeFile
        case invalidYAML
        case fileOperation(Int32)
    }

    private typealias Profile = NativeProfileState.Profile
    private typealias JSONObject = [String: Any]
    private static let manifestName = "state.plist"
    private static let slotsName = "vpn-slots.json"
    private static let siteRulesName = "site-rules.json"
    private static let appRulesName = "app-rules.json"
    private static let siteDependenciesName = "site-dependencies.json"
    private static let providersName = "providers"
    private static let maxProviderFileBytes = 32 * 1024 * 1024
    private static let maxProviderCacheBytes = 256 * 1024 * 1024
    private static let maxProviderCacheFiles = 4_096

    private let directory: URL
    private var storage: URL { directory.appendingPathComponent("profile-store", isDirectory: true) }

    public init(directory: URL) {
        self.directory = directory
    }

    public func load() throws -> NativeProfileState {
        try readState()?.state ?? makeState(StoredState(), in: nil)
    }

    public func migrate(preferencesCopy: URL, profileDirectory: URL, rulesDirectory: URL?) throws {
        try withWriteLock {
            // Any entry at the destination, including damaged state or a dangling link, needs a decision.
            var attributes = stat()
            guard lstat(storage.path, &attributes) == -1 else { throw StoreError.destinationExists }
            guard errno == ENOENT else { throw StoreError.fileOperation(errno) }

            let bytes = try Self.readFile(at: preferencesCopy)
            let plist = try PropertyListSerialization.propertyList(from: bytes, format: nil)
            guard let preferences = plist as? [String: Any],
                  let config = preferences["flutter.config"] as? String else {
                throw StoreError.missingLegacyConfig
            }

            var snapshot = StoredState()
            snapshot.legacyConfig = Data(config.utf8)
            snapshot.legacyPatch = (preferences["flutter.clash_config"] as? String).map { Data($0.utf8) }
            snapshot.sendDeviceHeaders = preferences["flutter.sendDeviceHeaders"] as? Bool
            if let rulesDirectory {
                guard let rules = try Self.openDirectory(at: rulesDirectory) else {
                    throw StoreError.missingDirectory
                }
                defer { close(rules) }
                for name in [Self.slotsName, Self.siteRulesName, Self.appRulesName, Self.siteDependenciesName] {
                    snapshot.sidecars[name] = try Self.readFile(named: name, in: rules)
                }
            }

            let state = try makeState(snapshot, in: nil)
            guard let source = try Self.openDirectory(at: profileDirectory) else {
                throw StoreError.missingDirectory
            }
            defer { close(source) }
            try publish(snapshot) { staging in
                for profile in state.profiles {
                    let name = Self.yamlName(profile.id)
                    if let yaml = try Self.readFile(named: name, in: source) {
                        try yaml.write(to: staging.appendingPathComponent(name), options: .withoutOverwriting)
                    }
                }
                try Self.copyProviderCache(from: source, profiles: state.profiles, into: staging)
            }
        }
    }

    public func setCurrentProfile(_ id: String) throws {
        try update { snapshot, state in
            try Self.requireProfile(id, in: state)
            snapshot.currentProfileID = id
        }
    }

    public func updateProfile(id: String, label: String, url: String? = nil) throws {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLabel.isEmpty else { throw StoreError.invalidJSON }
        try update { snapshot, state in
            try Self.requireProfile(id, in: state)
            let existingURL = state.profiles.first { $0.id == id }?.url ?? ""
            let nextURL = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? existingURL
            if let index = snapshot.imports.firstIndex(where: { $0.id == id }) {
                snapshot.imports[index] = Profile(id: id, label: trimmedLabel, url: nextURL, selectedMap: snapshot.imports[index].selectedMap)
            } else {
                var overrides = snapshot.profileOverrides ?? [:]
                overrides[id] = ProfileOverride(label: trimmedLabel, url: nextURL)
                snapshot.profileOverrides = overrides
            }
        }
    }

    public func deleteProfile(id: String) throws {
        try Self.validateID(id)
        try update { snapshot, state in
            _ = try Self.requireProfile(id, in: state)
            snapshot.imports.removeAll { $0.id == id }
            var deleted = snapshot.deletedProfileIDs ?? []
            deleted.insert(id)
            snapshot.deletedProfileIDs = deleted
            snapshot.selectedMaps.removeValue(forKey: id)
            snapshot.subscriptionUpdates?.removeValue(forKey: id)
            snapshot.profileOverrides?.removeValue(forKey: id)

            let remaining = state.profiles.filter { $0.id != id }
            if state.currentProfileId == id {
                snapshot.currentProfileID = remaining.first?.id
            }
            if state.reserveSlot.profileId == id {
                var slots = try Self.object(from: state.vpnSlotsJSON)
                slots.removeValue(forKey: "profileId")
                slots["enabled"] = false
                snapshot.sidecars[Self.slotsName] = try Self.encodeJSON(slots)
            }
        }
        try? FileManager.default.removeItem(at: storage.appendingPathComponent(Self.yamlName(id)))
    }

    /// Imports a local UTF-8 YAML file verbatim. The consumer validates the core configuration.
    public func importYAML(from url: URL, label: String, subscriptionURL: String? = nil) throws -> String {
        let yaml = try Self.readYAML(at: url)
        let id = UUID().uuidString.lowercased()
        try update(importedYAML: (Self.yamlName(id), yaml)) { snapshot, state in
            guard !state.profiles.contains(where: { $0.id.lowercased() == id }) else {
                throw StoreError.duplicateProfileID
            }
            snapshot.imports.append(Profile(id: id, label: label, url: subscriptionURL ?? ""))
            if let subscriptionURL, !subscriptionURL.isEmpty { snapshot.recordUpdate(id: id, at: Date()) }
            if state.currentProfileId == nil {
                snapshot.currentProfileID = id
            }
        }
        return id
    }

    /// Publishes an already validated local candidate at the profile's stable YAML URL.
    public func replaceYAML(forProfile id: String, from url: URL) throws {
        try Self.validateID(id)
        let yaml = try Self.readYAML(at: url)
        try withWriteLock {
            guard let state = try readState()?.state else { throw StoreError.unknownProfile }
            try Self.requireProfile(id, in: state)
            try yaml.write(to: storage.appendingPathComponent(Self.yamlName(id)), options: .atomic)
        }
    }

    public func recordSubscriptionUpdate(for id: String, at date: Date = Date()) throws {
        try update { snapshot, state in
            try Self.requireProfile(id, in: state)
            snapshot.recordUpdate(id: id, at: date)
        }
    }

    /// Merges object keys recursively. Supplied arrays and scalar values replace their previous values.
    public func setNetworkSettings(patch: [String: Any], overrideNetworkSettings: Bool, overrideDNS: Bool) throws {
        guard JSONSerialization.isValidJSONObject(patch) else { throw StoreError.invalidJSON }
        try update { snapshot, state in
            let previous = try Self.object(from: state.patchClashConfigJSON)
            snapshot.networkSettings = NetworkSettings(
                patch: try Self.encodeJSON(Self.mergePatch(previous, with: patch)),
                overrideNetworkSettings: overrideNetworkSettings,
                overrideDNS: overrideDNS
            )
        }
    }

    public func setSendDeviceHeaders(_ enabled: Bool) throws {
        try update { snapshot, _ in snapshot.sendDeviceHeaders = enabled }
    }

    public func setWebDAV(_ configuration: NativeWebDAV) throws {
        try configuration.validate()
        try update { snapshot, _ in snapshot.webDAV = configuration }
    }

    public func setSelectedMap(_ selectedMap: [String: String], forProfile id: String) throws {
        try update { snapshot, state in
            try Self.requireProfile(id, in: state)
            snapshot.selectedMaps[id] = selectedMap
        }
    }

    public func setReserve(profileId: String?, enabled: Bool) throws {
        try update { snapshot, state in
            if let profileId {
                try Self.requireProfile(profileId, in: state)
            } else if enabled {
                throw StoreError.reserveProfileRequired
            }

            var slots = try Self.object(from: state.vpnSlotsJSON)
            slots["profileId"] = profileId
            slots["enabled"] = enabled
            snapshot.sidecars[Self.slotsName] = try Self.encodeJSON(slots)
        }
    }

    public func setReserveSelectedMap(_ selectedMap: [String: String], forProfile id: String) throws {
        try update { snapshot, state in
            try Self.requireProfile(id, in: state)
            var slots = try Self.object(from: state.vpnSlotsJSON)
            var selections = state.reserveSlot.selections
            selections[id] = selectedMap
            slots["selections"] = selections
            snapshot.sidecars[Self.slotsName] = try Self.encodeJSON(slots)
        }
    }

    public func setSiteRules(_ rules: [NativeProfileState.SiteRule]) throws {
        try update { snapshot, state in
            var document = try Self.object(from: state.siteRulesJSON)
            document["rules"] = Self.replacingRules(
                in: document, keyedBy: "domain", with: rules.map { rule in
                    var item: JSONObject = ["domain": rule.domain, "route": rule.route]
                    if !rule.enabled { item["enabled"] = false }
                    return item
                }
            )
            snapshot.sidecars[Self.siteRulesName] = try Self.encodeJSON(document)
        }
    }

    public func setAppRules(_ rules: [NativeProfileState.AppRule], onlyListed: Bool) throws {
        try update { snapshot, state in
            var document = try Self.object(from: state.appRulesJSON)
            document["rules"] = Self.replacingRules(
                in: document, keyedBy: "app", with: rules.map { rule in
                    var item: JSONObject = ["app": rule.app, "route": rule.route]
                    if !rule.enabled { item["enabled"] = false }
                    return item
                }
            )
            document["onlyListed"] = onlyListed
            snapshot.sidecars[Self.appRulesName] = try Self.encodeJSON(document)
        }
    }

    private struct ProfileOverride: Codable {
        let label: String
        let url: String
    }

    private struct StoredState: Codable {
        var legacyConfig: Data?
        var legacyPatch: Data?
        var currentProfileID: String?
        var imports: [Profile] = []
        var selectedMaps: [String: [String: String]] = [:]
        var subscriptionUpdates: [String: Date]?
        var sidecars: [String: Data] = [:]
        var networkSettings: NetworkSettings?
        var sendDeviceHeaders: Bool?
        var webDAV: NativeWebDAV?
        var profileOverrides: [String: ProfileOverride]?
        var deletedProfileIDs: Set<String>?

        mutating func recordUpdate(id: String, at date: Date) {
            if subscriptionUpdates == nil { subscriptionUpdates = [:] }
            subscriptionUpdates?[id] = date
        }
    }

    private struct NetworkSettings: Codable {
        let patch: Data
        let overrideNetworkSettings: Bool
        let overrideDNS: Bool
    }

    private struct LegacyConfig: Decodable {
        let currentProfileId: String?
        let profiles: [Profile]?
    }

    private struct SlotsFile: Decodable {
        let profileId: String?
        let enabled: Bool?
        let selections: [String: [String: String]]?
    }

    private struct SiteRulesFile: Decodable {
        let rules: [NativeProfileState.SiteRule]
    }

    private struct AppRulesFile: Decodable {
        let onlyListed: Bool?
        let rules: [NativeProfileState.AppRule]?
    }

    private func makeState(_ snapshot: StoredState, in folder: Int32?) throws -> NativeProfileState {
        let decoder = JSONDecoder()
        let legacy = try snapshot.legacyConfig.map { try decoder.decode(LegacyConfig.self, from: $0) }
        let config = try Self.object(from: snapshot.legacyConfig)
        let deleted = snapshot.deletedProfileIDs ?? []
        let overrides = snapshot.profileOverrides ?? [:]
        let rawProfiles = ((legacy?.profiles ?? []) + snapshot.imports).filter { !deleted.contains($0.id) }
        let profiles = rawProfiles.map { profile -> Profile in
            if let ov = overrides[profile.id] {
                return Profile(id: profile.id, label: ov.label, url: ov.url, selectedMap: profile.selectedMap)
            }
            return profile
        }
        let candidateCurrent = snapshot.currentProfileID ?? legacy?.currentProfileId
        let currentID = candidateCurrent.flatMap { deleted.contains($0) ? profiles.first?.id : $0 }
        if let currentID { try Self.validateID(currentID) }
        var ids = Set<String>()
        var yamlURLs: [String: URL] = [:]
        for profile in profiles {
            try Self.validateID(profile.id)
            guard ids.insert(profile.id.lowercased()).inserted else { throw StoreError.duplicateProfileID }
            let name = Self.yamlName(profile.id)
            if let folder, try Self.withRegularFile(openat(folder, name, Self.readFlags), { _ in true }) == true {
                yamlURLs[profile.id] = storage.appendingPathComponent(name)
            }
        }
        var providerCacheDirectory: URL?
        if let folder, let providers = try Self.openCacheDirectory(Self.providersName, in: folder) {
            close(providers)
            providerCacheDirectory = storage.appendingPathComponent(Self.providersName, isDirectory: true)
        }

        let slotsJSON = snapshot.sidecars[Self.slotsName]
        let siteJSON = snapshot.sidecars[Self.siteRulesName]
        let appJSON = snapshot.sidecars[Self.appRulesName]
        let slots = try slotsJSON.map { try decoder.decode(SlotsFile.self, from: $0) }
        let site = try siteJSON.map { try decoder.decode(SiteRulesFile.self, from: $0) }
        let app = try appJSON.map { try decoder.decode(AppRulesFile.self, from: $0) }
        if let id = slots?.profileId { try Self.validateID(id) }
        // Preferences falls back to the embedded patch when the separate entry cannot be read.
        let separatePatch = snapshot.legacyPatch.flatMap { bytes in
            (try? Self.object(from: bytes)) == nil ? nil : bytes
        }
        let embeddedPatch = config["patchClashConfig"].flatMap { $0 is NSNull ? nil : $0 }
        let patch = try snapshot.networkSettings?.patch ?? separatePatch ?? embeddedPatch.map(Self.encodeJSON)

        var appSetting = config["appSetting"]
        if let network = snapshot.networkSettings {
            var settings = appSetting as? JSONObject ?? [:]
            settings["overrideNetworkSettings"] = network.overrideNetworkSettings
            appSetting = settings
        }
        let legacyDAV = config["dav"] as? JSONObject
        let webDAV = snapshot.webDAV ?? (legacyDAV?["uri"] as? String).map { uri in
            NativeWebDAV(uri: uri, user: legacyDAV?["user"] as? String ?? "", password: legacyDAV?["password"] as? String ?? "",
                         fileName: legacyDAV?["fileName"] as? String ?? "backup.zip")
        }

        return try NativeProfileState(
            currentProfileId: currentID,
            profiles: profiles.map { profile in
                Profile(id: profile.id, label: profile.label, url: profile.url,
                        selectedMap: snapshot.selectedMaps[profile.id] ?? profile.selectedMap)
            },
            subscriptionUpdates: snapshot.subscriptionUpdates ?? [:],
            profileYAMLURLs: yamlURLs,
            providerCacheDirectory: providerCacheDirectory,
            reserveSlot: .init(profileId: slots?.profileId,
                               enabled: slots?.enabled == true && slots?.profileId != nil,
                               selections: slots?.selections ?? [:]),
            siteRules: site?.rules ?? [],
            appRules: app?.rules ?? [],
            appRulesOnlyListed: app?.onlyListed ?? false,
            overrideNetworkSettings: (appSetting as? JSONObject)?["overrideNetworkSettings"] as? Bool ?? false,
            overrideDNS: snapshot.networkSettings?.overrideDNS ?? config["overrideDns"] as? Bool ?? false,
            sendDeviceHeaders: snapshot.sendDeviceHeaders ?? config["sendDeviceHeaders"] as? Bool ?? false,
            webDAV: webDAV,
            legacyConfigJSON: snapshot.legacyConfig,
            appSettingJSON: appSetting.map(Self.encodeJSON),
            networkPropsJSON: config["networkProps"].map(Self.encodeJSON),
            vpnPropsJSON: config["vpnProps"].map(Self.encodeJSON),
            patchClashConfigJSON: patch,
            vpnSlotsJSON: slotsJSON,
            siteRulesJSON: siteJSON,
            appRulesJSON: appJSON,
            siteDependenciesJSON: snapshot.sidecars[Self.siteDependenciesName]
        )
    }

    private func readState() throws -> (snapshot: StoredState, state: NativeProfileState)? {
        guard let folder = try Self.openDirectory(at: storage) else { return nil }
        defer { close(folder) }
        guard let bytes = try Self.readFile(named: Self.manifestName, in: folder) else {
            throw StoreError.missingState
        }

        let snapshot = try PropertyListDecoder().decode(StoredState.self, from: bytes)
        return (snapshot, try makeState(snapshot, in: folder))
    }

    private func update(
        importedYAML: (name: String, data: Data)? = nil,
        _ change: (inout StoredState, NativeProfileState) throws -> Void
    ) throws {
        try withWriteLock {
            let existing = try readState()
            var snapshot = existing?.snapshot ?? StoredState()
            let state = try existing?.state ?? makeState(snapshot, in: nil)
            try change(&snapshot, state)
            if existing == nil {
                try publish(snapshot) { staging in
                    if let importedYAML {
                        try importedYAML.data.write(to: staging.appendingPathComponent(importedYAML.name))
                    }
                }
                return
            }

            let manifest = try Self.encodeManifest(snapshot)
            let manifestURL = storage.appendingPathComponent(Self.manifestName)
            if let importedYAML {
                let yamlURL = storage.appendingPathComponent(importedYAML.name)
                try importedYAML.data.write(to: yamlURL, options: .withoutOverwriting)
                do {
                    try manifest.write(to: manifestURL, options: .atomic)
                } catch {
                    try? FileManager.default.removeItem(at: yamlURL)
                    throw error
                }
            } else {
                try manifest.write(to: manifestURL, options: .atomic)
            }
        }
    }

    private func withWriteLock(_ body: () throws -> Void) throws {
        try Self.requireFileURL(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let home = try Self.openDirectory(at: directory) else { throw StoreError.missingDirectory }
        defer { close(home) }
        // Lock the injected home across store instances and processes, even before a manifest exists.
        while flock(home, LOCK_EX) != 0 {
            guard errno == EINTR else { throw StoreError.fileOperation(errno) }
        }
        try body()
    }

    private func publish(_ snapshot: StoredState, writeProfiles: (URL) throws -> Void) throws {
        let staging = directory.appendingPathComponent(".profile-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        try writeProfiles(staging)
        try Self.encodeManifest(snapshot).write(to: staging.appendingPathComponent(Self.manifestName))
        guard renamex_np(staging.path, storage.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            throw code == EEXIST ? StoreError.destinationExists : StoreError.fileOperation(code)
        }
    }

    private static func encodeManifest(_ snapshot: StoredState) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(snapshot)
    }

    private static func validateID(_ id: String) throws {
        guard !id.isEmpty, id.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { throw StoreError.invalidProfileID }
    }

    private static func requireProfile(_ id: String, in state: NativeProfileState) throws {
        try validateID(id)
        guard state.profiles.contains(where: { $0.id == id }) else { throw StoreError.unknownProfile }
    }

    private static func yamlName(_ id: String) -> String { "\(id).yaml" }

    private static func object(from data: Data?) throws -> JSONObject {
        guard let data else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? JSONObject else {
            throw StoreError.invalidJSON
        }
        return object
    }

    private static func encodeJSON(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
    }

    private static func mergePatch(_ previous: JSONObject, with patch: JSONObject) -> JSONObject {
        previous.merging(patch) { existing, new in
            guard let existing = existing as? JSONObject, let new = new as? JSONObject else { return new }
            return mergePatch(existing, with: new)
        }
    }

    private static func replacingRules(
        in document: JSONObject, keyedBy key: String, with rules: [JSONObject]
    ) -> [JSONObject] {
        let existing = document["rules"] as? [JSONObject] ?? []
        return rules.map { rule in
            var merged = existing.first { $0[key] as? String == rule[key] as? String } ?? [:]
            merged.merge(rule) { _, new in new }
            if rule["enabled"] == nil { merged.removeValue(forKey: "enabled") }
            return merged
        }
    }

    private static let readFlags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
    private static let directoryFlags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY

    private static func copyProviderCache(from source: Int32, profiles: [Profile], into staging: URL) throws {
        guard let providers = try openCacheDirectory(providersName, in: source) else { return }
        defer { close(providers) }
        let destination = staging.appendingPathComponent(providersName, isDirectory: true)
        var remainingBytes = maxProviderCacheBytes
        var remainingFiles = maxProviderCacheFiles

        for profile in profiles {
            guard let profileFolder = try openCacheDirectory(profile.id, in: providers) else { continue }
            defer { close(profileFolder) }
            for kind in ["proxies", "rules"] {
                guard let folder = try openCacheDirectory(kind, in: profileFolder) else { continue }
                guard let entries = fdopendir(folder) else {
                    let code = errno
                    close(folder)
                    throw StoreError.fileOperation(code)
                }
                defer { closedir(entries) }
                let target = destination.appendingPathComponent(profile.id, isDirectory: true)
                    .appendingPathComponent(kind, isDirectory: true)

                while remainingFiles > 0 && remainingBytes > 0 {
                    errno = 0
                    guard let entry = readdir(entries) else {
                        if errno != 0 { throw StoreError.fileOperation(errno) }
                        break
                    }
                    guard entry.pointee.d_namlen == 32 else { continue }
                    let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes -> String? in
                        let hash = bytes.prefix(32)
                        guard hash.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                            return nil
                        }
                        return String(decoding: hash, as: UTF8.self)
                    }
                    let limit = min(remainingBytes, maxProviderFileBytes)
                    guard let name, let data = try readCacheFile(named: name, in: folder, limit: limit) else { continue }
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                    try data.write(to: target.appendingPathComponent(name), options: .withoutOverwriting)
                    remainingFiles -= 1
                    remainingBytes -= data.count
                }
                if remainingFiles == 0 || remainingBytes == 0 { return }
            }
        }
    }

    private static func openCacheDirectory(_ name: String, in folder: Int32) throws -> Int32? {
        let descriptor = openat(folder, name, directoryFlags)
        if descriptor >= 0 { return descriptor }
        let code = errno
        if code == ENOENT || code == ENOTDIR || code == ELOOP { return nil }
        throw StoreError.fileOperation(code)
    }

    private static func readCacheFile(named name: String, in folder: Int32, limit: Int) throws -> Data? {
        var attributes = stat()
        guard fstatat(folder, name, &attributes, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw StoreError.fileOperation(code)
        }
        guard (attributes.st_mode & S_IFMT) == S_IFREG, attributes.st_nlink == 1,
              attributes.st_size <= limit else { return nil }

        do {
            let data = try withRegularFile(openat(folder, name, readFlags)) { descriptor in
                // The initial size can change after stat. Keep the read bounded independently.
                let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
                var data = Data()
                while data.count <= limit {
                    guard let chunk = try file.read(upToCount: min(64 * 1024, limit + 1 - data.count)),
                          !chunk.isEmpty else { break }
                    data.append(chunk)
                }
                return data
            }
            return data.flatMap { $0.count <= limit ? $0 : nil }
        } catch StoreError.unsafeFile {
            return nil
        }
    }

    private static func requireFileURL(_ url: URL) throws {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              !url.path.utf8.contains(0) else { throw StoreError.localFileRequired }
    }

    private static func openDirectory(at url: URL) throws -> Int32? {
        try requireFileURL(url)
        let descriptor = open(url.path, directoryFlags)
        if descriptor >= 0 { return descriptor }
        let code = errno
        if code == ENOENT { return nil }
        throw StoreError.fileOperation(code)
    }

    private static func readFile(at url: URL) throws -> Data {
        try requireFileURL(url)
        guard let data = try withRegularFile(open(url.path, readFlags), readBytes) else {
            throw StoreError.fileOperation(ENOENT)
        }
        return data
    }

    private static func readYAML(at url: URL) throws -> Data {
        let yaml = try readFile(at: url)
        guard let contents = String(data: yaml, encoding: .utf8),
              contents.unicodeScalars.contains(where: {
                  !$0.properties.isWhitespace && $0.value != 0xFEFF
              }),
              !contents.utf8.contains(0) else { throw StoreError.invalidYAML }
        return yaml
    }

    private static func readFile(named name: String, in folder: Int32) throws -> Data? {
        try withRegularFile(openat(folder, name, readFlags), readBytes)
    }

    private static func readBytes(_ descriptor: Int32) throws -> Data {
        try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readToEnd() ?? Data()
    }

    private static func withRegularFile<T>(_ descriptor: Int32, _ body: (Int32) throws -> T) throws -> T? {
        if descriptor < 0 {
            let code = errno
            if code == ENOENT { return nil }
            if code == ELOOP { throw StoreError.unsafeFile }
            throw StoreError.fileOperation(code)
        }
        defer { close(descriptor) }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0 else { throw StoreError.fileOperation(errno) }
        guard (attributes.st_mode & S_IFMT) == S_IFREG, attributes.st_nlink <= 1 else {
            throw StoreError.unsafeFile
        }
        return try body(descriptor)
    }
}
