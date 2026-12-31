// CommandPaletteViewActionTests.swift

@testable import BattyHostTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// #0316: `CommandPaletteView`'s "Duplicate Session" action and `dispatch(_:)`
/// both read `store.keyWindowRuntime() ?? store.windows[0]` before this
/// issue's fix — an unguarded array subscript that traps when `windows` is
/// empty, the state the app deliberately lives in for one run-loop turn
/// after the last content window closes (see `AppStateStore
/// .terminateIfLastContentWindowGone()`'s doc comment). These tests call the
/// production `allCommands`/`dispatch(_:)` members directly (loosened from
/// `private` to `internal` for exactly this purpose) rather than
/// re-implementing their bodies, so a regression in the shipped code is what
/// they'd actually catch.
@MainActor
struct CommandPaletteViewActionTests {
    private let testDefaults = TestDefaultsBag()


    private func makeStoreWithNoWindows() -> AppStateStore {
        let store = AppStateStore()
        // #0311 gotcha: removing the last window schedules a deferred
        // NSApp.terminate(nil); stub it out so this test never invokes
        // AppKit's real termination path.
        store.terminateHandler = {}
        let onlyWindowID = store.windows[0].id
        store.removeWindow(id: onlyWindowID)
        #expect(store.windows.isEmpty, "test setup: windows must be empty")
        return store
    }

