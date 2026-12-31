// SheetTypeAheadTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Every sheet a shortcut or a menu opens: keys pressed before it has the
/// keyboard are held from the command on and reach the sheet. The windows are
/// never ordered in.
@MainActor
struct SheetTypeAheadTests {
    private let testDefaults = TestDefaults()

    private func press(_ characters: String, in window: NSWindow, keyCode: UInt16 = 11) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 10, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
    }

    private func makeWindow() -> SessionPickerViewFixtures.KeyWindow {
        let window = SessionPickerViewFixtures.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 860, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    /// Types `keys` before `view` exists, shows it, and waits until it got them.
    private func type(_ keys: String..., before view: some View) async throws {
        let host = makeWindow(), sheet = makeWindow()
        let typeAhead = PickerTypeAhead()
        typeAhead.now = { 10 }
        typeAhead.begin(on: host, opener: nil, at: 10)
        for key in keys { #expect(typeAhead.hold(try press(key, in: host, keyCode: key == "\r" ? 36 : key == "\u{F703}" ? 124 : 11))) }
        // SwiftUI has one focused text field in the app, and a test in another
        // window can have taken the focus since.
        typeAhead.schedule = { work in
            DispatchQueue.main.async {
                if !(sheet.firstResponder is NSTextView), let field = sheet.contentView.flatMap({ SessionPickerViewFixtures.textField(in: $0) }) {
                    sheet.makeFirstResponder(field)
                }
                work()
            }
        }
        let send = typeAhead.send
        var left = keys.count
        let (delivered, signal) = AsyncStream<Void>.makeStream()
        typeAhead.send = { event, window in
            send(event, window)
            left -= 1
            if left == 0 { signal.finish() }
        }
        let content = NSHostingView(rootView: view.environment(\.pickerTypeAhead, typeAhead))
        sheet.contentView = content
        content.layoutSubtreeIfNeeded()
        let arrived: Void? = await awaitMainQueueBoundedValue { for await _ in delivered {} }
        #expect(arrived != nil, "the sheet never took the keys")
        sheet.contentView = nil
    }

    // MARK: - Each sheet takes them

    @Test func theOpenProjectPicker() async throws {
        let projects = ["Alpha", "Beta"].map { Project(name: $0, rootPath: "/tmp", layout: .preset(.singlePane)) }
        var chosen: [ProjectPickerAction] = []
        try await type("b", "e", "\r", before: ProjectPickerView(
            projects: { projects }, openProjectIDs: { [] }, flags: FeatureFlags(sharedProjectImages: false),
            onAction: { chosen.append($0) }, onSetShared: { _, _ in }, onCancel: {}))
        #expect(chosen == [.open(projects[1].id, .focusExistingOrOpen)])
    }

    @Test func openQuickly() async throws {
        let store = AppStateStore()
        let rows = ["Alpha", "Zebra"].map {
            OpenQuicklyProjectRow(id: UUID(), name: $0, rootPath: "/tmp", displayPath: "/tmp", color: .blue, symbol: .folder, isOpen: false)
        }
        var chosen: [OpenQuicklyAction] = []
        try await type("z", "e", "b", "\r", before: OpenQuicklyView(
            isPresented: .constant(true), windowRuntime: store.windows[0], projectRows: { rows }, onAction: { chosen.append($0) }))
        #expect(chosen == [.openProject(rows[1].id, .focusExistingOrOpen)])
    }

    /// Without the search the first row is New Session.
    @Test func theCommandPalette() async throws {
        let store = AppStateStore()
        var saved = 0
        let query = "save session as project".map(String.init)
        let sheet = makeWindow()
        let view = CommandPaletteView(
            isPresented: .constant(true), store: store, hostWindow: store.windows[0], saveSession: { _, _ in saved += 1 })
        let content = NSHostingView(rootView: view)
        sheet.contentView = content
        content.layoutSubtreeIfNeeded()
        sheet.makeFirstResponder(SessionPickerViewFixtures.textField(in: content))
        for key in query { sheet.sendEvent(try press(key, in: sheet)) }
        for _ in 0..<2 { sheet.sendEvent(try press("\r", in: sheet, keyCode: 36)) }
        #expect(saved == 1, "the second Return comes while the palette closes")
        #expect(store.windows[0].sessions.count == 1)
        try await type("a", before: view)
    }

    @Test func theThemeSelectors() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        let session = store.windows[0].sessions[0]
        let theme = try #require(BattyThemeCatalog.allThemes.last)
        let shown = (theme.name.map(String.init) + ["\r"])
        for view in [AnyView(ThemeSelectorView(isPresented: .constant(true), store: store)),
                     AnyView(SessionThemeSelectorView(isPresented: .constant(true), store: store, session: session))] {
            let sheet = makeWindow()
            let content = NSHostingView(rootView: view)
            sheet.contentView = content
            content.layoutSubtreeIfNeeded()
            sheet.makeFirstResponder(SessionPickerViewFixtures.textField(in: content))
            for key in shown { sheet.sendEvent(try press(key, in: sheet, keyCode: key == "\r" ? 36 : 11)) }
            try await type("a", before: view)
        }
        let isDark = NSApp?.effectiveAppearance.isDark ?? true
        #expect(ThemePreference.storedTheme(isDark: isDark, defaults: testDefaults.defaults)?.name == theme.name)
        #expect(ThemePreference.storedEffectiveTheme(override: session.themeOverride, isDark: isDark, defaults: testDefaults.defaults)?.name == theme.name)
        #expect(session.themeOverride != nil)
    }

    /// The arrow goes to the second preset, two Panes side by side.
    @Test func theLayoutPickerTakesReturnAndArrows() async throws {
        let store = AppStateStore(), tree = store.windows[0].sessions[0].tree
        let first = tree.allPanes[0].id
        var isPresented = true
        try await type("\u{F703}", "\r", before: LayoutPickerView(
            isPresented: Binding(get: { isPresented }, set: { isPresented = $0 }), windowRuntime: store.windows[0]))
        #expect(!isPresented)
        #expect(tree.allPanes.count == 2 && tree.allPanes.first?.id == first)
        guard case .split(_, .horizontal, _, _, _) = tree.root else { Issue.record("not side by side"); return }
    }

    @Test func theSessionColorPicker() async throws {
        let store = AppStateStore()
        let session = store.windows[0].sessions[0]
        var isPresented = true
        try await type("\r", before: SessionColorPickerView(
            isPresented: Binding(get: { isPresented }, set: { isPresented = $0 }), windowRuntime: store.windows[0],
            sessionID: session.id, currentIndex: session.colorIndex, isOverride: false))
        #expect(!isPresented)
    }

    /// The catalog is read after the sheet appears; Return waits for it.
    @Test func theSymbolPicker() async throws {
        var chosen: [String] = []
        try await type("t", "r", "a", "s", "h", "\r", before: SymbolPickerSheet(
            selectedName: "hammer", color: .blue, identifierPrefix: "test", usesReturnKeyMonitor: false, choose: { chosen.append($0) }, cancel: {}))
        #expect(chosen == [SFSymbolCatalog.shared.listing(for: "trash").names.first])
    }

    @Test func renameTab() async throws {
        var title = ""
        var committed: [String] = []
        try await type("n", "e", "w", "\r", before: RenameTabSheet(
            title: Binding(get: { title }, set: { title = $0 }), placeholder: "", onCommit: { committed.append(title) }, onCancel: {}))
        #expect(committed == ["new"])
    }

    @Test func renameSession() async throws {
        var title = "Old"
        var committed: [String] = []
        try await type("n", "e", "w", "\r", before: RenameSessionSheet(
            title: Binding(get: { title }, set: { title = $0 }), onCommit: { committed.append(title) }, onCancel: {}))
        #expect(committed == ["new"])
    }

    @Test func theReminderBar() async throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        var closed = false
        try await type("a", "\r", "b", "\r", before: ReminderBarSheetHost(store: store, session: store.windows[0].sessions[0], onClose: { closed = true }))
        #expect(closed)
        #expect(store.windows[0].sessions[0].reminder?.note == "a")
    }

    private static let servers = [RemoteServerRef(pin: "aa11", name: "gordon"), RemoteServerRef(pin: "bb22", name: "rimu")]

    @Test func newRemoteTerminal() async throws {
        var opened: [RemoteTerminalRequest] = []
        var dismissed = 0
        try await type("x", "\r", "\r", before: NewRemoteTerminalSheet(
            model: NewRemoteTerminalModel(servers: Self.servers, preselectedPin: "aa11", focusedTabPin: nil, folder: ""), paneID: nil,
            opener: { _, request, _ in opened.append(request); return nil }, dismiss: { dismissed += 1 }))
        #expect(opened.count == 1)
        #expect(dismissed == 1)
    }

    /// No text field: Return is the default button's.
    @Test func openProjectOnRemote() async throws {
        var opened: [RemoteServerRef] = []
        try await type("\r", "\r", before: OpenProjectOnServerSheet(
            projectName: "Alpha", servers: Self.servers, preselectedPin: "bb22", defaultPin: nil, open: { opened.append($0) }, dismiss: {}))
        #expect(opened == [Self.servers[1]])
    }

    // MARK: - Each command holds them

    /// Real AppKit registration, so the store finds the Window's `NSWindow`.
    private func registered(_ store: AppStateStore) -> (WindowRuntime, NSWindow) {
        let window = makeWindow()
        store.typeAhead = PickerTypeAhead()
        store.terminateHandler = {}
        store.registerNSWindow(window, for: store.windows[0].id)
        return (store.windows[0], window)
    }

    @Test func theProjectPickerAndTheReminderBarHoldFromTheCommand() throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        let (window, nsWindow) = registered(store)
        defer { store.unregisterNSWindow(nsWindow) }
        store.presentProjectPicker(in: window)
        #expect(store.typeAhead.isHolding)
        store.typeAhead.end()
        store.presentProjectPicker(in: window)
        #expect(!store.typeAhead.isHolding, "it is up already")

        let session = window.sessions[0]
        ReminderActions.openBar(for: session, in: window, store: store, windowHasAttachedSheet: true)
        #expect(!store.typeAhead.isHolding, "declined")
        ReminderActions.openBar(for: session, in: window, store: store, windowHasAttachedSheet: false)
        #expect(store.typeAhead.isHolding)
    }

    /// The toggles, taken by the one Window that the post names.
    @Test func thePickersOfAWindowHoldFromTheCommand() async throws {
        for name in [Notification.Name.battyToggleOpenQuickly, .battyToggleLayoutPicker, .battyToggleThemeSelector, .battyToggleSessionPicker] {
            let store = AppStateStore(preferences: testDefaults.defaults)
            let fixture = SessionDetailFixture.standard(extraSessions: 0, size: CGSize(width: 900, height: 600), store: store) { store, _ in
                store.typeAhead = PickerTypeAhead()
                store.terminateHandler = {}
            }
            defer { fixture.tearDown() }
            _ = await fixture.probe.settle()
            store.registerNSWindow(fixture.probe.window, for: store.windows[0].id)
            defer { store.unregisterNSWindow(fixture.probe.window) }
            WindowCommandPost.post(name, to: WindowID())
            #expect(!store.typeAhead.isHolding, "for another Window")
            NotificationCenter.default.post(name: name, object: nil)
            #expect(!store.typeAhead.isHolding, "no Window is key")
            WindowCommandPost.post(name, to: store.windows[0].id)
            #expect(store.typeAhead.isHolding, "\(name.rawValue)")
        }
    }

    @Test func onlyPaletteRowsThatOpenASheetOrAPopoverHoldKeys() {
        let store = AppStateStore()
        var opens = 0
        let view = CommandPaletteView(
            isPresented: .constant(true), store: store, hostWindow: store.windows[0], afterDismiss: { _ in }, willOpenSheet: { opens += 1 })
        for action in [ShortcutAction.openQuickly, .switchSession, .layoutPicker, .themeSelector, .newRemoteTerminal] {
            view.dispatch(action)
        }
        #expect(opens == 5)
        for id in ["action:\(ShortcutAction.remindMe.rawValue)", "extra:openProjectPicker"] {
            view.allCommands.first { $0.id == id }?.action()
        }
        #expect(opens == 7)
        for action in [ShortcutAction.toggleBellFeed, .toggleReminders, .toggleRemoteTerminals] { view.dispatch(action) }
        #expect(opens == 10, "popovers")
        view.dispatch(.jumpToLatestBell)
        #expect(opens == 10)
    }

    // MARK: - A sheet that closes

    private func pressed(_ keys: [(String, UInt16)], in view: some View) throws {
        let sheet = makeWindow()
        let content = NSHostingView(rootView: view)
        sheet.contentView = content
        content.layoutSubtreeIfNeeded()
        sheet.makeFirstResponder(SessionPickerViewFixtures.textField(in: content))
        for (key, code) in keys { sheet.sendEvent(try press(key, in: sheet, keyCode: code)) }
    }

    /// Without an update between the keys, as when held keys are delivered.
    @Test func nothingIsChosenAfterEscapeOrASecondReturn() throws {
        let store = AppStateStore(preferences: testDefaults.defaults)
        let window = store.windows[0]
        let sessions = window.sessions.count
        try pressed([("\u{1b}", 53), ("\r", 36)], in: CommandPaletteView(isPresented: .constant(true), store: store, hostWindow: window))
        #expect(window.sessions.count == sessions, "the first row is New Session")

        var opened = 0
        let row = OpenQuicklyProjectRow(id: UUID(), name: "Zebra", rootPath: "/tmp", displayPath: "/tmp", color: .blue, symbol: .folder, isOpen: false)
        let quickly = OpenQuicklyView(isPresented: .constant(true), windowRuntime: window, projectRows: { [row] }, onAction: { _ in opened += 1 })
        try pressed([("z", 6), ("\r", 36), ("\r", 36)], in: quickly)
        #expect(opened == 1)
        try pressed([("z", 6), ("\u{1b}", 53), ("\r", 36)], in: quickly)
        #expect(opened == 1)

        var chosen = 0
        let sessionRow = SessionPickerRow(id: UUID(), title: "Web", systemName: "circle.fill", color: .blue)
        try pressed([("\r", 36), ("\r", 36)], in: SessionPickerView(isPresented: .constant(true), rows: { _ in [sessionRow] }, onChoose: { _ in chosen += 1 }))
        #expect(chosen == 1)
    }

    // MARK: - The cursor

    @Test func theCursorCountsOnlyInItsOwnSearch() {
        let cursor = PickerCursor(query: "", index: 7)
        #expect(cursor.index(for: "") == 7)
        #expect(cursor.index(for: "a") == 0)
        #expect(cursor.moved(1, count: 3, query: "a") == PickerCursor(query: "a", index: 1))
        #expect(PickerCursor().moved(-1, count: 3, query: "") == PickerCursor(index: 2))
        #expect(PickerCursor().moved(1, count: 0, query: "") == nil)
    }

    /// An agent's new title ranks its Tab first.
    @Test func theCursorStaysOnItsRowWhenTheRowsMove() {
        let cursor = PickerCursor(query: "a", index: 0, id: "one")
        #expect(cursor.index(for: "a", in: ["one", "two"]) == 0)
        #expect(cursor.index(for: "a", in: ["two", "one"]) == 1)
        #expect(cursor.index(for: "ab", in: ["two", "one"]) == 0)
        #expect(cursor.moved(1, in: ["two", "one", "three"], query: "a") == PickerCursor(query: "a", index: 2, id: "three"))
        #expect(cursor.moved(1, in: [], query: "a") == nil)
    }

    @Test func anArrowRightAfterTheLastLetterCounts() {
        var cursor = PickerCursor(query: "", index: 4)
        cursor = cursor.moved(1, in: ["one", "two"], query: "a") ?? cursor
        cursor.searchChanged(to: "a", first: "one")
        #expect(cursor == PickerCursor(query: "a", index: 1, id: "two"))
        cursor.searchChanged(to: "ab", first: "one")
        #expect(cursor == PickerCursor(query: "ab", index: 0, id: "one"))
    }
}
