// ProjectOpenPresenter.swift

import AppKit
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectOpenPresenter")

/// The user-facing way to open a Project: through the startup-command trust
/// check, with a failure shown to the person who asked. Answering the trust
/// sheet with Escape reports `ProjectOpenError.cancelled`, which is a choice
/// and not an error, so it shows nothing. A Project that opens on this Mac and
/// names no folder here asks for one, saves it and opens.
@MainActor
enum ProjectOpenPresenter {
    /// Calls back with the chosen folder, or nil when the person cancelled.
    typealias FolderChooser = @MainActor (_ projectName: String, _ completion: @escaping @MainActor (URL?) -> Void) -> Void

    static let folderPanel: FolderChooser = { name, completion in
        guard ModalAlert.mayShow("the folder panel for \(name)") else { return completion(nil) }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = String(localized: "\u{201C}\(name)\u{201D} has no folder on this Mac. Choose the folder to open it in.", comment: "Open panel message when a Project with no folder on this Mac opens here; the argument is the Project's name")
        panel.prompt = String(localized: "Choose Folder", comment: "Open panel button when a Project with no folder on this Mac opens here")
        panel.begin { response in
            completion(response == .OK ? panel.url : nil)
        }
    }

    /// Shows why an open failed, once no menu, panel or earlier alert is up.
    /// An open finishes in a task, so this must not hold the main queue.
    static func showErrorAlert(_ error: Error, runModal: ModalAlert.Runner? = nil) {
        ModalAlert.run("an alert: \(error.localizedDescription)", inModes: [.default], runModal: runModal, alert: { NSAlert(error: error) })
    }

    /// What the user chose in the alert of a ``ProjectRunProblem``.
    enum ProblemAnswer: Equatable {
        case tryAgain, editProject, openWithoutRunning, close
    }

    typealias ProblemAlert = @MainActor (ProjectRunProblem, @escaping @MainActor (ProblemAnswer) -> Void) -> Void

    static let problemAlert: ProblemAlert = { problem, answer in showProblem(problem, answer: answer) }

    static func showProblem(_ problem: ProjectRunProblem, runModal: ModalAlert.Runner? = nil, answer: @escaping @MainActor (ProblemAnswer) -> Void) {
        let buttons = buttons(for: problem)
        ModalAlert.run("an alert: \(problem.title)", inModes: [.default], runModal: runModal, alert: {
            let alert = NSAlert()
            alert.messageText = problem.title
            alert.informativeText = problem.text
            for button in buttons { alert.addButton(withTitle: button.title) }
            return alert
        }, answer: { response in
            let index = (response?.rawValue ?? -1) - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            answer(buttons.indices.contains(index) ? buttons[index].answer : .close)
        })
    }

    static func buttons(for problem: ProjectRunProblem) -> [(title: String, answer: ProblemAnswer)] {
        let cancel = (String(localized: "Cancel"), ProblemAnswer.close)
        return switch problem.step {
        case .none:
            [(String(localized: "OK"), .close)]
        case .tryAgain:
            [(String(localized: "Try Again"), .tryAgain), cancel]
        case .signIn:
            [(String(localized: "Sign In\u{2026}"), .tryAgain), cancel]
        case .editProject(let orOpenWithoutRunning):
            [(String(localized: "Edit Project\u{2026}"), .editProject), cancel]
                + (orOpenWithoutRunning ? [(String(localized: "Open Without Running"), .openWithoutRunning)] : [])
        }
    }

    static func shouldAlert(for error: Error) -> Bool {
        (error as? ProjectOpenError) != .cancelled
    }

    static func open(
        id: UUID,
        mode: AppStateStore.ProjectOpenMode,
        onServer: ProjectRemote? = nil,
        withoutRunning: Bool = false,
        in store: AppStateStore,
        chooseFolder: @escaping FolderChooser = folderPanel,
        showProblem: @escaping ProblemAlert = problemAlert,
        editProject: @escaping @MainActor (AppStateStore, UUID) -> Void = { ProjectEditorWindowController.shared.show(store: $0, selecting: $1) },
        showError: @escaping @MainActor (Error) -> Void = { showErrorAlert($0) },
        onOpened: @escaping @MainActor (SessionRuntime) -> Void = { _ in }
    ) {
        store.requestOpenProject(id: id, mode: mode, onServer: onServer, withoutRunning: withoutRunning, completion: { result in
            if case .success(let opened) = result { onOpened(opened.session) }
            if case .success(let opened) = result, let note = opened.note {
                if store.shouldShow(note, of: id) { showProblem(note) { _ in } }
                return
            }
            if case .failure(ProjectOpenError.onServer(let problem)) = result {
                logger.error("open project failed: \(problem.title, privacy: .public)")
                showProblem(problem) { answer in
                    switch answer {
                    case .close: break
                    case .editProject: editProject(store, id)
                    case .tryAgain, .openWithoutRunning:
                        open(id: id, mode: mode, onServer: onServer, withoutRunning: withoutRunning || answer == .openWithoutRunning, in: store,
                             chooseFolder: chooseFolder, showProblem: showProblem, editProject: editProject, showError: showError, onOpened: onOpened)
                    }
                }
                return
            }
            guard case .failure(let error) = result, shouldAlert(for: error) else { return }
            if case ProjectOpenError.noLocalFolder(let name) = error {
                chooseFolder(name) { url in
                    guard let url else { return }
                    do {
                        try setRootFolder(url, ofProject: id, in: store)
                    } catch {
                        logger.error("saving the chosen folder failed: \(error.localizedDescription, privacy: .public)")
                        showError(error)
                        return
                    }
                    open(id: id, mode: mode, onServer: onServer, withoutRunning: withoutRunning, in: store,
                         chooseFolder: chooseFolder, showProblem: showProblem, editProject: editProject, showError: showError, onOpened: onOpened)
                }
                return
            }
            logger.error("open project failed: \(error.localizedDescription, privacy: .public)")
            showError(error)
        })
    }

