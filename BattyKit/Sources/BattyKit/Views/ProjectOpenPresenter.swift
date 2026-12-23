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

    static func shouldAlert(for error: Error) -> Bool {
        (error as? ProjectOpenError) != .cancelled
    }

    static func open(
        id: UUID,
        mode: AppStateStore.ProjectOpenMode,
        onServer: ProjectRemote? = nil,
        in store: AppStateStore,
        chooseFolder: @escaping FolderChooser = folderPanel,
        showError: @escaping @MainActor (Error) -> Void = { showErrorAlert($0) }
    ) {
        store.requestOpenProject(id: id, mode: mode, onServer: onServer, completion: { result in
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
                    open(id: id, mode: mode, onServer: onServer, in: store, chooseFolder: chooseFolder, showError: showError)
                }
                return
            }
            logger.error("open project failed: \(error.localizedDescription, privacy: .public)")
            showError(error)
        })
    }

    /// Reads the file again: the Project may have changed while the panel was open.
    private static func setRootFolder(_ url: URL, ofProject id: UUID, in store: AppStateStore) throws {
        store.projectStore.retryLoadIfNeeded()
        guard var project = store.projectStore.project(id: id) else { throw ProjectOpenError.unknownProject(id) }
        project.rootPath = Project.standardizedRoot(url.path)
        try store.projectStore.upsert(project)
    }
}
