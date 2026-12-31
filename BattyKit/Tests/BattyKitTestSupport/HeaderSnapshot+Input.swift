// HeaderSnapshot+Input.swift

import AppKit
import Testing
@testable import BattyKit

/// A SwiftUI button takes no click here, in a window that is never on screen:
/// that one reaches its model is a step of a UI test.
extension HeaderSnapshot {
    /// The buttons that only hold a shortcut have no width.
    func frames(of string: String) -> [CGRect] {
        texts.filter { $0.characters == string.count && $0.frame.width > 1 }.map(\.frame)
    }

    /// The switch in the row that starts with `title`.
    func switchControl(beside title: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> NSControl {
        let label = try #require(frames(of: title).first, "no \(title): \(texts)", sourceLocation: sourceLocation)
        return try #require(
            controls.first { $0.frame.minX > label.maxX && abs($0.frame.midY - label.midY) < 6 }?.control,
            "no switch beside \(title): \(controls)", sourceLocation: sourceLocation)
    }

    /// SwiftUI's switch says "1" when it is on.
    func isOn(_ title: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> Bool {
        try switchControl(beside: title, sourceLocation: sourceLocation).stringValue == "1"
    }

    /// Waits for what the view shows: on a busy Mac a settled window can still
    /// show the old state.
    func turnOn(_ title: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try switchControl(beside: title, sourceLocation: sourceLocation).performClick(nil)
        await probe.pump(until: { (try? isOn(title)) == true }, sourceLocation: sourceLocation)
    }

    /// Replaces what the only editable field holds, through its field editor.
    func enter(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let field = try #require(controls.lazy.compactMap { $0.control as? NSTextField }.first { $0.isEditable }, sourceLocation: sourceLocation)
        #expect(probe.window.makeFirstResponder(field), sourceLocation: sourceLocation)
        let editor = try #require(field.currentEditor() as? NSTextView, sourceLocation: sourceLocation)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        await probe.settleConverged(sourceLocation: sourceLocation)
    }
}
