// DetachProjectTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Detach Project (#1133): it closes the Session and ends nothing, on the real gateway and a real
/// `BelfryServer` on 127.0.0.1.
@MainActor
struct DetachProjectTests {
    private typealias World = ProjectRunOpenWorld

    /// The Project "Batty" of three Tabs, started and open.
    private func withOpen(_ body: (World, EndToEndHarness, SessionRuntime) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(runs: true)
        do {
            let w = try World(harness)
            defer { w.tearDown() }
            _ = await w.open(answer: .run(rememberApproval: false))
            try await body(w, harness, try #require(w.sessions.first))
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs) }
    private func terminals(_ session: SessionRuntime) -> [String] { tabs(session).compactMap { $0.remote?.terminalID } }

    private func see(_ tab: TabRuntime, _ connection: RemoteConnectionState) {
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: tab.remote?.terminalID, connection: connection))
    }

    private func run(_ w: World, _ harness: EndToEndHarness) async throws -> RunStatus {
        guard case .success(.run(let run)) = await harness.call(.run(harness.target, projectID: w.id.uuidString.lowercased())) else { throw CancellationError() }
        return run
    }

    private func running(_ harness: EndToEndHarness) async -> [String] {
        await harness.provider.terminals().filter { $0.state == .running }.map(\.id).sorted()
    }

    /// A Tab on this Mac, in front, with or without a program that would end.
    @discardableResult
    private func addLocalTab(_ w: World, to session: SessionRuntime, isBusy: Bool) throws -> TabRuntime {
        let window = try w.f.window(of: session)
        window.setSelectedSession(id: session.id)
        let tab = try #require(w.store.newLocalTab(in: window))
        tab.needsConfirmCloseOverride = isBusy
        return tab
    }

    // MARK: - Nothing ends

    @Test func detachLeavesEveryTerminalRunning() async throws {
        try await withOpen { w, harness, session in
            let (before, alive, typed) = (try await run(w, harness), await running(harness), harness.provider.typed)
            #expect(alive.count == 3 && terminals(session).sorted() == alive && w.store.canDetach(session))
            let window = try w.f.window(of: session)
            w.store.detachProject(sessionID: session.id)
            #expect(w.sessions.isEmpty && window.pendingCloseRequest == nil)
            let after = try await run(w, harness)
            #expect(after.id == before.id && after.state == .running && after.membersRevision == before.membersRevision)
            #expect(after.slots.map(\.slot) == before.slots.map(\.slot) && after.slots.map(\.terminal) == before.slots.map(\.terminal))
            #expect(await running(harness) == alive && harness.provider.typed == typed)
        }
    }

    @Test func detachSendsNothingToTheServer() async throws {
        try await withOpen { w, _, session in
            let count = w.calls.calls.count
            w.store.detachProject(sessionID: session.id)
            #expect(w.sessions.isEmpty && w.calls.calls.count == count)
            await w.finish(\.runPlaceTask)
            // The Remote Terminals list can be read anew.
            #expect(Set(w.calls.kinds.dropFirst(count)).isSubset(of: ["terminals", "device", "terminalStatuses", "runs"]))
        }
    }

    @Test func attachAfterDetachShowsTheSameTerminals() async throws {
        try await withOpen { w, harness, session in
            let (ids, names, run, typed) = (terminals(session), tabs(session).map(\.titleOverride), session.run, harness.provider.typed)
            w.store.detachProject(sessionID: session.id)
            var result: ProjectOpenOutcome?
            w.store.requestAttach(ProjectRunKey(projectID: w.id, pin: harness.target.pin)) { result = $0 }
            await w.finish(\.projectAttachTask)
            let opened = try #require(result).get()
            #expect(opened.wasCreated && opened.attached && opened.session !== session)
            #expect(terminals(opened.session) == ids && tabs(opened.session).map(\.titleOverride) == names && opened.session.run == run)
            #expect(harness.provider.typed == typed && w.starts == 1 && w.store.canDetach(opened.session))
        }
    }

    @Test func detachWorksWithoutTheServer() async throws {
        try await withOpen { w, harness, session in
            let alive = await running(harness)
            for (tab, state) in zip(tabs(session), [RemoteConnectionState.unreachable, .reconnecting(attempt: 1), .unreachable]) { see(tab, state) }
            #expect(w.store.canDetach(session))
            let count = w.calls.calls.count
            w.store.detachProject(sessionID: session.id)
            #expect(w.sessions.isEmpty && w.calls.calls.count == count)
            #expect(await running(harness) == alive)
        }
    }

    // MARK: - The question

    @Test func detachAsksOnlyAboutLocalTabs() async throws {
        try await withOpen { w, harness, session in
            let window = try w.f.window(of: session)
            let first = try addLocalTab(w, to: session, isBusy: true)
            w.store.detachProject(sessionID: session.id)
            let one = try #require(window.pendingCloseRequest)
            #expect(one.kind == .detach(sessionID: session.id) && one.title == "Detach Project?" && one.confirmTitle == "Detach")
            #expect(one.message == "Batty has a Tab on this Mac that is still running a process. Detaching will end that process. Its 3 remote terminals keep running.")
            window.cancelPendingClose()
            // Every way to the question says the same.
            try addLocalTab(w, to: session, isBusy: true)
            window.requestRemoveSession(id: session.id, endsRemote: true)
            let two = try #require(window.pendingCloseRequest)
            #expect(two.kind == .detach(sessionID: session.id))
            #expect(two.message == "Batty has 2 Tabs on this Mac that are still running processes. Detaching will end them. Its 3 remote terminals keep running.")
            let alive = await running(harness)
            window.confirmPendingClose()
            #expect(w.sessions.isEmpty && window.pendingCloseRequest == nil)
            #expect(await running(harness) == alive)
            #expect(first.isRemote == false)
        }
    }

    @Test func aTypedProgramIsAskedAbout() async throws {
        try await withOpen { w, _, session in
            let window = try w.f.window(of: session)
            let local = try addLocalTab(w, to: session, isBusy: false)
            let pane = try #require(session.tree.allPanes.first { $0.tabs.contains { $0 === local } })
            let tab = TypedProgram.tab(program: "vim")
            pane.tabs.append(tab)
            w.store.detachProject(sessionID: session.id)
            #expect(try #require(window.pendingCloseRequest).message
                == "Batty has a Tab on this Mac that is still running a process. Detaching will end that process. Its 3 remote terminals keep running.")
            window.cancelPendingClose()
            TypedProgram.table(of: tab).setForeground(FakeProcessTable.shell)
            w.store.detachProject(sessionID: session.id)
            #expect(w.sessions.isEmpty && window.pendingCloseRequest == nil)
        }
    }

    /// With the state that Batty itself keeps for a command, not the tests' override.
    @Test func aCommandThatBattyStartedIsAskedAboutUntilItEnds() async throws {
        try await withOpen { w, _, session in
            let window = try w.f.window(of: session)
            let pane = try #require(tabs(session).first.flatMap { first in session.tree.allPanes.first { $0.tabs.contains { $0 === first } } })
            _ = w.store.newTabForXPC(paneID: pane.id, sourceTabID: nil, command: "/bin/cat", workingDirectory: nil, background: false)
            let tab = try #require(pane.activeTab)
            #expect(!tab.isRemote && tab.needsConfirmCloseOverride == nil)
            tab.startWrappedCommand()
            w.store.detachProject(sessionID: session.id)
            #expect(window.pendingCloseRequest?.kind == .detach(sessionID: session.id) && w.sessions.first === session)
            window.cancelPendingClose()
            try tab.reportWrappedExit("0")
            w.store.detachProject(sessionID: session.id)
            #expect(w.sessions.isEmpty && window.pendingCloseRequest == nil)
        }
    }

    @Test func anIdleLocalTabIsNotAskedAbout() async throws {
        try await withOpen { w, _, session in
            let window = try w.f.window(of: session)
            try addLocalTab(w, to: session, isBusy: false)
            w.store.detachProject(sessionID: session.id)
            #expect(w.sessions.isEmpty && window.pendingCloseRequest == nil)
        }
    }

    /// Its Tabs there were closed one by one, so their programs can be over by now.
    @Test func theQuestionPromisesOnlyWhatIsCertain() async throws {
        try await withOpen { w, _, session in
            let window = try w.f.window(of: session)
            try addLocalTab(w, to: session, isBusy: true)
            for tab in tabs(session) where tab.isRemote { w.store.closeTab(id: tab.id) }
            #expect(w.store.canDetach(session))
            w.store.detachProject(sessionID: session.id)
            #expect(try #require(window.pendingCloseRequest).message
                == "Batty has a Tab on this Mac that is still running a process. Detaching will end that process. Nothing ends on its server.")
        }
    }

    @Test func cancelKeepsTheSession() async throws {
        try await withOpen { w, _, session in
            let window = try w.f.window(of: session)
            try addLocalTab(w, to: session, isBusy: true)
            w.store.detachProject(sessionID: session.id)
            #expect(window.pendingCloseRequest != nil)
            window.cancelPendingClose()
            #expect(w.sessions.first === session && window.pendingCloseRequest == nil && tabs(session).count == 4 && session.run != nil)
        }
    }

    // MARK: - Where it stays Close

    @Test func aProjectThatIsOverIsClosed() async throws {
        try await withOpen { w, _, session in
            let window = try w.f.window(of: session), all = tabs(session)
            for tab in all.dropLast() { see(tab, .ended(exitCode: 0)) }
            #expect(w.store.canDetach(session), "one still runs")
            see(all[2], .ended(exitCode: 1))
            #expect(!w.store.canDetach(session))
            // A new Tab that couldn't join it any more doesn't make it run.
            let refused = GatewayCallError.runRefused(RunRefusal(error: "", code: BelfryErrorCode.conflict, reason: RunRefusal.Reason.notRunning))
            window.setSelectedSession(id: session.id)
            let added = try #require(w.store.newTabFollowingHome(in: window))
            #expect(w.store.canDetach(session), "it may still join")
            for error in [refused, .belfry(.limit(.atCapacity))] {
                see(added, .stopped(.createFailed(error)))
                #expect(!w.store.canDetach(session))
            }
            // Without an answer the server can have started it all the same.
            for lost in [GatewayCallError.transport(domain: "test", code: 1, message: "lost"), .belfry(.http(status: 500, message: ""))] {
                see(added, .stopped(.createFailed(lost)))
                #expect(w.store.canDetach(session))
            }
            see(added, .stopped(.createFailed(refused)))
            try addLocalTab(w, to: session, isBusy: true)
            w.store.detachProject(sessionID: session.id)
            let request = try #require(window.pendingCloseRequest)
            #expect(request.kind == .session(sessionID: session.id) && request.title == "Close “Batty”?" && request.confirmTitle == "End All")
            #expect(request.message == "1 terminal is still running a program. Closing ends it.")
        }
    }

    @Test func aProjectThatTheServerCallsOverIsClosed() async throws {
        try await withOpen { w, _, session in
            for tab in tabs(session) {
                see(tab, .reconnecting(attempt: 1))
                tab.remote?.noteProjectEnd(.ended)
            }
            #expect(!w.store.canDetach(session))
        }
    }

    /// The server has no run for the terminals of an older Batty, so nothing could be attached later.
    @Test func aWatchedOlderProjectIsClosed() async throws {
        let harness = try await EndToEndHarness(runs: true)
        do {
            let w = try World(harness)
            defer { w.tearDown() }
            harness.provider.add("old", creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": w.id.uuidString.lowercased(), "batty.slot": "0.0"])
            var result: ProjectOpenOutcome?
            w.store.requestAttach(ProjectRunKey(projectID: w.id, pin: harness.target.pin)) { result = $0 }
            await w.finish(\.projectAttachTask)
            let session = try #require(result).get().session
            #expect(session.showsWhatRuns && session.run == nil && !w.store.canDetach(session))
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    @Test func detachNeedsRemoteTerminalsAndThePairing() async throws {
        try await withOpen { w, _, session in
            w.f.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            #expect(!w.store.canDetach(session))
            w.f.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            #expect(w.store.canDetach(session))
            w.store.remoteServerDirectory.replace(with: [RemoteCreateFixture.joe])
            #expect(!w.store.canDetach(session))
        }
    }

    // MARK: - The File menu's item

    @Test func anItemActsOnTheSessionItWasShownFor() {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let first = f.window.sessions[0]
        let second = f.window.addSession()
        for session in [first, second] { session.run = SessionRun(pin: "aa11", projectID: UUID(), runID: session.id.uuidString) }
        for tab in (first.tree.allPanes + second.tree.allPanes).flatMap(\.tabs) { tab.needsConfirmCloseOverride = false }
        f.window.setSelectedSession(id: first.id)
        f.turns.runOne()
        let shown = f.model.snapshot.selectedSessionID
        #expect(shown == first.id && f.model.snapshot.remote?.canDetach == true)
        // The selection moves while the menu is open.
        f.menus.begin(f.menus.main)
        f.window.setSelectedSession(id: second.id)
        commands.detachProject(shownFor: shown, in: f.window, event: nil)
        #expect(f.window.sessions.count == 2)
        f.menus.end(f.menus.main)
        commands.detachProject(shownFor: second.id, in: f.window, event: nil)
        #expect(f.window.sessions.map(\.id) == [first.id])
        commands.detachProject(shownFor: nil, in: f.window, event: nil)
        commands.detachProject(shownFor: first.id, in: nil, event: nil)
        #expect(f.window.sessions.count == 1)
    }
}
