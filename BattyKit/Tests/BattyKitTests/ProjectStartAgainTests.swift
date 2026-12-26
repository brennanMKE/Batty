// ProjectStartAgainTests.swift

@testable import BattyKit
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// Start Project Again after a restart of the server (#1135): the store and its Session on the real
/// gateway and a real `BelfryServer` on 127.0.0.1, which counts what it types. A restart is a second
/// server with the first one's keys and files, and without its terminals.
@MainActor
struct ProjectStartAgainTests {
    private typealias World = RunRestoreWorld
    private static let lostText = "cameron restarted. This Project's terminals ended. Choose File › Start Project Again."

    /// What happens to the next start from the arrangement.
    enum Fate: Sendable {
        /// The server does it, and the answer is lost.
        case loseAnswer
        /// It never arrives, and the sender can't know.
        case drop
    }

    @MainActor
    private final class Fixture {
        let w: World
        private let file: URL
        private let permissions: DevicePermissions
        private let servers: AsyncMailbox<EndToEndHarness>
        var fates: [Fate] = []
        /// Runs before a start goes out.
        var beforeStart: (() async -> Void)?
        /// Runs after a start whose answer gets lost.
        var afterLoss: (() async -> Void)?
        var answer: ((GatewayCall) async -> Result<GatewayReply, GatewayCallError>?)?
        /// Told by Start Project Again.
        var ends: [StartAgainEnd] = []
        var harness: EndToEndHarness { servers.buffered.last! }
        var all: [EndToEndHarness] { servers.buffered }
        var store: AppStateStore { w.store }
        var questions: [StartAgainRequest] { store.windows.flatMap(\.pendingStartsAgain) }
        /// By the server that runs now.
        var typed: [String] { harness.provider.typed }
        /// Every copy of a start from the arrangement.
        var starts: [RunStartRequest] { w.calls.starts.filter { $0.from != nil } }

        init(file: URL, permissions: DevicePermissions, tabs: [ProjectTab]) async throws {
            (self.file, self.permissions) = (file, permissions)
            let servers = AsyncMailbox<EndToEndHarness>()
            self.servers = servers
            let first = try await EndToEndHarness(permissions: permissions, runs: true, runsFile: file)
            servers.put(first)
            w = try World(pin: first.target.pin, tabs: tabs) { await servers.buffered.last!.call($0) }
            w.calls.replaceHelper(passesStartIDs: true)
            w.hook.body = { [weak self] in await self?.serve($0) }
        }

        private func serve(_ call: GatewayCall) async -> Result<GatewayReply, GatewayCallError>? {
            if let answer, let result = await answer(call) { return result }
            guard case .runStart(_, _, let request) = call, request.from != nil else { return nil }
            await beforeStart?()
            switch fates.isEmpty ? nil : fates.removeFirst() {
            case nil: return nil
            case .drop: return .failure(RunCallProxy.lost)
            case .loseAnswer:
                _ = await harness.call(call)
                await afterLoss?()
                return .failure(RunCallProxy.lost)
            }
        }

        /// The server's Mac restarts. Its terminals are gone, and the Tabs notice.
        func restartServer(tabsNotice: Bool = true) async throws {
            servers.put(try await EndToEndHarness(permissions: permissions, runs: true, runsFile: file, after: harness))
            guard tabsNotice else { return }
            for tab in store.windows.flatMap(\.sessions).filter({ $0.projectID == w.id }).flatMap({ $0.tree.allPanes }).flatMap(\.tabs) where tab.isRemote {
                see(tab, .stopped(.gone))
            }
            await w.answer()
        }

        func see(_ tab: TabRuntime, _ connection: RemoteConnectionState) {
            tab.remote?.apply(RemoteTerminalSnapshot(terminalID: tab.remote?.terminalID, connection: connection, metadata: nil))
        }

        /// Start Project Again, up to the question or its end.
        func startAgain(_ session: SessionRuntime) async {
            store.projectRunClock = PollClock()
            store.requestStartAgain(sessionID: session.id) { [unowned self] in ends.append($0) }
            await awaitTaskBounded(store.startAgainTask)
        }

        func confirm(_ runsCommands: Bool = true) async throws {
            store.confirmStartAgain(questionID: try #require(questions.first).id, runsCommands: runsCommands)
            await awaitTaskBounded(store.startAgainTask)
        }

        func run() async throws -> RunStatus {
            guard case .success(.run(let run)) = await harness.call(.run(harness.target, projectID: w.id.uuidString.lowercased())) else { throw CancellationError() }
            return run
        }

        func endAll() async {
            for terminal in await harness.provider.terminals() where terminal.state == .running {
                try? await harness.provider.terminate(terminal.id, by: .init(deviceName: "", keyHash: harness.gateway.pin.hex))
            }
        }

        /// Another Mac's Start Project Again, with every command.
        func startAgainElsewhere() async throws {
            let mac = try harness.otherMac()
            let opener = ProjectRunOpener(projectID: w.id, server: RemoteServerRef(pin: w.pin, name: "cameron"), calls: RunCallProxy { await mac.call($0) }, clock: PollClock()) { _ in }
            #expect(await opener.look() == .notRunning(isLost: true))
            guard case .running = await opener.startAgain(named: "Batty", runsCommands: true) else { throw CancellationError() }
        }
    }

