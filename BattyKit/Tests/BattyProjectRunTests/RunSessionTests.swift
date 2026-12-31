// RunSessionTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A Session built from what runs of a Project on a server (#1023).
@MainActor
struct RunSessionTests {
    private typealias Fixtures = RunningProjectFixtures

    private static let root = RemoteProjectFixture.remoteRoot
    private static let build = ProjectTab(title: "build", workingDirectory: ".", startupCommand: "make  \n")
    private static let web = ProjectTab(title: "web", workingDirectory: "src", startupCommand: "npm start")
    private static let docs = ProjectTab(title: "docs", workingDirectory: "docs")

    /// A stored Project on gordon and its store.
    @MainActor
    private final class World {
        let f: RemoteProjectFixture
        /// The store of the last launch.
        var store: AppStateStore { launches.last ?? f.store }
        private var launches: [AppStateStore] = []
        var id: UUID { f.project.id }
        private(set) var channels: [String: FakeRemoteChannel] = [:]

        init(_ panes: [ProjectPane], remoteViews: Bool = false, change: (inout Project) -> Void = { _ in }) throws {
            f = try RemoteProjectFixture(remoteViews: remoteViews, panes: panes)
            var project = f.project
            project.runStartupCommandsOnOpen = true
            if panes.count == 1 { project.layout.root = .pane(panes[0]) }
            change(&project)
            try store.projectStore.upsert(project)
            let make = store.remoteTabSpecFactory
            store.remoteTabSpecFactory = { [unowned self] server, request in
                let spec = make(server, request)
                if case .runMember(let id) = request { channels[id] = spec.channel as? FakeRemoteChannel }
                return spec
            }
        }

