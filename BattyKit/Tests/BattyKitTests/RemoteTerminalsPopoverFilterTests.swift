// RemoteTerminalsPopoverFilterTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import SwiftUI
import Testing

/// The search field of the Remote Terminals popover, its sections, its keys and its focus, in a
/// window that is never shown. Texts are told apart by their number of characters.
/// One at a time: a window that gets the focus takes it from the others.
@MainActor
@Suite(.serialized)
struct RemoteTerminalsPopoverFilterTests {
    private typealias R = RemoteRelaunch

    private enum Key {
        static let up = ("\u{F700}", UInt16(126)), down = ("\u{F701}", UInt16(125))
        static let left = ("\u{F702}", UInt16(123)), right = ("\u{F703}", UInt16(124)), returnKey = ("\r", UInt16(36))
        static let delete = ("\u{7F}", UInt16(51)), escape = ("\u{1B}", UInt16(53)), tab = ("\t", UInt16(48)), f = ("f", UInt16(3))
    }

    /// A name of a length that no other text of the popover has.
    private static func name(_ word: String, _ length: Int) -> String { word.padding(toLength: length, withPad: "x", startingAt: 0) }
    private static let alpha = name("alpha", 29), bravo = name("bravo", 24), cobalt = name("cobalt", 25)
    private static let delta = name("delta", 26), eclair = name("eclair", 27), hidden = name("hidden", 28)

    private static func terminal(_ id: String, _ name: String, in folder: String, activeAt seconds: TimeInterval, ended: Bool = false, mine: Bool = true) -> TerminalInfo {
        var terminal = R.own(id, state: ended ? .exited(code: 0) : .running, mine: mine)
        terminal.lastOutputAt = R.t0.addingTimeInterval(seconds)
        terminal.title = name
        terminal.workingDirectory = folder
        return terminal
    }

    /// The list has them all under Disconnected: alpha, bravo, delta, hidden, and then
    /// cobalt and eclair, which ended.
    private static let onGordon = [
        terminal("alpha", alpha, in: "/srv/shop", activeAt: 50), terminal("bravo", bravo, in: "/srv/apis", activeAt: 40),
        terminal("cobalt", cobalt, in: "/opt/apis", activeAt: 30, ended: true), terminal("hidden", hidden, in: "/opt/a", activeAt: 10, mine: false),
    ]
    private static let onJoe = [
        terminal("delta", delta, in: "/opt/shop", activeAt: 20), terminal("eclair", eclair, in: "/opt/x", activeAt: 10, ended: true),
    ]

    @MainActor
    private final class Shown {
        let f: RemoteCreateFixture
        let calls: FakeTargetedGatewayCalls
        let snapshot: HeaderSnapshot
        let typeAhead = PickerTypeAhead()
        let dismissals: () -> Int

        init(f: RemoteCreateFixture, calls: FakeTargetedGatewayCalls) {
            final class Count { var value = 0 }
            let count = Count()
            (self.f, self.calls) = (f, calls)
            dismissals = { count.value }
            typeAhead.clock = TestClock()
            snapshot = HeaderSnapshot(
                RemoteTerminalsPopover(store: f.store, windowRuntime: f.window, onDismiss: { count.value += 1 })
                    .defaultAppStorage(f.defaults).environment(\.pickerTypeAhead, typeAhead),
                size: CGSize(width: 420, height: 900), isDeferred: false)
            snapshot.probe.window.actsAsKey = true
            typeAhead.now = { 10 }
            typeAhead.isOnScreen = { _ in true }
            typeAhead.keepsField(in: snapshot.probe.window)
        }

