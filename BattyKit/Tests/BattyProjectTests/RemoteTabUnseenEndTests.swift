// RemoteTabUnseenEndTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

/// A remote Tab whose end nobody saw, or that had no terminal yet, over a quit
/// (#1278): through the layout file, and in an Update of its Project.
@MainActor
struct RemoteTabUnseenEndTests {
    typealias Base = RemoteTerminalBridgeFixtures

    enum End: CaseIterable, Sendable {
        case exited, gone
    }

    /// One run of Batty: a store and the channel of each remote Tab.
    @MainActor
    private final class Run {
        let store: AppStateStore
        let channels: Channels
        let sessionID: UUID

        init(store: AppStateStore, channels: Channels, sessionID: UUID) {
            (self.store, self.channels, self.sessionID) = (store, channels, sessionID)
        }

        var session: SessionRuntime? { store.windows.flatMap(\.sessions).first { $0.id == sessionID } }
        var tabs: [TabRuntime] { session?.tree.allPanes.flatMap(\.tabs) ?? [] }

        /// What a quit leaves in the file.
        func quit() throws -> HostLayoutSnapshot {
            let data = try HostLayoutSnapshot.capture(windows: store.windows, frame: { _ in nil }, held: store.heldRemoteLayout).encoded()
            for tab in store.remoteTabs() { tab.remoteBridge?.detach() }
            return try #require(HostLayoutSnapshot.decode(data))
        }

        func select(_ id: UUID) throws {
            let window = try #require(store.windows.first { $0.sessions.contains { $0.id == id } })
            window.selectedSessionID = id
        }

