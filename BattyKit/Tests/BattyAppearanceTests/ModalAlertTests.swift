// ModalAlertTests.swift

import AppKit
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The question about a conflict that a quit waits for (#1167). No alert is
/// ever shown here. Serialized: `runBlocks` runs whatever waits for the run
/// loop, also another test's question, and from inside a main-queue block.
@MainActor
@Suite(.serialized)
struct ModalAlertTests {
    private func conflict(_ navigation: ProjectEditorNavigation?) -> ProjectEditorConflict {
        ProjectEditorConflict(saved: Project(name: "Theirs", rootPath: "/tmp/p"), groups: [.name], lostCommands: [], navigation: navigation)
    }

    /// A test runs in a main-queue block, as a button's action may.
    @Test func theMainQueueGoesOnWhileTheQuitsQuestionIsUp() async {
        var choices: [ProjectEditorConflictChoice] = []
        let outcome = await ModalLoopProbe.outcome { report in
            var seen = ModalLoopProbe.Outcome.held
            let question = ProjectConflictAlert { _ in
                seen = ModalLoopProbe.mainQueueRuns()
                return .alertFirstButtonReturn
            }
            question.ask(conflict(.terminate), on: nil) {
                choices.append($0)
                report(seen)
            }
        }
        #expect(outcome == .ran, "the main queue is held while the question is up")
        #expect(choices.last == .keepMine)
    }

    // MARK: - The probe

    /// Asks for an alert like the app's, whose loop reports to `report`.
    private func askForAlert(_ report: @escaping @MainActor (ModalLoopProbe.Outcome) -> Void) {
        ModalAlert.run("a test's alert", inModes: [.default], runModal: { _ in
            report(ModalLoopProbe.mainQueueRuns())
            return .alertFirstButtonReturn
        }, alert: { NSAlert() })
    }

    @Test func aNestedProbeSaysSoWithoutWaiting() {
        var outcomes: [ModalLoopProbe.Outcome] = []
        askForAlert { outcomes.append($0) }
        ModalLoopProbe.runBlocks(in: .default)
        #expect(outcomes == [.nested])
    }

    /// What made the two tests fail: another test ran their alert.
    @Test func anAlertRunByAnotherTestIsAskedForAgain() async {
        var outcomes: [ModalLoopProbe.Outcome] = []
        let outcome = await ModalLoopProbe.outcome { report in
            let isFirst = outcomes.isEmpty
            askForAlert {
                outcomes.append($0)
                report($0)
            }
            if isFirst { ModalLoopProbe.runBlocks(in: .default) }
        }
        #expect(outcomes.first == .nested)
        #expect(outcome == .ran)
    }

    /// `Process.waitUntilExit()` runs the main run loop in the default mode,
    /// so a test that calls it on the main actor runs waiting alerts as well.
    @Test func aRunLoopThatNobodyMarkedIsNestedToo() {
        var outcomes: [ModalLoopProbe.Outcome] = []
        askForAlert { outcomes.append($0) }
        RunLoop.main.run(mode: .default, before: .distantPast)
        #expect(outcomes == [.nested])
    }

    /// The probe can still fail: this is an alert shown from a main-queue
    /// block. The limit has to run out, so it is short.
    @Test func anAlertShownFromAMainQueueBlockHoldsTheQueue() async {
        var stops = 0
        #expect(ModalLoopProbe.mainQueueRuns(limit: 0.05, stopLoop: { stops += 1 }) == .held)
        // The main queue is FIFO: the probe's own block has run by then.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(stops == 0, "the probe's late block stopped a run loop that isn't its own")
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
