// ProjectConflictAlert.swift

import AppKit

/// The question Save asks about a conflict. An AppKit alert and not a SwiftUI
/// dialog: it can follow the unsaved-changes question while that one is still
/// closing, its answer is for exactly the conflict it showed, and it only
/// ends by an answer or by `dismiss()`.
@MainActor
final class ProjectConflictAlert {
    private var sheet: (alert: NSAlert, parent: NSWindow)?
    /// The question a quit waits for, on screen or about to be.
    private var quitQuestion: NSAlert?
    private let runModal: ModalAlert.Runner?

    /// `runModal` stands in for the real modal loop in a test.
    init(runModal: ModalAlert.Runner? = nil) {
        self.runModal = runModal
    }

    /// AppKit shows a sheet on a window that still has one as soon as that one
    /// is gone. A quit waits for its answer, so that question is modal, like
    /// "Quit Batty?", and always answered unless `dismiss()` takes it away.
    func ask(_ conflict: ProjectEditorConflict, on window: NSWindow?, answer: @escaping @MainActor (ProjectEditorConflictChoice) -> Void) {
        dismiss()
        let alert = Self.makeAlert(for: conflict)
        let what = "the question \(alert.messageText)"
        guard conflict.navigation != .terminate, let window else {
            quitQuestion = alert
            ModalAlert.run(what, inModes: [.default, .modalPanel], runModal: runModal) {
                self.quitQuestion === alert ? alert : nil
            } answer: { response in
                guard self.quitQuestion === alert else { return }
                self.quitQuestion = nil
                answer(response.flatMap(Self.choice) ?? .cancel)
            }
            return
        }
        guard ModalAlert.mayShow(what) else { return answer(.cancel) }
        sheet = (alert, window)
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, let choice = Self.choice(for: response) else { return }
            if self.sheet?.alert === alert { self.sheet = nil }
            answer(choice)
        }
    }

    /// The question ends without an answer. The model has answered the quit.
    func dismiss() {
        if let alert = quitQuestion {
            quitQuestion = nil
            endModalLoop(of: alert)
        }
        guard let sheet else { return }
        self.sheet = nil
        sheet.parent.endSheet(sheet.alert.window, returnCode: .abort)
    }

    /// The loop looks whether it was stopped only after an event.
    private func endModalLoop(of alert: NSAlert) {
        let app = NSApplication.shared
        guard let modal = app.modalWindow, modal === alert.window else { return }
        app.stopModal(withCode: .abort)
        if let event = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, subtype: 0, data1: 0, data2: 0) {
            app.postEvent(event, atStart: false)
        }
    }

    /// No button answers to Return: neither side should win by reflex.
    static func makeAlert(for conflict: ProjectEditorConflict) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = ProjectEditorViewModel.title(for: conflict)
        alert.informativeText = ProjectEditorViewModel.message(for: conflict)
        let keep = alert.addButton(withTitle: String(localized: "Keep Mine", comment: "Project Editor conflict question: save the user's version"))
        keep.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Use the Saved Ones", comment: "Project Editor conflict question: take over the saved Project's version"))
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        return alert
    }

    /// Nil when the question went away without an answer.
    static func choice(for response: NSApplication.ModalResponse) -> ProjectEditorConflictChoice? {
        switch response {
        case .alertFirstButtonReturn: .keepMine
        case .alertSecondButtonReturn: .useSaved
        case .alertThirdButtonReturn: .cancel
        default: nil
        }
    }
}