        /// The Tab listens, as in a Session that wasn't opened since launch.
        func listen(_ index: Int) async throws -> FakeRemoteChannel.Open {
            let bridge = try #require(tabs[index].remoteBridge), channel = try #require(channels.all[tabs[index].id])
            channel.reply(Base.serving([Base.info(try #require(bridge.persistedRecord?.terminalID))], capabilities: Base.offered))
            bridge.listen { _ in }
            let open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            open.replay("$ make", start: 0)
            return open
        }

        private static func ended(_ id: String) -> (GatewayCall) -> Result<GatewayReply, GatewayCallError> {
            let info = Base.info(id, state: .exited(code: 1)), output = Data("$ make\r\ndone\r\n".utf8)
            return { call in
                switch call {
                case .terminals: .success(.terminals([info]))
                case .rawOutput: .success(.rawOutput(GatewayRawOutput(bytes: output, truncated: false)))
                case .terminalStatuses: .success(.terminalStatuses([TerminalRecordStatus(id: id, state: .exited, record: TerminalRecord(info, outputOffset: UInt64(output.count)), terminal: info)]))
                default: .success(.done)
                }
            }
        }

        /// The Tab's terminal ends or goes away while the Tab listens.
        func end(_ index: Int, _ end: End) async throws {
            let open = try await listen(index)
            let bridge = try #require(tabs[index].remoteBridge), channel = try #require(channels.all[tabs[index].id])
            switch end {
            case .exited:
                channel.reply(Self.ended(try #require(bridge.persistedRecord?.terminalID)))
                open.events(.frame(.exited(code: 1, runtimeMilliseconds: 5)))
                await bridge.pendingEndedOutput?.value
                #expect(bridge.currentConnection == .ended(exitCode: 1), "test setup")
            case .gone:
                channel.reply(Base.serving([], capabilities: Base.offered))
                open.events(.ended(.gone, terminal: nil))
                #expect(bridge.currentConnection == .stopped(.gone), "test setup")
            }
        }

        /// Shows the Session's Tab and waits until it says how it is.
        func show(_ index: Int, _ end: End) async throws {
            try select(sessionID)
            let tab = tabs[index]
            for pane in session?.tree.allPanes ?? [] where pane.tabs.contains(where: { $0.id == tab.id }) { pane.activeTabID = tab.id }
            let bridge = try #require(tab.remoteBridge), channel = try #require(channels.all[tab.id])
            switch end {
            case .exited: channel.reply(Self.ended(try #require(bridge.persistedRecord?.terminalID)))
            case .gone: channel.reply(Base.serving([], capabilities: Base.offered))
            }
            bridge.handleResize(Base.grid)
            await bridge.pendingAttach?.value
            await bridge.pendingEndedOutput?.value
        }
    }

    @MainActor
    private final class Channels {
        var all: [UUID: FakeRemoteChannel] = [:]
    }

    private static let build = ProjectTab(title: "build", workingDirectory: ".", startupCommand: "make")
    private static let src = ProjectTab(title: "src", workingDirectory: "src")

    private static func fixture() throws -> RemoteProjectFixture {
        let f = try RemoteProjectFixture(startupCommand: "make", plainSession: true)
        var project = f.project
        project.layout = ProjectLayout(root: .pane(.terminal(tabs: [build, src])), preset: .singlePane)
        try f.store.projectStore.upsert(project)
        return f
    }

    /// Opens the Project. Each Tab gets terminal `t0`, `t1`, … but those in
    /// `without`, whose server has no room yet. Then the other Session is selected.
    private func open(_ f: RemoteProjectFixture, without: Set<Int> = []) async throws -> Run {
        var made: [FakeRemoteChannel] = []
        f.store.remoteTabSpecFactory = { server, request in
            let channel = FakeRemoteChannel(), index = made.count
            made.append(channel)
            channel.reply { call in
                switch call {
                case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Base.ackKeyHash, permissions: ["controlOwn"])))
                case .terminals: .success(.terminals([]))
                case .create: without.contains(index) ? .failure(.notPaired(pin: "aa11")) : .success(.created(Base.info("t\(index)"), usage: nil))
                default: .success(.done)
                }
            }
            return RemoteTabSpec(server: server, request: request, channel: channel, clock: TestClock())
        }
        let session = try f.open()
        let channels = Channels()
        let run = Run(store: f.store, channels: channels, sessionID: session.id)
        for (index, tab) in run.tabs.enumerated() {
            channels.all[tab.id] = made[index]
            tab.remoteBridge?.handleResize(Base.grid)
            if without.contains(index) {
                await tab.remoteBridge?.pendingAttach?.value
                #expect(tab.remoteBridge?.currentConnection == .stopped(.createFailed(.notPaired(pin: "aa11"))), "test setup")
            } else {
                let open = try #require(await made[index].opens.next())
                await tab.remoteBridge?.pendingAttach?.value
                open.events(.frame(.replayEnd))
            }
        }
        try run.select(try #require(f.store.windows.flatMap(\.sessions).first { $0.id != session.id }?.id))
        return run
    }

    private func relaunch(_ snapshot: HostLayoutSnapshot, _ f: RemoteProjectFixture, _ sessionID: UUID) throws -> Run {
        let channels = Channels()
        var made: [String: FakeRemoteChannel] = [:]
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: .unhurried(), preferences: f.defaults,
            projectsFileURL: f.base.appendingPathComponent("projects.json"),
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true), layoutSnapshot: snapshot,
            remoteRestoreSpec: { server, request in
                let channel = FakeRemoteChannel()
                if case .restore(let id, _) = request { made[id] = channel } else { Issue.record("\(request) isn't a restore") }
                return RemoteTabSpec(server: server, request: request, channel: channel, clock: TestClock())
            })
        store.isBattyActiveProvider = { false }
        for tab in store.remoteTabs() {
            if let id = tab.remote?.terminalID { channels.all[tab.id] = made[id] }
        }
        return Run(store: store, channels: channels, sessionID: sessionID)
    }

    private func update(_ run: Run) throws -> ProjectEditorViewModel {
        let session = try #require(run.session)
        let model = ProjectEditorViewModel(store: run.store.projectStore, folders: .allPresent(), backgrounds: run.store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: run.store)
        model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(try #require(session.projectID)), store: run.store)))
        return model
    }

    private func tabs(_ project: Project?) -> [ProjectTab] { project?.layout.panes.flatMap(\.tabs) ?? [] }
    private func stored(_ run: Run, _ f: RemoteProjectFixture) -> Project? { run.store.projectStore.project(id: f.project.id) }

    // MARK: - The Session (sequence A)

    @Test(arguments: End.allCases)
    func aSessionWhoseTabsEndedUnseenComesBackAndSaysSo(_ end: End) async throws {
        let f = try Self.fixture()
        defer { f.tearDown() }
        let first = try await open(f)
        let ids = first.tabs.map(\.id)
        var run = try relaunch(try first.quit(), f, first.sessionID)
        for index in 0..<2 { try await run.end(index, end) }
        for _ in 0..<3 {
            let snapshot = try run.quit()
            let copy = try #require(snapshot.windowsWithRemote?.flatMap(\.sessions).first { $0.id == first.sessionID }, "the Session")
            #expect(copy.layout.panes.flatMap(\.tabs).map(\.id) == ids)
            #expect(copy.layout.panes.flatMap(\.tabs).map { $0.remote?.record?.terminalID } == ["t0", "t1"])
            #expect(copy.layout.panes.flatMap(\.tabs).map(\.titleOverride) == ["build", "src"])
            run = try relaunch(snapshot, f, first.sessionID)
            #expect(run.tabs.map(\.id) == ids)
        }
        try await run.show(0, end)
        #expect(run.tabs[0].remoteBridge?.currentConnection == (end == .exited ? .ended(exitCode: 1) : .stopped(.gone)))
        // Seen, so it doesn't come back; the other one waits to be seen.
        run = try relaunch(try run.quit(), f, first.sessionID)
        #expect(run.tabs.map(\.id) == [ids[1]])
        try await run.show(0, end)
        #expect(try run.quit().restorable.flatMap(\.sessions).allSatisfy { $0.id != first.sessionID })
    }

    /// The copy for Panes that only fill a place has it too.
    @Test func theFullestCopyKeepsItToo() async throws {
        let f = try Self.fixture()
        defer { f.tearDown() }
        let first = try await open(f)
        let run = try relaunch(try first.quit(), f, first.sessionID)
        try await run.end(0, .gone)
        let other = try #require(run.store.windows.flatMap(\.sessions).first { $0.id != first.sessionID })
        #expect(other.tree.splitPane(id: other.tree.focusedPaneID, direction: .horizontal, kind: .lmStudioDashboard, contentFactory: { _ in nil }, isSessionSelected: false) != nil)
        let snapshot = try run.quit()
        let copies = [snapshot.windowsWithRemote, snapshot.windowsWithAllPanes]
        #expect(copies.map { $0?.flatMap(\.sessions).first { $0.id == first.sessionID }?.layout.panes.flatMap(\.tabs).map { $0.remote?.terminalID } } == [["t0", "t1"], ["t0", "t1"]])
    }

    @Test func closingATabThatEndedUnseenIsForGood() async throws {
        let f = try Self.fixture()
        defer { f.tearDown() }
        let first = try await open(f)
        let run = try relaunch(try first.quit(), f, first.sessionID)
        try await run.end(0, .exited)
        run.session?.tree.root.firstLeafPane.removeTab(id: run.tabs[0].id)
        let again = try relaunch(try run.quit(), f, first.sessionID)
        #expect(again.tabs.map(\.titleOverride) == ["src"])
        let model = try update(again)
        #expect(model.openConflicts.isEmpty)
        model.save()
        #expect(tabs(stored(again, f)) == [Self.src])
    }

    // MARK: - The Project (sequence B)

    @Test(arguments: End.allCases)
    func anUpdateKeepsATabThatEndedUnseenAndItsCommand(_ end: End) async throws {
        let f = try Self.fixture()
        defer { f.tearDown() }
        let first = try await open(f)
        let second = try relaunch(try first.quit(), f, first.sessionID)
        try await second.end(0, end)
        let run = try relaunch(try second.quit(), f, first.sessionID)
        run.tabs.last?.titleOverride = "mine"
        let model = try update(run)
        model.save()
        #expect(model.pendingConflict == nil)
        #expect(tabs(stored(run, f)) == [Self.build, ProjectTab(title: "mine", workingDirectory: "src")])
        // Nothing starts another terminal, so the command isn't typed again.
        try await run.show(0, end)
        let calls = try #require(run.channels.all[run.tabs[0].id]).calls.buffered
        #expect(!calls.contains { if case .create = $0 { true } else { false } })
        #expect(run.channels.all[run.tabs[0].id]?.opens.buffered.isEmpty == true)
    }

    /// The user saw the end but didn't close the Tab, so it isn't in the file.
    @Test func anUpdateAsksAboutATabThatEndedSeen() async throws {
        let f = try Self.fixture()
        defer { f.tearDown() }
        let first = try await open(f)
        let second = try relaunch(try first.quit(), f, first.sessionID)
        try await second.show(0, .gone)
        let run = try relaunch(try second.quit(), f, first.sessionID)
        #expect(run.tabs.map(\.titleOverride) == ["src"], "test setup")
        try expectAsks(run, f, about: "build")
    }

    /// No room on the server, or not signed in: nothing to come back to.
    @Test func anUpdateAsksAboutATabThatHadNoTerminalYet() async throws {
        let f = try Self.fixture()
        defer { f.tearDown() }
        let first = try await open(f, without: [0])
        // Also after another relaunch.
        let second = try relaunch(try first.quit(), f, first.sessionID)
        let run = try relaunch(try second.quit(), f, first.sessionID)
        #expect(run.tabs.map(\.titleOverride) == ["src"], "test setup")
        try expectAsks(run, f, about: "build")
    }

    private func expectAsks(_ run: Run, _ f: RemoteProjectFixture, about title: String) throws {
        let before = tabs(stored(run, f))
        let model = try update(run)
        #expect(model.save() == nil)
        let conflict = try #require(model.pendingConflict, "a question")
        #expect(before == [Self.build, Self.src], "test setup")
        #expect(conflict.source == .tabsNotSaved && conflict.layoutLoss == ProjectLayoutLoss(tabs: [title]))
        #expect(ProjectEditorViewModel.message(for: conflict).contains("had ended or hadn\u{2019}t started"))
        #expect(tabs(stored(run, f)) == before)
        model.resolveConflict(.useSaved, for: conflict)
        model.save()
        #expect(tabs(stored(run, f)) == before)
    }

    private func lackingBuild(_ f: RemoteProjectFixture) async throws -> Run {
        let first = try await open(f, without: [0])
        return try relaunch(try first.quit(), f, first.sessionID)
    }

    /// Saved once without the Tab, it isn't in the Project any more, and
    /// neither is the mark in the file.
    @Test func keepMineSettlesItForGood() async throws {
        let f = try Self.fixture()
        defer { f.tearDown() }
        let run = try await lackingBuild(f)
        #expect(try run.quit().sessionsLackingTabs == [run.sessionID.uuidString])
        let again = try relaunch(try run.quit(), f, run.sessionID)
        let model = try update(again)
        model.save()
        model.resolveConflict(.keepMine, for: try #require(model.pendingConflict))
        #expect(tabs(stored(again, f)).map(\.title) == ["src"])
        #expect(try again.quit().sessionsLackingTabs == nil)
    }

    @Test func fromSessionRefusesAndNamesTheReason() async throws {
        let f = try Self.fixture()
        defer { f.tearDown() }
        let run = try await lackingBuild(f)
        let before = stored(run, f)
        guard case .failure(let message) = await run.store.editProjectForXPC(ProjectWriteRequest(target: "Batty", layout: .fromSession(run.sessionID))) else {
            Issue.record("saved"); return
        }
        #expect(message.contains("their terminals had ended or hadn't started when Batty quit; saving would remove 1 Tab"))
        #expect(stored(run, f) == before)
    }

    /// The mark outlives a launch with Remote Terminals off, and one that
    /// can't be read costs only itself.
    @Test func theMarkIsHeldAndADamagedOneCostsNothing() async throws {
        let f = try Self.fixture()
        defer { f.tearDown() }
        let run = try await lackingBuild(f)
        let snapshot = try run.quit()
        f.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let off = try relaunch(snapshot, f, run.sessionID)
        #expect(off.session == nil, "test setup: held back")
        #expect(try off.quit().sessionsLackingTabs == [run.sessionID.uuidString])

        let text = String(decoding: try snapshot.encoded(), as: UTF8.self)
        let damaged = text.replacingOccurrences(of: "\"sessionsLackingTabs\":[\"\(run.sessionID.uuidString)\"]", with: "\"sessionsLackingTabs\":7")
        #expect(damaged != text, "test setup")
        guard case .loaded(let read, let losses) = HostLayoutSnapshot.load(Data(damaged.utf8)) else { Issue.record("not read"); return }
        #expect(losses == 0 && read.sessionsLackingTabs == nil)
        #expect(read.windowsWithRemote == snapshot.windowsWithRemote)
    }
}