        func stored() throws -> Project { try #require(store.projectStore.project(id: id)) }

        func attach(
            _ slots: [RunSlot], _ terminals: [TerminalInfo], arrangement: RunArrangement? = nil, start: ProjectRunStart? = nil, isRun: Bool = true,
            onServer: ProjectRemote? = nil, canSplit: () -> Bool = { true }
        ) throws -> RunAttachResult {
            var run = Fixtures.run(slots)
            run.snapshot.folder = RunSessionTests.root
            run.arrangement = arrangement?.encoded()
            return try store.attachSession(
                id: id, pin: "aa11", run: isRun ? run : nil, terminals: terminals, start: start, folders: [f.localRoot.path: .missing],
                onServer: onServer ?? f.remote, contentFactory: nil, canSplit: canSplit)
        }

        func opened(
            _ slots: [RunSlot], _ terminals: [TerminalInfo], arrangement: RunArrangement? = nil, start: ProjectRunStart? = nil,
            canSplit: () -> Bool = { true }
        ) throws -> SessionRuntime {
            guard case .opened(let session, _) = try attach(slots, terminals, arrangement: arrangement, start: start, canSplit: canSplit) else {
                throw Unexpected()
            }
            return session
        }

        func close(_ session: SessionRuntime) throws {
            let window = try #require(store.windowOwning(sessionID: session.id))
            if window.sessions.count == 1 { window.addSession() }
            window.removeSession(id: session.id)
        }

        /// The slots and terminals right after a start of the stored Project.
        func started() throws -> (start: ProjectRunStart, slots: [RunSlot], terminals: [TerminalInfo]) {
            let project = try stored()
            let definition = try ProjectRunDefinition.make(project.opening(on: f.remote))
            let tabs = definition.project.tabs
            return (
                ProjectRunStart(definition: definition, layout: project.layout),
                tabs.map { RunSlot(slot: $0.id, terminal: "t-\($0.id)", state: .running, title: $0.title, command: $0.command, folder: RunSessionTests.root + ($0.folder.map { "/" + $0 } ?? "")) },
                // Of different ages: without a run they are shown in that order, and the ids are random.
                tabs.enumerated().map { RunSessionTests.info("t-\($1.id)", $1.title, folder: RunSessionTests.root0 + ($1.folder.map { "/" + $0 } ?? ""), at: TimeInterval($0)) })
        }

        /// The Update draft, rebased as a save does it.
        func update(_ session: SessionRuntime) throws -> (project: Project, conflicts: Set<ProjectRebaseGroup>) {
            var draft = SaveSessionAsProject.draft(for: session, destination: .update(id), store: store)
            let conflicts = draft.rebase(onto: try stored())
            return (draft.makeProject(), conflicts)
        }

        func editor(_ session: SessionRuntime) -> ProjectEditorViewModel {
            let model = ProjectEditorViewModel(
                store: store.projectStore, initialSelection: nil, folders: .allPresent(), backgrounds: store.projectBackgrounds)
            ProjectEditorWindowController.connectSaves(of: model, to: store)
            model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(id), store: store)))
            return model
        }

        /// Quits and starts Batty: a new store from the bytes of the layout file.
        /// No Tab connects. Nil when nothing of the Project is open then.
        /// `projectIsLate`: the list of Projects lacks it until after the launch.
        @discardableResult
        func relaunch(remoteTerminals: Bool = true, projectIsLate: Bool = false, projectRuns: Bool = true) throws -> SessionRuntime? {
            let data = try HostLayoutSnapshot.capture(windows: store.windows, frame: { _ in nil }, held: store.heldRemoteLayout).encoded()
            let project = try stored()
            if projectIsLate { try store.projectStore.delete(id: id) }
            guard case .loaded(let snapshot, losses: 0) = HostLayoutSnapshot.load(data) else { throw Unexpected() }
            f.defaults.set(remoteTerminals, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            let next = AppStateStore(
                nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: .unhurried(), preferences: f.defaults,
                projectsFileURL: f.base.appendingPathComponent("projects.json"),
                featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: true, projectRuns: projectRuns), layoutSnapshot: snapshot,
                remoteRestoreSpec: { RemoteTabSpec(server: $0, request: $1, channel: FakeRemoteChannel(), clock: TestClock()) },
                remoteViewData: f.data)
            next.isBattyActiveProvider = { false }
            next.remoteListWaitClock = TestClock()
            next.projectRunClock = PollClock()
            next.arrangementClock = TestClock()
            next.remoteServerDirectory = f.directory
            next.remoteTabSpecFactory = f.store.remoteTabSpecFactory
            next.refreshRemoteHomes()
            launches.append(next)
            if projectIsLate { try next.projectStore.upsert(project) }
            return next.windows.flatMap(\.sessions).first { $0.projectID == id }
        }

        func tearDown() {
            for store in [f.store] + launches { for window in store.windows { window.tearDownAllPaneContent() } }
            f.tearDown()
        }
    }

    private struct Unexpected: Error {}

    private nonisolated static func info(_ id: String, _ description: String? = nil, folder: String? = root0, title: String = "vim", at: TimeInterval = 0) -> TerminalInfo {
        TerminalInfo(id: id, title: title, workingDirectory: folder, createdAt: Date(timeIntervalSince1970: at), columns: 80, rows: 24, description: description)
    }

    private nonisolated static let root0 = "/Users/someone/Developer/Batty"

    private func terminalIDs(_ session: SessionRuntime) -> [[String?]] {
        session.tree.allPanes.map { pane in pane.kind == .terminal ? pane.tabs.map { $0.remote?.terminalID } : [] }
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] {
        session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs)
    }

    private func isMember(_ request: RemoteTerminalRequest) -> Bool {
        if case .runMember = request { true } else { false }
    }

    // MARK: - Every terminal has a Tab

    @Test func eachTerminalHasOneTabAtItsPlace() throws {
        let w = try World([.terminal(tabs: [Self.build, Self.web]), .terminal(tabs: [Self.docs])])
        defer { w.tearDown() }
        let arrangement = RunArrangement(root: Fixtures.split(.vertical, [
            Fixtures.terminals("c", "a", active: "a"), Fixtures.split(.horizontal, [Fixtures.terminals("b"), Fixtures.terminals("gone")]),
        ], [0.7, 0.3]))
        var ended = Fixtures.running("a", "A")
        ended.state = .exited
        let session = try w.opened(
            [ended, Fixtures.running("b"), Fixtures.running("c"), Fixtures.running("new")],
            [Self.info("t-a", "A"), Self.info("t-b", "B"), Self.info("t-c"), Self.info("t-new", "N")], arrangement: arrangement)
        #expect(terminalIDs(session) == [["t-c", "t-a", "t-new"], ["t-b"]])
        #expect(tabs(session).map(\.runSlot) == ["c", "a", "new", "b"])
        #expect(session.tree.allPanes[0].activeTab?.runSlot == "a")
        #expect(w.f.requests.count == 4 && w.f.requests.allSatisfy { isMember($0.1) && $0.0.pin == "aa11" })
        #expect(session.run == SessionRun(pin: "aa11", projectID: w.id, runID: "run"))
        #expect(session.projectID == w.id && session.title == "Batty")
        #expect(session.remoteHome?.folder == Self.root && session.runPlace == SessionRunPlace(pin: "aa11", folder: Self.root))
        #expect(w.store.windows[0].selectedSession === session)
    }

    /// However many Splits work before one fails.
    @Test(arguments: 0...4)
    func everyRunningTerminalHasATabAlsoWhenASplitFails(working: Int) throws {
        let w = try World([ProjectPane(kind: .gitStatus), .terminal(tabs: [Self.build])], remoteViews: true)
        defer { w.tearDown() }
        let arrangement = RunArrangement(root: Fixtures.split(.horizontal, [
            Fixtures.gitStatus("repo"),
            Fixtures.split(.vertical, [Fixtures.terminals("a", hidden: true), Fixtures.terminals("b", "c"), Fixtures.terminals("d")]),
            Fixtures.terminals("e", hidden: true),
        ]))
        let names = ["a", "b", "c", "d", "e"]
        var left = working
        let session = try w.opened(
            names.map { Fixtures.running($0) }, names.map { Self.info("t-\($0)", $0) },
            arrangement: arrangement, canSplit: { left -= 1; return left >= 0 })
        let expected: [[String?]] = working < 4 ? [["t-a", "t-b", "t-c", "t-d", "t-e"]] : [[], ["t-a"], ["t-b", "t-c"], ["t-d"], ["t-e"]]
        #expect(terminalIDs(session) == expected)
        #expect(tabs(session).map(\.titleOverride) == names && tabs(session).map(\.runSlot) == names)
        #expect(session.tree.allPanes.map(\.isHidden) == (working < 4 ? [false] : [false, true, false, false, true]))
        // A hidden Pane is in the Sidebar's list, which is open then.
        #expect(session.isPaneListExpanded == (working == 4))
        let update = try w.update(session)
        #expect(try update.conflicts.isEmpty && !update.project.isDifferent(from: ProjectDraft.normalized(w.stored())))
    }

    @Test func noGeneratedRunLosesATerminal() throws {
        var random = RunningProjectRandom(state: 1023)
        for _ in 0..<25 {
            let w = try World([.terminal(tabs: [Self.build])]) { $0.layout = Fixtures.randomLayout(&random) }
            defer { w.tearDown() }
            let names = (0..<Int.random(in: 1...9, using: &random)).map { "s\($0)" }
            var unplaced = names.shuffled(using: &random)
            let arrangement = random.chance(70) ? RunArrangement(layout: Fixtures.randomLayout(&random)) { _ in
                (0..<min(unplaced.count, Int.random(in: 0...2, using: &random))).map { _ in unplaced.removeLast() }
            } : nil
            var splits = random.chance(30) ? Int.random(in: 0...3, using: &random) : .max
            let session = try w.opened(
                names.map { Fixtures.running($0) }, names.map { Self.info("t-\($0)", random.chance(50) ? $0 : nil) },
                arrangement: arrangement, canSplit: { splits -= 1; return splits >= 0 })
            #expect(terminalIDs(session).flatMap { $0 }.compactMap { $0 }.sorted() == names.map { "t-\($0)" }.sorted())
            if tabs(session).contains(where: \.isAddedToRun) { try asksAboutAddedTabs(w, session) }
            let update = try w.update(session)
            let stored = ProjectDraft.normalized(try w.stored())
            #expect(update.conflicts.isEmpty && !update.project.isDifferent(from: stored), "an attach is no change")
        }
    }

    /// Terminals of an older Batty that this Mac may not adopt.
    @Test func withoutARunTheTerminalsAreShownByAge() throws {
        let w = try World([ProjectPane(kind: .processStatus), .terminal(tabs: [Self.build]), .terminal(tabs: [Self.docs])], remoteViews: true)
        defer { w.tearDown() }
        var ended = Self.info("t0", "old", at: 1)
        ended.state = .exited(code: 0)
        guard case .opened(let session, _) = try w.attach([], [Self.info("t2", "two", at: 9), ended, Self.info("t1", "one", at: 5)], isRun: false) else { throw Unexpected() }
        #expect(terminalIDs(session) == [[], ["t1", "t2"]])
        #expect(tabs(session).map(\.titleOverride) == ["one", "two"])
        #expect(session.run == nil && tabs(session).allSatisfy { $0.runSlot == nil })
    }

    @Test func withNothingToShowNothingOpens() throws {
        let w = try World([.terminal(tabs: [Self.build])])
        defer { w.tearDown() }
        let before = w.store.windows.flatMap(\.sessions).count
        let unseen = RunSlot(slot: "a", state: .running, visible: false)
        guard case .nothingToShow(let notShown) = try w.attach([unseen], []) else { throw Unexpected() }
        #expect(notShown.hiddenFromThisMac == 1)
        #expect(w.store.windows.flatMap(\.sessions).count == before && w.f.requests.isEmpty)
    }

    @Test func whatRunsIsNotAttachedForAnotherServer() throws {
        let w = try World([.terminal(tabs: [Self.build])])
        defer { w.tearDown() }
        let another = ProjectRemote(serverKeyHash: "bb22", serverName: "joe", rootPath: "/")
        w.f.directory.replace(with: [RemoteProjectFixture.gordon, GatewayPairedServer(pin: "bb22", name: "joe", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "joe")])
        guard case .opensElsewhere = try w.attach([Fixtures.running("a")], [Self.info("t-a")], onServer: another) else { throw Unexpected() }
        w.f.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(throws: ProjectOpenError.remoteOff("gordon.local")) { try w.attach([Fixtures.running("a")], [Self.info("t-a")]) }
        #expect(w.f.requests.isEmpty)
    }

    @Test func anOpenSessionIsFocusedNotDoubled() throws {
        let w = try World([.terminal(tabs: [Self.build])])
        defer { w.tearDown() }
        let session = try w.opened([Fixtures.running("a")], [Self.info("t-a")])
        let window = w.store.windows[0]
        window.addSession()
        #expect(window.selectedSession !== session)
        let count = window.sessions.count
        guard case .focused(let again, let withoutTab) = try w.attach(
            [Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")]) else { throw Unexpected() }
        #expect(again === session && window.selectedSession === session)
        #expect(window.sessions.count == count && w.f.requests.count == 1)
        #expect(withoutTab == ["t-b"])
    }

    // MARK: - Names and commands

    @Test func namesComeFromTheTerminalList() throws {
        let w = try World([.terminal(tabs: [Self.build, Self.web])])
        defer { w.tearDown() }
        // The server gives the program's title where nobody gave a name.
        let slots = [Fixtures.running("a", "vim"), Fixtures.running("b", "Renamed"), Fixtures.running("late", "vim")]
        let session = try w.opened(
            slots, [Self.info("t-a"), Self.info("t-b", "Renamed")],
            arrangement: RunArrangement(root: Fixtures.terminals("a", "b", "late"), titles: ["a": "build", "late": "kept"]))
        #expect(tabs(session).map(\.titleOverride) == [nil, "Renamed", "kept"])
        #expect(tabs(session)[1].remote?.terminalDescription == "Renamed")
        let titles = w.editor(session).draft?.layout.panes.flatMap(\.tabs).compactMap(\.title) ?? []
        #expect(!titles.contains("vim"))
    }

    @Test func aCommandIsKeptInTheProjectsSpellingAndNeverTyped() async throws {
        let w = try World([.terminal(tabs: [Self.build, Self.web])])
        defer { w.tearDown() }
        var slots = ["a", "b", "c"].map { Fixtures.running($0) }
        slots[0].command = "make  "
        slots[1].command = "another\u{1B} one"
        let session = try w.opened(slots, ["a", "b", "c"].map { Self.info("t-\($0)") })
        #expect(tabs(session).map(\.projectStartupCommand) == ["make  \n", "another one", nil])
        #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .unsure })
        #expect(session.startupCommandsHashRun == nil && w.store.pendingStartupOpens.isEmpty)

        let tab = tabs(session)[0]
        let channel = try #require(w.channels["t-a"])
        channel.reply { call in
            switch call {
            case .device: .success(.device(RunMemberControlFixtures.device(["controlOwn", "controlOthers"])))
            case .terminals: .success(.terminals([Self.info("t-a")]))
            case .info: .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: "aa11", capabilities: [ServerCapability.streamIfUncontrolled])))
            default: .success(.done)
            }
        }
        tab.remoteBridge?.handleResize(RemoteTerminalBridgeFixtures.grid)
        let open = try #require(await channel.opens.next())
        await tab.remoteBridge?.pendingAttach?.value
        #expect(open.role == .controller)
        open.replay("$ ")
        #expect(open.handle.sent.buffered.allSatisfy { if case .input = $0 { false } else { true } })
        #expect(!channel.calls.buffered.contains(where: RemoteRunMemberTabFixtures.isWrite))
    }

    // MARK: - Views

    @Test func serverViewsReadTheServer() throws {
        let w = try World([.terminal(tabs: [Self.build])], remoteViews: true)
        defer { w.tearDown() }
        let arrangement = RunArrangement(root: Fixtures.split(.horizontal, [
            Fixtures.terminals("a"), Fixtures.gitStatus("repo"),
            .view(.init(kind: "logs", object: ["kind": .string("logs"), "predicate": .string("x")])),
            .view(.init(kind: "process-status", object: ["kind": .string("process-status")])),
        ]))
        let session = try w.opened([Fixtures.running("a")], [Self.info("t-a")], arrangement: arrangement)
        let views = session.tree.allPanes.filter { $0.kind != .terminal }
        #expect(views.map(\.kind) == [.gitStatus, .logs, .processStatus])
        #expect(views.allSatisfy { $0.source.server?.pin == "aa11" })
        #expect((views[0].content as? GitStatusPaneContent)?.directoryPath == Self.root + "/repo")
    }

    // MARK: - A start sent here

    /// The Project's image is one picture behind the Panes of what runs, as in any
    /// other Session: also behind a Tab that comes later, and after a relaunch.
    @Test func aRunningProjectsImageIsOnePictureBehindItsTerminals() async throws {
        let w = try World([.terminal(tabs: [Self.build, Self.web]), .terminal(tabs: [Self.docs])])
        defer { w.tearDown() }
        let source = w.f.base.appendingPathComponent("photo.png")
        try BackgroundTestImage.encoded().write(to: source)
        var project = try w.stored()
        project.background = TerminalBackgroundSettings(imagePath: try await w.store.projectBackgrounds.importer.importImage(from: source), imageOpacity: 0.3)
        try w.store.projectStore.upsert(project)
        func expectOnePicture(_ session: SessionRuntime, tabs count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
            await session.pictureLoad?.value
            #expect(session.spanningBackground != nil, sourceLocation: sourceLocation)
            #expect(tabs(session).map(backgroundLines) == Array(repeating: ["background-opacity = 0"], count: count), sourceLocation: sourceLocation)
        }

        let started = try w.started()
        let session = try w.opened(started.slots, started.terminals, start: started.start)
        await expectOnePicture(session, tabs: 3)
        w.store.addTab(for: Fixtures.running("later", terminal: "t-later"), info: Self.info("t-later"), to: session, pin: "aa11")
        await expectOnePicture(session, tabs: 4)
        await expectOnePicture(try #require(try w.relaunch()), tabs: 4)
    }

    private func look(_ alpha: Double) -> TerminalBackgroundSettings { TerminalBackgroundSettings(imagePath: nil, terminalOpacity: alpha) }

    private var savedWithLooks: [ProjectPane] {
        var web = Self.web
        web.background = look(0.4)
        return [
            ProjectPane(kind: .terminal, tabs: [Self.build, web], background: look(0.6), activeTab: 1), ProjectPane(kind: .processStatus),
            ProjectPane(kind: .terminal, tabs: [Self.docs], isHidden: true),
        ]
    }

    @Test func aStartHereHasTheSavedLookAndCommands() throws {
        let w = try World(savedWithLooks, remoteViews: true)
        defer { w.tearDown() }
        let (start, slots, terminals) = try w.started()
        // The arrangement can be missing from the answer.
        let session = try w.opened(slots.reversed(), terminals, start: start)
        let panes = session.tree.allPanes
        #expect(panes.map(\.kind) == [.terminal, .processStatus, .terminal] && panes.map(\.isHidden) == [false, false, true])
        #expect(tabs(session).map(\.titleOverride) == ["build", "web", "docs"])
        #expect(tabs(session).map(\.projectStartupCommand) == ["make  \n", "npm start", nil])
        #expect(tabs(session).allSatisfy { $0.startupCommandRecord == .sure })
        #expect(panes[0].backgroundOverride?.terminalOpacity == 0.6 && panes[0].tabs[1].backgroundOverride?.terminalOpacity == 0.4)
        #expect(panes[0].activeTab === panes[0].tabs[1])
        #expect(panes[0].projectBackgroundSeed?.slot == 0 && panes[2].tabs[0].projectBackgroundSeed?.slot == 2)
        #expect(try session.projectBase(for: w.id)?.layout == w.stored().layout)
        let update = try w.update(session)
        #expect(try update.conflicts.isEmpty && !update.project.isDifferent(from: ProjectDraft.normalized(w.stored())))
    }

    @Test func aStartWithATabThatFailedLosesNothingSaved() throws {
        let w = try World(savedWithLooks, remoteViews: true)
        defer { w.tearDown() }
        let (start, slots, terminals) = try w.started()
        var failed = slots
        failed[0].state = .empty
        failed[0].terminal = nil
        let session = try w.opened(failed, Array(terminals.dropFirst()), start: start)
        #expect(tabs(session).map(\.titleOverride) == ["build", "web", "docs"] && tabs(session)[0].remote?.isNotStarted == true)
        #expect(tabs(session).allSatisfy { $0.projectBackgroundSeed == nil && $0.startupCommandRecord == .unsure })
        #expect(tabs(session)[1].backgroundOverride?.terminalOpacity == 0.4)
        let unchanged = try w.update(session)
        #expect(try unchanged.conflicts.isEmpty && !unchanged.project.isDifferent(from: ProjectDraft.normalized(w.stored())))
        // A change of one that runs asks, or keeps all of them.
        tabs(session)[2].titleOverride = "guide"
        let update = try w.update(session)
        #expect(update.conflicts.isEmpty)
        #expect(update.project.layout.panes.flatMap(\.tabs).map(\.title) == ["build", "web", "guide"])
        #expect(update.project.startupCommands.count == 2)
        // It isn't there after a relaunch, and nobody closed it, so an Update asks.
        let restored = try #require(try w.relaunch())
        #expect(tabs(restored).count == 2 && !w.editor(restored).openConflicts.isEmpty)
    }

    /// The Project is saved on another Mac while the start is on its way.
    @Test func aProjectChangedDuringTheStartKeepsTheChange() throws {
        let w = try World([.terminal(tabs: [Self.build, Self.web])])
        defer { w.tearDown() }
        let (start, slots, terminals) = try w.started()
        var changed = try w.stored()
        changed.layout.root = .pane(.terminal(tabs: [Self.docs, Self.web, Self.build]))
        try w.store.projectStore.upsert(changed)
        let session = try w.opened(slots, terminals, start: start)
        #expect(tabs(session).map(\.titleOverride) == ["build", "web"])
        #expect(tabs(session).map(\.projectStartupCommand) == ["make  \n", "npm start"])
        #expect(tabs(session).allSatisfy { $0.projectBackgroundSeed == nil })
        let update = try w.update(session)
        #expect(update.conflicts.isEmpty && !update.project.isDifferent(from: ProjectDraft.normalized(changed)))
    }

    @Test func aProjectMovedToAnotherFolderDuringTheStartKeepsItsFolders() throws {
        let w = try World([.terminal(tabs: [Self.build, Self.web])])
        defer { w.tearDown() }
        let (start, slots, terminals) = try w.started()
        var moved = try w.stored()
        moved.remote?.rootPath = "~/elsewhere"
        try w.store.projectStore.upsert(moved)
        let session = try w.opened(slots, terminals, start: start)
        #expect(tabs(session).map(\.titleOverride) == ["build", "web"])
        tabs(session)[0].titleOverride = "renamed"
        let update = try w.update(session)
        let kept = update.project.layout.panes[0].tabs
        #expect(update.conflicts.isEmpty && kept.map(\.title) == ["renamed", "web"])
        #expect(kept.map(\.workingDirectory) == [".", "src"] && kept.map(\.commandText) == ["make", "npm start"])
    }

    // MARK: - After an attach

    private func attached(_ w: World) throws -> SessionRuntime {
        var slots = [Fixtures.running("b"), Fixtures.running("x")]
        slots[0].command = "npm start"
        return try w.opened(slots, [Self.info("t-b", "web", folder: Self.root0 + "/src"), Self.info("t-x", "added")],
                            arrangement: RunArrangement(root: Fixtures.terminals("a", "b", "x")))
    }

    @Test func anAttachedSessionHasNoSeedsByPosition() throws {
        let w = try World(savedWithLooks)
        defer { w.tearDown() }
        let session = try attached(w)
        for pane in session.tree.allPanes {
            #expect(pane.projectBackgroundSeed == nil && pane.tabs.allSatisfy { $0.projectBackgroundSeed == nil })
        }
        // The saved "web" and its Pane, wherever they are now.
        #expect(opacities(session) == [[0.6, 0.4, nil]])
    }

    // MARK: - Backgrounds after an attach

    private func opacities(_ session: SessionRuntime) -> [[Double?]] {
        session.tree.allPanes.filter { $0.kind == .terminal }.map { [$0.backgroundOverride?.terminalOpacity] + $0.tabs.map { $0.backgroundOverride?.terminalOpacity } }
    }

    /// An Update asks about the Tabs that aren't the saved Project's. From here on it doesn't, to see
    /// that nothing else is a change.
    private func asksAboutAddedTabs(_ w: World, _ session: SessionRuntime) throws {
        #expect(try session.baseIsRearranged && w.update(session).conflicts == [.layout])
        session.baseIsRearranged = false
    }

    /// What this Mac started is shown again after a Detach, with a Tab from ⌘T, and another Pane order.
    @Test func backgroundsAreThereAfterAnAttach() throws {
        let w = try World(savedWithLooks, remoteViews: true)
        defer { w.tearDown() }
        let (start, slots, terminals) = try w.started()
        var arrangement = try #require(RunArrangement.initial(for: start.definition, layout: start.layout).encoded().flatMap(RunArrangement.init(decoding:)))
        let session = try w.opened(slots + [Fixtures.running("x")], terminals + [Self.info("t-x", "added", at: 50)], arrangement: arrangement)
        #expect(opacities(session) == [[0.6, nil, 0.4, nil], [nil, nil]], "\(opacities(session))")
        #expect(tabs(session).map(\.isAddedToRun) == [false, false, true, false])
        #expect(tabs(session).allSatisfy { $0.projectBackgroundSeed == nil && $0.startupCommandRecord == .unsure })
        try asksAboutAddedTabs(w, session)
        let unchanged = try w.update(session)
        #expect(try unchanged.conflicts.isEmpty && !unchanged.project.isDifferent(from: ProjectDraft.normalized(w.stored())))
        // One that the user takes away is a change.
        tabs(session)[1].setBackgroundOverride(nil)
        let removed = try w.update(session)
        #expect(!removed.conflicts.isEmpty || removed.project.layout.panes[0].tabs[1].background == nil)
        try w.close(session)

        // The Project was put in another order meanwhile, and so was what runs.
        var changed = try w.stored()
        changed.layout.root = .split(direction: .vertical, children: [changed.layout.panes[2], changed.layout.panes[0]].map(ProjectLayoutNode.pane))
        try w.store.projectStore.upsert(changed)
        arrangement.root = Fixtures.split(.vertical, [Fixtures.terminals(slots[2].slot), Fixtures.terminals(slots[1].slot, "x", slots[0].slot)])
        let again = try w.opened(slots + [Fixtures.running("x")], terminals + [Self.info("t-x", "added", at: 50)], arrangement: arrangement)
        #expect(opacities(again) == [[nil, nil], [0.6, 0.4, nil, nil]], "\(opacities(again))")
        #expect(tabs(again).map(\.isAddedToRun) == [false, false, true, false])
        try asksAboutAddedTabs(w, again)
        let update = try w.update(again)
        #expect(try update.conflicts.isEmpty && !update.project.isDifferent(from: ProjectDraft.normalized(w.stored())))
    }

    /// The other Mac has the Project saved too, one image under a path of its own and one that hasn't arrived.
    @Test func anotherMacsAttachHasThem() async throws {
        let mine = try World([.terminal(tabs: [Self.build, Self.web, Self.docs])])
        defer { mine.tearDown() }
        let source = mine.f.base.appendingPathComponent("photo.png")
        try BackgroundTestImage.encoded().write(to: source)
        let path = try await mine.store.projectBackgrounds.importer.importImage(from: source)
        let here = ProjectTabImage.custom(digest: try #require(TerminalBackgroundImageImporter.digest(ofPath: path)), name: "photo")
        let away = ProjectTabImage.custom(digest: String(repeating: "c", count: 64), name: "away")
        func panes(_ path: String?) -> [ProjectPane] {
            var (build, web) = (Self.build, Self.web)
            (build.background, build.image) = (TerminalBackgroundSettings(imagePath: path, terminalOpacity: 0.4), here)
            (web.background, web.image) = (look(0.3), away)
            return [.terminal(tabs: [build, web, Self.docs])]
        }
        var project = try mine.stored()
        project.layout.root = .pane(panes(path)[0])
        try mine.store.projectStore.upsert(project)
        let (start, slots, terminals) = try mine.started()
        let text = try #require(RunArrangement.initial(for: start.definition, layout: start.layout).encoded())
        #expect(!text.contains("photo") && !text.contains("/") && !text.contains(here.digest ?? "-"), "nothing of an image goes to the server")

        let other = try World(panes(nil))
        defer { other.tearDown() }
        let copy = other.f.base.appendingPathComponent("photo.png")
        try BackgroundTestImage.encoded().write(to: copy)
        let otherPath = try await other.store.projectBackgrounds.importer.importImage(from: copy)
        let session = try other.opened(slots, terminals, arrangement: RunArrangement(decoding: text))
        #expect(tabs(session).map { $0.backgroundOverride?.terminalOpacity } == [0.4, 0.3, nil])
        #expect(tabs(session).map { $0.backgroundOverride?.imagePath } == [otherPath, nil, nil] && otherPath != path)
        #expect(tabs(session).map(\.pendingTabImage) == [nil, away, nil])
        let before = ProjectDraft.normalized(try other.stored())
        let update = try other.update(session)
        #expect(update.conflicts.isEmpty && !update.project.isDifferent(from: before))
        // A relaunch keeps them, and a rename saves nothing else.
        let restored = try #require(try other.relaunch())
        #expect(tabs(restored).map { $0.backgroundOverride?.imagePath } == [otherPath, nil, nil])
        tabs(restored)[2].titleOverride = "guide"
        let renamed = try other.update(restored)
        #expect(renamed.conflicts.isEmpty && renamed.project.layout.panes[0].tabs.map(\.title) == ["build", "web", "guide"])
        #expect(renamed.project.layout.panes[0].tabs.map(\.image) == [here, away, nil])
        #expect(renamed.project.layout.panes[0].tabs.map { $0.background?.terminalOpacity } == [0.4, 0.3, nil])
    }

    /// Another Mac's Tab, or one that this Mac couldn't see before, shows up in the open Session.
    @Test func aTabThatAppearsHasItsSavedBackground() throws {
        let away = ProjectTabImage.custom(digest: String(repeating: "c", count: 64), name: "away")
        var (web, docs) = (Self.web, Self.docs)
        web.background = look(0.4)
        (docs.background, docs.image) = (look(0.3), away)
        let w = try World([.terminal(tabs: [Self.build, web, docs])])
        defer { w.tearDown() }
        let (start, slots, terminals) = try w.started()
        let arrangement = RunArrangement.initial(for: start.definition, layout: start.layout)
        let session = try w.opened([slots[0]], [terminals[0]], arrangement: arrangement)
        let downloads = w.store.tabImageDownloads.count
        let added = Fixtures.running("x")
        for (slot, info) in [(slots[1], terminals[1]), (added, Self.info("t-x", "web", folder: Self.root0 + "/src")), (slots[2], terminals[2])] {
            w.store.addTab(for: slot, info: info, origins: arrangement.origins, places: slots + [added], to: session, pin: "aa11")
        }
        #expect(opacities(session) == [[nil, nil, 0.4, nil, 0.3]])
        #expect(tabs(session).map(\.pendingTabImage) == [nil, nil, nil, away] && w.store.tabImageDownloads.count == downloads, "no image is asked for")
        try asksAboutAddedTabs(w, session)
        let update = try w.update(session)
        #expect(try update.conflicts.isEmpty && !update.project.isDifferent(from: ProjectDraft.normalized(w.stored())))
    }

    /// Closed here, changed in the saved Project meanwhile, and brought back: an Update must not take it for a Tab
    /// whose background the user removed.
    @Test func aTabThatComesBackHasWhatTheSessionGaveIt() throws {
        var web = Self.web
        web.background = look(0.4)
        let w = try World([.terminal(tabs: [Self.build, web, Self.docs])])
        defer { w.tearDown() }
        let (start, slots, terminals) = try w.started()
        let arrangement = RunArrangement.initial(for: start.definition, layout: start.layout)
        let session = try w.opened(slots, terminals, arrangement: arrangement)
        session.tree.allPanes[0].removeTab(id: tabs(session)[1].id)
        var changed = try w.stored()
        changed.layout.root = changed.layout.root.mappingPanes { _, pane in
            var pane = pane
            pane.tabs[1].startupCommand = "npm run dev"
            return pane
        }
        try w.store.projectStore.upsert(changed)
        w.store.addTab(for: slots[1], info: terminals[1], origins: arrangement.origins, places: slots, to: session, pin: "aa11")
        #expect(opacities(session) == [[nil, nil, nil, 0.4]])
        let update = try w.update(session)
        #expect(!update.conflicts.isEmpty || update.project.layout.panes[0].tabs.first { $0.title == "web" }?.background == web.background)
    }

    /// After an Update from an attached Session it follows the saved backgrounds, as one that was started here.
    @Test func aSavedBackgroundIsFollowedAfterAnUpdate() throws {
        let w = try World([.terminal(tabs: [Self.build, Self.web, Self.docs])]) { project in
            project.layout.root = project.layout.root.mappingPanes { _, pane in
                var pane = pane
                pane.tabs[1].background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4)
                return pane
            }
        }
        defer { w.tearDown() }
        let (start, slots, terminals) = try w.started()
        let session = try w.opened(slots, terminals, arrangement: RunArrangement.initial(for: start.definition, layout: start.layout))
        tabs(session)[2].titleOverride = "guide"
        let model = w.editor(session)
        #expect(model.openConflicts.isEmpty && model.save() != nil)
        #expect(tabs(session).map { $0.projectBackgroundSeed?.value?.terminalOpacity } == [nil, 0.4, nil])
        let previous = try w.stored()
        var changed = previous
        changed.layout.root = changed.layout.root.mappingPanes { _, pane in
            var pane = pane
            pane.tabs[1].background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.7)
            return pane
        }
        _ = w.store.applyProjectSlotBackgrounds(previous: previous, saved: changed, to: session)
        #expect(tabs(session)[1].backgroundOverride?.terminalOpacity == 0.7)
    }

    @Test func updateRightAfterAnAttachChangesNothing() throws {
        let w = try World(savedWithLooks, remoteViews: true)
        defer { w.tearDown() }
        let session = try attached(w)
        let before = ProjectDraft.normalized(try w.stored())
        #expect(session.projectBase(for: w.id)?.layout.panes.flatMap(\.tabs).map(\.workingDirectory) == ["src", "."])
        let model = w.editor(session)
        #expect(model.openConflicts.isEmpty)
        _ = model.save()
        #expect(try !ProjectDraft.normalized(w.stored()).isDifferent(from: before))
        // The Tabs connect, and the server says the same again.
        for tab in tabs(session) {
            let id = tab.remote?.terminalID
            tab.remote?.apply(RemoteTerminalSnapshot(
                terminalID: id, connection: .live(.controller),
                metadata: TerminalMetadata(workingDirectory: id == "t-b" ? Self.root0 + "/src" : Self.root0, description: id == "t-b" ? "web" : "added")))
        }
        let update = try w.update(session)
        #expect(update.conflicts.isEmpty && !update.project.isDifferent(from: before))
    }

    @Test func aRenameAfterAnAttachSavesOnlyTheName() throws {
        let w = try World([ProjectPane(kind: .terminal, tabs: [Self.build, Self.web, Self.docs], background: look(0.6))])
        defer { w.tearDown() }
        let session = try w.opened(
            [Fixtures.running("a"), Fixtures.running("b"), Fixtures.running("c")],
            [Self.info("t-a", "build"), Self.info("t-b", "web", folder: Self.root0 + "/src"), Self.info("t-c", "docs", folder: Self.root0 + "/docs")])
        tabs(session)[1].titleOverride = "site"
        var expected = try w.stored()
        let model = w.editor(session)
        #expect(model.openConflicts.isEmpty)
        #expect(model.save() != nil)
        expected.layout.root = .pane(ProjectPane(
            kind: .terminal, tabs: [Self.build, ProjectTab(title: "site", workingDirectory: "src", startupCommand: "npm start"), Self.docs], background: look(0.6)))
        #expect(try !ProjectDraft.normalized(w.stored()).isDifferent(from: ProjectDraft.normalized(expected)))
        #expect(session.projectID == w.id)
        // And again, compared with what was saved.
        #expect(try w.update(session).conflicts.isEmpty)
    }

    @Test func anUpdateAfterAnAttachNeverDropsACommandUnasked() throws {
        let w = try World([.terminal(tabs: [Self.build, Self.web]), .terminal(tabs: [Self.docs])])
        defer { w.tearDown() }
        let session = try attached(w)
        let before = ProjectDraft.normalized(try w.stored())
        session.tree.allPanes[0].removeTab(id: tabs(session)[1].id)
        let model = w.editor(session)
        #expect(model.openConflicts == [.layout])
        #expect(model.save() == nil)
        let question = try #require(model.pendingConflict)
        #expect(question.lostCommands.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } == ["make"])
        #expect(!question.layoutLoss.isEmpty)
        #expect(try !ProjectDraft.normalized(w.stored()).isDifferent(from: before))
    }

    /// Whatever the user does afterwards: a saved Tab that wasn't running goes
    /// only with a question.
    @Test func noGeneratedUpdateDropsATabThatWasNotRunning() throws {
        var random = RunningProjectRandom(state: 7)
        var unasked = 0
        for round in 0..<40 {
            let count = Int.random(in: 2...5, using: &random)
            let saved = (0..<count).map { ProjectTab(title: "saved \($0)", workingDirectory: ["src", ".", "docs"][$0 % 3], startupCommand: $0 % 2 == 0 ? "run \($0)" : nil) }
            let cut = Int.random(in: 1..<count, using: &random)
            let w = try World([.terminal(tabs: Array(saved[..<cut])), .terminal(tabs: Array(saved[cut...]))])
            defer { w.tearDown() }
            let running = saved.indices.filter { _ in random.chance(60) }
            let added = running.isEmpty ? 1 : Int.random(in: 0...1, using: &random)
            let slots = running.map { index in
                var slot = Fixtures.running("s\(index)")
                slot.command = saved[index].startupCommand
                return slot
            } + (0..<added).map { Fixtures.running("x\($0)") }
            let session = try w.opened(
                slots,
                running.map { Self.info("t-s\($0)", saved[$0].title, folder: Self.root0 + "/" + saved[$0].workingDirectory) } + (0..<added).map { Self.info("t-x\($0)", "added \($0)") },
                arrangement: random.chance(50) ? RunArrangement(root: Fixtures.split(.horizontal, [
                    .terminals(.init(slots: saved.indices.filter { $0 < cut }.map { "s\($0)" })), .terminals(.init(slots: saved.indices.filter { $0 >= cut }.map { "s\($0)" })),
                ])) : nil)
            for _ in 0..<Int.random(in: 1...2, using: &random) {
                let pane = try #require(session.tree.allPanes.randomElement(using: &random))
                switch Int.random(in: 0..<4, using: &random) {
                case 0: pane.tabs.randomElement(using: &random)?.titleOverride = "renamed \(round)"
                case 1 where pane.tabs.count > 1: pane.removeTab(id: try #require(pane.tabs.randomElement(using: &random)).id)
                case 2: pane.tabs.shuffle(using: &random)
                default:
                    var spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa11", name: "gordon"), request: .create(workingDirectory: Self.root, command: nil, labels: [:]), channel: FakeRemoteChannel(), clock: TestClock())
                    spec.controls = w.store.remoteControl
                    pane.addRemoteTab(spec)?.titleOverride = "mine \(round)"
                }
            }
            let update = try w.update(session)
            guard update.conflicts.isEmpty else { continue }
            unasked += 1
            let kept = update.project.layout.panes.flatMap(\.tabs)
            for index in saved.indices where !running.contains(index) {
                #expect(kept.contains { $0.title == saved[index].title && $0.commandText == saved[index].commandText }, "round \(round): \(saved[index].title ?? "") is gone")
            }
        }
        #expect(unasked > 5)
    }

    /// The Session after a relaunch, before any Tab connects.
    private func relaunched(_ w: World) throws -> (store: AppStateStore, session: SessionRuntime) {
        let snapshot = HostLayoutSnapshot.capture(windows: w.store.windows) { _ in nil }
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: .unhurried(), preferences: w.f.defaults,
            projectsFileURL: w.f.base.appendingPathComponent("projects.json"),
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true), layoutSnapshot: snapshot,
            remoteRestoreSpec: { RemoteTabSpec(server: $0, request: $1, channel: FakeRemoteChannel(), clock: TestClock()) })
        store.isBattyActiveProvider = { false }
        return (store, try #require(store.windows.flatMap(\.sessions).first { $0.projectID == w.id }))
    }

    /// The server reports each folder again only once a Tab connects.
    @Test(arguments: [false, true])
    func anUpdateAfterARelaunchKeepsTheSavedFolders(moved: Bool) throws {
        let w = try World([.terminal(tabs: [Self.build, Self.web, Self.docs])])
        defer { w.tearDown() }
        var slots = ["a", "b", "c"].map { Fixtures.running($0) }
        slots[0].command = "make"
        slots[1].command = "npm start"
        let session = try w.opened(
            slots, [Self.info("t-a", "build"), Self.info("t-b", "web", folder: Self.root0 + "/src"), Self.info("t-c", "docs", folder: Self.root0 + "/docs")])
        let base = try #require(session.projectBase(for: w.id))
        #expect(try !ProjectDraft.normalized(base).isDifferent(from: ProjectDraft.normalized(w.stored())), "test setup")
        if moved { session.tree.allPanes[0].tabs.reverse() }
        let (store, restored) = try relaunched(w)
        #expect(tabs(restored).count == 3 && tabs(restored).allSatisfy { SessionTerminalHome.remoteFolder(of: $0) == nil }, "test setup")
        tabs(restored)[0].titleOverride = "renamed"
        var draft = SaveSessionAsProject.draft(for: restored, destination: .update(w.id), store: store)
        let conflicts = draft.rebase(onto: try #require(store.projectStore.project(id: w.id)))
        let folders = draft.makeProject().layout.panes[0].tabs.map(\.workingDirectory)
        if conflicts.isEmpty { #expect(folders.sorted() == [".", "docs", "src"]) }
        #expect(moved || conflicts.isEmpty)
    }

    /// The Session shows the Tab without the image, which nobody took away.
    @Test func anImageThatIsNotHereGoesOnlyWithAQuestion() throws {
        var build = Self.build
        build.background = TerminalBackgroundSettings(imagePath: "/nowhere/\(UUID().uuidString).png", terminalOpacity: 0.4)
        let w = try World([.terminal(tabs: [build, Self.web, Self.docs])])
        defer { w.tearDown() }
        var (start, slots, terminals) = try w.started()
        // Closed on another Mac by now.
        slots.removeLast()
        terminals.removeLast()
        let session = try w.opened(slots, terminals, start: start)
        #expect(tabs(session)[0].backgroundOverride?.imagePath == nil, "test setup")
        let unchanged = try w.update(session)
        #expect(try unchanged.conflicts.isEmpty && !unchanged.project.isDifferent(from: ProjectDraft.normalized(w.stored())))
        tabs(session)[1].titleOverride = "renamed"
        let update = try w.update(session)
        #expect(update.conflicts.isEmpty && update.project.layout.panes.flatMap(\.tabs).map(\.title) == ["build", "renamed", "docs"])
        #expect(update.project.layout.panes[0].tabs[0].background == build.background)
        tabs(session)[0].titleOverride = "changed"
        #expect(try w.update(session).conflicts == [.layout])
    }

    /// An image that hasn't arrived, and one whose file is gone since the last launch.
    @Test(arguments: [true, false], [true, false])
    func noRelaunchTakesAnImageForARemovedOne(isComplete: Bool, hasIdentity: Bool) throws {
        func look(_ opacity: Double, _ digit: Character) -> (background: TerminalBackgroundSettings, image: ProjectTabImage?) {
            let digest = String(repeating: digit, count: 64)
            return (TerminalBackgroundSettings(imagePath: "/nowhere/\(digest)/a.png", terminalOpacity: opacity), hasIdentity ? .custom(digest: digest, name: "a") : nil)
        }
        var build = Self.build, pane = ProjectPane(kind: .terminal)
        (build.background, build.image) = look(0.4, "a")
        (pane.background, pane.image) = look(0.5, "b")
        pane.tabs = [build, Self.web, Self.docs]
        let w = try World([pane])
        defer { w.tearDown() }
        var (start, slots, terminals) = try w.started()
        if !isComplete {
            slots.removeLast()
            terminals.removeLast()
        }
        var session = try w.opened(slots, terminals, start: start)
        for launch in 0..<3 {
            session = try #require(try w.relaunch(remoteTerminals: true))
            if launch == 0 {
                // The files were there until now.
                let (tab, pane) = (tabs(session)[0], session.tree.allPanes[0])
                pane.restoreBackgroundOverride(look(0.5, "b").background)
                pane.pendingImage = nil
                tab.restoreBackgroundOverride(look(0.4, "a").background, pendingImage: nil)
                var base = try #require(session.projectBase(for: w.id))
                base.layout.root = base.layout.root.mappingPanes { _, pane in
                    var pane = pane
                    (pane.background, pane.image) = look(0.5, "b")
                    (pane.tabs[0].background, pane.tabs[0].image) = look(0.4, "a")
                    return pane
                }
                session.setProjectBase(base)
                continue
            }
            let update = try w.update(session)
            #expect(try update.conflicts.isEmpty && !update.project.isDifferent(from: ProjectDraft.normalized(w.stored())))
        }
        tabs(session)[1].titleOverride = "renamed"
        let update = try w.update(session)
        let own = update.project.layout.panes[0]
        #expect(update.conflicts.isEmpty && own.tabs.map(\.title) == ["build", "renamed", "docs"])
        #expect(own.background == pane.background && own.image == pane.image)
        #expect(own.tabs[0].background == build.background && own.tabs[0].image == build.image)
        // Taken away by the user, it goes.
        tabs(session)[0].setBackgroundOverride(nil)
        let removed = try w.update(session)
        #expect(!removed.conflicts.isEmpty || removed.project.layout.panes[0].tabs[0].background == nil)
    }

    /// Every way to attach, and whatever the user does then: what is saved and
    /// not shown, or shown and left alone, goes only with a question.
    @Test func noAttachLetsAnUpdateLoseWhatIsSaved() throws {
        var random = RunningProjectRandom(state: 20261225)
        var kinds: [Int: Int] = [:], unasked = 0, relaunches = 0
        // Its own, so that the rounds stay the same without it.
        var appearing = RunningProjectRandom(state: 1132), appeared = 0
        var arranging = RunningProjectRandom(state: 1134), looked = 0
        var returning = RunningProjectRandom(state: 11341), returned = 0
        var asked = 0
        for round in 0..<230 {
            // What is saved.
            var number = 0
            func savedTab() -> ProjectTab {
                defer { number += 1 }
                return ProjectTab(
                    title: random.chance(75) ? "saved \(number)" : [nil, "same"].randomElement(using: &random)!,
                    workingDirectory: [".", "src", "docs"].randomElement(using: &random)!,
                    startupCommand: random.chance(60) ? (random.chance(80) ? "run \(number)" : "same") : nil,
                    background: random.chance(30) ? look(Double(number + 1) / 100) : nil,
                    // One that hasn't arrived on this Mac.
                    image: random.chance(50) ? .custom(digest: String(format: "%064x", number + 1), name: "image \(number)") : nil)
            }
            var panes: [ProjectPane] = [.terminal(tabs: (0..<Int.random(in: 1...3, using: &random)).map { _ in savedTab() })]
            for _ in 0..<Int.random(in: 0...3, using: &random) {
                var pane = switch Int.random(in: 0..<7, using: &random) {
                case 0: ProjectPane(kind: .gitStatus, repositoryPath: "repo")
                case 1: ProjectPane(kind: .processStatus)
                case 2: ProjectPane(unrecognized: UnrecognizedProjectPane(kind: "map", object: ["kind": .string("map"), "n": .int(panes.count)]))
                default: ProjectPane(kind: .terminal, tabs: (0..<Int.random(in: 1...2, using: &random)).map { _ in savedTab() })
                }
                pane.isHidden = random.chance(20)
                // As it is read from the file.
                if pane.isHidden { pane.unrecognized?.object["isHidden"] = .bool(true) }
                panes.append(pane)
            }
            for index in panes.indices where panes[index].kind == .terminal && random.chance(30) { panes[index].background = look(0.5 + Double(index) / 100) }
            let w = try World(panes.shuffled(using: &random), remoteViews: true)
            defer { w.tearDown() }
            let project = try w.stored()
            let places = project.layout.panes.enumerated().flatMap { slot, pane in pane.tabs.indices.map { (slot, $0) } }.filter { project.layout.panes[$0.0].kind == .terminal }
            let saved = places.map { project.layout.panes[$0.0].tabs[$0.1] }

            // What runs.
            var (start, slots, terminals) = try w.started()
            let kind = Int.random(in: 0..<5, using: &random)
            var running = Set(saved.indices)
            func drop(_ index: Int) {
                running.remove(index)
                slots[index].terminal = nil
                // Never started, or on nobody's word any more.
                if index.isMultiple(of: 3) { slots[index].state = .empty } else { (slots[index].state, slots[index].visible) = (.lost, false) }
            }
            if kind != 0 { for index in saved.indices where running.count > 1 && random.chance(35) { drop(index) } }
            let shownIDs = running.sorted().map { "t-" + start.definition.origins[$0].slot }
            var infos = terminals.filter { shownIDs.contains($0.id) }
            if random.chance(20) { for index in infos.indices { infos[index].workingDirectory = nil } }
            var arrangement: RunArrangement? = RunArrangement.initial(for: start.definition, layout: project.layout)
            if kind >= 2 {
                for extra in 0..<Int.random(in: 0...2, using: &random) {
                    slots.append(Fixtures.running("x\(extra)"))
                    infos.append(Self.info("t-x\(extra)", random.chance(50) ? "extra \(extra)" : nil, folder: Self.root0 + ["", "/src"].randomElement(using: &random)!, at: TimeInterval(100 + extra)))
                }
                if random.chance(30) { slots.shuffle(using: &random) }
                switch Int.random(in: 0..<3, using: &random) {
                case 0: arrangement = nil
                case 1:
                    var left = slots.map(\.slot).shuffled(using: &random)
                    arrangement = RunArrangement(layout: Fixtures.randomLayout(&random)) { _ in (0..<min(2, left.count)).map { _ in left.removeLast() } }
                default: break
                }
            }
            // Rearranged since the start, by a Batty that says where the Tabs came from.
            if kind >= 2, arrangement?.saved == nil, arranging.chance(70) {
                arrangement?.saved = RunArrangement.initial(for: start.definition, layout: project.layout).saved
            }
            var splits = random.chance(15) ? 0 : Int.max
            if kind == 1, random.chance(30) {
                var changed = project
                var first = changed.layout.panes
                first.append(.terminal(tabs: [ProjectTab(title: "new", startupCommand: "new")]))
                changed.layout = ProjectLayout(root: .split(direction: .horizontal, children: first.map(ProjectLayoutNode.pane)))
                try w.store.projectStore.upsert(changed)
            }
            kinds[kind, default: 0] += 1
            guard case .opened(var session, _) = try w.attach(
                slots, infos, arrangement: arrangement, start: kind <= 1 ? start : nil, isRun: kind != 4,
                canSplit: { splits -= 1; return splits >= 0 }) else { throw Unexpected() }

            if kind >= 2, tabs(session).contains(where: { $0.backgroundOverride != nil }) { looked += 1 }
            let stored = ProjectDraft.normalized(try w.stored())
            // A Tab that another Mac added is asked about. The rest is about what isn't.
            #expect(session.baseIsRearranged == (session.run != nil && tabs(session).contains(where: \.isAddedToRun)), "round \(round)")
            session.baseIsRearranged = false
            let untouched = try w.update(session)
            #expect(untouched.conflicts.isEmpty && !untouched.project.isDifferent(from: stored), "round \(round): an attach is no change")
            // The same, had the run been rearranged: what differs is asked about, and Keep Mine keeps each command.
            if kind == 2 || kind == 3 {
                session.baseIsRearranged = true
                let model = w.editor(session), mine = try #require(model.draft).makeProject()
                if mine.layout.isSameDefinition(as: stored.layout) {
                    #expect(model.openConflicts.isEmpty, "round \(round)")
                } else {
                    asked += 1
                    #expect(model.save() == nil && model.pendingConflict?.source == .rearranged, "round \(round)")
                    for tab in stored.layout.panes.flatMap(\.tabs) where tab.title?.hasPrefix("saved") == true {
                        guard let own = mine.layout.panes.flatMap(\.tabs).first(where: { $0.isSamePlace(as: tab) }) else { continue }
                        #expect(own.commandText == tab.commandText, "round \(round): \(tab)")
                    }
                }
                session.baseIsRearranged = false
            }

            // Batty is quit and started, once at a random point and then now and then.
            let firstRelaunch = Int.random(in: 0..<4, using: &random)
            // One that never started isn't in the layout file, so an Update asks before it goes.
            var lostUnstarted = false
            func maybeRelaunch(at point: Int, isTouched: Bool = true) throws {
                guard point == firstRelaunch || random.chance(15) else { return }
                let before = tabs(session).compactMap { $0.remote?.terminalID }
                // Only a new Tab without a terminal is left, and nothing comes back.
                guard !before.isEmpty else { return }
                relaunches += 1
                if tabs(session).contains(where: { $0.remote?.isNotStarted == true }) { lostUnstarted = true }
                let (run, isWatched) = (session.run, session.showsWhatRuns)
                // A launch with Remote Terminals off builds nothing of it.
                let wasOff = random.chance(15)
                if wasOff { try w.relaunch(remoteTerminals: false) }
                let isLate = random.chance(25)
                session = try #require(try w.relaunch(projectIsLate: isLate), "round \(round): the Session is gone")
                #expect(tabs(session).compactMap { $0.remote?.terminalID } == before, "round \(round)")
                #expect(session.run == run && session.showsWhatRuns == isWatched && session.runClosed != nil, "round \(round)")
                guard !isTouched else { return }
                if lostUnstarted {
                    #expect(session.lacksUnsavedTabs && !w.editor(session).openConflicts.isEmpty, "round \(round)")
                    return
                }
                let update = try w.update(session)
                #expect(update.conflicts.isEmpty && !update.project.isDifferent(from: stored), "round \(round): a relaunch is no change; off \(wasOff) late \(isLate) kind \(kind) \(update.conflicts)")
            }
            try maybeRelaunch(at: 0, isTouched: false)

            // The check after a relaunch finds a terminal that another Mac added.
            func maybeAppear() -> Bool {
                guard appearing.chance(35), tabs(session).contains(where: { $0.remote?.terminalID != nil }) else { return false }
                appeared += 1
                let name = appearing.chance(60) ? "appeared \(appeared)" : nil
                let folder: String? = appearing.chance(80) ? Self.root0 + ["", "/src", "/docs"].randomElement(using: &appearing)! : nil
                let (count, focus) = (tabs(session).count, session.tree.focusedPaneID)
                w.store.addTab(for: Fixtures.running("n\(appeared)"), info: Self.info("t-n\(appeared)", name, folder: folder, at: 500), to: session, pin: "aa11")
                #expect(tabs(session).count == count + 1 && session.tree.focusedPaneID == focus)
                return true
            }
            if maybeAppear(), !lostUnstarted {
                let update = try w.update(session)
                #expect(update.conflicts.isEmpty && !update.project.isDifferent(from: stored), "round \(round): a Tab that appears is no change; kind \(kind) \(update.conflicts)")
            }

            // What the user does.
            let byTerminal = Dictionary(uniqueKeysWithValues: running.map { ("t-" + start.definition.origins[$0].slot, $0) })
            func index(_ tab: TabRuntime) -> Int? {
                tab.remote?.terminalID.flatMap { byTerminal[$0] }
                    ?? tab.remoteBridge?.startsPlace.flatMap { place in saved.indices.first { start.definition.origins[$0].slot == place } }
            }
            var closed = Set<Int>(), closedOthers = Set<String>(), touched = Set<Int>(), closedViews = false, lookedAt = false
            func close(_ tab: TabRuntime) {
                if let index = index(tab) { closed.insert(index) } else { closedOthers.insert(tab.titleOverride ?? "") }
            }
            for step in 0..<2 {
                for _ in 0..<Int.random(in: 1...3, using: &random) {
                    let window = w.store.windows[0]
                    let terminalPanes = session.tree.allPanes.filter { $0.kind == .terminal }
                    let pane = try #require(terminalPanes.randomElement(using: &random))
                    let tab = try #require(pane.tabs.randomElement(using: &random))
                    switch Int.random(in: 0..<9, using: &random) {
                    case 0: tab.titleOverride = "renamed \(round)"; index(tab).map { _ = touched.insert($0) }
                    case 1 where pane.tabs.count > 1:
                        close(tab)
                        pane.removeTab(id: tab.id)
                    case 2: pane.tabs.shuffle(using: &random)
                    case 3 where session.tree.allPanes.count > 1:
                        let gone = try #require(session.tree.allPanes.randomElement(using: &random))
                        guard gone.kind != .terminal || terminalPanes.count > 1 else { continue }
                        if gone.kind == .terminal { gone.tabs.forEach(close) } else { closedViews = true }
                        _ = window.closePane(id: gone.id, refuseIfAppsLastPane: false, force: true)
                        #expect(!session.tree.allPanes.contains { $0 === gone })
                    case 4: window.hidePane(id: pane.id)
                    case 5: tab.setBackgroundOverride(look(0.99)); index(tab).map { _ = touched.insert($0) }
                    case 6: 
                        // Takes the place of the Tabs' own.
                        pane.setBackgroundOverride(look(0.98))
                        lookedAt = true
                        touched.formUnion(pane.tabs.compactMap(index))
                    case 7:
                        tab.remote?.apply(RemoteTerminalSnapshot(
                            terminalID: tab.remote?.terminalID, connection: .live(.controller), metadata: TerminalMetadata(workingDirectory: Self.root0 + "/elsewhere")))
                        index(tab).map { _ = touched.insert($0) }
                    default:
                        var spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa11", name: "gordon"), request: .create(workingDirectory: Self.root, command: nil, labels: [:]), channel: FakeRemoteChannel(), clock: TestClock())
                        spec.controls = w.store.remoteControl
                        _ = pane.addRemoteTab(spec)
                    }
                }
                try maybeRelaunch(at: 1 + step)
                _ = maybeAppear()
                // Start Project Again brings back what was closed.
                if session.run != nil, let gone = closed.subtracting(touched).sorted().randomElement(using: &returning), running.contains(gone),
                   let slot = slots.first(where: { $0.slot == start.definition.origins[gone].slot }), let info = infos.first(where: { $0.id == slot.terminal }) {
                    returned += 1
                    closed.remove(gone)
                    w.store.addTab(for: slot, info: info, origins: arrangement?.origins ?? [:], places: slots, to: session, pin: "aa11")
                    #expect(tabs(session).contains { index($0) == gone })
                }
                let update = try w.update(session)
                guard update.conflicts.isEmpty, !lostUnstarted else { break }
                var kept = update.project.layout.panes.flatMap(\.tabs)
                let stored = ProjectDraft.normalized(try w.stored())
                let normalized = stored.layout.panes.flatMap(\.tabs)
                for tab in normalized {
                    let same = saved.indices.filter { saved[$0].title == tab.title && saved[$0].workingDirectory == tab.workingDirectory && saved[$0].commandText == tab.commandText && saved[$0].background == tab.background && saved[$0].image == tab.image }
                    // One that isn't as it was saved first is the user's own by now.
                    if (step > 0 && same.isEmpty) || closedOthers.contains(tab.title ?? "") || same.contains(where: { closed.contains($0) || touched.contains($0) }) { continue }
                    let found = kept.firstIndex { $0.title == tab.title && $0.workingDirectory == tab.workingDirectory && $0.commandText == tab.commandText && $0.background == tab.background && $0.image == tab.image }
                    #expect(found != nil, "round \(round).\(step) kind \(kind): \(tab) is gone; closed \(closed) touched \(touched)")
                    if let found { kept.remove(at: found) }
                }
                // The command of a Tab that was only renamed, moved or dressed.
                let commands = update.project.layout.panes.flatMap(\.tabs).compactMap(\.commandText)
                for index in touched.subtracting(closed) {
                    if let command = saved[index].commandText { #expect(commands.contains(command), "round \(round).\(step) kind \(kind): \(command) is gone") }
                }
                if !closedViews {
                    let views = { (project: Project) in project.layout.panes.filter { $0.kind != .terminal }.map { "\($0.kind) \(String(describing: $0.unrecognized?.object["n"])) \($0.repositoryPath ?? "")" }.sorted() }
                    #expect(Set(views(stored)).isSubset(of: Set(views(update.project))), "round \(round).\(step) kind \(kind)")
                }
                if closed.isEmpty, !lookedAt {
                    let looks = { (project: Project) in Set(project.layout.panes.compactMap(\.background?.terminalOpacity)) }
                    #expect(looks(stored).isSubset(of: looks(update.project)), "round \(round).\(step) kind \(kind)")
                }
                // The next Update is compared with what this one saved.
                unasked += 1
                let model = w.editor(session)
                guard model.openConflicts.isEmpty else {
                    // A Tab that never got a terminal isn't in the layout file.
                    #expect(session.lacksUnsavedTabs, "round \(round).\(step)")
                    break
                }
                guard model.isDirty else { continue }
                #expect(model.save() != nil, "round \(round).\(step)")
                // A Tab that isn't a saved one never becomes one.
                for tab in tabs(session) where index(tab) == nil {
                    #expect(tab.projectStartupCommand == nil, "round \(round).\(step) kind \(kind): \(String(describing: tab.titleOverride))")
                    #expect([nil, 0.99].contains(tab.backgroundOverride?.terminalOpacity), "round \(round).\(step) kind \(kind)")
                }
            }
        }
        #expect(asked > 30, "\(asked)")
        #expect(kinds.count == 5 && unasked > 100 && relaunches > 100 && appeared > 100 && looked > 30 && returned > 15, "\(unasked) \(relaunches) \(appeared) \(looked) \(returned)")
    }

    // MARK: - The old way

    @Test func theOldWayBuildsTheSameSlotRequests() throws {
        let w = try World(savedWithLooks, remoteViews: true)
        defer { w.tearDown() }
        let session = try w.f.open()
        #expect(w.f.requests.map(\.1) == [("0.0", nil, "build"), ("0.1", "src", "web"), ("2.0", "docs", "docs")].map { slot, folder, title in
            .projectSlot(ProjectSlotRequest(
                labels: ["batty.project": w.id.uuidString.lowercased(), "batty.slot": slot],
                workingDirectory: folder.map { Self.root + "/" + $0 } ?? Self.root, tags: BelfryTerminalTags.project(named: "Batty"), terminalDescription: title))
        })
        #expect(session.run == nil && tabs(session).allSatisfy { $0.runSlot == nil && $0.startupCommandRecord == .sure })
        #expect(tabs(session).map { $0.projectBackgroundSeed?.slot } == [0, 0, 2])
        #expect(try session.projectBase(for: w.id)?.layout == w.stored().layout)
        #expect(try session.isPaneListExpanded == w.stored().paneListExpanded)
    }
}
