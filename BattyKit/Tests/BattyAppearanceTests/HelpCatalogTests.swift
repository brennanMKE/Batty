// HelpCatalogTests.swift

import Foundation
import Testing
import BattyXPCCore
import BelfryProtocol
@testable import BattyKit

@MainActor
struct HelpCatalogTests {
    private static func helpFolder() -> URL {
        // #filePath: .../BattyKit/Tests/BattyAppearanceTests/HelpCatalogTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // -> BattyAppearanceTests/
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
        #expect(HelpCatalog.sections.contains { $0.id == "14-remote-terminals" })
        #expect(HelpCatalog.sections.contains { $0.id == "15-remote-views" })
    }

    @Test func keepTerminalsRunningPageIsListedWithEveryFlagOff() {
        let expected = [
            "01-overview", "02-sessions", "03-panes", "04-tabs", "05-shortcuts", "06-notifications",
            "07-themes", "11-backgrounds", "08-drag-and-drop", "10-projects", "12-ai-agents",
            "13-keep-terminals-running", "09-third-party-licenses",
        ]
        let off = HelpCatalog.sections(flags: FeatureFlags(sharedProjectImages: false)).map(\.id)
        #expect(off == expected)

        let on = HelpCatalog.sections(flags: FeatureFlags(sharedProjectImages: true)).map(\.id)
        #expect(on == expected)
    }

    @Test func keepTerminalsRunningSectionIDNamesItsPage() throws {
        let section = try #require(HelpCatalog.sections.first { $0.id == HelpCatalog.keepTerminalsRunningSectionID })
        #expect(section.resourceName == HelpCatalog.keepTerminalsRunningSectionID)
        #expect(section.requiredFlag == nil)
    }

