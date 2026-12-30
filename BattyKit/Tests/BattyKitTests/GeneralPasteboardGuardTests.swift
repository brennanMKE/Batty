// GeneralPasteboardGuardTests.swift

import AppKit
import Testing
@testable import BattyKit

/// `BattyTestBootstrap` replaces `NSPasteboard.general` for the whole test process, so no test
/// can read or change the clipboard of whoever is using this Mac, and a test that tries fails.
@Suite struct GeneralPasteboardGuardTests {
    @Test func theGeneralPasteboardIsPrivateInTests() {
        GeneralPasteboardGuard.expectingUse {
            #expect(NSPasteboard.general.name != .general)
            #expect(NSPasteboard.general === NSPasteboard.general)
        }
    }

    @Test func aProductionCopyLandsOnThePrivatePasteboard() throws {
        try GeneralPasteboardGuard.expectingUse {
            // Required before the write: without the replacement it would clear the user's clipboard.
            try #require(NSPasteboard.general.name != .general)
            HyperlinkOpener.copyToPasteboard("https://example.com/private")
            #expect(NSPasteboard.general.string(forType: .string) == "https://example.com/private")
        }
    }

    @Test func usingItRecordsAnIssue() {
        withKnownIssue {
            _ = NSPasteboard.general
        }
    }

    @Test func usingItThroughProductionCodeRecordsAnIssue() throws {
        try GeneralPasteboardGuard.expectingUse { try #require(NSPasteboard.general.name != .general) }
        withKnownIssue {
            HyperlinkOpener.copyToPasteboard("https://example.com/private")
        }
    }

    @Test func noTestNamesTheGeneralPasteboard() throws {
        let exempt: Set = ["GeneralPasteboardGuardTests.swift", "GeneralPasteboardGuard.swift", "TestProcessGuards.swift"]
        #expect(try Self.filesNamingTheGeneralPasteboard(in: TestSources.swiftFiles()).subtracting(exempt) == [])
    }

    @Test func onlyTheClipboardFileNamesItInSources() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BattyKit")
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        let files = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(try Self.filesNamingTheGeneralPasteboard(in: files) == ["ClipboardReader.swift"])
    }

    /// `NSPasteboard(name: .general)` too: the replacement doesn't cover it.
    private static func filesNamingTheGeneralPasteboard(in files: [URL]) throws -> Set<String> {
        var found: Set<String> = []
        for url in files {
            if try String(contentsOf: url, encoding: .utf8).contains(/NSPasteboard\s*(\.general\b|\(\s*name:\s*\.general\b)/) {
                found.insert(url.lastPathComponent)
            }
        }
        return found
    }
}
