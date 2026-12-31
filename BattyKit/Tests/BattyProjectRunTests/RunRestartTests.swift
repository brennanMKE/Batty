// RunRestartTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Restart of one ended Tab (#1135): the store and its Session on the real gateway and a real
/// `BelfryServer` on 127.0.0.1, which counts what it types. The Tabs have scripted channels.
@MainActor
struct RunRestartTests {
    private typealias World = ProjectRunOpenWorld

    /// What happens to the next Restart that is sent.
    enum Fate: Sendable {
        /// The server does it, and the answer is lost.
        case loseAnswer
        /// It never arrives, and the sender can't know.
        case drop
    }

    /// The Project "Batty" with the Tabs Server, Tests and Shell, started and open.
    @MainActor
    private final class Fixture: RunCallWaits {
        let harness: EndToEndHarness
        let w: World
        let clock: PollClock
        var fates: [Fate] = []
        /// Runs before a Restart goes out.
        var beforeRestart: (() async -> Void)?
        /// Answers a call in place of the server.
        var answer: ((GatewayCall) async -> Result<GatewayReply, GatewayCallError>?)?
        /// The server is Belfry 0.4.2: it lists less, and ignores what it doesn't know.
        var isOldServer = false
        var told: [ProjectRunProblem?] = []
        var store: AppStateStore { w.store }
        var calls: RunCallProxy { w.calls }
        var projectID: String { w.id.uuidString.lowercased() }
        var questions: [RestartTabRequest] { store.windows.flatMap(\.pendingRestarts) }
        var typed: [String] { harness.provider.typed }
        /// Every copy.
        var restarts: [RunRestartRequest] { w.calls.calls.compactMap { if case .runRestartSlot(_, _, _, let request) = $0 { request } else { nil } } }

        init(_ harness: EndToEndHarness, tabs: [ProjectTab]) throws {
            self.harness = harness
            let hook = RunCallHook(), clock = PollClock()
            self.clock = clock
            w = try World(pin: harness.target.pin, tabs: tabs, calls: RunCallProxy { call in
                if let body = hook.body, let answer = await body(call) { return answer }
                return await harness.call(call)
            })
            w.calls.passRestartGuards(true)
            w.store.projectRunClock = clock
            hook.body = { [weak self] call in await self?.serve(call) }
        }

        private func serve(_ call: GatewayCall) async -> Result<GatewayReply, GatewayCallError>? {
            if let answer, let result = await answer(call) { return result }
            var sent = call
            if case .runRestartSlot(let target, let id, let slot, var request) = call {
                await beforeRestart?()
                let fate = fates.isEmpty ? nil : fates.removeFirst()
                if fate == .drop { return .failure(RunCallProxy.lost) }
                if isOldServer { (request.requestID, request.replaces, request.columns, request.rows) = (nil, nil, nil, nil) }
                sent = .runRestartSlot(target, projectID: id, slot: slot, request)
                let result = await harness.call(sent)
                return fate == .loseAnswer ? .failure(RunCallProxy.lost) : result
            }
            let result = await harness.call(sent)
            guard isOldServer else { return result }
            switch result {
            case .success(.info(var info)):
                let new = [ServerCapability.projectsRunsRestartOnce, ServerCapability.projectsRunsRestartReplaces, ServerCapability.projectsRunsRestartSize]
                info.capabilities = info.capabilities?.filter { !new.contains($0) }
                return .success(.info(info))
            case .success(.run(var run)):
                for index in run.slots.indices { run.slots[index].folder = nil }
                return .success(.run(run))
            default: return result
            }
        }

        /// Restart, up to the question or its end.
        func restart(_ tab: TabRuntime) async {
            store.requestRestart(tabID: tab.id) { [unowned self] in told.append($0) }
            await finish(\.runRestartTask)
        }

        func confirm(_ runsCommand: Bool = true) async throws {
            store.confirmRestart(questionID: try #require(questions.first).id, runsCommand: runsCommand)
            await finish(\.runRestartTask)
        }

        func run() async throws -> RunStatus {
            guard case .success(.run(let run)) = await harness.call(.run(harness.target, projectID: projectID)) else { throw CancellationError() }
            return run
        }

        /// The program of `tab` ends on the server, and the Tab has heard of it.
        func end(_ tab: TabRuntime, code: Int32 = 3) throws {
            let id = try #require(tab.remote?.terminalID)
            harness.provider.change(id) { $0.state = .exited(code: code) }
            showAsEnded(tab, code: code)
        }

        func showAsEnded(_ tab: TabRuntime, code: Int32 = 3) {
            tab.remote?.apply(RemoteTerminalSnapshot(terminalID: tab.remote?.terminalID, connection: .ended(exitCode: code)))
        }

        /// The place's own terminal ends on the server, whoever shows it.
        func endOnServer(slot: String) async throws {
            let id = try #require(try await run().slots.first { $0.slot == slot }?.terminal)
            harness.provider.change(id) { $0.state = .exited(code: 0) }
        }

        /// Another Mac restarts the place, as an older or this Batty does.
        func restartElsewhere(_ mac: EndToEndHarness.OtherMac, slot: String) async throws {
            let command = try await run().slots.first { $0.slot == slot }?.command
            let request = RunRestartRequest(commandsHash: command.map { ProjectRuns.commandsHash([(slot, $0)]) })
            guard case .success = await mac.call(.runRestartSlot(mac.target, projectID: projectID, slot: slot, request)) else { throw CancellationError() }
        }
    }

