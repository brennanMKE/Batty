// SaveSessionAsProject.swift

import Foundation

/// What "Copy from current Session" puts in the Project Editor's draft.
struct SessionCopy {
    var capture: SessionProjectCapture
    /// The draft's Remote with what the Session fills in, or nil to leave the
    /// Server row alone.
    var remote: ProjectRemote?
    /// The line under the Server row.
    var remoteNote: String?
}

/// The shared action behind every "Save as Project" entry point. It captures
/// the Session, builds a draft, and opens the Project Editor on it; the
/// Project is stored only when the user clicks Save there.
@MainActor
enum SaveSessionAsProject {
    enum Destination: Equatable {
        case newProject
        case update(UUID)
    }

    /// Where a new Project's folders are measured from, as far as the caller
    /// says; nil takes it from the Session.
    struct NewProjectPlace {
        /// The absolute root on this Mac.
        var root: String?
        /// The server folder, for a Session whose terminals are all on one server.
        var remoteFolder: String?
        /// For a program on a server, which gets nothing else of the Session.
        var part: SessionServerPart?
        /// Where the Project will open, nil for this Mac, given the server
        /// filled in from the Session.
        var opening: @MainActor (ProjectRemote?) -> ProjectRemote? = { $0 }
    }

    static func menuModel(store: AppStateStore, session: SessionRuntime?) -> SaveSessionAsProjectMenuModel {
        let backing = session?.projectID.flatMap { store.projectStore.project(id: $0) }
        return SaveSessionAsProjectMenuModel.make(hasSession: session != nil, backingProject: backing)
    }

    /// The draft for `destination`. An update is
    /// honored only for a Session opened from that Project, which still must
    /// exist; otherwise (a menu item gone stale after the key Window changed,
    /// or a deleted Project) it becomes a new Project, measured from `place`.
    static func draft(
        for session: SessionRuntime,
        destination: Destination,
        place: NewProjectPlace = NewProjectPlace(),
        store: AppStateStore,
        links: FolderLinks,
        gitDirectory: (@MainActor (PaneRuntime) -> String?)? = nil,
        nameForRoot: (@MainActor (String) -> String?)? = nil
    ) -> ProjectDraft {
        let projectStore = store.projectStore
        if let project = updatedProject(destination, of: session, store: store) {
            var draft = capturedDraft(for: session, onto: project, sessionRemote: openedRemote(of: session, project), store: store, links: links, gitDirectory: gitDirectory)
            let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, title != project.name { draft.name = title }
            if session.sessionColor != project.color {
                draft.color = session.sessionColor
                draft.customColorHex = nil
            }
            finish(&draft, of: session, stored: project, store: store)
            return draft
        }
        let (captured, home) = newCapture(of: session, place: place, store: store, links: links, gitDirectory: gitDirectory)
        let name = if case .server(let remote, _) = home {
            SessionProjectCapture.suggestedName(
                session: session, remoteFolder: remote.rootPath,
                serverHome: SessionTerminalHome.serverHome(of: SessionTerminalHome.terminalTabs(of: session.tree, on: place.part?.pin), asking: place.part?.asking))
        } else {
            SessionProjectCapture.suggestedName(session: session, capture: captured, nameForRoot: nameForRoot ?? {
                ProjectEditorViewModel.suggestedName(forRoot: $0, projectName: store.localFolders.keptNames(of: $0)?.projectName)
            })
        }
        var draft = captured.newDraft(name: name, existingNames: projectStore.projects.map(\.name))
        switch home {
        case .thisMac: break
        case .server(let remote, let localRoot):
            draft.remote = remote
            draft.opensOn = .remote
            // The matching folder here is only a guess, so it is kept only
            // when the server's is known and it exists.
            if place.root == nil, remote.rootPath.isEmpty || links.presence(of: localRoot) != .folder {
                draft.rootPath = ""
                draft.rootNeedsChoosing = false
            }
        case .mixed:
            draft.captureNotes[.remoteServer] = mixedNote
        }
        if session.projectID == nil, let symbolName = session.sessionSymbolName, !symbolName.isEmpty {
            let resolved = ProjectAppearance.resolve(symbol: draft.symbol, customName: symbolName)
            draft.symbol = resolved.symbol
            draft.customSymbolName = resolved.customName
        } else if session.showsWhatRuns, let id = session.projectID, projectStore.project(id: id) == nil {
            // No saved Project has it.
            draft.symbol = session.projectSymbol ?? draft.symbol
            draft.customSymbolName = session.projectSymbolName
        }
        captureState(of: session, capture: captured, into: &draft, stored: nil, store: store)
        draft.sessionSource = ProjectSessionSource(sessionID: session.id, paneIDs: captured.paneIDs, tabIDs: captured.tabIDs)
        let project = draft.makeProject()
        draft.sessionSource?.captured = project
        return draft
    }

