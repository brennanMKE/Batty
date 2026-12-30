// GeneralPasteboardGuard.swift

import AppKit
import Foundation
import Testing

/// Called by `BattyTestBootstrap` each time code outside the system asks for
/// `NSPasteboard.general`, on that code's thread.
@_cdecl("batty_general_pasteboard_used")
package nonisolated func battyGeneralPasteboardUsed() {
    GeneralPasteboardGuard.noteUse()
}

/// A test that reaches for the clipboard fails, by name, even though it only
/// gets a private pasteboard: install a `FakeClipboard` instead.
package nonisolated enum GeneralPasteboardGuard {
    @TaskLocal private static var isUseExpected = false

    package static func expectingUse<T>(_ body: () throws -> T) rethrows -> T {
        try $isUseExpected.withValue(true, operation: body)
    }

    package static func noteUse() {
        guard !isUseExpected else { return }
        let stack = Thread.callStackSymbols.dropFirst(3).prefix(25).joined(separator: "\n")
        Issue.record("NSPasteboard.general used in a unit test; inject a FakeClipboard\n\(stack)")
    }
}
