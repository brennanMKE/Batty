// ModalAlertTests.swift

import AppKit
import Foundation
import Testing
@testable import BattyKit

/// The question about a conflict that a quit waits for (#1167). No alert is
/// ever shown here. Serialized: `runBlocks` runs whatever waits for the run
/// loop, also another test's question, and from inside a main-queue block.
@MainActor
@Suite(.serialized)
struct ModalAlertTests {
    private func conflict(_ navigation: ProjectEditorNavigation?) -> ProjectEditorConflict {
        ProjectEditorConflict(saved: Project(name: "Theirs", rootPath: "/tmp/p"), groups: [.name], lostCommands: [], navigation: navigation)
    }

    /// A test runs in a main-queue block, as a button's action may. Asked again
    /// if the main queue was held, since `AtlasOwnershipExperimentTests` runs
    /// the run loop from such a block too.
    @Test func theMainQueueGoesOnWhileTheQuitsQuestionIsUp() async {
        var ran = false
        let question = ProjectConflictAlert { _ in
            ran = ModalLoopProbe.mainQueueRuns()
            return .alertFirstButtonReturn
        }
        for _ in 0..<2 where !ran {
            let choice: ProjectEditorConflictChoice = await withCheckedContinuation { continuation in
                question.ask(conflict(.terminate), on: nil) { continuation.resume(returning: $0) }
            }
            #expect(choice == .keepMine)
        }
        #expect(ran, "the main queue is held while the question is up")
    }

    /// AppKit waits in the modal mode after `.terminateLater`.
    @Test(arguments: [RunLoop.Mode.default, .modalPanel])
    func theQuitsQuestionComesUpInBothModes(_ mode: RunLoop.Mode) {
        var shown = 0
        var answers: [ProjectEditorConflictChoice] = []
        let question = ProjectConflictAlert { _ in
            shown += 1
            return .alertSecondButtonReturn
        }
        question.ask(conflict(.terminate), on: nil) { answers.append($0) }
        #expect(shown == 0, "not from inside the action")
        ModalLoopProbe.runBlocks(in: mode)
        ModalLoopProbe.runBlocks(in: mode)
        #expect(shown == 1)
        #expect(answers == [.useSaved])
    }

    @Test func aLoopEndedByAnythingElseIsACancel() {
        var answers: [ProjectEditorConflictChoice] = []
        ProjectConflictAlert { _ in .stop }.ask(conflict(.terminate), on: nil) { answers.append($0) }
        ModalLoopProbe.runBlocks(in: .modalPanel)
        #expect(answers == [.cancel])
    }

    @Test func aQuestionTakenAwayIsNeitherShownNorAnswered() {
        var shown: [String] = []
        var answers: [ProjectEditorConflictChoice] = []
        var second = conflict(.terminate)
        second.saved.name = "Second"
        let question = ProjectConflictAlert { alert in
            shown.append(alert.messageText)
            return .alertFirstButtonReturn
        }
        question.ask(conflict(.terminate), on: nil) { answers.append($0) }
        question.dismiss()
        ModalLoopProbe.runBlocks(in: .modalPanel)
        #expect(shown.isEmpty && answers.isEmpty)

        question.ask(conflict(.terminate), on: nil) { answers.append($0) }
        question.ask(second, on: nil) { answers.append($0) }
        ModalLoopProbe.runBlocks(in: .modalPanel)
        #expect(shown.count == 1 && shown[0].contains("Second"), "the later question replaces the first")
        #expect(answers == [.keepMine])
    }

    /// Taken away while its loop runs: the click that ends it counts for nothing.
    @Test func aQuestionTakenAwayWhileItIsUpIsNotAnswered() {
        var answers: [ProjectEditorConflictChoice] = []
        final class Shown { var question: ProjectConflictAlert? }
        let shown = Shown()
        let question = ProjectConflictAlert { _ in
            shown.question?.dismiss()
            return .alertFirstButtonReturn
        }
        shown.question = question
        question.ask(conflict(.terminate), on: nil) { answers.append($0) }
        ModalLoopProbe.runBlocks(in: .modalPanel)
        #expect(answers.isEmpty)
    }

    // MARK: - The real window

    private final class Editor {
        let fixture: ProjectBackgroundFixture
        let store: AppStateStore
        let controller = ProjectEditorWindowController()
        let model: ProjectEditorViewModel
        let id: UUID

        /// Both sides renamed the Project.
        init() throws {
            fixture = try ProjectBackgroundFixture()
            store = fixture.appStore()
            let project = fixture.project(name: "Site", background: nil)
            id = project.id
            try store.projectStore.upsert(project)
            #expect(controller.prepare(store: store, selecting: id))
            model = try #require(controller.model)
            model.presentForQuit = { true }
            model.setName("Mine")
            let other = ProjectStore(fileURL: fixture.projectsFile)
            var theirs = try #require(other.project(id: id))
            theirs.name = "Theirs"
            try other.upsert(theirs)
        }

        func close() { controller.window?.close() }
    }

    /// The real sheet and the real modal alert, reached through the window.
    @Test func aTestProcessShowsNothingAndIsTold() throws {
        let installed = ModalAlert.refusedInTestProcess
        defer { ModalAlert.refusedInTestProcess = installed }
        var refused: [String] = []
        ModalAlert.refusedInTestProcess = { refused.append($0) }
        let editor = try Editor()
        defer { editor.close() }

        #expect(editor.model.save() == nil)
        #expect(refused.count == 1)
        #expect(editor.model.pendingConflict == nil, "answered with Cancel")
        #expect(editor.controller.window?.attachedSheet == nil)

        var replies: [Bool] = []
        editor.model.requestQuit { replies.append($0) }
        editor.model.resolveUnsaved(.save)
        ModalLoopProbe.runBlocks(in: .modalPanel)
        #expect(refused.count == 2)
        #expect(replies == [false])
        #expect(editor.store.projectStore.project(id: editor.id)?.name == "Theirs")

        let hook = try #require(installed, "the test bundle's function was not found")
        withKnownIssue("it fails the test") { hook("an alert") }
    }

    @Test func closingTheWindowBeforeTheQuestionIsUpAnswersTheQuitOnce() throws {
        let editor = try Editor()
        defer { editor.close() }
        var shown = 0
        let question = ProjectConflictAlert { _ in
            shown += 1
            return .alertFirstButtonReturn
        }
        editor.model.presentConflict = { [model = editor.model] conflict in
            question.ask(conflict, on: nil) { model.resolveConflict($0, for: conflict) }
        }
        editor.model.dismissConflict = { question.dismiss() }
        var replies: [Bool] = []
        editor.model.requestQuit { replies.append($0) }
        editor.model.resolveUnsaved(.save)
        #expect(replies.isEmpty)
        editor.close()
        #expect(replies == [false])
        ModalLoopProbe.runBlocks(in: .modalPanel)
        #expect(shown == 0 && replies == [false])
        #expect(editor.store.projectStore.project(id: editor.id)?.name == "Theirs")
    }
}