    private static func updatedProject(_ destination: Destination, of session: SessionRuntime, store: AppStateStore) -> Project? {
        guard case .update(let id) = destination, session.projectID == id else { return nil }
        return store.projectStore.project(id: id)
    }

    /// A one-off Open on Server's Tabs are relative to its own root.
    private static func openedRemote(of session: SessionRuntime, _ project: Project) -> ProjectRemote? {
        session.oneOffRemote(for: project) ?? (project.opensRemotely ? project.remote : nil)
    }

    private static func newCapture(
        of session: SessionRuntime, place: NewProjectPlace, store: AppStateStore, links: FolderLinks,
        gitDirectory: (@MainActor (PaneRuntime) -> String?)?
    ) -> (captured: SessionProjectCapture, home: SessionTerminalHome) {
        let servers = store.remoteServerDirectory
        let home = SessionTerminalHome.of(session.tree, pairedServers: servers.hasLoaded ? servers.servers : nil, gateOpen: store.remoteTerminalsEnabled, folder: place.remoteFolder, part: place.part)
        var root = place.root
        var sessionRemote: ProjectRemote?
        if case .server(let remote, let localRoot) = home {
            sessionRemote = remote
            // With no known server folder, `localRoot` is only this Mac's home.
            if root == nil, !remote.rootPath.isEmpty { root = localRoot }
        }
        let opening = place.opening(sessionRemote)
        let localRoots = (root ?? SessionProjectCapture.derivedRoot(of: session.tree)).map { root in
            store.localRoots(forNew: Project(name: "", rootPath: root, remote: opening, opensOn: opening == nil ? .thisMac : .remote), from: session)
        } ?? []
        let captured = capture(session, root: root, localRoots: localRoots, remote: opening, sessionRemote: sessionRemote, part: place.part, asking: place.part?.asking, store: store, links: links, gitDirectory: gitDirectory)
        return (captured, home)
    }

    // MARK: - What a draft needs from the disk

    /// The folders `draft(for:destination:place:store:links:)` has to know
    /// about, given what is in `links`. Changes nothing.
    static func questions(
        for session: SessionRuntime, destination: Destination, place: NewProjectPlace = NewProjectPlace(), store: AppStateStore, links: FolderLinks
    ) -> FolderQuestions {
        if let project = updatedProject(destination, of: session, store: store) {
            return questions(for: session, onto: project, sessionRemote: openedRemote(of: session, project), store: store, links: links)
        }
        let (captured, home) = newCapture(of: session, place: place, store: store, links: links, gitDirectory: nil)
        var questions = captured.folders.questions
        if case .server(let remote, let localRoot) = home, place.root == nil, !remote.rootPath.isEmpty { questions.presence.insert(localRoot) }
        return links.unasked(questions)
    }

    /// The same for `draft(for:onto:sessionRemote:store:links:)`.
    static func questions(for session: SessionRuntime, onto project: Project, sessionRemote: ProjectRemote?, asking: AskingFolder? = nil, store: AppStateStore, links: FolderLinks) -> FolderQuestions {
        updateCapture(of: session, onto: project, sessionRemote: sessionRemote, asking: asking, store: store, links: links, gitDirectory: nil).folders.questions
    }

    private static func updateCapture(
        of session: SessionRuntime, onto project: Project, sessionRemote: ProjectRemote?, asking: AskingFolder?, store: AppStateStore, links: FolderLinks,
        gitDirectory: (@MainActor (PaneRuntime) -> String?)?
    ) -> SessionProjectCapture {
        capture(session, root: project.storedRootPath, localRoots: store.localRoots(of: session, for: project), remote: project.opensRemotely ? project.remote : nil, sessionRemote: sessionRemote, asking: asking, base: session.projectBase(for: project.id), store: store, links: links, gitDirectory: gitDirectory)
            .keepingUnansweredFolders(of: session, base: session.projectBase(for: project.id))
    }

