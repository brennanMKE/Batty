// ProjectEditorRearrangedRunTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import Testing

/// Update Project from a Session that was attached to a running Project (#1134): what was rearranged
/// before the attach is in what the Session opened with, so it is asked about and never left out
/// without a word.
@MainActor
struct ProjectEditorRearrangedRunTests {
    private typealias Fixtures = RunningProjectFixtures

    private nonisolated static let folder = "/Users/someone/Developer/Batty"

    /// "build" and "web" in one Pane, "docs" and a Process Status Pane beside it. The Tabs' slots are
    /// `slots`, in this order.
    @MainActor
    private final class World {
        let f: RemoteProjectFixture
        let start: ProjectRunStart
        let slots: [String]
        var relaunched: AppStateStore?
        var store: AppStateStore { relaunched ?? f.store }
        var id: UUID { f.project.id }

        init(runsCommands: Bool = true) throws {
            var web = ProjectTab(title: "web", workingDirectory: "src", startupCommand: "npm start")
            web.background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4)
            f = try RemoteProjectFixture(plainSession: true, remoteViews: true, projectRuns: true, panes: [
                .terminal(tabs: [ProjectTab(title: "build", startupCommand: "make"), web]),
                .terminal(tabs: [ProjectTab(title: "docs", workingDirectory: "docs")]), ProjectPane(kind: .processStatus),
            ])
            var project = try #require(f.store.projectStore.project(id: f.project.id))
            project.runStartupCommandsOnOpen = runsCommands
            try f.store.projectStore.upsert(project)
            start = ProjectRunStart(definition: try ProjectRunDefinition.make(project.opening(on: f.remote)), layout: project.layout)
            slots = start.definition.project.tabs.map(\.id)
        }

