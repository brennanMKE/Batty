// ProjectEditorWindowController.swift

import AppKit
import BattyXPCCore
import os
import SwiftUI

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectEditorWindow")

/// Owns the Project Editor's `NSWindow`. The editor is an AppKit-managed
/// window created only on demand, not a SwiftUI `Window` scene: a declared
/// scene always exists, and `BattyCommands` does not replace the Window
/// menu's list, so a scene would list Projects there even while the editor
/// is closed.
///
/// The window is process-global, like Settings and Help. It is never
/// registered with `AppStateStore.registerNSWindow`, so `BattyShortcuts`
/// treats it as a non-content window (`keyWindowIsContentWindow()`), and
/// actions it triggers resolve their target through `defaultTargetWindow()`.
@MainActor
final class ProjectEditorWindowController: NSObject, NSWindowDelegate {
    static let shared = ProjectEditorWindowController()
    static let windowIdentifier = "project-editor"

    private(set) var window: NSWindow?
    private(set) var model: ProjectEditorViewModel?
    private weak var store: AppStateStore?

    /// Builds the window and model without ordering the window front, or
    /// reuses the existing ones. `selecting` selects that Project; `newDraft`
    /// starts an unsaved Project from the given draft (#0476's "Save as
    /// Project" supplies one). With neither, a first open shows the Projects
    /// list with nothing selected, and an open window keeps what it shows.
    /// When the open editor holds unsaved changes the editor asks what to do
    /// before switching. `review` hears once how `newDraft` ended.
    @discardableResult
    func prepare(store: AppStateStore, selecting projectID: UUID? = nil, newDraft: ProjectDraft? = nil, review: ProjectReview? = nil) -> Bool {
        let projectStore = store.projectStore
        projectStore.retryLoadIfNeeded()
        if let model, window != nil {
            if let newDraft {
                model.requestNavigation(.newDraft(newDraft, review: review))
            } else if let projectID {
                model.requestNavigation(.select(projectID))
                if let project = projectStore.project(id: projectID) { store.reconcileSharedImage(of: project) }
            }
            return true
        }

        let model = ProjectEditorViewModel(
            store: projectStore,
            initialSelection: newDraft == nil ? projectID : nil,
            folders: store.localFolders,
            defaultRoot: { [weak store] in
                store?.defaultTargetWindow()?.selectedSession?.focusedTerminalPane?.activeTab?.localFolder?.path
            },
            openProject: { [weak store] id in
                guard let store else { return }
                ProjectOpenPresenter.open(id: id, mode: .focusExistingOrOpen, in: store)
            },
            copySession: Self.copySession(in: store),
            backgrounds: store.projectBackgrounds,
            imageLibrary: store.backgroundImages,
            appWideBackground: { [weak store] in store?.backgroundGate.settings() ?? .off },
            sharedImagesMessage: { [weak store] in store?.sharedProjectImages?.message },
            sharedImagesAvailable: store.sharedProjectImages != nil,
            tabImageIdentity: store.tabImageIdentity,
            featureFlags: store.featureFlags,
            remoteServers: { [weak store] in store?.remoteServerDirectory.servers ?? [] },
            remoteGateOpen: { [weak store] in store?.remoteTerminalsEnabled ?? false },
            viewsReadServers: { [weak store] in store?.projectViewsReadServers ?? false },
            isAnotherServer: { [weak store] pin in store?.isAnotherServer(pin: pin) ?? false },
            recentRemoteFolders: { [weak store] pin in
                guard let defaults = store?.preferences else { return [] }
                var folders = ServerFolderMemory.recentFolders(forPin: pin, defaults: defaults)
                if let last = RemoteCreateMemory.lastFolder(forPin: pin, defaults: defaults), !folders.contains(last) {
                    folders.insert(last, at: 0)
                }
                return folders
            }
        )
        model.projectLoaded = { [weak store] project in store?.projectEditorShowed(project) }
        model.openOnServer = { [weak store] id in store?.openProjectOnServer(id: id) }
        model.onServerOffered = { [weak store] in store?.remoteMenuState().offersProjectOnServer ?? false }
        Self.connectSaves(of: model, to: store)
        if let newDraft { model.requestNavigation(.newDraft(newDraft, review: review)) }
        if let project = model.selectedID.flatMap({ projectStore.project(id: $0) }) {
            store.reconcileSharedImage(of: project)
        }

        let hosting = NSHostingController(rootView: ProjectEditorView(model: model))
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = String(localized: "Projects", comment: "Project Editor window title")
        window.identifier = NSUserInterfaceItemIdentifier(Self.windowIdentifier)
        window.setContentSize(NSSize(width: 1120, height: 740))
        window.contentMinSize = NSSize(width: 960, height: 620)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()
        model.closeWindow = { [weak self] in self?.window?.close() }
        model.presentForQuit = { [weak self] in
            guard let window = self?.window, window.attachedSheet == nil else { return false }
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return true
        }
        let conflictAlert = ProjectConflictAlert()
        model.presentConflict = { [weak self, weak model] conflict in
            conflictAlert.ask(conflict, on: self?.window) { model?.resolveConflict($0, for: conflict) }
        }
        model.dismissConflict = { conflictAlert.dismiss() }
        self.store = store

        self.model = model
        self.window = window
        store.projectEditorDidOpen()
        if let project = model.selectedID.flatMap({ projectStore.project(id: $0) }) {
            store.projectEditorShowed(project)
        }
        return true
    }

