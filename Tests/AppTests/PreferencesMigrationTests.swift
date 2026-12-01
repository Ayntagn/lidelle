import Foundation
@testable import LiteEditApp
import XCTest

final class PreferencesMigrationTests: XCTestCase {
    func testCopiesLegacyValuesOnceAndPreservesExistingLidelleValues() throws {
        let source = "LegacyPreferences.\(UUID())"
        let destination = "LidellePreferences.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: destination))
        defer {
            defaults.removePersistentDomain(forName: source)
            defaults.removePersistentDomain(forName: destination)
        }
        let session = Data([1, 2, 3])
        defaults.setPersistentDomain([
            "EditorTheme": "legacy",
            "GlassMode": "translucentGlass",
            "Session": session,
            "RecentProjects": ["/tmp/example"],
        ], forName: source)
        defaults.set("lidelle", forKey: "EditorTheme")

        PreferencesMigration.migrateIfNeeded(bundleIdentifier: "com.lidelle.app", defaults: defaults, legacyDomain: source)

        XCTAssertEqual(defaults.string(forKey: "EditorTheme"), "lidelle")
        XCTAssertEqual(defaults.string(forKey: "GlassMode"), "translucentGlass")
        XCTAssertEqual(defaults.data(forKey: "Session"), session)
        XCTAssertEqual(defaults.stringArray(forKey: "RecentProjects"), ["/tmp/example"])
        XCTAssertTrue(defaults.bool(forKey: "Lidelle.MigratedFromLiteEdit"))
        XCTAssertEqual(defaults.persistentDomain(forName: source)?["EditorTheme"] as? String, "legacy")

        defaults.removeObject(forKey: "Session")
        PreferencesMigration.migrateIfNeeded(bundleIdentifier: "com.lidelle.app", defaults: defaults, legacyDomain: source)
        XCTAssertNil(defaults.object(forKey: "Session"))
    }

    func testMigrationRequiresTheLidelleBundleAndAnExistingLegacyDomain() throws {
        let source = "LegacyPreferences.\(UUID())"
        let destination = "LidellePreferences.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: destination))
        defer {
            defaults.removePersistentDomain(forName: source)
            defaults.removePersistentDomain(forName: destination)
        }
        PreferencesMigration.migrateIfNeeded(bundleIdentifier: "com.lidelle.app", defaults: defaults, legacyDomain: source)
        XCTAssertNil(defaults.object(forKey: "Lidelle.MigratedFromLiteEdit"))

        defaults.setPersistentDomain(["Session": "legacy"], forName: source)
        for bundleID in [nil, "com.liteedit.app", "com.lidelle.tests"] {
            PreferencesMigration.migrateIfNeeded(bundleIdentifier: bundleID, defaults: defaults, legacyDomain: source)
        }
        XCTAssertNil(defaults.object(forKey: "Session"))
        XCTAssertNil(defaults.object(forKey: "Lidelle.MigratedFromLiteEdit"))
    }
}
