// ProjectEditorFolderCheckTests.swift

import Foundation
import Observation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The Project Editor asks about folders off the main thread and draws from
/// the stored answers (#1109).
@MainActor
final class ProjectEditorFolderCheckTests {
    private final class Count {
        var value = 0
    }

    private let held = HeldFolders()
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-editor-folders-\(UUID().uuidString)")
    private let store: ProjectStore
    private let root = "/Users/test/app"

    init() {
        store = ProjectStore(fileURL: base.appendingPathComponent("projects.json"))
        for folder in ["", "/src", "/docs", "/repo"] { held.disk.addFolder(root + folder) }
    }

    @MainActor deinit {
        held.disk.releaseAll()
        try? FileManager.default.removeItem(at: base)
    }

    private func seed(_ name: String = "App", root: String? = nil) throws -> Project {
        var layout = ProjectLayout.preset(.mainLeftTwoRight, kinds: [.terminal, .gitStatus, .terminal])
        layout.root = layout.root.withPanes([
            .terminal(tabs: [ProjectTab(workingDirectory: "src"), ProjectTab(workingDirectory: ".")]),
            ProjectPane(kind: .gitStatus, repositoryPath: "repo"),
            .terminal(tabs: [ProjectTab(workingDirectory: "docs")]),
        ])
        let project = Project(name: name, rootPath: root ?? self.root, layout: layout)
        try store.upsert(project)
        return project
    }

    private func simple(_ name: String, root: String) throws -> Project {
        let project = Project(name: name, rootPath: root)
        try store.upsert(project)
        return project
    }

    private func editor(_ project: Project? = nil, defaultRoot: String? = nil) -> ProjectEditorViewModel {
        ProjectEditorViewModel(store: store, initialSelection: project?.id, folders: held.folders, defaultRoot: { defaultRoot })
    }

    // MARK: - Drawing

    @Test func validatingReadsNoDisk() async throws {
        let model = editor(try seed())
        #expect(model.validate().warnings.isEmpty)
        #expect(held.disk.calls.isEmpty, "nothing was looked at in this turn")
        await model.folderCheck?.value
        let asked = held.disk.calls.count
        #expect(asked == 4, "the root, src, docs and repo, once each")
        for _ in 0..<3 {
            #expect(model.validate().warnings.isEmpty)
            #expect(model.isValid)
        }
        #expect(held.disk.calls.count == asked)
        #expect(!held.disk.touchedTheMainThread)
    }

    @Test func typingInTheNameAsksForNothing() async throws {
        let model = editor(try seed())
        await model.folderCheck?.value
        let asked = held.disk.calls.count
        for name in ["N", "Ne", "New"] { model.setName(name) }
        await model.folderCheck?.value
        #expect(held.disk.calls.count == asked)
    }

    @Test func typingInTheRootAsksOncePerFolder() async throws {
        let model = editor(try simple("App", root: root))
        await model.folderCheck?.value
        for path in ["/Users/test/n", "/Users/test/ne", "/Users/test/new"] { model.setRootPath(path) }
        await model.folderCheck?.value
        #expect(held.disk.count(.stamp, "/Users/test/n") == 0)
        #expect(held.disk.count(.stamp, "/Users/test/ne") == 0)
        #expect(held.disk.count(.stamp, "/Users/test/new") == 1)
        #expect(model.validate().warnings[.root] != nil)
    }

    @Test func aTypedFolderIsNotRemembered() async throws {
        let model = editor(try simple("App", root: root))
        await model.folderCheck?.value
        #expect(held.folders.keptPresence(of: root) == .folder)
        model.setRootPath("/Users/test/n")
        await model.folderCheck?.value
        #expect(model.folderPresence[.root] == .missing)
        #expect(held.folders.keptPresence(of: "/Users/test/n") == nil)
        // One that is known is still brought up to date.
        held.disk.remove(root)
        model.setRootPath(root)
        await model.folderCheck?.value
        #expect(held.folders.keptPresence(of: root) == .missing)
    }

    @Test func aFieldThatNamesAKnownFolderDoesNotBringItsOldWarning() async throws {
        let model = editor(try simple("App", root: root))
        // Many, since a wrong answer would win only by the order of a dictionary.
        for _ in 1..<20 { model.addTab() }
        for tab in 0..<20 { model.setTabDirectory(tab, "gone") }
        await model.folderCheck?.value
        #expect(model.validate().warnings.count == 20)
        held.disk.hold(root)
        // The Tabs now name the root, whose answer is there already.
        for tab in 0..<20 { model.setTabDirectory(tab, ".") }
        #expect(model.validate().warnings.isEmpty)
    }

    @Test func aHeldFolderNeverHoldsTheEditor() async throws {
        held.disk.hold(root)
        let model = editor(try simple("App", root: root))
        #expect(await held.disk.started.next() == root)
        for name in ["N", "Ne", "New"] { model.setName(name) }
        #expect(model.draft?.name == "New")
        #expect(model.validate().warnings.isEmpty)
        #expect(model.canSave)
        #expect(held.threads.value == 1)
    }

