// ProjectEditorReviewTests.swift

@testable import BattyKit
import Foundation
import Testing

/// How the Project Editor tells the feature that handed in a draft how it ended.
@MainActor
struct ProjectEditorReviewTests {
    private final class Ends {
        var all: [String] = []

        func review(_ name: String) -> ProjectReview {
            ProjectReview { [unowned self] end in
                switch end {
                case .saved(let project): all.append("\(name) saved \(project.name)")
                case .closed: all.append("\(name) closed")
                }
            }
        }
    }

    private let world: ProjectBackgroundFixture
    private let store: ProjectStore
    private let stored: Project
    private let model: ProjectEditorViewModel
    private let ends = Ends()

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

    private func hand(_ name: String) {
        model.requestNavigation(.newDraft(draft(name), review: ends.review(name)))
    }

    @Test func savingEndsTheReviewOnceAfterTheSessionChanged() {
        model.projectSaved = { [ends] _, saved in ends.all.append("applied \(saved.name)") }
        hand("A")
        #expect(ends.all.isEmpty)
        #expect(model.save() != nil)
        #expect(ends.all == ["applied A", "A saved A"])
        model.setName("B")
        #expect(model.save() != nil)
        model.abandonReviews()
        #expect(ends.all == ["applied A", "A saved A", "applied B"])
    }

    @Test func aFailedSaveEndsNothing() {
        hand("")
        #expect(model.save() == nil)
        #expect(ends.all.isEmpty)
        model.setName("Named")
        #expect(model.save() != nil)
        #expect(ends.all == [" saved Named"])
    }

    @Test func everyOtherWayOutEndsItOnce() throws {
        let leave: [(String, () -> Void)] = [
            ("select", { model.requestSelect(stored.id); model.resolveUnsaved(.discard) }),
            ("new", { model.requestNewProject(); model.resolveUnsaved(.discard) }),
            ("another", { model.requestNavigation(.newDraft(draft("Other"))); model.resolveUnsaved(.discard) }),
            ("delete", { model.draft.map { model.requestDelete($0.id) } }),
            ("close", { model.abandonReviews() }),
        ]
        for (name, act) in leave {
            ends.all = []
            hand(name)
            if model.pendingNavigation != nil { model.resolveUnsaved(.discard) }
            #expect(ends.all.isEmpty, "\(name)")
            act()
            #expect(ends.all == ["\(name) closed"])
            model.abandonReviews()
            #expect(ends.all.count == 1, "\(name)")
        }
    }

    @Test func revertingAndDeletingAStoredProjectEndIt() {
        for (name, act) in [("revert", { model.revert() }), ("delete", { model.requestDelete(stored.id); model.confirmDeletion() })] {
            ends.all = []
            var edited = ProjectDraft(stored: stored)
            edited.color = .orange
            model.requestNavigation(.newDraft(edited, review: ends.review(name)))
            #expect(ends.all.isEmpty)
            act()
            #expect(ends.all == ["\(name) closed"])
        }
        #expect(store.projects.isEmpty)
    }

    @Test func cancellingTheUnsavedQuestionEndsTheWaitingReviewAndKeepsTheOldDraft() {
        model.requestSelect(stored.id)
        model.setName("Edited")
        hand("A")
        #expect(ends.all.isEmpty)
        model.resolveUnsaved(.cancel)
        #expect(ends.all == ["A closed"])
        #expect(model.draft?.name == "Edited" && model.draft?.id == stored.id)
    }

    @Test func aSaveThatFailsEndsTheWaitingReview() {
        model.requestSelect(stored.id)
        model.setName("")
        hand("A")
        model.resolveUnsaved(.save)
        #expect(ends.all == ["A closed"])
        #expect(model.draft?.id == stored.id && model.isDirty)
    }

    @Test func savingForASecondReviewEndsTheFirstAsSaved() {
        hand("A")
        hand("B")
        model.resolveUnsaved(.save)
        #expect(ends.all == ["A saved A"])
        #expect(model.draft?.name == "B")
    }

    @Test func discardingForASecondReviewEndsTheFirst() {
        hand("A")
        hand("B")
        #expect(ends.all.isEmpty)
        hand("C")
        #expect(ends.all == ["B closed"])
        model.resolveUnsaved(.discard)
        #expect(ends.all == ["B closed", "A closed"])
        #expect(model.draft?.name == "C")
        #expect(model.save() != nil)
        #expect(ends.all == ["B closed", "A closed", "C saved C"])
    }

    /// The draft is still there if the quit is cancelled.
    @Test func quittingAnswersNothing() {
        hand("A")
        var replies: [Bool] = []
        model.requestQuit { replies.append($0) }
        model.resolveUnsaved(.discard)
        #expect(replies == [true] && ends.all.isEmpty)
        #expect(model.save() != nil)
        #expect(ends.all == ["A saved A"])
    }

    @Test func closingTheWindowEndsTheLoadedAndTheWaitingReview() throws {
        let appStore = world.appStore()
        let controller = ProjectEditorWindowController()
        defer { controller.window?.close() }
        #expect(controller.prepare(store: appStore, newDraft: draft("A"), review: ends.review("A")))
        #expect(controller.prepare(store: appStore, newDraft: draft("B"), review: ends.review("B")))
        #expect(controller.model?.draft?.name == "A" && ends.all.isEmpty)
        controller.window?.close()
        #expect(ends.all.sorted() == ["A closed", "B closed"])
    }

    /// The close button, then the question about unsaved changes.
    @Test func onlyDiscardingAtTheCloseButtonEndsTheReview() throws {
        let controller = ProjectEditorWindowController()
        defer { controller.window?.close() }
        #expect(controller.prepare(store: world.appStore(), newDraft: draft("A"), review: ends.review("A")))
        let window = try #require(controller.window), model = try #require(controller.model)
        for resolution in [ProjectEditorUnsavedChoice.cancel, .discard] {
            #expect(window.delegate?.windowShouldClose?(window) == false)
            #expect(model.pendingNavigation == .closeWindow && ends.all.isEmpty)
            model.resolveUnsaved(resolution)
            #expect((controller.window == nil) == (resolution == .discard))
        }
        #expect(ends.all == ["A closed"])
        #expect(store.projects.map(\.id) == [stored.id])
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
        ends.all = []
        model.requestSelect(stored.id)
        edit()
        try #require(model.isDirty)
        var draft = ProjectDraft(stored: try #require(store.project(id: stored.id)))
        change(&draft)
        model.requestNavigation(.newDraft(draft, review: ends.review("A")))
        #expect(model.pendingNavigation != nil && ends.all.isEmpty)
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
        #expect(ends.all == ["A saved Renamed"])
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
