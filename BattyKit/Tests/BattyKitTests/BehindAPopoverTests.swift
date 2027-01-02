// BehindAPopoverTests.swift

import AppKit
import Testing
@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport

/// Paste and Exit Shell while a toolbar popover has the keyboard: the terminal
/// behind it gets nothing. No window is shown and no real clipboard is read.
@MainActor
struct BehindAPopoverTests {
    private final class PasteView: NSTextView {
        var pastes = 0
        override func paste(_ sender: Any?) { pastes += 1 }
    }

    /// A store whose Window has a terminal and the open Bell Feed popover over it.
    @MainActor
    private final class Fixture {
        let defaults = TestDefaults()
        let store: AppStateStore
        let host = SessionPickerViewFixtures.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let popover = SessionPickerViewFixtures.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        let text = PasteView(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        var sent: [String] = []

        /// `namesHost`: the host is the application's key window, as on macOS 26.
        init(namesHost: Bool, inField: Bool = false) throws {
            store = AppStateStore(preferences: defaults.defaults)
            store.terminateHandler = {}
            for window in [host, popover] { window.isReleasedWhenClosed = false }
            store.registerNSWindow(host, for: store.windows[0].id)
            store.keyWindowProvider = { [unowned self] in namesHost ? host : popover }
            store.pasteRequests = PasteRequests(clipboard: FakeClipboard(text: "ls"), clock: TestClock())
            store.pasteRequests.sendText = { [unowned self] _, text in sent.append(text) }
            store.typeAhead = PickerTypeAhead()
            store.typeAhead.clock = TestClock()
            store.typeAhead.now = { 10 }
            store.typeAhead.isOnScreen = { _ in true }
            store.typeAhead.schedule = { $0() }
            store.typeAhead.begin(on: host, for: .bellFeed, opener: nil, at: 10)
            store.typeAhead.popoverIsHere(.bellFeed, of: host, in: popover) { true }
            #expect(!store.typeAhead.isHolding)
            try #require(popover.contentView).addSubview(text)
            if inField { #expect(popover.makeFirstResponder(text)) }
        }

        func tearDown() {
            store.unregisterNSWindow(host)
            defaults.tearDown()
        }

        /// ⌘V. Returns how often the paste was left to the responder chain.
        func paste() async -> Int {
            let saved = PasteDispatcher.forwardStandardPaste
            var forwards = 0
            PasteDispatcher.forwardStandardPaste = { forwards += 1 }
            let task = PasteDispatcher.handlePasteRequest(store: store)
            PasteDispatcher.forwardStandardPaste = saved
            if let task { await awaitTaskBounded(task) }
            return forwards
        }
    }

    @Test(arguments: [true, false], [true, false])
    func pasteInAPopoverNeverReachesTheTerminal(namesHost: Bool, inField: Bool) async throws {
        let f = try Fixture(namesHost: namesHost, inField: inField)
        defer { f.tearDown() }
        #expect(await f.paste() == 0, "the responder chain goes on to the main window")
        #expect(f.sent == [])
        #expect(f.text.pastes == (inField ? 1 : 0))
    }

    /// The same paste once the popover was told to close, or while another window has the keyboard.
    @Test func withoutAPopoverThePasteIsTheTerminals() async throws {
        let closed = try Fixture(namesHost: true, inField: true)
        defer { closed.tearDown() }
        closed.store.popoverCloses(.bellFeed, on: closed.store.windows[0].id)
        #expect(await closed.paste() == 0)
        #expect(closed.sent == ["ls"] && closed.text.pastes == 0)

        let behind = try Fixture(namesHost: true, inField: true)
        defer { behind.tearDown() }
        let palette = NSPanel()
        behind.store.typeAhead.keyWindow = { palette }
        #expect(await behind.paste() == 0)
        #expect(behind.sent == ["ls"] && behind.text.pastes == 0)
    }

    @Test func theOtherEditCommandsStayInThePopover() throws {
        let f = try Fixture(namesHost: true, inField: true)
        defer { f.tearDown() }
        f.text.string = "abc"
        f.text.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(TextEditingResponder.send(#selector(NSText.selectAll(_:)), typeAhead: f.store.typeAhead))
        #expect(f.text.selectedRange().length == 3)
        #expect(f.popover.makeFirstResponder(nil))
        #expect(!TextEditingResponder.send(#selector(NSText.selectAll(_:)), typeAhead: f.store.typeAhead))
    }

    private func key(in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 10, windowNumber: window.windowNumber, context: nil,
            characters: "e", charactersIgnoringModifiers: "e", isARepeat: false, keyCode: 14))
    }

    @Test(arguments: [true, false])
    func exitShellSendsNothingBehindAPopover(namesHost: Bool) throws {
        let f = try Fixture(namesHost: namesHost)
        defer { f.tearDown() }
        let key = try key(in: namesHost ? f.host : f.popover)
        #expect(recordingExitShell { ExitDispatcher.sendExit(store: f.store, chosenBy: key) }.events.isEmpty)
        // A click in the menu bar.
        #expect(!recordingExitShell { ExitDispatcher.sendExit(store: f.store, chosenBy: nil) }.events.isEmpty)
        f.store.popoverCloses(.bellFeed, on: f.store.windows[0].id)
        #expect(!recordingExitShell { ExitDispatcher.sendExit(store: f.store, chosenBy: key) }.events.isEmpty)
    }

    /// Pressed before the popover was there, and delivered when another event is the current one.
    @Test func exitShellThatWasHeldForAPopoverSendsNothing() throws {
        let f = try Fixture(namesHost: true)
        defer { f.tearDown() }
        let typeAhead = f.store.typeAhead
        var deliveries = 0
        typeAhead.send = { [store = f.store] _, _ in
            deliveries += 1
            #expect(recordingExitShell { ExitDispatcher.sendExit(store: store, chosenBy: nil) }.events.isEmpty)
        }
        typeAhead.begin(on: f.host, for: .bellFeed, opener: nil, at: 10)
        #expect(typeAhead.hold(try key(in: f.host)))
        typeAhead.popoverIsHere(.bellFeed, of: f.host, in: f.popover) { true }
        #expect(deliveries == 1)
    }
}
