// RunRestoreNewTabTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// A Tab that another Mac adds to a running Project appears here while the Session is open, and one that
/// `batty remote attach` opens has its place (#1134): the app's store on the real gateway and a real
/// `BelfryServer` on 127.0.0.1. The lists come as a server pushes them.
@MainActor
struct RunRestoreNewTabTests {
    private typealias World = RunRestoreWorld

    /// The Session after a relaunch that its server has answered.
    private func withSession(_ body: (World, EndToEndHarness, SessionRuntime) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(limits: TerminalLimits(createRate: .init(perMinute: 600, burst: 50)), runs: true)
        do {
            let w = try World(harness)
            defer { w.tearDown() }
            try await w.open()
            let session = try #require(try w.relaunch())
            await w.answer()
            try await body(w, harness, session)
            // Whatever was shown, nothing was started again or typed.
            #expect(harness.provider.typed == ProjectRunOpenWorld.typed && w.calls.starts.count == 1)
            w.hook.body = nil
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs) }
    private func terminals(_ session: SessionRuntime) -> [String] { tabs(session).compactMap { $0.remote?.terminalID } }
    private func panes(_ session: SessionRuntime) -> [[String]] { session.tree.allPanes.map { $0.tabs.compactMap { $0.remote?.terminalID } } }
    private func puts(_ w: World) -> Int { w.calls.kinds.count { $0 == "runPutArrangement" } }

    /// The server's list from now, between two turns of the registry, with the checks that follow.
    private func push(_ w: World, _ harness: EndToEndHarness) async {
        w.store.remoteTerminalRegistry.take(await harness.provider.terminals(), pin: w.pin)
        while let task = w.store.runCheckTasks[w.pin] {
            guard await awaitTaskBounded(task) else { return }
        }
    }

