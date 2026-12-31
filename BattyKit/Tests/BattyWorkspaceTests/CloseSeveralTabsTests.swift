// CloseSeveralTabsTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Close Other Tabs and Close on a Session (#1331): each Tab follows the rule
/// of ⌘W, with at most one question.
@MainActor
struct CloseSeveralTabsTests {
    private typealias Fixture = RemoteCloseFixture

    private func notice(_ tab: TabRuntime) -> String? { tab.remote?.notice }

    @Test func idleOnesEndWithoutAQuestion() async throws {
        for session in [true, false] {
            let f = Fixture()
            defer { f.tearDown() }
            let tabs = [try await f.add("t1"), try await f.add("t2")]
            let local = f.addLocal(isBusy: false)
            let watched = try await f.add("t3") { $0.observerCount = 1 }
            if session { await f.closeSession() } else { await f.closeOthers() }
            #expect(f.window.pendingCloseRequest == nil)
            #expect(f.ended == ["t1", "t2"])
            #expect(!f.has(tabs[0]) && !f.has(tabs[1]) && !f.has(watched))
            #expect(!f.window.sessions.flatMap(\.tree.allPanes).flatMap(\.tabs).contains { $0 === local })
            #expect(f.window.sessions.isEmpty == session)
            #expect(f.store.remoteClosesInFlight.isEmpty && f.window.closesSeveral.isEmpty)
        }
    }

