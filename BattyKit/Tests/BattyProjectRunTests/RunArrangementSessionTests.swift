// RunArrangementSessionTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// What the user changes in the Session of a running Project is there at the next Attach (#1134):
/// the app's store and Session on the real gateway and a real `BelfryServer` on 127.0.0.1, which
/// counts what it types. A `TestClock` paces the looks.
@MainActor
struct RunArrangementSessionTests {
    private typealias World = ProjectRunOpenWorld

    /// One Batty with the server.
    @MainActor
    private final class Fixture: RunCallWaits {
        let harness: EndToEndHarness
        let w: World
        /// Answers a call in place of the server.
        let hook = RunCallHook()
        let clock = TestClock()
        var store: AppStateStore { w.store }
        var calls: RunCallProxy { w.calls }
        var key: ProjectRunKey { ProjectRunKey(projectID: w.id, pin: harness.target.pin) }
        var puts: Int { w.calls.kinds.count { $0 == "runPutArrangement" } }

        init(_ harness: EndToEndHarness, projectRuns: Bool = true) throws {
            self.harness = harness
            let hook = hook
            w = try World(pin: harness.target.pin, projectRuns: projectRuns, calls: RunCallProxy { call in
                if let body = hook.body, let answer = await body(call) { return answer }
                return await harness.call(call)
            })
            store.arrangementClock = clock
        }

        func run(_ id: UUID? = nil) async throws -> RunStatus {
            guard case .success(.run(let run)) = await harness.call(.run(harness.target, projectID: (id ?? w.id).uuidString.lowercased())) else { throw CancellationError() }
            return run
        }

        /// The Panes that the server has.
        func saved() async throws -> RunArrangement { try #require(try await run().arrangement.flatMap(RunArrangement.init(decoding:))) }

        func look(at session: SessionRuntime) -> Task<Void, Never>? { store.arrangementWatches[session.id]?.look }

        /// One second passes. False when no look waited for it.
        func second() async throws {
            guard await clock.waitForSleepers(1) else { throw CancellationError() }
            await clock.advance(by: .seconds(1))
        }

        /// The user's last change rests, and is written.
        func rest(_ session: SessionRuntime) async throws {
            let look = try #require(look(at: session), "a change is noticed")
            try await second()
            await awaitTaskBounded(look)
            await written()
        }

        func written() async {
            let (sender, key) = (store.arrangementSender, key)
            await awaitTaskBounded(Task { await sender.settled(key) })
        }

        @discardableResult
        func attach(_ id: UUID? = nil) async throws -> SessionRuntime {
            var result: ProjectOpenOutcome?
            store.requestAttach(ProjectRunKey(projectID: id ?? w.id, pin: harness.target.pin)) { result = $0 }
            await finish(\.projectAttachTask)
            return try #require(result).get().session
        }

        /// ⌘T, or a Split with a terminal, with what the server answers to the Tab.
        @discardableResult
        func add(_ placement: RemoteCreatePlacement, to pane: PaneRuntime, of session: SessionRuntime, named name: String? = nil) async throws -> TabRuntime {
            guard case .created(let id) = store.createRemoteTerminal(paneID: pane.id, placement: placement, in: try w.f.window(of: session)) else { throw CancellationError() }
            let tab = try #require(session.tree.allPanes.flatMap(\.tabs).first { $0.id == id })
            let create = try #require(w.f.lastCreate)
            guard case .success(.created(let made, _)) = await harness.call(.create(harness.target, CreateTerminalRequest(labels: create.labels, tags: create.tags, description: name))) else {
                throw CancellationError()
            }
            tab.titleOverride = name
            tab.remote?.apply(RemoteTerminalSnapshot(terminalID: made.id, connection: .live(.controller)))
            // The looks began before the server's answer, so there is another one after this.
            try await second()
            guard await clock.waitForSleepers(1) else { throw CancellationError() }
            return tab
        }
    }

