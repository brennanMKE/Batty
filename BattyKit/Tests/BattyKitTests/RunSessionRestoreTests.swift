// RunSessionRestoreTests.swift

@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A Session of a running Project that comes back from the layout at a launch (#1132).
@MainActor
struct RunSessionRestoreTests {
    private typealias Layout = HostLayoutSnapshot
    private typealias Fixtures = RunningProjectFixtures

    private struct Unexpected: Error {}

    private nonisolated static let folder = "~/Developer/run"
    private static let build = ProjectTab(title: "build", startupCommand: "make")
    private static let web = ProjectTab(title: "web", workingDirectory: "src", startupCommand: "npm start")

    private nonisolated static func info(_ id: String, _ description: String? = nil, state: TerminalState = .running, labels: [String: String] = [:]) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", workingDirectory: "/Users/someone/Developer/Batty", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
                     state: state, creator: .device(name: "Mac", keyHash: RunMemberControlTests.otherKey), client: "batty", labels: labels, description: description)
    }

    /// Batty Beta with a Project on gordon, over any number of launches.
    @MainActor
    private final class World {
        let f: RemoteProjectFixture
        let calls = FakeTargetedGatewayCalls()
        private(set) var channels: [String: FakeRemoteChannel] = [:]
        private(set) var requests: [RemoteTerminalRequest] = []
        private var launches: [AppStateStore] = []
        var store: AppStateStore { launches.last ?? f.store }
        var id: UUID { f.project.id }

        init(_ tabs: [ProjectTab] = [RunSessionRestoreTests.build, RunSessionRestoreTests.web]) throws {
            f = try RemoteProjectFixture(projectRuns: true, panes: [.terminal(tabs: tabs)])
            var project = f.project
            project.layout.root = .pane(.terminal(tabs: tabs))
            try store.projectStore.upsert(project)
        }

        func stored() throws -> Project { try #require(store.projectStore.project(id: id)) }

        func run(_ slots: [RunSlot], id: String = "run") -> RunStatus {
            var run = Fixtures.run(slots)
            run.id = id
            run.snapshot.folder = RunSessionRestoreTests.folder
            return run
        }

        /// Tabs `t-a`, "build", and `t-b`, "web", both of the run.
        func attach(isRun: Bool = true) throws -> SessionRuntime {
            var slots = [Fixtures.running("a"), Fixtures.running("b")]
            slots[0].command = "make"
            slots[1].command = "npm start"
            var web = RunSessionRestoreTests.info("t-b", "web")
            web.workingDirectory = "/Users/someone/Developer/Batty/src"
            guard case .opened(let session, _) = try store.attachSession(
                id: id, pin: "aa11", run: isRun ? run(slots) : nil, terminals: [RunSessionRestoreTests.info("t-a", "build"), web],
                folders: [f.localRoot.path: .missing]) else { throw Unexpected() }
            return session
        }

        func file() throws -> Data {
            try Layout.capture(windows: store.windows, frame: { _ in nil }, held: store.heldRemoteLayout, unsent: store.unsentArrangement(of:)).encoded()
        }

        func text() throws -> String { String(decoding: try file(), as: UTF8.self) }

        /// Quits and starts Batty with `data`, by default what it wrote. No Tab connects.
        @discardableResult
        func launch(_ data: Data? = nil, remoteTerminals: Bool = true, projectRuns: Bool = true, projectsFile: URL? = nil) throws -> SessionRuntime? {
            guard case .loaded(let snapshot, losses: 0) = Layout.load(try data ?? file()) else { throw Unexpected() }
            f.defaults.set(remoteTerminals, forKey: SettingsPreference.remoteTerminalsEnabledKey)
            requests = []
            channels = [:]
            func spec(_ server: RemoteServerRef, _ request: RemoteTerminalRequest) -> RemoteTabSpec {
                requests.append(request)
                let channel = FakeRemoteChannel()
                switch request {
                case .runMember(let id), .restore(let id, _), .attach(let id, _): channels[id] = channel
                default: break
                }
                return RemoteTabSpec(server: server, request: request, channel: channel, clock: TestClock())
            }
            let next = AppStateStore(
                nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: .unhurried(), preferences: f.defaults,
                projectsFileURL: projectsFile ?? f.base.appendingPathComponent("projects.json"),
                featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, projectRuns: projectRuns), layoutSnapshot: snapshot,
                remoteRestoreSpec: { spec($0, $1) })
            next.isBattyActiveProvider = { false }
            next.remoteListWaitClock = TestClock()
            next.projectRunClock = PollClock()
            next.remoteServerDirectory = f.directory
            next.remoteCalls = calls
            next.remoteTabSpecFactory = { spec($0, $1) }
            next.refreshRemoteHomes()
            launches.append(next)
            return next.windows.flatMap(\.sessions).first { $0.projectID == id }
        }

        func relaunch(_ data: Data? = nil) throws -> SessionRuntime { try #require(try launch(data)) }

        func serve(_ slots: [RunSlot], id: String = "run") {
            calls.answer("run", pin: "aa11", with: .success(.run(run(slots, id: id))))
        }

        func removals() async -> [String] {
            await store.runPlaceTask?.value
            return calls.calls.compactMap { if case .runRemoveSlot(_, _, let slot) = $0 { slot } else { nil } }
        }

        func editor(_ session: SessionRuntime) -> ProjectEditorViewModel {
            let model = ProjectEditorViewModel(store: store.projectStore, initialSelection: nil, folders: .allPresent(), backgrounds: store.projectBackgrounds)
            ProjectEditorWindowController.connectSaves(of: model, to: store)
            model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(id), store: store)))
            return model
        }

        /// The Update draft, rebased as a save does it.
        func update(_ session: SessionRuntime) throws -> (project: Project, conflicts: Set<ProjectRebaseGroup>) {
            var draft = SaveSessionAsProject.draft(for: session, destination: .update(id), store: store)
            let conflicts = draft.rebase(onto: try stored())
            return (draft.makeProject(), conflicts)
        }

        func changesNothing(_ session: SessionRuntime) throws -> Bool {
            let update = try update(session)
            return try update.conflicts.isEmpty && editor(session).openConflicts.isEmpty && !update.project.isDifferent(from: ProjectDraft.normalized(stored()))
        }

        var window: WindowRuntime {
            get throws { try #require(store.windows.first { $0.sessions.contains { $0.projectID == id } }) }
        }

        func tearDown() {
            for store in [f.store] + launches { for window in store.windows { window.tearDownAllPaneContent() } }
            f.tearDown()
        }
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.flatMap(\.tabs) }

    /// The file with `value` as its `projectRuns`, or as the one entry in it.
    private func damaged(_ data: Data, entry: Any? = nil, all: Any? = nil) throws -> Data {
        var root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let runs = try #require(root["projectRuns"] as? [String: Any])
        root["projectRuns"] = all ?? runs.mapValues { _ in entry ?? [:] }
        return try JSONSerialization.data(withJSONObject: root)
    }

    private func entry(_ data: Data) throws -> [String: Any] {
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require((root["projectRuns"] as? [String: Any])?.values.first as? [String: Any])
    }

    // MARK: - The run

    @Test func aRelaunchKeepsTheRun() throws {
        let w = try World()
        defer { w.tearDown() }
        let first = try w.attach()
        let (run, place, base) = (first.run, first.runPlace, first.projectBase?.text)
        w.store.closeTab(id: tabs(first)[1].id)
        #expect(run == SessionRun(pin: "aa11", projectID: w.id, runID: "run") && place == SessionRunPlace(pin: "aa11", folder: Self.folder))
        let file = try w.file()
        for _ in 0..<3 {
            let session = try w.relaunch()
            #expect(session.id == first.id && session.showsWhatRuns)
            #expect(session.run == run && session.runPlace == place && session.projectBase?.text == base)
            // What the user closed is still closed.
            #expect(session.runClosed == ["t-b"] && tabs(session).map { $0.remote?.terminalID } == ["t-a"])
            #expect(session.remoteHome == SessionRemoteHome(server: RemoteServerRef(pin: "aa11", name: "gordon"), folder: Self.folder, localRoot: nil))
            #expect(try w.file() == file)
            #expect(w.requests == [.runMember(terminalID: "t-a")] && w.calls.calls.isEmpty)
        }
    }

    @Test func aLayoutFromAnOlderBattyStillRestores() throws {
        let w = try World()
        defer { w.tearDown() }
        let first = try w.attach()
        let file = try w.file()
        // From before running Projects, and as Batty Beta wrote it before the Session kept its run.
        for hasMarks in [false, true] {
            var root = try #require(JSONSerialization.jsonObject(with: file) as? [String: Any])
            root["projectRuns"] = nil
            var text = String(decoding: try JSONSerialization.data(withJSONObject: root, options: .sortedKeys), as: UTF8.self)
            if !hasMarks { text = text.replacing(#/"runMember":\{[^}]*\},?/#, with: "") }
            #expect(text.contains("runMember") == hasMarks)
            let session = try w.relaunch(Data(text.utf8))
            #expect(session.id == first.id && session.projectID == w.id && tabs(session).count == 2)
            #expect(session.run == nil && session.runPlace == nil && session.showsWhatRuns == hasMarks)
            #expect(session.remoteHome?.folder == RemoteProjectFixture.remoteRoot)
            // Nobody knows what was closed, also not after the next launches.
            #expect(session.runClosed == (hasMarks ? nil : []))
            if hasMarks { #expect(try w.relaunch().runClosed == nil && w.relaunch().showsWhatRuns) }
        }
    }

    /// The file as Batty 1.6.7 reads it: the keys it knows, unchanged.
    @Test func anOlderBattyReadsTheSameSessions() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach()
        let with = try #require(JSONSerialization.jsonObject(with: try w.file()) as? [String: Any])
        session.forgetRun()
        var without = try #require(JSONSerialization.jsonObject(with: try w.file()) as? [String: Any])
        // It says that no Session shows a running Project, though a Tab does.
        #expect((without.removeValue(forKey: "projectRuns") as? [String: Any])?.isEmpty == true)
        #expect((with.filter { $0.key != "projectRuns" } as NSDictionary) == (without as NSDictionary))
        #expect(with["schema"] as? Int == 1)
        #expect(try !w.relaunch().showsWhatRuns)
    }

    @Test func aDamagedRunCostsOnlyTheRun() throws {
        let w = try World()
        defer { w.tearDown() }
        w.store.closeTab(id: tabs(try w.attach())[1].id)
        let file = try w.file()
        let good = try entry(file)
        // Without the Tab that the user closed.
        let expected = try w.update(try w.relaunch(file))
        #expect(expected.conflicts.isEmpty && expected.project.layout.panes[0].tabs.map(\.title) == ["build"])
        #expect(Set(good.keys) == ["serverPin", "projectID", "runID", "folder", "closed"])
        func without(_ key: String, _ value: Any? = nil) -> [String: Any] {
            var changed = good
            changed[key] = value
            return changed
        }
        func check(_ data: Data, hasRun: Bool = false, hasPlace: Bool = false, closed: Set<String>? = nil, _ why: String) throws {
            let session = try w.relaunch(data)
            #expect(tabs(session).map { $0.remote?.terminalID } == ["t-a"] && tabs(session)[0].runSlot == "a", "\(why)")
            #expect(session.projectID == w.id && session.projectBase != nil && session.remoteHome != nil && session.showsWhatRuns, "\(why)")
            #expect((session.run != nil) == hasRun && (session.runPlace != nil) == hasPlace, "\(why)")
            #expect(session.runClosed == closed, "\(why)")
            let update = try w.update(session)
            #expect(update.conflicts.isEmpty && !update.project.isDifferent(from: expected.project), "\(why)")
            // The next file says no more than this one.
            let again = try w.relaunch()
            #expect((again.run != nil) == hasRun && again.runClosed == closed && again.showsWhatRuns, "\(why)")
        }
        for value in [7, "x", NSNull(), [1], [:]] as [Any] {
            try check(try damaged(file, entry: value), "entry \(value)")
            if !(value is [String: Any]) { try check(try damaged(file, all: value), "all \(value)") }
        }
        for value in [nil, 7, "", NSNull()] as [Any?] {
            try check(try damaged(file, entry: without("serverPin", value)), "pin \(String(describing: value))")
            try check(try damaged(file, entry: without("projectID", value)), "project \(String(describing: value))")
            try check(try damaged(file, entry: without("runID", value)), hasPlace: true, closed: ["t-b"], "run \(String(describing: value))")
            try check(try damaged(file, entry: without("folder", value)), hasRun: true, closed: ["t-b"], "folder \(String(describing: value))")
            try check(try damaged(file, entry: without("closed", value)), hasRun: true, hasPlace: true, "closed \(String(describing: value))")
        }
        // Not even the names that can be read: the unreadable one would come back.
        try check(try damaged(file, entry: without("closed", ["t-b", 7])), hasRun: true, hasPlace: true, "closed in part")
        try check(try damaged(file, entry: good.merging(["future": ["a": 1]]) { $1 }), hasRun: true, hasPlace: true, closed: ["t-b"], "a newer key")
        try check(try damaged(file, entry: good.merging(["pendingImages": 7]) { $1 }), hasRun: true, hasPlace: true, closed: ["t-b"], "images")
    }

    @Test func aRunOfAnotherProjectIsIgnored() async throws {
        let w = try World()
        defer { w.tearDown() }
        _ = try w.attach()
        let file = try w.file()
        var foreign = try entry(file)
        foreign["projectID"] = UUID().uuidString
        let session = try w.relaunch(try damaged(file, entry: foreign))
        #expect(session.run == nil && session.runPlace == nil && session.runClosed == nil && session.showsWhatRuns)
        #expect(tabs(session).count == 2 && session.projectID == w.id)
        w.store.closeTab(id: tabs(session)[0].id)
        #expect(await w.removals().isEmpty && w.calls.calls.isEmpty)
    }

    /// An entry of a Session that isn't there, or that is a plain one, changes nothing.
    @Test func anEntryWithoutItsProjectSessionIsDropped() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach()
        let plain = try w.window.addSession(title: "Plain")
        var snapshot = try #require(Layout.decode(try w.file()))
        let run = try #require(snapshot.projectRuns?[session.id.uuidString])
        snapshot.projectRuns = [plain.id.uuidString: run, UUID().uuidString: run]
        let again = try w.relaunch(try snapshot.encoded())
        #expect(!again.showsWhatRuns)
        #expect(try w.store.windows.flatMap(\.sessions).allSatisfy { !$0.showsWhatRuns && $0.run == nil } && Layout.decode(w.file())?.projectRuns == [:])
    }

    // MARK: - A Project that isn't in the list

    enum List: CaseIterable { case deleted, late, unreadable }

    @Test(arguments: List.allCases, [true, false])
    func aSessionOnWhatRunsIsNeverUnlinked(_ list: List, isRun: Bool) throws {
        let w = try World()
        defer { w.tearDown() }
        let first = try w.attach(isRun: isRun)
        let project = try w.stored()
        let file = try w.file()
        var other: URL?
        if list == .unreadable {
            other = w.f.base.appendingPathComponent("other.json")
            try Data("nonsense".utf8).write(to: #require(other))
        } else {
            try w.store.projectStore.delete(id: w.id)
        }
        // Over any number of launches, and as the same bytes.
        for _ in 0..<2 {
            let session = try #require(try w.launch(projectsFile: other), "it was unlinked")
            #expect(session.run == first.run && session.runPlace == first.runPlace && session.showsWhatRuns && session.projectBase != nil)
            #expect(session.title == "Batty" && tabs(session).map(\.runSlot) == (isRun ? ["a", "b"] : [nil, nil]))
            #expect(session.remoteHome?.server.name == "gordon" && session.remoteHome?.folder == (isRun ? Self.folder : RemoteProjectFixture.remoteRoot))
            #expect(try w.file() == file)
        }
        guard list == .late else { return }
        // It arrives, changed on the other Mac.
        var changed = project
        changed.layout.root = .pane(.terminal(tabs: [Self.build, ProjectTab(title: "web", workingDirectory: "www", startupCommand: "yarn"), ProjectTab(title: "new")]))
        try w.store.projectStore.upsert(changed)
        let session = try #require(w.store.windows.flatMap(\.sessions).first { $0.projectID == w.id })
        #expect(try w.changesNothing(session))
        tabs(session)[0].titleOverride = "renamed"
        let model = w.editor(session)
        if model.openConflicts.isEmpty {
            #expect(model.save() != nil)
            let saved = try w.stored().layout.panes[0].tabs
            #expect(saved.map(\.title) == ["renamed", "web", "new"] && saved.map(\.workingDirectory) == [".", "www", "."])
            #expect(saved.map(\.startupCommand) == ["make", "yarn", nil])
        }
    }

    /// As today for every other Session.
    @Test func aSessionThatShowsNoRunIsStillUnlinked() throws {
        let w = try World()
        defer { w.tearDown() }
        _ = try w.f.open()
        for tab in w.store.remoteTabs() {
            // Without a terminal there is nothing to come back to.
            tab.titleOverride = "kept"
        }
        try #require(try w.window.selectedSession).tree.allPanes[0].addTab(workingDirectory: "/tmp")
        let file = try w.file()
        try w.store.projectStore.delete(id: w.id)
        #expect(try w.launch(file) == nil)
        #expect(w.store.windows.flatMap(\.sessions).contains { $0.title == "Batty" && $0.projectID == nil })
    }

    @Test func newTabsOfADeletedProjectOpenInTheRunsFolder() throws {
        let w = try World()
        defer { w.tearDown() }
        _ = try w.attach()
        try w.store.projectStore.delete(id: w.id)
        let session = try w.relaunch()
        // A Tab has the folder of the one it comes from, so without one.
        let tab = try #require(w.store.newTabFollowingHome(in: try w.window))
        guard case .create(let folder, let command, let labels, _, _)? = w.requests.last else { throw Unexpected() }
        #expect(folder == Self.folder && command == nil)
        #expect(labels == ["batty.project": w.id.uuidString.lowercased(), "belfry.run": "run", "belfry.slot": tab.runSlot ?? "none"])
        #expect(session.tree.allPanes[0].tabs.contains { $0 === tab } && tab.isAddedToRun)
    }

    /// Where the Project opens now is for the next Open.
    @Test func aProjectThatMovedLeavesTheRunsSessionWhereItRuns() throws {
        let w = try World()
        defer { w.tearDown() }
        _ = try w.attach()
        var moved = try w.stored()
        moved.remote = ProjectRemote(serverKeyHash: "bb22", serverName: "joe", rootPath: "~/x")
        try w.store.projectStore.upsert(moved)
        let session = try w.relaunch()
        #expect(session.remoteHome?.server.pin == "aa11" && session.remoteHome?.folder == Self.folder && session.run != nil)
        // An open asks the new server, as before.
        #expect(w.store.showsNothingThatRuns(session, of: moved))
        w.f.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        w.store.refreshRemoteHomes()
        #expect(session.remoteHome == nil)
    }

    /// Never a Tab on this Mac instead, also when it was the only server.
    @Test(arguments: [true, false])
    func newTabsOfAServerThatIsNoLongerPairedOpenNowhere(hasOther: Bool) throws {
        let w = try World()
        defer { w.tearDown() }
        _ = try w.attach()
        let session = try w.relaunch()
        w.f.directory.replace(with: hasOther ? [GatewayPairedServer(pin: "bb22", name: "joe", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil)] : [])
        let count = w.requests.count
        #expect(try w.store.newTabFollowingHome(in: w.window) == nil)
        w.store.splitFollowingHome(in: try w.window, direction: .horizontal)
        #expect(tabs(session).count == 2 && session.tree.allPanes.count == 1 && w.requests.count == count)
        #expect(session.remoteHome?.server.pin == "aa11" && session.run != nil)
    }

    // MARK: - Tabs

    @Test func commandTJoinsTheRunAfterARelaunch() throws {
        let w = try World()
        defer { w.tearDown() }
        _ = try w.attach()
        _ = try w.relaunch()
        let tab = try #require(w.store.newTabFollowingHome(in: try w.window))
        guard case .create(_, _, let labels, let tags, _)? = w.requests.last else { throw Unexpected() }
        #expect(labels["belfry.run"] == "run" && labels["belfry.slot"] == tab.runSlot && tab.runSlot != nil)
        #expect(tags == BelfryTerminalTags.project(named: "Batty"))
    }

    private func end(_ w: World, _ terminalID: String, _ tab: TabRuntime) async throws {
        let info = Self.info(terminalID, state: .exited(code: 1))
        try #require(w.channels[terminalID]).reply { call in
            switch call {
            case .device: .success(.device(RunMemberControlTests.device(["controlOwn"])))
            case .terminals: .success(.terminals([info]))
            default: .success(.done)
            }
        }
        tab.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        await tab.remoteBridge?.pendingAttach?.value
        #expect(tab.remoteBridge?.snapshot.connection == .ended(exitCode: 1))
    }

    private var endedPlaces: [RunSlot] {
        var ended = Fixtures.running("a")
        ended.state = .exited
        return [ended, Fixtures.running("b")]
    }

    @Test func closingAnEndedTabAfterARelaunchGivesUpItsPlace() async throws {
        for isSameRun in [true, false] {
            let w = try World()
            defer { w.tearDown() }
            _ = try w.attach()
            let session = try w.relaunch()
            try await end(w, "t-a", tabs(session)[0])
            w.serve(endedPlaces, id: isSameRun ? "run" : "next")
            #expect(await w.removals().isEmpty)
            w.store.closeTab(id: tabs(session)[0].id)
            #expect(session.runClosed == ["t-a"])
            #expect(await w.removals() == (isSameRun ? ["a"] : []))
            // The run no longer has it, so nothing has to be remembered.
            #expect(session.runClosed == (isSameRun ? [] : ["t-a"]))
            #expect(tabs(session).count == 1)
        }
    }

    /// A Tab that runs only closes here, and nothing gives up a place but the user's act on an ended Tab.
    @Test func closingARunningTabOrTheSessionSendsNothing() async throws {
        for closesSession in [true, false] {
            let w = try World()
            defer { w.tearDown() }
            _ = try w.attach()
            let session = try w.relaunch()
            w.serve(endedPlaces)
            try await end(w, "t-a", tabs(session)[0])
            if closesSession { w.store.removeSession(id: session.id) } else { w.store.closeTab(id: tabs(session)[1].id) }
            #expect(await w.removals().isEmpty && w.calls.calls.isEmpty)
            #expect(session.runClosed == (closesSession ? [] : ["t-b"]))
        }
    }

    @Test func aClosedTabThatIsOpenedAgainIsNoLongerClosed() throws {
        let w = try World()
        defer { w.tearDown() }
        w.store.closeTab(id: tabs(try w.attach())[1].id)
        let session = try w.relaunch()
        #expect(session.runClosed == ["t-b"])
        // Its labels aren't known: another Mac started it, or a start adopted it.
        let tab = try #require(w.store.reattachRemoteTerminal(
            on: RemoteServerRef(pin: "aa11", name: "gordon"), terminalID: "t-b", labels: [:], request: .restore(terminalID: "t-b", savedRole: .controller), in: try w.window))
        #expect(w.requests.last == .runMember(terminalID: "t-b") && tabs(session).contains { $0 === tab })
        #expect(session.runClosed == [])
        #expect(try w.relaunch().runClosed == [])
    }

    /// Reconnect puts a new Tab in place of a stopped one.
    @Test func aReplacedTabIsNotClosed() throws {
        let w = try World()
        defer { w.tearDown() }
        _ = try w.attach()
        let session = try w.relaunch()
        let old = tabs(session)[1]
        old.remote?.apply(RemoteTerminalSnapshot(terminalID: "t-b", connection: .stopped(.displaced), metadata: nil))
        let new = try #require(w.store.reattachRemoteTerminal(
            on: RemoteServerRef(pin: "aa11", name: "gordon"), terminalID: "t-b", labels: [:], request: .restore(terminalID: "t-b", savedRole: .controller), in: try w.window))
        #expect(tabs(session).count == 2 && tabs(session)[1] === new && new.runSlot == "b")
        #expect(session.runClosed == [])
    }

    @Test func whatIsClosedWhileThatIsUnknownStaysUnknown() throws {
        let w = try World()
        defer { w.tearDown() }
        _ = try w.attach()
        let file = try w.file()
        var broken = try entry(file)
        broken["closed"] = 7
        let session = try w.relaunch(try damaged(file, entry: broken))
        w.store.closeTab(id: tabs(session)[1].id)
        #expect(session.runClosed == nil)
        #expect(try entry(w.file())["closed"] == nil)
    }

    /// Without the folder the Session still knows its run and what was closed.
    @Test func aTabClosedAfterTheFolderWasLostStaysClosed() throws {
        let w = try World()
        defer { w.tearDown() }
        _ = try w.attach()
        let file = try w.file()
        var broken = try entry(file)
        broken["folder"] = 7
        let session = try w.relaunch(try damaged(file, entry: broken))
        w.store.closeTab(id: tabs(session)[1].id)
        #expect(try w.relaunch().runClosed == ["t-b"])
    }

    /// Also when nothing says what the Session is compared with.
    @Test func anImageThatIsWaitedForIsKeptWithoutABase() throws {
        var build = Self.build
        let image = ProjectTabImage.custom(digest: String(repeating: "a", count: 64), name: "a")
        (build.background, build.image) = (TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4), image)
        let w = try World([build, Self.web])
        defer { w.tearDown() }
        let first = try w.attach()
        tabs(first)[0].restoreBackgroundOverride(build.background, pendingImage: image)
        first.projectBase = nil
        for _ in 0..<2 { #expect(tabs(try w.relaunch())[0].pendingTabImage == image) }
    }

    private static func waiting(_ tab: ProjectTab, _ digit: Character) -> ProjectTab {
        var tab = tab
        tab.image = .custom(digest: String(repeating: digit, count: 64), name: "\(digit)")
        tab.background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4)
        return tab
    }

    /// A Session that was started here and shows `saved` without the images, which haven't arrived.
    private func attachedWaiting(_ w: World, _ saved: [ProjectTab]) throws -> SessionRuntime {
        let session = try w.attach()
        for (tab, stored) in zip(tabs(session), saved) { tab.restoreBackgroundOverride(stored.background, pendingImage: stored.image) }
        session.setProjectBase(try w.stored())
        return session
    }

    /// A Session with a Tab on this Mac is open while its other Tabs are held.
    @Test func imagesOfTabsThatAreHeldAreStillWaitedFor() throws {
        let saved = [Self.waiting(Self.build, "a"), Self.waiting(Self.web, "b")]
        let w = try World(saved)
        defer { w.tearDown() }
        let first = try attachedWaiting(w, saved)
        first.tree.allPanes[0].addTab(workingDirectory: "/tmp")
        let images = tabs(first).map(\.pendingTabImage)
        try #require(images.compactMap { $0 }.count == 2)
        let entry = try #require(Layout.decode(try w.file())?.projectRuns)
        for _ in 0..<2 {
            let session = try #require(try w.launch(remoteTerminals: false))
            #expect(tabs(session).count == 1)
            #expect(try Layout.decode(w.file())?.projectRuns == entry)
        }
        let session = try w.relaunch()
        #expect(Set(tabs(session).map(\.pendingTabImage)) == Set(images))
    }

    /// A file that Batty Beta wrote before it kept what is waited for, or whose entry is damaged.
    @Test func anImageIsKeptWhenTheFileDoesNotSayWhatIsWaitedFor() throws {
        let saved = [Self.waiting(Self.build, "a"), Self.waiting(Self.web, "b")]
        let w = try World(saved)
        defer { w.tearDown() }
        _ = try attachedWaiting(w, saved)
        // As that Batty Beta wrote it, in the run.
        var root = try #require(JSONSerialization.jsonObject(with: try w.file()) as? [String: Any])
        let waiting = try #require((root.removeValue(forKey: "pendingImages") as? [String: Any])?.values.first as? [String: Any])
        root["projectRuns"] = try #require(root["projectRuns"] as? [String: [String: Any]]).mapValues { $0.merging(["pendingImages": waiting]) { $1 } }
        let file = try JSONSerialization.data(withJSONObject: root)
        #expect(tabs(try w.relaunch(file)).map(\.pendingTabImage) == saved.map(\.image))
        var older = try #require(JSONSerialization.jsonObject(with: file) as? [String: Any])
        older["projectRuns"] = nil
        var images = try entry(file)
        images["pendingImages"] = 7
        var one = try entry(file)
        one["pendingImages"] = try #require(one["pendingImages"] as? [String: Any]).mapValues { _ in 7 }
        let files = [
            "older": try JSONSerialization.data(withJSONObject: older), "entry": try damaged(file, entry: 7),
            "all": try damaged(file, all: 7), "images": try damaged(file, entry: images), "each": try damaged(file, entry: one),
        ]
        for (why, data) in files {
            _ = try w.relaunch(data)
            for _ in 0..<2 {
                let session = try w.relaunch()
                #expect(tabs(session).map(\.pendingTabImage) == saved.map(\.image), "\(why)")
                tabs(session)[1].titleOverride = "renamed"
                let own = try w.update(session).project.layout.panes[0].tabs
                #expect(own.map(\.image) == saved.map(\.image), "\(why)")
            }
        }
        // One that the user took away doesn't come back.
        let session = try w.relaunch(file)
        tabs(session)[0].setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.7))
        #expect(tabs(try w.relaunch()).map(\.pendingTabImage) == [nil, saved[1].image])
    }

    /// Edited on another Mac while Batty is closed; then an Update, a relaunch and an Update.
    @Test(arguments: [true, false])
    func anUpdateTakesWhatAnotherMacChangedOverRelaunches(isLate: Bool) throws {
        let docs = ProjectTab(title: "docs", workingDirectory: "docs", startupCommand: "serve")
        let w = try World([Self.build, Self.web, docs])
        defer { w.tearDown() }
        _ = try w.attach()
        let file = try w.file()
        var changed = try w.stored()
        changed.name = "Elsewhere"
        changed.layout.root = .pane(.terminal(tabs: [Self.build, ProjectTab(title: "web", workingDirectory: "www", startupCommand: "yarn"), docs, ProjectTab(title: "new", startupCommand: "top")]))
        if isLate { try w.store.projectStore.delete(id: w.id) } else { try w.store.projectStore.upsert(changed) }
        _ = try w.relaunch(file)
        if isLate { try w.store.projectStore.upsert(changed) }
        for name in ["one", "two"] {
            let session = try w.relaunch()
            #expect(try w.changesNothing(session))
            tabs(session)[0].titleOverride = name
            let model = w.editor(session)
            try #require(model.openConflicts.isEmpty)
            #expect(model.save() != nil)
            let project = try w.stored(), saved = project.layout.panes[0].tabs
            #expect(project.name == "Elsewhere" && saved.map(\.title) == [name, "web", "docs", "new"])
            #expect(saved.map(\.workingDirectory) == [".", "www", "docs", "."] && saved.map(\.startupCommand) == ["make", "yarn", "serve", "top"])
        }
    }

    // MARK: - Update and Save as Project

    @Test func anUpdateRightAfterARelaunchChangesNothing() throws {
        let w = try World([Self.build, Self.web, ProjectTab(title: "docs", workingDirectory: "docs", startupCommand: "serve")])
        defer { w.tearDown() }
        let before = try { _ = try w.attach(); return try w.stored() }()
        for _ in 0..<2 {
            let session = try w.relaunch()
            #expect(tabs(session).allSatisfy { SessionTerminalHome.remoteFolder(of: $0) == nil }, "no Tab has connected")
            #expect(try w.changesNothing(session))
        }
        // A new name saves the name, and the Tab that isn't running stays.
        let session = try w.relaunch()
        session.title = "Renamed"
        let model = w.editor(session)
        #expect(model.openConflicts.isEmpty && model.save() != nil)
        #expect(try w.stored().name == "Renamed" && w.stored().layout.root == before.layout.root)
    }

    /// Without the run, and after a relaunch: a Tab of its own is still told from a saved one.
    @Test(arguments: [true, false])
    func aSessionOnWhatRunsStillGuardsItsUpdate(isRun: Bool) throws {
        let saved = ProjectTab(title: "tests", startupCommand: "make")
        let w = try World([ProjectTab(title: "web", startupCommand: "npm start"), saved])
        defer { w.tearDown() }
        var web = Fixtures.running("a")
        web.command = "npm start"
        guard case .opened(let first, _) = try w.store.attachSession(
            id: w.id, pin: "aa11", run: isRun ? w.run([web, Fixtures.running("x")]) : nil,
            terminals: [Self.info("t-a", "web"), Self.info("t-x", "added", labels: ["batty.create": "x"])], folders: [w.f.localRoot.path: .missing]) else { throw Unexpected() }
        #expect(tabs(first)[1].isAddedToRun)
        let session = try w.relaunch()
        #expect(session.showsWhatRuns && tabs(session)[1].isAddedToRun && (session.run != nil) == isRun)
        tabs(session)[1].titleOverride = "changed"
        let model = w.editor(session)
        #expect(model.openConflicts.contains(.layout), "the new name would go to the saved Tab")
        #expect(try w.stored().layout.panes[0].tabs[1] == saved)
    }

    /// Whatever became of the Project and its server, a relaunch changes neither
    /// what an Update saves nor what it asks.
    @Test(arguments: ["as it was", "moved server", "moved folder", "this Mac", "edited", "unpaired"], [true, false])
    func anUpdateIsTheSameBeforeAndAfterARelaunch(_ change: String, isRun: Bool) throws {
        let docs = ProjectTab(title: "docs", workingDirectory: "docs", startupCommand: "serve")
        for touches in [[], ["name"], ["close"], ["add"], ["look"], ["split"], ["name", "close", "look", "split"]] as [[String]] {
            let w = try World([Self.build, Self.web, docs])
            defer { w.tearDown() }
            let session = try w.attach(isRun: isRun)
            for touch in touches {
                switch touch {
                case "name": tabs(session)[0].titleOverride = "mine"
                case "close": w.store.closeTab(id: tabs(session)[1].id)
                case "add": session.tree.allPanes[0].addTab(workingDirectory: "/tmp")
                case "look": tabs(session)[0].setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.3))
                default: _ = session.tree.splitPane(id: session.tree.allPanes[0].id, direction: .vertical, tabs: [TabRuntime(workingDirectory: "/tmp")], isSessionSelected: false)
                }
            }
            var project = try w.stored()
            switch change {
            case "moved server": project.remote = ProjectRemote(serverKeyHash: "bb22", serverName: "joe", rootPath: "~/x")
            case "moved folder": project.remote?.rootPath = "~/elsewhere"
            case "this Mac": project.opensOn = .thisMac
            case "edited":
                project.name = "Elsewhere"
                project.layout.root = .pane(.terminal(tabs: [Self.build, docs, ProjectTab(title: "web", workingDirectory: "www", startupCommand: "yarn")]))
            case "unpaired": w.f.directory.replace(with: [])
            default: break
            }
            try w.store.projectStore.upsert(project)
            w.store.refreshRemoteHomes()
            let before = try w.update(session)
            for launch in 0..<2 {
                var after = try w.update(try w.relaunch())
                #expect(after.conflicts == before.conflicts, "\(touches) \(launch)")
                if after.conflicts.isEmpty {
                    #expect(after.project.layout.panes.flatMap(\.tabs).contains { $0.title == "docs" && $0.commandText == "serve" }, "\(touches) \(launch)")
                }
                // One whose folder can't be measured from the Project's new place keeps the
                // saved one until it has connected and says its own.
                after.project.layout.root = after.project.layout.root.mappingPanes { slot, pane in
                    var pane = pane
                    for index in pane.tabs.indices where pane.tabs[index].title == "web" && pane.tabs[index].workingDirectory == "src" {
                        pane.tabs[index].workingDirectory = before.project.layout.panes[slot].tabs[index].workingDirectory
                    }
                    return pane
                }
                #expect(!after.project.isDifferent(from: before.project), "\(touches) \(launch): \(before.project.layout) \(after.project.layout)")
            }
        }
    }

    @Test func saveAsProjectAfterARelaunchKeepsTheRun() throws {
        let w = try World()
        defer { w.tearDown() }
        let run = try w.attach().run
        let session = try w.relaunch()
        let model = ProjectEditorViewModel(store: w.store.projectStore, initialSelection: nil, folders: .allPresent(), backgrounds: w.store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: w.store)
        var draft = SaveSessionAsProject.draft(for: session, destination: .newProject, store: w.store)
        draft.name = "Copy"
        draft.rootPath = w.f.localRoot.path
        // No Tab has said its folder yet.
        draft.remote?.rootPath = "~/copy"
        model.requestNavigation(.newDraft(draft))
        #expect(model.save() != nil)
        #expect(w.store.projectStore.projects.contains { $0.name == "Copy" })
        #expect(session.projectID == w.id && session.run == run && session.showsWhatRuns)
        #expect(try w.relaunch().run == run)
    }

    // MARK: - Remote Terminals or the flag off

    /// Its Tabs aren't built then, and the file still has all of it.
    @Test(arguments: [true, false])
    func remoteTerminalsOffKeepsTheRunInTheFile(hasLocalTab: Bool) throws {
        let w = try World()
        defer { w.tearDown() }
        let first = try w.attach()
        w.store.closeTab(id: tabs(first)[1].id)
        if hasLocalTab { first.tree.allPanes[0].addTab(workingDirectory: "/tmp") }
        let entry = try #require(Layout.decode(try w.file())?.projectRuns)
        for _ in 0..<2 {
            #expect((try w.launch(remoteTerminals: false) != nil) == hasLocalTab)
            #expect(w.requests.isEmpty)
            #expect(try Layout.decode(w.file())?.projectRuns == entry)
        }
        let session = try w.relaunch()
        #expect(session.run == first.run && session.runClosed == ["t-b"] && session.runPlace == first.runPlace)
        #expect(tabs(session).contains { $0.runSlot == "a" })
    }

    /// A file from the Batty Beta before this one, whose Tabs alone say what they are.
    @Test func remoteTerminalsOffKeepsAnOlderFilesMarks() throws {
        let w = try World()
        defer { w.tearDown() }
        _ = try w.attach()
        var snapshot = try #require(Layout.decode(try w.file()))
        snapshot.projectRuns = nil
        #expect(try w.launch(snapshot.encoded(), remoteTerminals: false) == nil)
        let session = try w.relaunch()
        #expect(session.showsWhatRuns && session.run == nil && session.runClosed == nil)
    }

    /// Prod: the same bytes, Session, requests and Update as without the keys.
    @Test(arguments: [true, false], [true, false])
    func withTheFlagOffNothingOfARunIsReadOrWritten(remoteTerminals: Bool, isListed: Bool) throws {
        let w = try World()
        defer { w.tearDown() }
        let first = try w.attach()
        first.tree.allPanes[0].addTab(workingDirectory: "/tmp")
        w.store.closeTab(id: tabs(first)[1].id)
        // With a change that waits.
        let view = first.tree.splitPane(id: first.tree.allPanes[0].id, direction: .horizontal, kind: .logs, contentFactory: { _ in nil }, source: .server(RemoteServerRef(pin: "aa11", name: "server")), remoteViewsGateOpen: true, isSessionSelected: false)
        #expect(view != nil)
        w.store.takeArrangement(of: first)
        let marked = try w.file()
        #expect(["projectRuns", "unsent"].allSatisfy { String(decoding: marked, as: UTF8.self).contains($0) })
        var bare = try #require(Layout.decode(marked))
        bare.projectRuns = nil
        for (w0, window) in (bare.windowsWithRemote ?? []).enumerated() {
            for (s, session) in window.sessions.enumerated() {
                for pane in session.layout.panes {
                    bare.windowsWithRemote?[w0].sessions[s].layout.updatePane(id: pane.id) { pane in
                        for index in pane.tabs.indices { pane.tabs[index].remote?.runMember = nil }
                    }
                }
            }
        }
        let plain = try bare.encoded()
        #expect(!String(decoding: plain, as: UTF8.self).contains("runMember"))
        if !isListed { try w.store.projectStore.delete(id: w.id) }
        var written: [Data] = [], requests: [[RemoteTerminalRequest]] = [], drafts: [Project] = []
        for data in [marked, plain] {
            let session = try w.launch(data, remoteTerminals: remoteTerminals, projectRuns: false)
            #expect((session != nil) == isListed)
            #expect(w.store.windows.flatMap(\.sessions).allSatisfy { !$0.showsWhatRuns && $0.run == nil && $0.runPlace == nil })
            #expect(w.store.arrangementWatches.isEmpty)
            written.append(try w.file())
            requests.append(w.requests)
            if let session {
                #expect(session.remoteHome?.folder == (remoteTerminals ? RemoteProjectFixture.remoteRoot : nil))
                let model = w.editor(session)
                if let draft = model.draft { drafts.append(draft.makeProject()) }
                w.store.closeTab(id: tabs(session)[0].id)
                #expect(session.runClosed == [] && w.calls.calls.isEmpty)
            }
        }
        #expect(written[0] == written[1] && requests[0] == requests[1])
        #expect(requests[0] == (remoteTerminals ? [.restore(terminalID: "t-a", savedRole: .observer)] : []))
        #expect(!["projectRuns", "runMember", "closed", "unsent"].contains { String(decoding: written[0], as: UTF8.self).contains($0) })
        #expect(drafts.count == (isListed ? 2 : 0) && (drafts.count < 2 || !drafts[0].isDifferent(from: drafts[1])))
    }
}
