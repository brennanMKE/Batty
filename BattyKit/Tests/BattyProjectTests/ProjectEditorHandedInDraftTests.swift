// ProjectEditorHandedInDraftTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import Testing

/// A draft that another feature, such as Save as Project, hands to the Project Editor.
@MainActor
struct ProjectEditorHandedInDraftTests {
    private let world: ProjectBackgroundFixture
    private let store: ProjectStore
    private let stored: Project
    private let model: ProjectEditorViewModel

    init() throws {
        world = try ProjectBackgroundFixture()
        store = ProjectStore(fileURL: world.projectsFile)
        stored = world.project(background: nil)
        try store.upsert(stored)
        model = ProjectEditorViewModel(store: store, suggestName: { _ in nil })
    }

    private func draft(_ name: String) -> ProjectDraft {
        ProjectDraft(name: name, rootPath: world.root.path, color: .violet, layout: .preset(.threeRows))
    }

    @Test func anotherDraftWaitsForTheUnsavedOne() {
        model.requestNavigation(.newDraft(draft("A")))
        model.requestNavigation(.newDraft(draft("B")))
        #expect(model.draft?.name == "A")
        model.resolveUnsaved(.cancel)
        #expect(model.draft?.name == "A" && model.pendingNavigation == nil)
        model.requestNavigation(.newDraft(draft("B")))
        model.resolveUnsaved(.save)
        #expect(model.draft?.name == "B" && store.projects.map(\.name).contains("A"))
        model.requestNavigation(.newDraft(draft("C")))
        model.resolveUnsaved(.discard)
        #expect(model.draft?.name == "C" && !store.projects.map(\.name).contains("B"))
    }

    @Test func aSaveThatFailsKeepsTheOldDraft() {
        model.requestSelect(stored.id)
        model.setName("")
        model.requestNavigation(.newDraft(draft("A")))
        model.resolveUnsaved(.save)
        #expect(model.draft?.id == stored.id && model.isDirty)
    }

    /// The draft is still there if the quit is cancelled.
    @Test func discardingForAQuitKeepsTheDraft() {
        model.requestNavigation(.newDraft(draft("A")))
        var replies: [Bool] = []
        model.requestQuit { replies.append($0) }
        model.resolveUnsaved(.discard)
        #expect(replies == [true] && model.draft?.name == "A")
        #expect(model.save() != nil)
    }

    /// The close button, then the question about unsaved changes.
    @Test func onlyDiscardingAtTheCloseButtonCloses() throws {
        let controller = ProjectEditorWindowController()
        defer { controller.window?.close() }
        #expect(controller.prepare(store: world.appStore(), newDraft: draft("A")))
        let window = try #require(controller.window), model = try #require(controller.model)
        for resolution in [ProjectEditorUnsavedChoice.cancel, .discard] {
            #expect(window.delegate?.windowShouldClose?(window) == false)
            #expect(model.pendingNavigation == .closeWindow)
            model.resolveUnsaved(resolution)
            #expect((controller.window == nil) == (resolution == .discard))
        }
        #expect(store.projects.map(\.id) == [stored.id])
    }

    /// The window can close with a question still up, and a quit may wait for its answer.
    @Test func closingTheWindowAnswersAWaitingQuit() throws {
        let controller = ProjectEditorWindowController()
        defer { controller.window?.close() }
        #expect(controller.prepare(store: world.appStore(), newDraft: draft("A")))
        let model = try #require(controller.model)
        model.presentForQuit = { true }
        var replies: [Bool] = []
        model.requestQuit { replies.append($0) }
        #expect(replies.isEmpty)
        controller.window?.close()
        #expect(replies == [false])
    }

    @Test func aHandedInDraftKeepsItsChangedSharedOnSave() throws {
        for value in [true, false] {
            var changed = ProjectDraft(stored: try #require(store.project(id: stored.id)))
            try #require(changed.isShared != value)
            changed.isShared = value
            model.requestNavigation(.newDraft(changed))
            #expect(model.save()?.isShared == value)
            #expect(store.project(id: stored.id)?.isShared == value)
        }
    }

    /// Hands in `change` of the stored Project while an edit of it isn't saved yet, and saves both.
    private func saveBoth(edit: () -> Void, handingIn change: (inout ProjectDraft) -> Void) throws -> Project {
        model.requestSelect(stored.id)
        edit()
        try #require(model.isDirty)
        var draft = ProjectDraft(stored: try #require(store.project(id: stored.id)))
        change(&draft)
        model.requestNavigation(.newDraft(draft))
        #expect(model.pendingNavigation != nil)
        model.resolveUnsaved(.save)
        try #require(model.pendingNavigation == nil && model.isDirty)
        return try #require(model.save())
    }

    @Test func sharedChangedInTheQuestionsSaveStays() throws {
        for value in [true, false] {
            try #require(store.project(id: stored.id)?.isShared != value)
            let saved = try saveBoth(edit: { model.setShared(value) }, handingIn: { $0.color = value ? .orange : .cyan })
            #expect(saved.isShared == value && saved.color == (value ? .orange : .cyan))
            #expect(store.project(id: stored.id)?.isShared == value)
        }
    }

    @Test func aNameChangedInTheQuestionsSaveIsShownAndKept() throws {
        model.requestSelect(stored.id)
        model.setName("Renamed")
        var draft = ProjectDraft(stored: stored)
        draft.color = .orange
        model.requestNavigation(.newDraft(draft))
        model.resolveUnsaved(.save)
        #expect(model.draft?.name == "Renamed" && model.draft?.color == .orange)
        let saved = try #require(model.save())
        #expect(saved.name == "Renamed" && saved.color == .orange)
    }

    @Test func aDraftThatAsksForSharedGetsItAfterTheQuestion() throws {
        let saved = try saveBoth(edit: { model.setName("Renamed") }, handingIn: { $0.isShared = true })
        #expect(saved.isShared && saved.name == "Renamed")
    }

    /// Update Project doesn't choose Shared, so a change that arrived meanwhile wins.
    @Test func aHandedInDraftThatLeavesSharedAloneTakesTheStoredValue() throws {
        var draft = ProjectDraft(stored: stored)
        draft.color = .orange
        model.requestNavigation(.newDraft(draft))
        var shared = try #require(store.project(id: stored.id))
        shared.isShared = true
        try store.upsert(shared)
        let saved = try #require(model.save())
        #expect(saved.isShared && saved.color == .orange)
    }
}