    /// `project` with its layout replaced by `session`'s, measured from
    /// `project`'s root on this Mac (`AppStateStore.localRoots`), and on a server from the folder `project`
    /// opens in. `sessionRemote` is the server the Session opened on; its Tabs
    /// and views are kept too, measured from its folder. A view that reads any
    /// other server is left out. The
    /// Session need not be one of `project`'s: `batty project edit
    /// --from-session` takes any. Remote, Remote folder, Open on and the root
    /// are kept. A Session of `project` is compared with what it was opened
    /// with, once the draft is rebased.
    static func draft(
        for session: SessionRuntime,
        onto project: Project,
        sessionRemote: ProjectRemote?,
        asking: AskingFolder? = nil,
        store: AppStateStore,
        links: FolderLinks,
        gitDirectory: (@MainActor (PaneRuntime) -> String?)? = nil
    ) -> ProjectDraft {
        var draft = capturedDraft(for: session, onto: project, sessionRemote: sessionRemote, asking: asking, store: store, links: links, gitDirectory: gitDirectory)
        finish(&draft, of: session, stored: project, store: store)
        return draft
    }

    /// Last, when the draft has everything the Session shows.
    private static func finish(_ draft: inout ProjectDraft, of session: SessionRuntime, stored: Project, store: AppStateStore) {
        if session.projectID == stored.id {
            draft.lacksHeldTabs = !session.wasSavedWithoutHeldTabs && store.heldRemoteLayout?.holds(sessionID: session.id) == true
            draft.lacksUnsavedTabs = session.lacksUnsavedTabs
            draft.baseIsRearranged = session.baseIsRearranged
            draft.unplacedRunTabs = unplacedRunTabs(of: session, in: draft)
            draft.compareWithSession(base: session.projectBase(for: stored.id), stored: stored)
        }
        let project = draft.makeProject()
        draft.sessionSource?.captured = project
    }