    @Test func overviewAndNotificationsLinkTheKeepTerminalsRunningPage() throws {
        for name in ["01-overview", "06-notifications"] {
            let file = Self.helpFolder().appending(path: "\(name).md", directoryHint: .notDirectory)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.contains("(13-keep-terminals-running.md)"), "\(name)")
        }
    }

    @Test func helpNamesTheUpdatesSettings() throws {
        let file = Self.helpFolder().appending(path: "01-overview.md", directoryHint: .notDirectory)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("**Settings → General → Updates**"))
    }

    @Test func keepTerminalsRunningPageNamesNoTestingAidAndOnlyNamesBetaOnPurpose() throws {
        let file = Self.helpFolder().appending(path: "13-keep-terminals-running.md", directoryHint: .notDirectory)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("Pretend protocol"))
        #expect(text.contains("(Batty Beta in a Beta build)"))
        #expect(!text.replacingOccurrences(of: "(Batty Beta in a Beta build)", with: "").contains("Batty Beta"))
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

    @Test func remoteTerminalsPageNeedsTheRemoteTerminalsFlag() {
        let off = HelpCatalog.sections(flags: FeatureFlags(sharedProjectImages: false)).map(\.id)
        #expect(!off.contains("14-remote-terminals"))

        let on = HelpCatalog.sections(flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true)).map(\.id)
        #expect(on.contains("14-remote-terminals"))
        #expect(on.contains("15-remote-views"))
        #expect(on.last == "09-third-party-licenses")
    }

    @Test func remoteViewsPageNeedsTheRemoteTerminalsFlag() throws {
        let off = HelpCatalog.sections(flags: FeatureFlags(sharedProjectImages: false)).map(\.id)
        #expect(!off.contains("14-remote-terminals"))
        #expect(!off.contains("15-remote-views"))

        let preview = HelpCatalog.sections(flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: false)).map(\.id)
        let previewTerminals = try #require(preview.firstIndex(of: "14-remote-terminals"))
        #expect(preview[previewTerminals + 1] == "15-remote-views")

        let prod = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:])
        let listed = HelpCatalog.sections(flags: prod).map(\.id)
        let terminals = try #require(listed.firstIndex(of: "14-remote-terminals"))
        #expect(listed[terminals + 1] == "15-remote-views")
        #expect(listed[terminals + 2] == "09-third-party-licenses")
        #expect(listed.last == "09-third-party-licenses")
    }

    /// Help ships in Batty too, where Projects on a server open the old way.
    @Test func runningProjectsArePageSixteenAndInBattyBetaOnly() throws {
        func listed(_ variant: ServiceNames.Variant) -> [String] {
            HelpCatalog.sections(flags: .resolved(bundleIdentifier: variant.appBundleIdentifier, environment: [:])).map(\.id)
        }
        #expect(listed(.beta).suffix(4) == ["15-remote-views", "16-running-projects", "17-permission-prompts", "09-third-party-licenses"])
        #expect(!listed(.prod).contains("16-running-projects"))
        for section in HelpCatalog.sections where section.id != "16-running-projects" {
            let file = Self.helpFolder().appending(path: "\(section.resourceName).md", directoryHint: .notDirectory)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("16-running-projects"), "\(section.id) links a page that Batty doesn't have")
            #expect(!text.contains("Detach Project") && !text.contains("Attach Project") && !text.contains("End Project"), "\(section.id) describes what Batty doesn't have")
            #expect(!text.contains("running Project"), "\(section.id) names running Projects, which Batty doesn't have")
        }
        let page = try String(contentsOf: Self.helpFolder().appending(path: "16-running-projects.md", directoryHint: .notDirectory), encoding: .utf8)
        #expect(page.contains("This page is about Batty Beta."))
        for most in [ProjectRunDefinition.maxTypedCommandBytes, BelfryProject.maxCommandBytes] {
            #expect(page.contains("\(most.formatted(.number.locale(Locale(identifier: "en_US")))) bytes"))
        }
        let sentence = RemoteTabStatusText.commandNotRun(server: "*server*")
        #expect(page.contains(String(sentence.prefix { $0 != "." }) + "."))
    }

    @Test func permissionPromptsArePageSeventeenOnlyWithTheirFlag() throws {
        for isOn in [true, false] {
            let flags = FeatureFlags(sharedProjectImages: !isOn, remoteTerminals: true, projectRuns: true, promptAlerts: isOn)
            #expect(HelpCatalog.sections(flags: flags).map(\.id).contains("17-permission-prompts") == isOn)
        }
        for section in HelpCatalog.sections where section.id != "17-permission-prompts" {
            let text = try String(contentsOf: Self.helpFolder().appending(path: "\(section.resourceName).md", directoryHint: .notDirectory), encoding: .utf8)
            #expect(!text.contains("17-permission-prompts") && !text.contains("promptwatch"), "\(section.id) describes what Batty doesn't have")
        }
        let page = try String(contentsOf: Self.helpFolder().appending(path: "17-permission-prompts.md", directoryHint: .notDirectory), encoding: .utf8)
        for text in ["This page is about Batty Beta.", "**Show permission prompts of servers in the Bell Feed**", "`belfry prompts on`", "Nothing in Batty answers one."] {
            #expect(page.contains(text), "\(text)")
        }
    }

    /// ⌥⌘W is Disconnect (#1331). It ends a terminal only for a user who gave it to End.
    @Test func noPageSaysThatOptionCommandWEnds() throws {
        let website = Self.helpFolder()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "website/docs/remote-terminals.md", directoryHint: .notDirectory)
        let files = HelpCatalog.sections.map { Self.helpFolder().appending(path: "\($0.resourceName).md", directoryHint: .notDirectory) } + [website]
        var named = 0
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for sentence in text.components(separatedBy: "\n").flatMap({ $0.components(separatedBy: ". ") }) where sentence.contains("⌥⌘W") {
                named += 1
                let ends = sentence.replacing("never ends", with: "").contains(/\bends?\b/)
                #expect(!ends || sentence.hasPrefix("If you give ⌥⌘W to End Remote Terminal…"), "\(file.lastPathComponent): \(sentence)")
                #expect(!sentence.contains(/End Remote Terminal…?\*\* \(/), "\(file.lastPathComponent): \(sentence)")
            }
        }
        #expect(named > 5)
    }

    /// They ship also where Remote Terminals is off.
    @Test(arguments: ["01-overview", "02-sessions", "03-panes", "04-tabs", "05-shortcuts"])
    func pagesWithoutTheFlagDoNotNameRemoteTabs(name: String) throws {
        let text = try String(contentsOf: Self.helpFolder().appending(path: "\(name).md", directoryHint: .notDirectory), encoding: .utf8).lowercased()
        for term in ["remote tab", "remote terminal", "disconnect", "keep running**", "⌥⌘w", "cmd-option-w"] {
            #expect(!text.contains(term), "\(name) names \(term)")
        }
    }

    @Test func panesPageDescribesTheLogsPane() throws {
        let file = Self.helpFolder().appending(path: "03-panes.md", directoryHint: .notDirectory)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("## Logs"))
        #expect(text.contains("Load Earlier Records"))
        #expect(text.contains("Load Records in Between"))
    }

    @Test func remoteTerminalsPageDoesNotLinkTheRemoteViewsPage() throws {
        let file = Self.helpFolder().appending(path: "14-remote-terminals.md", directoryHint: .notDirectory)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("(15-remote-views.md)"))
    }

    @Test func ungatedPagesDescribeNoRemoteTerminals() throws {
        let ungated = HelpCatalog.sections
            .filter { $0.requiredFlag == nil && $0.id != "09-third-party-licenses" }
            .map(\.resourceName)
        #expect(ungated.contains("10-projects"))
        for name in ungated {
            let file = Self.helpFolder().appending(path: "\(name).md", directoryHint: .notDirectory)
            let text = try String(contentsOf: file, encoding: .utf8)
            for term in ["Belfry", "Remote Terminal", "Paired Server", "Read from"] {
                #expect(!text.contains(term), "\(name).md mentions \(term)")
            }
        }
    }

    @Test func remotePagesLinkTheFeedbackTemplate() throws {
        for name in ["14-remote-terminals", "15-remote-views"] {
            let file = Self.helpFolder().appending(path: "\(name).md", directoryHint: .notDirectory)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.contains("issues/new?template=remote-terminals-preview.yml"), "\(name)")
        }
        let template = Self.helpFolder()
            .deletingLastPathComponent() // -> Sources/BattyKit/
            .deletingLastPathComponent() // -> Sources/
            .deletingLastPathComponent() // -> BattyKit/
            .deletingLastPathComponent() // -> repo root
            .appending(path: ".github/ISSUE_TEMPLATE/remote-terminals-preview.yml", directoryHint: .notDirectory)
        #expect(FileManager.default.fileExists(atPath: template.path))
    }
}
