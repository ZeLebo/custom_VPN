import Foundation
import XCTest
@testable import NativeCore

final class NativeProfileStoreTests: XCTestCase {
    func testSubscriptionRequestsClashProfileUnlessUserAgentIsExplicit() throws {
        let url = try XCTUnwrap(URL(string: "https://subscription.invalid/profile"))
        for override in [nil, "", "  ", "Provider/1.0"] as [String?] {
            let request = NativeSubscription.makeRequest(url, userAgent: override, sendDeviceHeaders: false)
            let agent = try XCTUnwrap(request.value(forHTTPHeaderField: "User-Agent"))
            if override == "Provider/1.0" { XCTAssertEqual(agent, "Provider/1.0") }
            else { XCTAssertTrue(agent.hasPrefix("Clash.Meta ")) }
            XCTAssertNil(request.value(forHTTPHeaderField: "x-hwid"))
            XCTAssertEqual(request.url, url)
        }
    }

    func testMigrationRequiresExplicitDeviceHeaderOptIn() throws {
        for (config, expected) in [("{}", false), (#"{"sendDeviceHeaders":true}"#, true)] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let plist = ["flutter.config": config]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: fixture.preferences)
            try fixture.store.migrate(preferencesCopy: fixture.preferences, profileDirectory: fixture.profiles, rulesDirectory: nil)
            XCTAssertEqual(try fixture.store.load().sendDeviceHeaders, expected)
        }
    }

    func testNativeSubscriptionKeepsLegacyDeviceHeaderPreference() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let plist: [String: Any] = ["flutter.config": "{}", "flutter.sendDeviceHeaders": false]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: fixture.preferences)
        XCTAssertFalse(try fixture.store.load().sendDeviceHeaders)
        try fixture.store.migrate(preferencesCopy: fixture.preferences, profileDirectory: fixture.profiles, rulesDirectory: nil)
        XCTAssertFalse(try fixture.store.load().sendDeviceHeaders)
        try fixture.store.setSendDeviceHeaders(true)
        XCTAssertTrue(try fixture.store.load().sendDeviceHeaders)
        XCTAssertEqual(NativeSubscription.compactDeviceID("abc"), "BA7816BF8F01CFEA")
    }

    func testMigrationPreservesLegacyJSONAndCopiesExistingYAML() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let config = #"""
        {
          "currentProfileId": "main",
          "profiles": [
            {"id":"main","label":"Primary","url":"https://subscription.invalid/example",
             "selectedMap":{"Auto":"Primary server"},"updateMethod":"legacy","future":[true,null]},
            {"id":"reserve","label":null},
            {"id":"uncached","label":"Subscription without a downloaded file"}
          ],
          "appSetting":{"future":true},
          "networkProps":{"routeMode":"config","extra":{"n":9007199254740993}},
          "vpnProps":{"ipv6":false},
          "patchClashConfig":{"tun":{"enable":true}},
          "future":{"verbatim":1.000}
        }
        """#
        let plist = try fixture.writePreferences(config)
        let mainYAML = Data("# original\r\nproxies: []\r\n".utf8)
        let reserveYAML = Data("rules: []\n".utf8)
        try mainYAML.write(to: fixture.profiles.appendingPathComponent("main.yaml"))
        try reserveYAML.write(to: fixture.profiles.appendingPathComponent("reserve.yaml"))
        let slots = try fixture.writeRules("vpn-slots.json", #"""
        { "profileId":"reserve", "enabled":true, "selections":{"reserve":{"Auto":"Backup server"}},
          "futureSlotOption":null }
        """#)
        let site = try fixture.writeRules("site-rules.json", #"{"rules":[{"domain":"example.test","route":"zapret"}]}"#)
        let app = try fixture.writeRules("app-rules.json", #"{"onlyListed":true,"rules":[{"app":"example*","route":"best"}]}"#)
        let dependencies = try fixture.writeRules("site-dependencies.json", #"{"unknownFormat":true}"#)

        try fixture.store.migrate(preferencesCopy: fixture.preferences,
                                  profileDirectory: fixture.profiles, rulesDirectory: fixture.rules)
        try fixture.store.setCurrentProfile("reserve")

        let state = try NativeProfileStore(directory: fixture.home).load()
        XCTAssertEqual(state.currentProfileId, "reserve")
        XCTAssertEqual(state.mainProfile?.id, "reserve")
        XCTAssertEqual(state.profiles.map(\.id), ["main", "reserve", "uncached"])
        XCTAssertEqual(state.profiles.map(\.label), ["Primary", nil, "Subscription without a downloaded file"])
        XCTAssertEqual(state.profiles.first?.url, "https://subscription.invalid/example")
        XCTAssertEqual(state.profiles[1].url, "")
        XCTAssertEqual(state.profiles.first?.selectedMap, ["Auto": "Primary server"])
        XCTAssertEqual(state.profiles[1].selectedMap, [:])
        XCTAssertEqual(state.legacyConfigJSON, Data(config.utf8))
        XCTAssertEqual(try dictionary(state.appSettingJSON)["future"] as? Bool, true)
        XCTAssertEqual(try dictionary(state.networkPropsJSON)["routeMode"] as? String, "config")
        XCTAssertEqual(try dictionary(state.vpnPropsJSON)["ipv6"] as? Bool, false)
        XCTAssertEqual(try dictionary(state.patchClashConfigJSON)["tun"] as? [String: Bool], ["enable": true])
        XCTAssertEqual(state.reserveSlot.profileId, "reserve")
        XCTAssertTrue(state.reserveSlot.enabled)
        XCTAssertEqual(state.reserveSlot.selectedMap, ["Auto": "Backup server"])
        XCTAssertEqual(state.siteRules, [.init(domain: "example.test", route: "zapret")])
        XCTAssertEqual(state.appRules, [.init(app: "example*", route: "best")])
        XCTAssertTrue(state.appRulesOnlyListed)
        XCTAssertEqual(state.vpnSlotsJSON, slots)
        XCTAssertEqual(state.siteRulesJSON, site)
        XCTAssertEqual(state.appRulesJSON, app)
        XCTAssertEqual(state.siteDependenciesJSON, dependencies)

        let mainURL = try XCTUnwrap(state.profileYAMLURLs["main"])
        XCTAssertTrue(mainURL.path.hasPrefix(fixture.home.path + "/"))
        XCTAssertEqual(mainURL.lastPathComponent, "main.yaml")
        XCTAssertEqual(try Data(contentsOf: mainURL), mainYAML)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(state.profileYAMLURLs["reserve"])), reserveYAML)
        XCTAssertNil(state.profileYAMLURLs["uncached"])
        XCTAssertEqual(try Data(contentsOf: fixture.profiles.appendingPathComponent("main.yaml")), mainYAML)
        XCTAssertEqual(try Data(contentsOf: fixture.preferences), plist)
    }

    func testProviderCacheMigrationPreservesShapeAndBytesForKnownProfiles() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let config = #"""
        {"currentProfileId":"main","profiles":[{"id":"main"},{"id":"reserve"}],
         "sendDeviceHeaders":false,"dav":{"uri":"https://backup.invalid/dav","fileName":"fixture.zip"}}
        """#
        _ = try fixture.writePreferences(config)
        let hash = "0123456789abcdef0123456789abcdef"
        let payloads = [
            "main/proxies/\(hash)": Data("proxies: []\n".utf8),
            "main/rules/\(hash)": Data([0, 0xFF, 1, 0x80]),
            "reserve/proxies/\(hash)": Data("proxies: [reserve]\n".utf8)
        ]
        let source = fixture.profiles.appendingPathComponent("providers", isDirectory: true)
        for (path, data) in payloads {
            let file = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let orphan = source.appendingPathComponent("orphan/proxies/\(hash)")
        try FileManager.default.createDirectory(at: orphan.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: orphan)

        XCTAssertNil(try fixture.store.load().providerCacheDirectory)
        try fixture.migrate()
        try fixture.store.setCurrentProfile("reserve")

        let state = try NativeProfileStore(directory: fixture.home).load()
        let destination = try XCTUnwrap(state.providerCacheDirectory)
        XCTAssertEqual(destination.path, fixture.home.appendingPathComponent("profile-store/providers").path)
        XCTAssertEqual(state.currentProfileId, "reserve")
        XCTAssertEqual(state.legacyConfigJSON, Data(config.utf8))
        XCTAssertFalse(state.sendDeviceHeaders)
        XCTAssertEqual(state.webDAV?.fileName, "fixture.zip")
        for (path, data) in payloads {
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(path)), data)
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent(path)), data)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("orphan").path))
        XCTAssertEqual(try Data(contentsOf: orphan), Data("orphan".utf8))
    }

    func testProviderCacheMigrationSkipsLinksUnexpectedNamesAndOversizeFiles() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.writePreferences(#"{"profiles":[{"id":"main"},{"id":"linked"}]}"#)
        let files = FileManager.default
        let outside = fixture.root.appendingPathComponent("outside", isDirectory: true)
        let outsideProxies = outside.appendingPathComponent("proxies", isDirectory: true)
        let proxies = fixture.profiles.appendingPathComponent("providers/main/proxies", isDirectory: true)
        try files.createDirectory(at: proxies, withIntermediateDirectories: true)
        try files.createDirectory(at: outsideProxies, withIntermediateDirectories: true)
        let validName = String(repeating: "1", count: 32)
        let bytes = Data("cached\n".utf8)
        try bytes.write(to: proxies.appendingPathComponent(validName))
        let outsideFile = outsideProxies.appendingPathComponent(validName)
        try bytes.write(to: outsideFile)

        try files.createSymbolicLink(at: proxies.appendingPathComponent(String(repeating: "2", count: 32)),
                                     withDestinationURL: outsideFile)
        try files.linkItem(at: outsideFile, to: proxies.appendingPathComponent(String(repeating: "3", count: 32)))
        try files.createDirectory(at: proxies.appendingPathComponent(String(repeating: "4", count: 32)),
                                  withIntermediateDirectories: false)
        try bytes.write(to: proxies.appendingPathComponent(String(repeating: "A", count: 32)))
        try bytes.write(to: proxies.appendingPathComponent(validName + ".yaml"))
        try files.createSymbolicLink(at: fixture.profiles.appendingPathComponent("providers/main/rules"),
                                     withDestinationURL: outsideProxies)
        try files.createSymbolicLink(at: fixture.profiles.appendingPathComponent("providers/linked"),
                                     withDestinationURL: outside)
        let oversize = proxies.appendingPathComponent(String(repeating: "5", count: 32))
        try Data().write(to: oversize)
        let writer = try FileHandle(forWritingTo: oversize)
        try writer.truncate(atOffset: 32 * 1024 * 1024 + 1)
        try writer.close()

        try fixture.migrate()

        let destination = try XCTUnwrap(fixture.store.load().providerCacheDirectory)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), ["main"])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.appendingPathComponent("main").path), ["proxies"])
        let copied = destination.appendingPathComponent("main/proxies")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: copied.path), [validName])
        XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent(validName)), bytes)
        XCTAssertEqual(try Data(contentsOf: outsideFile), bytes)
    }

    func testProviderCacheDirectoryIsAbsentWhenLegacyCacheRootIsLinked() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.writePreferences(#"{"profiles":[{"id":"main"}]}"#)
        let outside = fixture.root.appendingPathComponent("outside", isDirectory: true)
        let cache = outside.appendingPathComponent("main/proxies", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("outside\n".utf8).write(to: cache.appendingPathComponent(String(repeating: "1", count: 32)))
        try FileManager.default.createSymbolicLink(at: fixture.profiles.appendingPathComponent("providers"),
                                                  withDestinationURL: outside)

        try fixture.migrate()

        let state = try fixture.store.load()
        XCTAssertEqual(state.profiles.map(\.id), ["main"])
        XCTAssertNil(state.providerCacheDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("profile-store/providers").path))
    }

    func testLegacySeparatePatchTakesPrecedenceAndMissingRulesDefaultToEmpty() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let patch = #"{"mixed-port":7891,"future":null}"#
        _ = try fixture.writePreferences(#"{"patchClashConfig":{"mixed-port":7890}}"#, patch: patch)

        try fixture.store.migrate(preferencesCopy: fixture.preferences,
                                  profileDirectory: fixture.profiles, rulesDirectory: nil)

        let state = try fixture.store.load()
        XCTAssertEqual(state.patchClashConfigJSON, Data(patch.utf8))
        XCTAssertNil(state.currentProfileId)
        XCTAssertNil(state.reserveSlot.profileId)
        XCTAssertFalse(state.reserveSlot.enabled)
        XCTAssertTrue(state.reserveSlot.selections.isEmpty)
        XCTAssertTrue(state.siteRules.isEmpty)
        XCTAssertTrue(state.appRules.isEmpty)
        XCTAssertFalse(state.appRulesOnlyListed)
    }

    func testMalformedRulesAbortMigrationAndObsoletePatchCanFallBack() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let config = #"{"patchClashConfig":{"mixed-port":7890}}"#
        _ = try fixture.writePreferences(config, patch: "obsolete broken entry")
        _ = try fixture.writeRules("site-rules.json", #"{"rules":{}}"#)
        XCTAssertThrowsError(try fixture.store.migrate(preferencesCopy: fixture.preferences,
                                                       profileDirectory: fixture.profiles, rulesDirectory: fixture.rules))
        XCTAssertNil(try fixture.store.load().legacyConfigJSON)

        _ = try fixture.writeRules("site-rules.json", #"{"rules":[]}"#)
        try fixture.store.migrate(preferencesCopy: fixture.preferences,
                                  profileDirectory: fixture.profiles, rulesDirectory: fixture.rules)
        let state = try fixture.store.load()
        XCTAssertEqual(try dictionary(state.patchClashConfigJSON)["mixed-port"] as? Int, 7890)
        XCTAssertEqual(state.legacyConfigJSON, Data(config.utf8))
    }

    func testIsolatedEditsPreserveLegacyDataAndOtherSettings() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let config = #"{"currentProfileId":"primary","profiles":[{"id":"primary"},{"id":"backup","selectedMap":{"old":"main"}}]}"#
        _ = try fixture.writePreferences(config)
        _ = try fixture.writeRules("vpn-slots.json", #"""
        {"profileId":"backup","enabled":true,"selections":{"primary":{"g":"kept"},"backup":{"old":"reserve"}},"future":7}
        """#)
        _ = try fixture.writeRules("site-rules.json", #"""
        {"rules":[{"domain":"example.test","route":"vpn","entryFuture":true},{"domain":"gone.test","route":"direct"}],
         "future":[1,2]}
        """#)
        _ = try fixture.writeRules("app-rules.json", #"""
        {"onlyListed":false,"rules":[{"app":"curl","route":"direct","entryFuture":"kept"}],"future":"kept"}
        """#)
        try fixture.store.migrate(preferencesCopy: fixture.preferences,
                                  profileDirectory: fixture.profiles, rulesDirectory: fixture.rules)

        try fixture.store.setSelectedMap(["Main": "new"], forProfile: "backup")
        try fixture.store.setReserveSelectedMap(["Reserve": "new"], forProfile: "backup")
        try fixture.store.setReserve(profileId: "primary", enabled: false)
        try fixture.store.setSiteRules([.init(domain: "example.test", route: "block")])
        try fixture.store.setAppRules([.init(app: "curl", route: "reserve")], onlyListed: true)

        var state = try fixture.store.load()
        XCTAssertEqual(state.currentProfileId, "primary")
        XCTAssertEqual(state.profiles.last?.selectedMap, ["Main": "new"])
        XCTAssertEqual(state.reserveSlot.profileId, "primary")
        XCTAssertFalse(state.reserveSlot.enabled)
        XCTAssertEqual(state.reserveSlot.selectedMap, ["g": "kept"])
        XCTAssertEqual(state.reserveSlot.selections["backup"], ["Reserve": "new"])
        XCTAssertEqual(try dictionary(state.vpnSlotsJSON)["future"] as? Int, 7)
        XCTAssertEqual(state.siteRules, [.init(domain: "example.test", route: "block")])
        let site = try dictionary(state.siteRulesJSON)
        XCTAssertEqual(site["future"] as? [Int], [1, 2])
        XCTAssertEqual((site["rules"] as? [[String: Any]])?.first?["entryFuture"] as? Bool, true)
        XCTAssertEqual(state.appRules, [.init(app: "curl", route: "reserve")])
        XCTAssertTrue(state.appRulesOnlyListed)
        let app = try dictionary(state.appRulesJSON)
        XCTAssertEqual(app["future"] as? String, "kept")
        XCTAssertEqual((app["rules"] as? [[String: Any]])?.first?["entryFuture"] as? String, "kept")

        try fixture.store.setReserve(profileId: nil, enabled: false)
        state = try fixture.store.load()
        XCTAssertNil(state.reserveSlot.profileId)
        XCTAssertFalse(state.reserveSlot.enabled)
        XCTAssertEqual(state.reserveSlot.selections.count, 2)
        XCTAssertEqual(state.legacyConfigJSON, Data(config.utf8))
        XCTAssertThrowsError(try fixture.store.setReserve(profileId: nil, enabled: true))
        XCTAssertThrowsError(try fixture.store.setSelectedMap([:], forProfile: "missing"))
        XCTAssertThrowsError(try fixture.store.setCurrentProfile("../escape"))
    }

    func testImportSelectsFirstProfileAndKeepsExistingStateOnMigration() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = fixture.root.appendingPathComponent("original.yml")
        let bytes = Data("proxies: []\r\n# keep this comment\r\n".utf8)
        try bytes.write(to: source)
        XCTAssertTrue(try fixture.store.load().profiles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.path))

        let first = try fixture.store.importYAML(from: source, label: "First")
        let subscription = "https://subscription.invalid/example%2Fname?token=synthetic"
        let second = try fixture.store.importYAML(from: source, label: "Second", subscriptionURL: subscription)
        XCTAssertNotEqual(first, second)
        let before = try fixture.store.load()
        XCTAssertEqual(before.currentProfileId, first)
        XCTAssertEqual(before.profiles.map(\.label), ["First", "Second"])
        XCTAssertEqual(before.profiles.map(\.url), ["", subscription])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(before.profileYAMLURLs[second])), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertThrowsError(try fixture.store.setCurrentProfile("unknown"))

        _ = try fixture.writePreferences(#"{"profiles":[]}"#)
        XCTAssertThrowsError(try fixture.store.migrate(preferencesCopy: fixture.preferences,
                                                       profileDirectory: fixture.profiles, rulesDirectory: nil)) {
            XCTAssertEqual($0 as? NativeProfileStore.StoreError, .destinationExists)
        }
        XCTAssertEqual(try fixture.store.load().profiles.map(\.id), [first, second])
        XCTAssertEqual(try fixture.store.load().currentProfileId, first)
    }

    func testSubscriptionRefreshPersistsSeparatelyForEachProfile() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = fixture.home.deletingLastPathComponent().appendingPathComponent("example.yaml")
        try "rules: [MATCH,DIRECT]".write(to: source, atomically: true, encoding: .utf8)
        let local = try fixture.store.importYAML(from: source, label: "Local")
        let sub = try fixture.store.importYAML(from: source, label: "Subscription", subscriptionURL: "https://example.test/sub")
        let initial = try fixture.store.load()
        XCTAssertNotNil(initial.subscriptionUpdates[sub])
        XCTAssertNil(initial.subscriptionUpdates[local])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try fixture.store.recordSubscriptionUpdate(for: sub, at: now)
        let readBack = try NativeProfileStore(directory: fixture.home).load()
        XCTAssertEqual(readBack.subscriptionUpdates, [sub: now])
        XCTAssertEqual(readBack.currentProfileId, local)

        try fixture.store.updateProfile(id: sub, label: "Renamed Sub", url: "https://new.example.invalid/sub")
        let renamed = try fixture.store.load()
        XCTAssertEqual(renamed.profiles.first { $0.id == sub }?.label, "Renamed Sub")
        XCTAssertEqual(renamed.profiles.first { $0.id == sub }?.url, "https://new.example.invalid/sub")

        try fixture.store.setReserve(profileId: sub, enabled: true)
        try fixture.store.deleteProfile(id: sub)
        let afterDelete = try fixture.store.load()
        XCTAssertFalse(afterDelete.profiles.contains { $0.id == sub })
        XCTAssertFalse(afterDelete.reserveSlot.enabled)
        XCTAssertNil(afterDelete.reserveSlot.profileId)

        try fixture.store.setSiteRules([
            .init(domain: "active.example.org", route: "vpn", enabled: true),
            .init(domain: "paused.example.org", route: "vpn", enabled: false),
        ])
        let withDisabled = try fixture.store.load()
        XCTAssertEqual(withDisabled.siteRules.count, 2)
        XCTAssertEqual(withDisabled.siteRules.first { $0.domain == "paused.example.org" }?.enabled, false)

        try fixture.store.setSiteRules([
            .init(domain: "active.example.org", route: "vpn", enabled: true),
            .init(domain: "paused.example.org", route: "vpn", enabled: true),
        ])
        let reEnabled = try fixture.store.load()
        XCTAssertEqual(reEnabled.siteRules.first { $0.domain == "paused.example.org" }?.enabled, true)
    }

    func testReplaceYAMLKeepsInitialProfileStateAndPublishesAtStableURL() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let config = #"""
        {"currentProfileId":"initial","profiles":[{"id":"initial","label":"Original",
        "url":"https://subscription.invalid/example","selectedMap":{"Auto":"Primary"}},{"id":"uncached"}]}
        """#
        _ = try fixture.writePreferences(config)
        let original = Data("proxies: []\n".utf8)
        let replacement = Data("# refreshed\r\nproxies: []\r\n".utf8)
        let source = fixture.profiles.appendingPathComponent("initial.yaml")
        let candidate = fixture.root.appendingPathComponent("candidate.yaml")
        try original.write(to: source)
        try replacement.write(to: candidate)
        try fixture.migrate()
        let before = try fixture.store.load()
        let originalURL = try XCTUnwrap(before.profileYAMLURLs["initial"])
        let openReader = try FileHandle(forReadingFrom: originalURL)
        defer { try? openReader.close() }

        try fixture.store.replaceYAML(forProfile: "initial", from: candidate)
        try fixture.store.replaceYAML(forProfile: "uncached", from: candidate)

        let after = try NativeProfileStore(directory: fixture.home).load()
        XCTAssertEqual(after.currentProfileId, before.currentProfileId)
        XCTAssertEqual(after.profiles.map(\.id), before.profiles.map(\.id))
        XCTAssertEqual(after.mainProfile?.label, before.mainProfile?.label)
        XCTAssertEqual(after.mainProfile?.url, before.mainProfile?.url)
        XCTAssertEqual(after.mainProfile?.selectedMap, ["Auto": "Primary"])
        XCTAssertEqual(after.legacyConfigJSON, Data(config.utf8))
        XCTAssertEqual(after.profileYAMLURLs["initial"], originalURL)
        XCTAssertEqual(try openReader.readToEnd(), original)
        XCTAssertEqual(try Data(contentsOf: originalURL), replacement)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(after.profileYAMLURLs["uncached"])), replacement)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: candidate), replacement)
    }

    func testReplaceYAMLRejectsInvalidIDsAndLinkedFiles() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let candidate = fixture.root.appendingPathComponent("candidate.yaml")
        let linkedCandidate = fixture.root.appendingPathComponent("linked-candidate.yaml")
        let outside = fixture.root.appendingPathComponent("outside.yaml")
        let original = Data("proxies: []\n".utf8)
        let outsideBytes = Data("outside\n".utf8)
        try original.write(to: candidate)
        try outsideBytes.write(to: outside)
        try FileManager.default.createSymbolicLink(at: linkedCandidate, withDestinationURL: candidate)
        let id = try fixture.store.importYAML(from: candidate, label: "Existing")
        let yaml = try XCTUnwrap(fixture.store.load().profileYAMLURLs[id])

        XCTAssertThrowsError(try fixture.store.replaceYAML(forProfile: "../escape", from: candidate)) {
            XCTAssertEqual($0 as? NativeProfileStore.StoreError, .invalidProfileID)
        }
        XCTAssertThrowsError(try fixture.store.replaceYAML(forProfile: "missing", from: candidate)) {
            XCTAssertEqual($0 as? NativeProfileStore.StoreError, .unknownProfile)
        }
        XCTAssertThrowsError(try fixture.store.replaceYAML(forProfile: id, from: linkedCandidate)) {
            XCTAssertEqual($0 as? NativeProfileStore.StoreError, .unsafeFile)
        }
        XCTAssertEqual(try Data(contentsOf: yaml), original)

        try FileManager.default.removeItem(at: yaml)
        try FileManager.default.createSymbolicLink(at: yaml, withDestinationURL: outside)
        XCTAssertThrowsError(try fixture.store.replaceYAML(forProfile: id, from: candidate)) {
            XCTAssertEqual($0 as? NativeProfileStore.StoreError, .unsafeFile)
        }
        XCTAssertEqual(try Data(contentsOf: outside), outsideBytes)
    }

    func testNetworkSettingsMergePatchAndPreserveMigratedProfile() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let config = #"""
        {"currentProfileId":"initial","profiles":[{"id":"initial","selectedMap":{"Auto":"Node"}}],
        "appSetting":{"overrideNetworkSettings":false,"future":{"keep":true}},"overrideDns":true,
        "networkProps":{"routeMode":"config","future":"keep"},"patchClashConfig":{"mixed-port":7000}}
        """#
        let patch = #"{"mixed-port":7890,"tun":{"enable":false,"future":"keep"},"future":{"keep":[1,2]}}"#
        _ = try fixture.writePreferences(config, patch: patch)
        try fixture.migrate()
        let initial = try fixture.store.load()
        XCTAssertEqual(initial.currentProfileId, "initial")
        XCTAssertFalse(initial.overrideNetworkSettings)
        XCTAssertTrue(initial.overrideDNS)
        XCTAssertEqual(initial.patchClashConfigJSON, Data(patch.utf8))

        try fixture.store.setNetworkSettings(patch: ["tun": ["enable": true], "mode": "rule"],
                                             overrideNetworkSettings: true, overrideDNS: false)
        try fixture.store.setNetworkSettings(patch: ["mixed-port": 7891],
                                             overrideNetworkSettings: true, overrideDNS: false)
        XCTAssertThrowsError(try fixture.store.setNetworkSettings(patch: ["bad": Double.infinity],
                                                                  overrideNetworkSettings: false, overrideDNS: true)) {
            XCTAssertEqual($0 as? NativeProfileStore.StoreError, .invalidJSON)
        }
        let state = try NativeProfileStore(directory: fixture.home).load()
        XCTAssertEqual(state.currentProfileId, "initial")
        XCTAssertEqual(state.mainProfile?.selectedMap, ["Auto": "Node"])
        XCTAssertTrue(state.overrideNetworkSettings)
        XCTAssertFalse(state.overrideDNS)
        XCTAssertEqual(state.legacyConfigJSON, Data(config.utf8))
        XCTAssertEqual(state.networkPropsJSON, initial.networkPropsJSON)

        let app = try dictionary(state.appSettingJSON)
        XCTAssertEqual(app["overrideNetworkSettings"] as? Bool, true)
        XCTAssertEqual(app["future"] as? [String: Bool], ["keep": true])
        let updatedPatch = try dictionary(state.patchClashConfigJSON)
        XCTAssertEqual(updatedPatch["mixed-port"] as? Int, 7891)
        XCTAssertEqual(updatedPatch["mode"] as? String, "rule")
        XCTAssertEqual((updatedPatch["tun"] as? [String: Any])?["enable"] as? Bool, true)
        XCTAssertEqual((updatedPatch["tun"] as? [String: Any])?["future"] as? String, "keep")
        XCTAssertEqual(updatedPatch["future"] as? [String: [Int]], ["keep": [1, 2]])
    }

    func testUnsafeLegacyProfilesAbortMigrationAndAllowRetry() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for id in ["../escape", #"nested\child"#, "/absolute"] {
            let config = try JSONSerialization.data(withJSONObject: ["profiles": [["id": "safe"], ["id": id]]])
            _ = try fixture.writePreferences(String(decoding: config, as: UTF8.self))
            XCTAssertThrowsError(try fixture.migrate()) {
                XCTAssertEqual($0 as? NativeProfileStore.StoreError, .invalidProfileID)
            }
        }
        _ = try fixture.writePreferences(#"{"profiles":[{"id":"safe"},{"id":"SAFE"}]}"#)
        XCTAssertThrowsError(try fixture.migrate()) {
            XCTAssertEqual($0 as? NativeProfileStore.StoreError, .duplicateProfileID)
        }

        _ = try fixture.writePreferences(#"{"profiles":[{"id":"safe"},{"id":"link"}]}"#)
        let bytes = Data("proxies: []\n".utf8)
        let outside = fixture.root.appendingPathComponent("outside.yaml")
        let link = fixture.profiles.appendingPathComponent("link.yaml")
        try bytes.write(to: fixture.profiles.appendingPathComponent("safe.yaml"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        // Reject dangling as well as live links.
        XCTAssertThrowsError(try fixture.migrate())
        try bytes.write(to: outside)
        XCTAssertThrowsError(try fixture.migrate())
        try FileManager.default.removeItem(at: link)

        try FileManager.default.linkItem(at: outside, to: link)
        XCTAssertThrowsError(try fixture.migrate()) {
            XCTAssertEqual($0 as? NativeProfileStore.StoreError, .unsafeFile)
        }
        XCTAssertTrue(try fixture.store.load().profiles.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.home.path), [])
        XCTAssertEqual(try Data(contentsOf: outside), bytes)

        try FileManager.default.removeItem(at: link)
        try fixture.migrate()
        XCTAssertEqual(try fixture.store.load().profiles.map(\.id), ["safe", "link"])
        XCTAssertEqual(try fixture.store.load().profileYAMLURLs.keys.sorted(), ["safe"])
    }

    func testRejectsLinkedProfileDirectoryAndNonlocalOrLinkedImport() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.writePreferences(#"{"profiles":[{"id":"safe"}]}"#)
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.profiles)
        XCTAssertThrowsError(try fixture.store.migrate(preferencesCopy: fixture.preferences,
                                                       profileDirectory: alias, rulesDirectory: nil))

        let source = fixture.profiles.appendingPathComponent("safe.yaml")
        try Data("proxies: []\n".utf8).write(to: source)
        let link = fixture.root.appendingPathComponent("linked.yml")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try fixture.store.importYAML(from: link, label: "Linked"))
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/profile.yaml"))
        XCTAssertThrowsError(try fixture.store.importYAML(from: remote, label: "Remote")) {
            XCTAssertEqual($0 as? NativeProfileStore.StoreError, .localFileRequired)
        }
        let blank = fixture.root.appendingPathComponent("blank.yaml")
        try Data("  \n".utf8).write(to: blank)
        XCTAssertThrowsError(try fixture.store.importYAML(from: blank, label: "Blank"))
        XCTAssertTrue(try fixture.store.load().profiles.isEmpty)
    }

    func testConcurrentImportsKeepBothProfiles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = fixture.root.appendingPathComponent("source.yaml")
        try Data("proxies: []\n".utf8).write(to: source)
        let home = fixture.home
        let ids = try await withThrowingTaskGroup(of: String.self) { group in
            for label in ["One", "Two"] {
                group.addTask { try NativeProfileStore(directory: home).importYAML(from: source, label: label) }
            }
            var ids: [String] = []
            for try await id in group { ids.append(id) }
            return ids
        }
        let state = try fixture.store.load()
        XCTAssertEqual(Set(state.profiles.map(\.id)), Set(ids))
        XCTAssertEqual(Set(state.profileYAMLURLs.keys), Set(ids))
        XCTAssertTrue(ids.contains(try XCTUnwrap(state.currentProfileId)))
    }

    private func dictionary(_ bytes: Data?) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(bytes)) as? [String: Any])
    }

    private struct Fixture {
        let root: URL
        var home: URL { root.appendingPathComponent("native") }
        var profiles: URL { root.appendingPathComponent("profiles") }
        var rules: URL { root.appendingPathComponent("rules") }
        var preferences: URL { root.appendingPathComponent("preferences-copy.plist") }
        var store: NativeProfileStore { NativeProfileStore(directory: home) }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: profiles, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: rules, withIntermediateDirectories: false)
        }

        func writePreferences(_ config: String, patch: String? = nil) throws -> Data {
            var values = ["flutter.config": config]
            values["flutter.clash_config"] = patch
            let bytes = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
            try bytes.write(to: preferences)
            return bytes
        }

        func writeRules(_ name: String, _ json: String) throws -> Data {
            let bytes = Data(json.utf8)
            try bytes.write(to: rules.appendingPathComponent(name))
            return bytes
        }

        func migrate() throws {
            try store.migrate(preferencesCopy: preferences, profileDirectory: profiles, rulesDirectory: nil)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
