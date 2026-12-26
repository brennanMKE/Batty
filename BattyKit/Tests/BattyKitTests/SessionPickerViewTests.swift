// SessionPickerViewTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit

/// The picker's own shortcut, sent straight to the hosted view in a window
/// that is never ordered in or made key.
@MainActor
struct SessionPickerViewTests {
    private func keyDown(_ characters: String, _ modifiers: NSEvent.ModifierFlags, isARepeat: Bool = false, windowNumber: Int = 0, keyCode: UInt16 = 40) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: keyCode))
    }

    @Test func aSecondCommandKClosesItAndChoosesNothing() throws {
        var isPresented = true
        var chosen: [UUID] = []
        let row = SessionPickerRow(id: UUID(), title: "Web", systemName: "circle.fill", color: .blue)
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 540, height: 380), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SessionPickerView(
            isPresented: Binding(get: { isPresented }, set: { isPresented = $0 }),
            rows: { _ in [row] },
            onChoose: { chosen.append($0) }))
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        #expect(!host.performKeyEquivalent(with: try keyDown("j", .command, windowNumber: window.windowNumber)))
        #expect(isPresented)
        #expect(host.performKeyEquivalent(with: try keyDown("k", .command, windowNumber: window.windowNumber)))
        #expect(!isPresented)
        #expect(chosen.isEmpty)
    }

    @Test func aHeldKeyIsKnownFromAPressAndFromTheMouse() throws {
        #expect(BattyShortcuts.isRepeat(try keyDown("k", .command, isARepeat: true)))
        #expect(!BattyShortcuts.isRepeat(try keyDown("k", .command)))
        #expect(!BattyShortcuts.isRepeat(nil))
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(!BattyShortcuts.isRepeat(click))
    }

    /// No update runs between the last letter and Return.
    @Test func returnRightAfterTheLastLetterChoosesWhatTheWholeSearchFinds() throws {
        var chosen: [UUID] = []
        let rows = ["Alpha", "Beta"].map { SessionPickerRow(id: UUID(), title: $0, systemName: "circle.fill", color: .blue) }
        let window = KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 540, height: 380), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SessionPickerView(isPresented: .constant(true), rows: { _ in rows }, onChoose: { chosen.append($0) }))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let field = try #require(Self.textField(in: host))
        window.makeFirstResponder(field)
        for letter in ["b", "e"] { window.sendEvent(try keyDown(letter, [], windowNumber: window.windowNumber)) }
        #expect(field.stringValue == "be")
        window.sendEvent(try keyDown("\r", [], windowNumber: window.windowNumber, keyCode: 36))
        #expect(chosen == [rows[1].id])
    }

    @Test func returnWithNoMatchSaysSoAndKeepsThePicker() async throws {
        var isPresented = true
        var chosen: [UUID] = []
        let row = SessionPickerRow(id: UUID(), title: "Twelve chars", systemName: "circle.fill", color: .blue)
        let snapshot = HeaderSnapshot(
            SessionPickerView(
                isPresented: Binding(get: { isPresented }, set: { isPresented = $0 }), rows: { _ in [row] }, onChoose: { chosen.append($0) }),
            size: CGSize(width: 540, height: 380))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        #expect(snapshot.text("Twelve chars") != nil && snapshot.text("No Results") == nil, "\(snapshot.texts)")
        let field = try #require(Self.textField(in: snapshot.probe.root))
        #expect(snapshot.probe.window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("zzzz", replacementRange: editor.selectedRange())
        await snapshot.wait { snapshot.text("No Results") != nil }
        #expect(snapshot.text("Twelve chars") == nil, "\(snapshot.texts)")

        func pressReturn() throws {
            #expect(snapshot.probe.window.makeFirstResponder(field))
            snapshot.probe.window.sendEvent(try keyDown("\r", [], windowNumber: snapshot.probe.window.windowNumber, keyCode: 36))
        }
        try pressReturn()
        #expect(isPresented && chosen.isEmpty)

        // The same key does choose once there is a match.
        #expect(snapshot.probe.window.makeFirstResponder(field))
        try #require(field.currentEditor() as? NSTextView).insertText("Twelve", replacementRange: NSRange(location: 0, length: 4))
        await snapshot.wait { snapshot.text("Twelve chars") != nil }
        try pressReturn()
        #expect(!isPresented && chosen == [row.id])
    }

    static func textField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { textField(in: $0) }.first
    }

    final class KeyWindow: OffscreenTestWindow {
        var isKey = true
        override var isKeyWindow: Bool { isKey }
    }
}