        func stored() throws -> Project { try #require(store.projectStore.project(id: id)) }

        /// Attaches to the run after `change` was made to its arrangement in `revision` writes.
        func attach(revision: UInt64 = 2, commands: Bool = true, names: [String: String] = [:], extra: [String] = [], unsaved: Project? = nil, _ change: (inout RunArrangement) -> Void = { _ in }) throws -> SessionRuntime {
            var arrangement = RunArrangement.initial(for: start.definition, layout: start.layout)
            change(&arrangement)
            var run = Fixtures.run(start.definition.project.tabs.map { tab in
                RunSlot(slot: tab.id, terminal: "t-\(tab.id)", state: .running, title: tab.title, command: commands ? tab.command : nil,
                        folder: RemoteProjectFixture.remoteRoot + (tab.folder.map { "/" + $0 } ?? ""))
            } + extra.map { Fixtures.running($0) })
            run.snapshot.folder = RemoteProjectFixture.remoteRoot
            (run.arrangement, run.arrangementRevision) = (arrangement.encoded(), revision)
            let infos = start.definition.project.tabs.map { tab in
                TerminalInfo(id: "t-\(tab.id)", title: "zsh", workingDirectory: folder + (tab.folder.map { "/" + $0 } ?? ""), createdAt: .distantPast, columns: 80, rows: 24,
                             description: names[tab.id] ?? tab.title)
            } + extra.map { TerminalInfo(id: "t-\($0)", title: "zsh", workingDirectory: folder, createdAt: .distantPast, columns: 80, rows: 24, description: $0) }
            guard case .opened(let session, _) = try store.attachSession(
                id: id, unsaved: unsaved, pin: "aa11", run: run, terminals: infos, folders: [f.localRoot.path: .missing], onServer: f.remote) else { throw CancellationError() }
            return session
        }

        /// "docs" goes above the first Pane, and the view below.
        func swapped(_ arrangement: inout RunArrangement) {
            guard case .split(var split) = arrangement.root else { return }
            split.children.swapAt(0, 1)
            arrangement.root = .split(split)
        }

        func editor(_ session: SessionRuntime) -> ProjectEditorViewModel {
            let model = ProjectEditorViewModel(store: store.projectStore, initialSelection: nil, folders: .allPresent(), backgrounds: store.projectBackgrounds)
            ProjectEditorWindowController.connectSaves(of: model, to: store)
            model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(id), store: store)))
            return model
        }

        func relaunch(projectRuns: Bool = true) throws -> SessionRuntime {
            let data = try HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }.encoded()
            guard case .loaded(let snapshot, losses: 0) = HostLayoutSnapshot.load(data) else { throw CancellationError() }
            let next = AppStateStore(
                nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: .unhurried(), preferences: f.defaults,
                projectsFileURL: f.base.appendingPathComponent("projects.json"),
                featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: true, projectRuns: projectRuns), layoutSnapshot: snapshot,
                remoteRestoreSpec: { RemoteTabSpec(server: $0, request: $1, channel: FakeRemoteChannel(), clock: TestClock()) }, remoteViewData: f.data)
            next.isBattyActiveProvider = { false }
            next.arrangementClock = TestClock()
            next.remoteServerDirectory = f.directory
            next.refreshRemoteHomes()
            relaunched = next
            return try #require(next.windows.flatMap(\.sessions).first { $0.projectID == id })
        }

        func tearDown() {
            for store in [f.store, relaunched].compactMap(\.self) {
                for window in store.windows { window.tearDownAllPaneContent() }
            }
            f.tearDown()
        }
    }

    private static func names(_ project: Project?) -> [[String?]] { project?.layout.panes.map { $0.tabs.map(\.title) } ?? [] }

    private func ask(_ model: ProjectEditorViewModel) throws -> ProjectEditorConflict {
        #expect(model.save() == nil)
        return try #require(model.pendingConflict)
    }

    @Test func movesFromBeforeAnAttachAreAskedAbout() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach(w.swapped)
        #expect(session.baseIsRearranged)
        // Also after a relaunch.
        for session in [session, try w.relaunch()] {
            let before = try w.stored(), model = w.editor(session)
            #expect(model.notice == .rearranged && Self.names(model.draft?.makeProject()) == [["docs"], ["build", "web"], []])
            #expect(ProjectEditorViewModel.message(for: try #require(model.notice)) == "This Project\u{2019}s Panes or Tabs were changed while it was running. Saving asks which layout to keep.")
            let conflict = try ask(model)
            #expect(conflict.source == .rearranged && conflict.groups == [.layout])
            #expect(ProjectEditorViewModel.title(for: conflict) == "\u{201C}Batty\u{201D} has a different layout than this Session")
            #expect(ProjectEditorViewModel.message(for: conflict) == "The Panes or Tabs were changed while the Project was running, here or on another Mac.")
            #expect(try w.stored().layout == before.layout)
        }
    }

    enum Moved: CaseIterable { case addedTab, removedView, renamed, alikeButForTheFolder }

    @Test(arguments: Moved.allCases)
    func eachKindOfChangeIsAskedAbout(_ moved: Moved) throws {
        let w = try World()
        defer { w.tearDown() }
        let (build, web, docs) = (w.slots[0], w.slots[1], w.slots[2])
        let status = RunArrangement.Node.view(.init(kind: "process-status", object: ["kind": .string("process-status")]))
        if moved == .alikeButForTheFolder {
            // The saved Tabs have no names.
            var project = try w.stored()
            project.layout = project.layout.withoutNames
            try w.store.projectStore.upsert(project)
        }
        let session = switch moved {
        case .addedTab: try w.attach(extra: ["x"]) { $0.root = Fixtures.split(.horizontal, [Fixtures.terminals(build, web, "x"), Fixtures.terminals(docs), status]) }
        case .removedView: try w.attach { $0.root = Fixtures.split(.horizontal, [Fixtures.terminals(build, web), Fixtures.terminals(docs)]) }
        case .renamed: try w.attach(names: [web: "server"])
        case .alikeButForTheFolder: try w.attach(names: [build: "", web: "", docs: ""]) { $0.root = Fixtures.split(.horizontal, [Fixtures.terminals(web, build), Fixtures.terminals(docs), status]) }
        }
        #expect(try ask(w.editor(session)).source == .rearranged)
    }

    @Test func keepMineSavesTheRunsLayout() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach(extra: ["x"]) { $0.root = Fixtures.split(.horizontal, [Fixtures.terminals(w.slots[2], "x"), Fixtures.terminals(w.slots[0], w.slots[1])], [0.3, 0.7]) }
        let model = w.editor(session), question = try ask(model)
        #expect(ProjectEditorViewModel.message(for: question).contains("Keep Mine removes 1 Pane (Process Status) from the saved Project."))
        model.resolveConflict(.keepMine, for: question)
        #expect(model.pendingConflict == nil)
        #expect(Self.names(try w.stored()) == [["docs", "x"], ["build", "web"]])
        #expect(abs((try w.stored().layout.splitFractions?.first?.first ?? 0) - 0.3) < 0.02)
    }

    enum Commands: CaseIterable { case known, startedWithout, notNamed }

    @Test(arguments: Commands.allCases)
    func keepMineKeepsCommandsAndBackgrounds(_ commands: Commands) throws {
        let w = try World(runsCommands: commands != .startedWithout)
        defer { w.tearDown() }
        let session = try w.attach(commands: commands == .known, w.swapped), before = try w.stored()
        let model = w.editor(session), question = try ask(model)
        #expect(question.lostCommands.isEmpty && question.layoutLoss.isEmpty)
        model.resolveConflict(.keepMine, for: question)
        let (old, new) = (before.layout.panes, try w.stored().layout.panes)
        #expect(new.map(\.tabs) == [old[1].tabs, old[0].tabs, []] && new[1].tabs[1].background?.terminalOpacity == 0.4)
        #expect(!session.baseIsRearranged && w.editor(session).openConflicts.isEmpty)
        #expect(try #require(w.editor(session).save()).layout.isSameDefinition(as: w.stored().layout))
    }

    /// Nothing says which saved Tab one with a new name is.
    @Test func keepMineNamesTheCommandsItWouldRemove() throws {
        let w = try World()
        defer { w.tearDown() }
        let question = try ask(w.editor(try w.attach(commands: false, names: [w.slots[0]: "server"], w.swapped)))
        #expect(question.lostCommands == ["make"])
        #expect(ProjectEditorViewModel.message(for: question).contains("Keep Mine removes these startup commands"))
    }

    @Test func theirsKeepsTheSavedOne() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach(w.swapped), before = try w.stored()
        session.colorIndex = SessionColor.pink.rawValue
        let model = w.editor(session)
        model.resolveConflict(.useSaved, for: try ask(model))
        #expect(session.baseIsRearranged, "nothing is saved yet")
        // The rest of the Session is saved with it.
        #expect(try #require(model.save()).color == .pink)
        #expect(try w.stored().layout.isSameDefinition(as: before.layout) && !session.baseIsRearranged)
        #expect(w.editor(session).openConflicts.isEmpty, "that was the answer")
    }

    enum Unchanged: CaseIterable { case firstRevision, sameLayout, savedChanged, started }

    @Test(arguments: Unchanged.allCases)
    func anUnchangedRunAsksNothing(_ unchanged: Unchanged) throws {
        let w = try World()
        defer { w.tearDown() }
        if unchanged == .savedChanged {
            // Edited on another Mac while it ran. Nobody rearranged what runs.
            var project = try w.stored()
            project.layout.root = .split(direction: .vertical, children: project.layout.panes.reversed().map(ProjectLayoutNode.pane))
            try w.store.projectStore.upsert(project)
        }
        let session = try w.attach(revision: unchanged == .sameLayout ? 5 : 1)
        let before = try w.stored(), model = w.editor(session)
        #expect(!session.baseIsRearranged && model.openConflicts.isEmpty && model.notice != .rearranged)
        #expect(try #require(model.save()).layout.isSameDefinition(as: before.layout))
        // What the user does now is saved as before.
        session.tree.allPanes[0].tabs[0].titleOverride = "mine"
        if unchanged != .savedChanged { #expect(try #require(w.editor(session).save()).layout.panes[0].tabs[0].title == "mine") }
    }

    /// The other Mac hasn't written its place yet, or never does.
    @Test func aTabWithoutAPlaceIsAskedAbout() throws {
        let w = try World()
        defer { w.tearDown() }
        let model = w.editor(try w.attach(revision: 1, extra: ["x"])), question = try ask(model)
        #expect(question.source == .rearranged)
        model.resolveConflict(.keepMine, for: question)
        #expect(Self.names(try w.stored()) == [["build", "web", "x"], ["docs"], []])
    }

    /// A Mac without the Project gets it from iCloud while the Session is open.
    @Test(arguments: [1, 2])
    func aProjectThatArrivesAfterTheAttachIsAskedAbout(_ revision: UInt64) throws {
        let w = try World()
        defer { w.tearDown() }
        let project = try w.stored()
        try w.store.projectStore.delete(id: w.id)
        let session = try w.attach(revision: revision, unsaved: project) { if revision > 1 { w.swapped(&$0) } }
        try w.store.projectStore.upsert(project)
        let model = w.editor(session)
        #expect(model.openConflicts == (revision > 1 ? [.layout] : []))
        #expect((model.notice == .rearranged) == (revision > 1))
    }

    /// Nothing says how the terminals of an older Batty were arranged, so the first write is a change.
    @Test func theFirstWriteOfAnAdoptedRunCounts() throws {
        let w = try World()
        defer { w.tearDown() }
        #expect(try w.attach(revision: 1) { ($0.saved, _) = ([:], w.swapped(&$0)) }.baseIsRearranged)
    }

    @Test func afterSavingNothingIsAskedAgain() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach(w.swapped)
        let model = w.editor(session)
        model.resolveConflict(.keepMine, for: try ask(model))
        session.tree.allPanes[0].tabs[0].titleOverride = "mine"
        for session in [session, try w.relaunch()] {
            let again = w.editor(session)
            #expect(again.notice == nil && again.openConflicts.isEmpty)
            #expect(Self.names(try #require(again.save())) == [["mine"], ["build", "web"], []])
        }
        // Nor after a new attach to the same run.
        try w.store.windowOwning(sessionID: try #require(w.store.windows.flatMap(\.sessions).first { $0.projectID == w.id }).id)?.removeSession(id: #require(w.store.windows.flatMap(\.sessions).first { $0.projectID == w.id }).id)
        #expect(try !w.attach(names: [w.slots[2]: "mine"], w.swapped).baseIsRearranged)
    }

    /// Sizes alone aren't asked about, and an Update saves them.
    @Test func sizesFromBeforeAnAttachAreSaved() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach { arrangement in
            guard case .split(var split) = arrangement.root else { return }
            split.sizes = [0.6, 0.2, 0.2]
            arrangement.root = .split(split)
        }
        #expect(!session.baseIsRearranged && w.editor(session).openConflicts.isEmpty)
        #expect(w.editor(session).save() != nil)
        #expect(abs((try w.stored().layout.splitFractions?.first?.first ?? 0) - 0.6) < 0.02)
    }

    @Test func withTheFlagOffARestoredSessionAsksAsBefore() throws {
        let w = try World()
        defer { w.tearDown() }
        #expect(try w.attach(w.swapped).baseIsRearranged)
        let session = try w.relaunch(projectRuns: false)
        #expect(!session.baseIsRearranged && w.editor(session).notice != .rearranged)
        let file = try HostLayoutSnapshot.capture(windows: w.store.windows) { _ in nil }.encoded()
        #expect(!String(decoding: file, as: UTF8.self).contains("rearranged"))
    }

    // MARK: - batty project edit

    @Test func fromSessionRefusesAndSaysWhy() async throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach { $0.root = Fixtures.split(.horizontal, [Fixtures.terminals(w.slots[2]), Fixtures.terminals(w.slots[0], w.slots[1])]) }
        let before = try w.stored()
        guard case .failure(let message) = await w.store.editProjectForXPC(ProjectWriteRequest(target: "Batty", layout: .fromSession(session.id))) else {
            Issue.record("it was saved")
            return
        }
        #expect(message == "layout: the Panes or Tabs were changed while the Project was running, here or on another Mac, so nothing was saved; saving would remove 1 Pane (Process Status). Use Update Project in Batty, which asks, or give the layout you want with --layout")
        #expect(try w.stored().layout == before.layout && session.baseIsRearranged)
    }
}

private extension ProjectLayout {
    var withoutNames: ProjectLayout {
        var copy = self
        copy.root = root.withPanes(panes.map { pane in
            var pane = pane
            for index in pane.tabs.indices { (pane.tabs[index].title, pane.tabs[index].startupCommand) = (nil, nil) }
            return pane
        })
        return copy
    }
}