    private func withOpen(permissions: DevicePermissions = .standard, tabs: [ProjectTab] = ProjectRunOpenWorld.tabs, remembers: Bool = false, limit: Int? = nil,
                          _ body: (Fixture, SessionRuntime) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(permissions: permissions, runs: true)
        do {
            let f = try Fixture(harness, tabs: tabs)
            harness.provider.limit(to: limit)
            defer { f.w.tearDown() }
            _ = await f.w.open(answer: .run(rememberApproval: remembers))
            try await body(f, try #require(f.w.sessions.first))
            f.answer = nil
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs) }
    private func terminals(_ session: SessionRuntime) -> [String] { tabs(session).compactMap { $0.remote?.terminalID } }

    // MARK: - One Restart

    @Test func restartRunsOnlyThatTabsCommandOnce() async throws {
        try await withOpen { f, session in
            let before = terminals(session), tab = tabs(session)[0]
            #expect(!f.store.remoteTabOffers(for: tab).restart, "it runs")
            try f.end(tab)
            #expect(f.store.remoteTabOffers(for: tab).restart && !f.store.remoteTabOffers(for: tab).forget)
            await f.restart(tab)
            // Two clicks are one.
            await f.restart(tab)
            let question = try #require(f.questions.first)
            #expect(f.questions.count == 1 && f.restarts.isEmpty && f.typed == World.typed)
            #expect(question.title == "Restart \u{201C}Server\u{201D} on cameron and run its startup command?")
            #expect(question.rows.map(\.command) == ["make serve"] && question.rows.map(\.folder) == ["cameron:/"] && question.rows.map(\.label) == ["Server"])
            try await f.confirm()
            f.store.confirmRestart(questionID: question.id, runsCommand: true)
            await f.finish(\.runRestartTask)
            #expect(f.typed == World.typed + ["make serve\n"] && f.restarts.count == 1 && f.told == [nil])
            let after = terminals(session)
            #expect(after.dropFirst() == before.dropFirst() && after[0] != before[0] && after.count == 3)
            #expect(try await f.run().slots.compactMap(\.terminal) == after)
            #expect(f.store.pendingRunRestarts.isEmpty && f.store.projectRunTurns.waitingCount == 0 && f.w.sessions.count == 1)
            #expect(!f.store.remoteTabOffers(for: tabs(session)[0]).restart)
        }
    }

    @Test func aRestartNamesTheTerminalItReplaces() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2]
            try f.end(tab)
            await f.restart(tab)
            let sent = try #require(f.restarts.first)
            #expect(sent.replaces == tab.remote?.terminalID && UUID(uuidString: sent.requestID ?? "") != nil && sent.client == f.store.belfryClientName)
        }
    }

    @Test func aRestartWithoutACommandAsksNothing() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2]
            try f.end(tab)
            await f.restart(tab)
            #expect(f.questions.isEmpty && f.restarts.count == 1 && f.told == [nil] && f.typed == World.typed)
            #expect(await f.harness.provider.terminals().filter { $0.state == .running }.count == 3)
        }
    }

    @Test func anUnapprovedCommandIsShownFirst() async throws {
        try await withOpen(remembers: true) { f, session in
            // Approved, and the same as what the Project was started with.
            var tab = tabs(session)[0]
            try f.end(tab)
            await f.restart(tab)
            #expect(f.questions.isEmpty && f.typed.count == 3)
            // The saved one is another now, and approved too. The server still has the old one.
            try f.w.change { project in
                var tabs = project.layout.panes[0].tabs
                tabs[0].startupCommand = "make other"
                project.layout.root = .pane(.terminal(tabs: tabs))
            }
            try f.w.approve()
            tab = tabs(session)[0]
            try f.end(tab)
            await f.restart(tab)
            #expect(f.questions.first?.rows.map(\.command) == ["make serve"] && f.typed.count == 3)
        }
    }

    @Test func cancelStartsNothing() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[0]
            try f.end(tab)
            await f.restart(tab)
            let question = try #require(f.questions.first)
            f.store.cancelRestart(questionID: question.id)
            f.store.confirmRestart(questionID: question.id, runsCommand: true)
            await f.finish(\.runRestartTask)
            #expect(f.questions.isEmpty && f.told == [nil] && f.restarts.isEmpty && f.store.pendingRunRestarts.isEmpty)
            // Nor when its Window closes, or Remote Terminals is turned off, with the question.
            await f.restart(tab)
            f.store.remoteServerDirectory.replace(with: [])
            f.store.dropStaleListedEnds()
            #expect(f.questions.isEmpty && f.restarts.isEmpty && f.store.pendingRunRestarts.isEmpty)
            #expect(tabs(session)[0] === tab)
        }
    }

    @Test func aQuestionGoesWithItsWindow() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[0]
            try f.end(tab)
            await f.restart(tab)
            let window = try f.w.f.window(of: session)
            let other = f.store.openWindowRuntime(for: WindowID())
            f.store.removeWindow(id: window.id)
            #expect(f.store.pendingRunRestarts.isEmpty && other.pendingRestarts.isEmpty && f.restarts.isEmpty && f.told == [nil])
        }
    }

    /// The Cancel of the sheet that waits, before the Restart is sent and after it.
    @Test(arguments: [false, true]) func cancelOfTheWait(isSent: Bool) async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2], old = tab.remote?.terminalID
            try f.end(tab)
            let reached = AsyncMailbox<Void>(), go = AsyncMailbox<Void>()
            func hold() async {
                reached.put(())
                _ = await go.next()
            }
            if isSent {
                f.beforeRestart = { await hold() }
            } else {
                f.answer = { call in
                    if call.kind == "run" { await hold() }
                    return nil
                }
            }
            f.store.requestRestart(tabID: tab.id) { f.told.append($0) }
            _ = await reached.next()
            await awaitTaskBounded(Task {})
            let sheet = f.store.pendingRunRestarts.values.first?.openingSheet
            await f.w.clock.advance(by: .seconds(1))
            await awaitTaskBounded(sheet)
            let opening = try #require(f.w.openings.first)
            #expect(opening.title == (isSent ? "Restarting \u{201C}Shell\u{201D} on cameron\u{2026}" : "Asking cameron about \u{201C}Shell\u{201D}\u{2026}"))
            f.store.cancelProjectOpening(requestID: opening.id)
            #expect(f.told.count == 1 && (f.told[0] != nil) == isSent && f.w.openings.isEmpty)
            go.put(())
            await f.finish(\.runRestartTask)
            #expect(f.restarts.count == (isSent ? 1 : 0) && f.told.count == 1 && f.store.pendingRunRestarts.isEmpty)
            // What was sent did start a terminal, so the Tab shows it.
            #expect((tabs(session)[2].remote?.terminalID != old) == isSent)
            guard isSent else { return }
            #expect(f.told[0]?.title == "Batty got no clear answer from cameron, so the terminal may have started again.")
        }
    }

    /// What was sent can't be taken back, but nothing more is sent after a Cancel.
    @Test(arguments: [Fate.drop, .loseAnswer]) func aCancelledRestartIsNotRepeated(fate: Fate) async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[0]
            try f.end(tab)
            f.fates = [fate]
            f.beforeRestart = {
                guard let id = f.store.pendingRunRestarts.keys.first else { return }
                f.store.cancelRestart(id: id)
            }
            await f.restart(tab)
            try await f.confirm()
            let didStart = fate == .loseAnswer
            #expect(f.restarts.count == 1 && f.typed.count == (didStart ? 3 : 2) && f.told.count == 1 && f.told[0] != nil)
            #expect((tabs(session)[0] !== tab) == didStart && f.store.pendingRunRestarts.isEmpty)
            // Nobody knows of the one that was dropped, so the next one asks.
            #expect(f.store.unclearRestarts.isEmpty == didStart)
        }
    }

    @Test func withoutRunningTypesNothing() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[0]
            try f.end(tab)
            await f.restart(tab)
            try await f.confirm(false)
            #expect(f.typed == World.typed && f.told == [nil] && tabs(session)[0].remote?.terminalID != tab.remote?.terminalID)
            #expect(f.restarts.map(\.commands) == [false] && f.restarts.map(\.commandsHash) == [nil])
        }
    }

    @Test func aRestartKeepsPlaceNameAndBackground() async throws {
        try await withOpen { f, session in
            let (tab, pane) = (tabs(session)[1], session.tree.allPanes[0])
            tab.titleOverride = "My tests"
            tab.setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4))
            let (slot, command, base) = (tab.runSlot, tab.projectStartupCommand, session.projectBase)
            #expect(slot != nil && command == "swift test")
            pane.activeTabID = tabs(session)[2].id
            try f.end(tab)
            await f.restart(tab)
            // Its old output stays until the new terminal is there.
            #expect(tabs(session)[1] === tab)
            try await f.confirm()
            let new = tabs(session)[1]
            #expect(new !== tab && new.titleOverride == "My tests" && new.backgroundOverride == tab.backgroundOverride && new.backgroundOverride != nil)
            #expect(new.runSlot == slot && new.projectStartupCommand == command && new.startupCommandRecord == tab.startupCommandRecord && !new.isAddedToRun)
            #expect(pane.activeTabID == tabs(session)[2].id, "another Tab was looked at")
            #expect(session.projectBase == base && f.w.f.requests.last?.1 == .runMember(terminalID: new.remote?.terminalID ?? ""))
            // Nothing is left to reconnect, and the place has no second Tab.
            #expect(f.store.lastClosedRemoteTab == nil && f.store.runPlaceTask == nil && session.runClosed == [])
            // The one that is looked at stays the one.
            let shown = tabs(session)[2]
            try f.end(shown)
            await f.restart(shown)
            #expect(pane.activeTabID == tabs(session)[2].id && tabs(session)[2] !== shown)
        }
    }

    @Test func aRestartedTabHasThePanesSize() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2]
            tab.remoteBridge?.handleResize(TerminalGrid(columns: 132, rows: 43))
            await tab.remoteBridge?.pendingAttach?.value
            try f.end(tab)
            await f.restart(tab)
            let id = try #require(tabs(session)[2].remote?.terminalID)
            let made = try #require(await f.harness.provider.terminals().first { $0.id == id })
            #expect(made.columns == 132 && made.rows == 43)
        }
    }

    // MARK: - What the server says instead

    @Test func aRunningTabIsNeverRestarted() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2]
            // The Tab isn't over: nothing is asked.
            await f.restart(tab)
            #expect(f.told == [nil] && f.restarts.isEmpty)
            // Batty is wrong about it.
            f.showAsEnded(tab)
            await f.restart(tab)
            #expect(f.told.last??.message == "This terminal hasn't ended yet on cameron. Nothing was started. Try again in a moment." && f.told.last??.step == .tryAgain)
            #expect(f.restarts.isEmpty && tabs(session)[2] === tab && f.typed == World.typed)
        }
    }

    /// The server's list was a moment behind.
    @Test func aTerminalThatIsStillEndingIsNotShownAsRestarted() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2], id = try #require(tab.remote?.terminalID)
            try f.end(tab)
            f.beforeRestart = { f.harness.provider.change(id) { $0.state = .running } }
            await f.restart(tab)
            #expect(f.told.last??.title == "This terminal hasn't ended yet on cameron." && tabs(session)[2] === tab)
            #expect(await f.harness.provider.terminals().count == 3)
        }
    }

    @Test func aLimitLeavesTheTabAsItWas() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2]
            try f.end(tab)
            f.harness.provider.refuseCreatesAtCapacity()
            await f.restart(tab)
            #expect(f.told.last??.text == "Nothing was started." && f.told.last??.step == .tryAgain && f.restarts.count == 1)
            #expect(tabs(session)[2] === tab && f.store.remoteTabOffers(for: tab).restart && f.store.unclearRestarts.isEmpty)
        }
    }

    @Test func aProjectThatEndedMeanwhileStartsNothing() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2]
            try f.end(tab)
            for terminal in terminals(session) { f.harness.provider.change(terminal) { $0.state = .exited(code: 0) } }
            await f.restart(tab)
            #expect(f.told.last??.message == "\u{201C}Batty\u{201D} isn't running on cameron any more. Nothing was started. Choose File › Start Project Again.")
            #expect(f.restarts.isEmpty && tabs(session)[2] === tab)
            // It ended while the question was up, and another Mac started it again.
            f.told = []
            let other = try f.harness.otherMac()
            let project = try f.w.stored()
            let definition = try ProjectRunDefinition.make(project.opening(on: f.w.remote))
            guard case .success(.runStarted(let started)) = await other.call(.runStart(other.target, projectID: f.projectID, RunStartRequest(definition: definition.definition, commandsHash: definition.commandsHash))),
                  started.started else { throw CancellationError() }
            await f.restart(tab)
            #expect(f.told.last??.message == "\u{201C}Batty\u{201D} was started again on cameron. Nothing was started. Open the Project to see it.")
            #expect(f.restarts.isEmpty)
        }
    }

    @Test func aTabThatLostItsPlaceStartsNothing() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[0]
            try f.end(tab)
            await f.restart(tab)
            guard case .success = await f.harness.call(.runRemoveSlot(f.harness.target, projectID: f.projectID, slot: try #require(tab.runSlot))) else { throw CancellationError() }
            try await f.confirm()
            #expect(f.told.last??.message == "This Tab isn't part of the Project any more. Nothing was started." && f.restarts.isEmpty && f.typed == World.typed)
        }
    }

    @Test func anAbsentServerStartsNothing() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2]
            try f.end(tab)
            f.answer = { _ in .failure(.transport(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "")) }
            await f.restart(tab)
            #expect(f.told.last??.message == "Can't reach cameron. Nothing was started." && f.told.last??.step == .tryAgain && f.store.unclearRestarts.isEmpty)
        }
    }

    // MARK: - A Tab that never started

    /// The server's limit let only the first Tab start. Now there is room again.
    private func withUnstarted(remembers: Bool = false, _ body: (Fixture, SessionRuntime) async throws -> Void) async throws {
        try await withOpen(remembers: remembers, limit: 1) { f, session in
            #expect(f.typed == ["make serve\n"])
            f.harness.provider.limit(to: nil)
            try await body(f, session)
        }
    }

    @Test func aTabOverTheLimitCanBeStartedLater() async throws {
        try await withUnstarted { f, session in
            let all = tabs(session), tab = all[1], places = all.map(\.runSlot)
            #expect(all.map(\.titleOverride) == ["Server", "Tests", "Shell"] && terminals(session).count == 1)
            // It says why, asks the server nothing, and offers one thing.
            #expect(tab.remote?.stripText == "Not started on cameron. cameron can't start more terminals right now." && tab.remote?.stripShowsAll == true, "\(tab.remote?.stripText ?? "")")
            #expect(tab.remote?.chipIndicator(title: "Tests").help == "Tests, on cameron, not started")
            let offers = f.store.remoteTabOffers(for: tab)
            #expect(offers.restart && offers.restartTitle == "Start" && !offers.tryAgain && !offers.forget && !offers.disconnect && !offers.end)
            #expect(!f.store.isRunOver(session) && f.store.canDetach(session))
            tab.titleOverride = "Checks"
            await f.restart(tab)
            await f.restart(tab)
            let question = try #require(f.questions.first)
            #expect(f.questions.count == 1 && question.title == "Start \u{201C}Checks\u{201D} on cameron and run its startup command?" && question.rows.map(\.command) == ["swift test"])
            #expect(f.restarts.isEmpty)
            try await f.confirm()
            f.store.confirmRestart(questionID: question.id, runsCommand: true)
            await f.finish(\.runRestartTask)
            #expect(f.typed == World.typed && f.restarts.map(\.replaces) == [""] && f.told == [nil])
            #expect(tabs(session).map(\.runSlot) == places && tabs(session)[1].titleOverride == "Checks" && tabs(session)[1].projectStartupCommand == "swift test")
            #expect(try await f.run().slots.map(\.terminal) == [tabs(session)[0], tabs(session)[1]].map { $0.remote?.terminalID } + [nil])
            // Only that one. The other has no command, so it asks nothing.
            #expect(tabs(session)[2] === all[2])
            await f.restart(all[2])
            #expect(f.questions.isEmpty && f.typed == World.typed && terminals(session).count == 3)
            #expect(try await f.run().slots.compactMap(\.terminal) == terminals(session))
        }
    }

    @Test func aLimitThatIsStillThereLeavesTheTab() async throws {
        try await withUnstarted { f, session in
            f.harness.provider.limit(to: 1)
            let tab = tabs(session)[2]
            await f.restart(tab)
            #expect(f.told.last??.text == "Nothing was started." && f.told.last??.step == .tryAgain && tabs(session)[2] === tab)
        }
    }

    /// Another Mac starts it while the question is up here, or at the same moment, also when its
    /// command is over by then.
    @Test(arguments: ["question", "sending", "over"]) func twoMacsStartATabOnce(moment: String) async throws {
        try await withUnstarted { f, session in
            let other = try f.harness.otherMac(), tab = tabs(session)[1], slot = try #require(tab.runSlot)
            await f.restart(tab)
            if moment == "question" { try await f.restartElsewhere(other, slot: slot) } else {
                f.beforeRestart = {
                    try? await f.restartElsewhere(other, slot: slot)
                    if moment == "over" { try? await f.endOnServer(slot: slot) }
                }
            }
            try await f.confirm()
            #expect(f.typed == World.typed && f.told == [nil] && f.restarts.count == (moment == "question" ? 0 : 1))
            #expect(try await f.run().slots.first { $0.slot == slot }?.terminal == tabs(session)[1].remote?.terminalID && tabs(session)[1] !== tab)
        }
    }

    @Test(arguments: [[Fate.loseAnswer], [.drop], [.drop, .loseAnswer, .drop]])
    func aStartWhoseAnswerIsLostTypesOnce(fates: [Fate]) async throws {
        try await withUnstarted { f, session in
            f.fates = fates
            await f.restart(tabs(session)[1])
            try await f.confirm()
            #expect(f.typed == World.typed && f.told == [nil] && f.restarts.count == fates.count + 1 && f.restarts.allSatisfy { $0 == f.restarts[0] })
        }
    }

    /// Also for an approved Project, the next click asks.
    @Test func anUnclearStartSaysSo() async throws {
        try await withUnstarted(remembers: true) { f, session in
            f.fates = Array(repeating: .drop, count: 1 + ProjectRunOpenState.mostRepeats)
            await f.restart(tabs(session)[1])
            #expect(f.told.last??.message == "The terminal may have started on cameron. Choose Start again to look.")
            await f.restart(tabs(session)[1])
            #expect(f.questions.first?.mayHaveRun == true && f.typed.count == 1)
        }
    }

    @Test func closingItRemovesItsPlace() async throws {
        try await withUnstarted { f, session in
            let tab = tabs(session)[1], slot = try #require(tab.runSlot)
            f.store.closeTab(id: tab.id)
            await f.finish(\.runPlaceTask)
            #expect(try await f.run().slots.map(\.title) == ["Server", "Shell"] && !f.w.calls.kinds.contains("forget"))
            // One that another Mac started meanwhile isn't touched, also when it is over by now.
            let last = tabs(session)[1], other = try f.harness.otherMac(), place = try #require(last.runSlot)
            try await f.restartElsewhere(other, slot: place)
            try await f.endOnServer(slot: place)
            f.store.closeTab(id: last.id)
            await f.finish(\.runPlaceTask)
            #expect(try await f.run().slots.contains { $0.slot == place && $0.state == .exited } && slot != place)
            #expect(f.w.calls.kinds.count { $0 == "runRemoveSlot" } == 1)
        }
    }

    /// The Session closes: every place stays, and the next Open has the Tab again. It can't say why.
    @Test func itComesBackWithTheNextOpen() async throws {
        try await withUnstarted { f, session in
            #expect(!f.w.calls.kinds.contains("runRemoveSlot"))
            try f.w.close(session)
            await f.finish(\.runPlaceTask)
            let again = try #require(await f.w.open()).get()
            #expect(again.attached && !f.w.calls.kinds.contains("runRemoveSlot"))
            try #require(tabs(again.session).map(\.titleOverride) == ["Server", "Tests", "Shell"])
            #expect(tabs(again.session)[1].remote?.stripText == "Not started on cameron.")
            #expect(tabs(again.session)[1].projectStartupCommand == "swift test")
            await f.restart(tabs(again.session)[1])
            try await f.confirm()
            #expect(f.typed == World.typed && terminals(again.session).count == 2)
        }
    }

    /// All others ended, so it can't be started alone.
    @Test func whenTheProjectIsOverItSaysThat() async throws {
        try await withUnstarted { f, session in
            try f.end(tabs(session)[0])
            #expect(f.store.isRunOver(session) && !f.store.remoteTabOffers(for: tabs(session)[1]).restart)
            tabs(session)[1].remote?.noteProjectEnd(.ended)
            #expect(tabs(session)[1].remote?.stripText == "This Project isn't running on cameron any more. Choose File › Start Project Again.")
        }
    }

    // MARK: - Two Macs

    @Test func restartOnTwoMacsMakesOneTerminal() async throws {
        try await withOpen { f, session in
            let other = try f.harness.otherMac()
            let tab = tabs(session)[0], slot = try #require(tab.runSlot)
            try f.end(tab)
            await f.restart(tab)
            // The other one is faster, while the question is up here.
            try await f.restartElsewhere(other, slot: slot)
            try await f.confirm()
            #expect(f.typed == World.typed + ["make serve\n"] && f.restarts.isEmpty && f.told == [nil])
            #expect(try await f.run().slots.first { $0.slot == slot }?.terminal == tabs(session)[0].remote?.terminalID)
            // And at the same moment.
            let again = tabs(session)[0]
            try f.end(again)
            f.beforeRestart = { try? await f.restartElsewhere(other, slot: slot) }
            await f.restart(again)
            try await f.confirm()
            #expect(f.typed.count == 4 && f.restarts.count == 1 && f.told == [nil, nil])
            #expect(try await f.run().slots.first { $0.slot == slot }?.terminal == tabs(session)[0].remote?.terminalID)
        }
    }

    /// The other one's command is over already, so nothing there runs any more.
    @Test func aSecondMacAfterAShortCommandRunsNothing() async throws {
        try await withOpen { f, session in
            let other = try f.harness.otherMac()
            let tab = tabs(session)[0], slot = try #require(tab.runSlot)
            try f.end(tab)
            f.beforeRestart = {
                try? await f.restartElsewhere(other, slot: slot)
                try? await f.endOnServer(slot: slot)
            }
            await f.restart(tab)
            try await f.confirm()
            #expect(f.typed.count == 3 && f.told == [nil])
            let shown = tabs(session)[0]
            let there = try await f.run().slots.first { $0.slot == slot }?.terminal
            #expect(shown !== tab && shown.remote?.terminalID == there && f.restarts.count == 1)
        }
    }

    /// Two Windows with a Tab on the same place.
    @Test func twoTabsOfOnePlaceMakeOneTerminal() async throws {
        try await withOpen { f, session in
            let first = tabs(session)[0], pane = session.tree.allPanes[0]
            let server = try #require(first.remote?.server), id = try #require(first.remote?.terminalID)
            let second = try #require(pane.addRemoteTab(f.store.remoteTabSpecFactory(server, .runMember(terminalID: id)), select: false))
            second.runSlot = first.runSlot
            try f.end(first)
            f.showAsEnded(second)
            await f.restart(first)
            await f.restart(second)
            let questions = f.questions
            #expect(questions.count == 2)
            for question in questions { f.store.confirmRestart(questionID: question.id, runsCommand: true) }
            await f.finish(\.runRestartTask)
            #expect(f.typed.count == 3 && f.restarts.count == 1 && f.told == [nil, nil])
            #expect(terminals(session).count == 3 && Set(terminals(session)).count == 3, "one Tab for each terminal")
        }
    }

    // MARK: - A lost answer

    @Test(arguments: [[Fate.loseAnswer], [.drop], [.loseAnswer, .loseAnswer], [.drop, .loseAnswer, .drop]])
    func aRestartWhoseAnswerIsLostTypesOnce(fates: [Fate]) async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[0], slot = try #require(tab.runSlot)
            try f.end(tab)
            f.fates = fates
            await f.restart(tab)
            try await f.confirm()
            #expect(f.typed == World.typed + ["make serve\n"] && f.told == [nil])
            #expect(f.restarts.count == fates.count + 1 && Set(f.restarts.map(\.requestID)).count == 1 && f.restarts.allSatisfy { $0 == f.restarts[0] })
            #expect(try await f.run().slots.first { $0.slot == slot }?.terminal == tabs(session)[0].remote?.terminalID)
        }
    }

    /// The command is over before the repeat arrives, so only its id keeps it from running again.
    @Test func aShortCommandIsNotRepeated() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[0], slot = try #require(tab.runSlot)
            try f.end(tab)
            f.fates = [.loseAnswer]
            f.beforeRestart = { if f.restarts.count == 2 { try? await f.endOnServer(slot: slot) } }
            await f.restart(tab)
            try await f.confirm()
            #expect(f.typed.count == 3 && f.restarts.count == 2 && f.told == [nil])
            let there = try await f.run().slots.first { $0.slot == slot }?.terminal
            #expect(tabs(session)[0].remote?.terminalID == there)
        }
    }

    /// The repeat was answered, and only the look after it failed: the terminal is there.
    @Test func aFailedLookAfterARepeatIsTriedAgain() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2]
            try f.end(tab)
            f.fates = [.drop]
            var failures = 1
            f.answer = { call in
                guard call.kind == "run", f.restarts.count == 2, failures > 0 else { return nil }
                failures -= 1
                return .failure(RunCallProxy.lost)
            }
            await f.restart(tab)
            #expect(failures == 0 && f.restarts.count == 2 && f.told == [nil] && tabs(session)[2] !== tab)
        }
    }

    enum Older: CaseIterable { case server, helper, noHelper }

    @Test(arguments: Older.allCases) func anOlderServerOrHelperGetsNoRepeat(older: Older) async throws {
        try await withOpen { f, session in
            f.isOldServer = older == .server
            if older != .server { f.w.calls.passRestartGuards(older == .helper ? false : nil) }
            let tab = tabs(session)[0]
            try f.end(tab)
            f.fates = [.loseAnswer]
            await f.restart(tab)
            try await f.confirm()
            // It did start, and the run says so.
            #expect(f.restarts.count == 1 && f.typed.count == 3 && f.told == [nil] && tabs(session)[0] !== tab)
        }
    }

    @Test func aLostAnswerIsReadNotRepeated() async throws {
        try await withOpen { f, session in
            f.isOldServer = true
            let tab = tabs(session)[0]
            try f.end(tab)
            f.fates = [.drop]
            await f.restart(tab)
            let before = f.w.calls.kinds.count
            try await f.confirm()
            #expect(f.restarts.count == 1 && f.clock.polls == ProjectRunOpenState.mostPolls)
            #expect(f.w.calls.kinds.dropFirst(before).count { $0 == "run" } == 2 + ProjectRunOpenState.mostPolls)
            #expect(f.told.last??.message == "Batty got no clear answer from cameron, so the terminal may have started again. Choose Restart again to look.")
            #expect(tabs(session)[0] === tab && f.typed == World.typed)
        }
    }

    /// It arrived late, and its command is over. The next click shows that, and runs nothing.
    @Test func aSecondClickAfterALostAnswerLooksFirst() async throws {
        try await withOpen(remembers: true) { f, session in
            f.isOldServer = true
            let tab = tabs(session)[0], slot = try #require(tab.runSlot)
            try f.end(tab)
            f.fates = [.drop]
            await f.restart(tab)
            try await f.confirm()
            #expect(f.told.count == 1 && f.told[0] != nil)
            let late = try #require(f.restarts.first)
            guard case .success = await f.harness.call(.runRestartSlot(f.harness.target, projectID: f.projectID, slot: slot, late)) else { throw CancellationError() }
            try await f.endOnServer(slot: slot)
            await f.restart(tab)
            #expect(f.restarts.count == 1 && f.typed.count == 3 && f.questions.isEmpty && f.told.last == .some(nil) && tabs(session)[0] !== tab)
        }
    }

    /// Nothing is there yet. An approval doesn't count then: it may have run.
    @Test func afterAnUnclearRestartTheUserIsAlwaysAsked() async throws {
        try await withOpen(remembers: true) { f, session in
            let tab = tabs(session)[0]
            try f.end(tab)
            f.fates = Array(repeating: .drop, count: 1 + ProjectRunOpenState.mostRepeats)
            await f.restart(tab)
            #expect(f.restarts.count == 1 + ProjectRunOpenState.mostRepeats && f.told.last??.step == ProjectRunProblem.Step.none && f.typed == World.typed)
            await f.restart(tab)
            #expect(try #require(f.questions.first).notes == ["The last Restart got no clear answer, so the command may have run already."])
            try await f.confirm()
            #expect(f.typed.count == 3 && f.store.unclearRestarts.isEmpty)
        }
    }

    /// The server or the helper that would repeat it safely was replaced by an older one, or the other way round.
    @Test(arguments: [true, false]) func aServerReplacedDuringTheRestartGetsNoRepeat(getsOlder: Bool) async throws {
        try await withOpen { f, session in
            f.isOldServer = !getsOlder
            let tab = tabs(session)[0]
            try f.end(tab)
            f.fates = [.drop]
            f.beforeRestart = { f.isOldServer = getsOlder }
            await f.restart(tab)
            try await f.confirm()
            #expect(f.restarts.count == 1 && f.told.last??.title == "Batty got no clear answer from cameron, so the terminal may have started again.")
        }
    }

    @Test(arguments: [true, false]) func aRestartThatWasCutOffIsSaid(itStarted: Bool) async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[2], harness = f.harness
            try f.end(tab)
            f.answer = { call in
                guard call.kind == "runRestartSlot" else { return nil }
                if itStarted { _ = await harness.call(call) }
                return .failure(.runRefused(RunRefusal(error: "cut off", code: BelfryErrorCode.conflict, reason: RunRefusal.Reason.interrupted)))
            }
            await f.restart(tab)
            #expect(f.restarts.count == 1 && (tabs(session)[2] !== tab) == itStarted)
            #expect(f.told.last??.message == (itStarted ? nil : "The terminal may have started again on cameron. Choose Restart again to look."))
        }
    }

    // MARK: - What this Mac may not see

    /// The ended terminal's record is gone, so the server doesn't say whose the place is.
    @Test(arguments: [false, true]) func aPlaceWithoutARecordIsRestartedOnlyWhereItIsSafe(isOldServer: Bool) async throws {
        try await withOpen { f, session in
            f.isOldServer = isOldServer
            let tab = tabs(session)[2], id = try #require(tab.remote?.terminalID)
            try f.end(tab)
            guard case .success = await f.harness.call(.forget(f.harness.target, id: id)) else { throw CancellationError() }
            #expect(try await f.run().slots[2].visible == false)
            await f.restart(tab)
            #expect(f.restarts.map(\.replaces) == (isOldServer ? [] : [id]) && (tabs(session)[2] !== tab) == !isOldServer)
            #expect(f.told.last??.message == (isOldServer ? "cameron doesn't say any more which terminal \u{201C}Shell\u{201D} had, so Batty can't restart it. Nothing was started. Open a new Tab instead." : nil))
        }
    }

    @Test func anotherMacsHiddenTerminalIsNotReplaced() async throws {
        try await withOpen(permissions: [.controlOwn]) { f, session in
            let other = try f.harness.otherMac()
            let tab = tabs(session)[2], slot = try #require(tab.runSlot)
            try f.end(tab)
            try await f.restartElsewhere(other, slot: slot)
            await f.restart(tab)
            #expect(f.told.last??.title == "This Tab was started again on cameron, which doesn't let this Mac see its terminal." && f.restarts.isEmpty)
            // Over again, and still not seen: the server compares.
            let ids = await f.harness.provider.terminals().filter { $0.state == .running }.map(\.id)
            f.harness.provider.change(try #require(ids.last)) { $0.state = .exited(code: 0) }
            await f.restart(tab)
            #expect(f.restarts.count == 1 && tabs(session)[2] === tab && f.told.count == 2)
            #expect(f.told.last??.title == "This Tab was started again on cameron, which doesn't let this Mac see its terminal.")
            #expect(await f.harness.provider.terminals().count == 4)
        }
    }

    // MARK: - Commands that need a paste

    @Test func aCommandThatCanNotBePastedAnyMoreIsNotSent() async throws {
        let harness = try await EndToEndHarness(runs: true)
        do {
            let f = try Fixture(harness, tabs: [ProjectTab(title: "Loop", startupCommand: "a\tb"), ProjectTab(title: "Shell")])
            defer { f.w.tearDown() }
            f.w.calls.replaceHelper(passesStartIDs: false, passesInputNotTyped: true)
            _ = await f.w.open(answer: .run(rememberApproval: false))
            let session = try #require(f.w.sessions.first), tab = tabs(session)[0]
            try f.end(tab)
            await f.restart(tab)
            #expect(try #require(f.questions.first).obstacle == nil)
            f.w.calls.replaceHelper(passesStartIDs: false)
            try await f.confirm()
            let question = try #require(f.questions.first)
            #expect(question.title == "Restart \u{201C}Loop\u{201D} on cameron without its startup command?" && question.notes == ["The command has a tab character, which can't be typed on cameron."])
            #expect(f.restarts.isEmpty && f.told.isEmpty)
            // Whatever the button says.
            try await f.confirm(true)
            #expect(f.typed == ["a\tb\n"] && f.restarts.map(\.commands) == [false] && f.told == [nil])
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    // MARK: - Where it isn't offered

    @Test func restartIsOfferedOnlyWhereItCanWork() async throws {
        try await withOpen { f, session in
            let tab = tabs(session)[0], run = session.run
            try f.end(tab)
            @MainActor func offers() -> RemoteTabOffers { f.store.remoteTabOffers(for: tab) }
            #expect(offers().restart)
            tab.remote?.apply(RemoteTerminalSnapshot(terminalID: tab.remote?.terminalID, connection: .stopped(.gone)))
            #expect(offers().restart && !offers().forget)
            f.showAsEnded(tab)
            session.run = nil
            #expect(!offers().restart && offers().forget)
            session.run = run
            session.isEndingRun = true
            #expect(!offers().restart)
            session.isEndingRun = false
            tab.remote?.noteProjectEnd(.ended)
            #expect(!offers().restart && offers().forget)
            await f.restart(tab)
            #expect(f.told == [nil] && f.restarts.isEmpty)
            tab.remote?.noteProjectEnd(nil)
            // The last program ended, so the Project isn't running.
            for tab in tabs(session) { f.showAsEnded(tab) }
            #expect(!offers().restart && offers().forget)
        }
    }

    @Test func withTheFlagOffThereIsNoRestart() async throws {
        let harness = try await EndToEndHarness(runs: true)
        do {
            let w = try World(harness, projectRuns: false)
            defer { w.tearDown() }
            let session = try #require(await w.open(answer: .run(rememberApproval: false))).get().session
            let tab = tabs(session)[0]
            session.run = SessionRun(pin: harness.target.pin, projectID: w.id, runID: "run")
            // The others run, so nothing but the flag is in the way.
            for (index, tab) in tabs(session).enumerated() {
                tab.runSlot = "s\(index)"
                tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t\(index + 1)", connection: .live(.controller)))
            }
            tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .ended(exitCode: 0)))
            #expect(!w.store.remoteTabOffers(for: tab).restart && w.store.remoteTabOffers(for: tab).forget)
            w.store.requestRestart(tabID: tab.id)
            #expect(w.store.runRestartTask == nil && w.store.pendingRunRestarts.isEmpty)
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }
}
