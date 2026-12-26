// RemoteProjectAttachTests.swift

@testable import BattyKit
import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import Testing

/// A Mac that attaches (#1133). It has the Project "Batty" saved, and "Site", which another Mac
/// started, not. Its Tabs have scripted channels.
@MainActor
private final class AttachWorld {
    nonisolated static let site = UUID(uuidString: "6F1C1D2A-6E43-4C49-9C1B-8F6A3C2E4B10")!
    static let siteTabs = [ProjectTab(title: "Web", startupCommand: "npm start"), ProjectTab(title: "Shell")]

    let open: ProjectRunOpenWorld
    var store: AppStateStore { open.store }
    var calls: RunCallProxy { open.calls }
    let pin: String
    var siteKey: ProjectRunKey { ProjectRunKey(projectID: Self.site, pin: pin) }
    var savedKey: ProjectRunKey { ProjectRunKey(projectID: open.id, pin: pin) }

    init(pin: String, projectRuns: Bool = true, calls: RunCallProxy) throws {
        self.pin = pin
        open = try ProjectRunOpenWorld(pin: pin, projectRuns: projectRuns, calls: calls)
        _ = store.projectStore.projects
    }

    convenience init(_ harness: EndToEndHarness) throws {
        try self.init(pin: harness.target.pin, calls: RunCallProxy { await harness.call($0) })
    }

    /// The Project as the Mac that starts it has it.
    static func siteProject(pin: String, tabs: [ProjectTab] = siteTabs) -> Project {
        Project(id: site, name: "Site", rootPath: "/Users/someone/private/site", color: .violet, symbol: .hammer, layout: ProjectLayout(root: .pane(.terminal(tabs: tabs))),
                runStartupCommandsOnOpen: true, customColorHex: "#123456", customSymbolName: "figure.walk.circle",
                remote: ProjectRemote(serverKeyHash: pin, serverName: "cameron", rootPath: "/usr"), opensOn: .remote)
    }

    /// Starts `project` as another copy of Batty does. By default with this Mac's own key, so that it may control the terminals.
    @discardableResult
    static func start(_ project: Project, on harness: EndToEndHarness, _ call: (@Sendable (GatewayCall) async -> Result<GatewayReply, GatewayCallError>)? = nil) async throws -> [String] {
        let opener = ProjectRunOpener(projectID: project.id, server: RemoteServerRef(pin: harness.target.pin, name: "cameron"),
                                      calls: RunCallProxy(call ?? { await harness.call($0) }), clock: PollClock()) { _ in }
        _ = await opener.look()
        guard case .running(let running) = await opener.start(try ProjectRunDefinition.make(project), of: project) else { throw CancellationError() }
        return running.run.slots.compactMap(\.terminal)
    }

    func file() -> Data? { try? Data(contentsOf: open.f.base.appendingPathComponent("projects.json")) }

    @discardableResult
    func attach(_ key: ProjectRunKey) async -> ProjectOpenOutcome? {
        var result: ProjectOpenOutcome?
        store.requestAttach(key) { result = $0 }
        await awaitTaskBounded(store.projectAttachTask)
        return result
    }

    func sessions(_ id: UUID = site) -> [SessionRuntime] { store.windows.flatMap(\.sessions).filter { $0.projectID == id } }

    /// Has the server say what runs, as the picker does.
    func list() async { _ = await store.runningProjects.ask(pin).value }

    /// What an attach may send. None of it starts a terminal or types.
    func onlyAsked(_ location: SourceLocation = #_sourceLocation) {
        let kinds = Set(calls.kinds)
        #expect(kinds.isSubset(of: ["run", "runs", "terminals", "device", "info", "runAddMembers"]), "\(kinds)", sourceLocation: location)
        #expect(open.armed == 0 && open.trusts.isEmpty, sourceLocation: location)
        #expect(open.f.requests.allSatisfy { if case .runMember = $0.1 { true } else { false } }, sourceLocation: location)
    }

    func editor() -> ProjectEditorViewModel {
        let model = ProjectEditorViewModel(store: store.projectStore, initialSelection: nil, folders: .allPresent(), backgrounds: store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: store)
        return model
    }

    func tearDown() { open.tearDown() }
}

/// Attach, with the real gateway and a real `BelfryServer` on 127.0.0.1 that counts what it types.
@MainActor
struct RemoteProjectAttachTests {
    private typealias World = AttachWorld
    private typealias Fixtures = RunningProjectFixtures

    private func withServer(permissions: DevicePermissions = .standard, _ body: (World, EndToEndHarness) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(permissions: permissions, runs: true)
        do {
            let w = try World(harness)
            defer { w.tearDown() }
            try await body(w, harness)
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] { session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs) }
    private func terminals(_ session: SessionRuntime) -> [String] { tabs(session).compactMap { $0.remote?.terminalID } }