    @Test func duplicateSessionActionNoOpsWhenNoWindowsRemain() {
        let store = makeStoreWithNoWindows()
        let view = CommandPaletteView(isPresented: .constant(true), store: store)

        let duplicateCommand = view.allCommands.first { $0.id == "extra:duplicateSession" }
        #expect(duplicateCommand != nil, "test setup: Duplicate Session command must exist")

        duplicateCommand?.action()

        #expect(store.windows.isEmpty,
                "Duplicate Session must not create a phantom window/session when none remain")
    }

    /// Background Images opens only as a picker, from Pane > Background
    /// Images… or a background control's Choose….
    @Test func paletteHasNoBackgroundImagesCommand() {
        let view = CommandPaletteView(isPresented: .constant(true), store: AppStateStore())
        #expect(!view.allCommands.contains { $0.id == "extra:backgroundImages" })
    }

    /// The Windows named by the posts of `name` that `body` causes; nil for a
    /// post that names none.
    private func windowsNamed(in name: Notification.Name, during body: () -> Void) -> [WindowID?] {
        nonisolated(unsafe) var named: [WindowID?] = []
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) {
            named.append(WindowCommandPost.windowID(in: $0))
        }
        defer { NotificationCenter.default.removeObserver(token) }
        body()
        return named
    }

    /// Two Windows, of which the palette's host is not the one that
    /// `keyWindowOrFirstRegistered()` gives.
    private func storeWithAHost() -> (AppStateStore, host: WindowRuntime) {
        let store = AppStateStore()
        let host = store.openWindowRuntime(for: WindowID())
        #expect(store.keyWindowOrFirstRegistered()?.id != host.id, "test setup: the host isn't the default Window")
        return (store, host)
    }

    @Test func rowsThatOpenSomethingWaitForThePaletteToClose() {
        let rows: [(ShortcutAction, Notification.Name)] = [
            (.toggleBellFeed, .battyToggleBellFeed),
            (.openQuickly, .battyToggleOpenQuickly), (.layoutPicker, .battyToggleLayoutPicker),
            (.themeSelector, .battyToggleThemeSelector), (.toggleReminders, .battyToggleReminders),
            (.toggleRemoteTerminals, .battyToggleRemoteTerminals), (.switchSession, .battyToggleSessionPicker),
        ]
        for (action, name) in rows {
            let (store, host) = storeWithAHost()
            var waiting: [@MainActor () -> Void] = []
            let view = CommandPaletteView(isPresented: .constant(true), store: store, hostWindow: host, afterDismiss: { waiting.append($0) })
            #expect(windowsNamed(in: name) { view.dispatch(action) }.isEmpty, "\(action.rawValue) posted while the palette is still up")
            #expect(waiting.count == 1)
            #expect(windowsNamed(in: name) { waiting.popLast()?() } == [host.id])
        }
    }

    @Test func sidebarRowsPostAtOnceAndNameTheWindow() {
        let rows: [(ShortcutAction, Notification.Name)] = [
            (.toggleSidebar, .battyToggleSidebar),
            (.toggleSidebarStyle, .battyToggleSidebarStyle),
        ]
        for (action, name) in rows {
            let (store, host) = storeWithAHost()
            let view = CommandPaletteView(isPresented: .constant(true), store: store, hostWindow: host, afterDismiss: { _ in Issue.record("it waits") })
            #expect(windowsNamed(in: name) { view.dispatch(action) } == [host.id])
        }
    }

    @Test func theSidebarStyleRowIsNamedAfterItsOwnWindow() throws {
        let (store, host) = storeWithAHost()
        host.sidebarStyle = .symbols
        let view = CommandPaletteView(isPresented: .constant(true), store: store, hostWindow: host)
        let row = try #require(view.allCommands.first { $0.id == "action:\(ShortcutAction.toggleSidebarStyle.rawValue)" })
        #expect(row.title == SidebarStyle.toggleCommandTitle(current: .symbols))
    }

    @Test func dispatchNoOpsWhenNoWindowsRemain() {
        let store = makeStoreWithNoWindows()
        let view = CommandPaletteView(isPresented: .constant(true), store: store)

        // .newSession routes to `window.addSession()` when a window exists;
        // must not create one from nothing.
        view.dispatch(.newSession)

        #expect(store.windows.isEmpty,
                "dispatch(_:) must not create a phantom window when none remain")
    }

    @Test func dispatchExitShellNoOpsWhenNoWindowsRemain() {
        let store = makeStoreWithNoWindows()
        let view = CommandPaletteView(isPresented: .constant(true), store: store)

        // .exitShell routes through ExitDispatcher, which resolves
        // store.keyWindowOrFirstRegistered(); must not trap or create a
        // phantom window when none remain (#0309).
        view.dispatch(.exitShell)

        #expect(store.windows.isEmpty,
                "dispatch(.exitShell) must not create a phantom window when none remain")
    }

    @Test func theExitShellRowEndsTheShellOfItsOwnWindow() throws {
        let (store, host) = storeWithAHost()
        let expected = try #require(host.selectedSession?.focusedTerminalPane?.activeTab?.id)
        let view = CommandPaletteView(isPresented: .constant(true), store: store, hostWindow: host)
        let row = try #require(CommandPaletteFilter.apply(query: "Exit Shell", to: view.allCommands).first)
        #expect(row.title == "Exit Shell")
        let recorder = recordingExitShell { row.action() }
        #expect(recorder.events == [.paste("exit"), .pressReturn])
        #expect(recorder.tabIDs == [expected])
    }

    @Test func dispatchExitShellDoesNotTrapWhenTerminalIsFocused() {
        let store = AppStateStore()
        let view = CommandPaletteView(isPresented: .constant(true), store: store)

        view.dispatch(.exitShell)

        #expect(store.windows.count == 1, "dispatch(.exitShell) must not mutate window count")
    }

    // MARK: - #0315 review round 2, finding 2: dispatch(_:) was a third,
    // completely ungated copy of the Tab-scoped-command switch — Cmd-T from
    // the Command Palette silently added a second invisible tab to a
    // focused non-terminal pane, verbatim the defect round 1 fixed in the
    // menu bar and the `BattyShortcuts` NSEvent monitor but missed here.
    // `SplitTree.splitPane` moves focus to a freshly-split pane when the
    // split target was already focused, so splitting the (already-focused)
    // default pane with a non-terminal kind reproduces exactly the state
    // `batty pane split --view git-status` leaves behind.

    @Test func dispatchNewTabDoesNotMutateANonTerminalFocusedPane() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        // `contentFactory: { _ in nil }` avoids constructing a real `GitStatusPaneContent` (and its real `FSEventStream`) as a side effect of this test's setup -- any non-terminal kind would do, and #0313's injectable-factory seam is the correct way to keep one inert, not swapping to a conformer-less kind (review round 3: that just moves the hazard onto whichever kind is picked next).
        let nonTerminalPane = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)!
        // Permanent regression check, not just a comment's promise: if a
        // future edit drops the `contentFactory` argument above, this
        // fails loudly instead of silently starting a real FSEventStream
        // (review round 3's own point: "the suite will still pass if you
        // miss one").
        #expect(nonTerminalPane.content == nil)
        #expect(session.tree.focusedPaneID == nonTerminalPane.id,
                "test setup: splitting the focused pane must move focus to the new pane")

        let view = CommandPaletteView(isPresented: .constant(true), store: store)
        view.dispatch(.newTab)

        #expect(nonTerminalPane.tabs.count == 1,
                "dispatch(.newTab) must not add a second invisible tab to a non-terminal focused pane")
    }

    /// #0334 changed the target of `.closeTab` for a non-terminal focused
    /// pane: `requestCloseFocusedTab()` (which this dispatch case calls)
    /// still never mutates the placeholder tab, but it no longer no-ops
    /// either — it closes the **Pane**, since #0315's Tab-command gating
    /// otherwise left non-terminal panes with no route to being closed at
    /// all.
    @Test func dispatchCloseTabClosesTheFocusedNonTerminalPane() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        // `contentFactory: { _ in nil }` avoids constructing a real `GitStatusPaneContent` (and its real `FSEventStream`) as a side effect of this test's setup -- any non-terminal kind would do, and #0313's injectable-factory seam is the correct way to keep one inert, not swapping to a conformer-less kind (review round 3: that just moves the hazard onto whichever kind is picked next).
        let nonTerminalPane = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)!
        // Permanent regression check, not just a comment's promise: if a
        // future edit drops the `contentFactory` argument above, this
        // fails loudly instead of silently starting a real FSEventStream
        // (review round 3's own point: "the suite will still pass if you
        // miss one").
        #expect(nonTerminalPane.content == nil)
        #expect(session.tree.focusedPaneID == nonTerminalPane.id)
        let paneCountBefore = session.tree.allPanes.count

        let view = CommandPaletteView(isPresented: .constant(true), store: store)
        view.dispatch(.closeTab)

        #expect(session.tree.allPanes.count == paneCountBefore - 1,
                "dispatch(.closeTab) must close a non-terminal focused pane rather than no-op")
        #expect(!session.tree.allPanes.contains { $0.id == nonTerminalPane.id })
    }

    @Test func dispatchPreviousAndNextTabDoNotMutateANonTerminalFocusedPane() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        // contentFactory: { _ in nil } -- this test is about tab-dispatch
        // guards on a non-terminal focused pane, not .processStatus's own
        // behavior; without it the real ProcessStatusPaneContent's setUp()
        // would start a real 1s sampling Task as a side effect of this
        // unrelated test (review round 3, post-#0313-rebase).
        let nonTerminalPane = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .processStatus, contentFactory: { _ in nil }, isSessionSelected: true)!
        // Permanent regression check, not just a comment's promise: if a
        // future edit drops the `contentFactory` argument above, this
        // fails loudly instead of silently starting a real sampling Task
        // (review round 3's own point: "the suite will still pass if you
        // miss one").
        #expect(nonTerminalPane.content == nil)
        let activeTabIDBefore = nonTerminalPane.activeTabID

        let view = CommandPaletteView(isPresented: .constant(true), store: store)
        view.dispatch(.previousTab)
        view.dispatch(.nextTab)

        #expect(nonTerminalPane.activeTabID == activeTabIDBefore)
    }

    @Test func markAllBellsPaletteCommandKeepsItsIDUnderTheReadTitle() {
        let view = CommandPaletteView(isPresented: .constant(true), store: AppStateStore())
        let command = view.allCommands.first { $0.id == "extra:markAllBellsSeen" }
        #expect(command?.title == "Mark All Bells Read")
    }

    @Test func clearReadBellsPaletteCommandRemovesOnlyReadRows() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let window = store.windows[0]
        let home = store.sessions[0]
        let other = try #require(store.addSession(title: "Other"))
        let tabID = other.tree.allPanes[0].activeTabID
        window.selectedSessionID = home.id
        store.recordCLINotification(tabID: tabID, title: "read", body: nil, playSound: false)
        store.recordCLINotification(tabID: tabID, title: "unread", body: nil, playSound: false)
        let read = try #require(store.bellFeed.entries.first { $0.message == "read" })
        store.markBellSeen(id: read.id)
        let view = CommandPaletteView(isPresented: .constant(true), store: store)

        let command = try #require(view.allCommands.first { $0.id == "extra:clearReadBells" })
        command.action()

        #expect(store.bellFeed.entries.map(\.message) == ["unread"])
    }

    private func paletteStore() -> AppStateStore {
        AppStateStore(
            preferences: testDefaults.make(),
            featureFlags: FeatureFlags(sharedProjectImages: false)
        )
    }

    @Test func sidebarStyleCommandIsListed() {
        let id = "action:\(ShortcutAction.toggleSidebarStyle.rawValue)"
        let view = CommandPaletteView(isPresented: .constant(true), store: paletteStore())
        #expect(view.allCommands.contains { $0.id == id })
    }

    @Test func sidebarStyleCommandTitleFollowsTheKeyWindowStyle() throws {
        let store = paletteStore()
        let window = try #require(store.keyWindowOrFirstRegistered())
        let id = "action:\(ShortcutAction.toggleSidebarStyle.rawValue)"
        let view = CommandPaletteView(isPresented: .constant(true), store: store)
        #expect(view.allCommands.first { $0.id == id }?.title == "Show Symbols Only")
        window.sidebarStyle = .symbols
        #expect(view.allCommands.first { $0.id == id }?.title == "Show Session Names")
    }

    @Test func jumpToLatestBellCommandIsListed() throws {
        let id = "action:\(ShortcutAction.jumpToLatestBell.rawValue)"
        let view = CommandPaletteView(isPresented: .constant(true), store: paletteStore())
        let command = try #require(view.allCommands.first { $0.id == id })
        #expect(command.title == "Jump to Latest Unread Bell")
        #expect(command.keyHint == ShortcutsStore.shared.binding(for: .jumpToLatestBell).displayString)
    }

    @Test func jumpToLatestBellCommandVisitsNewestUnread() throws {
        let f = try AppStateStoreBellCLITests.makeFixture()
        let view = CommandPaletteView(isPresented: .constant(true), store: f.store)
        let id = "action:\(ShortcutAction.jumpToLatestBell.rawValue)"
        let command = try #require(view.allCommands.first { $0.id == id })

        command.action()

        #expect(f.window.selectedSessionID == f.target.id)
        #expect(f.target.tree.focusedPaneID == f.paneA.id)
        #expect(f.paneA.activeTabID == f.a2)
        #expect(!f.store.bellFeed.entries.contains { $0.tabID == f.a2 })
    }

    private static let remoteOn = FeatureFlags(sharedProjectImages: false, remoteTerminals: true)
    private static let remoteOff = FeatureFlags(sharedProjectImages: false, remoteTerminals: false)

    private func remoteIDs(_ state: RemoteMenuState) -> [String] {
        var view = CommandPaletteView(isPresented: .constant(true), store: AppStateStore())
        view.remoteMenuState = { state }
        return view.allCommands.map(\.id).filter { $0.hasPrefix("remote.") }
    }

    @Test func paletteHasNoRemoteEntriesWithTheGateOff() {
        let server = RemoteServerRef(pin: "aa11", name: "gordon")
        #expect(remoteIDs(RemoteMenuState(flags: Self.remoteOff, optIn: true, servers: [server], denied: [])).isEmpty)
        #expect(remoteIDs(RemoteMenuState(flags: Self.remoteOn, optIn: false, servers: [server], denied: [])).isEmpty)
    }

    @Test func paletteHasNoGatedShortcutActionEntries() {
        let server = RemoteServerRef(pin: "aa11", name: "gordon")
        for state in [
            RemoteMenuState(flags: Self.remoteOff, optIn: false, servers: [], denied: []),
            RemoteMenuState(flags: Self.remoteOn, optIn: true, servers: [server], denied: []),
        ] {
            var view = CommandPaletteView(isPresented: .constant(true), store: AppStateStore())
            view.remoteMenuState = { state }
            #expect(!view.allCommands.contains { $0.id == "action:\(ShortcutAction.newRemoteTerminal.rawValue)" })
            #expect(!view.allCommands.contains { $0.id == "action:\(ShortcutAction.createRemoteTerminal.rawValue)" })
        }
    }

    @Test func paletteHasNoRemoteEntriesWithNoServers() {
        #expect(remoteIDs(RemoteMenuState(flags: Self.remoteOn, optIn: true, servers: [], denied: [])).isEmpty)
    }

    @Test func paletteHasRemoteEntriesWithAServer() {
        let ids = remoteIDs(RemoteMenuState(flags: Self.remoteOn, optIn: true, servers: [RemoteServerRef(pin: "aa11", name: "gordon")], denied: []))
        #expect(ids.contains("remote.list"))
    }

    @Test func dispatchTakeControlActsOnTheFocusedRemoteTab() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let server = RemoteServerRef(pin: "aa11", name: "gordon")
        let channel = FakeRemoteChannel()
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: .observer), channel: channel, clock: TestClock())
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let open = try #require(await channel.opens.next())
        open.events(.frame(.replayEnd))
        tab.remote?.apply(bridge.snapshot)
        let view = CommandPaletteView(isPresented: .constant(true), store: f.store)
        view.dispatch(.observeOnly)
        #expect(channel.opens.buffered.isEmpty)
        view.dispatch(.takeControl)
        #expect(try #require(await channel.opens.next()).role == .controller)
    }

    /// A remote Tab focused in the fixture's first Pane, its stream open.
    private func openRemote(_ f: RemoteCreateFixture, channel: FakeRemoteChannel, role: TerminalRole = .observer) async throws -> (TabRuntime, FakeRemoteChannel.Open) {
        let server = RemoteServerRef(pin: "aa11", name: "gordon")
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "t1", role: role), channel: channel, clock: TestClock())
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.firstPane.id))
        try #require(tab.remoteBridge).handleResize(TerminalGrid(columns: 80, rows: 24))
        return (tab, try #require(await channel.opens.next()))
    }

    @Test func dispatchRetryRemoteTabRetriesTheFocusedFailedTab() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let (tab, open) = try await openRemote(f, channel: channel)
        let bridge = try #require(tab.remoteBridge)
        open.events(.frame(.replayEnd))
        tab.remote?.apply(bridge.snapshot)
        let view = CommandPaletteView(isPresented: .constant(true), store: f.store)
        view.dispatch(.retryRemoteTab)
        #expect(channel.opens.buffered.isEmpty)
        open.events(.ended(.refused("busy"), terminal: nil))
        tab.remote?.apply(bridge.snapshot)
        #expect(tab.remote?.connection == .stopped(.refused("busy")))
        view.dispatch(.retryRemoteTab)
        #expect(try #require(await channel.opens.next()).terminalID == "t1")
    }

    @Test func dispatchForgetRemoteTerminalForgetsTheFocusedEndedTab() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let (tab, open) = try await openRemote(f, channel: channel)
        let bridge = try #require(tab.remoteBridge)
        open.events(.frame(.replayEnd))
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        tab.remote?.apply(bridge.snapshot)
        let view = CommandPaletteView(isPresented: .constant(true), store: f.store)
        view.dispatch(.forgetRemoteTerminal)
        let call = await channel.calls.next { if case .forget = $0 { true } else { false } }
        #expect(call == .forget(server.target, id: "t1"))
    }

    private let server = RemoteServerRef(pin: "aa11", name: "gordon")

    @Test func remoteTabEntriesAbsentWithTheGateClosed() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let (tab, open) = try await openRemote(f, channel: channel, role: .controller)
        open.events(.frame(.replayEnd))
        tab.remote?.apply(try #require(tab.remoteBridge).snapshot)
        let tabIDs: Set<String> = ["remote.tryAgain", "remote.forget", "remote.disconnect", "remote.end", "remote.observeOnly"]
        var view = CommandPaletteView(isPresented: .constant(true), store: f.store)
        view.remoteMenuState = { f.store.remoteMenuState() }
        let withGate = Set(view.allCommands.map(\.id))
        #expect(withGate.contains("remote.disconnect"))
        #expect(withGate.contains("remote.end"))
        view.remoteMenuState = { RemoteMenuState(flags: Self.remoteOn, optIn: false, servers: [self.server], denied: []) }
        #expect(Set(view.allCommands.map(\.id)).isDisjoint(with: tabIDs))
    }

    @Test func paletteOneStepEntryCreatesThroughTheFolderRule() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        var view = CommandPaletteView(isPresented: .constant(true), store: f.store)
        view.remoteMenuState = { f.store.remoteMenuState() }
        let command = try #require(view.allCommands.first { $0.id == "remote.new.aa11" })
        #expect(command.keyHint == ShortcutsStore.shared.binding(for: .createRemoteTerminal).displayString)
        command.action()
        #expect(f.requests.last?.1 == .create(workingDirectory: "~/Developer/x", command: nil, labels: [:]))
        #expect(f.firstPane.tabs.count == 2)
        #expect(f.firstPane.activeTab?.isRemote == true)
    }

    @Test func dispatchEndRemoteTerminalAsksWhenOthersAttached() async throws {
        let f = RemoteCreateFixture(remoteViewData: FakeRemoteData.inFront())
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 1, controller: "This Mac")))
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        let view = CommandPaletteView(isPresented: .constant(true), store: f.store)
        view.dispatch(.endRemoteTerminal)
        let task = try #require(f.store.requestEndRemoteTerminal(tabID: tab.id))
        await task.value
        #expect(f.window.pendingRemoteEnd?.others == 1)
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
    }

    @Test func paletteEndKeyHintFollowsBinding() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let tab = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .controller)
        _ = tab
        var view = CommandPaletteView(isPresented: .constant(true), store: f.store)
        view.remoteMenuState = { f.store.remoteMenuState() }
        let end = try #require(view.allCommands.first { $0.id == "remote.end" })
        let key = ShortcutsStore.shared.binding(for: .endRemoteTerminal)
        #expect(end.keyHint == (key.isUnbound ? nil : key.displayString))
    }

    @Test func reconnectLastPaletteEntryOnlyAfterClose() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        // A palette keeps the rows it opened with, so each look is a new one.
        func isOffered() -> Bool {
            var view = CommandPaletteView(isPresented: .constant(true), store: f.store)
            view.remoteMenuState = { f.store.remoteMenuState() }
            return view.allCommands.contains { $0.id == "remote.reconnectLast" }
        }
        #expect(!isOffered())
        let tab = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .observer)
        f.store.closeTab(id: tab.id)
        #expect(isOffered())
    }
}

