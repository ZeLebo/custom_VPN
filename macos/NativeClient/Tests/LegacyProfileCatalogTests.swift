import Foundation
import XCTest
@testable import NativeCore

final class LegacyProfileCatalogTests: XCTestCase {
    func testReadsOnlyProfileSummaryFromLegacyPreferences() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("copy.plist")
        let config = #"{"currentProfileId":"reserve","profiles":[{"id":"main","label":"MAIN"},{"id":"reserve","label":"RESERV","url":"https://invalid.example/private"}]}"#
        let data = try PropertyListSerialization.data(fromPropertyList: ["flutter.config": config], format: .binary, options: 0)
        try data.write(to: file)

        let catalog = try LegacyProfileCatalog.openPreferencesCopy(at: file)
        XCTAssertEqual(catalog.currentProfileId, "reserve")
        XCTAssertEqual(catalog.profiles.map(\.label), ["MAIN", "RESERV"])
        XCTAssertEqual(try Data(contentsOf: file), data)

        let unrelated = try PropertyListSerialization.data(fromPropertyList: ["unused": config], format: .binary, options: 0)
        try unrelated.write(to: file)
        XCTAssertThrowsError(try LegacyProfileCatalog.openPreferencesCopy(at: file))
    }
}
