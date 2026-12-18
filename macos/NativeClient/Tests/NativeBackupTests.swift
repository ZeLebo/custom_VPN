import Foundation
import XCTest
@testable import NativeCore

final class NativeBackupTests: XCTestCase {
    private let manager = FileManager.default
    private let config = Data(#"{"currentProfileId":"main","profiles":[{"id":"main","label":"Primary","url":"synthetic","providerHeaders":{"Placeholder":"value"}}],"overrideDns":true}"#.utf8)
    private let clash = Data(#"{"mode":"rule"}"#.utf8)
    private let profile = Data("mode: rule\n".utf8)
    private let ruleFiles = ["app-rules.json", "site-rules.json", "vpn-slots.json", "site-dependencies.json"]

    func testExportAndFullRestorePreserveLegacyFiles() throws {
        try withFixture { root, home, rules in
            try write(config, to: home, "config.json")
            try write(clash, to: home, "clashConfig.json")
            try write(profile, to: home, "profiles/main.yaml")
            try write(profile, to: home, "profiles/providers/данные/remote.yaml")
            try write(Data(), to: home, "profiles/empty.yaml")
            try write(Data("unrelated".utf8), to: home, "preferences.txt")
            for name in ruleFiles {
                try write(Data(#"{"rules":[]}"#.utf8), to: rules, name)
            }
            try write(Data(), to: rules, "cache.json")
            let archive = root.appendingPathComponent("backup.zip")
            try NativeBackup(homeDirectory: home, rulesDirectory: rules).exportZIP().write(to: archive)
            try run("/usr/bin/unzip", ["-tq", archive.path], in: root)

            let inspection = try NativeBackup.inspect(zipAt: archive)
            XCTAssertEqual(inspection.profileFileCount, 3)
            XCTAssertEqual(inspection.ruleFiles, ruleFiles)
            XCTAssertTrue(inspection.hasLegacyClashConfig)

            let stage = root.appendingPathComponent("stage")
            try NativeBackup.restore(zipAt: archive, to: stage, option: .all)
            for path in [
                "home/config.json", "home/clashConfig.json", "home/profiles/main.yaml",
                "home/profiles/providers/данные/remote.yaml", "home/profiles/empty.yaml"
            ] {
                XCTAssertEqual(
                    try Data(contentsOf: stage.appendingPathComponent(path)),
                    try Data(contentsOf: root.appendingPathComponent(path))
                )
            }
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: stage.appendingPathComponent("rules").path).sorted(),
                           ruleFiles.sorted())
            for name in ruleFiles {
                XCTAssertEqual(
                    try Data(contentsOf: stage.appendingPathComponent("rules/" + name)),
                    try Data(contentsOf: rules.appendingPathComponent(name))
                )
            }
            XCTAssertFalse(manager.fileExists(atPath: stage.appendingPathComponent("home/preferences.txt").path))
        }
    }

    func testProfilesOnlyRestoresFromDeflatedZIP() throws {
        try withFixture { root, home, _ in
            try write(config, to: home, "config.json")
            try write(clash, to: home, "clashConfig.json")
            let deflatedProfile = Data(repeating: 65, count: 32_768)
            try write(deflatedProfile, to: home, "profiles/main.yaml")
            try write(Data(#"{"rules":[]}"#.utf8), to: home, "customvpn/app-rules.json")
            let archive = try zip(["config.json", "clashConfig.json", "profiles", "customvpn"], in: home, output: root)

            let stage = root.appendingPathComponent("stage")
            try NativeBackup.restore(zipAt: archive, to: stage, option: .onlyProfiles)
            let stagedBytes = try Data(contentsOf: stage.appendingPathComponent("home/config.json"))
            let staged = try XCTUnwrap(JSONSerialization.jsonObject(with: stagedBytes) as? NSDictionary)
            let original = try XCTUnwrap(JSONSerialization.jsonObject(with: config) as? NSDictionary)
            XCTAssertEqual(staged, ["profiles": try XCTUnwrap(original["profiles"])] as NSDictionary)
            XCTAssertEqual(try Data(contentsOf: stage.appendingPathComponent("home/profiles/main.yaml")), deflatedProfile)
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: stage.appendingPathComponent("rules").path), [])
            XCTAssertFalse(manager.fileExists(atPath: stage.appendingPathComponent("home/clashConfig.json").path))
        }
    }

    func testRejectsUnexpectedArchiveFilesAndNonObjectRules() throws {
        try withFixture { root, home, _ in
            try write(config, to: home, "config.json")
            try write(Data(), to: home, "notes.txt")
            let unexpected = try zip(["config.json", "notes.txt"], in: home, output: root)
            XCTAssertThrowsError(try NativeBackup.inspect(zipAt: unexpected)) {
                XCTAssertEqual($0 as? NativeBackup.BackupError, .unexpectedEntry)
            }
            try write(Data("[]".utf8), to: home, "customvpn/app-rules.json")
            let invalidRules = try zip(["config.json", "customvpn"], in: home, output: root)
            let stage = root.appendingPathComponent("stage")
            XCTAssertThrowsError(try NativeBackup.restore(zipAt: invalidRules, to: stage, option: .onlyProfiles)) {
                XCTAssertEqual($0 as? NativeBackup.BackupError, .invalidRules)
            }
            XCTAssertFalse(manager.fileExists(atPath: stage.path))
        }
    }

    func testRejectsAmbiguousPathsAndSymlinks() throws {
        try withFixture { root, home, rules in
            try write(config, to: home, "config.json")
            try write(profile, to: home, "profiles/main.yaml")
            try write(profile, to: home, "profiles/literal\\name.yaml")
            let ambiguous = try zip(["config.json", "profiles/literal\\name.yaml"], in: home, output: root)
            XCTAssertThrowsError(try NativeBackup.inspect(zipAt: ambiguous)) {
                XCTAssertEqual($0 as? NativeBackup.BackupError, .unsafePath)
            }

            try manager.removeItem(at: home.appendingPathComponent("profiles/literal\\name.yaml"))
            try manager.createSymbolicLink(atPath: home.appendingPathComponent("profiles/link.yaml").path,
                                           withDestinationPath: "main.yaml")
            let link = try zip(["config.json", "profiles"], in: home, output: root)
            XCTAssertThrowsError(try NativeBackup.inspect(zipAt: link)) {
                XCTAssertEqual($0 as? NativeBackup.BackupError, .unsafePath)
            }
            XCTAssertThrowsError(try NativeBackup(homeDirectory: home, rulesDirectory: rules).exportZIP()) {
                XCTAssertEqual($0 as? NativeBackup.BackupError, .invalidSource)
            }
        }
    }

    func testRejectsOversizeAndCorruptArchives() throws {
        try withFixture { root, home, rules in
            try write(config, to: home, "config.json")
            let native = try NativeBackup(homeDirectory: home, rulesDirectory: rules).exportZIP()
            let broken = root.appendingPathComponent("broken.zip")
            var corrupted = native
            if let range = corrupted.range(of: config) {
                corrupted[range.lowerBound] = 32
            } else {
                return XCTFail("Stored ZIP payload not found")
            }
            try corrupted.write(to: broken)
            XCTAssertThrowsError(try NativeBackup.inspect(zipAt: broken)) {
                XCTAssertEqual($0 as? NativeBackup.BackupError, .invalidZIP)
            }
            try Data(native.dropLast()).write(to: broken)
            XCTAssertThrowsError(try NativeBackup.inspect(zipAt: broken)) {
                XCTAssertEqual($0 as? NativeBackup.BackupError, .invalidZIP)
            }

            try write(Data(count: 16 * 1024 * 1024 + 1), to: home, "profiles/large.yaml")
            let large = try zip(["config.json", "profiles"], in: home, output: root)
            XCTAssertThrowsError(try NativeBackup.inspect(zipAt: large)) {
                XCTAssertEqual($0 as? NativeBackup.BackupError, .limitExceeded)
            }
        }
    }

    func testRestoreRequiresFreshDestinationWithRealParent() throws {
        try withFixture { root, home, rules in
            try write(config, to: home, "config.json")
            let archive = root.appendingPathComponent("backup.zip")
            try NativeBackup(homeDirectory: home, rulesDirectory: rules).exportZIP().write(to: archive)

            XCTAssertThrowsError(try NativeBackup.restore(zipAt: archive, to: home, option: .all)) {
                XCTAssertEqual($0 as? NativeBackup.BackupError, .destinationExists)
            }
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: home.path), ["config.json"])
            XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("config.json")), config)