        var window: NSWindow { snapshot.probe.window }
        var field: NSTextField? { SessionPickerViewFixtures.textField(in: snapshot.probe.root) }
        var isInField: Bool { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
        var opened: [String?] { f.requests.map(\.1.reopenedTerminalID) }
        /// Its title is as long as the popover's, above it.
        var offersForgetAllEnded: Bool { snapshot.frames(of: "Forget All Ended").contains { $0.minY > 100 } }
        /// What was forgotten or ended.
        var removed: [String] {
            calls.calls.compactMap {
                switch $0 {
                case .forget(_, let id): "forget \(id)"
                case .terminate(_, let id): "terminate \(id)"
                default: nil
                }
            }
        }

        /// As the app's key monitor and `NSApplication` send it: a chord is first offered as a key equivalent.
        func press(_ key: (String, UInt16), _ modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false, namesWindow: Bool = true) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: namesWindow ? window.windowNumber : 0, context: nil,
                characters: key.0, charactersIgnoringModifiers: key.0, isARepeat: isARepeat, keyCode: key.1))
            try #require(event.window === (namesWindow ? window : nil))
            if typeAhead.hold(event) { return }
            if modifiers.contains(.command), window.performKeyEquivalent(with: event) { return }
            window.sendEvent(event)
        }

        /// After an `await`: SwiftUI takes the focus from a field when another
        /// test's window gets it meanwhile.
        func stayInField() throws {
            guard !isInField else { return }
            let field = try #require(field)
            #expect(window.makeFirstResponder(field))
            field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
        }

        /// `count` times ↓, until the list shows what is selected.
        func goDown(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            for _ in 0..<count { try press(Key.down) }
            await snapshot.probe.settleConverged(sourceLocation: sourceLocation)
        }

        var isCollapsed: Bool { f.defaults.bool(forKey: SettingsPreference.remoteTerminalsDisconnectedCollapsedKey) }

        func type(_ text: String, namesWindow: Bool = true) throws {
            for letter in text { try press((String(letter), 7), namesWindow: namesWindow) }
        }

        func shows(_ names: [String]) -> Bool {
            let all = [alpha, bravo, cobalt, delta, eclair, hidden]
            return all.filter { snapshot.text($0) != nil } == names
        }

        func goToField(sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try press(Key.f, .command)
            try await arriveInField(sourceLocation: sourceLocation)
        }

        /// Until the field has got the keys that were held for it. It can lose the
        /// focus again before the next turn of this test.
        func arriveInField(sourceLocation: SourceLocation = #_sourceLocation) async throws {
            await snapshot.wait(until: { !typeAhead.isHolding }, sourceLocation: sourceLocation)
            try stayInField()
        }

        func leaveField(sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try press(Key.tab)
            await snapshot.wait(until: { !isInField }, sourceLocation: sourceLocation)
        }

        /// The "…" button of a row, counted from 0. The rows' other buttons have no view of their own.
        func focusMoreButton(ofRow row: Int, sourceLocation: SourceLocation = #_sourceLocation) throws {
            let buttons = snapshot.controls.map(\.control).filter { $0 is NSPopUpButton }
            try #require(buttons.count == 5, sourceLocation: sourceLocation)
            #expect(window.makeFirstResponder(buttons[row]), sourceLocation: sourceLocation)
            #expect(window.firstResponder === buttons[row], sourceLocation: sourceLocation)
        }

        /// SwiftUI's taps need a window that is ordered in; this one is left of every
        /// display. AppKit then gives the keyboard to the first field.
        func orderIn() async {
            snapshot.probe.window.orderInOffscreen()
            await snapshot.probe.settleConverged()
        }

        /// A click on the row with `name`.
        func click(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let frame = try #require(snapshot.text(name), sourceLocation: sourceLocation).frame
            let place = snapshot.probe.root.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
            for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, 0)] {
                NSApplication.shared.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: pressure)))
                await snapshot.probe.settleConverged(sourceLocation: sourceLocation)
            }
        }

        func goToList(sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await goToField(sourceLocation: sourceLocation)
            try await leaveField(sourceLocation: sourceLocation)
        }
    }

    private func popover(gordon: [TerminalInfo] = onGordon, joe: [TerminalInfo] = onJoe, _ body: (Shown) async throws -> Void) async throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe], remoteViewData: FakeRemoteData.inFront())
        defer { f.tearDown() }
        let calls = FakeTargetedGatewayCalls()
        f.store.remoteCalls = calls
        f.store.remoteTerminalRegistry = f.store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
        for pin in ["aa11", "bb22"] {
            calls.answer("device", pin: pin, with: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: R.me, permissions: ["controlOwn"]))))
        }
        // An ended one is listed only if it was seen running.
        for ended in [false, true] {
            for (pin, terminals) in [("aa11", gordon), ("bb22", joe)] {
                let listed = terminals.map { one in
                    var one = one
                    if !ended { one.state = .running }
                    return one
                }
                calls.answer("terminals", pin: pin, with: .success(.terminals(listed)))
            }
            await f.store.remoteTerminalRegistry.refresh(pins: ["aa11", "bb22"])
        }
        let shown = Shown(f: f, calls: calls)
        defer { shown.snapshot.probe.tearDown() }
        await shown.snapshot.probe.settleConverged()
        try await body(shown)
    }

    private static let everything = [alpha, bravo, cobalt, delta, eclair, hidden]

    // MARK: - The list

    @Test func typingNarrowsTheListAndTheEmptyFieldBringsItBack() async throws {
        try await popover { shown in
            await shown.snapshot.wait { shown.shows(Self.everything) }
            #expect(!shown.isInField, "the list has the focus at first")
            try await shown.goToField()
            try shown.type("SHOP")
            await shown.snapshot.wait { shown.shows([Self.alpha, Self.delta]) }
            try shown.stayInField()
            try shown.type(" gord")
            await shown.snapshot.wait { shown.shows([Self.alpha]) }
            try shown.stayInField()
            for _ in 0..<9 { try shown.press(Key.delete) }
            await shown.snapshot.wait { shown.shows(Self.everything) }
            #expect(shown.field?.stringValue == "")
        }
    }

    @Test func noMatchHasItsOwnText() async throws {
        try await popover { shown in
            try await shown.goToField()
            try shown.type("zzzz ")
            await shown.snapshot.wait { shown.snapshot.text("No remote terminals match \u{201C}zzzz\u{201D}.") != nil }
            #expect(shown.shows([]))
            #expect(shown.snapshot.text("No remote terminals.") == nil)
        }
    }

    @Test func forgetAllEndedIsHiddenWhileFiltering() async throws {
        try await popover { shown in
            await shown.snapshot.wait { shown.offersForgetAllEnded }
            try await shown.goToField()
            // It leaves an ended one.
            try shown.type("cobalt")
            await shown.snapshot.wait { shown.shows([Self.cobalt]) && !shown.offersForgetAllEnded }
            try shown.stayInField()
            try shown.press(Key.escape)
            await shown.snapshot.wait { shown.offersForgetAllEnded }
        }
    }

    @Test func thereIsNoFieldWithoutRows() async throws {
        try await popover(gordon: [], joe: []) { shown in
            #expect(shown.field == nil)
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: shown.window.windowNumber, context: nil,
                characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
            #expect(shown.window.performKeyEquivalent(with: event), "it must not reach the menu bar")
            await shown.snapshot.probe.settleConverged()
            #expect(shown.field == nil)
        }
    }

    // MARK: - Keys

    /// ⌘F goes there from the list, and stays there.
    @Test func commandFGoesToTheField() async throws {
        try await popover { shown in
            #expect(shown.field != nil && !shown.isInField)
            try await shown.goToField()
            try shown.type("shop")
            try shown.press(Key.f, .command)
            #expect(shown.isInField && shown.field?.stringValue == "shop")
            await shown.snapshot.wait { shown.shows([Self.alpha, Self.delta]) }
        }
    }

    /// The rows removed at the end aren't those selected before: a removal by the
    /// field can't pass for one by the list.
    @Test func deleteInTheFieldNeverForgetsOrEnds() async throws {
        try await popover { shown in
            try await shown.goToField()
            // An ended one, which offers Forget, and a running one, which offers End.
            for name in ["cobalt", "alpha"] {
                try shown.stayInField()
                try shown.type(name)
                await shown.snapshot.wait { shown.shows([name == "alpha" ? Self.alpha : Self.cobalt]) }
                try shown.stayInField()
                for isARepeat in [false, true] { try shown.press(Key.delete, isARepeat: isARepeat) }
                #expect(shown.field?.stringValue == String(name.dropLast(2)))
                try shown.press(Key.delete, .command)
                #expect(shown.field?.stringValue == "")
                await shown.snapshot.wait { shown.shows(Self.everything) }
                try shown.stayInField()
                for modifiers in [[], .command, .option, .control, .shift] as [NSEvent.ModifierFlags] { try shown.press(Key.delete, modifiers) }
                #expect(shown.isInField)
            }
            // The same keys in the list, on other rows.
            try shown.stayInField()
            try await shown.leaveField()
            try await shown.goDown(1)
            try shown.press(Key.delete, .command)
            await shown.snapshot.wait { !shown.removed.isEmpty }
            #expect(shown.removed == ["terminate bravo"])
            try await shown.goDown(4)
            try shown.press(Key.delete)
            await shown.snapshot.wait { shown.removed.count > 1 }
            #expect(shown.removed == ["terminate bravo", "forget eclair"])
        }
    }

    /// ⌘F and at once ⌫ or ⌘⌫: the list still has the keyboard, but they are meant
    /// for the field. Cobalt offers Forget, bravo End.
    @Test(arguments: [(5, NSEvent.ModifierFlags()), (2, .command)])
    func deleteRightAfterCommandFRemovesNothing(row: Int, modifiers: NSEvent.ModifierFlags) async throws {
        try await popover { shown in
            try await shown.goDown(row)
            try shown.press(Key.f, .command)
            try shown.press(Key.delete, modifiers)
            await shown.snapshot.wait { shown.isInField }
            await shown.snapshot.probe.settleConverged()
            #expect(shown.removed == [])
        }
    }

    /// A Delete that is held, or has other modifiers, removes nothing in the list.
    @Test func onlyAFreshPlainDeleteRemoves() async throws {
        try await popover { shown in
            // An ended one, then a running one.
            try await shown.goDown(4)
            for key in [Key.down, Key.up, Key.up, Key.up] {
                try shown.press(key)
                await shown.snapshot.probe.settleConverged()
                try shown.press(Key.delete, isARepeat: true)
                try shown.press(Key.delete, .command, isARepeat: true)
                for modifiers in [.option, .shift, .control, [.command, .option], [.command, .shift]] as [NSEvent.ModifierFlags] {
                    try shown.press(Key.delete, modifiers)
                }
            }
            await shown.snapshot.probe.settleConverged()
            #expect(shown.removed == [])
            try shown.press(Key.delete, .command)
            await shown.snapshot.wait { !shown.removed.isEmpty }
            #expect(shown.removed == ["terminate bravo"])
        }
    }

    /// No update runs between the last letter and the first Return: the user hasn't
    /// seen the match yet. The next one opens it.
    @Test(arguments: [NSEvent.ModifierFlags(), .option, .command])
    func returnOpensTheFirstMatchOnceItShows(modifiers: NSEvent.ModifierFlags) async throws {
        try await popover { shown in
            try await shown.goToField()
            try shown.type("api")
            try shown.press(Key.returnKey, modifiers)
            #expect(shown.field?.stringValue == "api")
            await shown.snapshot.wait { shown.shows([Self.bravo, Self.cobalt]) }
            await shown.snapshot.probe.settleConverged()
            #expect(shown.opened.isEmpty && shown.dismissals() == 0)
            try shown.stayInField()
            // Once, also when it is held.
            try shown.press(Key.returnKey, modifiers)
            try shown.press(Key.returnKey, modifiers)
            try shown.press(Key.returnKey, modifiers, isARepeat: true)
            await shown.snapshot.wait { shown.dismissals() > 0 }
            #expect(shown.opened == ["bravo"])
            #expect(shown.f.tree.allPanes.count == (modifiers == .command ? 2 : 1))
            if modifiers == .option {
                #expect(shown.f.requests.first?.1 == .attach(terminalID: "bravo", role: .observer))
            }
        }
    }

    /// Alpha is shown as selected, and bravo is, before the list shows it.
    @Test func aKeyActsOnlyOnTheRowThatIsShownAsSelected() async throws {
        try await popover { shown in
            try await shown.goDown(1)
            try shown.press(Key.down)
            for (key, modifiers) in [(Key.returnKey, NSEvent.ModifierFlags()), (Key.returnKey, .option), (Key.returnKey, .command), (Key.delete, .command)] {
                try shown.press(key, modifiers)
            }
            await shown.snapshot.probe.settleConverged()
            #expect(shown.opened.isEmpty && shown.removed.isEmpty)
            try shown.press(Key.returnKey)
            await shown.snapshot.wait { shown.dismissals() > 0 }
            #expect(shown.opened == ["bravo"])
        }
    }

    /// The Return of an input method ends the composition, and no more.
    @Test func returnWhileComposingOpensNothing() async throws {
        try await popover { shown in
            try await shown.goToField()
            try shown.type("sr")
            await shown.snapshot.wait { shown.shows([Self.alpha, Self.bravo]) }
            try shown.stayInField()
            let editor = try #require(shown.window.firstResponder as? NSTextView)
            editor.setMarkedText("v", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
            #expect(editor.hasMarkedText())
            try shown.press(Key.returnKey)
            await shown.snapshot.probe.settleConverged()
            #expect(shown.opened.isEmpty && shown.dismissals() == 0)
        }
    }

    @Test(arguments: [true, false])
    func escapeClearsTheTextAndThenCloses(fromField: Bool) async throws {
        try await popover { shown in
            try await shown.goToField()
            try shown.type("shop")
            await shown.snapshot.wait { shown.shows([Self.alpha, Self.delta]) }
            try shown.stayInField()
            if !fromField { try await shown.leaveField() }
            try shown.press(Key.escape)
            try shown.press(Key.escape, isARepeat: true)
            #expect(shown.isInField == fromField)
            await shown.snapshot.wait { shown.shows(Self.everything) && shown.field?.stringValue == "" }
            #expect(shown.dismissals() == 0)
            if fromField { try shown.stayInField() }
            try shown.press(Key.escape)
            #expect(shown.dismissals() == 1)
        }
    }

    /// The focus is on a button of another row than the selected one. Cobalt offers
    /// Forget, bravo End.
    @Test(arguments: [(5, NSEvent.ModifierFlags(), 4, "forget cobalt"), (2, .command, 0, "terminate bravo")])
    func deleteOnAFocusedButtonRemovesNothing(presses: Int, modifiers: NSEvent.ModifierFlags, buttonRow: Int, inList: String) async throws {
        try await popover { shown in
            for _ in 0..<presses { try shown.press(Key.down) }
            await shown.snapshot.probe.settleConverged()
            try shown.focusMoreButton(ofRow: buttonRow)
            // Before the view has heard of the new focus, and after that.
            for _ in 0..<2 {
                try shown.press(Key.delete, modifiers)
                await shown.snapshot.probe.settleConverged()
            }
            #expect(shown.removed == [])
            try await shown.goToList()
            try shown.press(Key.delete, modifiers)
            await shown.snapshot.wait { !shown.removed.isEmpty }
            #expect(shown.removed == [inList])
        }
    }

    @Test(arguments: [NSEvent.ModifierFlags(), .option, .command])
    func returnOnAFocusedButtonOpensNoOtherRow(modifiers: NSEvent.ModifierFlags) async throws {
        try await popover { shown in
            for _ in 0..<2 { try shown.press(Key.down) }
            await shown.snapshot.probe.settleConverged()
            try shown.focusMoreButton(ofRow: 0)
            await shown.snapshot.probe.settleConverged()
            try shown.press(Key.returnKey, modifiers)
            await shown.snapshot.probe.settleConverged()
            #expect(shown.opened.isEmpty && shown.dismissals() == 0)
            try await shown.goToList()
            try shown.press(Key.returnKey, modifiers)
            await shown.snapshot.wait { shown.dismissals() > 0 }
            #expect(shown.opened == ["bravo"])
        }
    }

    @Test func arrowsAndEscapeWorkOnAFocusedButton() async throws {
        try await popover { shown in
            try shown.focusMoreButton(ofRow: 4)
            await shown.snapshot.probe.settleConverged()
            for key in [Key.down, Key.down, Key.down, Key.up] { try shown.press(key) }
            try await shown.goToList()
            try shown.press(Key.delete, .command)
            await shown.snapshot.wait { !shown.removed.isEmpty }
            #expect(shown.removed == ["terminate bravo"])
            try shown.focusMoreButton(ofRow: 0)
            await shown.snapshot.probe.settleConverged()
            try shown.press(Key.escape)
            #expect(shown.dismissals() == 1)
        }
    }

    /// The rows' first buttons are drawn by SwiftUI, and Tab doesn't reach them in
    /// a hidden window. So this has a button of its own.
    private struct ListWithAButton: View {
        let heard: (RemoteTerminalsKey) -> Void
        let hasFocus: (Bool) -> Void
        @FocusState private var isOnButton: Bool
        @FocusState private var focus: RemoteTerminalsKey.Focus?

        var body: some View {
            VStack {
                Button("Show Output") {}
                    .buttonStyle(.bordered)
                    .focusable()
                    .focused($isOnButton)
            }
            .remoteTerminalsListKeys($focus) { key in
                heard(key)
                return .handled
            }
            .onAppear { isOnButton = true }
            .onChange(of: isOnButton) { hasFocus(isOnButton) }
        }
    }

    @Test func aDrawnButtonHandsOnlyTheArrowsAndEscapeToTheList() async throws {
        final class Heard { var keys: [RemoteTerminalsKey] = []; var isOnButton = false }
        let heard = Heard()
        let probe = LayoutConvergenceProbe(
            ListWithAButton(heard: { heard.keys.append($0) }, hasFocus: { heard.isOnButton = $0 }), size: CGSize(width: 200, height: 100))
        defer { probe.tearDown() }
        probe.window.actsAsKey = true
        await probe.settleConverged()
        try #require(heard.isOnButton)
        let chords: [((String, UInt16), NSEvent.ModifierFlags)] = [
            (Key.delete, []), (Key.delete, .command), (Key.returnKey, []), (Key.returnKey, .option), (Key.returnKey, .command),
            (Key.up, []), (Key.down, []), (Key.escape, []),
        ]
        for (key, modifiers) in chords {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: probe.window.windowNumber, context: nil,
                characters: key.0, charactersIgnoringModifiers: key.0, isARepeat: false, keyCode: key.1))
            if modifiers.contains(.command), probe.window.performKeyEquivalent(with: event) { continue }
            probe.window.sendEvent(event)
        }
        #expect(heard.isOnButton)
        #expect(heard.keys == [.up, .down, .escape])
    }

    // MARK: - Typing on the list

    /// Also with events that name no window.
    @Test(arguments: [true, false])
    func typingOnTheListSearches(namesWindow: Bool) async throws {
        try await popover { shown in
            #expect(!shown.isInField)
            try shown.type("shop gord", namesWindow: namesWindow)
            try await shown.arriveInField()
            #expect(shown.field?.stringValue == "shop gord", "every letter arrives, in its order")
            await shown.snapshot.wait { shown.shows([Self.alpha]) }
            #expect(shown.opened.isEmpty && shown.removed.isEmpty)
        }
    }

    @Test func typingOnAFocusedButtonSearches() async throws {
        try await popover { shown in
            try shown.focusMoreButton(ofRow: 1)
            await shown.snapshot.probe.settleConverged()
            try shown.type("shop")
            try await shown.arriveInField()
            #expect(shown.field?.stringValue == "shop")
        }
    }

    /// Cobalt, which offers Forget, is selected.
    @Test func deleteRightAfterALetterEditsTheText() async throws {
        try await popover { shown in
            try await shown.goDown(5)
            try shown.type("ab")
            try shown.press(Key.delete)
            try await shown.arriveInField()
            #expect(shown.field?.stringValue == "a")
            await shown.snapshot.probe.settleConverged()
            #expect(shown.removed == [])
        }
    }

    /// Alpha is shown as selected. The first Return comes before the match shows, so
    /// it opens neither; the next one opens the match.
    @Test func returnRightAfterTypingOnTheListWaitsForTheMatch() async throws {
        try await popover { shown in
            try await shown.goDown(1)
            try shown.type("api")
            try shown.press(Key.returnKey)
            try await shown.arriveInField()
            await shown.snapshot.wait { shown.shows([Self.bravo, Self.cobalt]) }
            await shown.snapshot.probe.settleConverged()
            #expect(shown.opened.isEmpty && shown.dismissals() == 0)
            try shown.stayInField()
            try shown.press(Key.returnKey)
            await shown.snapshot.wait { shown.dismissals() > 0 }
            #expect(shown.opened == ["bravo"])
        }
    }

    @Test func returnWithoutAMatchOpensNothing() async throws {
        try await popover { shown in
            try await shown.goDown(1)
            try shown.type("zzzz")
            try await shown.arriveInField()
            await shown.snapshot.wait { shown.shows([]) }
            await shown.snapshot.probe.settleConverged()
            try shown.stayInField()
            try shown.press(Key.returnKey)
            await shown.snapshot.probe.settleConverged()
            #expect(shown.opened.isEmpty && shown.dismissals() == 0)
        }
    }

    @Test func aLetterReplacesTheOldSearch() async throws {
        try await popover { shown in
            try await shown.goToField()
            try shown.type("shop")
            await shown.snapshot.wait { shown.shows([Self.alpha, Self.delta]) }
            try shown.stayInField()
            try await shown.leaveField()
            try shown.type("api")
            try await shown.arriveInField()
            #expect(shown.field?.stringValue == "api")
            await shown.snapshot.wait { shown.shows([Self.bravo, Self.cobalt]) }
        }
    }

    // MARK: - Clicks

    @Test func aClickLeavesTheKeyboardInTheSearchField() async throws {
        try await popover { shown in
            await shown.orderIn()
            try await shown.goToField()
            try shown.type("shop")
            await shown.snapshot.wait { shown.shows([Self.alpha, Self.delta]) }
            try shown.stayInField()
            try await shown.click(Self.delta)
            #expect(shown.isInField)
            try shown.type("zz")
            #expect(shown.field?.stringValue == "shopzz")
            await shown.snapshot.wait { shown.shows([]) }
        }
    }

    /// Delta isn't what a search or an arrow selects first.
    @Test(arguments: [true, false])
    func aClickSelectsTheRowForReturn(inField: Bool) async throws {
        try await popover { shown in
            await shown.orderIn()
            if inField {
                try await shown.goToField()
                try shown.type("shop")
                await shown.snapshot.wait { shown.shows([Self.alpha, Self.delta]) }
                try shown.stayInField()
            } else {
                try await shown.goToList()
            }
            #expect(shown.isInField == inField)
            try await shown.click(Self.delta)
            #expect(shown.isInField == inField)
            try shown.press(Key.returnKey)
            await shown.snapshot.wait { shown.dismissals() > 0 }
            #expect(shown.opened == ["delta"])
        }
    }

    /// Whatever window a key names and whoever gets it: here it goes straight to the list.
    /// Bravo offers Open and End, cobalt Forget.
    @Test func aListToldToCloseOpensAndRemovesNothing() async throws {
        try await popover { shown in
            let host = SessionPickerViewFixtures.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false
            shown.f.store.terminateHandler = {}
            shown.f.store.registerNSWindow(host, for: shown.f.window.id)
            defer { shown.f.store.unregisterNSWindow(host) }
            try await shown.goDown(2)
            shown.typeAhead.popoverCloses(.remoteTerminals, on: host)
            for (key, modifiers) in [(Key.delete, .command), (Key.returnKey, NSEvent.ModifierFlags()), (Key.escape, NSEvent.ModifierFlags())] {
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: shown.window.windowNumber, context: nil,
                    characters: key.0, charactersIgnoringModifiers: key.0, isARepeat: false, keyCode: key.1))
                if modifiers.isEmpty || !shown.window.performKeyEquivalent(with: event) { shown.window.sendEvent(event) }
            }
            // It opens again, and its keys act.
            shown.typeAhead.begin(on: host, for: .remoteTerminals, opener: nil, at: 10)
            shown.typeAhead.end()
            try await shown.goDown(3)
            try shown.press(Key.delete)
            await shown.snapshot.wait { !shown.removed.isEmpty }
            #expect(shown.removed == ["forget cobalt"])
            #expect(shown.opened.isEmpty && shown.dismissals() == 0)
        }
    }

    /// Tab went to the list, so Delete there is for the clicked row and not for the text.
    @Test func aClickDuringASearchLeavesTheKeyboardOnTheList() async throws {
        try await popover { shown in
            await shown.orderIn()
            try await shown.goToField()
            try shown.type("apis")
            await shown.snapshot.wait { shown.shows([Self.bravo, Self.cobalt]) }
            try shown.stayInField()
            try await shown.leaveField()
            try await shown.click(Self.cobalt)
            #expect(!shown.isInField)
            try shown.press(Key.delete)
            await shown.snapshot.wait { !shown.removed.isEmpty }
            #expect(shown.removed == ["forget cobalt"])
            #expect(shown.field?.stringValue == "apis")
        }
    }

    // MARK: - The selection

    /// Zulu is the last of a long list, whose rows outside the view aren't built.
    @Test func theArrowsScrollToARowThatIsNotBuiltYet() async throws {
        let zulu = Self.name("zulu", 30)
        let many = (0..<200).map { Self.terminal("t\($0)", "row\($0)", in: "/srv", activeAt: 50) }
        try await popover(gordon: many + [Self.terminal("zulu", zulu, in: "/srv", activeAt: 50)], joe: []) { shown in
            #expect(shown.snapshot.text(zulu) == nil)
            try shown.press(Key.up)
            await shown.snapshot.wait { shown.snapshot.text(zulu) != nil }
        }
    }

    /// Bravo is the second row, then the first one, since it asks.
    @Test func theSelectionStaysWithItsTerminal() async throws {
        try await popover { shown in
            for _ in 0..<2 { try shown.press(Key.down) }
            var swapped = Array(Self.onGordon.prefix(2))
            swapped[1].attention = TerminalAttention(level: .question)
            shown.calls.answer("terminals", pin: "aa11", with: .success(.terminals(swapped)))
            await shown.f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
            await shown.snapshot.wait {
                guard let alpha = shown.snapshot.text(Self.alpha), let bravo = shown.snapshot.text(Self.bravo) else { return false }
                return bravo.frame.minY < alpha.frame.minY
            }
            try shown.press(Key.returnKey)
            await shown.snapshot.wait { shown.dismissals() > 0 }
            #expect(shown.opened == ["bravo"])
        }
    }

    /// Cobalt is the fifth row, and eclair comes to its place.
    @Test(arguments: [true, false])
    func aTerminalThatGoesAwayLeavesNothingSelected(inField: Bool) async throws {
        try await popover { shown in
            if inField { try await shown.goToField() }
            try await shown.goDown(5)
            shown.calls.answer("terminals", pin: "aa11", with: .success(.terminals(Self.onGordon.filter { $0.id != "cobalt" })))
            await shown.f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
            await shown.snapshot.wait { shown.shows([Self.alpha, Self.bravo, Self.delta, Self.eclair, Self.hidden]) }
            if inField { try shown.stayInField() }
            for modifiers in [[], .option, .command] as [NSEvent.ModifierFlags] { try shown.press(Key.returnKey, modifiers) }
            await shown.snapshot.probe.settleConverged()
            #expect(shown.opened.isEmpty)
            if inField { try shown.stayInField() }
            try await shown.goDown(1)
            if inField { try shown.stayInField() }
            try shown.press(Key.returnKey)
            await shown.snapshot.wait { shown.dismissals() > 0 }
            #expect(shown.opened == ["alpha"])
        }
    }

    @Test func clearingKeepsTheSelectedRow() async throws {
        try await popover { shown in
            try await shown.goToField()
            try shown.type("delta")
            try shown.press(Key.escape)
            await shown.snapshot.wait { shown.shows(Self.everything) }
            try shown.stayInField()
            try shown.press(Key.returnKey)
            await shown.snapshot.wait { shown.dismissals() > 0 }
            #expect(shown.opened == ["delta"])
        }
    }

    @Test func aSpaceAtTheEndKeepsTheSelection() async throws {
        try await popover { shown in
            try await shown.goToField()
            try shown.type("shop")
            try shown.press(Key.down)
            try shown.type(" ")
            await shown.snapshot.wait { shown.shows([Self.alpha, Self.delta]) }
            #expect(shown.field?.stringValue == "shop ")
            try shown.stayInField()
            try shown.press(Key.returnKey)
            await shown.snapshot.wait { shown.dismissals() > 0 }
            #expect(shown.opened == ["delta"])
        }
    }

    // MARK: - The sections

    @Test func leftAndRightCollapseAndOpen() async throws {
        try await popover { shown in
            #expect(!shown.isCollapsed)
            try await shown.goDown(1)
            try shown.press(Key.left)
            #expect(shown.isCollapsed)
            await shown.snapshot.wait { shown.shows([]) }
            try shown.press(Key.right)
            #expect(!shown.isCollapsed)
            await shown.snapshot.wait { shown.shows(Self.everything) }
            // The header is still selected; its first row is below it.
            try await shown.goDown(1)
            try shown.press(Key.returnKey)
            await shown.snapshot.wait { shown.dismissals() > 0 }
            #expect(shown.opened == ["alpha"])
        }
    }

    @Test func leftInTheFieldMovesTheCursor() async throws {
        try await popover { shown in
            try await shown.goDown(1)
            try await shown.goToField()
            try shown.press(Key.left)
            try shown.type("ab")
            try shown.press(Key.left)
            try shown.type("c")
            #expect(shown.field?.stringValue == "acb")
            #expect(!shown.isCollapsed)
        }
    }

    /// Cobalt offers Forget, and every running one End.
    @Test(arguments: [(5, NSEvent.ModifierFlags()), (1, .command)])
    func deleteAfterCollapsingRemovesNothing(row: Int, modifiers: NSEvent.ModifierFlags) async throws {
        try await popover { shown in
            try await shown.goDown(row)
            try shown.press(Key.left)
            for _ in 0..<2 {
                try shown.press(Key.delete, modifiers)
                await shown.snapshot.wait { shown.shows([]) }
                await shown.snapshot.probe.settleConverged()
            }
            #expect(shown.removed == [])
        }
    }

    @Test func returnOnACollapsedHeaderOpensNoTerminal() async throws {
        try await popover { shown in
            try await shown.goDown(1)
            try shown.press(Key.left)
            await shown.snapshot.wait { shown.shows([]) }
            await shown.snapshot.probe.settleConverged()
            try shown.press(Key.returnKey)
            #expect(!shown.isCollapsed)
            await shown.snapshot.wait { shown.shows(Self.everything) }
            await shown.snapshot.probe.settleConverged()
            try shown.press(Key.returnKey)
            await shown.snapshot.probe.settleConverged()
            #expect(!shown.isCollapsed)
            #expect(shown.opened.isEmpty && shown.dismissals() == 0)
        }
    }

    @Test func aMatchInACollapsedSectionShowsAndTheSettingStays() async throws {
        try await popover { shown in
            try await shown.goDown(1)
            try shown.press(Key.left)
            await shown.snapshot.wait { shown.shows([]) }
            try await shown.goToField()
            try shown.type("cobalt")
            await shown.snapshot.wait { shown.shows([Self.cobalt]) }
            #expect(shown.isCollapsed)
            // Nothing collapses or opens meanwhile.
            try shown.stayInField()
            try await shown.leaveField()
            for key in [Key.left, Key.right] { try shown.press(key) }
            #expect(shown.isCollapsed)
            try shown.press(Key.escape)
            await shown.snapshot.wait { shown.shows([]) }
            await shown.snapshot.probe.settleConverged()
            // The match isn't selected any more, its section's title is.
            try shown.press(Key.delete)
            await shown.snapshot.probe.settleConverged()
            #expect(shown.isCollapsed && shown.removed == [])
        }
    }
}

extension PickerTypeAhead {
    /// SwiftUI takes the focus from a field when another test's window gets it. If
    /// that happens in the turn before the keys are sent, the field gets it back.
    func keepsField(in window: NSWindow) {
        func isInField() -> Bool { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
        schedule = { work in
            let wasInField = isInField()
            DispatchQueue.main.async {
                if wasInField, !isInField(), let field = window.contentView.flatMap(SessionPickerViewFixtures.textField) { window.makeFirstResponder(field) }
                work()
            }
        }
    }
}