    private func withOpen(permissions: DevicePermissions = .standard, _ body: (Fixture, SessionRuntime) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(permissions: permissions, limits: TerminalLimits(createRate: .init(perMinute: 600, burst: 50)), runs: true)
        do {
            let f = try Fixture(harness)
            defer { f.w.tearDown() }
            _ = await f.w.open(answer: .run(rememberApproval: true))
            try await body(f, try #require(f.w.sessions.first))
            // Whatever was done, nothing was started again, ended or typed.
            #expect(harness.provider.typed == World.typed && f.w.starts == 1)
            #expect(await harness.provider.terminals().allSatisfy { $0.state == .running })
            f.hook.body = nil
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    /// The terminals of each Pane.
    private func panes(_ session: SessionRuntime) -> [[String]] { session.tree.allPanes.map { $0.tabs.compactMap { $0.remote?.terminalID } } }
    private func names(_ session: SessionRuntime) -> [[String?]] { session.tree.allPanes.map { $0.tabs.map(\.titleOverride) } }

    private func ratio(_ session: SessionRuntime) -> (id: UUID, value: Double)? {
        if case .split(let id, _, let ratio, _, _) = session.tree.root { (id, ratio.value) } else { nil }
    }

    // MARK: - Detach and Attach

    @Test func aSplitIsThereAfterDetachAndAttach() async throws {
        try await withOpen { f, session in
            try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session, named: "Logs")
            try await f.add(.tab, to: session.tree.allPanes[1], of: session, named: "Notes")
            session.tree.updateRatio(forSplitID: try #require(ratio(session)).id, to: 0.7)
            try await f.second()
            try await f.rest(session)
            #expect(f.puts == 1, "all of it is one write")
            let (shown, titles) = (panes(session), names(session))
            #expect(shown.map(\.count) == [3, 2] && titles == [["Server", "Tests", "Shell"], ["Logs", "Notes"]])
            f.store.detachProject(sessionID: session.id)
            let again = try await f.attach()
            #expect(again !== session && panes(again) == shown && names(again) == titles)
            #expect(abs((ratio(again)?.value ?? 0) - 0.7) < 0.01)
            // And a swap.
            let two = again.tree.allPanes
            again.tree.swapPanes(id: two[0].id, with: two[1].id)
            try await f.rest(again)
            f.store.detachProject(sessionID: again.id)
            let swapped = try await f.attach()
            #expect(panes(swapped) == shown.reversed() && f.puts == 2)
        }
    }

    @Test func anotherMacsAttachShowsIt() async throws {
        try await withOpen { f, session in
            try await f.add(.split(.horizontal), to: session.tree.allPanes[0], of: session)
            try await f.rest(session)
            let there = try Fixture(f.harness)
            defer { there.w.tearDown() }
            let theirs = try await there.attach(f.w.id)
            #expect(panes(theirs) == panes(session))
            // Each splits. The other one's Panes don't move, and both new ones are kept.
            let mine = panes(session)
            try await there.add(.split(.vertical), to: theirs.tree.allPanes[1], of: theirs)
            let look = try #require(there.look(at: theirs))
            try await there.second()
            await awaitTaskBounded(look)
            let sender = there.store.arrangementSender, key = f.key
            await awaitTaskBounded(Task { await sender.settled(key) })
            #expect(there.puts == 1 && panes(session) == mine)
            try await f.add(.tab, to: session.tree.allPanes[0], of: session)
            try await f.rest(session)
            f.store.detachProject(sessionID: session.id)
            let again = try await f.attach()
            #expect(panes(again).map(\.count) == [4, 1, 1])
            #expect(Set(panes(again).flatMap(\.self)) == Set(panes(session).flatMap(\.self) + panes(theirs).flatMap(\.self)))
        }
    }

    /// Before the look had its turn.
    @Test func detachSendsTheLastChange() async throws {
        try await withOpen { f, session in
            try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session)
            let shown = panes(session)
            #expect(f.puts == 0)
            f.store.detachProject(sessionID: session.id)
            #expect(f.w.sessions.isEmpty && f.store.arrangementWatches.isEmpty)
            await f.written()
            let saved = try await f.saved()
            #expect(f.puts == 1 && saved.root.leaves.map(\.slots.count) == shown.map(\.count))
        }
    }

    @Test func attachWaitsForTheLastChange() async throws {
        try await withOpen { f, session in
            try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session)
            let shown = panes(session)
            // The server takes its time with the write, until the Attach waits for it.
            let limit = try #require(f.store.remoteListWaitClock as? TestClock), harness = f.harness
            var isHeld = true
            f.hook.body = { call in
                guard case .runPutArrangement = call, isHeld else { return nil }
                isHeld = false
                // The limits of this write and of the Attach, and the Attach's sheet.
                #expect(await limit.waitForSleepers(3))
                return await harness.call(call)
            }
            f.store.detachProject(sessionID: session.id)
            let again = try await f.attach()
            #expect(panes(again) == shown && !isHeld)
        }
    }

    /// Two seconds, and it opens as the server has it.
    @Test func anAttachDoesNotWaitForEver() async throws {
        try await withOpen { f, session in
            try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session)
            let limit = try #require(f.store.remoteListWaitClock as? TestClock)
            let (gate, open) = AsyncStream<Void>.makeStream()
            f.hook.body = { call in
                guard case .runPutArrangement = call else { return nil }
                for await _ in gate { break }
                return .failure(RunCallProxy.lost)
            }
            f.store.detachProject(sessionID: session.id)
            var result: ProjectOpenOutcome?
            f.store.requestAttach(f.key) { result = $0 }
            guard await limit.waitForSleepers(3) else { throw CancellationError() }
            await limit.advance(by: .seconds(2))
            await f.finish(\.projectAttachTask)
            let opened = try #require(result).get().session
            #expect(panes(opened).map(\.count) == [4], "the new terminal is there, last in the first Pane")
            open.finish()
            await awaitTaskBounded(f.store.arrangementSender.task(for: try #require(session.run)))
        }
    }

    // MARK: - When

    @Test func severalChangesMakeOneWrite() async throws {
        try await withOpen { f, session in
            for _ in 0..<3 { try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session) }
            let before = f.w.calls.kinds.count
            try await f.rest(session)
            #expect(Array(f.w.calls.kinds.dropFirst(before)).filter { $0.hasPrefix("run") && $0 != "runs" } == ["run", "runPutArrangement"])
            #expect(try await f.saved().root.leaves.count == 4)
            // No timer runs while nothing changes.
            #expect(f.clock.pendingCount == 0 && f.look(at: session) == nil)
        }
    }

    @Test func aDragIsWrittenOnceAfterIt() async throws {
        try await withOpen { f, session in
            try await f.add(.split(.horizontal), to: session.tree.allPanes[0], of: session)
            try await f.rest(session)
            let split = try #require(ratio(session)).id
            session.tree.updateRatio(forSplitID: split, to: 0.55)
            #expect(await f.clock.waitForSleepers(1))
            for position in 2...4 {
                session.tree.updateRatio(forSplitID: split, to: 0.5 + Double(position) / 20)
                try await f.second()
                // It moved since the last look, so there is another one.
                #expect(await f.clock.waitForSleepers(1))
                #expect(f.puts == 1)
            }
            try await f.rest(session)
            #expect(f.puts == 2)
            guard case .split(let saved) = try await f.saved().root else { throw CancellationError() }
            #expect(abs((saved.sizes?.first ?? 0) - 0.7) < 0.01)
        }
    }

    @Test func aTabCountsOnceItsTerminalIsThere() async throws {
        try await withOpen { f, session in
            // Its create is on its way, and may be refused.
            #expect(f.store.newTabFollowingHome(in: try f.w.f.window(of: session)) != nil)
            let before = f.w.calls.kinds.count
            try await f.rest(session)
            #expect(!f.w.calls.kinds.dropFirst(before).contains("run") && f.puts == 0)
        }
    }

    @Test func focusAndHidingSendNothing() async throws {
        try await withOpen { f, session in
            try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session)
            try await f.rest(session)
            let window = try f.w.f.window(of: session), pane = session.tree.allPanes[0]
            pane.activeTabID = pane.tabs[1].id
            window.focusPane(id: pane.id)
            window.hidePane(id: session.tree.allPanes[1].id)
            #expect(f.look(at: session) == nil && f.puts == 1)
        }
    }

