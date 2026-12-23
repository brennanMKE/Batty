// GeneralPasteboardGuardTests.swift

import AppKit
import Testing
@testable import BattyKit

/// `BattyTestBootstrap` replaces `NSPasteboard.general` for the whole test process, so no test
/// can read or change the clipboard of whoever is using this Mac.
@Suite struct GeneralPasteboardGuardTests {
    @Test func theGeneralPasteboardIsPrivateInTests() {
        #expect(NSPasteboard.general.name != .general)
        #expect(NSPasteboard.general === NSPasteboard.general)
    }

    @Test func aProductionCopyLandsOnThePrivatePasteboard() throws {
        // Required before the write: without the replacement it would clear the user's clipboard.
        try #require(NSPasteboard.general.name != .general)
        HyperlinkOpener.copyToPasteboard("https://example.com/private")
        #expect(NSPasteboard.general.string(forType: .string) == "https://example.com/private")
    }
}