    private func withOpen(permissions: DevicePermissions = .standard, tabs: [ProjectTab] = ProjectRunOpenWorld.tabs,
                          _ body: (Fixture, SessionRuntime) async throws -> Void) async throws {
        let folder = TestTemporaryDirectory.directory("start-again")
        defer { try? FileManager.default.removeItem(at: folder) }
        let f = try await Fixture(file: folder.appending(path: RunStore.fileName), permissions: permissions, tabs: tabs)
        var thrown: Error?
        do {
            let session = try #require(await f.w.first.open(answer: .run(rememberApproval: false))).get().session
            try await body(f, session)
        } catch {
            thrown = error
        }
        f.w.tearDown()
        for harness in f.all { await harness.shutdown() }
        if let thrown { throw thrown }
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs) }
    private func terminals(_ session: SessionRuntime) -> [String] { tabs(session).compactMap { $0.remote?.terminalID } }
    private func names(_ session: SessionRuntime) -> [String?] { tabs(session).map(\.titleOverride) }

    /// Nobody has the Project's turn.
    private func isFree(_ f: Fixture) -> Bool { f.store.projectRunTurns.take(ProjectRunKey(projectID: f.w.id, pin: f.w.pin), for: UUID()) }

    /// As ⌘T, with the server's own terminal.
    private func addTab(_ f: Fixture, _ session: SessionRuntime, named name: String = "Extra") async throws {
        var labels = RunJoin.labels(try #require(session.run), slot: UUID().uuidString.lowercased())
        labels[RemoteSentCreate.label] = "x"
        guard case .success(.created) = await f.harness.call(.create(f.harness.target, CreateTerminalRequest(workingDirectory: "/usr", labels: labels, description: name))) else {
            throw CancellationError()
        }
        session.isRunCheckDue = true
        await f.w.answer()
        #expect(names(session).last == name)
    }

    // MARK: - The restart

    @Test func aServerRestartStartsNothing() async throws {
        try await withOpen { f, session in
            let (ids, run) = (terminals(session), session.run)
            #expect(!f.store.canStartAgain(session) && f.store.canDetach(session))
            let count = f.w.calls.calls.count
            try await f.restartServer()
            for _ in 0..<3 { await f.w.answer() }
            #expect(tabs(session).allSatisfy { $0.remote?.stripText == Self.lostText && $0.remote?.stripShowsAll == true })
            #expect(terminals(session) == ids && session.run == run && f.store.canStartAgain(session) && !f.store.canDetach(session))
            // Nor does a relaunch.
            let restored = try #require(try f.w.relaunch())
            for _ in 0..<2 { await f.w.answer() }
            #expect(f.store.canStartAgain(restored) && tabs(restored).allSatisfy { $0.remote?.projectEnd == .lost })
            let kinds = Set(f.w.calls.kinds.dropFirst(count))
            #expect(kinds.isSubset(of: ["terminals", "device", "info", "terminalStatuses", "runs", "run"]), "\(kinds)")
            #expect(f.typed.isEmpty && f.questions.isEmpty)
            #expect(await f.harness.provider.terminals().isEmpty)
        }
    }

    /// The list was asked for before the restart and after it, and never failed.
    @Test func aRestartBetweenTwoListsIsNoticed() async throws {
        try await withOpen { f, session in
            await f.w.answer()
            #expect(!session.isRunCheckDue)
            try await f.restartServer(tabsNotice: false)
            for tab in tabs(session) { f.see(tab, .stopped(.gone)) }
            #expect(await f.w.asked { await f.w.answer() }["runs"] == 1)
            #expect(session.runEnd == .lost)
            #expect(await f.w.asked { await f.w.answer() }["runs"] == nil, "once")
        }
    }

    @Test func aServerRestartIsSaidAsOne() async throws {
        try await withOpen { f, session in
            // One had ended before, with its code.
            f.see(tabs(session)[1], .ended(exitCode: 3))
            // Away isn't restarted.
            f.answer = { _ in .failure(RunCallProxy.lost) }
            await f.w.answer()
            #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == nil } && !f.store.canStartAgain(session))
            f.answer = nil
            try await f.restartServer(tabsNotice: false)
            for index in [0, 2] { f.see(tabs(session)[index], .stopped(.gone)) }
            await f.w.answer()
            #expect(tabs(session).map { $0.remote?.stripText } == [Self.lostText, "Ended on cameron (exit 3). \(Self.lostText)", Self.lostText])
        }
        // All of it ended, and nothing restarted.
        try await withOpen { f, session in
            await f.endAll()
            for tab in tabs(session) { f.see(tab, .stopped(.gone)) }
            await f.w.answer()
            #expect(session.runEnd == .ended && tabs(session)[0].remote?.stripText
                == "This terminal no longer exists on cameron. This Project isn't running on cameron any more. Choose File › Start Project Again.")
        }
    }