    /// The terminal runs on, and has its place at the next Attach.
    @Test func commandWSendsNothing() async throws {
        try await withOpen { f, session in
            try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session)
            try await f.rest(session)
            let shown = panes(session)
            f.store.closeTab(id: session.tree.allPanes[0].tabs[1].id)
            f.store.closeTab(id: session.tree.allPanes[1].tabs[0].id)
            try await f.rest(session)
            #expect(f.puts == 1)
            f.store.detachProject(sessionID: session.id)
            let again = try await f.attach()
            #expect(panes(again) == shown && f.puts == 1)
        }
    }

    @Test func aViewPaneIsKeptAndGoesWhenItCloses() async throws {
        try await withOpen { f, session in
            let window = try f.w.f.window(of: session)
            let view = session.tree.splitPane(id: session.tree.allPanes[0].id, direction: .horizontal, kind: .lmStudioDashboard, contentFactory: { _ in nil }, isSessionSelected: false)
            let pane = try #require(view)
            try await f.rest(session)
            #expect(try await f.saved().root.leaves.map(\.slots.count) == [3, 0])
            window.closePane(id: pane.id, refuseIfAppsLastPane: false)
            try await f.rest(session)
            #expect(try await f.saved().root.leaves.map(\.slots.count) == [3] && f.puts == 2)
        }
    }

