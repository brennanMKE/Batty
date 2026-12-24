// WindowCommandPostTests.swift

import Foundation
import Testing
@testable import BattyKit

@MainActor
struct WindowCommandPostTests {
    /// What `post(_:to:)` delivers.
    private func note(to windowID: WindowID) -> Notification {
        let name = Notification.Name("batty-test-\(UUID().uuidString)")
        nonisolated(unsafe) var delivered: Notification?
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { delivered = $0 }
        defer { NotificationCenter.default.removeObserver(token) }
        WindowCommandPost.post(name, to: windowID)
        return delivered ?? Notification(name: name)
    }

    @Test func aNamedPostIsTakenOnlyByItsWindow() {
        let (named, other) = (WindowID(), WindowID())
        let note = note(to: named)
        #expect(WindowCommandPost.accepts(note, windowID: named, isKey: true))
        #expect(!WindowCommandPost.accepts(note, windowID: other, isKey: true))
        #expect(!WindowCommandPost.accepts(note, windowID: other, isKey: false))
    }

    @Test func aNamedPostIsTakenWithoutTheKeyWindow() {
        let named = WindowID()
        #expect(WindowCommandPost.accepts(note(to: named), windowID: named, isKey: false))
    }

    @Test func anUnnamedPostNeedsTheKeyWindow() {
        let note = Notification(name: .battyToggleSidebar)
        #expect(WindowCommandPost.accepts(note, windowID: WindowID(), isKey: true))
        #expect(!WindowCommandPost.accepts(note, windowID: WindowID(), isKey: false))
    }
}