    /// As ⌘T on another Mac.
    private func addElsewhere(_ mac: EndToEndHarness.OtherMac, _ session: SessionRuntime, slot: String = UUID().uuidString.lowercased(), named name: String? = "Extra") async throws -> String {
        let labels = RunJoin.labels(try #require(session.run), slot: slot)
        guard case .success(.created(let made, _)) = await mac.call(.create(mac.target, CreateTerminalRequest(labels: labels, description: name))) else { throw CancellationError() }
        return made.id
    }

    private func run(_ w: World, _ harness: EndToEndHarness) async throws -> RunStatus {
        guard case .success(.run(let run)) = await harness.call(.run(harness.target, projectID: w.id.uuidString.lowercased())) else { throw CancellationError() }
        return run
    }

    private func saved(_ w: World, _ harness: EndToEndHarness) async throws -> RunArrangement {
        try #require(try await run(w, harness).arrangement.flatMap(RunArrangement.init(decoding:)))
    }

    /// The last Tab of the first Pane goes into a new one.
    @discardableResult
    private func moveLastTab(_ session: SessionRuntime) throws -> PaneRuntime {
        let pane = session.tree.allPanes[0]
        return try #require(session.tree.splitPane(id: pane.id, direction: .horizontal, tabs: [pane.tabs.removeLast()], isSessionSelected: false))
    }

    /// The first Tab of the first Pane goes into a new one below it.
    private func moveFirstTab(_ session: SessionRuntime) throws {
        let pane = session.tree.allPanes[0]
        _ = try #require(session.tree.splitPane(id: pane.id, direction: .vertical, tabs: [pane.tabs.removeFirst()], isSessionSelected: false))
    }

    /// The looks at what was changed, which take `seconds`, end, and what they found is written.
    private func rest(_ w: World, _ session: SessionRuntime, seconds: Int = 1) async throws {
        let clock = try #require(w.store.arrangementClock as? TestClock)
        let look = try #require(w.store.arrangementWatches[session.id]?.look, "a change is noticed")
        for _ in 0..<seconds {
            guard await clock.waitForSleepers(1) else { throw CancellationError() }
            await clock.advance(by: .seconds(1))
        }
        guard await awaitTaskBounded(look) else { throw CancellationError() }
        await awaitTaskBounded(w.store.arrangementSender.task(for: try #require(session.run)))
    }

    // MARK: - A Tab added elsewhere

    @Test func aTabAddedElsewhereAppearsWithoutMovingPanes() async throws {
        try await withSession { w, harness, session in
            try moveLastTab(session)
            session.tree.focusedPaneID = session.tree.allPanes[1].id
            try await rest(w, session)
            let window = try w.window, plain = window.addSession(title: "Plain")
            window.selectedSessionID = plain.id
            let before = (session.tree.root.shape, session.tree.allPanes.map(\.activeTabID), session.tree.focusedPaneID, panes(session))
            let ids = [try await addElsewhere(try harness.otherMac(), session)]
            #expect(await w.asked { await push(w, harness) } == ["runs": 1, "run": 1])
            #expect(panes(session) == [before.3[0] + ids, before.3[1]])
            #expect(session.tree.root.shape == before.0 && session.tree.allPanes.map(\.activeTabID) == before.1 && session.tree.focusedPaneID == before.2)
            #expect(window.selectedSessionID == plain.id && w.store.windows.count == 1)
            let tab = try #require(session.tree.allPanes[0].tabs.last)
            #expect(tab.titleOverride == "Extra" && tab.isAddedToRun && w.requests.last?.request == .runMember(terminalID: ids[0]))
            #expect(tab.bellCount == 0 && w.store.bellFeed.entries.isEmpty)
        }
    }

    /// Nobody controls its terminal, and this Mac may.
    @Test func itOnlyWatches() async throws {
        try await withSession { w, harness, session in
            let id = try await addElsewhere(try harness.otherMac(), session)
            await push(w, harness)
            let tab = try #require(tabs(session).last), channel = try #require(w.channels[id])
            let info = try #require(await harness.provider.terminals().first { $0.id == id })
            #expect(tab.remote?.terminalID == id && info.controller == nil)
            let serving = RemoteTerminalBridgeFixtures.serving([info], capabilities: RemoteTerminalBridgeFixtures.offered)
            channel.reply { call in
                if case .device = call { return .success(.device(RunMemberControlFixtures.device(["controlOwn", "controlOthers"]))) }
                return serving(call)
            }
            tab.remoteBridge?.handleResize(RemoteTerminalBridgeFixtures.grid)
            let open = try #require(await channel.opens.next())
            #expect(open.role == .observer)
        }
    }

    /// The server has it beside the Tab in the second Pane.
    @Test func itGoesBesideItsNeighbor() async throws {
        try await withSession { w, harness, session in
            let second = try moveLastTab(session)
            try await rest(w, session)
            let mac = try harness.otherMac(), slot = UUID().uuidString.lowercased()
            @MainActor func add(_ slot: String, beside pane: Int) async throws -> String {
                let id = try await addElsewhere(mac, session, slot: slot)
                let status = try await run(w, harness)
                var arrangement = try #require(status.arrangement.flatMap(RunArrangement.init(decoding:)))
                guard case .split(var split) = arrangement.root, case .terminals(var terminals) = split.children[pane] else { throw CancellationError() }
                terminals.slots.append(slot)
                split.children[pane] = .terminals(terminals)
                arrangement.root = .split(split)
                let put = RunArrangementPut(arrangement: try #require(arrangement.encoded()), ifRevision: status.arrangementRevision, writeId: slot)
                guard case .success = await mac.call(.runPutArrangement(mac.target, projectID: w.id.uuidString.lowercased(), put)) else { throw CancellationError() }
                return id
            }
            let first = try await add(slot, beside: 1)
            await push(w, harness)
            #expect(second.tabs.compactMap { $0.remote?.terminalID }.last == first && second.tabs.count == 2)
            // Not where nobody would see it.
            try w.window.hidePane(id: second.id)
            let hidden = try await add(UUID().uuidString.lowercased(), beside: 1)
            await push(w, harness)
            #expect(session.tree.allPanes[0].tabs.last?.remote?.terminalID == hidden && second.tabs.count == 2)
        }
    }

    @Test func itsArrivalIsNoChangeToSave() async throws {
        try await withSession { w, harness, session in
            // The user's own change, a moment before it, is still sent.
            try moveLastTab(session)
            let slots = session.tree.allPanes.map { $0.tabs.compactMap(\.runSlot) }
            let id = try await addElsewhere(try harness.otherMac(), session)
            await push(w, harness)
            #expect(terminals(session).contains(id))
            // It came after the first look.
            try await rest(w, session, seconds: 2)
            #expect(puts(w) == 1)
            #expect(try await saved(w, harness).root.leaves.map(\.slots) == slots)
            w.store.detachProject(sessionID: session.id)
            await awaitTaskBounded(w.store.arrangementSender.task(for: SessionRun(pin: w.pin, projectID: w.id, runID: try await run(w, harness).id)))
            #expect(puts(w) == 1)
        }
    }

    /// It is where Batty put it here, and beside another Tab on the server. Only the user's own change is written.
    @Test func whereItIsShownIsNoPlaceThatTheUserChose() async throws {
        try await withSession { w, harness, session in
            let second = try moveLastTab(session)
            try await rest(w, session)
            let mac = try harness.otherMac(), slot = UUID().uuidString.lowercased()
            let id = try await addElsewhere(mac, session, slot: slot)
            await push(w, harness)
            #expect(session.tree.allPanes[0].tabs.last?.remote?.terminalID == id && second.tabs.count == 1)
            // The other Mac writes its place only now.
            let status = try await run(w, harness)
            var arrangement = try #require(status.arrangement.flatMap(RunArrangement.init(decoding:)))
            guard case .split(var split) = arrangement.root, case .terminals(var terminals) = split.children[1] else { throw CancellationError() }
            terminals.slots.append(slot)
            split.children[1] = .terminals(terminals)
            arrangement.root = .split(split)
            let put = RunArrangementPut(arrangement: try #require(arrangement.encoded()), ifRevision: status.arrangementRevision, writeId: slot)
            guard case .success = await mac.call(.runPutArrangement(mac.target, projectID: w.id.uuidString.lowercased(), put)) else { throw CancellationError() }
            // The user splits the Pane that shows it here.
            let count = puts(w)
            try moveFirstTab(session)
            // The arrival has its own look, which goes on.
            try await rest(w, session, seconds: 2)
            #expect(puts(w) == count + 1)
            let places = try await saved(w, harness).root.leaves.map(\.slots)
            let beside = [try #require(second.tabs[0].runSlot), slot]
            #expect(places.count == 3 && places.contains(beside), "\(places)")
        }
    }

    /// It isn't what the user did here, and it isn't left out without a word either.
    @Test(arguments: [false, true])
    func anUpdateAsksAboutIt(changesFirst: Bool) async throws {
        try await withSession { w, harness, session in
            if changesFirst { tabs(session)[0].titleOverride = "mine" }
            _ = try await addElsewhere(try harness.otherMac(), session)
            await push(w, harness)
            let saved = try w.stored().startupCommands.map(\.command)
            for session in [session, try #require(try w.relaunch())] {
                #expect(tabs(session).last?.titleOverride == "Extra")
                let update = try w.update(session)
                #expect(update.conflicts == [.layout])
                #expect(update.project.layout.panes[0].tabs.map(\.title) == [changesFirst ? "mine" : "Server", "Tests", "Shell", "Extra"])
                #expect(update.project.startupCommands.map(\.command) == saved)
            }
        }
    }

    @Test func aTabClosedHereDoesNotComeBack() async throws {
        try await withSession { w, harness, session in
            let ids = terminals(session), mac = try harness.otherMac()
            let id = try await addElsewhere(mac, session)
            await push(w, harness)
            #expect(terminals(session) == ids + [id])
            for tab in [try #require(tabs(session).last), tabs(session)[1]] { await w.close(tab) }
            await w.settled()
            #expect(await w.asked { await push(w, harness) } == [:])
            // Nor with one that is new.
            let next = try await addElsewhere(mac, session)
            await push(w, harness)
            #expect(terminals(session) == [ids[0], ids[2], next])
        }
    }

    /// The server lists it before the Tab knows its terminal.
    @Test func ourOwnNewTabIsNotShownTwice() async throws {
        try await withSession { w, harness, session in
            let tab = try #require(w.store.newTabFollowingHome(in: try w.window))
            guard case .create(let folder, _, let labels, _, _)? = w.requests.last?.request,
                  case .success(.created(let made, _)) = await harness.call(.create(harness.target, CreateTerminalRequest(workingDirectory: folder, labels: labels))) else { throw CancellationError() }
            #expect(await w.asked { await push(w, harness) } == [:])
            #expect(tabs(session).count == 4)
            tab.remote?.apply(RemoteTerminalSnapshot(terminalID: made.id, connection: .live(.controller)))
            #expect(await w.asked { await push(w, harness) } == [:])
            #expect(tabs(session).count == 4)
        }
    }

    /// The Session has only a view left, so there is no Pane for it.
    @Test func aTerminalIsAskedAboutOnce() async throws {
        try await withSession { w, harness, session in
            _ = session.tree.splitPane(id: session.tree.allPanes[0].id, direction: .horizontal, kind: .lmStudioDashboard, contentFactory: { _ in nil }, isSessionSelected: false)
            for tab in tabs(session) { await w.close(tab) }
            await w.settled()
            #expect(session.tree.allPanes.map(\.kind) == [.lmStudioDashboard])
            // Or its write is counted too. The Tabs closed after the first look.
            try await rest(w, session, seconds: 2)
            let mac = try harness.otherMac()
            for round in 0..<2 {
                _ = try await addElsewhere(mac, session)
                for push in 0..<4 {
                    let asked = await w.asked { await self.push(w, harness) }
                    #expect(asked == (push == 0 ? ["runs": 1, "run": 1] : [:]), "\(round).\(push)")
                }
            }
            #expect(session.tree.allPanes.count == 1)
        }
    }

    /// The list has it before its run does. It isn't given up at once, nor asked about for ever.
    @Test func oneThatIsNotInTheRunYetIsAskedAboutAgain() async throws {
        try await withSession { w, harness, session in
            let count = tabs(session).count
            harness.provider.add("coming", creator: harness.creator, replay: Data(), outputOffset: 0, labels: RunJoin.labels(try #require(session.run), slot: "own"))
            var questions = 0
            for _ in 0..<5 { questions += await w.asked { await push(w, harness) }["run"] ?? 0 }
            #expect(questions == 3 && tabs(session).count == count)
        }
    }

    /// The run has it with the second question.
    @Test func aRunThatIsBehindItsListIsReadAgain() async throws {
        try await withSession { w, harness, session in
            let ids = terminals(session), id = try await addElsewhere(try harness.otherMac(), session)
            w.hook.body = { [unowned w] call in
                guard case .run = call, case .success(.run(var status)) = await harness.call(call) else { return nil }
                w.hook.body = nil
                status.slots.removeAll { $0.terminal == id }
                return .success(.run(status))
            }
            await push(w, harness)
            #expect(terminals(session) == ids)
            await push(w, harness)
            #expect(terminals(session) == ids + [id])
        }
    }

    /// The user ends the Project while the server is asked.
    @Test func nothingIsAddedDuringAnEnd() async throws {
        try await withSession { w, harness, session in
            let ids = terminals(session), id = try await addElsewhere(try harness.otherMac(), session)
            w.hook.body = { [unowned w] call in
                guard case .run = call else { return nil }
                w.hook.body = nil
                session.isEndingRun = true
                return nil
            }
            await push(w, harness)
            #expect(terminals(session) == ids)
            // It ended nothing.
            session.isEndingRun = false
            await w.answer()
            #expect(terminals(session) == ids + [id])
        }
    }

    /// One is added while the server is asked about another.
    @Test func aListDuringTheQuestionIsNotMissed() async throws {
        try await withSession { w, harness, session in
            let ids = terminals(session), mac = try harness.otherMac()
            let first = try await addElsewhere(mac, session)
            var second: String?
            w.hook.body = { [unowned w] call in
                guard case .run = call, second == nil else { return nil }
                // The run is read first, without it.
                let answer = await harness.call(call)
                second = try? await addElsewhere(mac, session)
                w.store.remoteTerminalRegistry.take(await harness.provider.terminals(), pin: w.pin)
                return answer
            }
            await push(w, harness)
            #expect(terminals(session) == ids + [first, try #require(second)])
        }
    }

    @Test func aListWithoutNewsAsksNothing() async throws {
        try await withSession { w, harness, session in
            let ids = terminals(session)
            for _ in 0..<3 { #expect(await w.asked { await push(w, harness) } == [:]) }
            // Another Project's, one without a run, and one that a program there made with copied labels.
            let run = try #require(session.run)
            harness.provider.add("plain", creator: harness.creator, replay: Data(), outputOffset: 0)
            harness.provider.add("copied", creator: .local(client: "belfry"), replay: Data(), outputOffset: 0, labels: RunJoin.labels(run, slot: "x"))
            #expect(await w.asked { await push(w, harness) } == [:])
            // While it is being ended nothing is added.
            _ = try await addElsewhere(try harness.otherMac(), session)
            session.isEndingRun = true
            #expect(await w.asked { await push(w, harness) } == [:])
            #expect(terminals(session) == ids)
            session.isEndingRun = false
            await push(w, harness)
            #expect(terminals(session).count == ids.count + 1)
        }
    }

    @Test func aTabEndedElsewhereStays() async throws {
        try await withSession { w, harness, session in
            let ids = terminals(session)
            guard case .success = await harness.call(.terminate(harness.target, id: ids[1])) else { throw CancellationError() }
            await push(w, harness)
            #expect(terminals(session) == ids && session.run != nil)
        }
    }

    @Test func withTheFlagOffNothingAppears() async throws {
        try await withSession { w, harness, session in
            let run = try #require(session.run), file = try w.file()
            _ = try await addElsewhere(try harness.otherMac(), session)
            let plain = try #require(try w.relaunch(file, projectRuns: false))
            await w.store.remoteTerminalRegistry.refresh(pins: [w.pin])
            // Nor does `batty remote attach` know of a place.
            let id = try #require(terminals(plain).first), request = RemoteAttachRequest(terminalID: id, observe: true, paneID: plain.tree.allPanes[0].id)
            let reply = try await w.store.remoteAttachForCLI(request).get()
            #expect(tabs(plain).first { $0.id == reply.tabID }?.runSlot == nil && w.requests.last?.request == .attach(terminalID: id, role: .observer))
            w.store.closeTab(id: reply.tabID)
            await w.settled()
            // As if something had been left of it.
            (plain.run, plain.showsWhatRuns) = (run, true)
            #expect(await w.asked { await push(w, harness) } == [:])
            #expect(tabs(plain).count == 3 && plain.newTabsAskedAbout.isEmpty && w.store.runCheckTasks.isEmpty)
        }
    }

    // MARK: - batty remote attach

    @Test(arguments: [RemoteSplit?.none, .right])
    func aTabAttachedFromTheCLIIsSavedWhereItIs(_ split: RemoteSplit?) async throws {
        try await withSession { w, harness, session in
            let second = try moveLastTab(session)
            try await rest(w, session)
            let tab = session.tree.allPanes[0].tabs[1], id = try #require(tab.remote?.terminalID), slot = try #require(tab.runSlot)
            w.store.closeTab(id: tab.id)
            try await rest(w, session)
            let reply = try await w.store.remoteAttachForCLI(RemoteAttachRequest(terminalID: id, observe: true, paneID: second.id, split: split)).get()
            let opened = try #require(tabs(session).first { $0.id == reply.tabID })
            #expect(opened.runSlot == slot && session.runClosed?.contains(id) == false)
            try await rest(w, session)
            let shown = session.tree.allPanes.map { $0.tabs.compactMap(\.runSlot) }
            #expect(shown.map(\.count) == (split == nil ? [1, 2] : [1, 1, 1]) && shown.last?.last == slot)
            #expect(try await saved(w, harness).root.leaves.map(\.slots) == shown)
        }
    }

    /// It isn't at a place of the running Project there.
    @Test func aTabAttachedInAnotherSessionHasNoPlace() async throws {
        try await withSession { w, harness, session in
            let id = terminals(session)[1], count = puts(w)
            w.store.closeTab(id: tabs(session)[1].id)
            let plain = try w.window.addSession(title: "Plain")
            let reply = try await w.store.remoteAttachForCLI(RemoteAttachRequest(terminalID: id, observe: true, paneID: plain.tree.allPanes[0].id)).get()
            let tab = try #require(plain.tree.allPanes.flatMap(\.tabs).first { $0.id == reply.tabID })
            #expect(tab.runSlot == nil && session.runClosed == [id])
            try await rest(w, session)
            #expect(puts(w) == count)
        }
    }
}

private extension SplitTreeNode {
    /// The Splits and the ids of the Panes, without the sizes.
    var shape: String {
        switch self {
        case .leaf(let pane): pane.id.uuidString
        case .split(_, let direction, let ratio, let left, let right): "\(direction)(\(ratio.value) \(left.shape) \(right.shape))"
        }
    }
}