    // MARK: - Start Project Again

    @Test func startAgainBringsBackUnsavedTabsWithTheirNames() async throws {
        try await withOpen { f, session in
            try await addTab(f, session)
            tabs(session)[1].titleOverride = "Checks"
            let (old, places) = (terminals(session), tabs(session).map(\.runSlot))
            try await f.restartServer()
            await f.startAgain(session)
            #expect(f.questions.first?.rows.map(\.label) == ["Server", "Checks"])
            try await f.confirm()
            #expect(f.ends == [.shown(note: nil)] && names(session) == ["Server", "Checks", "Shell", "Extra"])
            #expect(tabs(session).map(\.runSlot) == places && Set(terminals(session)).isDisjoint(with: old))
            let run = try await f.run()
            #expect(run.state == .running && run.slots.compactMap(\.terminal) == terminals(session))
            #expect(session.run?.runID == run.id && session.runEnd == nil && session.runClosed == [])
            #expect(tabs(session).allSatisfy { $0.remote?.projectEnd == nil } && tabs(session)[3].isAddedToRun)
            #expect(!f.store.canStartAgain(session) && f.store.canDetach(session))
            // The next check finds nothing to add.
            session.isRunCheckDue = true
            await f.w.answer()
            #expect(tabs(session).count == 4)
        }
    }

