// KeepTerminalsSettingsCatalogTests.swift

import Foundation
import Testing

nonisolated struct KeepTerminalsSettingsCatalogTests {
    private static let existingKey = "Quit Batty?"
    private static let toggleKey = "Keep terminals running when Batty quits"
    private static let captionKey = "New tabs run in a background helper, so quitting, crashing or updating Batty doesn't end them. This is on by default. It adds a background item: macOS shows a notification the first time and may ask for your approval in System Settings › General › Login Items."
    private static let turningOffKey = "Turning this off makes new tabs run inside Batty again. Terminals already in the helper keep running until you close them. To end them all at once, use Kill Helper… in Helper details before you turn this off."
    private static let approvalKey = "Allow %@ in System Settings › General › Login Items."
    private static let openLoginItemsKey = "Open Login Items"
    private static let learnMoreKey = "Learn More"
    private static let helpTitleKey = "Keep Terminals Running"

    private static let allKeys = [
        toggleKey, captionKey, turningOffKey, approvalKey, openLoginItemsKey, learnMoreKey, helpTitleKey,
    ]

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // BattyTestSupportTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // BattyKit
            .deletingLastPathComponent() // repo root
    }

    private static var catalogURL: URL {
        repoRoot.appendingPathComponent("Batty/Localizable.xcstrings")
    }

    private func localizations(_ key: String) throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: Self.catalogURL)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(root["strings"] as? [String: Any])
        let entry = try #require(strings[key] as? [String: Any], "missing \(key)")
        return try #require(entry["localizations"] as? [String: [String: Any]])
    }

    private func values(_ key: String) throws -> [String: (state: String?, value: String?)] {
        try localizations(key).mapValues { localization in
            let unit = localization["stringUnit"] as? [String: Any]
            return (unit?["state"] as? String, unit?["value"] as? String)
        }
    }

    private func source(_ relativePath: String) throws -> String {
        try String(contentsOf: Self.repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    @Test func keepTerminalsKeysCoverEveryCatalogLocale() throws {
        let expected = Set(try localizations(Self.existingKey).keys)
        #expect(expected.count == 15)
        for key in Self.allKeys {
            let units = try values(key)
            #expect(Set(units.keys) == expected, "\(key)")
            for (locale, unit) in units {
                #expect(unit.state == "translated", "\(key) \(locale)")
                #expect(!(unit.value ?? "").isEmpty, "\(key) \(locale)")
            }
        }
    }

    @Test func approvalLineKeepsOnePlaceholderInEveryLocale() throws {
        for (locale, unit) in try values(Self.approvalKey) {
            let value = try #require(unit.value, "\(locale)")
            #expect(value.components(separatedBy: "%@").count == 2, "\(locale)")
        }
    }

    @Test func settingsSectionUsesTheCatalogKeys() throws {
        let section = try source("BattyKit/Sources/BattyKit/Views/HostTerminalSettingsSection.swift")
        for key in [Self.toggleKey, Self.captionKey, Self.turningOffKey, Self.openLoginItemsKey, Self.learnMoreKey] {
            #expect(section.contains("\"\(key)\""), "\(key)")
        }
        #expect(section.contains(#""Allow \(model.appName) in System Settings › General › Login Items.""#))

        let catalog = try source("BattyKit/Sources/BattyKit/Views/Help/HelpCatalog.swift")
        #expect(catalog.contains("\"\(Self.helpTitleKey)\""))
    }
}
