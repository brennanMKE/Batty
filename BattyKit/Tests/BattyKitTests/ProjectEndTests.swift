// ProjectEndTests.swift

import AppKit
@testable import BattyKit
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Paces the wait until ended terminals are gone: each pause runs `onSleep` instead.
private nonisolated final class GoneClock: SchedulingClock, @unchecked Sendable {
    private let base = TestClock()
    private let lock = NSLock()
    private var count = 0
    private let onSleep: @Sendable (Int) async -> Void

    init(_ onSleep: @escaping @Sendable (Int) async -> Void) { self.onSleep = onSleep }

    var sleeps: Int { lock.withLock { count } }
    var now: Date { base.now }
    var uptime: Duration { base.uptime }
    func sleepStrictly(for duration: Duration) async { await sleep(for: duration) }
    func sleep(for duration: Duration) async {
        await onSleep(lock.withLock {
            count += 1
            return count
        })
    }
}

/// End Project (#1022): the store and its Sessions on the real gateway and a real `BelfryServer`
/// on 127.0.0.1. The Tabs have scripted channels, so none closes by its own exit.
@MainActor
struct ProjectEndTests {
    private typealias World = ProjectRunOpenWorld

    /// The Project "Batty" with the Tabs Server, Tests and Shell, started and open.
    @MainActor
    private final class Fixture {
        let harness: EndToEndHarness
        let w: World
        /// Answers a call in place of the server.
        let hook = RunCallHook()
        /// What the user was told, one for each End.
        var told: [ProjectRunProblem?] = []
        var store: AppStateStore { w.store }
        var key: ProjectRunKey { ProjectRunKey(projectID: w.id, pin: harness.target.pin) }
        var projectID: String { w.id.uuidString.lowercased() }
        var questions: [EndProjectRequest] { store.windows.flatMap(\.pendingProjectEnds) }
        var ends: Int { w.calls.kinds.count { $0 == "runEnd" } }

        init(_ harness: EndToEndHarness) throws {
            self.harness = harness
            let hook = hook
            w = try World(pin: harness.target.pin, calls: RunCallProxy { call in
                if let body = hook.body, let answer = await body(call) { return answer }
                return await harness.call(call)
            })
        }

        /// End Project, up to the question or its end.
        func request(from session: SessionRuntime? = nil) async {
            store.requestEndProject(key, from: session?.id) { [unowned self] in told.append($0) }
            await awaitTaskBounded(store.projectEndTask)
        }

        func confirm() async throws {
            store.confirmProjectEnd(questionID: try #require(questions.first).id)
            await awaitTaskBounded(store.projectEndTask)
        }

        func running() async -> [String] { await harness.provider.terminals().filter { $0.state == .running }.map(\.id).sorted() }

        func run() async throws -> RunStatus {
            guard case .success(.run(let run)) = await harness.call(.run(harness.target, projectID: projectID)) else { throw CancellationError() }
            return run
        }

        /// A Tab that a Mac adds with ⌘T.
        @discardableResult
        func add(_ name: String, by mac: EndToEndHarness.OtherMac? = nil) async throws -> String {
            let request = CreateTerminalRequest(labels: ["batty.project": projectID, "belfry.run": try await run().id, "belfry.slot": UUID().uuidString.lowercased()], description: name)
            let call = GatewayCall.create(harness.target, request)
            guard case .success(.created(let made, _)) = if let mac { await mac.call(call) } else { await harness.call(call) } else { throw CancellationError() }
            return made.id
        }
    }

