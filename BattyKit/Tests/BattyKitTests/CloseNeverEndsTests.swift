// CloseNeverEndsTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import SwiftUI
import Testing

/// The safety guards of #1331: no path but the user's own ⌘W, click or menu
/// choice ends a remote terminal. Each path here runs on one that is the
/// user's alone and idle, so only the path keeps it alive.
@MainActor
struct CloseNeverEndsTests {
    private typealias Fixture = RemoteCloseFixture

    enum Path: String, CaseIterable, CustomTestStringConvertible {
        case closeTab, closeTabUnrecorded, closeOtherTabs, removeSession, bridgeClose, bridgeDetach
        case windowCloses
        case cliTab, cliTabForce, cliPane, cliPaneForce, cliSession, cliSessionForce
        case disconnectKey, disconnectMenu, disconnectTabMenu, disconnectPalette, disconnectList
        case shellExits, closeWithoutHandler, closeOthersWithoutHandler, closeSessionWithoutHandler
        case detachProject, detachProjectThatEnded
        var testDescription: String { rawValue }
    }

    private func take(_ path: Path, _ f: Fixture, _ tab: TabRuntime) async throws {
        let pane = f.base.firstPane
        let session = f.window.sessions[0]
        switch path {
        case .closeTab: f.store.closeTab(id: tab.id)
        case .closeTabUnrecorded: f.store.closeTabUnrecorded(id: tab.id)
        case .closeOtherTabs: f.window.closeOtherTabs(in: pane, keeping: pane.tabs[0].id)
        case .removeSession: f.window.removeSession(id: session.id)
        case .bridgeClose: tab.remoteBridge?.close()
        case .bridgeDetach: tab.remoteBridge?.detach()
        case .windowCloses: f.window.tearDownForWindowClose()
        case .cliTab, .cliTabForce: _ = f.store.closeTabForXPC(id: tab.id, force: path == .cliTabForce)
        case .cliPane, .cliPaneForce:
            session.tree.splitFocusedPane(direction: .horizontal)
            _ = f.store.paneCloseForXPC(id: pane.id, force: path == .cliPaneForce)
        case .cliSession, .cliSessionForce:
            f.window.addSession()
            _ = f.store.sessionCloseForXPC(id: session.id, force: path == .cliSessionForce)
        case .disconnectKey: BattyShortcuts.perform(.disconnectRemoteTab, in: f.window, appStore: f.store)
        case .disconnectMenu: #expect(f.store.disconnectRemoteTab(in: f.window))
        case .disconnectTabMenu: #expect(f.store.disconnectTab(id: tab.id))
        case .disconnectPalette:
            var view = CommandPaletteView(isPresented: .constant(true), store: f.store)
            view.remoteMenuState = { f.store.remoteMenuState() }
            try #require(view.allCommands.first { $0.id == "remote.disconnect" }).action()
        case .disconnectList:
            let row = RemoteTerminalListModel.row(
                Fixture.terminal(), server: Fixture.server, access: RemoteServerAccess(server: nil, device: Fixture.device, clientName: "batty"),
                open: [OpenRemoteTab(pin: "aa11", terminalID: "t1", tabID: tab.id, isController: true)], now: .distantPast)
            await RemoteTerminalListModel.live(store: f.store, window: f.window).perform(.disconnect, row: row, server: Fixture.server)
        case .shellExits:
            f.stream?.events(.frame(.exited(code: 0, runtimeMilliseconds: 1)))
            let onClose = try #require(tab.terminal.onClose)
            onClose(false)
        case .closeWithoutHandler:
            f.window.remoteCloseHandler = nil
            f.window.requestCloseTab(id: tab.id)
        case .closeOthersWithoutHandler:
            f.window.closeSeveralHandler = nil
            f.window.requestCloseOtherTabs(paneID: pane.id, keepingTabID: pane.tabs[0].id)
        case .closeSessionWithoutHandler:
            f.window.closeSeveralHandler = nil
            f.window.requestRemoveSession(id: session.id, endsRemote: true)
        case .detachProject:
            f.window.detachesProject = { _ in true }
            f.store.detachProject(sessionID: session.id)
        case .detachProjectThatEnded:
            try #require(!f.store.canDetach(session), "so it is an ordinary close")
            f.store.detachProject(sessionID: session.id)
        }
    }

