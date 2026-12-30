// QuitAlertCatalogTests.swift

import Foundation
import Testing

nonisolated struct QuitAlertCatalogTests {
    private static let existingKey = "There %lld open terminal(s)."
    private static let pluralKeys = [
        "%lld terminal(s) will close. The other terminals keep running.",
        "%lld pending reminder(s) will still notify you.",
        "%lld pending reminder(s) will be cancelled.",
        "%lld pending reminder(s) will still notify you, but their Sessions will close.",
    ]
    private static let plainKey = "Your terminals keep running."

    private static var catalogURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // BattyTestSupportTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // BattyKit
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Batty/Localizable.xcstrings")
    }

    private func localizations(_ key: String) throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: Self.catalogURL)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(root["strings"] as? [String: Any])
        let entry = try #require(strings[key] as? [String: Any], "missing \(key)")
        return try #require(entry["localizations"] as? [String: [String: Any]])
    }

    private func plural(_ localization: [String: Any]) -> [String: String] {
        let variations = localization["variations"] as? [String: Any]
        let plural = variations?["plural"] as? [String: [String: Any]] ?? [:]
        return plural.compactMapValues { ($0["stringUnit"] as? [String: Any])?["value"] as? String }
    }

    @Test func newQuitAlertKeysCoverEveryCatalogLocale() throws {
        let expected = Set(try localizations(Self.existingKey).keys)
        #expect(expected.count == 15)
        for key in Self.pluralKeys + [Self.plainKey] {
            #expect(Set(try localizations(key).keys) == expected, "\(key)")
        }
    }

    @Test func newQuitAlertPluralsHaveEveryCategoryTheExistingEntryHas() throws {
        let existing = try localizations(Self.existingKey)
        for key in Self.pluralKeys {
            let new = try localizations(key)
            for (locale, localization) in existing {
                let required = Set(plural(localization).keys)
                #expect(!required.isEmpty)
                let values = plural(try #require(new[locale]))
                #expect(Set(values.keys).isSuperset(of: required), "\(key) \(locale)")
                for value in values.values {
                    #expect(value.contains("%lld"), "\(key) \(locale)")
                }
            }
        }
    }

    @Test func pendingReminderKeysUsedByQuitConfirmationAreInTheCatalog() throws {
        let keys = [
            "%lld pending reminder(s) will still notify you.",
            "%lld pending reminder(s) will be cancelled.",
            "%lld pending reminder(s) will still notify you, but their Sessions will close.",
        ]
        for key in keys {
            let english = plural(try #require(try localizations(key)["en"]))
            let one = try #require(english["one"], "\(key)")
            let other = try #require(english["other"], "\(key)")
            #expect(one != other, "\(key)")
            #expect(!one.contains("(s)") && !other.contains("(s)"), "\(key)")
        }
    }
}
