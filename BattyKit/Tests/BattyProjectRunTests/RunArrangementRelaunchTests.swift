// RunArrangementRelaunchTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// What the user arranges in a running Project while its server is away, before a quit and right after
/// a launch (#1134): the app's store and layout file on the real gateway and a real `BelfryServer` on
/// 127.0.0.1.
@MainActor
struct RunArrangementRelaunchTests {
    private typealias World = RunRestoreWorld

    private func withWorld(_ body: (World, EndToEndHarness) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(runs: true)
        do {
            let w = try World(harness)
            defer { w.tearDown() }
            try await body(w, harness)
            #expect(harness.provider.typed == ProjectRunOpenWorld.typed && w.first.starts == 1)
            w.hook.body = nil
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    private func away(_ w: World) { w.hook.body = { _ in .failure(RunCallProxy.lost) } }
    private func puts(_ w: World) -> Int { w.calls.kinds.count { $0 == "runPutArrangement" } }
    private func key(_ w: World) -> ProjectRunKey { ProjectRunKey(projectID: w.id, pin: w.pin) }
    private func waiting(_ w: World, _ session: SessionRuntime) throws -> Int { w.store.arrangementSender.waiting(for: try #require(session.run)).count }

    /// The last Tab of the first Pane goes into a new Pane. Batty has no such command, but the next
    /// launch can build it without another terminal.
    @discardableResult
    private func moveLastTab(_ session: SessionRuntime, _ direction: SplitDirection = .horizontal) throws -> PaneRuntime {
        let pane = session.tree.allPanes[0]
        return try #require(session.tree.splitPane(id: pane.id, direction: direction, tabs: [pane.tabs.removeLast()], isSessionSelected: false))
    }

    private func slots(_ session: SessionRuntime) -> [[String]] {
        session.tree.allPanes.map { $0.tabs.compactMap(\.runSlot) }.filter { !$0.isEmpty }
    }

    /// The look at the user's change, and the write if the server is there.
    private func rest(_ w: World, _ session: SessionRuntime) async throws {
        let look = try #require(w.store.arrangementWatches[session.id]?.look, "a change is noticed")
        let clock = try #require(w.store.arrangementClock as? TestClock)
        guard await clock.waitForSleepers(1) else { throw CancellationError() }
        await clock.advance(by: .seconds(1))
        await awaitTaskBounded(look)
        await sent(w)
    }

    /// Whatever is on its way has its answer.
    private func sent(_ w: World) async {
        guard let run = try? w.session.run else { return }
        await awaitTaskBounded(w.store.arrangementSender.task(for: run))
    }

    private func answer(_ w: World) async {
        w.hook.body = nil
        await w.answer()
        await sent(w)
    }

    private func run(_ w: World, _ harness: EndToEndHarness) async throws -> RunStatus {
        guard case .success(.run(let run)) = await harness.call(.run(harness.target, projectID: w.id.uuidString.lowercased())) else { throw CancellationError() }
        return run
    }

    private func saved(_ w: World, _ harness: EndToEndHarness) async throws -> RunArrangement {
        try #require(try await run(w, harness).arrangement.flatMap(RunArrangement.init(decoding:)))
    }

    private func hasUnsent(_ w: World) throws -> Bool { String(decoding: try w.file(), as: UTF8.self).contains("unsent") }

    // MARK: - What waited

    @Test func whatWaitedIsSentAfterARelaunch() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            #expect(try !hasUnsent(w))
            away(w)
            try moveLastTab(opened)
            try await rest(w, opened)
            opened.tree.swapPanes(id: opened.tree.allPanes[0].id, with: opened.tree.allPanes[1].id)
            try await rest(w, opened)
            let shown = slots(opened)
            #expect(shown.map(\.count) == [1, 2] && puts(w) == 0)
            #expect(try hasUnsent(w) && waiting(w, opened) == 1)
            // Also over a launch in which the server never answers.
            for _ in 0..<2 {
                let count = w.calls.calls.count
                let session = try #require(try w.relaunch())
                #expect(try w.calls.calls.count == count && waiting(w, session) == 1 && slots(session) == shown)
                #expect(try hasUnsent(w))
            }
            await answer(w)
            #expect(puts(w) == 1)
            #expect(try await saved(w, harness).root.leaves.map(\.slots) == shown)
            #expect(try !hasUnsent(w), "it is there now")
            // Not a second time.
            try w.relaunch()
            await answer(w)
            #expect(puts(w) == 1)
        }
    }

    /// The Split was a moment ago, and nobody looked yet. Nor does anybody while an End is on its way,
    /// and that one can end nothing.
    @Test(arguments: [false, true]) func theLastChangeBeforeAQuitIsKept(isEnding: Bool) async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            away(w)
            opened.isEndingRun = isEnding
            try moveLastTab(opened)
            let shown = slots(opened)
            #expect(try waiting(w, opened) == 0)
            let file = HostLayoutFile(url: w.first.f.base.appendingPathComponent(HostLayoutFile.fileName))
            let persistence = HostSessionPersistence(file: file, gate: { true })
            // The app is on its way out when the layout is written, and nobody waits for the server.
            HostQuitSequence(persistence: persistence, gate: { true }, setTerminating: { _ in }).quitIsCertain(store: w.store)
            #expect(try waiting(w, opened) == 1)
            // What closes now closes with the quit.
            w.store.stopFollowingArrangement(of: opened)
            await sent(w)
            let session = try #require(try w.relaunch(try Data(contentsOf: file.url)))
            #expect(try waiting(w, session) == 1)
            await answer(w)
            #expect(puts(w) == 1)
            #expect(try await saved(w, harness).root.leaves.map(\.slots) == shown)
        }
    }

