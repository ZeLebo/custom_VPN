import Foundation

public enum NativeProfileTransfer {
    public static let minimumPasswordLength = 12

    public static func export(state: NativeProfileState, scratch: URL, password: String) throws -> Data {
        let stage = try makeStage(in: scratch)
        defer { try? FileManager.default.removeItem(at: stage) }
        let profiles = stage.appendingPathComponent("profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: profiles, withIntermediateDirectories: false)
        var config = try object(state.legacyConfigJSON)
        let originalProfiles = config["profiles"] as? [[String: Any]] ?? []
        config["currentProfileId"] = state.currentProfileId as Any? ?? NSNull()
        config["sendDeviceHeaders"] = state.sendDeviceHeaders
        config.removeValue(forKey: "dav")
        if let dav = state.webDAV {
            config["dav"] = ["uri": dav.uri, "user": dav.user, "password": "", "fileName": dav.fileName]
        }
        config["profiles"] = state.profiles.map { profile -> [String: Any] in
            var original = originalProfiles.first { $0["id"] as? String == profile.id } ?? ["autoUpdateDuration": 86_400_000_000]
            original["id"] = profile.id
            original["label"] = profile.label as Any? ?? NSNull()
            original["url"] = profile.url
            original["selectedMap"] = profile.selectedMap
            if let updated = state.subscriptionUpdates[profile.id] {
                original["lastUpdateDate"] = updated.ISO8601Format()
            }
            return original
        }
        try JSONSerialization.data(withJSONObject: config).write(to: stage.appendingPathComponent("config.json"))
        if let patch = state.patchClashConfigJSON {
            try patch.write(to: stage.appendingPathComponent("clashConfig.json"))
        }
        for (id, file) in state.profileYAMLURLs {
            guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
                throw TransferError.invalidBackup
            }
            try FileManager.default.copyItem(at: file, to: profiles.appendingPathComponent(id + ".yaml"))
        }
        if let caches = state.providerCacheDirectory {
            try FileManager.default.copyItem(at: caches, to: profiles.appendingPathComponent("providers", isDirectory: true))
        }
        var slots = try object(state.vpnSlotsJSON)
        slots["profileId"] = state.reserveSlot.profileId as Any? ?? NSNull()
        slots["enabled"] = state.reserveSlot.enabled
        slots["selections"] = state.reserveSlot.selections
        try JSONSerialization.data(withJSONObject: slots).write(to: stage.appendingPathComponent("vpn-slots.json"))
        var sites = try object(state.siteRulesJSON)
        sites["rules"] = state.siteRules.map { ["domain": $0.domain, "route": $0.route] }
        try JSONSerialization.data(withJSONObject: sites).write(to: stage.appendingPathComponent("site-rules.json"))
        var apps = try object(state.appRulesJSON)
        apps["rules"] = state.appRules.map { ["app": $0.app, "route": $0.route] }
        apps["onlyListed"] = state.appRulesOnlyListed
        try JSONSerialization.data(withJSONObject: apps).write(to: stage.appendingPathComponent("app-rules.json"))
        if let dependencies = state.siteDependenciesJSON {
            try dependencies.write(to: stage.appendingPathComponent("site-dependencies.json"))
        }
        let zip = try NativeBackup(homeDirectory: stage, rulesDirectory: stage).exportZIP()
        return try NativeBackupEnvelope.seal(zip, password: password)
    }

    public static func write(_ archive: Data, to destination: URL) throws {
        try NativeBackupEnvelope.validate(archive)
        try NativeBackup.writeArchive(archive, to: destination)
    }

    public static func requiresPassword(for archive: Data) -> Bool {
        archive.starts(with: NativeBackupEnvelope.magic)
    }

    public static func requiresPassword(at archive: URL) throws -> Bool {
        let header = try NativeBackup.readArchive(at: archive, limit: NativeBackupEnvelope.maxSize,
                                                  prefix: NativeBackupEnvelope.prefixLength)
        try NativeBackupEnvelope.validatePrefix(header, allowLegacy: archive.pathExtension.lowercased() != "cvpn")
        return requiresPassword(for: header)
    }

    public static func restoreNewStore(from archive: URL, store: NativeProfileStore, scratch: URL, password: String? = nil) throws {
        let data = try NativeBackup.readArchive(at: archive, limit: NativeBackupEnvelope.maxSize)
        if archive.pathExtension.lowercased() == "cvpn" { try NativeBackupEnvelope.validate(data) }
        try restoreNewStore(from: data, store: store, scratch: scratch, password: password)
    }

    public static func restoreNewStore(from archive: Data, store: NativeProfileStore, scratch: URL, password: String? = nil) throws {
        let zip = try NativeBackupEnvelope.open(archive, password: password)
        let stage = try makeStage(in: scratch)
        defer { try? FileManager.default.removeItem(at: stage) }
        let contents = stage.appendingPathComponent("restored", isDirectory: true)
        try NativeBackup.restore(zip: zip, to: contents, option: .all)
        let home = contents.appendingPathComponent("home", isDirectory: true)
        let profiles = home.appendingPathComponent("profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: profiles, withIntermediateDirectories: true)
        let rules = contents.appendingPathComponent("rules", isDirectory: true)
        try FileManager.default.createDirectory(at: rules, withIntermediateDirectories: true)
        let config = try String(contentsOf: home.appendingPathComponent("config.json"), encoding: .utf8)
        var preferences = ["flutter.config": config]
        if let patch = try? String(contentsOf: home.appendingPathComponent("clashConfig.json"), encoding: .utf8) {
            preferences["flutter.clash_config"] = patch
        }
        let plist = stage.appendingPathComponent("preferences.plist")
        try PropertyListSerialization.data(fromPropertyList: preferences, format: .binary, options: 0).write(to: plist)
        try store.migrate(preferencesCopy: plist, profileDirectory: profiles, rulesDirectory: rules)
    }

    private static func makeStage(in root: URL) throws -> URL {
        let stage = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return stage
    }

    private static func object(_ data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TransferError.invalidBackup }
        return result
    }

    private enum TransferError: LocalizedError {
        case invalidBackup
        var errorDescription: String? { "Не удалось сохранить совместимую резервную копию" }
    }
}