    private func withOpen(permissions: DevicePermissions = .standard, _ body: (Fixture, SessionRuntime) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(permissions: permissions, runs: true)
        do {
            let f = try Fixture(harness)
            defer { f.w.tearDown() }
            _ = await f.w.open(answer: .run(rememberApproval: true))
            try await body(f, try #require(f.w.sessions.first))
            f.hook.body = nil
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs) }
    private func terminals(_ session: SessionRuntime) -> [String] { tabs(session).compactMap { $0.remote?.terminalID } }

    // MARK: - The whole Project

    @Test func oneConfirmationEndsEveryTerminal() async throws {
        try await withOpen { f, session in
            #expect(f.store.canEndProject(session))
            await f.request(from: session)
            let question = try #require(f.questions.first)
            #expect(question.summary.rows.map(\.name) == ["Server", "Tests", "Shell"] && question.reason == .asked)
            #expect(question.summary.title == "End \u{201C}Batty\u{201D} on cameron?" && question.summary.remarks.isEmpty)
            try await f.confirm()
            #expect(await f.running().isEmpty)
            #expect(f.w.sessions.isEmpty && f.questions.isEmpty && f.told == [nil] && f.ends == 1)
            #expect(try await f.run().state == .ended)
            // Its records are gone too, nothing is left to reconnect, and the saved Project is as it was.
            #expect(await f.harness.provider.terminals().isEmpty)
            #expect(f.store.lastClosedRemoteTab == nil && f.store.pendingProjectEnds.isEmpty && f.store.projectRunTurns.waitingCount == 0)
            #expect(try f.w.stored().layout.panes[0].tabs.count == 3)
        }
    }

    @Test func nothingIsSentBeforeTheConfirmation() async throws {
        try await withOpen { f, session in
            let before = f.w.calls.calls.count, alive = await f.running()
            await f.request(from: session)
            #expect(Set(f.w.calls.kinds.dropFirst(before)).isSubset(of: ["run", "terminals", "device"]) && f.questions.count == 1)
            // The question is up, and a second click brings it forward.
            var broughtForward = 0
            f.store.windowActivationObserver = { _ in broughtForward += 1 }
            await f.request(from: session)
            #expect(f.questions.count == 1 && broughtForward == 1 && f.told.isEmpty)
            #expect(await f.running() == alive && f.ends == 0 && f.w.sessions.count == 1)
        }
    }

    @Test func cancelEndsNothing() async throws {
        try await withOpen { f, session in
            let alive = await f.running()
            await f.request(from: session)
            let question = try #require(f.questions.first)
            f.store.cancelProjectEnd(questionID: question.id)
            #expect(f.questions.isEmpty && f.told == [nil] && f.store.pendingProjectEnds.isEmpty)
            // The button of a question that is gone does nothing.
            f.store.confirmProjectEnd(questionID: question.id)
            await awaitTaskBounded(f.store.projectEndTask)
            // Nor does it when the Window closes with the question.
            await f.request(from: session)
            let window = try f.w.f.window(of: session)
            let other = f.store.openWindowRuntime(for: WindowID())
            f.store.removeWindow(id: window.id)
            #expect(f.questions.isEmpty && f.told == [nil, nil] && other.pendingProjectEnds.isEmpty && f.store.pendingProjectEnds.isEmpty)
            #expect(await f.running() == alive && f.ends == 0)
        }
    }

    /// While the server is asked, before the question and after it.
    @Test(arguments: [false, true]) func cancelOfTheWaitSendsNothing(isConfirmed: Bool) async throws {
        try await withOpen { f, session in
            let reached = AsyncMailbox<Void>(), go = AsyncMailbox<Void>()
            if isConfirmed { await f.request(from: session) }
            f.hook.body = { call in
                guard call.kind == "device" else { return nil }
                reached.put(())
                _ = await go.next()
                return nil
            }
            if isConfirmed {
                f.store.confirmProjectEnd(questionID: try #require(f.questions.first).id)
            } else {
                f.store.requestEndProject(f.key, from: session.id) { f.told.append($0) }
            }
            _ = await reached.next()
            let sheet = try #require(await opening(f))
            #expect(sheet.title == "Asking cameron about \u{201C}Batty\u{201D}\u{2026}")
            f.store.cancelProjectOpening(requestID: sheet.id)
            #expect(f.told == [nil] && f.w.openings.isEmpty)
            go.put(())
            await awaitTaskBounded(f.store.projectEndTask)
            #expect(f.ends == 0 && f.questions.isEmpty && f.w.sessions.count == 1 && f.told.count == 1)
            #expect(await f.running().count == 3)
        }
    }

    /// The sheet that comes up after a second.
    private func opening(_ f: Fixture) async -> ProjectOpeningRequest? {
        // Its task sleeps by then.
        await awaitTaskBounded(Task {})
        let sheet = f.store.pendingProjectEnds.values.first?.openingSheet
        await f.w.clock.advance(by: .seconds(1))
        await awaitTaskBounded(sheet)
        return f.w.openings.first
    }

    @Test func addedAndOlderTerminalsEndToo() async throws {
        try await withOpen { f, session in
            let added = try await f.add("Extra")
            f.harness.provider.add("old", creator: f.harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": f.projectID, "batty.slot": "0.1"])
            await f.request(from: session)
            #expect(try #require(f.questions.first).summary.rows.map(\.id).suffix(2) == [added, "old"])
            try await f.confirm()
            #expect(await f.running().isEmpty && f.told == [nil] && f.w.sessions.isEmpty)
        }
    }

    // MARK: - What changed while the question was up

    @Test func aTerminalThatJoinedShowsTheSheetAgain() async throws {
        try await withOpen { f, session in
            await f.request(from: session)
            let first = try #require(f.questions.first)
            try await f.add("Extra")
            try await f.confirm()
            let second = try #require(f.questions.first)
            #expect(second.id != first.id && second.reason == .changed && second.summary.rows.map(\.name) == ["Server", "Tests", "Shell", "Extra"])
            #expect(f.ends == 0 && f.told.isEmpty)
            #expect(await f.running().count == 4)
            // The first one's button can't answer the second.
            f.store.confirmProjectEnd(questionID: first.id)
            f.store.cancelProjectEnd(questionID: first.id)
            #expect(f.questions == [second])
            try await f.confirm()
            #expect(await f.running().isEmpty && f.ends == 1 && f.w.sessions.isEmpty)
        }
    }

    /// After the last look, so that the server refuses.
    @Test func aTerminalThatJoinsAtTheLastMomentIsNotEnded() async throws {
        try await withOpen { f, session in
            await f.request(from: session)
            f.hook.body = { call in
                guard call.kind == "runEnd", f.ends == 1 else { return nil }
                _ = try? await f.add("Extra")
                return nil
            }
            try await f.confirm()
            #expect(f.questions.first?.reason == .changed && f.questions.first?.summary.rows.count == 4 && f.ends == 1)
            #expect(await f.running().count == 4 && f.w.sessions.first?.isEndingRun == false)
        }
    }

    @Test func aProjectStartedAgainMeanwhileIsNotEnded() async throws {
        try await withOpen { f, session in
            await f.request(from: session)
            let first = try #require(f.questions.first)
            _ = await f.harness.call(.runEnd(f.harness.target, projectID: f.projectID, membersRevision: first.summary.revision))
            let project = try f.w.stored(), harness = f.harness
            let opener = ProjectRunOpener(projectID: project.id, server: RemoteServerRef(pin: f.key.pin, name: "cameron"), calls: RunCallProxy { await harness.call($0) }, clock: PollClock()) { _ in }
            _ = await opener.look()
            guard case .running(let again) = await opener.start(try ProjectRunDefinition.make(project), of: project) else { throw CancellationError() }
            #expect(again.run.membersRevision == first.summary.revision, "the revision alone would fit")
            try await f.confirm()
            let second = try #require(f.questions.first)
            #expect(second.reason == .changed && second.summary.runID == again.run.id && f.ends == 0)
            f.store.cancelProjectEnd(questionID: second.id)
            #expect(await f.running().count == 3)
        }
    }

    /// Started again between Batty's last read and its End. Both runs have the same revision, so
    /// only the run's id in the End protects the new one. Nothing has to say first that the server
    /// knows it: an older one ignores it.
    @Test(arguments: [true, false]) func aProjectStartedAgainAfterTheLastReadIsNotEnded(isKnown: Bool) async throws {
        try await withOpen { f, session in
            await f.request(from: session)
            let first = try #require(f.questions.first), project = try f.w.stored(), harness = f.harness
            f.hook.body = { call in
                guard call.kind == "runEnd", f.ends == 1 else { return nil }
                _ = await harness.call(.runEnd(harness.target, projectID: f.projectID, membersRevision: first.summary.revision))
                let opener = ProjectRunOpener(projectID: project.id, server: RemoteServerRef(pin: f.key.pin, name: "cameron"), calls: RunCallProxy { await harness.call($0) }, clock: PollClock()) { _ in }
                _ = await opener.look()
                _ = await opener.start(try! ProjectRunDefinition.make(project), of: project)
                guard !isKnown, case .runEnd(let target, let id, let revision, _) = call else { return nil }
                return await harness.call(.runEnd(target, projectID: id, membersRevision: revision))
            }
            let asked = f.w.calls.calls.count
            try await f.confirm()
            #expect(!f.w.calls.kinds.dropFirst(asked).contains("info"))
            let named = f.w.calls.calls.compactMap { if case .runEnd(_, _, _, let run) = $0 { run } else { nil } }
            #expect(named == [first.summary.runID])
            guard isKnown else {
                // As with every older server: nothing there tells the two runs apart.
                #expect(f.ends == 1 && f.told == [nil])
                return
            }
            #expect(f.told.isEmpty)
            let second = try #require(f.questions.first)
            #expect(second.reason == .changed && second.summary.runID != first.summary.runID && second.summary.revision == first.summary.revision)
            #expect(await f.running().count == 3 && f.w.sessions.count == 1)
            f.store.cancelProjectEnd(questionID: second.id)
        }
    }

    // MARK: - What stays

    @Test func whatMayNotBeEndedStaysAndIsNamed() async throws {
        try await withOpen { f, session in
            let deploy = try await f.add("Deploy", by: try f.harness.otherMac())
            try f.w.close(session)
            let session = try #require(await f.w.open()).get().session
            #expect(terminals(session).last == deploy)
            await f.request(from: session)
            let summary = try #require(f.questions.first).summary
            #expect(summary.rows.map(\.name) == ["Server", "Tests", "Shell"] && summary.remarks == [
                "1 terminal keeps running, since cameron doesn't let this Mac end it: Deploy.", "The Session stays open with its other Tab.",
            ])
            try await f.confirm()
            #expect(f.told.map { $0?.message } == ["1 terminal of \u{201C}Batty\u{201D} still runs on cameron: Deploy. cameron doesn't let this Mac end it."])
            #expect(await f.running() == [deploy])
            #expect(f.w.sessions.first === session && terminals(session) == [deploy] && f.store.canEndProject(session) && !session.isEndingRun)
            // What ended gave up its place, so the next Open doesn't show it as ended.
            let run = try await f.run()
            #expect(run.state == .running && run.slots.map(\.terminal) == [deploy])
            await f.request(from: session)
            #expect(f.told.last??.title == "cameron doesn't let this Mac end this Project's terminals." && f.ends == 1)
        }
    }

    /// It has the Project's label, and the server didn't let it into the run.
    @Test func aTerminalBesideTheRunIsNamedBeforeAndAfter() async throws {
        try await withOpen { f, session in
            f.harness.provider.add("old", creator: .device(name: "iMac", keyHash: "other"), replay: Data(), outputOffset: 0, labels: ["batty.project": f.projectID])
            f.harness.provider.change("old") { $0.description = "Deploy" }
            await f.request(from: session)
            #expect(try #require(f.questions.first).summary.remarks == ["1 terminal keeps running, since cameron doesn't let this Mac end it: Deploy."])
            try await f.confirm()
            #expect(f.told.map { $0?.title } == ["1 terminal of \u{201C}Batty\u{201D} still runs on cameron: Deploy."])
            #expect(await f.running() == ["old"] && f.w.sessions.isEmpty && f.ends == 1)
        }
    }

    @Test func anotherMacsTerminalsEndWithThePermission() async throws {
        try await withOpen(permissions: [.controlOwn, .observeOthers, .controlOthers]) { f, session in
            let theirs = try await f.add("Theirs", by: try f.harness.otherMac())
            f.harness.provider.change(theirs) { ($0.controller, $0.controlledBy) = ("MacBook", $0.creator) }
            await f.request(from: session)
            #expect(try #require(f.questions.first).summary.rows.first?.detail == "Controlled from MacBook \u{00B7} Can't tell whether something is running")
            try await f.confirm()
            #expect(await f.running().isEmpty && f.told == [nil])
        }
    }

    @Test func localTabsKeepTheSession() async throws {
        try await withOpen { f, session in
            let window = try f.w.f.window(of: session)
            window.setSelectedSession(id: session.id)
            let local = try #require(f.store.newLocalTab(in: window))
            await f.request(from: session)
            #expect(try #require(f.questions.first).summary.remarks == ["The Session stays open with its other Tab."])
            try await f.confirm()
            #expect(f.w.sessions.first === session && tabs(session).map(\.id) == [local.id] && f.told == [nil])
            #expect(!f.store.canEndProject(session) && !f.store.canDetach(session), "what it showed is over")
            #expect(!f.w.calls.kinds.contains("runRemoveSlot"))
        }
    }

    @Test func anotherProjectIsUntouched() async throws {
        try await withOpen { f, session in
            let harness = f.harness
            var site = try f.w.stored()
            site.id = UUID()
            let opener = ProjectRunOpener(projectID: site.id, server: RemoteServerRef(pin: f.key.pin, name: "cameron"), calls: RunCallProxy { await harness.call($0) }, clock: PollClock()) { _ in }
            _ = await opener.look()
            guard case .running(let other) = await opener.start(try ProjectRunDefinition.make(site), of: site) else { throw CancellationError() }
            f.harness.provider.add("alone", creator: f.harness.creator, replay: Data(), outputOffset: 0)
            await f.request(from: session)
            try await f.confirm()
            #expect(await f.running() == (other.run.slots.compactMap(\.terminal) + ["alone"]).sorted())
        }
    }

    // MARK: - While they go

    @Test func theLastTabThatClosesByItselfSendsNothing() async throws {
        try await withOpen { f, session in
            await f.request(from: session)
            let store = f.store, all = tabs(session), harness = f.harness
            f.hook.body = { call in
                guard call.kind == "runEnd" else { return nil }
                let answer = await harness.call(call)
                // Their exits arrive before the answer.
                for tab in all {
                    tab.remoteBridge?.noteEndAsked(true)
                    store.closeTab(id: tab.id)
                }
                return answer
            }
            try await f.confirm()
            await awaitTaskBounded(f.store.runPlaceTask)
            #expect(f.w.sessions.isEmpty && f.told == [nil] && !f.w.calls.kinds.contains("runRemoveSlot"))
        }
    }

    @Test func anOpenRightAfterAnEndAdoptsNothing() async throws {
        try await withOpen { f, session in
            let old = await f.running(), waiting = AsyncMailbox<Void>(), go = AsyncMailbox<Void>()
            f.harness.provider.delayExits(of: Set(old))
            f.store.remoteForgetClock = GoneClock { _ in
                waiting.put(())
                _ = await go.next()
            }
            await f.request(from: session)
            f.store.confirmProjectEnd(questionID: try #require(f.questions.first).id)
            let end = f.store.projectEndTask
            _ = await waiting.next()
            #expect(f.w.sessions.isEmpty, "the Session is gone at once")
            #expect(await f.running() == old)
            // Nothing gives up its turn before they are gone.
            var again: ProjectRunProblem?
            f.store.requestEndProject(f.key) { again = $0 }
            f.store.cancelProjectEnd(id: try #require(f.store.pendingProjectEnds.keys.first))
            #expect(again?.title == "cameron is still ending this Project." && f.store.pendingProjectEnds.count == 1)
            var opened: ProjectOpenOutcome?
            f.store.requestOpenProject(id: f.w.id, completion: { opened = $0 })
            await awaitTerminalStatePublish(maxTurns: 400) { f.store.projectRunTurns.waitingCount == 1 }
            #expect(opened == nil && f.w.starts == 1)
            f.harness.provider.finishExits()
            go.put(())
            await awaitTaskBounded(end)
            await awaitTaskBounded(f.store.projectOpenTask)
            let session = try #require(opened).get().session
            #expect(f.w.starts == 2 && Set(terminals(session)).isDisjoint(with: old) && terminals(session).count == 3)
            #expect(!f.w.calls.calls.contains { if case .runStart(_, _, let request) = $0 { request.adopt == true } else { false } })
        }
    }

    @Test func aTerminalThatDoesNotEndIsNamed() async throws {
        try await withOpen { f, session in
            let clock = GoneClock { _ in }
            f.store.remoteForgetClock = clock
            f.harness.provider.delayExits(of: [terminals(session)[1]])
            await f.request(from: session)
            try await f.confirm()
            #expect(f.told.map { $0?.title } == ["\u{201C}Tests\u{201D} hasn't ended yet on cameron."] && clock.sleeps == 11)
            #expect(f.w.sessions.isEmpty && f.store.pendingProjectEnds.isEmpty)
        }
    }

    // MARK: - A server that doesn't answer

    @Test func anAbsentServerEndsNothing() async throws {
        try await withOpen { f, session in
            let away = GatewayCallError.transport(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "")
            f.hook.body = { _ in .failure(away) }
            await f.request(from: session)
            #expect(f.told.last??.message == "Can't reach cameron. Nothing was ended." && f.told.last??.step == .tryAgain)
            // It went away while the question was up.
            f.hook.body = nil
            await f.request(from: session)
            f.hook.body = { _ in .failure(away) }
            try await f.confirm()
            #expect(f.told.last??.message == "Can't reach cameron. Nothing was ended." && f.told.count == 2 && f.ends == 0)
            #expect(await f.running().count == 3 && f.w.sessions.count == 1)
        }
    }

    @Test(arguments: [true, false]) func aServerThatGoesAwayMidwayPromisesNothing(itWorked: Bool) async throws {
        try await withOpen { f, session in
            await f.request(from: session)
            let harness = f.harness, polls = PollClock()
            f.store.projectRunClock = polls
            f.hook.body = { call in
                guard f.ends == 1 else { return nil }
                if call.kind == "runEnd", itWorked { _ = await harness.call(call) }
                return .failure(RunCallProxy.lost)
            }
            try await f.confirm()
            #expect(f.told.map { $0?.message } == ["Batty got no clear answer from cameron, so the Project may have ended there. Nothing more was sent. Look again when cameron answers."])
            #expect(f.ends == 1 && polls.polls == 9 && f.w.sessions.count == 1 && !session.isEndingRun && f.store.pendingProjectEnds.isEmpty)
            #expect(await f.running().count == (itWorked ? 0 : 3))
        }
    }

    /// The End worked, nobody could tell, and its terminals are still going when the server answers again.
    @Test(arguments: [true, false]) func anOpenAfterAnUnclearEndAdoptsNothing(theyEnd: Bool) async throws {
        try await withOpen { f, session in
            let old = await f.running(), harness = f.harness
            f.harness.provider.delayExits(of: Set(old))
            await f.request(from: session)
            f.hook.body = { call in
                guard f.ends > 0 else { return nil }
                if call.kind == "runEnd" { _ = await harness.call(call) }
                return .failure(RunCallProxy.lost)
            }
            try await f.confirm()
            f.hook.body = nil
            #expect(f.told.count == 1 && f.store.leftProjectEnds[f.key]?.terminals == Set(old))
            try f.w.close(session)
            func message(_ outcome: ProjectOpenOutcome?) -> String? {
                if case .failure(let error)? = outcome { error.localizedDescription } else { nil }
            }
            #expect(message(await f.w.open())?.contains("cameron is still ending this Project.") == true)
            var attached: Result<AppStateStore.ProjectOpenResult, Error>?
            f.store.requestAttach(f.key) { attached = $0 }
            await awaitTaskBounded(f.store.projectAttachTask)
            #expect(message(attached)?.contains("cameron is still ending this Project.") == true)
            await f.request()
            #expect(f.told.last??.title == "cameron is still ending this Project.")
            #expect(f.w.sessions.isEmpty && f.w.starts == 1 && f.ends == 1)
            if theyEnd {
                f.harness.provider.finishExits()
            } else {
                // They stay longer than any signal takes.
                await (f.store.projectRunClock as? PollClock)?.base.advance(by: AppStateStore.leftEndLimit)
            }
            let again = await f.w.open()
            #expect(f.store.leftProjectEnds.isEmpty)
            if theyEnd {
                #expect(Set(terminals(try #require(again).get().session)).isDisjoint(with: old))
            } else {
                // Batty doesn't hold them back any more. The server does: it takes none that it is ending.
                #expect(message(again)?.contains("cameron is still ending this Project.") == true && f.w.sessions.isEmpty && f.w.starts == 1)
            }
        }
    }

    @Test func aLostAnswerOfAnEndThatWorkedClosesTheSession() async throws {
        try await withOpen { f, session in
            await f.request(from: session)
            let harness = f.harness
            f.hook.body = { call in
                guard call.kind == "runEnd" else { return nil }
                _ = await harness.call(call)
                return .failure(RunCallProxy.lost)
            }
            try await f.confirm()
            #expect(f.told == [nil] && f.ends == 1 && f.w.sessions.isEmpty)
        }
    }

    /// The End never arrived, and the server that comes back is another one on the same files.
    @Test func aServerThatRestartedMeanwhileIsReadAgain() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "runs-\(UUID().uuidString).json", directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: file) }
        let first = try await EndToEndHarness(runs: true, runsFile: file)
        var second: EndToEndHarness?
        do {
            let f = try Fixture(first)
            defer { f.w.tearDown() }
            _ = await f.w.open(answer: .run(rememberApproval: false))
            let session = try #require(f.w.sessions.first)
            await f.request(from: session)
            let restarted = try await EndToEndHarness(runs: true, runsFile: file, after: first, keepsTerminals: true)
            second = restarted
            f.hook.body = { call in
                guard f.ends > 0 else { return nil }
                if call.kind == "runEnd", f.ends == 1 { return .failure(RunCallProxy.lost) }
                return await restarted.call(call)
            }
            try await f.confirm()
            let question = try #require(f.questions.first)
            #expect(question.reason == .unanswered && question.summary.rows.count == 3 && f.told.isEmpty && f.ends == 1)
            try await f.confirm()
            #expect(f.ends == 2 && f.told == [nil] && f.w.sessions.isEmpty)
            #expect(await f.running().isEmpty)
            f.hook.body = nil
        } catch {
            await second?.shutdown()
            await first.shutdown()
            throw error
        }
        await second?.shutdown()
        await first.shutdown()
    }