    @Test func aWarningStaysUntilTheNewAnswer() async throws {
        let model = editor(try simple("App", root: "/Users/test/gone"))
        await model.folderCheck?.value
        #expect(model.validate().warnings[.root] != nil)
        held.disk.hold(root)
        model.setRootPath(root)
        #expect(await held.disk.started.next() == root)
        #expect(model.validate().warnings[.root] != nil, "no blink while the new path is asked about")
        held.disk.releaseAll()
        await model.folderCheck?.value
        #expect(model.validate().warnings[.root] == nil)
    }

    @Test func allFieldsChangeInOneWrite() async throws {
        let writes = Count()
        let model = editor(try seed(root: "/Users/test/gone"))
        withObservationTracking { _ = model.folderPresence } onChange: { MainActor.assumeIsolated { writes.value += 1 } }
        await model.folderCheck?.value
        #expect(writes.value == 1)
        #expect(model.folderPresence.count == 5)
        #expect(model.folderPresence.values.allSatisfy { $0 == .missing })
    }

    @Test func anAnswerForTheProjectBeforeIsDropped() async throws {
        let first = try simple("First", root: "/Users/test/gone")
        let second = try simple("Second", root: root)
        held.disk.hold("/Users/test/gone")
        let model = editor(first)
        let check = model.folderCheck
        #expect(await held.disk.started.next() == "/Users/test/gone")
        model.requestSelect(second.id)
        await model.folderCheck?.value
        // The first Project's folder answers last.
        held.disk.releaseAll()
        #expect(await held.returned.next(where: { $0 == "/Users/test/gone" }) != nil)
        await check?.value
        #expect(model.folderPresence == [.root: .folder, .tabDirectory(slot: 0, tab: 0): .folder])
        #expect(model.validate().warnings.isEmpty)
    }

    @Test func aFolderThatDoesNotAnswerIsAWarningAndCanBeSaved() async throws {
        held.disk.hold(root)
        let model = editor(try simple("App", root: root))
        #expect(await held.disk.started.next() == root)
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(1))
        await model.folderCheck?.value
        #expect(model.validate().warnings[.root] == "This folder isn't answering. The Project can't open here until it does.")
        model.setName("Renamed")
        #expect(model.canSave)
        #expect(model.save()?.name == "Renamed")
    }

    @Test func becomingKeyFindsAFolderCreatedMeanwhile() async throws {
        let model = editor(try simple("App", root: "/Users/test/later"))
        await model.folderCheck?.value
        #expect(model.validate().warnings[.root] != nil)
        held.disk.addFolder("/Users/test/later")
        model.checkFolders()
        await model.folderCheck?.value
        #expect(model.validate().warnings[.root] == nil)
    }

    // MARK: - Suggested name

    @Test func aSuggestedNameArrivesOnceAndIsNotAnEdit() async throws {
        held.disk.addProject(root, named: "widget")
        let model = editor(defaultRoot: root)
        model.requestNewProject()
        #expect(model.draft?.name == "app", "the folder's own name until it answers")
        await model.nameCheck?.value
        #expect(model.draft?.name == "widget")
        #expect(!model.isDirty)
        // Known now, so the next New Project starts with it.
        model.requestNewProject()
        #expect(model.draft?.name == "widget")
        #expect(!held.disk.touchedTheMainThread)
    }

    @Test func aTypedNameIsNotReplacedByASuggestion() async throws {
        held.disk.addProject(root, named: "widget")
        held.disk.hold(root)
        let model = editor(defaultRoot: root)
        model.requestNewProject()
        let check = model.nameCheck
        #expect(await held.disk.started.next() != nil)
        model.setName("Mine")
        held.disk.releaseAll()
        await check?.value
        #expect(model.draft?.name == "Mine")
        #expect(model.isDirty)
    }

    @Test func aLateSuggestionIsNotUsed() async throws {
        held.disk.addProject(root, named: "widget")
        held.disk.hold(root)
        let model = editor(defaultRoot: root)
        model.requestNewProject()
        let check = model.nameCheck
        #expect(await held.disk.started.next() != nil)
        // The name, the folder and the one read they wait for.
        #expect(await held.clock.waitForSleepers(3))
        await held.clock.advance(by: .seconds(1))
        await check?.value
        held.disk.releaseAll()
        #expect(await held.returned.next() != nil)
        #expect(model.draft?.name == "app")
    }

    @Test func aFolderChosenThroughALinkIsFoundInTheRoot() async throws {
        let model = editor(try simple("App", root: root))
        #expect(await model.applyChosenDirectory(URL(filePath: root + "/src", directoryHint: .isDirectory), tab: 0))
        #expect(model.selectedPane?.tabs[0].workingDirectory == "src")
        #expect(held.disk.count(.resolve, root) == 0, "the paths alone were enough")
        #expect(await !model.applyChosenDirectory(URL(filePath: "/Users/test/other", directoryHint: .isDirectory), tab: 0))
        #expect(held.disk.count(.resolve, root) == 1)
        #expect(!held.disk.touchedTheMainThread)
    }
}
