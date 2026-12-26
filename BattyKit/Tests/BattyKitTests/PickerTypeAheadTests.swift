// PickerTypeAheadTests.swift

import AppKit
import Testing
@testable import BattyKit

/// Keys pressed before a picker or another sheet can take them.
/// The windows are never ordered in.
@MainActor
struct PickerTypeAheadTests {
    private let typeAhead = PickerTypeAhead()
    private let host = SessionPickerViewTests.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    private let sheet = SessionPickerViewTests.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)

    init() {
        host.isReleasedWhenClosed = false
        sheet.isReleasedWhenClosed = false
        typeAhead.schedule = { $0() }
        typeAhead.now = { 10 }
    }

    private func press(_ characters: String, _ modifiers: NSEvent.ModifierFlags = [], at time: TimeInterval = 10, isARepeat: Bool = false, in window: NSWindow? = nil, keyCode: UInt16 = 11) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: time, windowNumber: (window ?? host).windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: keyCode))
    }

    @Test func keysGoToTheFieldInTheirOrderAndNotToTheTerminal() throws {
        var sent: [NSEvent] = []
        typeAhead.send = { event, window in
            #expect(window === sheet)
            sent.append(event)
        }
        typeAhead.begin(on: host, at: 10)
        let keys = try ["b", "e", "\r"].map { try press($0) }
        for key in keys { #expect(typeAhead.hold(key)) }
        #expect(sent.isEmpty)
        typeAhead.sheetIsReady(sheet)
        // The events themselves: a copy of a dead key's event loses the accent.
        #expect(sent.count == 3 && zip(sent, keys).allSatisfy { $0 === $1 })
        #expect(!typeAhead.hold(try press("x")), "the field has the keyboard now")
        typeAhead.sheetIsReady(sheet)
        #expect(sent.count == 3)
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
        typeAhead.send = { _, _ in Issue.record("nothing is sent") }
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.hold(try press("a", at: 10 + PickerTypeAhead.limit)))
        #expect(!typeAhead.hold(try press("b", at: 10.1 + PickerTypeAhead.limit)))
        #expect(!typeAhead.isHolding)
        typeAhead.sheetIsReady(sheet)
    }

    @Test func anotherWindowKeepsItsKeys() throws {
        typeAhead.begin(on: host, at: 10)
        #expect(!typeAhead.hold(try press("x", in: sheet)), "not a sheet of the host")
    }

    @Test func aHeldCommandKIsSwallowedAndASecondOneIsKept() throws {
        var posted: [NSEvent] = []
        typeAhead.send = { event, _ in posted.append(event) }
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.hold(try press("k", .command, isARepeat: true)))
        #expect(typeAhead.hold(try press("k", .command)))
        typeAhead.sheetIsReady(sheet)
        #expect(posted.count == 1)
        #expect(posted.first?.modifierFlags.contains(.command) == true)
    }

    /// The key can lose its ⌘ first, and a user's own shortcut may have none.
    @Test func theRestOfTheOpeningKeyIsSwallowedWithoutCommandToo() throws {
        var sent: [String?] = []
        typeAhead.send = { event, _ in sent.append(event.characters) }
        typeAhead.begin(on: host, opener: try press("k", .control), at: 10)
        #expect(typeAhead.hold(try press("k", isARepeat: true)))
        #expect(typeAhead.hold(try press("k")))
        typeAhead.sheetIsReady(sheet)
        #expect(sent == ["k"], "only the new press")
    }

    /// Between the focus change and the turn that delivers.
    @Test func aKeyPressedJustBeforeTheDeliveryKeepsItsPlace() throws {
        var sent: [String?] = []
        var turn: (@MainActor () -> Void)?
        typeAhead.send = { event, _ in sent.append(event.characters) }
        typeAhead.schedule = { turn = $0 }
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.hold(try press("a")))
        typeAhead.sheetIsReady(sheet)
        #expect(sent.isEmpty, "never from inside the focus change")
        #expect(typeAhead.hold(try press("b")))
        turn?()
        #expect(sent == ["a", "b"])
        #expect(!typeAhead.isHolding)
    }

    @Test func aSheetThatLostTheKeyboardGetsTheKeysWhenItIsReadyAgain() throws {
        var sent: [String?] = []
        typeAhead.send = { event, _ in sent.append(event.characters) }
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.hold(try press("a")))
        typeAhead.sheetIsReady(sheet, isStillReady: { false })
        #expect(sent.isEmpty)
        #expect(typeAhead.isHolding)
        typeAhead.sheetIsReady(sheet)
        #expect(sent == ["a"])
    }

    @Test func aSheetThatStaysUpKeepsItsKeys() throws {
        let covered = HostWindow()
        covered.shown = sheet
        typeAhead.begin(on: covered, at: 10)
        #expect(!typeAhead.isHolding)
        #expect(!typeAhead.hold(try press("x", in: covered)))
    }

    /// The Command Palette's Return, its closing sheet, and the picker it opens.
    @Test func keysAfterAPaletteRowWaitForTheNextSheet() throws {
        let covered = HostWindow()
        let palette = SheetWindow(on: covered)
        covered.shown = palette
        var sent: [String?] = []
        typeAhead.send = { event, window in
            #expect(window === sheet)
            sent.append(event.characters)
        }
        typeAhead.begin(on: covered, afterSheet: true, at: 10)
        #expect(typeAhead.hold(try press("a", in: palette)))
        typeAhead.sheetIsReady(palette)
        #expect(sent.isEmpty, "the palette is closing")
        typeAhead.sheetClosed(on: covered) { typeAhead.begin(on: covered, at: 11) }
        #expect(typeAhead.hold(try press("b", at: 11, in: covered)))
        typeAhead.sheetIsReady(sheet)
        #expect(sent == ["a", "b"])
    }

    /// ⇧⌘P, a row's name, Return and a search, all before the palette is there.
    @Test func keysAfterAHeldReturnThatOpensTheNextSheetAreForThatOne() throws {
        let next = HostWindow()
        var sent: [String] = []
        typeAhead.send = { event, window in
            sent.append((window === next ? "next " : "palette ") + (event.characters ?? ""))
            if event.characters == "\r" { typeAhead.begin(on: host, afterSheet: true, at: 10) }
        }
        typeAhead.begin(on: host, at: 10)
        for key in ["o", "\r", "b"] { #expect(typeAhead.hold(try press(key))) }
        typeAhead.sheetIsReady(sheet)
        #expect(sent == ["palette o", "palette \r"])
        typeAhead.sheetIsReady(next)
        #expect(sent.last == "next b")
    }

    @Test func aClosedSheetThatOpensNothingGivesTheKeyboardBack() throws {
        typeAhead.begin(on: host, afterSheet: true, at: 10)
        typeAhead.sheetClosed(on: sheet)
        #expect(typeAhead.isHolding, "a sheet of another Window closed")
        typeAhead.sheetClosed(on: host)
        #expect(!typeAhead.hold(try press("x")))
    }

    /// Escape in the palette, then a shortcut before SwiftUI reports the close.
    @Test func aLateCloseOfTheSheetBeforeKeepsTheKeysOfTheNextOne() throws {
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.hold(try press("x")))
        typeAhead.sheetClosed(on: host)
        #expect(typeAhead.hold(try press("\r")))
    }

    /// Return held on a palette row that opens a form.
    @Test func aHeldReturnDoesNotGoOnInTheSheetItOpened() throws {
        typeAhead.send = { _, _ in Issue.record("nothing is sent") }
        let down = try press("\r", keyCode: 36)
        #expect(!typeAhead.hold(down), "the palette's own")
        typeAhead.begin(on: host, afterSheet: true, opener: down, at: 10)
        #expect(typeAhead.hold(try press("\r", isARepeat: true, keyCode: 36)))
        typeAhead.sheetIsReady(sheet)
        #expect(!typeAhead.isHolding)
        #expect(typeAhead.hold(try press("\r", isARepeat: true, in: sheet, keyCode: 36)))
        #expect(!typeAhead.hold(try press("\r", in: sheet, keyCode: 36)), "a new press")
        #expect(!typeAhead.hold(try press("\r", isARepeat: true, in: sheet, keyCode: 36)))
    }

    /// The same with a Return that was held itself, which isn't the current event then.
    @Test func aReturnThatWasHeldIsTheOpeningKeyOfTheNextSheet() throws {
        let other = try press("x", keyCode: 7)
        typeAhead.send = { event, _ in
            #expect(!event.isARepeat)
            if event.keyCode == 36 { typeAhead.begin(on: host, afterSheet: true, opener: other, at: 10) }
        }
        typeAhead.begin(on: host, opener: nil, at: 10)
        #expect(typeAhead.hold(try press("\r", keyCode: 36)))
        #expect(typeAhead.hold(try press("\r", isARepeat: true, keyCode: 36)))
        typeAhead.sheetIsReady(sheet)
        #expect(typeAhead.hold(try press("\r", isARepeat: true, keyCode: 36)))
        typeAhead.sheetIsReady(HostWindow())
        #expect(!typeAhead.isHolding)
    }

    /// The user went to another app and came back.
    @Test func keysFromLongAgoAreDropped() throws {
        typeAhead.send = { _, _ in Issue.record("nothing is sent") }
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.hold(try press("\r")))
        typeAhead.now = { 10.1 + PickerTypeAhead.staleAfter }
        typeAhead.sheetIsReady(sheet)
        #expect(!typeAhead.isHolding)
    }

    /// A sheet that was ready for an earlier command must not use up the turn of the next.
    @Test func anOldDeliveryDoesNotTakeTheNextSheetsKeys() throws {
        var turns: [@MainActor () -> Void] = []
        var sent: [NSWindow] = []
        typeAhead.schedule = { turns.append($0) }
        typeAhead.send = { _, window in sent.append(window) }
        typeAhead.begin(on: host, at: 10)
        typeAhead.sheetIsReady(sheet, isStillReady: { false })
        typeAhead.end()
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.hold(try press("a")))
        let next = HostWindow()
        typeAhead.sheetIsReady(next)
        for turn in turns { turn() }
        #expect(sent.count == 1 && sent.first === next)
    }

    /// Return ends a composition. It must not press the button with half a word.
    @Test func returnIsTheInputMethodsWhileItComposes() throws {
        final class Target: NSObject {
            var presses = 0
            @objc func press() { presses += 1 }
        }
        let target = Target()
        let content = try #require(sheet.contentView)
        let field = NSTextField(frame: CGRect(x: 0, y: 40, width: 100, height: 20))
        let button = NSButton(title: "Open", target: target, action: #selector(Target.press))
        button.keyEquivalent = "\r"
        content.addSubview(field)
        content.addSubview(button)
        sheet.makeFirstResponder(field)
        let editor = try #require(sheet.firstResponder as? NSTextView)
        editor.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText())
        typeAhead.send(try press("\r", keyCode: 36), sheet)
        #expect(target.presses == 0)
        sheet.makeFirstResponder(field)
        (sheet.firstResponder as? NSTextView)?.unmarkText()
        typeAhead.send(try press("\r", keyCode: 36), sheet)
        #expect(target.presses == 1)
    }

    @Test func aSheetOfAnotherWindowDoesNotGetTheKeys() throws {
        typeAhead.send = { _, _ in Issue.record("nothing is sent") }
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.hold(try press("x")))
        typeAhead.sheetIsReady(SheetWindow(on: HostWindow()))
        #expect(typeAhead.isHolding)
    }

    /// In either order: the field is focused, the sheet becomes key.
    @Test(arguments: [true, false])
    func theWatcherWaitsForTheFieldAndTheKeyWindow(isKeyFirst: Bool) throws {
        let watcher = SheetKeyboardWatcher.WatcherView()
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

    private final class HostWindow: OffscreenTestWindow {
        var shown: NSWindow?
        override var attachedSheet: NSWindow? { shown }

        convenience init() {
            self.init(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            isReleasedWhenClosed = false
        }
    }

    private final class SheetWindow: OffscreenTestWindow {
        private var host: NSWindow?
        override var sheetParent: NSWindow? { host }

        convenience init(on host: NSWindow) {
            self.init(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
            isReleasedWhenClosed = false
            self.host = host
        }
    }
}