    @Test func whatWaitedForAnEndedProjectIsDropped() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            away(w)
            try moveLastTab(opened)
            try await rest(w, opened)
            let session = try #require(try w.relaunch())
            for terminal in await harness.provider.terminals() where terminal.state == .running {
                try? await harness.provider.terminate(terminal.id, by: .init(deviceName: "", keyHash: harness.gateway.pin.hex))
            }
            await answer(w)
            #expect(try puts(w) == 0 && waiting(w, session) == 0 && !hasUnsent(w))
        }
    }

    // MARK: - Right after a launch

    @Test func aMoveBeforeTheFirstAnswerIsSaved() async throws {
        try await withWorld { w, harness in
            try await w.open()
            let session = try #require(try w.relaunch())
            away(w)
            try moveLastTab(session, .vertical)
            try await rest(w, session)
            // And one that nobody has looked at when the server answers.
            let split = try #require(session.tree.root.splitID)
            session.tree.updateRatio(forSplitID: split, to: 0.7)
            #expect(try puts(w) == 0 && waiting(w, session) == 1)
            await answer(w)
            try await rest(w, session)
            let root = try await saved(w, harness).root
            guard case .split(let saved) = root else { throw CancellationError() }
            #expect(root.leaves.map(\.slots) == slots(session) && saved.direction == .vertical)
            #expect(abs((saved.sizes?.first ?? 0) - 0.7) < 0.01)
            #expect(try !hasUnsent(w))
        }
    }

    /// Before the answer, with it and at the next launch.
    @Test func aRestoreIsNoChange() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            try moveLastTab(opened)
            try await rest(w, opened)
            #expect(puts(w) == 1)
            for _ in 0..<2 {
                let session = try #require(try w.relaunch())
                #expect(w.store.arrangementWatches[session.id] != nil)
                await answer(w)
                w.store.takeArrangement(of: session)
                #expect(!w.store.arrangementSender.isBusy(key(w)) && w.store.arrangementWatches.count == 1)
            }
            #expect(puts(w) == 1)
            #expect(try await run(w, harness).arrangementRevision == 2)
        }
    }

    /// A view that this Batty can't build again stays in the running Project.
    @Test func aViewThatDidNotComeBackIsNotRemoved() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            let server = RemoteServerRef(pin: w.pin, name: "server")
            let view = opened.tree.splitPane(id: opened.tree.allPanes[0].id, direction: .horizontal, kind: .logs, contentFactory: { _ in nil }, source: .server(server), remoteViewsGateOpen: true, isSessionSelected: false)
            #expect(view != nil)
            try await rest(w, opened)
            #expect(try await saved(w, harness).root.leaves.map(\.slots.count) == [3, 0])
            let session = try #require(try w.relaunch())
            #expect(session.tree.allPanes.count == 1)
            try moveLastTab(session, .vertical)
            await answer(w)
            try await rest(w, session)
            #expect(puts(w) == 2)
            #expect(try await saved(w, harness).root.leaves.map(\.slots.count).sorted() == [0, 1, 2])
        }
    }

    /// The run's check brings a Tab back that the layout lost. That is no change of the user's, and what
    /// waited is sent as it was.
    @Test(arguments: [0, 1]) func aSessionThatComesBackInPartLosesNoPlace(pane: Int) async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            away(w)
            try moveLastTab(opened)
            try await rest(w, opened)
            let shown = slots(opened)
            #expect(shown.map(\.count) == [2, 1])
            var layout = try #require(HostLayoutSnapshot.decode(try w.file()))
            #expect(layout.windowsWithAllPanes == nil && layout.windowsWithRemote != nil)
            for (at, window) in (layout.windowsWithRemote ?? []).enumerated() {
                for index in window.sessions.indices {
                    layout.windowsWithRemote?[at].sessions[index].layout.updatePane(id: opened.tree.allPanes[pane].id) { $0.tabs.removeLast() }
                }
            }
            let session = try #require(try w.relaunch(try layout.encoded()))
            #expect(slots(session).flatMap { $0 }.count == 2)
            await answer(w)
            #expect(Set(slots(session).flatMap { $0 }) == Set(shown.flatMap { $0 }), "it is back")
            w.store.takeArrangement(of: session)
            #expect(puts(w) == 1 && !w.store.arrangementSender.isBusy(key(w)))
            #expect(try await saved(w, harness).root.leaves.map(\.slots) == shown)
        }
    }

    @Test func aMacThatWakesSendsOnce() async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            away(w)
            try moveLastTab(opened)
            try await rest(w, opened)
            let session = try #require(try w.relaunch())
            w.hook.body = nil
            for _ in 0..<2 { w.store.remoteTerminalRegistry.noteWake() }
            await awaitTaskBounded(w.store.remoteTerminalRegistry.eventTask)
            await answer(w)
            #expect(puts(w) == 1)
            #expect(try await saved(w, harness).root.leaves.map(\.slots) == slots(session))
        }
    }

    // MARK: - The file

    /// The Session comes back whole, and what the user does then is saved.
    @Test(arguments: [#"7"#, #""""#, #"null"#, #""nonsense""#, #""[{}]""#]) func aDamagedEntryCostsOnlyItself(value: String) async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            away(w)
            try moveLastTab(opened)
            try await rest(w, opened)
            var root = try #require(JSONSerialization.jsonObject(with: try w.file()) as? [String: Any])
            root["projectRuns"] = try #require(root["projectRuns"] as? [String: [String: Any]]).mapValues { entry in
                var entry = entry
                #expect(entry["unsent"] is String)
                entry["unsent"] = try? JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)
                return entry
            }
            let session = try #require(try w.relaunch(try JSONSerialization.data(withJSONObject: root)))
            #expect(session.run == opened.run && session.runPlace == opened.runPlace && slots(session) == slots(opened))
            #expect(try waiting(w, session) == 0 && !hasUnsent(w))
            await answer(w)
            #expect(puts(w) == 0)
            let own = try #require(try moveLastTab(session).tabs[0].runSlot)
            try await rest(w, session)
            #expect(try puts(w) == 1 && waiting(w, session) == 0)
            #expect(try await saved(w, harness).root.leaves.map(\.slots).contains([own]))
        }
    }

    /// A file from before it, and what an older Batty reads: everything else is the same.
    @Test func anOlderFileHasNothingToSend() async throws {
        try await withWorld { w, _ in
            let opened = try await w.open()
            away(w)
            try moveLastTab(opened)
            try await rest(w, opened)
            let with = try w.file()
            w.store.dropArrangementChanges(ofRunAt: key(w))
            let without = try w.file()
            #expect(String(decoding: with, as: UTF8.self).contains("unsent") && !String(decoding: without, as: UTF8.self).contains("unsent"))
            var snapshot = try #require(HostLayoutSnapshot.decode(with))
            for id in (snapshot.projectRuns ?? [:]).keys { snapshot.projectRuns?[id]?.unsent = nil }
            #expect(try snapshot.encoded() == without)
            let session = try #require(try w.relaunch(without))
            await answer(w)
            #expect(try puts(w) == 0 && waiting(w, session) == 0 && slots(session) == slots(opened))
        }
    }

    /// With Remote Terminals off, or its Tabs held back, it waits for a launch that can send it.
    @Test(arguments: [true, false]) func aHeldSessionKeepsWhatWaits(hasLocalTab: Bool) async throws {
        try await withWorld { w, harness in
            let opened = try await w.open()
            away(w)
            try moveLastTab(opened)
            if hasLocalTab { opened.tree.allPanes[0].addTab(workingDirectory: "/tmp") }
            try await rest(w, opened)
            let shown = slots(opened), before = w.calls.calls.count
            #expect((try w.relaunch(remoteTerminals: false) != nil) == hasLocalTab)
            #expect(try w.store.arrangementWatches.isEmpty && hasUnsent(w) && w.calls.calls.count == before)
            let session = try #require(try w.relaunch())
            await answer(w)
            #expect(puts(w) == 1 && slots(session) == shown)
            #expect(try await saved(w, harness).root.leaves.map(\.slots) == shown)
        }
    }
}

private extension SplitTreeNode {
    var splitID: UUID? { if case .split(let id, _, _, _, _) = self { id } else { nil } }
}