/// Open Project on Server… (#0930): one gated entry.
extension CommandPaletteViewActionTests {
    private func onServerEntry(_ state: RemoteMenuState, withProject: Bool = true) throws -> Bool {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-palette-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = AppStateStore(projectsFileURL: base.appendingPathComponent("projects.json"))
        if withProject { try store.projectStore.upsert(Project(name: "Batty", rootPath: "/tmp/batty")) }
        var view = CommandPaletteView(isPresented: .constant(true), store: store)
        view.remoteMenuState = { state }
        return view.allCommands.contains { $0.id == "project.openOnServer" }
    }

    @Test func openProjectOnServerEntryOnlyWithTheGateOpen() throws {
        let server = RemoteServerRef(pin: "aa11", name: "gordon")
        #expect(try onServerEntry(RemoteMenuState(flags: Self.remoteOn, optIn: true, servers: [server], denied: [])))
        #expect(try onServerEntry(RemoteMenuState(flags: Self.remoteOn, optIn: false, servers: [server], denied: [])) == false)
        #expect(try onServerEntry(RemoteMenuState(flags: Self.remoteOff, optIn: true, servers: [server], denied: [])) == false)
        #expect(try onServerEntry(RemoteMenuState(flags: Self.remoteOn, optIn: true, servers: [server], denied: []), withProject: false) == false)
    }

    @Test func openProjectOnServerEntryAbsentWithoutACreatableServer() throws {
        let server = RemoteServerRef(pin: "aa11", name: "gordon")
        #expect(try onServerEntry(RemoteMenuState(flags: Self.remoteOn, optIn: true, servers: [server], denied: ["aa11"])) == false)
        #expect(try onServerEntry(RemoteMenuState(flags: Self.remoteOn, optIn: true, servers: [], denied: [])) == false)
    }

    @Test func projectOnServerIsOfferedOnlyWithACreatableServer() {
        let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
        let rimu = RemoteServerRef(pin: "bb22", name: "rimu")
        #expect(RemoteMenuState(flags: Self.remoteOn, optIn: true, servers: [gordon, rimu], denied: ["aa11"]).offersProjectOnServer)
        #expect(!RemoteMenuState(flags: Self.remoteOn, optIn: true, servers: [gordon, rimu], denied: ["aa11", "bb22"]).offersProjectOnServer)
        #expect(!RemoteMenuState(flags: Self.remoteOn, optIn: false, servers: [gordon], denied: []).offersProjectOnServer)
    }
}
