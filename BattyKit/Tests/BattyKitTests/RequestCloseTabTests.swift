// RequestCloseTabTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct RequestCloseTabTests {

    // TerminalViewState+Polyfill.swift hard-codes the terminal's own
    // needsConfirmClose to `false`, and a Tab here never starts a shell, so it
    // is idle. The busy path is driven by TabRuntime.needsConfirmCloseOverride
    // (#0398), by a Batty-tracked command in its `.running` phase, or by a
    // process table with a typed program (`TypedProgram`).

    @Test func requestCloseTabOnIdleTabClosesImmediately() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        pane.addTab()
        let target = pane.tabs[0].id
        #expect(pane.tabs.count == 2)

        store.requestCloseTab(id: target)

        #expect(pane.tabs.count == 1)
        #expect(!pane.tabs.contains { $0.id == target })
        #expect(store.pendingCloseRequest == nil)
    }

    /// #0398: the previously-unreachable half of `requestCloseTab` —
    /// forcing `TabRuntime.needsConfirmCloseOverride` lets this drive the
    /// dialog branch without a live surface. Non-default fixture: the tab
    /// starts idle (the type's default) and is flipped busy explicitly, so
    /// this doesn't pass merely because "no pending request" was already
    /// the starting state.
    @Test func requestCloseTabOnABusyTabRaisesAConfirmationInsteadOfClosing() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        pane.addTab()
        let target = pane.tabs[0]
        target.needsConfirmCloseOverride = true
        #expect(pane.tabs.count == 2)
        #expect(store.pendingCloseRequest == nil, "precondition: nothing pending yet")

        store.requestCloseTab(id: target.id)

        #expect(pane.tabs.count == 2, "a busy tab must not close before the dialog is confirmed")
        #expect(pane.tabs.contains { $0.id == target.id })
        guard case .singleTab(let tabID) = store.pendingCloseRequest?.kind else {
            Issue.record("expected requestCloseTab to raise a .singleTab pending close request")
            return
        }
        #expect(tabID == target.id)
        // #0398 review round 1, N1: pins the message too. The override
        // names no program.
        #expect(store.pendingCloseRequest?.message == "A process is still running. Closing the Tab ends it.")
    }

    @Test func requestCloseFocusedTabRoutesThroughTheCascade() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        pane.addTab()
        let activeID = pane.activeTabID
        #expect(pane.tabs.count == 2)

        store.requestCloseFocusedTab()

        #expect(pane.tabs.count == 1)
        #expect(!pane.tabs.contains { $0.id == activeID })
    }

    /// #0315 review round 2, finding 2: `WindowRuntime.requestCloseFocusedTab()`
    /// / `.closeFocusedTab()` are the single choke point every dispatch
    /// path (menu bar, `BattyShortcuts`, Command Palette) routes "close the
    /// focused tab" through — a non-terminal pane's structural placeholder
    /// tab must never be mutated by the Tab-close path.
    ///
    /// #0334 changed what these methods do instead: since #0315 gated the
    /// Tab commands (including this one) to `.terminal` panes, closing the
    /// *tab* correctly never touched the placeholder — but that also left
    /// non-terminal panes with no ⌘W/menu route to being closed at all.
    /// Both methods now close the **Pane** itself when the focused pane
    /// isn't `.terminal`-kind, verified below.
    @Test func closeFocusedTabClosesTheFocusedNonTerminalPane() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        let nonTerminalPane = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .systemMetrics, isSessionSelected: true)!
        #expect(session.tree.focusedPaneID == nonTerminalPane.id)
        let paneCountBefore = session.tree.allPanes.count

        store.windows[0].closeFocusedTab()

        #expect(session.tree.allPanes.count == paneCountBefore - 1,
                "closeFocusedTab() must close a non-terminal focused pane, not no-op")
        #expect(!session.tree.allPanes.contains { $0.id == nonTerminalPane.id })
    }

    @Test func requestCloseFocusedTabClosesTheFocusedNonTerminalPane() {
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

        store.windows[0].requestCloseFocusedTab()

        #expect(session.tree.allPanes.count == paneCountBefore - 1,
                "requestCloseFocusedTab() must close a non-terminal focused pane, not no-op")
        #expect(!session.tree.allPanes.contains { $0.id == nonTerminalPane.id })
    }

    /// The `.terminal`-kind sibling must be unaffected: closing a
    /// non-terminal pane closes only that pane, leaving the terminal
    /// pane's own tabs alone.
    @Test func closingANonTerminalFocusedPaneDoesNotTouchTheTerminalSiblingsTabs() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        let tabCountBefore = terminalPane.tabs.count
        // contentFactory: { _ in nil } -- this test is about the terminal
        // sibling's tabs being unaffected by closing a non-terminal pane,
        // not .processStatus's own behavior (review round 3,
        // post-#0313-rebase).
        let nonTerminalPane = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .processStatus, contentFactory: { _ in nil }, isSessionSelected: true)!
        // Permanent regression check — see CommandPaletteViewActionTests's
        // comment on the same pattern.
        #expect(nonTerminalPane.content == nil)
        #expect(session.tree.focusedPaneID == nonTerminalPane.id)

        store.windows[0].closeFocusedTab()

        #expect(terminalPane.tabs.count == tabCountBefore)
        #expect(session.tree.allPanes.contains { $0.id == terminalPane.id })
    }

    // MARK: - `WindowRuntime.closeFocusedItemTitle` (#0334)

    @Test func closeFocusedItemTitleIsCloseTabForATerminalFocusedPane() {
        let store = AppStateStore()
        #expect(store.sessions[0].focusedPaneAnyKind.kind == .terminal, "test setup: default pane is terminal-kind")

        #expect(store.windows[0].closeFocusedItemTitle == "Close Tab")
    }

    @Test func closeFocusedItemTitleIsClosePaneForANonTerminalFocusedPane() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        // contentFactory: { _ in nil } — this test only needs a
        // non-terminal *kind* to check the menu-item title, and never
        // closes the pane afterward; without the override,
        // `.lmStudioDashboard`'s real conformer would `setUp()` a real
        // subprocess/HTTP poll that outlives this test.
        let nonTerminalPane = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .lmStudioDashboard, contentFactory: { _ in nil }, isSessionSelected: true)!
        #expect(session.tree.focusedPaneID == nonTerminalPane.id)

        #expect(store.windows[0].closeFocusedItemTitle == "Close Pane")
    }

    @Test func requestCloseOtherTabsAllIdleClosesImmediately() {
        let pane = PaneRuntime()
        pane.addTab()
        pane.addTab()
        let store = AppStateStore(sessions: [
            SessionRuntime(tree: SplitTree(root: .leaf(pane)))
        ])
        let keeperID = pane.tabs[1].id

        store.requestCloseOtherTabs(paneID: pane.id, keepingTabID: keeperID)

        #expect(pane.tabs.count == 1)
        #expect(pane.activeTabID == keeperID)
        #expect(store.pendingCloseRequest == nil)
    }

    /// #0398: `requestCloseOtherTabs`'s dialog branch, previously
    /// unreachable in any environment.
    @Test func requestCloseOtherTabsWithABusyVictimRaisesAConfirmation() {
        let pane = PaneRuntime()
        pane.addTab()
        pane.addTab()
        let store = AppStateStore(sessions: [
            SessionRuntime(tree: SplitTree(root: .leaf(pane)))
        ])
        let keeperID = pane.tabs[2].id
        let busyVictim = pane.tabs[0]
        busyVictim.needsConfirmCloseOverride = true
        let tabCountBefore = pane.tabs.count

        store.requestCloseOtherTabs(paneID: pane.id, keepingTabID: keeperID)

        #expect(pane.tabs.count == tabCountBefore, "busy victims must not close before confirmation")
        guard case .otherTabs(let paneID, let keepingTabID) = store.pendingCloseRequest?.kind else {
            Issue.record("expected requestCloseOtherTabs to raise an .otherTabs pending close request")
            return
        }
        #expect(paneID == pane.id)
        #expect(keepingTabID == keeperID)
        // #0398 review round 1, N1: only 1 of the 2 victims is busy, so
        // this pins the "N of M" message branch specifically, distinct
        // from the "all of these tabs" branch that fires when every
        // victim is busy.
        #expect(store.pendingCloseRequest?.message == "1 terminal is still running a program. Closing ends it.")
    }

    @Test func confirmPendingCloseSingleTabClosesAndClears() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        pane.addTab()
        let target = pane.tabs[0].id
        store.pendingCloseRequest = PendingCloseRequest(
            kind: .singleTab(tabID: target),
            message: "test"
        )

        store.confirmPendingClose()

        #expect(pane.tabs.count == 1)
        #expect(!pane.tabs.contains { $0.id == target })
        #expect(store.pendingCloseRequest == nil)
    }

    @Test func cancelPendingCloseLeavesEverythingAlone() {
        let store = AppStateStore()
        let pane = store.sessions[0].tree.allPanes[0]
        pane.addTab()
        let target = pane.tabs[0].id
        let originalCount = pane.tabs.count
        store.pendingCloseRequest = PendingCloseRequest(
            kind: .singleTab(tabID: target),
            message: "test"
        )

        store.cancelPendingClose()

        #expect(pane.tabs.count == originalCount)
        #expect(store.pendingCloseRequest == nil)
    }

    @Test func cmdWOnARunningCommandTabAsksForConfirmation() {
        let store = AppStateStore()
        let pane = store.sessions[0].tree.allPanes[0]
        let target = pane.addTab(command: "make watch")
        target.startWrappedCommand()
        #expect(target.commandRun.phase.isRunning)
        #expect(store.pendingCloseRequest == nil)

        store.requestCloseTab(id: target.id)

        #expect(pane.tabs.contains { $0.id == target.id })
        guard case .singleTab(let tabID) = store.pendingCloseRequest?.kind else {
            Issue.record("expected a .singleTab pending close request")
            return
        }
        #expect(tabID == target.id)
    }

    @Test func cmdWOnAnExitedCommandTabClosesImmediately() throws {
        let store = AppStateStore()
        let pane = store.sessions[0].tree.allPanes[0]
        let target = pane.addTab(command: "make watch")
        target.startWrappedCommand()
        try target.reportWrappedExit("0")
        #expect(!target.commandRun.phase.isRunning)

        store.requestCloseTab(id: target.id)

        #expect(!pane.tabs.contains { $0.id == target.id })
        #expect(store.pendingCloseRequest == nil)
    }

    /// The default ⌘W reaches the app-wide key monitor, not the menu item,
    /// so the shortcut action itself must take the confirm-routed close.
    @Test func closeTabShortcutOnARunningCommandTabAsksForConfirmation() {
        let store = AppStateStore()
        let window = store.windows[0]
        let pane = store.sessions[0].tree.allPanes[0]
        let target = pane.addTab(command: "make watch")
        target.startWrappedCommand()
        pane.activeTabID = target.id
        #expect(target.commandRun.phase.isRunning)
        #expect(store.pendingCloseRequest == nil)

        BattyShortcuts.perform(.closeTab, in: window, appStore: store)

        #expect(pane.tabs.contains { $0.id == target.id })
        guard case .singleTab(let tabID) = store.pendingCloseRequest?.kind else {
            Issue.record("expected the closeTab shortcut to raise a .singleTab pending close request")
            return
        }
        #expect(tabID == target.id)
    }

    @Test func closeTabShortcutOnAnIdleShellTabClosesImmediately() {
        let store = AppStateStore()
        let window = store.windows[0]
        let pane = store.sessions[0].tree.allPanes[0]
        let target = pane.addTab()
        pane.activeTabID = target.id
        #expect(pane.tabs.count == 2)

        BattyShortcuts.perform(.closeTab, in: window, appStore: store)

        #expect(!pane.tabs.contains { $0.id == target.id })
        #expect(store.pendingCloseRequest == nil)
    }

    // MARK: - Programs typed into the shell

    private let testDefaults = TestDefaults()

    /// A Session whose first Tab stays idle, with `tabs` after it.
    private func store(with tabs: [TabRuntime]) -> AppStateStore {
        let idle = TabRuntime(hostBridgeFactory: .disabled)
        let session = SessionRuntime(title: "Target", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [idle] + tabs))))
        let store = AppStateStore(sessions: [session], preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { false }
        store.addSession(title: "Other")
        return store
    }

    @Test func aTypedProgramAsksAndNamesItself() throws {
        let tab = TypedProgram.tab(program: "vim")
        tab.titleOverride = "notes"
        let store = store(with: [tab])
        store.requestCloseTab(id: tab.id)
        #expect(store.sessions[0].tree.allPanes[0].tabs.contains { $0 === tab })
        let request = try #require(store.pendingCloseRequest)
        #expect(request.kind == .singleTab(tabID: tab.id))
        #expect(request.title == "Close “notes”?")
        #expect(request.message == "“vim” is still running. Closing the Tab ends it.")
        #expect(request.confirmTitle == "End Terminal")
        store.requestCloseTab(id: tab.id)
        #expect(store.pendingCloseRequest?.id == request.id, "a second ⌘W put a new question in place of the first")
        store.windows[0].cancelPendingClose()
        #expect(store.sessions[0].tree.allPanes[0].tabs.contains { $0 === tab })
        store.requestCloseTab(id: tab.id)
        store.windows[0].confirmPendingClose()
        #expect(!store.sessions[0].tree.allPanes[0].tabs.contains { $0 === tab })
    }

    @Test func aTrackedCommandIsNamed() throws {
        let store = AppStateStore()
        let target = store.sessions[0].tree.allPanes[0].addTab(command: "make watch")
        target.startWrappedCommand()
        store.requestCloseTab(id: target.id)
        #expect(store.pendingCloseRequest?.message == "“make watch” is still running. Closing the Tab ends it.")
    }

    @Test func unknownAsks() throws {
        let tab = TypedProgram.tab(program: "vim")
        TypedProgram.table(of: tab).records[FakeProcessTable.jobLeader] = nil
        let store = store(with: [tab])
        store.requestCloseTab(id: tab.id)
        #expect(store.sessions[0].tree.allPanes[0].tabs.contains { $0 === tab })
        #expect(store.pendingCloseRequest?.message == "Batty couldn't tell whether something is running. Closing the Tab ends it.")
        store.windows[0].cancelPendingClose()
        store.windows[0].requestRemoveSession(id: store.sessions[0].id, endsRemote: true)
        #expect(store.pendingCloseRequest?.message == "1 terminal may still be running a program. Closing ends it.")
        store.windows[0].cancelPendingClose()
        let pane = store.sessions[0].tree.allPanes[0]
        store.requestCloseOtherTabs(paneID: pane.id, keepingTabID: pane.tabs[0].id)
        #expect(store.pendingCloseRequest?.message == "1 terminal may still be running a program. Closing ends it.")
    }

    @Test func aShellAtItsPromptClosesAtOnce() {
        let tab = TypedProgram.tab(program: nil)
        let store = store(with: [tab])
        store.requestCloseTab(id: tab.id)
        #expect(store.pendingCloseRequest == nil)
        #expect(!store.sessions[0].tree.allPanes[0].tabs.contains { $0 === tab })
    }

    @Test func closeOtherTabsCountsTypedPrograms() {
        let busy = TypedProgram.tab(program: "vim")
        let store = store(with: [busy, TypedProgram.tab(program: nil)])
        let pane = store.sessions[0].tree.allPanes[0]
        store.requestCloseOtherTabs(paneID: pane.id, keepingTabID: pane.tabs[0].id)
        #expect(pane.tabs.count == 3)
        #expect(store.pendingCloseRequest?.message == "1 terminal is still running a program. Closing ends it.")
        store.windows[0].cancelPendingClose()
        TypedProgram.table(of: busy).setForeground(FakeProcessTable.shell)
        store.requestCloseOtherTabs(paneID: pane.id, keepingTabID: pane.tabs[0].id)
        #expect(store.pendingCloseRequest == nil && pane.tabs.count == 1)
    }

    @Test func closeSessionCountsTypedPrograms() {
        let busy = [TypedProgram.tab(program: "vim"), TypedProgram.tab(program: "make")]
        let store = store(with: busy)
        let id = store.sessions[0].id
        store.windows[0].requestRemoveSession(id: id, endsRemote: true)
        #expect(store.pendingCloseRequest?.kind == .session(sessionID: id))
        #expect(store.pendingCloseRequest?.message == "2 terminals are still running programs. Closing ends them.")
        store.windows[0].cancelPendingClose()
        for tab in busy { TypedProgram.table(of: tab).setForeground(FakeProcessTable.shell) }
        store.windows[0].requestRemoveSession(id: id, endsRemote: true)
        #expect(store.pendingCloseRequest == nil && !store.sessions.contains { $0.id == id })
    }

    @Test func aRemoteTabIsNeverSaidToEnd() {
        let spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "mini"), request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
        let tab = TabRuntime(remote: spec)
        tab.needsConfirmCloseOverride = true
        let store = store(with: [tab])
        store.requestCloseTab(id: tab.id)
        #expect(store.pendingCloseRequest == nil)
        #expect(!store.sessions[0].tree.allPanes[0].tabs.contains { $0 === tab })
    }

    @Test func aQuestionGoesWithItsTab() {
        let tab = TypedProgram.tab(program: "vim")
        let other = TypedProgram.tab(program: "make")
        let store = store(with: [tab, other])
        let pane = store.sessions[0].tree.allPanes[0]
        store.requestCloseTab(id: tab.id)
        store.closeTab(id: other.id)
        #expect(store.pendingCloseRequest != nil, "another Tab's end answered the question")
        store.closeTab(id: tab.id)
        #expect(store.pendingCloseRequest == nil)

        pane.tabs[0].needsConfirmCloseOverride = true
        let session = store.sessions[0].id
        store.windows[0].requestRemoveSession(id: session, endsRemote: true)
        #expect(store.pendingCloseRequest != nil)
        #expect(store.closePane(id: pane.id, force: true) == .closed)
        #expect(store.pendingCloseRequest == nil)
    }

    @Test func aQuestionAboutOtherTabsGoesWithThem() {
        let tab = TypedProgram.tab(program: "vim")
        let store = store(with: [tab])
        let pane = store.sessions[0].tree.allPanes[0]
        store.requestCloseOtherTabs(paneID: pane.id, keepingTabID: pane.tabs[0].id)
        #expect(store.pendingCloseRequest != nil)
        store.closeTab(id: tab.id)
        #expect(store.pendingCloseRequest == nil)
    }

    @Test func returnEndsNothing() throws {
        let request = try #require(PendingCloseRequest.closing(tabID: UUID(), title: "notes", activity: .running(program: "vim")))
        let placements = CloseQuestionSheet(request: request, onConfirm: {}, onCancel: {}).buttons.placements
        #expect(placements == [.init(slot: .cancel, key: .cancelAction), .init(slot: .confirm, key: .none)])
    }
}