    /// The New Session chord while the editor is key: starts a New Project.
    /// False when the window has not been built.
    @discardableResult
    func newProjectFromMenu() -> Bool {
        guard let model, window != nil else { return false }
        model.requestNewProjectFromShortcut()
        return true
    }

    /// `startNewProject` begins an empty unsaved Project, as the editor's own
    /// "New Project" button does, after any selection or draft.
    @discardableResult
    func show(store: AppStateStore, selecting projectID: UUID? = nil, newDraft: ProjectDraft? = nil, review: ProjectReview? = nil, startNewProject: Bool = false) -> Bool {
        guard prepare(store: store, selecting: projectID, newDraft: newDraft, review: review), let window else { return false }
        if startNewProject { model?.requestNewProject() }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let model, model.isDirty else { return true }
        model.requestNavigation(.closeWindow)
        return false
    }

    /// A folder may have been created or a disk connected in the meantime.
    func windowDidBecomeKey(_ notification: Notification) {
        model?.checkFolders()
    }

    func windowWillClose(_ notification: Notification) {
        window?.delegate = nil
        window = nil
        model?.stopAskingFolders()
        model?.abandonQuit()
        model?.dismissConflict()
        let closed = model
        model = nil
        store?.projectEditorDidClose()
        closed?.abandonReviews()
    }

    /// The selected Session, or the one asked for, read for the editor's draft.
    static func copySession(in store: AppStateStore) -> ProjectEditorViewModel.CopySession {
        { [weak store] draft, links, sessionID in
            guard let store, let session = sessionID.map({ store.session(id: $0) }) ?? store.defaultTargetWindow()?.selectedSession else { return nil }
            return SaveSessionAsProject.copy(of: session, into: draft, store: store, links: links)
        }
    }

    static func connectSaves(of model: ProjectEditorViewModel, to store: AppStateStore) {
        model.capturedRoots = { [weak store] draft in store?.localRoots(for: draft) }
        model.projectSaved = { [weak store] previous, saved in store?.applyProjectSave(previous: previous, saved: saved) }
        model.sessionSourceSaved = { [weak store] source, previous, saved in
            store?.applyProjectSave(previous: previous, saved: saved, source: source)
            store?.linkSession(source, to: saved)
        }
        model.mergedSourceSaved = { [weak store] source, previous, saved in
            store?.applyProjectSave(previous: previous, saved: saved, merged: source)
        }
    }
}