    // MARK: - What Batty does itself

    @Test func anAttachIsNoChange() async throws {
        try await withOpen { f, session in
            try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session)
            try await f.rest(session)
            f.store.detachProject(sessionID: session.id)
            let again = try await f.attach()
            #expect(f.store.arrangementWatches[again.id] != nil && f.look(at: again) == nil)
            f.store.detachProject(sessionID: again.id)
            await f.written()
            #expect(f.puts == 1)
        }
    }

    /// Batty adds a Tab for another Mac's terminal. What the user had just changed is still sent.
    @Test func aTabThatBattyAddsIsNoChange() async throws {
        try await withOpen { f, session in
            let split = try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session)
            let run = try #require(session.run), slot = UUID().uuidString.lowercased()
            guard case .success(.created(let made, _)) = await f.harness.call(.create(f.harness.target, CreateTerminalRequest(labels: RunJoin.labels(run, slot: slot)))) else { throw CancellationError() }
            f.store.addTab(for: RunSlot(slot: slot, terminal: made.id, state: .running), info: made, to: session, pin: run.pin)
            #expect(panes(session).map(\.count) == [4, 1])
            await f.written()
            var saved = try await f.saved()
            let own = try #require(split.runSlot)
            #expect(f.puts == 1 && saved.root.leaves.map(\.slots) == [Array(session.tree.allPanes[0].tabs.compactMap(\.runSlot).prefix(3)), [own]])
            try await f.second()
            try await f.rest(session)
            saved = try await f.saved()
            #expect(f.puts == 1 && !saved.root.leaves.flatMap(\.slots).contains(slot))
        }
    }

    // MARK: - Without the server, or without the right

    @Test func whatWaitsGoesOutWhenTheServerAnswers() async throws {
        try await withOpen { f, session in
            f.hook.body = { _ in .failure(RunCallProxy.lost) }
            try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session)
            try await f.rest(session)
            let run = try #require(session.run)
            #expect(f.puts == 0 && f.store.arrangementSender.waiting(for: run).count == 1)
            f.hook.body = nil
            await f.store.remoteTerminalRegistry.refresh(pins: [run.pin])
            await awaitTaskBounded(f.store.arrangementSender.task(for: run))
            let saved = try await f.saved()
            #expect(f.puts == 1 && saved.root.leaves.count == 2)
        }
    }

    /// The list says that every terminal is another Mac's. The run isn't even read.
    @Test func aMacThatMayControlNoneAsksNothing() async throws {
        try await withOpen { f, session in
            let mac = try f.harness.otherMac()
            let there = try World(pin: f.harness.target.pin, calls: RunCallProxy { await mac.call($0) })
            defer { there.tearDown() }
            var result: ProjectOpenOutcome?
            there.store.requestAttach(f.key) { result = $0 }
            await there.finish(\.projectAttachTask)
            let theirs = try #require(result).get().session
            await there.store.remoteTerminalRegistry.refresh(pins: [f.key.pin])
            let pane = theirs.tree.allPanes[0], before = there.calls.kinds.count
            _ = theirs.tree.splitPane(id: pane.id, direction: .horizontal, kind: .lmStudioDashboard, contentFactory: { _ in nil }, isSessionSelected: false)
            there.store.takeArrangement(of: theirs)
            #expect(!there.store.arrangementSender.isBusy(f.key) && there.calls.kinds.count == before)
            // Where the list says nothing yet, the server refuses.
            #expect(try await f.run().arrangementRevision == 1 && session.run != nil)
        }
    }

    // MARK: - The end

    @Test func anEndDropsWhatWaits() async throws {
        let harness = try await EndToEndHarness(runs: true)
        do {
            let f = try Fixture(harness)
            defer { f.w.tearDown() }
            _ = await f.w.open(answer: .run(rememberApproval: true))
            let session = try #require(f.w.sessions.first)
            var waited: [Int] = [], isKept = false
            f.hook.body = { [unowned f] call in
                if case .runEnd = call { waited.append(f.store.arrangementSender.waiting(for: SessionRun(pin: f.key.pin, projectID: f.w.id, runID: session.run?.runID ?? "")).count) }
                if case .runEnd = call { isKept = session.run.flatMap(f.store.unsentArrangement(of:)) != nil }
                return if case .runPutArrangement = call { .failure(RunCallProxy.lost) } else { nil }
            }
            try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session)
            try await f.rest(session)
            let run = try #require(session.run)
            func ask() async throws -> EndProjectRequest {
                f.store.requestEndProject(f.key, from: session.id)
                await f.finish(\.projectEndTask)
                return try #require(f.store.windows.flatMap(\.pendingProjectEnds).first)
            }
            f.store.cancelProjectEnd(questionID: try await ask().id)
            #expect(f.store.arrangementSender.waiting(for: run).count == 1, "the question changes nothing")
            f.store.confirmProjectEnd(questionID: try await ask().id)
            await f.finish(\.projectEndTask)
            #expect(waited == [1] && isKept, "an End that ends nothing leaves it")
            #expect(f.store.unsentArrangement(of: run) == nil, "nor is it kept over a quit")
            #expect(f.w.sessions.isEmpty && !f.store.arrangementSender.isBusy(f.key) && f.store.arrangementWatches.isEmpty)
            f.hook.body = nil
            f.store.arrangementSender.serverAnswered(pin: f.key.pin)
            #expect(f.store.arrangementSender.task(for: run) == nil && harness.provider.typed == World.typed)
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    /// Neither what waited before it is lost, nor what the user did just before or while it was sent.
    @Test func anEndThatEndsNothingLosesNoChange() async throws {
        try await withOpen { f, session in
            var isRefused = false
            f.hook.body = { call in
                switch call {
                case .runPutArrangement where !isRefused: return .failure(RunCallProxy.lost)
                case .runEnd:
                    let panes = session.tree.allPanes
                    session.tree.swapPanes(id: panes[0].id, with: panes[1].id)
                    isRefused = true
                    return .failure(.runRefused(RunRefusal(error: "", code: BelfryErrorCode.notPermitted)))
                default: return nil
                }
            }
            try await f.add(.split(.vertical), to: session.tree.allPanes[0], of: session)
            try await f.rest(session)
            f.store.requestEndProject(f.key, from: session.id)
            await f.finish(\.projectEndTask)
            f.store.confirmProjectEnd(questionID: try #require(f.store.windows.flatMap(\.pendingProjectEnds).first).id)
            await f.finish(\.projectEndTask)
            #expect(isRefused && f.w.sessions.count == 1 && !session.isEndingRun)
            await f.written()
            #expect(!f.store.arrangementSender.isBusy(f.key))
            #expect(try await f.saved().root.leaves.map(\.slots.count) == [1, 3])
        }
    }

    /// A Session stays when it has other Tabs. Its run is over, so nobody is asked about it.
    @Test func aChangeAfterTheEndAsksNothing() async throws {
        try await withOpen { f, session in
            session.endedRunID = session.run?.runID
            session.tree.allPanes[0].tabs.swapAt(0, 1)
            f.store.takeArrangement(of: session)
            #expect(!f.store.arrangementSender.isBusy(f.key))
        }
    }

    /// One Tab after another with ⌘W, which ends in no Detach.
    @Test func aSessionThatClosesWithItsLastTabIsFollowedNoLonger() async throws {
        try await withOpen { f, session in
            for tab in session.tree.allPanes.flatMap(\.tabs) { f.store.closeTab(id: tab.id) }
            #expect(f.w.sessions.isEmpty && f.store.arrangementWatches.isEmpty)
        }
    }

    @Test func aSessionOfAnotherProjectIsNotFollowed() async throws {
        try await withOpen { f, session in
            session.forgetRun()
            session.tree.allPanes[0].tabs.swapAt(0, 1)
            f.store.takeArrangement(of: session)
            #expect(f.store.arrangementWatches.isEmpty && f.puts == 0)
        }
    }

    @Test func withTheFlagOffNothingIsWatchedOrSent() async throws {
        let harness = try await EndToEndHarness(runs: true)
        do {
            let f = try Fixture(harness, projectRuns: false)
            defer { f.w.tearDown() }
            let session = f.store.windows[0].sessions[0]
            session.projectID = f.w.id
            session.run = SessionRun(pin: f.key.pin, projectID: f.w.id, runID: "run")
            session.runPlace = SessionRunPlace(pin: f.key.pin, folder: "/")
            f.store.followArrangement(of: session)
            #expect(f.store.arrangementWatches.isEmpty)
            _ = session.tree.splitPane(id: session.tree.allPanes[0].id, direction: .horizontal, kind: .lmStudioDashboard, contentFactory: { _ in nil }, isSessionSelected: false)
            f.store.takeArrangement(of: session)
            await f.store.waitForRunPlaces(andArrangementOf: f.key)
            f.store.dropArrangementChanges(ofRunAt: f.key)
            // Nor is a file with a change that waits looked at.
            let run = try #require(session.run), pane = ShownArrangement.Pane(id: UUID(), content: .terminals(slots: ["a"]))
            let change = RunArrangementChange(from: ShownArrangement(), to: ShownArrangement(root: .leaf(pane)))
            var layout = HostLayoutSnapshot.capture(windows: f.store.windows) { _ in nil }
            layout.projectRuns = [session.id.uuidString: .init(unsent: KeptArrangementChanges.text([change]))]
            f.store.restoreArrangements(in: f.store.windows, from: layout)
            #expect(f.store.arrangementWatches.isEmpty && f.store.arrangementSender.waiting(for: run).isEmpty)
            f.store.arrangementSender.restore([change], for: run)
            #expect(f.store.unsentArrangement(of: run) == nil)
            #expect(f.clock.pendingCount == 0 && f.w.calls.calls.isEmpty)
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }
}
