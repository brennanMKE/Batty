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
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let exempt: Set = ["GeneralPasteboardGuardTests.swift", "GeneralPasteboardGuard.swift"]
        #expect(try Self.filesNamingTheGeneralPasteboard(under: tests).subtracting(exempt) == [])
    }

    @Test func onlyTheClipboardFileNamesItInSources() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BattyKit")
        #expect(try Self.filesNamingTheGeneralPasteboard(under: sources) == ["ClipboardReader.swift"])
    }

    /// `NSPasteboard(name: .general)` too: the replacement doesn't cover it.
    private static func filesNamingTheGeneralPasteboard(under root: URL) throws -> Set<String> {
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var scanned = 0
        var found: Set<String> = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            if try String(contentsOf: url, encoding: .utf8).contains(/NSPasteboard\s*(\.general\b|\(\s*name:\s*\.general\b)/) {
                found.insert(url.lastPathComponent)
            }
        }
        #expect(scanned > 0, "no sources under \(root.path)")
        return found
    }
}