    /// The user stops waiting after the End went out: it may work, so that is said, and then it does.
    @Test func cancelAfterTheEndWasSentSaysSo() async throws {
        try await withOpen { f, session in
            await f.request(from: session)
            let reached = AsyncMailbox<Void>(), go = AsyncMailbox<Void>()
            f.hook.body = { call in
                guard call.kind == "runEnd" else { return nil }
                reached.put(())
                _ = await go.next()
                return nil
            }
            f.store.confirmProjectEnd(questionID: try #require(f.questions.first).id)
            _ = await reached.next()
            let sheet = try #require(await opening(f))
            #expect(sheet.title == "Ending \u{201C}Batty\u{201D} on cameron\u{2026}")
            f.store.cancelProjectOpening(requestID: sheet.id)
            #expect(f.told.map { $0?.title } == ["Batty got no clear answer from cameron, so the Project may have ended there."] && f.w.sessions.count == 1)
            go.put(())
            await awaitTaskBounded(f.store.projectEndTask)
            #expect(f.told.count == 1 && f.w.sessions.isEmpty && f.w.openings.isEmpty && f.store.pendingProjectEnds.isEmpty)
        }
    }

    @Test func turningRemoteTerminalsOffSendsNothing() async throws {
        try await withOpen { f, session in
            await f.request(from: session)
            f.w.f.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            let before = f.w.calls.calls.count
            try await f.confirm()
            #expect(f.w.calls.calls.count == before && f.told == [nil] && f.questions.isEmpty)
            f.w.f.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            await f.request(from: session)
            f.w.f.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            f.store.dropStaleListedEnds()
            #expect(f.questions.isEmpty && f.told == [nil, nil] && f.ends == 0)
        }
    }

    // MARK: - The sign-in, the words and the rest

    @Test func aPendingSignInComesFirst() async throws {
        let signIn = GatewaySignInNeeded(account: FakeOIDCServer.account, serverName: "cameron", recent: true, appUnavailable: false)
        let hook = RunCallHook()
        let w = try World(pin: "aa11", calls: RunCallProxy { await hook.body?($0) ?? .failure(.signInRequired(signIn)) })
        defer { w.tearDown() }
        let kit = SignInKit(), key = ProjectRunKey(projectID: w.id, pin: "aa11"), projectID = w.id.uuidString.lowercased()
        w.store.accountSignIn = kit.store
        var told: [ProjectRunProblem?] = []
        func request() async {
            w.store.requestEndProject(key) { told.append($0) }
            await awaitTaskBounded(w.store.projectEndTask)
        }
        await request()
        #expect(told.last??.step == .signIn && kit.presenter.urls.isEmpty)
        #expect(told.last??.message == "cameron needs a recent sign-in to do that. Nothing was ended.")
        hook.body = { call in
            switch call {
            case .info: return .success(.info(ServerInfo(name: "cameron", serverVersion: "1", keyHash: "aa11", account: FakeOIDCServer.account, platform: EndToEndHarness.platform, capabilities: [])))
            case .run:
                var run = RunningProjectFixtures.run([RunningProjectFixtures.running("a", "Web")])
                run.projectId = projectID
                return .success(.run(run))
            case .terminals: return .success(.terminals([RunningProjectFixtures.info("t-a")]))
            case .device: return .success(.device(DeviceInfo(deviceName: "Mac", keyHash: "me", permissions: ["controlOwn", "controlOthers"])))
            default: return nil
            }
        }
        kit.presenter.cancels = true
        let before = w.calls.calls.count
        await request()
        #expect(told.count == 2 && told[1] == nil && kit.presenter.urls.count == 1 && w.calls.kinds.dropFirst(before) == ["info"])
        kit.presenter.cancels = false
        await request()
        #expect(kit.presenter.urls.count == 2 && w.store.windows.flatMap(\.pendingProjectEnds).first?.summary.rows.map(\.name) == ["Web"])
    }

    @Test func tryAgainAsksAgain() async throws {
        try await withOpen { f, session in
            f.hook.body = { _ in .failure(RunCallProxy.lost) }
            var shown: [String] = []
            ProjectOpenPresenter.end(sessionID: session.id, in: f.store, showProblem: { problem, answer in
                shown.append(problem.text)
                if shown.count == 2 { f.hook.body = nil }
                answer(.tryAgain)
            })
            for _ in 0..<3 { await awaitTaskBounded(f.store.projectEndTask) }
            #expect(shown == ["Nothing was ended.", "Nothing was ended."] && f.questions.count == 1 && f.ends == 0)
        }
    }

    @Test func aProjectThatIsOverSaysSo() async throws {
        try await withOpen { f, session in
            _ = await f.harness.call(.runEnd(f.harness.target, projectID: f.projectID, membersRevision: try await f.run().membersRevision))
            await f.request(from: session)
            #expect(f.told.map { $0?.message } == ["\u{201C}Batty\u{201D} isn't running on cameron any more. Nothing was ended."] && f.ends == 0)
        }
    }

    /// Another Mac ended it a moment ago.
    @Test func endProjectWhileAnotherMacsEndGoesOnSaysThatItIsOver() async throws {
        try await withOpen { f, session in
            f.harness.provider.delayExits(of: Set(await f.running()))
            _ = await f.harness.call(.runEnd(f.harness.target, projectID: f.projectID, membersRevision: try await f.run().membersRevision))
            let harness = f.harness
            f.store.projectRunClock = PollClock { _ in harness.provider.finishExits() }
            await f.request(from: session)
            #expect(f.told.map { $0?.title } == ["\u{201C}Batty\u{201D} isn't running on cameron any more."] && f.ends == 0 && f.questions.isEmpty)
        }
    }

    @Test func detachStillEndsNothing() async throws {
        try await withOpen { f, session in
            await f.request(from: session)
            f.store.cancelProjectEnd(questionID: try #require(f.questions.first).id)
            f.store.detachProject(sessionID: session.id)
            #expect(f.w.sessions.isEmpty && f.ends == 0)
            #expect(await f.running().count == 3)
        }
    }

    @Test func withTheFlagOffNothingIsAsked() async throws {
        let w = try World(pin: "aa11", projectRuns: false, calls: RunCallProxy { _ in .failure(RunCallProxy.lost) })
        defer { w.tearDown() }
        var told = 0
        w.store.requestEndProject(ProjectRunKey(projectID: w.id, pin: "aa11")) { _ in told += 1 }
        #expect(told == 1 && w.store.projectEndTask == nil && w.calls.calls.isEmpty && w.store.pendingProjectEnds.isEmpty)
    }
}