    /// Shows what runs of a Project on a server, or says why there is nothing to
    /// show. Starts nothing, also when the user chooses Try Again.
    static func attach(
        _ key: ProjectRunKey,
        in store: AppStateStore,
        showProblem: @escaping ProblemAlert = problemAlert,
        showError: @escaping @MainActor (Error) -> Void = { showErrorAlert($0) },
        onOpened: @escaping @MainActor (SessionRuntime) -> Void = { _ in }
    ) {
        // A second click while the first one waits: it shows its problem once.
        guard !store.pendingProjectAttaches.contains(where: { $0.value.key == key }) else { return }
        store.requestAttach(key) { result in
            switch result {
            case .success(let opened):
                onOpened(opened.session)
                if let note = opened.note, store.shouldShow(note, of: key.projectID) { showProblem(note) { _ in } }
            case .failure(ProjectOpenError.onServer(let problem)):
                logger.error("attach failed: \(problem.title, privacy: .public)")
                showProblem(problem) { answer in
                    guard answer == .tryAgain else { return }
                    attach(key, in: store, showProblem: showProblem, showError: showError, onOpened: onOpened)
                }
            case .failure(let error):
                guard shouldAlert(for: error) else { return }
                logger.error("attach failed: \(error.localizedDescription, privacy: .public)")
                showError(error)
            }
        }
    }

    /// End Project for the Session `sessionID`: asks the server and then the
    /// user, and says what didn't end. Try Again asks both again.
    static func end(sessionID: UUID, in store: AppStateStore, showProblem: @escaping ProblemAlert = problemAlert) {
        guard let session = store.session(id: sessionID), store.canEndProject(session), let run = session.run else { return }
        end(ProjectRunKey(projectID: run.projectID, pin: run.pin), from: sessionID, in: store, showProblem: showProblem)
    }

    /// The same without a Session, for the picker. A Session here that shows it closes with it.
    static func end(_ key: ProjectRunKey, from sessionID: UUID? = nil, in store: AppStateStore, showProblem: @escaping ProblemAlert = problemAlert) {
        store.requestEndProject(key, from: sessionID) { problem in
            guard let problem else { return }
            logger.notice("end project: \(problem.title, privacy: .private)")
            showProblem(problem) { answer in
                guard answer == .tryAgain else { return }
                end(key, from: sessionID, in: store, showProblem: showProblem)
            }
        }
    }

    /// Update Project… in the question before an End: the question goes, nothing ends, and the
    /// Project Editor comes up as for the menu's Update.
    static func updateInsteadOfEnding(
        questionID: UUID, in store: AppStateStore,
        update: @MainActor (SessionRuntime, UUID) -> Void
    ) {
        guard let request = store.windows.flatMap(\.pendingProjectEnds).first(where: { $0.id == questionID }) else { return }
        store.cancelProjectEnd(questionID: questionID)
        guard let session = request.unsavedIn.flatMap({ store.session(id: $0) }), let projectID = session.projectID else { return }
        update(session, projectID)
    }

    /// Restart for the ended Tab `tabID`: says why its terminal didn't start. Try Again looks at the
    /// server first, as every Restart does.
    static func restart(tabID: UUID, in store: AppStateStore, showProblem: @escaping ProblemAlert = problemAlert) {
        store.requestRestart(tabID: tabID) { problem in
            guard let problem else { return }
            logger.notice("restart: \(problem.title, privacy: .private)")
            showProblem(problem) { answer in
                guard answer == .tryAgain else { return }
                restart(tabID: tabID, in: store, showProblem: showProblem)
            }
        }
    }

    /// Start Project Again for the Session `sessionID`: its Tabs come back in it, or the Project opens
    /// as it is saved when the server has nothing to bring back, and takes that Session's place. Try
    /// Again looks at the server first.
    static func startAgain(
        sessionID: UUID,
        in store: AppStateStore,
        showProblem: @escaping ProblemAlert = problemAlert,
        showError: @escaping @MainActor (Error) -> Void = { showErrorAlert($0) }
    ) {
        store.requestStartAgain(sessionID: sessionID) { end in
            let takesPlace: @MainActor (SessionRuntime) -> Void = { store.takePlace(of: sessionID, by: $0) }
            switch end {
            case .cancelled, .shown(note: nil): break
            case .shown(let note?): showProblem(note) { _ in }
            case .opensAsSaved(let key, let onServer):
                open(id: key.projectID, mode: .focusExistingOrOpen, onServer: onServer, in: store, showProblem: showProblem, showError: showError, onOpened: takesPlace)
            case .attaches(let key):
                attach(key, in: store, showProblem: showProblem, showError: showError, onOpened: takesPlace)
            case .failed(let problem):
                logger.notice("start again: \(problem.title, privacy: .private)")
                showProblem(problem) { answer in
                    guard answer == .tryAgain else { return }
                    startAgain(sessionID: sessionID, in: store, showProblem: showProblem, showError: showError)
                }
            }
        }
    }

    /// Reads the file again: the Project may have changed while the panel was open.
    private static func setRootFolder(_ url: URL, ofProject id: UUID, in store: AppStateStore) throws {
        store.projectStore.retryLoadIfNeeded()
        guard var project = store.projectStore.project(id: id) else { throw ProjectOpenError.unknownProject(id) }
        project.rootPath = Project.standardizedRoot(url.path)
        try store.projectStore.upsert(project)
    }
}