    private static func unplacedRunTabs(of session: SessionRuntime, in draft: ProjectDraft) -> UnplacedRunTabs? {
        guard session.showsWhatRuns, let source = draft.sessionSource else { return nil }
        let tabs = Dictionary(session.tree.allPanes.flatMap(\.tabs).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var isAdded: [Int: Bool] = [:]
        var first = 0
        for (slot, pane) in draft.makeProject().layout.panes.enumerated() {
            for (index, id) in (source.tabIDs[slot] ?? []).enumerated() where pane.tabs.indices.contains(index) {
                guard let tab = tabs[id], tab.projectBackgroundSeed == nil else { continue }
                isAdded[first + index] = tab.isAddedToRun
            }
            first += pane.tabs.count
        }
        return UnplacedRunTabs(isAdded: isAdded)
    }

    private static func capturedDraft(
        for session: SessionRuntime,
        onto project: Project,
        sessionRemote: ProjectRemote?,
        asking: AskingFolder? = nil,
        store: AppStateStore,
        links: FolderLinks,
        gitDirectory: (@MainActor (PaneRuntime) -> String?)?
    ) -> ProjectDraft {
        let captured = updateCapture(of: session, onto: project, sessionRemote: sessionRemote, asking: asking, store: store, links: links, gitDirectory: gitDirectory)
        var draft = captured.updateDraft(of: project)
        captureState(of: session, capture: captured, into: &draft, stored: project, store: store)
        draft.sessionSource = ProjectSessionSource(sessionID: session.id, paneIDs: captured.paneIDs, tabIDs: captured.tabIDs)
        return draft
    }

    private static var mixedNote: String {
        String(localized: "This Session has terminals on more than one computer, so no server is filled in and its Tabs open on this Mac. To open them all on one server, choose it here.", comment: "Project Editor: Save Session as Project for a Session with terminals on more than one computer")
    }

    /// `session`'s layout for the open draft. A draft with no Remote takes the
    /// one Paired Server all the terminals are on, as a new Project does. One
    /// with a Remote keeps it, and the folders on that server are measured
    /// from its Remote folder wherever the Project opens. Writes nothing. What
    /// it has to know from the disk is in the result's `capture.folders.questions`.
    static func copy(
        of session: SessionRuntime,
        into draft: ProjectDraft,
        store: AppStateStore,
        links: FolderLinks,
        gitDirectory: (@MainActor (PaneRuntime) -> String?)? = nil
    ) -> SessionCopy {
        let project = draft.makeProject()
        let servers = store.remoteServerDirectory
        func home(folder: String?) -> SessionTerminalHome {
            SessionTerminalHome.of(session.tree, pairedServers: servers.hasLoaded ? servers.servers : nil, gateOpen: store.remoteTerminalsEnabled, folder: folder)
        }
        let chosen = project.remote
        var found = home(folder: nil)
        if case .server(let remote, _) = found, let chosen, remote.serverKeyHash == chosen.serverKeyHash {
            // The matching root is that of the draft's own Remote folder.
            found = home(folder: chosen.rootPath)
        }

        var measured = chosen
        var filledIn: ProjectRemote?
        var localRoot: String?
        var note: String?
        switch found {
        case .thisMac: break
        case .mixed:
            if chosen == nil { note = mixedNote }
        case .server(let remote, let root):
            localRoot = remote.rootPath.isEmpty ? nil : root
            if chosen == nil {
                measured = remote
                filledIn = remote
                if store.projectStore.project(id: draft.id) != nil { note = filledInNote(remote) }
            } else if remote.serverKeyHash != chosen?.serverKeyHash {
                note = String(localized: "This Session's terminals are on \(remote.serverName), not on the server chosen here, so Server is unchanged.", comment: "Project Editor: Copy from current Session when the Session is on another server than the Project's; the argument is the Session's server")
            } else if chosen?.rootPath.isEmpty == true, !remote.rootPath.isEmpty {
                measured?.rootPath = remote.rootPath
                filledIn = measured
            }
        }
        let opensOnServer = chosen == nil || project.opensOn == .remote
        var localRoots: [String] = []
        let root: String?
        if draft.rootNeedsChoosing {
            // Folders measured from the placeholder would outlive it.
            root = Project.noLocalFolderPath
        } else if project.rootPath.hasPrefix("/") || (measured != nil && !project.hasLocalFolder) {
            root = project.storedRootPath
            localRoots = store.localRoots(of: session, for: project)
        } else {
            root = localRoot
        }
        let captured = capture(
            session, root: root, localRoots: localRoots,
            remote: opensOnServer ? measured : nil, sessionRemote: measured, store: store, links: links, gitDirectory: gitDirectory)
        return SessionCopy(capture: captured, remote: filledIn, remoteNote: note)
    }

    private static func filledInNote(_ remote: ProjectRemote) -> String {
        remote.rootPath.isEmpty
            ? String(localized: "Server and Open on were filled in from this Session, whose terminals are on \(remote.serverName).", comment: "Project Editor: Copy from current Session filled in a saved Project's server, but the folder there isn't known; the argument is the server's name")
            : String(localized: "Server, the folder there and Open on were filled in from this Session, whose terminals are on \(remote.serverName).", comment: "Project Editor: Copy from current Session filled in a saved Project's server; the argument is its name")
    }

    private static func capture(
        _ session: SessionRuntime, root: String?, localRoots: [String] = [], remote: ProjectRemote?, sessionRemote: ProjectRemote?,
        part: SessionServerPart? = nil, asking: AskingFolder? = nil, base: Project? = nil, store: AppStateStore, links: FolderLinks, gitDirectory: (@MainActor (PaneRuntime) -> String?)?
    ) -> SessionProjectCapture {
        let project = session.projectID.flatMap { store.projectStore.project(id: $0) }
        let captured = if let gitDirectory {
            SessionProjectCapture.capture(session: session, root: root, localRoots: localRoots, remote: remote, sessionRemote: sessionRemote, part: part, asking: asking, links: links, savedIn: project, base: base, gitDirectory: gitDirectory)
        } else {
            SessionProjectCapture.capture(session: session, root: root, localRoots: localRoots, remote: remote, sessionRemote: sessionRemote, part: part, asking: asking, links: links, savedIn: project, base: base)
        }
        return store.droppingStaleStartupCommands(captured, of: session)
    }

    /// Everything the Session shows that the layout capture doesn't: the
    /// backgrounds at every level, the Theme, mute and the Pane list. Here and
    /// not in `SessionProjectCapture`, which writes nothing and also serves
    /// Copy from Current Session: an image has to be copied into the Project
    /// folder, because the Session's copy can be removed.
    private static func captureState(
        of session: SessionRuntime,
        capture: SessionProjectCapture,
        into draft: inout ProjectDraft,
        stored: Project?,
        store: AppStateStore
    ) {
        captureBackground(of: session, into: &draft, stored: stored, store: store)
        captureLevelBackgrounds(of: session, capture: capture, into: &draft, stored: stored, store: store)
        draft.theme = session.themeOverride
        draft.notificationsMuted = session.notificationsMuted
        draft.paneListExpanded = session.isPaneListExpanded
    }

    /// An image the Session opened without (missing, rejected or still on its
    /// way), or whose file has gone since, is kept as the Project has it, with
    /// the Session's other settings. Only the user takes it away.
    private static func captureBackground(
        of session: SessionRuntime,
        into draft: inout ProjectDraft,
        stored: Project?,
        store: AppStateStore
    ) {
        var background = session.backgroundOverride
        let base = stored.flatMap { session.projectBase(for: $0.id) }
        if let stored, session.pendingProjectImage {
            guard let own = background?.withImagePath(nil), own != stored.background?.withImagePath(nil) else { return }
            if let base, own == base.background?.withImagePath(nil) {
                (draft.background, draft.sharedImage) = (base.background, base.sharedImage)
            } else {
                draft.background = own.withImagePath(stored.background?.imagePath)
            }
            return
        }
        if let own = background, let path = own.imagePath {
            let adopted = store.projectBackgrounds.adopt(path: path)
            background = own.withImagePath(adopted)
            if adopted == nil {
                let digest = TerminalBackgroundImageImporter.digest(ofPath: path)
                func names(_ project: Project) -> Bool {
                    project.background?.imagePath == path || digest != nil
                        && (project.sharedImage?.digest == digest || project.background?.imagePath.flatMap(TerminalBackgroundImageImporter.digest(ofPath:)) == digest)
                }
                if let known = [stored, base].compactMap({ $0 }).first(where: names) {
                    draft.background = own.withImagePath(known.background?.imagePath)
                    draft.sharedImage = known.sharedImage
                    return
                }
                if let stored, stored.background?.imagePath != nil || stored.sharedImage?.digest != nil {
                    draft.background = own.withImagePath(stored.background?.imagePath)
                    draft.captureNotes[.background] = String(localized: "The Session's image could not be copied, so the Project keeps the image it has. Choose it again.", comment: "Project Editor: Update Project could not copy the Session's new background image")
                    return
                }
                draft.captureNotes[.background] = String(localized: "The Session's image could not be copied, so this Project has no image. Choose it again.", comment: "Project Editor: Save as Project could not copy the Session's background image")
            }
        }
        draft.background = background
        // A published removal stays one, for a Mac that hasn't seen it yet.
        if background?.imagePath == nil, draft.sharedImage != .removed { draft.sharedImage = nil }
    }

    /// Each Pane and Tab takes its own value only: a Tab following its Pane
    /// stores nothing, and the Pane stores its own. A level still waiting
    /// for its image keeps the identity it opened with. In an Update, one whose
    /// image file is gone keeps the Project's entry. Both keep the path that
    /// the Project has.
    private static func captureLevelBackgrounds(
        of session: SessionRuntime,
        capture: SessionProjectCapture,
        into draft: inout ProjectDraft,
        stored: Project?,
        store: AppStateStore
    ) {
        var panes: [UUID: PaneRuntime] = [:]
        var tabs: [UUID: TabRuntime] = [:]
        for pane in session.tree.allPanes where pane.kind == .terminal {
            panes[pane.id] = pane
            for tab in pane.tabs { tabs[tab.id] = tab }
        }
        let records = ProjectImageRecords(stored: stored?.layout, base: stored.flatMap { session.projectBase(for: $0.id) }?.layout)
        var adopted: [String: String?] = [:]
        var failed: [ProjectEditorField] = []
        let identity = store.tabImageIdentity

        func entry(_ own: TerminalBackgroundSettings?, pending: ProjectTabImage?, seed: ProjectBackgroundSeed?, field: ProjectEditorField) -> ProjectBackgroundEntry {
            guard let value = own else { return ProjectBackgroundEntry() }
            guard let path = value.imagePath else { return ProjectBackgroundEntry(background: value.withImagePath(pending.flatMap(records.storedPath(of:))), image: pending) }
            let copy = adopted[path] ?? store.projectBackgrounds.adopt(path: path)
            adopted[path] = copy
            if let copy {
                let kept = records.entry(forPath: copy)
                return ProjectBackgroundEntry(
                    background: value.withImagePath(copy),
                    image: identity.identity(forPath: copy, keeping: kept?.image, previousPath: kept?.background?.imagePath)
                )
            }
            if stored != nil, let known = records.entry(forGone: value, seed: seed) { return known }
            failed.append(field)
            // In a Project that exists, a new picture that vanished is still named: nobody chose to have none.
            return ProjectBackgroundEntry(background: value.withImagePath(nil), image: stored == nil ? nil : identity.identity(forPath: path, keeping: nil))
        }

        draft.layout.root = draft.layout.root.mappingPanes { slot, pane in
            guard pane.kind == .terminal else { return pane }
            var edited = pane
            if let id = capture.paneIDs[slot], let runtime = panes[id] {
                let captured = entry(runtime.backgroundOverride, pending: runtime.pendingImage, seed: runtime.projectBackgroundSeed, field: .paneBackground(slot: slot))
                edited.background = captured.background
                edited.image = captured.image
            }
            guard let ids = capture.tabIDs[slot] else { return edited }
            for index in edited.tabs.indices where ids.indices.contains(index) {
                guard let tab = tabs[ids[index]] else { continue }
                let captured = entry(tab.backgroundOverride, pending: tab.pendingTabImage, seed: tab.projectBackgroundSeed, field: .tabBackground(slot: slot, tab: index))
                edited.tabs[index].background = captured.background
                edited.tabs[index].image = captured.image
            }
            return edited
        }
        for field in failed {
            draft.captureNotes[field] = if case .paneBackground = field {
                String(localized: "This Pane's image could not be copied, so it has no image. Choose it again.", comment: "Project Editor: Save as Project could not copy a Pane's background image")
            } else {
                String(localized: "This Tab's image could not be copied, so it has no image. Choose it again.", comment: "Project Editor: Save as Project could not copy a Tab's background image")
            }
        }
    }

    /// Opens the editor in this turn unless a folder has to be looked up; then
    /// within a second or so, from `AppStateStore.sessionSaveTasks`. Another
    /// click meanwhile does nothing. Nor does a click for a Session that has
    /// closed, as one can behind its open context menu: it is captured as one
    /// empty Tab, which would replace the Project's Tabs.
    @discardableResult
    static func begin(
        session: SessionRuntime?,
        destination: Destination,
        store: AppStateStore,
        open: @escaping @MainActor (AppStateStore, ProjectDraft) -> Void = { store, draft in
            ProjectEditorWindowController.shared.show(store: store, newDraft: draft)
        }
    ) -> Bool {
        guard let session, store.session(id: session.id) != nil else { return false }
        guard store.sessionSaveTasks[session.id] == nil else { return true }
        let task = store.withFolderLinks(answering: { [unowned store] links in
            questions(for: session, destination: destination, store: store, links: links)
        }, then: { [weak store] links in
            guard let store else { return }
            store.sessionSaveTasks[session.id] = nil
            // It may have closed during the wait.
            guard store.session(id: session.id) != nil else { return }
            open(store, draft(for: session, destination: destination, store: store, links: links))
        })
        if let task { store.sessionSaveTasks[session.id] = task }
        return true
    }

    /// Opens the Project Editor on the Project backing `session`. False, doing
    /// nothing, for a plain Session or one whose Project was deleted.
    @discardableResult
    static func editProject(
        session: SessionRuntime?,
        store: AppStateStore,
        open: @MainActor (AppStateStore, UUID) -> Void = { store, id in
            ProjectEditorWindowController.shared.show(store: store, selecting: id)
        }
    ) -> Bool {
        guard let id = session?.projectID, store.projectStore.project(id: id) != nil else { return false }
        open(store, id)
        return true
    }
}