    private func problem(_ outcome: ProjectOpenOutcome?, _ location: SourceLocation = #_sourceLocation) throws -> ProjectRunProblem {
        guard case .failure(ProjectOpenError.onServer(let problem))? = outcome else {
            Issue.record("expected a problem, got \(String(describing: outcome))", sourceLocation: location)
            throw CancellationError()
        }
        return problem
    }

    private func see(_ tab: TabRuntime, _ connection: RemoteConnectionState) {
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: tab.remote?.terminalID, connection: connection))
    }

    private func endAll(_ harness: EndToEndHarness) async {
        for terminal in await harness.provider.terminals() where terminal.state == .running {
            try? await harness.provider.terminate(terminal.id, by: .init(deviceName: "", keyHash: harness.gateway.pin.hex))
        }
    }

    // MARK: - Not saved on this Mac

    @Test func aRunningProjectThatIsNotSavedHereCanBeAttached() async throws {
        try await withServer { w, harness in
            let ids = try await World.start(World.siteProject(pin: w.pin), on: harness)
            let typed = harness.provider.typed
            await w.list()
            let opened = try #require(await w.attach(w.siteKey)).get()
            let session = opened.session
            #expect(opened.wasCreated && opened.attached && opened.note == nil)
            #expect(terminals(session) == ids && tabs(session).map(\.titleOverride) == ["Web", "Shell"])
            #expect(session.projectID == World.site && session.title == "Site" && session.projectSymbolName == "figure.walk.circle")
            #expect(session.sessionColor == ProjectAppearance.resolve(color: .blue, customHex: "#123456").color)
            #expect(session.themeOverride == nil && session.backgroundOverride == nil)
            #expect(session.run?.projectID == World.site && session.remoteHome?.folder == "/usr" && session.remoteHome?.localRoot == nil)
            #expect(harness.provider.typed == typed && w.calls.starts.isEmpty)
            #expect(await harness.provider.terminals().count == 2)
            w.onlyAsked()
            #expect(w.store.pendingProjectAttaches.isEmpty && w.open.openings.isEmpty)
        }
    }

    @Test func nothingIsStoredForAnUnsavedProject() async throws {
        try await withServer { w, harness in
            try await World.start(World.siteProject(pin: w.pin), on: harness)
            let (file, projects) = (w.file(), w.store.projectStore.projects)
            #expect(file != nil)
            let first = try #require(await w.attach(w.siteKey)).get()
            // To the front, too.
            #expect(try #require(await w.attach(w.siteKey)).get().session === first.session)
            try w.open.close(first.session)
            _ = try #require(await w.attach(w.siteKey)).get()
            #expect(w.file() == file && w.store.projectStore.projects == projects)
        }
    }

    @Test func editAndUpdateAreNotOffered() async throws {
        try await withServer { w, harness in
            try await World.start(World.siteProject(pin: w.pin), on: harness)
            let session = try #require(await w.attach(w.siteKey)).get().session
            let menu = SaveSessionAsProject.menuModel(store: w.store, session: session)
            #expect(menu.isEnabled && menu.updateTarget == nil)
            #expect(!SaveSessionAsProject.editProject(session: session, store: w.store) { _, _ in Issue.record("no Project to edit") })
            // An Update that was chosen all the same makes a new Project.
            let draft = SaveSessionAsProject.draft(for: session, destination: .update(World.site), store: w.store)
            #expect(draft.id != World.site)
        }
    }

    @Test func savingACopyLeavesTheSessionWithItsRun() async throws {
        try await withServer { w, harness in
            let ids = try await World.start(World.siteProject(pin: w.pin), on: harness)
            let session = try #require(await w.attach(w.siteKey)).get().session
            let (run, base) = (session.run, session.projectBase)
            let model = w.editor()
            var draft = SaveSessionAsProject.draft(for: session, destination: .newProject, store: w.store)
            #expect(draft.name == "Site" && draft.customSymbolName == "figure.walk.circle")
            draft.remote?.rootPath = "/usr"
            model.requestNavigation(.newDraft(draft))
            #expect(model.save() != nil)
            let copy = try #require(w.store.projectStore.projects.first { $0.name == "Site" })
            #expect(copy.id != World.site && w.store.projectStore.project(id: World.site) == nil)
            #expect(session.projectID == World.site && session.run == run && session.projectBase == base && terminals(session) == ids)
            // The other Mac's commands are in the copy, and nobody has allowed them.
            #expect(copy.startupCommands.map(\.command) == ["npm start"] && copy.approvedCommandsHash == nil && copy.approvedHereHash == nil)
            // The copy is a Project of its own, which doesn't run. Its commands are asked about.
            let typed = harness.provider.typed
            var asks = copy
            asks.runStartupCommandsOnOpen = true
            try w.store.projectStore.upsert(asks)
            w.store.requestOpenProject(id: copy.id)
            await awaitTaskBounded(w.store.projectOpenTask)
            #expect(w.open.trusts.map(\.projectID) == [copy.id] && w.open.trusts.first?.rows.map(\.command) == ["npm start"])
            #expect(w.calls.starts.isEmpty && harness.provider.typed == typed)
            w.store.cancelStartupTrust(requestID: try #require(w.open.trusts.first).id)
        }
    }

    /// It is an ordinary Session then, and becomes the new Project's.
    @Test func savingAfterItEndedGivesTheSessionToTheCopy() async throws {
        try await withServer { w, harness in
            try await World.start(World.siteProject(pin: w.pin), on: harness)
            let session = try #require(await w.attach(w.siteKey)).get().session
            for tab in tabs(session) { see(tab, .ended(exitCode: 0)) }
            var draft = SaveSessionAsProject.draft(for: session, destination: .newProject, store: w.store)
            draft.remote?.rootPath = "/usr"
            let model = w.editor()
            model.requestNavigation(.newDraft(draft))
            #expect(model.save() != nil)
            #expect(session.projectID == draft.id && session.run == nil && !session.showsWhatRuns)
        }
    }

    /// The other Mac shares it, and it comes through iCloud.
    @Test func aProjectThatArrivesLaterIsNotChangedByTheAttach() async throws {
        try await withServer { w, harness in
            let project = World.siteProject(pin: w.pin)
            try await World.start(project, on: harness)
            let session = try #require(await w.attach(w.siteKey)).get().session
            var arrived = project
            arrived.rootPath = ""
            // Has one more Tab by now, which doesn't run.
            arrived.layout.root = .pane(.terminal(tabs: World.siteTabs + [ProjectTab(title: "Later", startupCommand: "make")]))
            arrived.theme = ThemePair(dark: "Dracula", light: nil)
            try w.store.projectStore.upsert(arrived)
            let saved = try #require(w.store.projectStore.project(id: World.site))
            w.store.applyProjectSave(previous: nil, saved: saved, isDark: true, userInitiated: false)
            #expect(saved.approvedCommandsHash == nil && session.projectID == World.site && session.run != nil)
            #expect(SaveSessionAsProject.menuModel(store: w.store, session: session).updateTarget?.id == World.site)
            var draft = SaveSessionAsProject.draft(for: session, destination: .update(World.site), store: w.store)
            let conflicts = draft.rebase(onto: saved)
            #expect(conflicts.isEmpty && !draft.makeProject().isDifferent(from: ProjectDraft.normalized(saved)))
        }
    }

    /// As a sync brings it: no open Session is told. It has another name there and opens on that Mac, or on another server.
    @Test func aProjectThatArrivesAndOpensElsewhereIsNotChangedByTheAttach() async throws {
        for opensOnServer in [true, false] {
            try await withServer { w, harness in
                let saves = [ProjectTab(title: "Web", workingDirectory: "lib", startupCommand: "npm start"), ProjectTab(title: "Shell")]
                try await World.start(World.siteProject(pin: w.pin, tabs: saves), on: harness)
                let session = try #require(await w.attach(w.siteKey)).get().session
                // Its shells say where they are.
                for (tab, folder) in zip(tabs(session), ["/usr/lib", "/usr"]) { tab.workingDirectory = folder }
                var arrived = World.siteProject(pin: opensOnServer ? "bb22" : w.pin, tabs: saves)
                arrived.name = "Web site"
                arrived.color = .green
                arrived.customColorHex = nil
                arrived.theme = ThemePair(dark: "Dracula", light: nil)
                if opensOnServer { arrived.rootPath = "" } else { (arrived.remote, arrived.opensOn) = (nil, .thisMac) }
                try w.store.projectStore.upsert(arrived)
                let saved = try #require(w.store.projectStore.project(id: World.site))
                #expect(session.run != nil && session.remoteHome?.server.pin == w.pin)
                var draft = SaveSessionAsProject.draft(for: session, destination: .update(World.site), store: w.store)
                #expect(draft.rebase(onto: saved).isEmpty)
                #expect(!draft.makeProject().isDifferent(from: ProjectDraft.normalized(saved)), "\(draft.makeProject()) \(saved)")
                // One change of the user's is the only one, and every Tab keeps its folder.
                tabs(session)[1].titleOverride = "Mine"
                draft = SaveSessionAsProject.draft(for: session, destination: .update(World.site), store: w.store)
                #expect(draft.rebase(onto: saved).isEmpty)
                var changed = saved
                changed.layout.root = .pane(.terminal(tabs: [saves[0], ProjectTab(title: "Mine")]))
                #expect(!draft.makeProject().isDifferent(from: ProjectDraft.normalized(changed)), "\(draft.makeProject().layout)")
                // It is still the Session of what runs there.
                #expect(try #require(await w.attach(w.siteKey)).get().session === session)
            }
        }
    }

    /// Its Tabs on the server are closed, and only one on this Mac is left. Nothing of the running Project is lost.
    @Test func savingASessionWithoutARemoteTabGivesItToTheCopy() async throws {
        try await withServer { w, harness in
            let ids = try await World.start(World.siteProject(pin: w.pin), on: harness)
            let session = try #require(await w.attach(w.siteKey)).get().session
            let window = try w.open.f.window(of: session)
            let local = try #require(w.store.newLocalTab(in: window))
            for tab in tabs(session) where tab !== local { w.store.closeTab(id: tab.id) }
            #expect(tabs(session).map(\.id) == [local.id] && session.run != nil)
            var draft = SaveSessionAsProject.draft(for: session, destination: .newProject, store: w.store)
            draft.rootPath = NSHomeDirectory()
            let model = w.editor()
            model.requestNavigation(.newDraft(draft))
            #expect(model.save() != nil)
            #expect(session.projectID == draft.id && session.run == nil)
            #expect(terminals(try #require(await w.attach(w.siteKey)).get().session) == ids)
        }
    }

    @Test func aNewTabJoinsAnUnsavedProject() async throws {
        try await withServer { w, harness in
            try await World.start(World.siteProject(pin: w.pin), on: harness)
            let session = try #require(await w.attach(w.siteKey)).get().session
            let tab = try #require(w.store.newTabFollowingHome(in: try w.open.f.window(of: session)))
            let create = try #require(w.open.f.lastCreate)
            #expect(create.labels[ProjectRuns.runLabel] == session.run?.runID && create.labels["batty.project"] == World.site.uuidString.lowercased())
            #expect(create.tags == BelfryTerminalTags.project(named: "Site") && tab.runSlot != nil)
            guard case .success(.created(let made, _)) = await harness.call(.create(harness.target, CreateTerminalRequest(labels: create.labels, tags: create.tags, description: "Mine"))) else {
                Issue.record("expected the terminal")
                return
            }
            try w.open.close(session)
            let again = try #require(await w.attach(w.siteKey)).get()
            #expect(terminals(again.session).last == made.id)
        }
    }

    @Test func anUnsavedProjectComesBackAfterARelaunch() async throws {
        let harness = try await EndToEndHarness(runs: true)
        do {
            let w = try RunRestoreWorld(harness)
            defer { w.tearDown() }
            let ids = try await World.start(World.siteProject(pin: w.pin), on: harness)
            var result: ProjectOpenOutcome?
            let key = ProjectRunKey(projectID: World.site, pin: w.pin)
            w.store.requestAttach(key) { result = $0 }
            await awaitTaskBounded(w.store.projectAttachTask)
            let first = try #require(result).get().session
            let (run, base) = (first.run, first.projectBase?.text)
            let projects = w.store.projectStore.projects
            func back() throws -> SessionRuntime { try #require(w.store.windows.flatMap(\.sessions).first { $0.projectID == World.site }) }
            for _ in 0..<2 {
                try w.relaunch()
                await w.answer()
                let session = try back()
                #expect(session.id == first.id && session.title == "Site" && session.run == run && session.projectBase?.text == base)
                #expect(terminals(session) == ids && session.projectSymbolName == "figure.walk.circle" && session.remoteHome?.folder == "/usr")
                #expect(SaveSessionAsProject.menuModel(store: w.store, session: session).updateTarget == nil)
                // Attach leads to it.
                w.store.requestAttach(key) { result = $0 }
                await awaitTaskBounded(w.store.projectAttachTask)
                #expect(try #require(result).get().session === session)
            }
            // It ends while Batty isn't running.
            await endAll(harness)
            try w.relaunch()
            await w.answer()
            let old = try back()
            for tab in tabs(old) { see(tab, .ended(exitCode: 0)) }
            #expect(tabs(old)[0].remote?.stripText == "Ended on cameron (exit 0). This Project isn't running on cameron any more.")
            // Another Mac starts it again, and it is attached.
            try await World.start(World.siteProject(pin: w.pin), on: harness)
            w.store.requestAttach(key) { result = $0 }
            await awaitTaskBounded(w.store.projectAttachTask)
            let again = try #require(result).get()
            #expect(again.wasCreated && again.session !== old)
            #expect(tabs(old)[0].remote?.stripText == "Ended on cameron (exit 0). This Project was started again on cameron. Choose File \u{203A} Attach Project to see it.")
            #expect(w.store.projectStore.projects == projects && w.calls.starts.isEmpty && w.first.armed == 0)
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    // MARK: - Saved on this Mac

    @Test func attachShowsTheSavedLook() async throws {
        try await withServer { w, harness in
            var project = try w.open.stored()
            let ids = try await World.start(project, on: harness)
            try w.open.change {
                $0.name = "Mine"
                $0.color = .green
                $0.theme = ThemePair(dark: "Dracula", light: nil)
            }
            project = try w.open.stored()
            let session = try #require(await w.attach(w.savedKey)).get().session
            #expect(session.title == "Mine" && session.sessionColor == .green && session.themeOverride == project.theme && terminals(session) == ids)
            #expect(session.remoteOverride == nil)
            // Used, and nothing allowed.
            let stored = try w.open.stored()
            #expect(stored.lastOpenedAt != nil && stored.approvedCommandsHash == nil)
            w.onlyAsked()
        }
    }

    /// It opens on this Mac, or on another server.
    @Test func attachOnAServerThatIsNotTheProjectsOwn() async throws {
        try await withServer { w, harness in
            let ids = try await World.start(try w.open.stored(), on: harness)
            for opensHere in [true, false] {
                try w.open.change {
                    $0.rootPath = ""
                    $0.remote = opensHere ? nil : ProjectRemote(serverKeyHash: "bb22", serverName: "joe", rootPath: "~/other")
                    $0.opensOn = opensHere ? .thisMac : .remote
                }
                let project = try w.open.stored()
                let session = try #require(await w.attach(w.savedKey)).get().session
                #expect(terminals(session) == ids && session.remoteHome?.server.pin == w.pin && session.remoteHome?.folder == "/")
                #expect(session.remoteOverride?.serverKeyHash == w.pin)
                #expect(try #require(await w.attach(w.savedKey)).get().session === session)
                var stored = try w.open.stored()
                stored.lastOpenedAt = project.lastOpenedAt
                #expect(stored == project)
                try w.open.close(session)
            }
            w.onlyAsked()
        }
    }

    @Test func aProjectThatIsOpenComesToTheFront() async throws {
        try await withServer { w, harness in
            _ = await w.open.open(answer: .run(rememberApproval: false))
            let session = try #require(w.open.sessions.first), window = try w.open.f.window(of: session)
            window.setSelectedSession(id: try #require(window.sessions.first { $0 !== session }).id)
            let count = w.calls.calls.count
            var result: ProjectOpenOutcome?
            #expect(w.store.requestAttach(w.savedKey) { result = $0 } == nil)
            let opened = try #require(result).get()
            #expect(!opened.wasCreated && !opened.attached && opened.session === session && window.selectedSession === session)
            // Nobody was asked.
            #expect(w.calls.calls.count == count)
        }
    }

    /// The menus' items: this Mac's look for a saved Project, and which one is open.
    @Test func theMenuKnowsWhatIsOpenHere() async throws {
        try await withServer { w, harness in
            try await World.start(World.siteProject(pin: w.pin), on: harness)
            try await World.start(try w.open.stored(), on: harness)
            try w.open.change {
                $0.name = "Mine"
                $0.symbol = .hammer
            }
            await w.list()
            #expect(w.store.runningProjectItems().map(\.name) == ["Mine", "Site"])
            #expect(w.store.runningProjectItems().map(\.systemImage) == [ProjectSymbol.hammer.systemName, "figure.walk.circle"])
            #expect(w.store.runningProjectItems().allSatisfy { !$0.isOpen && $0.server == "cameron" })
            // Open on this Mac or on another server is another Session.
            let session = try #require(await w.attach(w.siteKey)).get().session
            #expect(w.store.runningProjectItems().map(\.isOpen) == [false, true])
            #expect(w.store.runningProjectName(of: session) == "Site")
            let count = w.calls.calls.count
            // One that only shows what is over isn't.
            for tab in tabs(session) { see(tab, .ended(exitCode: 0)) }
            #expect(w.store.runningProjectItems().map(\.isOpen) == [false, false] && w.calls.calls.count == count)
        }
    }

    // MARK: - Nothing is started

    /// Every answer after which nothing can be shown, for a saved Project whose commands are allowed.
    @Test func attachNeverStartsAProjectThatEnded() async throws {
        let notFound = GatewayCallError.runRefused(RunRefusal(error: "", code: BelfryErrorCode.notFound))
        func run(_ state: RunState) -> Result<GatewayReply, GatewayCallError> { .success(.run(Fixtures.run([Fixtures.running("a")], state: state))) }
        let isOver = "isn't running on cameron any more."
        let answers: [(Result<GatewayReply, GatewayCallError>, String)] = [
            (.failure(notFound), isOver), (run(.ended), isOver), (run(.lost), isOver),
            (.failure(.belfry(.http(status: 404, message: "not found"))), isOver),
            (run(.ending), "cameron is still ending this Project."),
            (run(.unknown("paused")), "This version of Batty doesn't understand"),
            (.failure(.helperTooOld), "Batty's background helper is from another version."),
            (.failure(RunCallProxy.lost), "Can't reach cameron."),
        ]
        for (answer, text) in answers {
            for isSaved in [true, false] {
                let box = RunCallHook()
                let w = try World(pin: "aa11", calls: RunCallProxy { call in
                    if let scripted = await box.body?(call) { return scripted }
                    return .failure(RunCallProxy.lost)
                })
                defer { w.tearDown() }
                try w.open.approve()
                let key = isSaved ? w.savedKey : w.siteKey
                box.body = { call in
                    switch call {
                    case .run:
                        guard case .success(.run(var status)) = answer else { return answer }
                        status.projectId = key.projectID.uuidString.lowercased()
                        return .success(.run(status))
                    case .terminals: return .success(.terminals([]))
                    default: return nil
                    }
                }
                let shown = try problem(await w.attach(key))
                #expect(shown.title.contains(text) && !shown.text.isEmpty, "\(shown)")
                if text == isOver {
                    #expect(shown.title.hasPrefix(isSaved ? "\u{201C}Batty\u{201D}" : "\u{201C}Unnamed Project\u{201D}") && shown.step == .none)
                    #expect(shown.text == (isSaved ? "Nothing was started. Open the Project to start it." : "Nothing was started. Start it on a Mac that has this Project."))
                }
                w.onlyAsked()
                #expect(w.sessions(key.projectID).isEmpty && w.store.pendingProjectAttaches.isEmpty)
            }
        }
    }

    /// The list is older than the end.
    @Test func aProjectThatEndedSinceTheListLosesItsRow() async throws {
        try await withServer { w, harness in
            try await World.start(World.siteProject(pin: w.pin), on: harness)
            await w.list()
            #expect(w.store.runningProjects.server(w.pin)?.rows.map(\.id) == [w.siteKey])
            await endAll(harness)
            let typed = harness.provider.typed
            let shown = try problem(await w.attach(w.siteKey))
            #expect(shown.message == "\u{201C}Site\u{201D} isn't running on cameron any more. Nothing was started. Start it on a Mac that has this Project.")
            #expect(w.store.runningProjects.server(w.pin)?.rows.isEmpty == true && harness.provider.typed == typed)
            #expect(await harness.provider.terminals().allSatisfy { $0.state != .running })
            w.onlyAsked()
        }
    }

    /// The server lost its run, or an older Batty started them. Adopting is a start for the server, so attach leaves it to an Open.
    @Test func terminalsWithoutARunAreOnlyShown() async throws {
        try await withServer { w, harness in
            for key in [w.savedKey, w.siteKey] {
                let id = "old-\(key.projectID == World.site)"
                harness.provider.add(id, creator: harness.creator, replay: Data(), outputOffset: 0, labels: ["batty.project": key.projectID.uuidString.lowercased(), "batty.slot": "0.0"])
                let opened = try #require(await w.attach(key)).get()
                #expect(opened.attached && terminals(opened.session) == [id] && opened.session.run == nil && opened.session.showsWhatRuns)
            }
            w.onlyAsked()
            #expect(harness.provider.typed.isEmpty)
        }
    }

    // MARK: - More than one at once

    @Test func attachAndOpenAtOnceMakeOneSession() async throws {
        for opensFirst in [true, false] {
            try await withServer { w, harness in
                if !opensFirst { try await World.start(try w.open.stored(), on: harness) }
                try w.open.approve()
                var results: [ProjectOpenOutcome] = []
                @MainActor func open() { w.store.requestOpenProject(id: w.open.id, completion: { results.append($0) }) }
                @MainActor func attach() { w.store.requestAttach(w.savedKey) { results.append($0) } }
                if opensFirst { open() }
                // Before anything was awaited, so both are on their way.
                attach()
                if !opensFirst { open() }
                await awaitTaskBounded(w.store.projectOpenTask)
                await awaitTaskBounded(w.store.projectAttachTask)
                await awaitTaskBounded(w.store.projectOpenTask)
                // An attach that was faster than the start says that nothing runs.
                let sessions = results.compactMap { try? $0.get().session }
                #expect(results.count == 2 && !sessions.isEmpty && sessions.allSatisfy { $0 === sessions[0] })
                #expect(w.open.sessions.count == 1 && harness.provider.typed == ProjectRunOpenWorld.typed)
                #expect(w.calls.starts.count == (opensFirst ? 1 : 0) && w.store.projectRunTurns.waitingCount == 0)
            }
        }
    }

    /// The start is on its way, so the attach waits and shows what it made.
    @Test func attachWaitsForAStart() async throws {
        let harness = try await EndToEndHarness(runs: true)
        do {
            let reached = AsyncMailbox<Void>(), go = AsyncMailbox<Void>()
            let w = try World(pin: harness.target.pin, calls: RunCallProxy { call in
                if case .runStart = call {
                    reached.put(())
                    _ = await go.next()
                }
                return await harness.call(call)
            })
            defer { w.tearDown() }
            try w.open.approve()
            var opened: ProjectOpenOutcome?, attached: ProjectOpenOutcome?, cancelled: ProjectOpenOutcome?
            w.store.requestOpenProject(id: w.open.id, completion: { opened = $0 })
            _ = await reached.next()
            let asked = w.calls.calls.count
            w.store.requestAttach(w.savedKey) { cancelled = $0 }
            let first = w.store.projectAttachTask
            await awaitTaskBounded(Task {})
            w.store.cancelProjectAttach(id: try #require(w.store.pendingProjectAttaches.keys.first))
            await awaitTaskBounded(first)
            #expect(throws: ProjectOpenError.cancelled) { _ = try #require(cancelled).get() }
            w.store.requestAttach(w.savedKey) { attached = $0 }
            await awaitTaskBounded(Task {})
            // It asks nothing while the open has its turn.
            #expect(w.calls.calls.count == asked && attached == nil)
            go.put(())
            await awaitTaskBounded(w.store.projectOpenTask)
            await awaitTaskBounded(w.store.projectAttachTask)
            let session = try #require(opened).get().session
            #expect(try #require(attached).get().session === session && w.open.sessions.count == 1)
            #expect(w.calls.starts.count == 1 && harness.provider.typed == ProjectRunOpenWorld.typed)
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    /// The question about commands is up. What it allows isn't used by the attach.
    @Test func attachBesideTheQuestionAboutCommandsStartsNothing() async throws {
        try await withServer { w, harness in
            #expect(await w.open.open() == nil && w.open.trusts.count == 1)
            let shown = try problem(await w.attach(w.savedKey))
            #expect(shown.title == "\u{201C}Batty\u{201D} isn't running on cameron any more.")
            #expect(w.open.trusts.count == 1 && w.calls.starts.isEmpty && harness.provider.typed.isEmpty)
        }
    }

    @Test func twoAttachesAtOnce() async throws {
        try await withServer { w, harness in
            try await World.start(World.siteProject(pin: w.pin), on: harness)
            try await World.start(try w.open.stored(), on: harness)
            var results: [ProjectOpenOutcome] = []
            let first = w.store.requestAttach(w.siteKey) { results.append($0) }
            let one = w.store.projectAttachTask
            // A second click.
            #expect(w.store.requestAttach(w.siteKey) { results.append($0) } == first && first != nil)
            // Another Project meanwhile.
            w.store.requestAttach(w.savedKey) { results.append($0) }
            await awaitTaskBounded(one)
            await awaitTaskBounded(w.store.projectAttachTask)
            #expect(results.count == 3 && results.allSatisfy { (try? $0.get().wasCreated) == true })
            #expect(w.sessions().count == 1 && w.open.sessions.count == 1)
            w.onlyAsked()
        }
    }

    // MARK: - What the server allows, and when it doesn't answer

    @Test func aWatchedTerminalStaysWithTheOtherMac() async throws {
        try await withServer { w, harness in
            let mac = try harness.otherMac()
            let ids = try await World.start(World.siteProject(pin: w.pin), on: harness) { await mac.call($0) }
            let opened = try #require(await w.attach(w.siteKey)).get()
            #expect(terminals(opened.session) == ids)
            #expect(opened.note?.message == "cameron doesn't let this Mac control another Mac's terminals. You can change that in Belfry on cameron, under Devices.")
            // `.runMember` is the one request that never takes control from somebody (`RunMemberControl`).
            w.onlyAsked()
        }
    }

    @Test func noPermissionSaysWhatToAllow() async throws {
        try await withServer(permissions: [.controlOwn]) { w, harness in
            let mac = try harness.otherMac()
            try await World.start(World.siteProject(pin: w.pin), on: harness) { await mac.call($0) }
            await w.list()
            let shown = try problem(await w.attach(w.siteKey))
            #expect(shown.message == "\u{201C}Site\u{201D} is running on cameron, but cameron doesn't let this Mac see its terminals. Nothing was opened or started. You can change that in Belfry on cameron, under Devices.")
            // It still runs.
            #expect(w.sessions().isEmpty && w.store.runningProjects.server(w.pin)?.rows.count == 1)
            w.onlyAsked()
        }
    }

    @Test func anUnreachableServerOpensNothing() async throws {
        let w = try World(pin: "aa11", calls: RunCallProxy { _ in .failure(RunCallProxy.lost) })
        defer { w.tearDown() }
        var shown: [ProjectRunProblem] = [], errors = 0
        // Try Again asks again, and nothing else.
        ProjectOpenPresenter.attach(w.siteKey, in: w.store, showProblem: { problem, answer in
            shown.append(problem)
            answer(shown.count == 1 ? .tryAgain : .close)
        }, showError: { _ in errors += 1 })
        await awaitTaskBounded(w.store.projectAttachTask)
        await awaitTaskBounded(w.store.projectAttachTask)
        #expect(shown.map(\.message) == Array(repeating: "Can't reach cameron. Nothing was opened or started.", count: 2) && shown[0].step == .tryAgain)
        #expect(w.calls.kinds == ["run", "run"] && w.sessions().isEmpty && errors == 0)
    }

    @Test func aSecondClickShowsNoSecondProblem() async throws {
        let w = try World(pin: "aa11", calls: RunCallProxy { _ in .failure(RunCallProxy.lost) })
        defer { w.tearDown() }
        var shown = 0
        for _ in 0..<2 { ProjectOpenPresenter.attach(w.siteKey, in: w.store, showProblem: { _, _ in shown += 1 }, showError: { _ in shown += 1 }) }
        await awaitTaskBounded(w.store.projectAttachTask)
        #expect(shown == 1 && w.calls.kinds == ["run"])
    }

    @Test func aServerThatNeedsASignInGetsItFirst() async throws {
        let signIn = GatewaySignInNeeded(account: FakeOIDCServer.account, serverName: "cameron", recent: true, appUnavailable: false)
        let info = Fixtures.info("t-a", description: "Web")
        let hook = RunCallHook()
        let w = try World(pin: "aa11", calls: RunCallProxy { await hook.body?($0) ?? .failure(.signInRequired(signIn)) })
        defer { w.tearDown() }
        let kit = SignInKit()
        w.store.accountSignIn = kit.store
        // Nobody knew.
        let first = try problem(await w.attach(w.siteKey))
        #expect(first.step == .signIn && kit.presenter.urls.isEmpty)
        hook.body = { call in
            switch call {
            case .info: return .success(.info(ServerInfo(name: "cameron", serverVersion: "1", keyHash: "aa11", account: FakeOIDCServer.account, platform: EndToEndHarness.platform, capabilities: [])))
            case .run: return .success(.run(Fixtures.run([Fixtures.running("a", "Web")])))
            case .terminals: return .success(.terminals([info]))
            default: return nil
            }
        }
        // The user closes the page.
        kit.presenter.cancels = true
        await #expect(throws: ProjectOpenError.cancelled) { _ = try #require(await w.attach(w.siteKey)).get() }
        #expect(kit.presenter.urls.count == 1 && w.sessions().isEmpty)
        kit.presenter.cancels = false
        let opened = try #require(await w.attach(w.siteKey)).get()
        #expect(terminals(opened.session) == ["t-a"])
        #expect(kit.presenter.urls.count == 2)
        w.onlyAsked()
    }

    @Test func cancelWhileAskingOpensNothing() async throws {
        let asked = AsyncMailbox<Void>(), go = AsyncMailbox<Void>()
        let run = Fixtures.run([Fixtures.running("a")])
        let w = try World(pin: "aa11", calls: RunCallProxy { _ in
            asked.put(())
            _ = await go.next()
            return .success(.run(run))
        })
        defer { w.tearDown() }
        var results: [ProjectOpenOutcome] = []
        let id = try #require(w.store.requestAttach(w.siteKey) { results.append($0) })
        let task = w.store.projectAttachTask
        _ = await asked.next()
        #expect(w.open.openings.isEmpty)
        #expect(await w.open.clock.waitForSleepers(1))
        #expect(await w.open.clock.advance(by: .seconds(1)) == 1)
        await awaitTaskBounded(w.store.pendingProjectAttaches[id]?.openingSheet)
        let sheet = try #require(w.open.openings.first)
        #expect(sheet.id == id && sheet.title == "Opening \u{201C}Unnamed Project\u{201D} on cameron\u{2026}")
        w.store.cancelProjectOpening(requestID: sheet.id)
        #expect(throws: ProjectOpenError.cancelled) { _ = try #require(results.first).get() }
        go.put(())
        await awaitTaskBounded(task)
        #expect(results.count == 1 && w.open.openings.isEmpty && w.sessions().isEmpty && w.store.pendingProjectAttaches.isEmpty)
    }

    @Test func aServerUnpairedMeanwhileOpensNothing() async throws {
        let hook = RunCallHook()
        let w = try World(pin: "aa11", calls: RunCallProxy { await hook.body?($0) ?? .failure(RunCallProxy.lost) })
        defer { w.tearDown() }
        hook.body = { [unowned w] call in
            switch call {
            case .run: return .success(.run(Fixtures.run([Fixtures.running("a")])))
            case .terminals:
                w.store.remoteServerDirectory.replace(with: [])
                return .success(.terminals([Fixtures.info("t-a")]))
            default: return nil
            }
        }
        let shown = try problem(await w.attach(w.siteKey))
        let text = "Nothing was opened or started. You can pair them again in Settings, under Remote Terminals."
        #expect(shown.step == .none && shown.message == "This Mac isn't paired with cameron. \(text)")
        // Not asked at all now. The saved Project names its own server, which can be another one.
        let count = w.calls.calls.count
        #expect(try problem(await w.attach(w.savedKey)).message == shown.message)
        try w.open.change { $0.remote = ProjectRemote(serverKeyHash: "bb22", serverName: "joe", rootPath: "~") }
        #expect(try !problem(await w.attach(w.savedKey)).message.contains("joe"))
        #expect(w.calls.calls.count == count && w.sessions().isEmpty)
        w.open.f.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        guard case .failure(ProjectOpenError.remoteOff)? = await w.attach(w.siteKey) else {
            Issue.record("Remote Terminals is off")
            return
        }
    }

    @Test func withTheFlagOffNothingIsAttached() async throws {
        let w = try World(pin: "aa11", projectRuns: false, calls: RunCallProxy { _ in .failure(RunCallProxy.lost) })
        defer { w.tearDown() }
        // An end that shows nothing.
        for key in [w.siteKey, w.savedKey] { await #expect(throws: ProjectOpenError.cancelled) { _ = try #require(await w.attach(key)).get() } }
        ProjectOpenPresenter.attach(w.siteKey, in: w.store, showProblem: { _, _ in Issue.record("an alert") }, showError: { _ in Issue.record("an alert") })
        #expect(w.store.pendingProjectAttaches.isEmpty)
        #expect(w.calls.calls.isEmpty && w.sessions().isEmpty && w.open.sessions.isEmpty)
    }
}
