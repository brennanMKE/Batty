// ProjectStartAgainTests.swift

import AppKit
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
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
    private final class Fixture: RunCallWaits {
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
        var calls: RunCallProxy { w.calls }
        var questions: [StartAgainRequest] { store.windows.flatMap(\.pendingStartsAgain) }
        /// Which start an Open means.
        var changes: [ProjectChangedRequest] { store.windows.flatMap(\.pendingChangedProjects) }
        /// Told by Opens.
        var opens: [ProjectOpenOutcome] = []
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
        func restartServer(tabsNotice: Bool = true, keepsRecords: Bool = false) async throws {
            servers.put(try await EndToEndHarness(permissions: permissions, runs: true, runsFile: file, after: harness, keepsRecords: keepsRecords))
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
            await finish(\.startAgainTask)
        }

        func confirm(_ runsCommands: Bool = true) async throws {
            store.confirmStartAgain(questionID: try #require(questions.first).id, runsCommands: runsCommands)
            await settle()
        }

        /// Up to the next question, or the end: one step can lead to another one's task.
        func settle() async {
            var done: Set<Task<Void, Never>> = []
            while let task = [store.startAgainTask, store.projectOpenTask].compactMap(\.self).first(where: { !done.contains($0) }) {
                await finish(task)
                done.insert(task)
            }
        }

        /// A click on the Project, up to a question or its end.
        @discardableResult
        func open(_ mode: AppStateStore.ProjectOpenMode = .focusExistingOrOpen, fromCli: Bool = false, withoutRunning: Bool = false) async -> UUID? {
            store.projectRunClock = PollClock()
            let id = store.requestOpenProject(id: w.id, mode: mode, onServer: try? w.first.place(), fromCli: fromCli, withoutRunning: withoutRunning) { [weak self] in self?.opens.append($0) }
            await settle()
            return id
        }

        /// Answers the question which start is meant.
        func choose(startsAsSaved: Bool) async throws {
            store.resolveChangedProject(questionID: try #require(changes.first).id, startsAsSaved: startsAsSaved)
            await settle()
        }

        /// Answers the question about the saved commands.
        func trust(_ choice: ProjectStartupChoice = .run(rememberApproval: false)) async throws {
            store.resolveStartupTrust(requestID: try #require(w.first.trusts.first).id, choice: choice)
            await finish(\.projectOpenTask)
        }

        func result() throws -> AppStateStore.ProjectOpenResult { try #require(opens.last).get() }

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
    private func isFree(_ f: Fixture) -> Bool {
        let id = UUID()
        defer { f.store.projectRunTurns.leave(id) }
        return f.store.projectRunTurns.take(ProjectRunKey(projectID: f.w.id, pin: f.w.pin), for: id)
    }

    /// As ⌘T, with the server's own terminal.
    private func addTab(_ f: Fixture, _ session: SessionRuntime, named name: String = "Extra") async throws {
        var labels = RunJoin.labels(try #require(session.run), slot: UUID().uuidString.lowercased())
        labels[RemoteSentCreate.label] = "x"
        guard case .success(.created) = await f.harness.call(.create(f.harness.target, CreateTerminalRequest(workingDirectory: "/usr", labels: labels, description: name))) else {
            throw CancellationError()
        }
        await f.w.check(session)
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
            await f.w.check(session)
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
            await f.finish(\.runPlaceTask)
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

    /// The question of the menu item is up, and the user opens the Project. The first answer starts it,
    /// and the other question goes, since it is out of date.
    @Test(arguments: [true, false]) func anOpenMeanwhileStartsOnce(answersTheOpen: Bool) async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            await f.startAgain(session)
            let menus = try #require(f.questions.first)
            await f.open()
            #expect(f.questions.count == 2 && f.starts.isEmpty)
            let question = try #require(f.questions.first { ($0.id == menus.id) != answersTheOpen })
            f.store.confirmStartAgain(questionID: question.id, runsCommands: true)
            await f.settle()
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == 1 && f.questions.isEmpty && f.store.pendingStartsAgain.isEmpty)
            #expect(f.ends == [.shown(note: nil)])
            #expect(try f.result().session === session && f.w.first.sessions.count == 1, "one Session shows it")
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
            await f.finish(\.startAgainTask)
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

    /// A Session's Tabs come back with those that didn't start before, and one that can't start now
    /// says so where there was no Tab.
    @Test func tabsThatNeverStartedComeBackToo() async throws {
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try f.w.first.close(session)
            try await f.restartServer()
            f.harness.provider.limit(to: 2)
            await f.open()
            try await f.confirm()
            let shown = try f.result().session, last = tabs(shown)[2]
            #expect(try f.result().note?.title == "1 of 3 Tabs couldn't start on cameron: Shell.")
            #expect(names(shown) == ["Server", "Tests", "Shell"] && last.remote?.stripText == "Not started on cameron. cameron can't start more terminals right now.")
            #expect(try f.w.changesNothing(shown))
            // Once more, with room for all, and for one less than before.
            try await f.restartServer()
            #expect(last.remote?.stripText == Self.lostText && f.store.canStartAgain(shown))
            for room in [nil, 2] {
                f.harness.provider.limit(to: room)
                if room != nil {
                    await f.w.close(tabs(shown)[2])
                    try await f.restartServer()
                    f.harness.provider.limit(to: room)
                }
                await f.startAgain(shown)
                try await f.confirm()
                #expect(tabs(shown).count == 3 && terminals(shown).count == (room ?? 3), "\(String(describing: room))")
            }
        }
    }

    /// Another Mac starts the Tab. The next check of the Session gives it that terminal, at its place,
    /// and only watches.
    @Test func aCheckShowsWhatAnotherMacStarted() async throws {
        try await withOpen(permissions: [.controlOwn, .controlOthers]) { f, session in
            try await f.restartServer()
            try f.w.first.close(session)
            f.harness.provider.limit(to: 2)
            await f.open()
            try await f.confirm()
            let shown = try f.result().session, last = tabs(shown)[2], slot = try #require(last.runSlot), mac = try f.harness.otherMac()
            f.harness.provider.limit(to: nil)
            guard case .success = await mac.call(.runRestartSlot(mac.target, projectID: f.w.id.uuidString.lowercased(), slot: slot, RunRestartRequest())) else { throw CancellationError() }
            await f.w.check(shown)
            #expect(!shown.isRunCheckDue, "it was made")
            let run = try await f.run()
            #expect(names(shown) == ["Server", "Tests", "Shell"] && tabs(shown)[2] !== last && terminals(shown) == run.slots.compactMap(\.terminal))
            #expect(tabs(shown)[2].remoteBridge?.snapshot.role == .observer && !f.w.calls.kinds.contains("runRestartSlot"))
        }
    }

    /// The Tab still says "Not started", but on the server the Project has ended, was started anew, or
    /// came back after a restart with the same places. Start starts nothing there.
    @Test(arguments: ["ended", "anew", "again"]) func aStartForAnEarlierRunStartsNothing(now: String) async throws {
        try await withOpen(permissions: [.controlOwn, .controlOthers]) { f, session in
            try f.w.first.close(session)
            try await f.restartServer()
            f.harness.provider.limit(to: 2)
            await f.open()
            try await f.confirm()
            let shown = try f.result().session, last = tabs(shown)[2]
            try #require(f.store.remoteTabOffers(for: last).restart)
            switch now {
            case "again":
                try await f.restartServer(tabsNotice: false)
                f.harness.provider.limit(to: 2)
                try await f.startAgainElsewhere()
            case "anew":
                await f.endAll()
                f.harness.provider.limit(to: nil)
                try await startAnewElsewhere(f)
            default: await f.endAll()
            }
            let (typed, count) = (f.typed, await f.harness.provider.terminals().count)
            f.harness.provider.limit(to: nil)
            var told: [ProjectRunProblem?] = []
            f.store.requestRestart(tabID: last.id) { told.append($0) }
            await f.finish(\.runRestartTask)
            #expect(told.count == 1 && told[0]?.title == (now == "ended" ? "\u{201C}Batty\u{201D} isn't running on cameron any more." : "\u{201C}Batty\u{201D} was started again on cameron."), "\(told)")
            #expect(f.typed == typed && tabs(shown)[2] === last && !f.w.calls.kinds.contains("runRestartSlot"))
            #expect(await f.harness.provider.terminals().count == count)
        }
    }

    /// It isn't in the terminal layout, and an Update after a relaunch knows that it is missing.
    @Test func aRelaunchLeavesItOut() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            try f.w.first.close(session)
            f.harness.provider.limit(to: 2)
            await f.open()
            try await f.confirm()
            let restored = try #require(try f.w.relaunch())
            #expect(names(restored) == ["Server", "Tests"] && restored.lacksUnsavedTabs)
            #expect(!f.w.calls.kinds.contains("runRemoveSlot"))
            f.store.removeSession(id: restored.id)
            await f.open()
            #expect(try names(f.result().session) == ["Server", "Tests", "Shell"])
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
            await f.finish(\.startAgainTask)
            await f.finish(\.projectOpenTask)
            let sheet = try #require(f.w.first.trusts.first)
            #expect(f.starts.isEmpty && f.typed.count == 2)
            f.store.resolveStartupTrust(requestID: sheet.id, choice: .run(rememberApproval: false))
            await f.finish(\.projectOpenTask)
            let new = try f.w.session
            #expect(new !== session && f.w.first.sessions.count == 1 && window.sessions.firstIndex { $0 === new } == index && window.sessions.last?.title == "Last")
            #expect(f.typed.count == 4 && f.starts.isEmpty && f.w.calls.starts.count == 2)
        }
    }

    // MARK: - An Open

    /// With its Session here and without: every Tab comes back, once, in one Session.
    @Test(arguments: [true, false]) func openAfterARestartBringsEveryTabBack(hasSession: Bool) async throws {
        try await withOpen { f, session in
            try await addTab(f, session)
            let places = tabs(session).map(\.runSlot)
            if !hasSession { try f.w.first.close(session) }
            try await f.restartServer(keepsRecords: true)
            await f.open()
            let question = try #require(f.questions.first)
            #expect(f.changes.isEmpty && f.w.first.trusts.isEmpty && f.starts.isEmpty && f.opens.isEmpty)
            #expect(question.tabCount == 4 && question.unshownCount == 0 && question.rows.map(\.command) == ["make serve", "swift test"] && question.rows.map(\.label) == ["Server", "Tests"])
            #expect(isFree(f), "another Open doesn't wait for the answer")
            try await f.confirm()
            let opened = try f.result(), run = try await f.run()
            #expect(opened.wasCreated != hasSession && (opened.session === session) == hasSession && !opened.attached && opened.note == nil)
            // The run has no name for the last one. Belfry has it in the lost terminal's record.
            #expect(names(opened.session) == ["Server", "Tests", "Shell", "Extra"] && tabs(opened.session).map(\.runSlot) == places)
            #expect(run.slots.compactMap(\.terminal) == terminals(opened.session) && opened.session.run?.runID == run.id)
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == 1 && f.w.first.sessions.count == 1 && f.w.first.armed == 0)
            #expect(f.store.pendingStartupOpens.isEmpty && f.store.pendingStartsAgain.isEmpty && isFree(f))
            // The next Open only comes to the front.
            await f.open()
            #expect(try !f.result().wasCreated && f.result().session === opened.session && f.starts.count == 1)
        }
    }

    /// Approved ones aren't asked about, and `batty project open` gets the Session.
    @Test func aBattyCallBringsApprovedTabsBack() async throws {
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try f.w.first.approve()
            try await f.restartServer()
            await f.open(fromCli: true)
            let opened = try f.result()
            #expect(opened.session === session && !opened.wasCreated && !opened.attached && opened.note == nil)
            #expect(f.typed == ProjectRunOpenWorld.typed && f.questions.isEmpty)
        }
    }

    enum Change: CaseIterable, Sendable { case command, commandFolder, folder, added, off }

    @Test(arguments: Change.allCases) func openAsksWhenTheProjectChanged(change: Change) async throws {
        // The server names the folders.
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try f.w.first.change { project in
                var changed = ProjectRunOpenWorld.tabs
                switch change {
                case .command: changed[0].startupCommand = "make other"
                case .commandFolder: changed[0].workingDirectory = "usr"
                case .folder: project.rootPath = "/usr"
                case .added: changed.append(ProjectTab(title: "New", startupCommand: "make serve"))
                case .off: project.runStartupCommandsOnOpen = false
                }
                project.layout.root = .pane(.terminal(tabs: changed))
            }
            // Also when all of it is approved.
            try f.w.first.approve()
            try await f.restartServer()
            await f.open()
            let question = try #require(f.changes.first)
            #expect(question.title == "\u{201C}Batty\u{201D} was changed since it started on cameron." && question.tabCount == 3)
            #expect(f.questions.isEmpty && f.w.first.trusts.isEmpty && f.starts.isEmpty && f.w.calls.starts.count == 1 && f.typed.isEmpty)
            // A second click is the same one, and Cancel starts nothing.
            await f.open()
            #expect(f.changes.count == 1 && isFree(f))
            f.store.cancelChangedProject(questionID: question.id)
            f.store.resolveChangedProject(questionID: question.id, startsAsSaved: true)
            #expect(f.changes.isEmpty && f.opens.count == 2 && f.store.pendingStartupOpens.isEmpty && f.store.pendingStartsAgain.isEmpty)
            #expect(throws: ProjectOpenError.cancelled) { try f.result() }
            // Start Again has the commands that ran, which nobody approved for this.
            await f.open()
            try await f.choose(startsAsSaved: false)
            if let shown = f.questions.first {
                #expect(shown.rows.map(\.command) == ["make serve", "swift test"] && f.typed.isEmpty)
                try await f.confirm()
            } else {
                #expect(change == .added, "each of them is one of the approved")
            }
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == 1 && f.w.calls.starts.count == 2)
            #expect(try f.result().session === session && f.w.first.sessions.count == 1)
        }
    }

    /// Where a Tab is, its name and its background are no reason to ask.
    @Test func aChangeOfTheLayoutAloneIsNotAskedAbout() async throws {
        try await withOpen { f, session in
            try f.w.first.change { project in
                let saved = ProjectRunOpenWorld.tabs
                project.layout.root = .split(direction: .horizontal, children: [
                    .pane(.terminal(tabs: [saved[2], ProjectTab(title: "Another")])), .pane(.terminal(tabs: [ProjectTab(title: "Renamed", startupCommand: "swift test"), saved[0]])),
                ])
            }
            try await f.restartServer()
            await f.open()
            #expect(f.changes.isEmpty && f.questions.count == 1)
        }
    }

    @Test func startAsSavedUsesTheNewCommands() async throws {
        try await withOpen { f, session in
            try f.w.first.change { $0.layout.root = .pane(.terminal(tabs: [ProjectTab(title: "New", startupCommand: "make other")])) }
            let window = try f.w.window
            window.addSession(title: "Last")
            let index = try #require(window.sessions.firstIndex { $0 === session })
            try await f.restartServer()
            await f.open()
            try await f.choose(startsAsSaved: true)
            // Its own question, as at every open.
            #expect(f.w.first.trusts.first?.rows.map(\.command) == ["make other"] && f.typed.isEmpty && f.w.calls.starts.count == 1 && f.changes.isEmpty)
            try await f.trust()
            let opened = try f.result()
            #expect(opened.wasCreated && opened.note == nil && names(opened.session) == ["New"])
            #expect(f.typed == ["make other\n"] && f.starts.isEmpty && f.w.calls.starts.count == 2)
            #expect(f.w.first.sessions.count == 1 && window.sessions.firstIndex { $0 === opened.session } == index)
        }
    }

    /// Nobody asks a script which start it means.
    @Test func aBattyCallStartsAsSavedAndSaysSo() async throws {
        try await withOpen { f, session in
            try f.w.first.change { $0.layout.root = .pane(.terminal(tabs: [ProjectTab(title: "New", startupCommand: "make other")])) }
            try await f.restartServer()
            let id = try #require(await f.open(fromCli: true))
            #expect(f.changes.isEmpty && f.questions.isEmpty && f.store.isAskingAboutStartupCommands(openID: id), "the user approves the commands")
            try await f.trust()
            #expect(try f.result().note?.message == "\u{201C}Batty\u{201D} was changed since it started on cameron. It was started as it is saved now.")
            #expect(f.typed == ["make other\n"] && f.starts.isEmpty)
        }
    }

    /// It ran without its commands, or they were added since.
    @Test func aProjectThatRanWithoutCommandsIsAskedAbout() async throws {
        try await withOpen(tabs: [ProjectTab(title: "Shell")]) { f, session in
            try f.w.first.change { $0.layout.root = .pane(.terminal(tabs: [ProjectTab(title: "Shell", startupCommand: "make serve")])) }
            try await f.restartServer()
            await f.open()
            let question = try #require(f.changes.first)
            #expect(question.title == "\u{201C}Batty\u{201D} ran on cameron without the startup commands that it has now.")
            try await f.choose(startsAsSaved: false)
            #expect(try f.result().session === session && f.typed.isEmpty && f.questions.isEmpty)
        }
    }

    /// Open Without Running comes from the message that a saved command can't be sent.
    @Test func openWithoutRunningStartsNoCommand() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            await f.open(withoutRunning: true)
            #expect(try f.result().session === session && f.typed.isEmpty && f.starts.first?.commands == false && f.questions.isEmpty)
            try f.w.first.change { $0.layout.root = .pane(.terminal(tabs: [ProjectTab(title: "New", startupCommand: "a\tb")])) }
            try await f.restartServer()
            await f.open(withoutRunning: true)
            #expect(try f.result().wasCreated && names(f.result().session) == ["New"] && f.typed.isEmpty && f.changes.isEmpty)
        }
    }

    /// While the question is up the saved Project, or what ran, becomes another one.
    @Test func aChangeMeanwhileIsAskedAboutAgain() async throws {
        try await withOpen { f, session in
            try f.w.first.change { $0.layout.root = .pane(.terminal(tabs: [ProjectTab(title: "New", startupCommand: "one")])) }
            try await f.restartServer()
            await f.open()
            try f.w.first.change { $0.layout.root = .pane(.terminal(tabs: [ProjectTab(title: "New", startupCommand: "two")])) }
            try await f.choose(startsAsSaved: false)
            #expect(f.changes.count == 1 && f.questions.isEmpty && f.starts.isEmpty)
            // Another Mac starts it: the answer is for nothing, and nothing starts.
            try await f.startAgainElsewhere()
            try await f.choose(startsAsSaved: true)
            #expect(f.w.calls.starts.count == 1 && f.typed == ProjectRunOpenWorld.typed && f.changes.isEmpty)
            #expect(try f.result().attached && f.w.first.sessions.count == 1)
        }
    }

    /// The Project gets another folder while the question about its commands is up. The answer is for
    /// what it asked about, in the folder it named; the next open asks about the new one.
    @Test func anAnswerIsForTheFolderThatWasAskedAbout() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            await f.open()
            try f.w.first.change { $0.rootPath = "/usr" }
            try await f.confirm()
            #expect(f.starts.count == 1 && f.changes.isEmpty && f.questions.isEmpty)
            #expect(try await f.run().snapshot.folder == "/")
            try await f.restartServer()
            await f.open()
            #expect(f.starts.count == 1 && f.changes.first?.title == "\u{201C}Batty\u{201D} was changed since it started on cameron.")
        }
    }

    /// A server that lets this Mac start nothing names no commands. That is no change of the Project.
    @Test func withoutThePermissionNothingIsAsked() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            f.answer = { call in
                switch call {
                case .run:
                    guard case .success(.run(var run)) = await f.harness.call(call) else { return nil }
                    for index in run.slots.indices { run.slots[index].command = nil }
                    return .success(.run(run))
                case .device:
                    guard case .success(.device(var device)) = await f.harness.call(call) else { return nil }
                    device.permissions = []
                    return .success(.device(device))
                case .runStart: return .failure(.runRefused(RunRefusal(error: "no", code: BelfryErrorCode.notPermitted)))
                default: return nil
                }
            }
            await f.w.settled()
            await f.w.answer()
            try #require(!f.store.mayEndProjects(on: f.w.pin))
            await f.open()
            #expect(f.changes.isEmpty && f.questions.isEmpty && f.typed.isEmpty && f.opens.count == 1)
            guard case .failure(ProjectOpenError.onServer(let problem))? = f.opens.last else {
                Issue.record("\(f.opens)")
                return
            }
            #expect(problem.title == "cameron doesn't let this Mac create terminals.", "\(problem)")
        }
    }

    // MARK: - A question that is out of date

    /// Something started the Project, and by the time the server is asked nothing runs. A question
    /// that went away without an answer allows nothing, also when all is approved by then.
    @Test(arguments: ["menu", "open", "batty"], [true, false]) func aQuestionThatWentAwayIsNoAnswer(way: String, isLost: Bool) async throws {
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try await f.restartServer()
            if way == "menu" { await f.startAgain(session) } else { await f.open(fromCli: way == "batty") }
            let first = try #require(f.questions.first)
            try f.w.first.approve()
            if !isLost {
                let run = try await f.run(), mac = try f.harness.otherMac()
                guard case .success = await mac.call(.runEnd(mac.target, projectID: f.w.id.uuidString.lowercased(), membersRevision: run.membersRevision, run: run.id)) else { throw CancellationError() }
            }
            f.store.noteStartedAgain(SessionRun(pin: f.w.pin, projectID: f.w.id, runID: "another"))
            await f.settle()
            #expect(f.typed.isEmpty && f.w.calls.starts.count == 1 && f.w.first.trusts.isEmpty)
            if isLost {
                #expect(f.questions.count == 1 && f.questions.first?.id != first.id)
                try await f.confirm()
                #expect(f.typed == ProjectRunOpenWorld.typed)
            } else {
                #expect(f.questions.isEmpty && f.store.pendingStartsAgain.isEmpty && f.store.pendingStartupOpens.isEmpty)
                if way == "menu" { #expect(f.ends == [.cancelled]) } else { #expect(throws: ProjectOpenError.cancelled) { try f.result() } }
            }
        }
    }

    // MARK: - An Open, with lost answers and Cancel

    @Test(arguments: [true, false], [[Fate.loseAnswer], [.loseAnswer, .drop, .drop], [.drop]])
    func anOpenWhoseAnswerIsLostStartsOnce(hasSession: Bool, fates: [Fate]) async throws {
        try await withOpen { f, session in
            if !hasSession { try f.w.first.close(session) }
            try await f.restartServer()
            f.fates = fates
            await f.open()
            try await f.confirm()
            let opened = try f.result()
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == fates.count + 1 && f.starts.allSatisfy { $0 == f.starts[0] })
            #expect(terminals(opened.session) == (try await f.run()).slots.compactMap(\.terminal) && f.w.first.sessions.count == 1)
        }
    }

    /// Without a Session. The next Open looks, asks also about approved commands, and sends the same.
    @Test func anOpenAfterAnUnclearOneLooksFirst() async throws {
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try f.w.first.approve()
            try f.w.first.close(session)
            try await f.restartServer()
            f.fates = Array(repeating: .drop, count: 6)
            await f.open()
            guard case .failure(ProjectOpenError.onServer(let problem))? = f.opens.last else {
                Issue.record("\(f.opens)")
                return
            }
            #expect(problem.text == "Open it again when cameron answers." && f.starts.count == 6 && f.typed.isEmpty && f.w.first.sessions.isEmpty)
            await f.open()
            #expect(f.questions.first?.mayHaveRun == true)
            try await f.confirm()
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == 7 && f.starts.allSatisfy { $0 == f.starts[0] })
            #expect(try f.result().wasCreated)
        }
    }

    /// The server restarted while it was starting it, so some approved commands may have run.
    @Test func anOpenThatWasCutOffIsAskedAbout() async throws {
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try f.w.first.approve()
            try f.w.first.close(session)
            try await f.restartServer()
            f.answer = { call in
                guard case .runStart = call else { return nil }
                return .failure(ProjectRunOpenStepTests.interrupted)
            }
            await f.open()
            guard case .failure(ProjectOpenError.onServer(let problem))? = f.opens.last else {
                Issue.record("\(f.opens)")
                return
            }
            #expect(problem.text == "Some of its startup commands may have run. Open it again to start it.")
            f.answer = nil
            await f.open()
            #expect(f.questions.first?.mayHaveRun == true && f.typed.isEmpty)
        }
    }

    /// The saved Project was starting in place of the lost run. Its commands may have run, so the lost
    /// run's are asked about too, though they are approved.
    @Test func aStartAsSavedThatWasCutOffIsAskedAbout() async throws {
        try await withOpen(permissions: [.controlOwn, .observeLocal]) { f, session in
            try f.w.first.change { $0.layout.root = .pane(.terminal(tabs: ProjectRunOpenWorld.tabs + [ProjectTab(title: "New", startupCommand: "make other")])) }
            try f.w.first.approve()
            try await f.restartServer()
            f.answer = { call in
                guard case .runStart = call else { return nil }
                return .failure(ProjectRunOpenStepTests.interrupted)
            }
            await f.open()
            try await f.choose(startsAsSaved: true)
            #expect(f.opens.count == 1 && f.typed.isEmpty)
            f.answer = nil
            await f.open()
            try await f.choose(startsAsSaved: false)
            #expect(f.questions.first?.mayHaveRun == true && f.typed.isEmpty)
        }
    }

    @Test func aCancelledOpenSendsNothingMore() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            // At the question: its Cancel, and that of the open.
            await f.open()
            f.store.cancelStartAgain(questionID: try #require(f.questions.first).id)
            let id = try #require(await f.open())
            f.store.cancelProjectOpen(id: id)
            #expect(f.opens.count == 2 && f.questions.isEmpty && f.starts.isEmpty && f.store.pendingStartupOpens.isEmpty && f.store.pendingStartsAgain.isEmpty)
            #expect(throws: ProjectOpenError.cancelled) { try f.result() }
            // On its way, and its answer gets lost: no second copy.
            f.fates = [.drop]
            f.beforeStart = {
                guard let id = f.store.pendingStartsAgain.keys.first else {
                    Issue.record("nothing waits")
                    return
                }
                #expect(f.store.serverStarting(openID: id) == "cameron")
                f.store.cancelProjectOpening(requestID: UUID())
                f.store.cancelProjectOpen(id: id)
            }
            await f.open()
            try await f.confirm()
            #expect(f.starts.count == 1 && f.typed.isEmpty && isFree(f) && f.opens.count == 3)
            guard case .failure(ProjectOpenError.onServer(let problem))? = f.opens.last else {
                Issue.record("\(f.opens)")
                return
            }
            #expect(problem == ProjectRunProblem(title: "The Project may still start on cameron.", text: "Open it again to see it."))
        }
    }

    /// The Session closes while its Project is starting: an Open was asked for, so it is shown in a new one.
    @Test func anOpenWhoseSessionClosesShowsANewOne() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            f.store.windows[0].addSession()
            f.beforeStart = { do { try f.w.first.close(session) } catch { Issue.record(error) } }
            await f.open()
            try await f.confirm()
            #expect(try f.result().wasCreated && names(f.result().session) == ["Server", "Tests", "Shell"])
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == 1 && f.w.first.sessions.count == 1)
        }
    }

    /// For a caller whose time is up (`batty project open`).
    @Test func anAnsweredBattyCallAsksNothingMore() async throws {
        try await withOpen { f, session in
            try await f.restartServer()
            let id = try #require(await f.open(fromCli: true))
            #expect(f.store.isAskingAboutStartupCommands(openID: id) && !f.store.finishAnsweredOpen(id: id) {})
            var wouldAsk = false, goesOn = false
            f.answer = { call in
                guard case .run = call, case .success(.run(var run)) = await f.harness.call(call) else { return nil }
                if f.store.finishAnsweredOpen(id: id, wouldAsk: { wouldAsk = true }) { goesOn = true }
                // It names the folder now, so this isn't what the user saw.
                run.slots[0].folder = "/"
                return .success(.run(run))
            }
            try await f.confirm()
            #expect(goesOn && wouldAsk && f.questions.isEmpty && f.starts.isEmpty && f.opens.count == 1 && f.store.pendingStartsAgain.isEmpty)
        }
    }

    @Test func turningRemoteTerminalsOffTakesTheQuestionsAway() async throws {
        try await withOpen { f, session in
            try f.w.first.change { $0.layout.root = .pane(.terminal(tabs: [ProjectTab(startupCommand: "other")])) }
            try await f.restartServer()
            await f.open()
            f.store.remoteServerDirectory.replace(with: [])
            f.store.dropStaleListedEnds()
            #expect(f.changes.isEmpty && f.opens.count == 1 && f.store.pendingStartupOpens.isEmpty && f.starts.isEmpty)
        }
    }

    // MARK: - Others at the same time as an Open

    @Test(arguments: ["before", "question", "sending"], [true, false]) func twoMacsOpenItOnce(moment: String, hasSession: Bool) async throws {
        try await withOpen(permissions: [.controlOwn, .controlOthers]) { f, session in
            if hasSession { session.tree.allPanes[0].addTab() } else { try f.w.first.close(session) }
            try await f.restartServer()
            if moment == "before" { try await f.startAgainElsewhere() }
            await f.open()
            if moment != "before" {
                if moment == "question" { try await f.startAgainElsewhere() } else {
                    f.beforeStart = { do { try await f.startAgainElsewhere() } catch { Issue.record(error) } }
                }
                try await f.confirm()
            }
            let opened = try f.result(), run = try await f.run()
            #expect(f.typed == ProjectRunOpenWorld.typed && f.starts.count == (moment == "sending" ? 1 : 0) && f.questions.isEmpty)
            #expect(opened.attached && opened.session.run?.runID == run.id && f.w.first.sessions.count == 1)
            // Its Session comes back to it, with the Tab on this Mac.
            #expect((opened.session === session) == hasSession && opened.wasCreated != hasSession)
            #expect(tabs(opened.session).compactMap { $0.remote?.terminalID } == run.slots.compactMap(\.terminal))
        }
    }

    /// The same with Attach.
    @Test func anAttachComesBackToTheSession() async throws {
        try await withOpen(permissions: [.controlOwn, .controlOthers]) { f, session in
            session.tree.allPanes[0].addTab()
            try await f.restartServer()
            try await f.startAgainElsewhere()
            var result: ProjectOpenOutcome?
            f.store.requestAttach(ProjectRunKey(projectID: f.w.id, pin: f.w.pin)) { result = $0 }
            await f.finish(\.projectAttachTask)
            let opened = try #require(result).get()
            #expect(opened.session === session && opened.attached && !opened.wasCreated && f.w.first.sessions.count == 1 && tabs(session).count == 4)
        }
    }

    // MARK: - The old Session's place

    /// It was started anew, with other places: here after it ended, or on another Mac.
    private func startAnewElsewhere(_ f: Fixture) async throws {
        let mac = try f.harness.otherMac(), project = try f.w.first.opening()
        let opener = ProjectRunOpener(projectID: f.w.id, server: RemoteServerRef(pin: f.w.pin, name: "cameron"), calls: RunCallProxy { await mac.call($0) }, clock: PollClock()) { _ in }
        _ = await opener.look()
        guard case .running = await opener.start(try ProjectRunDefinition.make(project), of: project) else { throw CancellationError() }
    }

    private func end(_ f: Fixture, _ session: SessionRuntime) async {
        await f.endAll()
        for tab in tabs(session) where tab.isRemote { f.see(tab, .ended(exitCode: 0)) }
    }

    @Test(arguments: ["open", "elsewhere", "attach"]) func aNewSessionTakesTheOldOnesPlace(by way: String) async throws {
        try await withOpen(permissions: [.controlOwn, .controlOthers]) { f, session in
            let window = try f.w.window
            window.addSession(title: "Last")
            let index = try #require(window.sessions.firstIndex { $0 === session })
            // What the user gave it.
            session.title = "Mine"
            window.setSessionColor(id: session.id, to: (session.colorIndex + 1) % SessionColor.allCases.count)
            session.notificationsMuted.toggle()
            let background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4), theme = ThemePair(dark: "Nord", light: "Nord Light")
            session.setBackgroundOverride(background)
            session.themeOverride = theme
            let (color, muted) = (session.colorIndex, session.notificationsMuted)
            if way == "open" {
                await end(f, session)
            } else {
                // With "elsewhere" the Tabs don't know that their terminals are gone.
                await f.endAll()
                try await startAnewElsewhere(f)
                for tab in tabs(session) { f.see(tab, way == "attach" ? .ended(exitCode: 0) : .stopped(.refused("busy"))) }
            }
            var result: ProjectOpenOutcome?
            if way == "open" {
                await f.open()
                try await f.trust()
                result = f.opens.last
            } else {
                f.store.requestAttach(ProjectRunKey(projectID: f.w.id, pin: f.w.pin)) { result = $0 }
                await f.finish(\.projectAttachTask)
            }
            let new = try #require(result).get().session
            #expect(new !== session && f.w.first.sessions.count == 1 && window.sessions.firstIndex { $0 === new } == index && window.selectedSessionID == new.id)
            #expect(new.title == "Mine" && new.colorIndex == color && new.notificationsMuted == muted && new.backgroundOverride == background && new.themeOverride == theme)
        }
    }

    /// The saved look counts for what the user didn't change.
    @Test func theNewSessionHasTheSavedLookOtherwise() async throws {
        try await withOpen { f, session in
            await end(f, session)
            // Without telling the open Session, as a change from another Mac can.
            try f.w.first.change { ($0.name, $0.color) = ("Renamed", .red) }
            await f.open()
            try await f.trust()
            let new = try f.result().session
            #expect(new !== session && new.title == "Renamed" && new.colorIndex == SessionColor.red.rawValue && f.w.first.sessions.count == 1)
        }
    }

    enum Kept: CaseIterable, Sendable { case localTab, otherTerminal, reminder, dueReminder, viewPane, otherServer, ownWindow }

    /// Nobody asked to lose any of these, so the old Session stays beside.
    @Test(arguments: Kept.allCases) func anOldSessionWithMoreThanItsTabsStays(kept: Kept) async throws {
        try await withOpen { f, session in
            let pane = session.tree.allPanes[0], second = NSWindow()
            second.isReleasedWhenClosed = false
            defer { f.store.unregisterNSWindow(second) }
            await end(f, session)
            switch kept {
            case .localTab: pane.addTab()
            case .otherTerminal, .otherServer:
                let server = RemoteServerRef(pin: kept == .otherServer ? "other" : f.w.pin, name: "cameron")
                _ = f.store.openRemoteTerminal(f.store.remoteTabSpecFactory(server, .attach(terminalID: "other", role: .observer)), inPaneID: pane.id)
            case .reminder: _ = try #require(f.store.setReminder(.after(minutes: 15), forSessionID: session.id))
            case .dueReminder:
                f.store.firedReminders.record(FiredReminder(id: UUID(), sessionID: session.id, windowID: UUID(), note: nil, createdAt: .now, dueAt: .now, firedAt: .now, seen: false))
            case .viewPane: _ = session.tree.splitPane(id: pane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
            case .ownWindow:
                for other in try f.w.window.sessions where other !== session { try f.w.window.removeSession(id: other.id) }
                // The one that an Open uses.
                f.store.registerNSWindow(second, for: f.store.openWindowRuntime(for: WindowID()).id)
            }
            let count = tabs(session).count
            await f.open()
            try await f.trust()
            let new = try f.result().session
            #expect(new !== session && f.w.first.sessions.count == 2 && tabs(session).count == count && (session.reminder != nil) == (kept == .reminder))
        }
    }

    enum Unsaved: CaseIterable, Sendable { case nothing, name, background, paneBackground, added }

    /// A script opens the Project, and nobody told the user that something goes: with Tabs, names or
    /// backgrounds that aren't saved the old Session stays. The user's own Open closes it.
    @Test(arguments: Unsaved.allCases, [true, false]) func aBattyCallLosesNothingUnsaved(unsaved: Unsaved, fromCli: Bool) async throws {
        try await withOpen { f, session in
            let background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4)
            switch unsaved {
            case .nothing: break
            case .name: tabs(session)[2].titleOverride = "Notes"
            case .background: tabs(session)[1].restoreBackgroundOverride(background, pendingImage: nil)
            case .paneBackground: session.tree.allPanes[0].restoreBackgroundOverride(background)
            case .added: try await addTab(f, session)
            }
            await end(f, session)
            await f.open(fromCli: fromCli)
            try await f.trust()
            let new = try f.result().session, stays = fromCli && unsaved != .nothing
            #expect(new !== session && f.w.first.sessions.count == (stays ? 2 : 1) && f.w.first.sessions.contains { $0 === session } == stays)
        }
    }

    /// The saved backgrounds that an attach shows are nothing unsaved, also after an Update.
    /// `isCopied`: the user gave another Tab the same one, and that isn't saved.
    @Test(arguments: [(false, false), (true, false), (false, true)])
    func aBattyCallReplacesAnAttachedSessionWithSavedBackgrounds(updated: Bool, isCopied: Bool) async throws {
        var saved = ProjectRunOpenWorld.tabs
        saved[1].background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4)
        try await withOpen(tabs: saved) { f, started in
            try f.w.first.close(started)
            await f.open()
            let session = try f.result().session
            #expect(session !== started && tabs(session).map { $0.backgroundOverride?.terminalOpacity } == [nil, 0.4, nil])
            if updated {
                let model = ProjectEditorViewModel(store: f.store.projectStore, initialSelection: nil, folders: .allPresent(), backgrounds: f.store.projectBackgrounds)
                ProjectEditorWindowController.connectSaves(of: model, to: f.store)
                tabs(session)[2].titleOverride = "Notes"
                model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(f.w.id), store: f.store)))
                #expect(model.save() != nil)
            }
            if isCopied { tabs(session)[2].setBackgroundOverride(tabs(session)[1].backgroundOverride) }
            await end(f, session)
            await f.open(fromCli: true)
            try await f.trust()
            let new = try f.result().session
            #expect(new !== session && f.w.first.sessions.count == (isCopied ? 2 : 1) && f.w.first.sessions.contains { $0 === session } == isCopied)
        }
    }

    /// Closed with ⌘W and brought back by Start Project Again, in a Session that was started here or attached.
    @Test(arguments: [false, true], [false, true]) func aTabThatComesBackHasItsSavedBackground(attached: Bool, isAlone: Bool) async throws {
        var saved = ProjectRunOpenWorld.tabs
        saved[1].background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4)
        try await withOpen(permissions: [.controlOwn, .observeLocal], tabs: saved) { f, started in
            var session = started
            if attached {
                try f.w.first.close(started)
                await f.open()
                session = try f.result().session
            }
            await f.w.close(tabs(session)[1])
            if !isAlone { await f.w.close(tabs(session)[1]) }
            try await f.restartServer()
            await f.startAgain(session)
            try await f.confirm()
            let back = try #require(tabs(session).first { $0.titleOverride == "Tests" })
            #expect(tabs(session).count == 3 && back.backgroundOverride?.terminalOpacity == 0.4)
            let stored = ProjectDraft.normalized(try f.w.stored())
            for name in [nil, "Notes"] {
                if let name { tabs(session)[0].titleOverride = name }
                let update = try f.w.update(session)
                let kept = update.project.layout.panes.flatMap(\.tabs).first { $0.title == "Tests" }?.background
                #expect(!update.conflicts.isEmpty || kept == stored.layout.panes[0].tabs[1].background, "\(update.project.layout)")
            }
        }
    }

    // MARK: - End Project

    /// Belfry ends a lost run at once, whatever its members, and throws its arrangement away. So no End may
    /// reach one: not from a question that was up when the server restarted, nor from an open Session or `batty`.
    @Test func aLostProjectIsNeverEnded() async throws {
        try await withOpen { f, session in
            let key = ProjectRunKey(projectID: f.w.id, pin: f.w.pin)
            @MainActor func end(_ confirm: () async throws -> Void) async throws -> ProjectRunProblem? {
                var told: [ProjectRunProblem?] = []
                f.store.projectRunClock = PollClock()
                f.store.requestEndProject(key, from: session.id) { told.append($0) }
                await f.finish(\.projectEndTask)
                try await confirm()
                #expect(told.count == 1)
                return told.first ?? nil
            }
            let asked = try await end {
                let question = try #require(f.store.windows.flatMap(\.pendingProjectEnds).first)
                try await f.restartServer(tabsNotice: false)
                f.store.confirmProjectEnd(questionID: question.id)
                await f.finish(\.projectEndTask)
            }
            #expect(asked?.text == "Nothing was ended.")
            #expect(try await end {}?.text == "Nothing was ended.")
            for isForced in [false, true] {
                #expect(await f.store.endProjectForProgram(key, name: "Batty", on: RemoteServerRef(pin: f.w.pin, name: "cameron"), isForced: isForced) == .outcome(.notRunning))
            }
            let run = try await f.run()
            #expect(!f.w.calls.kinds.contains("runEnd") && run.state == .lost && run.arrangement != nil)
            #expect(f.w.first.sessions.contains { $0 === session })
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

    /// Another Mac wrote the arrangement since, with a Tab from ⌘T between the saved ones.
    @Test func aTabFromCommandTIsNotLabelledAsASavedOne() async throws {
        try await withOpen { f, session in
            try await addTab(f, session)
            #expect(tabs(session).map(\.isAddedToRun) == [false, false, false, true])
            let run = try await f.run(), slots = run.slots.map(\.slot)
            var arrangement = try #require(run.arrangement.flatMap(RunArrangement.init(decoding:)))
            arrangement.root = .terminals(.init(slots: [slots[3], slots[1], slots[0], slots[2]]))
            let put = RunArrangementPut(arrangement: try #require(arrangement.encoded()), ifRevision: run.arrangementRevision, writeId: "w")
            guard case .success = await f.harness.call(.runPutArrangement(f.harness.target, projectID: f.w.id.uuidString.lowercased(), put)) else { throw CancellationError() }
            try await f.restartServer(keepsRecords: true)
            await f.startAgain(session)
            try await f.confirm()
            let labels = Dictionary(uniqueKeysWithValues: await f.harness.provider.terminals().map { ($0.id, $0.labels[ProjectSlotRequest.slotLabel]) })
            #expect(tabs(session).map { $0.remote?.terminalID.flatMap { labels[$0] } ?? nil } == ["0.0", "0.1", "0.2", nil])
            // The restart gave its terminal the labels of a started one, and it still counts as added.
            try f.w.first.close(session)
            await f.open()
            let again = try f.result().session
            #expect(again !== session && tabs(again).map(\.runSlot) == [slots[3], slots[1], slots[0], slots[2]])
            #expect(tabs(again).map(\.isAddedToRun) == [true, false, false, false])
            #expect(names(again) == ["Extra", "Tests", "Server", "Shell"])
        }
    }

    /// The Panes that the user made while it ran, also in a new Session.
    @Test func startAgainBringsTheMovedPanesBack() async throws {
        try await withOpen { f, session in
            try await addTab(f, session)
            @MainActor func panes(_ session: SessionRuntime) -> [[String?]] { session.tree.allPanes.map { $0.tabs.map(\.titleOverride) } }
            // Nothing in Batty moves a Tab to a Pane of its own; an attach shows it like this.
            let pane = session.tree.allPanes[0], extra = pane.tabs.removeLast()
            _ = session.tree.splitPane(id: pane.id, direction: .vertical, tabs: [extra], isSessionSelected: false)
            let shown = panes(session)
            #expect(shown == [["Server", "Tests", "Shell"], ["Extra"]])
            f.store.takeArrangement(of: session)
            let sender = f.store.arrangementSender, key = ProjectRunKey(projectID: f.w.id, pin: f.w.pin)
            await awaitTaskBounded(Task { await sender.settled(key) })
            try await f.restartServer(keepsRecords: true)
            await f.startAgain(session)
            try await f.confirm()
            #expect(panes(session) == shown && f.store.arrangementWatches[session.id]?.run == session.run)
            // The new run has them too, and Start Again was no change of the user's.
            f.store.takeArrangement(of: session)
            #expect(!sender.isBusy(key))
            try f.w.first.close(session)
            await f.open()
            let last = try f.result().session
            #expect(panes(last) == shown)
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
            // Nor does a new Session take a place.
            let new = f.store.windows[0].addSession()
            for tab in tabs(session) { tab.runSlot = "place" }
            session.runEnd = .ended
            (new.projectID, new.run) = (session.projectID, SessionRun(pin: f.w.pin, projectID: f.w.id, runID: "new"))
            f.store.takeOldPlaces(by: new)
            #expect(f.store.windows.contains { $0.sessions.contains { $0 === session } })
        }
    }
}
