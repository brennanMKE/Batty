// HelpCatalogTests.swift

import Foundation
import Testing
import BattyXPCCore
@testable import BattyKit

@MainActor
struct HelpCatalogTests {
    private static func helpFolder() -> URL {
        // #filePath: .../BattyKit/Tests/BattyKitTests/HelpCatalogTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // -> BattyKitTests/
            .deletingLastPathComponent() // -> Tests/
            .deletingLastPathComponent() // -> BattyKit/
            .appending(path: "Sources/BattyKit/Help", directoryHint: .isDirectory)
    }

    @Test func everySectionHasItsFileAndLicensesStayLast() {
        for section in HelpCatalog.sections {
            let file = Self.helpFolder().appending(path: "\(section.resourceName).md", directoryHint: .notDirectory)
            #expect(FileManager.default.fileExists(atPath: file.path), "\(section.resourceName)")
        }
        #expect(HelpCatalog.sections.last?.id == "09-third-party-licenses")
        #expect(HelpCatalog.sections.contains { $0.id == "11-backgrounds" })
        #expect(HelpCatalog.sections.contains { $0.id == "12-ai-agents" })
        #expect(HelpCatalog.sections.contains { $0.id == "13-keep-terminals-running" })
    }

    @Test func keepTerminalsRunningPageNeedsThePTYHostFlag() throws {
        let off = HelpCatalog.sections(flags: FeatureFlags(sharedProjectImages: false, ptyHost: false)).map(\.id)
        #expect(off == [
            "01-overview", "02-sessions", "03-panes", "04-tabs", "05-shortcuts", "06-notifications",
            "07-themes", "11-backgrounds", "08-drag-and-drop", "10-projects", "12-ai-agents",
            "09-third-party-licenses",
        ])

        let on = HelpCatalog.sections(flags: FeatureFlags(sharedProjectImages: false, ptyHost: true)).map(\.id)
        let agents = try #require(on.firstIndex(of: "12-ai-agents"))
        #expect(on[agents + 1] == "13-keep-terminals-running")
        #expect(on.last == "09-third-party-licenses")
    }

    @Test func noHelpPageLinksToAFlagGatedPage() throws {
        let gated = HelpCatalog.sections.filter { $0.requiredFlag != nil }.map(\.resourceName)
        #expect(!gated.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(at: Self.helpFolder(), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" && !gated.contains($0.deletingPathExtension().lastPathComponent) }
        #expect(!files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for name in gated {
                #expect(!text.contains("(\(name).md)"), "\(file.lastPathComponent) links \(name)")
            }
        }
    }
}