    @Test func nothingEndsBeforeTheAnswer() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        let local = f.addLocal(isBusy: false)
        let bridges = tabs.map(\.remoteBridge)
        f.programs["t2"] = "vim"
        f.window.requestRemoveSession(id: f.window.sessions[0].id, endsRemote: true)
        #expect(tabs.allSatisfy { $0.remote?.isClosing == true })
        await f.settle()
        let question = try #require(f.window.pendingCloseRequest)
        #expect(question.message == "1 terminal is still running a program." && question.canKeepRunning && question.confirmTitle == "End All")
        #expect(f.tabs.count == 4 && f.tabs.contains { $0 === local })
        #expect(tabs.allSatisfy { $0.remote?.isClosing == false })
        f.expectNoneEnded(bridges)
        await f.closeSession()
        #expect(f.window.pendingCloseRequest == question, "the same command changes nothing")
        f.window.requestCloseTab(id: tabs[0].id)
        f.window.requestCloseTab(id: local.id)
        #expect(f.window.pendingCloseRequest == question && f.tabs.count == 4, "nor does ⌘W on one of them")
        f.expectNoneEnded(bridges)
    }

    @Test func cancelEndsAndClosesNothing() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        let bridges = tabs.map(\.remoteBridge)
        _ = f.addLocal(isBusy: true)
        await f.closeSession()
        try #require(f.window.pendingCloseRequest != nil)
        f.window.cancelPendingClose()
        await f.settle()
        #expect(f.tabs.count == 4)
        f.expectNoneEnded(bridges)
    }

    @Test func endAllEndsWhatIsTheirsAlone() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        for id in ["t1", "t2"] { _ = try await f.add(id) }
        let agent = try await f.add("t3") { $0.purpose = .agent }
        let bridge = agent.remoteBridge
        _ = f.addLocal(isBusy: true)
        f.programs["t2"] = "vim"
        await f.closeSession()
        let question = try #require(f.window.pendingCloseRequest)
        #expect(question.message == "2 terminals are still running programs. Closing ends them. Its remote terminal keeps running.")
        #expect(!question.canKeepRunning, "a local one runs")
        let looks = f.data.subscriptions.count
        f.window.keepRunningPendingClose()
        #expect(f.window.pendingCloseRequest == question)
        f.window.confirmPendingClose()
        await f.settle()
        #expect(f.ended == ["t1", "t2"] && bridge?.serverEnd == nil)
        #expect(f.window.sessions.isEmpty)
        #expect(f.data.subscriptions.count == looks, "the question named a program")
    }

    @Test func keepRunningKeepsTheRunningAndEndsTheIdle() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        for id in ["t1", "t2", "t3"] { _ = try await f.add(id) }
        f.programs["t2"] = "vim"
        f.untold = ["t3"]
        await f.closeSession()
        #expect(f.window.pendingCloseRequest?.message == "2 terminals are still running programs.")
        // Even if they are idle by now: the user chose to keep them.
        (f.programs, f.untold) = ([:], [])
        f.window.keepRunningPendingClose()
        await f.settle()
        #expect(f.ended == ["t1"])
        #expect(f.window.sessions.isEmpty)
    }

    @Test func keepRunningLooksAgainAndOpensNoSignIn() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let kit = SignInKit()
        f.store.accountSignIn = kit.store
        let tabs = [try await f.add("t1"), try await f.add("t2"), try await f.add("t3", on: Fixture.joe)]
        let bridges = tabs.map(\.remoteBridge)
        f.store.remoteServerDirectory.noteAccount(pin: "bb22", FakeOIDCServer.account)
        f.programs["t1"] = "vim"
        await f.closeOthers()
        #expect(f.window.pendingCloseRequest?.message == "1 terminal is still running a program. Ending needs a sign-in to joe.")
        #expect(f.window.pendingCloseRequest?.confirmTitle == "Sign In and End All…")
        f.programs["t2"] = "make"
        f.window.keepRunningPendingClose()
        await f.settle()
        #expect(tabs.allSatisfy { !f.has($0) })
        #expect(kit.presenter.urls.isEmpty)
        f.expectNoneEnded(bridges)
    }

    /// A program on this Mac that started while the question showed isn't ended by Keep Running.
    @Test func keepRunningKeepsALocalOneThatRunsByNow() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.add("t1")
        let local = f.addLocal(isBusy: false)
        f.programs["t1"] = "vim"
        await f.closeSession()
        try #require(f.window.pendingCloseRequest?.canKeepRunning == true)
        local.needsConfirmCloseOverride = true
        f.window.keepRunningPendingClose()
        await f.settle()
        #expect(!f.has(tab) && f.tabs.map(\.id) == [local.id] && f.window.sessions.count == 1)
        #expect(f.ended.isEmpty)
    }

    @Test func endAllChecksAgain() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        let bridge = tabs[1].remoteBridge
        f.programs["t1"] = "vim"
        await f.closeOthers()
        f.changes("t2") { $0.observerCount = 1 }
        f.window.confirmPendingClose()
        await f.settle()
        #expect(f.ended == ["t1"] && bridge?.serverEnd == nil)
        #expect(!f.has(tabs[1]), "somebody else uses it now, so it disconnects")
    }

    /// The question named only the sign-in, so the user doesn't know of a program that runs by now.
    @Test func afterASignInAProgramThatStartedIsNotEnded() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let kit = SignInKit()
        f.store.accountSignIn = kit.store
        let tabs = [try await f.add("t1"), try await f.add("t2"), try await f.add("t3")]
        f.store.remoteServerDirectory.noteAccount(pin: "aa11", FakeOIDCServer.account)
        await f.closeSession()
        #expect(f.window.pendingCloseRequest?.message == "Ending needs a sign-in to gordon.")
        f.programs["t2"] = "make"
        f.untold = ["t3"]
        f.window.confirmPendingClose()
        await f.settle()
        #expect(f.ended == ["t1"] && kit.presenter.urls.count == 1)
        #expect(f.has(tabs[1]) && f.window.sessions.count == 1)
        #expect(notice(tabs[1]) == "The terminal wasn’t ended: a program is running in it on gordon now.")
        #expect(notice(tabs[2]) == "The terminal wasn’t ended: Batty couldn’t tell whether a program is running in it on gordon.")
    }

    @Test func oneSignInForEachAccount() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let kit = SignInKit()
        f.store.accountSignIn = kit.store
        _ = try await f.add("t1")
        _ = try await f.add("t2", on: Fixture.joe)
        for pin in ["aa11", "bb22"] { f.store.remoteServerDirectory.noteAccount(pin: pin, FakeOIDCServer.account) }
        await f.closeOthers()
        #expect(f.window.pendingCloseRequest?.message == "Ending needs a sign-in to gordon and joe.")
        f.window.confirmPendingClose()
        await f.settle()
        #expect(kit.presenter.urls.count == 1 && f.ended == ["t1", "t2"])
    }

    @Test func aCancelledSignInIsCancel() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let kit = SignInKit()
        f.store.accountSignIn = kit.store
        kit.presenter.cancels = true
        let tabs = [try await f.add("t1"), try await f.add("t2", on: Fixture.joe)]
        let bridges = tabs.map(\.remoteBridge)
        _ = f.addLocal(isBusy: true)
        f.store.remoteServerDirectory.noteAccount(pin: "aa11", FakeOIDCServer.account)
        await f.closeSession()
        #expect(kit.presenter.urls.isEmpty)
        f.window.confirmPendingClose()
        await f.settle()
        #expect(kit.presenter.urls.count == 1)
        #expect(f.tabs.count == 4 && tabs.allSatisfy { $0.remote?.isClosing == false })
        f.expectNoneEnded(bridges)
    }

    @Test func aFailedEndKeepsOnlyItsTabAndTheSession() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        _ = f.addLocal(isBusy: false)
        f.channels["t2"]?.reply { RemoteFinishing.isTerminate($0) ? .failure(.belfry(.http(status: 500, message: "test"))) : .success(.done) }
        let selected = f.window.selectedSessionID
        await f.closeSession()
        #expect(f.ended == ["t1", "t2"])
        #expect(f.tabs.map(\.id) == [tabs[1].id] && f.window.sessions.count == 1)
        #expect(notice(tabs[1])?.contains("gordon") == true && tabs[1].remote?.isClosing == false)
        #expect(f.window.selectedSessionID == selected)
    }

    @Test func aTabThatCantBeCheckedStays() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        let bridges = tabs.map(\.remoteBridge)
        let local = f.addLocal(isBusy: true)
        await f.closeOthers()
        f.calls.answer("device", with: .failure(Fixture.unreachable))
        f.window.confirmPendingClose()
        await f.settle()
        #expect(!f.tabs.contains { $0 === local } && tabs.allSatisfy { f.has($0) })
        #expect(tabs.allSatisfy { notice($0) == "The terminal wasn’t ended: Batty couldn’t check who uses it on gordon." })
        f.expectNoneEnded(bridges)
    }

    @Test func aServerThatCantBeAskedAsks() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        f.calls.answer("terminals", with: .failure(Fixture.unreachable))
        await f.closeOthers()
        #expect(f.window.pendingCloseRequest?.message == "2 terminals may still be running programs.")
        f.expectNoneEnded(tabs.map(\.remoteBridge))
    }

    @Test func aStayingTabSaysWhyUntilItIsSeen() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.add("t1")
        f.channels["t1"]?.reply { RemoteFinishing.isTerminate($0) ? .failure(.belfry(.http(status: 500, message: "test"))) : .success(.done) }
        await f.closeOthers()
        try #require(notice(tab) != nil)
        await f.tabClock.advance(by: .seconds(3600))
        await tab.remote?.noticeTask?.value
        #expect(notice(tab) != nil)
        f.store.noteRemoteInput(tabID: tab.id)
        #expect(notice(tab) == nil)
    }

    private func addView(_ f: Fixture) {
        _ = f.base.tree.splitPane(id: f.base.firstPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
    }

    @Test func viewPanesGoWithTheLastTab() async throws {
        for fails in [false, true] {
            let f = Fixture()
            defer { f.tearDown() }
            _ = try await f.add("t1")
            addView(f)
            try #require(f.base.tree.allPanes.count == 2)
            if fails {
                f.channels["t1"]?.reply { RemoteFinishing.isTerminate($0) ? .failure(.belfry(.http(status: 500, message: "test"))) : .success(.done) }
            }
            await f.closeSession()
            #expect(f.ended == ["t1"])
            #expect(f.window.sessions.first?.tree.allPanes.count == (fails ? 2 : nil))
        }
    }

    @Test func theReminderIsNamedAndStaysWithAStayingSession() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        _ = try await f.add("t1")
        let session = f.window.sessions[0]
        _ = try #require(f.store.setReminder(.after(minutes: 10), forSessionID: session.id))
        f.programs["t1"] = "vim"
        await f.closeSession()
        #expect(f.window.pendingCloseRequest?.message.contains(" Its reminder ") == true)
        f.calls.answer("terminals", with: .failure(Fixture.unreachable))
        f.window.confirmPendingClose()
        await f.settle()
        #expect(f.window.sessions.first === session && session.reminder != nil)
        #expect(f.ended.isEmpty)
    }

    private func listings(_ f: Fixture, _ kind: String) -> [GatewayCall] { f.calls.received.buffered.filter { $0.kind == kind } }

    @Test func oneListingForEachServer() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        for id in ["t1", "t2", "t3"] { _ = try await f.add(id) }
        for id in ["t4", "t5"] { _ = try await f.add(id, on: Fixture.joe) }
        f.programs["t1"] = "vim"
        let before = (listings(f, "terminals").count, listings(f, "device").count)
        await f.closeOthers()
        #expect(listings(f, "terminals").count - before.0 == 2 && listings(f, "device").count - before.1 == 2)
        #expect(f.window.pendingCloseRequest?.message == "1 terminal is still running a program.")
        #expect(f.ended.isEmpty)
    }

    @Test func noMoreThanTwelveLooks() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        for id in 1...14 { _ = try await f.add("t\(id)") }
        await f.closeOthers()
        #expect(f.data.subscriptions.count == 12)
        #expect(f.window.pendingCloseRequest?.message == "2 terminals may still be running programs.")
        #expect(f.ended.isEmpty)
    }

    @Test func oneTimeLimitForAll() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2", on: Fixture.joe)]
        f.programs = ["t1": nil, "t2": nil]
        f.window.requestCloseOtherTabs(paneID: f.base.firstPane.id, keepingTabID: f.keptID)
        guard let limit = await f.clock.next(.seconds(2)) else { Issue.record("no limit"); return }
        #expect(f.window.pendingCloseRequest == nil)
        limit.end()
        await f.settle()
        #expect(f.clock.sleeps.buffered.isEmpty)
        #expect(f.window.pendingCloseRequest?.message == "2 terminals may still be running programs.")
        #expect(f.data.subscriptions.allSatisfy { $0.cancelCount == 1 })
        f.expectNoneEnded(tabs.map(\.remoteBridge))
    }

    @Test func aTabAddedMeanwhileStays() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        _ = try await f.add("t1")
        let gate = f.calls.gate("terminals")
        f.window.requestRemoveSession(id: f.window.sessions[0].id, endsRemote: true)
        let added = f.addLocal(isBusy: true)
        gate.put(.success(.terminals(f.allListed)))
        await f.settle()
        #expect(f.window.pendingCloseRequest == nil && f.ended == ["t1"])
        #expect(f.tabs.map(\.id) == [added.id])

        let g = Fixture()
        defer { g.tearDown() }
        _ = g.addLocal(isBusy: true)
        await g.closeSession()
        try #require(g.window.pendingCloseRequest != nil)
        let late = g.addLocal(isBusy: true)
        g.window.confirmPendingClose()
        #expect(g.tabs.map(\.id) == [late.id], "also while the question shows")
    }

    /// One in another Pane isn't the user's choice any more.
    @Test func aTabThatMovedMeanwhileStays() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        let bridge = tabs[1].remoteBridge
        let other = try #require(f.base.tree.splitPane(id: f.base.firstPane.id, direction: .horizontal, kind: .terminal, isSessionSelected: true))
        let gate = f.calls.gate("terminals")
        f.window.requestCloseOtherTabs(paneID: f.base.firstPane.id, keepingTabID: f.keptID)
        f.base.firstPane.tabs.removeAll { $0 === tabs[1] }
        other.tabs.append(tabs[1])
        gate.put(.success(.terminals(f.allListed)))
        await f.settle()
        #expect(f.ended == ["t1"] && bridge?.serverEnd == nil)
        #expect(f.has(tabs[1]) && tabs[1].remote?.isClosing == false)
    }

    /// The same while the server is asked again after End All.
    @Test func aTabThatMovedAfterTheAnswerStays() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        let bridge = tabs[1].remoteBridge
        let other = try #require(f.base.tree.splitPane(id: f.base.firstPane.id, direction: .horizontal, kind: .terminal, isSessionSelected: true))
        f.programs["t1"] = "vim"
        f.window.requestCloseOtherTabs(paneID: f.base.firstPane.id, keepingTabID: f.keptID)
        await f.settle()
        try #require(f.window.pendingCloseRequest != nil)
        let gate = f.calls.gate("terminals")
        f.window.confirmPendingClose()
        f.base.firstPane.tabs.removeAll { $0 === tabs[1] }
        other.tabs.append(tabs[1])
        gate.put(.success(.terminals(f.allListed)))
        await f.settle()
        #expect(f.ended == ["t1"] && bridge?.serverEnd == nil)
        #expect(f.has(tabs[1]) && tabs[1].remote?.isClosing == false)
    }

    @Test func twoTabsOnOneTerminalDisconnect() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t1")]
        let bridges = tabs.map(\.remoteBridge)
        await f.closeOthers()
        #expect(tabs.allSatisfy { !f.has($0) })
        f.expectNoneEnded(bridges)
    }

    @Test func disconnectTakesATabOffTheList() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        let bridge = tabs[0].remoteBridge
        f.window.requestCloseOtherTabs(paneID: f.base.firstPane.id, keepingTabID: f.keptID)
        #expect(f.store.disconnectTab(id: tabs[0].id) && !f.has(tabs[0]))
        await f.settle()
        #expect(f.ended == ["t2"] && bridge?.serverEnd == nil)
    }

    @Test func typingMeanwhileAsks() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        let gate = f.calls.gate("terminals")
        f.window.requestCloseOtherTabs(paneID: f.base.firstPane.id, keepingTabID: f.keptID)
        tabs[0].remoteBridge?.handleWrite(Data("make\r".utf8))
        gate.put(.success(.terminals(f.allListed)))
        await f.settle()
        #expect(f.window.pendingCloseRequest?.message == "1 terminal may still be running a program.")
        f.expectNoneEnded(tabs.map(\.remoteBridge))
    }

    @Test func closeSessionTakesOverASingleClose() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.add("t1")
        f.window.requestCloseTab(id: tab.id)
        let single = try #require(f.store.remoteClosesInFlight[tab.id])
        f.window.requestRemoveSession(id: f.window.sessions[0].id, endsRemote: true)
        #expect(single.isDropped && f.store.remoteClosesInFlight[tab.id] !== single)
        await single.task?.value
        await f.settle()
        #expect(f.ends == 0 && f.ended == ["t1"] && f.window.sessions.isEmpty)
        #expect(f.channels["t1"]?.calls.buffered.count(where: RemoteFinishing.isTerminate) == 1)
    }

    /// The Session waits for an end that is out already.
    @Test func closeSessionWaitsForAnEndThatIsOut() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.add("t1")
        f.channels["t1"]?.reply { _ in .success(.done) }
        f.window.requestCloseTab(id: tab.id)
        let single = try #require(f.store.remoteClosesInFlight[tab.id])
        guard await f.clock.next(.seconds(10)) != nil, let exit = await f.clock.next(.seconds(2)) else { Issue.record("no limits"); return }
        try #require(single.isEnding)
        f.window.requestRemoveSession(id: f.window.sessions[0].id, endsRemote: true)
        #expect(f.window.sessions.count == 1 && f.has(tab) && !single.isDropped)
        exit.end()
        await f.settle()
        #expect(f.window.sessions.isEmpty && f.window.pendingCloseRequest == nil)
        #expect(f.channels["t1"]?.calls.buffered.count(where: RemoteFinishing.isTerminate) == 1)
        #expect(f.store.lastClosedRemoteTab == nil)
    }

    @Test func anEndIsNotRecordedAndADisconnectIs() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        for id in ["t1", "t2"] { _ = try await f.add(id) }
        f.programs["t2"] = "vim"
        await f.closeOthers()
        f.window.keepRunningPendingClose()
        await f.settle()
        #expect(f.ended == ["t1"] && f.store.lastClosedRemoteTab?.terminalID == "t2")

        let g = Fixture()
        defer { g.tearDown() }
        for id in ["t1", "t2"] { _ = try await g.add(id) }
        g.changes("t2") { $0.state = .exited(code: 0) }
        await g.closeOthers()
        #expect(g.ended == ["t1"] && g.tabs.count == 1 && g.store.lastClosedRemoteTab == nil)
    }

    @Test func anotherSheetDropsTheClose() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.add("t1")
        f.programs["t1"] = "vim"
        f.window.remoteSheet = .newTerminal(preselectedPin: nil, paneID: nil, folder: "")
        await f.closeOthers()
        #expect(f.window.pendingCloseRequest == nil && f.has(tab) && tab.remote?.isClosing == false)
        f.expectNoneEnded([tab.remoteBridge])
    }

    @Test func theQuestionGoesWithTheLastOfItsTabs() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tabs = [try await f.add("t1"), try await f.add("t2")]
        f.programs["t1"] = "vim"
        await f.closeOthers()
        f.store.closeTab(id: tabs[0].id)
        #expect(f.window.pendingCloseRequest != nil)
        f.store.closeTab(id: tabs[1].id)
        #expect(f.window.pendingCloseRequest == nil)
    }
}