    @Test func startAgainAsksBeforeItRunsCommands() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            await f.startAgain(session)
            // A second click is the same one.
            f.store.requestStartAgain(sessionID: session.id)
            let question = try #require(f.questions.first)
            #expect(f.questions.count == 1 && question.title == "Start \u{201C}Batty\u{201D} again on cameron and run 2 startup commands?" && question.tabCount == 3 && question.unshownCount == 0)
            #expect(question.rows.map(\.command) == ["make serve", "swift test"] && question.obstacle == nil && !question.mayHaveRun)
            #expect(f.starts.isEmpty && f.typed.isEmpty)
            #expect(isFree(f), "an Open doesn't wait for the answer")
        }
    }

    /// Approved with "Don't ask again" for this folder. The server has to name that.
    @Test(arguments: [true, false]) func approvedCommandsAreNotAskedAbout(isNamed: Bool) async throws {
        try await withOpen(permissions: isNamed ? [.controlOwn, .observeLocal] : .standard) { f, session in
            try f.w.first.approve()
            try await f.restartServer()
            await f.startAgain(session)
            #expect(f.questions.isEmpty == isNamed && f.typed == (isNamed ? ProjectRunOpenWorld.typed : []))
        }
        // The saved commands are others now, and approved. The server still has the old ones.
        guard isNamed else { return }
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try f.w.first.change { $0.layout.root = .pane(.terminal(tabs: [ProjectTab(title: "Server", startupCommand: "make other")])) }
            try f.w.first.approve()
            try await f.restartServer()
            await f.startAgain(session)
            #expect(f.questions.first?.rows.map(\.command) == ["make serve", "swift test"] && f.typed.isEmpty)
        }
    }

    @Test func startAgainRunsEachCommandOnce() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            await f.startAgain(session)
            let question = try #require(f.questions.first)
            try await f.confirm()
            // A double click, and another Start Again.
            f.store.confirmStartAgain(questionID: question.id, runsCommands: true)
            await f.startAgain(session)
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == 1 && f.ends == [.shown(note: nil), .cancelled])
            let sent = try #require(f.starts.first)
            #expect(sent.definition == nil && sent.arrangement == nil && sent.adopt == nil && sent.requestID != nil && sent.client == f.store.belfryClientName)
            #expect(sent.commandsHash == ProjectRuns.commandsHash(zip(tabs(session).compactMap(\.runSlot), ["make serve", "swift test"]).map { ($0, $1) }))
            #expect(f.store.projectSentStarts.isEmpty && f.store.pendingStartsAgain.isEmpty && f.w.first.armed == 0)
        }
    }

    @Test func withoutRunningTypesNothing() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            await f.startAgain(session)
            try await f.confirm(false)
            #expect(f.typed.isEmpty && f.starts.first?.commands == false && f.starts.first?.commandsHash == nil)
            #expect(f.ends == [.shown(note: nil)] && names(session) == ["Server", "Tests", "Shell"])
        }
        // No commands, no question.
        try await withOpen(tabs: [ProjectTab(title: "Shell")]) { f, session in
            try await f.restartServer()
            await f.startAgain(session)
            #expect(f.questions.isEmpty && f.ends == [.shown(note: nil)] && f.typed.isEmpty && f.starts.count == 1)
        }
    }

    @Test func startAgainKeepsTheSessionAndItsPanes() async throws {
        try await withOpen { f, session in
            let window = try f.w.window
            let pane = session.tree.allPanes[0]
            let background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4)
            tabs(session)[1].restoreBackgroundOverride(background, pendingImage: nil)
            pane.activeTabID = tabs(session)[1].id
            let (id, panes, order) = (session.id, session.tree.allPanes.map(\.id), window.sessions.map(\.id))
            try await f.restartServer()
            let old = tabs(session)
            await f.startAgain(session)
            // Until the new terminals are there, the old Tabs stay.
            f.beforeStart = { #expect(self.tabs(session).map(\.id) == old.map(\.id)) }
            try await f.confirm()
            #expect(try f.w.session === session && f.w.window.sessions.map(\.id) == order && f.w.first.sessions.count == 1)
            #expect(session.id == id && session.tree.allPanes.map(\.id) == panes)
            #expect(pane.activeTabID == tabs(session)[1].id && tabs(session)[1].backgroundOverride == background)
        }
    }

    /// Closed after the restart, before Batty heard of it and after. ⌘W in a running Project leaves
    /// the terminal running, so that one comes back too.
    @Test(arguments: [false, true]) func aClosedTabComesBack(isKnown: Bool) async throws {
        // The server names the lost terminals, as a real one does from its records.
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            await f.w.close(tabs(session)[0])
            let tests = tabs(session)[0]
            if isKnown {
                try await f.restartServer()
            } else {
                try await f.restartServer(tabsNotice: false)
                f.see(tests, .stopped(.gone))
            }
            await f.w.close(tests)
            await awaitTaskBounded(f.store.runPlaceTask)
            #expect(!f.w.calls.kinds.contains("runRemoveSlot") && !f.w.calls.kinds.contains("forget"))
            f.see(tabs(session)[0], .stopped(.gone))
            await f.w.answer()
            await f.startAgain(session)
            #expect(f.questions.first?.tabCount == 3 && f.questions.first?.unshownCount == 2, "the user hears of them")
            try await f.confirm()
            #expect(names(session) == ["Shell", "Server", "Tests"] && f.typed == ProjectRunOpenWorld.typed)
            // As an Open: they may take control of a free terminal.
            #expect(tabs(session).allSatisfy { $0.remoteBridge?.snapshot.role == .controller })
            #expect(tabs(session).allSatisfy { $0.remoteBridge?.isRunMember == true })
        }
    }

    @Test func localTabsAreUntouched() async throws {
        try await withOpen { f, session in
            let window = try f.w.window, pane = session.tree.allPanes[0]
            let local = pane.addTab()
            let split = try #require(f.store.splitPane(id: pane.id, direction: .horizontal))
            let second = try #require(session.tree.allPanes.first { $0.id == split })
            let before = (session.tree.allPanes.map(\.id), local.id, second.tabs.map(\.id))
            try await f.restartServer()
            await f.startAgain(session)
            try await f.confirm()
            #expect(session.tree.allPanes.map(\.id) == before.0 && pane.tabs.contains { $0 === local } && second.tabs.map(\.id) == before.2)
            #expect(pane.tabs.map(\.isRemote) == [true, true, true, false] && window.sessions.contains { $0 === session })
            // Closed all of its own Tabs after the next restart: it can still be started.
            try await f.restartServer()
            for tab in pane.tabs where tab.isRemote { await f.w.close(tab) }
            #expect(f.store.canStartAgain(session) && !f.store.canDetach(session))
            let now = try await f.run()
            #expect(now.state == .lost && now.id == session.run?.runID, "\(now) \(String(describing: session.run)) \(f.w.calls.kinds)")
            await f.startAgain(session)
            try await f.confirm(false)
            #expect(pane.tabs.map(\.isRemote) == [false, true, true, true] && f.typed.isEmpty, "\(pane.tabs.map(\.isRemote)) \(f.typed) \(f.ends)")
        }
    }

    // MARK: - Others at the same time

    /// Another Mac is faster, at each moment.
    @Test(arguments: ["before", "question", "sending"]) func twoMacsStartAgainOnce(moment: String) async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            if moment == "before" { try await f.startAgainElsewhere() }
            await f.startAgain(session)
            if moment != "before" {
                if moment == "question" { try await f.startAgainElsewhere() } else {
                    f.beforeStart = { do { try await f.startAgainElsewhere() } catch { Issue.record(error) } }
                }
                try await f.confirm()
            }
            #expect(f.questions.isEmpty && f.typed == ProjectRunOpenWorld.typed)
            #expect(f.starts.count == (moment == "sending" ? 1 : 0))
            let run = try await f.run()
            #expect(session.run?.runID == run.id && tabs(session).count == 3 && f.ends.count == 1)
            // It may not see the other Mac's terminals, or it shows them. It never says that they are its own.
            guard case .shown = try #require(f.ends.first) else {
                Issue.record("\(f.ends)")
                return
            }
        }
    }

    /// Two Windows with Sessions of it, and an Open in between.
    @Test func anOpenMeanwhileStartsOnce() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            await f.startAgain(session)
            // The question is up, and the user opens the Project.
            _ = try #require(await f.w.first.open(answer: .run(rememberApproval: false))).get()
            #expect(f.typed == ProjectRunOpenWorld.typed && f.w.first.sessions.count == 2)
            try await f.confirm()
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.isEmpty, "it runs")
            #expect(f.w.first.sessions.count { $0.run?.runID == f.w.first.sessions.last?.run?.runID } == 1, "one Session shows it")
        }
    }

    /// Two Windows had a Session of it. The second one leads to the first, which shows the new run.
    @Test func twoWindowsShowItOnce() async throws {
        try await withOpen { f, session in
            let window = f.store.openWindowRuntime(for: WindowID())
            let other = window.sessions.first ?? window.addSession()
            (other.projectID, other.run, other.showsWhatRuns) = (session.projectID, session.run, true)
            let tab = try #require(other.tree.allPanes[0].addRemoteTab(f.store.remoteTabSpecFactory(RemoteServerRef(pin: f.w.pin, name: "cameron"), .runMember(terminalID: "gone"))))
            tab.runSlot = tabs(session)[0].runSlot
            try await f.restartServer()
            await f.startAgain(session)
            f.store.requestStartAgain(sessionID: other.id) { f.ends.append($0) }
            #expect(f.questions.count == 1 && f.ends == [.cancelled], "one question for both")
            try await f.confirm()
            #expect(other.runEnd == .startedAgain && !f.store.canStartAgain(other))
            // One whose own start got no clear answer looks.
            f.store.unclearStartsAgain[other.id] = other.run?.runID
            await f.startAgain(other)
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == 1 && f.ends.last == .shown(note: nil))
            #expect(other.run != session.run && tabs(other).contains { $0 === tab } && window.sessions.contains { $0 === other })
        }
    }

    @Test func aProjectThatRunsAgainIsShownNotStarted() async throws {
        try await withOpen(permissions: [.controlOwn, .controlOthers]) { f, session in
            try await f.restartServer()
            try await f.startAgainElsewhere()
            await f.startAgain(session)
            #expect(f.questions.isEmpty && f.starts.isEmpty && f.ends == [.shown(note: nil)])
            #expect(terminals(session) == (try await f.run()).slots.compactMap(\.terminal) && names(session) == ["Server", "Tests", "Shell"])
            #expect(f.typed == ProjectRunOpenWorld.typed)
        }
    }

    /// The user closed all of its Tabs, and another Mac started it again. It is still this Session's,
    /// and not a Project to open anew.
    @Test func closedTabsStillTellTheirProject() async throws {
        try await withOpen(permissions: [.controlOwn, .controlOthers]) { f, session in
            let pane = session.tree.allPanes[0]
            pane.addTab()
            try await f.restartServer()
            for tab in pane.tabs where tab.isRemote { await f.w.close(tab) }
            try await f.startAgainElsewhere()
            await f.startAgain(session)
            #expect(f.ends == [.shown(note: nil)] && f.starts.isEmpty && names(session).suffix(3) == ["Server", "Tests", "Shell"])
            #expect(f.typed == ProjectRunOpenWorld.typed)
        }
    }

    // MARK: - Lost answers and Cancel

    /// The server restarted while it was starting it, so commands may have run: the next click asks,
    /// also about approved ones.
    @Test func aStartThatWasCutOffIsAskedAbout() async throws {
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try f.w.first.approve()
            try await f.restartServer()
            f.answer = { call in
                guard case .runStart = call else { return nil }
                return .failure(ProjectRunOpenStepTests.interrupted)
            }
            await f.startAgain(session)
            #expect(f.questions.isEmpty && f.ends == [.failed(ProjectRunProblem(
                title: "cameron was restarted while it was starting this Project.",
                text: "Some of its startup commands may have run. Choose File › Start Project Again to start it."))])
            f.answer = nil
            await f.startAgain(session)
            #expect(f.questions.first?.mayHaveRun == true && f.typed.isEmpty)
        }
    }

    @Test(arguments: [[Fate.loseAnswer], [.loseAnswer, .drop, .drop], [.drop]]) func aLostAnswerStartsOnce(fates: [Fate]) async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            f.fates = fates
            await f.startAgain(session)
            try await f.confirm()
            #expect(f.typed == ProjectRunOpenWorld.typed && f.ends == [.shown(note: nil)])
            #expect(f.starts.count == fates.count + 1 && f.starts.allSatisfy { $0 == f.starts[0] })
            #expect(terminals(session) == (try await f.run()).slots.compactMap(\.terminal))
        }
    }

    /// No copy of the first click gets an answer. The next click looks, and sends the same one.
    @Test func aSecondClickAfterALostAnswerLooksFirst() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            f.fates = Array(repeating: .drop, count: 6)
            await f.startAgain(session)
            try await f.confirm()
            #expect(f.ends == [.failed(ProjectRunProblem(title: "Batty got no clear answer from cameron, so the Project may have started there.",
                                                          text: "Choose File › Start Project Again to look."))])
            #expect(f.starts.count == 6 && f.typed.isEmpty && f.store.canStartAgain(session))
            await f.startAgain(session)
            #expect(f.questions.first?.mayHaveRun == true)
            try await f.confirm()
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == 7 && f.starts.allSatisfy { $0 == f.starts[0] } && f.ends.last == .shown(note: nil))
        }
    }

    /// The server did it, every answer was lost, and then all of it ended. The next click says so and
    /// starts nothing; the one after it is a new wish.
    @Test func aStartThatRanAndEndedIsNotRepeatedUnnoticed() async throws {
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try f.w.first.approve()
            try await f.restartServer()
            f.fates = [.loseAnswer]
            f.afterLoss = {
                // The server is away from here on.
                f.answer = { _ in .failure(RunCallProxy.lost) }
            }
            await f.startAgain(session)
            #expect(f.typed == ProjectRunOpenWorld.typed && f.ends.count == 1)
            f.answer = nil
            await f.endAll()
            await f.w.answer()
            await f.startAgain(session)
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == 1 && f.store.projectSentStarts.isEmpty)
            guard case .failed(let problem)? = f.ends.last else {
                Issue.record("\(f.ends)")
                return
            }
            #expect(problem.title == "The Project started on cameron when you opened it before, and has ended since.")
            #expect(problem.text == "Nothing was started now. Choose File › Start Project Again to start it once more.")
        }
    }

    /// The server did it, the answer was lost, and the server restarted once more. The same start
    /// again runs nothing on the server that is there now, and the user hears what became of it.
    @Test func aSecondRestartOfTheServerRunsNothingTwice() async throws {
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try f.w.first.approve()
            try await f.restartServer()
            f.fates = [.loseAnswer]
            f.afterLoss = { do { try await f.restartServer(tabsNotice: false) } catch { Issue.record(error) } }
            await f.startAgain(session)
            #expect(f.all.map(\.provider.typed) == [ProjectRunOpenWorld.typed, ProjectRunOpenWorld.typed, []], "the open's, the start's, and none")
            #expect(f.starts.count == 2 && f.starts[0] == f.starts[1])
            guard case .failed(let problem)? = f.ends.last else {
                Issue.record("\(f.ends)")
                return
            }
            #expect(problem.title == "The Project started on cameron and has ended already.")
            // The next click is a new wish, for the run that was lost last.
            await f.w.answer()
            await f.startAgain(session)
            #expect(f.typed == ProjectRunOpenWorld.typed && f.ends.last == .shown(note: nil))
        }
    }

    /// Another Mac ends it while the question is up. Then there is nothing to bring back.
    @Test func anEndMeanwhileStartsNothingFromIt() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            await f.startAgain(session)
            let run = try await f.run(), mac = try f.harness.otherMac()
            guard case .success = await mac.call(.runEnd(mac.target, projectID: f.w.id.uuidString.lowercased(), membersRevision: run.membersRevision, run: run.id)) else {
                Issue.record("not ended")
                return
            }
            try await f.confirm()
            guard case .opensAsSaved? = f.ends.last else {
                Issue.record("\(f.ends)")
                return
            }
            #expect(f.starts.isEmpty && f.typed.isEmpty)
        }
    }

    @Test func cancelSendsNothingMore() async throws {
        // At the question, and with its Window.
        try await withOpen { f, session in
            try await f.restartServer()
            await f.startAgain(session)
            let question = try #require(f.questions.first)
            f.store.cancelStartAgain(questionID: question.id)
            f.store.confirmStartAgain(questionID: question.id, runsCommands: true)
            await awaitTaskBounded(f.store.startAgainTask)
            #expect(f.questions.isEmpty && f.ends == [.cancelled] && f.starts.isEmpty && f.store.pendingStartsAgain.isEmpty)
            // Remote Terminals is turned off with the question up.
            await f.startAgain(session)
            f.store.remoteServerDirectory.replace(with: [])
            f.store.dropStaleListedEnds()
            #expect(f.questions.isEmpty && f.ends == [.cancelled, .cancelled] && f.starts.isEmpty && f.typed.isEmpty)
        }
        // While it is on its way, and its answer gets lost: no second copy.
        try await withOpen { f, session in
            try await f.restartServer()
            f.fates = [.drop]
            f.beforeStart = {
                guard let id = f.store.pendingStartsAgain.keys.first else {
                Issue.record("nothing waits")
                return
            }
                f.store.cancelStartAgain(id: id)
            }
            await f.startAgain(session)
            try await f.confirm()
            #expect(f.starts.count == 1 && f.typed.isEmpty && f.store.pendingStartsAgain.isEmpty)
            #expect(f.ends == [.failed(ProjectRunProblem(title: "The Project may still start on cameron.", text: "Choose File › Start Project Again to look."))])
            #expect(isFree(f))
        }
    }

    @Test func aSessionThatClosesSendsNothingMore() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            f.fates = [.drop]
            f.beforeStart = { do { try f.w.first.close(session) } catch { Issue.record(error) } }
            f.store.windows[0].addSession()
            await f.startAgain(session)
            try await f.confirm()
            #expect(f.starts.count == 1 && f.typed.isEmpty && f.store.pendingStartsAgain.isEmpty)
        }
    }

    /// Between the question and the start the server got other commands.
    @Test func otherCommandsAreAskedAboutAgain() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            await f.startAgain(session)
            f.answer = { call in
                guard case .run = call, case .success(.run(var run)) = await f.harness.call(call) else { return nil }
                run.slots[0].command = "rm -rf build"
                return .success(.run(run))
            }
            try await f.confirm()
            #expect(f.questions.first?.rows.first?.command == "rm -rf build" && f.starts.isEmpty && f.typed.isEmpty)
            // The hash is of what was shown, so a server that would type something else refuses.
            try await f.confirm()
            #expect(f.typed.isEmpty)
        }
    }

    /// Text that can't be seen, and a tab character for a server that types it as a key.
    @Test(arguments: ["make\u{200B} serve", "make\tserve"]) func whatCanNotBeShownOrTypedIsNotRun(command: String) async throws {
        try await withOpen { f, session in
            try f.w.first.approve()
            try await f.restartServer()
            f.answer = { call in
                guard case .run = call, case .success(.run(var run)) = await f.harness.call(call) else { return nil }
                run.slots[0].command = command
                return .success(.run(run))
            }
            await f.startAgain(session)
            let question = try #require(f.questions.first)
            #expect(question.obstacle == (command.contains("\t") ? .tabCharacter : .unseen) && question.title.contains("without its startup commands"))
            try await f.confirm(true)
            #expect(f.typed.isEmpty && f.starts.first?.commands == false && f.ends == [.shown(note: nil)])
        }
    }

    // MARK: - What couldn't start

    @Test func whatCouldNotStartIsNamed() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            let old = terminals(session)
            f.answer = { call in
                guard case .runStart = call else { return nil }
                guard case .success(.runStarted(var started)) = await f.harness.call(call) else { return .failure(RunCallProxy.lost) }
                // As a server at its limit answers.
                started.results[1] = GatewayRunSlotResult(slot: started.results[1].slot, status: 429, terminal: nil, error: ErrorBody(error: "no", code: BelfryErrorCode.limitReached))
                (started.run.slots[1].terminal, started.run.slots[1].state) = (nil, .empty)
                return .success(.runStarted(started))
            }
            await f.startAgain(session)
            try await f.confirm()
            guard case .shown(let note?) = try #require(f.ends.first) else {
                Issue.record("\(f.ends)")
                return
            }
            #expect(note.title == "1 of 3 Tabs couldn't start on cameron: Tests.")
            #expect(terminals(session)[1] == old[1] && names(session) == ["Server", "Tests", "Shell"])
            #expect(f.store.canRestart(tabs(session)[1]), "it can be started alone")
        }
    }

    // MARK: - Without a lost run

    @Test func aProjectThatIsNotSavedHereStartsAgain() async throws {
        try await withOpen { f, session in
            try f.store.projectStore.delete(id: f.w.id)
            try await f.restartServer()
            #expect(f.store.canStartAgain(session) && tabs(session)[0].remote?.stripText == Self.lostText)
            await f.startAgain(session)
            #expect(f.questions.count == 1, "it always asks")
            try await f.confirm()
            #expect(f.typed == ProjectRunOpenWorld.typed && f.ends == [.shown(note: nil)] && names(session) == ["Server", "Tests", "Shell"])
            // After an ordinary end there is nothing to start from.
            await f.endAll()
            for tab in tabs(session) { f.see(tab, .ended(exitCode: 0)) }
            #expect(!f.store.canStartAgain(session))
        }
    }

    /// The saved Project, with its question, in a Session that takes the old one's place.
    @Test func afterAnEndItStartsAsSaved() async throws {
        try await withOpen { f, session in
            let window = try f.w.window
            window.addSession(title: "Last")
            let index = try #require(window.sessions.firstIndex { $0 === session })
            await f.endAll()
            for tab in tabs(session) { f.see(tab, .ended(exitCode: 0)) }
            #expect(f.store.canStartAgain(session))
            f.store.projectRunClock = PollClock()
            ProjectOpenPresenter.startAgain(sessionID: session.id, in: f.store, showProblem: { problem, _ in Issue.record("\(problem)") }, showError: { Issue.record($0) })
            await awaitTaskBounded(f.store.startAgainTask)
            await awaitTaskBounded(f.store.projectOpenTask)
            let sheet = try #require(f.w.first.trusts.first)
            #expect(f.starts.isEmpty && f.typed.count == 2)
            f.store.resolveStartupTrust(requestID: sheet.id, choice: .run(rememberApproval: false))
            await awaitTaskBounded(f.store.projectOpenTask)
            let new = try f.w.session
            #expect(new !== session && f.w.first.sessions.count == 1 && window.sessions.firstIndex { $0 === new } == index && window.sessions.last?.title == "Last")
            #expect(f.typed.count == 4 && f.starts.isEmpty && f.w.calls.starts.count == 2)
        }
    }

    /// With a Tab on this Mac, the old one stays beside.
    @Test func anOldSessionWithALocalTabStays() async throws {
        try await withOpen { f, session in
            session.tree.allPanes[0].addTab()
            await f.endAll()
            for tab in tabs(session) where tab.isRemote { f.see(tab, .ended(exitCode: 0)) }
            let new = try #require(await f.w.first.open(answer: .run(rememberApproval: false))).get().session
            f.store.takePlace(of: session.id, by: new)
            #expect(f.w.first.sessions.count == 2)
        }
    }

    /// Nor does it close with a Reminder, or with a view Pane that the saved Project doesn't have.
    @Test(arguments: [true, false]) func anOldSessionWithMoreThanItsTabsStays(isReminder: Bool) async throws {
        try await withOpen { f, session in
            if isReminder {
                _ = try #require(f.store.setReminder(.after(minutes: 15), forSessionID: session.id))
            } else {
                _ = session.tree.splitPane(id: session.tree.allPanes[0].id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
            }
            await f.endAll()
            for tab in tabs(session) { f.see(tab, .ended(exitCode: 0)) }
            let new = try #require(await f.w.first.open(answer: .run(rememberApproval: false))).get().session
            f.store.takePlace(of: session.id, by: new)
            #expect(f.w.first.sessions.count == 2 && (session.reminder != nil) == isReminder)
        }
    }

    // MARK: - What others need

    /// The server keeps no labels for a start from the arrangement.
    @Test func anOlderBattyFindsTheTerminals() async throws {
        try await withOpen { f, session in
            try await addTab(f, session)
            try await f.restartServer()
            await f.startAgain(session)
            try await f.confirm()
            let made = await f.harness.provider.terminals()
            #expect(made.count == 4 && made.allSatisfy { $0.labels[ProjectSlotRequest.projectLabel] == f.w.id.uuidString.lowercased() })
            #expect(made.map { $0.labels[ProjectSlotRequest.slotLabel] } == ["0.0", "0.1", "0.2", nil], "one added with ⌘T is no saved Tab")
            #expect(made.allSatisfy { $0.tags == BelfryTerminalTags.project(named: "Batty") && $0.labels[ProjectRunOpenState.startLabel] != nil })
        }
    }

    @Test func updateProjectAfterItLosesNothing() async throws {
        try await withOpen { f, session in
            #expect(try f.w.changesNothing(session))
            try await f.restartServer()
            await f.startAgain(session)
            try await f.confirm()
            #expect(try f.w.changesNothing(session))
            tabs(session)[2].titleOverride = "Notes"
            let update = try f.w.update(session)
            #expect(update.conflicts.isEmpty && update.project.layout.panes[0].tabs.map(\.title) == ["Server", "Tests", "Notes"])
            #expect(update.project.layout.panes[0].tabs.map(\.startupCommand) == ["make serve", "swift test", nil])
        }
    }

    @Test func withTheFlagOffThereIsNoStartAgain() async throws {
        try await withOpen { f, _ in
            try await f.restartServer()
            let session = try #require(try f.w.relaunch(projectRuns: false))
            for tab in tabs(session) { f.see(tab, .stopped(.gone)) }
            session.run = SessionRun(pin: f.w.pin, projectID: f.w.id, runID: "run")
            session.runEnd = .lost
            f.store.unclearStartsAgain[session.id] = "run"
            let count = f.w.calls.calls.count
            #expect(!f.store.canStartAgain(session) && f.store.canStartAgain(from: tabs(session)[0]) == nil)
            f.store.requestStartAgain(sessionID: session.id) { f.ends.append($0) }
            #expect(f.ends == [.cancelled] && f.store.pendingStartsAgain.isEmpty && f.w.calls.calls.count == count && f.starts.isEmpty)
        }
    }
}
