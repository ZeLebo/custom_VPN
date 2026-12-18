import Foundation
import XCTest
@testable import NativeCore

final class NativeProfileTransferTests: XCTestCase {
    private let password = "Копия-профиля"

    func testNativeArchiveRestoresProfilesSlotsAndRulesToNewStore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("source.yaml")
        try "rules: [MATCH,DIRECT]".write(to: fixture, atomically: true, encoding: .utf8)
        let original = NativeProfileStore(directory: directory.appendingPathComponent("original"))
        let main = try original.importYAML(from: fixture, label: "MAIN")
        let reserve = try original.importYAML(from: fixture, label: "RESERV")
        try original.setReserve(profileId: reserve, enabled: true)
        try original.setSiteRules([.init(domain: "youtube.com", route: "best")])
        try original.setAppRules([.init(app: "Safari", route: "vpn")], onlyListed: true)
        try original.setWebDAV(.init(uri: "https://example.test/dav/", user: "user", password: "fixture-secret"))
        let archive = directory.appendingPathComponent("backup.cvpn")
        let sealed = try NativeProfileTransfer.export(state: original.load(), scratch: directory, password: password)
        XCTAssertTrue(NativeProfileTransfer.requiresPassword(for: sealed))
        for value in ["youtube.com", "rules: [MATCH,DIRECT]", "config.json", password] {
            XCTAssertNil(sealed.range(of: Data(value.utf8)))
        }
        try Data().write(to: archive)
        try NativeProfileTransfer.write(sealed, to: archive)
        XCTAssertTrue(try NativeProfileTransfer.requiresPassword(at: archive))
        let attributes = try FileManager.default.attributesOfItem(atPath: archive.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)

        let restored = NativeProfileStore(directory: directory.appendingPathComponent("restored"))
        XCTAssertThrowsError(try NativeProfileTransfer.restoreNewStore(from: archive, store: restored, scratch: directory))
        XCTAssertThrowsError(try NativeProfileTransfer.restoreNewStore(from: sealed, store: restored, scratch: directory,
                                                                      password: "wrong password"))
        XCTAssertTrue(try restored.load().profiles.isEmpty)
        try NativeProfileTransfer.restoreNewStore(from: archive, store: restored, scratch: directory, password: password)
        let result = try restored.load()
        XCTAssertEqual(result.currentProfileId, main)
        XCTAssertEqual(result.profiles.map(\.label), ["MAIN", "RESERV"])
        XCTAssertEqual(result.reserveSlot.profileId, reserve)
        XCTAssertTrue(result.reserveSlot.enabled)
        XCTAssertEqual(result.siteRules, [.init(domain: "youtube.com", route: "best")])
        XCTAssertEqual(result.appRules, [.init(app: "Safari", route: "vpn")])
        XCTAssertTrue(result.appRulesOnlyListed)
        XCTAssertEqual(result.webDAV?.uri, "https://example.test/dav/")
        XCTAssertEqual(result.webDAV?.password, "")
        XCTAssertEqual(try original.load().webDAV?.password, "fixture-secret")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(result.profileYAMLURLs[main])), try Data(contentsOf: fixture))
    }

    func testV1KeyDerivationAndAuthenticatedHeader() throws {
        // Independent PBKDF2-SHA256 and AES-256-GCM vector, salt 00...0f, nonce 00...0b.
        let vector = try XCTUnwrap(Data(base64Encoded: "Q1ZQTgEAAQIDBAUGBwgJCgsMDQ4PAAECAwQFBgcICQoLfuOZ4Ksv0HCxgqStr+MzB4zNFpY0wJY="))
        let plaintext = Data("fixture".utf8)
        XCTAssertEqual(try NativeBackupEnvelope.open(vector, password: password), plaintext)
        for offset in [0, 4, 5, 21, 33, vector.count - 1] {
            var corrupted = vector
            corrupted[offset] ^= 1
            XCTAssertThrowsError(try NativeBackupEnvelope.open(corrupted, password: password))
        }
        XCTAssertThrowsError(try NativeBackupEnvelope.open(vector.prefix(20), password: password))
        XCTAssertThrowsError(try NativeBackupEnvelope.seal(plaintext, password: "short"))
        XCTAssertThrowsError(try NativeBackupEnvelope.seal(plaintext, password: String(repeating: " ", count: 12)))
        let first = try NativeBackupEnvelope.seal(plaintext, password: password)
        let second = try NativeBackupEnvelope.seal(plaintext, password: password)
        XCTAssertNotEqual(first[5..<21], second[5..<21])
        XCTAssertNotEqual(first[21..<33], second[21..<33])
    }

    func testReadOnlyLegacyZIPAndRemovalOfIncompleteDAVCredentials() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = Data(#"{"profiles":[{"id":"main"}],"dav":{"password":"legacy-fixture-secret"}}"#.utf8)
        try config.write(to: directory.appendingPathComponent("config.json"))
        let legacy = try NativeBackup(homeDirectory: directory, rulesDirectory: directory).exportZIP()
        let archive = directory.appendingPathComponent("old.zip")
        try legacy.write(to: archive)
        XCTAssertFalse(try NativeProfileTransfer.requiresPassword(at: archive))
        let store = NativeProfileStore(directory: directory.appendingPathComponent("store"))
        let disguised = directory.appendingPathComponent("disguised.cvpn")
        XCTAssertThrowsError(try NativeProfileTransfer.write(legacy, to: disguised))
        try legacy.write(to: disguised)
        XCTAssertThrowsError(try NativeProfileTransfer.requiresPassword(at: disguised))
        XCTAssertThrowsError(try NativeProfileTransfer.restoreNewStore(from: disguised, store: store, scratch: directory))
        XCTAssertThrowsError(try NativeProfileTransfer.restoreNewStore(from: archive, store: store, scratch: directory,
                                                                      password: password))
        try NativeProfileTransfer.restoreNewStore(from: archive, store: store, scratch: directory)
        let state = try store.load()
        XCTAssertEqual(state.profiles.map(\.id), ["main"])
        XCTAssertNil(state.webDAV)
        let encrypted = try NativeProfileTransfer.export(state: state, scratch: directory, password: password)
        let zip = try NativeBackupEnvelope.open(encrypted, password: password)
        XCTAssertNil(zip.range(of: Data("legacy-fixture-secret".utf8)))
    }

    func testRejectOversizedOrSymlinkedArchivesBeforePrompt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = directory.appendingPathComponent("backup.cvpn")
        try Data("CVPN".utf8).write(to: archive)
        let link = directory.appendingPathComponent("symlink")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: archive)
        XCTAssertThrowsError(try NativeProfileTransfer.requiresPassword(at: link))
        let handle = try FileHandle(forWritingTo: archive)
        try handle.truncate(atOffset: UInt64(NativeBackupEnvelope.maxSize) + 1)
        try handle.close()
        XCTAssertThrowsError(try NativeProfileTransfer.requiresPassword(at: archive)) {
            XCTAssertEqual($0 as? NativeBackup.BackupError, .limitExceeded)
        }
    }
}
