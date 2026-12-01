// AppStateStore+Quit.swift

import AppKit
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStoreQuit")

extension AppStateStore {
    /// The Project Editor's view model, or nil when no editor window exists.
    func openProjectEditorModel() -> ProjectEditorViewModel? {
        if let projectEditorModelOverride { return projectEditorModelOverride() }
        return ProjectEditorWindowController.shared.model
    }

    /// Answers a quit request (`applicationShouldTerminate`). A dirty
    /// Project Editor asks its Save / Discard / Cancel question first; only
    /// when that lets the quit continue does `confirm`, the existing "Quit
    /// Batty?" alert, run, so an editor prompt never follows a confirmed
    /// Quit. A clean editor, no editor, or UI-test mode
    /// without `QuitConfirmation.promptEditorOnQuitEnvVar` skip the editor
    /// question and behave as before.
    ///
    /// Returns `.terminateLater` when the editor's question is up. `reply`
    /// is then called exactly once with the final answer, when the question
    /// is answered or abandoned; the app delegate passes
    /// `NSApp.reply(toApplicationShouldTerminate:)`. For the other results
    /// `reply` is never called.
    ///
    /// A quit marked in `preconfirmedQuit` (Sparkle's Install and Relaunch, File › Restart)
    /// skips `confirm` but still asks the editor question. This call consumes
    /// the mark whatever the outcome, so a cancelled quit leaves none behind.
    public func handleTerminateRequest(
        promptsEditor: Bool = QuitConfirmation.promptsEditorOnQuit,
        preconfirmedQuit: PreconfirmedQuit = .shared,
        confirm: @escaping @MainActor (AppStateStore) -> Bool = { QuitConfirmation.shouldQuitOrPrompt(store: $0) },
        reply: @escaping @MainActor (Bool) -> Void
    ) -> NSApplication.TerminateReply {
        let preconfirmed = preconfirmedQuit.consume()
        if let preconfirmed {
            logger.info("handleTerminateRequest: quit preconfirmed (\(preconfirmed.rawValue, privacy: .public)), skipping the Quit Batty? alert")
        }
        let skipsConfirm = preconfirmed != nil
        if promptsEditor, let editor = openProjectEditorModel(), editor.isDirty {
            var answeredImmediately: Bool?
            var deferred = false
            editor.requestQuit { [weak self] proceed in
                let outcome = proceed && (skipsConfirm || (self.map(confirm) ?? true))
                if outcome { self?.nameCache.save() }
                if deferred {
                    reply(outcome)
                } else {
                    answeredImmediately = outcome
                }
            }
            if let answeredImmediately {
                return answeredImmediately ? .terminateNow : .terminateCancel
            }
            deferred = true
            logger.info("handleTerminateRequest: asking about the Project Editor's unsaved edits")
            return .terminateLater
        }
        guard skipsConfirm || confirm(self) else { return .terminateCancel }
        nameCache.save()
        return .terminateNow
    }

    /// True while the Project Editor has unsaved edits; the automatic quit
    /// then waits for the editor to close, which asks about them. A clean
    /// editor does not hold the app open: nothing would be lost.
    func holdQuitForUnsavedEditor() -> Bool {
        guard let editor = openProjectEditorModel(), editor.isDirty else { return false }
        quitWhenEditorCloses = true
        logger.info("terminateIfLastContentWindowGone: holding the quit; the Project Editor has unsaved edits")
        return true
    }

    /// The editor window has closed. Re-runs the automatic-quit check when it
    /// was holding the quit; the check itself re-reads the live window state.
    func projectEditorDidClose() {
        if projectEditorIsOpen { projectEditorIsOpen = false }
        projectBackgroundReclaim = projectBackgrounds.reclaim(store: projectStore, inUse: projectBackgroundPathsInUse)
        sharedProjectImages?.sweepIfAllowed()
        guard quitWhenEditorCloses else { return }
        quitWhenEditorCloses = false
        terminateIfLastContentWindowGone()
    }

    /// A live Session, Pane or Tab may still show a copy its Project has replaced.
    private var projectBackgroundPathsInUse: Set<String> {
        var paths = Set<String>()
        for session in windows.flatMap(\.sessions) {
            if let path = session.backgroundOverride?.imagePath { paths.insert(path) }
            for pane in session.tree.allPanes {
                if let path = pane.backgroundOverride?.imagePath { paths.insert(path) }
                for tab in pane.tabs {
                    if let path = tab.backgroundOverride?.imagePath { paths.insert(path) }
                }
            }
        }
        return paths
    }

    /// Close item while the Project Editor is key, or a sheet over it. Closes
    /// the editor window itself (asking first when it has unsaved edits), not
    /// the sheet. While a sheet is up the window cannot answer, so nothing
    /// happens. Returns whether `window` resolved to the editor.
    @discardableResult
    func closeProjectEditor(from window: NSWindow?, close: (NSWindow) -> Void = { $0.performClose(nil) }) -> Bool {
        guard let editor = Self.projectEditorWindow(from: window) else { return false }
        if editor === window, editor.attachedSheet == nil { close(editor) }
        return true
    }

    /// Close item while an auxiliary window (Settings, Help) is key, or a sheet
    /// or child window over one. Closes the auxiliary window only when it is
    /// itself the key window with no sheet attached; a sheet or child window
    /// is left alone, because closing the window under a sheet could discard
    /// what the sheet asks about. Returns whether `window` resolved to an
    /// auxiliary window.
    @discardableResult
    func closeAuxiliaryWindow(from window: NSWindow?, close: (NSWindow) -> Void = { $0.performClose(nil) }) -> Bool {
        guard let top = Self.topLevelWindow(from: window), isAuxiliaryWindow(top) else { return false }
        if top === window, top.attachedSheet == nil { close(top) }
        return true
    }

    /// Whether the Tab menu's Close item is enabled. Disabled only for a
    /// content window with no selected Session. With no content window it
    /// stays enabled so the item can close the Project Editor. Resolves
    /// through `keyContentWindow`, so a key change between content windows
    /// or a window closing re-evaluates it.
    var closeItemIsEnabled: Bool {
        guard let window = keyContentWindow else { return true }
        return window.selectedSession != nil
    }
}
