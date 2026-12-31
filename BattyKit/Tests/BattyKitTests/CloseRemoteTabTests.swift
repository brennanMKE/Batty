// CloseRemoteTabTests.swift

import AppKit
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// ⌘W on a remote Tab whose terminal is the user's alone (#1331).
@MainActor
struct CloseRemoteTabTests {
    private typealias Fixture = RemoteCloseFixture

    private func notice(_ tab: TabRuntime) -> String { tab.remote?.notice ?? "" }

    @Test func anIdleTerminalEndsAndThenTheTabCloses() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.window.requestCloseTab(id: tab.id)
        #expect(f.has(tab) && tab.remote?.isClosing == true)
        let chip = try #require(tab.remote?.chipIndicator(title: "zsh", closeEffect: .ends))
        #expect(chip.dimmed && chip.titleDimmed && chip.help == "Closing…" && chip.closeHelp == nil)
        let run = try #require(f.store.remoteClosesInFlight[tab.id])
        guard await f.channel.calls.next(where: RemoteFinishing.isTerminate) != nil else { Issue.record("no end was sent"); return }
        #expect(f.has(tab), "the Tab waits for the end")
        f.stream?.events(.frame(.exited(code: 0, runtimeMilliseconds: 1)))
        await run.task?.value
        #expect(!f.has(tab))
        #expect(f.window.pendingCloseRequest == nil)
        #expect(f.store.lastClosedRemoteTab == nil)
        #expect(f.store.remoteClosesInFlight.isEmpty)
        #expect(f.data.subscriptions.allSatisfy { $0.cancelCount == 1 } && f.data.subscriptions.count == 1)
    }

    /// One that only listened stays on "Ended" by itself.
    @Test func aRestoredTabThatWasNeverShownClosesToo() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        f.channel.reply(RemoteTerminalBridgeFixtures.serving([Fixture.terminal { ($0.controller, $0.controlledBy, $0.controllerStream) = (nil, nil, nil) }],
                                                          capabilities: RemoteTerminalBridgeFixtures.offered))
        let spec = RemoteTabSpec(server: Fixture.server, request: .restore(terminalID: "t1", savedRole: .controller), channel: f.channel, clock: f.tabClock)
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: f.base.firstPane.id))
        let bridge = try #require(tab.remoteBridge)
        bridge.listen { _ in }
        let stream = try #require(await f.channel.opens.next())
        await bridge.pendingAttach?.value
        #expect(stream.role == .controller)
        stream.replay("$ ")
        try #require(bridge.currentConnection == .live(.controller))
        tab.remote?.apply(bridge.snapshot)
        f.lists([Fixture.terminal()])
        await f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
        try #require(f.store.closeEffect(of: tab) == .ends)
        f.channel.reply { call in
            if RemoteFinishing.isTerminate(call) { stream.events(.frame(.exited(code: 0, runtimeMilliseconds: 1))) }
            return .success(.done)
        }
        await f.close(tab)
        #expect(f.ends == 1)
        #expect(!f.has(tab))
    }

    @Test func aRunningProgramAsks() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.runs("vim", "vim notes")
        await f.close(tab)
        let question = try #require(f.window.pendingCloseRequest)
        #expect(question.kind == .remoteTab(tabID: tab.id))
        #expect(question.message == "“vim” is still running on gordon.")
        #expect(question.confirmTitle == "End Terminal" && question.canKeepRunning)
        #expect(f.has(tab) && tab.remote?.isClosing == false)
        f.expectNoEnd(tab, tab.remoteBridge)
        await f.close(tab)
        #expect(f.window.pendingCloseRequest == question, "a second close changes nothing")
        #expect(f.data.subscriptions.count == 1)
    }

    @Test func noAnswerWithinTheLimitAsks() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.data.onSubscribe = nil
        f.window.requestCloseTab(id: tab.id)
        let run = try #require(f.store.remoteClosesInFlight[tab.id])
        guard let limit = await f.clock.next(.seconds(2)) else { Issue.record("no limit"); return }
        #expect(f.window.pendingCloseRequest == nil)
        limit.end()
        await run.task?.value
        #expect(f.window.pendingCloseRequest?.message == "Batty couldn't check what is running on gordon.")
        #expect(f.data.subscriptions.allSatisfy { $0.cancelCount == 1 })
        f.expectNoEnd(tab, tab.remoteBridge)
    }

    /// Neither call may be answered from what was known before.
    @Test(arguments: ["terminals", "device"])
    func aFailedCallAsks(kind: String) async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.calls.answer(kind, with: .failure(Fixture.unreachable))
        await f.close(tab)
        #expect(f.window.pendingCloseRequest?.message == "Batty couldn't check what is running on gordon.")
        #expect(f.has(tab))
        f.expectNoEnd(tab, tab.remoteBridge)
    }

    @Test func aLateAnswerDoesNothing() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let gate = f.calls.gate("terminals")
        f.window.requestCloseTab(id: tab.id)
        let run = try #require(f.store.remoteClosesInFlight[tab.id])
        guard let limit = await f.clock.next(.seconds(2)) else { Issue.record("no limit"); return }
        limit.end()
        await run.task?.value
        let question = try #require(f.window.pendingCloseRequest)
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.store.remoteTerminalRegistry.eventTask?.value
        #expect(f.window.pendingCloseRequest == question)
        f.expectNoEnd(tab, tab.remoteBridge)
    }

    @Test func somebodyElseMeanwhileOnlyDisconnects() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let bridge = tab.remoteBridge
        f.data.onSubscribe = nil
        f.lists([Fixture.terminal { $0.observerCount = 1 }])
        await f.close(tab)
        #expect(!f.has(tab), "without waiting for the process")
        #expect(f.window.pendingCloseRequest == nil)
        #expect(f.store.lastClosedRemoteTab?.terminalID == "t1")
        f.expectNoEnd(tab, bridge)
    }

    @Test func anItemThatSaidDisconnectAsksTheServerNothing() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.open(listed: Fixture.terminal { $0.observerCount = 1 })
        let bridge = tab.remoteBridge
        #expect(f.window.closeTitle(of: tab) == "Disconnect")
        f.lists([Fixture.terminal()])
        f.window.requestCloseTab(id: tab.id)
        #expect(!f.has(tab), "at once")
        #expect(f.data.subscribes.isEmpty)
        f.expectNoEnd(tab, bridge)
    }

    /// The menu was opened before the list said that the terminal is the user's alone.
    @Test(arguments: [true, false])
    func anOpenMenuThatSaidDisconnectOnlyDisconnects(menuBar: Bool) async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let menus = MenuBarFixture()
        defer { menus.tearDown() }
        let tab = try await f.open(listed: Fixture.terminal { $0.observerCount = 1 })
        let bridge = tab.remoteBridge
        let (said, title) = (f.store.closeEffect(of: tab), f.window.closeFocusedItemTitle)
        try #require(said == .disconnects && title == "Disconnect")
        f.lists([Fixture.terminal()])
        await f.store.remoteTerminalRegistry.refresh(pins: [Fixture.server.pin])
        try #require(f.store.closeEffect(of: tab) == .ends)
        if menuBar {
            BattyCommands(model: menus.model, store: f.store).closeFocusedTab(shownFor: tab.id, title: title, in: f.window, event: nil)
        } else {
            f.store.closeTab(id: tab.id, asShown: said)
        }
        #expect(!f.has(tab), "at once")
        #expect(f.data.subscribes.isEmpty)
        f.expectNoEnd(tab, bridge)
    }

    @Test func anEndIsOnlyForTheTerminalThatWasChecked() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let bridge = try #require(tab.remoteBridge)
        guard case .failure = await bridge.endOnServer(only: "t2").value else { Issue.record("it was sent"); return }
        #expect(!bridge.isEndAsked)
        f.expectNoEnd(tab, bridge)
    }

    @Test func typingAfterTheKeyAsks() async throws {
        for typed in [true, false] {
            let f = Fixture()
            defer { f.tearDown() }
            let tab = try await f.openAlone()
            let gate = f.calls.gate("terminals")
            f.window.requestCloseTab(id: tab.id)
            let run = try #require(f.store.remoteClosesInFlight[tab.id])
            if typed {
                f.store.noteRemoteInput(tabID: tab.id)
            } else {
                tab.remoteBridge?.handleWrite(Data("make\r".utf8))
            }
            gate.put(.success(.terminals([Fixture.terminal()])))
            if typed {
                guard let wait = await f.clock.next(.seconds(1)) else { Issue.record("no wait"); return }
                wait.end()
            }
            await run.task?.value
            #expect(f.window.pendingCloseRequest?.message == "Batty couldn't check what is running on gordon.")
            f.expectNoEnd(tab, tab.remoteBridge)
        }
    }

    @Test func typingJustBeforeTheKeyDelaysTheLook() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.store.noteRemoteInput(tabID: tab.id)
        await f.tabClock.advance(by: .milliseconds(250))
        f.window.requestCloseTab(id: tab.id)
        let run = try #require(f.store.remoteClosesInFlight[tab.id])
        guard let wait = await f.clock.next(.milliseconds(750)) else { Issue.record("no wait"); return }
        #expect(f.data.subscribes.isEmpty)
        f.runs("make")
        wait.end()
        await run.task?.value
        #expect(f.window.pendingCloseRequest?.message == "“make” is still running on gordon.")

        f.window.cancelPendingClose()
        await f.tabClock.advance(by: .seconds(1))
        f.runs("vim")
        await f.close(tab)
        #expect(f.window.pendingCloseRequest?.message == "“vim” is still running on gordon.", "a while after the last key it looks at once")
    }

    @Test func aSecondCloseDoesNothing() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let tabs = f.base.firstPane.tabs.count
        let gate = f.calls.gate("terminals")
        f.window.requestCloseFocusedTab()
        let run = try #require(f.store.remoteClosesInFlight[tab.id])
        f.window.requestCloseFocusedTab()
        #expect(f.store.remoteClosesInFlight[tab.id] === run)
        #expect(f.base.firstPane.tabs.count == tabs)
        f.endsWhenAsked()
        gate.put(.success(.terminals([Fixture.terminal()])))
        await run.task?.value
        #expect(f.ends == 1)
        #expect(f.base.firstPane.tabs.count == tabs - 1)
    }

    @Test func aHeldKeyCountsOnce() async throws {
        func key(isRepeat: Bool) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 101, windowNumber: 0, context: nil,
                                          characters: "w", charactersIgnoringModifiers: "w", isARepeat: isRepeat, keyCode: 13))
        }
        for action in [ShortcutAction.closeTab, .disconnectRemoteTab] {
            #expect(BattyShortcuts.isDropped(action, try key(isRepeat: true)))
            #expect(!BattyShortcuts.isDropped(action, try key(isRepeat: false)))
            #expect(!BattyShortcuts.isDropped(action, nil))
        }
        #expect(!BattyShortcuts.isDropped(.newTab, try key(isRepeat: true)))

        let f = MenuBarFixture()
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let pane = f.remote.firstPane
        pane.addTab()
        let tabs = pane.tabs.count
        let shown = pane.activeTabID
        commands.closeFocusedTab(shownFor: shown, in: f.window, event: try key(isRepeat: true))
        #expect(pane.tabs.count == tabs)
        commands.closeFocusedTab(shownFor: shown, in: f.window, event: try key(isRepeat: false))
        #expect(pane.tabs.count == tabs - 1)
    }

    @Test func disconnectDropsTheCheck() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let bridge = tab.remoteBridge
        let gate = f.calls.gate("terminals")
        f.window.requestCloseTab(id: tab.id)
        let run = try #require(f.store.remoteClosesInFlight[tab.id])
        #expect(f.store.disconnectTab(id: tab.id))
        #expect(!f.has(tab))
        gate.put(.success(.terminals([Fixture.terminal()])))
        await run.task?.value
        #expect(f.store.lastClosedRemoteTab?.terminalID == "t1")
        f.expectNoEnd(tab, bridge)
    }

    @Test func aFailedEndKeepsTheTabAndSaysWhy() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.channel.reply { RemoteFinishing.isTerminate($0) ? .failure(.belfry(.http(status: 500, message: "test"))) : .success(.done) }
        await f.close(tab)
        #expect(f.ends == 1)
        #expect(f.has(tab) && tab.remote?.isClosing == false)
        #expect(notice(tab).contains("gordon"))
        #expect(f.window.pendingCloseRequest == nil)
        f.store.closeTab(id: tab.id)
        #expect(f.store.lastClosedRemoteTab?.terminalID == "t1", "it still runs")
    }

    @Test func anEndWithoutAnAnswerKeepsTheTab() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let slow = HeldEndChannel(f.channel)
        let tab = try await f.open { $0 = RemoteTabSpec(server: $0.server, request: $0.request, channel: slow, clock: f.tabClock) }
        try #require(f.store.closeEffect(of: tab) == .ends)
        f.window.requestCloseTab(id: tab.id)
        let run = try #require(f.store.remoteClosesInFlight[tab.id])
        guard let limit = await f.clock.next(.seconds(10)) else { Issue.record("no limit"); return }
        limit.end()
        await run.task?.value
        #expect(f.has(tab) && tab.remote?.isClosing == false)
        #expect(notice(tab) == "gordon didn’t answer. The terminal may still be running, or end in a moment.")
        slow.answer.put(true)
        _ = await tab.remoteBridge?.serverEnd?.value
    }

    @Test func noExitStillClosesTheTab() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.window.requestCloseTab(id: tab.id)
        let run = try #require(f.store.remoteClosesInFlight[tab.id])
        guard await f.clock.next(.seconds(10)) != nil, let limit = await f.clock.next(.seconds(2)) else { Issue.record("no limits"); return }
        #expect(f.has(tab))
        limit.end()
        await run.task?.value
        #expect(!f.has(tab))
        #expect(f.store.lastClosedRemoteTab == nil)
    }

    @Test func aTerminalThatIsGoneClosesTheTab() async throws {
        for listed in [[], [Fixture.terminal { $0.state = .exited(code: 0) }]] {
            let f = Fixture()
            defer { f.tearDown() }
            let tab = try await f.openAlone()
            let bridge = tab.remoteBridge
            f.lists(listed)
            await f.close(tab)
            #expect(!f.has(tab))
            #expect(f.store.lastClosedRemoteTab == nil)
            f.expectNoEnd(tab, bridge)
        }
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.channel.reply { RemoteFinishing.isTerminate($0) ? .failure(.belfry(.http(status: 404, message: "test"))) : .success(.done) }
        await f.close(tab)
        #expect(!f.has(tab), "gone when the end arrived")
        #expect(f.store.lastClosedRemoteTab == nil)
    }

    @Test func keepRunningIsRecordedAndAnEndIsNot() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let bridge = tab.remoteBridge
        f.runs("vim")
        await f.close(tab)
        f.window.keepRunningPendingClose()
        #expect(!f.has(tab) && f.window.pendingCloseRequest == nil)
        #expect(f.store.lastClosedRemoteTab?.terminalID == "t1")
        f.expectNoEnd(tab, bridge)

        let g = Fixture()
        defer { g.tearDown() }
        let ended = try await g.openAlone()
        g.runs("vim")
        g.endsWhenAsked()
        await g.close(ended)
        g.window.confirmPendingClose()
        await g.store.remoteClosesInFlight[ended.id]?.task?.value
        #expect(g.ends == 1 && !g.has(ended))
        #expect(g.data.subscriptions.count == 1, "the process isn't looked at again")
        #expect(g.store.lastClosedRemoteTab == nil)
    }

    @Test func endTerminalChecksAgain() async throws {
        for (listed, text) in [
            (Result<GatewayReply, GatewayCallError>.success(.terminals([Fixture.terminal { $0.observerCount = 1 }])), "The terminal wasn’t ended: something else on gordon uses it now."),
            (.failure(Fixture.unreachable), "The terminal wasn’t ended: Batty couldn’t check who uses it on gordon."),
        ] {
            let f = Fixture()
            defer { f.tearDown() }
            let tab = try await f.openAlone()
            f.runs("vim")
            await f.close(tab)
            f.calls.answer("terminals", with: listed)
            f.window.confirmPendingClose()
            await f.store.remoteClosesInFlight[tab.id]?.task?.value
            #expect(f.has(tab) && tab.remote?.isClosing == false)
            #expect(notice(tab) == text)
            f.expectNoEnd(tab, tab.remoteBridge)
        }
    }

    @Test func aNeededSignInIsAskedForAndNeverOpened() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let kit = SignInKit()
        f.store.accountSignIn = kit.store
        let tab = try await f.openAlone()
        f.store.remoteServerDirectory.noteAccount(pin: "aa11", FakeOIDCServer.account)
        await f.close(tab)
        #expect(f.window.pendingCloseRequest?.message == "Ending it needs a sign-in to gordon.")
        #expect(f.window.pendingCloseRequest?.confirmTitle == "Sign In and End…")
        #expect(kit.presenter.urls.isEmpty)
        f.expectNoEnd(tab, tab.remoteBridge)

        kit.presenter.cancels = true
        f.window.confirmPendingClose()
        await f.store.remoteClosesInFlight[tab.id]?.task?.value
        #expect(kit.presenter.urls.count == 1)
        #expect(f.has(tab) && tab.remote?.isClosing == false, "cancelled")
        f.expectNoEnd(tab, tab.remoteBridge)

        kit.presenter.cancels = false
        f.endsWhenAsked()
        await f.close(tab)
        f.window.confirmPendingClose()
        await f.store.remoteClosesInFlight[tab.id]?.task?.value
        #expect(f.ends == 1 && !f.has(tab))
    }

    /// The server can refuse the end for want of a sign-in that Batty knew nothing of.
    @Test func aRefusalForASignInAsks() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let needed = GatewayCallError.signInRequired(GatewaySignInNeeded(account: FakeOIDCServer.account, serverName: "gordon", recent: true, appUnavailable: false))
        f.channel.reply { RemoteFinishing.isTerminate($0) ? .failure(needed) : .success(.done) }
        await f.close(tab)
        #expect(f.window.pendingCloseRequest?.message == "Ending it needs a sign-in to gordon.")
        #expect(f.has(tab))
    }

    @Test func anotherSheetDropsTheClose() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.runs("vim")
        f.window.remoteSheet = .newTerminal(preselectedPin: nil, paneID: nil, folder: "")
        await f.close(tab)
        #expect(f.window.pendingCloseRequest == nil)
        #expect(f.has(tab) && tab.remote?.isClosing == false)
        f.expectNoEnd(tab, tab.remoteBridge)
    }

    @Test func theQuestionGoesWithItsTab() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        f.runs("vim")
        await f.close(tab)
        try #require(f.window.pendingCloseRequest != nil)
        f.store.closeTab(id: tab.id)
        #expect(f.window.pendingCloseRequest == nil)
    }
}

/// Never answers an end until told to.
private nonisolated final class HeldEndChannel: RemoteGatewayChannel {
    let answer = AsyncMailbox<Bool>()
    private let base: FakeRemoteChannel
    init(_ base: FakeRemoteChannel) { self.base = base }

    func offers(_ capability: String, pin: String) -> Bool { base.offers(capability, pin: pin) }
    func namesProgram(terminalID: String, pin: String) -> Bool { base.namesProgram(terminalID: terminalID, pin: pin) }
    func awaitConnected() async -> GatewayClient.Status { await base.awaitConnected() }
    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        base.openRemoteStream(target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: advertisement, events: events)
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let reply = try await base.call(call)
        if RemoteFinishing.isTerminate(call) { _ = await answer.next() }
        return reply
    }
}