    @Test(arguments: Path.allCases)
    func thePathEndsNothing(_ path: Path) async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let bridge = tab.remoteBridge
        try await take(path, f, tab)
        if ![.bridgeClose, .bridgeDetach, .windowCloses].contains(path) { #expect(!f.has(tab), "it closed") }
        f.expectNoEnd(tab, bridge)
        #expect(f.data.subscribes.isEmpty, "nor is a close under way")
    }

    /// The recorder sees each way that does end it.
    @Test(arguments: ["key", "menu", "button", "palette", "question", "end", "others", "session"])
    func theUsersOwnCloseEndsIt(_ way: String) async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let bridge = tab.remoteBridge
        f.endsWhenAsked()
        switch way {
        case "key": BattyShortcuts.perform(.closeTab, in: f.window, appStore: f.store)
        case "menu": f.window.requestCloseFocusedTab()
        case "button": f.store.requestCloseTab(id: tab.id)
        case "palette": CommandPaletteView(isPresented: .constant(true), store: f.store).dispatch(.closeTab)
        case "others":
            await f.closeOthers()
        case "session":
            await f.closeSession()
        case "question":
            f.runs("vim")
            await f.close(tab)
            f.window.confirmPendingClose()
        default:
            f.channel.reply { call in
                if case .terminals = call { return .success(.terminals([Fixture.terminal()])) }
                return .success(.done)
            }
            await f.store.requestEndRemoteTerminal(tabID: tab.id)?.value
        }
        await f.store.remoteClosesInFlight[tab.id]?.task?.value
        #expect(f.ends == 1)
        #expect(bridge?.serverEnd != nil)
    }

    enum Interruption: String, CaseIterable, CustomTestStringConvertible {
        case quit, windowCloses, connectionLost, unreachable, silent, gateCloses, unpaired, tabCloses, secondTab, controlMoves, anotherTerminal
        var testDescription: String { rawValue }
    }

    private func interrupt(_ how: Interruption, _ f: Fixture, _ tab: TabRuntime) throws {
        switch how {
        case .quit: f.store.isQuitting = { true }
        case .windowCloses: f.window.tearDownForWindowClose()
        case .connectionLost: tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .reconnecting(attempt: 1)))
        case .unreachable: tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .unreachable))
        case .silent: tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller), isSilent: true))
        case .controlMoves: tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
        case .anotherTerminal: tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t2", connection: .live(.controller)))
        case .gateCloses: f.base.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        case .unpaired: f.store.remoteServerDirectory.replace(with: [])
        case .tabCloses: f.store.closeTab(id: tab.id)
        case .secondTab:
            let spec = RemoteTabSpec(server: Fixture.server, request: .attach(terminalID: "t1", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
            _ = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.base.firstPane.id))
        }
    }

    /// The server's answer comes after it.
    @Test(arguments: Interruption.allCases)
    func aCheckThatIsInterruptedEndsNothing(_ how: Interruption) async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let bridge = tab.remoteBridge
        let gate = f.calls.gate("terminals")
        f.window.requestCloseTab(id: tab.id)
        let run = try #require(f.store.remoteClosesInFlight[tab.id])
        try interrupt(how, f, tab)
        gate.put(.success(.terminals([Fixture.terminal()])))
        await run.task?.value
        #expect(f.window.pendingCloseRequest == nil)
        f.expectNoEnd(tab, bridge)
    }

    /// The user still clicks End Terminal then.
    @Test(arguments: Interruption.allCases)
    func aQuestionThatIsInterruptedEndsNothing(_ how: Interruption) async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let bridge = tab.remoteBridge
        f.runs("vim")
        await f.close(tab)
        try #require(f.window.pendingCloseRequest != nil)
        try interrupt(how, f, tab)
        #expect((f.window.pendingCloseRequest == nil) == [.tabCloses, .windowCloses].contains(how), "the question goes with its Tab")
        f.window.confirmPendingClose()
        await f.store.remoteClosesInFlight[tab.id]?.task?.value
        f.expectNoEnd(tab, bridge)
    }

    enum Several: CaseIterable { case others, session }

    private func close(_ several: Several, _ f: Fixture) {
        switch several {
        case .others: f.window.requestCloseOtherTabs(paneID: f.base.firstPane.id, keepingTabID: f.keptID)
        case .session: f.window.requestRemoveSession(id: f.window.sessions[0].id, endsRemote: true)
        }
    }

    /// The same for Close Other Tabs and the close of a Session.
    @Test(arguments: Several.allCases, Interruption.allCases)
    func aCheckOfSeveralThatIsInterruptedEndsNothing(_ several: Several, _ how: Interruption) async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let bridge = tab.remoteBridge
        let gate = f.calls.gate("terminals")
        close(several, f)
        try #require(f.window.closesSeveral.count == 1 && tab.remote?.isClosing == true)
        try interrupt(how, f, tab)
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.settle()
        #expect(f.window.pendingCloseRequest == nil)
        if [.quit, .windowCloses, .gateCloses, .unpaired].contains(how) { #expect(f.has(tab), "all is dropped") }
        f.expectNoEnd(tab, bridge)
        f.expectNoneEnded([bridge])
    }

    /// The user still answers then, in both ways.
    @Test(arguments: Several.allCases, Interruption.allCases)
    func aQuestionAboutSeveralThatIsInterruptedEndsNothing(_ several: Several, _ how: Interruption) async throws {
        for keeps in [true, false] {
            let f = Fixture()
            defer { f.tearDown() }
            let tab = try await f.openAlone()
            let bridge = tab.remoteBridge
            f.runs("vim")
            close(several, f)
            await f.settle()
            try #require(f.window.pendingCloseRequest?.canKeepRunning == true)
            // Idle now, so that only what happened keeps it.
            f.runs("zsh", "-zsh")
            try interrupt(how, f, tab)
            if keeps { f.window.keepRunningPendingClose() } else { f.window.confirmPendingClose() }
            await f.settle()
            f.expectNoEnd(tab, bridge)
            f.expectNoneEnded([bridge])
        }
    }

    @Test(arguments: Several.allCases)
    func noButtonButEndAllEndsSeveral(_ several: Several) async throws {
        for button in [DialogButtonRowLayout.Key.cancelAction, .defaultAction] {
            let f = Fixture()
            defer { f.tearDown() }
            let tab = try await f.openAlone()
            let bridge = tab.remoteBridge
            f.runs("vim")
            close(several, f)
            await f.settle()
            let question = try #require(f.window.pendingCloseRequest)
            let sheet = CloseQuestionSheet(request: question, onConfirm: {}, onCancel: {})
            #expect(sheet.buttons.placements == [
                .init(slot: .alternative, key: .defaultAction), .init(slot: .cancel, key: .cancelAction), .init(slot: .confirm, key: .none),
            ], "Return keeps it running, Esc changes nothing")
            if button == .cancelAction { f.window.cancelPendingClose() } else { f.window.keepRunningPendingClose() }
            f.window.cancelPendingClose()
            await f.settle()
            #expect(f.has(tab) == (button == .cancelAction))
            f.expectNoneEnded([bridge])
        }
    }

    @Test func noButtonButEndTerminalEndsIt() async throws {
        for button in [DialogButtonRowLayout.Key.cancelAction, .defaultAction] {
            let f = Fixture()
            defer { f.tearDown() }
            let tab = try await f.openAlone()
            let bridge = tab.remoteBridge
            f.runs("vim")
            await f.close(tab)
            let question = try #require(f.window.pendingCloseRequest)
            let window = f.window
            let sheet = CloseQuestionSheet(request: question, onConfirm: { window.confirmPendingClose() }, onCancel: { window.cancelPendingClose() },
                                           onKeepRunning: { window.keepRunningPendingClose() })
            #expect(sheet.buttons.placements == [
                .init(slot: .alternative, key: .defaultAction), .init(slot: .cancel, key: .cancelAction), .init(slot: .confirm, key: .none),
            ], "Return keeps it running, Esc changes nothing")
            if button == .cancelAction { window.cancelPendingClose() } else { window.keepRunningPendingClose() }
            // What the sheet's dismissal does afterwards.
            window.cancelPendingClose()
            #expect(f.has(tab) == (button == .cancelAction))
            #expect(tab.remote?.isClosing == false)
            f.expectNoEnd(tab, bridge)
        }
    }

    /// Cancel and Esc in the question of End Remote Terminal…, and Return, which has no button there.
    @Test func noButtonButEndRemoteTerminalEndsItThere() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.answersEnd()
        f.runs("vim")
        await f.store.requestEndRemoteTerminal(tabID: tab.id)?.value
        let question = try #require(f.window.pendingRemoteEnd)
        #expect(EndRemoteTerminalSheet(request: question, onConfirm: {}, onCancel: {}).buttons.placements == [
            .init(slot: .cancel, key: .cancelAction), .init(slot: .confirm, key: .none),
        ])
        f.window.cancelPendingRemoteEnd()
        f.window.confirmPendingRemoteEnd()
        #expect(f.has(tab) && f.window.pendingRemoteEnd == nil)
        f.expectNoEnd(tab, tab.remoteBridge)
    }

    /// Batty quits while End Remote Terminal… looks, or while it asks.
    @Test(arguments: [false, true])
    func aQuitDuringEndRemoteTerminalEndsNothing(asks: Bool) async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.answersEnd()
        if asks { f.runs("vim") }
        let answer = f.data.onSubscribe
        f.data.onSubscribe = { subscription in
            if !asks { f.store.isQuitting = { true } }
            answer?(subscription)
        }
        await f.store.requestEndRemoteTerminal(tabID: tab.id)?.value
        #expect((f.window.pendingRemoteEnd != nil) == asks)
        f.store.isQuitting = { true }
        f.window.confirmPendingRemoteEnd()
        await f.store.remoteEndsInFlight[tab.id]?.task.value
        #expect(!f.data.subscribes.isEmpty)
        f.expectNoEnd(tab, tab.remoteBridge)
    }

    /// Each differs from the user's own terminal in one thing, and the server says so only after the key.
    @Test func whatIsntTheirsAloneDisconnects() async throws {
        let changes: [(String, (inout TerminalInfo) -> Void)] = [
            ("made by another Mac", { $0.creator = .device(name: "Joe", keyHash: "dd44") }),
            ("made by another program", { $0.client = "belfry" }),
            ("made by a program in a terminal", { $0.parent = "t0" }),
            ("an agent's", { $0.purpose = .agent }),
            ("watched", { $0.observerCount = 2 }),
            ("controlled by nobody", { ($0.controller, $0.controlledBy, $0.controllerStream) = (nil, nil, nil) }),
            ("controlled by another Mac", { $0.controlledBy = .device(name: "Joe", keyHash: "dd44") }),
            ("controlled by another program", { $0.controllerStream = "11111111-1111-1111-1111-111111111111" }),
            ("in a running Project", { $0.labels = [ProjectRuns.runLabel: "r1"] }),
        ]
        for (name, change) in changes {
            let f = Fixture()
            defer { f.tearDown() }
            let tab = try await f.openAlone()
            let bridge = tab.remoteBridge
            f.lists([Fixture.terminal(change)])
            await f.close(tab)
            #expect(!f.has(tab) && f.window.pendingCloseRequest == nil, "\(name)")
            #expect(f.ends == 0 && bridge?.serverEnd == nil, "\(name)")
        }
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let bridge = tab.remoteBridge
        f.calls.answer("device", with: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: "abc", permissions: []))))
        await f.close(tab)
        #expect(!f.has(tab), "this Mac may not end it")
        f.expectNoEnd(tab, bridge)
    }

    /// Tabs come back after a relaunch, or don't.
    @Test func aRestoredTabEndsNothing() async throws {
        for listed in [[Fixture.terminal()], []] {
            let f = Fixture()
            defer { f.tearDown() }
            f.channel.reply { call in
                if case .terminals = call { return .success(.terminals(listed)) }
                return .success(.done)
            }
            let spec = RemoteTabSpec(server: Fixture.server, request: .restore(terminalID: "t1", savedRole: .controller), channel: f.channel, clock: f.tabClock)
            let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.base.firstPane.id))
            let bridge = try #require(tab.remoteBridge)
            #expect(f.store.closeEffect(of: tab) == .disconnects, "not connected yet")
            bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
            await bridge.pendingAttach?.value
            f.window.requestCloseTab(id: tab.id)
            #expect(!f.has(tab))
            f.expectNoEnd(tab, bridge)
        }
    }
}
