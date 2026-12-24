// GeneralPasteboardGuard.swift

import AppKit
import Foundation
import Testing

/// Called by `BattyTestBootstrap` each time code outside the system asks for
/// `NSPasteboard.general`, on that code's thread.
@_cdecl("batty_general_pasteboard_used")
nonisolated func battyGeneralPasteboardUsed() {
    GeneralPasteboardGuard.noteUse()
}

/// A test that reaches for the clipboard fails, by name, even though it only
/// gets a private pasteboard: install a `FakeClipboard` instead.
nonisolated enum GeneralPasteboardGuard {
    @TaskLocal private static var isUseExpected = false

    static func expectingUse<T>(_ body: () throws -> T) rethrows -> T {
        try $isUseExpected.withValue(true, operation: body)
    }

    /// For code outside Batty that reads the clipboard by itself. Throws rather
    /// than write to the clipboard of whoever is using this Mac.
    static func place(_ text: String) throws {
        try expectingUse {
            let pasteboard = NSPasteboard.general
            try #require(pasteboard.name != .general)
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
    }

    static func noteUse() {
        guard !isUseExpected else { return }
        let stack = Thread.callStackSymbols.dropFirst(3).prefix(25).joined(separator: "\n")
        Issue.record("NSPasteboard.general used in a unit test; inject a FakeClipboard\n\(stack)")
    }
}
