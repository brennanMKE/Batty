// PopoverShortcutTests.swift

import AppKit
import Combine
import SwiftUI
import Testing
@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport

/// Shortcuts while a toolbar popover has the keyboard: Close Tab closes it, the
/// commands that open something else like it work, and the others do nothing.
/// No window is shown.
@MainActor
struct PopoverShortcutTests {
    /// What the key press names: the popover on macOS 27, its host on macOS 26.
    enum Named: CaseIterable { case popover, host, none }

    /// A popover of the Window is open, the Bell Feed if no other is named.
    @MainActor
    private final class Fixture {
        let remote: RemoteCreateFixture
        let shortcutDefaults = TestDefaults()
        let shortcuts: ShortcutsStore
        let host = Fixture.makeWindow(), popover = Fixture.makeWindow()
        let binding: Binding<Bool>
        let kind: TypeAheadPopover
        private final class Flag { var isShown = false }
        private let flag = Flag()
        var store: AppStateStore { remote.store }
        var typeAhead: PickerTypeAhead { store.typeAhead }
        var id: WindowID { store.windows[0].id }
        var isShown: Bool { flag.isShown }

        static func makeWindow() -> SessionPickerViewFixtures.KeyWindow {
            let window = SessionPickerViewFixtures.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }

        init(_ kind: TypeAheadPopover = .bellFeed, isOpen: Bool = true, optIn: Bool = true) {
            self.kind = kind
            remote = RemoteCreateFixture(optIn: optIn)
            shortcuts = ShortcutsStore(userDefaults: shortcutDefaults.defaults)
            let store = remote.store, host = host, flag = flag, shortcuts = shortcuts
            store.terminateHandler = {}
            store.registerNSWindow(host, for: store.windows[0].id)
            store.keyWindowProvider = { host }
            store.typeAhead = PickerTypeAhead()
            store.typeAhead.clock = TestClock()
            store.typeAhead.now = { 10 }
            store.typeAhead.isOnScreen = { _ in true }
            store.typeAhead.schedule = { $0() }
            store.typeAhead.isCloseChord = { BattyShortcuts.isCloseChord($0, shortcuts: shortcuts) }
            binding = store.popoverIsShown(kind, Binding(get: { flag.isShown }, set: { flag.isShown = $0 }), on: store.windows[0].id, closer: { nil })
            if isOpen {
                toggle()
                arrives()
            }
        }

        func toggle() { flag.isShown = store.togglePopover(kind, isShown: flag.isShown, on: id, opener: nil) }

        func arrives() {
            typeAhead.popoverIsHere(kind, of: host, in: popover, close: { [binding] in binding.wrappedValue = false }) { true }
        }

        func tearDown() {
            store.unregisterNSWindow(host)
            shortcutDefaults.tearDown()
            remote.tearDown()
        }

