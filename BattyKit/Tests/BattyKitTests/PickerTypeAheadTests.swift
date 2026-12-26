// PickerTypeAheadTests.swift

import AppKit
import Testing
@testable import BattyKit

/// Keys pressed before the Session picker's search field has the keyboard.
/// The windows are never ordered in.
@MainActor
struct PickerTypeAheadTests {
    private let typeAhead = PickerTypeAhead()
    private let host = SessionPickerViewTests.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    private let sheet = SessionPickerViewTests.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)

    init() {
        host.isReleasedWhenClosed = false
        sheet.isReleasedWhenClosed = false
    }

    private func press(_ characters: String, _ modifiers: NSEvent.ModifierFlags = [], at time: TimeInterval = 10, isARepeat: Bool = false, in window: NSWindow? = nil) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: time, windowNumber: (window ?? host).windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: 11))
    }

    @Test func keysGoToTheFieldInTheirOrderAndNotToTheTerminal() throws {
        var posted: [NSEvent] = []
        typeAhead.post = { posted.insert($0, at: 0) }
        typeAhead.begin(on: host, at: 10)
        for key in ["b", "e", "\r"] { #expect(typeAhead.hold(try press(key))) }
        #expect(posted.isEmpty)
        typeAhead.fieldIsReady(in: sheet)
        #expect(posted.map(\.characters) == ["b", "e", "\r"])
        #expect(posted.allSatisfy { $0.windowNumber == sheet.windowNumber })
        #expect(!typeAhead.hold(try press("x")), "the field has the keyboard now")
        typeAhead.fieldIsReady(in: sheet)
        #expect(posted.count == 3)
    }

    @Test func noPickerHoldsNothing() throws {
        #expect(!typeAhead.hold(try press("x")))
        typeAhead.begin(on: nil, at: 10)
        #expect(!typeAhead.hold(try press("x")))
        typeAhead.begin(on: host, at: 10)
        typeAhead.end()
        #expect(!typeAhead.hold(try press("x")))
    }

    @Test func aPickerThatNeverComesGivesTheKeyboardBack() throws {
        typeAhead.post = { _ in Issue.record("nothing is sent") }
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.hold(try press("a", at: 10 + PickerTypeAhead.limit)))
        #expect(!typeAhead.hold(try press("b", at: 10.1 + PickerTypeAhead.limit)))
        #expect(!typeAhead.isHolding)
        typeAhead.fieldIsReady(in: sheet)
    }

    @Test func anotherWindowKeepsItsKeys() throws {
        typeAhead.begin(on: host, at: 10)
        #expect(!typeAhead.hold(try press("x", in: sheet)), "not a sheet of the host")
    }

    @Test func aHeldCommandKIsSwallowedAndASecondOneIsKept() throws {
        var posted: [NSEvent] = []
        typeAhead.post = { posted.append($0) }
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.hold(try press("k", .command, isARepeat: true)))
        #expect(typeAhead.hold(try press("k", .command)))
        typeAhead.fieldIsReady(in: sheet)
        #expect(posted.count == 1)
        #expect(posted.first?.modifierFlags.contains(.command) == true)
    }

    /// In either order: the field is focused, the sheet becomes key.
    @Test(arguments: [true, false])
    func theWatcherWaitsForTheFieldAndTheKeyWindow(isKeyFirst: Bool) throws {
        let watcher = PickerFieldWatcher.WatcherView()
        watcher.typeAhead = typeAhead
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        let content = try #require(sheet.contentView)
        content.addSubview(field)
        sheet.isKey = isKeyFirst
        typeAhead.begin(on: host, at: 10)
        content.addSubview(watcher)
        #expect(typeAhead.isHolding)
        sheet.makeFirstResponder(field)
        if !isKeyFirst {
            #expect(typeAhead.isHolding)
            sheet.isKey = true
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: sheet)
        }
        #expect(!typeAhead.isHolding)
    }
}
