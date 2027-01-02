// PickerTypeAheadTests.swift

@testable import BattyHostTestSupport
import AppKit
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Keys pressed before a picker or another sheet can take them.
/// The windows are never ordered in.
@MainActor
struct PickerTypeAheadTests {
    private let typeAhead = PickerTypeAhead()
    private let host = SessionPickerViewFixtures.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    private let sheet = SessionPickerViewFixtures.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)

    init() {
        host.isReleasedWhenClosed = false
        sheet.isReleasedWhenClosed = false
        typeAhead.schedule = { $0() }
        typeAhead.now = { 10 }
        typeAhead.isOnScreen = { _ in true }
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

    // MARK: - Popovers

    /// Stands for the terminal that has the keyboard in `host`.
    private final class Terminal: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    private final class Received {
        var keys: [NSEvent] = []
        var characters: [String?] { keys.map(\.characters) }
    }

    private static let returnKey = ("\r", UInt16(36)), down = ("\u{F701}", UInt16(125)), delete = ("\u{7f}", UInt16(51))

    /// What the terminal gets back. Its window is `host`.
    private func terminalGetsKeysBack() throws -> (Terminal, Received) {
        let terminal = Terminal(frame: CGRect(x: 0, y: 0, width: 10, height: 10)), back = Received()
        try #require(host.contentView).addSubview(terminal)
        #expect(host.makeFirstResponder(terminal))
        typeAhead.terminalWithKeyboard = { $0.firstResponder as? Terminal }
        typeAhead.sendBack = { event, view in
            #expect(view is Terminal)
            back.keys.append(event)
        }
        return (terminal, back)
    }

    private func hold(_ keys: [(String, UInt16)], _ modifiers: NSEvent.ModifierFlags = []) throws {
        for (characters, code) in keys { #expect(typeAhead.hold(try press(characters, modifiers, keyCode: code))) }
    }

    private func popoverGets() -> Received {
        let got = Received()
        typeAhead.send = { event, window in
            #expect(window === sheet)
            got.keys.append(event)
        }
        return got
    }

    @Test func aPopoverGetsArrowsAndReturnInOrder() throws {
        let (_, back) = try terminalGetsKeysBack()
        let got = popoverGets()
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        try hold([Self.down, Self.down])
        // Its window can be key before it takes keys.
        typeAhead.popoverIsHere(.bellFeed, of: host, in: sheet) { false }
        #expect(typeAhead.hold(try press("\r", in: sheet, keyCode: 36)))
        #expect(got.keys.isEmpty)
        typeAhead.popoverIsHere(.bellFeed, of: host, in: sheet) { true }
        #expect(got.keys.map(\.keyCode) == [125, 125, 36])
        #expect(!typeAhead.isHolding && typeAhead.timer == nil)
        #expect(back.keys.isEmpty)
        #expect(!typeAhead.hold(try press("x", in: sheet)))
        #expect(!typeAhead.hold(try press("x")))
    }

    nonisolated static let unseen: [(String, UInt16, NSEvent.ModifierFlags)] = [
        ("\u{7f}", 51, []), ("\u{7f}", 51, .command), ("\u{F728}", 117, []), ("e", 14, []), ("r", 15, []), (" ", 49, []), ("\u{3}", 8, .control),
    ]

    /// Reminders and Remote Terminals delete with Delete, and the list hasn't been seen yet.
    @Test(arguments: unseen)
    func aPopoverNeverGetsAnUnseenDelete(characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags) throws {
        let got = popoverGets()
        typeAhead.begin(on: host, for: .reminders, opener: nil, at: 10)
        try hold([Self.down])
        try hold([(characters, code)], modifiers)
        try hold([Self.down, Self.returnKey])
        typeAhead.popoverIsHere(.reminders, of: host, in: sheet) { true }
        #expect(got.keys.map(\.keyCode) == [125], "nor what was typed after it")
    }

    /// Return and Escape close it, and a chord can.
    @Test(arguments: [("\r", 36, []), ("\u{1b}", 53, []), ("b", 11, [.command, .shift])] as [(String, UInt16, NSEvent.ModifierFlags)])
    func nothingFollowsTheKeyThatClosesAPopover(characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags) throws {
        let got = popoverGets()
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        try hold([(characters, code)], modifiers)
        try hold([Self.returnKey])
        typeAhead.popoverIsHere(.bellFeed, of: host, in: sheet) { true }
        #expect(got.keys.map(\.keyCode) == [code])
    }

    @Test func onlyThePopoverThatWasAskedForGetsThem() throws {
        let got = popoverGets()
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        try hold([Self.returnKey])
        typeAhead.popoverIsHere(.reminders, of: host, in: sheet) { true }
        typeAhead.popoverIsHere(.bellFeed, of: HostWindow(), in: sheet) { true }
        typeAhead.popoverIsHere(.bellFeed, of: nil, in: sheet) { true }
        typeAhead.sheetIsReady(sheet)
        #expect(got.keys.isEmpty && typeAhead.isHolding)
        // A click on another popover's button: the Return wasn't for that one.
        typeAhead.begin(on: host, for: .reminders, opener: nil, at: 10)
        typeAhead.popoverIsHere(.reminders, of: host, in: sheet) { true }
        #expect(got.keys.isEmpty && !typeAhead.isHolding)
    }

    nonisolated static let notText: [(String, UInt16, NSEvent.ModifierFlags)] = [
        ("\r", 36, []), ("\u{3}", 76, []), ("\u{7f}", 51, []), ("\u{1b}", 53, []), ("\u{F700}", 126, []), ("\t", 48, []), ("\u{3}", 8, .control), ("v", 9, .command),
        ("\u{e5}", 0, .option),
    ]

    /// The toolbar button can be hidden. The time limit is the only event then.
    @Test(arguments: notText)
    func withoutAPopoverTheTextGoesBackAndReturnDoesnt(characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags) async throws {
        let clock = TestClock()
        typeAhead.clock = clock
        let (_, back) = try terminalGetsKeysBack()
        typeAhead.send = { _, _ in Issue.record("there is no popover") }
        typeAhead.begin(on: host, for: .remoteTerminals, opener: nil, at: 10)
        // The one in the middle is a dead key, which has no characters yet.
        let text = try [press("l", keyCode: 37), press("", keyCode: 33), press("S", .shift, keyCode: 1), press(" ", keyCode: 49)]
        for key in text { #expect(typeAhead.hold(key)) }
        try hold([(characters, code)], modifiers)
        try hold([("x", 7), Self.returnKey])
        let timer = try #require(typeAhead.timer)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .milliseconds(1900))
        #expect(typeAhead.isHolding && back.keys.isEmpty)
        await clock.advance(by: .milliseconds(100))
        await timer.value
        #expect(!typeAhead.isHolding)
        #expect(back.keys.count == 4 && zip(back.keys, text).allSatisfy { $0 === $1 }, "the events themselves")
        #expect(!typeAhead.hold(try press("x")))
        // One that comes later gets nothing.
        typeAhead.popoverIsHere(.remoteTerminals, of: host, in: sheet) { true }
    }

    /// The next key can come before the timer's turn. It must not overtake the others.
    @Test func aKeyAfterTheLimitComesBehindTheTextGivenBack() throws {
        let (_, back) = try terminalGetsKeysBack()
        typeAhead.begin(on: host, for: .servers, opener: nil, at: 10)
        try hold([("l", 37)])
        #expect(!typeAhead.hold(try press("s", at: 10.1 + PickerTypeAhead.limit)))
        #expect(back.characters == ["l"])
        #expect(!typeAhead.isHolding && typeAhead.timer == nil)
    }

    @Test func closedBeforeItCameGivesTheTextBackAtOnce() throws {
        let (_, back) = try terminalGetsKeysBack()
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        try hold([("l", 37), Self.returnKey])
        typeAhead.popoverCloses(.reminders, on: host)
        typeAhead.popoverCloses(.bellFeed, on: sheet)
        typeAhead.popoverCloses(.bellFeed, on: nil)
        #expect(typeAhead.isHolding && back.keys.isEmpty)
        typeAhead.popoverCloses(.bellFeed, on: host)
        #expect(!typeAhead.isHolding)
        #expect(back.characters == ["l"])
    }

    enum Change: CaseIterable { case focus, terminalIsGone, anotherWindowIsKey, sheet, longAgo }

    @Test(arguments: Change.allCases)
    func nothingGoesBackToAnotherTerminal(change: Change) throws {
        let covered = HostWindow()
        covered.isKey = true
        let terminal = Terminal(), other = Terminal()
        let content = try #require(covered.contentView)
        content.addSubview(terminal)
        content.addSubview(other)
        #expect(covered.makeFirstResponder(terminal))
        typeAhead.terminalWithKeyboard = { $0.firstResponder as? Terminal }
        var back = 0
        typeAhead.sendBack = { _, _ in back += 1 }
        for changes in [false, true] {
            typeAhead.begin(on: covered, for: .bellFeed, opener: nil, at: 10)
            #expect(typeAhead.hold(try press("l", in: covered)))
            if changes {
                switch change {
                case .focus: covered.makeFirstResponder(other)
                case .terminalIsGone: terminal.removeFromSuperview()
                case .anotherWindowIsKey: covered.isKey = false
                case .sheet: covered.shown = sheet
                case .longAgo: typeAhead.now = { 10.1 + PickerTypeAhead.staleAfter }
                }
            }
            typeAhead.popoverCloses(.bellFeed, on: covered)
            #expect(!typeAhead.isHolding)
            #expect(back == 1, "only before the change")
        }
    }

    /// Without a popover, a Return that is still down must not run the text given back.
    @Test(arguments: [true, false])
    func aHeldReturnDoesNotGoOnInTheTerminal(isClosed: Bool) throws {
        let (_, back) = try terminalGetsKeysBack()
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        try hold([("l", 37), Self.returnKey])
        if isClosed { typeAhead.popoverCloses(.bellFeed, on: host) }
        let late = 10.1 + PickerTypeAhead.limit
        #expect(typeAhead.hold(try press("\r", at: late, isARepeat: true, keyCode: 36)))
        #expect(typeAhead.hold(try press("\r", at: late, isARepeat: true, keyCode: 36)))
        #expect(back.characters == ["l"])
        #expect(!typeAhead.hold(try press("\r", at: late, keyCode: 36)), "a new press")
        #expect(!typeAhead.hold(try press("\r", at: late, isARepeat: true, keyCode: 36)))
    }

    @Test func aNewReturnAfterTheLimitGoesOnWithItsRepeats() throws {
        _ = try terminalGetsKeysBack()
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        try hold([Self.returnKey])
        let late = 10.1 + PickerTypeAhead.limit
        #expect(!typeAhead.hold(try press("\r", at: late, keyCode: 36)))
        #expect(!typeAhead.hold(try press("\r", at: late, isARepeat: true, keyCode: 36)))
    }

    /// `x` held in vim: its press was given back, so its repeats belong to the terminal too.
    @Test func aHeldLetterGoesOnInTheTerminal() throws {
        let (_, back) = try terminalGetsKeysBack()
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        try hold([("x", 7)])
        #expect(typeAhead.hold(try press("x", isARepeat: true, keyCode: 7)))
        typeAhead.popoverCloses(.bellFeed, on: host)
        #expect(back.characters == ["x", "x"])
        #expect(!typeAhead.hold(try press("x", isARepeat: true, keyCode: 7)))
    }

    /// The press came before the list was seen, and Return's closes it: the
    /// repeats would delete Reminders, or run what stands in the terminal.
    @Test(arguments: [("\u{7f}", 51), ("\r", 36)] as [(String, UInt16)])
    func theRestOfAHeldKeyDoesNotGoOnInOrBehindThePopover(characters: String, code: UInt16) throws {
        _ = popoverGets()
        typeAhead.begin(on: host, for: .reminders, opener: nil, at: 10)
        try hold([(characters, code)])
        typeAhead.popoverIsHere(.reminders, of: host, in: sheet) { true }
        #expect(!typeAhead.isHolding)
        for window in [sheet, host] { #expect(typeAhead.hold(try press(characters, isARepeat: true, in: window, keyCode: code))) }
        #expect(!typeAhead.hold(try press(characters, in: sheet, keyCode: code)), "a new press")
    }

    @Test func aHeldArrowGoesOnInThePopover() throws {
        let got = popoverGets()
        typeAhead.begin(on: host, for: .reminders, opener: nil, at: 10)
        try hold([Self.down])
        typeAhead.popoverIsHere(.reminders, of: host, in: sheet) { true }
        #expect(got.keys.count == 1)
        #expect(!typeAhead.hold(try press("\u{F701}", isARepeat: true, in: sheet, keyCode: 125)))
    }

    /// No popover came, and the user clicked another Pane and typed on.
    @Test func aTerminalThatGotTheKeyboardMeanwhileGetsWhatWasTypedInIt() throws {
        let (_, back) = try terminalGetsKeysBack()
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        try hold([("a", 0), Self.returnKey])
        let other = Terminal(frame: CGRect(x: 0, y: 20, width: 10, height: 10))
        try #require(host.contentView).addSubview(other)
        #expect(host.makeFirstResponder(other))
        try hold([("l", 37), ("s", 1), Self.returnKey])
        typeAhead.sendBack = { event, view in
            #expect(view === other)
            back.keys.append(event)
        }
        typeAhead.popoverCloses(.bellFeed, on: host)
        #expect(back.characters == ["l", "s"])
    }

    /// ⇧⌘B closes the Bell Feed, and a Return typed for the terminal comes while
    /// the popover still has the keyboard. It must not jump, nor a Delete remove a Reminder.
    @Test func aPopoverThatClosesGetsNothingMore() throws {
        _ = popoverGets()
        _ = try terminalGetsKeysBack()
        let other = HostWindow()
        for popover in [TypeAheadPopover.bellFeed, .reminders] {
            typeAhead.begin(on: host, for: popover, opener: nil, at: 10)
            typeAhead.popoverIsHere(popover, of: host, in: sheet) { true }
            #expect(!typeAhead.hold(try press("\r", in: sheet, keyCode: 36)))
            typeAhead.popoverCloses(.servers, on: host)
            typeAhead.popoverCloses(popover, on: other)
            #expect(!typeAhead.hold(try press("\r", in: sheet, keyCode: 36)), "it stays")
            typeAhead.popoverCloses(popover, on: host)
            #expect(typeAhead.hold(try press("\r", in: sheet, keyCode: 36)))
            #expect(typeAhead.hold(try press("\u{7f}", in: sheet, keyCode: 51)))
            #expect(typeAhead.hold(try press("\u{7f}", .command, in: sheet, keyCode: 51)))
            #expect(!typeAhead.hold(try press("b", [.command, .shift], in: sheet)), "opens it again")
            #expect(!typeAhead.hold(try press("x")), "the terminal's")
            #expect(!typeAhead.hold(try press("x", at: 10.1 + PickerTypeAhead.closingTime, in: sheet)), "another popover in the same window")
        }
        // The same window again, as AppKit may do.
        typeAhead.begin(on: host, for: .reminders, opener: nil, at: 10)
        typeAhead.popoverIsHere(.reminders, of: host, in: sheet) { true }
        #expect(!typeAhead.hold(try press("\r", in: sheet, keyCode: 36)))
    }

    @Test func aSheetStillDropsThem() throws {
        let (_, back) = try terminalGetsKeysBack()
        typeAhead.begin(on: host, at: 10)
        #expect(typeAhead.timer == nil)
        try hold([("l", 37)])
        #expect(!typeAhead.hold(try press("s", at: 10.1 + PickerTypeAhead.limit)))
        #expect(back.keys.isEmpty)
    }

    /// The Command Palette's row: its keys are held before the popover is asked for.
    @Test func keysAfterAPaletteRowWaitForThePopover() throws {
        let covered = HostWindow()
        covered.shown = SheetWindow(on: covered)
        let got = popoverGets()
        typeAhead.begin(on: covered, afterSheet: true, opener: nil, at: 10)
        #expect(typeAhead.hold(try press("\u{F701}", in: covered, keyCode: 125)))
        typeAhead.sheetClosed(on: covered) { typeAhead.begin(on: covered, for: .bellFeed, opener: nil, at: 11) }
        #expect(typeAhead.hold(try press("\r", at: 11, in: covered, keyCode: 36)))
        typeAhead.popoverIsHere(.bellFeed, of: covered, in: sheet) { true }
        #expect(got.keys.map(\.keyCode) == [125, 36])
    }

    /// A held chord opens or closes once.
    @Test func theRestOfAHeldShortcutDoesNothing() throws {
        typeAhead.begin(on: host, for: .bellFeed, opener: try press("b", [.command, .shift]), at: 10)
        typeAhead.end()
        #expect(typeAhead.hold(try press("b", [.command, .shift], isARepeat: true)))
        #expect(!typeAhead.hold(try press("b", [.command, .shift])))
        typeAhead.noteOpeningKey(try press("b", [.command, .shift]))
        #expect(typeAhead.hold(try press("b", [.command, .shift], isARepeat: true)))
        #expect(!typeAhead.isHolding)
    }

    // MARK: - The search field of a popover

    /// A popover with a field that hasn't the keyboard, in `sheet`.
    private final class Searched {
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        var isOffered = true
        /// How often the field was asked for.
        var asked = 0
        private(set) lazy var search = TypeAheadSearch(isOffered: { [unowned self] in isOffered }, focus: { [unowned self] in asked += 1 })
    }

    private func searched(isHere: Bool = true) throws -> Searched {
        let searched = Searched()
        try #require(sheet.contentView).addSubview(searched.field)
        typeAhead.clock = TestClock()
        if isHere { arrives(searched) }
        return searched
    }

    /// Also what the watcher says each time the first responder changes.
    private func arrives(_ searched: Searched, takesKeys: Bool = true) {
        typeAhead.popoverIsHere(.remoteTerminals, of: host, in: sheet, search: searched.search) { takesKeys }
    }

    private func getsField(_ searched: Searched) {
        #expect(sheet.makeFirstResponder(searched.field))
        arrives(searched)
    }

    /// The event itself, once the field has the keyboard.
    @Test func aLetterOnTheListGoesToTheFieldFirst() throws {
        let searched = try searched(), got = popoverGets()
        let letter = try press("a", in: sheet, keyCode: 0)
        #expect(typeAhead.hold(letter))
        #expect(searched.asked == 1)
        arrives(searched)
        #expect(got.keys.isEmpty, "the list still has the keyboard")
        getsField(searched)
        #expect(got.keys.count == 1 && got.keys.first === letter)
        #expect(!typeAhead.isHolding && typeAhead.timer == nil)
        #expect(!typeAhead.hold(try press("b", in: sheet)), "the field has the keyboard now")
        #expect(searched.asked == 1)
    }

    @Test func keysAfterTheLetterKeepTheirOrder() throws {
        let searched = try searched(), got = popoverGets()
        let keys: [(String, UInt16)] = [("a", 0), ("p", 35), Self.delete, (" ", 49), Self.down, Self.returnKey, ("x", 7), Self.returnKey]
        for (characters, code) in keys { #expect(typeAhead.hold(try press(characters, in: sheet, keyCode: code))) }
        #expect(searched.asked == 1)
        getsField(searched)
        #expect(got.keys.map(\.keyCode) == [0, 35, 51, 49, 125, 36], "nothing follows the first Return")
    }

    // MARK: Keys that name the popover's host, as on macOS 26, or no window

    /// `window` nil: none.
    private func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false, naming window: NSWindow?, keyCode: UInt16 = 0) throws -> NSEvent {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 10, windowNumber: window?.windowNumber ?? 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: keyCode))
        try #require(event.window === window)
        return event
    }

    @Test(arguments: [true, false])
    func lettersOnTheListThatNameTheHostGoToTheField(namesHost: Bool) throws {
        let searched = try searched(), got = popoverGets(), window = namesHost ? host : nil
        #expect(!typeAhead.hold(try key(Self.down.0, naming: window, keyCode: Self.down.1)), "the list's")
        #expect(!typeAhead.hold(try key("f", .command, naming: window, keyCode: 3)))
        #expect(!typeAhead.hold(try key("a", isARepeat: true, naming: window)))
        let keys = [try key("a", naming: window), try key("p", naming: window, keyCode: 35), try key("p", isARepeat: true, naming: window, keyCode: 35),
                    try key(Self.delete.0, naming: window, keyCode: 51), try key("\r", naming: window, keyCode: 36)]
        for key in keys { #expect(typeAhead.hold(key)) }
        #expect(searched.asked == 1)
        getsField(searched)
        #expect(got.keys.count == keys.count && zip(got.keys, keys).allSatisfy { $0 === $1 })
        #expect(!typeAhead.hold(try key("i", naming: window)), "the field has the keyboard now")
        #expect(searched.asked == 1 && !typeAhead.isHolding)
    }

    @Test func lettersForAnotherWindowOrWithoutAPopoverStayWhereTheyAre() throws {
        let searched = try searched(), other = HostWindow()
        #expect(!typeAhead.hold(try key("a", naming: other)), "another window")
        sheet.isKey = false
        #expect(!typeAhead.hold(try key("a", naming: host)), "the terminal has the keyboard")
        sheet.isKey = true
        typeAhead.isOnScreen = { _ in false }
        #expect(!typeAhead.hold(try key("a", naming: host)), "the popover is gone")
        #expect(searched.asked == 0 && !typeAhead.isHolding)
    }

    /// While it fades out, and on macOS 26 also afterwards, the popover still says that it is key.
    @Test func aTerminalWithTheKeyboardKeepsItsLettersBesideAPopoverThatSaysItIsKey() throws {
        let searched = try searched(), (terminal, _) = try terminalGetsKeysBack()
        #expect(!typeAhead.hold(try key("a", naming: host)))
        #expect(searched.asked == 0 && !typeAhead.isHolding)
        #expect(host.makeFirstResponder(nil))
        #expect(typeAhead.hold(try key("a", naming: host)), "the terminal hasn't the keyboard")
        #expect(terminal.window === host && searched.asked == 1)
    }

    @Test func aPopoverThatWasToldToCloseTakesNoLettersOfTheHost() throws {
        let searched = try searched()
        typeAhead.popoverCloses(.remoteTerminals, on: host)
        for letter in ["a", "\r"] { #expect(typeAhead.hold(try key(letter, naming: host)), "no list gets it") }
        #expect(searched.asked == 0 && !typeAhead.isHolding)
        // It opens again.
        typeAhead.begin(on: host, for: .remoteTerminals, opener: nil, at: 10)
        arrives(searched)
        #expect(typeAhead.hold(try key("a", naming: host)))
        #expect(searched.asked == 1)
    }

    @Test(arguments: [true, false])
    func aClosingPopoverGetsNoKeyThatNamesTheHost(namesHost: Bool) throws {
        _ = try searched()
        let window = namesHost ? host : nil
        let keys: [(String, UInt16, NSEvent.ModifierFlags)] = [("\r", 36, []), ("\u{7f}", 51, []), ("\u{7f}", 51, .command), ("a", 0, [])]
        typeAhead.popoverCloses(.remoteTerminals, on: host)
        for (characters, code, modifiers) in keys { #expect(typeAhead.hold(try key(characters, modifiers, naming: window, keyCode: code))) }
        #expect(!typeAhead.hold(try key("u", .command, naming: window, keyCode: 32)), "opens it again")
        #expect(!typeAhead.hold(try key("\r", naming: HostWindow(), keyCode: 36)), "another window's")
        sheet.isKey = false
        #expect(!typeAhead.hold(try key("\r", naming: window, keyCode: 36)), "it has lost the keyboard")
        sheet.isKey = true
        typeAhead.isOnScreen = { _ in false }
        #expect(!typeAhead.hold(try key("\r", naming: window, keyCode: 36)), "it is gone")
    }

    @Test func aTerminalWithTheKeyboardGetsItsKeysWhileAPopoverCloses() throws {
        _ = try searched()
        _ = try terminalGetsKeysBack()
        typeAhead.popoverCloses(.remoteTerminals, on: host)
        for (characters, code) in [("a", UInt16(0)), Self.returnKey, Self.delete] {
            #expect(!typeAhead.hold(try key(characters, naming: host, keyCode: code)))
            #expect(typeAhead.hold(try key(characters, naming: sheet, keyCode: code)), "the popover's")
        }
    }

    /// Such as the find bar: what is typed there isn't the closing popover's.
    @Test func aTextFieldOfTheHostGetsItsKeysWhileAPopoverCloses() throws {
        _ = try searched()
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        try #require(host.contentView).addSubview(field)
        typeAhead.popoverCloses(.remoteTerminals, on: host)
        #expect(typeAhead.hold(try key("a", naming: host)))
        #expect(host.makeFirstResponder(field))
        #expect(!typeAhead.hold(try key("a", naming: host)))
    }

    /// SwiftUI reports that the first one closes only after the next was asked for.
    @Test func aLateCloseTakesNoKeysFromTheNextPopover() throws {
        _ = try searched()
        let next = HostWindow()
        next.isKey = true
        var got: [UInt16] = []
        typeAhead.send = { event, window in
            #expect(window === next)
            got.append(event.keyCode)
        }
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        typeAhead.popoverCloses(.remoteTerminals, on: host)
        #expect(typeAhead.hold(try key(Self.down.0, naming: host, keyCode: Self.down.1)))
        #expect(typeAhead.isHolding)
        typeAhead.popoverIsHere(.bellFeed, of: host, in: next) { true }
        #expect(got == [Self.down.1])
        #expect(!typeAhead.hold(try key("\r", naming: host, keyCode: 36)), "the next one's, while the first still fades")
    }

    /// From one popover to the next, on macOS 27: the first one's window still has the keyboard.
    @Test func keysThatNameThePopoverBeforeAreForTheNextOne() throws {
        _ = try searched()
        let next = HostWindow()
        var got: [UInt16] = []
        typeAhead.send = { event, window in
            #expect(window === next)
            got.append(event.keyCode)
        }
        typeAhead.popoverCloses(.remoteTerminals, on: host)
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        #expect(typeAhead.hold(try key(Self.down.0, naming: sheet, keyCode: Self.down.1)))
        typeAhead.popoverIsHere(.bellFeed, of: host, in: next) { true }
        #expect(got == [Self.down.1])
    }

    /// Also beside a terminal that is the host's first responder, as on macOS 27.
    @Test func thePopoverWithTheKeyboardIsKnown() throws {
        #expect(typeAhead.popoverWithKeyboard == nil)
        _ = try terminalGetsKeysBack()
        _ = try searched()
        let other = HostWindow(), key = try press("v", .command)
        for window in [nil, host, sheet] as [NSWindow?] {
            typeAhead.keyWindow = { window }
            let open = try #require(typeAhead.popoverWithKeyboard)
            #expect(open.kind == .remoteTerminals && open.window === sheet && open.host === host)
        }
        #expect(typeAhead.isKeyPressInPopover(key) && !typeAhead.isKeyPressInPopover(nil))
        typeAhead.keyWindow = { other }
        #expect(typeAhead.popoverWithKeyboard == nil, "another window has the keyboard")
        typeAhead.keyWindow = { nil }
        sheet.isKey = false
        #expect(typeAhead.popoverWithKeyboard == nil)
        sheet.isKey = true
        typeAhead.isOnScreen = { _ in false }
        #expect(typeAhead.popoverWithKeyboard == nil)
        typeAhead.isOnScreen = { _ in true }
        #expect(typeAhead.popoverWithKeyboard != nil)
        typeAhead.popoverCloses(.remoteTerminals, on: host)
        #expect(typeAhead.popoverWithKeyboard == nil && !typeAhead.isKeyPressInPopover(key))
    }

    @Test func aPopoverIsClosedUntilItIsAskedForAgain() throws {
        let other = HostWindow(), next = HostWindow()
        typeAhead.clock = TestClock()
        typeAhead.popoverCloses(.bellFeed, on: host)
        #expect(typeAhead.wasToldToClose(.bellFeed, on: host))
        #expect(!typeAhead.wasToldToClose(.reminders, on: host) && !typeAhead.wasToldToClose(.bellFeed, on: other) && !typeAhead.wasToldToClose(.bellFeed, on: nil))
        typeAhead.begin(on: host, for: .reminders, opener: nil, at: 10)
        #expect(typeAhead.wasToldToClose(.bellFeed, on: host))
        typeAhead.popoverIsHere(.reminders, of: host, in: sheet) { true }
        typeAhead.popoverIsHere(.bellFeed, of: host, in: next) { true }
        #expect(typeAhead.popoverWithKeyboard?.window === sheet, "a late report of the one that closes")
        typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
        #expect(!typeAhead.wasToldToClose(.bellFeed, on: host))
    }

    /// ⌘U, New Remote Terminal…, a folder and Return: held until the popover takes keys, or
    /// typed when it is there and still key.
    @Test(arguments: [true, false])
    func keysAfterAShortcutInThePopoverAreForTheSheetItOpens(isLive: Bool) throws {
        let searched = try searched(isHere: false)
        var got: [NSEvent] = []
        typeAhead.send = { [typeAhead, host] event, _ in
            got.append(event)
            if event.modifierFlags.contains(.command) { typeAhead.begin(on: host, opener: event, at: 10) }
        }
        typeAhead.begin(on: host, for: .remoteTerminals, opener: nil, at: 10)
        let chord = try key("n", .command, naming: host, keyCode: 45)
        let keys = [try key("a", naming: host), try key("p", naming: host, keyCode: 35), try key("\r", naming: host, keyCode: 36)]
        if isLive {
            arrives(searched)
            #expect(!typeAhead.hold(chord))
            typeAhead.send(chord, sheet)
            for key in keys { #expect(typeAhead.hold(key)) }
        } else {
            for key in [chord] + keys { #expect(typeAhead.hold(key)) }
            arrives(searched)
        }
        #expect(got.count == 1 && typeAhead.isHolding)
        typeAhead.sheetIsReady(SheetWindow(on: host))
        #expect(got.dropFirst().map(\.keyCode) == [0, 35, 36])
        #expect(searched.asked == 0)
    }

    /// Typed while the popover opens, then in it.
    @Test func lettersThatNameTheHostKeepTheirOrderWhileThePopoverOpens() throws {
        let searched = try searched(isHere: false), got = popoverGets()
        typeAhead.begin(on: host, for: .remoteTerminals, opener: nil, at: 10)
        #expect(typeAhead.hold(try key("a", naming: host)))
        arrives(searched, takesKeys: false)
        #expect(typeAhead.hold(try key("b", naming: host)))
        arrives(searched)
        #expect(typeAhead.hold(try key("c", naming: host)))
        getsField(searched)
        #expect(got.keys.compactMap(\.characters) == ["a", "b", "c"])
    }

    nonisolated static let noLetters: [(String, UInt16, NSEvent.ModifierFlags)] = [
        (" ", 49, []), ("\r", 36, []), ("\u{3}", 76, []), ("\u{1b}", 53, []), ("\t", 48, []), ("\u{7f}", 51, []), ("\u{7f}", 51, .command), ("\u{F728}", 117, []),
        ("\u{F700}", 126, []), ("\u{F702}", 123, []), ("\u{F704}", 122, []), ("e", 14, .command), ("\u{5}", 14, .control), ("e", 14, .control),
    ]

    @Test(arguments: noLetters)
    func whatDoesNotStartASearch(characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags) throws {
        let searched = try searched()
        #expect(!typeAhead.hold(try press(characters, modifiers, in: sheet, keyCode: code)))
        #expect(!typeAhead.hold(try press("a", isARepeat: true, in: sheet)))
        #expect(!typeAhead.hold(try press("a", in: HostWindow())), "another window")
        searched.isOffered = false
        #expect(!typeAhead.hold(try press("a", in: sheet)), "there is no field")
        #expect(searched.asked == 0 && !typeAhead.isHolding)
    }

    /// It has no characters, and a copy of it would lose the accent.
    @Test func aDeadKeyStartsASearch() throws {
        let searched = try searched(), got = popoverGets()
        let dead = try press("", .option, in: sheet, keyCode: 14), letter = try press("e", in: sheet, keyCode: 14)
        #expect(typeAhead.hold(dead) && typeAhead.hold(letter))
        getsField(searched)
        #expect(got.keys.count == 2 && got.keys.first === dead && got.keys.last === letter)
    }

    /// They never go to a terminal.
    @Test func aFieldThatNeverComesDropsTheKeys() async throws {
        let (_, back) = try terminalGetsKeysBack()
        let searched = try searched(), clock = TestClock(), got = popoverGets()
        typeAhead.clock = clock
        #expect(typeAhead.hold(try press("a", in: sheet)))
        let timer = try #require(typeAhead.timer)
        try #require(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(PickerTypeAhead.limit))
        #expect(await awaitTaskBounded(timer))
        #expect(!typeAhead.isHolding)
        getsField(searched)
        #expect(got.keys.isEmpty && back.keys.isEmpty)
        // Nor when the popover closes meanwhile.
        #expect(sheet.makeFirstResponder(nil))
        #expect(typeAhead.hold(try press("a", in: sheet)))
        typeAhead.popoverCloses(.remoteTerminals, on: host)
        #expect(!typeAhead.isHolding && back.keys.isEmpty)
    }

    /// Typed in the terminal's window, then in the popover's.
    @Test func lettersWhileThePopoverOpensReachTheField() throws {
        let (_, back) = try terminalGetsKeysBack()
        let searched = try searched(isHere: false), got = popoverGets()
        typeAhead.begin(on: host, for: .remoteTerminals, opener: nil, at: 10)
        try hold([Self.down, ("a", 0), ("p", 35)])
        arrives(searched, takesKeys: false)
        #expect(got.keys.isEmpty && searched.asked == 0)
        arrives(searched)
        #expect(got.keys.map(\.keyCode) == [125], "the list gets what comes before the letter")
        #expect(searched.asked == 1)
        for (characters, code) in [Self.delete, Self.returnKey] { #expect(typeAhead.hold(try press(characters, in: sheet, keyCode: code))) }
        getsField(searched)
        #expect(got.keys.map(\.keyCode) == [125, 0, 35, 51, 36])
        #expect(back.keys.isEmpty)
    }

    /// Only a Return pressed before the list was there may choose what isn't shown yet.
    @Test func aKeyIsUnseenOnlyWhenPressedBeforeThePopoverTookKeys() throws {
        let searched = try searched(isHere: false)
        var unseen: [Bool] = []
        typeAhead.send = { [typeAhead] _, _ in unseen.append(typeAhead.isDeliveringUnseen) }
        typeAhead.begin(on: host, for: .remoteTerminals, opener: nil, at: 9)
        #expect(typeAhead.hold(try press("a", at: 9.5)))
        arrives(searched)
        #expect(typeAhead.hold(try press("p", at: 10.5, in: sheet)))
        typeAhead.now = { 11 }
        getsField(searched)
        #expect(unseen == [true, false])
        #expect(!typeAhead.isDeliveringUnseen)
    }

    @Test func aDeleteBeforeAnyLetterStillEndsTheDelivery() throws {
        let searched = try searched(isHere: false), got = popoverGets()
        typeAhead.begin(on: host, for: .remoteTerminals, opener: nil, at: 10)
        try hold([Self.down, Self.delete, ("a", 0), Self.returnKey])
        arrives(searched)
        #expect(got.keys.map(\.keyCode) == [125])
        #expect(searched.asked == 0 && !typeAhead.isHolding)
    }

    /// The Bell Feed, Reminders and Servers have no field.
    @Test func otherPopoversStillDropLetters() throws {
        for popover in [TypeAheadPopover.bellFeed, .reminders, .servers] {
            let got = popoverGets()
            typeAhead.begin(on: host, for: popover, opener: nil, at: 10)
            try hold([("a", 0), Self.returnKey])
            typeAhead.popoverIsHere(popover, of: host, in: sheet) { true }
            #expect(got.keys.isEmpty && !typeAhead.isHolding)
            #expect(!typeAhead.hold(try press("a", in: sheet)))
        }
    }

    /// ⌘F, and what follows before the field has the keyboard.
    @Test func afterCommandFTheKeysWaitForTheField() throws {
        let searched = try searched(), got = popoverGets()
        typeAhead.searches(.bellFeed)
        #expect(!typeAhead.isHolding)
        typeAhead.searches(.remoteTerminals)
        #expect(typeAhead.hold(try press(Self.delete.0, in: sheet, keyCode: Self.delete.1)))
        getsField(searched)
        #expect(got.keys.map(\.keyCode) == [51])
        typeAhead.searches(.remoteTerminals)
        #expect(!typeAhead.isHolding, "the field has the keyboard already")
    }

    private final class HostWindow: OffscreenTestWindow {
        var shown: NSWindow?
        var isKey = false
        override var isKeyWindow: Bool { isKey }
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