        func press(_ characters: String, _ modifiers: NSEvent.ModifierFlags = .command, at time: TimeInterval = 10, isARepeat: Bool = false, naming named: Named = .popover, keyCode: UInt16 = 200) throws -> NSEvent {
            let window: NSWindow? = switch named {
            case .popover: popover
            case .host: host
            case .none: nil
            }
            return try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: time, windowNumber: window?.windowNumber ?? 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: keyCode))
        }

        func handles(_ event: NSEvent) -> Bool { BattyShortcuts.handleInPopover(event, store: store, shortcuts: shortcuts) }

        /// The commands that were posted to this Window meanwhile, or to the key Window.
        func posts(_ body: () throws -> Void) rethrows -> [(name: Notification.Name, isNamed: Bool)] {
            var posts: [(Notification.Name, Bool)] = []
            let names: [Notification.Name] = [
                .battyToggleBellFeed, .battyToggleReminders, .battyToggleRemoteTerminals, .battyToggleCommandPalette,
                .battyToggleSidebar, .battyToggleOpenQuickly, .battyCloseBellFeed,
            ]
            let tokens = names.map { name in
                NotificationCenter.default.publisher(for: name).sink { [id] note in
                    let named = WindowCommandPost.windowID(in: note)
                    if named == nil || named == id { posts.append((name, named == id)) }
                }
            }
            defer { tokens.forEach { $0.cancel() } }
            try body()
            return posts
        }
    }

    @Test(arguments: Named.allCases, [true, false])
    func closeTabClosesOnlyThePopover(named: Named, isDefault: Bool) throws {
        let f = Fixture()
        defer { f.tearDown() }
        if !isDefault { f.shortcuts.setBinding(ShortcutBinding(key: "x", modifiers: SwiftUI.EventModifiers.control.rawValue), for: .closeTab) }
        let chord = try isDefault ? f.press("w", naming: named) : f.press("x", .control, naming: named)
        let tabs = f.store.sessions[0].tree.allPanes.flatMap(\.tabs).map(\.id)
        #expect(f.handles(chord))
        #expect(!f.isShown && f.typeAhead.popoverWithKeyboard == nil)
        #expect(f.store.sessions[0].tree.allPanes.flatMap(\.tabs).map(\.id) == tabs)
        #expect(f.store.windows[0].pendingCloseRequest == nil)
        // The next press is the Tab's again.
        #expect(!f.handles(chord))
        #expect(f.store.menuTargetWindow()?.id == f.id)
    }

    /// Through the app's whole handler, as the key monitor calls it.
    @Test func itsRepeatsDoNothing() throws {
        let f = Fixture()
        defer { f.tearDown() }
        let again = try f.press("w", isARepeat: true)
        #expect(f.handles(again))
        #expect(f.isShown, "held since before the popover was there")
        #expect(BattyShortcuts.handle(try f.press("w", naming: .host), store: f.store))
        #expect(!f.isShown)
        for named in Named.allCases { #expect(BattyShortcuts.handle(try f.press("w", isARepeat: true, naming: named), store: f.store), "goes on to close the Tab") }
    }

    /// The user moved Close Tab, so ⌘W is macOS's File › Close, or another
    /// command's. Either would act on the Window behind.
    @Test(arguments: Named.allCases, [nil, ShortcutAction.newTab])
    func commandWWithoutCloseTabClosesOnlyThePopover(named: Named, other: ShortcutAction?) throws {
        let f = Fixture()
        defer { f.tearDown() }
        f.shortcuts.setBinding(ShortcutBinding(key: "x", modifiers: SwiftUI.EventModifiers.control.rawValue), for: .closeTab)
        if let other { f.shortcuts.setBinding(ShortcutBinding(key: "w", modifiers: SwiftUI.EventModifiers.command.rawValue), for: other) }
        #expect(f.handles(try f.press("w", isARepeat: true, naming: named)))
        #expect(f.isShown, "held since before the popover was there")
        #expect(f.handles(try f.press("w", naming: named)))
        #expect(!f.isShown)
        #expect(f.typeAhead.hold(try f.press("w", isARepeat: true, naming: named)), "its repeats do nothing")
    }

    /// With Remote Terminals off it is AppKit's Close All, which closes every Window.
    @Test(arguments: [true, false])
    func disconnectIsSwallowed(isOn: Bool) throws {
        let f = Fixture(optIn: isOn)
        defer { f.tearDown() }
        for named in Named.allCases {
            #expect(f.handles(try f.press("w", [.command, .option], naming: named)))
            #expect(f.handles(try f.press("w", [.command, .option, .capsLock], naming: named)))
        }
        #expect(f.isShown)
        f.shortcuts.setBinding(ShortcutBinding(key: "w", modifiers: SwiftUI.EventModifiers([.command, .option]).rawValue), for: .closeTab)
        #expect(f.handles(try f.press("w", [.command, .option])))
        #expect(!f.isShown, "the user's own shortcut works")
    }

    @Test(arguments: [true, false])
    func aHeldDisconnectIsNotSent(isOn: Bool) throws {
        let f = Fixture(isOpen: false, optIn: isOn)
        defer { f.tearDown() }
        f.typeAhead.send = { _, _ in Issue.record("the menu bar gets it") }
        f.toggle()
        #expect(f.typeAhead.hold(try f.press("w", [.command, .option], naming: .host)))
        f.arrives()
        #expect(f.isShown && !f.typeAhead.isHolding)
    }

    /// Through the app's whole handler. ⌘W too when Close Tab is on another key.
    @Test(arguments: [Named.popover, .host, .none], [true, false])
    func aSecondCloseWhileThePopoverFadesDoesNothing(named: Named, isDefault: Bool) throws {
        let f = Fixture()
        defer { f.tearDown() }
        if !isDefault { f.shortcuts.setBinding(ShortcutBinding(key: "x", modifiers: SwiftUI.EventModifiers([.command, .control]).rawValue), for: .closeTab) }
        let flags: [NSEvent.ModifierFlags] = isDefault ? [.command] : [.command, [.command, .control]]
        f.binding.wrappedValue = false
        for modifiers in flags {
            let key = modifiers == .command ? "w" : "x"
            #expect(f.typeAhead.hold(try f.press(key, modifiers, naming: named)))
            #expect(f.typeAhead.hold(try f.press(key, modifiers, at: 10 + 2 * PickerTypeAhead.closingTime, isARepeat: true, naming: named)), "still down after the fade")
        }
        #expect(!f.typeAhead.hold(try f.press("t", naming: named)), "other chords work at once")
        let late = try f.press("w", at: 10.1 + PickerTypeAhead.closingTime, naming: named)
        #expect(!f.typeAhead.hold(late), "it never lasts longer than the fade")
    }

    @Test(arguments: [Named.host, .none])
    func commandWIsTheTabsAgainOnceThePopoverIsGone(named: Named) throws {
        let ways: [(String, (Fixture) -> Void)] = [
            ("off the screen", { $0.typeAhead.isOnScreen = { _ in false } }),
            ("not key", { $0.popover.isKey = false }),
            ("a terminal has the keyboard", { $0.typeAhead.terminalWithKeyboard = { $0.contentView } }),
        ]
        for (way, go) in ways {
            let f = Fixture()
            defer { f.tearDown() }
            f.binding.wrappedValue = false
            #expect(f.typeAhead.hold(try f.press("w", naming: named)))
            go(f)
            #expect(!f.typeAhead.hold(try f.press("w", naming: named)), "\(way)")
        }
    }

    /// It is about what the feed shows, so it works there (#0699).
    @Test(arguments: [TypeAheadPopover.bellFeed, .reminders, .remoteTerminals, .servers])
    func jumpToTheLatestBellWorksInTheBellFeedOnly(kind: TypeAheadPopover) throws {
        for named in Named.allCases {
            let f = Fixture(kind)
            defer { f.tearDown() }
            let store = f.store, pane = store.sessions[0].tree.allPanes[0], front = pane.activeTabID
            let tab = pane.addTab()
            pane.activeTabID = front
            store.recordCLINotification(tabID: tab.id, title: "x", body: nil, playSound: false)
            try #require(store.bellFeed.unseenCount == 1)
            // Without its window the jump doesn't bring the test process to the front.
            store.windowActivationObserver = { [host = f.host] _ in store.unregisterNSWindow(host) }
            let chord = try #require(try event(for: .jumpToLatestBell, in: f, naming: named))
            let isFeed = kind == .bellFeed
            let posts = f.posts { #expect(f.handles(chord) == isFeed) }
            #expect(posts.map(\.name) == (isFeed ? [.battyCloseBellFeed] : []))
            #expect(store.bellFeed.unseenCount == (isFeed ? 0 : 1))
            #expect(pane.activeTabID == (isFeed ? tab.id : front))
            if !isFeed { #expect(store.isShortcutInPopover(chord), "the menu bar's item does nothing either") }
        }
    }

    private static let toggles: [(ShortcutAction, Notification.Name)] = [
        (.toggleBellFeed, .battyToggleBellFeed), (.toggleReminders, .battyToggleReminders),
        (.toggleRemoteTerminals, .battyToggleRemoteTerminals), (.commandPalette, .battyToggleCommandPalette),
    ]

    private func event(for action: ShortcutAction, in f: Fixture, naming named: Named = .popover) throws -> NSEvent? {
        let binding = f.shortcuts.binding(for: action)
        guard binding.key.count == 1 else { return nil }
        let modifiers = SwiftUI.EventModifiers(rawValue: binding.modifiers)
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return try f.press(binding.key, flags, naming: named)
    }

    /// Another popover's shortcut closes this one first. Its own is left to the receiver, which closes it.
    @Test(arguments: Named.allCases)
    func togglesNameThePopoversWindow(named: Named) throws {
        for (action, name) in Self.toggles {
            let f = Fixture()
            defer { f.tearDown() }
            let chord = try #require(try event(for: action, in: f, naming: named))
            let posts = f.posts { #expect(f.handles(chord)) }
            #expect(posts.map(\.name) == [name] && posts.allSatisfy(\.isNamed), "\(action)")
            #expect(f.isShown == (action == .toggleBellFeed || action == .commandPalette), "\(action)")
        }
    }

    /// Nothing handles them here, and the menu bar's items find no Window.
    @Test func otherShortcutsAreNotHandled() throws {
        let f = Fixture()
        defer { f.tearDown() }
        let handled = Set(Self.toggles.map(\.0) + [.closeTab, .disconnectRemoteTab, .jumpToLatestBell])
        var checked = 0
        for action in ShortcutAction.allCases where !handled.contains(action) {
            guard let chord = try event(for: action, in: f) else { continue }
            #expect(!f.handles(chord), "\(action)")
            checked += 1
        }
        #expect(checked > 25)
        for modifiers in [NSEvent.ModifierFlags.command, [.command, .option]] {
            for named in Named.allCases { #expect(!BattyShortcuts.handle(try f.press("1", modifiers, naming: named), store: f.store)) }
        }
        #expect(f.isShown)
    }

    @Test func theMenuBarsItemsDoNothingForAShortcut() throws {
        let f = Fixture()
        defer { f.tearDown() }
        let menuBar = MenuBarFixture()
        defer { menuBar.tearDown() }
        let chord = try f.press("t"), commands = BattyCommands(model: menuBar.model, store: f.store)
        #expect(f.store.isShortcutInPopover(chord))
        #expect(!f.store.isShortcutInPopover(nil), "a click in the menu bar")
        f.typeAhead.isShortcut = { _ in false }
        #expect(!f.store.isShortcutInPopover(chord), "Return in an open menu")
        f.typeAhead.isShortcut = { $0 != nil }
        #expect(f.store.menuTargetWindow(isPressedInPopover: true) == nil)
        #expect(f.store.menuTargetWindow(isPressedInPopover: false)?.id == f.id)
        for name in [Notification.Name.battyToggleSidebar, .battyToggleOpenQuickly] {
            #expect(f.posts { commands.postToContentWindow(name, event: chord) }.isEmpty)
            #expect(f.posts { commands.postToContentWindow(name, event: nil) }.map(\.name) == [name])
        }
        f.binding.wrappedValue = false
        #expect(f.posts { commands.postToContentWindow(.battyToggleSidebar, event: chord) }.count == 1)
    }

    /// Typed right after the shortcut that opened it, so the menu bar gets them while another event is current.
    @Test func aHeldShortcutDoesTheSame() throws {
        let f = Fixture(isOpen: false)
        defer { f.tearDown() }
        var sent: [String?] = []
        f.typeAhead.send = { event, _ in
            sent.append(event.characters)
            #expect(f.store.menuTargetWindow() == nil)
        }
        f.toggle()
        #expect(f.typeAhead.hold(try f.press("t", naming: .host)))
        f.arrives()
        #expect(sent == ["t"] && f.isShown)

        f.toggle()
        f.toggle()
        for key in ["w", "w", "t"] { #expect(f.typeAhead.hold(try f.press(key, naming: .host))) }
        f.arrives()
        #expect(sent == ["t"], "⌘W closed it, and the rest isn't for what is behind")
        #expect(!f.isShown && !f.typeAhead.isHolding)
    }

    /// However the popover went, nothing blocks a shortcut afterwards.
    @Test func withoutAPopoverNothingChanges() throws {
        let ways: [(String, (Fixture) -> Void)] = [
            ("told to close", { $0.binding.wrappedValue = false }),
            ("off the screen", { $0.typeAhead.isOnScreen = { _ in false } }),
            ("another window is key", { f in
                let other = Fixture.makeWindow()
                f.typeAhead.keyWindow = { other }
            }),
            ("its content is gone", { f in
                f.typeAhead.popoverIsHere(.bellFeed, of: f.host, in: f.popover, hasContent: { false }) { true }
            }),
        ]
        for (way, go) in ways {
            let f = Fixture()
            defer { f.tearDown() }
            let chord = try f.press("w", naming: .host)
            #expect(f.typeAhead.popover(for: chord) != nil)
            go(f)
            #expect(f.typeAhead.popover(for: chord) == nil && !f.handles(chord), "\(way)")
            #expect(!f.store.isShortcutInPopover(chord) && f.store.menuTargetWindow()?.id == f.id, "\(way)")
        }
        let f = Fixture()
        defer { f.tearDown() }
        let other = Fixture.makeWindow()
        let chord = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 10, windowNumber: other.windowNumber, context: nil,
            characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
        #expect(f.typeAhead.popover(for: chord) == nil, "another window's key")
    }

    /// A popover whose toolbar button goes may never report that it closes.
    @Test func aPopoverWhoseContentLeftItsWindowIsForgotten() throws {
        let f = Fixture(isOpen: false)
        defer { f.tearDown() }
        var closes = 0
        let watcher = SheetKeyboardWatcher.WatcherView()
        watcher.typeAhead = f.typeAhead
        watcher.popover = .servers
        watcher.host = { [host = f.host] in host }
        watcher.close = { closes += 1 }
        try #require(f.popover.contentView).addSubview(watcher)
        try #require(f.typeAhead.popoverWithKeyboard).close()
        #expect(closes == 1)
        watcher.removeFromSuperview()
        #expect(f.popover.isKeyWindow && f.typeAhead.popoverWithKeyboard == nil)
    }

    /// What says how to close it holds the Window's Sessions.
    @Test func aPopoversContentIsReleasedWithIt() throws {
        final class Sessions {}
        let f = Fixture(isOpen: false)
        defer { f.tearDown() }
        weak var released: Sessions?
        try autoreleasepool {
            let sessions = Sessions()
            released = sessions
            let watcher = SheetKeyboardWatcher.WatcherView()
            watcher.typeAhead = f.typeAhead
            watcher.popover = .servers
            watcher.host = { [host = f.host] in host }
            watcher.close = { _ = sessions }
            try #require(f.popover.contentView).addSubview(watcher)
            try #require(f.typeAhead.popoverWithKeyboard != nil)
            watcher.removeFromSuperview()
        }
        #expect(released == nil)
    }

    /// The real content of each popover says how to close it.
    @Test func eachPopoverClosesItself() throws {
        let f = Fixture(isOpen: false)
        defer { f.tearDown() }
        var closed: [TypeAheadPopover] = []
        let store = f.store, window = store.windows[0], id = f.id
        let views: [(TypeAheadPopover, AnyView)] = [
            (.bellFeed, AnyView(BellFeedView(store: store, windowID: id, onDismiss: { closed.append(.bellFeed) }))),
            (.reminders, AnyView(RemindersView(store: store, windowRuntime: window, onDismiss: { closed.append(.reminders) }))),
            (.remoteTerminals, AnyView(RemoteTerminalsPopover(store: store, windowRuntime: window, onDismiss: { closed.append(.remoteTerminals) }))),
            (.servers, AnyView(ServersListView(store: store, windowID: id, onDismiss: { closed.append(.servers) }))),
        ]
        for (kind, view) in views {
            closed = []
            let content = NSHostingView(rootView: view.defaultAppStorage(f.remote.defaults).environment(\.pickerTypeAhead, f.typeAhead))
            f.popover.contentView = content
            content.layoutSubtreeIfNeeded()
            let open = try #require(f.typeAhead.popoverWithKeyboard, "\(kind)")
            #expect(open.kind == kind)
            open.close()
            #expect(closed == [kind])
            f.popover.contentView = nil
        }
    }

    // MARK: - The key monitor

    @Test(arguments: Named.allCases)
    func aKeyForAPopoverSkipsTheTerminalsSteps(named: Named) throws {
        let f = Fixture()
        defer { f.tearDown() }
        let key = try f.press("\r", named == .none ? [] : .command, naming: named, keyCode: 36)
        var steps = 0
        func route() -> NSEvent? {
            AppKeyMonitor.route(key, store: f.store, handlesShortcut: { _, _ in false }, forTerminal: { steps += 1; return $0 })
        }
        #expect(route() === key && steps == 0)
        f.binding.wrappedValue = false
        #expect(route() === key && steps == 1)
    }

    @Test func aHandledShortcutGoesNoFurther() throws {
        let f = Fixture()
        defer { f.tearDown() }
        #expect(AppKeyMonitor.route(try f.press("w"), store: f.store, forTerminal: { _ in
            Issue.record("the terminal's steps")
            return nil
        }) == nil)
        #expect(!f.isShown)
        let other = Fixture(isOpen: false)
        defer { other.tearDown() }
        #expect(AppKeyMonitor.route(try other.press("a", []), store: other.store, handlesShortcut: { _, _ in false }, forTerminal: { _ in nil }) == nil, "a waiting paste holds it")
    }
}