            let link = root.appendingPathComponent("link")
            try manager.createSymbolicLink(atPath: link.path, withDestinationPath: "home")
            XCTAssertThrowsError(try NativeBackup.restore(zipAt: archive, to: link, option: .all)) {
                XCTAssertEqual($0 as? NativeBackup.BackupError, .destinationExists)
            }
            XCTAssertThrowsError(try NativeBackup.restore(zipAt: archive, to: link.appendingPathComponent("stage"), option: .all))
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: home.path), ["config.json"])
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path).sorted(), ["backup.zip", "home", "link", "rules"])
        }
    }

    private func withFixture(_ body: (URL, URL, URL) throws -> Void) throws {
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let rules = root.appendingPathComponent("rules")
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        try manager.createDirectory(at: rules, withIntermediateDirectories: false)
        try body(root, home, rules)
    }

    private func write(_ data: Data, to directory: URL, _ path: String) throws {
        let url = directory.appendingPathComponent(path)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func zip(_ entries: [String], in directory: URL, output: URL) throws -> URL {
        let archive = output.appendingPathComponent(UUID().uuidString + ".zip")
        try run("/usr/bin/zip", ["-Xqyr", archive.path] + entries, in: directory)
        return archive
    }

    private func run(_ command: String, _ arguments: [String], in directory: URL) throws {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: command)
        tool.currentDirectoryURL = directory
        tool.arguments = arguments
        tool.standardOutput = FileHandle.nullDevice
        tool.standardError = FileHandle.nullDevice
        try tool.run()
        tool.waitUntilExit()
        XCTAssertEqual(tool.terminationStatus, 0)
    }
}
