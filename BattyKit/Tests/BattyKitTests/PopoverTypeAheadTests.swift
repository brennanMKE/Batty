// PopoverTypeAheadTests.swift

@testable import BattyHostTestSupport
import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// The toolbar's popovers: their commands hold what is typed next, and each
/// takes it. No popover may open here: a test that posts a toggle posts it
/// again in the same turn, before SwiftUI updates.
@MainActor
struct PopoverTypeAheadTests {
    private let testDefaults = TestDefaults()

    private static let down = ("\u{F701}", UInt16(125)), returnKey = ("\r", UInt16(36))

    private func press(_ characters: String, _ code: UInt16, isARepeat: Bool = false, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 10, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: code))
    }

    private func makeWindow() -> SessionPickerViewFixtures.KeyWindow {
        let window = SessionPickerViewFixtures.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 860, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    // MARK: - Each command holds them

    private static let toggles: [(Notification.Name, TypeAheadPopover)] = [
        (.battyToggleBellFeed, .bellFeed), (.battyToggleReminders, .reminders), (.battyToggleRemoteTerminals, .remoteTerminals),
    ]

    private func hosted(_ store: AppStateStore, _ body: (WindowID) -> Void) async throws {
        let fixture = SessionDetailFixture(store: store, size: CGSize(width: 900, height: 600)) { store, _ in
            store.typeAhead = PickerTypeAhead()
            store.typeAhead.clock = TestClock()
            store.terminateHandler = {}
        }
        defer { fixture.tearDown() }
        _ = await fixture.probe.settle()
        let id = store.windows[0].id
        store.registerNSWindow(fixture.probe.window, for: id)
        defer { store.unregisterNSWindow(fixture.probe.window) }
        body(id)
        #expect(fixture.probe.window.childWindows?.isEmpty != false, "a popover opened")
    }

    /// The second post, while it is shown, comes without a key content Window, as when the popover is key.
    @Test func everyToggleHoldsAndTheSecondOneDoesnt() async throws {
        for (name, popover) in Self.toggles {
            let f = RemoteCreateFixture()
            defer { f.tearDown() }
            try await hosted(f.store) { id in
                let typeAhead = f.store.typeAhead
                WindowCommandPost.post(name, to: WindowID())
                #expect(!typeAhead.isHolding, "for another Window")
                NotificationCenter.default.post(name: name, object: nil)
                #expect(!typeAhead.isHolding, "no Window is key")
                WindowCommandPost.post(name, to: id)
                #expect(typeAhead.isHolding, "\(popover)")
                NotificationCenter.default.post(name: name, object: nil)
                #expect(!typeAhead.isHolding, "\(popover) was closed")
            }
        }
    }

    @Test func whatElseClosesAPopoverEndsItsHold() async throws {
        for (toggle, close) in [(Notification.Name.battyToggleBellFeed, Notification.Name.battyCloseBellFeed),
                                (.battyToggleRemoteTerminals, .battyRemoteTerminalsGateClosed)] {
            let f = RemoteCreateFixture()
            defer { f.tearDown() }
            try await hosted(f.store) { id in
                WindowCommandPost.post(toggle, to: id)
                #expect(f.store.typeAhead.isHolding)
                NotificationCenter.default.post(name: close, object: nil)
                #expect(!f.store.typeAhead.isHolding, "\(close.rawValue)")
            }
        }
    }

    @Test func aHiddenRemoteTerminalsHoldsNothing() async throws {
        let f = RemoteCreateFixture(optIn: false)
        defer { f.tearDown() }
        try await hosted(f.store) { id in
            WindowCommandPost.post(.battyToggleRemoteTerminals, to: id)
            #expect(!f.store.typeAhead.isHolding)
        }
    }

    /// What the toolbar buttons call too, the Servers button among them.
    @Test func aToggleThatClosesHoldsNothing() {
        let store = AppStateStore(preferences: testDefaults.defaults)
        store.typeAhead = PickerTypeAhead()
        store.typeAhead.clock = TestClock()
        store.terminateHandler = {}
        let window = makeWindow(), id = store.windows[0].id
        store.registerNSWindow(window, for: id)
        defer { store.unregisterNSWindow(window) }
        #expect(!store.togglePopover(.servers, isShown: true, on: id))
        #expect(!store.typeAhead.isHolding)
        #expect(store.togglePopover(.servers, isShown: false, on: id))
        #expect(store.typeAhead.isHolding)
        #expect(!store.togglePopover(.servers, isShown: true, on: id))
        #expect(!store.typeAhead.isHolding)
        #expect(store.togglePopover(.servers, isShown: false, on: WindowID()))
        #expect(!store.typeAhead.isHolding, "there is no such Window")
    }

    /// A shortcut that is still down opens or closes once.
    @Test func theRepeatsOfAShortcutDoNothing() throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        store.typeAhead = PickerTypeAhead()
        store.typeAhead.clock = TestClock()
        store.terminateHandler = {}
        let window = makeWindow(), id = store.windows[0].id
        store.registerNSWindow(window, for: id)
        defer { store.unregisterNSWindow(window) }
        for isShown in [false, true] {
            // Another key forgets the shortcut before.
            _ = store.typeAhead.hold(try press("x", 7, in: window))
            _ = store.togglePopover(.bellFeed, isShown: isShown, on: id, opener: try press("b", 11, in: window))
            #expect(store.typeAhead.hold(try press("b", 11, isARepeat: true, in: window)))
            #expect(store.typeAhead.isHolding == !isShown)
        }
        #expect(!store.typeAhead.hold(try press("b", 11, in: window)))
        // One that was held with the other keys would end their delivery.
        var got: [UInt16] = []
        store.typeAhead.schedule = { $0() }
        store.typeAhead.send = { event, _ in got.append(event.keyCode) }
        store.typeAhead.begin(on: nil)
        _ = store.togglePopover(.bellFeed, isShown: false, on: id, opener: try press("b", 11, in: window))
        #expect(store.typeAhead.hold(try press("b", 11, isARepeat: true, in: window)))
        #expect(store.typeAhead.hold(try press(Self.down.0, Self.down.1, in: window)))
        store.typeAhead.popoverIsHere(.bellFeed, of: window, in: makeWindow()) { true }
        #expect(got == [Self.down.1])
    }

    // MARK: - Every way of closing

    /// Escape, Return on a row, a click outside and SwiftUI itself all write the popover's binding.
    @Test(arguments: [TypeAheadPopover.bellFeed, .reminders, .remoteTerminals, .servers])
    func everyWayOfClosingTellsIt(popover: TypeAheadPopover) throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        let typeAhead = PickerTypeAhead()
        store.typeAhead = typeAhead
        typeAhead.clock = TestClock()
        typeAhead.schedule = { $0() }
        typeAhead.now = { 10 }
        typeAhead.isOnScreen = { _ in true }
        store.terminateHandler = {}
        let host = makeWindow(), shown = makeWindow(), id = store.windows[0].id
        store.registerNSWindow(host, for: id)
        defer { store.unregisterNSWindow(host) }
        var isShown = false
        let plain = Binding(get: { isShown }, set: { isShown = $0 })
        let returnEvent = try press(Self.returnKey.0, Self.returnKey.1, in: shown)
        let binding = store.popoverIsShown(popover, plain, on: id, closer: { returnEvent })

        isShown = store.togglePopover(popover, isShown: isShown, on: id, opener: nil)
        typeAhead.popoverIsHere(popover, of: host, in: shown) { true }
        #expect(binding.wrappedValue && typeAhead.popoverWithKeyboard != nil)
        #expect(!typeAhead.hold(returnEvent))
        binding.wrappedValue = true
        #expect(!typeAhead.wasToldToClose(popover, on: host))

        binding.wrappedValue = false
        #expect(!isShown && typeAhead.wasToldToClose(popover, on: host) && typeAhead.popoverWithKeyboard == nil)
        #expect(typeAhead.hold(try press(Self.returnKey.0, Self.returnKey.1, isARepeat: true, in: host)), "the Return that chose a row is still down")
        #expect(typeAhead.hold(try press("\u{7f}", 51, in: shown)), "nothing acts in the list")

        // SwiftUI says it once more, when the next one was asked for.
        _ = store.togglePopover(popover, isShown: false, on: id, opener: nil)
        binding.wrappedValue = false
        #expect(typeAhead.isHolding && !typeAhead.wasToldToClose(popover, on: host))

        // A click outside, reported once it is gone: a key held in the terminal goes on.
        isShown = true
        typeAhead.popoverIsHere(popover, of: host, in: shown) { true }
        #expect(!typeAhead.hold(returnEvent))
        typeAhead.isOnScreen = { _ in false }
        binding.wrappedValue = false
        #expect(typeAhead.wasToldToClose(popover, on: host))
        #expect(!typeAhead.hold(try press(Self.returnKey.0, Self.returnKey.1, isARepeat: true, in: host)))
    }

    /// Shows `view` as `popover`, tells it to close or not, and sends the keys straight to its window.
    private func send(_ keys: [(String, UInt16)], to popover: TypeAheadPopover, _ view: some View, in store: AppStateStore, isToldToClose: Bool) async throws {
        let host = makeWindow(), id = store.windows[0].id
        store.terminateHandler = {}
        store.registerNSWindow(host, for: id)
        defer { if store.nsWindow(for: id) != nil { store.unregisterNSWindow(host) } }
        let typeAhead = PickerTypeAhead()
        typeAhead.clock = TestClock()
        let snapshot = HeaderSnapshot(view.environment(\.pickerTypeAhead, typeAhead), size: CGSize(width: 360, height: 420))
        defer { snapshot.probe.tearDown() }
        let shown = snapshot.probe.window
        shown.actsAsKey = true
        await snapshot.probe.settleConverged()
        if isToldToClose { typeAhead.popoverCloses(popover, on: host) }
        for (characters, code) in keys {
            let event = try press(characters, code, in: shown)
            if !shown.performKeyEquivalent(with: event) { shown.sendEvent(event) }
        }
    }

    @Test(arguments: [true, false])
    func aBellFeedToldToCloseDoesNothing(isToldToClose: Bool) async throws {
        let store = AppStateStore(notifier: SpyBellNotifier(), preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { false }
        let session = try #require(store.addSession(title: "Background"))
        store.selectedSessionID = store.sessions[0].id
        store.recordCLINotification(tabID: session.focusedPaneAnyKind.activeTabID, title: "one", body: nil, playSound: false)
        var jumps = 0
        let view = BellFeedView(store: store, windowID: store.windows[0].id, onJump: { _ in jumps += 1 })
        try await send([Self.returnKey], to: .bellFeed, view, in: store, isToldToClose: isToldToClose)
        #expect(jumps == (isToldToClose ? 0 : 1))
        #expect(store.bellFeed.unseenCount == (isToldToClose ? 1 : 0))
    }

    @Test(arguments: [true, false])
    func aRemindersListToldToCloseDoesNothing(isToldToClose: Bool) async throws {
        let store = AppStateStore(
            preferences: testDefaults.defaults, reminderClock: TestClock(now: ReminderFixture.anchor),
            reminderCalendar: { ReminderFixture.calendar() })
        let session = store.windows[0].sessions[0], anchor = ReminderFixture.anchor
        store.firedReminders.record(FiredReminder(
            id: UUID(), sessionID: session.id, windowID: store.windows[0].id.value, note: "x", createdAt: anchor, dueAt: anchor, firedAt: anchor))
        var dismissals = 0
        let view = RemindersView(store: store, windowRuntime: store.windows[0], onDismiss: { dismissals += 1 })
        // Remind Again, and for one that closes also Delete and Return.
        let keys = [("r", UInt16(15))] + (isToldToClose ? [("\u{7f}", 51), ("\u{8}", 51), Self.returnKey] : [])
        try await send(keys, to: .reminders, view, in: store, isToldToClose: isToldToClose)
        #expect((session.reminder == nil) == isToldToClose)
        #expect(store.firedReminders.items.count == (isToldToClose ? 1 : 0))
        #expect(dismissals == 0)
    }

    // MARK: - Each popover takes them

    /// Types ↓ Return, or `keys`, which end with a Return, before `view` exists, and shows it in the popover of the store's first Window.
    private func type(for popover: TypeAheadPopover, in store: AppStateStore, keys: [(String, UInt16)] = [down, returnKey], before view: some View, then body: (NSWindow) async throws -> Void = { _ in }) async throws {
        let host = makeWindow(), shown = makeWindow(), id = store.windows[0].id
        store.terminateHandler = {}
        store.registerNSWindow(host, for: id)
        defer { store.unregisterNSWindow(host) }
        let typeAhead = PickerTypeAhead()
        typeAhead.now = { 10 }
        typeAhead.clock = TestClock()
        typeAhead.keepsField(in: shown)
        typeAhead.begin(on: host, for: popover, opener: nil, at: 10)
        for (characters, code) in keys { #expect(try typeAhead.hold(press(characters, code, in: host))) }
        let (delivered, signal) = AsyncStream.makeStream(of: Void.self)
        let send = typeAhead.send
        typeAhead.send = { event, window in
            #expect(window === shown)
            send(event, window)
            if event.keyCode == 36 { signal.finish() }
        }
        let content = NSHostingView(rootView: view.environment(\.pickerTypeAhead, typeAhead))
        shown.contentView = content
        content.layoutSubtreeIfNeeded()
        let arrived: Void? = await awaitMainQueueBoundedValue { for await _ in delivered {} }
        #expect(arrived != nil, "\(popover) never took the keys")
        #expect(!typeAhead.isHolding)
        // The user's own second Return, while the popover closes.
        shown.sendEvent(try press("\r", 36, in: shown))
        try await body(shown)
        shown.contentView = nil
    }

    @Test func theBellFeedTakesItsKeys() async throws {
        let store = AppStateStore(notifier: SpyBellNotifier(), preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { false }
        let session = try #require(store.addSession(title: "Background"))
        store.selectedSessionID = store.sessions[0].id
        for title in ["one", "two", "three"] {
            store.recordCLINotification(tabID: session.focusedPaneAnyKind.activeTabID, title: title, body: nil, playSound: false)
        }
        let second = store.bellFeed.entries[1].id
        var jumps: [UUID] = []
        try await type(for: .bellFeed, in: store, before: BellFeedView(store: store, windowID: store.windows[0].id, onJump: { jumps.append($0.id) }))
        #expect(jumps == [second], "once")
    }

    @Test func remindersTakesItsKeys() async throws {
        let store = AppStateStore(
            preferences: testDefaults.defaults, reminderClock: TestClock(now: ReminderFixture.anchor),
            reminderCalendar: { ReminderFixture.calendar() })
        let first = store.windows[0].sessions[0], later = try #require(store.addSession(title: "Later"))
        store.selectedSessionID = first.id
        for (session, minutes) in [(first, 15), (later, 60)] { _ = store.setReminder(.after(minutes: minutes), note: "x", forSessionID: session.id) }
        var dismissals = 0
        // Opening a Session brings its registered window to the front.
        let dismiss = {
            dismissals += 1
            if let window = store.nsWindow(for: store.windows[0].id) { store.unregisterNSWindow(window) }
        }
        try await type(for: .reminders, in: store, before: RemindersView(store: store, windowRuntime: store.windows[0], onDismiss: dismiss))
        #expect(store.selectedSessionID == later.id)
        #expect(dismissals == 1)
        #expect(later.reminder != nil && first.reminder != nil)
    }

    @Test func remoteTerminalsTakesItsKeys() async throws {
        let (f, _) = await RemoteRelaunch.fixture(listing: [RemoteRelaunch.own("away", inputAt: 50)])
        defer { f.tearDown() }
        let (dismissed, signal) = AsyncStream.makeStream(of: Void.self)
        let popover = RemoteTerminalsPopover(store: f.store, windowRuntime: f.window, onDismiss: { signal.finish() })
        try await type(for: .remoteTerminals, in: f.store, before: popover.defaultAppStorage(f.defaults)) { _ in
            let closed: Void? = await awaitMainQueueBoundedValue { for await _ in dismissed {} }
            #expect(closed != nil)
        }
        #expect(f.requests.count == 1, "once")
    }

    /// Letters go to its search field, and Return to the match, which nobody has seen
    /// yet: all was typed before the list was there.
    @Test func remoteTerminalsTakesLettersAndReturn() async throws {
        var other = RemoteRelaunch.own("other", inputAt: 90)
        other.title = "xbuild"
        let (f, _) = await RemoteRelaunch.fixture(listing: [RemoteRelaunch.own("away", inputAt: 50), other])
        defer { f.tearDown() }
        let (dismissed, signal) = AsyncStream.makeStream(of: Void.self)
        let popover = RemoteTerminalsPopover(store: f.store, windowRuntime: f.window, onDismiss: { signal.finish() })
        try await type(for: .remoteTerminals, in: f.store, keys: [("z", 6), ("s", 1), Self.returnKey], before: popover.defaultAppStorage(f.defaults)) { _ in
            let closed: Void? = await awaitMainQueueBoundedValue { for await _ in dismissed {} }
            #expect(closed != nil)
        }
        #expect(f.requests.map(\.1.reopenedTerminalID) == ["away"], "once")
    }

    /// It has no keys of its own: they reach it, and no terminal.
    @Test func serversTakesItsKeys() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        try await type(for: .servers, in: store, before: ServersListView(store: store, windowID: store.windows[0].id))
    }
}
